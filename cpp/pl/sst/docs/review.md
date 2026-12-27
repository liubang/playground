# SSTable Code Review 待优化清单

本文档记录对 cpp/pl/sst 项目代码审查后尚未修复的问题与优化建议，按优先级分组。

说明：本轮审查中已修复的问题（BlockIterator::binarySearchIndex 遇相等提前退出、SnappyCompressionAdapter::uncompress 内存泄漏、BlockedBloomFilterBuilder 参数重复乘 1000、BlockBuilder::reset 未重置 last_rowkey_len_、压缩适配层统一与 BlockContents 改为 std::string RAII、flush/readFilter 错误检查、Block/Filter 长度边界防护）不再列入下文。

---

## 一、正确性与数据安全（P0）

### 1. FileMeta::maxKey 记录了被 findShortSucessor 篡改后的假 Key

位置：cpp/pl/sst/sstable_builder.cpp（SSTableBuilder::finish）

问题：finish() 先对 last_key_ 原地调用 findShortSucessor(&last_key_)，随后把已被修改的 last_key_ 写入 FileMeta::setMaxKey(last_key_)。例如真实最大键为 row-004，经 findShortSucessor 修改后变成 s，导致元数据中记录的键范围失真，影响后续 Compaction 范围重叠判断与多 SST 点查剪枝。

建议：构造副本计算索引分隔符，保留真实的 last_key_ 写入 FileMeta。

```cpp
if (pending_index_entry_) {
    std::string separator = last_key_;
    options_->comparator->findShortSucessor(&separator);
    std::string handle_encoding;
    pending_handler_.encodeTo(&handle_encoding);
    index_block_->add(Cell(CellType::CT_NONE, separator, "", "", handle_encoding, 0));
    pending_index_entry_ = false;
}
```

### 2. SSTableIterator 在真实路径下会静默跳过损坏的 Data Block

位置：cpp/pl/sst/sstable.cpp（SSTable::blockReader）、cpp/pl/sst/sstable_iterator.cpp（forwardSkipEmptyData / backwardSkipEmptyData）

问题：真实路径下 SSTable::blockReader() 读取、CRC 校验或解压失败时仅打日志并返回 nullptr，没有向 SSTableIterator 传递错误状态。SSTableIterator 遇到 data_iter_ == nullptr 且 status_ 仍为 kOK 时，shouldStopSkipping() 返回 false，循环会继续推进 index_iter_ 并静默跳过损坏的数据块。

建议：新增 ErrorIterator（valid() 恒为 false，status() 返回错误状态）供 blockReader() 在失败时返回，或者将 BlockFunc 的返回值改为 Result<IteratorPtr> 由 SSTableIterator 显式记录错误并终止扫描。

### 3. Cell 构造函数静默忽略 CellKey::decode 返回的错误

位置：cpp/pl/sst/cell.h（Cell 构造函数）

问题：Cell(std::string_view cell_key, uint32_t rowkey_size, std::string_view val) 调用 cell_key_.decode(cell_key, rowkey_size) 时丢弃了返回的 Result<Void>。当磁盘数据损坏（如缺少分隔符或长度不足）时，Cell 会静默变成空对象，而 BlockIterator 仍保持 valid() == true 且 status() == kOK。

建议：提供静态工厂方法或显式 decode 方法向 BlockIterator::parseNextCell() 传播错误，解码失败时置迭代器为 invalid 并设置 kDataCorruption。

### 4. BlockIterator 状态机错误处理与结束状态不规范

位置：cpp/pl/sst/block.cpp（BlockIterator::parseNextCell / seek / first / last）

问题：
- parseNextCell() 检测到块损坏返回 false 时，没有将 current_ 置为 restarts_，导致迭代器仍然 valid() == true 并返回上一次成功的旧 Cell。
- 正常遍历到 Block 末尾时设置了 status_ = Status(StatusCode::kKVStoreNotFound)，且再次调用 seek()、first()、last() 时从不重置 status_，导致复用迭代器后出现 valid() == true 但 status() 为 kKVStoreNotFound 的矛盾状态。

建议：遍历到达末尾属于正常状态，保持 status_ 为 kOK（仅 valid() == false）；发生真正的数据损坏时才设置错误 status_，并同步将 current_ 置为 restarts_ 使迭代器失效。

### 5. Footer::encodeTo 在 dst 非空时会截断原有数据

位置：cpp/pl/sst/sstable_format.cpp（Footer::encodeTo）

问题：编码逻辑中 dst->resize(FOOTER_LEN - sizeof(SST_MAGIC_NUMBER)) 遗漏了初始偏移 s。如果传入的 dst 已有内容，会直接截断已有数据并触发末尾断言失败。

建议：按初始偏移 s 补齐 padding 并显式填充 0。

```cpp
dst->resize(s + FOOTER_LEN - sizeof(SST_MAGIC_NUMBER), '\0');
```

---

## 二、边界条件与鲁棒性（P1）

### 1. 构造 Block 后未检查 block->valid()

位置：cpp/pl/sst/sstable.cpp（SSTable::open、SSTable::blockReader）

问题：当 Index Block 或 Data Block 的 restart 元数据损坏时，Block 构造函数会将 size_ 置 0（valid() == false），但调用方未检查 valid() 直接保存或创建迭代器，后续访问会触发越界或未定义行为。

建议：在 SSTable::open() 检查 index_block->valid()，在 blockReader() 检查 data block 的 valid()，不合法时返回 kDataCorruption。

### 2. BlockIterator::parseEntryAt 存在整数溢出与负差值强转风险

位置：cpp/pl/sst/block.cpp（BlockIterator::parseEntryAt）

问题：
- const size_t data_size = info->non_shared + info->value_size 中，两个 uint32_t 先在 32 位下相加再扩展为 size_t，恶意或损坏数据可能触发回绕绕过边界检查。
- 当 offset > restarts_ 时 limit - p 为负值，强转成 uint32_t 会变成极大正数。

建议：先校验 offset <= restarts_，再以 size_t 计算剩余长度和数据总长度。

```cpp
if (offset > restarts_) {
    return nullptr;
}
const size_t remaining = static_cast<size_t>(limit - p);
const size_t data_size = static_cast<size_t>(info->non_shared) + info->value_size;
if (remaining < data_size) {
    return nullptr;
}
```

### 3. CRC32C 未覆盖 trailer 中的压缩类型字节

位置：cpp/pl/sst/sstable_builder.cpp（writeBlockRaw）、cpp/pl/sst/sstable_format.cpp（BlockReader::readBlock）

问题：CRC32C 目前仅计算了 content（长度 s），未将 trailer 首字节 compression_type（偏移 s）纳入校验范围。如果压缩类型字节发生位翻转，CRC 校验无法发现。

建议：参考 LevelDB/RocksDB 做法，对 content + compression_type（总长度 s + 1）一并计算 CRC32C（注意涉及磁盘格式版本兼容）。

### 4. Bloom Filter 读取校验不完整

位置：cpp/pl/sst/sstable.cpp（SSTable::readFilter）

问题：Filter Block 尾部存储了 4 字节版本号（kBloomFilterV1 / kBloomFilterV2）和 1 字节 num_probes，但 readFilter() 从未校验版本号是否与 FileMeta 中的 filter_type 一致，也未校验 num_probes > 0 及 Blocked Bloom Filter 载荷长度是否 64 字节对齐。

建议：解码并严格校验版本号、num_probes 范围及 Blocked Filter 对齐长度，异常时返回 kDataCorruption。

### 5. 空 SSTable 的 min_timestamp_ 元数据异常

位置：cpp/pl/sst/sstable_builder.h、cpp/pl/sst/sstable_builder.cpp

问题：min_timestamp_ 默认初始化为 UINT64_MAX，若未写入任何 Cell 就调用 finish()，FileMeta 中会落盘 min_timestamp_ = UINT64_MAX > max_timestamp_ = 0。

建议：当 cell_nums_ == 0 时将写入 FileMeta 的 min_timestamp 规范化为 0。

### 6. SSTable::get 查询顺序不合理且存在空指针与错误吞没风险

位置：cpp/pl/sst/sstable.cpp（SSTable::get）

问题：
- Filter 是 per-SST 级别，但当前先查找 Index Block 并多余解码了一次未使用的 BlockHandle，最后才查询 Bloom Filter。
- 未先使用 FileMeta 的 minKey / maxKey 做快速范围剪枝（需先修复 maxKey 问题）。
- cells.emplace_back(cell->clone(buf)) 未检查返回 nullptr（如 buf == nullptr 时）。
- data_iter->seek() 或 data_iter->next() 遇到 kDataCorruption 时会被吞掉并统一返回 kKVStoreNotFound。

建议：调整为 FileMeta 范围剪枝 -> Bloom Filter 过滤 -> Index Block 查找 -> Data Block 读取；补充空指针检查并向上透传迭代器的损坏错误。

### 7. BlockBuilder::add 首条记录依赖隐含前提，且未校验同行内列有序性

位置：cpp/pl/sst/block_builder.cpp（BlockBuilder::add）、cpp/pl/sst/sstable_builder.cpp（SSTableBuilder::add）

问题：
- BlockBuilder::add() 写入首条记录（buffer_.empty()）时仍进入公共前缀计算分支，依赖 last_rowkey_len_ == 0 的隐含前提；建议显式加 if (!buffer_.empty()) 保护。
- SSTableBuilder::add() 仅断言 rowkey 递增，未校验同一 rowkey 下 cf / col / timestamp / cell_type 是否满足 CellKey::compare 顺序。

### 8. CellKey::decode 未校验尾部多余字节与 CellType 范围

位置：cpp/pl/sst/cell.h（CellKey::decode）

问题：解码完 timestamp 和 cell_type 后未校验是否恰好到达 encoded.end()，也未校验 cell_type 是否在合法枚举范围内；另外 cf 与 col 使用空字符分隔但 encode() 未防范值中包含空字符。

建议：解码结尾校验 data + 1 == end 及 cell_type <= CellType::CT_NONE；在 encode() 中对 cf / col 不含空字符加断言，或后续升级为长度前缀编码。

### 9. 关联组件 PosixFileSystem 存在只读 fsync 与 double-close 隐患

位置：cpp/pl/fs/posix_fs.cpp（PosixFileDescriptor 析构、PosixFileSystem::close）

问题：PosixFileDescriptor 析构时对只读打开的 SSTable fd 也执行 ::fsync(fd_)，无意义且易产生多余系统调用或告警；PosixFileSystem::close() 关闭 fd 后未将 fd_ 置为 -1，析构时会触发 double-close。

建议：记录打开模式仅对写句柄做 fsync，且在 close() 中关闭成功后立即将 fd_ 置为 -1。

---

## 三、性能与内存分配优化（P1–P2）

### 1. 消除 BlockIterator 每次迭代的堆分配与虚假所有权

位置：cpp/pl/sst/block.cpp（BlockIterator::parseNextCell）、cpp/pl/sst/iterator.h

问题：每次 parseNextCell() 都会调用 std::make_shared<Cell>(...)，全表扫描产生大量堆分配与原子引用计数开销；同时 Cell 内部的 string_view 指向 BlockIterator::cell_key_ 缓冲区，下次移动迭代器即被覆写，返回 shared_ptr<Cell> 既昂贵又容易误导调用方以为可长期持有。

建议：在 BlockIterator 内部直接持有值成员 Cell cell_，Iterator::cell() 返回 const Cell& 或 const Cell*（约定仅在下次移动前有效，需要持久持有时由调用方显式 clone(arena)）。

### 2. 移除 encodeInt 中破坏指数扩容的 reserve 调用

位置：cpp/pl/sst/encoding.h（encodeInt）

问题：每次写入 1/4/8 字节前调用 dst->reserve(dst->size() + sizeof(T)) 可能破坏 std::string 的指数扩容策略，导致频繁重新分配与拷贝（最坏退化为 O(N^2)）。

建议：删除 encodeInt 内的 reserve，依赖 std::string::append 默认的几何扩容；在已知总长度的编码函数（如 FileMeta::encodeTo、Footer::encodeTo）入口处做一次总 reserve。

### 3. 消除 BlockBuilder::add 的每次临时 string 分配并扩展前缀压缩范围

位置：cpp/pl/sst/block_builder.cpp（BlockBuilder::add）

问题：每次 add() 都会通过 cell.cellKey().encode() 构造临时 std::string；last_key_ 保存了整个 cellkey 却只使用前 last_rowkey_len_ 字节；前缀压缩只针对 rowkey，未覆盖宽列模型下高频重复的 cf 和 col 前缀。

建议：直接分段追加到 buffer_（或复用成员 scratch buffer）消除临时分配；若调整编码格式，可将前缀压缩扩展至 rowkey + cf + col，显著压缩同 rowkey 多列场景的 Block 体积。

### 4. Block Entry Header 与 Index Block 采用紧凑编码

位置：cpp/pl/sst/block_builder.cpp、cpp/pl/sst/sstable_builder.cpp

问题：每条 entry 头部固定占用 16 字节（4 个 uint32_t）；Index Block 复用完整 Cell 存储 BlockHandle，每条索引额外浪费 11 字节（cf/col 分隔符 + timestamp + cell_type）与 16 字节头部。

建议：entry 头部改用 Varint32、BlockHandle 改用 Varint64，并为 Index Block 使用专用的精简 key-value 布局，降低空间放大和常驻内存占用。

### 5. 引入写入缓冲（Buffered Writer）与读侧 Block Cache

位置：cpp/pl/sst/sstable_builder.cpp（writeBlockRaw）、cpp/pl/sst/sstable.cpp（blockReader）

问题：writeBlockRaw() 每个 Block 发起 2 次 write 系统调用（数据体和 5 字节 trailer 分别写），无用户态写缓冲；读侧没有 Block Cache，热点行每次查询都重复 pread、CRC 校验与解压。

建议：写侧增加 64KB–256KB 写缓冲并合并 payload 与 trailer；读侧接入分片 LRU Block Cache。

### 6. Bloom Filter 内部容器与位计算优化

位置：cpp/pl/sst/filter_policy.h / filter_policy.cpp、cpp/pl/bloom/bloom.h

问题：
- FilterBuilder::hashes_ 使用 std::deque<uint64_t>，且 finish() 后未释放内存。
- StandardBloomFilterBuilder 将 uint64_t hash 隐式截断为 uint32_t，且 total_bits 在超过 512MB 时存在 32 位截断风险。
- StandardBloomFilter 中 h % total_bits 在 total_bits 为 2 的幂时仍生成整数除法指令。

建议：hashes_ 改用 std::vector<uint64_t> 并在 finish() 末尾 clear/shrink_to_fit；StandardBloomFilter 改用位掩码 h & (total_bits - 1) 并明确类型转换。

### 7. BlockIterator::parseNextCell 中 current_restart_ 推进条件偏早

位置：cpp/pl/sst/block.cpp（BlockIterator::parseNextCell）

问题：循环条件写成了 getRestartOffset(current_restart_) < current_，导致 current_ 刚越过当前重启点时 current_restart_ 就提前指向下一个尚未到达的重启点，增加后续 prev() 的无效回退与解码。

建议：改为比较 getRestartOffset(current_restart_ + 1) <= current_（或 < current_）。

---

## 四、并发安全、架构与代码质量（P2）

### 1. SSTableVersionManager 线程安全与文档不一致且缺乏错误处理

位置：cpp/pl/sst/sstable_version_manager.h / sstable_version_manager.cpp

问题：架构文档描述为原子交换 current 指针实现无锁读，但实现中 current_ 是 public 的普通 std::shared_ptr，并发读写存在 Data Race；addSSTable / delSSTable 仅用 assert 防御重复 ID 或不存在 ID，Release 模式下删除不存在 ID 会解引用 end() 崩溃；listSSTables() 未对返回 vector 预分配容量。

建议：将 current_ 私有化并提供 current() 读取接口，使用 C++20 std::atomic<std::shared_ptr<SSTableVersion>>（或 mutex 保护写）；将 applyVersionEdit 改为返回 Result<Void>；在 listSSTables() 中调用 ret.reserve(sst_map_.size())。

### 2. SSTable::iterator() 捕获裸指针 this 存在悬垂风险

位置：cpp/pl/sst/sstable.cpp（SSTable::iterator）

问题：iterator() 创建的 lambda 捕获了裸指针 [that = this]。在 CoW 版本切换后，若旧版本 SSTable 已析构而外部仍持有迭代器，后续切换 Data Block 会触发 Use-After-Free。

建议：将 SSTable 内部状态抽离为 std::shared_ptr<Rep>（或让 SSTable 继承 std::enable_shared_from_this），由迭代器持有强引用确保生命周期安全。

### 3. Options 限制自定义 Comparator 与 FileSystem 注入，且缺少配置校验

位置：cpp/pl/sst/options.h、cpp/pl/sst/sstable_builder.cpp

问题：
- ReadOptions::comparator 与 BuildOptions::comparator 被声明为 const 且在默认构造函数中硬编码为 BytewiseComparator，外部无法传入自定义比较器。
- SSTableBuilder::open() 与 SSTable::open() 硬编码 PosixFileSystem，无法注入内存 FS 或 Mock FS 测试 IO 故障路径。
- SSTableBuilder::open() 未校验 block_size == 0、block_restart_interval <= 0、sst_type == NONE、sst_version == NONE 等非法配置，也未确保输出目录存在。

建议：去掉 comparator 的 const 限制或提供构造函数注入；在 Options 中增加可注入的 FileSystemRef（默认 PosixFileSystem）；在 open() 入口集中校验配置合法性。

### 4. 未实现的僵尸声明、字节序假设与文档/工程杂项

- 未实现的方法声明：sstable_builder.h 中的 entriesCount() / fileSize()，sstable_version_manager.h 中的 getAllSSTable()。
- 字节序假设：encoding.h 直接 memcpy 依赖宿主字节序，建议基于 std::endian 显式约定小端编解码。
- CLI 空壳：cpp/pl/sst/cli/BUILD 为空文件，与 README 中的 bazel build //cpp/pl/sst/cli:sst_cli 不一致。
- 文档同步：README.md 与 docs/architecture.md 的技术栈中仍列出了已移除的 folly::ScopeGuard。
- 拼写与冗余清理：Comparator::findShortSucessor 拼写（少 c）、BlockIterator::EntryInfo 中未使用的 key_data 与 value_data、Footer::metaIndexHandle() 与 filterHandle() 重复、以及若干注释和错误文案拼写（matic number、generaged、filted、compresstion、last_key_pice）。

---

## 五、测试覆盖缺口（P2）

1. BlockBuilder::reset() 复用单测：验证相邻 Block 边界存在公共前缀或前导空字节时，restart[0] 的 shared 恒为 0 且解码正常。
2. Bloom Filter 端到端单测：cpp/pl/sst/ut/filter_policy_test.cpp 目前仅测试去重计数，应补充 finish() + StandardBloomFilterReader / BlockedBloomFilterReader 的 key_may_match() 测试（验证无假阴性、假阳性率在预期范围内、Filter 体积符合 bits_per_key 估算）。
3. 真实 SST 损坏与截断路径单测：覆盖 SSTable::open() 遇到坏 Footer、坏 FileMeta、坏 Filter、坏 Index，以及 SSTableIterator 遍历真实文件遇到坏 Data Block 时必须终止并上报 kDataCorruption。
4. 跨多 Data Block 反向遍历（last + prev）与空 SSTable（0 Cell 且开启 Bloom Filter）读写单测。
5. cpp/pl/sst/ut/table_test.cpp 改进：将硬编码的 /tmp/MAJOR 替换为 ::testing::TempDir() 下的唯一目录避免并发冲突；将 scan_all、range_scan、query 参数化覆盖 NONE、SNAPPY、ZSTD 与 Blocked Bloom Filter。
