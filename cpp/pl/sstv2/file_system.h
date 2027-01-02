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

#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>

#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

// Abstract stateless, thread-safe 64-bit random-access file reader.
// Implementations (Local POSIX pread, HDFS hdfsPread, S3 range-GET, etc.) MUST allow
// concurrent calls to readInto() / readExact() from multiple threads without external locking.
class RandomAccessFile {
public:
    virtual ~RandomAccessFile() = default;

    [[nodiscard]] virtual uint64_t size() const = 0;

    // Read exactly `length` bytes starting at `offset` into `dst`.
    virtual Result<Void> readInto(uint64_t offset, char* dst, size_t length) const = 0;

    // Optional zero-copy memory-mapped view of the entire file (empty if unsupported).
    [[nodiscard]] virtual std::string_view mmapView() const noexcept { return {}; }

    // Convenience helper allocating a std::string of `length` bytes.
    virtual Result<std::string> readExact(uint64_t offset, uint64_t length) const {
        if (offset > size() || length > size() - offset) {
            return makeError(StatusCode::kDataCorruption, "read region out of file bounds");
        }
        std::string out(static_cast<size_t>(length), '\0');
        if (length > 0) {
            if (auto r = readInto(offset, out.data(), static_cast<size_t>(length)); r.hasError()) {
                return makeError(std::move(r.error()));
            }
        }
        return out;
    }
};

// Abstract sequential / append-only writable file.
// Matches append-only storage engines (Local FS, HDFS, AFS, object stores).
class WritableFile {
public:
    virtual ~WritableFile() = default;

    // Current logical byte offset (bytes written so far, or initial EOF + appended bytes).
    [[nodiscard]] virtual uint64_t offset() const = 0;

    virtual Result<Void> append(std::string_view data) = 0;
    virtual Result<Void> flush() = 0;
    virtual Result<Void> sync() = 0;
    virtual Result<Void> close() = 0;
};

// Abstract FileSystem interface decoupling SSTableV2 from underlying storage backends.
// Paths are opaque strings so both local POSIX paths ("/data/a.key") and DFS URIs
// ("hdfs://cluster/table/a.key", "s3://bucket/a.key") work seamlessly.
class FileSystem {
public:
    virtual ~FileSystem() = default;

    // Human-readable scheme/backend identifier (e.g., "local", "memory", "hdfs", "s3").
    [[nodiscard]] virtual std::string_view name() const = 0;

    virtual Result<std::shared_ptr<RandomAccessFile>> openRandomAccess(std::string_view path) = 0;

    // Create or truncate a file for sequential writes (creates parent directories as needed).
    virtual Result<std::unique_ptr<WritableFile>> createWritable(std::string_view path) = 0;

    // Open an existing file for append-only writes at EOF (used for metadata append updates).
    // Backends that do not support append (e.g., immutable object stores) may return
    // StatusCode::kNotImplemented.
    virtual Result<std::unique_ptr<WritableFile>> openAppendable(std::string_view path) = 0;

    virtual Result<bool> exists(std::string_view path) = 0;
    virtual Result<uint64_t> fileSize(std::string_view path) = 0;
    virtual Result<Void> createDirectories(std::string_view dir) = 0;
    virtual Result<Void> remove(std::string_view path) = 0;
    virtual Result<Void> rename(std::string_view old_path, std::string_view new_path) = 0;

    // URI-aware path utilities (default implementation handles both POSIX paths and scheme://
    // URIs).
    [[nodiscard]] virtual bool isAbsolutePath(std::string_view path) const;
    [[nodiscard]] virtual std::string parentPath(std::string_view path) const;
    [[nodiscard]] virtual std::string fileName(std::string_view path) const;
    [[nodiscard]] virtual std::string fileStem(std::string_view path) const;
    [[nodiscard]] virtual std::string joinPath(std::string_view dir, std::string_view child) const;
};

using FileSystemPtr = std::shared_ptr<FileSystem>;

// Default POSIX local filesystem implementation (singleton, thread-safe).
FileSystemPtr defaultLocalFileSystem();

// Create a fresh LocalFileSystem instance with optional write buffer size.
FileSystemPtr createLocalFileSystem(size_t write_buffer_size = 64 * 1024);

// Create a LocalFileSystem backed by read-only mmap() for zero-copy random reads and column scans.
FileSystemPtr createMmapLocalFileSystem(size_t write_buffer_size = 64 * 1024);

// Create a thread-safe in-memory FileSystem (useful for unit tests and as a DFS adapter reference).
FileSystemPtr createInMemoryFileSystem();

} // namespace pl::sstv2
