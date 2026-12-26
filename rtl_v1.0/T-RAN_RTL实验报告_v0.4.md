# T-RAN RTL 实验报告 v0.4：端到端量化网络与双缓冲调度

日期：2026-12-26

本报告继续 v0.1–v0.3 的推断式 RTL 实验。所有结果均来自本地 Icarus Verilog 功能仿真和无目标库的 Yosys coarse synthesis；它不是作者原始工程、MCHPRS 红石仿真结果、真实芯片时序或面积报告。

## 1. 本轮目标

v0.3 留下两个主要缺口：

1. 只有单层算子和周期模型，没有从 Python 权重/量化参数生成 ROM 镜像、再连续运行两层网络的端到端验证。
2. 双缓冲只有周期估算，没有真正的 slot 所有权与加载/计算重叠 FSM。

v0.4 分别补齐这两项：

- `scripts/generate_e2e_network.py` 生成确定性的两层量化 ReLU 网络；
- `rtl/tb_e2e_network.v` 加载输入、权重、偏置和期望值，连续运行两层并检查输出 RAM；
- `rtl/t_ran_prefetch_scheduler.v` 实现两个 batch slot 的加载、预取、计算和完成状态机；
- `rtl/tb_prefetch_scheduler.v` 用抽象加载/计算延迟验证 slot 交替、batch 顺序和重叠。

## 2. 端到端量化网络

### 2.1 网络结构

固定随机种子 `20261226`，生成一个小型全连接网络：

```text
输入 4 -> 第一层 4 -> ReLU -> 量化 -> 第二层 2 -> ReLU -> 量化
```

量化参数两层相同：

```text
scale = 128
shift = 8
zero_point = 0
```

第一层：

```text
W1 =
[-1,  1,  1, -1]
[ 0,  0,  1,  1]
[ 0, -1, -1, -1]
[ 0,  1, -1,  1]

b1 = [0, 0, 1, 0]
```

输入：

```text
x = [1, 2, 3, 4]
```

整数累加和为：

```text
[0, 7, -8, 3]
```

经过偏置、ReLU、Q8 半上舍入量化：

```text
第一层输出 = [0, 4, 0, 2]
```

第二层：

```text
W2 =
[-1,  0,  1,  1]
[-1, -1,  1, -1]

b2 = [-1, 0]
```

把第一层输出作为输入，累加结果为：

```text
[1, -4]
```

ReLU 和量化后：

```text
第二层输出 = [1, 0]
```

测试台检查完整的 8 字节输出 RAM，因此尾组无效 lane 也必须是确定的零：

```text
expected = [1, 0, 0, 0, 0, 0, 0, 0]
```

### 2.2 乒乓存储

第一层使用：

- 输入 bank A；
- 输出 bank B。

第二层直接把 B 作为输入，输出写回 A。这样两层之间不需要额外的输出到输入拷贝：

```text
layer1: A -> B
layer2: B -> A
```

这验证了 v0.2 提出的“相邻层输入/输出 bank 分离或乒乓”约束：如果同一层的输入和输出共用 bank，多输出组写回会破坏后续组仍需读取的输入。

### 2.3 调试中确认的两个边界

第一，偏置镜像必须覆盖尾组会访问的所有地址。第二层只有 2 个有效输出，但当前层引擎仍会对 8 个 lane 执行 finalize；若无效 lane 的偏置地址未初始化，累加结果会传播为 `x`，最终把输出 RAM 写成不确定值。

生成器因此把偏置镜像补到 32 字节，覆盖第一层和第二层尾组可能访问的地址：

```python
bias = b1 + [0] * (16 - len(b1)) + b2
bias += [0] * (32 - len(bias))
```

第二，`$readmemh` 对完整 RAM 深度加载时，文件短于 RAM 会产生 “Not enough words” 警告。测试台改为显式指定加载区间：

```verilog
$readmemh({mem_dir, "/input_a.hex"}, dut.ram_a.mem, 0, 31);
$readmemh({mem_dir, "/weight.hex"}, dut.weight_mem.mem, 0, 23);
$readmemh({mem_dir, "/bias.hex"}, dut.bias_mem.mem, 0, 31);
$readmemh({mem_dir, "/expected.hex"}, expected_mem, 0, 7);
```

这不是掩盖问题：权重无效 lane 受 `valid_input`/`valid_output` 门控，偏置无效 lane 则由镜像零填充或后续 RTL 显式清零保证确定。

### 2.4 结果

```text
E2E LAYER DONE in=4 out=4 cycles=340
E2E LAYER DONE in=4 out=2 cycles=340
RESULT E2E_NETWORK_PASS
```

该测试证明的是“Python 生成的定点权重/偏置/量化参数可以被 RTL 正确读取并连续执行两层”，不是真实网络精度、训练收敛或大规模模型性能。

## 3. 双缓冲预取调度 FSM

### 3.1 模型边界

v0.3 的 `prefetch_model.py` 给出了周期估算，但它是离线公式。v0.4 增加的是可综合的 slot 控制 FSM：

- 两个 batch buffer：slot 0、slot 1；
- `load_start/load_done`：抽象输入+权重加载接口；
- `compute_start/compute_done`：抽象 MAC/层引擎计算接口；
- `load_slot`、`compute_slot`、`load_batch`、`compute_batch`；
- `completed_batches`、`batch_done`、`done`、`cycles`；
- `prefetch_ready`：下一批是否已经加载完成。

它尚未包含真实 X/W RAM、地址生成器、权重 ROM 或层引擎数据通路，因此本轮不能宣称“完整双缓冲 MAC 核已集成”。它验证的是调度规则和握手时序。

### 3.2 调度行为

对 batch B：

1. 从 slot S 加载；
2. 加载完成后启动计算；
3. 若还有 B+1，则立即把 B+1 加载到另一个 slot；
4. B 计算结束时：
   - 若 B+1 已加载，直接切换计算 slot；
   - 若 B+1 仍在加载，进入等待状态；
5. B+1 计算期间，可继续把 B+2 加载回刚释放的 slot。

测试台采用：

```text
load latency    = 256 cycles
compute latency = 32 cycles
batch count     = 3
```

期望 slot 序列为：

```text
batch 0 -> slot 0
batch 1 -> slot 1
batch 2 -> slot 0
```

实际结果：

```text
PREFETCH cycles=808 completed=3 compute_starts=3 overlap_cycles=68
RESULT PREFETCH_SCHEDULER_PASS
```

`overlap_cycles=68` 是两次计算窗口与下一批加载重叠的计数。808 个周期包含测试台完成脉冲在时钟沿后的寄存器延迟、FSM 状态切换和最后一个 batch 的计算尾部；不能把它直接当成精确的硬件周期数。

### 3.3 调试问题

实现中修掉了两个容易在真实流水里复发的状态机错误。

**2-bit slot 取反不能写 `~slot`。**

Verilog 中 2 位信号的按位取反：

```verilog
~2'd0 == 2'b11
```

这会得到 slot 3，而不是另一个 slot 1。正确写法是：

```verilog
slot ^ 2'd1
```

**等待加载完成后必须清除 `prefetch_ready`。**

如果 `S_WAIT` 在启动下一批计算时仍保留 `prefetch_ready=1`，那么下一批计算结束时，FSM 会误以为再下一批已经就绪，导致错误地连续启动计算。修复方式是在 `S_WAIT -> S_COMPUTE` 的同一拍清除旧的 ready：

```verilog
prefetch_ready <= 1'b0;
```

测试台还使用延迟一拍的 `compute_start_d/compute_slot_d/compute_batch_d` 采样启动事件，避免在同一时钟沿的 NBA 更新前读到旧 slot。

## 4. 全量回归

`scripts/run_all.py` 现在依次运行：

```text
run_rtl_matrix.py
run_layer_fsm.py
run_v03_operators.py
run_e2e_network.py
run_prefetch_scheduler.py
prefetch_model.py
run_yosys.py
```

最终输出：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
ALL_V04_CHECKS_PASS
```

v0.3 的周期模型仍保留：满配 `512→512` 单层 1024 个 group-page 下，串行约 348,160 周期，X/W 并行约 315,392 周期，双缓冲稳态约 262,248 周期。该模型假设权重读取是主要带宽瓶颈，并且双缓冲需要额外存储、无外部写冲突和真实加载器支持。

## 5. Yosys 粗综合

新增 `t_ran_prefetch_scheduler` 的无目标库 coarse 结果：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| requant | 25 | 1,078 | 257 |
| softmax8 | 342 | 5,547 | 555 |
| prac_eval（2 terms） | 59 | 1,422 | 306 |
| mac S1/ACC24 | 147 | 3,924 | 2,741 |
| prefetch_scheduler | 158 | 1,069 | 137 |

这只是通用 Yosys 粗综合计数。没有目标工艺库、ABC 映射、时钟周期、面积、功耗、布线或红石元件统计，不能据此声称可在某款 FPGA、ASIC 或 Minecraft 红石系统上达到某个频率。

## 6. 仍未完成的集成

v0.4 没有把调度器接到真实层引擎，原因是现有 `t_ran_layer_engine.v` 的输入/权重读取、地址计数器、跨页累加和输出写回仍在一个串行 FSM 中。直接插入双缓冲会同时改变地址生成、RAM 端口冲突、跨页累加、输出 bank 所有权和测试基准，回归风险较高。

下一步应按以下顺序做：

1. 为每个 slot 定义独立的 X/W 加载完成和有效位，而不是只有抽象 `load_done`。
2. 把 `load_slot` 接入加载地址生成器，把 `compute_slot` 接入层引擎的读地址和累加器。
3. 明确权重 ROM/ RAM 是否双份；若只有一份权重存储，所谓双缓冲主要只能缓冲输入和部分权重，权重带宽瓶颈不会消失。
4. 增加 `busy/ready/backpressure`，处理加载未完成、计算未完成、外部写冲突和层间 bank 切换。
5. 用更大的 `8→16→8` 或 `16→32→16` 网络验证多 group、多 page、跨层乒乓和尾组掩码。
6. 只有在拿到作者真实系数、分段边界、定点格式和误差目标后，再评估 PRAC 相对 CORDIC 的精度、延迟、面积和吞吐。

## 7. 交付文件

本轮新增或修改的主要文件：

```text
scripts/generate_e2e_network.py
scripts/run_e2e_network.py
rtl/tb_e2e_network.v
generated/e2e/input_a.hex
generated/e2e/weight.hex
generated/e2e/bias.hex
generated/e2e/expected.hex
generated/e2e/manifest.json

rtl/t_ran_prefetch_scheduler.v
rtl/tb_prefetch_scheduler.v
scripts/run_prefetch_scheduler.py
results/prefetch_scheduler_results.json

scripts/run_all.py
scripts/run_yosys.py
README.md
T-RAN_RTL实验报告_v0.4.md
```

复现命令：

```powershell
python scripts\run_all.py
```

或只运行本轮新增测试：

```powershell
python scripts\run_e2e_network.py
python scripts\run_prefetch_scheduler.py
```
