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

#include "cpp/pl/sstv2/file_system.h"

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <mutex>
#include <shared_mutex>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>

namespace pl::sstv2 {

namespace {

std::string errnoMsg(const std::string& prefix, int err) {
    return prefix + ": " + std::strerror(err);
}

// Extract the byte index right after "scheme://authority" (or 0 if no URI scheme).
size_t uriRootEnd(std::string_view path) {
    const size_t scheme_pos = path.find("://");
    if (scheme_pos == std::string_view::npos) {
        return 0;
    }
    const size_t after_scheme = scheme_pos + 3;
    const size_t slash = path.find('/', after_scheme);
    return (slash == std::string_view::npos) ? path.size() : slash;
}

// RAII POSIX file descriptor wrapper.
class UniqueFd {
public:
    UniqueFd() = default;
    explicit UniqueFd(int fd) : fd_(fd) {}
    ~UniqueFd() {
        if (fd_ >= 0) {
            ::close(fd_);
            fd_ = -1;
        }
    }

    UniqueFd(const UniqueFd&) = delete;
    UniqueFd& operator=(const UniqueFd&) = delete;

    UniqueFd(UniqueFd&& other) noexcept : fd_(other.fd_) { other.fd_ = -1; }
    UniqueFd& operator=(UniqueFd&& other) noexcept {
        if (this != &other) {
            if (fd_ >= 0) {
                ::close(fd_);
            }
            fd_ = other.fd_;
            other.fd_ = -1;
        }
        return *this;
    }

    [[nodiscard]] int get() const { return fd_; }
    [[nodiscard]] bool valid() const { return fd_ >= 0; }

    Result<Void> close() {
        if (fd_ < 0) {
            RETURN_VOID;
        }
        const int rc = ::close(fd_);
        fd_ = -1;
        if (rc != 0) {
            return makeError(StatusCode::kIOError, errnoMsg("close failed", errno));
        }
        RETURN_VOID;
    }

private:
    int fd_{-1};
};

// LocalFileSystem (POSIX pread + buffered write).

class LocalRandomAccessFile final : public RandomAccessFile {
public:
    LocalRandomAccessFile(UniqueFd fd, uint64_t size) : fd_(std::move(fd)), file_size_(size) {}

    [[nodiscard]] uint64_t size() const override { return file_size_; }

    Result<Void> readInto(uint64_t offset, char* dst, size_t length) const override {
        if (offset > file_size_ || length > file_size_ - offset) {
            return makeError(StatusCode::kDataCorruption, "read region out of file bounds");
        }
        size_t done = 0;
        while (done < length) {
            const ssize_t n =
                ::pread(fd_.get(), dst + done, length - done, static_cast<off_t>(offset + done));
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return makeError(StatusCode::kIOError, errnoMsg("pread failed", errno));
            }
            if (n == 0) {
                return makeError(StatusCode::kDataCorruption, "unexpected EOF during pread");
            }
            done += static_cast<size_t>(n);
        }
        RETURN_VOID;
    }

private:
    UniqueFd fd_;
    uint64_t file_size_{0};
};

class LocalWritableFile final : public WritableFile {
public:
    LocalWritableFile(UniqueFd fd, uint64_t initial_offset, size_t buffer_size)
        : fd_(std::move(fd)), offset_(initial_offset), buffer_limit_(buffer_size) {
        buffer_.reserve(buffer_limit_);
    }

    ~LocalWritableFile() override {
        if (fd_.valid()) {
            (void)close();
        }
    }

    [[nodiscard]] uint64_t offset() const override { return offset_; }

    Result<Void> append(std::string_view data) override {
        if (data.empty()) {
            RETURN_VOID;
        }
        if (buffer_.size() + data.size() <= buffer_limit_) {
            buffer_.append(data);
            offset_ += data.size();
            RETURN_VOID;
        }
        if (!buffer_.empty()) {
            if (auto r = writeAllRaw(buffer_.data(), buffer_.size()); r.hasError()) {
                return r;
            }
            buffer_.clear();
        }
        if (data.size() >= buffer_limit_) {
            if (auto r = writeAllRaw(data.data(), data.size()); r.hasError()) {
                return r;
            }
        } else {
            buffer_.append(data);
        }
        offset_ += data.size();
        RETURN_VOID;
    }

    Result<Void> flush() override {
        if (!buffer_.empty()) {
            if (auto r = writeAllRaw(buffer_.data(), buffer_.size()); r.hasError()) {
                return r;
            }
            buffer_.clear();
        }
        RETURN_VOID;
    }

    Result<Void> sync() override {
        if (auto r = flush(); r.hasError()) {
            return r;
        }
        if (::fsync(fd_.get()) != 0) {
            return makeError(StatusCode::kIOError, errnoMsg("fsync failed", errno));
        }
        RETURN_VOID;
    }

    Result<Void> close() override {
        if (!fd_.valid()) {
            RETURN_VOID;
        }
        auto flush_res = flush();
        auto close_res = fd_.close();
        if (flush_res.hasError()) {
            return flush_res;
        }
        return close_res;
    }

private:
    Result<Void> writeAllRaw(const char* data, size_t len) {
        size_t done = 0;
        while (done < len) {
            const ssize_t n = ::write(fd_.get(), data + done, len - done);
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return makeError(StatusCode::kIOError, errnoMsg("write failed", errno));
            }
            done += static_cast<size_t>(n);
        }
        RETURN_VOID;
    }

    UniqueFd fd_;
    uint64_t offset_{0};
    size_t buffer_limit_{64 * 1024};
    std::string buffer_;
};

class MmapRandomAccessFile final : public RandomAccessFile {
public:
    MmapRandomAccessFile(const char* base, uint64_t size) : base_(base), file_size_(size) {}

    ~MmapRandomAccessFile() override {
        if (base_ != nullptr && file_size_ > 0) {
            ::munmap(const_cast<char*>(base_), static_cast<size_t>(file_size_));
            base_ = nullptr;
        }
    }

    MmapRandomAccessFile(const MmapRandomAccessFile&) = delete;
    MmapRandomAccessFile& operator=(const MmapRandomAccessFile&) = delete;

    [[nodiscard]] uint64_t size() const override { return file_size_; }

    [[nodiscard]] std::string_view mmapView() const noexcept override {
        return (base_ != nullptr && file_size_ > 0)
                   ? std::string_view(base_, static_cast<size_t>(file_size_))
                   : std::string_view{};
    }

    Result<Void> readInto(uint64_t offset, char* dst, size_t length) const override {
        if (offset > file_size_ || length > file_size_ - offset) {
            return makeError(StatusCode::kDataCorruption, "read region out of file bounds");
        }
        if (length > 0) {
            std::memcpy(dst, base_ + offset, length);
        }
        RETURN_VOID;
    }

private:
    const char* base_{nullptr};
    uint64_t file_size_{0};
};

class LocalFileSystem final : public FileSystem {
public:
    explicit LocalFileSystem(size_t write_buffer_size, bool use_mmap = false)
        : write_buffer_size_(write_buffer_size), use_mmap_(use_mmap) {}

    [[nodiscard]] std::string_view name() const override {
        return use_mmap_ ? "local_mmap" : "local";
    }

    Result<std::shared_ptr<RandomAccessFile>> openRandomAccess(std::string_view path) override {
        const std::string p(path);
        const int fd = ::open(p.c_str(), O_RDONLY);
        if (fd < 0) {
            return makeError(StatusCode::kIOError,
                             errnoMsg("open for read failed (" + p + ")", errno));
        }
        UniqueFd ufd(fd);
        struct stat st{};
        if (::fstat(fd, &st) != 0) {
            return makeError(StatusCode::kIOError, errnoMsg("fstat failed", errno));
        }
        const uint64_t file_size = static_cast<uint64_t>(st.st_size);
        if (use_mmap_ && file_size > 0) {
            void* mapped =
                ::mmap(nullptr, static_cast<size_t>(file_size), PROT_READ, MAP_PRIVATE, fd, 0);
            if (mapped != MAP_FAILED) {
                return std::shared_ptr<RandomAccessFile>(std::make_shared<MmapRandomAccessFile>(
                    static_cast<const char*>(mapped), file_size));
            }
        }
        return std::shared_ptr<RandomAccessFile>(
            std::make_shared<LocalRandomAccessFile>(std::move(ufd), file_size));
    }

    Result<std::unique_ptr<WritableFile>> createWritable(std::string_view path) override {
        const std::string parent = parentPath(path);
        if (!parent.empty()) {
            if (auto r = createDirectories(parent); r.hasError()) {
                return makeError(std::move(r.error()));
            }
        }
        const std::string p(path);
        const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) {
            return makeError(StatusCode::kIOError,
                             errnoMsg("open for write failed (" + p + ")", errno));
        }
        return std::unique_ptr<WritableFile>(
            std::make_unique<LocalWritableFile>(UniqueFd(fd), 0, write_buffer_size_));
    }

    Result<std::unique_ptr<WritableFile>> openAppendable(std::string_view path) override {
        const std::string p(path);
        const int fd = ::open(p.c_str(), O_WRONLY | O_APPEND);
        if (fd < 0) {
            return makeError(StatusCode::kIOError,
                             errnoMsg("open for append failed (" + p + ")", errno));
        }
        UniqueFd ufd(fd);
        struct stat st{};
        if (::fstat(fd, &st) != 0) {
            return makeError(StatusCode::kIOError, errnoMsg("fstat failed", errno));
        }
        return std::unique_ptr<WritableFile>(std::make_unique<LocalWritableFile>(
            std::move(ufd), static_cast<uint64_t>(st.st_size), write_buffer_size_));
    }

    Result<bool> exists(std::string_view path) override {
        std::error_code ec;
        const bool ex = std::filesystem::exists(std::filesystem::path(path), ec);
        if (ec) {
            return makeError(StatusCode::kIOError, "exists failed: " + ec.message());
        }
        return ex;
    }

    Result<uint64_t> fileSize(std::string_view path) override {
        const std::string p(path);
        struct stat st{};
        if (::stat(p.c_str(), &st) != 0) {
            return makeError(StatusCode::kIOError, errnoMsg("stat failed (" + p + ")", errno));
        }
        return static_cast<uint64_t>(st.st_size);
    }

    Result<Void> createDirectories(std::string_view dir) override {
        if (dir.empty()) {
            RETURN_VOID;
        }
        std::error_code ec;
        if (!std::filesystem::exists(std::filesystem::path(dir), ec)) {
            std::filesystem::create_directories(std::filesystem::path(dir), ec);
            if (ec) {
                return makeError(StatusCode::kIOError,
                                 "create_directories failed: " + ec.message());
            }
        }
        RETURN_VOID;
    }

    Result<Void> remove(std::string_view path) override {
        std::error_code ec;
        std::filesystem::remove(std::filesystem::path(path), ec);
        if (ec) {
            return makeError(StatusCode::kIOError, "remove failed: " + ec.message());
        }
        RETURN_VOID;
    }

    Result<Void> rename(std::string_view old_path, std::string_view new_path) override {
        std::error_code ec;
        std::filesystem::rename(
            std::filesystem::path(old_path), std::filesystem::path(new_path), ec);
        if (ec) {
            return makeError(StatusCode::kIOError, "rename failed: " + ec.message());
        }
        RETURN_VOID;
    }

private:
    size_t write_buffer_size_{64 * 1024};
    bool use_mmap_{false};
};

// InMemoryFileSystem (DFS adapter reference and zero-disk testing backend).

struct MemFileEntry {
    mutable std::shared_mutex mu;
    std::string data;
};

class InMemoryRandomAccessFile final : public RandomAccessFile {
public:
    InMemoryRandomAccessFile(std::shared_ptr<MemFileEntry> entry, uint64_t snapshot_size)
        : entry_(std::move(entry)), snapshot_size_(snapshot_size) {}

    [[nodiscard]] uint64_t size() const override { return snapshot_size_; }

    Result<Void> readInto(uint64_t offset, char* dst, size_t length) const override {
        if (offset > snapshot_size_ || length > snapshot_size_ - offset) {
            return makeError(StatusCode::kDataCorruption, "read region out of memory file bounds");
        }
        std::shared_lock<std::shared_mutex> lock(entry_->mu);
        if (offset + length > entry_->data.size()) {
            return makeError(StatusCode::kDataCorruption, "memory file truncated concurrently");
        }
        if (length > 0) {
            std::memcpy(dst, entry_->data.data() + offset, length);
        }
        RETURN_VOID;
    }

private:
    std::shared_ptr<MemFileEntry> entry_;
    uint64_t snapshot_size_{0};
};

class InMemoryWritableFile final : public WritableFile {
public:
    InMemoryWritableFile(std::shared_ptr<MemFileEntry> entry, uint64_t initial_offset)
        : entry_(std::move(entry)), offset_(initial_offset) {}

    [[nodiscard]] uint64_t offset() const override { return offset_; }

    Result<Void> append(std::string_view data) override {
        if (closed_) {
            return makeError(StatusCode::kIOError, "memory file already closed");
        }
        if (!data.empty()) {
            std::unique_lock<std::shared_mutex> lock(entry_->mu);
            entry_->data.append(data);
            offset_ = entry_->data.size();
        }
        RETURN_VOID;
    }

    Result<Void> flush() override { RETURN_VOID; }
    Result<Void> sync() override { RETURN_VOID; }
    Result<Void> close() override {
        closed_ = true;
        RETURN_VOID;
    }

private:
    std::shared_ptr<MemFileEntry> entry_;
    uint64_t offset_{0};
    bool closed_{false};
};

class InMemoryFileSystem final : public FileSystem {
public:
    [[nodiscard]] std::string_view name() const override { return "memory"; }

    Result<std::shared_ptr<RandomAccessFile>> openRandomAccess(std::string_view path) override {
        std::shared_lock<std::shared_mutex> lock(mu_);
        auto it = files_.find(std::string(path));
        if (it == files_.end()) {
            return makeError(StatusCode::kIOError, "memory file not found: " + std::string(path));
        }
        std::shared_lock<std::shared_mutex> flock(it->second->mu);
        const uint64_t sz = it->second->data.size();
        return std::shared_ptr<RandomAccessFile>(
            std::make_shared<InMemoryRandomAccessFile>(it->second, sz));
    }

    Result<std::unique_ptr<WritableFile>> createWritable(std::string_view path) override {
        auto entry = std::make_shared<MemFileEntry>();
        {
            std::unique_lock<std::shared_mutex> lock(mu_);
            files_[std::string(path)] = entry;
        }
        return std::unique_ptr<WritableFile>(
            std::make_unique<InMemoryWritableFile>(std::move(entry), 0));
    }

    Result<std::unique_ptr<WritableFile>> openAppendable(std::string_view path) override {
        std::shared_lock<std::shared_mutex> lock(mu_);
        auto it = files_.find(std::string(path));
        if (it == files_.end()) {
            return makeError(StatusCode::kIOError,
                             "memory file not found for append: " + std::string(path));
        }
        std::shared_lock<std::shared_mutex> flock(it->second->mu);
        const uint64_t sz = it->second->data.size();
        return std::unique_ptr<WritableFile>(
            std::make_unique<InMemoryWritableFile>(it->second, sz));
    }

    Result<bool> exists(std::string_view path) override {
        std::shared_lock<std::shared_mutex> lock(mu_);
        return files_.find(std::string(path)) != files_.end();
    }

    Result<uint64_t> fileSize(std::string_view path) override {
        std::shared_lock<std::shared_mutex> lock(mu_);
        auto it = files_.find(std::string(path));
        if (it == files_.end()) {
            return makeError(StatusCode::kIOError, "memory file not found: " + std::string(path));
        }
        std::shared_lock<std::shared_mutex> flock(it->second->mu);
        return static_cast<uint64_t>(it->second->data.size());
    }

    Result<Void> createDirectories(std::string_view /*dir*/) override { RETURN_VOID; }

    Result<Void> remove(std::string_view path) override {
        std::unique_lock<std::shared_mutex> lock(mu_);
        files_.erase(std::string(path));
        RETURN_VOID;
    }

    Result<Void> rename(std::string_view old_path, std::string_view new_path) override {
        std::unique_lock<std::shared_mutex> lock(mu_);
        auto it = files_.find(std::string(old_path));
        if (it == files_.end()) {
            return makeError(StatusCode::kIOError,
                             "memory file not found for rename: " + std::string(old_path));
        }
        files_[std::string(new_path)] = std::move(it->second);
        files_.erase(it);
        RETURN_VOID;
    }

private:
    std::shared_mutex mu_;
    std::unordered_map<std::string, std::shared_ptr<MemFileEntry>> files_;
};

} // namespace

// FileSystem default URI-aware path utilities.

bool FileSystem::isAbsolutePath(std::string_view path) const {
    if (path.empty()) {
        return false;
    }
    return path.front() == '/' || path.find("://") != std::string_view::npos;
}

std::string FileSystem::parentPath(std::string_view path) const {
    const size_t root_end = uriRootEnd(path);
    // Strip trailing slashes (except root slash).
    size_t end = path.size();
    while (end > root_end + 1 && path[end - 1] == '/') {
        --end;
    }
    const size_t slash = path.rfind('/', end - 1);
    if (slash == std::string_view::npos || slash < root_end) {
        return (root_end > 0) ? std::string(path.substr(0, root_end)) : std::string{};
    }
    if (slash == 0) {
        return "/";
    }
    if (slash == root_end) {
        return std::string(path.substr(0, root_end + 1));
    }
    return std::string(path.substr(0, slash));
}

std::string FileSystem::fileName(std::string_view path) const {
    const size_t root_end = uriRootEnd(path);
    size_t end = path.size();
    while (end > root_end + 1 && path[end - 1] == '/') {
        --end;
    }
    const size_t slash = path.rfind('/', end - 1);
    if (slash == std::string_view::npos || slash < root_end) {
        return std::string(path.substr(root_end, end - root_end));
    }
    return std::string(path.substr(slash + 1, end - slash - 1));
}

std::string FileSystem::fileStem(std::string_view path) const {
    std::string fname = fileName(path);
    const size_t dot = fname.rfind('.');
    if (dot == std::string::npos || dot == 0) {
        return fname;
    }
    return fname.substr(0, dot);
}

std::string FileSystem::joinPath(std::string_view dir, std::string_view child) const {
    if (child.empty()) {
        return std::string(dir);
    }
    if (dir.empty() || isAbsolutePath(child)) {
        return std::string(child);
    }
    std::string out(dir);
    if (out.back() != '/') {
        out.push_back('/');
    }
    out.append(child);
    return out;
}

FileSystemPtr defaultLocalFileSystem() {
    static FileSystemPtr instance = createLocalFileSystem();
    return instance;
}

FileSystemPtr createLocalFileSystem(size_t write_buffer_size) {
    return std::make_shared<LocalFileSystem>(write_buffer_size, false);
}

FileSystemPtr createMmapLocalFileSystem(size_t write_buffer_size) {
    return std::make_shared<LocalFileSystem>(write_buffer_size, true);
}

FileSystemPtr createInMemoryFileSystem() {
    return std::make_shared<InMemoryFileSystem>();
}

} // namespace pl::sstv2
