# T-RAN RTL v1.0 功能仿真工程

这是 T-RAN 概念实验的 Icarus Verilog 功能级仿真工程，验证 `40→40→16` 量化 MLP 的参数加载、8 个 group 分时复用、Layer1 流式计算、bridge 缓冲、Layer2 输出、错误恢复和主机事务。

它不是作者原始红石实现，也不是 FPGA/ASIC 综合后的时序或面积结论。

## 目录

- `rtl/t_ran_v1_0.v`：顶层和分时调度、加载、CRC、错误/IRQ 状态。
- `rtl/t_ran_group_mlp.v`：单 group 量化 MAC 与定点激活。
- `rtl/t_ran_fp_scheduler.v`：128 周期组调度和 backpressure。
- `rtl/t_ran_output_fifo.v`：参数化流式输出字节 FIFO（v1.1）。
- `rtl/t_ran_fixed_storage.v`：同步读模型的固定延迟存储（v1.2）。
- `tb/tb_t_ran_v1_0.v`：加载、随机反压、错误注入/清除、IRQ/poll 和 CRC 测试。
- `tb/tb_t_ran_v1_1.v`：v1.1 专用错误清除、输出 FIFO、超时和随机测试台。
- `tb/tb_t_ran_v1_2.v`：v1.2 存储延迟、poll/IRQ、CRC 恢复和 C 驱动 mock 测试台。
- `scripts/run_v12_host.py`：v1.2 多场景仿真 runner。
- `scripts/run_c_driver.py`：C99 主机驱动和输出字节环编译/测试 runner。
- `scripts/run_v11_hardening.py`：v1.1 加固回归 runner。
- `scripts/run_release.py`：标准发布回归和 JSON/CSV 证据生成。
- `scripts/run_all.py`：构建、仿真、结果检查和 Yosys 粗综合入口。
- `drivers/c/`：传输无关 C99 主机驱动、软件字节环、mock 后端和测试。
- `generated/`：Python 生成的权重、输入、bridge 和 expected 输出。
- `results/`：仿真日志、JSON、CSV、综合日志和 C 驱动测试证据。

## 运行

需要 Icarus Verilog、Python 3。Yosys 可选，用于粗综合。

Windows PowerShell：

```powershell
cd rtl_v1.0
python scripts\run_release.py
python scripts\run_v11_hardening.py
python scripts\run_v12_host.py
python scripts\run_c_driver.py
```

Linux/macOS：

```bash
cd rtl_v1.0
python3 scripts/run_release.py
python3 scripts/run_v11_hardening.py
python3 scripts/run_v12_host.py
python3 scripts/run_c_driver.py
```

标准结果：

```text
RELEASE cycles=5378 in=2880 out=16 bridge=1152 stall=0/0
RESULT RELEASE_CLOSED_LOOP_PASS
```

v1.1 三个确定性种子均通过：

```text
V11_HARDENING seed=1 cycles=5460 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
V11_HARDENING seed=2 cycles=5520 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
V11_HARDENING seed=3 cycles=5476 ... cfg_reject=1 bias_reject=1 err_count=2 first=1 last=2
RESULT V11_HARDENING_PASS
ALL_V11_HARDENING_CHECKS_PASS
```

v1.2 覆盖存储延迟、CRC 恢复、poll、IRQ 和完成状态：

```text
V12_HOST mode=poll latency=3 cycles=5371 ... crc_err=1 irq_events=0 poll_events=1
V12_HOST mode=irq  latency=7 cycles=5375 ... crc_err=1 irq_events=1 poll_events=0
V12_HOST mode=poll latency=0 cycles=5368 ... crc_err=1 irq_events=0 poll_events=1
RESULT V12_HOST_PASS
ALL_V12_HOST_CHECKS_PASS
```

C 驱动与主机输出字节环测试：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
ALL_C_DRIVER_CHECKS_PASS
```

## 功能边界

- 权重、输入和输出由 `generate_vectors.py` 与 Python golden 模型生成，不是作者原始模型。
- 计算采用逐字节 W/X、8 位中间累加和保守饱和；Layer1 与 Layer2 均为量化 ReLU 风格近似，不声称与原作者激活实现逐位相同。
- v1.1 的 FIFO、超时、错误清除和随机反压用于功能验证；没有真实时钟域、复位树、时序约束或综合后时序报告。
- v1.2 的参数存储延迟是可配置功能模型，不代表真实 BRAM 延迟、DDR、DMA 或 AXI 带宽。
- C 驱动只通过 mock 传输和字节环验证事务逻辑；当前没有 VPI、AXI-Lite、AXI-Stream、DMA、scatter-gather、Linux/UIO 或真实 IRQ fd 后端。
- v1.2.2 输出环是主机软件 SPSC 字节队列，不是硬件 DMA descriptor ring。
- 本工程不能证明 FPGA/ASIC 时序、资源、功耗、真实红石 tick 或 PRAC 相对 CORDIC 的性能优势。

## 历史版本

- v0.1：固定向量、参数加载、逐层计算、CRC、错误注入和 16 字节输出比对。
- v1.0：标准回归、周期/字节/stall/错误/CRC 指标和 JSON/CSV 证据。
- v1.1：输出 FIFO、可清除错误状态、超时计数器、随机反压和多种子回归。
- v1.2：延迟存储模型、初始化/分段加载、CRC 恢复、poll/IRQ 主机路径和 C99 传输抽象。
- v1.2.1：C 主机驱动、mock 后端、模型加载/启动/排空/等待和真实生成向量测试。
- v1.2.2：主机 SPSC 输出字节环、慢消费者续传和环满错误语义。
