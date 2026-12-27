# T-RAN C 主机驱动与传输抽象 v1.2.1

日期：2026-12-27  
适用 RTL：v1.2，版本寄存器 `0x00010200`

> 本阶段新增的是**传输无关 C99 主机驱动和主机侧 mock 单元测试**。它不是 Linux 字符设备驱动、AXI-Lite/AXI-Stream 驱动、DMA 驱动、VPI 实时后端或 FPGA 板级验证。

## 1. 为什么先做 C 驱动

v1.2 已经在 Verilog BFM 中验证了寄存器事务、CRC、加载会话、轮询和 IRQ，但 Python 库只生成事务计划，不能作为嵌入式主机软件直接调用。v1.2.1 把同一套主机策略沉淀为 C API，使后续接入真实总线时只需要替换后端操作，而不必重写加载顺序、CRC、错误恢复和完成等待逻辑。

## 2. 交付内容

- `drivers/c/t_ran_driver.h`：寄存器、错误码、配置结构、后端接口和 API。
- `drivers/c/t_ran_driver.c`：
  - 寄存器读写；
  - CRC32；
  - bias1/bias2/W2 arm、字节写入和会话 ready/error 等待；
  - 模型批量加载；
  - 维度、量化和 bias offset 配置；
  - 启动、输出排空、轮询完成、IRQ 完成；
  - 错误码到驱动状态的映射；
  - 错误清除、IRQ 使能/W1C 和软复位。
- `drivers/c/test_t_ran_driver.c`：使用实际 `bias1.hex`、`bias2.hex`、`w2.hex`、`expected.hex` 的 mock 后端测试。
- `scripts/run_c_driver.py`：编译、运行并写 JSON 证据。
- `drivers/c/README.md`：后端接入说明和典型调用顺序。

## 3. 后端抽象

```c
typedef struct {
    void *ctx;
    int (*read32)(void *ctx, uint32_t addr, uint32_t *value);
    int (*write32)(void *ctx, uint32_t addr, uint32_t value);
    int (*write_load_byte)(void *ctx, uint8_t target,
                           uint32_t offset, uint8_t data);
    int (*recv_output)(void *ctx, uint8_t *data, uint32_t timeout_ms);
    int (*wait_irq)(void *ctx, uint32_t timeout_ms);
} t_ran_ops_t;
```

真实 AXI-Lite 后端可以把 `read32/write32` 映射到内存映射寄存器；加载字节可映射到独立加载窗口或按 target 编码的字节地址；输出可由 AXI-Stream/DMA 环形缓冲区实现；`wait_irq` 可阻塞在 IRQ fd、epoll 或中断等待接口上。

当前测试后端是进程内 mock。它模拟：

- 加载长度、CRC、连续地址和会话状态；
- 全局错误码 `9`；
- IRQ 状态位和 W1C；
- 启动、输出字节流和完成状态；
- 轮询与 IRQ 两条等待路径。

## 4. 测试结果

命令：

```powershell
cd rtl_v1.0
python scripts\run_c_driver.py
```

结果：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_DRIVER_TEST_PASS

ALL_C_DRIVER_CHECKS_PASS
```

测试覆盖：

1. 错误期望 CRC 下，`t_ran_load_bytes()` 返回 `T_RAN_E_CRC`；
2. 错误码寄存器为 `9`；
3. 清错误、清 IRQ 后重新加载成功；
4. bias1、bias2、W2 均进入 ready；
5. 配置和启动序列；
6. 16 字节输出排空和逐字节比较；
7. poll 完成路径；
8. IRQ 完成路径。

编译参数为：

```text
gcc -std=c11 -Wall -Wextra -Werror
```

结果 JSON：[`results/c_driver_results.json`](results/c_driver_results.json)。

## 5. 与真实输出流的关系

当前 RTL 输出口是 valid/ready 字节流，没有额外的输出 FIFO 或 DMA 描述符。若主机在启动后只等待 `done` 而不持续接收输出，输出反压可能使完成条件无法满足。

因此生产系统应采用以下任一方式：

- DMA/AXI-Stream 持续把输出写入环形缓冲区；
- 独立输出线程在计算期间排空；
- 或在真实硬件中增加输出 FIFO、输出 DMA 和完成描述符。

`t_ran_drain_output()` 是同步阻塞排空接口，适合 mock、阻塞流后端或已经由 DMA 预取到缓冲区的场景；它不能替代真实 DMA 或并发接收线程。

## 6. 错误恢复语义

CRC、地址、长度、abort、bias/W 未就绪等错误由驱动映射为明确返回码。驱动不会自动重试，因为上层需要区分：

- 模型文件损坏；
- 地址映射或传输错误；
- 长度/版本不匹配；
- 硬件临时错误；
- 主机超时。

恢复流程是：

```c
t_ran_clear_error(&dev);
t_ran_clear_irq(&dev, T_RAN_IRQ_ALL);
t_ran_load_model(...);
```

加载会话的 sticky error 必须通过重新 arm 清除；仅清全局错误不会让旧会话自动恢复。

## 7. 仍未完成

v1.2.1 不包含：

- Linux 字符设备、`/dev/mem`、UIO 或中断 fd 的真实实现；
- AXI-Lite/AXI-Stream 协议 BFM 或 FPGA 板级验证；
- DMA 描述符、scatter-gather、缓冲区地址和完成队列；
- 输出环形缓冲区、并发接收线程和零拷贝；
- 真实超时、总线错误、复位时序、电源管理和长期稳定性测试；
- C 驱动与 Icarus/VPI 的实时协同。

因此，本阶段的准确定位是：**C 主机驱动的可编译状态机、事务契约和 mock 回归已完成；真实板级传输与 DMA 仍属于后续 v1.2.2/板级集成阶段。**
