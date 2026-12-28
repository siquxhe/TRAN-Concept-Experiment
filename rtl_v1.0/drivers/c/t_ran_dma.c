/*
 * T-RAN v1.2.3 host-side DMA descriptor-ring simulation.
 */
#include "t_ran_dma.h"

#include <stddef.h>

int t_ran_dma_ring_init(t_ran_dma_ring_t *ring,
                        t_ran_dma_desc_t *descriptors,
                        size_t capacity)
{
    if (ring == NULL || descriptors == NULL || capacity == 0u) {
        return T_RAN_DMA_E_PARAM;
    }

    ring->descriptors = descriptors;
    ring->capacity = capacity;
    ring->head = 0u;
    ring->tail = 0u;
    ring->reclaim = 0u;
    ring->pending = 0u;
    ring->completed = 0u;

    for (size_t i = 0; i < capacity; ++i) {
        descriptors[i].dma_address = 0u;
        descriptors[i].host_buffer = NULL;
        descriptors[i].capacity = 0u;
        descriptors[i].length = 0u;
        descriptors[i].transferred = 0u;
        descriptors[i].status = 0u;
        descriptors[i].control = 0u;
        descriptors[i].owner = T_RAN_DMA_OWNER_HOST;
        descriptors[i].next = T_RAN_DMA_CHAIN_END;
        descriptors[i].segment_index = 0u;
    }

    return T_RAN_DMA_OK;
}

void t_ran_dma_ring_clear(t_ran_dma_ring_t *ring)
{
    if (ring == NULL) {
        return;
    }

    for (size_t i = 0; i < ring->capacity; ++i) {
        ring->descriptors[i].dma_address = 0u;
        ring->descriptors[i].host_buffer = NULL;
        ring->descriptors[i].capacity = 0u;
        ring->descriptors[i].length = 0u;
        ring->descriptors[i].transferred = 0u;
        ring->descriptors[i].status = 0u;
        ring->descriptors[i].control = 0u;
        ring->descriptors[i].owner = T_RAN_DMA_OWNER_HOST;
        ring->descriptors[i].next = T_RAN_DMA_CHAIN_END;
        ring->descriptors[i].segment_index = 0u;
    }

    ring->head = 0u;
    ring->tail = 0u;
    ring->reclaim = 0u;
    ring->pending = 0u;
    ring->completed = 0u;
}

size_t t_ran_dma_ring_capacity(const t_ran_dma_ring_t *ring)
{
    return ring == NULL ? 0u : ring->capacity;
}

size_t t_ran_dma_ring_free(const t_ran_dma_ring_t *ring)
{
    if (ring == NULL || ring->capacity == 0u ||
        ring->pending > ring->capacity) {
        return 0u;
    }
    return ring->capacity - ring->pending;
}

size_t t_ran_dma_ring_pending(const t_ran_dma_ring_t *ring)
{
    return ring == NULL ? 0u : ring->pending;
}

size_t t_ran_dma_ring_completed(const t_ran_dma_ring_t *ring)
{
    return ring == NULL ? 0u : ring->completed;
}

int t_ran_dma_ring_submit(t_ran_dma_ring_t *ring,
                          void *host_buffer,
                          uint32_t capacity,
                          uint32_t length,
                          uint32_t control)
{
    t_ran_dma_desc_t *desc;

    if (ring == NULL || ring->descriptors == NULL ||
        host_buffer == NULL || capacity == 0u || length == 0u ||
        length > capacity) {
        return T_RAN_DMA_E_PARAM;
    }
    if (ring->pending >= ring->capacity) {
        return T_RAN_DMA_E_FULL;
    }

    desc = &ring->descriptors[ring->tail];
    if (desc->owner != T_RAN_DMA_OWNER_HOST ||
        (desc->status & (T_RAN_DMA_DESC_DONE | T_RAN_DMA_DESC_ERROR)) != 0u) {
        return T_RAN_DMA_E_NOT_READY;
    }

    desc->dma_address = (uintptr_t)host_buffer;
    desc->host_buffer = host_buffer;
    desc->capacity = capacity;
    desc->length = length;
    desc->transferred = 0u;
    desc->status = 0u;
    desc->control = control;
    desc->owner = T_RAN_DMA_OWNER_HW;
    desc->next = T_RAN_DMA_CHAIN_END;
    desc->segment_index = 0u;

    ring->tail++;
    if (ring->tail == ring->capacity) {
        ring->tail = 0u;
    }
    ring->pending++;

    return T_RAN_DMA_OK;
}

size_t t_ran_dma_sg_total_length(const t_ran_dma_sg_entry_t *entries,
                                 size_t count)
{
    size_t total = 0u;

    if (entries == NULL || count == 0u) {
        return 0u;
    }

    for (size_t i = 0; i < count; ++i) {
        total += entries[i].length;
    }
    return total;
}

int t_ran_dma_ring_submit_chain(t_ran_dma_ring_t *ring,
                                const t_ran_dma_sg_entry_t *entries,
                                size_t count,
                                uint32_t control)
{
    size_t first;
    size_t i;

    if (ring == NULL || ring->descriptors == NULL || entries == NULL ||
        count == 0u || count > UINT32_MAX) {
        return T_RAN_DMA_E_PARAM;
    }
    if (ring->pending > ring->capacity ||
        ring->capacity - ring->pending < count) {
        return T_RAN_DMA_E_FULL;
    }

    first = ring->tail;

    /* Validate the complete chain before mutating any descriptor. */
    for (i = 0; i < count; ++i) {
        size_t index = (first + i) % ring->capacity;
        t_ran_dma_desc_t *desc = &ring->descriptors[index];

        if (entries[i].buffer == NULL || entries[i].capacity == 0u ||
            entries[i].length == 0u ||
            entries[i].length > entries[i].capacity) {
            return T_RAN_DMA_E_PARAM;
        }
        if (desc->owner != T_RAN_DMA_OWNER_HOST ||
            (desc->status &
             (T_RAN_DMA_DESC_DONE | T_RAN_DMA_DESC_ERROR)) != 0u) {
            return T_RAN_DMA_E_NOT_READY;
        }
    }

    for (i = 0; i < count; ++i) {
        size_t index = (first + i) % ring->capacity;
        t_ran_dma_desc_t *desc = &ring->descriptors[index];
        uint32_t segment_control = T_RAN_DMA_CTRL_SG;

        desc->dma_address = (uintptr_t)entries[i].buffer;
        desc->host_buffer = entries[i].buffer;
        desc->capacity = entries[i].capacity;
        desc->length = entries[i].length;
        desc->transferred = 0u;
        desc->status = 0u;
        desc->owner = T_RAN_DMA_OWNER_HW;
        desc->segment_index = (uint32_t)i;

        if (i + 1u < count) {
            desc->next = (first + i + 1u) % ring->capacity;
        } else {
            desc->next = T_RAN_DMA_CHAIN_END;
            /*
             * The simulated chain reports completion on the final segment.
             * Real hardware may instead produce per-descriptor interrupts or
             * coalesce interrupts according to its own descriptor format.
             */
            if ((control & T_RAN_DMA_CTRL_IRQ) != 0u) {
                segment_control |= T_RAN_DMA_CTRL_IRQ;
            }
        }
        desc->control = segment_control;
    }

    ring->tail = (ring->tail + count) % ring->capacity;
    ring->pending += count;

    return T_RAN_DMA_OK;
}

int t_ran_dma_ring_peek_completed(const t_ran_dma_ring_t *ring,
                                  t_ran_dma_desc_t **desc)
{
    t_ran_dma_desc_t *candidate;

    if (ring == NULL || desc == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    if (ring->completed == 0u) {
        return T_RAN_DMA_E_EMPTY;
    }

    candidate = &ring->descriptors[ring->reclaim];
    if (candidate->owner != T_RAN_DMA_OWNER_HW ||
        (candidate->status &
         (T_RAN_DMA_DESC_DONE | T_RAN_DMA_DESC_ERROR)) == 0u) {
        return T_RAN_DMA_E_NOT_READY;
    }

    *desc = candidate;
    return T_RAN_DMA_OK;
}

int t_ran_dma_ring_reclaim(t_ran_dma_ring_t *ring)
{
    t_ran_dma_desc_t *desc;

    if (ring == NULL || ring->descriptors == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    if (ring->completed == 0u) {
        return T_RAN_DMA_E_EMPTY;
    }

    desc = &ring->descriptors[ring->reclaim];
    if (desc->owner != T_RAN_DMA_OWNER_HW ||
        (desc->status &
         (T_RAN_DMA_DESC_DONE | T_RAN_DMA_DESC_ERROR)) == 0u) {
        return T_RAN_DMA_E_NOT_READY;
    }

    desc->owner = T_RAN_DMA_OWNER_HOST;
    desc->status = 0u;
    desc->control = 0u;
    ring->reclaim++;
    if (ring->reclaim == ring->capacity) {
        ring->reclaim = 0u;
    }
    ring->completed--;
    ring->pending--;

    return T_RAN_DMA_OK;
}

int t_ran_dma_engine_init(t_ran_dma_engine_t *engine,
                          t_ran_dma_ring_t *ring,
                          t_ran_dma_source_fn source,
                          void *source_ctx)
{
    if (engine == NULL || ring == NULL || source == NULL) {
        return T_RAN_DMA_E_PARAM;
    }

    engine->ring = ring;
    engine->source = source;
    engine->source_ctx = source_ctx;
    engine->bytes_copied = 0u;
    engine->completions = 0u;
    engine->irq_status = 0u;
    engine->error_code = 0u;
    engine->in_error = 0;
    return T_RAN_DMA_OK;
}

static int complete_current(t_ran_dma_engine_t *engine,
                            t_ran_dma_desc_t *desc,
                            uint32_t status)
{
    desc->status = status;
    engine->completions++;
    engine->ring->completed++;

    if ((desc->control & T_RAN_DMA_CTRL_IRQ) != 0u) {
        engine->irq_status |= (status & T_RAN_DMA_DESC_ERROR) != 0u
                                  ? T_RAN_DMA_IRQ_ERROR
                                  : T_RAN_DMA_IRQ_COMPLETE;
    }

    engine->ring->head++;
    if (engine->ring->head == engine->ring->capacity) {
        engine->ring->head = 0u;
    }
    return T_RAN_DMA_OK;
}

int t_ran_dma_engine_run(t_ran_dma_engine_t *engine,
                         size_t max_bytes,
                         size_t *copied)
{
    size_t local_copied = 0u;

    if (engine == NULL || copied == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    if (engine->in_error) {
        return T_RAN_DMA_E_SOURCE;
    }
    if (max_bytes == 0u) {
        *copied = 0u;
        return T_RAN_DMA_OK;
    }

    while (local_copied < max_bytes) {
        t_ran_dma_desc_t *desc;
        uint8_t byte;
        int rc;

        if (engine->ring->pending == 0u) {
            break;
        }

        desc = &engine->ring->descriptors[engine->ring->head];
        if (desc->owner != T_RAN_DMA_OWNER_HW ||
            (desc->status &
             (T_RAN_DMA_DESC_DONE | T_RAN_DMA_DESC_ERROR)) != 0u) {
            break;
        }

        if (desc->transferred >= desc->length) {
            complete_current(engine, desc, T_RAN_DMA_DESC_DONE);
            continue;
        }

        rc = engine->source(engine->source_ctx, &byte);
        if (rc == T_RAN_DMA_E_TIMEOUT) {
            *copied = local_copied;
            return T_RAN_DMA_E_TIMEOUT;
        }
        if (rc != T_RAN_DMA_OK) {
            engine->in_error = 1;
            engine->error_code = (uint32_t)rc;
            complete_current(engine, desc, T_RAN_DMA_DESC_ERROR);
            *copied = local_copied;
            return T_RAN_DMA_E_SOURCE;
        }

        if (desc->transferred >= desc->capacity ||
            desc->host_buffer == NULL) {
            engine->in_error = 1;
            engine->error_code = (uint32_t)T_RAN_DMA_E_PARAM;
            complete_current(engine, desc, T_RAN_DMA_DESC_ERROR);
            *copied = local_copied;
            return T_RAN_DMA_E_PARAM;
        }

        ((uint8_t *)desc->host_buffer)[desc->transferred] = byte;
        desc->transferred++;
        local_copied++;
        engine->bytes_copied++;

        if (desc->transferred == desc->length) {
            complete_current(engine, desc, T_RAN_DMA_DESC_DONE);
        }
    }

    *copied = local_copied;
    return T_RAN_DMA_OK;
}

int t_ran_dma_engine_clear_irq(t_ran_dma_engine_t *engine, uint32_t mask)
{
    if (engine == NULL) {
        return T_RAN_DMA_E_PARAM;
    }
    engine->irq_status &= ~mask;
    return T_RAN_DMA_OK;
}

const char *t_ran_dma_strerror(int status)
{
    switch (status) {
    case T_RAN_DMA_OK: return "ok";
    case T_RAN_DMA_E_PARAM: return "invalid DMA descriptor parameter";
    case T_RAN_DMA_E_FULL: return "DMA descriptor ring full";
    case T_RAN_DMA_E_EMPTY: return "no completed DMA descriptor";
    case T_RAN_DMA_E_NOT_READY: return "DMA descriptor not ready";
    case T_RAN_DMA_E_SOURCE: return "DMA source error";
    case T_RAN_DMA_E_TIMEOUT: return "DMA source timeout";
    case T_RAN_DMA_E_CHAIN: return "invalid scatter-gather descriptor chain";
    default: return "unknown DMA error";
    }
}
