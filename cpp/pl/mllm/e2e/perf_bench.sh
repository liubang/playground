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

# LM prefill / decode throughput benchmark for mllm, used as the acceptance
# gate for the optimizations in docs/REVIEW_2026-12-14.md.
#
# Why a dedicated script instead of reading golden_ocr_regression.sh's perf
# table: that table only covers 4 / 93 / 197 / 869 prompt tokens, and the
# remaining prefill headroom is a function of prompt LENGTH (chunked prefill,
# attention cost, per-chunk syncs). It also runs each case once, which on
# Apple Silicon is +/-15% -- too noisy to attribute a 1.2x win. Here each case
# runs $REPEATS times and we report the MINIMUM (least-interference estimate).
#
# Requirements (SKIPs with exit 0 when absent):
#   - mllm_cli (arg $1, or ../cli/mllm_cli relative to this script)
#   - model at $MLLM_BENCH_MODEL (default: $MLLM_MODELS_DIR/paddleocr-vl-1.8/...)
#
# Usage:
#   bazel test //cpp/pl/mllm/e2e:e2e_perf_bench --config=release \
#       --test_output=all --test_env=MLLM_MODELS_DIR=/path/to/models
#   REPEATS=5 ./perf_bench.sh <path-to-mllm_cli>

set -uo pipefail

MLLM_CLI="${1:-}"
if [[ -z "$MLLM_CLI" ]]; then
    MLLM_CLI="$(dirname "$0")/../cli/mllm_cli"
fi
if [[ ! -x "$MLLM_CLI" ]]; then
    echo "SKIP: mllm_cli not found at $MLLM_CLI"
    exit 0
fi

MODELS_DIR="${MLLM_MODELS_DIR:-/tmp/mllm_models}"
M="${MLLM_BENCH_MODEL:-$MODELS_DIR/paddleocr-vl-1.8/PaddleOCR-VL-1.8-GGUF.gguf}"
if [[ ! -f "$M" ]]; then
    echo "SKIP: model not found at $M"
    exit 0
fi

BACKEND="${BACKEND:-metal}"
REPEATS="${REPEATS:-3}"
GEN_TOKENS="${GEN_TOKENS:-64}"
# Prompt lengths are expressed in repetitions of $UNIT; the reported prompt
# token count comes from the CLI, so the exact length does not matter.
LENGTHS="${LENGTHS:-1 4 16 32 64 96}"
CTX="${CTX:-8192}"

UNIT="The quick brown fox jumps over the lazy dog. Invoices total one thousand dollars. Page one of three report two thousand twenty six."

build_prompt() {
    local reps="$1"
    local out=""
    local i
    for ((i = 0; i < reps; i++)); do
        out+="$UNIT "
    done
    printf '%s' "$out"
}

# measure <reps> -> "prompt_tokens prefill_ms decode_ms tok_per_sec" (best over runs)
measure() {
    local reps="$1"
    local prompt
    prompt="$(build_prompt "$reps")"

    local best_ptok=0 best_prefill="" best_decode="" best_toks=""
    local r
    for ((r = 0; r < REPEATS; r++)); do
        local perf
        perf="$("$MLLM_CLI" -m "$M" -p "$prompt" -n "$GEN_TOKENS" \
            --backend "$BACKEND" --ctx "$CTX" 2>&1 >/dev/null)"
        local ptok prefill decode toks
        ptok=$(awk -F': *' '/^prompt tokens/{print $2}' <<<"$perf")
        prefill=$(awk -F': *' '/^prefill ms/{print $2}' <<<"$perf")
        decode=$(awk -F': *' '/^decode ms/{print $2}' <<<"$perf")
        toks=$(awk -F': *' '/^tok\/s/{print $2}' <<<"$perf")
        if [[ -z "$prefill" || -z "$toks" ]]; then
            return 1
        fi
        best_ptok="$ptok"
        if [[ -z "$best_prefill" ]] || awk "BEGIN{exit !($prefill < $best_prefill)}"; then
            best_prefill="$prefill"
        fi
        if [[ -z "$best_decode" ]] || awk "BEGIN{exit !($decode < $best_decode)}"; then
            best_decode="$decode"
        fi
        if [[ -z "$best_toks" ]] || awk "BEGIN{exit !($toks > $best_toks)}"; then
            best_toks="$toks"
        fi
    done
    printf '%s %s %s %s' "$best_ptok" "$best_prefill" "$best_decode" "$best_toks"
}

echo "=== mllm LM prefill/decode ($BACKEND, best of $REPEATS, gen=$GEN_TOKENS) ==="
echo "| reps | prompt tok | prefill ms | prefill tok/s | decode ms | decode tok/s |"
echo "|---:|---:|---:|---:|---:|---:|"

for reps in $LENGTHS; do
    if ! res="$(measure "$reps")"; then
        echo "| $reps | ERROR | | | | |"
        continue
    fi
    read -r ptok prefill decode toks <<<"$res"
    pps="$(awk "BEGIN{printf \"%.0f\", $ptok / ($prefill / 1000.0)}")"
    echo "| $reps | $ptok | $prefill | $pps | $decode | $toks |"
done

echo ""
echo "Notes:"
echo "  - prefill tok/s = prompt_tokens / prefill_ms (includes embedding + all layers)."
echo "  - decode tok/s is the CLI's own figure (generated / decode_ms)."
echo "  - MIN over $REPEATS runs; absolute numbers drift +/-10% with thermal state."
