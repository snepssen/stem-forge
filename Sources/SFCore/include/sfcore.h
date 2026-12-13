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

/* A dynamic band: a cut that follows a key signal (Phase 3).
 *   shape BAND: y = x + (g − 1)·bandpass(x), a bell that dips by the cut
 *   shape WIDE: y = g·x, the whole stem (a ducker)
 * The key is this stem's own signal at this point of the chain (key_stem
 * −1) or another stem's unprocessed source, band-passed at key_freq_hz
 * (0 = unfiltered). cut = (key level − threshold)·(1 − 1/ratio), at most
 * max_cut_db, smoothed with attack/release. */
typedef enum { SF_DYN_OFF = 0, SF_DYN_BAND = 1, SF_DYN_WIDE = 2 } sf_dyn_shape;

typedef struct {
    int32_t shape;         /* sf_dyn_shape */
    double freq_hz;        /* BAND: centre */
    double q;
    int32_t key_stem;      /* −1 = self */
    double key_freq_hz;    /* 0 = unfiltered */
    double key_q;
    double threshold_db;
    double ratio;
    double max_cut_db;     /* > 0 */
    double attack_ms;
    double release_ms;
} sf_dyn_band;

#define SF_MAX_DYN_BANDS 3

/* Psychoacoustic bass: the stem's low band (below cutoff_hz, mono) drives
 * a level-independent waveshaper (Chebyshev T2/T3 on the envelope-normalised
 * signal), whose 2nd and 3rd harmonics are added back so a note the speaker
 * can't play is heard from its overtones. */
typedef struct {
    int32_t enabled;
    double cutoff_hz;
    double amount;         /* harmonics level against the low band, 0..1 */
    double second;         /* share of the 2nd harmonic, 0..1; the rest is 3rd */
} sf_harmonics;

/* Two envelope followers (fast, slow); where the fast one leads, the hit's
 * attack is lifted by attack·(fast − slow) dB, at most max_db; where it
 * trails, the tail is scaled by sustain (negative shortens it). */
typedef struct {
    int32_t enabled;
    double attack;         /* 0..1 */
    double sustain;        /* −1..1 */
    double max_db;
} sf_transient;

typedef struct {
    sf_eq_band eq[SF_MAX_EQ_BANDS];
    sf_compressor comp;
    double gain_db;        /* fader */
    double pan;            /* -1 .. +1, constant-power, applied to the stereo image as balance */
    int32_t mute;
    /* Phase 3. Chain order: mono below → dynamic bands → EQ → harmonics →
     * transient shaper → compressor → fader/pan. */
    double mono_below_hz;  /* 0 = off; side signal high-passed (4th order) */
    sf_dyn_band dyn[SF_MAX_DYN_BANDS];
    sf_harmonics harmonics;
    sf_transient transient;
} sf_stem_params;

/* The master bus: EQ → glue compressor → drive → true-peak limiter.
 * The limiter looks ahead and detects peaks between samples (4×
 * oversampled); its delay is constant (sf_engine_latency) and the engine
 * compensates it, so the output stays aligned with the stems whether the
 * limiter is on or not. */
typedef struct {
    int32_t enabled;
    double ceiling_dbtp;
    double release_ms;
} sf_limiter;

typedef struct {
    sf_eq_band eq[SF_MAX_EQ_BANDS];
    sf_compressor comp;
    double drive_db;
    sf_limiter limiter;
} sf_master_params;

/* Gain reduction on the master, accumulated since the last reset of the
 * stats (sf_engine_reset_master_stats). */
typedef struct {
    uint64_t frames;
    double comp_gr_sum_db, comp_gr_max_db;
    double limiter_gr_sum_db, limiter_gr_max_db;
    uint64_t limiter_active_frames;   /* frames with more than 0.1 dB reduction */
} sf_master_stats;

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
void sf_engine_set_master_params(sf_engine *e, const sf_master_params *p);
void sf_master_params_default(sf_master_params *p);

/* ── Listening (Phase 4). Everything here is monitoring only: it runs in
 * sf_engine_render (the live preview) after the master, and never in
 * sf_engine_render_export, so nothing heard through it can end up in a file.
 *
 * What is heard: the processed master, the original (the stems summed raw,
 * with this engine's mutes), or an alternative buffer the host supplies (a
 * codec round-trip of the master), each at its own gain, sample-aligned with
 * the playhead. Switching crossfades over 15 ms. Then the playback
 * simulation: an optional fold to mono, an EQ curve and a level. */
typedef enum { SF_LISTEN_PROCESSED = 0, SF_LISTEN_ORIGINAL = 1, SF_LISTEN_ALT = 2 } sf_listen;

void sf_engine_set_listen(sf_engine *e, int32_t source, double gain_db);

/* Host-owned, frames long, aligned with the stems; set it only while nothing
 * renders (stop the live output first). NULL removes it. */
void sf_engine_set_alt_source(sf_engine *e, const float *left, const float *right, uint64_t frames);

#define SF_MAX_MONITOR_BANDS 8
typedef struct {
    int32_t mono;                           /* fold to mono first (phone speakers) */
    sf_eq_band eq[SF_MAX_MONITOR_BANDS];
    double gain_db;                         /* the curve's level correction */
} sf_monitor_params;

void sf_monitor_params_default(sf_monitor_params *p);
void sf_engine_set_monitor(sf_engine *e, const sf_monitor_params *p);

/* Whole-mix tone follows playback simulation and precedes device output.
 * The 50 logarithmic centers cover 20 Hz–20 kHz with Q=1.15.
 * A bypass keeps measuring both sides so the louder side is attenuated.
 * The monitoring stage is independent of the export path. */
#define SF_TONE_BANDS 50
typedef struct {
    double gain_db[SF_TONE_BANDS];
    int32_t bypass;
} sf_tone_params;

void sf_engine_set_tone(sf_engine *e, const sf_tone_params *p);

/* Process a complete master in place with the same filters, starting with
 * zero filter history. Monitoring bypass and level matching do not apply. */
void sf_apply_tone(float *left, float *right, uint64_t frames, double sample_rate, const sf_tone_params *p);

/* Offline peak limiting in place, compensating the lookahead latency.
 * Returns the greatest gain reduction, as a positive dB value. */
double sf_limit_master_peaks(float *left, float *right, uint64_t frames, double sample_rate, double ceiling_dbtp);

/* Live meters of the processed master (what is exported, before the
 * listening section), updated every 100 ms by sf_engine_render. −999 where
 * there is nothing to show yet. */
typedef struct {
    uint64_t hops;                          /* 100 ms steps metered since the last meter reset */
    double momentary_lufs;                  /* 400 ms */
    double short_term_lufs;                 /* 3 s */
    double true_peak_dbtp;                  /* the last 100 ms, 4× oversampled */
    double max_true_peak_dbtp;              /* since the meter reset */
    double correlation;                     /* the last 400 ms, −1 .. 1 */
    double comp_gr_db;                      /* most reduction in the last 100 ms */
    double limiter_gr_db;
    double stem_peak_dbfs[SF_MAX_STEMS];    /* each stem after its fader, the last 100 ms */
} sf_meters;

void sf_engine_meters(const sf_engine *e, sf_meters *out);
/* BS.1770 gated loudness of everything metered since the last meter reset. */
double sf_engine_integrated_lufs(const sf_engine *e);
/* Takes effect at the next render call; sf_engine_reset also resets them. */
void sf_engine_reset_meters(sf_engine *e);

/* A spectrum tap: the mid signal of one stem before (pre) and after its
 * processing (post, before the fader), or with stem −1 of the raw stem sum
 * and the processed master; −2 turns it off. read_tap copies the newest
 * `frames` samples (at most 16384) and returns how many it copied. */
void sf_engine_set_tap(sf_engine *e, int32_t stem);
uint32_t sf_engine_read_tap(const sf_engine *e, float *pre, float *post, uint32_t frames);

/* Frames the output lags the input by internally; sf_engine_reset primes the
 * chain with them, so the host never sees it. Constant for an engine. */
uint32_t sf_engine_latency(const sf_engine *e);

void sf_engine_master_stats(const sf_engine *e, sf_master_stats *out);
void sf_engine_reset_master_stats(sf_engine *e);

/* Clears every filter, detector and smoother, and moves the playhead. */
void sf_engine_reset(sf_engine *e, uint64_t playhead);
uint64_t sf_engine_playhead(const sf_engine *e);
uint64_t sf_engine_length(const sf_engine *e);

/* The live render: nframes of what is heard (the listening section's choice)
 * into out_l / out_r, and advances the playhead. Past the end of the stems it renders silence (tails included).
 * Real-time safe: no allocation, no locks, no I/O. */
void sf_engine_render(sf_engine *e, float *out_l, float *out_r, uint32_t nframes);

/* The same mix with nothing of the listening section: what files are made
 * from. Meters, tap and timing stats are left alone. */
void sf_engine_render_export(sf_engine *e, float *out_l, float *out_r, uint32_t nframes);

/* Optional: every rendered frame of the processed master (before the
 * listening section) is also copied here (preallocated, host-owned),
 * until it is full. The spike uses this to capture the live output. */
void sf_engine_set_capture(sf_engine *e, float *cap_l, float *cap_r, uint64_t capacity);
uint64_t sf_engine_captured(const sf_engine *e);

/* Phase 5: each stem as it enters the master bus (after its chain, fader
 * and pan), written by absolute frame position into a host-owned ring of
 * `capacity` frames (a power of two): frame p lands at p & (capacity-1).
 * The stems run ahead of the master's output by sf_engine_latency frames,
 * so a ring of at least (block + latency) frames holds every frame of the
 * block just rendered. Set it before sf_engine_reset (the reset primes
 * the first frames); NULL turns it off. */
void sf_engine_set_stem_ring(sf_engine *e, int32_t stem, float *l, float *r, uint32_t capacity);

void sf_engine_stats(const sf_engine *e, sf_render_stats *out);
void sf_engine_reset_stats(sf_engine *e);

/* BS.1770-4 / EBU R 128 measurement of a rendered stereo buffer:
 * integrated loudness (gated, 400 ms blocks every 100 ms), loudness range
 * (EBU Tech 3342), maximum short-term (3 s) loudness, true peak (4×
 * oversampled) and sample peak. −999 where there is nothing to measure. */
typedef struct {
    double integrated_lufs;
    double lra_lu;
    double max_short_term_lufs;
    double true_peak_dbtp;
    double sample_peak_dbfs;
} sf_loudness;

void sf_measure_loudness(const float *l, const float *r, uint64_t frames, double sample_rate, sf_loudness *out);

/* 24-bit quantisation, identical on every platform: round half away from
 * zero on x * 2^23, then clamp. Writes 3 little-endian bytes per sample,
 * interleaving the two channels. */
void sf_quantize_s24le_interleaved(const float *l, const float *r, uint64_t frames, uint8_t *out);

/* The same with TPDF dither (two uniform values, ±1 LSB peak) added before
 * rounding. The noise comes from xorshift64* carried in *state, so a file
 * written in any number of pieces from the same seed is the same bytes. */
#define SF_DITHER_SEED 0x5354454D464F5247ull   /* "STEMFORG" */
void sf_quantize_s24le_tpdf(const float *l, const float *r, uint64_t frames, uint8_t *out, uint64_t *state);

#ifdef __cplusplus
}
#endif

#endif /* SFCORE_H */
