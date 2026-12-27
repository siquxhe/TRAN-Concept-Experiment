/*
 * T-RAN v1.2.2 byte ring buffer.
 *
 * This is a single-producer/single-consumer host-side byte queue.  It models
 * the software side of a DMA/stream ring: the producer is the output drain
 * path and the consumer is the application or DMA completion handler.
 *
 * It is not a hardware DMA descriptor ring and does not implement cache
 * maintenance, ownership bits, scatter-gather, or descriptor completion.
 */
#ifndef T_RAN_RING_H
#define T_RAN_RING_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define T_RAN_RING_OK     0
#define T_RAN_RING_FULL  -1
#define T_RAN_RING_EMPTY -2
#define T_RAN_RING_PARAM -3

typedef struct {
    uint8_t *storage;
    size_t capacity;
    size_t head;   /* next byte to consume */
    size_t tail;   /* next byte to write */
    size_t count;
} t_ran_ring_t;

int t_ran_ring_init(t_ran_ring_t *ring, uint8_t *storage, size_t capacity);
void t_ran_ring_clear(t_ran_ring_t *ring);

size_t t_ran_ring_capacity(const t_ran_ring_t *ring);
size_t t_ran_ring_used(const t_ran_ring_t *ring);
size_t t_ran_ring_free(const t_ran_ring_t *ring);

int t_ran_ring_push(t_ran_ring_t *ring, uint8_t data);
int t_ran_ring_pop(t_ran_ring_t *ring, uint8_t *data);

/*
 * Copy up to len bytes from the ring into dst and remove them.  Returns the
 * number of bytes copied.  A NULL dst with len == 0 is valid and returns 0.
 */
size_t t_ran_ring_pop_buf(t_ran_ring_t *ring, uint8_t *dst, size_t len);

#ifdef __cplusplus
}
#endif

#endif
