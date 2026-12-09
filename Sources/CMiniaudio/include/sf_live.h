/*
 * Linux live output for Stem Forge: miniaudio pulls sf_engine_render() from
 * its own real-time thread. MIT licence. miniaudio itself is public domain
 * or MIT-0, at the reader's choice (0.11.21, vendored in miniaudio.h).
 */
#ifndef SF_LIVE_H
#define SF_LIVE_H

#include <stdint.h>
#include "sfcore.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sf_live sf_live;

/* backend: 0 = whatever the system has (PipeWire via Pulse, PulseAudio, ALSA),
 *          1 = miniaudio's null device (real-time paced, no sound card). */
/* volume: applied by miniaudio after the core (0 mutes the speakers, not the render). */
sf_live *sf_live_start(sf_engine *engine, uint32_t sample_rate, uint32_t period_frames, int32_t backend,
                       float volume, char *error, uint32_t error_len);
void sf_live_stop(sf_live *live);
const char *sf_live_backend_name(const sf_live *live);
uint32_t sf_live_period_frames(const sf_live *live);
uint64_t sf_live_callbacks(const sf_live *live);
uint64_t sf_live_short_fills(const sf_live *live);  /* callbacks that asked for more than one scratch block */

#ifdef __cplusplus
}
#endif

#endif
