/*
 * T-RAN v1.2.2 minimal host driver.
 *
 * This is a transport-independent C99 driver for the functional RTL
 * register/load/output contract.  It does not contain a real AXI-Lite,
 * AXI-Stream, DMA, VPI, UART, or Linux IRQ backend.  Those transports are
 * supplied through t_ran_ops_t.
 *
 * The output stream has no internal FIFO in the current RTL.  A production
 * backend must therefore drain the stream with DMA/IRQ or another concurrent
 * consumer; t_ran_drain_output() is the synchronous host-side equivalent for
 * a mock or a blocking stream backend.
 */
#ifndef T_RAN_DRIVER_H
#define T_RAN_DRIVER_H

#include <stddef.h>
#include <stdint.h>

#include "t_ran_ring.h"

#ifdef __cplusplus
extern "C" {
#endif

#define T_RAN_VERSION 0x00010200u
#define T_RAN_DRIVER_VERSION "v1.2.2"

#define T_RAN_REG_VERSION       0x00u
#define T_RAN_REG_CONTROL       0x04u
#define T_RAN_REG_STATUS        0x08u
#define T_RAN_REG_ERROR_CODE    0x0Cu
#define T_RAN_REG_IN1           0x10u
#define T_RAN_REG_OUT1          0x14u
#define T_RAN_REG_IN2           0x18u
#define T_RAN_REG_OUT2          0x1Cu
#define T_RAN_REG_SCALE1        0x20u
#define T_RAN_REG_QUANT1        0x24u
#define T_RAN_REG_SCALE2        0x28u
#define T_RAN_REG_QUANT2        0x2Cu
#define T_RAN_REG_BIAS_OFFSET   0x30u
#define T_RAN_REG_CYCLES        0x34u
#define T_RAN_REG_BYTES_IN       0x38u
#define T_RAN_REG_BYTES_OUT      0x3Cu
#define T_RAN_REG_BRIDGE_BYTES   0x40u
#define T_RAN_REG_STALL_L1       0x44u
#define T_RAN_REG_STALL_L2       0x48u
#define T_RAN_REG_DIMENSIONS     0x4Cu
#define T_RAN_REG_LOAD_STATUS   0x50u
#define T_RAN_REG_ERROR_HISTORY  0x54u
#define T_RAN_REG_REJECT_COUNTS  0x58u
#define T_RAN_REG_BIAS1_COUNT    0x5Cu
#define T_RAN_REG_BIAS2_COUNT    0x60u
#define T_RAN_REG_DESCRIPTOR_MAGIC 0x64u
#define T_RAN_REG_LOAD_CONTROL  0x68u
#define T_RAN_REG_LOAD_LENGTH   0x6Cu
#define T_RAN_REG_LOAD_CRC      0x70u
#define T_RAN_REG_SESSION_STATUS 0x74u
#define T_RAN_REG_BIAS1_SESSION_COUNT 0x78u
#define T_RAN_REG_BIAS2_SESSION_COUNT 0x7Cu
#define T_RAN_REG_W2_SESSION_COUNT 0x80u
#define T_RAN_REG_IRQ_ENABLE     0x84u
#define T_RAN_REG_IRQ_STATUS     0x88u
#define T_RAN_REG_BIAS1_CRC      0x90u
#define T_RAN_REG_BIAS2_CRC      0x94u
#define T_RAN_REG_W2_CRC         0x98u
#define T_RAN_REG_LOAD_CTRL_REJECT 0x9Cu
#define T_RAN_REG_W_REJECT       0xA0u

#define T_RAN_STATUS_BUSY       (1u << 0)
#define T_RAN_STATUS_DONE       (1u << 1)
#define T_RAN_STATUS_ERROR      (1u << 2)

#define T_RAN_LOAD_ALL_READY    (1u << 0)
#define T_RAN_LOAD_BIAS1_READY  (1u << 4)
#define T_RAN_LOAD_BIAS2_READY  (1u << 5)
#define T_RAN_LOAD_W2_READY     (1u << 6)
#define T_RAN_LOAD_ANY_ACTIVE   (1u << 7)

#define T_RAN_IRQ_DONE          (1u << 0)
#define T_RAN_IRQ_ERROR         (1u << 1)
#define T_RAN_IRQ_LOAD_DONE     (1u << 2)
#define T_RAN_IRQ_LOAD_ERROR    (1u << 3)
#define T_RAN_IRQ_ALL           0x0000000Fu

#define T_RAN_ERR_NONE              0u
#define T_RAN_ERR_INVALID_DIM       1u
#define T_RAN_ERR_DIM_MISMATCH      2u
#define T_RAN_ERR_BIAS_RANGE        3u
#define T_RAN_ERR_STALL             4u
#define T_RAN_ERR_TIMEOUT           5u
#define T_RAN_ERR_OUTPUT            6u
#define T_RAN_ERR_UNSUPPORTED       7u
#define T_RAN_ERR_BIAS_NOT_READY    8u
#define T_RAN_ERR_LOAD_CRC          9u
#define T_RAN_ERR_LOAD_ADDR         10u
#define T_RAN_ERR_LOAD_LENGTH       11u
#define T_RAN_ERR_LOAD_ABORT        12u
#define T_RAN_ERR_W_NOT_READY       13u

typedef enum {
    T_RAN_OK = 0,
    T_RAN_E_PARAM = -1,
    T_RAN_E_BACKEND = -2,
    T_RAN_E_TIMEOUT = -3,
    T_RAN_E_HW_ERROR = -4,
    T_RAN_E_CRC = -5,
    T_RAN_E_ADDR = -6,
    T_RAN_E_LENGTH = -7,
    T_RAN_E_ABORT = -8,
    T_RAN_E_NOT_READY = -9,
    T_RAN_E_UNSUPPORTED = -10,
    T_RAN_E_PROTOCOL = -11,
    T_RAN_E_OVERFLOW = -12
} t_ran_status_t;

typedef enum {
    T_RAN_TARGET_BIAS1 = 0,
    T_RAN_TARGET_BIAS2 = 1,
    T_RAN_TARGET_W2 = 2
} t_ran_target_t;

typedef struct {
    uint16_t in1;
    uint16_t out1;
    uint16_t in2;
    uint16_t out2;
    uint32_t scale1;
    uint8_t shift1;
    uint8_t zero_point1;
    uint32_t scale2;
    uint8_t shift2;
    uint8_t zero_point2;
    uint32_t bias_offset;
} t_ran_config_t;

typedef struct t_ran t_ran_t;

/*
 * Backend operations.
 *
 * read32/write32 are register-bus accesses.  write_load_byte models the
 * separate bias/W byte-load handshake; offset is the absolute byte address
 * seen by the RTL session checker (bias_offset + local offset for bias).
 *
 * recv_output drains one output-stream byte.  timeout_ms is backend-defined;
 * use 0 for a non-blocking attempt and UINT32_MAX for an unbounded wait.
 *
 * wait_irq is optional.  It is used only by t_ran_wait_done_irq().  A real
 * Linux backend can block on an IRQ fd/epoll and return when the IRQ line is
 * asserted.
 */
typedef struct {
    void *ctx;
    int (*read32)(void *ctx, uint32_t addr, uint32_t *value);
    int (*write32)(void *ctx, uint32_t addr, uint32_t value);
    int (*write_load_byte)(void *ctx, uint8_t target,
                           uint32_t offset, uint8_t data);
    int (*recv_output)(void *ctx, uint8_t *data, uint32_t timeout_ms);
    int (*wait_irq)(void *ctx, uint32_t timeout_ms);
} t_ran_ops_t;

struct t_ran {
    const t_ran_ops_t *ops;
    void *ctx;
    uint32_t session_poll_limit;
    uint32_t completion_poll_limit;
};

int t_ran_init(t_ran_t *dev, const t_ran_ops_t *ops);

uint32_t t_ran_crc32(const uint8_t *data, size_t len);

int t_ran_read_reg(t_ran_t *dev, uint32_t addr, uint32_t *value);
int t_ran_write_reg(t_ran_t *dev, uint32_t addr, uint32_t value);
int t_ran_read_version(t_ran_t *dev, uint32_t *version);

int t_ran_set_irq_enable(t_ran_t *dev, uint32_t mask);
int t_ran_clear_irq(t_ran_t *dev, uint32_t mask);
int t_ran_clear_error(t_ran_t *dev);
int t_ran_soft_reset(t_ran_t *dev);

int t_ran_configure(t_ran_t *dev, const t_ran_config_t *cfg);
int t_ran_arm_load(t_ran_t *dev, t_ran_target_t target,
                   uint32_t length, uint32_t expected_crc,
                   int crc_enable);
int t_ran_write_payload(t_ran_t *dev, t_ran_target_t target,
                        const uint8_t *data, size_t len,
                        uint32_t base_offset);
int t_ran_load_bytes(t_ran_t *dev, t_ran_target_t target,
                     const uint8_t *data, size_t len,
                     uint32_t base_offset);
int t_ran_load_model(t_ran_t *dev,
                     const uint8_t *bias1, size_t bias1_len,
                     const uint8_t *bias2, size_t bias2_len,
                     const uint8_t *w2, size_t w2_len,
                     uint32_t bias_offset);

int t_ran_start(t_ran_t *dev);
int t_ran_drain_output(t_ran_t *dev, uint8_t *out, size_t expected_len,
                       uint32_t timeout_ms);

/*
 * Drain stream bytes into a caller-owned byte ring.
 *
 * *received is an in/out accumulator and must be initialized to 0 on the
 * first call.  If the ring becomes full, the function returns
 * T_RAN_E_OVERFLOW without consuming another stream byte; the application
 * must consume the ring and call again with the same accumulated value.
 */
int t_ran_drain_output_to_ring(t_ran_t *dev, t_ran_ring_t *ring,
                               size_t expected_len, size_t *received,
                               uint32_t timeout_ms);

int t_ran_wait_done_poll(t_ran_t *dev, uint32_t max_polls);
int t_ran_wait_done_irq(t_ran_t *dev, uint32_t timeout_ms);

const char *t_ran_strerror(int status);

#ifdef __cplusplus
}
#endif

#endif
