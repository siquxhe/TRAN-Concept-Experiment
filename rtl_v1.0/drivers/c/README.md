# T-RAN C 主机驱动 v1.2.5

这是与 T-RAN RTL v1.2 寄存器/加载/输出契约对应的**传输无关 C99 驱动**。它只依赖一组后端函数，不绑定具体总线、操作系统、VPI 或 DMA。

v1.2.2 增加主机侧单生产者/单消费者字节环，以及“输出流排空到环、环满后由消费者弹出并续传”的慢消费者恢复测试。

v1.2.3 增加主机侧 DMA 描述符环模型、描述符所有权/完成回收、环满背压和模拟字节源超时恢复测试。

v1.2.4 增加软件 scatter-gather 描述符链、非连续缓冲区、链回绕、提交前校验、跨段超时续传和段错误停止测试。它不是真实硬件 SG DMA 控制器或 Linux DMA 驱动。

v1.2.5 增加源错误或主机 abort 后的软件链恢复流程：按序回收完成/错误段、取消未启动段、根据失败段已传输前缀构造剩余重试链，并验证非法恢复状态不会产生半恢复。它不是真实硬件 DMA abort/reset 或 Linux DMA 错误恢复驱动。

## 文件

- `t_ran_driver.h`：寄存器、错误码、配置结构、后端接口和驱动 API。
- `t_ran_driver.c`：CRC32、加载会话、配置、启动、输出排空、轮询、IRQ 等待和输出到字节环。
- `t_ran_ring.h` / `t_ran_ring.c`：固定容量 SPSC 字节环、回绕和批量弹出。
- `t_ran_dma.h` / `t_ran_dma.c`：DMA 描述符环、所有权、完成回收、模拟 DMA 引擎和软件 SG 链。
- `test_t_ran_driver.c`：使用确定性内存模型、模拟输出流、字节环和慢消费者场景的主机侧单元测试。
- `test_t_ran_dma.c`：描述符回绕、满环、回收、背压和超时续传测试。
- `test_t_ran_sg.c`：非连续缓冲区、链回绕、提交校验、跨段超时和段错误停止测试。
- `test_t_ran_recovery.c`：源错误、部分传输 abort、剩余段重试和非法恢复状态测试。

## 编译测试

```powershell
cd rtl_v1.0
python scripts\run_c_driver.py
```

也可以直接编译：

```powershell
gcc -std=c11 -Wall -Wextra -Werror -Idrivers/c `
  drivers/c/t_ran_driver.c `
  drivers/c/t_ran_ring.c `
  drivers/c/test_t_ran_driver.c `
  -o results/c_driver_test.exe

.\results\c_driver_test.exe generated/stream_multipage

gcc -std=c11 -Wall -Wextra -Werror -Idrivers/c `
  drivers/c/t_ran_dma.c `
  drivers/c/test_t_ran_dma.c `
  -o results/c_dma_test.exe

.\results\c_dma_test.exe

gcc -std=c11 -Wall -Wextra -Werror -Idrivers/c `
  drivers/c/t_ran_dma.c `
  drivers/c/test_t_ran_sg.c `
  -o results/c_sg_test.exe

.\results\c_sg_test.exe

gcc -std=c11 -Wall -Wextra -Werror -Idrivers/c `
  drivers/c/t_ran_dma.c `
  drivers/c/test_t_ran_recovery.c `
  -o results/c_recovery_test.exe

.\results\c_recovery_test.exe
```

预期输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
C_SG_TEST_PASS segments=3 bytes=9
C_RECOVERY_TEST_PASS source_error=1 partial_abort=1 remainder=1
ALL_C_DRIVER_CHECKS_PASS
```

## 后端接口

```c
typedef struct {
    void *ctx;
    int (*read32)(void *ctx, uint32_t addr, uint32_t *value);
    int (*write32)(void *ctx, uint32_t addr, uint32_t value);
    int (*write_load_byte)(void *ctx, uint8_t target,
                           uint32_t offset, uint8_t data);
    int (*recv_output)(void *ctx, uint8_t *data, uint32_t timeout_ms);
    int (*wait_irq)(void *ctx, uint32_t timeout_ms); /* 可选 */
} t_ran_ops_t;
```

- `read32/write32` 对应寄存器总线。
- `write_load_byte` 对应 bias1/bias2/W2 字节加载口；`offset` 是会话检查使用的绝对字节地址，bias 为 `bias_offset + local_offset`，W2 从 0 开始。
- `recv_output` 对应最终 valid/ready 输出流。
- `wait_irq` 可选；未提供时，`t_ran_wait_done_irq()` 返回 `T_RAN_E_UNSUPPORTED`，轮询路径仍可使用。

## 典型调用顺序

```c
t_ran_t dev;
t_ran_config_t cfg = {
    .in1 = 40, .out1 = 40, .in2 = 40, .out2 = 16,
    .scale1 = 128, .shift1 = 0, .zero_point1 = 8,
    .scale2 = 8, .shift2 = 0, .zero_point2 = 8,
    .bias_offset = 64
};

t_ran_init(&dev, &ops);
t_ran_set_irq_enable(&dev, T_RAN_IRQ_ALL);
t_ran_configure(&dev, &cfg);
t_ran_load_model(&dev, bias1, bias1_len,
                 bias2, bias2_len, w2, w2_len, 64);
t_ran_start(&dev);

/* 实际系统应由 DMA/输出线程持续排空，避免输出反压导致完成无法发生。 */
t_ran_drain_output(&dev, output, expected_len, 1000);
t_ran_wait_done_poll(&dev, 1000000);
```

IRQ 路径把最后一步替换为：

```c
t_ran_wait_done_irq(&dev, 1000);
```

## 输出字节环与慢消费者

当输出由 DMA、中断线程或独立消费者处理时，可先把硬件字节流写入固定容量环。环满时 `t_ran_drain_output_to_ring()` 返回 `T_RAN_E_OVERFLOW`，但不会额外读取一个无法保存的字节；消费者弹出数据后，用同一个 `received` 累计值继续调用即可。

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

这里的环是**主机软件队列模型**，不是硬件 DMA 描述符环：它没有描述符所有权、cache flush/invalidate、scatter-gather、传输完成中断或 DMA 地址翻译。真实 DMA 后端仍需单独实现并验证。

## DMA 描述符模型

v1.2.3 另提供 `t_ran_dma_ring_t` 和模拟 DMA 引擎。主机提交的每个描述符包含缓冲区、容量、请求长度、已传输长度、状态、控制位、所有权和仿真地址；DMA 完成后，主机必须按完成顺序 peek 并 reclaim。

```c
t_ran_dma_desc_t descriptors[4];
uint8_t buffers[4][4];
t_ran_dma_ring_t ring;
t_ran_dma_engine_t engine;

t_ran_dma_ring_init(&ring, descriptors, 4);
t_ran_dma_engine_init(&engine, &ring, byte_source, &source);

for (int i = 0; i < 4; ++i) {
    t_ran_dma_ring_submit(
        &ring, buffers[i], sizeof(buffers[i]), 4,
        T_RAN_DMA_CTRL_IRQ);
}

size_t copied = 0;
t_ran_dma_engine_run(&engine, 16, &copied);

t_ran_dma_desc_t *desc = NULL;
while (t_ran_dma_ring_peek_completed(&ring, &desc) == T_RAN_DMA_OK) {
    /* 检查 desc->transferred 和缓冲区；随后回收描述符。 */
    t_ran_dma_ring_reclaim(&ring);
}
```

描述符环满时提交返回 `T_RAN_DMA_E_FULL`；主机回收已完成描述符后才能继续提交。字节源超时时，引擎保留当前描述符的 `transferred` 偏移，源恢复后继续传输。

该模型仍不是真实 DMA：没有硬件描述符格式、IOMMU/地址翻译、cache 维护、DMA 一致性、真实中断聚合或 Linux DMA API。

## 软件 scatter-gather 链

v1.2.4 提供 `t_ran_dma_sg_entry_t` 和 `t_ran_dma_ring_submit_chain()`。一次提交可以包含多个不连续缓冲区；描述符之间用软件 `next` 索引连接，最后一段为 `T_RAN_DMA_CHAIN_END`。

```c
uint8_t segment0[2];
uint8_t segment1[4];
uint8_t segment2[3];
t_ran_dma_sg_entry_t entries[3] = {
    { segment0, sizeof(segment0), sizeof(segment0) },
    { segment1, sizeof(segment1), sizeof(segment1) },
    { segment2, sizeof(segment2), sizeof(segment2) }
};

t_ran_dma_ring_submit_chain(
    &ring, entries, 3, T_RAN_DMA_CTRL_IRQ);
```

提交前会校验所有段和环容量，失败时不修改描述符。当前模型把 `T_RAN_DMA_CTRL_IRQ` 只放在最后一段；这是简化的链完成策略，不代表真实硬件的中断合并或每段中断行为。

源超时会保留当前段的 `transferred`；源错误会把当前段标记为 `ERROR` 并停止模拟引擎，后续段保持未传输。错误后的 abort/reset/重提交策略由 v1.2.5 的软件恢复协调器处理。

该 SG 链不是硬件 scatter-gather：`next` 是软件环索引而非硬件链表地址，也没有 IOMMU、物理地址映射、cache 维护、`dma_map_sg()`、硬件描述符预取或真实 DMA 中断。

## 链错误后的软件恢复

v1.2.5 提供 `t_ran_dma_recover_failed_chain()`。它要求模拟引擎已经进入错误状态，并按以下顺序工作：

1. 扫描已完成描述符，定位唯一错误段及其 `transferred`；
2. 按完成顺序回收所有 `DONE/ERROR` 描述符；
3. 取消尚未启动的后续段；
4. 从失败段的已传输偏移构造剩余 SG 数组；
5. 清除模拟引擎错误状态，由上层提交重试链。

```c
t_ran_dma_sg_entry_t retry[3];
t_ran_dma_recovery_info_t info;

int rc = t_ran_dma_recover_failed_chain(
    &ring, &engine, entries, 3,
    retry, 3, &info);

if (rc == T_RAN_DMA_OK) {
    t_ran_dma_ring_submit_chain(
        &ring, retry, info.retry_segments,
        T_RAN_DMA_CTRL_IRQ);
}
```

如果失败段是在部分传输后由主机中止，应先调用 `t_ran_dma_engine_abort_current()`，再执行恢复。若失败段的 `transferred` 已等于请求长度，重试构造会跳过该段。

该流程只演示主机软件的重试策略。真实硬件仍需处理在途 DMA burst、总线错误、不可恢复错误、硬件 reset、cache 一致性、描述符所有权、重试次数上限和中断聚合；不能把它视为真实 DMA abort/reset 驱动。

## 错误恢复

CRC、地址、长度或 abort 错误会进入会话错误和全局错误保持。主机需要：

1. 读取 `T_RAN_REG_ERROR_CODE`；
2. 调用 `t_ran_clear_error()`；
3. 清除对应 IRQ 状态；
4. 重新 `t_ran_load_bytes()` 或 `t_ran_load_model()`。

驱动不会自动在 CRC 失败后重试，因为错误可能来自模型文件、地址映射或传输层；自动重试策略应由上层决定。

## 尚未提供的真实后端

当前测试后端是内存 mock，不是板级驱动。接入真实系统时仍需实现：

- AXI-Lite/APB/UBB 等寄存器传输；
- bias/W 加载窗口或独立字节端口；
- AXI-Stream/DMA 输出接收、真实硬件描述符格式和硬件 scatter-gather；v1.2.2 的 `t_ran_ring_t` 是软件字节队列，v1.2.3 的 `t_ran_dma_ring_t` 是模拟描述符状态机，v1.2.4 的链是软件 SG 索引模型，v1.2.5 的恢复是软件重试策略，均不是真实 DMA 控制器、硬件 SG 引擎或硬件 abort/reset；
- IRQ fd/epoll、中断控制器或 UIO 映射；
- 超时、总线错误、硬件 DMA abort/reset、不可恢复错误分类、重试预算和电源管理；
- 针对真实传输的 VPI、FPGA 或板级测试。

因此，`C_DRIVER_TEST_PASS`、`C_DMA_TEST_PASS`、`C_SG_TEST_PASS` 和 `C_RECOVERY_TEST_PASS` 只证明 C 状态机、事务序列、软件链模型和软件恢复策略在主机 mock 下通过，不代表已经完成 Linux 驱动、AXI/硬件 DMA/SG、硬件错误恢复或上板验证。
