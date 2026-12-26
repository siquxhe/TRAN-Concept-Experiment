# T-RAN RTL 实验报告 v1.0：可发布功能仿真闭环

日期：2026-12-26

## 1. 结论

v1.0 不是“已经上板/硅验证/完全复刻论文”的正式芯片版本，而是一个达到**功能仿真发布候选级闭环**的推断式 RTL IP：

- 顶层 `t_ran_accelerator` 可通过配置寄存器、bias/W 加载、字节输入流和输出流完成两层量化网络；
- 启动前校验维度、bias 范围和当前编译形状；
- 运行中具备 busy/done/error 状态、错误码、周期/字节计数、watchdog 与全局超时；
- 错误后可通过软复位恢复；
- 输出采用标准 valid/ready 流式接口，测试台在时钟沿采集；
- 固定 `40→40→16` 网络的最终输出与 Python Golden 逐字节一致；
- `run_all.py` 全量回归和 Yosys 模块粗综合通过。

最近一次正式闭环结果：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
```

## 2. 验收范围

### 2.1 已验收

| 项目 | 结果 |
|---|---|
| 版本寄存器 | `0x00010000` |
| 非法输入维度 | `ERR_INVALID_DIM=1` |
| 层间维度不匹配 | `ERR_DIM_MISMATCH=2` |
| bias 越界 | `ERR_BIAS_RANGE=3` |
| 无输入全局超时 | `ERR_TIMEOUT=5` |
| 软复位恢复 | 错误/计数/状态清除后可重新运行 |
| 正常输入 | 2880 字节 X 流完整接收 |
| 层间桥接 | 1152 字节发送到 Layer2 |
| 最终输出 | 16 字节逐字节匹配 |
| 输出字节计数 | `bytes_out=16` |
| 输出采集计数 | 16 次 valid/ready 握手 |
| 反压统计 | L1/L2 最大 stall 均为 0 |
| 全量旧回归 | v0.1–v0.9 测试均通过 |
| 输出流模块粗综合 | Yosys pass |

### 2.2 明确未验收

- 没有 FPGA 板级、ASIC、硅后或真实红石电路验证；
- 没有目标器件时序约束、面积/功耗/频率结论；
- 没有 AXI/APB 等真实总线协议；
- 没有任意维度动态重配置；
- 没有运行时 bias/W 热更新；
- 没有中断控制器、错误日志队列或错误清除寄存器；
- 没有证明 PRAC 相对 CORDIC 的性能、精度或面积优势；
- 没有获得作者原始 RTL、系数表、红石 tick 模型或真实权重。

因此，“正式版级别验收”在本项目中应解释为：**功能仿真 IP 可重复构建、配置、运行、报错、恢复、输出比对和回归打包**，而不是生产流片或商业 IP 认证。

## 3. 顶层数据通路

```text
配置/状态寄存器
        │
        ├── 维度、scale、shift、zero point、bias offset
        ├── start / soft reset
        └── cycles、bytes、stall、error code

外部 X 字节流
   │ s_valid/s_ready
   ▼
Layer1: 40→40
   │ 输出 RAM + 同步读
   ▼
X-to-X bridge（多页 X + W ROM）
   │ 1152 字节 valid/ready 流
   ▼
Layer2: 40→16
   │ 输出 RAM + 同步读
   ▼
output streamer
   │ m_valid/m_ready/m_data/m_last
   ▼
外部消费者
```

Layer1 的每个 batch 包含 32 字节 X 和 256 字节 W；Layer1 共 10 个 batch，输入流 2880 字节。Layer2 共 4 个 batch，W 来自 1024 字节同步 ROM，层间 bridge 发送 1152 字节。

Layer1 Golden 中间输出为：

```text
[6, 8, 1, 5, 0, 0, 7, 4, 0, 8, 0, 0, 0, 0, 7, 0,
 3, 0, 0, 0, 5, 0, 0, 3, 0, 0, 5, 8, 10, 0, 13, 0,
 2, 7, 5, 0, 5, 4, 9, 0]
```

Layer2 最终 Golden 输出为：

```text
[0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0]
```

## 4. 配置与错误处理

顶层寄存器包括版本、控制、状态、错误码、两层维度、量化参数、bias 偏移、运行计数、输入/输出/桥接字节数、两级最大 stall 和打包维度状态。

状态位采用粘滞语义：

- `busy`：运行中为 1；
- `done`：正常完成后保持为 1，直到 start、外部复位或软复位清除；
- `error`：错误终止后保持为 1；
- `error_code`：保留最近一次错误码。

当前错误码：

| 值 | 名称 |
|---:|---|
| 0 | NONE |
| 1 | INVALID_DIM |
| 2 | DIM_MISMATCH |
| 3 | BIAS_RANGE |
| 4 | STALL |
| 5 | TIMEOUT |
| 6 | OUTPUT（保留） |
| 7 | UNSUPPORTED |

启动时先做配置校验。维度为 0、超过当前页/组约束、Layer1 输出与 Layer2 输入不匹配、bias 越界或不属于当前编译形状时，不会进入计算 FSM，而是设置对应错误码。

运行期间，两层 watchdog 分别统计连续未握手周期；超过阈值时进入 `ERR_STALL`。全局运行超过 `TIMEOUT_CYCLES=20000` 时进入 `ERR_TIMEOUT`。软复位会清除引擎、bridge、streamer、计数器、完成/错误状态和输入输出路径，但保留配置寄存器，便于测试台重新加载数据后再次启动。

## 5. 本轮修复的两个闭环问题

### 5.1 完成状态是单周期脉冲，轮询可能漏检

早期顶层 `done` 只在完成当拍为 1。若软件或测试台在 `wait` 前已经错过该周期，就会表现为“仿真结束但状态一直为 0”。

v1.0 将 `done_r` 改为粘滞寄存器：正常完成、错误、start、外部复位和软复位时按明确规则更新。

### 5.2 输出消费者在 done 后才采样，数据已经流走

输出 streamer 在 Layer2 完成后立即开始发送；当 `m_ready=1` 时，16 个字节可能在顶层 `done` 置位前全部握手完成。测试台若在 `done` 后才等待 `m_valid`，会看到流已经结束。

另一个更隐蔽的问题是：在握手沿之后使用 `#1` 读取 `m_data`，此时地址和数据已经随非阻塞赋值更新，可能采到相邻字节，表现为成对交换：

```text
FAIL output addr=6 got=01 exp=00
FAIL output addr=7 got=00 exp=01
```

正确采集方式是在时钟沿判断 `m_valid && m_ready`，由时钟块锁存握手前的数据：

```verilog
always @(posedge clk) begin
    if (!rst_n)
        out_idx <= 0;
    else if (m_valid && m_ready && out_idx < H2) begin
        received_y[out_idx] <= m_data;
        out_idx <= out_idx + 1;
    end
end
```

这同时验证了真实流式消费者的时序语义，而不是依赖测试台事后读取 RAM。

## 6. 回归结果

`python scripts/run_all.py` 依次通过：

```text
rtl_matrix
layer_fsm
v03_operators
e2e_network
prefetch_scheduler
stream_pipeline
stream_layer
stream_network
stream_multipage
release_closed_loop
prefetch_model
yosys coarse synthesis
```

关键结果：

```text
STREAM_MULTIPAGE L1 cycles=3309 batches=10 overlap=410 writes=5
BACKPRESSURE max_stall L1=0 L2=0 first_byte=1
STREAM_MULTIPAGE L2 cycles=2368 batches=4 overlap=128 writes=2 bridge_bytes=1152
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
ALL_V10_CHECKS_PASS
```

Yosys 新增输出流模块：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| output_streamer | 34 | 379 | 83 |

`output_streamer` 内部包含输出地址、计数和状态机；粗综合的 `cells` 数不能用于推断实际 BRAM、触发器或最高频率。

## 7. 复现方法

```powershell
cd C:\Users\siquxhe\Doubao\chats\2026-12-26\new-chat\t_ran_rtl
python scripts\run_release.py
python scripts\run_all.py
```

产物：

- `results/release_closed_loop_results.json`：正式闭环结构化结果；
- `results/release_closed_loop.vvp`：Icarus 编译仿真产物；
- `generated/stream_multipage/`：输入、权重、bias、Golden 输出和 manifest；
- `results/synthesis/output_streamer.log`：输出流粗综合日志。

## 8. 下一版应优先补齐

若继续向“可集成 IP”推进，建议按以下顺序：

1. **通用层描述符**：把 `40→40→16`、页数、组数、batch、bias 长度和 W ROM 地址映射从编译参数中完整参数化，支持更多形状。
2. **真实存储接口**：X/W/bias 统一为带 `read_enable`、`read_data_valid`、首字节延迟和反压的同步存储端口，并提供 BRAM/外部内存模型。
3. **总线适配**：增加 AXI-Lite 配置、AXI-Stream 输入输出和 DMA 描述符，或至少提供清晰的 custom register bus 协议。
4. **错误管理**：错误中断、错误码历史、清除寄存器、非法地址响应和写保护。
5. **运行时加载**：bias/W 流式更新、加载完成状态、写冲突保护和版本校验。
6. **随机化与覆盖率**：随机输入、随机反压、随机 ready 延迟、错误注入组合和功能覆盖率。
7. **目标器件流程**：选择具体 FPGA/工艺，完成 BRAM 推断、约束、布局布线、时序报告和资源报告。
8. **PRAC 复现**：只有取得作者系数、分段边界、定点格式和误差目标后，再做独立数值比对与性能/面积结论。

## 9. 最终判断

v1.0 可以作为后续集成和评审的**功能仿真基线**：它不是论文算法的权威复现，也不是硅级交付，但已经把“能加载、能运行、能报错误、能恢复、能流式输出、能自动比对、能一键回归”的最小闭环补齐。

当前最合理的发布表述是：

> T-RAN 推断式 RTL v1.0 已通过固定网络的功能仿真闭环、错误注入、软复位恢复和全量回归；尚未进行 FPGA 上板、时序收敛、总线集成或 PRAC 性能证明。
