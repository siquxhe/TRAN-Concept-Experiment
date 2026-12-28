# T-RAN Concept Experiment

这是围绕论文 **T-RAN: A Time-Multiplexed Reconfigurable Array for Neural Networks in Minecraft** 整理的独立概念实验仓库，包含数值审计、推断版功能仿真、模块级规格书和架构优化路线图。

本仓库不是作者原始红石工程、MCHPRS 存档、真实权重或逐位复现。默认周期、位宽、系数、PRAC 分段和硬件结构均属于推断或待校准内容。

## 来源与署名

- **T-RAN 系统架构、时分复用、分组分页、参数存储与调度思路，以及 PRAC 的命名和作者给出的算法/硬件映射，均来自原作者 Chenyi Qiu 的论文与公开讲解。**
- 论文：Chenyi Qiu, *T-RAN: A Time-Multiplexed Reconfigurable Array for Neural Networks in Minecraft*, Zenodo, 2026-12-19。DOI：<https://doi.org/10.5281/zenodo.25416174>。
- 本仓库是第三方独立审计、功能级推断建模、测试向量生成和 RTL 实验；不是作者官方代码、原始红石工程、MCHPRS 存档，也不包含作者未公开的真实权重、PRAC 系数或完整定点规则。
- 本仓库不主张 T-RAN 架构、PRAC 命名或作者提出的系统调度设计的发明权。仓库中的 Python 模型、RTL 模块、测试台、生成向量、回归脚本、报告和文档，是本实验自行整理与实现的部分。
- 数学上的有理和、部分分式、分段有理逼近等基础方法并非首次出现；论文工作的创新性应放在 Minecraft/红石约束下的工程化、参数复用、时分调度、系统集成和可运行演示等层面。具体学术结论以原论文及作者后续公开材料为准。

## 目录

- `t_ran_arch/`：Python 功能级仿真、模块规格书、架构路线图和示例输出。
- `verification/`：独立数值审计脚本、评审结果和审计报告。
- `rtl_v1.0/`：Icarus Verilog 功能仿真工程、C 主机驱动、输出字节环、模拟 DMA/SG 描述符与链恢复模型、测试平台、生成向量、回归结果、综合日志和 v0.1–v1.2.5 报告。

## 运行仿真

```bash
cd t_ran_arch
python3 t_ran_sim.py --self-test
python3 t_ran_sim.py --demo
```

## RTL v1.2 回归

需要 Icarus Verilog；Yosys 为可选粗综合步骤。

```powershell
cd rtl_v1.0
python scripts\run_release.py
python scripts\run_v11_hardening.py
python scripts\run_v12_host.py
python scripts\run_c_driver.py
```

最近一次正式闭环结果：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
```

v1.1 三个确定性种子的加固测试均通过：

```text
V11_HARDENING ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS
ALL_V11_HARDENING_CHECKS_PASS
```

v1.2 的 poll/IRQ/存储延迟组合均通过：

```text
V12_HOST mode=poll latency=3 cycles=5371 ... crc_err=1 irq_events=0 poll_events=1
V12_HOST mode=irq  latency=7 cycles=5375 ... crc_err=1 irq_events=1 poll_events=0
V12_HOST mode=poll latency=0 cycles=5368 ... crc_err=1 irq_events=0 poll_events=1
RESULT V12_HOST_PASS
ALL_V12_HOST_CHECKS_PASS
```

C 驱动、输出字节环、模拟 DMA 描述符、软件 SG 链和链错误恢复测试通过：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
C_SG_TEST_PASS segments=3 bytes=9
C_RECOVERY_TEST_PASS source_error=1 partial_abort=1 remainder=1
ALL_C_DRIVER_CHECKS_PASS
```

当前 RTL 是编译期固定的 `40→40→16` 两层流式量化 MLP 功能验证工程；v1.2/v1.2.1/v1.2.2/v1.2.3/v1.2.4/v1.2.5 实现最小主机事务、加载会话、简单中断、外部存储延迟模型、传输无关 C 驱动、主机输出字节环、模拟 DMA 描述符状态机、软件 scatter-gather 链和链错误恢复策略，不代表真实 AXI/DMA、硬件 SG、硬件 abort/reset、Linux 驱动、FPGA 上板、ASIC 流片、真实红石时序或 PRAC 性能结论。

`*.vvp` 等 Icarus 编译产物和波形文件不纳入版本库；运行回归会重新生成。`results/` 下的 JSON、CSV、日志和综合记录仍作为证据保留。

## 主要文档

- [`t_ran_arch/T-RAN_模块级规格书_v0.1.md`](t_ran_arch/T-RAN_模块级规格书_v0.1.md)
- [`t_ran_arch/T-RAN_架构优化路线图_v1.0.md`](t_ran_arch/T-RAN_架构优化路线图_v1.0.md)
- [`verification/REVIEW.md`](verification/REVIEW.md)
- [`rtl_v1.0/T-RAN_RTL实验报告_v1.0.md`](rtl_v1.0/T-RAN_RTL实验报告_v1.0.md)
- [`rtl_v1.0/T-RAN_RTL实验报告_v1.1.md`](rtl_v1.0/T-RAN_RTL实验报告_v1.1.md)
- [`rtl_v1.0/T-RAN_RTL实验报告_v1.2.md`](rtl_v1.0/T-RAN_RTL实验报告_v1.2.md)
- [`rtl_v1.0/T-RAN_C驱动与传输抽象_v1.2.1.md`](rtl_v1.0/T-RAN_C驱动与传输抽象_v1.2.1.md)
- [`rtl_v1.0/T-RAN_主机输出环形缓冲_v1.2.2.md`](rtl_v1.0/T-RAN_主机输出环形缓冲_v1.2.2.md)
- [`rtl_v1.0/T-RAN_DMA描述符模型_v1.2.3.md`](rtl_v1.0/T-RAN_DMA描述符模型_v1.2.3.md)
- [`rtl_v1.0/T-RAN_SG描述符链模型_v1.2.4.md`](rtl_v1.0/T-RAN_SG描述符链模型_v1.2.4.md)
- [`rtl_v1.0/T-RAN_DMA链错误恢复模型_v1.2.5.md`](rtl_v1.0/T-RAN_DMA链错误恢复模型_v1.2.5.md)
- [`rtl_v1.0/T-RAN_层描述符格式_v1.1.md`](rtl_v1.0/T-RAN_层描述符格式_v1.1.md)
- [`ATTRIBUTION.md`](ATTRIBUTION.md)

## 边界

- 不证明 PRAC 相对 CORDIC 的性能优势；
- 不代表真实 FPGA、ASIC、红石 tick 或硅验证结果；
- `rtl_v1.0/` 是推断式功能仿真和自检闭环，不是作者原始红石工程、MCHPRS 存档或真实 FPGA/ASIC 验证结果。
- v1.2.3 的 DMA 描述符环、v1.2.4 的 SG 链和 v1.2.5 的恢复策略都是主机软件状态机模型，不是真实 DMA 控制器、硬件 scatter-gather、硬件 abort/reset、cache 一致性或 Linux DMA 驱动验证。
