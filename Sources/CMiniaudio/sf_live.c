// Stem Forge's Linux live output: miniaudio device -> sf_engine_render().
// MIT licence.
#include "sf_live.h"
#include "miniaudio.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#define SF_SCRATCH 4096

struct sf_live {
    ma_context context;
    ma_device device;
    sf_engine *engine;
    float scratchL[SF_SCRATCH];
    float scratchR[SF_SCRATCH];
    volatile uint64_t callbacks;
    volatile uint64_t shortFills;
    char backendName[64];
};

static void onData(ma_device *device, void *output, const void *input, ma_uint32 frames) {
    (void)input;
    sf_live *live = (sf_live *)device->pUserData;
    float *out = (float *)output;
    ma_uint32 done = 0;
    if (frames > SF_SCRATCH) live->shortFills++;
    while (done < frames) {
        ma_uint32 n = frames - done;
        if (n > SF_SCRATCH) n = SF_SCRATCH;
        sf_engine_render(live->engine, live->scratchL, live->scratchR, n);
        for (ma_uint32 i = 0; i < n; ++i) {
            out[2 * (done + i)] = live->scratchL[i];
            out[2 * (done + i) + 1] = live->scratchR[i];
        }
        done += n;
    }
    live->callbacks++;
}

sf_live *sf_live_start(sf_engine *engine, uint32_t sample_rate, uint32_t period_frames, int32_t backend,
                       float volume, char *error, uint32_t error_len) {
    sf_live *live = (sf_live *)calloc(1, sizeof *live);
    if (!live) return NULL;
    live->engine = engine;

    ma_backend nullBackend[] = {ma_backend_null};
    ma_result r = backend == 1 ? ma_context_init(nullBackend, 1, NULL, &live->context)
                               : ma_context_init(NULL, 0, NULL, &live->context);
    if (r != MA_SUCCESS) {
        snprintf(error, error_len, "no audio backend: %s", ma_result_description(r));
        free(live);
        return NULL;
    }

    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_f32;
    cfg.playback.channels = 2;
    cfg.sampleRate = sample_rate;
    cfg.periodSizeInFrames = period_frames;
    cfg.periods = 2;
    cfg.performanceProfile = ma_performance_profile_low_latency;
    cfg.noPreSilencedOutputBuffer = MA_TRUE;
    cfg.noClip = MA_TRUE;
    /* Fixed-size callbacks: miniaudio buffers between the device and the
     * core, so the core always renders exactly period_frames, as Core Audio
     * delivers on the Mac. PulseAudio otherwise asks for 66..192-frame scraps. */
    cfg.noFixedSizedCallback = MA_FALSE;
    cfg.dataCallback = onData;
    cfg.pUserData = live;

    r = ma_device_init(&live->context, &cfg, &live->device);
    if (r != MA_SUCCESS) {
        snprintf(error, error_len, "could not open the output: %s", ma_result_description(r));
        ma_context_uninit(&live->context);
        free(live);
        return NULL;
    }
    snprintf(live->backendName, sizeof live->backendName, "%s", ma_get_backend_name(live->context.backend));
    ma_device_set_master_volume(&live->device, volume);
    r = ma_device_start(&live->device);
    if (r != MA_SUCCESS) {
        snprintf(error, error_len, "could not start the output: %s", ma_result_description(r));
        ma_device_uninit(&live->device);
        ma_context_uninit(&live->context);
        free(live);
        return NULL;
    }
    return live;
}

void sf_live_stop(sf_live *live) {
    if (!live) return;
    ma_device_uninit(&live->device);
    ma_context_uninit(&live->context);
    free(live);
}

const char *sf_live_backend_name(const sf_live *live) { return live->backendName; }
uint32_t sf_live_period_frames(const sf_live *live) { return live->device.playback.internalPeriodSizeInFrames; }
uint64_t sf_live_callbacks(const sf_live *live) { return live->callbacks; }
uint64_t sf_live_short_fills(const sf_live *live) { return live->shortFills; }
