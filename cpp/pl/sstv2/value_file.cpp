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

#include "cpp/pl/sstv2/value_file.h"

#include <mutex>

namespace pl::sstv2 {

ValueFileWriter::ValueFileWriter(std::string dir,
                                 std::string base_prefix,
                                 uint64_t max_file_size,
                                 FileSystemPtr fs,
                                 bool sync_on_close)
    : fs_(fs ? std::move(fs) : defaultLocalFileSystem()),
      dir_(std::move(dir)),
      base_prefix_(std::move(base_prefix)),
      max_file_size_(max_file_size),
      sync_on_close_(sync_on_close) {}

Result<Void> ValueFileWriter::closeCurrentFile() {
    if (!file_) {
        RETURN_VOID;
    }
    if (sync_on_close_) {
        if (auto r = file_->sync(); r.hasError()) {
            (void)file_->close();
            file_.reset();
            return r;
        }
    }
    auto res = file_->close();
    file_.reset();
    return res;
}

Result<Void> ValueFileWriter::openNextFile() {
    if (auto r = closeCurrentFile(); r.hasError()) {
        return r;
    }

    current_filename_ = (max_file_size_ == 0 && file_seq_ == 0)
                            ? base_prefix_
                            : (base_prefix_ + "." + std::to_string(file_seq_));
    ++file_seq_;

    const std::string full_path = fs_->joinPath(dir_, current_filename_);
    auto opened = fs_->createWritable(full_path);
    if (opened.hasError()) {
        return makeError(std::move(opened.error()));
    }
    file_ = std::move(opened.value());
    RETURN_VOID;
}

Result<ValuePointer> ValueFileWriter::append(const Value& value) {
    std::string payload;
    value.encodePayload(&payload);

    if (!file_ || (max_file_size_ > 0 && file_->offset() > 0 &&
                   file_->offset() + payload.size() > max_file_size_)) {
        if (auto r = openNextFile(); r.hasError()) {
            return makeError(std::move(r.error()));
        }
    }

    const uint64_t offset = file_->offset();
    if (auto r = file_->append(payload); r.hasError()) {
        return makeError(std::move(r.error()));
    }
    return ValuePointer{current_filename_, offset, payload.size()};
}

Result<Void> ValueFileWriter::finish() {
    return closeCurrentFile();
}

ValueFileReader::ValueFileReader(std::string value_dir, FileSystemPtr fs)
    : fs_(fs ? std::move(fs) : defaultLocalFileSystem()), value_dir_(std::move(value_dir)) {}

Result<std::shared_ptr<RandomAccessFile>> ValueFileReader::getOrOpen(
    const std::string& filename) const {
    {
        std::shared_lock<std::shared_mutex> lock(mutex_);
        auto it = open_files_.find(filename);
        if (it != open_files_.end()) {
            return it->second;
        }
    }

    const std::string full_path =
        fs_->isAbsolutePath(filename) ? filename : fs_->joinPath(value_dir_, filename);
    auto opened = fs_->openRandomAccess(full_path);
    if (opened.hasError()) {
        return makeError(std::move(opened.error()));
    }

    std::unique_lock<std::shared_mutex> lock(mutex_);
    auto [it, _] = open_files_.emplace(filename, std::move(opened.value()));
    return it->second;
}

Result<Value> ValueFileReader::read(DataType type,
                                    const std::string& filename,
                                    uint64_t offset,
                                    uint64_t length) const {
    auto file_res = getOrOpen(filename);
    if (file_res.hasError()) {
        return makeError(std::move(file_res.error()));
    }
    auto raw = file_res.value()->readExact(offset, length);
    if (raw.hasError()) {
        return makeError(std::move(raw.error()));
    }
    return Value::decodePayload(type, raw.value());
}

Result<Void> ValueFileReader::readRaw(const std::string& filename,
                                      uint64_t offset,
                                      uint64_t length,
                                      std::string* dst) const {
    auto file_res = getOrOpen(filename);
    if (file_res.hasError()) {
        return makeError(std::move(file_res.error()));
    }
    const auto& f = file_res.value();
    if (offset > f->size() || length > f->size() - offset) {
        return makeError(StatusCode::kDataCorruption, "value file read out of bounds");
    }
    dst->resize(static_cast<size_t>(length));
    if (length > 0) {
        return f->readInto(offset, dst->data(), static_cast<size_t>(length));
    }
    RETURN_VOID;
}

} // namespace pl::sstv2
