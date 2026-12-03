#include "RCMonitorFIFO.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct RCMonitorFIFO {
    uint32_t channels, capacity;
    /* Private offsets wrap at capacity; total counts wrap independently at 2^32. */
    uint32_t writeOffset, readOffset;
    _Atomic uint32_t written, consumed;
    _Atomic uint64_t underrunFrames;
    int hasRenderedAudio;
    float samples[];
};

RCMonitorFIFO *RCMonitorFIFOCreate(uint32_t channels, uint32_t capacityFrames) {
    if (!channels || !capacityFrames || capacityFrames > UINT32_MAX / 2 ||
        channels > (SIZE_MAX - sizeof(RCMonitorFIFO)) / sizeof(float) / capacityFrames) {
        return NULL;
    }
    size_t sampleBytes = (size_t)channels * capacityFrames * sizeof(float);
    RCMonitorFIFO *f = calloc(1, sizeof(*f) + sampleBytes);
    if (!f) return NULL;
    f->capacity = capacityFrames;
    f->channels = channels;
    atomic_init(&f->written, 0);
    atomic_init(&f->consumed, 0);
    atomic_init(&f->underrunFrames, 0);
    if (!atomic_is_lock_free(&f->written) || !atomic_is_lock_free(&f->consumed) ||
        !atomic_is_lock_free(&f->underrunFrames)) {
        free(f);
        return NULL;
    }
    return f;
}

void RCMonitorFIFODestroy(RCMonitorFIFO *f) {
    free(f);
}

static uint32_t smaller(uint32_t a, uint32_t b) {
    return a < b ? a : b;
}

static int validPlanes(const RCMonitorFIFO *f, const AudioBufferList *buffers, uint32_t frames) {
    if (!f || !buffers || buffers->mNumberBuffers != f->channels) return 0;
    for (uint32_t c = 0; c < f->channels; ++c) {
        const AudioBuffer *buffer = &buffers->mBuffers[c];
        if (buffer->mNumberChannels != 1 || (frames && !buffer->mData) ||
            frames > buffer->mDataByteSize / sizeof(float)) return 0;
    }
    return 1;
}

uint32_t RCMonitorFIFOWriteBlock(RCMonitorFIFO *f, const AudioBufferList *input,
                                 uint32_t count, uint32_t bufferedFrameLimit) {
    if (!count || !validPlanes(f, input, count)) return 0;
    uint32_t written = atomic_load_explicit(&f->written, memory_order_relaxed);
    uint32_t consumed = atomic_load_explicit(&f->consumed, memory_order_acquire);
    uint32_t used = written - consumed;
    uint32_t limit = smaller(bufferedFrameLimit, f->capacity);
    if (used >= limit || count > limit - used) return 0;
    uint32_t first = smaller(count, f->capacity - f->writeOffset);
    for (uint32_t c = 0; c < f->channels; ++c) {
        float *ring = f->samples + (size_t)c * f->capacity;
        const float *src = input->mBuffers[c].mData;
        memcpy(ring + f->writeOffset, src, (size_t)first * sizeof(float));
        if (first < count) memcpy(ring, src + first, (size_t)(count - first) * sizeof(float));
    }
    f->writeOffset += count;
    if (f->writeOffset >= f->capacity) f->writeOffset -= f->capacity;
    atomic_store_explicit(&f->written, written + count, memory_order_release);
    return count;
}

OSStatus RCMonitorFIFORender(RCMonitorFIFO *f, AudioBufferList *output,
                             uint32_t frames, uint32_t *copiedFrames) {
    if (!copiedFrames) return kAudio_ParamError;
    *copiedFrames = 0;
    if (!validPlanes(f, output, frames)) return kAudio_ParamError;
    if (!frames) return noErr;
    uint32_t consumed = atomic_load_explicit(&f->consumed, memory_order_relaxed);
    uint32_t written = atomic_load_explicit(&f->written, memory_order_acquire);
    uint32_t count = smaller(frames, written - consumed);
    uint32_t first = smaller(count, f->capacity - f->readOffset);
    for (uint32_t c = 0; c < f->channels; ++c) {
        float *dst = output->mBuffers[c].mData;
        const float *ring = f->samples + (size_t)c * f->capacity;
        if (first) memcpy(dst, ring + f->readOffset, (size_t)first * sizeof(float));
        if (first < count) memcpy(dst + first, ring, (size_t)(count - first) * sizeof(float));
        if (count < frames) memset(dst + count, 0, (size_t)(frames - count) * sizeof(float));
    }
    f->readOffset += count;
    if (f->readOffset >= f->capacity) f->readOffset -= f->capacity;
    atomic_store_explicit(&f->consumed, consumed + count, memory_order_release);
    if (count) f->hasRenderedAudio = 1;
    if (f->hasRenderedAudio && count < frames) {
        /* Only the render consumer writes this counter. */
        uint64_t previous = atomic_load_explicit(&f->underrunFrames, memory_order_relaxed);
        atomic_store_explicit(&f->underrunFrames, previous + frames - count, memory_order_relaxed);
    }
    *copiedFrames = count;
    return noErr;
}

uint64_t RCMonitorFIFOUnderrunFrames(const RCMonitorFIFO *f) {
    return atomic_load_explicit(&f->underrunFrames, memory_order_relaxed);
}
