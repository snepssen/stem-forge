// sfcore internals: the processors. MIT licence.
//
// Every processor here is a per-sample state machine in double precision.
// Nothing looks at the host's buffer size, which is what lets a 256-frame
// live callback and an 8192-frame export produce the same bits.
#pragma once

#pragma STDC FP_CONTRACT OFF

#include <cmath>
#include <cstdint>
#include <algorithm>

#include "sfcore.h"

#if defined(__aarch64__) || defined(_M_ARM64)
#define SF_ARM64 1
#elif defined(__x86_64__) || defined(_M_X64)
#include <xmmintrin.h>
#include <pmmintrin.h>
#define SF_X64 1
#endif

namespace sf {

constexpr double kPi = 3.14159265358979323846;

// Flush-to-zero for the duration of a render call, restored afterwards. Set
// here rather than by the host, so the live thread and an export thread run
// the same arithmetic whatever mode they started in.
class ScopedFlushToZero {
public:
    ScopedFlushToZero() {
#if SF_ARM64
        saved_ = __builtin_arm_rsr64("fpcr");
        __builtin_arm_wsr64("fpcr", saved_ | (1ull << 24));  // FZ
#elif SF_X64
        saved_ = _mm_getcsr();
        _mm_setcsr(saved_ | 0x8040);  // FTZ | DAZ
#endif
    }
    ~ScopedFlushToZero() {
#if SF_ARM64
        __builtin_arm_wsr64("fpcr", saved_);
#elif SF_X64
        _mm_setcsr(saved_);
#endif
    }
    ScopedFlushToZero(const ScopedFlushToZero &) = delete;
    ScopedFlushToZero &operator=(const ScopedFlushToZero &) = delete;

private:
#if SF_ARM64
    uint64_t saved_ = 0;
#else
    unsigned int saved_ = 0;
#endif
};

inline double dbToGain(double db) { return std::pow(10.0, db / 20.0); }

// RBJ Audio EQ Cookbook biquad, transposed direct form II, one per channel.
struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    double z1[2] = {0, 0}, z2[2] = {0, 0};
    bool active = false;

    void reset() { z1[0] = z1[1] = z2[0] = z2[1] = 0; }

    void design(const sf_eq_band &band, double fs) {
        active = band.type != SF_EQ_OFF;
        if (!active) { b0 = 1; b1 = b2 = a1 = a2 = 0; return; }
        const double f = std::clamp(band.freq_hz, 1.0, fs * 0.49);
        const double q = std::max(band.q, 0.05);
        const double w0 = 2.0 * kPi * f / fs;
        const double cw = std::cos(w0), sw = std::sin(w0);
        const double alpha = sw / (2.0 * q);
        const double A = std::pow(10.0, band.gain_db / 40.0);
        double nb0, nb1, nb2, na0, na1, na2;
        switch (band.type) {
        case SF_EQ_PEAK:
            nb0 = 1 + alpha * A; nb1 = -2 * cw; nb2 = 1 - alpha * A;
            na0 = 1 + alpha / A; na1 = -2 * cw; na2 = 1 - alpha / A;
            break;
        case SF_EQ_LOW_SHELF: {
            const double sq = 2 * std::sqrt(A) * alpha;
            nb0 = A * ((A + 1) - (A - 1) * cw + sq);
            nb1 = 2 * A * ((A - 1) - (A + 1) * cw);
            nb2 = A * ((A + 1) - (A - 1) * cw - sq);
            na0 = (A + 1) + (A - 1) * cw + sq;
            na1 = -2 * ((A - 1) + (A + 1) * cw);
            na2 = (A + 1) + (A - 1) * cw - sq;
            break;
        }
        case SF_EQ_HIGH_SHELF: {
            const double sq = 2 * std::sqrt(A) * alpha;
            nb0 = A * ((A + 1) + (A - 1) * cw + sq);
            nb1 = -2 * A * ((A - 1) + (A + 1) * cw);
            nb2 = A * ((A + 1) + (A - 1) * cw - sq);
            na0 = (A + 1) - (A - 1) * cw + sq;
            na1 = 2 * ((A - 1) - (A + 1) * cw);
            na2 = (A + 1) - (A - 1) * cw - sq;
            break;
        }
        case SF_EQ_HIGH_PASS:
            nb0 = (1 + cw) / 2; nb1 = -(1 + cw); nb2 = (1 + cw) / 2;
            na0 = 1 + alpha; na1 = -2 * cw; na2 = 1 - alpha;
            break;
        case SF_EQ_LOW_PASS:
            nb0 = (1 - cw) / 2; nb1 = 1 - cw; nb2 = (1 - cw) / 2;
            na0 = 1 + alpha; na1 = -2 * cw; na2 = 1 - alpha;
            break;
        default:
            active = false; b0 = 1; b1 = b2 = a1 = a2 = 0; return;
        }
        b0 = nb0 / na0; b1 = nb1 / na0; b2 = nb2 / na0;
        a1 = na1 / na0; a2 = na2 / na0;
    }

    // Fixed filters for the processors' own use (no gain): a band-pass with
    // 0 dB at its centre, and 2nd-order high/low-pass.
    void bandpass(double freq, double q, double fs) {
        const double f = std::clamp(freq, 1.0, fs * 0.49);
        const double w0 = 2.0 * kPi * f / fs;
        const double alpha = std::sin(w0) / (2.0 * std::max(q, 0.05));
        const double a0 = 1 + alpha;
        b0 = alpha / a0; b1 = 0; b2 = -alpha / a0;
        a1 = -2 * std::cos(w0) / a0; a2 = (1 - alpha) / a0;
        active = true;
    }
    void pass(int32_t type, double freq, double q, double fs) {
        sf_eq_band b{type, freq, 0.0, q};
        design(b, fs);
    }

    inline double process(int ch, double x) {
        const double y = b0 * x + z1[ch];
        z1[ch] = b1 * x - a1 * y + z2[ch];
        z2[ch] = b2 * x - a2 * y;
        return y;
    }
};

// The BS.1770 pre-filter (high shelf) and RLB high-pass for any rate,
// re-derived from their analogue prototypes (exactly the standard's
// coefficients at 48 kHz).
inline void kWeighting(double fs, Biquad &shelf, Biquad &hp) {
    {
        const double G = 3.999843853973347, f0 = 1681.974450955533, Q = 0.7071752369554196;
        const double K = std::tan(kPi * f0 / fs);
        const double Vh = std::pow(10.0, G / 20.0);
        const double Vb = std::pow(Vh, 0.4996667741545416);
        const double a0 = 1 + K / Q + K * K;
        shelf.b0 = (Vh + Vb * K / Q + K * K) / a0;
        shelf.b1 = 2 * (K * K - Vh) / a0;
        shelf.b2 = (Vh - Vb * K / Q + K * K) / a0;
        shelf.a1 = 2 * (K * K - 1) / a0;
        shelf.a2 = (1 - K / Q + K * K) / a0;
    }
    {
        const double f0 = 38.13547087602444, Q = 0.5003270373238773;
        const double K = std::tan(kPi * f0 / fs);
        const double a0 = 1 + K / Q + K * K;
        hp.b0 = 1.0; hp.b1 = -2.0; hp.b2 = 1.0;
        hp.a1 = 2 * (K * K - 1) / a0;
        hp.a2 = (1 - K / Q + K * K) / a0;
    }
    shelf.active = hp.active = true;
}

// Feed-forward, stereo-linked compressor in the log domain: a soft-knee gain
// computer followed by a branching attack/release smoother on the gain
// reduction (Giannoulis, Massberg & Reiss, JAES 2012).
struct Compressor {
    sf_compressor p{};
    double attackCoef = 0, releaseCoef = 0, makeup = 1;
    double reductionDb = 0;  // smoothed, >= 0

    void reset() { reductionDb = 0; }

    void design(const sf_compressor &params, double fs) {
        p = params;
        attackCoef = std::exp(-1.0 / (std::max(p.attack_ms, 0.01) * 0.001 * fs));
        releaseCoef = std::exp(-1.0 / (std::max(p.release_ms, 0.01) * 0.001 * fs));
        makeup = dbToGain(p.makeup_db);
    }

    inline double staticCurve(double xDb) const {
        const double T = p.threshold_db, R = std::max(p.ratio, 1.0), W = std::max(p.knee_db, 0.0);
        const double over = xDb - T;
        if (2.0 * over < -W) return xDb;
        if (W > 0.0 && 2.0 * std::fabs(over) <= W) {
            const double t = over + W / 2.0;
            return xDb + (1.0 / R - 1.0) * t * t / (2.0 * W);
        }
        return T + over / R;
    }

    // Returns the linear gain to apply to this sample.
    inline double gain(double l, double r) {
        const double peak = std::max(std::fabs(l), std::fabs(r));
        const double xDb = 20.0 * std::log10(std::max(peak, 1e-10));
        const double target = xDb - staticCurve(xDb);
        const double c = target > reductionDb ? attackCoef : releaseCoef;
        reductionDb = c * reductionDb + (1.0 - c) * target;
        return std::pow(10.0, -reductionDb / 20.0) * makeup;
    }
};

// A per-sample one-pole glide toward a target gain, so a fader move never
// clicks and never depends on where a buffer boundary fell.
struct Smoothed {
    double current = 1, target = 1, coef = 0;
    void setTime(double ms, double fs) { coef = std::exp(-1.0 / (ms * 0.001 * fs)); }
    void snap() { current = target; }
    // Written as target + c·(current − target) so that, once arrived, it stays
    // exactly on target: unity gain must be exactly 1.0, or a bypassed mix
    // stops being the bit-exact sum of its stems.
    inline double next() {
        current = target + coef * (current - target);
        return current;
    }
};

// One-pole attack/release follower of a level (linear or dB), per sample.
struct Follower {
    double attack = 0, release = 0, value = 0;
    void setTimes(double attackMs, double releaseMs, double fs) {
        attack = std::exp(-1.0 / (std::max(attackMs, 0.01) * 0.001 * fs));
        release = std::exp(-1.0 / (std::max(releaseMs, 0.01) * 0.001 * fs));
    }
    inline double next(double x) {
        const double c = x > value ? attack : release;
        value = x + c * (value - x);
        return value;
    }
};

inline double toDb(double x) { return 20.0 * std::log10(std::max(x, 1e-10)); }

// A cut that follows a key (see sf_dyn_band). The key filter and the band
// filter keep their state every sample, whatever the cut, so switching a
// dip on later in the song gives the same result as having it on all along.
struct DynBand {
    sf_dyn_band p{};
    Biquad band, key;
    bool keyFiltered = false;
    double attackCoef = 0, releaseCoef = 0, slope = 0;
    double cutDb = 0;

    void reset() { band.reset(); key.reset(); cutDb = 0; }

    void design(const sf_dyn_band &params, double fs) {
        p = params;
        if (p.shape == SF_DYN_BAND) band.bandpass(p.freq_hz, p.q, fs);
        keyFiltered = p.key_freq_hz > 0;
        if (keyFiltered) key.bandpass(p.key_freq_hz, p.key_q, fs);
        attackCoef = std::exp(-1.0 / (std::max(p.attack_ms, 0.01) * 0.001 * fs));
        releaseCoef = std::exp(-1.0 / (std::max(p.release_ms, 0.01) * 0.001 * fs));
        slope = 1.0 - 1.0 / std::max(p.ratio, 1.0);
    }

    // kl, kr: the key's two channels. Returns the linear gain for this sample.
    inline double gain(double kl, double kr) {
        if (keyFiltered) { kl = key.process(0, kl); kr = key.process(1, kr); }
        const double lvl = toDb(std::max(std::fabs(kl), std::fabs(kr)));
        const double target = std::clamp((lvl - p.threshold_db) * slope, 0.0, std::max(p.max_cut_db, 0.0));
        const double c = target > cutDb ? attackCoef : releaseCoef;
        cutDb = target + c * (cutDb - target);
        return std::pow(10.0, -cutDb / 20.0);
    }

    inline void apply(double g, double &l, double &r) {
        if (p.shape == SF_DYN_WIDE) { l *= g; r *= g; return; }
        const double bl = band.process(0, l), br = band.process(1, r);
        l += (g - 1.0) * bl;
        r += (g - 1.0) * br;
    }
};

// Everything below the frequency in the middle: the side signal through a
// 4th-order (Linkwitz-Riley) high-pass.
struct MonoBelow {
    Biquad hp1, hp2;
    bool active = false;
    void reset() { hp1.reset(); hp2.reset(); }
    void design(double freq, double fs) {
        active = freq > 0;
        if (active) { hp1.pass(SF_EQ_HIGH_PASS, freq, 0.70710678118654752, fs); hp2 = hp1; }
    }
    inline void process(double &l, double &r) {
        const double m = 0.5 * (l + r);
        const double s = hp2.process(0, hp1.process(0, 0.5 * (l - r)));
        l = m + s;
        r = m - s;
    }
};

// Psychoacoustic bass (see sf_harmonics).
struct Harmonics {
    sf_harmonics p{};
    Biquad lp1, lp2, outHp, outLp;
    double env = 0, envRelease = 0;
    void reset() { lp1.reset(); lp2.reset(); outHp.reset(); outLp.reset(); env = 0; }
    void design(const sf_harmonics &params, double fs) {
        p = params;
        if (!p.enabled) return;
        const double fc = std::max(p.cutoff_hz, 20.0);
        lp1.pass(SF_EQ_LOW_PASS, fc, 0.70710678118654752, fs);
        lp2 = lp1;
        outHp.pass(SF_EQ_HIGH_PASS, fc * 0.5, 0.70710678118654752, fs);
        outLp.pass(SF_EQ_LOW_PASS, std::min(fc * 4.0, fs * 0.45), 0.70710678118654752, fs);
        envRelease = std::exp(-1.0 / (0.150 * fs));
    }
    inline void process(double &l, double &r) {
        const double low = lp2.process(0, lp1.process(0, 0.5 * (l + r)));
        const double a = std::fabs(low);
        env = a > env ? a : env * envRelease;
        double h = 0;
        if (env > 1e-7) {
            const double u = std::clamp(low / env, -1.0, 1.0);
            const double w2 = std::clamp(p.second, 0.0, 1.0);
            h = env * (w2 * (2 * u * u - 1) + (1 - w2) * (4 * u * u * u - 3 * u));
        }
        h = outLp.process(0, outHp.process(0, h)) * p.amount;
        l += h;
        r += h;
    }
};

// Transient shaper (see sf_transient).
struct TransientShaper {
    sf_transient p{};
    Follower fast, slow, smooth;
    void reset() { fast.value = slow.value = 0; smooth.value = 0; }
    void design(const sf_transient &params, double fs) {
        p = params;
        fast.setTimes(0.3, 30, fs);
        slow.setTimes(20, 150, fs);
        smooth.setTimes(0.5, 0.5, fs);
    }
    inline double gain(double l, double r) {
        const double x = std::max(std::fabs(l), std::fabs(r));
        const double f = fast.next(x), s = slow.next(x);
        const double diff = toDb(f + 1e-9) - toDb(s + 1e-9);
        double g = diff > 0 ? p.attack * diff : -p.sustain * diff;
        g = std::clamp(g, -p.max_db, p.max_db);
        return std::pow(10.0, smooth.next(g) / 20.0);
    }
};

// 4× interpolation between samples, for true peak: a Blackman-windowed sinc,
// T taps per phase; the value between x[m−D] and x[m−D+1] (D = T/2 − 1)
// is known once x[m] is in.
template <int T>
struct TruePeakDetector {
    static_assert((T & (T - 1)) == 0, "T must be a power of two");
    static constexpr int D = T / 2 - 1;
    double h[3][T];
    double x[2][T];
    int pos = 0;
    TruePeakDetector() {
        for (int k = 1; k <= 3; ++k)
            for (int j = 0; j < T; ++j) {
                const double t = j - D + k / 4.0;          // x[m−j] to the point m−D+k/4
                const double L = T / 2.0;
                const double w = std::fabs(t) >= L ? 0.0 : 0.42 + 0.5 * std::cos(kPi * t / L) + 0.08 * std::cos(2 * kPi * t / L);
                h[k - 1][j] = (t == 0 ? 1.0 : std::sin(kPi * t) / (kPi * t)) * w;
            }
        reset();
    }
    void reset() { for (auto &c : x) for (auto &v : c) v = 0; pos = 0; }
    // Push one stereo sample; returns the peak over [m−D, m−D+1).
    inline double push(double l, double r) {
        pos = (pos + 1) & (T - 1);
        x[0][pos] = l; x[1][pos] = r;
        double peak = 0;
        for (int c = 0; c < 2; ++c) {
            peak = std::max(peak, std::fabs(x[c][(pos - D) & (T - 1)]));
            for (int k = 0; k < 3; ++k) {
                double acc = 0;
                for (int j = 0; j < T; ++j) acc += h[k][j] * x[c][(pos - j) & (T - 1)];
                peak = std::max(peak, std::fabs(acc));
            }
        }
        return peak;
    }
};

// Lookahead true-peak limiter. req[t] = min(1, ceiling / peak around t);
// A[t] = min of req over [t, t+L−1]; G[t] = mean of A over [t−L+1, t], so
// G[t] ≤ req[t] for every t and the gain ramps over L samples; then a
// release that only slows recovery. The audio is delayed by L − 1 + D.
struct Limiter {
    static constexpr int kTaps = 32;
    static constexpr int kMax = 2048;            // ring size, ≥ latency + L
    TruePeakDetector<kTaps> detector;
    sf_limiter p{};
    int L = 1;
    uint32_t latency = 0;
    double ceiling = 1, releaseCoef = 0;
    double audio[2][kMax];
    double req[kMax];                            // req by time index
    int dq[kMax]; int64_t dqHead = 0, dqTail = 0;    // monotonic deque of times (min of req)
    double A[kMax]; double sumA = 0;
    double rel = 1, gain = 1;
    uint64_t n = 0;                              // samples pushed since reset

    void setup(double fs) {
        L = std::max(1, static_cast<int>(std::lround(0.002 * fs)));
        latency = static_cast<uint32_t>(L - 1 + TruePeakDetector<kTaps>::D);
        reset();
    }
    void design(const sf_limiter &params, double fs) {
        p = params;
        ceiling = std::pow(10.0, p.ceiling_dbtp / 20.0);
        releaseCoef = std::exp(-1.0 / (std::max(p.release_ms, 1.0) * 0.001 * fs));
    }
    void reset() {
        detector.reset();
        for (int i = 0; i < kMax; ++i) { audio[0][i] = audio[1][i] = 0; req[i] = 1; A[i] = 1; }
        dqHead = dqTail = 0; sumA = L; rel = 1; gain = 1; n = 0;
    }

    static inline int64_t slot(int64_t time) { return ((time % kMax) + kMax) % kMax; }

    // Pushes x[m]; returns y[m − latency] in l, r, and the gain applied.
    // Times before the first sample count as silence (req = 1), so the gain
    // is right from the very first frame out.
    inline double process(double &l, double &r) {
        const int64_t m = static_cast<int64_t>(n);
        audio[0][m % kMax] = l; audio[1][m % kMax] = r;
        const double pk = detector.push(l, r);
        const int64_t t = m - TruePeakDetector<kTaps>::D;           // req known up to t
        double g = 1.0;
        if (t >= 0) {
            req[t % kMax] = (p.enabled && pk > ceiling) ? ceiling / pk : 1.0;
            while (dqTail > dqHead && req[dq[(dqTail - 1) % kMax]] >= req[t % kMax]) --dqTail;
            dq[dqTail % kMax] = static_cast<int>(t % kMax);
            ++dqTail;
            const int64_t u = t - (L - 1);                          // A[u] = min req[max(u,0) .. t]
            while (dqTail > dqHead && dqIndexTime(dq[dqHead % kMax], t) < u) ++dqHead;
            const double a = req[dq[dqHead % kMax]];
            const int64_t first = -(L - 1);                         // the first A computed
            sumA += a - (u - L >= first ? A[slot(u - L)] : 1.0);    // in: A[u]; out: A[u − L]
            A[slot(u)] = a;
            if (slot(u) % L == 0) {                                 // exact sum now and then: no drift
                sumA = 0;
                for (int i = 0; i < L; ++i) sumA += u - i >= first ? A[slot(u - i)] : 1.0;
            }
            g = std::min(1.0, sumA / L);
            rel = g < rel ? g : g + releaseCoef * (rel - g);
            g = std::min(g, rel);
        }
        gain = p.enabled ? g : 1.0;
        const int64_t out = m - static_cast<int64_t>(latency);
        if (out >= 0) {
            l = audio[0][out % kMax] * gain;
            r = audio[1][out % kMax] * gain;
        } else {
            l = r = 0;
        }
        ++n;
        return gain;
    }

    // dq stores ring slots; recover the time from the newest time t.
    static inline int64_t dqIndexTime(int slot, int64_t t) {
        int64_t back = (t % kMax) - slot;
        if (back < 0) back += kMax;
        return t - back;
    }
};

}  // namespace sf
