# T-RAN 主机输出环形缓冲与慢消费者恢复 v1.2.2

## 1. 本版范围

v1.2.2 是 v1.2.1 传输无关 C99 驱动的**主机软件队列扩展**，不修改 RTL，也不声称完成真实 DMA、Linux 驱动或板级验证。

新增内容：

- `t_ran_ring_t`：固定容量、单生产者/单消费者的字节环；
- `t_ran_ring_push()` / `t_ran_ring_pop()`：单字节入队、出队；
- `t_ran_ring_pop_buf()`：批量弹出，并处理环回绕；
- `t_ran_drain_output_to_ring()`：把 `recv_output()` 输出字节写入环；
- 环满时返回 `T_RAN_E_OVERFLOW`，保留已接收计数，消费者弹出后可从同一位置续传；
- 单元测试覆盖环回绕、批量消费、满环拒绝、空环拒绝和 4 字节环/2 字节慢消费者分块。

## 2. 为什么需要这一层

当前功能 RTL 的输出侧是 valid/ready 字节流，没有内部 FIFO。若主机同步调用 `t_ran_drain_output()`，它必须持续接收直到预期长度；真实系统中输出可能由 DMA、中断线程或独立消费者处理，单线程同步排空不足以表达“生产者先入队、消费者稍后取走”的状态。

v1.2.2 把这个软件边界显式化：

```text
T-RAN output stream
        │ recv_output()
        ▼
t_ran_drain_output_to_ring()
        │ push
        ▼
t_ran_ring_t（固定容量 SPSC 字节队列）
        │ pop_buf()
        ▼
应用缓冲区 / DMA 完成回调 / 网络或文件写入
```

当环满时，驱动不会在没有保存位置的情况下继续读取硬件字节。它返回：

```c
T_RAN_E_OVERFLOW
```

并通过 `received` 累计值说明已经从输出流接收了多少字节。消费者弹出数据后，再次调用同一个函数即可继续；这避免了“环满后从当前字节重新开始”导致的重复或丢失。

## 3. 典型用法

```c
uint8_t ring_storage[256];
uint8_t output[16];
t_ran_ring_t ring;
size_t received = 0;
size_t consumed = 0;

t_ran_ring_init(&ring, ring_storage, sizeof(ring_storage));

while (received < expected_len) {
    int rc = t_ran_drain_output_to_ring(
        &dev, &ring, expected_len, &received, 1000);

    if (rc == T_RAN_E_OVERFLOW) {
        consumed += t_ran_ring_pop_buf(
            &ring, output + consumed, t_ran_ring_used(&ring));
        continue;
    }
    if (rc != T_RAN_OK) {
        return rc;
    }
}

consumed += t_ran_ring_pop_buf(
    &ring, output + consumed, t_ran_ring_used(&ring));
```

`received` 是跨多次调用的输入/输出累计值；首次调用前必须初始化为 0。`consumed` 由应用维护，用于把弹出的字节放到最终连续输出缓冲区。

## 4. 测试结果

在 Linux 云主机使用 GCC 11.4.0、C11、`-Wall -Wextra -Werror` 编译并运行：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
ALL_C_DRIVER_CHECKS_PASS
```

机器可读证据：`results/c_driver_results.json`。

测试包含：

1. 真实生成向量 `bias1=56`、`bias2=32`、`w2=1024`、输出 `16` 字节；
2. 错误 CRC 恢复、模型加载、poll/IRQ 完成路径；
3. 字节环 push/pop、满环、空环、head/tail 回绕和批量弹出；
4. 容量 4 的环在消费者每次只取 2 字节时反复进入 `T_RAN_E_OVERFLOW`，最终重组出完整 16 字节。

本次只修改 C 驱动、测试、runner 和文档；未修改 Verilog，因此 RTL 功能结果仍沿用 v1.2/v1.2.1 的回归证据。云主机当前没有 Icarus Verilog，未在该环境重跑 RTL 全量回归。

## 5. 明确边界

`t_ran_ring_t` 是**主机软件字节队列**，不是硬件 DMA 描述符环。它不包含：

- DMA 描述符所有权、完成位、中断聚合或描述符链式/scatter-gather；
- 物理地址映射、cache clean/invalidate/flush；
- 缓冲区对齐、内存屏障或 DMA 一致性；
- AXI-Stream 到内存的硬件流式传输；
- Linux 字符设备、UIO、IRQ fd、epoll 或真实板级中断；
- 真实输出反压时序、总线延迟、带宽或 DDR 行为。

因此，`C_RING_TEST_PASS` 只证明 C 队列和慢消费者恢复状态机在进程内 mock 下通过。它不能表述为 DMA 驱动、FPGA 上板、AXI-Stream 后端或真实硬件输出缓冲已完成。

## 6. 下一阶段入口

v1.2.3 建议做以下之一：

1. **VPI/进程传输后端**：让 C 驱动通过 VPI、socket 或文件管道连接 Icarus 仿真器，验证真实 `valid/ready` 输出字节流与主机环的协同；
2. **DMA 描述符模型**：在主机侧增加描述符环、buffer ownership、完成索引和 scatter-gather 数据结构，并用模拟 DMA 生产者/消费者验证；
3. **Linux/UIO 最小后端**：在有对应板级或虚拟设备环境时实现寄存器映射、IRQ fd 和输出接收线程。

在没有真实总线和硬件 DMA 模型前，不建议把软件环直接命名为“DMA ring”或宣称已完成 DMA 闭环。
