# T-RAN RTL 实验报告 v0.9：同步读延迟、反压监测与 FSM 时序修复

> 本工程是根据 Zenodo 论文、作者视频口述和既有实验推断出的功能级 RTL，不是作者原始红石工程、MCHPRS 存档或真实网络权重的逐位复刻。所有周期数均来自本测试台和 Icarus Verilog 仿真，不代表真实红石 tick、目标 FPGA 频率、面积或 PRAC 算法性能。

## 1. 本版目标

v0.8 已验证多页层间桥接和一层 X 输出注册读，但仍有三个工程化缺口：

1. W 权重仍由测试台中的异步数组直接读出，没有真实同步 ROM 的首字节等待；
2. bias RAM 虽可配置为注册读，但引擎最终化 FSM 还没有为后续 lane 的地址切换提供独立等待；
3. valid/ready 反压只有周期统计，没有连续停滞上限、最长停滞和超时错误检查。

v0.9 对这些问题做了最小、可回归的硬件模型扩展，并保留 v0.8 的 `40→40→16` 网络作为对照。

## 2. 改动概览

### 2.1 通用字节 RAM 增加读延迟参数

`rtl/t_ran_byte_ram.v` 新增：

```verilog
parameter integer READ_LATENCY = 0
```

当 `READ_LATENCY=0` 时，仍使用原来的组合读：

```verilog
assign rdata = mem[addr];
```

当 `READ_LATENCY=1` 时，读数据先进入寄存器：

```verilog
always @(posedge clk) begin
    if (we)
        mem[addr] <= wdata;
    else if (READ_LATENCY != 0)
        rdata_q <= mem[addr];
end
```

bias RAM 实例改为：

```verilog
t_ran_byte_ram #(
    .WIDTH(BIAS_W),
    .ADDR_W(B_ADDR_W),
    .READ_LATENCY(1)
) u_bias_ram (...);
```

输出 RAM 仍保持 `READ_LATENCY=0`，因为测试台读回路径和外部 bridge 已单独使用 `t_ran_sync_byte_reader` 建模。

### 2.2 新增同步权重 ROM

新增 `rtl/t_ran_sync_byte_rom.v`：

```verilog
module t_ran_sync_byte_rom #(
    parameter integer WIDTH  = 1024,
    parameter integer ADDR_W = 10
) (
    input  wire             clk,
    input  wire [ADDR_W-1:0] addr,
    output reg  [7:0]       rdata
);
    reg [7:0] mem [0:WIDTH-1];

    always @(posedge clk)
        rdata <= mem[addr];
endmodule
```

测试台不再使用外部 `w2_mem` 数组和组合赋值，而是：

```verilog
t_ran_sync_byte_rom #(
    .WIDTH(W2_BYTES),
    .ADDR_W(10)
) u_w_rom (
    .clk(clk),
    .addr(bridge_w_addr),
    .rdata(bridge_w_data)
);
```

权重镜像仍通过层次化 `$readmemh` 加载到 `u_w_rom.mem`。

### 2.3 bridge 增加 X/W 地址等待状态

v0.8 的 bridge 状态为：

```text
IDLE -> X_ADDR -> X_SEND -> W_SEND
```

v0.9 改为：

```text
IDLE -> X_WAIT -> X_SEND -> W_WAIT -> W_SEND
```

并在每次 X 或 W 地址递增后重新进入等待：

```verilog
S_X_WAIT: begin
    if (wait_count == READ_LATENCY-1) begin
        wait_count <= {COUNT_W{1'b0}};
        state <= S_X_SEND;
    end else begin
        wait_count <= wait_count + 16'd1;
    end
end
```

W 页发送完成但未到 batch 末尾时，也先进入下一页的 X 等待；X 页结束后进入 W 等待。这样地址变化、同步 ROM/RAM 输出和 valid 数据不会在同一拍竞争。

bridge 新增首字节延迟输出：

```verilog
output wire [COUNT_W-1:0] first_byte_cycles
```

从 `start` 到第一个 `dst_valid` 的周期数在本模型中为 1。

### 2.4 新增 valid/ready 看门狗

新增 `rtl/t_ran_valid_ready_watchdog.v`：

- `stall_cycles`：当前连续 valid 且 ready 为低的周期数；
- `max_stall_cycles`：历史最长连续停滞；
- `timeout`：超过 `TIMEOUT_CYCLES` 后置位并保持；
- `clear`：start 时清零。

测试台分别监测第一层和第二层：

```verilog
t_ran_valid_ready_watchdog #(
    .TIMEOUT_CYCLES(16384),
    .COUNT_W(16)
) u_watchdog1 (...);

t_ran_valid_ready_watchdog #(
    .TIMEOUT_CYCLES(16384),
    .COUNT_W(16)
) u_watchdog2 (...);
```

这是协议级监测，不改变数据通路；正式设计中可以把 `timeout` 接入错误状态、中断或复位逻辑。

## 3. 关键 bug：bias 注册读后捕获了上一 lane

### 3.1 现象

第一次把 bias RAM 改成 `READ_LATENCY=1` 后，第一层 40 个输出出现多个小偏差，例如：

```text
FAIL H1 addr=1 got=06 exp=08
FAIL H1 addr=2 got=02 exp=01
FAIL H1 addr=3 got=04 exp=05
...
```

这些错误不是随机位翻转，而是 bias 与 lane 地址的流水错位：第一个 lane 基本正确，后续 lane 在地址切换后的同一捕获沿采样了旧的注册输出。

### 3.2 原因

原异步 bias RAM 的地址变化后，数据在同一周期内组合稳定。FSM 在 `S_FINAL_BIAS` 等待一个周期并捕获当前地址。

改成同步 RAM 后：

1. 上一 lane 写回结束时，`final_k` 递增并进入 bias 阶段；
2. 新地址在该时钟沿出现；
3. 同步 RAM 在该沿采样新地址，但 `rdata_q` 要到下一个沿才更新；
4. 如果 FSM 在进入 bias 阶段后的第一个捕获沿直接采样，拿到的仍是上一 lane 的 `rdata_q`。

### 3.3 修复

最终化状态从两阶段：

```text
S_FINAL_BIAS -> S_FINAL_WRITE
```

拆成三阶段：

```text
S_FINAL_BIAS_WAIT -> S_FINAL_BIAS_CAP -> S_FINAL_WRITE
```

核心逻辑：

```verilog
if (state == S_FINAL_BIAS_WAIT) begin
    state <= S_FINAL_BIAS_CAP;
end else if (state == S_FINAL_BIAS_CAP) begin
    bias_captured <= bias_rdata;
    sum_captured <= acc_r[final_k];
    state <= S_FINAL_WRITE;
end else if (state == S_FINAL_WRITE) begin
    if (final_k == GROUP_SIZE-1)
        state <= S_DONE_PULSE;
    else begin
        final_k <= final_k + 3'd1;
        state <= S_FINAL_BIAS_WAIT;
    end
end
```

这样每个 lane 都有完整的“地址发射—同步读更新—寄存器捕获—输出写回”序列。

## 4. 第二个 bug：状态寄存器位宽不足导致永久超时

拆分状态后，状态编码变为：

```text
S_RUN             = 0
S_FINAL_BIAS_WAIT = 1
S_FINAL_BIAS_CAP  = 2
S_FINAL_WRITE     = 3
S_DONE_PULSE      = 4
```

但引擎仍声明：

```verilog
reg [1:0] state;
```

因此 `S_DONE_PULSE=4` 被截断为 `0`，即 `S_RUN`。仿真表现为：

- MAC 已经完成；
- `final_k` 已走到 7；
- 输出写回阶段看似执行；
- 但 `final_done_pulse` 永远不会在正确的 `S_DONE_PULSE` 状态产生；
- 调度器等待 `compute_done`，最终测试台超时。

超时调试输出的关键状态是：

```text
DBG1 done=0 cyc=299993 state=0 page=1 group=0 k=7
DBG1 mac run=0 done=1 j=31 ... sched=2
```

修复为：

```verilog
reg [2:0] state;
```

这个问题说明：状态机增加编码后，必须同时检查状态寄存器位宽、状态 decode、复位值和所有状态转移；仅靠功能向量通过不能发现截断。

## 5. 最终回归结果

清理临时调试打印后，`40→40→16` 网络结果为：

```text
MULTIPAGE L1 cycles=3309 batches=10 overlap=410 writes=5
BACKPRESSURE max_stall L1=0 L2=64 first_byte=1
MULTIPAGE L2 cycles=2368 batches=4 overlap=128 writes=2 bridge_bytes=1152
RESULT STREAM_MULTIPAGE_PASS
```

第二层最终输出仍为：

```text
[0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0]
```

全量回归：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
RESULT STREAM_PIPELINE_PASS
RESULT STREAM_LAYER_PASS
RESULT STREAM_NETWORK_PASS
RESULT STREAM_MULTIPAGE_PASS
ALL_V09_CHECKS_PASS
```

受 bias 读延迟影响，旧版单层和两层网络的当前仿真值也更新为：

```text
STREAM_LAYER cycles=1401 groups=2 pages=2 batches=4 overlap=128 writes=2

STREAM_NETWORK L1 cycles=1401 batches=4 overlap=128 writes=2
STREAM_NETWORK L2 cycles=1214 batches=2 overlap=60 writes=2 bridge_bytes=576
```

其中 L2 相对 v0.8 的增加主要来自 W 同步 ROM 每字节等待；不能把它解释为真实存储器件的固定延迟。

## 6. Yosys 粗综合

新增和更新模块：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| output_x_bridge | 109 | 1,239 | 251 |
| sync_byte_reader | 1 | 18 | 18 |
| sync_byte_rom | 1 | 19 | 19 |
| valid_ready_watchdog | 33 | 282 | 39 |

既有小块结果保持：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| requant | 25 | 1,078 | 257 |
| softmax8 | 342 | 5,547 | 555 |
| prac_eval（2 terms） | 59 | 1,422 | 306 |
| mac S1/ACC24 | 147 | 3,924 | 2,741 |
| prefetch_scheduler | 158 | 1,069 | 137 |

`sync_byte_rom` 的存储阵列在 coarse 综合中表现为存储原语/存储网络，不能根据 `cells=1` 推断它只有一个触发器。完整 `stream_layer_engine` 仍因大型行为级数组和无目标存储模板未纳入自动综合。

## 7. 当前模型边界

v0.9 仍不是完整的真实存储控制器：

- X 路径使用外部输出 RAM 加一级寄存器，尚未统一成带读使能和首字节有效信号的同步 RAM；
- W ROM 没有读使能、输出使能、页边界预取或多端口冲突处理；
- bias 与输出 RAM 仍是行为级模型，未做真实 BRAM 写冲突和读写同址语义；
- watchdog 只在测试台监测，尚未产生可中断的系统错误码；
- 周期数包含本测试台的字节加载、反压、FSM 和调度开销，不代表红石 tick、FPGA 主频或实际吞吐；
- PRAC 的系数、分段边界、定点格式和误差目标仍未由论文/作者原始工程确认，不能声称其性能已被本实验证明超过 CORDIC。

## 8. 下一步建议

v1.0 适合做“统一同步存储接口 + 错误状态”：

1. 定义 `x/w/bias` 共用的读地址、读使能、首字节延迟、`rdata_valid` 和反压接口；
2. 把 watchdog 超时、地址越界、非法维度和尾组掩码接入统一错误寄存器；
3. 增加 W 页预取和地址流水线，避免每个字节都等待完整 ROM 延迟；
4. 扩大到三层或 `64→64→32`，验证多页、多 group、跨层输出 FIFO 和错误恢复；
5. 只有在拿到作者真实 PRAC 系数和误差定义后，再做数值精度、面积、延迟和 CORDIC 对照。

## 9. 复现

```powershell
cd t_ran_rtl
python scripts\run_stream_multipage.py
python scripts\run_all.py
```
