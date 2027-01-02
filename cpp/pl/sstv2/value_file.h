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

#include <cstdint>
#include <memory>
#include <shared_mutex>
#include <string>
#include <unordered_map>

#include "cpp/pl/sstv2/file_system.h"
#include "cpp/pl/sstv2/types.h"
#include "cpp/pl/status/result.h"

namespace pl::sstv2 {

struct ValuePointer {
    std::string filename; // Logical filename stored in Key file (basename relative to value_dir)
    uint64_t offset{0};
    uint64_t length{0};
};

// Chapter 9: Value file writer supporting many-to-many Key-to-Value files, rotation,
// and pluggable FileSystem backends (local FS by default, DFS via custom FileSystem).
class ValueFileWriter {
public:
    ValueFileWriter(std::string dir,
                    std::string base_prefix,
                    uint64_t max_file_size = 0,
                    FileSystemPtr fs = nullptr,
                    bool sync_on_close = false);
    ~ValueFileWriter() = default;

    ValueFileWriter(const ValueFileWriter&) = delete;
    ValueFileWriter& operator=(const ValueFileWriter&) = delete;

    // Append a Value payload in arrival order (no sorting/dedup per Chapter 9).
    Result<ValuePointer> append(const Value& value);

    // Flush (and optionally sync) and close current open value file.
    Result<Void> finish();

private:
    Result<Void> openNextFile();
    Result<Void> closeCurrentFile();

    FileSystemPtr fs_;
    std::string dir_;
    std::string base_prefix_;
    uint64_t max_file_size_{0};
    bool sync_on_close_{false};
    uint64_t file_seq_{0};
    std::string current_filename_;
    std::unique_ptr<WritableFile> file_;
};

// Chapter 9: Thread-safe random-access reader across one or more Value files via FileSystem.
class ValueFileReader {
public:
    explicit ValueFileReader(std::string value_dir, FileSystemPtr fs = nullptr);
    ~ValueFileReader() = default;

    ValueFileReader(const ValueFileReader&) = delete;
    ValueFileReader& operator=(const ValueFileReader&) = delete;

    Result<Value> read(DataType type,
                       const std::string& filename,
                       uint64_t offset,
                       uint64_t length) const;

    // Read raw value payload bytes into caller-supplied buffer (for zero-alloc reuse).
    Result<Void> readRaw(const std::string& filename,
                         uint64_t offset,
                         uint64_t length,
                         std::string* dst) const;

private:
    Result<std::shared_ptr<RandomAccessFile>> getOrOpen(const std::string& filename) const;

    FileSystemPtr fs_;
    std::string value_dir_;
    mutable std::shared_mutex mutex_;
    mutable std::unordered_map<std::string, std::shared_ptr<RandomAccessFile>> open_files_;
};

} // namespace pl::sstv2
