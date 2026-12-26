# T-RAN Concept Experiment

这是围绕论文 **T-RAN: A Time-Multiplexed Reconfigurable Array for Neural Networks in Minecraft** 整理的独立概念实验仓库，包含数值审计、推断版功能仿真、模块级规格书和架构优化路线图。

本仓库不是作者原始红石工程、MCHPRS 存档、真实权重或逐位复现。默认周期、位宽、系数、PRAC 分段和硬件结构均属于推断或待校准内容。

## 目录

- `t_ran_arch/`：Python 功能级仿真、模块规格书、架构路线图和示例输出。
- `verification/`：独立数值审计脚本、评审结果和审计报告。
- `rtl_v1.0/`：Icarus Verilog 功能仿真工程、测试平台、生成向量、回归结果、综合日志和 v0.1–v1.0 报告。

## 运行仿真

```bash
cd t_ran_arch
python3 t_ran_sim.py --self-test
python3 t_ran_sim.py --demo
```

## RTL v1.0 回归

需要 Icarus Verilog；Yosys 为可选粗综合步骤。

```powershell
cd rtl_v1.0
python scripts\run_release.py
```

最近一次正式闭环结果：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
ALL_V10_CHECKS_PASS
```

当前 RTL 是编译期固定的 `40→40→16` 两层流式量化 MLP 功能验证工程，不代表 FPGA 上板、ASIC 流片、真实红石时序或 PRAC 性能结论。

## 主要文档

- [`t_ran_arch/T-RAN_模块级规格书_v0.1.md`](t_ran_arch/T-RAN_模块级规格书_v0.1.md)
- [`t_ran_arch/T-RAN_架构优化路线图_v1.0.md`](t_ran_arch/T-RAN_架构优化路线图_v1.0.md)
- [`verification/REVIEW.md`](verification/REVIEW.md)
- [`rtl_v1.0/T-RAN_RTL实验报告_v1.0.md`](rtl_v1.0/T-RAN_RTL实验报告_v1.0.md)

## 边界

- 不证明 PRAC 相对 CORDIC 的性能优势；
- 不代表真实 FPGA、ASIC、红石 tick 或硅验证结果；
- `rtl_v1.0/` 是推断式功能仿真和自检闭环，不是作者原始红石工程、MCHPRS 存档或真实 FPGA/ASIC 验证结果。
