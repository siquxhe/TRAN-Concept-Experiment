# T-RAN RTL 实验报告 v0.5：字节流背压、双 Slot 存储与多页多组回归

日期：2026-12-26

v0.5 继续推进 v0.4 留下的两个集成缺口：

1. 预取调度器只有抽象 `load_done/compute_done`，没有真实字节加载、slot 存储和背压。
2. 完整层回归的维度仍偏小，缺少同一层同时包含多输入页、多输出组和跨层乒乓的大尺寸用例。

本轮新增了 page 级流式双缓冲引擎、Python 随机 page 生成器、valid/ready 源端 stall 测试，并把完整层 FSM 回归扩展到 `40→16`。

## 1. 新增的流式双缓冲 page 引擎

文件：

```text
rtl/t_ran_stream_page_engine.v
rtl/tb_stream_pipeline.v
scripts/generate_stream_pages.py
scripts/run_stream_pipeline.py
```

每个 batch 是一个固定的 `8 个输出 lane × 32 个输入` S8 MAC page：

```text
X bytes = 32
W bytes = 8 × 32 = 256
total load bytes = 288
```

内部结构：

```text
外部字节源
   │ valid/ready
   ▼
加载器 FSM ──写──> X/W slot 0 or slot 1
                         │
                         ├──> X/W 读打包 ──> S8 MAC ──> 24-bit acc
                         │
调度器 ── load_start/load_done ── 加载器
       └─ compute_start/compute_done ── MAC
```

### 1.1 Slot 存储

两个 slot 各有独立的 X 和 W 字节数组：

```verilog
reg [7:0] x_mem [0:1][0:IN_DIM-1];
reg [7:0] w_mem [0:1][0:W_BYTES-1];
```

加载器根据 `load_slot` 写入；MAC 读端口根据 `compute_slot` 读取。由于加载和计算使用不同 slot，当前 page 计算期间，另一 slot 的加载不会与读端口竞争。

这与 v0.4 的纯调度 FSM 不同：v0.5 已经有真实的字节存储、加载地址、X/W 顺序、数据握手和 MAC 结果捕获。

### 1.2 valid/ready 背压

外部源不是一次性把数据塞进模块，而是标准握手：

```verilog
input  wire        data_valid;
input  wire [7:0]  data_in;
output wire        data_ready;
```

`data_ready` 只在当前 slot 加载器活跃时为高。测试台在每 11 个字节后插入 3 个周期的源端 stall，以验证加载器不会在源端未准备好时丢字节。

加载顺序为：

```text
0..31      : X[0..31]
32..287    : W[k][j]，k 外层、j 内层
```

### 1.3 调度与 MAC 完成边沿

调度器的 `compute_done` 输入由 MAC `done` 的上升沿产生：

```verilog
assign compute_done_pulse = mac_done_raw && !mac_done_d;
```

这样即使 MAC 的 `done` 电平保持到下一次 `start`，调度器也只看到一次完成脉冲。

结果在完成脉冲当拍捕获：

```verilog
if (compute_done_pulse) begin
    out_valid <= 1'b1;
    out_batch <= compute_batch;
    out_data  <= acc_flat;
end
```

`out_data` 是 8 个 24 位有符号累加值的打包向量。

## 2. 随机数据和期望值

生成器使用固定种子 `20261227`：

- 3 个 batch；
- 每个 batch 的 X 为 `[-8,8]`；
- 权重为 `[-4,4]`；
- 每个输出 lane 是 32 个乘积之和；
- 期望值按 24 位二进制补码写成 6 位十六进制。

输出文件：

```text
generated/stream/stream.hex
generated/stream/expected.hex
generated/stream/manifest.json
```

测试台逐 lane 比较：

```verilog
if (out_data[k*ACC_W +: ACC_W] !== expected_mem[expected_idx])
    errors = errors + 1;
```

实际结果：

```text
STREAM cycles=1141 completed=3 received=3 overlap=68
RESULT STREAM_PIPELINE_PASS
```

其中：

- `completed=3`：调度器完成 3 个 batch；
- `received=3`：测试台收到 3 次结果；
- `overlap=68`：加载活跃与 MAC 计算活跃重叠的周期数。

`1141` 包含源端 stall、288 字节加载、32 周期 MAC、完成脉冲和 FSM 切换，不能当作无 stall 的稳态吞吐。无 stall 时，模型仍由 256 字节权重读取主导，而不是 32 周期 MAC。

## 3. 多页、多组和跨层乒乓回归

v0.5 在 `tb_layer_engine.v` 原有 5 个用例后增加第 6 个完整层用例：

```text
40 -> 16
输入页：2
输出组：2
输入 bank：B
输出 bank：A
权重：全 1
输入：全 1
偏置：0
量化：scale=256, shift=8, zero_point=0
```

每个输出的整数和为 40，Q8 恒等量化后仍为 40。

权重按完整输入维度的行主序写入：

```text
W[n][j] at weight_offset + n*in_dim + j
```

本轮使用：

```text
weight_offset = 640
bias_offset   = 64
```

实际结果：

```text
LAYER DONE in=40 out=16 groups=2 pages=2 cycles=1326
RESULT LAYER_FSM_PASS
```

该用例同时覆盖：

- 输入维度超过 32，产生第二页；
- 输出维度超过 8，产生第二组；
- 多输出组写回不能破坏后续组仍需读取的输入；
- 上一层输出 bank B 直接作为下一层输入，本层写回 A。

## 4. 全量回归

`scripts/run_all.py` 现在运行：

```text
run_rtl_matrix.py
run_layer_fsm.py
run_v03_operators.py
run_e2e_network.py
run_prefetch_scheduler.py
run_stream_pipeline.py
prefetch_model.py
run_yosys.py
```

完整结果：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
RESULT STREAM_PIPELINE_PASS
ALL_V05_CHECKS_PASS
```

v0.4 的端到端网络仍通过：

```text
4 -> 4 -> 2
initial = [1,2,3,4]
layer1  = [0,4,0,2]
layer2  = [1,0]
output  = [1,0,0,0,0,0,0,0]
```

## 5. 综合边界

v0.5 对以下小模块完成无目标库 Yosys coarse synthesis：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| requant | 25 | 1,078 | 257 |
| softmax8 | 342 | 5,547 | 555 |
| prac_eval（2 terms） | 59 | 1,422 | 306 |
| mac S1/ACC24 | 147 | 3,924 | 2,741 |
| prefetch_scheduler | 158 | 1,069 | 137 |

`stream_page_engine` 没有纳入自动通过的综合任务。Yosys 日志显示两个异步字节数组被替换成寄存器：

```text
Warning: Replacing memory \w_mem with list of registers.
Warning: Replacing memory \x_mem with list of registers.
TIMEOUT_180S
```

这不是“综合失败证明面积过大”，而是当前 RTL 风格不适合直接做通用综合：异步读数组配合过程式打包会形成很大的读 mux/寄存器展开，且没有目标工艺库和读延迟模型。

后续若要评估真实硬件，应改成：

- 同步写、同步读的 block RAM 或寄存器文件；
- 明确的读地址流水线；
- 权重 ROM 与 X buffer 分开；
- 每个 group/page 的加载完成、计算完成、输出写回状态；
- 目标器件综合后的时序和资源报告。

## 6. 当前仍未完成的部分

v0.5 的流式引擎仍然是 page 级 MAC 累加器，不包含：

- bias、ReLU、scale/shift/zero-point；
- 尾组掩码和输出字节写回；
- 跨输入页累加；
- 多输出组调度；
- 权重 ROM 的多页/多组复用；
- 完整层的外部 RAM 与 bank 切换。

因此它和 v0.2 的完整层引擎是两条互补路径：

- `t_ran_layer_engine.v`：功能完整的单层 FSM、量化、偏置、激活、尾组和乒乓；
- `t_ran_stream_page_engine.v`：真实字节流、双 slot、背压和加载/计算重叠的数据通路原型。

下一步应把两者合并，而不是继续单独堆功能：让 stream engine 输出的 page 累加结果进入跨页累加、bias、量化、ReLU 和输出写回，并把调度粒度从“一个 page”扩展为“一个 group-page batch”。

## 7. 复现命令

```powershell
python scripts\generate_stream_pages.py
python scripts\run_stream_pipeline.py
python scripts\run_layer_fsm.py
python scripts\run_all.py
```

## 8. 本轮新增文件

```text
rtl/t_ran_stream_page_engine.v
rtl/tb_stream_pipeline.v
scripts/generate_stream_pages.py
scripts/run_stream_pipeline.py
generated/stream/stream.hex
generated/stream/expected.hex
generated/stream/manifest.json
results/stream_pipeline_results.json
T-RAN_RTL实验报告_v0.5.md
```
