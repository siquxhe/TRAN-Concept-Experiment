# T-RAN 主机输出环形缓冲 v1.2.2 实验报告

## 1. 目标

v1.2.1 已验证同步排空、CRC 恢复、轮询和中断等待，但真实主机集成还需要处理“硬件持续输出、消费者暂时来不及取走”的情况。v1.2.2 先实现一个可独立测试的主机软件字节环，以及“环满后暂停读取、消费者取出后从同一累计位置续传”的状态机。

这一版本不声称已经实现 DMA、硬件 FIFO、scatter-gather 或 Linux 驱动。

## 2. 实现内容

新增：

- `drivers/c/t_ran_ring.h`
- `drivers/c/t_ran_ring.c`

字节环支持：

- 初始化、清空、容量/已用/空闲查询；
- 单字节 push/pop；
- 批量 pop；
- head/tail 回绕；
- 空环、满环和非法参数返回码。

`t_ran_drain_output_to_ring()` 接收调用方维护的 `received` 累计值：

1. 若环已满，在调用后端 `recv_output()` 前返回 `T_RAN_E_OVERFLOW`，避免读取一个无处保存的字节；
2. 后端返回一个输出字节后写入环；
3. 每成功接收一个字节，`received` 加一；
4. 消费者弹出并处理数据后，再次调用同一函数，从原累计位置继续。

## 3. 测试向量

测试分为两部分。

### 3.1 环原语

- 容量为 4 的环连续写入 4 字节；
- 满环写入返回 `T_RAN_RING_FULL`；
- 逐字节弹出顺序为 `1,2,3,4`；
- 清空后可重新写入；
- head/tail 回绕后批量弹出；
- 空环 pop 和非法参数检查。

### 3.2 慢消费者恢复

使用真实生成的 16 字节输出：

- 环容量为 4；
- 消费者每次只取 2 字节；
- 环满时 drain 返回 `T_RAN_E_OVERFLOW`；
- 每次消费者弹出 2 字节后继续 drain；
- 最终重组出的 16 字节与 golden 完全一致。

关键输出为：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
ALL_C_DRIVER_CHECKS_PASS
```

结果已写入 `results/c_driver_results.json`。

## 4. 与硬件 DMA 的区别

当前环是主机内存中的 SPSC 字节队列。它能验证应用层的慢消费者、背压和断点续传逻辑，但不包含：

- 硬件 DMA 描述符；
- 描述符所有权和完成位；
- scatter-gather 链表；
- cache clean/invalidate；
- 中断聚合和完成队列；
- 真实 AXI-Stream 背压；
- 多生产者/多消费者并发；
- 锁或无锁内存屏障。

RTL 当前也没有内部输出 FIFO。因此，如果硬件输出在主机环满时仍持续有效，需要真实 AXI-Stream 反压、内部 FIFO、DMA 或中断节流来保证不丢字节；这些属于下一阶段的硬件/传输集成。

## 5. 环境与复现

本版本在 Linux 云环境使用 GCC 11.4.0、Python 3.12 运行：

```bash
cd rtl_v1.0
python3 scripts/run_c_driver.py
```

该环境没有 Icarus Verilog/Yosys，因此本轮没有重跑 RTL 全量回归。本轮只修改 C 驱动、测试、runner、结果 JSON 和文档；RTL 功能证据仍沿用 v1.2/v1.2.1 已通过的结果。

## 6. 边界与下一步

v1.2.2 的结论是：**主机软件环和慢消费者续传状态机在 mock 后端上通过。** 它不是真实 DMA 或 Linux 驱动验收。

下一入口可以是：

1. 增加 VPI 或进程间传输后端，让同一 C 驱动连接真实仿真器；
2. 设计最小 DMA 描述符模型和硬件完成状态；
3. 若有目标板，再实现 UIO/字符设备、IRQ fd、cache 维护和长时间压力测试；
4. 为 RTL 增加可配置输出 FIFO 和反压计数，与主机环共同构成端到端流控模型。
