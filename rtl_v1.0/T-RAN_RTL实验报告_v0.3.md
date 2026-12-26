# T-RAN RTL 实验报告 v0.3：量化、Softmax、PRAC 候选通路与预取模型

日期：2026-12-26  
工具：Icarus Verilog、Yosys 0.70  
上一版：`T-RAN_RTL实验报告_v0.2.md`

> 本版仍为**推断架构的功能级 RTL/周期模型**。没有作者原始系数、量化参数、MCHPRS 工程、tick 波形或目标器件库，因此不能把本版结果解释为作者实现、真实红石延迟或可交付芯片面积。

## 1. v0.3 完成项

| 方向 | 新增内容 | 验证状态 |
|---|---|---|
| 定点量化 | `t_ran_requant.v`；层引擎内可选 `QUANT_EN` 量化函数 | 独立算子 6 项 + 层 FSM 5 组回归通过 |
| 整数 Softmax | `t_ran_softmax8.v`：最大值、Q8 指数近似、求和、整数归一化 | 等概率/单峰两组用例通过 |
| PRAC 候选通路 | `t_ran_prac_eval.v`：通用分段有理项串行求值骨架 | 2 项有理式用例通过 |
| 预取/流水 | `scripts/prefetch_model.py`：输入/权重并行与双缓冲吞吐模型 | 生成 JSON/CSV |
| 粗综合 | `scripts/run_yosys.py`：Yosys coarse synth | 4 个小模块通过；未做 ABC/目标库映射 |
| 一键回归 | `scripts/run_all.py` | `ALL_V03_CHECKS_PASS` |

## 2. 定点量化

### 2.1 公式

独立量化模块实现：

\[
q=\operatorname{sat}_{s8}\left(
\left\lfloor\frac{acc\cdot scale+2^{shift-1}}{2^{shift}}\right\rfloor
+zero\_point
\right)
\]

其中：

- `acc` 为 24 位有符号累加值；
- `scale` 为 32 位有符号定点乘数；
- `shift` 为右移位数；
- `zero_point` 为 8 位有符号零点；
- 输出饱和到 `[-128,127]`。

层引擎新增 `QUANT_EN`、`quant_scale`、`quant_shift`、`quant_zero_point`。开启后，偏置和 ReLU 之后不再直接截断，而是调用同一套定点舍入逻辑。

### 2.2 回归结果

独立测试覆盖：

- `36 × 256 / 256 = 36`；
- `36 × 128 / 128 = 36`；
- 半单位舍入：`1 × 384 / 256` 从 1.5 舍入为 2；
- 正饱和：`200 → 127`，溢出标志有效；
- 负饱和：`-200 → -128`，溢出标志有效；
- 零点：`10 × 256 / 256 + 10 = 20`。

层 FSM 回归以 `scale=256`、`shift=8`、`zero_point=0` 接入，因此原有 identity、全 1、跨页、跨组、有符号 ReLU 期望不变，5 组均通过。

### 2.3 边界

当前只支持每个张量一个 `scale/shift/zero_point`，不是逐通道量化；也没有实现：

- 舍入到最近偶数；
- 量化后再做下一层的零点/尺度传播；
- 溢出异常上报到层 FSM；
- 负数 scale、scale 为零或 shift 超过中间位宽的完整异常策略。

真实网络必须让软件量化器、RTL 舍入方式和饱和行为逐位一致。

## 3. 8 路整数 Softmax

`t_ran_softmax8.v` 使用四状态 FSM：

1. 扫描最大值；
2. 计算 \(e^{-(max-x_i)/4}\) 的 Q8 近似并求和；
3. 逐 lane 整数除法归一化；
4. 输出完成。

指数近似使用固定递推：

\[
e^{-d/4}\approx 256(0.7788)^d
\]

硬件中以 `199/256` 近似 `0.7788`，最多迭代 31 次；更大的差值钳到 31。

测试结果：

- 8 个相同 logit：每个输出 `31`；
- 输入 `[1,0,...,0]`：最大值 lane 为 `39`，其余 lane 为 `30`。

注意：整数除法向下取整，因此输出和不一定等于 255。例如等概率时 `8×31=248`。如果网络要求严格的概率和为 255，还需要最大余数法、余数分发或额外的最终校正状态。

## 4. PRAC 通用有理项骨架

由于论文和视频没有给出真实 PRAC 系数、分段边界、定点格式和分母保护规则，`t_ran_prac_eval.v` 只实现可配置的串行求和结构：

\[
y=C+\sum_{i=0}^{K-1}\frac{A_i}{B_i+x}
\]

每个 term 依次完成：

- 取 `A_i/B_i`；
- 计算 `den = B_i + x`；
- 分母为零时钳到 1 并置 `den_zero`；
- 有符号整数除法；
- 累加到 64 位 accumulator；
- 最终饱和到 32 位输出。

测试使用两项：

\[
10+\frac{256}{1+1}+\frac{128}{2+1}
=10+128+42=180
\]

仿真通过。

这个模块**不能证明作者的 PRAC 比 CORDIC 快或精度更高**。要复现作者说法，至少还需要：

- 每个分段的边界和系数；
- \(x\)、\(A_i\)、\(B_i\)、\(C\) 的定点位宽；
- 分母接近零和负数分母的处理；
- 除法延迟、吞吐和流水化方式；
- 与 CORDIC、查表、分段多项式在同一输入集上的误差/周期/面积对比。

## 5. 预取与流水周期模型

v0.2 实测的小页形状为：

- 输入加载：32 字节/页；
- 权重加载：256 字节/group-page；
- S8 MAC：32 周期；
- 偏置、激活、写回、组/页切换等固定开销约 20 周期。

因此单 group-page 串行模型为：

\[
32+256+32+20=340
\]

与 v0.2 的 `8→8` 实测一致。

### 5.1 输入与权重并行加载

输入 RAM 和权重 RAM 是独立存储，理论上可以并行加载：

\[
\max(32,256)+32+20=308
\]

单批降低约 `9.41%`。这只隐藏输入加载，不改变权重带宽瓶颈。

### 5.2 双缓冲软件流水

若权重和输入都有双缓冲，当前批计算时预取后续批，稳态周期由最长资源决定：

\[
\max(32,256,32+20)=256
\]

满配 `512→512` 一层按 1024 个 group-page 估算：

| 模型 | 一层周期 | 三层周期 |
|---|---:|---:|
| 串行 X+W+MAC+开销 | 348,160 | 1,044,480 |
| X/W 并行加载 | 315,392 | 946,176 |
| 双缓冲稳态流水 | 262,248 | 786,744 |

双缓冲模型在满配批量下约降低 `24.68%`，但单批因 prologue/tail 反而可能略慢。该结果依赖：

- 权重 RAM 可在计算期间读下一批；
- 输入和权重双缓冲增加存储；
- 没有外部参数写冲突；
- 页/组切换不引入额外等待；
- 权重确实按当前行优先映射逐批读取。

因此它是调度上界/估算，不是已综合或已实现的流水 FSM。下一步若做 RTL，应新增独立的 `prefetch_idx`、双份 `x_flat/w_flat` 和 `load_ready/compute_done` 握手，而不是只改周期公式。

## 6. Yosys 粗综合结果

`scripts/run_yosys.py` 对小模块执行：

```text
read_verilog
chparam（如需要）
synth -top <module> -run coarse
stat
```

没有继续到 ABC/目标工艺映射，因为通用 ABC 在无目标库时耗时很长，且结果不能代表真实 ASIC/FPGA/红石成本。

| 模块 | coarse cells | wire bits | public wire bits |
|---|---:|---:|---:|
| `t_ran_requant` | 25 | 1,078 | 257 |
| `t_ran_softmax8` | 342 | 5,547 | 555 |
| `t_ran_prac_eval`（2 terms） | 59 | 1,422 | 306 |
| `t_ran_mac_core` S1/ACC24 | 147 | 3,924 | 2,741 |

这些是 Yosys 通用粗综合单元统计，不是门数、LUT、FF、频率或红石元件数。特别是：

- Softmax 中的除法/乘法会被映射为通用 `$div`、`$macc` 等算子；
- PRAC 的串行除法在真实工艺中可能形成较长关键路径；
- 层引擎包含多字节 RAM 和大数组，本次没有纳入综合；
- 没有目标库、时序约束、布局布线和红石时序模型。

## 7. 一键复现

```powershell
cd t_ran_rtl
python scripts\run_all.py
```

也可分步运行：

```powershell
python scripts\run_rtl_matrix.py
python scripts\run_layer_fsm.py
python scripts\run_v03_operators.py
python scripts\prefetch_model.py
python scripts\run_yosys.py
```

预期关键结果：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
ALL_V03_CHECKS_PASS
```

产物：

- `results/layer_fsm_results.json`
- `results/v03_operators_results.json`
- `results/prefetch_model.json`
- `results/prefetch_model.csv`
- `results/synthesis_summary.json`
- `results/synthesis/*.log`

## 8. 结论与下一步

v0.3 把“能跑通单层”推进到了“量化、归一化、非线性候选函数和调度收益都有可回归模型”的状态。

最明确的工程结论是：

1. **权重读取仍是首要带宽约束**；输入并行加载只能隐藏较小的 32 字节输入页，双缓冲流水的主要收益来自隐藏计算和固定开销，而不是减少权重字节数。
2. **量化必须和软件一致**；当前只实现张量级 scale/shift/zero-point，逐通道和舍入规则仍需补齐。
3. **Softmax 的整数近似可以功能验证，但概率和与余数处理要单独定义**。
4. **PRAC 目前只是算术壳**；没有作者系数和分段边界，不能宣称其性能超过 CORDIC。
5. 粗综合只说明这些算子可被 Yosys 解析和优化，不提供可信面积/频率结论。

下一阶段建议优先做真实网络的端到端定点回归，而不是继续增加激活函数种类：先让一个小网络从 Python 权重/量化参数生成 ROM 镜像，再由层引擎、量化和 ReLU 输出逐字节比对。这样才能判断当前 FSM、地址映射、舍入和尾组策略是否真正可用。
