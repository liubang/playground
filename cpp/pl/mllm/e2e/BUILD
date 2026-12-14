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

load("@rules_shell//shell:sh_test.bzl", "sh_test")

# End-to-end parity test against llama.cpp on real GGUF checkpoints.
# Tagged "manual": requires llama-cli in PATH and models in /tmp/mllm_models;
# excluded from the default test suite and CI on purpose. Run explicitly:
#   bazel test //cpp/pl/mllm/e2e:e2e_llama_parity --config=release --test_output=all
sh_test(
    name = "e2e_llama_parity",
    srcs = ["parity_vs_llamacpp.sh"],
    args = ["$(rootpath //cpp/pl/mllm/cli:mllm_cli)"],
    data = ["//cpp/pl/mllm/cli:mllm_cli"],
    tags = ["manual"],
)

# Token-id parity against llama.cpp's tokenizer on real GGUF checkpoints.
# This is the gate that catches tokenizer-level semantic bugs (e.g. missing
# SentencePiece whitespace escaping) which neither golden-output hashes nor
# generation parity can see. Tagged "manual": requires llama-tokenize in PATH
# and the GGUF weights.
#   bazel test //cpp/pl/mllm/e2e:e2e_tokenizer_parity --config=release \
#       --test_output=all --test_env=MLLM_MODELS_DIR=/path/to/models
sh_test(
    name = "e2e_tokenizer_parity",
    srcs = ["tokenizer_parity.sh"],
    args = ["$(rootpath //cpp/pl/mllm/cli:mllm_cli)"],
    data = ["//cpp/pl/mllm/cli:mllm_cli"],
    tags = ["manual"],
)

# LM prefill / decode throughput benchmark. Acceptance gate for the perf work
# in docs/REVIEW_2026-12-14.md: reports best-of-N at several prompt lengths so
# a 1.2x change is attributable rather than lost in +/-15% run-to-run noise.
# Tagged "manual": requires the GGUF weights.
#   bazel test //cpp/pl/mllm/e2e:e2e_perf_bench --config=release \
#       --test_output=all --test_env=MLLM_MODELS_DIR=/path/to/models
sh_test(
    name = "e2e_perf_bench",
    srcs = ["perf_bench.sh"],
    args = ["$(rootpath //cpp/pl/mllm/cli:mllm_cli)"],
    data = ["//cpp/pl/mllm/cli:mllm_cli"],
    tags = ["manual"],
)

# Real-model golden regression (PaddleOCR-VL LM + mmproj): frozen stdout
# hashes plus known-image-text assertions, with perf timings printed as a
# markdown table. Tagged "manual": requires the GGUF weights (see the
# script header); excluded from the default test suite and CI on purpose.
#   bazel test //cpp/pl/mllm/e2e:e2e_golden_ocr --config=release --test_output=all
sh_test(
    name = "e2e_golden_ocr",
    srcs = ["golden_ocr_regression.sh"],
    args = [
        "$(rootpath //cpp/pl/mllm/cli:mllm_cli)",
        "$(rootpath //cpp/pl/mllm/bench:testdata/gen_doc_images.py)",
        "$(rootpath //cpp/pl/mllm/bench:gen_doc_images)",
    ],
    data = [
        "//cpp/pl/mllm/bench:gen_doc_images",
        "//cpp/pl/mllm/bench:testdata/gen_doc_images.py",
        "//cpp/pl/mllm/cli:mllm_cli",
    ],
    tags = ["manual"],
)
