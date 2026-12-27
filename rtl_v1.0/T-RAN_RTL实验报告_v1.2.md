# T-RAN RTL 实验报告 v1.2：主机加载会话、中断与外部存储模型

日期：2026-12-27  
版本寄存器：`0x00010200`  
测试对象：`t_ran_accelerator` v1.2、`tb_v12_host_driver`、`t_ran_host.py`

> 本阶段仍是**推断式功能仿真 IP 的最小主机集成闭环**。它验证寄存器事务、加载顺序、CRC、完成/错误中断、轮询等待、外部字节源首字节延迟和反压，不代表 AXI/AXI-Stream/DMA、DDR 控制器、真实中断控制器、VPI/UART 传输、C 驱动、FPGA 时序收敛或板级验证已经完成。

## 1. 本阶段目标

v1.1 已经证明配置保护、错误历史、运行中软复位、随机反压和恢复后 Golden 一致。v1.2 按路线图先做可验收的最小主机集成：

1. `bias1`、`bias2`、`W2` 三个显式加载会话；
2. 期望长度、连续地址检查和可选 CRC32；
3. 加载完成、加载错误、全局完成、全局错误的状态与中断；
4. W2 从只读行为 ROM 改为可写权重 RAM，并在启动前要求 ready；
5. 可配置首字节延迟、支持 valid/ready 反压的外部 X 字节存储源；
6. Python 主机事务/计划模型；
7. 轮询和 IRQ 两条完成等待路径；
8. 错误 CRC、错误清除、重新加载、IRQ 屏蔽和 W1C 的回归。

v1.0 固定网络仍是 `40→40→16`，`PAGE_SIZE=32`、`GROUP_SIZE=8`。Layer1 输入流 2880 字节，W2 为 1024 字节，层间 bridge 为 1152 字节，最终输出 16 字节。

## 2. 回归结果

一键入口：

```powershell
cd rtl_v1.0
python scripts\run_all.py
```

完整回归最终输出：

```text
ALL_V10_CHECKS_PASS
ALL_V11_HARDENING_CHECKS_PASS
ALL_V12_HOST_CHECKS_PASS
```

### 2.1 v1.2 主机测试台

结果文件：[`results/v12_host_results.json`](results/v12_host_results.json)

| 等待方式 | 首字节延迟 | cycles | 输入字节 | 输出字节 | bridge | L1 stall 计数 | L2 stall 计数 | CRC 错误注入 | IRQ 事件 | 轮询事件 | Golden 不一致 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| poll | 3 | 5371 | 2880 | 16 | 1152 | 2462 | 0 | 1 | 0 | 1 | 0 |
| irq | 7 | 5375 | 2880 | 16 | 1152 | 2462 | 0 | 1 | 1 | 0 | 0 |
| poll | 0 | 5368 | 2880 | 16 | 1152 | 2465 | 0 | 1 | 0 | 1 | 0 |

测试台在正式成功加载前先故意发送错误 CRC，验证：

- 全局错误码为 `9 = ERR_LOAD_CRC`；
- 对应加载会话进入 error sticky 状态；
- `irq_status` bit3 置位；
- 错误清除后，错误历史仍保留，但当前错误保持可恢复；
- 重新 arm 并发送正确 CRC 后，三个目标均可 ready；
- IRQ 屏蔽时加载完成只更新状态，不产生 `irq` 输出；
- 重新使能并 W1C 后，中断状态可清除。

### 2.2 旧版本回归

CRC 终值异或和 CRC 使能位域修正后，v1.0/v1.1 全部重跑：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
```

v1.1 三个确定性种子均通过：

```text
V11_HARDENING seed=101 cycles=5374 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
V11_HARDENING seed=202 cycles=5374 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
V11_HARDENING seed=303 cycles=5374 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS
```

这说明 v1.2 的加载握手、中断和 W2 RAM 改造没有破坏既有功能闭环。

### 2.3 新增模块粗综合

`scripts/run_yosys.py` 对 v1.2 三个辅助模块执行无目标库的 generic coarse synthesis：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| `t_ran_load_session` | 185 | 3921 | 188 |
| `t_ran_external_byte_source` | 83 | 652 | 125 |
| `t_ran_sync_weight_ram` | 4 | 64 | 38 |

这些数字只用于检查可综合语法和粗略规模，不是 FPGA LUT/FF/BRAM 报告，也不代表时序、频率、功耗或真实存储控制器面积。W2 行为 RAM 在 Yosys 中可能被推断为存储器原语；本阶段没有接入具体器件的 BRAM 模板、地址寄存器、输出寄存器和时序约束。

## 3. 新增硬件结构

### 3.1 加载会话监视器

`rtl/t_ran_load_session.v` 不直接拥有物理 RAM 写口，而是观察已经被顶层接受的字节写握手。每个目标对应一个会话：

- arm 时检查期望长度非零；
- 首字节必须写入 `base_addr`；
- 后续地址必须连续递增；
- 可选 CRC32 校验，CRC 采用标准 IEEE 多项式、初值 `0xFFFFFFFF`、终值异或 `0xFFFFFFFF`；
- 成功后 sticky `ready/done`；
- 长度、地址或 CRC 错误后 sticky `error`；
- arm、abort、外部复位或软复位会清理会话状态。

加载失败会通过顶层 `report_error` 进入全局错误保持。错误保持期间，bias/W 写口不会继续接受数据；主机必须清除当前错误并重新 arm，才能恢复加载。

### 3.2 可写 W2 权重 RAM

`rtl/t_ran_sync_weight_ram.v` 保留 v1.0 同步读行为，并增加：

```verilog
input  wire        we,
input  wire [ADDR_W-1:0] waddr,
input  wire [7:0] wdata
```

W2 不再由测试台层级直接写 ROM 数组，而由主机加载会话经 `w_we/w_addr/w_data` 写入。启动校验要求 `bias1_ready`、`bias2_ready` 和 `w2_ready` 同时成立；W2 未就绪时返回 `13 = ERR_W_NOT_READY`。

W1 仍随 X 批次流式输入，本阶段没有把 W1 也改成独立预加载 RAM。

### 3.3 外部字节源模型

`rtl/t_ran_external_byte_source.v` 是主机预加载 X 缓冲区后的行为级源模型：

- 可写内部字节数组；
- `start`、`length` 和 `first_latency`；
- 标准 `valid/ready` 输出和 `m_last`；
- 字节计数和越界错误。

它不是 AXI/AXI-Stream 适配器、DDR 控制器、DMA 引擎或真实 scatter-gather 描述符。首字节延迟也只是一个可配置整数，不包含刷新、仲裁、burst 长度、乱序返回、缓存一致性或跨时钟域行为。

报告中的 `stall=2462/2465` 是顶层记录到的 L1 输入 valid 未被 ready 接受的周期计数。它说明源端在计算/反压期间保持 valid，并不等同于“外部存储延迟 2462 拍”；可配置首字节延迟分别为 0、3、7 拍。后续若要评估真实存储带宽，需要单独建立 burst、刷新、带宽和请求队列模型。

## 4. 寄存器与中断

版本寄存器为 `0x00`，当前值 `0x00010200`。

### 4.1 加载控制

| 地址 | 名称 | 含义 |
|---:|---|---|
| `0x68` | load control | bit0 arm；bit1 abort；`[2:1]` target；bit8 CRC enable |
| `0x6C` | expected length | 本次加载期望字节数，低 16 位 |
| `0x70` | expected CRC32 | 主机计算的标准 CRC32 |
| `0x74` | session status | 每目标 4 bit：`{error,done,active,ready}`；bias1=`[3:0]`，bias2=`[7:4]`，W2=`[11:8]` |
| `0x78` | bias1 received count | 本会话已接受字节数 |
| `0x7C` | bias2 received count | 本会话已接受字节数 |
| `0x80` | W2 received count | 本会话已接受字节数 |
| `0x90` | bias1 CRC | 当前/完成 CRC32 |
| `0x94` | bias2 CRC | 当前/完成 CRC32 |
| `0x98` | W2 CRC | 当前/完成 CRC32 |
| `0x9C` | load control reject count | 运行/错误保持期间 arm/abort 被拒绝的次数 |
| `0xA0` | W write reject count | 高 16 位为 W2 写拒绝计数 |

`0x50` 状态位扩展为：

| bit | 含义 |
|---:|---|
| 0 | 三个加载目标均 ready |
| 1 | 配置写拒绝 |
| 2 | bias 写拒绝 |
| 3 | 配置已锁定 |
| 4 | bias1 ready |
| 5 | bias2 ready |
| 6 | W2 ready |
| 7 | 任一加载会话 active |

### 4.2 中断

| 地址 | 名称 | 含义 |
|---:|---|---|
| `0x84` | IRQ enable | 默认 `0x0000000F`，低 4 位使能 |
| `0x88` | IRQ status | 粘滞状态，写 1 清除对应位（W1C） |

中断位：

| bit | 事件 |
|---:|---|
| 0 | 全局计算完成 |
| 1 | 全局错误 |
| 2 | 任一加载完成 |
| 3 | 任一加载错误 |

顶层 `irq` 输出为 `irq_status_r & irq_enable_r` 的归约或。这里是最简单的单线中断状态聚合，不是 PLIC、中断优先级控制器、多中断向量或真实中断控制器。

错误清除写 `0x04` bit2 时，会清除全局完成/错误状态位；错误历史 `0x54` 保留，加载会话错误也需要重新 arm 才能恢复。

### 4.3 错误码

| 值 | 名称 | 触发条件 |
|---:|---|---|
| 8 | `BIAS_NOT_READY` | 启动时 bias1/bias2 未 ready |
| 9 | `LOAD_CRC` | 加载字节流 CRC 不匹配 |
| 10 | `LOAD_ADDR` | 地址不是从 base 开始连续递增 |
| 11 | `LOAD_LEN` | arm 时期望长度为 0，或实际长度与期望不一致 |
| 12 | `LOAD_ABORT` | 加载过程被 abort |
| 13 | `W_NOT_READY` | 启动时 W2 未 ready |

## 5. Python 主机事务模型

[`scripts/t_ran_host.py`](../scripts/t_ran_host.py) 提供：

- 寄存器名/地址映射；
- 标准 CRC32；
- `T_RANHost.write_reg/read_reg/arm_load/load_file/load_bias1/load_bias2/load_w2`；
- 配置、启动、清错、IRQ 使能/W1C、轮询或等待中断的事务记录；
- JSON 事务计划生成；
- 命令行入口：

```powershell
python scripts\t_ran_host.py `
  --mem-dir generated/stream_multipage `
  --output results/host_transactions.json `
  --wait-mode poll `
  --latency 3
```

默认计划中的模型大小和 CRC 为：

```json
{
  "bias1_bytes": 56,
  "bias2_bytes": 32,
  "w2_bytes": 1024,
  "bias1_crc32": 4219960516,
  "bias2_crc32": 1783647141,
  "w2_crc32": 3981549637,
  "output_bytes": 16,
  "output_hex": "00000000000000010000010000000000"
}
```

当前 Python 库是**主机策略、事务序列和 JSON 计划模型**，不是实时 VPI/UART/AXI-Lite 后端。真实 RTL 执行由 Verilog BFM 完成。后续若接 VPI、串口、AXI-Lite 或 DMA，只需实现同一组 `write_reg/read_reg/write_bytes` 传输方法，主机策略和计划格式可以继续复用。

## 6. 与路线图退出标准的差距

路线图 v1.2 原始范围包含 AXI/AXI-Stream/DMA、输入输出描述符、scatter-gather、中断控制器和最小 C 驱动。本阶段完成的是：

- 加载长度/顺序地址/CRC；
- 加载完成和错误状态；
- 简单 IRQ 使能、状态、W1C；
- 可配置首字节延迟和 valid/ready 外部源模型；
- Python 事务计划；
- 轮询/IRQ 两条仿真等待路径；
- 错误恢复和重新加载回归。

尚未完成或需要后续版本显式承接：

1. 真实 AXI-Lite/AXI-Stream 协议、互连和 outstanding 事务；
2. DMA 描述符、缓冲区地址、长度、完成队列、scatter-gather；
3. 输入/输出缓冲区的真实内存映射和缓存一致性；
4. 多中断优先级、向量、PLIC/GIC 风格控制器；
5. C 驱动、Linux 字符设备/驱动接口和真实板级传输；
6. 完整地址位图、ECC、安全启动、签名/加密和防回滚；
7. W1 独立预加载、运行时权重热更新和多网络上下文切换；
8. 跨时钟域、真实 DDR 时序、burst、刷新和带宽模型；
9. 正式覆盖率收集、形式验证和目标器件时序/面积报告。

因此，v1.2 更准确的定位是：**主机集成的最小功能闭环与软件事务契约**，而不是完整的可上板 DMA/总线版本。

## 7. 复现实验

```powershell
cd rtl_v1.0

# 生成固定网络向量和层描述符
python scripts\generate_stream_multipage.py

# 只跑 v1.2
python scripts\run_v12_host.py

# 跑 v1.0/v1.1/v1.2、Python 模型和可选 Yosys 粗综合
python scripts\run_all.py
```

v1.2 单独运行会生成：

- `results/v12_host_results.json`；
- `results/host_transactions.json`；
- `results/v12_host.vvp`（编译产物，不提交）。

## 8. 结论

v1.2 把 T-RAN 从“测试台直接灌数据”推进到“主机按会话加载、校验、配置、启动、等待中断或轮询、读取结果”的最小事务闭环。CRC 位域和终值异或两个真实问题在本阶段被测试暴露并修复，修复后 v1.0/v1.1/v1.2 全部通过。

但它仍不是真实总线/DMA/板级驱动版本。下一阶段应优先补 AXI-Lite 传输后端或最小 C 驱动，再做 DMA 描述符和真实存储延迟模型；在这些完成前，不应把仿真中的 `irq`、外部字节源或 JSON 事务计划表述为已上板的主机系统。
