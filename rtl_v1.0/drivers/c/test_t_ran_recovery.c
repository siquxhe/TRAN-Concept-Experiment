/*
 * Host-side DMA scatter-gather chain recovery test.
 *
 * This test validates a software recovery policy after source errors and
 * host-initiated abort of a partially transferred segment.  It does not model
 * hardware DMA abort, reset, descriptor prefetch, IOMMU, cache maintenance,
 * Linux DMA recovery, or a real interrupt controller.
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

static void drain_segments(t_ran_dma_ring_t *ring,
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
        CHECK(desc->transferred == desc->length);
        bytes += desc->transferred;
        CHECK(t_ran_dma_ring_reclaim(ring) == T_RAN_DMA_OK);
        ++reclaimed;
    }

    CHECK(reclaimed == expected_segments);
    CHECK(bytes == expected_bytes);
}

static void test_source_error_recovers_remaining(void)
{
    enum { CAP = 3 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t b0[2], b1[2], b2[2];
    uint8_t *buffers[3] = { b0, b1, b2 };
    const uint32_t lengths[3] = { 2, 2, 2 };
    const uint8_t expected[6] = {
        0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5
    };
    t_ran_dma_sg_entry_t entries[3];
    t_ran_dma_sg_entry_t retry[3];
    t_ran_dma_recovery_info_t info;
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, sizeof(expected), 0, -1, 0, 2, 0 };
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
    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 3, T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) ==
          T_RAN_DMA_E_SOURCE);
    CHECK(copied == 2u);
    CHECK(engine.in_error != 0);
    CHECK(descriptors[0].status == T_RAN_DMA_DESC_DONE);
    CHECK(descriptors[1].status == T_RAN_DMA_DESC_ERROR);
    CHECK(descriptors[1].transferred == 0u);
    CHECK(descriptors[2].status == 0u);

    /* A too-small retry array must not mutate the failed chain state. */
    CHECK(t_ran_dma_recover_failed_chain(
              &ring, &engine, entries, 3, retry, 0, &info) ==
          T_RAN_DMA_E_FULL);
    CHECK(engine.in_error != 0);
    CHECK(t_ran_dma_ring_pending(&ring) == 3u);
    CHECK(t_ran_dma_ring_completed(&ring) == 2u);

    CHECK(t_ran_dma_recover_failed_chain(
              &ring, &engine, entries, 3, retry, 3, &info) ==
          T_RAN_DMA_OK);
    CHECK(info.failed_segment == 1u);
    CHECK(info.transferred == 0u);
    CHECK(info.error_code == (uint32_t)T_RAN_DMA_E_SOURCE);
    CHECK(info.completed_segments == 2u);
    CHECK(info.canceled_segments == 1u);
    CHECK(info.retry_segments == 2u);
    CHECK(engine.in_error == 0);
    CHECK(engine.error_code == 0u);
    CHECK(t_ran_dma_ring_pending(&ring) == 0u);
    CHECK(t_ran_dma_ring_completed(&ring) == 0u);

    CHECK(retry[0].buffer == b1);
    CHECK(retry[0].length == 2u);
    CHECK(retry[1].buffer == b2);
    CHECK(retry[1].length == 2u);

    CHECK(t_ran_dma_ring_submit_chain(
              &ring, retry, info.retry_segments,
              T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_run(&engine, 4u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 4u);
    drain_segments(&ring, 2, 4);

    CHECK(memcmp(b0, expected, 2) == 0);
    CHECK(memcmp(b1, expected + 2, 2) == 0);
    CHECK(memcmp(b2, expected + 4, 2) == 0);
}

static void test_partial_transfer_abort_and_retry(void)
{
    enum { CAP = 3 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t b0[2], b1[2], b2[2];
    uint8_t *buffers[3] = { b0, b1, b2 };
    const uint32_t lengths[3] = { 2, 2, 2 };
    const uint8_t expected[6] = {
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15
    };
    t_ran_dma_sg_entry_t entries[3];
    t_ran_dma_sg_entry_t retry[3];
    t_ran_dma_recovery_info_t info;
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { expected, sizeof(expected), 0, 3, 0, -1, 0 };
    size_t copied = 0u;
    size_t canceled = 99u;
    int i;

    for (i = 0; i < 3; ++i) {
        entries[i].buffer = buffers[i];
        entries[i].capacity = lengths[i];
        entries[i].length = lengths[i];
    }

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 3, T_RAN_DMA_CTRL_IRQ) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_engine_run(&engine, 6u, &copied) ==
          T_RAN_DMA_E_TIMEOUT);
    CHECK(copied == 3u);
    CHECK(descriptors[0].status == T_RAN_DMA_DESC_DONE);
    CHECK(descriptors[1].transferred == 1u);
    CHECK(descriptors[1].status == 0u);

    /* The active partial segment cannot be canceled without aborting it. */
    CHECK(t_ran_dma_ring_cancel_unstarted(&ring, &canceled) ==
          T_RAN_DMA_E_NOT_READY);
    CHECK(canceled == 99u);
    CHECK(t_ran_dma_ring_pending(&ring) == 3u);

    CHECK(t_ran_dma_engine_abort_current(
              &engine, (uint32_t)T_RAN_DMA_E_ABORT) == T_RAN_DMA_OK);
    CHECK(engine.in_error != 0);
    CHECK(descriptors[1].status == T_RAN_DMA_DESC_ERROR);

    CHECK(t_ran_dma_recover_failed_chain(
              &ring, &engine, entries, 3, retry, 3, &info) ==
          T_RAN_DMA_OK);
    CHECK(info.failed_segment == 1u);
    CHECK(info.transferred == 1u);
    CHECK(info.error_code == (uint32_t)T_RAN_DMA_E_ABORT);
    CHECK(info.completed_segments == 2u);
    CHECK(info.canceled_segments == 1u);
    CHECK(info.retry_segments == 2u);

    CHECK(retry[0].buffer == (uint8_t *)b1 + 1);
    CHECK(retry[0].capacity == 1u);
    CHECK(retry[0].length == 1u);
    CHECK(retry[1].buffer == b2);
    CHECK(retry[1].capacity == 2u);
    CHECK(retry[1].length == 2u);

    CHECK(t_ran_dma_ring_submit_chain(
              &ring, retry, info.retry_segments, 0u) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_run(&engine, 3u, &copied) == T_RAN_DMA_OK);
    CHECK(copied == 3u);
    drain_segments(&ring, 2, 3);

    CHECK(memcmp(b0, expected, 2) == 0);
    CHECK(memcmp(b1, expected + 2, 2) == 0);
    CHECK(memcmp(b2, expected + 4, 2) == 0);
}

static void test_retry_remainder_helpers(void)
{
    uint8_t storage[3][4];
    t_ran_dma_sg_entry_t entries[3] = {
        { storage[0], 4, 2 },
        { storage[1], 4, 4 },
        { storage[2], 4, 3 }
    };
    t_ran_dma_sg_entry_t retry[3];
    size_t retry_count = 99u;

    CHECK(t_ran_dma_sg_build_retry(
              entries, 3, 1, 4, retry, 3, &retry_count) ==
          T_RAN_DMA_OK);
    CHECK(retry_count == 1u);
    CHECK(retry[0].buffer == storage[2]);
    CHECK(retry[0].length == 3u);

    retry_count = 99u;
    CHECK(t_ran_dma_sg_build_retry(
              entries, 3, 1, 1, retry, 3, &retry_count) ==
          T_RAN_DMA_OK);
    CHECK(retry_count == 2u);
    CHECK(retry[0].buffer == (uint8_t *)storage[1] + 1);
    CHECK(retry[0].capacity == 3u);
    CHECK(retry[0].length == 3u);
    CHECK(retry[1].buffer == storage[2]);

    CHECK(t_ran_dma_sg_build_retry(
              entries, 3, 1, 5, retry, 3, &retry_count) ==
          T_RAN_DMA_E_PARAM);
    CHECK(t_ran_dma_sg_build_retry(
              entries, 3, 1, 0, retry, 1, &retry_count) ==
          T_RAN_DMA_E_FULL);
    CHECK(t_ran_dma_sg_build_retry(
              entries, 3, 3, 0, retry, 3, &retry_count) ==
          T_RAN_DMA_E_PARAM);
}

static void test_recovery_requires_error_state(void)
{
    enum { CAP = 2 };
    t_ran_dma_desc_t descriptors[CAP];
    uint8_t buffer[4];
    t_ran_dma_sg_entry_t entries[1] = {
        { buffer, sizeof(buffer), sizeof(buffer) }
    };
    t_ran_dma_sg_entry_t retry[1];
    t_ran_dma_recovery_info_t info;
    t_ran_dma_ring_t ring;
    t_ran_dma_engine_t engine;
    byte_source_t source = { buffer, sizeof(buffer), 0, -1, 0, -1, 0 };

    CHECK(t_ran_dma_ring_init(&ring, descriptors, CAP) == T_RAN_DMA_OK);
    CHECK(t_ran_dma_engine_init(&engine, &ring, byte_source, &source) ==
          T_RAN_DMA_OK);
    CHECK(t_ran_dma_ring_submit_chain(
              &ring, entries, 1, 0u) == T_RAN_DMA_OK);

    CHECK(t_ran_dma_recover_failed_chain(
              &ring, &engine, entries, 1, retry, 1, &info) ==
          T_RAN_DMA_E_NOT_READY);
    CHECK(t_ran_dma_ring_pending(&ring) == 1u);
    CHECK(t_ran_dma_ring_completed(&ring) == 0u);
}

int main(void)
{
    test_source_error_recovers_remaining();
    test_partial_transfer_abort_and_retry();
    test_retry_remainder_helpers();
    test_recovery_requires_error_state();

    if (failures == 0) {
        printf("C_RECOVERY_TEST_PASS source_error=1 partial_abort=1 remainder=1\n");
        return 0;
    }

    printf("C_RECOVERY_TEST_FAIL failures=%d\n", failures);
    return 1;
}
