# SSTableV2 Benchmark Baseline

Performance baseline recorded from the standalone benchmark target under release optimization.

## Environment and Command

- CPU: Apple M4 Pro (14 cores)
- Memory: 48 GiB
- OS / Arch: macOS arm64
- Build mode: Release (-O2, sanitizers disabled)
- Checksum backend: ISA-L CRC-64-ECMA (ARM64 PMULL hardware dispatch)
- BloomFilter hash: XXH3-128 single-pass with 256 B stack fast buffer
- BlockCache: 64-shard lock-free-read Epoch-RCU CLOCK cache with zero-refcount lookupWith
- Index tree: Non-leaf IndexBlocks pinned read-only at open time
- Row-level checksum: disabled by default (block-level CRC-64 enabled)

Reproduce:

```bash
bazel build //cpp/pl/sstv2/bench:sstv2_bench --config=release
./bazel-bin/cpp/pl/sstv2/bench/sstv2_bench --rows=200000 --val_size=96
./bazel-bin/cpp/pl/sstv2/bench/sstv2_bench --rows=1000000 --val_size=96
./bazel-bin/cpp/pl/sstv2/bench/sstv2_bench --kv_matrix
```

## Micro-Benchmarks

### Encoding Primitives

| Primitive | Encode / Write | Decode / Read | Notes |
|---|---:|---:|---|
| CRC-64-ECMA (16 MiB x 8) | 33.99 GiB/s | - | 3.68 ms total |
| Varint64 (1M values) | 359.7 M/s | 704.2 M/s | avg 1.20 B/value |
| BitPack 11-bit random (1M values) | 255.5 M/s | 671.9 M/s | 1.49 ns/op random read |
| BitPack 11-bit batch unpack (1M) | - | 2,881.8 M/s | 2.88 B values/s |

### Column Pattern Codecs (100,000 UInt64 Values)

| Workload | Mode | Ratio | Encode (M/s) | Random Get (ns) | Bulk Decode (M/s) |
|---|---|---:|---:|---:|---:|
| Random64 | Mode 0 (None) | 1.00x | 4,918.1 | 3.3 | 432.0 |
| SmallInts (< 50k) | Mode 1 (StreamVByte) | 3.38x | 92.1 | 17.1 | 252.0 |
| Clustered + 2% Outliers | Mode 2 (PFOR) | 7.00x | 86.3 | 7.0 | 319.5 |
| Low Cardinality (32 values) | Mode 3 (Dictionary) | 12.75x | 90.3 | 4.7 | 301.8 |
| Arithmetic Step 7 | Mode 4 (ArithAsc) | 57,142.86x | 269.8 | 3.8 | 443.4 |

### Prefix Compression and BloomFilter

- Prefix compression (10,000 hierarchical URLs): 605.47 KiB -> 59.58 KiB (10.16x), 2.31 ms build, 5.8 ns/op zero-copy segmented comparison.
- BloomFilter (100,000 composite keys, 1% target FPR): 53.4 M/s build (1.87 ms), 19.5 ns/op positive lookup (0 FN), 28.6 ns/op negative lookup, 1.014% observed FPR.

## End-to-End Engine Baselines

Schema: 3 RowKey columns (TenantId UInt32, DocId UInt64, Path String) + Version (128-bit) + Type (UInt8) + 96 B String Value. DataBlock soft limit 64 KiB, max 1,024 rows/block, 64 MiB 64-shard Epoch-RCU CLOCK BlockCache.

### 200,000 Rows (30.14 MiB Logical Raw, 100% BlockCache Resident)

| Profile | Disk Size | Ratio | Write (k/s) | HotGet P50 / P99 (ns) | ColdGet (us) | NegGet (ns) | FullScan (ms) | IterScan (ms) | ColScan (ms) | Verify (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| None+Pfx0+BF | 25.17 MiB | 1.20x | 2,849.4 | 917 / 1,375 | 5.2 | 40 | 28.6 | 27.5 | 4.08 | 26.7 |
| None+Pfx4+BF | 19.93 MiB | 1.51x | 1,565.2 | 916 / 1,375 | 4.4 | 40 | 30.8 | 30.0 | 3.40 | 27.9 |
| None+Pfx4+NoBF | 19.70 MiB | 1.53x | 1,623.7 | 875 / 1,334 | 4.5 | 293 | 30.3 | 29.8 | 3.31 | 28.2 |
| Snappy+Pfx4+BF | 2.32 MiB | 13.00x | 1,571.4 | 916 / 1,291 | 6.3 | 40 | 31.1 | 29.7 | 7.72 | 28.7 |
| Zstd+Pfx4+BF | 976.07 KiB | 31.62x | 1,517.4 | 917 / 1,333 | 8.7 | 37 | 32.5 | 29.6 | 9.55 | 30.3 |
| Mmap+None+Pfx4 | 19.93 MiB | 1.51x | 1,565.6 | 875 / 1,167 | 3.9 | 42 | 28.9 | 29.5 | 2.91 | 26.4 |
| InMem+None+Pfx4 | 19.93 MiB | 1.51x | 1,563.4 | 958 / 1,333 | 3.9 | 45 | 30.2 | 29.7 | 2.99 | 27.7 |

RangeScan (2,000 rows): 0.61 - 0.66 ms across all profiles (0.61 ms on Mmap+None+Pfx4).

### 1,000,000 Rows (150.68 MiB Logical Raw, Active BlockCache Eviction)

| Profile | Disk Size | Ratio | Write (k/s) | MixedGet P50 / P99 (ns) | ColdGet (us) | NegGet (ns) | FullScan (ms) | IterScan (ms) | ColScan (ms) | Verify (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| None+Pfx0+BF | 125.81 MiB | 1.20x | 2,771.9 | 6,458 / 8,416 | 5.5 | 72 | 147.1 | 157.5 | 20.10 | 132.3 |
| None+Pfx4+BF | 99.63 MiB | 1.51x | 1,542.3 | 1,791 / 8,791 | 5.1 | 55 | 147.5 | 156.6 | 16.95 | 136.1 |
| None+Pfx4+NoBF | 98.49 MiB | 1.53x | 1,585.3 | 1,709 / 9,042 | 4.9 | 366 | 147.8 | 158.5 | 17.35 | 135.5 |
| Snappy+Pfx4+BF | 11.58 MiB | 13.02x | 1,540.8 | 1,666 / 10,167 | 6.9 | 67 | 153.0 | 161.7 | 39.39 | 140.1 |
| Zstd+Pfx4+BF | 4.75 MiB | 31.69x | 1,483.5 | 1,667 / 13,375 | 9.0 | 61 | 159.6 | 166.2 | 46.76 | 146.9 |
| Mmap+None+Pfx4 | 99.63 MiB | 1.51x | 1,558.3 | 1,750 / 5,458 | 4.7 | 51 | 140.1 | 148.4 | 15.14 | 127.9 |
| InMem+None+Pfx4 | 99.63 MiB | 1.51x | 1,565.3 | 1,750 / 7,000 | 3.9 | 51 | 143.8 | 152.3 | 15.23 | 131.1 |

RangeScan (2,000 rows): 0.62 - 0.65 ms across all profiles.

## Columnar Scan and Pushdown Aggregation Baseline (DocId UInt64, None+Pfx4+BF)

| API Path | 200,000 Rows | 1,000,000 Rows |
|---|---|---|
| scanDataBlocks + decodeUInt64Column (POSIX) | 2.46 ms (81.4 M vals/s) | 12.99 ms (77.0 M vals/s) |
| scanUInt64Column precision column I/O (POSIX) | 0.70 ms (287.7 M vals/s) | 4.05 ms (247.2 M vals/s) |
| aggregateUInt64Column O(1) pushdown (POSIX) | 0.43 ms (466.8 M vals/s) | 2.15 ms (464.1 M vals/s) |
| scanUInt64Column zero-copy (Mmap) | 0.57 ms (349.5 M vals/s) | 2.83 ms (353.6 M vals/s) |
| aggregateUInt64Column O(1) pushdown (Mmap) | 0.060 ms (3,308.1 M vals/s) | 0.285 ms (3,513.4 M vals/s) |

## Multi-Thread Async Write Pipeline Baseline (encode_threads)

| Profile | Threads | 200,000 Rows (ms / k rows/s) | 1,000,000 Rows (ms / k rows/s) | 1M Disk Size |
|---|---:|---|---|---:|
| None+Pfx0+BF | 0 | 71.8 ms / 2,785.9 k/s | 362.9 ms / 2,755.9 k/s | 125.81 MiB |
| None+Pfx0+BF | 4 | 38.9 ms / 5,147.0 k/s | 186.5 ms / 5,361.4 k/s | 125.81 MiB |
| None+Pfx0+BF | 8 | 37.5 ms / 5,327.3 k/s | 200.1 ms / 4,997.2 k/s | 125.81 MiB |
| Snappy+Pfx4+BF | 0 | 129.0 ms / 1,550.7 k/s | 659.6 ms / 1,516.2 k/s | 11.58 MiB |
| Snappy+Pfx4+BF | 4 | 35.5 ms / 5,635.4 k/s | 179.1 ms / 5,583.2 k/s | 11.58 MiB |
| Snappy+Pfx4+BF | 8 | 40.7 ms / 4,909.7 k/s | 188.9 ms / 5,294.6 k/s | 11.58 MiB |
| Zstd+Pfx4+BF | 0 | 135.0 ms / 1,481.7 k/s | 685.4 ms / 1,459.0 k/s | 4.75 MiB |
| Zstd+Pfx4+BF | 4 | 34.5 ms / 5,798.4 k/s | 174.0 ms / 5,747.8 k/s | 4.75 MiB |
| Zstd+Pfx4+BF | 8 | 38.9 ms / 5,142.3 k/s | 192.2 ms / 5,201.6 k/s | 4.75 MiB |

## Multi-Thread Concurrency Baseline

Workload: Snappy+Pfx4+BF on LocalFileSystem, 64 MiB 64-shard Epoch-RCU CLOCK BlockCache, pinned non-leaf IndexBlocks, 80% random point lookups + 20% missing keys (BloomFilter negative lookups).

### 200,000 Rows (100% DataBlock Cache Hit)

| Threads | get() QPS / P50 / P99 | getValue() QPS / P50 / P99 | getPinnable() QPS / P50 / P99 |
|---:|---|---|---|
| 1 | 1,214.1 k/s / 917 ns / 1,334 ns | 1,360.8 k/s / 833 ns / 1,167 ns | 1,563.7 k/s / 708 ns / 1,083 ns |
| 2 | 2,389.7 k/s / 916 ns / 1,292 ns | - | - |
| 4 | 4,689.1 k/s / 917 ns / 1,292 ns | 5,106.9 k/s / 875 ns / 1,167 ns | 5,958.1 k/s / 709 ns / 1,000 ns |
| 8 | 9,012.2 k/s / 958 ns / 1,292 ns | 9,895.4 k/s / 875 ns / 1,209 ns | 10,905.4 k/s / 791 ns / 1,042 ns |
| 12 | 9,946.4 k/s / 1,041 ns / 2,917 ns | 12,672.9 k/s / 875 ns / 2,625 ns | 11,878.5 k/s / 792 ns / 2,416 ns |

### 1,000,000 Rows (38.4% DataBlock Cache Hit with Disk Reload and Eviction)

| Threads | get() QPS / P50 / P99 | getValue() QPS / P50 / P99 | getPinnable() QPS / P50 / P99 |
|---:|---|---|---|
| 1 | 276.6 k/s / 1,458 ns / 10,083 ns | 278.2 k/s / 1,416 ns / 10,125 ns | 274.4 k/s / 1,292 ns / 11,125 ns |
| 2 | 510.0 k/s / 1,459 ns / 10,750 ns | - | - |
| 4 | 792.9 k/s / 1,708 ns / 17,125 ns | 876.9 k/s / 1,500 ns / 14,667 ns | 892.4 k/s / 1,375 ns / 14,208 ns |
| 8 | 1,253.3 k/s / 1,875 ns / 20,875 ns | 1,300.7 k/s / 1,667 ns / 20,458 ns | 1,354.7 k/s / 1,542 ns / 19,167 ns |
| 12 | 1,572.3 k/s / 2,000 ns / 37,959 ns | 1,616.0 k/s / 1,791 ns / 37,625 ns | 1,647.7 k/s / 1,625 ns / 37,166 ns |

## Key-Value Separation Baseline (50,000 Rows x 1,024 B Values)

| Profile | Disk Size | Ratio | Write (k/s) | HotGet P50 / P99 (ns) | ColdGet (us) | FullScan (ms) | ColScan (ms) | Verify (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Embedded+Zstd | 553.91 KiB | 95.73x | 910.2 | 1,000 / 14,333 | 10.0 | 16.3 | 8.67 | 16.0 |
| KVSep(64B)+Zstd | 48.96 MiB | 1.06x | 1,202.8 | 1,291 / 1,667 | 4.9 | 25.4 | 1.42 | 24.5 |

## Small Value QPS vs Large Value Throughput Matrix

Payload: realistic semi-compressible data (50% structured ASCII + 50% pseudo-random bytes). Point lookups use getPinnable() with 100% existing random keys; large value reads touch every 64-byte cache line to measure real payload throughput.

### Small Value Read/Write QPS (16 B / 64 B / 256 B, 100,000 Rows Each)

| Value | Profile | Disk Size (Ratio) | Write 1T (k/s) | Write 4T (k/s) | Write 4T (MiB/s) | Hot 1T (k/s) | Hot 12T (k/s) | Cold 1T (k/s) | FullScan (MiB/s) |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 16 B | None+Pfx4 (POSIX) | 2.35 MiB (2.83x) | 1,238.7 | 5,100.6 | 340.2 | 1,409.6 | 11,280.2 | 353.1 | 525.7 |
| 16 B | Mmap+None+Pfx4 | 2.35 MiB (2.83x) | 1,392.5 | 5,110.0 | 340.9 | 1,442.6 | 11,781.6 | 462.1 | 532.0 |
| 16 B | Snappy+Pfx4 | 1.50 MiB (4.46x) | 1,364.2 | 4,997.6 | 333.4 | 1,382.6 | 10,990.5 | 169.8 | 505.9 |
| 16 B | Zstd+Pfx4 | 1.23 MiB (5.43x) | 1,279.6 | 4,842.9 | 323.0 | 1,426.1 | 11,741.7 | 141.4 | 496.0 |
| 64 B | None+Pfx4 (POSIX) | 6.78 MiB (1.66x) | 1,493.3 | 5,292.4 | 595.3 | 1,389.1 | 11,774.0 | 273.2 | 776.8 |
| 64 B | Mmap+None+Pfx4 | 6.78 MiB (1.66x) | 1,475.3 | 5,254.9 | 591.1 | 1,421.0 | 11,063.2 | 383.0 | 819.0 |
| 64 B | Snappy+Pfx4 | 4.05 MiB (2.78x) | 1,328.9 | 5,255.5 | 591.1 | 1,403.6 | 12,121.7 | 131.8 | 744.1 |
| 64 B | Zstd+Pfx4 | 3.62 MiB (3.11x) | 1,265.1 | 4,779.8 | 537.6 | 1,429.0 | 11,488.6 | 108.9 | 716.1 |
| 256 B | None+Pfx4 (POSIX) | 25.19 MiB (1.17x) | 1,338.7 | 3,656.4 | 1,080.8 | 1,328.4 | 10,607.7 | 173.7 | 1,647.9 |
| 256 B | Mmap+None+Pfx4 | 25.19 MiB (1.17x) | 1,312.8 | 3,872.6 | 1,144.7 | 1,343.8 | 12,155.1 | 287.2 | 1,830.9 |
| 256 B | Snappy+Pfx4 | 14.16 MiB (2.09x) | 1,260.3 | 4,344.6 | 1,284.2 | 1,388.8 | 10,047.2 | 109.6 | 1,551.1 |
| 256 B | Zstd+Pfx4 | 13.32 MiB (2.22x) | 919.8 | 3,387.4 | 1,001.3 | 1,415.6 | 12,087.1 | 85.3 | 1,464.9 |

### Large Value Read/Write Throughput (4 KiB / 16 KiB / 64 KiB, 128 MiB Raw Values Each)

| Value | Profile | Disk Size (Ratio) | Write 1T (MiB/s) | Write 4T (MiB/s) | Warm 1T (MiB/s) | Warm 12T (GiB/s) | Cold 1T (MiB/s) | FullScan (MiB/s) |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 4 KiB | Embed+None | 128.84 MiB (1.01x) | 2,004.5 | 3,714.6 | 3,990.5 | 26.54 | 506.6 | 5,395.9 |
| 4 KiB | Embed+Snappy | 69.82 MiB (1.86x) | 1,738.0 | 4,092.5 | 3,980.5 | 25.92 | 357.9 | 4,652.4 |
| 4 KiB | Embed+Zstd | 65.33 MiB (1.99x) | 1,054.7 | 3,719.7 | 4,027.7 | 28.62 | 377.9 | 4,746.1 |
| 4 KiB | KVSep256+POSIX | 128.22 MiB (1.01x) | 2,834.3 | 4,483.7 | 2,931.9 | 3.58 | 1,291.9 | 5,144.9 |
| 4 KiB | KVSep256+Mmap | 128.22 MiB (1.01x) | 2,756.1 | 4,224.0 | 4,169.7 | 4.45 | 1,538.4 | 12,065.2 |
| 16 KiB | Embed+None | 128.63 MiB (1.00x) | 2,439.3 | 4,438.2 | 11,719.8 | 76.37 | 1,979.0 | 6,037.7 |
| 16 KiB | Embed+Snappy | 67.95 MiB (1.89x) | 2,113.7 | 4,577.7 | 11,499.9 | 77.86 | 1,454.4 | 5,029.1 |
| 16 KiB | Embed+Zstd | 64.83 MiB (1.98x) | 1,499.0 | 4,723.7 | 11,573.6 | 78.89 | 1,501.7 | 5,163.1 |
| 16 KiB | KVSep256+POSIX | 128.06 MiB (1.00x) | 4,377.8 | 4,579.5 | 7,857.6 | 13.61 | 4,549.1 | 9,144.3 |
| 16 KiB | KVSep256+Mmap | 128.06 MiB (1.00x) | 4,321.1 | 5,074.1 | 11,865.7 | 15.86 | 5,235.8 | 22,316.2 |
| 64 KiB | Embed+None | 128.43 MiB (1.00x) | 3,262.6 | 4,482.8 | 32,540.9 | 175.97 | 7,653.1 | 6,493.4 |
| 64 KiB | Embed+Snappy | 67.49 MiB (1.90x) | 2,887.7 | 5,301.9 | 31,352.5 | 158.29 | 6,059.3 | 5,301.0 |
| 64 KiB | Embed+Zstd | 64.54 MiB (1.98x) | 2,094.8 | 5,152.5 | 32,598.7 | 159.61 | 5,645.4 | 4,829.0 |
| 64 KiB | KVSep256+POSIX | 128.02 MiB (1.00x) | 2,494.6 | 1,338.0 | 14,138.7 | 48.12 | 8,874.4 | 10,214.1 |
| 64 KiB | KVSep256+Mmap | 128.02 MiB (1.00x) | 920.2 | 1,143.2 | 16,626.3 | 57.12 | 7,800.9 | 14,204.4 |

## Performance Conclusions and Profile Selection

### Peak Capability Summary

- Single-thread hot point lookup: 1.56M QPS (P50 708 ns, Mean 623 ns) via getPinnable() with 80% hot hits + 20% Bloom negatives; 1.33M - 1.44M QPS on 100% existing small-value hits across 16 B - 256 B.
- Multi-thread hot point lookup (12 threads): 12.67M QPS via getValue() and 11.88M - 12.16M QPS via getPinnable() on the 64-shard Epoch-RCU BlockCache.
- Cold point lookup (no BlockCache): 3.9 us on Mmap+None+Pfx4 (up to 462 k/s for 16 B values), 4.4 us on POSIX None+Pfx4, 6.3 us on Snappy+Pfx4.
- Negative key rejection: 37 - 42 ns via single-pass XXH3-128 BloomFilter (1% target FPR).
- Multi-thread write throughput (4 encode threads): up to 5.75M rows/s on 1M rows with Zstd+Pfx4+BF (31.69x compression in 174 ms), and 4.1 - 5.3 GiB/s payload throughput on 4 KiB - 64 KiB values.
- Columnar scan and pushdown (1M UInt64 values): 353.6 M vals/s via Mmap zero-copy scanUInt64Column(), and 3.51 B vals/s (0.285 ms) via Mmap O(1) pushdown aggregateUInt64Column().
- Encoding primitives: 33.99 GiB/s CRC-64-ECMA (ISA-L PMULL) and 2.88 B vals/s BitPack batch unpack.

### Small Value vs Large Value Trade-Offs

- Small values (16 B - 256 B): Hot read QPS is nearly invariant to value size (11M - 12.2M QPS at 12 threads) because lookup cost is dominated by binary search and pattern decoding. With 4 encode threads, Snappy/Zstd compression latency is hidden behind parallel block encoding, and at 256 B Snappy+Pfx4 exceeds uncompressed write speed (4.34M rows/s) by halving physical write volume.
- Large values (4 KiB - 64 KiB), cold random reads and scans: KV separation (KVSep256+Mmap) outperforms embedded blocks by 2.6x - 4.3x on cold random reads (1.54 GiB/s at 4 KiB, 5.24 GiB/s at 16 KiB) and 2.2x - 3.7x on sequential full scans (12.07 - 22.32 GiB/s), avoiding whole-block read amplification, block CRC over large payloads, and decompression.
- Large values (4 KiB - 64 KiB), warm cache-resident reads and 64 KiB writes: Embedded blocks pinned in BlockCache allow true zero-copy getPinnable() scaling up to 28.6 / 78.9 / 176.0 GiB/s at 12 threads, and Embed+Snappy achieves 5.30 GiB/s 4-thread writes at 64 KiB while cutting storage footprint nearly in half. KVSep 12-thread hot reads are bounded by ValueFileReader shared_mutex lookups and per-read copies into PinnableValue, and 64 KiB KVSep writes trigger per-row write() flushes against the 64 KiB LocalWritableFile buffer.

### Recommended Production Profiles

- High-QPS online KV (small values, hot working set): Snappy+Pfx4+BF or Zstd+Pfx4+BF, encode_threads = 4, Epoch-RCU BlockCache sized to the hot set, getPinnable() or getValue().
- Low-latency cold reads and heavy columnar analytics: None+Pfx4+BF with createMmapLocalFileSystem(), scanUInt64Column(), and aggregateUInt64Column().
- Large values (>= 1 KiB) with cold random reads or key-only column scans: KV separation (max_embedded_value_size_in_byte = 64 - 256) with MmapLocalFileSystem; use Embedded+Snappy/Zstd when large values are hot in BlockCache or storage compression ratio is prioritized.
