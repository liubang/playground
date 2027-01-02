# SSTableV2

C++20 structured key-value storage format supporting columnar block layout, zero-decompression pattern storage, multi-round prefix compression, key-value separation, post-order multi-level indexing, and pluggable filesystems.

## Layout

A logical table is stored in a key file and zero or more value files (many-to-many):

```
Key File:
  [DataBlock / IndexBlock ... (post-order)] [RootIndexBlock]
  [BloomFilter 0 .. N-1]
  [Configuration] [Schema] [Statistics] [Compatibility] [UserDefinedData]
  [Locator]
  [Tail (32 bytes, magic "SST\0", version 2)]
```

Sections after the root index may appear in any order with arbitrary padding between them. Updating metadata or Bloom filters appends new sections, a new Locator, and a new Tail at EOF without rewriting data blocks.

## Modules

- encoding.h, encoding.cpp: 7-bit little-endian varint64, ZigZag signed encoding, LSB-first bit-packed random-access bitstreams, and CRC-64-ECMA checksums.
- types.h, types.cpp: 23 data types covering None, Bool, signed and unsigned 8-64 bit integers, Float, Double, LongDouble, nanosecond Time, 128-bit Version, String, U16String, U32String, Binary, non-nested dynamic Array and Map, and internal DataBlock/IndexBlock tags.
- schema.h, schema.cpp: ExternalSchema to InternalSchema conversion, RowFlag bitfields (data type, checksum bit, inline bool bit), key ordering comparators, and row-level CRC-64 calculation.
- pattern.h, pattern.cpp: Seven random-access column patterns — Mode 0 (raw), Mode 1 (Stream VByte with 1-byte small-integer optimization and 128-item checkpoints), Mode 2 (PFOR with Base, Data, and Exception streams), Mode 3 (Dictionary), Mode 4 and Mode 5 (equal-step ascending and descending progressions with O(1) direct lookup and O(1) closed-form range aggregation), and Mode 100 (Compound pattern for multi-subcolumn units).
- prefix_compress.h, prefix_compress.cpp: Up to 15 rounds of LCP polyline local-minima prefix extraction and zero-copy segmented byte comparison.
- block.h, block.cpp: Unified 52-byte header (DTBK, IXBK, ROOT), DataTable (prefix-compressed pool and sorted/deduplicated embedded values), columnar pattern units, optional duplicate RowKey bitmap, varint offset table, zero-copy borrowed block opening over mmap slices, specialized leading-integral prefix binary search, and optional Snappy/Zstd payload compression.
- block_cache.h, block_cache.cpp: Sharded lock-free-read Epoch-RCU CLOCK cache with per-thread hit/miss accounting and zero-refcount lookupWith execution for decoded BlockReader instances shared across multiple readers with byte-budget eviction.
- bloom_filter.h, bloom_filter.cpp: Single-pass XXH3-128 double-hashed Bloom filters with 36-byte headers (BLOM) and CRC-64 verification.
- metadata.h, metadata.cpp: Map-encoded Configuration, Schema, Statistics, Compatibility, UserDefinedData, Locator (LOCA), and 32-byte Tail codecs.
- file_system.h, file_system.cpp: Abstract RandomAccessFile, WritableFile, and FileSystem interfaces with URI-aware path helpers, default LocalFileSystem (stateless pread and buffered writes), optional MmapLocalFileSystem (zero-copy mmap reads), and InMemoryFileSystem.
- value_file.h, value_file.cpp: Sequential value file writer with optional size rotation and thread-safe random-access value file reader (decoded and zero-copy raw byte reads).
- writer.h, writer.cpp: SSTableV2Writer enforcing strict key order, embedded/external value placement by size threshold, soft/hard block size and row count limits, optional multi-threaded async DataBlock encoding pipeline with in-order commit, post-order index tree construction, multi-key statistics, and Bloom filters.
- reader.h, reader.cpp: Thread-safe SSTableV2Reader with resident RootIndex, optional pinned non-leaf IndexBlocks, optional BlockCache, zero-copy PinnableValue point lookup (getPinnable), value-only lookup (getValue), pull-based Iterator (seek, next, bitmap-accelerated skipCurrentRowKey), buffered sequential full scan, index-bounded range scan, precision column-I/O scanUInt64Column and pattern-aware aggregateUInt64Column, append-only metadata updates, and single-pass integrity verification.

## Usage

```cpp
pl::sstv2::ExternalSchema schema;
schema.row_key_columns = {
    {"TenantId", pl::sstv2::DataType::kUInt32, true},
    {"RowKey", pl::sstv2::DataType::kString, true},
};
schema.checksum_key = {0, 1};

pl::sstv2::WriterOptions opts;
opts.config.max_embedded_value_size_in_byte = 64;
opts.config.bloom_filter_keys = {{0, 1}};
opts.data_block_options.max_prefix_compress_rounds = 4;

auto writer = pl::sstv2::SSTableV2Writer::create("/tmp/table.key", schema, opts).value();
pl::sstv2::UserRow row;
row.all_key = {
    pl::sstv2::Value::fromUInt32(1),
    pl::sstv2::Value::fromString("user/alice"),
    pl::sstv2::Value::fromVersion({100, 0}),
    pl::sstv2::Value::fromUInt8(0),
};
row.value = pl::sstv2::Value::fromString("payload");
writer->add(row);
writer->finish();

auto reader = pl::sstv2::SSTableV2Reader::open("/tmp/table.key").value();
auto got = reader->get(row.all_key);
auto report = reader->verify();
```

Custom distributed filesystems plug in by implementing RandomAccessFile, WritableFile, and FileSystem, then passing the FileSystemPtr through WriterOptions::fs and SSTableV2Reader::open.

## Build and Test

```bash
bazel test //cpp/pl/sstv2/...
bazel test //cpp/pl/sstv2/... --config=release
```

## Benchmarks

Run the standalone release benchmark:

```bash
bazel build //cpp/pl/sstv2/bench:sstv2_bench --config=release
./bazel-bin/cpp/pl/sstv2/bench/sstv2_bench --rows=200000 --val_size=96
```

Recorded baseline numbers are maintained in [BENCHMARK.md](BENCHMARK.md).
