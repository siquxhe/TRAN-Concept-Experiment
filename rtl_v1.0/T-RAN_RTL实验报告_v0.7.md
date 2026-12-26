# T-RAN RTL 实验报告 v0.7：两层流式网络与层间桥接

> 本工程是根据 Zenodo 论文、作者视频口述和既有实验推断出的功能级 RTL，不是作者原始红石工程、MCHPRS 存档或真实网络权重的逐位复刻。所有周期数均来自本测试台和 Icarus Verilog 仿真，不代表真实红石 tick、目标 FPGA 频率或面积。

## 1. 本版目标

v0.6 已验证单层流式完整层：

- 真实字节流和 valid/ready 背压；
- 双 slot 加载/计算重叠；
- 多输入页跨页累加；
- bias、ReLU、定点量化、尾组掩码和输出 RAM 写回。

v0.7 的目标是验证层间数据通路：第一层输出不能只停留在测试台比对中，而要被读取、补零、重新组成下一层 X 页，并与第二层权重流一起送入第二个流式引擎。

测试网络为：

```text
40 -> 16 -> 16
```

第一层使用 `scale=128, shift=8`，第二层使用 `scale=64, shift=8`，两层均启用 ReLU 和 zero-point 0。

## 2. 数据通路

新增 `rtl/t_ran_output_to_x_bridge.v`。

```text
Layer 1 output RAM
  ├─ valid lane 0..15 ──> X page bytes 0..15
  └─ zero padding 16..31 ─> X page bytes 16..31

Layer 2 W ROM
  └─ 按 group/page 顺序提供 256 字节 W

X + W
  └─ valid/ready byte stream -> Layer 2 loader
```

每个第二层 batch 仍是：

```text
32 字节 X + 256 字节 W = 288 字节
```

第二层输入维度为 16，因此每个 X page 的前 16 字节来自第一层量化输出，后 16 字节补零。第二层有 2 个输出 group、1 个输入页，所以共有 2 个 batch，bridge 总发送字节数为：

```text
2 × (32 + 256) = 576
```

### 2.1 bridge FSM

bridge 的状态为：

```text
S_IDLE
S_X_ADDR
S_X_SEND
S_W_SEND
```

- `S_X_ADDR`：给出输出 RAM 地址，并等待异步读数据稳定；
- `S_X_SEND`：通过 `dst_valid/dst_ready` 发送 X 字节；
- 有效 X lane 来自 `src_read_data`，补零位置输出 0；
- `S_W_SEND`：从 W ROM 读取并发送权重；
- 每个 batch 结束后，若还有 group，则回到 `S_X_ADDR`。

bridge 输出 `bytes_sent`，测试台用它确认没有少发或重复发送字节。

### 2.2 层间读端口分时复用

第一层输出 RAM 的读端口在两个阶段使用：

1. 第一层完成后，测试台逐地址检查中间输出；
2. bridge 启动后，由 bridge 的 `src_read_addr` 驱动同一读端口。

测试台加入地址 mux：

```verilog
assign engine1_read_addr =
    bridge_busy ? bridge_x_addr : read_addr1;
```

这样不需要复制第一层输出，也不会出现两个驱动源同时控制 `read_addr`。

## 3. 测试向量

生成器：`scripts/generate_stream_network.py`。

固定种子沿用 v0.6 的 `20261228`，因此第一层输入、权重、bias 和中间输出与 v0.6 一致，便于回归对比。

第一层输出为：

```text
[0, 20, 0, 22, 0, 14, 0, 3,
 6, 0, 12, 6, 14, 2, 4, 6]
```

第二层权重由同一随机种子继续生成，范围 `[-1,1]`；第二层 bias 范围 `[-2,2]`。第二层最终输出为：

```text
[0, 0, 0, 0, 4, 0, 12, 14,
 0, 3, 1, 10, 2, 3, 15, 14]
```

生成文件：

```text
generated/stream_network/stream1.hex
generated/stream_network/w2.hex
generated/stream_network/bias1.hex
generated/stream_network/bias2.hex
generated/stream_network/expected_h1.hex
generated/stream_network/expected.hex
generated/stream_network/manifest.json
```

## 4. 仿真结果

干净 runner 输出：

```text
STREAM_NETWORK L1 cycles=1393 batches=4 overlap=120 writes=2
STREAM_NETWORK L2 cycles=694 batches=2 overlap=52 writes=2 bridge_bytes=576
RESULT STREAM_NETWORK_PASS
```

结果 JSON：`results/stream_network_results.json`。

测试台检查：

- 第一层 16 个中间输出；
- 第二层 16 个最终输出；
- 第一层完成 4 个 batch；
- 第二层完成 2 个 batch；
- 两层各写回 2 个 group；
- bridge 发送 576 字节；
- 第二层输出 bank B 的最终读回值与 Python 一致。

第一层 `1393 cycles` 与 v0.6 相同，说明新增第二层没有改变第一层的功能时序。第二层 `694 cycles` 包含 2 个 batch、真实 X 读取、补零、W 读取、MAC、bias/ReLU/量化写回和调度握手。

## 5. 首次失败与修复

第一次集成时，第一层正常完成，但第二层进入超时。调试发现两个独立问题。

### 5.1 W 总索引没有跨 batch 递增

bridge 使用页内地址低位判断 W 末尾：

```verilog
wire w_last = (w_idx[ADDR_W-1:0] == W_BYTES-1);
```

初版在最后一个 W 字节握手时没有更新总 `w_idx`。于是第一个 group 结束后，`w_idx` 仍停在 255；第二个 group 一开始就满足 `w_last`，造成字节流状态和 batch 边界错误。

修复为每次 W 握手都递增总索引：

```verilog
w_idx <= w_idx + 16'd1;
```

页内末尾仍由低地址位判断。这样第一个 batch 的 W 地址为 `0..255`，第二个 batch 为 `256..511`，W ROM 输出地址取低 10 位即可正确回到第二页。

### 5.2 第一层读地址存在冲突

测试台在第一层完成后手动驱动 `read_addr1` 检查中间结果；bridge 启动后也需要驱动同一个引擎读端口。初版把 bridge 的 `src_read_addr` 当作独立地址，但实际 engine1 只连接了测试台寄存器，导致 bridge 读到的仍是检查阶段最后一个地址。

修复为二选一 mux：

```verilog
assign engine1_read_addr =
    bridge_busy ? bridge_x_addr : read_addr1;
```

这也明确了同一个输出 RAM 读端口在“结果检查”和“下一层读取”之间的分时使用规则。

## 6. 全量回归

`scripts/run_all.py` 已接入 `run_stream_network.py`，最终输出：

```text
RESULT LAYER_FSM_PASS
RESULT V03_OPERATORS_PASS
RESULT E2E_NETWORK_PASS
RESULT PREFETCH_SCHEDULER_PASS
RESULT STREAM_PIPELINE_PASS
RESULT STREAM_LAYER_PASS
RESULT STREAM_NETWORK_PASS
ALL_V07_CHECKS_PASS
```

Yosys coarse synthesis 新增 `output_x_bridge`：

```text
output_x_bridge: 69 cells, 713 wire bits, 153 public wire bits
```

该模块没有推断出存储器，因为它只包含 FSM、计数器和地址逻辑；真正的 X/W/bias 存储仍由引擎内的行为级数组和外部 ROM 提供。

## 7. 边界与未完成项

v0.7 证明的是**功能级层间数据流**，不是完整的多模型加速器：

- 第二层只有一个输入页，因此没有验证“上层输出本身超过一页”的多页 X 拼接；
- bridge 还没有处理输入维度运行时变化、多输入页、输出无效 lane、背压超时和错误恢复；
- 层间没有独立的大容量输出 FIFO，当前依赖上层输出 RAM 和同步握手；
- X/W/bias 仍是异步行为级存储，未做同步 RAM 读延迟对齐；
- 没有进行目标器件映射、时序收敛、面积、功耗或红石 tick 估算；
- 本版不包含 PRAC 系数恢复、CORDIC 数值比较或作者原始工程复现。

因此，`1393+694 cycles` 只能作为当前行为级测试台的回归数字，不能外推到真实网络、FPGA 或红石实现。

## 8. 复现方式

```powershell
cd t_ran_rtl
python scripts\run_stream_network.py
```

或运行全部回归：

```powershell
python scripts\run_all.py
```

## 9. 下一步建议

1. 将 bridge 扩展为多页 X feeder，支持 `IN_DIM > PAGE_SIZE` 和运行时维度。
2. 增加输出 FIFO/读延迟模型，把“上层 RAM 异步读”改成同步 RAM 加流水线寄存器。
3. 增加 `16→32→16` 或 `32→64→32` 网络，覆盖第二层多 group、多 page 和权重复用。
4. 对 X 读取、补零、W 读取、反压等待、MAC 和写回分别计数，形成可解释的层间延迟分解。
5. 若继续做红石映射，应先把存储、读延迟、握手和时钟域明确下来，再讨论元件数和 tick。
