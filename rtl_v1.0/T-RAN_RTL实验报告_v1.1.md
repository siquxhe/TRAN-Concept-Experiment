# T-RAN RTL 实验报告 v1.1：发布加固与描述符雏形

日期：2026-12-27

适用基线：`main` 分支 v1.1 工作副本，顶层 `t_ran_accelerator`。

> 本报告只描述 Icarus Verilog 功能仿真和 Python 生成/校验结果。它不代表 FPGA 上板、ASIC 流片、真实红石 tick、MCHPRS 时序、硅验证或 PRAC 相对 CORDIC 的性能优势。T-RAN 系统架构、时分复用、分组分页、参数存储与调度思路，以及 PRAC 命名和作者给出的算法/硬件映射，来源仍为 Chenyi Qiu 的论文与公开讲解；本工程是第三方独立实现。

---

## 1. 本版目标

按路线图 v1.1 的退出条件，把 v1.0 的“能跑通”推进到：

1. 启动后配置和 bias 写保护；
2. bias 加载计数、就绪状态和启动前检查；
3. 错误码历史、错误清除和软复位恢复；
4. 随机输入间隙、随机输出反压和中途软复位恢复；
5. 固定网络参数从 RTL 默认值中抽出为版本化描述符和生成头；
6. 旧 release、全量模块回归和 Yosys 粗综合不退化。

本版不引入任意维度、运行时模型切换、AXI/DMA、中断控制器、真实存储延迟模型或 PRAC 网络级集成。

---

## 2. 变更清单

### 2.1 顶层状态与错误语义

`t_ran_accelerator.v` 的版本寄存器从 `0x00010000` 提升为：

```text
0x00010100
```

新增控制位：

| 地址 | 位 | 名称 | 行为 |
|---:|---:|---|---|
| `0x04` | bit0 | `start` | 写 1 请求启动；仅在 IDLE 且配置/bias 就绪时接受 |
| `0x04` | bit1 | `soft_reset` | 软复位：清运行状态、计数、加载计数、错误历史和拒绝计数 |
| `0x04` | bit2 | `error_clear` | 清除当前错误/粘滞完成状态，但保留 first/last/count 历史 |

新增错误码：

| 值 | 名称 | 触发条件 |
|---:|---|---|
| `8` | `ERR_BIAS_NOT_READY` | 启动时任一图层的 bias 写入计数不足该层有效输出组所需字节数 |

错误历史寄存器：

```text
0x54 = {error_count[15:0], last_error_code[7:0], first_error_code[7:0]}
```

- 第一次错误写入 `first_error_code`；
- 每次错误更新 `last_error_code`；
- 错误计数在错误从非错误状态进入错误状态时递增；
- `error_clear` 只清当前 `error/done/error_code/error_hold/state`，不清历史；
- 软复位和外部复位清历史。

### 2.2 配置与 bias 写保护

新增状态寄存器 `0x50`：

| bit | 名称 | 含义 |
|---:|---|---|
| 0 | `bias_loaded` | 两层 bias 均达到有效字节计数 |
| 1 | `cfg_write_rejected` | 运行/错误保持期间发生过被拒绝的配置写 |
| 2 | `bias_write_rejected` | 运行/错误保持期间发生过被拒绝的 bias 写 |
| 3 | `cfg_locked` | 当前 active 或 error hold，配置寄存器锁定 |
| 4 | `bias1_ready` | Layer1 写入计数达到 `group_count * GROUP_SIZE` |
| 5 | `bias2_ready` | Layer2 写入计数达到 `group_count * GROUP_SIZE` |

新增计数寄存器：

| 地址 | 内容 |
|---:|---|
| `0x58` | `{bias_write_reject_count[15:0], cfg_write_reject_count[15:0]}` |
| `0x5C` | Layer1 bias 已写入字节数 |
| `0x60` | Layer2 bias 已写入字节数 |
| `0x64` | 描述符魔数 `0x54524E44`（`TRND`） |

配置地址 `0x10`–`0x30` 在 `cfg_locked=1` 时不更新，并累加 `cfg_write_reject_count`。bias 写在 active 或 error hold 时被顶层禁止，同时累加 `bias_write_reject_count`。

注意：bias 计数是**写入次数覆盖**，不是完整地址位图。它能发现“完全没加载够”和“启动后误写”，但不能发现地址重复、地址乱序或中间漏写。完整地址覆盖校验、CRC 和加载完成中断留给后续 v1.2/v1.5。

### 2.3 软复位时序修复

v1.0 的软复位会把顶层状态切回 IDLE，但引擎复位只由外部 `rst_n` 或 `error_hold` 控制；运行中软复位时，内部层引擎可能没有同步复位。

v1.1 改为：

```verilog
wire engine_rst_n = rst_n && !error_hold && !soft_reset_pulse;
```

`soft_reset_pulse` 由控制寄存器写产生并保持一个时钟周期，因此运行中软复位会同时复位顶层计数、字节统计和各层引擎。

---

## 3. 层描述符雏形

新增生成器：

```text
rtl_v1.0/scripts/generate_layer_descriptor.py
```

它读取 `generated/stream_multipage/manifest.json`，生成：

- `generated/descriptor/t_ran_layer_descriptor_v1_1.bin`
- `generated/descriptor/t_ran_layer_descriptor_v1_1.json`
- `rtl/t_ran_generated_config.vh`

二进制格式为 64 字节头 + 每个层 128 字节记录，当前共 2 层、320 字节。头包含：

```text
magic = "TRND"
version = 1
header_size = 64
flags
layer_count
total_size
layer_size = 128
body_crc32
```

每个层记录冻结：

- 输入/输出维度；
- page/group 大小和数量；
- bias 偏移和有效字节数；
- weight/x 的偏移、长度、步长和存储布局；
- scale、shift、zero point、激活类型；
- PRAC 段偏移和长度（当前为 0，表示本基线未接入 PRAC）。

生成的 `t_ran_generated_config.vh` 被 `t_ran_accelerator.v` 包含，顶层参数默认值和版本号不再直接散落在模块参数中。

当前仍不是运行时解析器：RTL 只在编译期使用这些宏，二进制描述符由 Python 生成、解析和 CRC 校验。运行时加载描述符、任意形状校验和多网络切换属于 v1.2/v1.5。

---

## 4. 新增随机化与恢复测试

新增测试台：

```text
rtl_v1.0/rtl/tb_v11_hardening.v
```

新增入口：

```text
rtl_v1.0/scripts/run_v11_hardening.py
```

测试使用确定性 32 位 LFSR，而不是依赖不可复现的 `$random` 种子。每个种子执行：

1. 注入 `in1=0`，验证错误码 `1`、first/last/count 历史；
2. 错误保持期间写配置，验证配置锁定、拒绝粘滞位和计数；
3. `error_clear` 后验证当前错误清除但历史保留；
4. 注入维度不匹配，验证错误码 `2`、`first=1/last=2/count=2`；
5. 软复位、加载两层 bias，验证 `bias_loaded/bias1_ready/bias2_ready`；
6. 随机输入间隙和随机 `m_ready` 反压下完成两次网络运行；
7. 运行中在接收约 50 字节后软复位，验证字节计数和 bias 计数清零；
8. 重新加载 bias 并恢复运行；
9. 对恢复后的 16 字节输出逐字节比对 Golden。

回归命令：

```powershell
cd rtl_v1.0
python scripts\run_v11_hardening.py
```

实际结果：

```text
=== seed 101 ===
V11_HARDENING seed=101 cycles=5374 in=2880 out=16 bridge=1152 stall=1/0 cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS

=== seed 202 ===
V11_HARDENING seed=202 cycles=5374 in=2880 out=16 bridge=1152 stall=1/0 cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS

=== seed 303 ===
V11_HARDENING seed=303 cycles=5374 in=2880 out=16 bridge=1152 stall=1/0 cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS

ALL_V11_HARDENING_CHECKS_PASS
```

结果 JSON：

```json
{
  "version": "v1.1",
  "passed": true,
  "descriptor": {
    "bytes": 320,
    "layers": 2,
    "crc": "0x4196033c"
  },
  "errors_injected": 2,
  "error_clears": 1,
  "soft_resets": 2,
  "random_backpressure": true,
  "mid_run_reset_recovery": true,
  "golden_mismatches": 0
}
```

这里的 `cycles=5374` 是随机输入间隙下的顶层周期计数；它和无间隙 release 的 `5378` 不矛盾。输入驱动采用 valid 保持和随机 idle gap，周期计数也受握手推进方式影响。两者都完成 2880 字节输入、1152 字节桥接和 16 字节输出。

---

## 5. v1.0 防回归

v1.0 正式闭环在修改后仍通过：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
```

为满足新增的 bias-ready 启动检查，release 测试在超时注入前先加载 bias；随后软复位会清计数，因此成功运行前重新加载一次。bias RAM 本身在软复位后保留，但加载计数按“软件重新完成加载会话”的语义清零。

全量入口：

```powershell
python scripts\run_all.py
```

已执行并通过：

- RTL 矩阵；
- layer FSM；
- v0.3 operators；
- e2e network；
- prefetch scheduler；
- stream pipeline/layer/network/multipage；
- v1.0 release；
- v1.1 hardening；
- prefetch 数值模型；
- Yosys 粗综合。

脚本最后输出：

```text
ALL_V10_CHECKS_PASS
ALL_V11_HARDENING_CHECKS_PASS
```

---

## 6. 仍未解决的问题

1. **不是完整加载协议**：没有 bias 地址位图、CRC、加载完成中断或显式 `load_done` 命令；当前只能确认写入数量和启动前计数。
2. **不是任意形状**：描述符只冻结当前网络，顶层仍只支持 `40→40→16`，运行时维度仍用于校验和状态。
3. **没有 AXI/AXI-Stream/DMA/中断控制器**：`irq` 仍是完成/错误粘滞电平，不是中断脉冲和中断屏蔽/清除寄存器。
4. **随机测试不是形式化覆盖率**：LFSR 种子可复现，但没有收集状态、分支、表达式、跨时钟域或协议断言覆盖率。
5. **反压模型仍较简单**：只随机化输入间隙和输出 ready，没有随机总线延迟、存储首字节延迟、burst 边界、同时反压和跨时钟域。
6. **没有性能瓶颈细分**：v1.1 不新增 MAC 利用率、权重带宽、X 带宽、存储冲突或气泡分解。
7. **PRAC 未接入**：v1.1 只建立描述符中的可选段字段，不代表 PRAC 系数、定点误差或性能对比已冻结。

---

## 7. 建议的 v1.2 入口

按路线图，v1.2 应进入主机集成与统一存储接口：

1. 增加显式 bias/W 加载会话、完成标记、CRC/地址覆盖检查和加载完成中断；
2. 统一 X/W/bias/输出存储的首字节延迟、valid/ready 或 burst 接口；
3. 增加中断使能、中断状态、中断清除和轮询/中断双路径测试；
4. 增加最小 Python 驱动：复位、加载模型、配置、启动、等待、读输出、Golden 比对；
5. 为外部存储模型加入可配置延迟、反压和错误注入；
6. 保持 v1.0/v1.1 种子回归和 Golden 输出不退化。

---

## 8. 复现命令

```powershell
cd rtl_v1.0
python scripts\generate_stream_multipage.py
python scripts\generate_layer_descriptor.py
python scripts\run_release.py
python scripts\run_v11_hardening.py
python scripts\run_all.py
```

Icarus Verilog 版本以实际安装为准；本报告不把功能仿真周期解释为 FPGA 频率、ASIC 延迟、红石 tick 或真实系统吞吐。
