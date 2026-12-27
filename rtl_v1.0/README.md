# T-RAN RTL 实验 v1.1

这是根据论文、作者视频和可运行数值模型整理的**推断式功能仿真 IP / 自检闭环**，不是作者原始红石工程、MCHPRS 存档、真实权重导出，也不是 FPGA/ASIC 上板验证。

v1.1 在 v1.0 功能闭环上增加配置/bias 写保护、bias 加载计数与就绪检查、错误历史、错误清除、运行中软复位恢复、随机反压/间隙测试，以及版本化层描述符雏形。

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

全量回归最终应出现：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
ALL_V10_CHECKS_PASS
ALL_V11_HARDENING_CHECKS_PASS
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

    // bias 字节加载口；建议在启动前完成加载
    input  wire        bias_we,
    input  wire [11:0] bias_addr,
    input  wire [7:0]  bias_data,
    input  wire        bias_sel, // 0=L1, 1=L2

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
| `0x00` | version | 当前为 `0x00010100` |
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
| `0x50` | load/lock status | bit0 bias_loaded，bit1 cfg_write_rejected，bit2 bias_write_rejected，bit3 cfg_locked，bit4 bias1_ready，bit5 bias2_ready |
| `0x54` | error history | `{error_count[15:0], last_error[7:0], first_error[7:0]}` |
| `0x58` | reject counts | `{bias_write_reject_count[15:0], cfg_write_reject_count[15:0]}` |
| `0x5C` | bias1 count | Layer1 已写入字节数 |
| `0x60` | bias2 count | Layer2 已写入字节数 |
| `0x64` | descriptor magic | `0x54524E44`（`TRND`） |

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
| 8 | BIAS_NOT_READY | 启动时任一图层的 bias 写入计数不足 |

当前配置校验在启动时执行。非支持形状会返回 `ERR_UNSUPPORTED=7`，不会静默按错误维度计算。

`error_clear`（写 `0x04` bit2）清除当前错误和粘滞完成状态，但保留 `0x54` 中的 first/last/count；软复位会清除错误历史、加载计数、拒绝计数和运行统计。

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

v0.9 的同步 reader、同步 ROM、watchdog、bridge 等仍保持通过。`t_ran_accelerator` 顶层包含行为级字节 RAM、两个完整层引擎和 W ROM；在没有目标器件库、真实 BRAM/ROM 模板、时序约束和综合策略前，不把 coarse 单元数解释为 FPGA 面积、频率或时序收敛结果。

## 当前边界

- 只支持当前编译期 `40→40→16` 形状；运行时维度寄存器用于校验和状态回报，不代表任意维度动态重配置。
- v1.1 已禁止运行/错误保持期间的配置和 bias 写，并提供写入计数；但 bias 计数不是地址位图/CRC，仍没有完整加载完成中断、W 热更新或 AXI/APB 协议。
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
