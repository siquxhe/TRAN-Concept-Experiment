/*
 * Host-side DMA descriptor-ring model test.
 *
 * This test does not exercise a real DMA controller.  It validates the
 * software ownership/completion state machine and the simulated byte source.
 */
#include "t_ran_dma.h"

#include <stdio.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        ++failures; \
    } \
} while (0)

static int failures;

typedef struct {
    const uint8_t *data;
    size_t len;
    size_t pos;
    int fail_at;
    int failed_once;
} byte_source_t;

static int byte_source(void *ctx, uint8_t *byte)
{
    byte_source_t *source = (byte_source_t *)ctx;

    if (source == NULL || byte == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    if (source->fail_at >= 0 && !source->failed_once &&
        source->pos == (size_t)source->fail_at) {
        source->failed_once = 1;
        return T_RAN_DMA_E_TIMEOUT;
    }
    if (source->pos >= source->len) {
        return T_RAN_DMA_E_TIMEOUT;
    }

    *byte = source->data[source->pos++];
    return T_RAN_DMA_OK;
}

static int submit_chunk(t_ran_dma_ring_t *ring,
                        uint8_t *buffer,
                        uint32_t length)
{
    return t_ran_dma_ring_submit(ring, buffer, length, length,
                                 T_RAN_DMA_CTRL_IRQ);
}

static void test_full_ring_and_reclaim(const uint8_t expected[16])
{
    enum { CAP = 4, CHUNK = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t buffers[CAP][CHUNK];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, 16, 0, -1, 0 };
    size_t copied = 0;
    size_t i;

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_capacity(&ring) == CAP);
    CHECK(t_ran_dma_ring_free(&ring) == CAP);

    for (i = 0; i < CAP; ++i) {
        CHECK(submit_chunk(&ring, buffers[i], CHUNK) == T_RAN_DMA_OK);
    }
    CHECK(t_ran_dma_ring_free(&ring) == 0u);
    CHECK(t_ran_dma_ring_pending(&ring) == CAP);
    CHECK(t_ran_dma_ring_submit(&ring, buffers[0], CHUNK, CHUNK,
                                T_RAN_DMA_CTRL_IRQ) ==
          T_RAN_DMA_E_FULL);

    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_run(&engine, 16u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 16u);
    CHECK(engine.completions == CAP);
    CHECK(t_ran_dma_ring_completed(&ring) == CAP);
    CHECK((engine.irq_status & T_RAN_DMA_IRQ_COMPLETE) != 0u);

    for (i = 0; i < CAP; ++i) {
        t_ran_dma_desc_t *desc = NULL;
        size_t j;

        CHECK(t_ran_dma_ring_peek_completed(&ring, &desc) ==
              T_RAN_DMA_OK);
        CHECK(desc != NULL);
        CHECK(desc->transferred == CHUNK);
        CHECK(desc->status == T_RAN_DMA_DESC_DONE);
        CHECK(desc->owner == T_RAN_DMA_OWNER_HW);

        for (j = 0; j < CHUNK; ++j) {
            CHECK(buffers[i][j] == expected[i * CHUNK + j]);
        }

        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    }

    CHECK(t_ran_dma_ring_completed(&ring) == 0u);
    CHECK(t_ran_dma_ring_pending(&ring) == 0u);
    CHECK(t_ran_dma_ring_free(&ring) == CAP);
    {
        t_ran_dma_desc_t *null_desc = NULL;
        CHECK(t_ran_dma_ring_peek_completed(&ring, &null_desc) ==
              T_RAN_DMA_E_EMPTY);
    }
    CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_E_EMPTY);
}

static void test_wrap_and_slow_reclaim(const uint8_t expected[16])
{
    enum { CAP = 2, CHUNK = 2, BATCHES = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t output[16];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, 16, 0, -1, 0 };
    size_t copied = 0;
    int batch;

    memset(output, 0, sizeof(output));
    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);

    for (batch = 0; batch < BATCHES; ++batch) {
        uint8_t *a = output + batch * CHUNK * 2;
        uint8_t *b = a + CHUNK;

        CHECK(submit_chunk(&ring, a, CHUNK) == T_RAN_DMA_OK);
        CHECK(submit_chunk(&ring, b, CHUNK) == T_RAN_DMA_OK);
        CHECK(t_ran_dma_ring_free(&ring) == 0u);
        CHECK(t_ran_dma_engine_run(&engine, CHUNK * 2u, &copied) ==
              T_RAN_DMA_OK);
        CHECK(copied == CHUNK * 2u);
        CHECK(t_ran_dma_ring_completed(&ring) == CAP);

        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
        CHECK(t_ran_dma_ring_free(&ring) == CAP);
    }

    CHECK(memcmp(output, expected, sizeof(output)) == 0);
}

static void test_descriptor_backpressure(const uint8_t expected[12])
{
    enum { CAP = 2, CHUNK = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t buffers[CAP][CHUNK];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, 12, 0, -1, 0 };
    size_t copied = 0;

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);

    CHECK(submit_chunk(&ring, buffers[0], CHUNK) == T_RAN_DMA_OK);
    CHECK(submit_chunk(&ring, buffers[1], CHUNK) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit(&ring, buffers[0], CHUNK, CHUNK, 0u) ==
          T_RAN_DMA_E_FULL);

    CHECK(t_ran_dma_engine_run(&engine, 8u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 8u);
    CHECK(t_ran_dma_ring_completed(&ring) == 2u);

    /* Reclaiming one completed descriptor makes room for the next batch. */
    CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_free(&ring) == 1u);
    CHECK(submit_chunk(&ring, buffers[0], CHUNK) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, 4u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 4u);
    CHECK(memcmp(buffers[0], expected + 8, CHUNK) == 0);
}

static void test_timeout_resume(const uint8_t expected[4])
{
    enum { CAP = 1, CHUNK = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t buffer[CHUNK];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, 4, 0, 2, 0 };
    size_t copied = 0;

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(submit_chunk(&ring, buffer, CHUNK) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, CHUNK, &copied) ==
          T_RAN_DMA_E_TIMEOUT);
    CHECK(copied == 2u);
    CHECK(descriptors[0].transferred == 2u);
    CHECK(descriptors[0].status == 0u);

    CHECK(t_ran_dma_engine_run(&engine, CHUNK, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 2u);
    CHECK(descriptors[0].transferred == CHUNK);
    CHECK(descriptors[0].status == T_RAN_DMA_DESC_DONE);
    CHECK(memcmp(buffer, expected, CHUNK) == 0);
}

int main(void)
{
    static const uint8_t expected16[16] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f
    };
    static const uint8_t expected12[12] = {
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15,
        0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b
    };
    static const uint8_t expected4[4] = { 0xa0, 0xa1, 0xa2, 0xa3 };

    test_full_ring_and_reclaim(expected16);
    test_wrap_and_slow_reclaim(expected16);
    test_descriptor_backpressure(expected12);
    test_timeout_resume(expected4);

    if (failures == 0) {
        printf("C_DMA_TEST_PASS capacity=4 chunk=4 descriptors=4\n");
        return 0;
    }

    printf("C_DMA_TEST_FAIL failures=%d\n", failures);
    return 1;
}
