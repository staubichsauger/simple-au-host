#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stdatomic.h>
#include <os/workgroup.h>

// Separate immutable metadata, consumer-owned `read_index`, and producer-owned
// `write_index` by 128 bytes (Apple Silicon cache line size) using explicit
// padding so the struct remains directly importable into Swift while
// eliminating cross-core false sharing on SPSC ring operations.
typedef struct SAHFloatRingBuffer {
    float *storage;
    uint32_t capacity;
    uint8_t _pad0[116];
    _Atomic uint64_t read_index;
    uint8_t _pad1[120];
    _Atomic uint64_t write_index;
    uint8_t _pad2[120];
} SAHFloatRingBuffer;
typedef struct SAHAtomicCounter {
    _Atomic uint64_t value;
} SAHAtomicCounter;
typedef struct SAHAtomicFloat {
    _Atomic uint32_t bits;
} SAHAtomicFloat;

// `buffer` must be zero-initialized before its first init call. Init may be
// called again on an initialized buffer to resize (while both endpoints are
// stopped); it allocates new storage before freeing previous storage.
bool SAHFloatRingBufferInit(SAHFloatRingBuffer *buffer, uint32_t minimumCapacity);
void SAHFloatRingBufferDeinit(SAHFloatRingBuffer *buffer);
// Consumer-only or quiesced-only reset of read_index to write_index.
void SAHFloatRingBufferClear(SAHFloatRingBuffer *buffer);
uint32_t SAHFloatRingBufferAvailableRead(const SAHFloatRingBuffer *buffer);
uint32_t SAHFloatRingBufferAvailableWrite(const SAHFloatRingBuffer *buffer);
uint32_t SAHFloatRingBufferRead(SAHFloatRingBuffer *buffer, float *output, uint32_t count);
uint32_t SAHFloatRingBufferWrite(SAHFloatRingBuffer *buffer, const float *input, uint32_t count);
uint32_t SAHFloatRingBufferReadWithOccupancy(
    SAHFloatRingBuffer *buffer,
    float *output,
    uint32_t count,
    uint32_t *outAvailableRead
);
uint32_t SAHFloatRingBufferWriteWithOccupancy(
    SAHFloatRingBuffer *buffer,
    const float *input,
    uint32_t count,
    uint32_t *outAvailableRead
);
void SAHAtomicCounterReset(SAHAtomicCounter *counter);
uint64_t SAHAtomicCounterLoad(const SAHAtomicCounter *counter);
void SAHAtomicCounterStore(SAHAtomicCounter *counter, uint64_t value);
uint64_t SAHAtomicCounterExchange(SAHAtomicCounter *counter, uint64_t value);
bool SAHAtomicCounterCompareExchange(SAHAtomicCounter *counter, uint64_t expected, uint64_t desired);
void SAHAtomicCounterIncrement(SAHAtomicCounter *counter);
void SAHAtomicCounterAdd(SAHAtomicCounter *counter, uint64_t amount);
void SAHAtomicCounterStoreMax(SAHAtomicCounter *counter, uint64_t candidate);

float SAHAtomicFloatLoad(const SAHAtomicFloat *slot);
void SAHAtomicFloatStore(SAHAtomicFloat *slot, float value);
float SAHAtomicFloatExchange(SAHAtomicFloat *slot, float value);
void SAHAtomicFloatStoreMax(SAHAtomicFloat *slot, float candidate);

// Tells the CPU that the caller is in a short spin wait.
static inline void SAHSpinWaitHint(void) {
#if defined(__aarch64__)
    __asm__ __volatile__("yield");
#elif defined(__x86_64__)
    __asm__ __volatile__("pause");
#endif
}

typedef struct SAHWorkgroupToken {
    os_workgroup_join_token_s token;
    bool joined;
} SAHWorkgroupToken;

bool SAHWorkgroupJoin(void *workgroup, SAHWorkgroupToken *outToken);
void SAHWorkgroupLeave(void *workgroup, SAHWorkgroupToken *token);
