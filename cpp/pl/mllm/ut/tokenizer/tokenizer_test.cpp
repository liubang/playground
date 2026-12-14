// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/08/29 22:15

#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "cpp/pl/mllm/loader/gguf.h"
#include "cpp/pl/mllm/tokenizer/tokenizer.h"
#include "cpp/pl/mllm/ut/testdata/gguf_writer.h"
#include "gtest/gtest.h"

namespace pl::mllm {
namespace {

namespace td = pl::mllm::testdata;

class TempFile {
public:
    explicit TempFile(std::vector<uint8_t> bytes)
        : path_(std::filesystem::temp_directory_path() / "mllm_tok_test_XXXXXX") {
        std::ofstream out(path_, std::ios::binary);
        out.write(reinterpret_cast<const char*>(bytes.data()),
                  static_cast<std::streamsize>(bytes.size()));
    }
    ~TempFile() { std::filesystem::remove(path_); }
    TempFile(const TempFile&) = delete;
    TempFile& operator=(const TempFile&) = delete;
    [[nodiscard]] std::string path() const { return path_.string(); }

private:
    std::filesystem::path path_;
};

// ---------------------------------------------------------------------------
// GPT-2 byte-level BPE test fixtures
// ---------------------------------------------------------------------------

// Minimal GPT-2 vocab covering "hello world" plus a space byte. Pieces are
// the GPT-2 byte-level unicode representation (printable ASCII maps to
// itself; space is remapped to U+0120 = UTF-8 "\xC4\xA0"). Merges exercise
// both direct vocab lookup ("hello") and the merge path ("world").
td::GgufWriter make_gpt2_writer() {
    td::GgufWriter w("qwen2");
    w.meta_string("tokenizer.ggml.model", "gpt2");

    const std::string sp = "\xC4\xA0"; // GPT-2 byte-level encoding of space

    w.meta_str_array("tokenizer.ggml.tokens",
                     {"h",
                      "e",
                      "l",
                      "o",
                      "he",
                      "ll",
                      "lo",
                      "hello",
                      "w",
                      "r",
                      "d",
                      "wo",
                      "rl",
                      "rld",
                      "world",
                      sp,
                      "<|endoftext|>"});
    w.meta_str_array("tokenizer.ggml.merges",
                     {
                         "h e",   // 0: h(0)+e(1) -> he(4)
                         "l l",   // 1: l(2)+l(2) -> ll(5)
                         "l o",   // 2: l(2)+o(3) -> lo(6)
                         "w o",   // 3: w(8)+o(3) -> wo(11)
                         "r l",   // 4: r(9)+l(2) -> rl(12)
                         "rl d",  // 5: rl(12)+d(10) -> rld(13)
                         "wo rld" // 6: wo(11)+rld(13) -> world(14)
                     });
    w.meta_bool("tokenizer.ggml.add_bos_token", false);
    w.meta_u32("tokenizer.ggml.bos_token_id", 0);
    w.meta_u32("tokenizer.ggml.eos_token_id", 16);

    w.meta_u32("qwen2.context_length", 32);
    w.meta_u32("qwen2.embedding_length", 8);
    w.meta_u32("qwen2.feed_forward_length", 16);
    w.meta_u32("qwen2.block_count", 1);
    w.meta_u32("qwen2.attention.head_count", 2);
    w.meta_u32("qwen2.attention.head_count_kv", 1);
    w.meta_f32("qwen2.attention.layer_norm_rms_epsilon", 1e-5f);

    std::vector<uint8_t> emb(8 * 17 * 4, 0); // [8, 17] ggml order
    w.tensor({"token_embd.weight", {8, 17}, td::GgufType::kF32, emb});

    return w;
}

TEST(TokenizerTest, Gpt2EncodeHello) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // "hello" -> all printable ASCII, encoded as "hello" in byte-level.
    // Longest match should find "hello" (id=7) directly.
    auto ids = tok.value().Encode("hello", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 1u);
    EXPECT_EQ(ids.value()[0], 7);
}

TEST(TokenizerTest, Gpt2EncodeWorld) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // "world" -> byte-level encoded as "world".
    // Longest match: "wo"(11) + "rl"(12) + "d"(10).
    // BPE merge[3]: "w o" -> "wo" (rank 3)
    // BPE merge[4]: "r l" -> "rl" (rank 4)
    // BPE merge[5]: "rl d" -> "rld" (rank 5)
    // BPE merge[6]: "wo rld" -> "world" (rank 6)
    // After merges: should be [14] = "world".
    auto ids = tok.value().Encode("world", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    // After BPE merges, "world" should be a single token (id=14).
    ASSERT_EQ(ids.value().size(), 1u);
    EXPECT_EQ(ids.value()[0], 14);
}

TEST(TokenizerTest, Gpt2EncodeHelloWorld) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // "hello world" -> pre-tokenized as ["hello", " world"]
    // "hello" -> [7] (direct match)
    // " world" -> byte-level encoded as sp + "world"
    //   sp = "\xC4\xA0" (id=15), "world" -> [14] after BPE
    // Result: [7, 15, 14]
    auto ids = tok.value().Encode("hello world", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 7);  // "hello"
    EXPECT_EQ(ids.value()[1], 15); // sp (byte-level space)
    EXPECT_EQ(ids.value()[2], 14); // "world"
}

TEST(TokenizerTest, Gpt2DecodeRoundTrip) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    const std::string input = "hello world";
    auto ids = tok.value().Encode(input, false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    auto decoded = tok.value().Decode(std::span<const int32_t>(ids.value()));
    ASSERT_TRUE(decoded.ok()) << decoded.status().message;
    EXPECT_EQ(decoded.value(), input);
}

TEST(TokenizerTest, Gpt2DecodeSingleToken) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // Token 15 = sp = "\xC4\xA0" -> should decode to " "
    auto s = tok.value().DecodeOne(15);
    ASSERT_TRUE(s.ok()) << s.status().message;
    EXPECT_EQ(s.value(), " ");

    // Token 7 = "hello" -> should decode to "hello"
    s = tok.value().DecodeOne(7);
    ASSERT_TRUE(s.ok()) << s.status().message;
    EXPECT_EQ(s.value(), "hello");
}

TEST(TokenizerTest, Gpt2VocabSize) {
    auto w = make_gpt2_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;
    EXPECT_EQ(tok.value().vocab_size(), 17);
    EXPECT_EQ(tok.value().eos_id(), 16);
}

// Special tokens (CONTROL / USER_DEFINED) must be matched as whole units and
// never split by the BPE pass. This mirrors Qwen3's <think> (USER_DEFINED)
// and <|im_start|> (CONTROL) handling.
td::GgufWriter make_special_tokens_writer() {
    td::GgufWriter w("qwen2");
    w.meta_string("tokenizer.ggml.model", "gpt2");

    const std::string sp = "\xC4\xA0"; // GPT-2 byte-level encoding of space

    w.meta_str_array("tokenizer.ggml.tokens", {"h",
                                               "e",
                                               "l",
                                               "o",
                                               "he",
                                               "ll",
                                               "lo",
                                               "hello",
                                               "w",
                                               "r",
                                               "d",
                                               "wo",
                                               "rl",
                                               "rld",
                                               "world",
                                               sp,
                                               "<|endoftext|>",
                                               "<|im_start|>",
                                               "<|im_end|>",
                                               "<think>",
                                               "</think>"});
    // token types: 1 = NORMAL for all word pieces, 3 = CONTROL for the
    // <|...|> tokens, 4 = USER_DEFINED for <think>/</think> (as in Qwen3).
    w.meta_i32_array("tokenizer.ggml.token_type",
                     {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 3, 3, 3, 4, 4});
    w.meta_str_array("tokenizer.ggml.merges",
                     {"h e", "l l", "l o", "w o", "r l", "rl d", "wo rld"});
    w.meta_bool("tokenizer.ggml.add_bos_token", false);
    w.meta_u32("tokenizer.ggml.bos_token_id", 0);
    w.meta_u32("tokenizer.ggml.eos_token_id", 16);

    w.meta_u32("qwen2.context_length", 32);
    w.meta_u32("qwen2.embedding_length", 8);
    w.meta_u32("qwen2.feed_forward_length", 16);
    w.meta_u32("qwen2.block_count", 1);
    w.meta_u32("qwen2.attention.head_count", 2);
    w.meta_u32("qwen2.attention.head_count_kv", 1);
    w.meta_f32("qwen2.attention.layer_norm_rms_epsilon", 1e-5f);

    std::vector<uint8_t> emb(8 * 21 * 4, 0); // [8, 21] ggml order
    w.tensor({"token_embd.weight", {8, 21}, td::GgufType::kF32, emb});

    return w;
}

TEST(TokenizerTest, Gpt2SpecialTokensNotSplit) {
    auto w = make_special_tokens_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // <think> is USER_DEFINED (id=19): must stay one token, not split into
    // '<'(28) + 'think'(...) + '>'.
    auto ids = tok.value().Encode("hello<think>", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 7);  // "hello"
    EXPECT_EQ(ids.value()[1], 19); // "<think>"

    // <|im_start|> is CONTROL (id=17).
    ids = tok.value().Encode("<|im_start|>hello", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 17); // "<|im_start|>"
    EXPECT_EQ(ids.value()[1], 7);  // "hello"

    // Mixed chat-style template with both kinds of special tokens.
    ids = tok.value().Encode("<|im_start|>hello<|im_end|>", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 17); // "<|im_start|>"
    EXPECT_EQ(ids.value()[1], 7);  // "hello"
    EXPECT_EQ(ids.value()[2], 18); // "<|im_end|>"
}

// ---------------------------------------------------------------------------
// GPT-2 contraction handling ("don't" -> ["don", "'t"])
// ---------------------------------------------------------------------------

// The GPT-2/Qwen2 reference pretokenizer regex binds contractions
// ('s|'t|'re|'ve|'m|'ll|'d, case-insensitive) tighter than the letter run,
// so "don't" yields pieces ["don", "'t"]. Without this the apostrophe starts
// a punctuation run, BPE can never apply the "'"+"t" merge across piece
// boundaries, and real Qwen checkpoints tokenize differently from
// llama.cpp/HF (EXTRA_TOKENS or wrong merges on every contraction).
td::GgufWriter make_gpt2_contraction_writer() {
    td::GgufWriter w("qwen2");
    w.meta_string("tokenizer.ggml.model", "gpt2");

    const std::string sp = "\xC4\xA0";
    //                    0      1    2    3     4     5      6     7     8    9    10
    w.meta_str_array("tokenizer.ggml.tokens",
                     {"don", "'", "t", "'t", "we", "'re", "it", "'s", "r", sp, "<|endoftext|>"});
    w.meta_str_array("tokenizer.ggml.merges", {"' t"});
    w.meta_bool("tokenizer.ggml.add_bos_token", false);
    w.meta_u32("tokenizer.ggml.bos_token_id", 0);
    w.meta_u32("tokenizer.ggml.eos_token_id", 10);

    w.meta_u32("qwen2.context_length", 32);
    w.meta_u32("qwen2.embedding_length", 8);
    w.meta_u32("qwen2.feed_forward_length", 16);
    w.meta_u32("qwen2.block_count", 1);
    w.meta_u32("qwen2.attention.head_count", 2);
    w.meta_u32("qwen2.attention.head_count_kv", 1);
    w.meta_f32("qwen2.attention.layer_norm_rms_epsilon", 1e-5f);

    std::vector<uint8_t> emb(8 * 11 * 4, 0); // [8, 11] ggml order
    w.tensor({"token_embd.weight", {8, 11}, td::GgufType::kF32, emb});

    return w;
}

TEST(TokenizerTest, Gpt2ContractionDont) {
    auto w = make_gpt2_contraction_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    // "don't" -> ["don", "'t"]: the contraction is one BPE piece.
    auto ids = tok.value().Encode("don't", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 0); // "don"
    EXPECT_EQ(ids.value()[1], 3); // "'t"

    // Multi-letter and uppercase contractions behave the same.
    ids = tok.value().Encode("we're", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 4); // "we"
    EXPECT_EQ(ids.value()[1], 5); // "'re"

    // An apostrophe NOT starting a known contraction stays a punctuation run.
    ids = tok.value().Encode("don'r", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 0); // "don"
    EXPECT_EQ(ids.value()[1], 1); // "'"
    EXPECT_EQ(ids.value()[2], 8); // "r"

    // Leading space still belongs to the preceding word piece, the
    // contraction piece has no space (" don't" -> [" don", "'t"]).
    ids = tok.value().Encode(" don't", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 9); // sp (byte-level space)
    EXPECT_EQ(ids.value()[1], 0); // "don"
    EXPECT_EQ(ids.value()[2], 3); // "'t"
}

TEST(TokenizerTest, Gpt2ContractionRoundTrip) {
    auto w = make_gpt2_contraction_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    const std::string input = "don't we're don't";
    auto ids = tok.value().Encode(input, false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    auto decoded = tok.value().Decode(std::span<const int32_t>(ids.value()));
    ASSERT_TRUE(decoded.ok()) << decoded.status().message;
    EXPECT_EQ(decoded.value(), input);
}

// ---------------------------------------------------------------------------
// SentencePiece (tokenizer.ggml.model == "llama") test fixtures
// ---------------------------------------------------------------------------

// U+2581 LOWER ONE EIGHTH BLOCK — the SentencePiece whitespace marker.
constexpr const char* kSpm = "\xe2\x96\x81";

// A realistic SPM vocab: word pieces carry the U+2581 marker and there is NO
// literal ASCII space piece, so an unescaped space would degrade to the
// <0x20> byte token. Scores are higher-is-better (llama.cpp convention).
//
//   0: "<s>"      BOS
//   1: "</s>"     EOS
//   2: "a"
//   3: "b"
//   4: "c"
//   5: "ab"       score 5
//   6: "bc"       score 10  <- best; deliberately beats the leftmost "ab"
//   7: "▁"        (U+2581)
//   8: "▁a"       score 3
//   9: "▁ab"      score 4
//  10: "▁b"       score 2
//  11: "<0x0A>"   newline byte fallback
//  12: "<0x20>"   space byte fallback (must NEVER be produced from a real space)
//  13: "<0xC3>"   byte fallback (lead byte of U+00E9)
//  14: "<0xA9>"   byte fallback (continuation byte of U+00E9)
//  15: "<|sep|>"  CONTROL special token
//
// There is deliberately no "abc" piece: it keeps the score-order test below
// discriminating (the merge must stop at ["a", "bc"]).
td::GgufWriter make_spm_writer(bool add_space_prefix) {
    td::GgufWriter w("llama");
    // No tokenizer.ggml.model -> defaults to the SPM (kLlama) path.
    w.meta_str_array("tokenizer.ggml.tokens",
                     {"<s>",
                      "</s>",
                      "a",
                      "b",
                      "c",
                      "ab",
                      "bc",
                      kSpm,
                      std::string(kSpm) + "a",
                      std::string(kSpm) + "ab",
                      std::string(kSpm) + "b",
                      "<0x0A>",
                      "<0x20>",
                      "<0xC3>",
                      "<0xA9>",
                      "<|sep|>"});
    w.meta_f32_array("tokenizer.ggml.scores",
                     {0.0f,   // <s>
                      0.0f,   // </s>
                      -5.0f,  // a
                      -5.0f,  // b
                      -5.0f,  // c
                      5.0f,   // ab
                      10.0f,  // bc   <- best
                      -8.0f,  // ▁
                      3.0f,   // ▁a
                      4.0f,   // ▁ab
                      2.0f,   // ▁b
                      0.0f,   // <0x0A>
                      0.0f,   // <0x20>
                      0.0f,   // <0xC3>
                      0.0f,   // <0xA9>
                      0.0f}); // <|sep|>
    w.meta_i32_array("tokenizer.ggml.token_type", {3, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 6, 6, 6, 6, 3});
    w.meta_bool("tokenizer.ggml.add_bos_token", false);
    w.meta_bool("tokenizer.ggml.add_space_prefix", add_space_prefix);
    w.meta_u32("tokenizer.ggml.bos_token_id", 0);
    w.meta_u32("tokenizer.ggml.eos_token_id", 1);

    w.meta_u32("llama.context_length", 32);
    w.meta_u32("llama.embedding_length", 8);
    w.meta_u32("llama.feed_forward_length", 16);
    w.meta_u32("llama.block_count", 1);
    w.meta_u32("llama.attention.head_count", 2);
    w.meta_u32("llama.attention.head_count_kv", 1);
    w.meta_f32("llama.attention.layer_norm_rms_epsilon", 1e-5f);

    std::vector<uint8_t> emb(8 * 16 * 4, 0); // [8, 16] ggml order
    w.tensor({"token_embd.weight", {8, 16}, td::GgufType::kF32, emb});

    return w;
}

Tokenizer load_spm(bool add_space_prefix) {
    auto w = make_spm_writer(add_space_prefix);
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    EXPECT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    EXPECT_TRUE(tok.ok()) << tok.status().message;
    return std::move(tok).value();
}

// The core regression: an ASCII space must become U+2581 and merge with the
// following word, never degrade to the <0x20> byte-fallback token. Verified
// against llama-tokenize on the real PaddleOCR-VL GGUF, where
// "OCR Recognition:" yields [O, CR, ▁Recognition, :] (4 tokens).
TEST(TokenizerTest, SpmEscapesSpaceIntoMarker) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto ids = tok.Encode("a b", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    // "a▁b": "▁b"(10) wins because "a▁b" is not a vocab piece.
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 2);  // "a"
    EXPECT_EQ(ids.value()[1], 10); // "▁b"
}

TEST(TokenizerTest, SpmNeverEmitsSpaceByteFallback) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    for (const char* input : {"a b", " ab", "ab ", "  a", "a  b"}) {
        auto ids = tok.Encode(input, false);
        ASSERT_TRUE(ids.ok()) << ids.status().message;
        for (const int32_t id : ids.value()) {
            EXPECT_NE(id, 12) << "input " << input << " produced <0x20>";
        }
    }
}

// A leading space merges with the following word into a single ▁-prefixed
// piece — the behaviour the old whitespace pre-tokenizer made impossible.
TEST(TokenizerTest, SpmSpaceMergesWithFollowingWord) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto ids = tok.Encode(" ab", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 1u);
    EXPECT_EQ(ids.value()[0], 9); // "▁ab"
}

// Only ' ' is escaped. Newlines stay raw and become byte-fallback tokens,
// exactly as llama.cpp does (llama-tokenize: "\n" -> [<0x0A>]).
TEST(TokenizerTest, SpmDoesNotEscapeNewline) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto ids = tok.Encode("\n", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 1u);
    EXPECT_EQ(ids.value()[0], 11); // "<0x0A>"

    // A newline does not contribute a ▁ to the following word.
    ids = tok.Encode("\nab", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 11); // "<0x0A>"
    EXPECT_EQ(ids.value()[1], 5);  // "ab"
}

// Merges are ordered by the score of the token the pair produces, NOT by
// position. For "abc" the leftmost pair ("a","b") scores 5 while the right
// pair ("b","c") scores 10, so SPM must merge "bc" first and yield
// ["a", "bc"] — a leftmost-first implementation would yield ["ab", "c"].
TEST(TokenizerTest, SpmMergesByScoreNotPosition) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto ids = tok.Encode("abc", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 2); // "a"
    EXPECT_EQ(ids.value()[1], 6); // "bc"
}

TEST(TokenizerTest, SpmByteFallbackForUnknownCodepoint) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    // U+00E9 ("é") has no vocab piece, so it must degrade to one byte-fallback
    // token per byte rather than being dropped or merged into a neighbour.
    auto ids = tok.Encode("\xc3\xa9", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 13); // "<0xC3>"
    EXPECT_EQ(ids.value()[1], 14); // "<0xA9>"
}

// add_space_prefix prepends a dummy space to the WHOLE raw text, before
// special-token fragmentation (llama.cpp behaviour).
TEST(TokenizerTest, SpmAddSpacePrefix) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/true);
    auto ids = tok.Encode("ab", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 1u);
    EXPECT_EQ(ids.value()[0], 9); // "▁ab"

    // With a leading special token the dummy space still lands at the very
    // front, as its own raw fragment.
    ids = tok.Encode("<|sep|>ab", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 7);  // "▁"  (dummy prefix space)
    EXPECT_EQ(ids.value()[1], 15); // "<|sep|>"
    EXPECT_EQ(ids.value()[2], 5);  // "ab"
}

TEST(TokenizerTest, SpmSpecialTokensNotSplit) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto ids = tok.Encode("ab<|sep|>ab", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 3u);
    EXPECT_EQ(ids.value()[0], 5);  // "ab"
    EXPECT_EQ(ids.value()[1], 15); // "<|sep|>"
    EXPECT_EQ(ids.value()[2], 5);  // "ab"
}

TEST(TokenizerTest, SpmVocabSize) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    EXPECT_EQ(tok.vocab_size(), 16);
    EXPECT_EQ(tok.bos_id(), 0);
    EXPECT_EQ(tok.eos_id(), 1);
}

TEST(TokenizerTest, SpmDecodeByteFallback) {
    const Tokenizer tok = load_spm(/*add_space_prefix=*/false);
    auto s = tok.DecodeOne(11);
    ASSERT_TRUE(s.ok()) << s.status().message;
    EXPECT_EQ(s.value(), std::string(1, '\n'));
}

// ---------------------------------------------------------------------------
// Stale-bigram invalidation regression
// ---------------------------------------------------------------------------

// A vocab shaped so that the ▁-chain and the letter-chain compete, and where
// the letter-chain merge wins. This reproduces a real bug found against
// llama.cpp on PaddleOCR-VL (" iiii" must tokenize to [▁i, iii], not
// [▁iii, i]):
//
//   "▁iiii" seeds as [▁][i][i][i][i]. The best pair is (▁,i) -> "▁i", giving
//   [▁i][i][i][i] and queuing (▁i,i) -> "▁ii". Next the best pair is (i,i) ->
//   "ii", giving [▁i][ii][i]. At this point the queued (▁i,i) entry is STALE:
//   its two nodes are still adjacent and alive, but the right node now spans
//   "ii" instead of "i", so the entry's recorded priority (score of "▁ii")
//   belongs to a pair that no longer exists. An adjacency-only validity check
//   lets that stale entry outrank the real (ii,i) -> "iii" pair and produces
//   [▁iii, i]. Generation counters on the nodes drop it correctly.
//
//   0: "<s>"    1: "</s>"    2: "i"      3: "ii"     4: "iii"
//   5: "▁"      6: "▁i"      7: "▁ii"    8: "▁iii"
//   9: "<0x0A>" 10: "<0x20>"
//
// Scores, best first: ▁i(10) > ii(6) > ▁ii(5) > iii(4) > ▁iii(3) > i(2) > ▁(1).
// The ordering "ii" > "▁ii" is what forces the letter chain to merge second;
// the ordering "▁ii" > "iii" is what makes the stale entry dangerous.
td::GgufWriter make_spm_stale_writer() {
    td::GgufWriter w("llama");
    w.meta_str_array("tokenizer.ggml.tokens",
                     {"<s>",
                      "</s>",
                      "i",
                      "ii",
                      "iii",
                      kSpm,
                      std::string(kSpm) + "i",
                      std::string(kSpm) + "ii",
                      std::string(kSpm) + "iii",
                      "<0x0A>",
                      "<0x20>"});
    w.meta_f32_array("tokenizer.ggml.scores",
                     {0.0f,   // <s>
                      0.0f,   // </s>
                      2.0f,   // i
                      6.0f,   // ii    <- beats ▁ii, so the letter chain merges 2nd
                      4.0f,   // iii   <- the merge that must win in the end
                      1.0f,   // ▁
                      10.0f,  // ▁i    <- best
                      5.0f,   // ▁ii   <- stale entry's priority; beats iii
                      3.0f,   // ▁iii
                      0.0f,   // <0x0A>
                      0.0f}); // <0x20>
    w.meta_i32_array("tokenizer.ggml.token_type", {3, 3, 1, 1, 1, 1, 1, 1, 1, 6, 6});
    w.meta_bool("tokenizer.ggml.add_bos_token", false);
    w.meta_bool("tokenizer.ggml.add_space_prefix", false);
    w.meta_u32("tokenizer.ggml.bos_token_id", 0);
    w.meta_u32("tokenizer.ggml.eos_token_id", 1);

    w.meta_u32("llama.context_length", 32);
    w.meta_u32("llama.embedding_length", 8);
    w.meta_u32("llama.feed_forward_length", 16);
    w.meta_u32("llama.block_count", 1);
    w.meta_u32("llama.attention.head_count", 2);
    w.meta_u32("llama.attention.head_count_kv", 1);
    w.meta_f32("llama.attention.layer_norm_rms_epsilon", 1e-5f);

    std::vector<uint8_t> emb(8 * 11 * 4, 0); // [8, 11] ggml order
    w.tensor({"token_embd.weight", {8, 11}, td::GgufType::kF32, emb});

    return w;
}

TEST(TokenizerTest, SpmDropsStaleBigramAfterNeighbourMerge) {
    auto w = make_spm_stale_writer();
    TempFile tmp(w.build(32));
    auto file = GGUFFile::Open(tmp.path());
    ASSERT_TRUE(file.ok()) << file.status().message;
    auto tok = Tokenizer::FromGGUF(*file.value());
    ASSERT_TRUE(tok.ok()) << tok.status().message;

    auto ids = tok.value().Encode(" iiii", false);
    ASSERT_TRUE(ids.ok()) << ids.status().message;
    ASSERT_EQ(ids.value().size(), 2u);
    EXPECT_EQ(ids.value()[0], 6); // "▁i"
    EXPECT_EQ(ids.value()[1], 4); // "iii"
}

} // namespace
} // namespace pl::mllm
