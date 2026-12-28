# T-RAN 软件 scatter-gather 描述符链模型 v1.2.4

## 1. 本版范围

v1.2.4 在 v1.2.3 的固定容量 DMA 描述符环上增加主机侧 **scatter-gather 链模型**：

- 一次提交多个非连续主机缓冲区；
- 每个段保存独立容量、请求长度、已传输长度、状态、控制位和段索引；
- 描述符通过软件 `next` 索引链接，最后一段使用 `T_RAN_DMA_CHAIN_END`；
- 支持环回绕、参数校验、容量不足拒绝、段间超时续传和段错误停止；
- 主机仍按完成顺序 peek/reclaim；
- 最终段可以携带链完成中断位。

本版不修改 Verilog，不连接真实 DMA 控制器、AXI-Stream、IOMMU、cache 维护、Linux scatterlist、硬件描述符格式或中断控制器。

## 2. 与 v1.2.3 的关系

v1.2.3 的 `t_ran_dma_ring_t` 解决“多个独立描述符组成环形队列”的问题；每个描述符对应一个连续缓冲区。

v1.2.4 解决的是“一次传输由多个不连续缓冲区组成”的问题。一次链提交会占用描述符环中的连续槽位，每个槽位对应一个 SG 段：

```text
主机提交 entries[0..N-1]
          │
          ▼
描述符环 tail 起的连续槽位
  desc[0].next = 1
  desc[1].next = 2
  ...
  desc[N-1].next = CHAIN_END
          │
          ▼
模拟 DMA 引擎逐字节写入各段
          │
          ▼
段完成、最终段可选 IRQ
          │
          ▼
主机按完成顺序检查并 reclaim
```

这里的 `next` 是**本软件模型中的环索引**，不是真实硬件描述符的物理地址或硬件链表指针。真实驱动需要使用设备要求的描述符布局、地址宽度、owner 位、中断位和链路格式。

## 3. 新增接口

### 3.1 SG 段

```c
typedef struct {
    void *buffer;
    uint32_t capacity;
    uint32_t length;
} t_ran_dma_sg_entry_t;
```

`capacity` 是缓冲区容量，`length` 是本次请求写入该段的字节数；要求 `0 < length <= capacity`。

### 3.2 链提交

```c
int t_ran_dma_ring_submit_chain(
    t_ran_dma_ring_t *ring,
    const t_ran_dma_sg_entry_t *entries,
    size_t count,
    uint32_t control);
```

提交前会完整校验：

- `ring`、`entries` 非空；
- `count > 0`，且不超过 `UINT32_MAX`；
- 每个缓冲区非空；
- 每段长度合法且不超过容量；
- 环中剩余槽位足以容纳整条链；
- 所有目标槽位仍属于主机，且没有残留完成/错误状态。

校验通过前不会修改任何描述符，因此失败提交不会产生半条链。

链中的段索引从 0 开始；除最后一段外，`next` 指向下一个环槽位，最后一段为 `T_RAN_DMA_CHAIN_END`。

### 3.3 总长度

```c
size_t t_ran_dma_sg_total_length(
    const t_ran_dma_sg_entry_t *entries,
    size_t count);
```

该函数只汇总请求长度，不代表硬件实际传输字节数；实际进度仍以各描述符的 `transferred` 为准。

## 4. 完成、中断与回收语义

当前模型沿用 v1.2.3 的逐描述符完成计数：

- 每个段传满后，该段状态变为 `DONE`；
- 源错误会把当前段标记为 `ERROR`，并停止模拟引擎；
- 主机通过 `t_ran_dma_ring_peek_completed()` 按 reclaim 顺序查看；
- 检查完成后调用 `t_ran_dma_ring_reclaim()` 释放槽位。

链提交时，`T_RAN_DMA_CTRL_SG` 会设置在所有段上；调用方传入的 `T_RAN_DMA_CTRL_IRQ` 只设置在最后一段。这是一种简化的“整条链完成中断”模型。

真实硬件可能采用不同策略，例如：

- 每个描述符完成都产生中断；
- 只在最后一段或错误段产生中断；
- 中断合并、中断聚合或完成队列批量通知；
- 描述符预取和 owner 位的严格所有权规则；
- 链中途错误后需要 reset、abort 或重新提交剩余段。

因此，本版的“最终段 IRQ”不能直接等同于真实 DMA 控制器的中断行为。

## 5. 测试覆盖

新增 `drivers/c/test_t_ran_sg.c`，覆盖：

1. 三个非连续缓冲区，长度分别为 2、4、3，共 9 字节；
2. 校验各段数据、`segment_index`、`next`、`CHAIN_END` 和最终段 IRQ 位；
3. 容量 4 的环先推进 tail/reclaim 到索引 1，再提交 4 段链，验证跨环回绕；
4. 空 entries、count 为 0、长度超过容量、空缓冲区和环容量不足；
5. 非法链提交不改变 tail、pending 和描述符状态；
6. 第 3 个字节处源超时，第一段完成、第二段保留部分进度，恢复后继续；
7. 源错误在第二段停止，第一段为 `DONE`、第二段为 `ERROR`、第三段保持未传输；
8. 错误后模拟引擎保持错误状态，主机可按顺序回收已完成段和错误段。

实际输出：

```text
C_DRIVER vectors bias1=56 bias2=32 w2=1024 out=16
C_RING_TEST_PASS capacity=4 slow_consumer_chunk=2
C_DRIVER_TEST_PASS
C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4
C_SG_TEST_PASS segments=3 bytes=9
ALL_C_DRIVER_CHECKS_PASS
```

机器可读证据：`results/c_driver_results.json`。

本轮还使用 GCC 11.4.0、C11、`-Wall -Wextra -Werror`，并分别在 AddressSanitizer + UndefinedBehaviorSanitizer 下运行 driver、DMA 和 SG 三个目标，均无 sanitizer 报告。

## 6. 复现命令

```bash
cd rtl_v1.0
python3 scripts/run_c_driver.py
```

也可以单独编译 SG 测试：

```bash
gcc -std=c11 -Wall -Wextra -Werror -I drivers/c \
  drivers/c/t_ran_dma.c \
  drivers/c/test_t_ran_sg.c \
  -o results/c_sg_test

./results/c_sg_test
```

本轮未修改 Verilog。云主机没有 Icarus Verilog，因此没有在该环境重跑 RTL 全量回归；RTL 功能证据仍沿用 v1.2/v1.2.1。

## 7. 明确边界

v1.2.4 不是：

- 真实 scatter-gather DMA 控制器或硬件描述符链；
- Linux `scatterlist`、`dma_map_sg`、`dma_map_single` 或 DMA coherence 实现；
- IOMMU、地址翻译、物理地址映射或 cache clean/invalidate；
- 硬件描述符预取、中断合并、DMA burst、带宽和真实延迟模型；
- 链错误后的硬件 abort/reset/恢复流程；
- FPGA、ASIC、板级驱动或真实中断验证。

它只证明主机软件中的段提交、链表索引、非连续数据放置、环回绕、背压、超时续传和错误停止状态机通过。

## 8. 下一阶段入口

v1.2.5 可选择：

1. **VPI/进程传输后端**：把 C 驱动、字节环和 SG 模型连接到真实 Icarus 输出流，验证 RTL valid/ready 与主机传输层的端到端协同；
2. **链错误恢复策略**：增加 abort、reset、剩余段重提交和完成状态持久化模型；
3. **Linux/UIO 最小后端**：在具备目标设备或虚拟设备时接入真实寄存器、IRQ fd、DMA 映射和 cache 维护。

在没有真实总线、硬件 DMA 描述符和板级环境前，不应把软件 SG 链表述为“已完成 scatter-gather DMA 驱动”。
