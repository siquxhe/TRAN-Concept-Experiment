# T-RAN 主机 DMA 描述符模型 v1.2.3

## 1. 本版范围

v1.2.3 在 v1.2.2 主机软件字节环之外，增加一个可独立测试的**描述符环形队列模型**：

- 主机提交描述符；
- 模拟 DMA 引擎从字节源读取数据并写入描述符缓冲区；
- DMA 完成后设置完成状态和可选中断位；
- 主机按完成顺序检查并回收描述符；
- 描述符环满时拒绝继续提交；
- 字节源超时时保留当前描述符偏移，恢复后继续传输。

本版不修改 Verilog，不连接真实 AXI-Stream、DMA 控制器、Linux DMA API、scatter-gather、cache 维护或中断控制器。

## 2. 与 v1.2.2 字节环的区别

v1.2.2 的 `t_ran_ring_t` 是连续字节队列，解决“生产者先入队、消费者慢取”的软件缓冲问题。

v1.2.3 的 `t_ran_dma_ring_t` 是描述符队列，每个描述符对应一个缓冲区、长度、传输进度、状态、控制位和所有权：

```text
主机提交描述符
      │
      ▼
t_ran_dma_ring_t（tail/head/reclaim）
      │
      ▼
模拟 DMA 引擎逐字节搬运
      │
      ▼
描述符 DONE + 可选 IRQ 状态
      │
      ▼
主机 peek 完成描述符、检查数据、reclaim
```

真实硬件中，DMA 引擎通常直接从 AXI-Stream 或其他硬件源取数，并通过描述符完成位、中断和缓冲区所有权与主机同步。当前测试中的字节源回调只是仿真 BFM，不代表 CPU 逐字节执行真实 DMA。

## 3. 描述符状态

每个描述符包含：

| 字段 | 含义 |
|---|---|
| `dma_address` | 仿真中保存主机缓冲区地址；真实驱动应替换为设备可见总线地址或 DMA 地址 |
| `host_buffer` | 主机测试使用的缓冲区指针；真实 DMA 驱动中需另行维护映射和 cache 一致性 |
| `capacity` | 缓冲区容量 |
| `length` | 本次请求传输长度 |
| `transferred` | 已传输字节数 |
| `status` | `DONE`、`ERROR` 等状态位 |
| `control` | 中断使能等控制位 |
| `owner` | 主机或 DMA 所有权 |

环使用三个索引：

- `tail`：主机下一个提交位置；
- `head`：模拟 DMA 下一个处理位置；
- `reclaim`：主机下一个可回收位置。

`pending` 表示尚未回收的描述符，`completed` 表示其中已由 DMA 完成、等待主机回收的数量。

## 4. 测试覆盖

新增 `drivers/c/test_t_ran_dma.c`，覆盖：

1. 容量 4 的描述符环提交、满环拒绝和完成顺序；
2. 4 个描述符分别接收 4 字节，最终重组为完整 16 字节；
3. 主机逐描述符 peek、检查 `transferred/status/owner` 并回收；
4. 容量 2 的环连续处理 4 个批次，验证 tail/head/reclaim 回绕；
5. 两个描述符完成但主机未回收时，第三个提交返回 `T_RAN_DMA_E_FULL`；回收一个描述符后可以继续提交；
6. 字节源在第 3 个字节超时，当前描述符保留 `transferred=2`；源恢复后从同一偏移完成。

实际输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
ALL_C_DRIVER_CHECKS_PASS
```

机器可读证据：`results/c_driver_results.json`。

## 5. 环境与复现

本版在 Linux 云主机使用 GCC 11.4.0、C11、`-Wall -Wextra -Werror` 运行：

```bash
cd rtl_v1.0
python3 scripts/run_c_driver.py
```

也可以分别编译：

```bash
gcc -std=c11 -Wall -Wextra -Werror -I drivers/c \
  drivers/c/t_ran_driver.c drivers/c/t_ran_ring.c \
  drivers/c/test_t_ran_driver.c -o results/c_driver_test

gcc -std=c11 -Wall -Wextra -Werror -I drivers/c \
  drivers/c/t_ran_dma.c drivers/c/test_t_ran_dma.c \
  -o results/c_dma_test
```

本轮未修改 Verilog。云主机没有 Icarus Verilog，因此没有在该环境重跑 RTL 全量回归；RTL 功能证据仍沿用 v1.2/v1.2.1。

## 6. 明确边界

当前模型不是：

- 真实 DMA 控制器或 AXI-Stream 硬件接口；
- scatter-gather 描述符链表；
- 硬件描述符格式、地址翻译、IOMMU 或物理地址映射；
- cache clean/invalidate/flush 与 DMA 一致性实现；
- Linux `dma_map_single`、`dma_alloc_coherent`、中断线程或 UIO 驱动；
- 真实中断延迟、完成合并、超时、错误恢复或总线带宽模型。

因此，`C_DMA_TEST_PASS` 只证明主机侧描述符所有权、完成/回收顺序、回绕、背压和模拟源超时恢复状态机通过。

## 7. 下一阶段入口

v1.2.4 可选择：

1. **VPI/进程传输后端**：让 C 驱动和 DMA 模型连接真实 Icarus 仿真输出流，验证 RTL valid/ready 与主机队列的端到端协同；
2. **scatter-gather 描述符链**：在当前连续描述符模型上增加 `next`、缓冲区长度和链式完成；
3. **Linux/UIO 最小后端**：在具备目标设备或虚拟设备环境时接入寄存器、IRQ fd、DMA 映射和真实完成中断。

在没有真实总线和硬件 DMA 模型前，不应把该软件描述符环表述为“已完成 DMA 驱动”。
