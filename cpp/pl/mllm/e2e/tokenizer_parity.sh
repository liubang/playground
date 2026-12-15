#!/usr/bin/env bash
# Copyright (c) 2026 The Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Token-id parity gate: for a corpus of prompts, require mllm's tokenizer to
# emit EXACTLY the same token ids as llama.cpp's.
#
# Why this exists: the OCR path (PaddleOCR-VL) uses a SentencePiece vocab
# (tokenizer.ggml.model == "llama"). mllm previously skipped SPM whitespace
# escaping, so every space became the <0x20> byte token instead of the U+2581
# "▁" marker and word pieces such as "▁Recognition" were never produced. The
# model still generated plausible text, which is why the golden-output and
# generation-parity gates never caught it — only a token-level comparison can.
#
# Requirements (the test SKIPS with exit 0 when absent):
#   - llama-tokenize in PATH (or $LLAMA_TOKENIZE_BIN)
#   - model files in $MLLM_MODELS_DIR (default /tmp/mllm_models)
# Set MLLM_REQUIRE_HY_MT3=1 to require Hy-MT3 tokenization coverage.
#
# Usage:
#   bazel test //cpp/pl/mllm/e2e:e2e_tokenizer_parity --config=release \
#       --test_output=all --test_env=MLLM_MODELS_DIR=/path/to/models
#   ./tokenizer_parity.sh <path-to-mllm_cli>

set -uo pipefail

MLLM_CLI="${1:-}"
if [[ -z "$MLLM_CLI" ]]; then
    MLLM_CLI="$(dirname "$0")/../cli/mllm_cli"
fi
if [[ ! -x "$MLLM_CLI" ]]; then
    echo "FAIL: mllm_cli not found at $MLLM_CLI"
    exit 1
fi

LLAMA_TOKENIZE="${LLAMA_TOKENIZE_BIN:-$(command -v llama-tokenize || true)}"
if [[ -z "$LLAMA_TOKENIZE" ]]; then
    if [[ "${MLLM_REQUIRE_HY_MT3:-0}" == 1 ]]; then
        echo "FAIL: Hy-MT3 tokenizer parity requires llama-tokenize"
        exit 1
    fi
    echo "SKIP: llama-tokenize not found (brew install llama.cpp)"
    exit 0
fi

MODELS_DIR="${MLLM_MODELS_DIR:-/tmp/mllm_models}"

# SPM (SentencePiece) checkpoint — the path this gate exists for.
SPM_MODEL="${MLLM_SPM_MODEL:-$MODELS_DIR/PaddleOCR-VL-1.8-GGUF.gguf}"
# GPT-2 byte-level checkpoint — guards the other tokenizer family.
GPT2_MODEL="${MLLM_GPT2_MODEL:-$MODELS_DIR/qwen3-0.6b-q8_0.gguf}"
HY_MT3_MODEL="${MLLM_HY_MT3_MODEL:-$MODELS_DIR/hy-mt3-1.8b/Hy-MT3-1.8B-Q8_0.gguf}"

failures=0
cases=0
skipped=0

# normalize_ids <raw> -> "id id id" (whitespace/comma/bracket insensitive).
normalize_ids() {
    printf '%s' "$1" | tr -d '[]' | tr ',' ' ' | tr -s '[:space:]' ' ' |
        sed -e 's/^ //' -e 's/ $//'
}

# check <label> <model_path> <prompt-with-\n-escapes>
check() {
    local label="$1" model="$2" escaped_prompt="$3"

    if [[ ! -f "$model" ]]; then
        echo "SKIP: $label (model not found: $model)"
        skipped=$((skipped + 1))
        return
    fi

    # `printf -v` decodes \n / \t WITHOUT command substitution, which would
    # otherwise strip trailing newlines and turn a newline-only prompt into an
    # empty string (making both tools bail out for unrelated reasons).
    local prompt
    printf -v prompt '%b' "$escaped_prompt"
    cases=$((cases + 1))

    local ours llama
    if ! ours="$("$MLLM_CLI" -m "$model" -p "$prompt" --tokens 2>/dev/null)" ||
        ! llama="$("$LLAMA_TOKENIZE" -m "$model" --ids --no-escape -p "$prompt" 2>/dev/null)"; then
        echo "FAIL: $label (tokenizer exited unsuccessfully)"
        failures=$((failures + 1))
        return
    fi

    ours="$(normalize_ids "$ours")"
    llama="$(normalize_ids "$llama")"

    if [[ -z "$llama" ]]; then
        echo "FAIL: $label (llama-tokenize produced no output)"
        failures=$((failures + 1))
        return
    fi
    if [[ "$ours" == "$llama" ]]; then
        echo "PASS: $label"
    else
        echo "FAIL: $label"
        echo "  prompt: $(printf '%q' "$prompt")"
        echo "  ours  : $ours"
        echo "  llama : $llama"
        failures=$((failures + 1))
    fi
}

echo "=== SentencePiece (PaddleOCR-VL) ==="
# Whitespace handling — the regression this gate was written for.
check "spm bare word" "$SPM_MODEL" "hello"
check "spm leading space" "$SPM_MODEL" " hello"
check "spm trailing space" "$SPM_MODEL" "hello "
check "spm single inner space" "$SPM_MODEL" "a b"
check "spm double space" "$SPM_MODEL" "  a"
check "spm space both sides" "$SPM_MODEL" " a b "
check "spm run of spaces" "$SPM_MODEL" "a    b"
# Real OCR prompt vocabulary.
check "spm ocr task prefix" "$SPM_MODEL" "OCR Recognition:"
check "spm user label" "$SPM_MODEL" "User:"
check "spm user label spaced" "$SPM_MODEL" " User:"
check "spm assistant label" "$SPM_MODEL" "Assistant:"
check "spm assistant spaced" "$SPM_MODEL" " Assistant:"
# Newlines and tabs must NOT be escaped (only ' ' is).
check "spm newline only" "$SPM_MODEL" "\n"
check "spm newline then word" "$SPM_MODEL" "\nAssistant:"
check "spm tab" "$SPM_MODEL" "\t"
check "spm mixed whitespace" "$SPM_MODEL" "a\n b\tc"
# Score-ordered merging / multi-byte / CJK / digits / punctuation.
check "spm long word" "$SPM_MODEL" "Recognition"
check "spm two words" "$SPM_MODEL" "Optical Character Recognition"
check "spm digits" "$SPM_MODEL" "12345"
check "spm digits and space" "$SPM_MODEL" "1 2 3"
check "spm punctuation" "$SPM_MODEL" "Hello, world!"
check "spm cjk" "$SPM_MODEL" "识别文字"
check "spm cjk with spaces" "$SPM_MODEL" "识别 文字"
check "spm mixed scripts" "$SPM_MODEL" "OCR 识别 123"
check "spm emoji" "$SPM_MODEL" "hi 🙂"
# Longer realistic prompt: exercises the priority queue on many candidates.
check "spm paragraph" "$SPM_MODEL" "The quick brown fox jumps over the lazy dog. 1234567890!"
# A long prompt stresses the O(n log n) merge loop (the old implementation was
# O(n^2) per merge and would have been unusably slow here).
check "spm long repeated" "$SPM_MODEL" \
    "aaaa bbbb cccc dddd eeee ffff gggg hhhh iiii jjjj kkkk llll mmmm nnnn oooo pppp qqqq rrrr ssss tttt uuuu vvvv wwww xxxx yyyy zzzz"

echo "=== GPT-2 byte-level (Qwen3) ==="
check "gpt2 bare word" "$GPT2_MODEL" "hello"
check "gpt2 two words" "$GPT2_MODEL" "hello world"
check "gpt2 contraction" "$GPT2_MODEL" "don't we're it's"
check "gpt2 punctuation" "$GPT2_MODEL" "Hello, world!"
check "gpt2 newline" "$GPT2_MODEL" "\n"
check "gpt2 cjk" "$GPT2_MODEL" "识别文字"
check "gpt2 digits" "$GPT2_MODEL" "12345"
check "gpt2 paragraph" "$GPT2_MODEL" "The quick brown fox jumps over the lazy dog."

echo "=== Hunyuan byte-level BPE (Hy-MT3) ==="
if [[ -f "$HY_MT3_MODEL" ]]; then
    check "hy-mt line boundaries" "$HY_MT3_MODEL" '!\r\n?\n'
    check "hy-mt numeric groups" "$HY_MT3_MODEL" ' 2026-12-15 08:45 UTC; 1234567; 42.5%'
    check "hy-mt mixed scripts and combining marks" "$HY_MT3_MODEL" $'こんにちは 世界 café e\u0301 — 안녕 👩🏽‍💻'
    check "hy-mt whitespace and contractions" "$HY_MT3_MODEL" "  don't\twe're\n\n"
    check "hy-mt literal role markers and BOS" "$HY_MT3_MODEL" \
        '<｜hy_begin▁of▁sentence｜><｜hy_User｜>请翻译。<｜hy_Assistant｜>'
else
    if [[ "${MLLM_REQUIRE_HY_MT3:-0}" == 1 ]]; then
        echo "FAIL: Hy-MT3 checkpoint not found: $HY_MT3_MODEL"
        exit 1
    fi
    echo "SKIP: Hy-MT3 checkpoint not found: $HY_MT3_MODEL"
fi

echo "---"
if [[ "$failures" -gt 0 ]]; then
    echo "TOKENIZER PARITY: $failures/$cases failed"
    exit 1
fi
if [[ "$cases" -eq 0 ]]; then
    echo "SKIP: no test cases ran ($skipped skipped for missing models)"
    exit 0
fi
echo "TOKENIZER PARITY: all $cases cases passed ($skipped skipped)"
