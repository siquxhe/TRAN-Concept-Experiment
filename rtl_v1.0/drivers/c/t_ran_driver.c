/*
 * T-RAN v1.2.1 transport-independent host driver implementation.
 */
#include "t_ran_driver.h"

#include <stddef.h>

static int read_reg(t_ran_t *dev, uint32_t addr, uint32_t *value)
{
    if (dev == NULL || dev->ops == NULL || dev->ops->read32 == NULL ||
        value == NULL) {
        return T_RAN_E_PARAM;
    }
    return dev->ops->read32(dev->ctx, addr, value);
}

static int write_reg(t_ran_t *dev, uint32_t addr, uint32_t value)
{
    if (dev == NULL || dev->ops == NULL || dev->ops->write32 == NULL) {
        return T_RAN_E_PARAM;
    }
    return dev->ops->write32(dev->ctx, addr, value);
}

static int map_hw_error(uint32_t code)
{
    switch (code) {
    case T_RAN_ERR_LOAD_CRC:
        return T_RAN_E_CRC;
    case T_RAN_ERR_LOAD_ADDR:
        return T_RAN_E_ADDR;
    case T_RAN_ERR_LOAD_LENGTH:
        return T_RAN_E_LENGTH;
    case T_RAN_ERR_LOAD_ABORT:
        return T_RAN_E_ABORT;
    case T_RAN_ERR_BIAS_NOT_READY:
    case T_RAN_ERR_W_NOT_READY:
        return T_RAN_E_NOT_READY;
    default:
        return T_RAN_E_HW_ERROR;
    }
}

static int read_error_code(t_ran_t *dev, uint32_t *code)
{
    int rc;
    uint32_t value = 0;

    if (code == NULL) {
        return T_RAN_E_PARAM;
    }
    rc = read_reg(dev, T_RAN_REG_ERROR_CODE, &value);
    if (rc != T_RAN_OK) {
        return rc;
    }
    *code = value & 0xFFu;
    return T_RAN_OK;
}

static int wait_session_ready(t_ran_t *dev, t_ran_target_t target)
{
    uint32_t i;
    uint32_t status = 0;
    uint32_t shift;
    int rc;

    if (target > T_RAN_TARGET_W2) {
        return T_RAN_E_PARAM;
    }
    shift = (uint32_t)target * 4u;

    for (i = 0; i < dev->session_poll_limit; ++i) {
        rc = read_reg(dev, T_RAN_REG_SESSION_STATUS, &status);
        if (rc != T_RAN_OK) {
            return rc;
        }

        if ((status & (1u << (shift + 3u))) != 0u) {
            uint32_t code = 0;
            int erc = read_error_code(dev, &code);
            if (erc == T_RAN_OK) {
                return map_hw_error(code);
            }
            return erc;
        }

        if ((status & (1u << shift)) != 0u) {
            return T_RAN_OK;
        }
    }

    return T_RAN_E_TIMEOUT;
}

int t_ran_init(t_ran_t *dev, const t_ran_ops_t *ops)
{
    if (dev == NULL || ops == NULL || ops->read32 == NULL ||
        ops->write32 == NULL || ops->write_load_byte == NULL ||
        ops->recv_output == NULL) {
        return T_RAN_E_PARAM;
    }

    dev->ops = ops;
    dev->ctx = ops->ctx;
    dev->session_poll_limit = 1000000u;
    dev->completion_poll_limit = 1000000u;
    return T_RAN_OK;
}

uint32_t t_ran_crc32(const uint8_t *data, size_t len)
{
    uint32_t crc = 0xFFFFFFFFu;
    size_t i;
    unsigned bit;

    if (data == NULL && len != 0u) {
        return 0u;
    }

    for (i = 0; i < len; ++i) {
        crc ^= (uint32_t)data[i];
        for (bit = 0; bit < 8u; ++bit) {
            if ((crc & 1u) != 0u) {
                crc = (crc >> 1) ^ 0xEDB88320u;
            } else {
                crc >>= 1;
            }
        }
    }
    return crc ^ 0xFFFFFFFFu;
}

int t_ran_read_reg(t_ran_t *dev, uint32_t addr, uint32_t *value)
{
    return read_reg(dev, addr, value);
}

int t_ran_write_reg(t_ran_t *dev, uint32_t addr, uint32_t value)
{
    return write_reg(dev, addr, value);
}

int t_ran_read_version(t_ran_t *dev, uint32_t *version)
{
    return read_reg(dev, T_RAN_REG_VERSION, version);
}

int t_ran_set_irq_enable(t_ran_t *dev, uint32_t mask)
{
    return write_reg(dev, T_RAN_REG_IRQ_ENABLE, mask);
}

int t_ran_clear_irq(t_ran_t *dev, uint32_t mask)
{
    return write_reg(dev, T_RAN_REG_IRQ_STATUS, mask);
}

int t_ran_clear_error(t_ran_t *dev)
{
    return write_reg(dev, T_RAN_REG_CONTROL, 0x04u);
}

int t_ran_soft_reset(t_ran_t *dev)
{
    return write_reg(dev, T_RAN_REG_CONTROL, 0x02u);
}

int t_ran_configure(t_ran_t *dev, const t_ran_config_t *cfg)
{
    int rc;

    if (cfg == NULL) {
        return T_RAN_E_PARAM;
    }

    rc = write_reg(dev, T_RAN_REG_IN1, cfg->in1);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_OUT1, cfg->out1);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_IN2, cfg->in2);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_OUT2, cfg->out2);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_SCALE1, cfg->scale1);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_QUANT1,
                   ((uint32_t)cfg->zero_point1 << 8) | cfg->shift1);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_SCALE2, cfg->scale2);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_QUANT2,
                   ((uint32_t)cfg->zero_point2 << 8) | cfg->shift2);
    if (rc != T_RAN_OK) return rc;
    return write_reg(dev, T_RAN_REG_BIAS_OFFSET, cfg->bias_offset);
}

int t_ran_arm_load(t_ran_t *dev, t_ran_target_t target,
                   uint32_t length, uint32_t expected_crc,
                   int crc_enable)
{
    uint32_t control;
    int rc;

    if (target > T_RAN_TARGET_W2 || length == 0u) {
        return T_RAN_E_PARAM;
    }

    rc = write_reg(dev, T_RAN_REG_LOAD_LENGTH, length);
    if (rc != T_RAN_OK) return rc;
    rc = write_reg(dev, T_RAN_REG_LOAD_CRC, expected_crc);
    if (rc != T_RAN_OK) return rc;

    control = 0x00000001u;
    control |= ((uint32_t)target & 0x3u) << 1;
    if (crc_enable) {
        control |= 0x00000100u;
    }
    return write_reg(dev, T_RAN_REG_LOAD_CONTROL, control);
}

int t_ran_write_payload(t_ran_t *dev, t_ran_target_t target,
                        const uint8_t *data, size_t len,
                        uint32_t base_offset)
{
    size_t i;
    int rc;

    if (data == NULL && len != 0u) {
        return T_RAN_E_PARAM;
    }
    if (target > T_RAN_TARGET_W2) {
        return T_RAN_E_PARAM;
    }

    for (i = 0; i < len; ++i) {
        rc = dev->ops->write_load_byte(
            dev->ctx, (uint8_t)target,
            base_offset + (uint32_t)i, data[i]);
        if (rc != T_RAN_OK) {
            return rc;
        }
    }

    return wait_session_ready(dev, target);
}

int t_ran_load_bytes(t_ran_t *dev, t_ran_target_t target,
                    const uint8_t *data, size_t len,
                    uint32_t base_offset)
{
    uint32_t crc;
    int rc;

    if (data == NULL || len == 0u) {
        return T_RAN_E_PARAM;
    }

    crc = t_ran_crc32(data, len);
    rc = t_ran_arm_load(dev, target, (uint32_t)len, crc, 1);
    if (rc != T_RAN_OK) {
        return rc;
    }
    return t_ran_write_payload(dev, target, data, len, base_offset);
}

int t_ran_load_model(t_ran_t *dev,
                     const uint8_t *bias1, size_t bias1_len,
                     const uint8_t *bias2, size_t bias2_len,
                     const uint8_t *w2, size_t w2_len,
                     uint32_t bias_offset)
{
    int rc;

    rc = write_reg(dev, T_RAN_REG_BIAS_OFFSET, bias_offset);
    if (rc != T_RAN_OK) return rc;

    rc = t_ran_load_bytes(dev, T_RAN_TARGET_BIAS1,
                          bias1, bias1_len, bias_offset);
    if (rc != T_RAN_OK) return rc;

    rc = t_ran_load_bytes(dev, T_RAN_TARGET_BIAS2,
                          bias2, bias2_len, bias_offset);
    if (rc != T_RAN_OK) return rc;

    return t_ran_load_bytes(dev, T_RAN_TARGET_W2,
                            w2, w2_len, 0u);
}

int t_ran_start(t_ran_t *dev)
{
    return write_reg(dev, T_RAN_REG_CONTROL, 0x00000001u);
}

int t_ran_drain_output(t_ran_t *dev, uint8_t *out, size_t expected_len,
                       uint32_t timeout_ms)
{
    size_t i;
    int rc;

    if (out == NULL || expected_len == 0u) {
        return T_RAN_E_PARAM;
    }
    if (dev->ops->recv_output == NULL) {
        return T_RAN_E_UNSUPPORTED;
    }

    for (i = 0; i < expected_len; ++i) {
        rc = dev->ops->recv_output(dev->ctx, &out[i], timeout_ms);
        if (rc != T_RAN_OK) {
            return rc;
        }
    }
    return T_RAN_OK;
}

int t_ran_drain_output_to_ring(t_ran_t *dev, t_ran_ring_t *ring,
                               size_t expected_len, size_t *received,
                               uint32_t timeout_ms)
{
    int rc;

    if (dev == NULL || ring == NULL || received == NULL ||
        expected_len == 0u) {
        return T_RAN_E_PARAM;
    }
    if (dev->ops == NULL || dev->ops->recv_output == NULL) {
        return T_RAN_E_UNSUPPORTED;
    }
    if (*received > expected_len) {
        return T_RAN_E_PARAM;
    }

    while (*received < expected_len) {
        uint8_t byte;

        if (t_ran_ring_free(ring) == 0u) {
            return T_RAN_E_OVERFLOW;
        }

        rc = dev->ops->recv_output(dev->ctx, &byte, timeout_ms);
        if (rc != T_RAN_OK) {
            return rc;
        }

        rc = t_ran_ring_push(ring, byte);
        if (rc != T_RAN_RING_OK) {
            /* The free-space check above makes this unreachable for a
             * single producer, but keep the contract explicit. */
            return T_RAN_E_OVERFLOW;
        }
        (*received)++;
    }

    return T_RAN_OK;
}

static int completion_from_status(t_ran_t *dev, uint32_t status)
{
    if ((status & T_RAN_STATUS_ERROR) != 0u) {
        uint32_t code = 0;
        int rc = read_error_code(dev, &code);
        if (rc == T_RAN_OK) {
            return map_hw_error(code);
        }
        return rc;
    }
    if ((status & T_RAN_STATUS_DONE) != 0u) {
        return T_RAN_OK;
    }
    return T_RAN_E_TIMEOUT;
}

int t_ran_wait_done_poll(t_ran_t *dev, uint32_t max_polls)
{
    uint32_t i;
    uint32_t status = 0;
    int rc;

    for (i = 0; i < max_polls; ++i) {
        rc = read_reg(dev, T_RAN_REG_STATUS, &status);
        if (rc != T_RAN_OK) {
            return rc;
        }
        rc = completion_from_status(dev, status);
        if (rc != T_RAN_E_TIMEOUT) {
            return rc;
        }
    }
    return T_RAN_E_TIMEOUT;
}

int t_ran_wait_done_irq(t_ran_t *dev, uint32_t timeout_ms)
{
    uint32_t status = 0;
    int rc;

    if (dev->ops->wait_irq == NULL) {
        return T_RAN_E_UNSUPPORTED;
    }

    rc = dev->ops->wait_irq(dev->ctx, timeout_ms);
    if (rc != T_RAN_OK) {
        return rc;
    }

    rc = read_reg(dev, T_RAN_REG_STATUS, &status);
    if (rc != T_RAN_OK) {
        return rc;
    }
    return completion_from_status(dev, status);
}

const char *t_ran_strerror(int status)
{
    switch (status) {
    case T_RAN_OK: return "ok";
    case T_RAN_E_PARAM: return "invalid parameter";
    case T_RAN_E_BACKEND: return "backend I/O error";
    case T_RAN_E_TIMEOUT: return "timeout";
    case T_RAN_E_HW_ERROR: return "hardware error";
    case T_RAN_E_CRC: return "load CRC mismatch";
    case T_RAN_E_ADDR: return "load address sequence error";
    case T_RAN_E_LENGTH: return "load length error";
    case T_RAN_E_ABORT: return "load aborted";
    case T_RAN_E_NOT_READY: return "model not ready";
    case T_RAN_E_UNSUPPORTED: return "unsupported operation";
    case T_RAN_E_PROTOCOL: return "protocol error";
    case T_RAN_E_OVERFLOW: return "output ring full";
    default: return "unknown T-RAN driver error";
    }
}
