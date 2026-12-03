#ifndef RC_MONITOR_FIFO_H
#define RC_MONITOR_FIFO_H

#include <AudioToolbox/AudioToolbox.h>
#include <stdint.h>

typedef struct RCMonitorFIFO RCMonitorFIFO;

/* Allocate before starting the source node; destroy after both queues stop using it. */
RCMonitorFIFO *RCMonitorFIFOCreate(uint32_t channels, uint32_t capacityFrames);
void RCMonitorFIFODestroy(RCMonitorFIFO *fifo);

/* One producer supplies planar Float32. A block that would exceed either limit is
   dropped in full; return 'frames' on success or zero for full FIFO/invalid layout. */
uint32_t RCMonitorFIFOWriteBlock(RCMonitorFIFO *fifo, const AudioBufferList *source,
                                 uint32_t frames, uint32_t bufferedFrameLimit);

/* One render callback fills all requested frames, zero-padding any shortage.
   On success, *copiedFrames == 0 means the whole output is silence. */
OSStatus RCMonitorFIFORender(RCMonitorFIFO *fifo, AudioBufferList *output,
                             uint32_t frames, uint32_t *copiedFrames);

/* Silence inserted since the render consumer first received real samples. */
uint64_t RCMonitorFIFOUnderrunFrames(const RCMonitorFIFO *fifo);

#endif
