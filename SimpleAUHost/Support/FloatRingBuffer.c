#include "FloatRingBuffer.h"

#include <stdlib.h>
#include <string.h>

static uint32_t SAHRoundUpPowerOfTwo(uint32_t value) {
    if (value < 2) {
        return 2;
    }

    value -= 1;
    value |= value >> 1;
    value |= value >> 2;
    value |= value >> 4;
    value |= value >> 8;
    value |= value >> 16;
    return value + 1;
}

bool SAHFloatRingBufferInit(SAHFloatRingBuffer *buffer, uint32_t minimumCapacity) {
    if (buffer == NULL || minimumCapacity > (1u << 31)) {
        return false;
    }

    uint32_t newCapacity = SAHRoundUpPowerOfTwo(minimumCapacity);
    if (newCapacity == 0) {
        return false;
    }

    float *newStorage = (float *)calloc(newCapacity, sizeof(float));
    if (newStorage == NULL) {
        return false;
    }

    // Fresh pages are mapped on first use. Use them now, so the audio thread never has to wait for that.
    for (size_t index = 0; index < newCapacity; index += 1024) {
        ((volatile float *)newStorage)[index] = 0;
    }

    if (buffer->storage != NULL) {
        free(buffer->storage);
    }

    buffer->storage = newStorage;
    buffer->capacity = newCapacity;
    atomic_store_explicit(&buffer->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&buffer->write_index, 0, memory_order_relaxed);
    return true;
}

void SAHFloatRingBufferDeinit(SAHFloatRingBuffer *buffer) {
    if (buffer == NULL) {
        return;
    }

    if (buffer->storage != NULL) {
        free(buffer->storage);
        buffer->storage = NULL;
    }

    buffer->capacity = 0;
    atomic_store_explicit(&buffer->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&buffer->write_index, 0, memory_order_relaxed);
}

void SAHFloatRingBufferClear(SAHFloatRingBuffer *buffer) {
    if (buffer == NULL) {
        return;
    }

    uint64_t write_index = atomic_load_explicit(&buffer->write_index, memory_order_acquire);
    atomic_store_explicit(&buffer->read_index, write_index, memory_order_release);
}

uint32_t SAHFloatRingBufferAvailableRead(const SAHFloatRingBuffer *buffer) {
    if (buffer == NULL || buffer->storage == NULL || buffer->capacity == 0) {
        return 0;
    }

    uint64_t write_index = atomic_load_explicit(&buffer->write_index, memory_order_acquire);
    uint64_t read_index = atomic_load_explicit(&buffer->read_index, memory_order_relaxed);
    if (write_index <= read_index) {
        return 0;
    }
    uint64_t available = write_index - read_index;
    if (available > buffer->capacity) {
        available = buffer->capacity;
    }
    return (uint32_t)available;
}

uint32_t SAHFloatRingBufferAvailableWrite(const SAHFloatRingBuffer *buffer) {
    if (buffer == NULL || buffer->storage == NULL || buffer->capacity == 0) {
        return 0;
    }

    uint64_t write_index = atomic_load_explicit(&buffer->write_index, memory_order_relaxed);
    uint64_t read_index = atomic_load_explicit(&buffer->read_index, memory_order_acquire);
    uint64_t used = write_index >= read_index ? (write_index - read_index) : 0;
    if (used >= buffer->capacity) {
        return 0;
    }
    uint64_t available = (uint64_t)buffer->capacity - used;
    return available > UINT32_MAX ? UINT32_MAX : (uint32_t)available;
}

uint32_t SAHFloatRingBufferWriteWithOccupancy(
    SAHFloatRingBuffer *buffer,
    const float *input,
    uint32_t count,
    uint32_t *outAvailableRead
) {
    if (buffer == NULL || buffer->storage == NULL || buffer->capacity == 0 || input == NULL || count == 0) {
        if (outAvailableRead != NULL) {
            *outAvailableRead = SAHFloatRingBufferAvailableRead(buffer);
        }
        return 0;
    }

    uint64_t read_index = atomic_load_explicit(&buffer->read_index, memory_order_acquire);
    uint64_t write_index = atomic_load_explicit(&buffer->write_index, memory_order_relaxed);
    uint64_t used = write_index >= read_index ? (write_index - read_index) : 0;
    uint64_t available = used < buffer->capacity ? ((uint64_t)buffer->capacity - used) : 0;
    uint32_t write_count = count < available ? count : (uint32_t)available;
    if (write_count == 0) {
        if (outAvailableRead != NULL) {
            *outAvailableRead = used > buffer->capacity ? buffer->capacity : (uint32_t)used;
        }
        return 0;
    }

    uint32_t mask = buffer->capacity - 1;
    uint32_t offset = (uint32_t)write_index & mask;
    uint32_t first_chunk = write_count;
    if (offset + write_count > buffer->capacity) {
        first_chunk = buffer->capacity - offset;
    }

    memcpy(buffer->storage + offset, input, first_chunk * sizeof(float));
    if (write_count > first_chunk) {
        memcpy(buffer->storage, input + first_chunk, (write_count - first_chunk) * sizeof(float));
    }

    uint64_t new_write_index = write_index + write_count;
    atomic_store_explicit(&buffer->write_index, new_write_index, memory_order_release);
    if (outAvailableRead != NULL) {
        uint64_t new_used = new_write_index >= read_index ? (new_write_index - read_index) : 0;
        *outAvailableRead = new_used > buffer->capacity ? buffer->capacity : (uint32_t)new_used;
    }
    return write_count;
}

uint32_t SAHFloatRingBufferWrite(SAHFloatRingBuffer *buffer, const float *input, uint32_t count) {
    return SAHFloatRingBufferWriteWithOccupancy(buffer, input, count, NULL);
}

uint32_t SAHFloatRingBufferReadWithOccupancy(
    SAHFloatRingBuffer *buffer,
    float *output,
    uint32_t count,
    uint32_t *outAvailableRead
) {
    if (buffer == NULL || buffer->storage == NULL || buffer->capacity == 0 || output == NULL || count == 0) {
        if (outAvailableRead != NULL) {
            *outAvailableRead = SAHFloatRingBufferAvailableRead(buffer);
        }
        return 0;
    }

    uint64_t write_index = atomic_load_explicit(&buffer->write_index, memory_order_acquire);
    uint64_t read_index = atomic_load_explicit(&buffer->read_index, memory_order_relaxed);
    uint64_t available = write_index >= read_index ? (write_index - read_index) : 0;
    uint32_t read_count = count < available ? count : (uint32_t)available;
    if (read_count == 0) {
        if (outAvailableRead != NULL) {
            *outAvailableRead = 0;
        }
        return 0;
    }

    uint32_t mask = buffer->capacity - 1;
    uint32_t offset = (uint32_t)read_index & mask;
    uint32_t first_chunk = read_count;
    if (offset + read_count > buffer->capacity) {
        first_chunk = buffer->capacity - offset;
    }

    memcpy(output, buffer->storage + offset, first_chunk * sizeof(float));
    if (read_count > first_chunk) {
        memcpy(output + first_chunk, buffer->storage, (read_count - first_chunk) * sizeof(float));
    }

    uint64_t new_read_index = read_index + read_count;
    atomic_store_explicit(&buffer->read_index, new_read_index, memory_order_release);
    if (outAvailableRead != NULL) {
        uint64_t remaining = write_index >= new_read_index ? (write_index - new_read_index) : 0;
        *outAvailableRead = remaining > buffer->capacity ? buffer->capacity : (uint32_t)remaining;
    }
    return read_count;
}

uint32_t SAHFloatRingBufferRead(SAHFloatRingBuffer *buffer, float *output, uint32_t count) {
    return SAHFloatRingBufferReadWithOccupancy(buffer, output, count, NULL);
}

void SAHAtomicCounterReset(SAHAtomicCounter *counter) {
    if (counter == NULL) {
        return;
    }

    atomic_store_explicit(&counter->value, 0, memory_order_relaxed);
}

uint64_t SAHAtomicCounterLoad(const SAHAtomicCounter *counter) {
    if (counter == NULL) {
        return 0;
    }

    return atomic_load_explicit(&counter->value, memory_order_acquire);
}

void SAHAtomicCounterStore(SAHAtomicCounter *counter, uint64_t value) {
    if (counter == NULL) {
        return;
    }

    atomic_store_explicit(&counter->value, value, memory_order_release);
}

uint64_t SAHAtomicCounterExchange(SAHAtomicCounter *counter, uint64_t value) {
    if (counter == NULL) {
        return 0;
    }

    return atomic_exchange_explicit(&counter->value, value, memory_order_acq_rel);
}

bool SAHAtomicCounterCompareExchange(SAHAtomicCounter *counter, uint64_t expected, uint64_t desired) {
    if (counter == NULL) {
        return false;
    }

    uint64_t current = expected;
    return atomic_compare_exchange_strong_explicit(
        &counter->value,
        &current,
        desired,
        memory_order_acq_rel,
        memory_order_acquire
    );
}

void SAHAtomicCounterIncrement(SAHAtomicCounter *counter) {
    if (counter == NULL) {
        return;
    }

    atomic_fetch_add_explicit(&counter->value, 1, memory_order_relaxed);
}

void SAHAtomicCounterAdd(SAHAtomicCounter *counter, uint64_t amount) {
    if (counter == NULL || amount == 0) {
        return;
    }

    atomic_fetch_add_explicit(&counter->value, amount, memory_order_relaxed);
}

void SAHAtomicCounterStoreMax(SAHAtomicCounter *counter, uint64_t candidate) {
    if (counter == NULL) {
        return;
    }

    uint64_t current = atomic_load_explicit(&counter->value, memory_order_relaxed);
    while (candidate > current) {
        if (atomic_compare_exchange_weak_explicit(
                &counter->value,
                &current,
                candidate,
                memory_order_relaxed,
                memory_order_relaxed)) {
            return;
        }
    }
}

static inline uint32_t SAHFloatToBits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float SAHBitsToFloat(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(bits));
    return value;
}

float SAHAtomicFloatLoad(const SAHAtomicFloat *slot) {
    if (slot == NULL) {
        return 0.0f;
    }

    uint32_t bits = atomic_load_explicit(&slot->bits, memory_order_acquire);
    return SAHBitsToFloat(bits);
}

void SAHAtomicFloatStore(SAHAtomicFloat *slot, float value) {
    if (slot == NULL) {
        return;
    }

    atomic_store_explicit(&slot->bits, SAHFloatToBits(value), memory_order_release);
}

float SAHAtomicFloatExchange(SAHAtomicFloat *slot, float value) {
    if (slot == NULL) {
        return 0.0f;
    }

    uint32_t previous = atomic_exchange_explicit(&slot->bits, SAHFloatToBits(value), memory_order_acq_rel);
    return SAHBitsToFloat(previous);
}

void SAHAtomicFloatStoreMax(SAHAtomicFloat *slot, float candidate) {
    if (slot == NULL || !(candidate >= 0.0f)) {
        return;
    }

    uint32_t candidateBits = SAHFloatToBits(candidate);
    uint32_t currentBits = atomic_load_explicit(&slot->bits, memory_order_relaxed);
    float current = SAHBitsToFloat(currentBits);
    while (candidate > current) {
        if (atomic_compare_exchange_weak_explicit(
                &slot->bits,
                &currentBits,
                candidateBits,
                memory_order_relaxed,
                memory_order_relaxed)) {
            return;
        }
        current = SAHBitsToFloat(currentBits);
    }
}

bool SAHWorkgroupJoin(void *workgroup, SAHWorkgroupToken *outToken) {
    if (workgroup == NULL || outToken == NULL) {
        return false;
    }
    outToken->joined = false;
    if (os_workgroup_join((os_workgroup_t)workgroup, &outToken->token) == 0) {
        outToken->joined = true;
        return true;
    }
    return false;
}

void SAHWorkgroupLeave(void *workgroup, SAHWorkgroupToken *token) {
    if (workgroup == NULL || token == NULL || !token->joined) {
        return;
    }
    os_workgroup_leave((os_workgroup_t)workgroup, &token->token);
    token->joined = false;
}
