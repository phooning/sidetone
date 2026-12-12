#include "Realtime.h"
#include <math.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2 &&
               ATOMIC_LONG_LOCK_FREE == 2, "The IOProc requires lock-free atomics");

static const float maxLinearGain = 15.8489319f; // +24 dB, rounded to Float32.

struct STRealtime {
    STLayout layout;
    double nanosPerTick;
    _Atomic uint32_t route; // 0 awaiting validation, 1 armed, 2 permanently disarmed
    _Atomic uint32_t targetBits, silent;
    _Atomic uint64_t inputMeter, outputMeter, callbacks, inputFrames, outputFrames;
    _Atomic uint64_t inputClips, outputClips, invalidSamples;
    _Atomic uint64_t underruns, overruns, layoutFaults, timestampGaps, timestampLatencyNanos, overloadNotifications;

    _Atomic uint64_t firstCallbackTicks, firstInputTicks, firstOutputTicks, firstSignalTicks, disarmedTicks;

    // Written exclusively by the device's IOProc.
    float current, target, step;
    uint32_t remaining;
    double nextInput, nextOutput;
    bool inputTimeValid, outputTimeValid;
};

STRealtime *st_create(STLayout layout) {
    STRealtime *rt = calloc(1, sizeof(*rt));
    if (rt) {
        rt->layout = layout;
        mach_timebase_info_data_t timebase;
        if (mach_timebase_info(&timebase) == KERN_SUCCESS && timebase.denom) {
            rt->nanosPerTick = (double)timebase.numer / timebase.denom;
        }
        if (!layout.rampFrames) rt->layout.rampFrames = 1;
        atomic_init(&rt->route, 0);
        atomic_init(&rt->targetBits, 0);
        atomic_init(&rt->silent, 1);
        atomic_init(&rt->inputMeter, 0);
        atomic_init(&rt->outputMeter, 0);
        atomic_init(&rt->callbacks, 0);
        atomic_init(&rt->inputFrames, 0);
        atomic_init(&rt->outputFrames, 0);
        atomic_init(&rt->inputClips, 0);
        atomic_init(&rt->outputClips, 0);
        atomic_init(&rt->invalidSamples, 0);
        atomic_init(&rt->underruns, 0);
        atomic_init(&rt->overruns, 0);
        atomic_init(&rt->layoutFaults, 0);
        atomic_init(&rt->timestampGaps, 0);
        atomic_init(&rt->overloadNotifications, 0);
        atomic_init(&rt->timestampLatencyNanos, 0);
        atomic_init(&rt->firstCallbackTicks, 0);
        atomic_init(&rt->firstInputTicks, 0);
        atomic_init(&rt->firstOutputTicks, 0);
        atomic_init(&rt->firstSignalTicks, 0);
        atomic_init(&rt->disarmedTicks, 0);
    }
    return rt;
}

void st_destroy(STRealtime *rt) { free(rt); }

static inline uint32_t bits(float value) {
    uint32_t word;
    memcpy(&word, &value, sizeof(word));
    return word;
}

static inline float sample(uint32_t word) {
    float value;
    memcpy(&value, &word, sizeof(value));
    return value;
}

void st_set_gain(STRealtime *rt, float gain) {
    atomic_store_explicit(&rt->targetBits, bits(isfinite(gain) && gain > 0 ? fminf(maxLinearGain, gain) : 0),
                          memory_order_relaxed);
}

bool st_arm(STRealtime *rt) {
    uint32_t waiting = 0;
    return atomic_compare_exchange_strong(&rt->route, &waiting, 1);
}

void st_disarm(STRealtime *rt) {
    if (atomic_exchange(&rt->route, 2) != 2) {
        atomic_store_explicit(&rt->disarmedTicks, mach_absolute_time(), memory_order_relaxed);
    }
}
bool st_is_silent(const STRealtime *rt) { return atomic_load(&rt->silent) != 0; }
bool st_is_disarmed(const STRealtime *rt) { return atomic_load(&rt->route) == 2; }

#define LOAD(field) atomic_load_explicit(&rt->field, memory_order_relaxed)
#define ADD(field, delta) do { if (delta) atomic_fetch_add_explicit(&rt->field, delta, memory_order_relaxed); } while (0)
#define STORE(field, value) atomic_store_explicit(&rt->field, value, memory_order_relaxed)

STSnapshot st_snapshot(const STRealtime *rt) {
    uint64_t input = LOAD(inputMeter);
    uint64_t output = LOAD(outputMeter);
    return (STSnapshot){
        .callbacks = LOAD(callbacks), .inputFrames = LOAD(inputFrames),
        .outputFrames = LOAD(outputFrames), .inputClips = LOAD(inputClips),
        .outputClips = LOAD(outputClips), .invalidSamples = LOAD(invalidSamples),
        .underruns = LOAD(underruns), .overruns = LOAD(overruns),
        .layoutFaults = LOAD(layoutFaults), .timestampGaps = LOAD(timestampGaps),
        .timestampLatencyNanos = LOAD(timestampLatencyNanos),
        .overloadNotifications = LOAD(overloadNotifications),
        .firstCallbackTicks = LOAD(firstCallbackTicks), .firstInputTicks = LOAD(firstInputTicks),
        .firstOutputTicks = LOAD(firstOutputTicks), .firstSignalTicks = LOAD(firstSignalTicks),
        .disarmedTicks = LOAD(disarmedTicks),
        .inputRMS = sample((uint32_t)input), .inputPeak = sample((uint32_t)(input >> 32)),
        .outputRMS = sample((uint32_t)output), .outputPeak = sample((uint32_t)(output >> 32))
    };
}

static inline uint64_t meter_bits(float peak, double squares, uint32_t count) {
    float rms = count ? (float)sqrt(squares / count) : 0;
    return (uint64_t)bits(peak) << 32 | bits(rms);
}

static inline bool buffer_matches(const AudioBufferList *list, uint32_t count, STChannel channel) {
    return list && list->mNumberBuffers == count && channel.buffer < count &&
           channel.channels > 0 && channel.channel < channel.channels &&
           list->mBuffers[channel.buffer].mNumberChannels == channel.channels;
}

static inline uint32_t frames(const AudioBuffer *buffer, uint32_t channels) {
    return buffer->mData ? buffer->mDataByteSize / (channels * sizeof(float)) : 0;
}

static inline bool timestamp_gap(const AudioTimeStamp *time, uint32_t count,
                                 double *next, bool *valid) {
    bool current = count && (time->mFlags & kAudioTimeStampSampleTimeValid) &&
                   isfinite(time->mSampleTime);
    bool gap = current && *valid && fabs(time->mSampleTime - *next) > 0.5;
    *next = time->mSampleTime + count;
    *valid = current;
    return gap;
}

static inline void reset_ramp(STRealtime *rt) {
    rt->current = rt->target = 0;
    rt->remaining = 0;
    atomic_store(&rt->silent, 1);
}

OSStatus st_io(AudioObjectID device, const AudioTimeStamp *now,
               const AudioBufferList *input, const AudioTimeStamp *inputTime,
               AudioBufferList *output, const AudioTimeStamp *outputTime,
               void *client) {
    (void)device;
    (void)now;
    STRealtime *rt = client;
    if (!rt) return noErr;
    const STLayout map = rt->layout;
    // These markers share the preallocated counter state. Read the host clock
    // only on the first occurrence of each marker.
    if (!LOAD(firstCallbackTicks)) STORE(firstCallbackTicks, mach_absolute_time());
    ADD(callbacks, 1);

    // HAL supplies zeroed output. Leave every unselected or unusable channel silent.
    if (!buffer_matches(input, map.inputBuffers, map.input) ||
        !buffer_matches(output, map.outputBuffers, map.left) ||
        !buffer_matches(output, map.outputBuffers, map.right)) {
        ADD(layoutFaults, 1);
        st_disarm(rt);
        reset_ramp(rt);
        STORE(inputMeter, 0);
        STORE(outputMeter, 0);
        return noErr;
    }

    const AudioBuffer *source = &input->mBuffers[map.input.buffer];
    const AudioBuffer *left = &output->mBuffers[map.left.buffer];
    const AudioBuffer *right = &output->mBuffers[map.right.buffer];
    uint32_t inCount = frames(source, map.input.channels);
    uint32_t leftCount = frames(left, map.left.channels);
    uint32_t rightCount = frames(right, map.right.channels);
    uint32_t outCount = leftCount < rightCount ? leftCount : rightCount;
    if (inCount && !LOAD(firstInputTicks)) STORE(firstInputTicks, mach_absolute_time());
    if (outCount && !LOAD(firstOutputTicks)) STORE(firstOutputTicks, mach_absolute_time());
    ADD(inputFrames, inCount);
    ADD(outputFrames, outCount);
    if (!inCount || inCount < outCount || leftCount != rightCount || !outCount) ADD(underruns, 1);
    if (inCount > outCount || inCount > STMaxFrames || leftCount > STMaxFrames ||
        rightCount > STMaxFrames) ADD(overruns, 1);

    bool inputGap = timestamp_gap(inputTime, inCount, &rt->nextInput, &rt->inputTimeValid);
    bool outputGap = timestamp_gap(outputTime, outCount, &rt->nextOutput, &rt->outputTimeValid);
    if (inputGap || outputGap) {
        ADD(timestampGaps, 1);
        reset_ramp(rt);
    }
    if (inCount && outCount && (inputTime->mFlags & outputTime->mFlags & kAudioTimeStampHostTimeValid)
        && outputTime->mHostTime > inputTime->mHostTime) {
        double nanos = (double)(outputTime->mHostTime - inputTime->mHostTime) * rt->nanosPerTick;
        STORE(timestampLatencyNanos, nanos < 1e12 ? (uint64_t)nanos : 0);
    } else {
        STORE(timestampLatencyNanos, 0);
    }

    if (inCount > STMaxFrames || leftCount > STMaxFrames || rightCount > STMaxFrames) {
        STORE(inputMeter, 0);
        STORE(outputMeter, 0);
        reset_ramp(rt);
        return noErr;
    }

    float desired = atomic_load(&rt->route) == 1 ? sample(LOAD(targetBits)) : 0;
    if (desired != rt->target) {
        atomic_store(&rt->silent, 0);
        rt->target = desired;
        rt->remaining = map.rampFrames;
        rt->step = (desired - rt->current) / (float)rt->remaining;
    }
    const float *src = source->mData;
    float *dstL = left->mData;
    float *dstR = right->mData;
    double inputSquares = 0, outputSquares = 0;
    float inputPeak = 0, outputPeak = 0;
    uint64_t invalid = 0, inputClips = 0, outputClips = 0;

    for (uint32_t i = 0; i < inCount; ++i) {
        float value = src[i * map.input.channels + map.input.channel];
        if (!isfinite(value)) {
            value = 0;
            ++invalid;
        }
        float magnitude = fabsf(value);
        if (magnitude >= 1) ++inputClips;
        inputPeak = fmaxf(inputPeak, magnitude);
        inputSquares += (double)value * value;

        if (i >= outCount) continue;
        if (rt->remaining) {
            rt->current += rt->step;
            if (!--rt->remaining) rt->current = rt->target;
        }
        // Double can hold any finite Float32 input multiplied by the bounded gain.
        double amplified = (double)value * rt->current;
        if (fabs(amplified) > 1) ++outputClips;
        float rendered = (float)fmax(-1, fmin(1, amplified));
        dstL[i * map.left.channels + map.left.channel] = rendered;
        dstR[i * map.right.channels + map.right.channel] = rendered;
        outputPeak = fmaxf(outputPeak, fabsf(rendered));
        outputSquares += (double)rendered * rendered;
    }

    // A concurrent route notification invalidates the entire block if it has not left the IOProc.
    if (st_is_disarmed(rt)) {
        for (uint32_t i = 0, count = inCount < outCount ? inCount : outCount; i < count; ++i) {
            dstL[i * map.left.channels + map.left.channel] = 0;
            dstR[i * map.right.channels + map.right.channel] = 0;
        }
        outputPeak = 0;
        outputSquares = 0;
        outputClips = 0;
        reset_ramp(rt);
    } else if (inCount < outCount || !outCount) {
        reset_ramp(rt);
    }

    if (inputPeak > 0 && !LOAD(firstSignalTicks)) STORE(firstSignalTicks, mach_absolute_time());
    if (rt->current == 0 && rt->remaining == 0) atomic_store(&rt->silent, 1);
    STORE(inputMeter, meter_bits(inputPeak, inputSquares, inCount));
    STORE(outputMeter, meter_bits(outputPeak, outputSquares, outCount));
    ADD(inputClips, inputClips);
    ADD(outputClips, outputClips);
    ADD(invalidSamples, invalid);
    return noErr;
}

const AudioDeviceIOProc st_callback = st_io;

// HAL may call an overload listener from the IO context. A direct C listener
// adds one atomic increment without hopping to a dispatch queue or Swift.
static OSStatus count_overload(AudioObjectID device, UInt32 count,
                               const AudioObjectPropertyAddress *properties, void *client) {
    (void)device;
    (void)count;
    (void)properties;
    STRealtime *rt = client;
    ADD(overloadNotifications, 1);
    return noErr;
}

static const AudioObjectPropertyAddress overload_property = {
    kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};

OSStatus st_observe_overload(AudioObjectID device, STRealtime *rt) {
    return AudioObjectAddPropertyListener(device, &overload_property, count_overload, rt);
}

OSStatus st_remove_overload_observer(AudioObjectID device, STRealtime *rt) {
    return AudioObjectRemovePropertyListener(device, &overload_property, count_overload, rt);
}
