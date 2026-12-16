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

#include "cpp/pl/mllm/tokenizer/tokenizer.h"

#include <algorithm>
#include <array>
#include <climits>
#include <cstdint>
#include <cstring>
#include <memory>
#include <queue>
#include <utility>
#include <vector>

#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>

namespace pl::mllm {

namespace {

// SentencePiece whitespace marker: U+2581 LOWER ONE EIGHTH BLOCK, UTF-8
// encoded. Real SPM vocabs (PaddleOCR-VL, LLaMA) store word pieces with this
// prefix and do NOT contain a literal ASCII space piece — a space that is not
// escaped therefore falls back to the <0x20> byte token, which is a token the
// model never saw in that position during training.
constexpr std::string_view kSpmSpace = "\xe2\x96\x81";

// llama.cpp `llama_escape_whitespace`: every ASCII space becomes U+2581.
// Only ' ' is escaped — tabs and newlines stay raw and end up as byte-fallback
// tokens, matching llama.cpp.
[[nodiscard]] std::string spm_escape_whitespace(std::string_view text) {
    std::string out;
    out.reserve(text.size() + 16);
    for (const char c : text) {
        if (c == ' ') {
            out.append(kSpmSpace);
        } else {
            out.push_back(c);
        }
    }
    return out;
}

// Decode a single token piece into raw UTF-8 bytes, applying llama.cpp-style
// byte fallback: pieces of the form "<0xAB>" map to that single byte.
[[nodiscard]] bool parse_byte_fallback(std::string_view piece, uint8_t& out) {
    // Expected shape: "<0xAB>"
    if (piece.size() != 6 || piece[0] != '<' || piece[1] != '0' || piece[2] != 'x' ||
        piece[5] != '>') {
        return false;
    }
    const auto hex = [](char c) -> int {
        if (c >= '0' && c <= '9')
            return c - '0';
        if (c >= 'a' && c <= 'f')
            return c - 'a' + 10;
        if (c >= 'A' && c <= 'F')
            return c - 'A' + 10;
        return -1;
    };
    const int hi = hex(piece[3]);
    const int lo = hex(piece[4]);
    if (hi < 0 || lo < 0)
        return false;
    out = static_cast<uint8_t>((hi << 4) | lo);
    return true;
}

// UTF-8 to codepoint decoding (for byte fallback re-encoding is not needed; we
// keep raw bytes). Returns codepoint length in bytes.
int utf8_len(unsigned char c) {
    if ((c & 0x80) == 0x00)
        return 1;
    if ((c & 0xE0) == 0xC0)
        return 2;
    if ((c & 0xF0) == 0xE0)
        return 3;
    if ((c & 0xF8) == 0xF0)
        return 4;
    return 1; // invalid; treat as 1 byte
}

// GPT-2 byte-to-unicode table: maps each byte (0..255) to a unicode character
// representation. Bytes 33-126, 161-172, 174-255 map to themselves (printable);
// the remaining bytes are remapped to U+0100+i, where i is the byte's index in
// the sorted list of missing bytes (0-32 -> 256+i, 127-160 -> 289+(b-127),
// 173 -> 323). This is the standard bytes_to_unicode() from the original GPT-2
// implementation. The byte 155 (0x9B) maps to U+0135, not U+019B — the
// naive "256 + byte" mapping is wrong and breaks CJK vocab lookup.
[[nodiscard]] int32_t gpt2_byte_to_codepoint(uint8_t b) noexcept {
    if ((b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255)) {
        return b;
    }
    if (b <= 32) {
        return 256 + b;
    }
    if (b >= 127 && b <= 160) {
        return 289 + (b - 127);
    }
    // b == 173 is the 68th missing byte -> 256 + 67 = 323
    return 323;
}

[[nodiscard]] std::string gpt2_byte_to_unicode(uint8_t b) {
    const int32_t cp = gpt2_byte_to_codepoint(b);
    // Encode as UTF-8.
    if (cp < 0x80) {
        return std::string(1, static_cast<char>(cp));
    }
    if (cp < 0x800) {
        std::string out;
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        return out;
    }
    std::string out;
    out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    return out;
}

// Precompute the full byte->unicode mapping table once.
[[nodiscard]] const std::array<std::string, 256>& gpt2_byte_table() {
    static const std::array<std::string, 256> table = [] {
        std::array<std::string, 256> t;
        for (int i = 0; i < 256; ++i) {
            t[static_cast<size_t>(i)] = gpt2_byte_to_unicode(static_cast<uint8_t>(i));
        }
        return t;
    }();
    return table;
}

// Reverse mapping: unicode codepoint -> byte index. Used during decode to
// convert byte-level unicode pieces back to raw bytes.
[[nodiscard]] int gpt2_unicode_to_byte(int32_t cp) {
    // Self-mapped range: byte == codepoint
    if ((cp >= 33 && cp <= 126) || (cp >= 161 && cp <= 172) || (cp >= 174 && cp <= 255)) {
        return cp;
    }
    // Remapped missing bytes: 0-32 -> 256+b, 127-160 -> 289+(b-127), 173 -> 323.
    if (cp >= 256 && cp <= 288) {
        return cp - 256;
    }
    if (cp >= 289 && cp <= 322) {
        return 127 + (cp - 289);
    }
    if (cp == 323) {
        return 173;
    }
    return -1; // not a byte-level mapping
}

// Decode a UTF-8 codepoint from the beginning of `s`. Returns the codepoint and
// the number of bytes consumed.
[[nodiscard]] std::pair<int32_t, int> decode_utf8_cp(std::string_view s) {
    if (s.empty())
        return {-1, 0};
    const unsigned char c = static_cast<unsigned char>(s[0]);
    if ((c & 0x80) == 0x00) {
        return {static_cast<int32_t>(c), 1};
    }
    if ((c & 0xE0) == 0xC0 && s.size() >= 2) {
        const int32_t cp = ((c & 0x1F) << 6) | (static_cast<unsigned char>(s[1]) & 0x3F);
        return {cp, 2};
    }
    if ((c & 0xF0) == 0xE0 && s.size() >= 3) {
        const int32_t cp = ((c & 0x0F) << 12) | ((static_cast<unsigned char>(s[1]) & 0x3F) << 6) |
                           (static_cast<unsigned char>(s[2]) & 0x3F);
        return {cp, 3};
    }
    if ((c & 0xF8) == 0xF0 && s.size() >= 4) {
        const int32_t cp = ((c & 0x07) << 18) | ((static_cast<unsigned char>(s[1]) & 0x3F) << 12) |
                           ((static_cast<unsigned char>(s[2]) & 0x3F) << 6) |
                           (static_cast<unsigned char>(s[3]) & 0x3F);
        return {cp, 4};
    }
    // Invalid UTF-8; treat the single byte as a codepoint.
    return {static_cast<int32_t>(c), 1};
}

// GPT-2/Qwen2 contraction suffixes: 's|'t|'re|'ve|'m|'ll|'d (case-insensitive),
// returning the piece length including the apostrophe, or 0 if `text[pos..]`
// does not start a contraction. The reference regex binds these tighter than
// the word rules, so "don't" splits as ["don", "'t"] and BPE can consume the
// contraction as one unit (real Qwen vocabs carry "'t"-style pieces with the
// matching merges). Splitting the apostrophe into a punctuation run instead
// tokenizes every contraction differently from llama.cpp/HF.
[[nodiscard]] size_t gpt2_contraction_len(std::string_view text, size_t pos) {
    if (pos >= text.size() || text[pos] != '\'') {
        return 0;
    }
    const size_t rem = text.size() - pos;
    if (rem < 2) {
        return 0;
    }
    const auto lower = [](char c) {
        return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
    };
    const char c1 = lower(text[pos + 1]);
    if (c1 == 's' || c1 == 't' || c1 == 'm' || c1 == 'd') {
        return 2;
    }
    if (rem >= 3) {
        const char c2 = lower(text[pos + 2]);
        if ((c1 == 'r' && c2 == 'e') || (c1 == 'v' && c2 == 'e') || (c1 == 'l' && c2 == 'l')) {
            return 3;
        }
    }
    return 0;
}

// GPT-2 pre-tokenization regex (simplified but correct for common inputs):
// Split text into words by whitespace, keeping the leading space with the word,
// then further split on word boundaries. This is a faithful implementation of
// the GPT-2 / Qwen2 pre-tokenizer used by llama.cpp.
//
// The actual GPT-2 regex is:
//   's|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+
// Since we don't have a regex engine, we implement a simplified version that
// matches the behavior on ASCII and common CJK text: group runs of letters,
// runs of digits, and runs of punctuation, each prefixed by an optional space.
[[nodiscard]] std::vector<std::string> pre_tokenize_gpt2_impl(std::string_view text) {
    std::vector<std::string> pieces;
    size_t i = 0;

    while (i < text.size()) {
        // Contraction suffixes bind tighter than the word rules (and a
        // contraction never carries a leading space — the space belongs to
        // the previous piece), so check before consuming any space.
        if (const size_t clen = gpt2_contraction_len(text, i); clen > 0) {
            pieces.emplace_back(text.substr(i, clen));
            i += clen;
            continue;
        }

        // Consume optional leading space (at most one, per GPT-2 convention).
        bool has_leading_space = false;
        if (i < text.size() && text[i] == ' ') {
            has_leading_space = true;
            ++i;
        }

        if (i >= text.size()) {
            // Trailing space with nothing after it: emit as a piece.
            pieces.emplace_back(" ");
            break;
        }

        const unsigned char c = static_cast<unsigned char>(text[i]);

        // Determine the character class.
        // Letter: a-z, A-Z, and all multi-byte UTF-8 (treat CJK as letters).
        // Digit: 0-9.
        // Other: everything else (punctuation, etc.).
        auto char_class = [](unsigned char ch) -> int {
            if (ch >= '0' && ch <= '9')
                return 1; // digit
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z'))
                return 0; // letter
            if (ch >= 0x80)
                return 0; // multi-byte UTF-8: treat as letter (CJK, etc.)
            if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
                return 2; // whitespace
            return 3;     // punctuation/other
        };

        const int cls = char_class(c);
        if (cls == 2) {
            // Whitespace after optional space: emit a whitespace piece.
            // This handles \s+ runs that aren't captured by leading space.
            size_t start = i - (has_leading_space ? 1 : 0);
            while (i < text.size()) {
                const unsigned char ch = static_cast<unsigned char>(text[i]);
                if (ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r')
                    break;
                ++i;
            }
            pieces.emplace_back(text.substr(start, i - start));
            continue;
        }

        // Consume a run of the same class.
        size_t start = i - (has_leading_space ? 1 : 0);
        if (cls == 0) {
            // Letter run (including multi-byte UTF-8 consumed per-codepoint).
            while (i < text.size()) {
                const unsigned char ch = static_cast<unsigned char>(text[i]);
                if (ch >= 0x80) {
                    // Consume the full multi-byte sequence.
                    int n = utf8_len(ch);
                    if (i + static_cast<size_t>(n) > text.size())
                        n = 1;
                    i += static_cast<size_t>(n);
                } else if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
                    ++i;
                } else {
                    break;
                }
            }
        } else if (cls == 1) {
            // Digit run.
            while (i < text.size() && text[i] >= '0' && text[i] <= '9')
                ++i;
        } else {
            // Punctuation/other run: consume until we hit a letter, digit, or
            // whitespace.
            while (i < text.size()) {
                const unsigned char ch = static_cast<unsigned char>(text[i]);
                if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
                    break;
                if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z'))
                    break;
                if (ch >= '0' && ch <= '9')
                    break;
                if (ch >= 0x80) {
                    // Multi-byte: part of CJK etc. -> belongs to letter class,
                    // so punctuation run stops here.
                    break;
                }
                ++i;
            }
        }

        pieces.emplace_back(text.substr(start, i - start));
    }

    return pieces;
}

// Hy-MT's tokenizer.json applies three isolated splits in this order. Each
// pass preserves both matched and unmatched spans. ByteLevel(use_regex=false)
// then maps the bytes in each span independently before ranked BPE.
Result<std::vector<std::string_view>> pre_tokenize_hunyuan(std::string_view text) {
    using Regex = std::unique_ptr<pcre2_code, decltype(&pcre2_code_free)>;
    static const auto regexes = [] {
        constexpr std::array patterns{
            R"(\p{N}{1,3})",
            R"([\x{4e00}-\x{9fa5}\x{3040}-\x{309f}\x{30a0}-\x{30ff}]+)",
            R"hy([!"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~][A-Za-z]+|[^\r\n\p{L}\p{P}\p{S}]?[\p{L}\p{M}]+| ?[\p{P}\p{S}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+)hy",
        };
        const auto compile = [](const char* pattern) {
            int error = 0;
            PCRE2_SIZE error_offset = 0;
            return Regex(pcre2_compile(reinterpret_cast<PCRE2_SPTR>(pattern),
                                       PCRE2_ZERO_TERMINATED,
                                       PCRE2_UTF | PCRE2_UCP,
                                       &error,
                                       &error_offset,
                                       nullptr),
                         pcre2_code_free);
        };
        return std::array{compile(patterns[0]), compile(patterns[1]), compile(patterns[2])};
    }();
    if (std::ranges::any_of(regexes, [](const auto& re) { return !re; })) {
        return Status::Error(ErrorCode::kInternal, "failed to compile Hunyuan pre-tokenizer");
    }
    // None of the patterns has capturing groups. Match data is local so
    // parallel tokenizations only share the immutable compiled code.
    const std::unique_ptr<pcre2_match_data, decltype(&pcre2_match_data_free)> match(
        pcre2_match_data_create(1, nullptr), pcre2_match_data_free);
    if (!match) {
        return Status::Error(ErrorCode::kInternal, "failed to allocate Hunyuan match data");
    }
    std::vector<std::string_view> pieces{text};
    std::vector<std::string_view> split;
    for (const auto& regex : regexes) {
        split.clear();
        for (const auto part : pieces) {
            size_t cursor = 0;
            uint32_t flags = 0;
            while (cursor < part.size()) {
                const int result = pcre2_match(regex.get(),
                                               reinterpret_cast<PCRE2_SPTR>(part.data()),
                                               part.size(),
                                               cursor,
                                               flags,
                                               match.get(),
                                               nullptr);
                if (result == PCRE2_ERROR_NOMATCH) {
                    split.push_back(part.substr(cursor));
                    break;
                }
                if (result < 0) {
                    return Status::Error(
                        ErrorCode::kInvalidArgument,
                        "Hunyuan pre-tokenizer: invalid input or regex match limit");
                }
                // The first match checks UTF-8 for this whole span; all
                // following offsets are codepoint boundaries from PCRE2.
                flags = PCRE2_NO_UTF_CHECK;
                const PCRE2_SIZE* bounds = pcre2_get_ovector_pointer(match.get());
                if (bounds[0] > cursor) {
                    split.push_back(part.substr(cursor, bounds[0] - cursor));
                }
                split.push_back(part.substr(bounds[0], bounds[1] - bounds[0]));
                cursor = bounds[1];
            }
        }
        pieces.swap(split);
    }
    return pieces;
}

[[nodiscard]] uint64_t merge_key(int32_t left, int32_t right) noexcept {
    return (static_cast<uint64_t>(static_cast<uint32_t>(left)) << 32) |
           static_cast<uint32_t>(right);
}

} // namespace

void Tokenizer::build_bytes_map() {
    byte_to_id_.assign(256, -1);
    for (size_t id = 0; id < tokens_.size(); ++id) {
        uint8_t b = 0;
        if (parse_byte_fallback(tokens_[id], b)) {
            byte_to_id_[b] = static_cast<int32_t>(id);
        }
    }
}

void Tokenizer::load_vocab(const GGUFFile& file, const std::vector<std::string>& tokens) {
    tokens_ = tokens;
    for (size_t id = 0; id < tokens_.size(); ++id) {
        piece_to_id_.emplace(tokens_[id], static_cast<int32_t>(id));
    }

    // BOS / EOS / add_bos from metadata (defaults match llama.cpp).
    if (auto b = file.u32_meta("tokenizer.ggml.bos_token_id"); b.ok()) {
        bos_id_ = static_cast<int32_t>(b.value());
    }
    if (auto e = file.u32_meta("tokenizer.ggml.eos_token_id"); e.ok()) {
        eos_id_ = static_cast<int32_t>(e.value());
    }
    if (auto a = file.bool_meta("tokenizer.ggml.add_bos_token"); a.ok()) {
        add_bos_ = a.value();
    }
    // llama.cpp defaults add_space_prefix to true for SPM vocabs.
    if (auto sp = file.bool_meta("tokenizer.ggml.add_space_prefix"); sp.ok()) {
        add_space_prefix_ = sp.value();
    }

    // Collect special tokens (anything that is not a plain NORMAL piece or a
    // byte-fallback piece). This covers CONTROL (<|im_start|>, <|im_end|>,
    // <|endoftext|>) and USER_DEFINED (Qwen3 <think>, </think>) tokens, which
    // must be matched as whole units during Encode so the BPE pass never
    // splits them. Sorted by text length descending so a greedy longest match
    // is correct. (llama.cpp's `llama_token_is_special` equivalent.)
    if (auto tt = file.i32_array_meta("tokenizer.ggml.token_type"); tt.ok()) {
        const auto& types = tt.value();
        const size_t n = std::min(tokens.size(), types.size());
        for (size_t i = 0; i < n; ++i) {
            // NORMAL=1, BYTE=6 are the only non-special types.
            if (types[i] != 1 && types[i] != 6) {
                special_tokens_.emplace_back(tokens[i], static_cast<int32_t>(i));
            }
        }
        std::sort(special_tokens_.begin(), special_tokens_.end(), [](const auto& a, const auto& b) {
            return a.first.size() > b.first.size();
        });
    }
    build_bytes_map();
}

void Tokenizer::build_rank_table(const std::vector<std::string>& tokens,
                                 std::span<const float> scores) {
    // SPM merge priority is the merged token's OWN score (higher first), which
    // is what llama.cpp's llm_tokenizer_spm compares — so all we need is an
    // id -> rank inversion, not a pair -> rank table. When scores are absent
    // (count mismatch), fall back to token id ordering for stable,
    // deterministic merges.
    const size_t n = tokens.size();
    std::vector<int32_t> rank(n);
    for (size_t i = 0; i < n; ++i) {
        rank[i] = static_cast<int32_t>(i);
    }
    if (scores.size() == n && n > 1) {
        std::stable_sort(rank.begin(), rank.end(), [&](int32_t a, int32_t b) {
            return scores[static_cast<size_t>(a)] > scores[static_cast<size_t>(b)];
        });
    }
    token_rank_.assign(n, 0);
    for (size_t r = 0; r < n; ++r) {
        token_rank_[static_cast<size_t>(rank[r])] = static_cast<int32_t>(r);
    }
}

void Tokenizer::build_gpt2_merge_table(std::span<const std::string> merge_list) {
    // Each "left right" entry's array index is its rank (lower is better).
    gpt2_merges_.reserve(merge_list.size());
    for (int32_t rank = 0; rank < static_cast<int32_t>(merge_list.size()); ++rank) {
        const std::string& m = merge_list[static_cast<size_t>(rank)];
        // Split on the first space: "left right"
        const auto sp = m.find(' ');
        if (sp == std::string::npos || sp == 0 || sp == m.size() - 1) {
            continue; // malformed merge entry; skip
        }
        const std::string left = m.substr(0, sp);
        const std::string right = m.substr(sp + 1);

        const auto lit = piece_to_id_.find(left);
        if (lit == piece_to_id_.end())
            continue;
        const auto rit = piece_to_id_.find(right);
        if (rit == piece_to_id_.end())
            continue;

        // Only store the first (best) rank for a pair.
        gpt2_merges_.try_emplace(merge_key(lit->second, rit->second),
                                 Merge{rank, id_for_piece(left + right)});
    }
}

int32_t Tokenizer::id_for_piece(const std::string& piece) const {
    const auto it = piece_to_id_.find(piece);
    return it == piece_to_id_.end() ? -1 : it->second;
}

size_t Tokenizer::match_special(std::string_view text, size_t pos) const noexcept {
    for (const auto& [piece, id] : special_tokens_) {
        (void)id;
        if (piece.size() <= text.size() - pos && text.compare(pos, piece.size(), piece) == 0) {
            return piece.size();
        }
    }
    return 0;
}

std::vector<std::string> Tokenizer::pre_tokenize_gpt2(std::string_view text) {
    return pre_tokenize_gpt2_impl(text);
}

namespace {

// One live symbol in the merge work list. SPM also tracks the symbol's
// span in the escaped text; byte-level BPE can merge using token IDs alone.
struct BpeNode {
    int32_t id = -1;  // token id; -1 when the codepoint has no byte fallback
    bool live = true; // false once merged into its left neighbour
    int prev = -1;
    int next = -1;
    size_t off = 0;
    size_t len = 0;
    // Bumped every time this node's surface form changes (i.e. on merge).
    // Adjacency alone is NOT enough to validate a queued bigram: when (a,b)
    // merges into a and (b,c) merges into b, the pair (a,b) is still adjacent
    // but now spans "a"+"bc" instead of "a"+"b", so its recorded priority is
    // stale. Tracking generations lets us drop exactly those entries.
    uint32_t gen = 0;
};

// Max-heap entry. llama.cpp orders bigrams by the score of the token their
// concatenation maps to, and breaks ties by preferring the leftmost pair:
//   a < b  <=>  a.score < b.score || (a.score == b.score && a.left > b.left)
// We carry `rank` (0 = best score) instead of the raw score, so "better" means
// "smaller rank" — hence the inverted comparison below.
struct BpeBigram {
    int32_t rank;
    int left;
    int right;
    uint32_t left_gen;
    uint32_t right_gen;
    int32_t merged_id = -1;

    bool operator<(const BpeBigram& other) const {
        if (rank != other.rank) {
            return rank > other.rank;
        }
        return left > other.left;
    }
};

} // namespace

void Tokenizer::spm_tokenize(std::string_view fragment, std::vector<int32_t>& out) const {
    const std::string escaped = spm_escape_whitespace(fragment);

    // --- Seed: one node per UTF-8 codepoint; unknown codepoints fall back to
    // one node per byte (llama.cpp llm_tokenizer_spm_session::tokenize).
    std::vector<BpeNode> nodes;
    nodes.reserve(escaped.size());
    for (size_t i = 0; i < escaped.size();) {
        int n = utf8_len(static_cast<unsigned char>(escaped[i]));
        if (i + static_cast<size_t>(n) > escaped.size()) {
            n = 1; // truncated trailing sequence; treat the lead byte alone
        }
        const int32_t id = id_for_piece(escaped.substr(i, static_cast<size_t>(n)));
        if (id >= 0) {
            BpeNode node;
            node.id = id;
            node.prev = static_cast<int>(nodes.size()) - 1;
            node.off = i;
            node.len = static_cast<size_t>(n);
            nodes.push_back(node);
        } else {
            for (int j = 0; j < n; ++j) {
                const auto b = static_cast<uint8_t>(escaped[i + static_cast<size_t>(j)]);
                BpeNode node;
                node.id = byte_to_id_[b];
                node.prev = static_cast<int>(nodes.size()) - 1;
                node.off = i + static_cast<size_t>(j);
                node.len = 1;
                nodes.push_back(node);
            }
        }
        i += static_cast<size_t>(n);
    }
    for (size_t i = 0; i + 1 < nodes.size(); ++i) {
        nodes[i].next = static_cast<int>(i + 1);
    }

    // --- Merge: repeatedly apply the best-ranked adjacent pair. Entries are
    // invalidated lazily: a popped bigram is stale when either node died, when
    // the right node is no longer the left node's successor, or when either
    // node's surface form changed after the entry was queued.
    std::priority_queue<BpeBigram> queue;
    std::string scratch;

    const auto try_add = [&](int left, int right) {
        if (left < 0 || right < 0) {
            return;
        }
        const BpeNode& ln = nodes[static_cast<size_t>(left)];
        const BpeNode& rn = nodes[static_cast<size_t>(right)];
        if (!ln.live || !rn.live || rn.prev != left) {
            return;
        }
        scratch.assign(escaped, ln.off, ln.len + rn.len);
        const int32_t merged = id_for_piece(scratch);
        if (merged < 0 || static_cast<size_t>(merged) >= token_rank_.size()) {
            return;
        }
        queue.push(
            BpeBigram{token_rank_[static_cast<size_t>(merged)], left, right, ln.gen, rn.gen});
    };

    for (size_t i = 0; i + 1 < nodes.size(); ++i) {
        try_add(static_cast<int>(i), static_cast<int>(i + 1));
    }

    while (!queue.empty()) {
        const BpeBigram bg = queue.top();
        queue.pop();

        BpeNode& ln = nodes[static_cast<size_t>(bg.left)];
        BpeNode& rn = nodes[static_cast<size_t>(bg.right)];
        if (!ln.live || !rn.live || rn.prev != bg.left || ln.gen != bg.left_gen ||
            rn.gen != bg.right_gen) {
            continue; // stale entry
        }
        scratch.assign(escaped, ln.off, ln.len + rn.len);
        const int32_t merged = id_for_piece(scratch);
        if (merged < 0) {
            continue;
        }

        ln.id = merged;
        ln.len += rn.len;
        ln.next = rn.next;
        ++ln.gen;
        if (rn.next >= 0) {
            nodes[static_cast<size_t>(rn.next)].prev = bg.left;
        }
        rn.live = false;

        try_add(ln.prev, bg.left);
        try_add(bg.left, ln.next);
    }

    for (const BpeNode& node : nodes) {
        if (node.live && node.id >= 0) {
            out.push_back(node.id);
        }
    }
}

void Tokenizer::merge_gpt2_ranks(std::string_view piece, std::vector<int32_t>& out) const {
    std::vector<BpeNode> nodes;
    nodes.reserve(piece.size());
    const auto& byte_table = gpt2_byte_table();
    for (size_t i = 0; i < piece.size(); ++i) {
        nodes.push_back(BpeNode{.id = id_for_piece(byte_table[static_cast<uint8_t>(piece[i])]),
                                .prev = static_cast<int>(i) - 1,
                                .next = i + 1 < piece.size() ? static_cast<int>(i + 1) : -1});
    }

    std::priority_queue<BpeBigram> queue;
    const auto offer = [&](int left, int right) {
        if (left < 0 || right < 0) {
            return;
        }
        const auto& a = nodes[static_cast<size_t>(left)];
        const auto& b = nodes[static_cast<size_t>(right)];
        const auto it = gpt2_merges_.find(merge_key(a.id, b.id));
        if (it != gpt2_merges_.end() && it->second.id >= 0) {
            queue.push({it->second.rank, left, right, a.gen, b.gen, it->second.id});
        }
    };
    for (size_t i = 1; i < nodes.size(); ++i) {
        offer(static_cast<int>(i) - 1, static_cast<int>(i));
    }
    while (!queue.empty()) {
        const auto next = queue.top();
        queue.pop();
        auto& a = nodes[static_cast<size_t>(next.left)];
        auto& b = nodes[static_cast<size_t>(next.right)];
        if (!a.live || !b.live || a.next != next.right || a.gen != next.left_gen ||
            b.gen != next.right_gen) {
            continue;
        }
        a.id = next.merged_id;
        a.next = b.next;
        ++a.gen;
        if (b.next >= 0) {
            nodes[static_cast<size_t>(b.next)].prev = next.left;
        }
        b.live = false;
        offer(a.prev, next.left);
        offer(next.left, a.next);
    }
    // Unmapped bytes remain boundaries until now, as in GGUF/llama.cpp (the
    // Hy-MT vocabulary has no standalone carriage-return symbol).
    for (const auto& node : nodes) {
        if (node.live && node.id >= 0) {
            out.push_back(node.id);
        }
    }
}

std::vector<int32_t> Tokenizer::bpe_merge_gpt2(const std::vector<std::string>& pieces) const {
    std::vector<int32_t> out;
    out.reserve(pieces.size() * 2);

    const auto& byte_table = gpt2_byte_table();

    for (const auto& word : pieces) {
        // Step 1: convert raw bytes of the word to the GPT-2 unicode
        // representation. Each byte -> its mapped unicode string. Then
        // concatenate to form the unicode-encoded piece sequence.
        //
        // We also track which token id each initial byte-mapped symbol
        // corresponds to (if it's in the vocab).
        std::vector<int32_t> toks;
        toks.reserve(word.size());

        // First, build the unicode-encoded string and seed the token list
        // with direct piece lookups.
        std::string encoded;
        encoded.reserve(word.size() * 2);
        for (size_t i = 0; i < word.size(); ++i) {
            const uint8_t b = static_cast<uint8_t>(word[i]);
            const std::string& mapped = byte_table[b];
            encoded += mapped;
        }

        // Try to match the longest vocab pieces greedily along the encoded
        // string. This handles the case where a multi-byte unicode piece is
        // directly in the vocab (e.g. CJK characters that are single tokens).
        for (size_t i = 0; i < encoded.size();) {
            bool matched = false;
            // Try longest match first (up to a reasonable limit).
            const size_t max_try = std::min<size_t>(encoded.size() - i, 16);
            for (size_t k = max_try; k >= 1; --k) {
                const std::string sub = encoded.substr(i, k);
                const int32_t id = id_for_piece(sub);
                if (id >= 0) {
                    toks.push_back(id);
                    i += k;
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                // Fall back to single byte-mapped unicode character.
                // Find the single mapped char at position i.
                auto [cp, n] = decode_utf8_cp(std::string_view(encoded).substr(i));
                if (n > 0) {
                    // Try the single char as a piece.
                    const std::string single = encoded.substr(i, static_cast<size_t>(n));
                    const int32_t id = id_for_piece(single);
                    if (id >= 0) {
                        toks.push_back(id);
                    } else {
                        // Unknown: skip this codepoint (shouldn't happen in a
                        // well-formed gpt2 vocab, but be safe).
                        toks.push_back(-1);
                    }
                    i += static_cast<size_t>(n);
                } else {
                    ++i;
                }
            }
        }

        // Step 2: BPE merge pass — repeatedly apply the best (lowest-rank)
        // mergeable pair until no more merges are found.
        bool changed = true;
        while (changed && toks.size() > 1) {
            changed = false;
            int best_rank = INT32_MAX;
            size_t best_pos = 0;
            int32_t merged_id = -1;
            for (size_t p = 0; p + 1 < toks.size(); ++p) {
                if (toks[p] < 0 || toks[p + 1] < 0)
                    continue;
                const auto it = gpt2_merges_.find(merge_key(toks[p], toks[p + 1]));
                if (it != gpt2_merges_.end() && it->second.rank < best_rank) {
                    best_rank = it->second.rank;
                    best_pos = p;
                    merged_id = it->second.id;
                }
            }
            if (merged_id < 0)
                break;
            toks[best_pos] = merged_id;
            toks.erase(toks.begin() + static_cast<ptrdiff_t>(best_pos + 1));
            changed = true;
        }

        // Emit tokens, filtering out any -1 (unmappable) sentinels.
        for (int32_t t : toks) {
            if (t >= 0) {
                out.push_back(t);
            }
        }
    }
    return out;
}

std::string Tokenizer::gpt2_decode_piece(std::string_view piece) {
    // Reverse the GPT-2 byte-level unicode mapping: walk through the piece's
    // codepoints, map each back to a raw byte if possible, and concatenate.
    std::string out;
    out.reserve(piece.size());
    size_t i = 0;
    while (i < piece.size()) {
        auto [cp, n] = decode_utf8_cp(piece.substr(i));
        if (n == 0) {
            ++i;
            continue;
        }
        const int byte = gpt2_unicode_to_byte(cp);
        if (byte >= 0 && byte <= 255) {
            out.push_back(static_cast<char>(static_cast<uint8_t>(byte)));
        } else {
            // Not a byte-level codepoint; emit the raw UTF-8 bytes as-is.
            out.append(piece.substr(i, static_cast<size_t>(n)));
        }
        i += static_cast<size_t>(n);
    }
    return out;
}

Result<std::vector<int32_t>> Tokenizer::Encode(std::string_view text, bool add_bos) const {
    std::vector<int32_t> ids;
    if (add_bos && add_bos_) {
        ids.push_back(bos_id_);
    }

    // llama.cpp prepends a dummy space to the WHOLE raw text — before special
    // token fragmentation — when an SPM vocab asks for it.
    std::string prefixed;
    std::string_view raw = text;
    if (model_type_ == ModelType::kLlama && add_space_prefix_) {
        prefixed.reserve(text.size() + 1);
        prefixed.push_back(' ');
        prefixed.append(text);
        raw = prefixed;
    }

    // First split the text on special tokens (whole-unit matches). Ordinary
    // segments go through the family's tokenizer; special tokens map directly
    // to their vocab id and are never split.
    const auto append_segment = [&](std::string_view seg) -> Status {
        if (hunyuan_pre_) {
            auto pieces = pre_tokenize_hunyuan(seg);
            if (!pieces.ok()) {
                return pieces.status();
            }
            for (const auto piece : pieces.value()) {
                merge_gpt2_ranks(piece, ids);
            }
        } else if (model_type_ == ModelType::kGpt2) {
            const auto body = bpe_merge_gpt2(pre_tokenize_gpt2(seg));
            ids.insert(ids.end(), body.begin(), body.end());
        } else {
            spm_tokenize(seg, ids);
        }
        return {};
    };

    size_t i = 0;
    size_t seg_start = 0;
    while (i < raw.size()) {
        const size_t sp_len = match_special(raw, i);
        if (sp_len > 0) {
            if (i > seg_start) {
                if (auto s = append_segment(raw.substr(seg_start, i - seg_start)); !s.ok()) {
                    return s;
                }
            }
            const int32_t id = id_for_piece(std::string(raw.substr(i, sp_len)));
            if (id >= 0) {
                ids.push_back(id);
            }
            i += sp_len;
            seg_start = i;
        } else {
            ++i;
        }
    }
    if (seg_start < raw.size()) {
        if (auto s = append_segment(raw.substr(seg_start)); !s.ok()) {
            return s;
        }
    }

    if (ids.empty() && !add_bos && !hunyuan_pre_) {
        ids.push_back(eos_id_);
    }
    return ids;
}

int32_t Tokenizer::LookupToken(std::string_view piece) const {
    const auto it = piece_to_id_.find(std::string(piece));
    return it != piece_to_id_.end() ? it->second : -1;
}

Result<std::string> Tokenizer::DecodeOne(int32_t token) const {
    if (token < 0 || token >= static_cast<int32_t>(tokens_.size())) {
        return Status::Error(ErrorCode::kInvalidArgument, "token id out of range");
    }
    const std::string& piece = tokens_[static_cast<size_t>(token)];

    // llama byte-fallback: "<0xAB>" -> single raw byte.
    uint8_t b = 0;
    if (parse_byte_fallback(piece, b)) {
        return std::string(reinterpret_cast<const char*>(&b), 1);
    }

    // GPT-2 byte-level: reverse the unicode mapping.
    if (model_type_ == ModelType::kGpt2) {
        return gpt2_decode_piece(piece);
    }

    // The leading-space marker is a literal ' ' in llama BPE pieces; keep as-is.
    return piece;
}

Result<std::string> Tokenizer::Decode(std::span<const int32_t> tokens) const {
    std::string out;
    for (const int32_t t : tokens) {
        auto p = DecodeOne(t);
        if (!p.ok())
            return p.status();
        out += p.value();
    }
    // llama.cpp strips the first leading space after BOS; leave as-is for tests.
    return out;
}

Result<Tokenizer> Tokenizer::FromGGUF(const GGUFFile& file) {
    Tokenizer tok;
    auto tokens = file.str_array_meta("tokenizer.ggml.tokens");
    if (!tokens.ok()) {
        return Status::Error(ErrorCode::kInvalidFormat, "tokenizer.ggml.tokens missing");
    }
    const auto& vocab = tokens.value();
    tok.load_vocab(file, std::vector<std::string>(vocab.begin(), vocab.end()));

    // Detect tokenizer family: "gpt2" switches to byte-level BPE (Qwen2/Qwen3),
    // everything else falls through to the llama SentencePiece-style path.
    if (auto model = file.string_meta("tokenizer.ggml.model"); model.ok()) {
        if (model.value() == "gpt2") {
            tok.model_type_ = ModelType::kGpt2;
        }
    }

    const auto pre = file.string_meta("tokenizer.ggml.pre");
    tok.hunyuan_pre_ = pre.ok() && pre.value() == "hunyuan-dense";
    if ((file.architecture() == "hunyuan-dense" || tok.hunyuan_pre_) &&
        (tok.model_type_ != ModelType::kGpt2 || !tok.hunyuan_pre_)) {
        return Status::Error(ErrorCode::kUnsupported, "hunyuan-dense requires its GPT-2 tokenizer");
    }
    if (tok.model_type_ == ModelType::kGpt2) {
        auto merges = file.str_array_meta("tokenizer.ggml.merges");
        if (!merges.ok()) {
            merges = file.str_array_meta("tokenizer.ggml.bpe_merges");
        }
        if (merges.ok()) {
            tok.build_gpt2_merge_table(merges.value());
        }
        if (tok.hunyuan_pre_ && tok.gpt2_merges_.empty()) {
            return Status::Error(ErrorCode::kInvalidFormat, "Hunyuan tokenizer has no BPE merges");
        }
    } else {
        // LLaMA path: build the rank table from tokenizer.ggml.scores.
        std::vector<float> scores;
        if (auto s = file.f32_array_meta("tokenizer.ggml.scores"); s.ok()) {
            scores.assign(s.value().begin(), s.value().end());
        }
        tok.build_rank_table(std::vector<std::string>(vocab.begin(), vocab.end()),
                             std::span<const float>(scores));
    }
    return tok;
}

} // namespace pl::mllm
