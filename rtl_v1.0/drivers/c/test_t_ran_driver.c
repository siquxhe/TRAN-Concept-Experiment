/*
 * Host-side C driver test with a deterministic register/byte-stream mock.
 *
 * This validates the driver transaction state machine and CRC/error
 * recovery.  It is not a VPI test against the Verilog simulator and does not
 * prove a real AXI/DMA/IRQ backend.  The RTL BFM remains the hardware
 * protocol reference.
 */
#include "t_ran_driver.h"

#include <stdio.h>
#include <string.h>

#define MOCK_MEM_CAP 4096u
#define MOCK_OUT_CAP 64u
#define MOCK_REG_COUNT 256u

typedef struct {
    uint32_t reg[MOCK_REG_COUNT];
    uint8_t bias[2][MOCK_MEM_CAP];
    uint8_t w2[MOCK_MEM_CAP];
    uint8_t out[MOCK_OUT_CAP];
    size_t out_len;
    size_t out_idx;

    uint32_t base[3];
    uint32_t expected_len[3];
    uint32_t expected_crc[3];
    uint32_t count[3];
    uint32_t crc[3];
    uint8_t active[3];
    uint8_t ready[3];
    uint8_t done[3];
    uint8_t session_error[3];

    uint32_t error_code;
    uint32_t irq_status;
    int irq_pending;
    int start_count;
} mock_t;

static int failures;

#define CHECK(cond) do { \
    if (!(cond)) { \
        printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        ++failures; \
    } \
} while (0)

static uint32_t reg_read(mock_t *m, uint32_t addr)
{
    if (addr >= MOCK_REG_COUNT * 4u) {
        return 0u;
    }
    return m->reg[addr / 4u];
}

static void reg_write(mock_t *m, uint32_t addr, uint32_t value)
{
    if (addr < MOCK_REG_COUNT * 4u) {
        m->reg[addr / 4u] = value;
    }
}

static void update_session_status(mock_t *m)
{
    uint32_t status = 0;
    int t;

    for (t = 0; t < 3; ++t) {
        uint32_t nibble = 0;
        if (m->ready[t]) nibble |= 1u;
        if (m->active[t]) nibble |= 2u;
        if (m->done[t]) nibble |= 4u;
        if (m->session_error[t]) nibble |= 8u;
        status |= nibble << (4u * t);

        reg_write(m, 0x78u + 4u * (uint32_t)t, m->count[t]);
    }
    reg_write(m, T_RAN_REG_SESSION_STATUS, status);
}

static void update_load_status(mock_t *m)
{
    uint32_t status = 0;
    int any_active = 0;
    int t;

    for (t = 0; t < 3; ++t) {
        if (m->ready[t]) {
            status |= 1u << (4u + t);
        }
        if (m->active[t]) {
            any_active = 1;
        }
    }
    if (m->ready[0] && m->ready[1] && m->ready[2]) {
        status |= T_RAN_LOAD_ALL_READY;
    }
    if (any_active) {
        status |= T_RAN_LOAD_ANY_ACTIVE;
    }
    reg_write(m, T_RAN_REG_LOAD_STATUS, status);
}

static void update_global_status(mock_t *m)
{
    uint32_t status = 0;
    if (m->active[0] || m->active[1] || m->active[2]) {
        status |= T_RAN_STATUS_BUSY;
    }
    if (m->done[0] == 0u && m->start_count > 0 && m->out_idx >= m->out_len &&
        m->error_code == T_RAN_ERR_NONE) {
        /* Done is explicitly set by output drain; keep this conservative. */
    }
    if (m->error_code != T_RAN_ERR_NONE) {
        status |= T_RAN_STATUS_ERROR;
    }
    reg_write(m, T_RAN_REG_STATUS, status);
    reg_write(m, T_RAN_REG_CONTROL, status);
}

static void irq_set(mock_t *m, uint32_t mask)
{
    m->irq_status |= mask;
    reg_write(m, T_RAN_REG_IRQ_STATUS, m->irq_status);
    m->irq_pending = (m->irq_status & reg_read(m, T_RAN_REG_IRQ_ENABLE)) != 0u;
}

static void set_global_error(mock_t *m, uint32_t code)
{
    m->error_code = code;
    reg_write(m, T_RAN_REG_ERROR_CODE, code);
    update_global_status(m);
    irq_set(m, T_RAN_IRQ_ERROR);
}

static void finalize_session(mock_t *m, int target)
{
    uint32_t actual_crc;

    m->active[target] = 0;
    actual_crc = m->crc[target] ^ 0xFFFFFFFFu;

    if (actual_crc != m->expected_crc[target]) {
        m->session_error[target] = 1;
        update_session_status(m);
        update_load_status(m);
        set_global_error(m, T_RAN_ERR_LOAD_CRC);
        irq_set(m, T_RAN_IRQ_LOAD_ERROR);
        return;
    }

    m->ready[target] = 1;
    m->done[target] = 1;
    update_session_status(m);
    update_load_status(m);
    irq_set(m, T_RAN_IRQ_LOAD_DONE);
}

static void mock_init(mock_t *m, const uint8_t *expected, size_t expected_len)
{
    memset(m, 0, sizeof(*m));
    memcpy(m->out, expected, expected_len);
    m->out_len = expected_len;
    m->out_idx = 0;

    reg_write(m, T_RAN_REG_VERSION, T_RAN_VERSION);
    reg_write(m, T_RAN_REG_IRQ_ENABLE, T_RAN_IRQ_ALL);
    reg_write(m, T_RAN_REG_BIAS_OFFSET, 64u);
    update_session_status(m);
    update_load_status(m);
    update_global_status(m);
}

static int mock_read32(void *ctx, uint32_t addr, uint32_t *value)
{
    mock_t *m = (mock_t *)ctx;
    if (value == NULL) {
        return T_RAN_E_PARAM;
    }
    *value = reg_read(m, addr);
    return T_RAN_OK;
}

static int mock_write32(void *ctx, uint32_t addr, uint32_t value)
{
    mock_t *m = (mock_t *)ctx;

    if (addr == T_RAN_REG_IRQ_ENABLE) {
        reg_write(m, addr, value);
        m->irq_pending =
            (m->irq_status & value) != 0u;
        return T_RAN_OK;
    }

    if (addr == T_RAN_REG_IRQ_STATUS) {
        m->irq_status &= ~value;
        reg_write(m, addr, m->irq_status);
        m->irq_pending =
            (m->irq_status & reg_read(m, T_RAN_REG_IRQ_ENABLE)) != 0u;
        return T_RAN_OK;
    }

    if (addr == T_RAN_REG_CONTROL) {
        if ((value & 0x02u) != 0u) {
            mock_init(m, m->out, m->out_len);
            return T_RAN_OK;
        }
        if ((value & 0x04u) != 0u) {
            m->error_code = T_RAN_ERR_NONE;
            m->irq_status &= ~(T_RAN_IRQ_DONE | T_RAN_IRQ_ERROR);
            reg_write(m, T_RAN_REG_ERROR_CODE, 0u);
            reg_write(m, T_RAN_REG_IRQ_STATUS, m->irq_status);
            update_global_status(m);
            m->irq_pending =
                (m->irq_status & reg_read(m, T_RAN_REG_IRQ_ENABLE)) != 0u;
            return T_RAN_OK;
        }
        if ((value & 0x01u) != 0u) {
            uint32_t load_status = reg_read(m, T_RAN_REG_LOAD_STATUS);
            if ((load_status & T_RAN_LOAD_ALL_READY) !=
                T_RAN_LOAD_ALL_READY) {
                set_global_error(m, T_RAN_ERR_BIAS_NOT_READY);
                return T_RAN_OK;
            }
            m->start_count++;
            m->out_idx = 0;
            m->error_code = T_RAN_ERR_NONE;
            update_global_status(m);
            return T_RAN_OK;
        }
    }

    if (addr == T_RAN_REG_LOAD_CONTROL) {
        int target = (int)((value >> 1) & 0x3u);
        if ((value & 0x01u) != 0u) {
            if (m->error_code != T_RAN_ERR_NONE || m->active[target]) {
                uint32_t rejects = reg_read(m, T_RAN_REG_LOAD_CTRL_REJECT);
                reg_write(m, T_RAN_REG_LOAD_CTRL_REJECT, rejects + 1u);
                return T_RAN_OK;
            }
            m->base[target] =
                (target == T_RAN_TARGET_W2) ? 0u :
                reg_read(m, T_RAN_REG_BIAS_OFFSET);
            m->expected_len[target] =
                reg_read(m, T_RAN_REG_LOAD_LENGTH) & 0xFFFFu;
            m->expected_crc[target] =
                reg_read(m, T_RAN_REG_LOAD_CRC);
            m->count[target] = 0;
            m->crc[target] = 0xFFFFFFFFu;
            m->active[target] = 1;
            m->ready[target] = 0;
            m->done[target] = 0;
            m->session_error[target] = 0;
            update_session_status(m);
            update_load_status(m);
        }
        return T_RAN_OK;
    }

    reg_write(m, addr, value);
    return T_RAN_OK;
}

static int mock_write_byte(void *ctx, uint8_t target_u8,
                           uint32_t offset, uint8_t data)
{
    mock_t *m = (mock_t *)ctx;
    int target = (int)target_u8;
    uint32_t expected_offset;

    if (target < 0 || target > 2) {
        return T_RAN_E_PARAM;
    }
    if (!m->active[target] || m->session_error[target]) {
        if (target == T_RAN_TARGET_W2) {
            uint32_t rejects = reg_read(m, T_RAN_REG_W_REJECT);
            reg_write(m, T_RAN_REG_W_REJECT, rejects + (1u << 16));
        } else {
            uint32_t rejects = reg_read(m, T_RAN_REG_REJECT_COUNTS);
            reg_write(m, T_RAN_REG_REJECT_COUNTS, rejects + 1u);
        }
        return T_RAN_OK;
    }

    expected_offset = m->base[target] + m->count[target];
    if (offset != expected_offset) {
        m->session_error[target] = 1;
        update_session_status(m);
        update_load_status(m);
        set_global_error(m, T_RAN_ERR_LOAD_ADDR);
        irq_set(m, T_RAN_IRQ_LOAD_ERROR);
        return T_RAN_OK;
    }

    if (target == T_RAN_TARGET_W2) {
        if (m->count[target] < MOCK_MEM_CAP) {
            m->w2[m->count[target]] = data;
        }
    } else {
        if (m->count[target] < MOCK_MEM_CAP) {
            m->bias[target][m->count[target]] = data;
        }
    }

    m->crc[target] ^= data;
    for (int bit = 0; bit < 8; ++bit) {
        if (m->crc[target] & 1u) {
            m->crc[target] = (m->crc[target] >> 1) ^ 0xEDB88320u;
        } else {
            m->crc[target] >>= 1;
        }
    }
    m->count[target]++;
    reg_write(m, 0x78u + 4u * (uint32_t)target, m->count[target]);

    if (m->count[target] == m->expected_len[target]) {
        finalize_session(m, target);
    }
    return T_RAN_OK;
}

static int mock_recv_output(void *ctx, uint8_t *data, uint32_t timeout_ms)
{
    mock_t *m = (mock_t *)ctx;
    (void)timeout_ms;

    if (m->out_idx >= m->out_len) {
        return T_RAN_E_TIMEOUT;
    }
    *data = m->out[m->out_idx++];

    if (m->out_idx == m->out_len) {
        reg_write(m, T_RAN_REG_STATUS, T_RAN_STATUS_DONE);
        reg_write(m, T_RAN_REG_CONTROL, T_RAN_STATUS_DONE);
        irq_set(m, T_RAN_IRQ_DONE);
    }
    return T_RAN_OK;
}

static int mock_wait_irq(void *ctx, uint32_t timeout_ms)
{
    mock_t *m = (mock_t *)ctx;
    (void)timeout_ms;
    return m->irq_pending ? T_RAN_OK : T_RAN_E_TIMEOUT;
}

static int read_hex_file(const char *path, uint8_t *buf, size_t cap,
                         size_t *len)
{
    FILE *f = fopen(path, "rb");
    unsigned int value;
    size_t n = 0;

    if (f == NULL) {
        return -1;
    }
    while (n < cap && fscanf(f, "%2x", &value) == 1) {
        buf[n++] = (uint8_t)value;
    }
    fclose(f);
    *len = n;
    return n > 0u ? 0 : -1;
}

static int run_case(int use_irq, const uint8_t *bias1, size_t bias1_len,
                    const uint8_t *bias2, size_t bias2_len,
                    const uint8_t *w2, size_t w2_len,
                    const uint8_t *expected, size_t expected_len)
{
    mock_t mock;
    t_ran_ops_t ops = {
        .ctx = &mock,
        .read32 = mock_read32,
        .write32 = mock_write32,
        .write_load_byte = mock_write_byte,
        .recv_output = mock_recv_output,
        .wait_irq = mock_wait_irq
    };
    t_ran_t dev;
    t_ran_config_t cfg = {
        .in1 = 40, .out1 = 40, .in2 = 40, .out2 = 16,
        .scale1 = 128, .shift1 = 0, .zero_point1 = 8,
        .scale2 = 8, .shift2 = 0, .zero_point2 = 8,
        .bias_offset = 64
    };
    uint8_t out[MOCK_OUT_CAP];
    uint32_t code = 0;
    int rc;
    size_t i;

    mock_init(&mock, expected, expected_len);
    CHECK(t_ran_init(&dev, &ops) == T_RAN_OK);
    CHECK(t_ran_set_irq_enable(&dev, T_RAN_IRQ_ALL) == T_RAN_OK);

    /* Wrong expected CRC: hardware reports code 9 and load IRQ bit3. */
    rc = t_ran_arm_load(&dev, T_RAN_TARGET_BIAS1,
                        (uint32_t)bias1_len, 0xDEADBEEFu, 1);
    CHECK(rc == T_RAN_OK);
    rc = t_ran_write_payload(&dev, T_RAN_TARGET_BIAS1,
                             bias1, bias1_len, 64u);
    CHECK(rc == T_RAN_E_CRC);
    CHECK(t_ran_read_reg(&dev, T_RAN_REG_ERROR_CODE, &code) == T_RAN_OK);
    CHECK(code == T_RAN_ERR_LOAD_CRC);
    CHECK(t_ran_clear_error(&dev) == T_RAN_OK);
    CHECK(t_ran_clear_irq(&dev, T_RAN_IRQ_LOAD_ERROR) == T_RAN_OK);

    CHECK(t_ran_configure(&dev, &cfg) == T_RAN_OK);
    rc = t_ran_load_model(&dev, bias1, bias1_len,
                           bias2, bias2_len, w2, w2_len, 64u);
    CHECK(rc == T_RAN_OK);

    CHECK(t_ran_start(&dev) == T_RAN_OK);
    CHECK(t_ran_drain_output(&dev, out, expected_len, 1000u) == T_RAN_OK);

    if (use_irq) {
        rc = t_ran_wait_done_irq(&dev, 1000u);
        CHECK(rc == T_RAN_OK);
    } else {
        rc = t_ran_wait_done_poll(&dev, 1000u);
        CHECK(rc == T_RAN_OK);
    }

    for (i = 0; i < expected_len; ++i) {
        if (out[i] != expected[i]) {
            printf("FAIL output[%zu]=%02x expected=%02x\n",
                   i, out[i], expected[i]);
            ++failures;
        }
    }

    CHECK(t_ran_clear_irq(&dev, T_RAN_IRQ_ALL) == T_RAN_OK);
    return failures;
}

int main(int argc, char **argv)
{
    const char *mem_dir = argc > 1 ? argv[1] : "generated/stream_multipage";
    char path[512];
    uint8_t bias1[MOCK_MEM_CAP], bias2[MOCK_MEM_CAP];
    uint8_t w2[MOCK_MEM_CAP], expected[MOCK_OUT_CAP];
    size_t bias1_len, bias2_len, w2_len, expected_len;

    snprintf(path, sizeof(path), "%s/bias1.hex", mem_dir);
    if (read_hex_file(path, bias1, sizeof(bias1), &bias1_len) != 0) {
        printf("FAIL cannot read %s\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), "%s/bias2.hex", mem_dir);
    if (read_hex_file(path, bias2, sizeof(bias2), &bias2_len) != 0) {
        printf("FAIL cannot read %s\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), "%s/w2.hex", mem_dir);
    if (read_hex_file(path, w2, sizeof(w2), &w2_len) != 0) {
        printf("FAIL cannot read %s\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), "%s/expected.hex", mem_dir);
    if (read_hex_file(path, expected, sizeof(expected), &expected_len) != 0) {
        printf("FAIL cannot read %s\n", path);
        return 1;
    }

    printf("C_DRIVER vectors bias1=%zu bias2=%zu w2=%zu out=%zu\n",
           bias1_len, bias2_len, w2_len, expected_len);

    run_case(0, bias1, bias1_len, bias2, bias2_len,
             w2, w2_len, expected, expected_len);
    run_case(1, bias1, bias1_len, bias2, bias2_len,
             w2, w2_len, expected, expected_len);

    if (failures == 0) {
        printf("C_DRIVER_TEST_PASS\n");
        return 0;
    }
    printf("C_DRIVER_TEST_FAIL failures=%d\n", failures);
    return 1;
}
