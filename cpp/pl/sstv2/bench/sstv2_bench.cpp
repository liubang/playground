// Copyright (c) 2027 The Authors. All rights reserved.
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

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <numeric>
#include <random>
#include <string>
#include <thread>
#include <vector>

#include "cpp/pl/sstv2/block_cache.h"
#include "cpp/pl/sstv2/bloom_filter.h"
#include "cpp/pl/sstv2/encoding.h"
#include "cpp/pl/sstv2/file_system.h"
#include "cpp/pl/sstv2/pattern.h"
#include "cpp/pl/sstv2/prefix_compress.h"
#include "cpp/pl/sstv2/reader.h"
#include "cpp/pl/sstv2/writer.h"

namespace pl::sstv2::bench {

namespace {

using Clock = std::chrono::steady_clock;

double elapsedSec(Clock::time_point start, Clock::time_point end) {
    return std::chrono::duration<double>(end - start).count();
}

double elapsedMs(Clock::time_point start, Clock::time_point end) {
    return std::chrono::duration<double, std::milli>(end - start).count();
}

struct LatencyStats {
    double mean_ns{0.0};
    double p50_ns{0.0};
    double p95_ns{0.0};
    double p99_ns{0.0};
    double max_ns{0.0};
};

LatencyStats computeLatency(std::vector<double>& samples_ns) {
    LatencyStats s;
    if (samples_ns.empty()) {
        return s;
    }
    std::sort(samples_ns.begin(), samples_ns.end());
    double sum = std::accumulate(samples_ns.begin(), samples_ns.end(), 0.0);
    s.mean_ns = sum / static_cast<double>(samples_ns.size());
    auto pct = [&](double p) -> double {
        size_t idx = static_cast<size_t>(p * static_cast<double>(samples_ns.size() - 1));
        return samples_ns[idx];
    };
    s.p50_ns = pct(0.50);
    s.p95_ns = pct(0.95);
    s.p99_ns = pct(0.99);
    s.max_ns = samples_ns.back();
    return s;
}

std::string formatBytes(uint64_t bytes) {
    char buf[64];
    if (bytes >= (1ULL << 20)) {
        std::snprintf(buf, sizeof(buf), "%.2f MiB", static_cast<double>(bytes) / (1024.0 * 1024.0));
    } else if (bytes >= (1ULL << 10)) {
        std::snprintf(buf, sizeof(buf), "%.2f KiB", static_cast<double>(bytes) / 1024.0);
    } else {
        std::snprintf(buf, sizeof(buf), "%llu B", static_cast<unsigned long long>(bytes));
    }
    return buf;
}

// Micro-benchmark 1: Encoding primitives (BitPack, Varint64, CRC64)
void runEncodingMicroBench() {
    std::printf("\n[1] Micro-Benchmark: Encoding Primitives\n");

    // CRC-64-ECMA throughput on 16 MiB buffer
    {
        const size_t buf_size = 16 * 1024 * 1024;
        std::string payload(buf_size, '\0');
        for (size_t i = 0; i < buf_size; ++i) {
            payload[i] = static_cast<char>((i * 131U + 17U) & 0xFFU);
        }
        const int iters = 8;
        volatile uint64_t sink = 0;
        auto t0 = Clock::now();
        for (int i = 0; i < iters; ++i) {
            sink = sink ^ crc64(payload.data(), payload.size());
        }
        auto t1 = Clock::now();
        const double sec = elapsedSec(t0, t1);
        const double gbps =
            (static_cast<double>(buf_size) * iters) / sec / (1024.0 * 1024.0 * 1024.0);
        std::printf("  CRC-64-ECMA (16 MiB x %d):   %6.2f ms | %6.2f GiB/s (sink=%llx)\n",
                    iters,
                    elapsedMs(t0, t1),
                    gbps,
                    static_cast<unsigned long long>(sink & 0xFFFFU));
    }

    // Varint64 encode & decode 1,000,000 integers
    {
        const size_t n = 1000000;
        std::vector<uint64_t> vals(n);
        std::mt19937_64 rng(42);
        for (size_t i = 0; i < n; ++i) {
            vals[i] = (i % 5 == 0) ? (rng() & 0x3FFFULL) : (i % 120);
        }
        std::string buf;
        buf.reserve(n * 3);
        auto t0 = Clock::now();
        for (uint64_t v : vals) {
            appendVarint64(&buf, v);
        }
        auto t1 = Clock::now();

        const auto* raw = reinterpret_cast<const uint8_t*>(buf.data());
        size_t pos = 0;
        uint64_t sum = 0;
        auto t2 = Clock::now();
        for (size_t i = 0; i < n; ++i) {
            auto r = decodeVarint64At(raw, buf.size(), &pos);
            sum += r.value();
        }
        auto t3 = Clock::now();
        volatile uint64_t sink = sum;
        (void)sink;
        std::printf(
            "  Varint64 (1M vals):          encode %6.1f M/s | decode %6.1f M/s | avg %.2f B/val\n",
            static_cast<double>(n) / elapsedSec(t0, t1) / 1e6,
            static_cast<double>(n) / elapsedSec(t2, t3) / 1e6,
            static_cast<double>(buf.size()) / static_cast<double>(n));
    }

    // BitPack write & random read (11-bit values, 1M items)
    {
        const size_t n = 1000000;
        const uint8_t bw = 11;
        BitPackWriter w(bw, n);
        auto t0 = Clock::now();
        for (size_t i = 0; i < n; ++i) {
            w.append(i & ((1ULL << bw) - 1ULL));
        }
        auto t1 = Clock::now();

        const auto& bytes = w.bytes();
        uint64_t sum = 0;
        auto t2 = Clock::now();
        for (size_t i = 0; i < n; ++i) {
            const size_t idx = (i * 2654435761ULL) % n;
            sum += readBitPacked(bytes.data(), bytes.size(), bw, idx);
        }
        auto t3 = Clock::now();
        volatile uint64_t sink = sum;
        (void)sink;
        std::printf(
            "  BitPack 11-bit (1M vals):    write  %6.1f M/s | rand_read %6.1f M/s (%.2f ns/op)\n",
            static_cast<double>(n) / elapsedSec(t0, t1) / 1e6,
            static_cast<double>(n) / elapsedSec(t2, t3) / 1e6,
            elapsedSec(t2, t3) * 1e9 / static_cast<double>(n));

        std::vector<uint64_t> batch_out(n);
        auto t4 = Clock::now();
        readBitPackedBatch(bytes.data(), bytes.size(), bw, n, batch_out.data());
        auto t5 = Clock::now();
        volatile uint64_t bsum = batch_out.back();
        (void)bsum;
        std::printf("  BitPack 11-bit batch (1M):   unpack %6.1f M/s\n",
                    static_cast<double>(n) / elapsedSec(t4, t5) / 1e6);
    }
}

// Micro-benchmark 2: Pattern encoders & decoders (Modes 0..4)
void runPatternMicroBench() {
    std::printf("\n[2] Micro-Benchmark: Column Pattern Codecs (100,000 UInt64 values)\n");
    std::printf("  %-20s | %-6s | %-8s | %-10s | %-12s | %-12s\n",
                "Workload",
                "Mode",
                "Ratio",
                "Enc (M/s)",
                "RandGet(ns)",
                "BulkDec(M/s)");

    const size_t n = 100000;
    std::mt19937_64 rng(2027);

    auto benchOne = [&](const char* label, const ArithmeticColumnData& col, PatternType mode) {
        auto t0 = Clock::now();
        auto enc = encodePattern(col, mode).value();
        auto t1 = Clock::now();

        auto reader = PatternReader::open(DataType::kUInt64, enc).value();

        // Random point get
        const size_t gets = 100000;
        uint64_t sink = 0;
        auto t2 = Clock::now();
        for (size_t i = 0; i < gets; ++i) {
            const size_t idx = (i * 11400714819323198485ULL) % n;
            sink += reader.getUInt64(idx).value();
        }
        auto t3 = Clock::now();

        // Bulk decodeAll
        auto t4 = Clock::now();
        auto all = reader.decodeAll().value();
        auto t5 = Clock::now();
        sink += all.back().asUInt64();
        volatile uint64_t keep = sink;
        (void)keep;

        const double raw_bytes = static_cast<double>(n * sizeof(uint64_t));
        const double ratio = raw_bytes / std::max<double>(1.0, static_cast<double>(enc.size()));
        std::printf("  %-20s | M%-5u | %6.2fx | %10.1f | %12.1f | %12.1f\n",
                    label,
                    static_cast<unsigned>(reader.patternType()),
                    ratio,
                    static_cast<double>(n) / elapsedSec(t0, t1) / 1e6,
                    elapsedSec(t2, t3) * 1e9 / static_cast<double>(gets),
                    static_cast<double>(n) / elapsedSec(t4, t5) / 1e6);
    };

    // Random 64-bit (Mode 0)
    {
        auto col = ArithmeticColumnData::create(DataType::kUInt64, n);
        for (size_t i = 0; i < n; ++i) {
            col.appendUInt64(rng());
        }
        benchOne("Random64", col, PatternType::kNone);
    }
    // Small integers (Mode 1 StreamVByte)
    {
        auto col = ArithmeticColumnData::create(DataType::kUInt64, n);
        for (size_t i = 0; i < n; ++i) {
            col.appendUInt64(rng() % 50000);
        }
        benchOne("SmallInts(SVB)", col, PatternType::kStreamVByte);
    }
    // Clustered with 2% outliers (Mode 2 PFOR)
    {
        auto col = ArithmeticColumnData::create(DataType::kUInt64, n);
        for (size_t i = 0; i < n; ++i) {
            const uint64_t val =
                (i % 50 == 0) ? (1000000000ULL + rng() % 1000000ULL) : (100000ULL + (rng() % 256));
            col.appendUInt64(val);
        }
        benchOne("Clustered+2%Outlier", col, PatternType::kPfor);
    }
    // Low-cardinality 32 distinct values (Mode 3 Dictionary)
    {
        auto col = ArithmeticColumnData::create(DataType::kUInt64, n);
        for (size_t i = 0; i < n; ++i) {
            col.appendUInt64((rng() % 32) * 1000000ULL);
        }
        benchOne("LowCard-32(Dict)", col, PatternType::kDictionary);
    }
    // Monotonic step=7 (Mode 4 ArithmeticAsc)
    {
        auto col = ArithmeticColumnData::create(DataType::kUInt64, n);
        for (size_t i = 0; i < n; ++i) {
            col.appendUInt64(1000000ULL + i * 7ULL);
        }
        benchOne("ArithStep7(Asc)", col, PatternType::kArithmeticAsc);
    }
}

// Micro-benchmark 3: Prefix compression & BloomFilter
void runPrefixAndBloomMicroBench() {
    std::printf("\n[3] Micro-Benchmark: Prefix Compression & BloomFilter\n");

    // Prefix compression on 10,000 hierarchical URLs
    const size_t n = 10000;
    std::vector<std::string> urls;
    urls.reserve(n);
    size_t raw_bytes = 0;
    for (size_t i = 0; i < n; ++i) {
        char buf[128];
        std::snprintf(buf,
                      sizeof(buf),
                      "https://api.service.internal/v2/tenant_%02zu/region_%02zu/doc_%06zu",
                      i / 1000,
                      (i / 50) % 20,
                      i);
        urls.emplace_back(buf);
        raw_bytes += urls.back().size();
    }

    for (uint8_t rounds : {uint8_t{1}, uint8_t{4}, uint8_t{8}}) {
        MultiPrefixCompressOptions opts;
        opts.max_rounds = rounds;
        auto t0 = Clock::now();
        auto res = multiPrefixCompress(urls, opts);
        auto t1 = Clock::now();

        // Measure zero-copy segmented comparison latency
        int cmp_sink = 0;
        auto t2 = Clock::now();
        for (size_t i = 0; i < n; ++i) {
            cmp_sink += compareSegmentedBytes(res.pool, res.segments[i], urls[i]);
        }
        auto t3 = Clock::now();
        volatile int keep = cmp_sink;
        (void)keep;

        std::printf("  PrefixCompress (10k URLs, req=%u actual=%u): %5.2f ms | %s -> %s (%.2fx) | "
                    "zero-copy cmp %.1f ns/op\n",
                    static_cast<unsigned>(rounds),
                    static_cast<unsigned>(res.rounds),
                    elapsedMs(t0, t1),
                    formatBytes(raw_bytes).c_str(),
                    formatBytes(res.pool.size()).c_str(),
                    static_cast<double>(raw_bytes) /
                        std::max<double>(1.0, static_cast<double>(res.pool.size())),
                    elapsedSec(t2, t3) * 1e9 / static_cast<double>(n));
    }

    // BloomFilter 100,000 keys
    const size_t bf_n = 100000;
    std::vector<std::vector<Value>> pos_keys;
    std::vector<std::vector<Value>> neg_keys;
    pos_keys.reserve(bf_n);
    neg_keys.reserve(bf_n);
    for (size_t i = 0; i < bf_n; ++i) {
        pos_keys.push_back({Value::fromUInt32(static_cast<uint32_t>(i % 64)),
                            Value::fromString("tenant_user_key_" + std::to_string(i))});
        neg_keys.push_back({Value::fromUInt32(static_cast<uint32_t>(i % 64)),
                            Value::fromString("missing_user_key_" + std::to_string(i))});
    }

    auto t0 = Clock::now();
    auto bf = BloomFilter::create(bf_n, 0.01);
    for (const auto& k : pos_keys) {
        bf.add(k);
    }
    auto t1 = Clock::now();

    size_t pos_hits = 0;
    auto t2 = Clock::now();
    for (const auto& k : pos_keys) {
        pos_hits += bf.mayContain(k) ? 1 : 0;
    }
    auto t3 = Clock::now();

    size_t fp = 0;
    auto t4 = Clock::now();
    for (const auto& k : neg_keys) {
        fp += bf.mayContain(k) ? 1 : 0;
    }
    auto t5 = Clock::now();

    std::printf("  BloomFilter (100k keys, 1%% target):  build %.2f ms (%.1f M/s) | pos %.1f ns/op "
                "| neg %.1f ns/op | FPR %.3f%% (hits=%zu)\n",
                elapsedMs(t0, t1),
                static_cast<double>(bf_n) / elapsedSec(t0, t1) / 1e6,
                elapsedSec(t2, t3) * 1e9 / static_cast<double>(bf_n),
                elapsedSec(t4, t5) * 1e9 / static_cast<double>(bf_n),
                100.0 * static_cast<double>(fp) / static_cast<double>(bf_n),
                pos_hits);
}

struct Dataset {
    ExternalSchema schema;
    std::vector<UserRow> rows;
    std::vector<std::vector<Value>> missing_keys;
    uint64_t raw_bytes{0};
};

Dataset generateDataset(size_t num_rows, size_t value_size) {
    Dataset ds;
    ds.schema.row_key_columns = {
        {"TenantId", DataType::kUInt32, true},
        {"DocId", DataType::kUInt64, true},
        {"Path", DataType::kString, true},
    };
    ds.schema.checksum_key = {0, 1};
    ds.rows.reserve(num_rows);

    std::string val_template(value_size, 'a');
    for (size_t i = 0; i < value_size; ++i) {
        val_template[i] = static_cast<char>('a' + ((i * 7 + 3) % 26));
    }

    for (size_t i = 0; i < num_rows; ++i) {
        const uint32_t tenant = static_cast<uint32_t>(i / std::max<size_t>(1, num_rows / 32));
        const uint64_t doc_id = static_cast<uint64_t>(i);
        char path_buf[96];
        std::snprintf(path_buf,
                      sizeof(path_buf),
                      "/org/t%02u/bucket_%03zu/item_%08zu",
                      tenant,
                      (i / 64) % 1000,
                      i);
        std::string val = val_template;
        if (val.size() >= 12) {
            char tag[16];
            std::snprintf(tag, sizeof(tag), "_%08zu", i);
            std::memcpy(val.data() + val.size() - 9, tag, 9);
        }

        UserRow r;
        r.all_key = {
            Value::fromUInt32(tenant),
            Value::fromUInt64(doc_id),
            Value::fromString(path_buf),
            Value::fromVersion(Version{1700000000ULL + (i / 10), 0}),
            Value::fromUInt8(static_cast<uint8_t>(i % 4)),
        };
        r.value = Value::fromString(val);
        ds.raw_bytes += 4 + 8 + std::strlen(path_buf) + 16 + 1 + val.size();
        ds.rows.push_back(std::move(r));
    }

    ds.missing_keys.reserve(10000);
    for (size_t i = 0; i < 10000; ++i) {
        const uint32_t tenant = static_cast<uint32_t>(i % 32);
        ds.missing_keys.push_back({
            Value::fromUInt32(tenant),
            Value::fromUInt64(num_rows + 1000000ULL + i),
            Value::fromString("/org/missing/doc_" + std::to_string(i)),
            Value::fromVersion(Version{1700000000ULL, 0}),
            Value::fromUInt8(0),
        });
    }
    return ds;
}

struct MacroResult {
    std::string name;
    uint64_t key_disk_bytes{0};
    uint64_t total_disk_bytes{0};
    double ratio{0.0};
    double write_ms{0.0};
    double write_rows_per_sec{0.0};
    double write_mb_per_sec{0.0};
    LatencyStats hot_get;
    double hot_get_qps{0.0};
    double cold_get_us{0.0};
    double neg_get_ns{0.0};
    double full_scan_ms{0.0};
    double iter_scan_ms{0.0};
    double range_scan_ms{0.0};
    double col1_scan_ms{0.0};
    double verify_ms{0.0};
};

MacroResult runMacroProfile(const std::string& name,
                            const Dataset& ds,
                            const FileSystemPtr& fs,
                            const std::string& base_dir,
                            CompressionType comp,
                            uint8_t prefix_rounds,
                            uint64_t max_embedded_val_bytes,
                            bool enable_bloom) {
    MacroResult res;
    res.name = name;

    const std::string profile_dir = fs->joinPath(base_dir, name);
    (void)fs->createDirectories(profile_dir);
    const std::string key_path = fs->joinPath(profile_dir, "table.key");

    WriterOptions wopts;
    wopts.fs = fs;
    wopts.config.max_embedded_value_size_in_byte = max_embedded_val_bytes;
    wopts.config.max_data_block_size_soft_limit = 64 * 1024;
    wopts.config.max_data_block_size_hard_limit = 256 * 1024;
    wopts.config.max_data_block_row_count = 1024;
    wopts.config.max_index_block_size_soft_limit = 16 * 1024;
    wopts.config.max_index_block_size_hard_limit = 64 * 1024;
    wopts.data_block_options.compression = comp;
    wopts.data_block_options.max_prefix_compress_rounds = prefix_rounds;
    wopts.data_block_options.enable_pattern_storage = true;
    wopts.index_block_options.compression = CompressionType::kNone;
    wopts.index_block_options.max_prefix_compress_rounds = prefix_rounds;
    if (enable_bloom) {
        wopts.config.bloom_filter_keys = {{0, 1}};
        wopts.bloom_filter_fp_rate = 0.01;
    }

    // 1. Write benchmark
    auto tw0 = Clock::now();
    auto writer = SSTableV2Writer::create(key_path, ds.schema, wopts).value();
    for (const auto& r : ds.rows) {
        auto st = writer->add(r);
        if (st.hasError()) {
            std::fprintf(stderr, "write error: %s\n", st.error().describe().c_str());
            std::abort();
        }
    }
    auto fst = writer->finish();
    if (fst.hasError()) {
        std::fprintf(stderr, "finish error: %s\n", fst.error().describe().c_str());
        std::abort();
    }
    auto tw1 = Clock::now();
    res.write_ms = elapsedMs(tw0, tw1);
    res.write_rows_per_sec = static_cast<double>(ds.rows.size()) / elapsedSec(tw0, tw1);
    res.write_mb_per_sec =
        static_cast<double>(ds.raw_bytes) / elapsedSec(tw0, tw1) / (1024.0 * 1024.0);

    // Measure total disk footprint (key file + any external value files)
    res.key_disk_bytes = fs->fileSize(key_path).value();
    res.total_disk_bytes = res.key_disk_bytes;
    for (const auto& vf_name : fst.value().value_files) {
        res.total_disk_bytes += fs->fileSize(fs->joinPath(profile_dir, vf_name)).value();
    }
    res.ratio = static_cast<double>(ds.raw_bytes) /
                std::max<double>(1.0, static_cast<double>(res.total_disk_bytes));

    // 2. Hot random point lookups (with 64 MiB BlockCache)
    auto cache = createBlockCache(64 * 1024 * 1024);
    ReaderOptions ropts;
    ropts.fs = fs;
    ropts.block_cache = cache;
    auto reader = SSTableV2Reader::open(key_path, ropts).value();

    // Warm up every data block by touching 1 key per 256 rows
    for (size_t i = 0; i < ds.rows.size(); i += 256) {
        auto g = reader->get(ds.rows[i].all_key);
        if (g.hasError() || !g.value().has_value()) {
            std::abort();
        }
    }

    const size_t hot_ops = 20000;
    std::mt19937_64 rng(999);
    std::vector<size_t> query_idxs(hot_ops);
    for (size_t i = 0; i < hot_ops; ++i) {
        query_idxs[i] = rng() % ds.rows.size();
    }

    std::vector<double> lat_samples;
    lat_samples.reserve(hot_ops);
    auto th0 = Clock::now();
    for (size_t idx : query_idxs) {
        auto s0 = Clock::now();
        auto g = reader->get(ds.rows[idx].all_key);
        auto s1 = Clock::now();
        if (g.hasError() || !g.value().has_value()) {
            std::abort();
        }
        lat_samples.push_back(std::chrono::duration<double, std::nano>(s1 - s0).count());
    }
    auto th1 = Clock::now();
    res.hot_get = computeLatency(lat_samples);
    res.hot_get_qps = static_cast<double>(hot_ops) / elapsedSec(th0, th1);

    // 3. Cold random point lookups (no BlockCache: measures disk pread + decompress + decode)
    ReaderOptions cold_opts;
    cold_opts.fs = fs;
    auto cold_reader = SSTableV2Reader::open(key_path, cold_opts).value();
    const size_t cold_ops = 1000;
    auto tc0 = Clock::now();
    for (size_t i = 0; i < cold_ops; ++i) {
        const size_t idx = query_idxs[i];
        auto g = cold_reader->get(ds.rows[idx].all_key);
        if (g.hasError() || !g.value().has_value()) {
            std::abort();
        }
    }
    auto tc1 = Clock::now();
    res.cold_get_us = elapsedSec(tc0, tc1) * 1e6 / static_cast<double>(cold_ops);

    // 4. Negative lookups (10,000 missing keys)
    auto tn0 = Clock::now();
    for (const auto& mk : ds.missing_keys) {
        auto g = reader->get(mk);
        if (g.hasError() || g.value().has_value()) {
            std::abort();
        }
    }
    auto tn1 = Clock::now();
    res.neg_get_ns = elapsedSec(tn0, tn1) * 1e9 / static_cast<double>(ds.missing_keys.size());

    // 5. Full scan (callback)
    size_t scanned = 0;
    auto tf0 = Clock::now();
    auto fs_st = reader->fullScan([&](const UserRow&) {
        ++scanned;
        return true;
    });
    auto tf1 = Clock::now();
    if (fs_st.hasError() || scanned != ds.rows.size()) {
        std::abort();
    }
    res.full_scan_ms = elapsedMs(tf0, tf1);

    // 6. Iterator full scan
    size_t it_cnt = 0;
    auto ti0 = Clock::now();
    auto it = reader->newIterator();
    for (it.seekToFirst(); it.valid(); it.next()) {
        ++it_cnt;
    }
    auto ti1 = Clock::now();
    if (!it.status().isOk() || it_cnt != ds.rows.size()) {
        std::abort();
    }
    res.iter_scan_ms = elapsedMs(ti0, ti1);

    // 7. Range scan (2,000 rows in the middle)
    const size_t range_start = ds.rows.size() / 3;
    const size_t range_end = std::min(ds.rows.size() - 1, range_start + 1999);
    auto tr0 = Clock::now();
    auto range_rows =
        reader->scanRange(ds.rows[range_start].all_key, ds.rows[range_end].all_key).value();
    auto tr1 = Clock::now();
    if (range_rows.size() != (range_end - range_start + 1)) {
        std::abort();
    }
    res.range_scan_ms = elapsedMs(tr0, tr1);

    // 8. Column scan (single UInt64 DocId column across all rows)
    auto tcol0 = Clock::now();
    auto cols = reader->scanColumns({1}).value();
    auto tcol1 = Clock::now();
    if (cols.size() != 1 || cols[0].size() != ds.rows.size()) {
        std::abort();
    }
    res.col1_scan_ms = elapsedMs(tcol0, tcol1);

    // 9. Integrity verification
    auto tv0 = Clock::now();
    auto rep = reader->verify().value();
    auto tv1 = Clock::now();
    if (rep.total_rows_verified != ds.rows.size()) {
        std::abort();
    }
    res.verify_ms = elapsedMs(tv0, tv1);

    return res;
}

void runConcurrencyBench(const Dataset& ds, const FileSystemPtr& fs, const std::string& key_path) {
    std::printf("\n[5] Multi-Thread Concurrency Stress (80%% Hot Hit + 20%% Bloom Negative)\n");
    std::printf("  %-8s | %-12s | %-10s | %-10s | %-10s | %-10s\n",
                "Threads",
                "Total QPS",
                "Mean (ns)",
                "P50 (ns)",
                "P99 (ns)",
                "CacheHit%");

    auto cache = createBlockCache(64 * 1024 * 1024);
    ReaderOptions ropts;
    ropts.fs = fs;
    ropts.block_cache = cache;
    auto reader = SSTableV2Reader::open(key_path, ropts).value();

    // Warm cache completely
    for (size_t i = 0; i < ds.rows.size(); i += 128) {
        (void)reader->get(ds.rows[i].all_key);
    }

    const size_t ops_per_thread = 25000;
    for (int nthreads : {1, 2, 4, 8, 12}) {
        const uint64_t hits_before = cache->hits();
        const uint64_t misses_before = cache->misses();

        std::vector<std::vector<double>> thread_lats(static_cast<size_t>(nthreads));
        std::vector<std::thread> threads;
        threads.reserve(static_cast<size_t>(nthreads));

        auto t0 = Clock::now();
        for (int t = 0; t < nthreads; ++t) {
            threads.emplace_back([&, t]() {
                std::mt19937_64 rng(10000ULL + static_cast<uint64_t>(t) * 7919ULL);
                auto& lats = thread_lats[static_cast<size_t>(t)];
                lats.reserve(ops_per_thread);
                for (size_t i = 0; i < ops_per_thread; ++i) {
                    const bool is_neg = (i % 5 == 0);
                    auto s0 = Clock::now();
                    if (is_neg) {
                        auto g = reader->get(ds.missing_keys[rng() % ds.missing_keys.size()]);
                        if (g.hasError() || g.value().has_value()) {
                            std::abort();
                        }
                    } else {
                        auto g = reader->get(ds.rows[rng() % ds.rows.size()].all_key);
                        if (g.hasError() || !g.value().has_value()) {
                            std::abort();
                        }
                    }
                    auto s1 = Clock::now();
                    lats.push_back(std::chrono::duration<double, std::nano>(s1 - s0).count());
                }
            });
        }
        for (auto& th : threads) {
            th.join();
        }
        auto t1 = Clock::now();

        std::vector<double> all_lats;
        all_lats.reserve(static_cast<size_t>(nthreads) * ops_per_thread);
        for (auto& v : thread_lats) {
            all_lats.insert(all_lats.end(), v.begin(), v.end());
        }
        const auto ls = computeLatency(all_lats);
        const double total_ops =
            static_cast<double>(nthreads) * static_cast<double>(ops_per_thread);
        const double qps = total_ops / elapsedSec(t0, t1);
        const uint64_t dh = cache->hits() - hits_before;
        const uint64_t dm = cache->misses() - misses_before;
        const double hit_pct =
            (dh + dm > 0) ? (100.0 * static_cast<double>(dh) / static_cast<double>(dh + dm))
                          : 100.0;

        std::printf("  %-8d | %9.1f k/s | %10.0f | %10.0f | %10.0f | %9.2f%%\n",
                    nthreads,
                    qps / 1e3,
                    ls.mean_ns,
                    ls.p50_ns,
                    ls.p99_ns,
                    hit_pct);
    }
}

void printMacroTable(const std::vector<MacroResult>& results, size_t num_rows) {
    std::printf("\n  Profile              | DiskSize   | Ratio  | Write(k/s) | HotGet P50/P99(ns) "
                "| ColdGet(us) | NegGet(ns) | FullScan | IterScan | ColScan | Verify\n");
    for (const auto& r : results) {
        std::printf("  %-20s | %10s | %5.2fx | %10.1f | %7.0f / %8.0f | %11.1f | %10.0f | %6.1fms "
                    "| %6.1fms | %5.2fms | %5.1fms\n",
                    r.name.c_str(),
                    formatBytes(r.total_disk_bytes).c_str(),
                    r.ratio,
                    r.write_rows_per_sec / 1e3,
                    r.hot_get.p50_ns,
                    r.hot_get.p99_ns,
                    r.cold_get_us,
                    r.neg_get_ns,
                    r.full_scan_ms,
                    r.iter_scan_ms,
                    r.col1_scan_ms,
                    r.verify_ms);
    }
    std::printf("  (Dataset: %zu rows; RangeScan 2000 rows: ", num_rows);
    for (size_t i = 0; i < results.size(); ++i) {
        std::printf("%s=%.2fms%s",
                    results[i].name.c_str(),
                    results[i].range_scan_ms,
                    (i + 1 < results.size()) ? ", " : ")\n");
    }
}

Dataset generateRealisticKvDataset(size_t num_rows, size_t val_size) {
    Dataset ds;
    ds.schema.row_key_columns = {
        ColumnSchema{"TenantId", DataType::kUInt32, true},
        ColumnSchema{"DocId", DataType::kUInt64, true},
        ColumnSchema{"Path", DataType::kString, true},
    };
    ds.schema.checksum_key = {0, 1};
    ds.rows.reserve(num_rows);

    const size_t tenants = 32;
    const size_t rows_per_tenant = std::max<size_t>(1, num_rows / tenants);
    const size_t ascii_len = val_size / 2;
    const size_t rand_len = val_size - ascii_len;

    for (size_t i = 0; i < num_rows; ++i) {
        const uint32_t tenant = static_cast<uint32_t>(i / rows_per_tenant);
        const uint64_t doc_id = i;
        std::string path = "/org/t" + std::to_string(tenant) + "/shard" +
                           std::to_string((i / 256) % 16) + "/doc_" + std::to_string(doc_id);

        // Semi-compressible realistic payload: first half structured ASCII, second half random.
        std::string val;
        val.resize(val_size);
        const std::string hdr = "{\"id\":" + std::to_string(i) +
                                ",\"tenant\":" + std::to_string(tenant) + ",\"payload\":\"";
        for (size_t p = 0; p < ascii_len; ++p) {
            val[p] = hdr[p % hdr.size()];
        }
        uint64_t s = 0x9E3779B97F4A7C15ULL ^ (static_cast<uint64_t>(i) * 0xBF58476D1CE4E5B9ULL);
        size_t pos = ascii_len;
        while (pos + 8 <= ascii_len + rand_len) {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            const uint64_t r = s * 0x2545F4914F6CDD1DULL;
            std::memcpy(val.data() + pos, &r, 8);
            pos += 8;
        }
        while (pos < val_size) {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            val[pos++] = static_cast<char>((s * 0x2545F4914F6CDD1DULL) & 0xFFU);
        }

        ds.raw_bytes += 4 + 8 + path.size() + 16 + 1 + val.size();

        UserRow r;
        r.all_key = {
            Value::fromUInt32(tenant),
            Value::fromUInt64(doc_id),
            Value::fromString(std::move(path)),
            Value::fromVersion(Version{1700000000ULL + (i / 1000), i % 1000}),
            Value::fromUInt8(0),
        };
        r.value = Value::fromString(std::move(val));
        ds.rows.push_back(std::move(r));
    }
    return ds;
}

uint64_t measureProfileDiskBytes(const std::string& profile_dir) {
    uint64_t total = 0;
    std::error_code ec;
    for (const auto& entry : std::filesystem::directory_iterator(profile_dir, ec)) {
        if (entry.is_regular_file(ec)) {
            total += entry.file_size(ec);
        }
    }
    return total;
}

struct KvMatrixSpec {
    const char* name;
    bool use_mmap;
    CompressionType comp;
    uint64_t max_embedded;
};

void runKvSizeMatrixBench() {
    std::printf("SSTableV2 Small-Value QPS vs Large-Value Throughput Matrix (hw_threads=%u)\n",
                std::thread::hardware_concurrency());
    std::printf(
        "Payload: realistic semi-compressible (50%% structured ASCII + 50%% random bytes)\n");

    const std::string bench_dir =
        "/tmp/sstv2_kv_matrix_" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
    std::filesystem::create_directories(bench_dir);

    auto posix_fs = defaultLocalFileSystem();
    auto mmap_fs = createMmapLocalFileSystem();

    auto writeOnce = [&](const Dataset& ds,
                         const FileSystemPtr& fs,
                         const std::string& profile_dir,
                         CompressionType comp,
                         uint64_t max_embedded,
                         size_t encode_threads) -> double {
        (void)fs->createDirectories(profile_dir);
        const std::string key_path = fs->joinPath(profile_dir, "table.key");
        WriterOptions wo;
        wo.fs = fs;
        wo.encode_threads = encode_threads;
        wo.config.max_embedded_value_size_in_byte = max_embedded;
        wo.config.max_data_block_size_soft_limit = 64 * 1024;
        wo.config.max_data_block_size_hard_limit = 512 * 1024;
        wo.config.max_data_block_row_count = 1024;
        wo.config.max_index_block_size_soft_limit = 16 * 1024;
        wo.config.max_index_block_size_hard_limit = 64 * 1024;
        wo.config.bloom_filter_keys = {{0, 1}};
        wo.bloom_filter_fp_rate = 0.01;
        wo.data_block_options.compression = comp;
        wo.data_block_options.max_prefix_compress_rounds = 4;
        wo.data_block_options.enable_pattern_storage = true;
        wo.index_block_options.compression = CompressionType::kNone;
        wo.index_block_options.max_prefix_compress_rounds = 4;

        auto t0 = Clock::now();
        auto w = SSTableV2Writer::create(key_path, ds.schema, wo).value();
        for (const auto& r : ds.rows) {
            if (w->add(r).hasError()) {
                std::abort();
            }
        }
        if (w->finish().hasError()) {
            std::abort();
        }
        return elapsedSec(t0, Clock::now());
    };

    // Part A: Small Value QPS (16 B, 64 B, 256 B; 100,000 rows each)
    std::printf("\n=== [Part A] Small Value Read/Write QPS (100,000 rows each) ===\n");
    const KvMatrixSpec small_specs[] = {
        {"None+Pfx4(POSIX)", false, CompressionType::kNone, 4096},
        {"Mmap+None+Pfx4", true, CompressionType::kNone, 4096},
        {"Snappy+Pfx4", false, CompressionType::kSnappy, 4096},
        {"Zstd+Pfx4", false, CompressionType::kZstd, 4096},
    };

    for (size_t val_size : {size_t{16}, size_t{64}, size_t{256}}) {
        constexpr size_t kSmallRows = 100000;
        auto ds = generateRealisticKvDataset(kSmallRows, val_size);
        const double raw_mib = static_cast<double>(ds.raw_bytes) / (1024.0 * 1024.0);
        std::printf("\n-- Value Size = %zu B (rows=%zu, logical raw=%.2f MiB) --\n",
                    val_size,
                    kSmallRows,
                    raw_mib);
        std::printf(
            "  %-17s | %-9s | %-5s | %-10s | %-10s | %-10s | %-12s | %-11s | %-10s | %-10s\n",
            "Profile",
            "DiskSize",
            "Ratio",
            "Wr1T(k/s)",
            "Wr4T(k/s)",
            "Wr4T(MiB/s)",
            "Hot1T(k/s)",
            "Hot12T(k/s)",
            "Cold1T(k/s)",
            "Scan(MiB/s)");

        for (const auto& sp : small_specs) {
            const FileSystemPtr fs = sp.use_mmap ? mmap_fs : posix_fs;
            const std::string pdir =
                posix_fs->joinPath(bench_dir, "small_" + std::to_string(val_size) + "_" + sp.name);
            const std::string pdir_mt = pdir + "_mt";

            const double wr1_sec = writeOnce(ds, fs, pdir, sp.comp, sp.max_embedded, 0);
            const double wr4_sec = writeOnce(ds, fs, pdir_mt, sp.comp, sp.max_embedded, 4);
            const uint64_t disk_bytes = measureProfileDiskBytes(pdir);
            const double ratio =
                static_cast<double>(ds.raw_bytes) / static_cast<double>(disk_bytes);

            const std::string key_path = fs->joinPath(pdir, "table.key");
            auto cache = createBlockCache(64 * 1024 * 1024);
            ReaderOptions ro;
            ro.fs = fs;
            ro.block_cache = cache;
            auto reader = SSTableV2Reader::open(key_path, ro).value();

            // Warm cache completely
            PinnableValue pv;
            for (size_t i = 0; i < kSmallRows; i += 64) {
                (void)reader->getPinnable(ds.rows[i].all_key, &pv);
            }

            // Hot 1T getPinnable (100% hit)
            constexpr size_t kHot1Ops = 80000;
            std::mt19937_64 rng1(101);
            volatile uint64_t sink = 0;
            auto th1_0 = Clock::now();
            for (size_t i = 0; i < kHot1Ops; ++i) {
                auto g = reader->getPinnable(ds.rows[rng1() % kSmallRows].all_key, &pv);
                if (g.hasError() || !g.value()) {
                    std::abort();
                }
                sink += pv.rawBytes().size();
            }
            const double hot1_qps = static_cast<double>(kHot1Ops) / elapsedSec(th1_0, Clock::now());

            // Hot 12T getPinnable (100% hit)
            constexpr int kThreads = 12;
            constexpr size_t kHot12OpsPerTh = 50000;
            std::vector<std::thread> threads;
            threads.reserve(kThreads);
            std::atomic<uint64_t> sink12{0};
            auto th12_0 = Clock::now();
            for (int t = 0; t < kThreads; ++t) {
                threads.emplace_back([&, t]() {
                    std::mt19937_64 rng(5000ULL + static_cast<uint64_t>(t) * 7919ULL);
                    PinnableValue local_pv;
                    uint64_t local_sum = 0;
                    for (size_t i = 0; i < kHot12OpsPerTh; ++i) {
                        auto g =
                            reader->getPinnable(ds.rows[rng() % kSmallRows].all_key, &local_pv);
                        if (g.hasError() || !g.value()) {
                            std::abort();
                        }
                        local_sum += local_pv.rawBytes().size();
                    }
                    sink12.fetch_add(local_sum, std::memory_order_relaxed);
                });
            }
            for (auto& th : threads) {
                th.join();
            }
            const double hot12_qps =
                static_cast<double>(static_cast<size_t>(kThreads) * kHot12OpsPerTh) /
                elapsedSec(th12_0, Clock::now());

            // Cold 1T getPinnable (no BlockCache)
            ReaderOptions cold_ro;
            cold_ro.fs = fs;
            cold_ro.block_cache = nullptr;
            auto cold_reader = SSTableV2Reader::open(key_path, cold_ro).value();
            constexpr size_t kColdOps = 5000;
            std::mt19937_64 rngc(202);
            auto tc0 = Clock::now();
            for (size_t i = 0; i < kColdOps; ++i) {
                auto g = cold_reader->getPinnable(ds.rows[rngc() % kSmallRows].all_key, &pv);
                if (g.hasError() || !g.value()) {
                    std::abort();
                }
                sink += pv.rawBytes().size();
            }
            const double cold1_qps = static_cast<double>(kColdOps) / elapsedSec(tc0, Clock::now());

            // FullScan
            size_t scanned = 0;
            auto ts0 = Clock::now();
            auto sst = reader->fullScan([&](const UserRow& r) {
                scanned += r.value.asVariant().asBytes().size();
                return true;
            });
            if (sst.hasError() || scanned != kSmallRows * val_size) {
                std::abort();
            }
            const double scan_mibs = raw_mib / elapsedSec(ts0, Clock::now());
            (void)sink;

            std::printf("  %-17s | %9s | %4.2fx | %10.1f | %10.1f | %10.1f | %12.1f | %11.1f | "
                        "%10.1f | %10.1f\n",
                        sp.name,
                        formatBytes(disk_bytes).c_str(),
                        ratio,
                        static_cast<double>(kSmallRows) / wr1_sec / 1e3,
                        static_cast<double>(kSmallRows) / wr4_sec / 1e3,
                        raw_mib / wr4_sec,
                        hot1_qps / 1e3,
                        hot12_qps / 1e3,
                        cold1_qps / 1e3,
                        scan_mibs);
        }
    }

    // Part B: Large Value Throughput (4 KiB, 16 KiB, 64 KiB; ~128 MiB raw values each)
    std::printf(
        "\n=== [Part B] Large Value Read/Write Throughput (~128 MiB raw values each) ===\n");
    const KvMatrixSpec large_specs[] = {
        {"Embed+None", false, CompressionType::kNone, 128 * 1024},
        {"Embed+Snappy", false, CompressionType::kSnappy, 128 * 1024},
        {"Embed+Zstd", false, CompressionType::kZstd, 128 * 1024},
        {"KVSep256+POSIX", false, CompressionType::kNone, 256},
        {"KVSep256+Mmap", true, CompressionType::kNone, 256},
    };

    struct LargeCase {
        size_t val_size;
        size_t num_rows;
        size_t cold_ops;
        size_t warm1_ops;
        size_t warm12_ops_per_th;
    };
    const LargeCase large_cases[] = {
        {4 * 1024, 32768, 4000, 30000, 15000},
        {16 * 1024, 8192, 2000, 15000, 6000},
        {64 * 1024, 2048, 1000, 6000, 2000},
    };

    for (const auto& lc : large_cases) {
        auto ds = generateRealisticKvDataset(lc.num_rows, lc.val_size);
        const double val_mib = static_cast<double>(lc.num_rows * lc.val_size) / (1024.0 * 1024.0);
        std::printf("\n-- Value Size = %zu KiB (rows=%zu, raw value payload=%.1f MiB) --\n",
                    lc.val_size / 1024,
                    lc.num_rows,
                    val_mib);
        std::printf("  %-15s | %-9s | %-5s | %-11s | %-11s | %-12s | %-12s | %-12s | %-11s\n",
                    "Profile",
                    "DiskSize",
                    "Ratio",
                    "Wr1T(MiB/s)",
                    "Wr4T(MiB/s)",
                    "Warm1T(MiB/s)",
                    "Warm12T(GiB/s)",
                    "Cold1T(MiB/s)",
                    "Scan(MiB/s)");

        for (const auto& sp : large_specs) {
            const FileSystemPtr fs = sp.use_mmap ? mmap_fs : posix_fs;
            const std::string pdir = posix_fs->joinPath(
                bench_dir, "large_" + std::to_string(lc.val_size) + "_" + sp.name);
            const std::string pdir_mt = pdir + "_mt";

            const double wr1_sec = writeOnce(ds, fs, pdir, sp.comp, sp.max_embedded, 0);
            const double wr4_sec = writeOnce(ds, fs, pdir_mt, sp.comp, sp.max_embedded, 4);
            const uint64_t disk_bytes = measureProfileDiskBytes(pdir);
            const double ratio =
                static_cast<double>(ds.raw_bytes) / static_cast<double>(disk_bytes);

            const std::string key_path = fs->joinPath(pdir, "table.key");
            auto cache = createBlockCache(256 * 1024 * 1024);
            ReaderOptions ro;
            ro.fs = fs;
            ro.block_cache = cache;
            auto reader = SSTableV2Reader::open(key_path, ro).value();

            // Warm cache
            PinnableValue pv;
            for (size_t i = 0; i < lc.num_rows; ++i) {
                (void)reader->getPinnable(ds.rows[i].all_key, &pv);
            }

            // Warm 1T random read (touch bytes via simple XOR stride so pages are genuinely read)
            std::mt19937_64 rng1(303);
            volatile uint64_t sink = 0;
            auto tw1_0 = Clock::now();
            for (size_t i = 0; i < lc.warm1_ops; ++i) {
                auto g = reader->getPinnable(ds.rows[rng1() % lc.num_rows].all_key, &pv);
                if (g.hasError() || !g.value() || pv.rawBytes().size() != lc.val_size) {
                    std::abort();
                }
                const auto sv = pv.rawBytes();
                uint64_t acc = 0;
                for (size_t off = 0; off < sv.size(); off += 64) {
                    acc ^= static_cast<uint8_t>(sv[off]);
                }
                sink += acc;
            }
            const double warm1_mibs =
                (static_cast<double>(lc.warm1_ops * lc.val_size) / (1024.0 * 1024.0)) /
                elapsedSec(tw1_0, Clock::now());

            // Warm 12T random read
            constexpr int kThreads = 12;
            std::vector<std::thread> threads;
            threads.reserve(kThreads);
            std::atomic<uint64_t> sink12{0};
            auto tw12_0 = Clock::now();
            for (int t = 0; t < kThreads; ++t) {
                threads.emplace_back([&, t]() {
                    std::mt19937_64 rng(8000ULL + static_cast<uint64_t>(t) * 7919ULL);
                    PinnableValue local_pv;
                    uint64_t acc = 0;
                    for (size_t i = 0; i < lc.warm12_ops_per_th; ++i) {
                        auto g =
                            reader->getPinnable(ds.rows[rng() % lc.num_rows].all_key, &local_pv);
                        if (g.hasError() || !g.value() ||
                            local_pv.rawBytes().size() != lc.val_size) {
                            std::abort();
                        }
                        const auto sv = local_pv.rawBytes();
                        for (size_t off = 0; off < sv.size(); off += 64) {
                            acc ^= static_cast<uint8_t>(sv[off]);
                        }
                    }
                    sink12.fetch_add(acc, std::memory_order_relaxed);
                });
            }
            for (auto& th : threads) {
                th.join();
            }
            const double warm12_gibs = (static_cast<double>(static_cast<size_t>(kThreads) *
                                                            lc.warm12_ops_per_th * lc.val_size) /
                                        (1024.0 * 1024.0 * 1024.0)) /
                                       elapsedSec(tw12_0, Clock::now());

            // Cold 1T random read (no BlockCache)
            ReaderOptions cold_ro;
            cold_ro.fs = fs;
            cold_ro.block_cache = nullptr;
            auto cold_reader = SSTableV2Reader::open(key_path, cold_ro).value();
            std::mt19937_64 rngc(404);
            auto tc0 = Clock::now();
            for (size_t i = 0; i < lc.cold_ops; ++i) {
                auto g = cold_reader->getPinnable(ds.rows[rngc() % lc.num_rows].all_key, &pv);
                if (g.hasError() || !g.value() || pv.rawBytes().size() != lc.val_size) {
                    std::abort();
                }
                const auto sv = pv.rawBytes();
                uint64_t acc = 0;
                for (size_t off = 0; off < sv.size(); off += 64) {
                    acc ^= static_cast<uint8_t>(sv[off]);
                }
                sink += acc;
            }
            const double cold1_mibs =
                (static_cast<double>(lc.cold_ops * lc.val_size) / (1024.0 * 1024.0)) /
                elapsedSec(tc0, Clock::now());

            // Sequential FullScan
            size_t total_val_bytes = 0;
            auto ts0 = Clock::now();
            auto sst = reader->fullScan([&](const UserRow& r) {
                total_val_bytes += r.value.asVariant().asBytes().size();
                return true;
            });
            if (sst.hasError() || total_val_bytes != lc.num_rows * lc.val_size) {
                std::abort();
            }
            const double scan_mibs = val_mib / elapsedSec(ts0, Clock::now());
            (void)sink;

            std::printf(
                "  %-15s | %9s | %4.2fx | %11.1f | %11.1f | %12.1f | %12.2f | %12.1f | %11.1f\n",
                sp.name,
                formatBytes(disk_bytes).c_str(),
                ratio,
                val_mib / wr1_sec,
                val_mib / wr4_sec,
                warm1_mibs,
                warm12_gibs,
                cold1_mibs,
                scan_mibs);
        }
    }

    std::error_code ec;
    std::filesystem::remove_all(bench_dir, ec);
}

} // namespace

} // namespace pl::sstv2::bench

int main(int argc, char** argv) {
    size_t num_rows = 200000;
    size_t val_size = 96;
    bool kv_matrix = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strncmp(argv[i], "--rows=", 7) == 0) {
            num_rows = static_cast<size_t>(std::strtoull(argv[i] + 7, nullptr, 10));
        } else if (std::strncmp(argv[i], "--val_size=", 11) == 0) {
            val_size = static_cast<size_t>(std::strtoull(argv[i] + 11, nullptr, 10));
        } else if (std::strcmp(argv[i], "--kv_matrix") == 0) {
            kv_matrix = true;
        }
    }

    if (kv_matrix) {
        pl::sstv2::bench::runKvSizeMatrixBench();
        return 0;
    }

    std::printf("SSTableV2 Comprehensive Benchmark (rows=%zu, val_size=%zu B, hw_threads=%u)\n",
                num_rows,
                val_size,
                std::thread::hardware_concurrency());

    pl::sstv2::bench::runEncodingMicroBench();
    pl::sstv2::bench::runPatternMicroBench();
    pl::sstv2::bench::runPrefixAndBloomMicroBench();

    std::printf("\n[4] Macro-Benchmark: End-to-End Engine Profiles (LocalFileSystem, %zu rows)\n",
                num_rows);
    auto ds = pl::sstv2::bench::generateDataset(num_rows, val_size);
    std::printf("  Logical raw dataset size: %s\n",
                pl::sstv2::bench::formatBytes(ds.raw_bytes).c_str());

    const std::string bench_dir =
        "/tmp/sstv2_bench_" +
        std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
    std::filesystem::create_directories(bench_dir);

    auto local_fs = pl::sstv2::defaultLocalFileSystem();
    std::vector<pl::sstv2::bench::MacroResult> results;
    results.push_back(pl::sstv2::bench::runMacroProfile(
        "None+Pfx0+BF", ds, local_fs, bench_dir, pl::sstv2::CompressionType::kNone, 0, 4096, true));
    results.push_back(pl::sstv2::bench::runMacroProfile(
        "None+Pfx4+BF", ds, local_fs, bench_dir, pl::sstv2::CompressionType::kNone, 4, 4096, true));
    results.push_back(pl::sstv2::bench::runMacroProfile("None+Pfx4+NoBF",
                                                        ds,
                                                        local_fs,
                                                        bench_dir,
                                                        pl::sstv2::CompressionType::kNone,
                                                        4,
                                                        4096,
                                                        false));
    results.push_back(pl::sstv2::bench::runMacroProfile("Snappy+Pfx4+BF",
                                                        ds,
                                                        local_fs,
                                                        bench_dir,
                                                        pl::sstv2::CompressionType::kSnappy,
                                                        4,
                                                        4096,
                                                        true));
    results.push_back(pl::sstv2::bench::runMacroProfile(
        "Zstd+Pfx4+BF", ds, local_fs, bench_dir, pl::sstv2::CompressionType::kZstd, 4, 4096, true));

    // Also run MmapLocalFileSystem and InMemoryFileSystem on None+Pfx4+BF to compare POSIX vs mmap
    // vs pure in-memory I/O.
    auto mmap_fs = pl::sstv2::createMmapLocalFileSystem();
    results.push_back(pl::sstv2::bench::runMacroProfile("Mmap+None+Pfx4",
                                                        ds,
                                                        mmap_fs,
                                                        bench_dir,
                                                        pl::sstv2::CompressionType::kNone,
                                                        4,
                                                        4096,
                                                        true));
    auto mem_fs = pl::sstv2::createInMemoryFileSystem();
    results.push_back(pl::sstv2::bench::runMacroProfile("InMem+None+Pfx4",
                                                        ds,
                                                        mem_fs,
                                                        "mem://bench",
                                                        pl::sstv2::CompressionType::kNone,
                                                        4,
                                                        4096,
                                                        true));

    pl::sstv2::bench::printMacroTable(results, num_rows);

    // Concurrency benchmark against the Snappy+Pfx4+BF local file.
    pl::sstv2::bench::runConcurrencyBench(
        ds,
        local_fs,
        local_fs->joinPath(local_fs->joinPath(bench_dir, "Snappy+Pfx4+BF"), "table.key"));

    // Large-value KV separation benchmark (50,000 rows x 1 KiB values)
    {
        std::printf(
            "\n[6] KV-Separation Benchmark (50,000 rows x 1024 B values: Embedded vs External)\n");
        auto kv_ds = pl::sstv2::bench::generateDataset(50000, 1024);
        std::vector<pl::sstv2::bench::MacroResult> kv_res;
        kv_res.push_back(pl::sstv2::bench::runMacroProfile("Embedded+Zstd",
                                                           kv_ds,
                                                           local_fs,
                                                           bench_dir,
                                                           pl::sstv2::CompressionType::kZstd,
                                                           4,
                                                           4096,
                                                           true));
        kv_res.push_back(pl::sstv2::bench::runMacroProfile("KVSep(64B)+Zstd",
                                                           kv_ds,
                                                           local_fs,
                                                           bench_dir,
                                                           pl::sstv2::CompressionType::kZstd,
                                                           4,
                                                           64,
                                                           true));
        pl::sstv2::bench::printMacroTable(kv_res, 50000);
    }

    // [7] Peak-Speed Fast-Path APIs: getValue() (1-12 threads) + Vectorized Columnar Block Scan
    {
        std::printf("\n[7] Peak Fast-Path APIs (getValue & Zero-Copy Columnar Scan, %zu rows)\n",
                    num_rows);
        const std::string key_path =
            local_fs->joinPath(local_fs->joinPath(bench_dir, "Snappy+Pfx4+BF"), "table.key");
        auto cache = pl::sstv2::createBlockCache(64 * 1024 * 1024);
        pl::sstv2::ReaderOptions ropts;
        ropts.fs = local_fs;
        ropts.block_cache = cache;
        auto reader = pl::sstv2::SSTableV2Reader::open(key_path, ropts).value();

        // Warm cache
        for (size_t i = 0; i < ds.rows.size(); i += 128) {
            (void)reader->getValue(ds.rows[i].all_key);
        }

        const size_t ops_per_thread = 50000;
        std::printf("  getValue() Concurrency (80%% Hot Hit + 20%% Bloom Negative):\n");
        std::printf("    %-8s | %-12s | %-10s | %-10s | %-10s\n",
                    "Threads",
                    "Total QPS",
                    "Mean (ns)",
                    "P50 (ns)",
                    "P99 (ns)");
        for (int nthreads : {1, 4, 8, 12}) {
            std::vector<std::vector<double>> thread_lats(static_cast<size_t>(nthreads));
            std::vector<std::thread> threads;
            auto t0 = pl::sstv2::bench::Clock::now();
            for (int t = 0; t < nthreads; ++t) {
                threads.emplace_back([&, t]() {
                    std::mt19937_64 rng(77777ULL + static_cast<uint64_t>(t) * 65537ULL);
                    auto& lats = thread_lats[static_cast<size_t>(t)];
                    lats.reserve(ops_per_thread);
                    for (size_t i = 0; i < ops_per_thread; ++i) {
                        const bool is_neg = (i % 5 == 0);
                        auto s0 = pl::sstv2::bench::Clock::now();
                        if (is_neg) {
                            auto g =
                                reader->getValue(ds.missing_keys[rng() % ds.missing_keys.size()]);
                            if (g.hasError() || g.value().has_value()) {
                                std::abort();
                            }
                        } else {
                            auto g = reader->getValue(ds.rows[rng() % ds.rows.size()].all_key);
                            if (g.hasError() || !g.value().has_value()) {
                                std::abort();
                            }
                        }
                        auto s1 = pl::sstv2::bench::Clock::now();
                        lats.push_back(std::chrono::duration<double, std::nano>(s1 - s0).count());
                    }
                });
            }
            for (auto& th : threads) {
                th.join();
            }
            auto t1 = pl::sstv2::bench::Clock::now();
            std::vector<double> all_lats;
            all_lats.reserve(static_cast<size_t>(nthreads) * ops_per_thread);
            for (const auto& v : thread_lats) {
                all_lats.insert(all_lats.end(), v.begin(), v.end());
            }
            const auto ls = pl::sstv2::bench::computeLatency(all_lats);
            const double qps = static_cast<double>(static_cast<size_t>(nthreads) * ops_per_thread) /
                               pl::sstv2::bench::elapsedSec(t0, t1);
            std::printf("    %-8d | %9.1f k/s | %10.0f | %10.0f | %10.0f\n",
                        nthreads,
                        qps / 1e3,
                        ls.mean_ns,
                        ls.p50_ns,
                        ls.p99_ns);
        }

        std::printf(
            "  getPinnable() Zero-Copy Concurrency (80%% Hot Hit + 20%% Bloom Negative):\n");
        std::printf("    %-8s | %-12s | %-10s | %-10s | %-10s\n",
                    "Threads",
                    "Total QPS",
                    "Mean (ns)",
                    "P50 (ns)",
                    "P99 (ns)");
        for (int nthreads : {1, 4, 8, 12}) {
            std::vector<std::vector<double>> thread_lats(static_cast<size_t>(nthreads));
            std::vector<std::thread> threads;
            auto t0 = pl::sstv2::bench::Clock::now();
            for (int t = 0; t < nthreads; ++t) {
                threads.emplace_back([&, t]() {
                    std::mt19937_64 rng(77777ULL + static_cast<uint64_t>(t) * 65537ULL);
                    auto& lats = thread_lats[static_cast<size_t>(t)];
                    lats.reserve(ops_per_thread);
                    pl::sstv2::PinnableValue pv;
                    for (size_t i = 0; i < ops_per_thread; ++i) {
                        const bool is_neg = (i % 5 == 0);
                        auto s0 = pl::sstv2::bench::Clock::now();
                        if (is_neg) {
                            auto g = reader->getPinnable(
                                ds.missing_keys[rng() % ds.missing_keys.size()], &pv);
                            if (g.hasError() || g.value()) {
                                std::abort();
                            }
                        } else {
                            auto g =
                                reader->getPinnable(ds.rows[rng() % ds.rows.size()].all_key, &pv);
                            if (g.hasError() || !g.value() || pv.rawBytes().empty()) {
                                std::abort();
                            }
                        }
                        auto s1 = pl::sstv2::bench::Clock::now();
                        lats.push_back(std::chrono::duration<double, std::nano>(s1 - s0).count());
                    }
                });
            }
            for (auto& th : threads) {
                th.join();
            }
            auto t1 = pl::sstv2::bench::Clock::now();
            std::vector<double> all_lats;
            all_lats.reserve(static_cast<size_t>(nthreads) * ops_per_thread);
            for (const auto& v : thread_lats) {
                all_lats.insert(all_lats.end(), v.begin(), v.end());
            }
            const auto ls = pl::sstv2::bench::computeLatency(all_lats);
            const double qps = static_cast<double>(static_cast<size_t>(nthreads) * ops_per_thread) /
                               pl::sstv2::bench::elapsedSec(t0, t1);
            std::printf("    %-8d | %9.1f k/s | %10.0f | %10.0f | %10.0f\n",
                        nthreads,
                        qps / 1e3,
                        ls.mean_ns,
                        ls.p50_ns,
                        ls.p99_ns);
        }

        // Vectorized columnar sum over DocId (col 1) via scanDataBlocks + decodeUInt64Column
        const std::string uncomp_path =
            local_fs->joinPath(local_fs->joinPath(bench_dir, "None+Pfx4+BF"), "table.key");
        auto uncomp_reader = pl::sstv2::SSTableV2Reader::open(uncomp_path, ropts).value();
        uint64_t doc_sum = 0;
        size_t total_rows = 0;
        auto tc0 = pl::sstv2::bench::Clock::now();
        auto st = uncomp_reader->scanDataBlocks(
            [&](const pl::sstv2::BlockReader& blk) -> pl::Result<bool> {
                auto col = blk.decodeUInt64Column(1);
                if (col.hasError()) {
                    return pl::makeError(std::move(col.error()));
                }
                uint64_t local_sum = 0;
                for (uint64_t v : col.value()) {
                    local_sum += v;
                }
                doc_sum += local_sum;
                total_rows += col.value().size();
                return true;
            });
        auto tc1 = pl::sstv2::bench::Clock::now();
        if (st.hasError() || total_rows != num_rows) {
            std::abort();
        }
        std::printf(
            "  Vectorized ColScan SUM(DocId) (%zu rows): %.2f ms (%.1f M vals/s, sum=%llu)\n",
            total_rows,
            pl::sstv2::bench::elapsedMs(tc0, tc1),
            static_cast<double>(total_rows) / pl::sstv2::bench::elapsedSec(tc0, tc1) / 1e6,
            static_cast<unsigned long long>(doc_sum));

        // Precision column-I/O scanUInt64Column (skips DataTable completely on uncompressed blocks)
        uint64_t prec_sum = 0;
        size_t prec_rows = 0;
        auto tp0 = pl::sstv2::bench::Clock::now();
        auto pst = uncomp_reader->scanUInt64Column(1, [&](std::span<const uint64_t> chunk) -> bool {
            uint64_t ls = 0;
            for (uint64_t v : chunk) {
                ls += v;
            }
            prec_sum += ls;
            prec_rows += chunk.size();
            return true;
        });
        auto tp1 = pl::sstv2::bench::Clock::now();
        if (pst.hasError() || prec_rows != num_rows || prec_sum != doc_sum) {
            std::abort();
        }
        std::printf("  Precision Col-IO scanUInt64Column(DocId): %.2f ms (%.1f M vals/s)\n",
                    pl::sstv2::bench::elapsedMs(tp0, tp1),
                    static_cast<double>(prec_rows) / pl::sstv2::bench::elapsedSec(tp0, tp1) / 1e6);

        // Pattern-aware O(1) aggregate pushdown over DocId (precision column I/O + closed-form sum)
        auto ta0 = pl::sstv2::bench::Clock::now();
        auto agg = uncomp_reader->aggregateUInt64Column(1).value();
        auto ta1 = pl::sstv2::bench::Clock::now();
        if (agg.count != num_rows || static_cast<uint64_t>(agg.sum_u) != doc_sum) {
            std::abort();
        }
        std::printf("  Pushdown aggregateUInt64Column(DocId):    %.2f ms (%.1f M vals/s, min=%llu, "
                    "max=%llu)\n",
                    pl::sstv2::bench::elapsedMs(ta0, ta1),
                    static_cast<double>(agg.count) / pl::sstv2::bench::elapsedSec(ta0, ta1) / 1e6,
                    static_cast<unsigned long long>(agg.min_u),
                    static_cast<unsigned long long>(agg.max_u));

        // Zero-copy mmap scanUInt64Column + aggregateUInt64Column over the same uncompressed file
        pl::sstv2::ReaderOptions mmap_ropts;
        mmap_ropts.fs = mmap_fs;
        mmap_ropts.block_cache = cache;
        auto mmap_reader = pl::sstv2::SSTableV2Reader::open(uncomp_path, mmap_ropts).value();
        uint64_t mmap_scan_sum = 0;
        size_t mmap_scan_rows = 0;
        auto tm0 = pl::sstv2::bench::Clock::now();
        auto mst = mmap_reader->scanUInt64Column(1, [&](std::span<const uint64_t> chunk) -> bool {
            uint64_t ls = 0;
            for (uint64_t v : chunk) {
                ls += v;
            }
            mmap_scan_sum += ls;
            mmap_scan_rows += chunk.size();
            return true;
        });
        auto tm1 = pl::sstv2::bench::Clock::now();
        if (mst.hasError() || mmap_scan_rows != num_rows || mmap_scan_sum != doc_sum) {
            std::abort();
        }
        std::printf("  Mmap Zero-Copy scanUInt64Column(DocId):   %.2f ms (%.1f M vals/s)\n",
                    pl::sstv2::bench::elapsedMs(tm0, tm1),
                    static_cast<double>(mmap_scan_rows) / pl::sstv2::bench::elapsedSec(tm0, tm1) /
                        1e6);

        auto tma0 = pl::sstv2::bench::Clock::now();
        auto magg = mmap_reader->aggregateUInt64Column(1).value();
        auto tma1 = pl::sstv2::bench::Clock::now();
        if (magg.count != num_rows || static_cast<uint64_t>(magg.sum_u) != doc_sum) {
            std::abort();
        }
        std::printf("  Mmap Pushdown aggregateUInt64Column:      %.3f ms (%.1f M vals/s)\n",
                    pl::sstv2::bench::elapsedMs(tma0, tma1),
                    static_cast<double>(magg.count) / pl::sstv2::bench::elapsedSec(tma0, tma1) /
                        1e6);

        // Multi-threaded async write pipeline benchmark (encode_threads = 0 vs 4 vs 8)
        std::printf("\n[8] Multi-Thread Async Write Pipeline (%zu rows)\n", num_rows);
        std::printf("  %-20s | %-8s | %-10s | %-12s | %-10s\n",
                    "Profile",
                    "Threads",
                    "Time (ms)",
                    "Write (k/s)",
                    "DiskSize");
        struct WriteSpec {
            const char* name;
            pl::sstv2::CompressionType comp;
            uint8_t pfx;
        };
        const WriteSpec specs[] = {
            {"None+Pfx0+BF", pl::sstv2::CompressionType::kNone, 0},
            {"Snappy+Pfx4+BF", pl::sstv2::CompressionType::kSnappy, 4},
            {"Zstd+Pfx4+BF", pl::sstv2::CompressionType::kZstd, 4},
        };
        for (const auto& sp : specs) {
            for (size_t th : {size_t{0}, size_t{4}, size_t{8}}) {
                const std::string p = local_fs->joinPath(bench_dir,
                                                         std::string("async_") + sp.name + "_t" +
                                                             std::to_string(th) + ".key");
                pl::sstv2::WriterOptions wo;
                wo.fs = local_fs;
                wo.encode_threads = th;
                wo.config.max_embedded_value_size_in_byte = 4096;
                wo.config.max_data_block_size_soft_limit = 64 * 1024;
                wo.config.max_data_block_size_hard_limit = 256 * 1024;
                wo.config.max_data_block_row_count = 1024;
                wo.config.bloom_filter_keys = {{0, 1}};
                wo.data_block_options.compression = sp.comp;
                wo.data_block_options.max_prefix_compress_rounds = sp.pfx;
                wo.data_block_options.enable_pattern_storage = true;
                wo.index_block_options.max_prefix_compress_rounds = sp.pfx;

                auto tw0 = pl::sstv2::bench::Clock::now();
                auto w = pl::sstv2::SSTableV2Writer::create(p, ds.schema, wo).value();
                for (const auto& r : ds.rows) {
                    if (w->add(r).hasError()) {
                        std::abort();
                    }
                }
                if (w->finish().hasError()) {
                    std::abort();
                }
                auto tw1 = pl::sstv2::bench::Clock::now();
                const uint64_t sz = local_fs->fileSize(p).value();
                std::printf("  %-20s | %-8zu | %10.1f | %12.1f | %10s\n",
                            sp.name,
                            th,
                            pl::sstv2::bench::elapsedMs(tw0, tw1),
                            static_cast<double>(ds.rows.size()) /
                                pl::sstv2::bench::elapsedSec(tw0, tw1) / 1e3,
                            pl::sstv2::bench::formatBytes(sz).c_str());
            }
        }
    }

    std::error_code ec;
    std::filesystem::remove_all(bench_dir, ec);
    return 0;
}
