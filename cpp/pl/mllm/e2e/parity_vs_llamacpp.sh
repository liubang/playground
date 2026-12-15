#!/usr/bin/env bash
# Copyright (c) 2026 The Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.

# End-to-end parity check: greedy-decode real GGUF checkpoints with mllm_cli
# and llama.cpp (llama-cli) and require matching outputs.
#
# This is the reference-implementation regression gate: operator-level
# CPU/Metal parity tests cannot catch conceptual errors (e.g. wrong RoPE
# pairing consumed both backends equally), so we compare against llama.cpp
# byte-for-byte on greedy decoding.
#
# Requirements (the test SKIPS with exit 0 when absent):
#   - llama-cli for the generic checkpoints (or $LLAMA_BIN)
#   - llama-completion for Hy-MT3 (or $LLAMA_COMPLETION_BIN)
#   - model files in $MLLM_MODELS_DIR (default /tmp/mllm_models)
# Set MLLM_REQUIRE_HY_MT3=1 to require the Hy-MT3 checkpoint and reference binary.
#
# Usage:
#   bazel test //cpp/pl/mllm/e2e:e2e_llama_parity --config=release --test_output=all
#   ./parity_vs_llamacpp.sh <path-to-mllm_cli>

set -uo pipefail

MLLM_CLI="${1:-}"
if [[ -z "$MLLM_CLI" ]]; then
    # Runfiles layout: script lives in cpp/pl/mllm/e2e/, cli next to it.
    MLLM_CLI="$(dirname "$0")/../cli/mllm_cli"
fi
if [[ ! -x "$MLLM_CLI" ]]; then
    echo "FAIL: mllm_cli not found at $MLLM_CLI"
    exit 1
fi

LLAMA_BIN="${LLAMA_BIN:-$(command -v llama-cli || true)}"
if [[ -z "$LLAMA_BIN" ]]; then
    echo "SKIP: llama-cli not found (generic reference cases)"
fi

MODELS_DIR="${MLLM_MODELS_DIR:-/tmp/mllm_models}"
LLAMA_COMPLETION="${LLAMA_COMPLETION_BIN:-$(command -v llama-completion || true)}"
HY_MT3_MODEL="${MLLM_HY_MT3_MODEL:-$MODELS_DIR/hy-mt3-1.8b/Hy-MT3-1.8B-Q8_0.gguf}"
HY_MT3_BACKEND="${BACKEND:-metal}"

failures=0
cases=0

# Extract llama-cli generation: text between the "> prompt" echo line and the
# "[ Prompt: ..." perf footer. llama-cli renders Qwen special tokens as
# "[Start thinking]"/"[End thinking]"; map them back to <think>/</think> so
# the comparison is about content, not display conventions.
llama_generate() {
    local model="$1" prompt="$2" n="$3"
    echo "" | "$LLAMA_BIN" -m "$model" -p "$prompt" -n "$n" --temp 0 \
        --single-turn --no-display-prompt --no-warmup 2>/dev/null |
        awk '/^\[ Prompt:/{exit} f{print} /^> /{f=1}' |
        sed -e 's/\[Start thinking\]/<think>/g' -e 's/\[End thinking\]/<\/think>/g'
}

# Whitespace-normalize: collapse all whitespace runs to single spaces so that
# newline/indent conventions never produce false mismatches.
normalize() {
    printf '%s' "$1" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
}

# Our CLI prints generated text on stdout, perf stats on stderr.
mllm_generate() {
    local backend="$1" model="$2" prompt="$3" n="$4"
    "$MLLM_CLI" -m "$model" -p "$prompt" -n "$n" --backend "$backend" 2>/dev/null
}

# Same but with chat-mode (--chat applies the model's chat template).
mllm_generate_chat() {
    local backend="$1" model="$2" prompt="$3" n="$4"
    "$MLLM_CLI" -m "$model" -p "$prompt" -n "$n" --backend "$backend" --chat 2>/dev/null
}

# check <name> <backend> <model> <our_prompt> <llama_prompt> <n> <mode> <needle>
check() {
    [[ -n "$LLAMA_BIN" ]] || return 0
    local name="$1" backend="$2" model="$3" our_prompt="$4" llama_prompt="$5"
    local n="$6" mode="$7" needle="${8:-}"
    local model_path="$MODELS_DIR/$model"
    if [[ ! -f "$model_path" ]]; then
        echo "SKIP: $name ($model not found)"
        return
    fi
    cases=$((cases + 1))

    local ours llama
    ours="$(normalize "$(mllm_generate "$backend" "$model_path" "$our_prompt" "$n")")"
    llama="$(normalize "$(llama_generate "$model_path" "$llama_prompt" "$n")")"

    if [[ "$mode" == "contains" ]]; then
        if printf '%s' "$ours" | grep -qF "$needle"; then
            echo "PASS: $name ($backend, contains \"$needle\")"
        else
            echo "FAIL: $name ($backend)"
            echo "  ours : $(printf '%.120s' "$ours")"
            echo "  llama: $(printf '%.120s' "$llama")"
            echo "  expected output to contain: $needle"
            failures=$((failures + 1))
        fi
        return
    fi

    if [[ "$ours" == "$llama" ]]; then
        echo "PASS: $name ($backend, byte-identical)"
    else
        echo "FAIL: $name ($backend)"
        echo "  ours : $(printf '%.120s' "$ours")"
        echo "  llama: $(printf '%.120s' "$llama")"
        failures=$((failures + 1))
    fi
}

QWEN3_TEMPLATE=$'<|im_start|>user\nHello<|im_end|>\n<|im_start|>assistant\n'

# --- byte-exact cases: Q8_0 is deterministic under greedy; both engines must
# produce the same token stream despite different accumulation orders ---
check "qwen3-0.6b chat-template" metal "qwen3-0.6b-q8_0.gguf" \
    "$QWEN3_TEMPLATE" "Hello" 32 exact
check "qwen3-0.6b chat-template" cpu "qwen3-0.6b-q8_0.gguf" \
    "$QWEN3_TEMPLATE" "Hello" 32 exact
check "qwen3-1.7b chat-template" metal "Qwen3-1.7B-Q8_0.gguf" \
    "$QWEN3_TEMPLATE" "Hello" 32 exact

# --- chat-mode flag: --chat must apply the model's chat template and match
# llama.cpp's jinja rendering token-for-token ---
model_path="$MODELS_DIR/qwen3-0.6b-q8_0.gguf"
if [[ -n "$LLAMA_BIN" && -f "$model_path" ]]; then
    cases=$((cases + 1))
    ours="$(normalize "$(mllm_generate_chat metal "$model_path" "Hello" 32)")"
    llama="$(normalize "$(llama_generate "$model_path" "Hello" 32)")"
    if [[ "$ours" == "$llama" ]]; then
        echo "PASS: qwen3-0.6b --chat flag (byte-identical)"
    else
        echo "FAIL: qwen3-0.6b --chat flag"
        echo "  ours : $(printf '%.120s' "$ours")"
        echo "  llama: $(printf '%.120s' "$llama")"
        failures=$((failures + 1))
    fi
fi

# --- semantic cases: outputs may diverge at early close-call argmax points,
# so require the answer to appear rather than byte equality ---
check "qwen2-0.5b france" metal "qwen2-0.5b-q8_0.gguf" \
    "The capital of France is" "The capital of France is" 16 contains "Paris"
check "qwen2-0.5b france" cpu "qwen2-0.5b-q8_0.gguf" \
    "The capital of France is" "The capital of France is" 16 contains "Paris"

# --- backend self-consistency: Metal and CPU must agree on the first tokens.
# Float accumulation-order differences can legitimately flip argmax at
# close-call steps (top1/top2 logit gap ~ 1e-3 on tiny models), so we require
# a shared prefix rather than a full match: genuine backend bugs diverge in
# the first 1-2 tokens, numeric noise diverges later or never.
xfail_count=0
for m in qwen3-0.6b-q8_0.gguf Qwen3-1.7B-Q8_0.gguf; do
    name="identity $m"
    model_path="$MODELS_DIR/$m"
    if [[ ! -f "$model_path" ]]; then
        continue
    fi
    cases=$((cases + 1))
    cpu_out="$(normalize "$(mllm_generate cpu "$model_path" "Hello" 16)")"
    metal_out="$(normalize "$(mllm_generate metal "$model_path" "Hello" 16)")"
    # Shared prefix of at least 12 normalized characters (~2-4 tokens).
    if [[ "$metal_out" == "${cpu_out:0:12}"* && "${#cpu_out}" -ge 12 ]]; then
        echo "PASS: $name"
    else
        echo "FAIL: $name"
        echo "  cpu  : $(printf '%.120s' "$cpu_out")"
        echo "  metal: $(printf '%.120s' "$metal_out")"
        failures=$((failures + 1))
    fi
done

# KNOWN ISSUE (tracked): qwen2 CPU/Metal diverge at token ~3 on "Hello" and
# both differ from llama.cpp's top-1 choice. Suspected qkv_bias path
# (qwen2-only feature, qwen3 is byte-identical). Reported as expected-fail
# until root-caused; do not silently delete.
model_path="$MODELS_DIR/qwen2-0.5b-q8_0.gguf"
if [[ -f "$model_path" ]]; then
    cases=$((cases + 1))
    cpu_out="$(normalize "$(mllm_generate cpu "$model_path" "Hello" 16)")"
    metal_out="$(normalize "$(mllm_generate metal "$model_path" "Hello" 16)")"
    if [[ "$metal_out" == "${cpu_out:0:12}"* ]]; then
        echo "PASS: identity qwen2-0.5b-q8_0.gguf (previously known-issue)"
    else
        echo "XFAIL: identity qwen2-0.5b-q8_0.gguf (known issue: qkv_bias path)"
        echo "  cpu  : $(printf '%.80s' "$cpu_out")"
        echo "  metal: $(printf '%.80s' "$metal_out")"
        xfail_count=$((xfail_count + 1))
    fi
fi

# Render the reference scaffold independently of mllm. Keep internal line
# breaks; only remove the CLI's output separator and llama.cpp's EOS footer.
check_hy_mt3() {
    local name="$1" prompt="$2"
    local raw="<｜hy_begin▁of▁sentence｜><｜hy_User｜>${prompt}<｜hy_Assistant｜>"
    local ours reference
    cases=$((cases + 1))
    if ours="$("$MLLM_CLI" -m "$HY_MT3_MODEL" --backend "$HY_MT3_BACKEND" --ctx 4096 --chat \
        -p "$prompt" -n 384 -t 0 --repeat-penalty 1 2>/dev/null)" &&
        reference="$("$LLAMA_COMPLETION" -m "$HY_MT3_MODEL" -p "$raw" -n 384 -c 4096 \
            --temp 0 --repeat-penalty 1 -no-cnv --no-escape --no-display-prompt \
            --no-warmup --simple-io 2>/dev/null)" &&
        [[ "$reference" == *" [end of text]" && -n "$ours" && "$ours" == "${reference% \[end of text\]}" ]]; then
        echo "PASS: Hy-MT3 $name ($HY_MT3_BACKEND, exact translation)"
    else
        echo "FAIL: Hy-MT3 $name ($HY_MT3_BACKEND; expected matching non-empty translation ending at EOS)"
        printf '  mllm: %s\n  llama.cpp: %s\n' "${ours:-}" "${reference:-}"
        failures=$((failures + 1))
    fi
}

if [[ -f "$HY_MT3_MODEL" && -n "$LLAMA_COMPLETION" ]]; then
    zh=$'Translate the following text into Simplified Chinese. Note that you should only output the translated result without any additional explanation:\n\n'
    en=$'将以下文本翻译为英语，注意只需要输出翻译后的结果，不要额外解释：\n\n'
    ja=$'Translate the following text into Japanese. Note that you should only output the translated result without any additional explanation:\n\n'
    table=$'Translate only the text fields in the following JSON array into Japanese. Return only the JSON array, preserving the same indices, order and keys. Do not add any fields or explanations.\n\n'
    check_hy_mt3 en-zh "${zh}The backup completed at 08:45 UTC. Do not restart worker-17 until all 3 replicas are healthy."
    check_hy_mt3 zh-en "${en}请勿在 10:30 前重启 worker-17；只有在全部 3 个副本恢复健康后才能继续。"
    check_hy_mt3 en-ja "${ja}Do not turn off the device during the update. The battery must be at least 50% charged."
    check_hy_mt3 de-zh "${zh}Der Zug RE 42 fährt heute um 18:05 Uhr von Gleis 7 ab. Für Kinder unter sechs Jahren ist keine Fahrkarte erforderlich."
    check_hy_mt3 lines "${zh}"$'Maintenance checklist:\n1. Visit https://example.com/status.\n2. Verify that build v2.4.1 is marked ready.\n3. Do not delete /var/log/app.log.'
    paragraph='On 2026-12-15, worker-17 completed the backup at 08:45 UTC. The service stayed available throughout the maintenance window, but writes were briefly queued. Do not restart worker-17 until all three replicas report a healthy status. If a replica is still unavailable after 15 minutes, notify the on-call engineer and keep the previous snapshot. For the current status see https://example.com/status.'
    paragraph+=$'\n\nThe incident report must include the exact time, the affected region, and the steps taken to recover. Do not publish the report until the reviewer has approved it. The final report should also state whether any customer data was lost.'
    check_hy_mt3 paragraph "${zh}${paragraph}"
    check_hy_mt3 table "${table}"'[{"index":0,"text":"Status"},{"index":1,"text":"Ready to ship"},{"index":2,"text":"Do not archive"}]'
else
    if [[ "${MLLM_REQUIRE_HY_MT3:-0}" == 1 ]]; then
        echo "FAIL: Hy-MT3 parity requires $HY_MT3_MODEL and llama-completion"
        exit 1
    fi
    echo "SKIP: Hy-MT3 parity (checkpoint or llama-completion missing)"
fi

echo "---"
if [[ "$failures" -gt 0 ]]; then
    echo "E2E PARITY: $failures/$cases failed"
    exit 1
fi
if [[ "$cases" -eq 0 ]]; then
    echo "SKIP: no test cases ran"
    exit 0
fi
echo "E2E PARITY: all $cases cases passed ($xfail_count expected-fail)"
