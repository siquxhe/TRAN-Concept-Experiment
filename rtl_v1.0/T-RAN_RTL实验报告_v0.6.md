# T-RAN RTL 实验报告 v0.6：流式完整层引擎

> 本工程是根据 Zenodo 论文、作者视频口述和既有实验推断出的功能级 RTL，不是作者原始红石工程、MCHPRS 存档或真实权重的逐位复刻。所有周期数均来自本测试台和 Icarus Verilog 仿真，不代表真实红石 tick、目标 FPGA 频率或面积。

## 1. 本版目标

v0.5 已证明：

- 字节流可以带 valid/ready 背压写入双 slot；
- 两个 `8×32` page 可以被调度器加载、计算和捕获；
- 但流式 page 结果还没有接入 bias、ReLU、定点量化、尾组掩码、输出 RAM 写回和 group/page 推进。

v0.6 的目标是把这些能力合并为一个可运行的**流式完整层引擎**，并用 `40→16`、`PAGE_SIZE=32`、`GROUP_SIZE=8` 的多页多组网络验证。

## 2. 模块结构

新增顶层：`rtl/t_ran_stream_layer_engine.v`。

数据通路为：

```text
外部字节流
  -> 当前 X/W slot
  -> t_ran_prefetch_scheduler 的 batch 调度
  -> t_ran_mac_core 的 8 路并行 MAC
  -> 跨 page 累加器 acc_r[8]
  -> 末页 bias 捕获
  -> ReLU
  -> 定点量化
  -> 尾组掩码
  -> A/B 输出字节 RAM
  -> 完成脉冲和 group/page 推进
```

每个 `(group,page)` batch 的输入格式固定为：

- 32 字节 X；
- 256 字节 W；
- 合计 288 字节。

权重排布是 `[group内lane][page内输入位置]`，因此一个 page 的 32 个输入位置对应 8 个输出 lane 的 32 个权重字节。

### 2.1 跨页累加

每个输出 group 有 8 个累加器。

- `cur_page == 0` 且本 page 计算启动时，累加器清零；
- MAC 完成脉冲到来时，把 MAC 结果加到 `acc_r`；
- 非最后一页推进 `cur_page`；
- 最后一页进入输出后处理。

这样 `IN_DIM=40` 被拆成 `32+8` 两个 page，尾页的有效输入长度仍由 `page_size`、`in_dim` 和当前 page 共同决定。

### 2.2 输出后处理

末页完成后，每个 lane 的处理顺序是：

1. 从 bias RAM 读取 bias；
2. 锁存累加和与 bias；
3. 执行 `sum + bias`；
4. 可选 ReLU；
5. 按 `scale/shift/zero_point` 做定点量化；
6. 超过有效输出数的 lane 写 0；
7. 写入当前输出 bank。

量化采用本工程既有 Q 格式：

```text
rounded = floor((value * scale + 2^(shift-1)) / 2^shift) + zero_point
```

最后饱和到有符号 8 位范围。测试中 `scale=128`、`shift=8`、`zero_point=0`。

### 2.3 调度与乒乓

内部实例包括：

- `t_ran_prefetch_scheduler`：slot 所有权、加载/计算 overlap、batch 完成；
- `t_ran_mac_core`：8 路 S8 MAC，累加位宽 24；
- `t_ran_byte_ram`：bias RAM、输出 A/B RAM。

输出 bank 由 `output_bank` 选择。外部可通过 `read_bank/read_addr` 回读，以便后续把一个层的输出作为下一层输入。

## 3. 测试向量

生成器：`scripts/generate_stream_layer.py`。

固定种子：`20261228`。

网络参数：

| 参数 | 值 |
|---|---:|
| `IN_DIM` | 40 |
| `OUT_DIM` | 16 |
| `PAGE_SIZE` | 32 |
| `GROUP_SIZE` | 8 |
| `page_count` | 2 |
| `group_count` | 2 |
| `batches` | 4 |
| 每 batch 字节数 | 288 |
| 总输入流字节数 | 1152 |
| bias RAM 偏移 | 64 |
| 量化参数 | `128/8/0` |
| ReLU | 开启 |

bias 为：

```text
[-1, 2, 1, 2, 2, 2, -2, 0,
 -2, -2, -1, -2, -2, -2, 0, 1]
```

Python 参考模型给出的量化输出为：

```text
[0, 20, 0, 22, 0, 14, 0, 3,
 6, 0, 12, 6, 14, 2, 4, 6]
```

测试台逐字节比较输出 RAM 的 16 个地址，并检查：

- 4 个 batch 全部完成；
- group/page 推进到 `2/2`；
- 输出写回次数为 2；
- 输出 RAM 与期望值一致。

## 4. 仿真结果

干净回归输出：

```text
STREAM_LAYER cycles=1393 groups=2 pages=2 batches=4 completed=4 overlap=120 writes=2
RESULT STREAM_LAYER_PASS
```

结果 JSON：`results/stream_layer_results.json`。

`overlap=120` 是加载窗口与 MAC 计算窗口重叠的周期计数。该数字包含测试台的字节源、slot 状态、调度握手、MAC 启动/完成和后处理，不应被解释为无 stall 稳态吞吐。

## 5. 关键调试：finalize 同沿竞争

第一次端到端运行时，4 个 batch 都能完成，但部分输出 lane 错误：

```text
addr=1 got=12 exp=14
addr=7 got=02 exp=03
addr=8 got=08 exp=06
addr=14 got=03 exp=04
addr=15 got=05 exp=06
```

临时打印显示，同一 lane 可能先出现旧 bias 或旧累加和的瞬态，随后才得到稳定值。问题不是 Python 量化公式错误：对稳定输入，量化函数的舍入、移位和 ReLU 结果均正确。

根因是原 finalize 路径把多个异步/寄存器更新放在同一个推进过程中：

- `final_k` 在状态切换时递增；
- bias RAM 是异步读；
- 累加器在 MAC 完成沿更新；
- 输出 RAM 在同一时钟沿采样地址和写数据。

即使逻辑上最终值正确，写使能和地址也可能在旧地址、旧数据或 RAM 读数据尚未稳定的窗口生效。

### 修复后的两阶段写回

状态编码改为：

```text
S_RUN          = 3'd0
S_FINAL_BIAS  = 3'd1
S_FINAL_WRITE = 3'd2
S_DONE_PULSE  = 3'd3
```

每个 lane 的流程变为：

1. `S_FINAL_BIAS`：`bias_read_addr` 已稳定，锁存 `bias_captured` 和 `sum_captured`；
2. `S_FINAL_WRITE`：仅在该状态产生 `out_we`，用两个锁存值计算输出；
3. 最后一个 lane 写完后进入 `S_DONE_PULSE`；
4. `S_DONE_PULSE` 产生 `final_done_pulse`，推进 page/group。

修复后所有 16 字节与 Python 期望一致。

## 6. 全量回归

`scripts/run_all.py` 已接入 v0.6 runner。最终输出包含：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
RESULT STREAM_PIPELINE_PASS
RESULT STREAM_LAYER_PASS
ALL_V06_CHECKS_PASS
```

v0.6 没有破坏既有 `40→16` 非流式层、端到端网络、双缓冲调度和字节流 page 测试。

## 7. 仍未覆盖的内容

本版仍是单层流式引擎，尚未完成：

- 把 v0.6 输出 RAM 作为下一层 X 流的跨层乒乓；
- 第二层从输出字节流重新加载并执行；
- 真实同步 RAM/ROM 的读延迟对齐；
- 写冲突、非法维度、超时、字节流溢出和错误恢复；
- 权重复用、多输出组并行加载和真实带宽模型；
- 目标 FPGA 频率、面积、功耗或红石 tick 数。

v0.6 的 X/W 数组仍属于行为级存储模型。它适合功能验证，但不能直接作为面积或时序结论；正式综合应替换为同步 block RAM、显式读流水线和地址/数据相位对齐。

## 8. 与论文主张的边界

本实验继续维持此前评审结论：

- PRAC 的主要可验证特征是分段有理函数/部分分式和、查表与定点拟合的工程组织；
- 本版没有获得作者的真实系数、分段边界、误差指标或硬件实现，因此没有复现“超越 CORDIC”的数值比较；
- 本版的 `40→16` 网络只验证数据流、累加、量化、写回和调度，不构成对 PRAC 算法性能或精度的证明；
- 任何周期数都不能直接等同于论文中的红石器件规模、tick 或实际推理延迟。

## 9. 复现方式

```powershell
cd t_ran_rtl
python scripts\run_stream_layer.py
```

或运行全部回归：

```powershell
python scripts\run_all.py
```

生成文件：

```text
generated/stream_layer/stream.hex
generated/stream_layer/bias.hex
generated/stream_layer/expected.hex
generated/stream_layer/manifest.json
results/stream_layer_results.json
```
