# T-RAN Concept Experiment

这是围绕论文 **T-RAN: A Time-Multiplexed Reconfigurable Array for Neural Networks in Minecraft** 整理的独立概念实验仓库，包含数值审计、推断版功能仿真、模块级规格书和架构优化路线图。

本仓库不是作者原始红石工程、MCHPRS 存档、真实权重或逐位复现。默认周期、位宽、系数、PRAC 分段和硬件结构均属于推断或待校准内容。

## 目录

- `t_ran_arch/`：Python 功能级仿真、模块规格书、架构路线图和示例输出。
- `verification/`：独立数值审计脚本、评审结果和审计报告。

## 运行仿真

```bash
cd t_ran_arch
python3 t_ran_sim.py --self-test
python3 t_ran_sim.py --demo
```

## 主要文档

- [`t_ran_arch/T-RAN_模块级规格书_v0.1.md`](t_ran_arch/T-RAN_模块级规格书_v0.1.md)
- [`t_ran_arch/T-RAN_架构优化路线图_v1.0.md`](t_ran_arch/T-RAN_架构优化路线图_v1.0.md)
- [`verification/REVIEW.md`](verification/REVIEW.md)

## 边界

- 不证明 PRAC 相对 CORDIC 的性能优势；
- 不代表真实 FPGA、ASIC、红石 tick 或硅验证结果；
- 不包含 Windows 环境中的 Icarus Verilog/RTL 工程；该部分需要从对应本地目录单独同步。
