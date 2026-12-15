# mllm 性能与正确性回归基线

每次性能相关改动后重新跑本文件的回归并更新对应小节（保留历史小节便于对比）。

## 回归方法

### 0. 准备

```bash
MODELS=${MLLM_MODELS_DIR:-"$HOME/models"}
M="$MODELS/paddleocr-vl-1.8/PaddleOCR-VL-1.8-GGUF.gguf"
CLI=./bazel-bin/cpp/pl/mllm/cli/mllm_cli
bazel build //cpp/pl/mllm/cli:mllm_cli //cpp/pl/mllm/bench:bench_decode \
    //cpp/pl/mllm/bench:bench_ops --config=release
```

### 1. 单元测试

```bash
bazel test //cpp/pl/mllm/... --config=release --test_output=errors
```

### 2. 真实模型 golden 回归（严格模式）

`//cpp/pl/mllm/e2e:e2e_golden_ocr` 是独立的 `manual` 目标。覆盖 1.8 的两个纯文本
用例，以及 1.6 / 1.8 各自的 OCR 小图、大图。除检查 prompt 行数和原始 stdout
的冻结 SHA-256 外，OCR 还须到达 EOS，并在解码 `▁` 空格标记后与图片的完整源
transcript 逐字节一致，不做裁剪或模糊匹配。验收要开启严格模式，避免缺少权重
时被当成通过。LM 和 mmproj 目录格式见 `e2e/golden_ocr_regression.sh`。

```bash
bazel test //cpp/pl/mllm/e2e:e2e_golden_ocr --config=release --test_output=all \
    --test_env="MLLM_MODELS_DIR=$MODELS" --test_env=MLLM_REQUIRE_OCR_MODELS=1 \
    --test_env=BACKEND=metal
# 或直接运行；CPU 仅保留 text_short 历史哈希豁免，不豁免任何 OCR 用例。
MLLM_MODELS_DIR="$MODELS" MLLM_REQUIRE_OCR_MODELS=1 BACKEND=cpu \
    bash cpp/pl/mllm/e2e/golden_ocr_regression.sh "$CLI"
```

### 3. 性能

```bash
./bazel-bin/cpp/pl/mllm/bench/bench_decode -m "$M" -n 64 --backend metal
./bazel-bin/cpp/pl/mllm/bench/bench_ops --backend metal --only attn_full
```

真实 OCR 的 A/B 按下面最新基线的口径复跑。不要用单次 golden 性能表、旧的
裸 prompt 或截断输出用例推算这一轮的加速比。

### 固定 prompt

```bash
LONGP="OCR: The quick brown fox jumps over the lazy dog. Invoices total one thousand dollars. Page one of three report two thousand twenty six. Packing list shipper consignee notify party vessel voyage bill of lading number container seal weight measurement. Description of goods harmonized code quantity unit price amount. Terms and conditions apply to all shipments. Payment due within thirty days of invoice date. Late payments accrue interest at one percent per month."
```

---

## 基线 2026-12-15（PaddleOCR-VL 1.6 / 1.8：视觉 Attention 与临时分配）

**环境**：Apple M4 Pro（24 GiB），macOS 27.2.1（26B131），Metal，Bazel 9.3.3
`--config=release`。两版均使用 BF16 LM + mmproj GGUF，不使用 Q8 权重。
小图 760×125 / 3 行（600 个 ViT patch，163 个 prompt 行，49 个生成 token），
大图 900×750 / 28 行（3456 个 ViT patch，877 个 prompt 行，365 个生成 token）。
均使用同一批 `gen_doc_images.py` 生成的 PNG（Arial / Pillow 12.1.1）、`--chat`、
`OCR:`、贪心采样、无 repetition penalty、上下文 8192、默认 prefill chunk 256。

### 正确性与对照版本

- 对照从 `8a9259d0f0` 上的**正确性修复后**开始，不用旧 resize、旧 chat
  图像布局或缺少脏标记的版本作端到端分母。`VisionTowerTest.MetalRepeatedEncodeMatchesCpu`
  在未修复版本上一度相差 0.105719（容差 `1e-4`）。视觉塔对宿主写入的 patch、
  位置 embedding、RoPE 和 merge 输出显式通知 `NotifyHostWrite`；LM 按 MRoPE
  chunk 通知 cos/sin 写入。新数据不能因为重用同一个宿主地址而命中旧的 Metal
  shadow buffer。
- **A**：上述修复、分段计时与每 lane 保存 Softmax 状态；保留旧 P·V 循环和
  零初始化的视觉临时张量。**B**：只把 f16-K kernel 的 P·V 改为逐个 P fragment
  复用到所有输出列，仍按相同的 key tile 顺序进行 f32 累加。**C**：在 B 上将
  完全覆写后才读取的临时张量改成 `std::make_unique_for_overwrite<float[]>`；
  这是最终实现，不包含 Decode 拆提交实验。
- A、B、C 均过严格 Metal golden：6/6 原始 stdout 哈希相同，4/4 完整 OCR
  transcript 与源文本零差异，49 / 365 token 后正常结束。C 在 CPU 上也通过 6/6，
  包括本机恰好也匹配历史豁免的 `text_short` 哈希。最终 Bazel 验收
  **15/15 默认测试目标 + 1/1 显式真实模型目标通过**，包括重复编码、ragged tile
  的 f16-K 算子和非二次幂宽度的 Metal 归约对照。

### 独立变更的证据

- **每 lane 保存 Softmax 状态**：`bench_ops --only attn_full`，`n=3456`、
  16 heads、`head_dim=72`，4 次/版中位数 **16.930 → 15.706 ms（−7.2%）**。
  相同形状把共享 scratch 合并为重叠布局反而是 **20.829 ms**（3 次中位数），未保留。
- **P·V fragment 串流（A→B）**：同一微基准 6 次/版，每次预热 2 次、计时
  20 次取均值，再跨进程取中位数。大形状 **15.797 → 10.610 ms（−32.8%）**，
  样本范围 **15.577–16.054 → 10.486–10.760 ms**；`n=768` 不走 f16-K，
  不能用其耗时差异报收益。
- **免零初始化（B→C）**：独立开 `MLLM_VISION_PROFILE=1`，用 1.8 同进程编码
  两次同一图片，取第二张的 ViT 工作区 `alloc`，6 次/版中位数。大图
  **8.20 → 0.00 ms**，小图约 **1.26 → 0.00 ms**；`0.00` 是显示精度，不是完全无分配。
  该 profiler 会插入 GPU 等待，只用于分配归因，不纳入端到端采样。
- **未保留：异步拆分 Decode 命令缓冲**。1.8 大图，同一二进制交错；不开拆分
  （8 次）Decode 中位数 **1538.15 ms**，每 1 / 3 / 6 / 9 层提交一次（各 4 次）
  分别为 **1543.70 / 1546.69 / 1509.07 / 1570.56 ms**。输出逐字节相同，但
  最好的配置也只快 **1.9%**、样本范围与基线重叠，不足以引入新同步路径。

### 真实模型 A/B/C

每个模型、图像和二进制先跑 1 次不计入，再按轮串行交错采集，每组每版 10 个
有效样本（4 组共 120 个）。每次启动新进程，逐次比对原始 stdout、prompt 行数和
生成 token 数，不按耗时剔除任何样本。`total ms` 是引擎从多模态 prefill 到 Decode
结束的总推理时间，不含权重加载、图像文件解码、模板渲染或 prompt tokenization。
`vision ms` 含图像预处理、视觉编码及 projector；`tok/s` 只反映 Decode。

各阶段单位为 ms，单元格按 **A / B / C** 给出中位数：

| 模型 / 夹具 | 视觉 | LM Prefill | Decode | TTFT | 总推理 | Decode tok/s |
|---|---:|---:|---:|---:|---:|---:|
| 1.6 小图 | 190.59 / 197.26 / 216.99 | 35.48 / 48.57 / 53.91 | 190.58 / 195.88 / 203.19 | 231.54 / 253.82 / 283.63 | 421.00 / 440.93 / 472.38 | 257.13 / 250.18 / 241.61 |
| 1.6 大图 | 1249.76 / 980.61 / 911.60 | 252.21 / 178.17 / 154.47 | 1646.33 / 1628.22 / 1615.38 | 1520.36 / 1206.84 / 1071.89 | 3157.88 / 2801.26 / 2673.43 | 221.86 / 224.20 / 226.07 |
| 1.8 小图 | 231.94 / 215.53 / 230.19 | 68.70 / 60.66 / 90.00 | 217.53 / 225.45 / 227.50 | 313.43 / 287.62 / 364.80 | 517.87 / 497.53 / 572.48 | 225.25 / 217.36 / 215.39 |
| 1.8 大图 | 1098.36 / 1026.20 / 924.47 | 191.79 / 188.40 / 147.18 | 1662.12 / 1651.13 / 1589.92 | 1353.47 / 1253.91 / 1075.99 | 3035.78 / 2945.02 / 2661.57 | 219.70 / 221.07 / 229.61 |

| 模型 / 夹具 | 总推理范围 A（ms） | 总推理范围 B（ms） | 总推理范围 C（ms） | 视觉 A→C | TTFT A→C | 总推理 A→C |
|---|---:|---:|---:|---:|---:|---:|
| 1.6 小图 | 381.61–504.42 | 383.84–947.45 | 378.06–1268.26 | +13.9% | +22.5% | +12.2% |
| 1.6 大图 | 2642.69–3968.99 | 2520.05–3547.26 | 2542.51–3888.78 | −27.1% | −29.5% | −15.3% |
| 1.8 小图 | 390.08–2222.24 | 434.23–701.48 | 427.25–909.18 | −0.8% | +16.4% | +10.5% |
| 1.8 大图 | 2691.50–3583.72 | 2558.05–3212.63 | 2535.27–3268.72 | −15.8% | −20.5% | −12.3% |

各阶段独立取中位数，不能相加推算总推理中位数。范围列上界也是 10 个样本下的
nearest-rank P95，只是观测最大值，不作为稳定的尾延迟估计。大图总推理 A→C
按相邻轮次配对后，两版均有 **9/10** 轮变快，配对百分比中位数分别为 **−7.1%**、
**−8.0%**。LM Prefill 和 Decode 在 A/B/C 间未改动，其波动不计入单项优化收益。
大图最终 Decode 仍约占总耗时 60%。

**小图复验**：首轮两版的总推理中位数都升高。独立再跑 12 轮（六种 A/B/C
排列各用两次，另各预跑一次），所有原始输出仍逐字节相同：

| 模型 | 总推理中位数 A / B / C（ms） | A→C 中位数变化 | A→C 配对变化中位数 | C 更快的轮次 |
|---|---:|---:|---:|---:|
| 1.6 | 412.14 / 417.73 / 408.26 | −0.9% | +0.5% | 5/12 |
| 1.8 | 577.67 / 482.50 / 471.36 | −18.4% | −3.8% | 7/12 |

首轮的小图变慢未复现，复验也不足以宣称小图加速：600 patch 不走 f16-K，
且短任务的延迟波动大于实测分配节省。两个批次分别报告，不合并或剔除慢样本。

### 复跑方法

在独立工作树分别以相同 Bazel release 配置构建并留存 `mllm_cli` 和 `bench_ops`：

1. **C** 用本节对应的交付代码。**B** 在 `paddleocr_tower.cpp` 把 `scratch_rows`
   分配恢复为零初始化（原 B 用 `std::vector<float>(size)`；只对照零初始化时可把
   `std::make_unique_for_overwrite` 替换为 `std::make_unique`），保留所有脏标记。
2. **A** 在 B 上只恢复 `mllm_attention_full_fused_f16k` 的 P·V 循环：先加载 4 个
   `pf[jj]`，再按 `dd` 外层、`jj` 内层累加，保留每 lane 的 Softmax 状态。若复测
   Softmax 状态布局本身，则继续只恢复 `8a9259d0f0` 的 f16-K kernel 和对应的
   `atIndex:2` 动态 threadgroup 内存大小（每 SIMD 组 88 个 `float`）。
3. 各 CLI 先通过严格 Metal golden。用 `python3 cpp/pl/mllm/bench/testdata/gen_doc_images.py "$WORK"`
   生成一批图；清除 `MLLM_VISION_PROFILE`、`MLLM_LAYER_PROFILE`、`MLLM_PREFILL_CHUNK`
   和 `MLLM_DISABLE_*`、`MLLM_DECODE_GQA_*` 等覆盖项。每个模型 / 尺寸依次跑 `ABC`
   （预跑）及 `ABC CBA BCA ACB CAB BAC ABC CBA BCA ACB`，不要并发跑。小图复验的
   12 个正式轮次为 `ABC ACB BAC BCA CAB CBA CBA CAB BCA BAC ACB ABC`。

每次运行用同一条命令，`CLI` 指向本轮选择的二进制，`WORK` 为同一批夹具的目录，
`v` 和 `size` 分别取 `1.6` / `1.8` 和 `small` / `large`，`cap` 分别取 128 / 512：

```bash
prefix="$MODELS/paddleocr-vl-$v/PaddleOCR-VL-$v-GGUF"
"$CLI" -m "$prefix.gguf" --mmproj "$prefix-mmproj.gguf" \
    --image "$WORK/doc_$size.png" --chat -p 'OCR:' -n "$cap" -t 0 \
    --repeat-penalty 1 --backend metal --ctx 8192
```

保留 stdout 逐字节 `cmp`，从 stderr 读取各阶段耗时与 token 数。大图 P·V 微基准用
两版各自的 `bench_ops --backend metal --only attn_full`；测 `alloc` 时才设置
`MLLM_VISION_PROFILE=1`，同一命令传两次 `--image`、`-n 1` 并取第二个 `alloc`。

---

## 基线 2026-12-15（decode attention 函数常量特化 + threadgroup 折叠）

**环境**: Apple M4 Pro，macOS 27.2.1，`--config=release`，PaddleOCR-VL-1.8
GGUF（Q8_0）。对比基线 = `HEAD ad1031d9bc` 的独立二进制，同机交替测量。

### 改动

1. **decode attention 的 `(group, dpl)` 函数常量特化**。`mllm_attention_decode`
   / `mllm_attention_decode_gqa` / 新增的 `..._gqa_tg` 三个 kernel 的每线程
   状态是局部数组（`qreg[GMAX*DMAX]` / `acc[GMAX*DMAX]`），用**运行时**下标
   索引会把它们从寄存器文件挤到栈内存 —— 这正是 GQA kernel「每个 key 给 8 个
   query head 打分」的内层循环此前要 ~45 ns/key 而不是 ~12 ns 的原因。现在
   `mllm_dec_gqa_group` / `mllm_dec_gqa_dpl` 声明为 `[[function_constant]]`，
   host 侧 `specialized_gqa_ps()` 按 `(group, dpl)` 惰性构建并缓存 pipeline
   （`group*9+dpl` 索引，81 槽）。循环界编译期已知 ⇒ 数组留在寄存器、两层循环
   展开。`mllm_attention_decode` 本身只消费 `dpl`（KV head 由运行时
   `num_heads / num_kv_heads` 推出），因此固定用 `group = 1` 特化，
   `group > 8` 的模型仍走这个 kernel 而不是静默退回 blockwise flash。
2. **新增 `mllm_attention_decode_gqa_tg`（threadgroup 折叠 partial）**。旧 GQA
   路径每个 (kv_head, split, simdgroup) 写一份 partial 到**全局**内存再由
   merge kernel 归并：870 key 时是 256 份 × 8 query head × 128 dim ≈ 1 MiB 的
   写回读 + 一个只有 16 个 threadgroup、串行 128 次循环的 merge dispatch。
   新变体先把同一 split 的 `nsg` 份 partial 经 threadgroup 内存折叠，全局只剩
   **每 (kv_head, split) 一份**（流量与 merge 循环各缩 8x），布局与
   `mllm_attention_decode_gqa_merge` 在 `num_parts == num_splits` 时一致，
   复用同一个 merge kernel。threadgroup 内存需求 `nsg * group * (head_dim+2)`
   float，host 侧在 8 / 4 之间挑能塞进 32 KiB 的，都不行就回退旧路径。
3. **GQA 切入阈值 `gqa_min_seq = 640`**（`MLLM_DECODE_GQA_MIN_SEQ` 可覆盖）。
   低于此长度时 GQA 的 partial 写 + merge dispatch 比省下的 KV 重读更贵。
   `MLLM_DISABLE_DECODE_GQA=1` / `MLLM_DISABLE_DECODE_GQA_TG=1` 可在同一
   二进制上分别回退两条路径做 A/B。
4. **`bench_ops` 新增两个小节**：`decode_layer`（按 `TransformerLayer::Forward`
   的真实 op 顺序把一整层 chained 18 次，直接给出 ms/layer 与 ms/token）与
   `append_kv`（prefill chunk 形状的 KV 拷贝）。

### 正确性

| 检查 | 结果 |
| --- | --- |
| `bazel test //cpp/pl/mllm/...` | **15/15 PASSED**（含 GQA 分片 / causal parity） |
| `e2e_golden_ocr`（4 用例 stdout SHA-256 + 语义断言） | **4/4 PASSED**，哈希与冻结 golden 逐字节一致 |
| 端到端 A/B 输出文本（ocr_small / ocr_large / text_long） | **三例全部 IDENTICAL** |

### 性能 — 一层 decode chained（`bench_ops --only decode_layer`，同一二进制三配置）

ms/layer（18 层 chained，PaddleOCR-VL 维度 hidden 1024 / 16 heads / 2 KV /
hd 128 / inter 8960，每层独立 KV cache）：

| seq | plain（`DISABLE_GQA`） | GQA 旧（`DISABLE_GQA_TG`） | **默认（GQA + tg 折叠）** | vs plain |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 0.1934 | 0.1924 | 0.1931 | — |
| 256 | 0.2058 | 0.2020 | 0.2043 | — |
| 512 | 0.2143 | 0.2141 | 0.2168 | — |
| 870 | 0.2310 | 0.2411 | **0.2201** | 1.05x |
| 1024 | 0.2377 | 0.2434 | **0.2308** | 1.03x |
| 1536 | 0.2588 | 0.2491 | **0.2277** | 1.14x |
| 2048 | 0.2832 | 0.2568 | **0.2352** | 1.20x |
| 4096 | 0.3711 | 0.3002 | **0.2614** | 1.42x |

只看 `attention` 这一个 op（ms）：

| seq | plain | GQA 旧 | **默认** | 默认 vs plain / vs GQA 旧 |
| ---: | ---: | ---: | ---: | ---: |
| 512 | 0.0319 | 0.0332 | 0.0324 | —（阈值以下，走 plain） |
| 870 | 0.0482 | 0.0595 | **0.0381** | **1.27x / 1.56x** |
| 1024 | 0.0582 | 0.0612 | **0.0386** | 1.51x / 1.59x |
| 1536 | 0.0771 | 0.0678 | **0.0454** | 1.70x / 1.49x |
| 2048 | 0.1346 | 0.0730 | **0.0528** | **2.55x / 1.38x** |
| 4096 | 0.1915 | 0.0982 | **0.0764** | **2.51x / 1.29x** |

要点：

- **函数常量特化让 GQA 路径在 870 key 上反超 plain**（0.0595 → 0.0381）。
  特化之前 GQA 在短上下文是**负收益**，这正是阈值从 256 抬到 640 的原因；
  特化之后 crossover 明显左移，640 这个值偏保守，但两个方向都没有实测回退。
- **threadgroup 折叠的收益是固定成本**（partial 往返 + merge 循环），所以
  seq 越短占比越大：870 key 时 1.56x，4096 key 时 1.29x。
- 一层里 `gate_up_fused` + `down_proj`（~0.145 ms）仍是最大头，attention 在
  870 key 只占 ~0.038 ms（约 17%）。

### 性能 — 端到端 A/B（`mllm_cli_ab.sh`，3 轮交替取中位数）

| case | prompt tok | gen | base decode ms | new decode ms | decode 加速 | base tok/s | new tok/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text_long | 93 | 128 | 524.8 | **413.1** | **1.27x** | 243.9 | **309.9** |
| ocr_small | 197 | 256 | 999.4 | **796.9** | **1.25x** | 256.1 | **321.2** |
| ocr_large | 869 | 256 | 1184.4 | **901.1** | **1.31x** | 216.1 | **284.1** |

prefill 无变化（ocr_large 1459.7 → 1420.0 ms，ocr_small 298.8 → 268.3 ms，
在 run-to-run 波动内），符合「本次只改 decode attention」的预期。

### 口径与负结果

- **`decode_layer` 必须每层一个独立 KV cache**。早期版本 18 次 rep 全打同一个
  cache，KV 常驻 SLC，字节读得最多的 plain kernel 被系统性低估，测出来的
  crossover 长度是错的。改成 `ConfigureDeviceKV(kLayers, ...)` 后与端到端一致。
- **prefill 的 `p:append_kv` 174 ms 是 profiler 假象**。`bench_ops --only
  append_kv` 实测 256 行 × 2 kvh × hd128 只有 **0.0081 ms**（869 行 0.0115 ms），
  72 次调用合计 < 1 ms；纯文本 401 token prefill 的 layer-profile 也只有
  14.7 ms（1.6%）。所谓「append_kv 占 prefill 25%」不成立，不要再据此优化。
- **profile 打点会放大 decode**（见上一节警告），本次所有吞吐数字均在关闭
  profiler 的条件下取得。

### 结论 / 下一步

decode 侧的 attention 已不再是瓶颈（870 key 下 ~17% 的一层时间）。OCR 场景
剩下的最大头是**视觉塔**：doc_large 的 LM prefill 各阶段合计 ~342 ms，而
prefill 总计 ~1507 ms ⇒ 视觉塔约 1100 ms（~73%），其中 `blk_attn` ~489 ms
（hd=72 的 fused kernel，~3.3 TFLOP/s）、QKV/MLP 的 MPS f16 GEMM ~576 ms
（~5.5 TFLOP/s，已贴近 MPS 在本机的水平）。

---

## 基线 2026-12-14（SPM 编码修复 + prefill 同步消除 + causal attention 2D tile + vision f16-K）

**环境**: Apple M4 Pro，macOS 27.2.1，`--config=release`，官方 BF16
PaddleOCR-VL-1.8 GGUF。改动明细与逐项验收见
[REVIEW_2026-12-14.md](REVIEW_2026-12-14.md) 第 6 节。

### 改动

1. **SPM `▁` 编码修复**（正确性）：`tokenizer/` 实现 SentencePiece BPE
   （空白转 `▁`、逐 codepoint 播种、score 降序合并、`gen` 世代计数器）。
   与 `llama-tokenize` **27/27 用例逐 token id 一致**。
2. **prefill 只在末尾 chunk 做 `SyncToHost`**：`engine/engine.cpp`。
3. **LM prefill causal attention 2D tile kernel**：
   `mllm_attention_causal_fused`（simdgroup 8x8 f32 fragment）。
   `MLLM_DISABLE_CAUSAL_FUSED=1` 可 A/B 回退。
4. **视觉塔 attention K 存 f16**：新增 `mllm_attention_full_fused_f16k`
   （S^T 走 half fragment，P/V 与 O 累加保持 f32）与 `mllm_kv_transpose_f16`。
   `MLLM_DISABLE_VISION_F16K=1` 可 A/B 回退。
5. **`bench_ops` 增加 LM prefill GEMM 形状**（256/1024 batch × LM 维度）。
6. **`MLLM_PREFILL_CHUNK`** 环境变量可覆盖 prefill chunk 大小（默认 256）。

### 正确性

| 检查 | 结果 |
| --- | --- |
| `bazel test //cpp/pl/mllm/...` | **15/15 PASSED**（含新增 `AttentionFullParityF16KDims`） |
| `e2e_golden_ocr`（4 用例 SHA-256 + 语义断言） | **4/4 PASSED** |
| `e2e_tokenizer_parity` vs `llama-tokenize` | **27/27 SPM PASSED**（8 个 GPT-2 用例缺权重 SKIP） |

`text_long` 的 golden 因编码回到真实分布（175 → 93 token）重新标定并冻结。

### 性能 — LM prefill / decode（`perf_bench.sh`，best-of-3，按 token 数对齐）

对比基线为 `HEAD 34f03c750e` 的独立 worktree 构建，串行交替测量。

| prompt tok | 基线 prefill ms | 本版 prefill ms | prefill 加速 | 基线 decode tok/s | 本版 decode tok/s |
| ---: | ---: | ---: | ---: | ---: | ---: |
| ~220 | 91.63 | **75.70** | **1.21x** | 164.86 | **175.54** |
| ~880 | 343.01 | **207.23** | **1.66x** | 129.56 | **140.02** |
| ~1760 | 1014.73 | **478.48** | **2.12x** | 102.65 | **110.55** |
| ~3520 | 3695.32 | **1397.01** | **2.65x** | 71.66 | **75.57** |
| ~5280 | 8258.79 | **3010.15** | **2.74x** | 53.99 | **56.82** |

### 性能 — causal attention kernel A/B（同一构建，1860 token）

| kernel | prefill ms |
| --- | ---: |
| `attention_flash_batch`（旧） | 1082 – 1109 |
| `attention_causal_fused`（新） | **547 – 560** |

### 性能 — op 微基准（`bench_ops`，LM prefill GEMM 形状）

| shape (batch × out × in) | ms | TFLOP/s |
| --- | ---: | ---: |
| 256 × 2048 × 1024 | 0.353 | 3.05 |
| 256 × 256 × 1024 | 0.180 | 0.74 |
| 256 × 1024 × 2048 | 0.379 | 2.83 |
| 256 × 3072 × 1024 | 0.436 | 3.70 |
| 256 × 1024 × 3072 | 0.487 | 3.31 |
| 1024 × 2048 × 1024 | 0.873 | 4.92 |
| 1024 × 6144 × 1024 | 2.300 | 5.60 |
| 1024 × 1024 × 3072 | 1.267 | 5.08 |

（含每次调用的 sync；纯 GEMM 约 4.3–4.8 TFLOP/s。）

### 性能 — vision attention f16-K A/B（`bench_ops`，`attn_full`）

| n | f32 kernel | f16-K kernel | 加速 |
| ---: | ---: | ---: | ---: |
| 768（n < 1024，不触发） | 1.530 ms / 1.78 TFLOP/s | 1.555 ms / 1.75 TFLOP/s | — |
| 3456 | 27.082 ms / 2.03 TFLOP/s | **18.510 ms / 2.97 TFLOP/s** | **1.46x** |

### 性能 — 视觉塔分层 profile（doc_large，n=3456）

| stage | f32 | f16-K |
| --- | ---: | ---: |
| `blk_attn` | 663.50 ms | **511.27 ms**（-23%） |
| `blk_qkv` | 213.49 ms | 232.86 ms |
| `blk_mlp` | 402.01 ms | 436.79 ms |
| 合计 | 1394.29 ms | **1345.69 ms** |

### 性能 — OCR 端到端（`golden_ocr_regression.sh`，单次冷进程）

| case | prompt tok | prefill ms | decode ms | tok/s |
| --- | ---: | ---: | ---: | ---: |
| text_short | 4 | 64.22 | 27.63 | — |
| text_long | 93 | 99.46 | 107.61 | 148.68 |
| ocr_small | 197 | 394.02 | 307.81 | 155.94 |
| ocr_large | 869 | **1389.36** | 434.91 | 110.37 |

（同一构建上 `MLLM_DISABLE_VISION_F16K=1` 时 `ocr_large` prefill 为
1614 / 1831 / 1975 ms；开启后为 1479 / 1509 / 1612 ms。）

### 负结果（实测否决）

- **o_proj / down_proj 并入 `MatMulFused`**：`MatMulFused` 是"共享同一输入的
  N 个 GEMM"，而这两个投影的输入各自只被一个 GEMM 消费，无可共享输入；
  可省的 f32→f16 中转 ≤2%。
- **decode greedy GPU argmax**：414 KB logits 回传 + host argmax ≈ 0.1 ms，
  占 5.6 ms/token 的 ~2%。真正的 decode 开销是每层 ~10 次 dispatch。
- **增大 prefill chunk**：孤立 GEMM 吞吐随 batch 上升（3.05 → 5.60 TFLOP/s），
  但 1023 token 端到端完全持平（232–244 ms，chunk 128–2048）。保持 256。

### 瓶颈定位（修正）

- **prefill 是 GPU-bound**：`/usr/bin/time` 显示 8184 token prefill 耗时
  6416 ms，而全进程 user CPU 只增加 0.23 s（~4%）。
- **视觉塔 attention 是 K/V 带宽瓶颈**：doc_large 理论 K/V 读取量
  ≈ 186 GB → 0.68 s @ 273 GB/s，与实测 `blk_attn` 685 ms 吻合。
  提高每 simdgroup 的 query 行数已实测失败（寄存器压力，慢 3 倍），
  唯一剩下的杠杆是降低每元素字节数 —— 已通过 K 存 f16 拿到 1.30–1.46x。
  > **已被后续判界实验修正**：K 转 f16 之后再减半 V 的字节数只快 2.9%，
  > 说明当前 kernel 是算力/指令数受限而非带宽受限，详见下文
  > 「视觉塔细粒度 profile + attention 判界」。
  V **不能**跟着降：MSL 的 `simdgroup_multiply_accumulate` 没有 half 操作数
  + float 累加器的重载，而 `O += P V` 要在 3456 项上累加，half 的随机游走
  误差约 1.8%。
- **视觉塔新的最大头**：`blk_mlp`（437 ms）与 `blk_qkv`（233 ms）之和已超过
  `blk_attn`（511 ms），下一步应先 profile 这两段。

---

## 度量修正 2026-12-14（bench_ops 字节口径 + 视觉塔 host/GPU 拆分）

本节只修正**度量口径**，不改任何推理逻辑。起因：量化 GEMV 的 GB/s 口径
把权重按 4 B/元素计（实为 f32），导致历史基线里出现 983 GB/s —— 超过
M4 Pro 统一内存 273 GB/s 的硬件上限，本身就是口径错误的铁证。

### 修正 1：量化 GEMV 的权重字节数

`MetalBackend::ImportWeights` 对 Q8_0/Q4_0 **保持原始格式**（不反量化成
f16），`mllm_gemv_q8_0` / `mllm_gemv_q4_0` 直接读块，因此每元素字节数是：

| dtype | 块布局 | B/元素 | 旧口径 | 虚高倍数 |
| --- | --- | ---: | ---: | ---: |
| Q8_0 | 2 B scale + 32 × int8 = 34 B / 32 | **1.0625** | 4.0 | 3.76x |
| Q4_0 | 2 B scale + 16 × nibble = 18 B / 32 | **0.5625** | 4.0 | 7.11x |
| F16 | 2 B | 2.0 | 2.0 | 1.0x（但 x/out 仍按 2 B 计，偏小） |

`bench_ops` 现在用 `gemv_bytes()` 按权重 dtype 计算。修正后实测（Metal）：

| op | 单次 | chained |
| --- | ---: | ---: |
| gemv q8_0 32000×4096 | 1.029 ms / **135.5 GB/s** | 0.634 ms / **219.7 GB/s** |
| gemv q8_0 151936×1024 | 1.195 ms / **138.9 GB/s** | 0.771 ms / **215.1 GB/s** |
| gemv q4_0 32000×4096 | 1.068 ms / **69.2 GB/s** | 0.355 ms / **208.2 GB/s** |
| gemv q4_0 151936×1024 | 1.367 ms / **64.4 GB/s** | 0.408 ms / **215.8 GB/s** |
| gemv f16 103424×1024 | — | 1.061 ms / **199.9 GB/s** |

读这张表的两个要点：

- **只有 chained 列对 decode 有意义**。单次列含一次 commit+wait 往返
  （约 0.12 ms 地板），小形状上完全被它支配；chained 把 64 次 dispatch
  编进一个 command buffer，才是真实的单 kernel 成本。
- **GEMV 本身已经贴近带宽墙**：chained 稳定在 208–220 GB/s，即 273 GB/s
  的 **76–81%**。而 decode 端到端折算只有 ~156 GB/s（175 tok/s ×
  ~892 MB/token）。也就是说 decode 的缺口**不在 GEMV 的字节效率**，而在
  GEMV 之外（attention / norm / 每层 ~10 次 dispatch 的间隔）。
  「向量化 GEMV 载入」这类改动的收益上限因此远低于直觉。

> 历史小节（2026-09-12 / 2026-09-18 等）里的量化 GB/s 数字均为旧口径，
> 已在对应表格处标注；**不要**用它们做跨版本带宽对比。

### 修正 2：视觉塔 host / backend+GPU 拆分

`VisionProfiler` 新增 `host_mark()`（不做 `Synchronize`）与 `mark()`
（flush + wait）两种打点，并在析构时打印 host-only / backend+GPU 占比。
doc_large（n=3456）**同一进程内第二次编码**（排除冷启动）的拆分：

| 阶段 | ms | 归属 |
| --- | ---: | --- |
| preprocess（bicubic resize + normalize） | 9.92 | host |
| patchify | 1.40 | host |
| rope_tables | 0.50 | host |
| alloc（8 个大 `std::vector` 零初始化） | 18.08 | host |
| patch_embed | 13.26 | backend+GPU |
| blk_qkv | 218.80 | backend+GPU |
| blk_attn | 541.76 | backend+GPU |
| blk_oproj | 97.61 | backend+GPU |
| blk_mlp | 386.58 | backend+GPU |
| post_ln_sync / merge_patches / projector | 3.36 / 2.00 / 16.24 | backend+GPU |
| **合计** | **1309.76** | host **29.90 ms (2.3%)** / backend+GPU **1279.60 ms (97.7%)** |

结论：

- **host 侧预处理不是瓶颈**（2.3%），GPU 优化不需要为它让路。唯一值得
  顺手做掉的是 `alloc` 的 ~18 ms（8 个 `std::vector<float>` 的零初始化，
  约 100 MB），改成一次性 arena 或 `resize` 免零初始化即可省 ~1.4%。
- **冷启动会污染第一张图的 profile**：单图冷进程里 `patch_embed` 记到
  578 ms，而同进程第二张图只有 13.26 ms —— 差出的 ~565 ms 是一次性预热
  （首个 backend 调用触发 pipeline/buffer/MPS 初始化），**不是**每张图的
  成本。后续所有视觉塔 profile 必须用「同进程第二张图」的数字，否则会把
  预热误判成 patch embed 的热点。

---

## 基线 2026-12-14（decode GEMV 改为 simdgroup-per-row）

### 改动

`mllm_gemv_f16` / `mllm_gemv_f32` 及其 fused 变体从「NT=4 split-K + threadgroup
内存 + barrier 归约」改为**一个 simdgroup（32 lane）负责一行 + `simd_sum` 归约**，
并在 `in_dim % 4 == 0` 时使用真正的向量载入（`float4` / `half4` 指针解引用，
单条 16 B / 8 B load）。host 侧 dispatch 统一为 `out_dim × 32` 线程、不再绑定
threadgroup 内存（量化 kernel 早就是这个几何，现在四条路径一致）。

同时给 `TransformerLayer::Forward`（单 token decode）补上 `d:` 前缀的分层
打点，与 prefill 的 `p:` 对称，用于定位 decode 内部构成。

### 微基准（`bench_ops`，Metal，chained）

| shape | 改前 | 改后 |
| --- | ---: | ---: |
| gemv f16 103424×1024 | 199.9 GB/s | **216.7 GB/s** |
| gemv f16 3072×1024 | 292.0 GB/s | **342.6 GB/s** |
| gemv f16 1024×2048 | 160.1 GB/s | **387.2 GB/s** |
| gemv f32 32000×4096（单次） | 162.5 GB/s | **188.5 GB/s** |

注意：小形状的 GB/s 超过 273 GB/s 的 DRAM 峰值是**权重常驻 GPU cache** 的
结果，不能当作 DRAM 带宽读数；只有 103424×1024（212 MB）这类装不下 cache
的形状才反映真实带宽。

### 端到端 A/B（`perf_bench.sh`，best-of-3，gen=64，同机交替测量）

| prompt tok | 改前 decode tok/s | 改后 decode tok/s | 加速 |
| ---: | ---: | ---: | ---: |
| 28 | 170.22 | **229.83** | **1.35x** |
| 109 | 177.82 | **232.10** | **1.31x** |
| 433 | 157.10 | **197.89** | **1.26x** |

端到端收益（+26~35%）远大于微基准的 +8%，因为 decode 的绝大部分 GEMV 是
每层的小形状（1024×1024 ~ 3072×1024），那里旧几何的 barrier + threadgroup
归约开销占主导，而不是字节效率。

### 正确性

- `bazel test //cpp/pl/mllm/...`：**15/15 PASSED**
- `e2e_golden_ocr`：**4/4 PASSED**，stdout SHA-256 与语义断言均未变化
  —— 归约顺序从 4 路 threadgroup 求和改为 `simd_sum`，实测输出仍逐字节一致。
- `e2e_tokenizer_parity`：不受影响（GEMV 不参与）。

### 结论（修正上一节的推断）

上一节据 chained 微基准推断「GEMV 已贴近带宽墙，decode 缺口在 dispatch 而
不在 GEMV」。**这个推断只对大形状成立**：小形状 GEMV 的瓶颈是线程几何
（每行 4 线程 + barrier），改成 simdgroup-per-row 后 decode 直接 +26~35%。
也就是说 decode 侧「GEMV 字节效率」和「dispatch 几何」是**两个独立的杠杆**，
前者已接近上限，后者此前还有很大空间。

---

## 视觉塔细粒度 profile + attention 判界（2026-12-14）

### 块内细分（doc_large，n=3456，**同进程第二张图**，27 层合计）

`VisionProfiler` 在 ViT block 内补了细粒度打点（`blk_qkv` / `blk_oproj` /
`blk_mlp` 拆成 GEMM 与逐元素两段）：

| 阶段 | ms | 性质 |
| --- | ---: | --- |
| blk_ln1 | 7.92 | 逐元素 |
| **blk_qkv_gemm** | **144.36** | MPS f16 GEMM ×3（~5.2 TFLOP/s） |
| blk_qkv_bias | 15.39 | 逐元素 ×3 |
| blk_qkv_rope | 12.54 | 逐元素 |
| **blk_attn** | **519.26** | fused flash（~2.9 TFLOP/s） |
| **blk_oproj_gemm** | **52.91** | MPS f16 GEMM（~4.7 TFLOP/s） |
| blk_oproj_bias_resid | 11.87 | 逐元素 |
| blk_ln2 | 7.34 | 逐元素 |
| **blk_mlp_up** | **163.81** | MPS f16 GEMM（~5.7 TFLOP/s） |
| blk_mlp_bias_gelu | 32.37 | 逐元素 |
| **blk_mlp_down** | **165.50** | MPS f16 GEMM（~5.6 TFLOP/s） |
| blk_mlp_bias_resid | 11.84 | 逐元素 |
| patch_embed / projector / 其余 | ~30 | 混合 |
| **合计** | **~1188** | GEMM 527（44%）/ attention 519（44%）/ 逐元素 99（8%） |

结论：
- **GEMM 已在 MPS 的合理区间**（4.7–5.7 TFLOP/s），不是洼地。
- **逐元素算子合计只有 99 ms（8%）**，把 LN/bias/GELU/RoPE 融合成更少的
  dispatch 最多省一半，约 50 ms（4%）——远低于「融合 QKV 可省 92 ms」这类
  基于旧 profile 的估计。
- 视觉塔唯一的大洼地仍是 attention（44%，~2.9 TFLOP/s）。

### attention 判界实验（否决「K/V 带宽瓶颈」）

此前的瓶颈定位写的是「视觉塔 attention 是 K/V 带宽瓶颈」（doc_large 理论
K/V 读取 ≈186 GB → 0.68 s @ 273 GB/s）。用探针直接验证：把
`mllm_attention_full_fused_f16k` 里 V 的读取行号减半（**字节数减半、load
指令数不变**，结果故意算错，仅用于计时），跑 `bench_ops`：

| n=3456, h=16, hd=72 | ms | TFLOP/s |
| --- | ---: | ---: |
| 正常 | 18.510 | 2.97 |
| V 字节减半（探针） | **17.970** | 3.06 |

**只快 2.9%** ⇒ 当前 kernel **不是 V 带宽受限**。旁证：K 已是 f16、V 仍是
f32，理论 DRAM 流量约 140 GB / 18.5 ms ≈ 7.5 TB/s，远超 273 GB/s，说明绝大
部分 K/V 读取由 GPU cache 命中，DRAM 根本不是瓶颈。

修正后的判断：**视觉 attention 是算力/指令数受限**（~3 TFLOP/s vs f32 峰值
~9.2）。剩余杠杆是 kernel 的指令效率（每 32-key block 里 36 次 f16 matmul +
36 次 f32 matmul + 8 行 × (simd_max + 2×exp + simd_sum) + 4–5 次
`simdgroup_barrier`），而不是每元素字节数。之前「提高每 simdgroup 的 query
行数会因寄存器压力慢 3 倍」的负结果仍然成立。

### half P·V 尝试（负结果，2026-12-14）

既然是算力受限，把剩下的一半 matmul（`O += P V`）也搬上 half fragment 是最
直接的想法。四个变体，全部在 `bench_ops` 的 `attn_full n=3456 h=16 hd=72`
上测（基线 18.21 ms / 3.02 TFLOP/s）：

| 变体 | ms | 结论 |
| --- | ---: | --- |
| 基线（当前 kernel：K f16，P·V f32） | 18.21 | — |
| V 字节减半探针 | 17.97 | −2.9%，非带宽受限 |
| 全 half P·V + 全 half 累加 + 去掉 rescale | **13.64** | 数字最好，但结果不可用（half 累加 3456 项） |
| V 经 threadgroup staging 共享 + half P·V | 56.60 | 慢 3.1x：每 block 2 次 `threadgroup_barrier` + staging 远超收益 |
| 设备端 f16 V + 分块 half 累加 + f32 flush | 28.43 | 慢 1.6x |

根因：**MSL 没有 fragment 加法**。要把 half 的分块累加结果并回 f32 累加器，
只能 `simdgroup_store` → 标量 half→float → `simdgroup_load` → 乘 ones 矩阵
再 `multiply_accumulate`，每个输出 fragment 每个 block 一次，代价约 10 ms。
而直接全程 half 累加又会把 3456 项的累加误差放大到 ~1.8%。

结论：**保持现有 kernel**（K f16 + P·V f32）。想再快只能改 tile 几何
（每 simdgroup 2 个 query fragment 以摊薄 load），而这条路已有「寄存器压力
慢 3 倍」的负结果，需要换 fragment 精度配置重新评估。

### kernel 代价拆分（探针，n=3456 / h=16 / hd=72，基线 18.21 ms）

| 探针 | ms | 结论 |
| --- | ---: | --- |
| K/V fragment load 外提到 block 级（72 → 18 次 load/ block） | 17.81 | load 只占 **2.2%** |
| 去掉 `O += P V` | 7.66 | P·V（f32）占 **58%** |
| 把 S^T 缩成单次 multiply | 12.98 | S^T（f16）占 **29%** |
| 剩余（softmax + rescale + barrier + epilogue） | ~2.4 | ~13% |

两条硬结论：
- **fragment load 不是瓶颈**（2.2%），所以「每 simdgroup 2 个 query fragment
  以摊薄 load」的改造方向收益上限只有 ~1% —— 不值得再试。
- f16 matmul 恰好比 f32 快 2x（36 次 5.24 ms vs 10.55 ms），所以 P·V 搬上 half
  的理论收益是 ~5 ms，但 MSL 缺 fragment 加法，flush 回 f32 的代价 ~10 ms
  （见上表负结果），净亏。

### LM prefill causal attention 的 f16-K 变体（负结果，2026-12-14）

视觉塔的 f16-K 拿到 1.46x，于是照搬了一个 `mllm_attention_causal_fused_f16k`：
同样 16 行 query tile / BN=32，`S^T = K Q^T` 走 half fragment，`P·V` 与 O 累加
保持 f32，K/V 预先转置成 per-KV-head 平面（K 顺带窄化成 f16）。
`bench_ops` 的 `attn_prefill` 实测（h=16 / kvh=2，ms，越小越好）：

| shape | f32 kernel | f16-K（Q^T 每 block 重载） | f16-K（Q^T 常驻寄存器） |
| --- | ---: | ---: | ---: |
| ctx=1024 rows=256 hd=128 | **1.445** | 1.438 | 2.047 |
| ctx=2048 rows=256 hd=128 | **2.648** | 2.796 | 2.758 |
| ctx=4096 rows=256 hd=128 | **5.121** | 5.375 | 6.773 |
| ctx=2048 rows=256 hd=32 | **0.573** | 0.985 | 0.884 |
| ctx=2048 rows=256 hd=64 | **0.981** | 1.331 | 2.112 |
| ctx=2048 rows=256 hd=96 | **1.664** | 1.932 | 2.424 |
| ctx=2048 rows=256 hd=128 | **2.627** | 2.944 | 5.548 |
| L=18 ctx=1024 rows=256 | 25.019 | **23.250** | 25.994 |
| L=18 ctx=4096 rows=256 | 82.104 | **80.287** | 91.071 |
| ctx=0 rows=4096 hd=128 | 31.615 | **28.752** | — |

结论：**否决，保留 f32 kernel**。要点：

- 只有冷 cache 的整块 prefill（ctx=0 / rows=4096）和 18 层循环的 ctx=1024 有
  ≤1.10x 的微弱收益，其余形状一律更慢，hd 越小越亏（hd=32 慢 1.7x）。
- 8 行探针（`ctx=2048 rows=8`，attention 工作量降到 1/32）两条路径同为
  0.66 ms ⇒ **K/V 转置 + 额外 dispatch 不是开销来源**，是 kernel 本身更慢。
- 与视觉塔的差别在于瓶颈类型：视觉塔 hd=72（kt=9，`of[9]` f32 + `qt[9]` half
  ≈ 110 个寄存器）装得下寄存器文件，且算力受限 ⇒ half matmul 直接兑现 2x。
  LM prefill hd=128 时 kt=16，`of[16]` f32 独占 128 个寄存器，Q^T 无论常驻
  （5.548 ms，溢出）还是每 block 重载（2.944 ms）都要付代价，half 省下的那点
  K 字节和 MMA 时间抵不过。
- 推论：hd=128 的 causal kernel 是**寄存器受限**，不是带宽/算力受限。剩下的
  杠杆是把 O 累加器搬出寄存器文件，而不是换操作数精度。

### causal kernel：O 累加器移出寄存器文件（采纳，2026-12-14）

顺着上一条的推论：`of[KT]` 在 head_dim 128 时是 16 个 f32 fragment = 128 个
寄存器，独占整个寄存器文件。改成把 O 累加器放进线程组内存（`my_o`，布局
`[8][head_dim]`，与尾声读取一致），每个 32-key block 每个 dim tile 多一次
`simdgroup_load` + `simdgroup_store`；寄存器腾出来后 Q^T fragment 也就能常驻，
不必再每 block 重载。线程组内存变成 `288（score tile）+ 8·hd（Q^T）+ 8·hd（O）`
= 2336 float/simdgroup（hd=128 时 18.7 KB，仍在 32 KB 限制内）。

`bench_ops --only attn_prefill`。这台机器的 run-to-run 漂移可达 ±15%（同一
二进制连续跑 3 次，hd=96 为 1.60 / 1.85 / 1.78 ms），所以结论只用**两个二进制
交替跑 4 轮**的中位数；单层形状另取 3 次最好值（ms）：

| shape (h=16 / kvh=2) | O 在寄存器 | O 在线程组内存 | 加速 |
| --- | ---: | ---: | ---: |
| ctx=1024 rows=256 hd=128 | 1.436 | **1.278** | 1.12x |
| ctx=2048 rows=256 hd=128 | 2.493 | **2.228** | 1.12x |
| ctx=4096 rows=256 hd=128 | 4.788 | **4.536** | 1.06x |
| ctx=2048 rows=256 hd=32 | 0.696 | 0.631 | — |
| ctx=2048 rows=256 hd=64 | 1.088 | **0.961** | 1.13x |
| ctx=2048 rows=256 hd=96 | 1.634 | 1.601 | — |
| ctx=2048 rows=256 hd=128 | 2.614 | **2.437** | 1.07x |
| L=18 ctx=1024（交替 4 轮中位数） | 25.16 | **23.07** | 1.09x |
| L=18 ctx=4096（交替 4 轮中位数） | 84.26 | 84.90 | 0.99x |

- 18 层 ctx=1024 逐轮对比：24.37 → 24.08、26.51 → 24.06、25.95 → 22.04、
  23.68 → 22.05，**四轮全部是新版更快**（1.01x / 1.10x / 1.18x / 1.07x）。
- 各 head_dim 都没有回退（此前单次测到的 hd=96 1.4x 回退是噪声）。
- 长上下文（ctx=4096、18 层循环）是持平，收益集中在 ctx ≤ 2048——寄存器溢出
  的代价随 key 块数被摊薄后，load/store 的固定成本就显出来了。
- `bench_ops` 新增 `--only <section>`，把 ~100 s 的全量 sweep 缩到 ~4 s，
  后续 kernel A/B 直接用 `--only attn_prefill`。
- 单测 `//cpp/pl/mllm:metal_backend_test` **PASSED**（41/41，含 causal /
  GQA 分片 parity）。`e2e_golden_ocr` 本轮 SKIP（`/tmp/mllm_models` 已被清空），
  需在模型就位后补跑。

---

## GQA 分片 decode attention（2026-12-14）

`mllm_attention_decode` 每个 **query head** 一个 threadgroup。PaddleOCR-VL 是
16 query heads / 2 KV heads（group = 8），于是同一份 KV 被重复读 8 次，且只有
16 个 threadgroup 在跑。

新增 `mllm_attention_decode_gqa` + `mllm_attention_decode_gqa_merge`：一个
threadgroup 负责 (KV head, 序列分片)，**每个 key 只读一次、同时给 8 个 query
head 打分**（K/V 流量降 8x），8 个 simdgroup 再细分片、各写各的 partial（无
threadgroup memory、无 barrier），最后归并 partial。

实测（Metal，M4 Pro，单次运行）：

| 上下文 | 旧 decode | GQA decode | 加速 |
| --- | ---: | ---: | ---: |
| 869 tok（ocr_large，48 tok） | 160.1 tok/s | **178.1 tok/s** | 1.11x |
| 5001 tok（64 tok） | 65.8 tok/s | **126.3 tok/s** | **1.92x** |

splits 扫描（tok/s）：

| splits | 869 tok | 5001 tok |
| ---: | ---: | ---: |
| 12 | 194 | 103 |
| 16 | 196 | 111 |
| 20 | 170 | 125 |
| 24 | 162 | 115 |

默认 `splits = clamp(seq_len / 250, 16, 32)`（869 → 16、5001 → 20，都落在实测
最优点）；`MLLM_DECODE_GQA_SPLITS` 可覆盖，`MLLM_DISABLE_DECODE_GQA=1` 回退
旧路径。触发条件：group > 1 && group ≤ 8 && head_dim % 32 == 0 &&
head_dim ≤ 256 && seq_len ≥ 256。

正确性：新增 `MetalParityTest.DeviceKVAttentionGqaSplitParity`（16/2 heads、
hd 64、seq 700，覆盖空片与非整除切片）对比 CPU 参考；15/15 单测 + 4/4 golden
OCR 输出哈希一致。

### profile 口径警告（重要）

`MLLM_LAYER_PROFILE=1` 的每个打点都会 flush + wait GPU。在长上下文 decode 下
它把 decode 从 **1008 ms 放大到 4559 ms（4.5x）**，把 `d:attention` 从几百毫秒
放大到 2.7 s。**用 layer-profile 得出的 decode 绝对耗时不能直接和 perf footer
对比**，比吞吐必须关掉 profiler。此前「长上下文 decode 崩塌」的结论有一半是
这个假象。

---

## Prefill attention：head_dim 128 的寄存器溢出（2026-12-14）

### 占比

用「跳过 dispatch」的差分法测（比 layer-profile 可靠，后者每个打点都 sync）：

| 5001 tok 纯文本 prefill | ms |
| --- | ---: |
| 正常 | 2896 |
| 跳过 `AttentionPrefillKV` | 825 |
| **attention 占比** | **2071 ms / 72%** |

### 根因：模型 head_dim 是 128，不是 64

`effective_head_dim()` 返回 128（hidden 1024 / 16 heads 只是巧合，qkv 投影输出
16×128 + 2×128 + 2×128）。于是 fused causal kernel 走 `kt = head_dim / 8 = 16`
分支，而它把 `qt[16]` + `of[16]` 两个 f32 fragment 数组**同时**钉在寄存器里：

| head_dim (kt) | ms @ ctx 2048 / rows 256 | TFLOP/s |
| ---: | ---: | ---: |
| 32 (4) | 0.508 | 2.24 |
| 64 (8) | 0.924 | 2.47 |
| 96 (12) | 1.662 | 2.06 |
| **128 (16)** | **4.817** | **0.95** ← 溢出 |

### 修法

Q^T 不再常驻寄存器：给它一个独立的 threadgroup 区域（不被 score tile 覆盖），
每个 32-key block 重新 `simdgroup_load` 一次（16 次 load / 16 次 matmul，load
代价在视觉 kernel 上实测只占 2.2%）。`of[16]` 仍然常驻。

| head_dim | 改前 | 改后 |
| ---: | ---: | ---: |
| 64 | 0.997 ms / 2.29 | 0.924 ms / 2.47 |
| 96 | 1.662 ms / 2.06 | 1.783 ms / 1.92 |
| **128** | **4.817 ms / 0.95** | **2.649 ms / 1.72**（1.82x） |

端到端（5001 tok 纯文本 prefill）：**2896 → 1712 ms（1.69x）**，attention
2129 → 1133 ms。15/15 单测 + 4/4 golden OCR 哈希不变。

### 新增微基准

`bench_ops` 加了 `attn_prefill`（ctx/rows 参数化）与 `attn_prefill_layers`
（18 层 KV 循环），覆盖整块、256 行分块、8192 容量三种形态——都是真实引擎会
发出的形状。

---

## 基线 2026-12-12（PaddleOCR-VL-1.8 升级）

**环境**: Apple M4 Pro，macOS 27.2.1，`--config=release`，官方 BF16
PaddleOCR-VL-1.8 GGUF（主模型与 mmproj 的 SHA-256 均与 Hugging Face
元数据一致）。识别网络结构与 1.6 相同，本次只升级权重及 AuraShot 的
模型发现/输出清理逻辑，不改推理算子。

### 正确性

- AuraShot 与 mllm 的 **17/17** 个构建/单元测试目标通过，包括 1.8 优先、
  1.6 兼容以及 `<fcel>` / `<nl>` 等控制标记清理测试。
- 直接运行真实权重 Metal 回归：四个 frozen golden 全部匹配，小图和大图的
  已知文本语义断言均通过。
- 同一 48-token 小图用例中，1.8 不再出现 1.6 的无关中文前缀，且能识别到
  `Page 1 of 3 | Report 2026-`；大图的 `Made we` 也未再误识别为 `ìng We're`。

### 性能 — CLI Metal 三轮中位数（48 生成 token）

| 用例 | 版本 | prefill ms | decode ms | tok/s |
| --- | --- | ---: | ---: | ---: |
| OCR doc_small (197 tok) | 1.6 | 552.56 | 350.27 | 137.04 |
| OCR doc_small (197 tok) | 1.8 | 565.75 | 326.49 | 147.02 |
| OCR doc_large (869 tok) | 1.6 | 2576.79 | 430.73 | 111.44 |
| OCR doc_large (869 tok) | 1.8 | 2599.14 | 409.25 | 117.29 |

1.8 prefill 变化为 +2.4%（小图）/ +0.9%（大图），decode 分别缩短
6.8% / 5.0%，decode 吞吐提高 7.3% / 5.2%。每个版本/用例连续运行三次并
全部计入，以中位数抑制首轮冷 shader 等离群波动。

### 性能 — AuraShot 所用 HTTP 常驻服务

同一 `mllm_server` 进程连续两次识别 doc_small（48 token），结果逐字节一致：
第一次总耗时 994.22 ms，第二次 **714.98 ms**（prefill 398.80 ms、decode
316.16 ms、151.82 tok/s）。`/v1/models` 返回 `PaddleOCR-VL-1.8-GGUF`。

---

## 基线 2026-09-12（MPS-tiled vision attention + chunk 256 + tanh/KV 修复）

**环境**: Apple M4 Pro, macOS (darwin_arm64), `--config=release`，PaddleOCR-VL-1.6 GGUF (BF16 LM + BF16/F32 mmproj)，base commit `8d624895a` + MPS-tiled attention / kPrefillChunk=256 / GELU tanh clamp / mrope device-KV 修复。

### 单元测试

`//cpp/pl/mllm/...` — **12/12 PASSED**（含新增 `MetalParityTest.AttentionFullParityPaddleOcrDims`，hd=72/n=632 真实 ViT 维度）。

### 真实模型 golden 回归（e2e_golden_ocr）

**6/6 PASSED**（Metal backend，commit `979aa3d32`）：

| 检查                                                                      | 结果 |
| ------------------------------------------------------------------------- | ---- |
| text_short / text_long stdout SHA-256 == golden                           | PASS |
| ocr_small stdout SHA-256 == golden                                        | PASS |
| ocr_small 语义：转写出图中已知文字（"The quick brown fox…"，"$1,024.50"） | PASS |
| ocr_large stdout SHA-256 == golden                                        | PASS |
| ocr_large 心智检查：非空、无 `<unk>`                                      | PASS |

golden hash 冻结于 Metal + Apple M4 Pro + `--config=release`（见
`../e2e/golden_ocr_regression.sh` 头部注释），重复运行逐字节稳定。text_long /
ocr_small / ocr_large 在 CPU 上 hash 同样成立（两后端字节一致）；text_short
在 CPU 上降为 WARN（f16 漂移，见「已知良性差异」）。

单次冷进程性能（回归脚本输出，参考值；正式对比用下文 warm 中位数）：

| case       | backend | prompt tok | gen tok | prefill ms | decode ms | tok/s  |
| ---------- | ------- | ---------- | ------- | ---------- | --------- | ------ |
| text_short | metal   | 5          | 32      | 44.56      | 165.20    | 193.71 |
| text_long  | metal   | 175        | 32      | 67.40      | 187.54    | 170.63 |
| ocr_small  | metal   | 197        | 48      | 601.69     | 324.01    | 148.14 |
| ocr_large  | metal   | 869        | 48      | 2763.63    | 404.89    | 118.55 |

### 正确性

| 用例                         | prompt tokens | 生成 | CPU vs Metal                                                           |
| ---------------------------- | ------------- | ---- | ---------------------------------------------------------------------- |
| 纯文本短 prompt              | ~6            | 32   | 前 24 token 一致后分叉（f16 精度漂移，与改动前 HEAD 行为相同，非回归） |
| 纯文本长 prompt              | 175           | 32   | **字节一致**                                                           |
| OCR doc_small (768 patches)  | 197           | 48   | **字节一致**                                                           |
| OCR doc_large (3456 patches) | 869           | 48   | **字节一致**                                                           |

注：基线修复了两个此前阻塞 Metal OCR 的 bug（GELU tanh fast-math 溢出 NaN；mrope decode device-KV 用 rope 位置做物理寻址）。修复前 Metal 上 OCR 输出全 `<unk>` 或乱码。

### 性能 — decode 微基准（bench_decode, n=64, EOS 于 8 token）

| backend | tok/s   |
| ------- | ------- |
| Metal   | 147–165 |
| CPU     | ~20     |

### 性能 — op 微基准（bench_ops 节选）

> **口径警告**：下表两列量化 GEMV 的 GB/s 均为**错误口径**（权重按 4 B/元素
> 计，实为 Q8_0 1.0625 / Q4_0 0.5625 B/元素），分别虚高 3.76x / 7.11x。
> 983 GB/s 超过 273 GB/s 硬件上限即为证据。按正确口径重算的数值与结论见
> 上文「度量修正 2026-12-14」小节；**不要**用本表的 GB/s 做带宽对比。
> ms 列不受影响。

| op                    | Metal              | CPU                |
| --------------------- | ------------------ | ------------------ |
| gemv q8_0 32000×4096  | 0.84 ms / 628 GB/s | 8.47 ms / 62 GB/s  |
| gemv q4_0 32000×4096  | 0.53 ms / 983 GB/s | 8.59 ms / 61 GB/s  |
| gemv q4_0 151936×1024 | 0.75 ms / 834 GB/s | 3.69 ms / 169 GB/s |
| attention seq=2048    | 0.42 ms            | 31.79 ms           |
| attention seq=4096    | 0.75 ms            | 79.68 ms           |

### 性能 — 端到端（CLI, warm 中位数）

| 用例                      | Metal prefill | Metal decode    | CPU prefill | CPU decode      | prefill 加速 |
| ------------------------- | ------------- | --------------- | ----------- | --------------- | ------------ |
| OCR doc_small (197 tok)   | 450–491 ms    | ~97 ms /16 tok  | 9821 ms     | 1201 ms /16 tok | **21x**      |
| OCR doc_large (869 tok)   | 2386–2480 ms  | ~123 ms /16 tok | 93790 ms    | 2473 ms /16 tok | **39x**      |
| 纯文本长 prompt (175 tok) | 63–88 ms      | 159–165 tok/s   | 2904 ms     | 14 tok/s        | **~40x**     |

### 与上一版（HEAD `8d624895a`）对比

| 用例                                             | HEAD                        | 本版            | 提升                            |
| ------------------------------------------------ | --------------------------- | --------------- | ------------------------------- |
| OCR 大图 prefill (3136 patches 噪音图, 1264 tok) | 21300 ms                    | ~5200 ms        | **4.1x**（MPS-tiled attention） |
| OCR doc_small prefill                            | 1022 ms                     | ~460 ms         | **2.2x**                        |
| OCR doc_large prefill                            | 2970 ms（chunk 64 中间态）  | ~2400 ms        | **1.24x**（chunk 256）          |
| Metal OCR 正确性                                 | 全 `<unk>`/乱码（两个 bug） | 与 CPU 字节一致 | —                               |

### 已知良性差异

- 纯文本短 prompt 在第 ~24 token 后 CPU/Metal 分叉：Metal MatMul 走 f16 GEMM，logits 接近时 argmax 翻转属预期精度漂移，与 HEAD 行为一致。
- 首轮运行（Metal shader 冷编译）prefill 慢 ~1.2-1.4x，性能数字取预热后运行。

---

## 基线 2026-09-18（A 级 vision 优化：QKV 融合 + attention K/V 预转置）

**环境**: Apple M4 Pro, macOS (darwin_arm64), `--config=release`，PaddleOCR-VL-1.6 GGUF，base commit `da7c1a523` + 本节所列改动（工作区未提交）。优化方向与分级见 [VISION_OPTIMIZATION_PLAN.md](VISION_OPTIMIZATION_PLAN.md)。

改动内容（全部为逐位等价的 A 级优化）：

1. **`MatMulFused` batch>1 f16 快速路径**（A1）：Metal 端共享输入的多个
   GEMM（vision QKV、LM prefill 的 QKV / gate-up）现在只上传 + f32→f16
   转换输入一次，随后在同一 deferred command buffer 连续 encode N 个
   MPS GEMM。此前每次 `MatMul` 都重复转换同一输入（QKV 冗余 2 次）。
   每个 GEMM 的 shape/数据/kernel 序列与独立调用完全一致。vision tower
   的 QKV 三调用改为一次 `MatMulFused`；CPU 后端走默认逐次回退，不变。
2. **fused vision attention 的 K/V 预转置**（A2）：新增 `mllm_kv_transpose`
   kernel，在 n ≥ 1024 时把 K/V 从交错布局 `[n, heads, hd]` 转成按 head
   连续的 `[heads, n, hd]` 平面（纯数据搬运），fused kernel 的 fragment
   加载从 4608B 行距变为 288B 行距。kernel 通过 `kv_stride` 参数兼容两种
   布局，小 n 维持原交错路径（转置 dispatch 开销在小图占优）。
3. **负结果记录**（未合入）：(a) threadgroup K/V staging 版（v6）——
   threadgroup memory 从 4.9KB 涨到 23.7KB，occupancy 从 ~6 跌至 1
   threadgroup/core，慢 3 倍（0.53-0.56 TFLOP/s）；(b) 16-query-row
   寄存器分块版（fused16）——寄存器/占用压力，同样慢 3 倍
   （0.63-0.67 TFLOP/s）。结论：v5 的 4.9KB/6-tg occupancy 是性能关键，
   保持 f32 的前提下的剩余空间在减少加载发射次数且不牺牲 occupancy 的
   方向上，已基本到顶；大头收益需走 B 级（f16 attention）。

### 单元测试

`//cpp/pl/mllm/...` — **15/15 PASSED**（含 `AttentionFullParity` /
`AttentionFullParityPaddleOcrDims`：CPU vs Metal 容差内一致）。

### 真实模型 golden 回归（e2e_golden_ocr）

**6/6 PASSED**，且四个用例 stdout SHA-256 与 2026-09-13 基线冻结的
golden **完全相同**——A1/A2 端到端逐字节等价（greedy decode）：

| 检查 | 结果 |
| ---- | ---- |
| text_short / text_long stdout SHA-256 == golden | PASS |
| ocr_small stdout SHA-256 == golden + 语义断言（转写正确） | PASS |
| ocr_large stdout SHA-256 == golden + sanity（非空、无 `<unk>`） | PASS |

单次冷进程性能（回归脚本输出，参考值）：

| case       | backend | prompt tok | gen tok | prefill ms | decode ms | tok/s  |
| ---------- | ------- | ---------- | ------- | ---------- | --------- | ------ |
| text_short | metal   | 5          | 32      | 83.48      | 197.55    | 161.99 |
| text_long  | metal   | 175        | 32      | 77.98      | 177.04    | 180.75 |
| ocr_small  | metal   | 197        | 48      | 402.53     | 287.50    | 166.96 |
| ocr_large  | metal   | 869        | 48      | 2039.62    | 365.90    | 131.18 |

### 性能 — op 微基准（bench_ops，vision attention）

| op                          | 2026-09-13（v5） | 本版（v5 + 转置） | 提升      |
| --------------------------- | ---------------- | ----------------- | --------- |
| attn_full n=768 h=16 hd=72  | 1.55–1.66 ms     | **1.48–1.50 ms**  | 持平略优  |
| attn_full n=3456 h=16 hd=72 | 32.5 ms          | **28.4–28.7 ms**  | **1.14x** |

### 性能 — vision tower 分层 profile（doc_large, n=3456）

| stage       | 2026-09-13 | 本版     | 变化       |
| ----------- | ---------- | -------- | ---------- |
| 总          | 1706 ms    | **1515 ms** | **-11.2%** |
| blk_attn    | 760.3      | 685.8    | -9.8%      |
| blk_mlp     | 543.6      | 475.6    | -12.5%     |
| blk_qkv     | 264.8      | 227.6    | **-14.1%**（A1 融合） |
| blk_oproj   | 88.5       | 79.3     | -10.4%     |
| patch_embed | 21.2       | 19.4     | —          |
| rope_tables | 0.16       | 0.16     | —          |

（blk_mlp/blk_oproj 路径未改动，其变化含 run-to-run 方差；blk_qkv 的
下降来自 A1 消除重复输入转换 + 减少 dispatch。）

### 性能 — 端到端（CLI, warm 中位数）与上一基线对比

| 用例                      | 2026-09-13 prefill | 本版 prefill        | 提升     |
| ------------------------- | ------------------ | ------------------- | -------- |
| OCR doc_small (197 tok)   | 319–330 ms         | **300–317 ms**      | ~1.06x   |
| OCR doc_large (869 tok)   | 1996–2083 ms       | **1805–2036 ms**    | ~1.07x   |

### 性能 — decode 微基准（bench_decode, n=64, EOS 于 8 token）

| backend | tok/s              |
| ------- | ------------------ |
| Metal   | 147.9（冷）        |

decode 路径未改动；e2e 冷进程 tok/s（131–181）与上版一致。

---

## 基线 2026-09-13（fused flash attention kernel + host 预处理优化 + MPS GEMM 缓存）

**环境**: Apple M4 Pro, macOS (darwin_arm64), `--config=release`，PaddleOCR-VL-1.6 GGUF，base commit `d56e5720d` + 本节所列改动（工作区未提交）。

改动内容：

1. **`mllm_attention_full_fused`（v5）**：单 dispatch 融合双向 vision attention
   （flash 风格，f32，无 causal mask）。S^T = K·Q^T 用 simdgroup 8x8 f32
   矩阵 fragment 计算（**完全不用 transpose 版 `simdgroup_load`**——Apple GPU
   f32 transpose load 返回乱序 fragment，已实证）；O 累加器常驻寄存器，
   online-softmax rescale 用对角矩阵 fragment 乘法（无 layout 假设），
   行 max 未移动时跳过；threadgroup 内存从 v4 的 ~9.4KB 降至 ~4.9KB，
   提高 occupancy。替代原 MPS-tiled host 循环（每 (head, tile) 一次 MPS GEMM）。
2. **host 侧预处理（bit-exact）**：`build_rope2d_tables` 查表化
   （inv_freq 与 cos/sin 按轴预计算，相同表达式相同输入，行填充改 4 段
   memcpy）；`interpolate_pos_embd` x 方向索引/权重预计算（与 y 对称的
   hoisting）。表达式与求值顺序不变，输出逐位相同。
3. **MatMul MPS 对象缓存**：`MPSMatrixMultiplication` 按 (shape, 精度)
   缓存（f16/f32 分 key），消除每次调用的 kernel 选择/调优固定开销。

### 单元测试

`//cpp/pl/mllm/...` — **15/15 PASSED**（含 `AttentionFullParity` /
`AttentionFullParityPaddleOcrDims`：CPU vs Metal 1e-4/1e-3 容差内一致）。

### 真实模型 golden 回归（e2e_golden_ocr）

**6/6 PASSED**，且四个用例 stdout SHA-256 与上一基线（2026-09-12）冻结的
golden **完全相同**——fused kernel、rope 查表化、interpolate 重排、MPS 缓存
端到端逐字节等价（greedy decode）。

单次冷进程性能（回归脚本输出，参考值）：

| case       | backend | prompt tok | gen tok | prefill ms | decode ms | tok/s  |
| ---------- | ------- | ---------- | ------- | ---------- | --------- | ------ |
| text_short | metal   | 5          | 32      | 88.68      | 208.75    | 153.29 |
| text_long  | metal   | 175        | 32      | 69.45      | 193.87    | 165.06 |
| ocr_small  | metal   | 197        | 48      | 504.55     | 306.12    | 156.80 |
| ocr_large  | metal   | 869        | 48      | 2260.89    | 391.80    | 122.51 |

### 性能 — 端到端（CLI, warm 中位数）与上一基线对比

| 用例                      | 2026-09-12 prefill | 本版 prefill      | 提升     | 本版 decode    |
| ------------------------- | ------------------ | ----------------- | -------- | -------------- |
| OCR doc_small (197 tok)   | 450–491 ms         | **319–330 ms**    | **1.4x** | ~92 ms /16 tok |
| OCR doc_large (869 tok)   | 2386–2480 ms       | **1996–2083 ms**  | **1.2x** | ~124 ms/16 tok |
| 纯文本长 prompt (175 tok) | 63–88 ms           | 65–68 ms（持平）  | —        | 171–174 tok/s  |

### 性能 — op 微基准（bench_ops，vision attention）

| op                       | MPS-tiled（上版） | fused v5（本版） | 提升     |
| ------------------------ | ---------------- | ---------------- | -------- |
| attn_full n=768 h=16 hd=72  | 6.4 ms           | **1.55–1.66 ms** | **3.9x** |
| attn_full n=3456 h=16 hd=72 | 41.6 ms          | **32.5 ms**      | **1.3x** |

fused kernel 达 1.69–1.75 TFLOP/s（f32）。剩余瓶颈：f32 simdgroup 矩阵吞吐
为 f16 一半；保持 f32 是为与 CPU 参考逐位一致（OCR 用例 CPU/Metal 字节一致
的 golden 特性依赖于此）。

### 性能 — decode 微基准（bench_decode, n=64, EOS 于 8 token）

| backend | tok/s              |
| ------- | ------------------ |
| Metal   | 159–164（warm）    |

### vision tower 分层 profile（doc_large, n=3456, 总 1706 ms）

| stage        | ms     | 备注                                  |
| ------------ | ------ | ------------------------------------- |
| blk_attn     | 760.3  | fused kernel + rope（27 层）          |
| blk_mlp      | 543.6  | up/down GEMM + GELU                   |
| blk_qkv      | 264.8  | LN + qkv GEMM + bias + rope           |
| blk_oproj    | 88.5   |                                       |
| patch_embed  | 21.2   | 上版 24.6（interpolate 直指针已生效） |
| rope_tables  | 0.16   | 上版 0.9（查表化，5.6x）              |
| 其余         | <10    | preprocess/patchify/merge/projector   |

GEMM 类合计 ~897 ms（53%）：f32↔f16 转换 kernel 实测仅占 ~2%，不值得接口
改动；MPS f16 GEMM 本身（in-repo ~4 TFLOP/s）是主要差距来源，MPS 对象缓存
实测中性（保留，省 CPU 分配）。
