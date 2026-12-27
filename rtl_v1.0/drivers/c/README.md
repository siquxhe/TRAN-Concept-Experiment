# T-RAN C 主机驱动 v1.2.1

这是与 T-RAN RTL v1.2 寄存器/加载/输出契约对应的**传输无关 C99 驱动**。它只依赖一组后端函数，不绑定具体总线、操作系统、VPI 或 DMA。

## 文件

- `t_ran_driver.h`：寄存器、错误码、配置结构、后端接口和驱动 API。
- `t_ran_driver.c`：CRC32、加载会话、配置、启动、输出排空、轮询和 IRQ 等待状态机。
- `test_t_ran_driver.c`：使用确定性内存模型和模拟输出流的主机侧单元测试。

## 编译测试

```powershell
cd rtl_v1.0
python scripts\run_c_driver.py
```

也可以直接编译：

```powershell
gcc -std=c11 -Wall -Wextra -Werror -Idrivers/c `
  drivers/c/t_ran_driver.c `
  drivers/c/test_t_ran_driver.c `
  -o results/c_driver_test.exe

.\results\c_driver_test.exe generated/stream_multipage
```

预期输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_DRIVER_TEST_PASS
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
- AXI-Stream/DMA 输出接收和环形缓冲区；
- IRQ fd/epoll、中断控制器或 UIO 映射；
- 超时、总线错误、复位和电源管理；
- 针对真实传输的 VPI、FPGA 或板级测试。

因此，`C_DRIVER_TEST_PASS` 只证明 C 状态机和事务序列在主机 mock 下通过，不代表已经完成 Linux 驱动、AXI/DMA 或上板验证。
