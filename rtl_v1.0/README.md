# T-RAN RTL 实验 v1.2.5

这是根据论文、作者视频和可运行数值模型整理的**推断式功能仿真 IP / 自检闭环**，不是作者原始红石工程、MCHPRS 存档、真实权重导出，也不是 FPGA/ASIC 上板验证。

v1.2.5 在 v1.2.4 软件 scatter-gather 链上增加主机侧错误恢复策略：回收已完成/错误段、取消未启动段、按失败段已传输前缀构造剩余重试链，并覆盖源错误、主机 abort 和部分传输续传。它仍是主机软件模型，不是真实硬件 DMA abort/reset 或 Linux DMA 恢复驱动。

v1.2.4 在 v1.2.3 模拟 DMA 描述符环上增加软件 scatter-gather 描述符链、非连续缓冲区、链回绕、提交前校验、跨段超时续传和段错误停止测试。

v1.2.3 在 v1.2.2 主机字节环之外增加模拟 DMA 描述符环、描述符所有权/完成回收、环满背压和源超时续传测试。v1.2.2 在 v1.2.1 的传输无关 C99 主机驱动上增加固定容量 SPSC 输出字节环、环满续传和慢消费者恢复测试。v1.2.1 已提供 CRC/错误恢复 API、输出排空接口和 mock 单元测试。

v1.2 在 v1.1 加固基础上增加 bias1/bias2/W2 显式加载会话、长度/顺序地址/CRC32 检查、加载完成与错误中断、可写 W2 行为 RAM、可配置首字节延迟的外部 X 存储源、Python 主机事务模型，以及轮询/IRQ 两条完成等待路径。

v1.1 保留配置/bias 写保护、bias 加载计数与就绪检查、错误历史、错误清除、运行中软复位恢复、随机反压/间隙测试和版本化层描述符雏形。

v1.0 的验收目标仍然保留：在 Icarus Verilog 功能仿真中，完成配置、bias/W 加载、启动、两层流式计算、层间桥接、输出流读取、状态/错误上报、超时与软复位恢复，并与 Python Golden 输出逐字节比对。

## 一键回归

需要 Icarus Verilog；Yosys 为可选粗综合步骤：

```powershell
python scripts\run_all.py
```

只运行正式闭环：

```powershell
python scripts\run_release.py
```

只运行 v1.1 加固测试：

```powershell
python scripts\run_v11_hardening.py
```

只运行 v1.2 主机集成测试：

```powershell
python scripts\run_v12_host.py
```

只运行 C 驱动单元测试：

```powershell
python scripts\run_c_driver.py
```

全量回归最终应出现：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
ALL_V10_CHECKS_PASS
ALL_V11_HARDENING_CHECKS_PASS
ALL_V12_HOST_CHECKS_PASS
ALL_C_DRIVER_CHECKS_PASS
```

v1.1 三个确定性 LFSR 种子的加固测试均通过；完整结果见 [`results/v11_hardening_results.json`](results/v11_hardening_results.json) 和 [`T-RAN_RTL实验报告_v1.1.md`](T-RAN_RTL实验报告_v1.1.md)。

## 当前可发布形状

v1.0 顶层为 `t_ran_accelerator`，当前编译期固定为：

```text
Layer 1: 40 -> 40
Layer 2: 40 -> 16
PAGE_SIZE=32
GROUP_SIZE=8
```

Layer 1 有 2 个输入页、5 个输出 group、10 个 batch；Layer 2 有 2 个输入页、2 个输出 group、4 个 batch。每个 batch 是 32 字节 X 加 256 字节 W。

Layer 1 输入流共 `10 × 288 = 2880` 字节；Layer 2 权重 ROM 为 1024 字节；层间 bridge 发送 `4 × 288 = 1152` 字节。

最终 Golden 输出：

```text
[0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0]
```

## 顶层接口

```verilog
module t_ran_accelerator (
    input  wire        clk,
    input  wire        rst_n,

    // 配置寄存器写口
    input  wire        cfg_we,
    input  wire [7:0]  cfg_addr,
    input  wire [31:0] cfg_wdata,
    output wire [31:0] cfg_rdata,

    // bias 字节加载口；必须先 arm 对应加载会话
    input  wire        bias_we,
    input  wire [11:0] bias_addr,
    input  wire [7:0]  bias_data,
    input  wire        bias_sel, // 0=L1, 1=L2

    // W2 模型权重加载口；W1 仍随 X 批次流式输入
    input  wire        w_we,
    input  wire [9:0]  w_addr,
    input  wire [7:0]  w_data,

    // 输入字节流
    input  wire        s_valid,
    output wire        s_ready,
    input  wire [7:0]  s_data,

    // 最终输出字节流
    output wire        m_valid,
    input  wire        m_ready,
    output wire [7:0]  m_data,
    output wire        m_last,

    output wire        busy,
    output wire        done,
    output wire        error,
    output wire [7:0]   error_code,
    output wire        irq,
    output wire [31:0] cycles,
    output wire [15:0] bytes_in,
    output wire [15:0] bytes_out,
    output wire [15:0] bridge_bytes
);
```

`done` 与 `error` 是粘滞状态：正常完成、错误终止、软复位或外部复位后清除。这样轮询软件不会因为单周期脉冲而漏掉完成/错误事件。

## 寄存器映射

| 字节地址 | 名称 | 含义 |
|---:|---|---|
| `0x00` | version | 当前为 `0x00010200` |
| `0x04` | control | bit0 `start`，bit1 `soft_reset`，bit2 `error_clear`；写 1 产生脉冲 |
| `0x08` | status | bit0 busy，bit1 done，bit2 error |
| `0x0C` | error_code | 当前错误码；错误历史见 `0x54` |
| `0x10` | in1 | Layer1 输入维度 |
| `0x14` | out1 | Layer1 输出维度 |
| `0x18` | in2 | Layer2 输入维度 |
| `0x1C` | out2 | Layer2 输出维度 |
| `0x20` | scale1 | Layer1 量化 scale |
| `0x24` | quant1 | `[7:0]=shift1`，`[15:8]=zero_point1` |
| `0x28` | scale2 | Layer2 量化 scale |
| `0x2C` | quant2 | `[7:0]=shift2`，`[15:8]=zero_point2` |
| `0x30` | bias_offset | Layer2 bias 在共享 bias RAM 中的起始偏移 |
| `0x34` | cycles | 顶层运行周期计数 |
| `0x38` | bytes_in | 已接收输入字节数 |
| `0x3C` | bytes_out | 最终输出字节数 |
| `0x40` | bridge_bytes | Layer1→Layer2 实际桥接字节数 |
| `0x44` | max_stall_l1 | Layer1 最大 valid/ready 停滞周期 |
| `0x48` | max_stall_l2 | Layer2 最大 valid/ready 停滞周期 |
| `0x4C` | dimensions | 打包的 pages/groups 状态 |
| `0x50` | load/lock status | bit0 all loaded，bit1 cfg reject，bit2 bias reject，bit3 cfg locked，bit4 bias1 ready，bit5 bias2 ready，bit6 W2 ready，bit7 any load active |
| `0x54` | error history | `{error_count[15:0], last_error[7:0], first_error[7:0]}` |
| `0x58` | reject counts | `{bias_write_reject_count[15:0], cfg_write_reject_count[15:0]}` |
| `0x5C` | bias1 count | Layer1 已写入字节数 |
| `0x60` | bias2 count | Layer2 已写入字节数 |
| `0x64` | descriptor magic | `0x54524E44`（`TRND`） |
| `0x68` | load control | bit0 arm，bit1 abort，`[2:1]` target（0/1/2=bias1/bias2/W2），bit8 CRC enable |
| `0x6C` | load length | 期望加载字节数 |
| `0x70` | load CRC | 期望 CRC32 |
| `0x74` | session status | 每目标 4 bit：`{error,done,active,ready}`；bias1=`[3:0]`、bias2=`[7:4]`、W2=`[11:8]` |
| `0x78/0x7C/0x80` | session counts | bias1/bias2/W2 已接受字节数 |
| `0x84` | IRQ enable | 默认 `0x0000000F`；bit0 done、bit1 error、bit2 load done、bit3 load error |
| `0x88` | IRQ status | 粘滞状态，写 1 W1C |
| `0x90/0x94/0x98` | session CRC | bias1/bias2/W2 当前或完成 CRC32 |
| `0x9C` | load ctrl rejects | arm/abort 被拒绝计数 |
| `0xA0` | W write rejects | 高 16 位为 W2 写拒绝计数 |

## 错误码

| 值 | 名称 | 触发条件 |
|---:|---|---|
| 0 | NONE | 无错误 |
| 1 | INVALID_DIM | 维度为 0、超过当前支持范围或不满足页/组约束 |
| 2 | DIM_MISMATCH | Layer1 输出维度与 Layer2 输入维度不一致 |
| 3 | BIAS_RANGE | bias 偏移或 bias 长度超出共享 RAM |
| 4 | STALL | watchdog 检测到 valid 长期未被 ready 接收 |
| 5 | TIMEOUT | 启动后超过 `TIMEOUT_CYCLES` 仍未完成 |
| 6 | OUTPUT | 已保留的输出路径错误码；当前版本未单独产生 |
| 7 | UNSUPPORTED | 运行时维度不是当前编译期固定形状 |
| 8 | BIAS_NOT_READY | 启动时 bias1/bias2 未 ready |
| 9 | LOAD_CRC | 加载字节流 CRC32 不匹配 |
| 10 | LOAD_ADDR | 地址未从 base 连续递增 |
| 11 | LOAD_LEN | 期望长度为 0 或实际长度不匹配 |
| 12 | LOAD_ABORT | 加载会话被 abort |
| 13 | W_NOT_READY | 启动时 W2 未 ready |

当前配置校验在启动时执行。非支持形状会返回 `ERR_UNSUPPORTED=7`，不会静默按错误维度计算。

`error_clear`（写 `0x04` bit2）清除当前全局错误和粘滞完成/中断状态，但保留 `0x54` 中的 first/last/count；加载会话错误也需重新 arm 才能恢复。软复位会清除错误历史、加载计数、拒绝计数、中断使能/状态和运行统计。

## 正式闭环测试

`rtl/tb_release_closed_loop.v` 依次验证：

1. 版本寄存器；
2. `in1=0` 返回 `ERR_INVALID_DIM`；
3. `in2=16` 与 `out1=40` 不匹配，返回 `ERR_DIM_MISMATCH`；
4. 合法维度但 bias 越界，返回 `ERR_BIAS_RANGE`；
5. 合法配置但不送输入，全局超时返回 `ERR_TIMEOUT`；
6. 软复位恢复错误状态和计数器；
7. 重新加载 bias/W，输入完整字节流；
8. 并行消费者在每个 `m_valid && m_ready` 时钟沿锁存输出；
9. 比对 16 字节最终 Golden 输出、字节计数、桥接计数和周期统计。

最近一次结果：

```json
{
  "passed": true,
  "cycles": 5378,
  "bytes_in": 2880,
  "bytes_out": 16,
  "bridge_bytes": 1152,
  "max_stall_l1": 0,
  "max_stall_l2": 0
}
```

## v1.1 加固测试

`rtl/tb_v11_hardening.v` 用确定性 LFSR 种子 101、202、303 覆盖：

- 错误历史 first/last/count；
- 错误保持和运行中的配置写保护；
- 运行中的 bias 写拒绝和计数；
- 随机输入间隙与输出反压；
- 运行中软复位、计数清零、重新加载和恢复；
- 恢复后输出逐字节 Golden 比对。

每个种子均输出：

```text
V11_HARDENING ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS
```

完整报告见 [`T-RAN_RTL实验报告_v1.1.md`](T-RAN_RTL实验报告_v1.1.md)，描述符格式见 [`T-RAN_层描述符格式_v1.1.md`](T-RAN_层描述符格式_v1.1.md)。

## v1.2 主机集成测试

`rtl/tb_v12_host_driver.v` 先注入一次错误 CRC，验证错误码 9、加载错误中断和错误恢复；随后完成 bias1/bias2/W2 加载，并分别以 poll、IRQ、首字节延迟 0/3/7 运行完整网络。

最近一次结果：

```text
V12_HOST mode=poll latency=3 cycles=5371 in=2880 out=16 bridge=1152 stall=2462/0 crc_err=1 irq_events=0 poll_events=1
V12_HOST mode=irq  latency=7 cycles=5375 in=2880 out=16 bridge=1152 stall=2462/0 crc_err=1 irq_events=1 poll_events=0
V12_HOST mode=poll latency=0 cycles=5368 in=2880 out=16 bridge=1152 stall=2465/0 crc_err=1 irq_events=0 poll_events=1
RESULT V12_HOST_PASS
ALL_V12_HOST_CHECKS_PASS
```

Python 侧 [`scripts/t_ran_host.py`](scripts/t_ran_host.py) 生成主机寄存器事务和 JSON 计划；它目前是事务模型，不是 VPI/UART/AXI 实时后端。完整说明见 [`T-RAN_RTL实验报告_v1.2.md`](T-RAN_RTL实验报告_v1.2.md)。

## v1.2.2–v1.2.5 C 主机驱动、字节环、DMA 描述符、SG 链与恢复

[`drivers/c/`](drivers/c/) 提供传输无关 C99 驱动，覆盖加载会话、CRC、错误恢复、配置、启动、输出排空、poll/IRQ 等待、主机字节环续传、模拟 DMA 描述符回收、软件 scatter-gather 链和链错误重试。测试使用实际生成向量、进程内 mock 后端、慢消费者、描述符背压、非连续缓冲区、跨段超时/错误、主机 abort 和部分段余量重试场景：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
C_SG_TEST_PASS segments=3 bytes=9
C_RECOVERY_TEST_PASS source_error=1 partial_abort=1 remainder=1
ALL_C_DRIVER_CHECKS_PASS
```

`t_ran_ring_t` 是软件 SPSC 字节队列；`t_ran_dma_ring_t` 是模拟 DMA 描述符状态机；`t_ran_dma_ring_submit_chain()` 是软件 SG 链提交接口；`t_ran_dma_recover_failed_chain()` 是软件错误恢复协调接口。它们都不是真实硬件 DMA 或 Linux DMA 驱动，也不包含硬件 scatter-gather 引擎、硬件 abort/reset、cache 维护、IOMMU/地址翻译、AXI-Stream 后端或 IRQ fd。完整说明见 [`T-RAN_C驱动与传输抽象_v1.2.1.md`](T-RAN_C驱动与传输抽象_v1.2.1.md)、[`T-RAN_主机输出环形缓冲_v1.2.2.md`](T-RAN_主机输出环形缓冲_v1.2.2.md)、[`T-RAN_DMA描述符模型_v1.2.3.md`](T-RAN_DMA描述符模型_v1.2.3.md)、[`T-RAN_SG描述符链模型_v1.2.4.md`](T-RAN_SG描述符链模型_v1.2.4.md) 和 [`T-RAN_DMA链错误恢复模型_v1.2.5.md`](T-RAN_DMA链错误恢复模型_v1.2.5.md)。

## 输出采集约定

输出流是标准 valid/ready 握手。测试台不能等 `done` 后再从 `m_data` 采样，因为输出流可能在顶层 `done` 置位前已经发完。

正确做法是在时钟沿采集：

```verilog
always @(posedge clk) begin
    if (m_valid && m_ready)
        received_y[out_idx] <= m_data;
end
```

不能在握手后的 `#1` 再读 `m_data`：此时输出地址可能已经随 NBA 更新，导致相邻字节错位。

## 已验证模块与粗综合

v1.0 新增 `t_ran_output_streamer`，负责从 Layer2 输出 RAM 顺序读取并产生最终 valid/ready 字节流。Yosys 粗综合结果：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| output_streamer | 34 | 379 | 83 |
| load_session | 185 | 3921 | 188 |
| external_byte_source | 83 | 652 | 125 |
| sync_weight_ram | 4 | 64 | 38 |

v0.9 的同步 reader、同步 ROM、watchdog、bridge 等仍保持通过。`t_ran_accelerator` 顶层包含行为级字节 RAM、两个完整层引擎和可写 W2 RAM；在没有目标器件库、真实 BRAM/ROM 模板、时序约束和综合策略前，不把 coarse 单元数解释为 FPGA 面积、频率或时序收敛结果。

## 当前边界

- 只支持当前编译期 `40→40→16` 形状；运行时维度寄存器用于校验和状态回报，不代表任意维度动态重配置。
- v1.2 已提供顺序地址、长度、CRC32、加载完成/错误状态和简单 IRQ 使能/W1C，但不是完整地址位图、ECC、安全启动、DMA scatter-gather、AXI/AXI-Stream 或真实中断控制器。
- W2 可在启动前加载并要求 ready；W1 仍随 X 批次流式输入，尚未支持运行时热更新或多网络上下文切换。
- 外部字节源只建模首字节延迟、valid/ready 反压和越界错误，不代表 DDR、真实 DMA、burst、缓存一致性或跨时钟域。
- Python 主机库目前生成事务计划；C 驱动已提供传输抽象、mock 单测、软件字节环、模拟 DMA 描述符状态机、软件 SG 链和错误恢复策略，但真实在线 VPI/UART/AXI-Lite、Linux IRQ、硬件 DMA/scatter-gather、硬件 abort/reset、cache 一致性和板级驱动仍待接入。
- 超时和 watchdog 阈值是仿真参数，不代表真实系统超时策略。
- 没有进行 FPGA 上板、ASIC 流片、时序收敛、功耗分析或真实红石 tick 验证。
- PRAC 仍缺少作者系数、分段边界、定点格式、误差目标和完整 golden reference，因此本工程不宣称 PRAC 已被复现或性能优于 CORDIC。

## 历史版本

- v0.1：参数化 MAC 核与累加位宽矩阵。
- v0.2：完整层 FSM、字节 RAM、跨页累加、bias/ReLU/量化。
- v0.3：requant、softmax、PRAC 骨架、预取模型和粗综合。
- v0.4：端到端量化网络和双缓冲调度。
- v0.5：字节流加载、双 slot、背压和完成握手。
- v0.6：流式完整层引擎、多组多页和尾组掩码。
- v0.7：两层流式网络和输出到 X 桥接。
- v0.8：多页 X 桥接、页内 W 边界修复。
- v0.9：同步 X/W/bias 读延迟、watchdog 和 FSM 位宽修复。
- v1.0：顶层集成、寄存器/错误/超时/软复位、输出流和正式闭环回归。
- v1.1：配置/bias 写保护、bias 加载计数与就绪检查、错误历史/清除、运行中软复位恢复、LFSR 随机反压与中途复位测试、版本化层描述符雏形。
- v1.2：bias1/bias2/W2 加载会话、长度/地址/CRC32 校验、加载与全局中断、W2 可写 RAM、外部存储首字节延迟模型、Python 主机事务计划和 poll/IRQ 闭环测试。
- v1.2.1：传输无关 C99 主机驱动、CRC/错误恢复 API、输出排空、poll/IRQ 等待和 mock 单元测试。
- v1.2.2：固定容量 SPSC 输出字节环、批量弹出、环满返回和消费者弹出后续传测试。
- v1.2.3：模拟 DMA 描述符环、所有权/完成回收、环满背压、回绕和源超时续传测试。
- v1.2.4：软件 scatter-gather 描述符链、非连续缓冲区、链回绕、提交前校验、跨段超时续传和段错误停止测试。
- v1.2.5：源错误/主机 abort 后的描述符回收、未启动段取消、失败段余量构造、剩余段重提和非法恢复状态拒绝测试。
