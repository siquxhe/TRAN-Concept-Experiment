/*
 * Host-side scatter-gather descriptor-chain model test.
 *
 * This test validates software chain linkage and segmented buffer placement.
 * It does not exercise a real DMA controller, hardware descriptor prefetch,
 * IOMMU translation, cache maintenance, or a Linux scatterlist backend.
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
    int timeout_at;
    int timeout_used;
    int error_at;
    int error_used;
} byte_source_t;

static int byte_source(void *ctx, uint8_t *byte)
{
    byte_source_t *source = (byte_source_t *)ctx;

    if (source == NULL || byte == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    if (source->timeout_at >= 0 && !source->timeout_used &&
        source->pos == (size_t)source->timeout_at) {
        source->timeout_used = 1;
        return T_RAN_DMA_E_TIMEOUT;
    }
    if (source->error_at >= 0 && !source->error_used &&
        source->pos == (size_t)source->error_at) {
        source->error_used = 1;
        return T_RAN_DMA_E_SOURCE;
    }
    if (source->pos >= source->len) {
        return T_RAN_DMA_E_TIMEOUT;
    }

    *byte = source->data[source->pos++];
    return T_RAN_DMA_OK;
}

static void drain_chain(t_ran_dma_ring_t *ring,
                        size_t expected_segments,
                        size_t expected_bytes)
{
    size_t reclaimed = 0u;
    size_t bytes = 0u;

    while (reclaimed < expected_segments) {
        t_ran_dma_desc_t *desc = NULL;
        int rc = t_ran_dma_ring_peek_completed(ring, &desc);

        CHECK(rc == T_RAN_DMA_OK);
        if (rc != T_RAN_DMA_OK || desc == NULL) {
            break;
        }
        CHECK(desc->status == T_RAN_DMA_DESC_DONE);
        CHECK(desc->owner == T_RAN_DMA_OWNER_HW);
        CHECK(desc->transferred == desc->length);
        bytes += desc->transferred;

        CHECK(t_ran_dma_ring_reclaim(ring) == T_RAN_DMA_OK);
        ++reclaimed;
    }

    CHECK(reclaimed == expected_segments);
    CHECK(bytes == expected_bytes);
}

static void test_noncontiguous_segments(void)
{
    enum { CAP = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t b0[2];
    uint8_t b1[4];
    uint8_t b2[3];
    uint8_t *buffers[3] = { b0, b1, b2 };
    const uint32_t lengths[3] = { 2, 4, 3 };
    const uint8_t expected[9] = {
        0x10, 0x11, 0x20, 0x21, 0x22, 0x23, 0x30, 0x31, 0x32
    };
    t_ran_dma_sg_entry_t entries[3];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, sizeof(expected), 0, -1, 0, -1, 0 };
    size_t copied = 0u;
    int i;

    for (i = 0; i < 3; ++i) {
        entries[i].buffer = buffers[i];
        entries[i].capacity = lengths[i];
        entries[i].length = lengths[i];
    }

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_sg_total_length(entries, 3) == 9u);
    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 3, T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_pending(&ring) == 3u);
    CHECK(t_ran_dma_ring_free(&ring) == 1u);

    CHECK(t_ran_dma_engine_run(&engine, 9u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 9u);
    CHECK(engine.completions == 3u);
    CHECK(t_ran_dma_ring_completed(&ring) == 3u);
    CHECK((engine.irq_status & T_RAN_DMA_IRQ_COMPLETE) != 0u);

    for (i = 0; i < 3; ++i) {
        t_ran_dma_desc_t *desc = NULL;
        size_t j;

        CHECK(t_ran_dma_ring_peek_completed(&ring, &desc) ==
              T_RAN_DMA_OK);
        CHECK(desc != NULL);
        CHECK(desc->segment_index == (uint32_t)i);
        CHECK(desc->transferred == lengths[i]);
        CHECK((desc->control & T_RAN_DMA_CTRL_SG) != 0u);
        CHECK((desc->control & T_RAN_DMA_CTRL_IRQ) ==
              (i == 2 ? T_RAN_DMA_CTRL_IRQ : 0u));

        if (i < 2) {
            CHECK(desc->next == (size_t)(i + 1));
        } else {
            CHECK(desc->next == T_RAN_DMA_CHAIN_END);
        }

        for (j = 0; j < lengths[i]; ++j) {
            size_t offset = 0u;
            int k;
            for (k = 0; k < i; ++k) {
                offset += lengths[k];
            }
            CHECK(((uint8_t *)desc->host_buffer)[j] ==
                  expected[offset + j]);
        }

        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    }

    CHECK(t_ran_dma_ring_pending(&ring) == 0u);
    CHECK(t_ran_dma_ring_free(&ring) == CAP);
}

static void test_chain_wrap(void)
{
    enum { CAP = 4 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t old_buffer[1];
    uint8_t b0[2], b1[3], b2[4], b3[3];
    uint8_t *buffers[4] = { b0, b1, b2, b3 };
    const uint32_t lengths[4] = { 2, 3, 4, 3 };
    const uint8_t expected[12] = {
        0x00, 0x01, 0x10, 0x11, 0x12,
        0x20, 0x21, 0x22, 0x23,
        0x30, 0x31, 0x32
    };
    const uint8_t source_bytes[13] = {
        0xff,
        0x00, 0x01, 0x10, 0x11, 0x12,
        0x20, 0x21, 0x22, 0x23,
        0x30, 0x31, 0x32
    };
    t_ran_dma_sg_entry_t entries[4];
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { source_bytes, sizeof(source_bytes), 0, -1, 0, -1, 0 };
    size_t copied = 0u;
    int i;

    for (i = 0; i < 4; ++i) {
        entries[i].buffer = buffers[i];
        entries[i].capacity = lengths[i];
        entries[i].length = lengths[i];
    }

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);

    /* Advance tail/reclaim to index 1 so the next chain wraps at index 0. */
    CHECK(t_ran_dma_ring_submit(
              &ring, old_buffer, sizeof(old_buffer), sizeof(old_buffer),
              0u) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_run(&engine, 1u, &copied) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    CHECK(ring.tail == 1u);
    CHECK(ring.reclaim == 1u);

    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 4, T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);
    CHECK(ring.tail == 1u);
    CHECK(t_ran_dma_ring_pending(&ring) == 4u);

    CHECK(t_ran_dma_engine_run(&engine, 12u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 12u);

    for (i = 0; i < 4; ++i) {
        t_ran_dma_desc_t *desc = NULL;
        size_t expected_index = (size_t)(1 + i) % CAP;
        size_t j;

        CHECK(t_ran_dma_ring_peek_completed(&ring, &desc) ==
              T_RAN_DMA_OK);
        CHECK(desc != NULL);
        CHECK(desc == &descriptors[expected_index]);
        CHECK(desc->segment_index == (uint32_t)i);
        if (i < 3) {
            CHECK(desc->next == (expected_index + 1u) % CAP);
        } else {
            CHECK(desc->next == T_RAN_DMA_CHAIN_END);
        }

        for (j = 0; j < lengths[i]; ++j) {
            size_t offset = 0u;
            int k;
            for (k = 0; k < i; ++k) {
                offset += lengths[k];
            }
            CHECK(((uint8_t *)desc->host_buffer)[j] ==
                  expected[offset + j]);
        }
        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    }

    CHECK(t_ran_dma_ring_pending(&ring) == 0u);
}

static void test_chain_validation(void)
{
    enum { CAP = 3 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t a[4], b[4], c[4];
    t_ran_dma_sg_entry_t entries[2] = {
        { a, sizeof(a), 2u },
        { b, sizeof(b), 3u }
    };
    t_ran_dma_ring_t ring;
    size_t tail_before;
    size_t pending_before;

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_ring_submit_chain(&ring, NULL, 2, 0u) ==
          T_RAN_DMA_E_PARAM);
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 0, 0u) ==
          T_RAN_DMA_E_PARAM);

    entries[1].length = 5u;
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 2, 0u) ==
          T_RAN_DMA_E_PARAM);
    entries[1].length = 3u;

    entries[0].buffer = NULL;
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 2, 0u) ==
          T_RAN_DMA_E_PARAM);
    entries[0].buffer = a;

    tail_before = ring.tail;
    pending_before = ring.pending;
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 2, 0u) ==
          T_RAN_DMA_OK);
    CHECK(ring.tail == (tail_before + 2u) % CAP);
    CHECK(ring.pending == pending_before + 2u);

    /* Fill the remaining descriptor, then a chain cannot fit. */
    CHECK(t_ran_dma_ring_submit(
              &ring, c, sizeof(c), sizeof(c), 0u) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 1, 0u) ==
          T_RAN_DMA_E_FULL);
}

static void test_timeout_resume_across_segments(void)
{
    enum { CAP = 3 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t b0[2], b1[2], b2[2];
    uint8_t *buffers[3] = { b0, b1, b2 };
    t_ran_dma_sg_entry_t entries[3];
    const uint8_t expected[6] = { 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5 };
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, sizeof(expected), 0, 3, 0, -1, 0 };
    size_t copied = 0u;
    int i;

    for (i = 0; i < 3; ++i) {
        entries[i].buffer = buffers[i];
        entries[i].capacity = 2u;
        entries[i].length = 2u;
    }

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 3, T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) ==
          T_RAN_DMA_E_TIMEOUT);
    CHECK(copied == 3u);
    CHECK(descriptors[0].transferred == 2u);
    CHECK(descriptors[0].status == T_RAN_DMA_DESC_DONE);
    CHECK(descriptors[1].transferred == 1u);
    CHECK(descriptors[1].status == 0u);
    CHECK(descriptors[2].transferred == 0u);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 3u);
    drain_chain(&ring, 3, 6);

    CHECK(memcmp(b0, expected, 2) == 0);
    CHECK(memcmp(b1, expected + 2, 2) == 0);
    CHECK(memcmp(b2, expected + 4, 2) == 0);
}

static void test_segment_error_stops_chain(void)
{
    enum { CAP = 3 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t b0[2], b1[2], b2[2];
    uint8_t *buffers[3] = { b0, b1, b2 };
    t_ran_dma_sg_entry_t entries[3];
    const uint8_t expected[6] = { 0x10, 0x11, 0x20, 0x21, 0x30, 0x31 };
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, sizeof(expected), 0, -1, 0, 2, 0 };
    size_t copied = 0u;
    int i;

    for (i = 0; i < 3; ++i) {
        entries[i].buffer = buffers[i];
        entries[i].capacity = 2u;
        entries[i].length = 2u;
    }

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit_chain(&ring, entries, 3, 0u) ==
          T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) ==
          T_RAN_DMA_E_SOURCE);
    CHECK(copied == 2u);
    CHECK(descriptors[0].status == T_RAN_DMA_DESC_DONE);
    CHECK(descriptors[1].status == T_RAN_DMA_DESC_ERROR);
    CHECK(descriptors[2].status == 0u);
    CHECK(descriptors[2].transferred == 0u);
    CHECK(engine.in_error != 0);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) ==
          T_RAN_DMA_E_SOURCE);

    /* The completed first segment can be reclaimed before the error one. */
    CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_peek_completed(&ring, NULL) ==
          T_RAN_DMA_E_PARAM);
    {
        t_ran_dma_desc_t *error_desc = NULL;
        CHECK(t_ran_dma_ring_peek_completed(&ring, &error_desc) ==
              T_RAN_DMA_OK);
        CHECK(error_desc != NULL);
        CHECK(error_desc->status == T_RAN_DMA_DESC_ERROR);
        CHECK(t_ran_dma_ring_reclaim(&ring) == T_RAN_DMA_OK);
    }
}

int main(void)
{
    test_noncontiguous_segments();
    test_chain_wrap();
    test_chain_validation();
    test_timeout_resume_across_segments();
    test_segment_error_stops_chain();

    if (failures == 0) {
        printf("C_SG_TEST_PASS segments=3 bytes=9\n");
        return 0;
    }

    printf("C_SG_TEST_FAIL failures=%d\n", failures);
    return 1;
}
