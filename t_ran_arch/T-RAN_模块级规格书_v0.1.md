# T-RAN 推断版模块级规格书 v0.1

> 日期：2026-12-26  
> 性质：根据论文、作者视频和独立数值审计整理的**功能级架构推断**，不是作者原始 RTL、红石工程或逐位复现结果。  
> 用途：作为架构仿真、测试平台、后续 MCHPRS 波形比对和可综合参考设计的起点。

## 0. 重要边界

本文可以确定的是论文明确描述的系统级结构、分组调度、参数规模和主要数据流；不能确定的是：

- 红石元件坐标、连线、中继器延迟和信号衰减处理；
- 实际时钟周期、tick 数、吞吐和面积；
- 累加器位宽、舍入、溢出、饱和或回绕策略；
- 权重、偏置、PRAC 系数和量化 scale 的物理编码；
- 输入/输出外设、显示、声音、文件或命令交互；
- 多网络切换时的上下文保存和恢复细节。

因此，本规格书中的默认数值均标记为 **[推断默认值]** 或 **[待作者数据校准]**，不应被表述为论文已公布事实。

---

## 1. 设计目标与非目标

### 1.1 目标

构建一个可参数化的 T-RAN 功能级模型，能够：

1. 复现 `8 个输出神经元/组`、`32 个输入/页` 的分组分页调度；
2. 统计批次、乘法数、参数量、RAM 访问次数和抽象周期；
3. 支持 int8 输入/权重、可配置累加器位宽、饱和或回绕；
4. 支持 ReLU、LeakyReLU、恒等、全局 softmax 和分段有理 PRAC；
5. 模拟输入/输出 RAM A/B 乒乓和递归反馈；
6. 支持多个网络共用参数存储区，并用偏移切换；
7. 输出每层中间张量、地址、掩码、周期和数值误差，供后续与 MCHPRS 波形对齐。

### 1.2 非目标

v0.1 不尝试：

- 还原具体红石电路；
- 估计真实 Minecraft tick、红石粉长度或中继器数量；
- 复现训练准确率；
- 实现图像、音乐、文本、围棋外设；
- 证明 PRAC 相对 CORDIC 的性能优势；
- 替代作者未公开的权重、系数表和量化格式。

---

## 2. 顶层架构

```text
                         ┌──────────────────────┐
                         │  Layer Config / FSM  │
                         │  group/page/layer    │
                         └──────────┬───────────┘
                                    │
                 ┌──────────────────┼──────────────────┐
                 │                  │                  │
                 ▼                  ▼                  ▼
          ┌────────────┐   ┌────────────────┐   ┌────────────────┐
          │ Address Gen│   │ Weight ROM     │   │ Bias/Config    │
          │ layer/g/p │──▶│ W[l][n][i]     │──▶│ ROM/RAM        │
          └─────┬──────┘   └────────────────┘   └────────────────┘
                │
                ▼
          ┌────────────┐
          │ Input RAM │  bank A/B，按页输出 32 个 x
          └─────┬──────┘
                │ x[0..31]
                ▼
          ┌──────────────────────────────────────┐
          │ 8×32 Signed MAC Array                 │
          │ 8 rows × 32 products, per page       │
          └──────────────┬───────────────────────┘
                         ▼
          ┌──────────────────────────────────────┐
          │ Accumulator Bank + Bias + Quantize    │
          │ 8 lanes，跨页保留部分和                │
          └──────────────┬───────────────────────┘
                         ▼
          ┌──────────────────────────────────────┐
          │ Activation Selector                   │
          │ identity / ReLU / LeakyReLU / PRAC    │
          └──────────────┬───────────────────────┘
                         ▼
          ┌──────────────────────────────────────┐
          │ Mask Write / Softmax Reduction        │
          └──────────────┬───────────────────────┘
                         ▼
          ┌────────────┐
          │ Output RAM │ 写入当前 bank；层间交换 A/B
          └────────────┘
```

### 2.1 模块职责

| 模块 | 职责 | 论文依据或推断级别 |
|---|---|---|
| `ControlFSM` | 层、组、页、激活、写回和结束状态迁移 | 论文描述组计时器、页计数器、层配置；具体状态编码未知 |
| `AddressGenerator` | 生成输入、权重、偏置和输出地址 | 分组分页规则明确，物理地址编码为推断 |
| `WeightROM` | 保存 int8 权重，按 `(layer,group,page,lane)` 读取 | 权重 ROM 明确；位宽和布局为推断 |
| `BiasROM` | 保存偏置 | 论文报告偏置数量；宽度未知 |
| `InputRAM_A/B` | 保存当前层输入和上一层输出，乒乓切换 | A/B RAM 明确；容量/位宽为推断 |
| `MACArray` | 每页完成 8×32 个有符号乘法 | 256 乘法器和 int8 乘积明确 |
| `AccumulatorBank` | 跨页累加，加偏置，执行缩放/舍入/溢出处理 | 乘积 16-bit 明确；累加位宽和舍入未知 |
| `ActivationSelector` | 选择恒等、ReLU、LeakyReLU、PRAC 等 | 论文列出激活类型；PRAC 分段细节未公开 |
| `PRACUnit` | 分段查表、分母计算、除法/倒数、有理项求和 | 数学形式可由视频和论文重建；硬件结构未知 |
| `SoftmaxReduction` | 全局最大值平移、指数/归一化 | 最大值平移明确；指数实现未公开 |
| `MaskWrite` | 尾组只写有效神经元，或对填充位清零 | 末组掩码明确；无效位处理策略为推断 |
| `Timer/Counter` | 组间隔、页计数、层计时和调度 | 组计时器/页计数器明确；周期值未知 |

---

## 3. 网络参数和调度

### 3.1 基础常量

```text
GROUP_SIZE      = 8
INPUT_PAGE_SIZE = 32
MAX_LAYERS      = 3
MAX_NEURONS     = 512
```

对第 \(l\) 层：

\[
G_l=\left\lceil\frac{O_l}{8}\right\rceil
\]

\[
P_l=\left\lceil\frac{I_l}{32}\right\rceil
\]

\[
B_l=G_lP_l
\]

其中：

- \(I_l\)：输入维度；
- \(O_l\)：输出维度；
- \(G_l\)：输出组数量；
- \(P_l\)：输入页数量；
- \(B_l\)：该层的“组×页”批次数量。

每个批次处理：

\[
8\times32=256
\]

个乘法。

### 3.2 满配网络

`512→512→512→512`：

| 层 | 输入页 \(P_l\) | 输出组 \(G_l\) | 批次 \(B_l\) | 乘法数 |
|---|---:|---:|---:|---:|
| 1 | 16 | 64 | 1024 | 262,144 |
| 2 | 16 | 64 | 1024 | 262,144 |
| 3 | 16 | 64 | 1024 | 262,144 |
| 合计 |  |  | **3072** | **786,432** |

权重数：

\[
3\times512\times512=786432
\]

偏置数：

\[
3\times512=1536
\]

总参数数：

\[
786432+1536=787968
\]

### 3.3 尾组掩码

第 \(g\) 组的有效输出数为：

\[
V_{l,g}=\min(8,O_l-8g)
\]

例如：

- `10` 个输出：`8+2`；
- `3` 个输出：`3`；
- `2` 个输出：`2`。

对填充输出，建议提供两种可配置行为：

- `zero_padding=true`：把无效 lane 写成 `0`，避免后续填充层读到旧数据；
- `keep_stale=false`：不写无效 lane，但要求上层保证这些位置不会被读取。

默认推荐 `zero_padding=true`，因为裁判网络等任务会把 `162` 行有效输入填充到 `168`，填充位必须有确定值。

---

## 4. 存储映射

### 4.1 权重逻辑地址

v0.1 采用行优先的逻辑权重布局：

\[
W_l[n,i]
\]

其中 \(n\) 为输出神经元，\(i\) 为输入维度。

若权重区基址为 `weight_offset[l]`，则：

\[
\operatorname{addr}_{W}(l,n,i)
=
\operatorname{weight\_offset}[l]
+nI_l+i
\]

对第 \(g\) 组、第 \(p\) 页、页内输入 \(j\)，对应：

\[
n=8g+k,\quad i=32p+j
\]

因此一个权重页包含：

\[
8\times32=256
\]

个字节。

这只是**逻辑地址模型**。真实红石 ROM 可能按页、组或 32 位字打包，物理地址映射可通过 `weight_layout` 配置，不影响算法仿真。

### 4.2 偏置地址

\[
\operatorname{addr}_{b}(l,n)
=
\operatorname{bias\_offset}[l]+n
\]

偏置宽度建议可配置：

- 若作者实际使用 8-bit 偏置：`bias_bits=8`；
- 若使用 16/32-bit：`bias_bits=16/32`。

论文只确认偏置数量，没有确认位宽，因此不能把任何一种宽度当成已证实事实。

### 4.3 参数存储区

最大三层权重按 int8 计算约为：

\[
786432\text{ bytes}\approx768\text{ KiB}
\]

若偏置按 8-bit 计算约为 `1536 bytes`；若按 32-bit 计算约为 `6 KiB`。

多网络共存时，可给每个网络分配独立 `weight_offset` 和 `bias_offset`。围棋玩家网络和裁判网络可共用同一物理参数存储，但需要：

1. 各自的层配置；
2. 各自的权重/偏置偏移；
3. 独立或可清空的输入/输出 RAM；
4. 明确的网络切换状态和上下文保存策略。

论文尚未实测完整硬件上的双网络切换，因此仿真中应把“网络切换”作为独立测试项，而不是默认它无副作用。

### 4.4 输入/输出 RAM

建议至少抽象为两个 bank：

```text
RAM_A[512]
RAM_B[512]
```

每个元素宽度由 `output_bits`、累加/缩放格式决定。默认最小容量为 `512` 个有效神经元，但实际可能使用更宽的存储字、分页或额外状态位。

层间乒乓：

```text
layer 0: read A, write B
layer 1: read B, write A
layer 2: read A, write B
```

递归/反馈任务可配置：

- `feedback_mode="none"`：普通前馈；
- `feedback_mode="loopback"`：输出 bank 在下一时间步作为输入；
- `feedback_mode="copy"`：先复制到输入 bank，再执行下一时刻。

流体任务的 `pass` 口径未明确，因此反馈次数、状态复制和时间步调度必须单独建模，不能直接把表 4 的 `groups/pass=53` 当成单层组计数。

---

## 5. 数值格式

### 5.1 乘法和累加

输入和权重为有符号 int8：

\[
x,w\in[-128,127]
\]

单个乘积最大绝对值：

\[
128\times128=16384
\]

32 个乘积的理论最大累加绝对值：

\[
32\times16384=524288
\]

因此：

- 16-bit 只能表示单个乘积；
- 32 个 int8 乘积的普通累加至少需要 **20 位有符号整数**；
- 若还要加偏置、执行缩放前的中间运算，建议仿真默认 `acc_bits=24` 或 `32`，并保留 `20` 作为最小理论值测试。

默认配置：

```text
product_bits = 16
acc_bits     = 24
bias_bits    = 32
output_bits  = 8
```

这些是**仿真安全默认值**，不是作者硬件配置。

### 5.2 溢出策略

`acc_overflow` 支持：

- `saturate`：钳位到 `[-2^(b-1), 2^(b-1)-1]`；
- `wrap`：按 \(2^b\) 模回绕；
- `raise`：仿真中直接报错，用于确认作者是否可能遗漏溢出。

必须记录每次溢出的层、组、页、lane、累加前后值和策略。论文目前没有说明真实硬件采用哪一种，因此三种结果都应作为对比实验。

### 5.3 量化缩放

通用整数模型为：

\[
d_{l,n}=\sum_{i=0}^{I_l-1}x_iw_{n,i}+b_{l,n}
\]

若权重和输入分别使用 scale \(s_w,s_x\)，偏置 scale 为 \(s_b\)，数学上的缩放结果为：

\[
y^{float}_{l,n}
=
s_ws_x\sum_i x_iw_{n,i}+s_b b_{l,n}
\]

但整数硬件通常通过移位和定点乘加实现。v0.1 提供可配置移位：

\[
q_{l,n}
=
\operatorname{round}_{R}\left(
\frac{d_{l,n}}{2^{shift_{l}}}
\right)
\]

其中 `shift`、舍入模式、饱和点和输出量化位宽均为待校准参数。

支持的舍入模式建议至少包括：

- `truncate`：向零截断；
- `floor`：向下取整；
- `half_up`：正数四舍五入；
- `half_away`：远离零的半数舍入；
- `nearest_even`：银行家舍入。

在作者发布量化规则前，不声称仿真输出与硬件逐位一致。

---

## 6. 激活函数

### 6.1 普通激活

建议支持：

\[
\operatorname{ReLU}(z)=\max(0,z)
\]

\[
\operatorname{LeakyReLU}(z)=
\begin{cases}
z,&z\ge0\\
\alpha z,&z<0
\end{cases}
\]

LeakyReLU 的 \(\alpha\) 在整数实现中建议表示为有理数：

\[
\alpha=\frac{\alpha_{num}}{2^{\alpha_{shift}}}
\]

而不是只使用浮点 `0.01`，否则无法检查定点误差。

### 6.2 PRAC 分段有理和

PRAC 的标量形式可写为：

\[
f_s(x)
=
C_s+\sum_{i=1}^{K_s}\frac{A_{s,i}}{x+B_{s,i}}
\]

其中：

- \(s\) 为输入区间编号；
- \(C_s\) 为分段常数；
- \(A_{s,i}\)、\(B_{s,i}\) 为系数；
- \(K_s\) 为该段有理项数量。

若输入需要规格化到有限区间，例如对数计算中的 \([1,2)\)，则还需要：

- 指数/规格化处理；
- 区间选择；
- 结果反规格化。

视频中提到的多元形式为：

\[
z_i=B_i+\sum_j W_{ij}x_j
\]

\[
y=C+\sum_i\frac{A_i}{z_i}
\]

这可以作为 PRAC 与线性层融合的扩展模型，但 T-RAN 当前激活通路更可能是逐神经元的标量有理函数；具体是否把分母线性组合并入 MAC，需要作者电路或系数表确认。

### 6.3 分母零保护

当 \(x+B_i\) 接近零时，倒数项会发散。视频中作者也承认这是 PRAC 的硬伤。仿真必须提供：

- 分母绝对值阈值 `denom_eps`；
- 分母钳位策略；
- 异常计数；
- 输入区间是否保证 \(x+B_i\neq0\)。

不能静默地用浮点 `inf` 或硬件回绕值代替错误处理。

### 6.4 Softmax 必须是全局归约

若最后一层使用 softmax，不能只在每个 8 神经元组内独立归一化，除非硬件实现的是在线 softmax 或组间归约。

参考算法：

1. 收集当前层所有有效 logit；
2. 求全局最大值 \(m\)；
3. 计算 \(e^{z_n-m}\)；
4. 求总和 \(S\)；
5. 输出 \(p_n=e^{z_n-m}/S\)。

最大值平移不改变 argmax，并能避免正向指数溢出。但整数指数、查表插值、归一化除法和最终量化仍需单独验证。

---

## 7. 调度与状态机

### 7.1 伪代码

```text
for layer in layers:
    I = layer.in_dim
    O = layer.out_dim
    G = ceil(O / 8)
    P = ceil(I / 32)

    clear input page pointer
    clear output valid mask

    for g in range(G):
        valid = min(8, O - 8*g)
        acc[0..7] = 0

        for p in range(P):
            x_page = read_input_page(input_bank, p, I)
            w_page = read_weight_page(layer, g, p)

            for k in range(8):
                for j in range(32):
                    acc[k] += x_page[j] * w_page[k][j]

            account_page_cycles()

        for k in range(8):
            z = acc[k] + bias[g*8+k]
            z = quantize(z, layer.dot_shift)

            if layer.activation == "softmax":
                logits[g*8+k] = z if k < valid else None
            else:
                y = activate(z, layer)
                if k < valid:
                    write_output(output_bank, g*8+k, y)
                elif zero_padding:
                    write_output(output_bank, g*8+k, 0)

        account_group_cycles()

    if layer.activation == "softmax":
        probs = global_softmax(valid_logits)
        write_outputs(output_bank, probs)

    swap(input_bank, output_bank)
```

### 7.2 FSM 状态

建议状态枚举：

```text
IDLE
LAYER_CONFIG
GROUP_START
PAGE_READ
MAC_COMPUTE
ACCUMULATE
BIAS_QUANTIZE
ACTIVATE
SOFTMAX_REDUCE
MASK_WRITE
NEXT_PAGE
NEXT_GROUP
NEXT_LAYER
NETWORK_SWITCH
DONE
ERROR
```

迁移条件：

- `PAGE_READ → MAC_COMPUTE`：输入和权重页就绪；
- `MAC_COMPUTE → ACCUMULATE`：当前页 256 个乘积完成；
- `ACCUMULATE → NEXT_PAGE`：若还有输入页；
- `NEXT_PAGE → PAGE_READ`：页计数器增加；
- `ACCUMULATE → BIAS_QUANTIZE`：所有页完成；
- `ACTIVATE → MASK_WRITE`：激活完成；
- `MASK_WRITE → NEXT_GROUP`：当前组写回完成；
- `NEXT_GROUP → GROUP_START`：还有输出组；
- `NEXT_GROUP → SOFTMAX_REDUCE`：最后一组完成且本层为 softmax；
- `SOFTMAX_REDUCE → NEXT_LAYER`：归一化结果写回；
- `NEXT_LAYER → LAYER_CONFIG`：还有层。

真实红石电路可能没有显式 FSM，而是由计时器、比较器和信号边沿隐式完成。因此该 FSM 是**行为等价模型**，不声称与作者状态编码相同。

---

## 8. 时序与性能模型

### 8.1 抽象周期

v0.1 不把“周期”直接换算成 Minecraft tick。建议先定义：

\[
C_{\text{page}}
=
C_{\text{input load}}
+
C_{\text{weight load}}
+
C_{\text{MAC}}
\]

每组：

\[
C_{\text{group}}
=
P C_{\text{page}}
+
C_{\text{bias}}
+
C_{\text{activate}}
+
C_{\text{write}}
+
C_{\text{group overhead}}
\]

每层：

\[
C_l
=
G_lC_{\text{group}}
+
C_{\text{softmax}}
+
C_{\text{layer overhead}}
\]

若组间存在固定计时器，可增加：

\[
C_{\text{inter-group}}
\]

论文中的“组计时器”可能对应这个间隔，但具体是等待、脉冲整形还是流水线停顿，需要波形确认。

### 8.2 吞吐统计

每个批次的理论乘法数固定为 256：

\[
\text{MACs per batch}=256
\]

满配三层：

\[
3072\text{ batches}\times256=786432\text{ MACs}
\]

仿真应输出：

- 每层批次、页数、组数；
- 输入/权重/偏置/输出 RAM 访问次数；
- 抽象周期数；
- 平均 MAC/cycle；
- 激活、softmax、写回和组间隔占比；
- 最大累加值、溢出次数和分母异常次数。

这些数字只能用于架构比较，不能作为真实红石性能，直到用 MCHPRS 或服务器 tick 日志校准。

---

## 9. 架构仿真输出

每次运行至少保存：

```json
{
  "config": {},
  "layers": [
    {
      "name": "layer0",
      "in_dim": 512,
      "out_dim": 512,
      "groups": 64,
      "pages": 16,
      "batches": 1024,
      "multiplications": 262144,
      "cycles": 0,
      "max_acc_abs": 0,
      "overflow_count": 0,
      "denom_guard_count": 0
    }
  ],
  "outputs": [],
  "trace": []
}
```

可选逐批 trace：

```json
{
  "layer": 0,
  "group": 0,
  "page": 0,
  "input_start": 0,
  "weight_base": 0,
  "x": [0, 1, "..."],
  "weight_page": ["..."],
  "acc": ["..."],
  "output": ["..."],
  "cycles": 0
}
```

大网络不建议默认保存全部中间张量；应使用 `trace_level=off|summary|batch|lane`。

---

## 10. 验证测试计划

### 10.1 结构测试

1. 满配 `512→512→512→512`：`3072 batches`、`786432 MACs`；
2. 参数总数：`787968`；
3. 尾组掩码：
   - `10` 输出：`8+2`；
   - `3` 输出：`3`；
   - `2` 输出：`2`；
4. 数字任务输出组：20；
5. 围棋玩家输出组：139；
6. 围棋裁判填充宽度 `168/168/81` 输出组：53；
7. 流体 `176→256→96` 的简单输出组为 44；表 4 的 53 需要额外 pass/反馈口径解释。

### 10.2 数值测试

1. **单输入 one-hot**：验证权重列、偏置和输出地址；
2. **页边界**：输入维度 32、33、64、65，验证跨页累加；
3. **全 1 输入**：验证每行求和；
4. **符号测试**：正负 int8 混合，验证有符号乘法；
5. **最大累加**：`127×127×32` 与 `-128×-128×32`；
6. **溢出策略**：饱和、回绕、报错三种模式分别断言；
7. **舍入测试**：正数、负数、半值、移位后截断；
8. **softmax 平移**：随机大 logit 下 argmax 不变；
9. **softmax 归一化**：输出和为 1，且与全局计算一致；
10. **尾组清零**：`10` 输出后，第 10–15 lane 为确定零值；
11. **乒乓测试**：两层后输入/输出 bank 正确交换；
12. **反馈测试**：递归输出在下一时间步进入输入 RAM；
13. **PRAC 测试**：已知 \(C,A,B\) 下输出与公式一致；
14. **分母保护**：接近零的分母触发计数或错误；
15. **多网络偏移**：玩家/裁判网络使用不同权重区，切换后不串地址。

### 10.3 与硬件波形对齐

获得 MCHPRS 工程或 tick 日志后，应增加：

- 每个 group/page 的起始 tick；
- 权重地址、输入地址和输出地址；
- 累加器在每页后的快照；
- 偏置、缩放、激活、写回的完成时间；
- 组计时器实际间隔；
- RAM bank 切换时刻；
- 溢出、复位、时钟边沿和异常脉冲。

对齐时先比较一个最小网络，例如 `4→8→4` 或 `8→8→8`，再扩大到真实任务。

---

## 11. 尚未确定、必须向作者确认的问题

1. 累加器实际位宽、溢出和舍入规则；
2. 权重、偏置、输入、输出的量化 scale 和 Q 格式；
3. 权重 ROM 是逐字节、逐页还是打包字访问；
4. 每页是否需要多个加载周期，256 个乘法器是否真的同时工作；
5. 组计时器的具体周期和作用；
6. PRAC 分段数、项数、系数位宽、分母范围和定点除法实现；
7. softmax 是全局归约、在线归约还是分段近似；
8. 尾组无效 lane 是清零、保留还是不写；
9. 两个 RAM bank 的容量、位宽和切换条件；
10. 流体表 4 的 `groups/pass=53` 统计口径；
11. 多网络切换是否保存中间状态，以及切换耗时；
12. 真实红石 tick、MCHPRS tick 和服务器 tick 是否一致。

---

## 12. 推荐的仿真目录

```text
t_ran_arch/
├── T-RAN_模块级规格书_v0.1.md
├── t_ran_sim.py          # 功能级参考模型与自测
├── configs/
│   ├── full_512.json
│   ├── digit.json
│   ├── go_player.json
│   └── go_referee.json
├── tests/
│   └── test_t_ran.py
└── outputs/
    └── .gitkeep
```

v0.1 已交付单文件 `t_ran_sim.py` 和 `README.md`，不依赖第三方包；后续若加入训练权重加载、波形比较和图表，再拆分为 `memory.py`、`mac.py`、`activations.py`、`scheduler.py`、`trace.py`。

当前自测已通过：

```text
all self-tests passed
```

覆盖满配调度、尾组掩码、one-hot 地址、跨页累加、全局 softmax、RAM 乒乓、累加器溢出和 PRAC 分母保护。`demo_output.json` 是最小两层网络的示例输出，仅用于验证数据流，不代表真实模型精度。

---

## 13. 下一步校准顺序

1. 用一个已知权重的 `8→8→8` 最小网络锁定输入/权重/偏置地址和页边界。
2. 从作者视频、MCHPRS 存档或波形中确认累加器位宽、移位、舍入和溢出策略。
3. 加入 PRAC 系数表和分段边界，比较定点误差与软件参考。
4. 对 softmax 增加整数指数、查表、除法和归约顺序测试。
5. 用真实 tick 日志校准 `page_load`、`MAC`、`group_overhead`、激活和写回周期。
6. 最后再接入真实任务权重、数据集和外设；在没有权重和输入时，不把架构计数当作任务准确率证据。
