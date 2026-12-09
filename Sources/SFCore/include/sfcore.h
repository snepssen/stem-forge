/*
 * sfcore — Stem Forge's shared DSP core. MIT licence.
 *
 * One C ABI, one implementation, used by the live preview (AVAudioEngine on
 * macOS, miniaudio on Linux) and by the offline export. Both call
 * sf_engine_render(); there is no second code path to drift.
 *
 * Determinism rules the implementation keeps (see docs/DECISIONS.md):
 *   - every processor updates its state per sample, so the output does not
 *     depend on how the host slices time into buffers (256 live, 8192 offline);
 *   - no fused multiply-add contraction, no fast-math;
 *   - the floating-point environment (flush-to-zero) is set by the core on
 *     entry to every render call and restored on exit, so it is the same on
 *     the audio thread and on an export thread.
 */
#ifndef SFCORE_H
#define SFCORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SF_MAX_STEMS 16
#define SF_MAX_EQ_BANDS 6

typedef struct sf_engine sf_engine;

typedef enum {
    SF_EQ_OFF = 0,
    SF_EQ_PEAK = 1,
    SF_EQ_LOW_SHELF = 2,
    SF_EQ_HIGH_SHELF = 3,
    SF_EQ_HIGH_PASS = 4,  /* 2nd order, Q sets resonance */
    SF_EQ_LOW_PASS = 5
} sf_eq_type;

typedef struct {
    int32_t type;      /* sf_eq_type */
    double freq_hz;
    double gain_db;
    double q;
} sf_eq_band;

typedef struct {
    int32_t enabled;
    double threshold_db;
    double ratio;          /* >= 1 */
    double knee_db;        /* soft-knee width, 0 = hard */
    double attack_ms;
    double release_ms;
    double makeup_db;
} sf_compressor;

typedef struct {
    sf_eq_band eq[SF_MAX_EQ_BANDS];
    sf_compressor comp;
    double gain_db;        /* fader */
    double pan;            /* -1 .. +1, constant-power, applied to the stereo image as balance */
    int32_t mute;
} sf_stem_params;

/* Timing of the render calls, for proving the live path is glitch-free. */
typedef struct {
    uint64_t calls;
    uint64_t frames;
    uint64_t max_call_ns;
    uint64_t total_ns;
    uint64_t over_budget;   /* calls that took longer than their own frames last */
    uint32_t min_frames_per_call;
    uint32_t max_frames_per_call;
} sf_render_stats;

const char *sf_version(void);

sf_engine *sf_engine_create(double sample_rate);
void sf_engine_destroy(sf_engine *e);

/* Stems are host-owned, non-interleaved stereo float buffers that must stay
 * valid while the engine can render. Returns the stem index or -1. */
int32_t sf_engine_add_stem(sf_engine *e, const float *left, const float *right, uint64_t frames);

/* Parameters. Safe to call from one control thread while another renders: the change
 * takes effect at the start of the next sf_engine_render or sf_engine_reset. */
void sf_engine_set_stem_params(sf_engine *e, int32_t stem, const sf_stem_params *p);
void sf_stem_params_default(sf_stem_params *p);

/* Clears every filter, detector and smoother, and moves the playhead. */
void sf_engine_reset(sf_engine *e, uint64_t playhead);
uint64_t sf_engine_playhead(const sf_engine *e);
uint64_t sf_engine_length(const sf_engine *e);

/* Renders nframes of the processed mix into out_l / out_r and advances the
 * playhead. Past the end of the stems it renders silence (tails included).
 * Real-time safe: no allocation, no locks, no I/O. */
void sf_engine_render(sf_engine *e, float *out_l, float *out_r, uint32_t nframes);

/* Optional: every rendered frame is also copied here (preallocated, host-owned),
 * until it is full. The spike uses this to capture the live output. */
void sf_engine_set_capture(sf_engine *e, float *cap_l, float *cap_r, uint64_t capacity);
uint64_t sf_engine_captured(const sf_engine *e);

void sf_engine_stats(const sf_engine *e, sf_render_stats *out);
void sf_engine_reset_stats(sf_engine *e);

/* 24-bit quantisation, identical on every platform: round half away from
 * zero on x * 2^23, then clamp. Writes 3 little-endian bytes per sample,
 * interleaving the two channels. */
void sf_quantize_s24le_interleaved(const float *l, const float *r, uint64_t frames, uint8_t *out);

#ifdef __cplusplus
}
#endif

#endif /* SFCORE_H */
