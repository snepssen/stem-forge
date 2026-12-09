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

    inline double process(int ch, double x) {
        const double y = b0 * x + z1[ch];
        z1[ch] = b1 * x - a1 * y + z2[ch];
        z2[ch] = b2 * x - a2 * y;
        return y;
    }
};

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

}  // namespace sf
