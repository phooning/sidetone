#ifndef SidetoneRealtime_h
#define SidetoneRealtime_h

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

typedef struct STRealtime STRealtime;

enum { STMaxFrames = 4096 };

typedef struct {
    uint32_t buffer;
    uint32_t channel;
    uint32_t channels;
} STChannel;

typedef struct {
    STChannel input, left, right;
    uint32_t inputBuffers, outputBuffers;
    uint32_t rampFrames;
} STLayout;

typedef struct {
    uint64_t callbacks, inputFrames, outputFrames;
    uint64_t inputClips, outputClips, invalidSamples;
    uint64_t underruns, overruns, layoutFaults, timestampGaps, overloadNotifications;
    uint64_t timestampLatencyNanos;
    uint64_t firstCallbackTicks, firstInputTicks, firstOutputTicks, firstSignalTicks, disarmedTicks;
    float inputRMS, inputPeak, outputRMS, outputPeak;
} STSnapshot;

STRealtime * _Nullable st_create(STLayout layout);
void st_destroy(STRealtime *rt);
void st_set_gain(STRealtime *rt, float gain);
bool st_arm(STRealtime *rt);
void st_disarm(STRealtime *rt);
bool st_is_silent(const STRealtime *rt);
bool st_is_disarmed(const STRealtime *rt);
STSnapshot st_snapshot(const STRealtime *rt);
OSStatus st_observe_overload(AudioObjectID device, STRealtime *rt);
OSStatus st_remove_overload_observer(AudioObjectID device, STRealtime *rt);
OSStatus st_io(AudioObjectID device, const AudioTimeStamp *now,
               const AudioBufferList *input, const AudioTimeStamp *inputTime,
               AudioBufferList *output, const AudioTimeStamp *outputTime,
               void * _Nullable client);

extern const AudioDeviceIOProc st_callback;

#pragma clang assume_nonnull end

#endif
