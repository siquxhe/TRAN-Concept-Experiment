# T-RAN RTL 实验报告 v0.8：多页层间桥接与读延迟模型

> 本工程是根据 Zenodo 论文、作者视频口述和既有实验推断出的功能级 RTL，不是作者原始红石工程、MCHPRS 存档或真实网络权重的逐位复刻。所有周期数均来自本测试台和 Icarus Verilog 仿真，不代表真实红石 tick、目标 FPGA 频率或面积。

## 1. 本版目标

v0.7 已验证 `40→16→16`：第一层输出的 16 个字节可以被桥接器读取、补零并作为第二层 X。但第二层只有一个输入页，因此没有覆盖：

- 上层输出长度超过 `PAGE_SIZE=32`；
- 一个输入维度被拆成多个 X 页；
- 多个输入页与多个输出 group 的 W 页连续调度；
- 层间输出读路径的寄存器延迟。

v0.8 使用 `40→40→16` 网络覆盖这些情况：

```text
Layer 1: 40 -> 40
  page_count=2, group_count=5, batches=10

Layer 2: 40 -> 16
  page_count=2, group_count=2, batches=4
```

第一层的 40 个输出被拆成两个 X 页：

```text
X page 0: output[0..31]
X page 1: output[32..39] + 24 个补零字节
```

第二层每个 group 都有两个输入页，因此 W ROM 中共有 `2 group × 2 page × 256 = 1024` 字节。

## 2. 桥接器扩展

`rtl/t_ran_output_to_x_bridge.v` 新增：

- `VALID_X`：有效输入长度；
- `PAGE_COUNT`：输入页数；
- `x_page`：当前 X 页；
- `x_global`：当前页内地址加上页偏移；
- `x_page_next`：batch 切换时推进或回绕页号。

X 地址计算为：

```verilog
wire [COUNT_W-1:0] x_global =
    x_page * PAGE_SIZE + x_idx;

wire x_valid = (x_global < VALID_X);
assign src_read_addr = x_global[ADDR_W-1:0];
```

每个 batch 的顺序仍是：

```text
32 字节 X（有效字节 + 补零）
256 字节 W
```

batch 顺序与引擎调度一致：

```text
group 0, page 0
group 0, page 1
group 1, page 0
group 1, page 1
...
```

当一个 batch 的 W 页发送完成后，bridge 推进 `batch_idx`，并将 `x_idx` 清零、`x_page` 推进到下一页。

## 3. 注册式输出读路径

新增 `rtl/t_ran_sync_byte_reader.v`：

```verilog
always @(posedge clk or negedge rst_n) begin
    if (!rst_n)
        read_data <= 8'd0;
    else
        read_data <= ram_rdata;
end
```

它不改变当前异步 `t_ran_byte_ram` 原语，而是在第一层输出 RAM 后增加一个寄存器，用于模拟同步 block RAM 的读数据延迟。

测试台中的连接为：

```text
Layer 1 output RAM async rdata
  -> t_ran_sync_byte_reader
  -> bridge src_read_data
```

bridge 的 `S_X_ADDR` 状态等待一个周期，使地址变化、RAM 输出和 reader 锁存完成后再进入 `S_X_SEND`。测试台手动检查第一层 40 个输出时，也在设置地址后等待一个时钟沿再比较注册数据。

## 4. 测试向量与结果

生成器：`scripts/generate_stream_multipage.py`。

固定种子：`20261230`。

量化参数：

- Layer 1：`scale=128, shift=8`，ReLU；
- Layer 2：`scale=8, shift=8`，ReLU；
- zero point 均为 0。

第一层输出：

```text
[6, 8, 1, 5, 0, 0, 7, 4, 0, 8, 0, 0, 0, 0, 7, 0,
 3, 0, 0, 0, 5, 0, 0, 3, 0, 0, 5, 8, 10, 0, 13, 0,
 2, 7, 5, 0, 5, 4, 9, 0]
```

第二层最终输出：

```text
[0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0]
```

干净仿真结果：

```text
MULTIPAGE L1 cycles=3301 batches=10 overlap=378 writes=5
MULTIPAGE L2 cycles=1336 batches=4 overlap=120 writes=2 bridge_bytes=1152
RESULT STREAM_MULTIPAGE_PASS
```

bridge 发送字节数：

```text
4 batches × (32 X + 256 W) = 1152
```

测试检查：

- 第一层 40 个中间输出；
- 第二层 16 个最终输出；
- 第一层完成 10 个 batch、写回 5 个 group；
- 第二层完成 4 个 batch、写回 2 个 group；
- bridge 总字节数正确。

## 5. 关键 bug：W 页末判断误用完整 ROM 地址位

第一次运行时，第一层 40 个输出全部正确，但第二层只有 `addr=10` 失败：

```text
FAIL Y addr=10 got=00 exp=01
```

进一步检查发现，第二层 group 1 的 page 0 MAC 输入异常，X 存储中出现了权重样式的 `ff/01` 字节，而不是第一层输出。

### 5.1 错误条件

v0.7 中 W 页末判断为：

```verilog
wire w_last =
    (w_idx[ADDR_W-1:0] == W_BYTES-1);
```

当时只有两个 batch，总 W 地址为 512，`ADDR_W=10`。在 page 边界 `w_idx=255` 时，低 10 位确实等于 255，因此问题没有暴露。

v0.8 有 4 个 batch、1024 个 W 字节。总索引到达：

```text
255, 511, 767, 1023
```

但只有 255 的低 10 位等于页内末偏移 255；511、767、1023 的低 10 位分别是 511、767、1023。因此 bridge 在第一个 W 页结束后没有切回 X 阶段，而是继续发送 W 流。下一个引擎 batch 开始时，加载器把后续 W 字节当成 X 页写入，造成 X/W 错位。

### 5.2 修复

W 页边界应使用页内地址位，而不是整个 W ROM 的地址宽度：

```verilog
wire w_last =
    (w_idx[$clog2(W_BYTES)-1:0] == W_BYTES-1);
```

总 `w_idx` 仍保持 16 位，用于连续访问跨 batch 的 W ROM；页内低 8 位负责判断每个 `256` 字节 W 页结束。

修复后，bridge 正确执行：

```text
X page 0 -> W page 0
X page 1 -> W page 1
X page 0 -> W page 0
X page 1 -> W page 1
```

## 6. 全量回归

`scripts/run_all.py` 已接入 v0.8 runner，最终结果：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
RESULT STREAM_PIPELINE_PASS
RESULT STREAM_LAYER_PASS
RESULT STREAM_NETWORK_PASS
RESULT STREAM_MULTIPAGE_PASS
ALL_V08_CHECKS_PASS
```

Yosys coarse synthesis：

| 模块 | cells | wire bits | public wire bits |
|---|---:|---:|---:|
| output_x_bridge（40/2页/4batch） | 79 | 922 | 201 |
| sync_byte_reader | 1 | 18 | 18 |

`output_x_bridge` 只包含计数器、地址和 FSM，没有推断存储器；真正的 X/W/bias 存储仍在引擎和测试台 ROM 中。

## 7. 边界与下一步

v0.8 仍未覆盖：

- 第二层输入页数超过 2，或第一层输出维度不是 `PAGE_SIZE` 的整数倍；
- W ROM 的同步读延迟和首字节等待；
- 多输出页、跨层输出 FIFO、背压超时和非法维度错误；
- 三层以上连续流式网络；
- 真实 block RAM 的写冲突、读使能和地址流水线。

当前周期数是功能级小网络仿真结果，不代表红石 tick、FPGA 频率或真实硬件面积。

下一步建议把 W 也改成同步 ROM 读模型，并统一 X/W/bias 的地址、读延迟、有效位和反压超时；随后再扩大到 `64→64→32` 或三层网络。

## 8. 复现

```powershell
cd t_ran_rtl
python scripts\run_stream_multipage.py
```

或运行全部回归：

```powershell
python scripts\run_all.py
```
