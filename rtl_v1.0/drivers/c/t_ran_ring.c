/*
 * T-RAN v1.2.2 host-side SPSC byte ring implementation.
 */
#include "t_ran_ring.h"

#include <stddef.h>

int t_ran_ring_init(t_ran_ring_t *ring, uint8_t *storage, size_t capacity)
{
    if (ring == NULL || storage == NULL || capacity == 0u) {
        return T_RAN_RING_PARAM;
    }

    ring->storage = storage;
    ring->capacity = capacity;
    ring->head = 0u;
    ring->tail = 0u;
    ring->count = 0u;
    return T_RAN_RING_OK;
}

void t_ran_ring_clear(t_ran_ring_t *ring)
{
    if (ring == NULL) {
        return;
    }
    ring->head = 0u;
    ring->tail = 0u;
    ring->count = 0u;
}

size_t t_ran_ring_capacity(const t_ran_ring_t *ring)
{
    return (ring == NULL) ? 0u : ring->capacity;
}

size_t t_ran_ring_used(const t_ran_ring_t *ring)
{
    return (ring == NULL) ? 0u : ring->count;
}

size_t t_ran_ring_free(const t_ran_ring_t *ring)
{
    if (ring == NULL || ring->capacity == 0u) {
        return 0u;
    }
    return ring->capacity - ring->count;
}

int t_ran_ring_push(t_ran_ring_t *ring, uint8_t data)
{
    if (ring == NULL || ring->storage == NULL || ring->capacity == 0u) {
        return T_RAN_RING_PARAM;
    }
    if (ring->count >= ring->capacity) {
        return T_RAN_RING_FULL;
    }

    ring->storage[ring->tail] = data;
    ring->tail++;
    if (ring->tail == ring->capacity) {
        ring->tail = 0u;
    }
    ring->count++;
    return T_RAN_RING_OK;
}

int t_ran_ring_pop(t_ran_ring_t *ring, uint8_t *data)
{
    uint8_t value;

    if (ring == NULL || data == NULL || ring->storage == NULL ||
        ring->capacity == 0u) {
        return T_RAN_RING_PARAM;
    }
    if (ring->count == 0u) {
        return T_RAN_RING_EMPTY;
    }

    value = ring->storage[ring->head];
    ring->head++;
    if (ring->head == ring->capacity) {
        ring->head = 0u;
    }
    ring->count--;
    *data = value;
    return T_RAN_RING_OK;
}

size_t t_ran_ring_pop_buf(t_ran_ring_t *ring, uint8_t *dst, size_t len)
{
    size_t copied = 0u;
    size_t first_segment;

    if (ring == NULL || dst == NULL || len == 0u ||
        ring->storage == NULL || ring->capacity == 0u) {
        return 0u;
    }

    if (len > ring->count) {
        len = ring->count;
    }
    if (len == 0u) {
        return 0u;
    }

    /* The occupied region is contiguous up to the wrap point. */
    first_segment = ring->capacity - ring->head;
    if (first_segment > len) {
        first_segment = len;
    }

    for (copied = 0u; copied < first_segment; ++copied) {
        dst[copied] = ring->storage[ring->head + copied];
    }

    ring->head += first_segment;
    if (ring->head == ring->capacity) {
        ring->head = 0u;
    }
    ring->count -= first_segment;

    if (copied < len) {
        size_t second = len - copied;
        size_t i;

        for (i = 0u; i < second; ++i) {
            dst[copied + i] = ring->storage[i];
        }
        ring->head = second;
        ring->count -= second;
        copied = len;
    }

    return copied;
}
