# T-RAN C99 主机驱动 v1.2.2

这是传输无关的最小主机驱动。它通过 `t_ran_ops_t` 接入 mock、VPI、AXI-Lite、Linux 设备节点或其他后端；当前仓库只提供内存 mock 后端和真实生成向量测试。

## 文件

- `t_ran_driver.h`：寄存器、错误码、配置、加载、启动、排空、poll/IRQ 接口。
- `t_ran_driver.c`：CRC32、配置、分段加载、错误恢复、同步输出排空和状态等待。
- `t_ran_ring.h/.c`：主机端单生产者/单消费者字节环。
- `test_t_ran_driver.c`：使用 `generated/stream_multipage` 中真实生成向量的 C 测试。

## 编译运行

```bash
gcc -std=c11 -Wall -Wextra -Werror -I drivers/c \
    drivers/c/t_ran_driver.c drivers/c/t_ran_ring.c \
    drivers/c/test_t_ran_driver.c -o results/c_driver_test
./results/c_driver_test generated/stream_multipage
```

Windows 示例：

```powershell
gcc -std=c11 -Wall -Wextra -Werror -I drivers/c `
    drivers/c/t_ran_driver.c drivers/c/t_ran_ring.c `
    drivers/c/test_t_ran_driver.c -o results\c_driver_test.exe
.\results\c_driver_test.exe generated\stream_multipage
```

Python 自动构建并生成证据：

```bash
python3 scripts/run_c_driver.py
```

当前预期输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
```

## 输出环与慢消费者

v1.2.2 增加的是主机软件字节环，不是 DMA 描述符环。它用于验证：

- 生产者持续排空输出流；
- 消费者每次只取少量字节；
- 环满时返回 `T_RAN_E_OVERFLOW` 且不读取无处保存的流字节；
- 消费者弹出数据后，调用方使用同一个累计 `received` 从断点续传；
- head/tail 回绕和批量 `pop_buf()` 后，16 字节输出顺序不变。

```c
t_ran_ring_t ring;
uint8_t storage[64];
size_t received = 0;

t_ran_ring_init(&ring, storage, sizeof(storage));

while (received < expected_len) {
    int rc = t_ran_drain_output_to_ring(
        &dev, &ring, expected_len, &received, timeout_ms);
    if (rc == T_RAN_E_OVERFLOW) {
        uint8_t chunk[2];
        t_ran_ring_pop_buf(&ring, chunk, sizeof(chunk));
        // 消费者处理 chunk；随后继续同一个 received。
    } else if (rc != T_RAN_OK) {
        // 处理超时、硬件错误或传输错误。
    }
}
```

`received` 是调用方跨多次 drain 保存的累计已从硬件输出流接收字节数。环满时函数在调用后端 `recv_output()` 之前返回，因此不会丢失尚未进入环的字节。

## 明确边界

- 不实现真实 DMA、scatter-gather、描述符所有权、cache 维护或中断聚合。
- 不实现 Linux `UIO`、`/dev` 字符设备、`epoll`、VPI 或 AXI 后端。
- `wait_irq()` 只是可选后端回调；没有真实 IRQ fd、设备树或驱动模块。
- mock 后端不模拟 AXI 时序、总线错误、DMA 带宽或真实中断延迟。
- 该测试证明的是主机事务状态机和软件字节环，不是板级驱动或真实硬件数据通路。
