# T-RAN DMA 链错误恢复模型 v1.2.5

## 1. 本版范围

v1.2.5 在 v1.2.4 的软件 scatter-gather 链之上增加主机侧**链错误恢复策略模型**：

- 源传输错误后，主机可以按顺序回收已完成段和错误段；
- 主机可以显式中止一个仍在传输的部分段；
- 未开始的后续段可以被取消并释放描述符槽位；
- 失败段的已传输前缀会被跳过，剩余字节与后续段组成新的重试链；
- 恢复过程中保留失败段索引、已传输字节、错误码、完成段数、取消段数和重试段数。

本版仍不修改 Verilog，不连接真实 DMA 控制器、硬件 abort/reset、IOMMU、cache 维护、Linux DMA API、中断控制器或板级驱动。

## 2. 为什么需要恢复状态机

v1.2.4 能在源错误时停止模拟引擎，并把当前段标记为 `ERROR`，但错误后引擎保持 `in_error`，后续段仍占着描述符环。主机如果直接重新提交，会遇到两个问题：

1. 旧的 `DONE/ERROR` 描述符尚未回收，环容量和 `reclaim` 指针没有复位；
2. 失败段可能已经传输了一部分，若从段首整体重传，会重复写入已经成功的前缀；若直接跳过整个失败段，又会丢失尚未传输的后缀。

因此，v1.2.5 把“回收旧链—取消未启动段—计算剩余段—重新提交”的顺序固化为软件恢复流程。它是主机驱动中的策略参考，不是硬件 DMA 的自动恢复协议。

## 3. 恢复状态流

```text
源错误或主机 abort
        │
        ▼
当前段 ERROR，引擎进入错误状态
        │
        ▼
主机按 reclaim 顺序回收 DONE/ERROR 段
        │
        ▼
取消尚未启动的后续段并释放槽位
        │
        ▼
根据失败段 transferred 构造 remainder 链
        │
        ▼
清除模拟引擎错误状态
        │
        ▼
主机提交新的重试链并继续传输
```

如果失败段的 `transferred` 已经等于请求长度，重试构造会跳过该段，只保留后续段。这个分支用于“字节已经传完，但完成状态/源错误在最后一个字节之后到达”的软件模型场景。

## 4. 新增接口

### 4.1 主机显式中止当前段

```c
int t_ran_dma_engine_abort_current(
    t_ran_dma_engine_t *engine,
    uint32_t error_code);
```

仅当引擎没有处于错误状态、环中存在尚未完成的当前描述符时可用。它把当前段标记为 `ERROR`，推进引擎的 `head`，并设置引擎错误状态。

这对应“主机决定中止当前传输”的软件动作；真实硬件中的 abort 可能需要等待总线事务结束、刷新 FIFO、处理在途 burst，并可能产生不同的完成/错误中断。

### 4.2 清除引擎错误状态

```c
int t_ran_dma_engine_clear_error(t_ran_dma_engine_t *engine);
```

清除 `in_error` 和当前 `error_code`。恢复协调函数在成功构造重试链后也会调用它；错误码会先复制到 `t_ran_dma_recovery_info_t.error_code`。

### 4.3 取消未启动段

```c
int t_ran_dma_ring_cancel_unstarted(
    t_ran_dma_ring_t *ring,
    size_t *canceled);
```

取消从当前 `head` 开始、尚未进入完成队列的描述符。若其中存在已经传输但未完成的部分段，函数拒绝取消，避免静默丢弃进度；调用方应先恢复传输，或显式调用 `t_ran_dma_engine_abort_current()`。

当所有已完成段都已回收时，函数会把 `reclaim` 归一化到新的空环位置，避免重试链从旧的 `reclaim` 槽位开始 peek。

### 4.4 构造剩余重试链

```c
int t_ran_dma_sg_build_retry(
    const t_ran_dma_sg_entry_t *entries,
    size_t count,
    size_t failed_index,
    uint32_t transferred,
    t_ran_dma_sg_entry_t *retry,
    size_t retry_capacity,
    size_t *retry_count);
```

从失败段开始生成新的 SG 数组：

- 失败段的缓冲区起点向后移动 `transferred`；
- 失败段容量和长度分别减去 `transferred`；
- 已传满的失败段不进入重试数组；
- 失败段之后的所有原始段按原顺序复制。

该函数只做地址偏移和长度计算，不复制数据，也不修改原始 `entries`。

### 4.5 一键恢复协调

```c
int t_ran_dma_recover_failed_chain(
    t_ran_dma_ring_t *ring,
    t_ran_dma_engine_t *engine,
    const t_ran_dma_sg_entry_t *entries,
    size_t count,
    t_ran_dma_sg_entry_t *retry,
    size_t retry_capacity,
    t_ran_dma_recovery_info_t *info);
```

恢复前会先验证：

- 引擎确实处于错误状态；
- 环中存在已完成/错误描述符；
- 错误描述符的 `segment_index` 合法且只有一个错误段；
- 失败段的 `transferred` 不超过原始长度；
- 重试数组容量至少能容纳原始段数。

容量不足等参数错误发生在任何回收或取消动作之前，因此不会产生半恢复状态。

成功后，`info` 记录：

```c
typedef struct {
    size_t failed_segment;
    uint32_t transferred;
    uint32_t error_code;
    size_t completed_segments;
    size_t canceled_segments;
    size_t retry_segments;
} t_ran_dma_recovery_info_t;
```

## 5. 测试覆盖

新增 `drivers/c/test_t_ran_recovery.c`，覆盖：

1. 源错误发生在第二段开始前：回收第一段和错误段，取消第三段，重试第二段与第三段；
2. 第二段已传输一个字节后由主机 abort：保留前缀，重试该段剩余字节和后续段；
3. 失败段已传满时，重试构造跳过零余量段；
4. 部分传输的活动段未先 abort 时，`cancel_unstarted()` 拒绝取消且不改变状态；
5. 错误状态不存在时，恢复协调函数拒绝执行；
6. 重试数组容量不足时，不回收描述符、不取消后续段；
7. 非法 `failed_index`、超长 `transferred` 和空参数返回错误。

实际输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
C_SG_TEST_PASS segments=3 bytes=9
C_RECOVERY_TEST_PASS source_error=1 partial_abort=1 remainder=1
ALL_C_DRIVER_CHECKS_PASS
```

本轮还使用 GCC 11.4.0、C11、`-Wall -Wextra -Werror`，并在 AddressSanitizer + UndefinedBehaviorSanitizer 下运行 driver、DMA、SG、recovery 四个目标，均无 sanitizer 报告。

机器可读证据：`results/c_driver_results.json`。

## 6. 复现命令

```bash
cd rtl_v1.0
python3 scripts/run_c_driver.py
```

单独编译恢复测试：

```bash
gcc -std=c11 -Wall -Wextra -Werror -I drivers/c \
  drivers/c/t_ran_dma.c \
  drivers/c/test_t_ran_recovery.c \
  -o results/c_recovery_test

./results/c_recovery_test
```

本轮未修改 Verilog。云主机没有 Icarus Verilog，因此没有在该环境重跑 RTL 全量回归；RTL 功能证据仍沿用 v1.2/v1.2.1。

## 7. 明确边界

v1.2.5 不是：

- 真实 DMA 控制器的硬件 abort、reset 或错误中断恢复；
- 硬件描述符链的自动重取、错误段清除或完成队列恢复；
- Linux DMA API、`dma_map_sg()`、IOMMU、cache 同步或内存屏障实现；
- 总线错误、AXI 解码错误、超时后的硬件状态机；
- 板级驱动、FPGA 上板或真实中断验证。

当前恢复策略假设：主机能够按顺序回收描述符，原始 SG 段描述仍由上层保留，模拟字节源在错误消费后可以继续提供后续字节。真实系统还必须处理不可恢复错误、传输中 abort 的在途数据、cache 脏行、地址翻译、中断合并、超时策略、重试次数上限和幂等性。

## 8. 下一阶段入口

v1.2.6 可选择：

1. **重试预算与不可恢复错误分类**：加入最大重试次数、错误类别、永久失败和上层回调；
2. **VPI/进程传输后端**：把 C 驱动和恢复流程接到真实 Icarus 输出流；
3. **Linux/UIO 最小后端**：在具备虚拟设备或目标板时接入寄存器、IRQ fd、DMA 映射和 cache 维护。

在没有真实总线、硬件 DMA 描述符和板级环境前，不应把 v1.2.5 表述为“已完成真实 DMA 错误恢复驱动”。
