# Memcomparable 多主键编码规范

RocksDB、SSTable 这类有序 KV 存储底层只认无符号字节序（memcmp）。要把包含多个列、多种数据类型、甚至混合 ASC 和 DESC 排序的复合主键放进扁平的 key 空间，并且让点查、前缀查询和范围扫描直接靠 memcmp 完成，就需要把每一列编码成字节序保序的格式，再按列顺序直接拼接。这种编码通常称为 Memcomparable 编码。

## 1. 编码必须满足的条件

要把多列直接拼在一起而不需要列分隔符，每一列的编码规则必须同时满足四点：

1. 保序性：对同类型任意两个值 a、b，逻辑上 a < b 当且仅当编码后 memcmp(enc(a), enc(b)) < 0。
2. 规范性（唯一表示）：逻辑上相等的值必须编出完全相同的字节。否则前导列相等时，后续列的比较会错乱，布隆过滤器和等值点查也会失效。典型坑点是浮点数的 -0.0 与 +0.0、不同 payload 的 NaN。
3. 无前缀性（自定界）：任意两个不等的值，其中一个的编码不能是另一个的真前缀。这既保证多列直接拼接不会串列，也保证降序时整段按位取反一定严格反转大小关系。
4. 可逆且严格校验：已知 Schema 就能从字节流唯一还原各列原始值；解码时必须拒绝截断、尾随多余字节和非规范编码（例如错误的补齐字节或未归一化的 -0.0）。

## 2. 标量类型（升序 ASC）

### 2.1 Bool

固定 1 字节：false 编为 0x00，true 编为 0x01。解码时拒绝除 0x00 和 0x01 外的任何字节。

### 2.2 无符号整数（Uint8 / Uint16 / Uint32 / Uint64）

按对应宽度（1 / 2 / 4 / 8 字节）直接写大端序（Big-Endian），高位在前。无符号整数的大端字节序本来就是数值序。

```text
uint64(42) = 0x000000000000002A
encoded    = [00 00 00 00 00 00 00 2A]
```

### 2.3 有符号整数（Int8 / Int16 / Int32 / Int64）

先把补码的最高位符号位取反，再按固定宽度写大端序：

```text
u = unsigned(v) ^ (1 << (bit_width - 1))
write_big_endian(u)
```

翻转符号位后，负数整体映射到正数下方，且各自区间内单调递增：

| int64 原始值 | 翻转后无符号值 | 编码字节 |
| --- | --- | --- |
| INT64_MIN (-2^63) | 0x0000000000000000 | 00 00 00 00 00 00 00 00 |
| -1 | 0x7FFFFFFFFFFFFFFF | 7F FF FF FF FF FF FF FF |
| 0 | 0x8000000000000000 | 80 00 00 00 00 00 00 00 |
| 42 | 0x800000000000002A | 80 00 00 00 00 00 00 2A |
| INT64_MAX (2^63 - 1) | 0xFFFFFFFFFFFFFFFF | FF FF FF FF FF FF FF FF |

解码按大端读出无符号整数，再异或一次符号位掩码即可还原。

### 2.4 变长保序无符号整数（可选扩展）

需要节省空间、同时仍要保序的场景（例如内部序号、紧凑主键列）可以用长度前缀大端编码：

- 值为 0：写单字节 0x00。
- 值大于 0：先写 1 字节最短大端宽度 width（1..4 对应 uint32，1..8 对应 uint64），紧跟 width 字节的大端数值，且 payload 首字节不能为 0x00。

```text
0     -> [00]
1     -> [01 01]
255   -> [01 FF]
256   -> [02 01 00]
65536 -> [03 01 00 00]
```

因为数值越大所需字节宽度越大，width 本身先比大小，同宽度再比大端字节；同时 width 决定了字段长度，满足无前缀性。解码时若 width 越界或 payload 首字节为 0x00，直接判非法。

### 2.5 浮点数（Float / Double）

IEEE 754 浮点数采用符号-数值表示，不能直接当补码处理。编码分两步：先做规范化，再做位变换并按大端序写入（4 字节 / 8 字节）。

第一步，输入规范化：
- 把 -0.0 统一归为 +0.0，避免逻辑相等的两个零编出不同字节。
- 把所有 NaN（无论正负、quiet/signaling 或具体 payload）统一归为标准正 quiet NaN（float 为 0x7FC00000，double 为 0x7FF8000000000000）。这样全序关系为：

```text
-Inf < 负数 < 0.0 < 正数 < +Inf < NaN
```

如果系统约定 NaN 排在最前面（NaN < -Inf），则改为统一归为标准负 quiet NaN（float 为 0xFFC00000，变换后为 0x003FFFFF；double 为 0xFFF8000000000000，变换后为 0x0007FFFFFFFFFFFF）。无论选哪种，同一系统内的编码器与逻辑比较器必须一致。

第二步，位变换：

```text
if (bits & sign_mask) != 0:   // 负数或 -Inf：全部位取反
    ordered = ~bits
else:                         // 正数、+0.0、+Inf、规范正 NaN：仅翻转符号位
    ordered = bits ^ sign_mask

write_big_endian(ordered)
```

double 编码示例：

| double 原始值 | 规范化后 IEEE 754 位 | 编码字节 |
| --- | --- | --- |
| -Inf | 0xFFF0000000000000 | 00 0F FF FF FF FF FF FF |
| -1.0 | 0xBFF0000000000000 | 40 0F FF FF FF FF FF FF |
| -0.0 / +0.0 | 0x0000000000000000 | 80 00 00 00 00 00 00 00 |
| +1.0 | 0x3FF0000000000000 | BF F0 00 00 00 00 00 00 |
| +Inf | 0x7FF0000000000000 | FF F0 00 00 00 00 00 00 |
| NaN | 0x7FF8000000000000 | FF F8 00 00 00 00 00 00 |

解码逆变换：按大端读出 ordered，最高位为 1 时翻转最高位，最高位为 0 时全部位取反。同时必须拒绝 -0.0 的非规范编码（0x7FFFFFFF / 0x7FFFFFFFFFFFFFFF）以及非规范 payload 的 NaN。

不要把 C/C++ 的 long double 直接按原始内存放进主键：x86-64 下它是 80-bit 扩展精度，ARM64 下是 IEEE binary128，既不保序也无法跨架构互通。需要高精度小数时应单独实现 Decimal 编码。

### 2.6 字符串与二进制（String / Binary）

#### 方案一：8 字节分组编码（推荐默认，MyRocks / TiKV / TiDB 方案）

按每 8 字节切分为一组，每组末尾补 1 字节 marker，固定每组 9 字节：

- 剩余字节数大于 8（非最后一组）：写 8 字节原始数据，marker 写 0xFF。
- 剩余字节数在 1..8 之间（最后一组）：写剩余数据，不足 8 字节在右侧补 0x00 至 8 字节，marker 写本组真实字节数（0x01..0x08）。
- 空串（长度为 0）：写 8 个 0x00，marker 写 0x00。

```text
""           -> [00 00 00 00 00 00 00 00 | 00]
"a"          -> [61 00 00 00 00 00 00 00 | 01]
"a\0"        -> [61 00 00 00 00 00 00 00 | 02]
"a\0\x01"    -> [61 00 01 00 00 00 00 00 | 03]
"12345678"   -> [31 32 33 34 35 36 37 38 | 08]
"12345678\0" -> [31 32 33 34 35 36 37 38 | FF] [00 00 00 00 00 00 00 00 | 01]
```

为什么含任意 0x00 和 0xFF 依然严格保序且无前缀：
- 短串右侧补的是 0x00，小于等于任意字节。如果长串在补齐位置是 non-zero，数据区直接分出大小；如果长串在补齐位置恰好也是 0x00，则会比到 marker 位，而 0x00 < 0x01 < ... < 0x08 < 0xFF，短串仍然更小。
- 非最后一组 marker 恒为 0xFF，最后一组恒在 0x00..0x08，两组长度不同的编码一定在较短者的最后一个 marker 处分岔，不会出现前缀包含。

解码校验规则：
- 每次读取 9 字节，不足 9 字节报错。
- 遇到 marker != 0xFF 即为最后一组：要求 marker <= 8；若前面出现过续组，最后一组不允许 marker == 0（防止长度为 8 的倍数时多写一组空块）；补齐区 group[marker..7] 必须全为 0x00。

#### 方案二：0x00 转义编码（CockroachDB / FoundationDB 方案）

如果主键里大量出现 1~4 字节的极短字符串，8 字节分组编码每列固定至少 9 字节，空间开销偏大。此时可选用 0x00 转义编码：

- 遇到字节 0x00 转义为 0x00 0xFF，其余字节原样写入。
- 末尾写终止符 0x00 0x00。

```text
""       -> [00 00]
"a"      -> [61 00 00]
"a\0"    -> [61 00 FF 00 00]
"a\0\x01"-> [61 00 FF 01 00 00]
"ab"     -> [61 62 00 00]
```

两种方案的取舍：

| 对比项 | 8 字节分组编码 | 0x00 转义编码 |
| --- | --- | --- |
| 普通文本长度 | ceil(L / 8) * 9（空串 9 字节） | L + 2（空串 2 字节） |
| 最坏膨胀（全 0x00） | +12.5% | +100%（翻倍） |
| 编解码实现 | 按 8 字节整块 memcpy，分支少 | 需逐字节扫描和转义 0x00 |
| 适用场景 | 通用引擎、二进制数据、长 key | 短 ASCII/UTF-8 主键占多数 |

同一张表或同一版本的存储格式只应固定选用一种。

## 3. 降序编码（DESC）

对任意指定为 DESC 的列，把该列 ASC 编码后的所有字节逐位取反：

```text
enc_desc(v) = bitwise_not(enc_asc(v))
```

按位取反能成立，完全依赖前面提到的无前缀性：只要 a != b，两者在较短串结束前就一定存在首个不同字节 i，此时 enc_asc(a)[i] < enc_asc(b)[i] 取反后必有 ~enc_asc(a)[i] > ~enc_asc(b)[i]。如果 ASC 编码不是无前缀的（比如一个编码是另一个的前缀），取反后较短串依然更小，降序就会出错。

DESC 变长类型解码时，先按取反后的终止特征定位列边界（例如 8 字节分组编码中，续组 marker 从 0xFF 变成 0x00，最后一组 marker 落在 0xF7..0xFF），截出整段字节按位取反，再交给 ASC 解码器做还原和规范性校验。

## 4. 可空列（NULL）

如果 Schema 声明该列为 NOT NULL，不写空值标记，直接写列值编码。

如果该列允许为 NULL，在列值编码之前加 1 字节 nullness 标记，且 NULL 值不写后续 payload：

| 空值排序规则 | NULL 编码 | 非 NULL 编码 |
| --- | --- | --- |
| NULLS FIRST | 0x00 | 0x01 \|\| enc_value(v, order) |
| NULLS LAST | 0xFF | 0xFE \|\| enc_value(v, order) |

两点设计细节：
- NULL 只占 1 字节，非 NULL 首字节与之不同（0x00 != 0x01，0xFF != 0xFE），因此仍保持无前缀性。
- nullness 标记不要跟着 DESC 一起取反，只对 enc_value 部分按 ASC/DESC 处理。这样 ASC/DESC 与 NULLS FIRST/NULLS LAST 四个组合互相正交，语义清晰。

## 5. 复合类型

### 5.1 Time

由 64 位有符号秒数和 32 位无符号纳秒数组成（要求 0 <= nanoseconds < 1_000_000_000），固定 12 字节：

```text
enc_asc(Time) = encode_int64(seconds) || encode_uint32(nanoseconds)
```

DESC 时对整个 12 字节按位取反。

### 5.2 Version

由两个 64 位无符号整数组成，固定 16 字节：

```text
enc_asc(Version) = encode_uint64(major) || encode_uint64(minor)
```

在 MVCC 引擎中作为系统列时通常设为 DESC，使同一行的新版本排在旧版本前面。

### 5.3 Array

为保证数组按标准字典序排列（[1] < [1, 2] < [9]），不能把数组长度写在最前面（写长度会变成先比长度再比元素的 shortlex 序）。正确做法是给每个元素加非零前缀标记，末尾以 0x00 终止：

```text
同构数组（元素类型由 Schema 固定）：
enc_asc(Array) = [0x01 || enc_asc(e_0)] ... [0x01 || enc_asc(e_{n-1})] || [0x00]

异构数组（元素类型动态决定，合法 DataType tag 均 >= 0x01，保留 0x00 为终止符）：
enc_asc(Array) = [tag(e_0) || enc_asc(e_0)] ... [tag(e_{n-1}) || enc_asc(e_{n-1})] || [0x00]
```

示例：

```text
[]     -> [00]
[1]    -> [01 <enc(1)> 00]
[1, 2] -> [01 <enc(1)> 01 <enc(2)> 00]
[9]    -> [01 <enc(9)> 00]
```

DESC 时对整个数组编码（包含所有元素标记和末尾 0x00）按位取反。

### 5.4 Map

编码前必须先按 key 升序排序并去重（不允许重复 key），然后按 (key, value) 对数组的方式编码，末尾以 0x00 终止：

```text
enc_asc(Map) = [entry_marker || enc_asc(k_0) || enc_asc(v_0)] ... || [0x00]
```

DESC 时同样对整段按位取反。

## 6. 多主键拼接与整键解码

### 6.1 键的层次

在典型的 LSM-Tree / 宽表存储中，主键通常分成三层：

```text
RowKey    = enc(col_0) || enc(col_1) || ... || enc(col_{M-1})
AllKey    = RowKey || enc_desc(Version) || enc_asc(OpType)
PrefixKey = enc(col_0) || ... || enc(col_{k-1})    // 0 <= k <= M，按需追加 Version / OpType
```

每一列 col_i 独立按自己在 Schema 中的类型、排序方向和可空配置编码后直接拼接。代码实现中建议用不同的强类型包装（如 EncodedRowKey、EncodedAllKey、EncodedPrefixKey）在编译期隔开，避免把前缀键误当作完整键去做等值查找或写入。

### 6.2 整键解码

给定 Schema 和字节切片 buf[0..len)：

```text
pos = 0
for i in 0 .. schema.key_columns.len() - 1:
    col = schema.key_columns[i]
    if col.nullable:
        flag = read_byte(buf, &pos)
        if flag == null_flag(col):
            out[i] = NULL
            continue
        assert(flag == not_null_flag(col))
    out[i], consumed = decode_column(buf[pos..len], col.type, col.order)
    if consumed == 0:
        return ERROR
    pos += consumed

if pos != len:
    return ERROR   // 存在未消费的尾随脏字节
```

## 7. 前缀查询与范围扫描边界

底层 KV 扫描一般接受左闭右开区间 [lower, upper)。做前缀查询或闭区间上界查询时，不能直接拿编码后的前缀当 upper，因为所有以该前缀开头的完整键都更长、字节序更大，直接拿前缀当 upper 会把目标数据全部漏掉。

### 7.1 前缀后继函数 prefix_next

prefix_next(P) 计算“严格大于所有以 P 为前缀的字节串”的最小字节串：

```text
function prefix_next(bytes P) -> optional<bytes>:
    for i from len(P) - 1 down to 0:
        if P[i] < 0xFF:
            return P[0..i-1] || (P[i] + 1)   // 最后一位非 0xFF 字节加 1，截断后面所有 0xFF
    return NONE                              // 全是 0xFF（或空串），表示无上界 (+∞)
```

示例：

```text
prefix_next([61 62]) -> [61 63]
prefix_next([61 FF]) -> [62]
prefix_next([FF FF]) -> NONE
```

### 7.2 常见查询条件到 [lower, upper) 的转换

设多主键为 (tenant ASC, user_id ASC, ts DESC)，P_eq 表示前面已经等值匹配的若干前导列拼接后的编码字节：

| 查询条件 | lower（闭） | upper（开） |
| --- | --- | --- |
| 前缀匹配 tenant = "acme" | enc_asc("acme") | prefix_next(enc_asc("acme")) |
| ASC 列 col >= v | P_eq \|\| enc_asc(v) | prefix_next(P_eq) |
| ASC 列 col > v | prefix_next(P_eq \|\| enc_asc(v)) | prefix_next(P_eq) |
| ASC 列 col < v | P_eq | P_eq \|\| enc_asc(v) |
| ASC 列 col <= v | P_eq | prefix_next(P_eq \|\| enc_asc(v)) |
| ASC 列 v1 <= col <= v2 | P_eq \|\| enc_asc(v1) | prefix_next(P_eq \|\| enc_asc(v2)) |
| DESC 列 v1 <= col <= v2（v1 <= v2） | P_eq \|\| enc_desc(v2) | prefix_next(P_eq \|\| enc_desc(v1)) |
| DESC 列 col >= v | P_eq | prefix_next(P_eq \|\| enc_desc(v)) |
| DESC 列 col > v | P_eq | P_eq \|\| enc_desc(v) |
| DESC 列 col <= v | P_eq \|\| enc_desc(v) | prefix_next(P_eq) |
| DESC 列 col < v | prefix_next(P_eq \|\| enc_desc(v)) | prefix_next(P_eq) |

遇到 DESC 列时，逻辑上界 v2 对应字节序下界，逻辑下界 v1 对应字节序上界。当任意一侧的 prefix_next 返回 NONE 时，若在 upper 侧表示扫到表尾无上界；若在 lower 侧表示不存在满足条件的键，结果集为空。

## 8. 开源项目参考实现

这类编码在主流分布式数据库和存储引擎中已经过长期验证，具体实现可以直接对照以下源码：

- **MyRocks**（C++，最早在 RocksDB 上大规模落地 MySQL memcomparable 索引格式，采用 8 字节分组编码）：
  [MyRocks Record Format Wiki](https://github.com/facebook/mysql-5.6/wiki/MyRocks-record-format)
- **TiDB**（Go，8 字节分组编码 + 整型/浮点/Decimal 编解码，代码结构清晰）：
  [pingcap/tidb pkg/util/codec](https://github.com/pingcap/tidb/tree/master/pkg/util/codec)（重点看 bytes.go、number.go、codec.go）
- **TiKV**（Rust，与 TiDB 对应的存储侧实现，包含性能优化过的 8 字节分组编解码）：
  [tikv/tikv components/codec/src](https://github.com/tikv/tikv/tree/master/components/codec/src)（重点看 byte.rs、number.rs）
- **RisingWave memcomparable**（Rust 独立库，覆盖整型、浮点归一化、8 字节分组、NULL 与 ASC/DESC，体量小且完整）：
  [risingwavelabs/memcomparable](https://github.com/risingwavelabs/memcomparable)
- **CockroachDB**（Go，采用 0x00 转义编码 + 变长有序整数 + 多列复合索引编解码）：
  [cockroachdb/cockroach pkg/util/encoding/encoding.go](https://github.com/cockroachdb/cockroach/blob/master/pkg/util/encoding/encoding.go)
- **FoundationDB Tuple Layer**（多语言通用规范，采用 0x00 转义编码 + 嵌套元组）：
  [apple/foundationdb design/tuple.md](https://github.com/apple/foundationdb/blob/main/design/tuple.md)

## 9. 与历史 sstv2 实现的差异记录

本规范以仓库历史提交 d9ef295582~1 中 cpp/pl/sstv2/codec 的实现为基础，但修正和补齐了以下五处问题：

1. 浮点数：原 scalar_comparable.cpp 未合并 -0.0 与 +0.0，也未归一化 NaN，导致编码序与逻辑比较器及布隆过滤器不一致；本规范强制归一化。
2. Array 与 Map：原 value_comparable.h 把元素个数写在最前面，按长度优先排序，与标准字典序冲突；本规范改为 0x00 终止符方案。
3. LongDouble：原实现把 16 字节原始内存直接走字节串编码，不具备数值保序性且不可移植；本规范明确禁止。
4. 可空列与整键解码：原实现不支持 NULL 列，且 value_comparable.h 缺少整键解码函数；本规范补齐了 nullness 标记与整键解码校验流程。
5. 范围查询上界：补齐了 prefix_next 算法以及 ASC/DESC 条件到左闭右开区间的映射规则。
