# T-RAN 层描述符格式 v1.1（雏形）

日期：2026-12-27

生成脚本：`scripts/generate_layer_descriptor.py`

输出：

- `generated/descriptor/t_ran_layer_descriptor_v1_1.bin`
- `generated/descriptor/t_ran_layer_descriptor_v1_1.json`
- `rtl/t_ran_generated_config.vh`

> 这是版本化二进制头和当前固定网络的冻结描述，不是运行时模型加载器，也不代表已支持任意层数或任意维度。RTL v1.1 仍在编译期使用生成的宏；运行时解析、校验、CRC 错误恢复和多网络切换留待后续版本。

---

## 1. 总体布局

```text
偏移 0：64 字节文件头
偏移 64：第 0 层记录，128 字节
偏移 192：第 1 层记录，128 字节
...
```

当前文件共 2 层，长度 320 字节。

## 2. 文件头

| 偏移 | 类型 | 字段 | 当前值 |
|---:|---|---|---:|
| 0 | `char[4]` | magic | `TRND` |
| 4 | `uint16` | version | `1` |
| 6 | `uint16` | header_size | `64` |
| 8 | `uint32` | flags | `0x1` |
| 12 | `uint16` | layer_count | `2` |
| 14 | `uint16` | reserved | `0` |
| 16 | `uint32` | total_size | `320` |
| 20 | `uint32` | layer_size | `128` |
| 24 | `uint32` | body_crc32 | 层记录区 CRC32 |
| 28 | `uint8[36]` | reserved | 0 |

CRC 只覆盖所有层记录，不覆盖文件头。

## 3. 层记录

每层固定 128 字节，前 52 字节按小端打包，后续保留为 0。

| 偏移 | 类型 | 字段 | 含义 |
|---:|---|---|---|
| 0 | `uint16` | in_dim | 输入维度 |
| 2 | `uint16` | out_dim | 输出维度 |
| 4 | `uint16` | page_size | 输入页大小 |
| 6 | `uint16` | group_size | 输出组大小 |
| 8 | `uint16` | page_count | 输入页数 |
| 10 | `uint16` | group_count | 输出组数 |
| 12 | `uint16` | bias_offset | 共享 bias RAM 偏移 |
| 14 | `uint16` | bias_bytes | 有效 bias 字节数，不含测试填充 |
| 16 | `uint32` | weight_offset | 权重在对应存储镜像中的偏移 |
| 20 | `uint32` | weight_bytes | 权重字节数 |
| 24 | `uint32` | x_offset | X 字节偏移 |
| 28 | `uint32` | x_bytes | 单页/单 batch X 字节数 |
| 32 | `uint32` | weight_stride | 每 batch 或页组的步长 |
| 36 | `uint32` | quant_scale | 量化 scale |
| 40 | `uint8` | shift | 量化右移位数 |
| 41 | `uint8` | zero_point | 零点 |
| 42 | `uint8` | activation | 激活类型：0=none，1=ReLU |
| 43 | `uint8` | flags | 位标志；bit0=量化，bit1=激活存在 |
| 44 | `uint32` | prac_offset | PRAC 参数段偏移；当前为 0 |
| 48 | `uint32` | prac_bytes | PRAC 参数段长度；当前为 0 |
| 52 | `uint8[76]` | reserved | 保留 |

Python 打包格式为：

```python
"<8H6I4B2I"
```

字段顺序必须与上表一致。

## 4. 当前网络值

| 层 | in/out | page/group | pages/groups | bias offset/bytes | weight layout |
|---|---:|---:|---:|---:|---|
| 0 | 40→40 | 32/8 | 2/5 | 64/40 | 每 batch：32B X + 256B W，`x_then_weight_per_group_page` |
| 1 | 40→16 | 32/8 | 2/2 | 64/16 | 独立扁平 W ROM，共 1024B |

量化参数：

```text
Layer1: scale=128, shift=8, zero_point=0, ReLU
Layer2: scale=8,   shift=8, zero_point=0, ReLU
```

## 5. 校验与边界

生成器在写入后会重新解析二进制并检查：

- magic 为 `TRND`；
- version 为 1；
- header/layer size 符合预期；
- total size 等于实际文件长度；
- 层记录区 CRC32 一致；
- 层数与源 manifest 一致。

当前描述符不包含：

- 权重哈希或签名；
- 每层输入/输出 buffer 地址和 DMA 长度；
- 完整 bias 地址位图；
- PRAC 系数、极点、分段边界和分母保护参数；
- 任意层数、任意维度的运行时调度信息。

这些内容应在 v1.2 的加载协议和 v1.5 的通用模型编译器中扩展，不应在 v1.1 中伪装成已完成。
