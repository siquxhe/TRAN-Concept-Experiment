/*
 * T-RAN v1.2.5 host-side DMA descriptor-ring, scatter-gather chain, and
 * software recovery model.
 *
 * This is a functional software model of a descriptor-based output DMA path.
 * It validates descriptor ownership, completion/reclaim ordering, ring wrap,
 * backpressure, byte-source resume, chained buffers, segment errors, and
 * host-driven recovery.
 * It is not a real DMA engine, hardware descriptor format, hardware
 * scatter-gather implementation, cache-maintenance layer, or Linux DMA driver.
 */
#ifndef T_RAN_DMA_H
#define T_RAN_DMA_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define T_RAN_DMA_OWNER_HOST 0u
#define T_RAN_DMA_OWNER_HW   1u

#define T_RAN_DMA_DESC_DONE    0x00000001u
#define T_RAN_DMA_DESC_ERROR   0x00000002u
#define T_RAN_DMA_DESC_ABORTED 0x00000004u
#define T_RAN_DMA_CTRL_IRQ     0x00000001u
#define T_RAN_DMA_CTRL_SG      0x00000002u

#define T_RAN_DMA_IRQ_COMPLETE 0x00000001u
#define T_RAN_DMA_IRQ_ERROR    0x00000002u

#define T_RAN_DMA_CHAIN_END ((size_t)-1)

typedef enum {
    T_RAN_DMA_OK = 0,
    T_RAN_DMA_E_PARAM = -1,
    T_RAN_DMA_E_FULL = -2,
    T_RAN_DMA_E_EMPTY = -3,
    T_RAN_DMA_E_NOT_READY = -4,
    T_RAN_DMA_E_SOURCE = -5,
    T_RAN_DMA_E_TIMEOUT = -6,
    T_RAN_DMA_E_CHAIN = -7,
    T_RAN_DMA_E_ABORT = -8
} t_ran_dma_status_t;

typedef struct {
    /*
     * In a real driver, dma_address is the device-visible physical/bus address
     * and host_buffer is only the CPU mapping used by this simulation model.
     */
    uintptr_t dma_address;
    void *host_buffer;
    uint32_t capacity;
    uint32_t length;
    uint32_t transferred;
    uint32_t status;
    uint32_t control;
    uint32_t owner;

    /*
     * Software chain linkage.  T_RAN_DMA_CHAIN_END marks the final segment.
     * Real hardware may use a different physical descriptor layout and may
     * prefetch descriptors; this field is not a register definition.
     */
    size_t next;
    uint32_t segment_index;
} t_ran_dma_desc_t;

typedef struct {
    void *buffer;
    uint32_t capacity;
    uint32_t length;
} t_ran_dma_sg_entry_t;

typedef struct {
    t_ran_dma_desc_t *descriptors;
    size_t capacity;
    size_t head;          /* Next descriptor for the DMA engine. */
    size_t tail;          /* Next descriptor submitted by the host. */
    size_t reclaim;       /* Next completed descriptor the host may reclaim. */
    size_t pending;       /* Submitted descriptors not yet reclaimed. */
    size_t completed;     /* DMA-completed descriptors awaiting reclaim. */
} t_ran_dma_ring_t;

typedef int (*t_ran_dma_source_fn)(void *ctx, uint8_t *byte);

typedef struct {
    t_ran_dma_ring_t *ring;
    t_ran_dma_source_fn source;
    void *source_ctx;
    uint32_t bytes_copied;
    uint32_t completions;
    uint32_t irq_status;
    uint32_t error_code;
    int in_error;
} t_ran_dma_engine_t;

typedef struct {
    size_t failed_segment;
    uint32_t transferred;
    uint32_t error_code;
    size_t completed_segments;
    size_t canceled_segments;
    size_t retry_segments;
} t_ran_dma_recovery_info_t;

int t_ran_dma_ring_init(t_ran_dma_ring_t *ring,
                        t_ran_dma_desc_t *descriptors,
                        size_t capacity);
void t_ran_dma_ring_clear(t_ran_dma_ring_t *ring);

size_t t_ran_dma_ring_capacity(const t_ran_dma_ring_t *ring);
size_t t_ran_dma_ring_free(const t_ran_dma_ring_t *ring);
size_t t_ran_dma_ring_pending(const t_ran_dma_ring_t *ring);
size_t t_ran_dma_ring_completed(const t_ran_dma_ring_t *ring);

int t_ran_dma_ring_submit(t_ran_dma_ring_t *ring,
                          void *host_buffer,
                          uint32_t capacity,
                          uint32_t length,
                          uint32_t control);

size_t t_ran_dma_sg_total_length(const t_ran_dma_sg_entry_t *entries,
                                 size_t count);

int t_ran_dma_ring_submit_chain(t_ran_dma_ring_t *ring,
                                const t_ran_dma_sg_entry_t *entries,
                                size_t count,
                                uint32_t control);

int t_ran_dma_ring_cancel_unstarted(t_ran_dma_ring_t *ring,
                                   size_t *canceled);

int t_ran_dma_sg_build_retry(const t_ran_dma_sg_entry_t *entries,
                            size_t count,
                            size_t failed_index,
                            uint32_t transferred,
                            t_ran_dma_sg_entry_t *retry,
                            size_t retry_capacity,
                            size_t *retry_count);

int t_ran_dma_recover_failed_chain(
    t_ran_dma_ring_t *ring,
    t_ran_dma_engine_t *engine,
    const t_ran_dma_sg_entry_t *entries,
    size_t count,
    t_ran_dma_sg_entry_t *retry,
    size_t retry_capacity,
    t_ran_dma_recovery_info_t *info);

int t_ran_dma_ring_peek_completed(const t_ran_dma_ring_t *ring,
                                  t_ran_dma_desc_t **desc);
int t_ran_dma_ring_reclaim(t_ran_dma_ring_t *ring);

int t_ran_dma_engine_init(t_ran_dma_engine_t *engine,
                          t_ran_dma_ring_t *ring,
                          t_ran_dma_source_fn source,
                          void *source_ctx);
int t_ran_dma_engine_run(t_ran_dma_engine_t *engine,
                         size_t max_bytes,
                         size_t *copied);
int t_ran_dma_engine_abort_current(t_ran_dma_engine_t *engine,
                                   uint32_t error_code);
int t_ran_dma_engine_clear_error(t_ran_dma_engine_t *engine);
int t_ran_dma_engine_clear_irq(t_ran_dma_engine_t *engine, uint32_t mask);
const char *t_ran_dma_strerror(int status);

#ifdef __cplusplus
}
#endif

#endif
