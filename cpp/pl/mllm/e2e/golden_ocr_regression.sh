#!/usr/bin/env bash
# Copyright (c) 2026 The Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.

# Real-model regression for the BF16 PaddleOCR-VL 1.6 and 1.8 checkpoints.
# Compare raw stdout with frozen hashes, and verify both OCR models against
# the full source transcripts rendered by gen_doc_images.py. OCR uses the
# chat template and must reach EOS rather than exhausting its token cap.
#
# Perf: timings are parsed from the CLI perf footer and printed as a
# markdown table (append-ready for docs/PERF_BASELINE.md; also written to
# $PERF_MD when that variable points at a file).
#
# Requirements (the test SKIPS with exit 0 when absent):
#   - mllm_cli (arg $1, or ../cli/mllm_cli relative to this script)
#   - Python + Pillow (standalone runs use $PYTHON or python3) and the
#     image generator (arg $2, auto-detected in the repo layout / runfiles;
#     arg $3 supplies the executable, hermetic generator under Bazel)
#   - model file pairs under $MLLM_MODELS_DIR (default /tmp/mllm_models):
#       paddleocr-vl-<version>/PaddleOCR-VL-<version>-GGUF{,-mmproj}.gguf
#     Each available version is tested. Set MLLM_REQUIRE_OCR_MODELS=1 to
#     fail if either checkpoint or another prerequisite is missing.
#
# Usage:
#   bazel test //cpp/pl/mllm/e2e:e2e_golden_ocr --config=release --test_output=all
#   BACKEND=cpu ./golden_ocr_regression.sh <path-to-mllm_cli>

set -uo pipefail

BACKEND="${BACKEND:-metal}"
PYTHON="${PYTHON:-python3}"
GEN_RUNNER="${3:-}"

missing_requirement() {
    if [[ "${MLLM_REQUIRE_OCR_MODELS:-0}" == 1 ]]; then
        echo "FAIL: $*" >&2
        exit 1
    fi
    echo "SKIP: $*"
    exit 0
}

MLLM_CLI="${1:-}"
if [[ -z "$MLLM_CLI" ]]; then
    MLLM_CLI="$(dirname "$0")/../cli/mllm_cli"
fi
if [[ ! -x "$MLLM_CLI" ]]; then
    missing_requirement "mllm_cli not found at $MLLM_CLI"
fi

GEN_SCRIPT="${2:-}"
if [[ -z "$GEN_SCRIPT" ]]; then
    for cand in cpp/pl/mllm/bench/testdata/gen_doc_images.py \
        "$(dirname "$0")/../bench/testdata/gen_doc_images.py"; do
        if [[ -f "$cand" ]]; then
            GEN_SCRIPT="$cand"
            break
        fi
    done
fi
if [[ -z "$GEN_SCRIPT" || ! -f "$GEN_SCRIPT" ]]; then
    missing_requirement "gen_doc_images.py not found"
fi
if [[ -z "$GEN_RUNNER" ]] && ! "$PYTHON" -c "import PIL" 2>/dev/null; then
    missing_requirement "Python + Pillow not available via $PYTHON"
fi

if command -v shasum >/dev/null; then
    SHA256=(shasum -a 256)
elif command -v sha256sum >/dev/null; then
    SHA256=(sha256sum)
else
    missing_requirement "no sha256 tool found"
fi

MODELS_DIR="${MLLM_MODELS_DIR:-/tmp/mllm_models}"
versions=()
for version in 1.6 1.8; do
    prefix="$MODELS_DIR/paddleocr-vl-$version/PaddleOCR-VL-$version-GGUF"
    if [[ -f "$prefix.gguf" && -f "$prefix-mmproj.gguf" ]]; then
        versions+=("$version")
    elif [[ "${MLLM_REQUIRE_OCR_MODELS:-0}" == 1 ]]; then
        missing_requirement "PaddleOCR-VL-$version GGUF weights not found under $MODELS_DIR"
    else
        echo "SKIP: PaddleOCR-VL-$version GGUF weights not found under $MODELS_DIR"
    fi
done
[[ ${#versions[@]} -gt 0 ]] || exit 0

# --- Frozen goldens (greedy, Metal)
#
# Both BF16 checkpoints emit the same raw OCR bytes for these images. These
# hashes were captured before the P*V scheduling and scratch allocation
# optimizations; the independent source transcript check still runs below.
#
# text_short retains the historical CPU exemption for f16/fp32 argmax
# drift (see docs/PERF_BASELINE.md). Other hashes apply to both backends.
#
# text_long was re-frozen on 2026-12-14 after the SentencePiece whitespace fix
# (docs/REVIEW_2026-12-14.md §2.1). The prompt is unchanged but now encodes to
# 93 tokens instead of ~175: previously every space became a <0x20> byte
# token, now it merges into the following word's ▁-prefixed piece.
GOLDEN_TEXT_SHORT="01ba4719c80b6fe911b091a7c05124b64eeece964e09c058ef8f9805daca546b"
GOLDEN_TEXT_LONG="caab559ff1c39f65ee7e8dec9ad78e4decd9a6b43ffb7ffa362f29e3642a00bb"
GOLDEN_OCR_SMALL="7027f904c99e1f49b4d1916dc7c33e06fa319fd0c16f0a19e71a1cec0e1731e7"
GOLDEN_OCR_LARGE="30c87eff310542006a975457619b7ea4e3a81c96b5dff38db1d2271f7bb63a39"

# Expected prompt token counts. These are part of the contract: a tokenizer
# regression (e.g. losing SPM ▁ escaping, or an accidental BOS) changes the
# count even when the greedy continuation happens to hash the same — which is
# exactly what text_short does today (it emits EOS immediately, so its stdout
# hash cannot detect a prompt change on its own).
EXPECT_PROMPT_TOKENS_text_short=4
EXPECT_PROMPT_TOKENS_text_long=93
LONGP="OCR: The quick brown fox jumps over the lazy dog. Invoices total one thousand dollars. Page one of three report two thousand twenty six. Packing list shipper consignee notify party vessel voyage bill of lading number container seal weight measurement. Description of goods harmonized code quantity unit price amount. Terms and conditions apply to all shipments. Payment due within thirty days of invoice date. Late payments accrue interest at one percent per month."

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

if [[ -n "$GEN_RUNNER" ]]; then
    "$GEN_RUNNER" "$WORK" >/dev/null || exit 1
else
    "$PYTHON" "$GEN_SCRIPT" "$WORK" >/dev/null || exit 1
fi

failures=0
cases=0

# run_case <version> <name> <expected_prompt_tokens> <n_tokens> <extra cli args...>
run_case() {
    local version="$1" name="$2" expect="$3" n="$4"
    shift 4
    local model="$MODELS_DIR/paddleocr-vl-$version/PaddleOCR-VL-$version-GGUF.gguf"
    cases=$((cases + 1))
    if ! "$MLLM_CLI" -m "$model" "$@" -n "$n" -t 0 --repeat-penalty 1 \
        --backend "$BACKEND" --ctx 8192 >"$WORK/$name.out" 2>"$WORK/$name.perf"; then
        echo "FAIL: $version $name (cli exited non-zero)"
        cat "$WORK/$name.perf"
        failures=$((failures + 1))
        return 1
    fi

    local ptok gen vision lm decode total ttft toks
    local perf="$WORK/$name.perf"
    ptok=$(awk -F': *' '/^prompt tokens/{print $2}' "$perf")
    gen=$(awk -F': *' '/^generated/{print $2}' "$perf")
    decode=$(awk -F': *' '/^decode ms/{print $2}' "$perf")
    total=$(awk -F': *' '/^total ms/{print $2}' "$perf")
    ttft=$(awk -F': *' '/^ttft ms/{print $2}' "$perf")
    toks=$(awk -F': *' '/^tok\/s/{print $2}' "$perf")
    if [[ "$name" == ocr_* ]]; then
        vision=$(awk -F': *' '/^vision ms/{print $2}' "$perf")
        lm=$(awk -F': *' '/^lm prefill ms/{print $2}' "$perf")
        if [[ -z "$vision" || -z "$lm" ]]; then
            echo "FAIL: $version $name missing vision/LM prefill timing"
            failures=$((failures + 1))
        fi
    else
        vision="-"
        lm=$(awk -F': *' '/^prefill ms/{print $2}' "$perf")
    fi
    PERF_ROWS+=("| $version | $name | $BACKEND | $ptok | $gen | $vision | $lm | $decode | $total | $ttft | $toks |")

    if [[ "$ptok" != "$expect" ]]; then
        echo "FAIL: $version $name has $ptok prompt rows, expected $expect"
        failures=$((failures + 1))
    else
        echo "PASS: $version $name prompt rows ($ptok)"
    fi
    if [[ "$name" == ocr_* ]] && ! [[ "$gen" =~ ^[0-9]+$ && "$gen" -gt 0 && "$gen" -lt "$n" ]]; then
        echo "FAIL: $version $name did not transcribe and stop before the $n-token cap (generated $gen)"
        failures=$((failures + 1))
    fi
}

# check_hash <version> <name> <golden_hash>
check_hash() {
    local version="$1" name="$2" golden="$3"
    local out="$WORK/$name.out" actual
    if ! actual="$("${SHA256[@]}" "$out" | awk '{print $1}')"; then
        echo "FAIL: $version $name could not hash stdout"
        failures=$((failures + 1))
        return
    fi
    local enforce=1
    if [[ "$name" == "text_short" && "$BACKEND" != "metal" ]]; then
        enforce=0
    fi
    if [[ "$actual" != "$golden" ]]; then
        if [[ "$enforce" == "1" ]]; then
            echo "FAIL: $version $name output diverged from golden"
            echo "  expected sha256: $golden"
            echo "  actual   sha256: $actual"
            echo "  actual output (head): $(head -c 200 "$out")"
            failures=$((failures + 1))
        else
            echo "WARN: $version $name diverged from the Metal golden on $BACKEND"
        fi
    else
        echo "PASS: $version $name (golden hash match)"
    fi
}

PERF_ROWS=()

run_ocr() {
    local version="$1" size="$2" prompt_rows="$3" cap="$4" golden="$5"
    local name="ocr_$size" mmproj="$MODELS_DIR/paddleocr-vl-$version/PaddleOCR-VL-$version-GGUF-mmproj.gguf"
    run_case "$version" "$name" "$prompt_rows" "$cap" \
        --mmproj "$mmproj" --chat -p 'OCR:' --image "$WORK/doc_$size.png" || return
    check_hash "$version" "$name" "$golden"

    # Decode the CLI's SentencePiece space marker only; do not drop tokens,
    # lines, control markers, or spurious prefixes to make the output match.
    sed 's/▁/ /g' "$WORK/$name.out" >"$WORK/$name.txt"
    if diff -u "$WORK/doc_$size.txt" "$WORK/$name.txt"; then
        echo "PASS: $version $name full transcript"
    else
        echo "FAIL: $version $name transcript differs from the source text"
        failures=$((failures + 1))
    fi
}

for version in "${versions[@]}"; do
    if [[ "$version" == 1.8 ]]; then
        if run_case "$version" text_short "$EXPECT_PROMPT_TOKENS_text_short" 32 -p 'OCR Recognition:'; then
            check_hash "$version" text_short "$GOLDEN_TEXT_SHORT"
        fi
        if run_case "$version" text_long "$EXPECT_PROMPT_TOKENS_text_long" 32 -p "$LONGP"; then
            check_hash "$version" text_long "$GOLDEN_TEXT_LONG"
        fi
    fi
    # 150 / 864 merged image tokens, plus 13 text and boundary tokens.
    run_ocr "$version" small 163 128 "$GOLDEN_OCR_SMALL"
    run_ocr "$version" large 877 512 "$GOLDEN_OCR_LARGE"
done

echo ""
echo "=== inference perf ($BACKEND, fresh process per case, excludes model loading/image file decode) ==="
print_perf() {
    echo "| model | case | backend | prompt tok | gen tok | vision ms | LM prefill ms | decode ms | total ms | TTFT ms | tok/s |"
    echo "|---|---|---|---|---|---|---|---|---|---|---|"
    for row in "${PERF_ROWS[@]}"; do
        echo "$row"
    done
}
print_perf
if [[ -n "${PERF_MD:-}" ]]; then
    print_perf >>"$PERF_MD"
fi

echo ""
if [[ "$failures" -gt 0 ]]; then
    echo "FAILED: $failures failure(s) across $cases cases"
    exit 1
fi
echo "OK: all $cases cases passed"
