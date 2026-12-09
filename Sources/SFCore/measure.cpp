// sfcore: loudness measurement (ITU-R BS.1770-4, EBU R 128 / Tech 3342).
// MIT licence. The same definitions as the worker's analysis engine, so the
// two agree; a test checks them against each other.
#pragma STDC FP_CONTRACT OFF

#include "dsp.hpp"

#include <algorithm>
#include <vector>

namespace {

// The BS.1770 pre-filter (high shelf) and RLB high-pass for any rate,
// re-derived from their analogue prototypes (exactly the standard's
// coefficients at 48 kHz).
void kWeighting(double fs, sf::Biquad &shelf, sf::Biquad &hp) {
    {
        const double G = 3.999843853973347, f0 = 1681.974450955533, Q = 0.7071752369554196;
        const double K = std::tan(sf::kPi * f0 / fs);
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
        const double K = std::tan(sf::kPi * f0 / fs);
        const double a0 = 1 + K / Q + K * K;
        hp.b0 = 1.0; hp.b1 = -2.0; hp.b2 = 1.0;
        hp.a1 = 2 * (K * K - 1) / a0;
        hp.a2 = (1 - K / Q + K * K) / a0;
    }
    shelf.active = hp.active = true;
}

inline double lk(double meanSquare) { return -0.691 + 10.0 * std::log10(std::max(meanSquare, 1e-30)); }

// numpy's default percentile: linear between the closest ranks.
double percentile(std::vector<double> v, double q) {
    std::sort(v.begin(), v.end());
    const double idx = q / 100.0 * static_cast<double>(v.size() - 1);
    const size_t lo = static_cast<size_t>(std::floor(idx));
    const size_t hi = std::min(lo + 1, v.size() - 1);
    return v[lo] + (v[hi] - v[lo]) * (idx - static_cast<double>(lo));
}

}  // namespace

extern "C" void sf_measure_loudness(const float *l, const float *r, uint64_t frames, double fs, sf_loudness *out) {
    sf::ScopedFlushToZero ftz;
    out->integrated_lufs = out->lra_lu = out->max_short_term_lufs = -999;
    out->true_peak_dbtp = out->sample_peak_dbfs = -999;
    if (frames == 0) return;

    const uint64_t hop = static_cast<uint64_t>(std::llround(fs * 0.1));
    const uint64_t n = (frames + hop - 1) / hop;
    std::vector<double> z(n, 0.0);           // Σ channels of each 100 ms block's mean square
    sf::Biquad shelf, hp;
    kWeighting(fs, shelf, hp);
    sf::TruePeakDetector<32> tp;
    double peak = 0, tpeak = 0;
    for (uint64_t i = 0; i < frames + sf::TruePeakDetector<32>::D + 1; ++i) {
        const double x0 = i < frames ? l[i] : 0.0, x1 = i < frames ? r[i] : 0.0;
        tpeak = std::max(tpeak, tp.push(x0, x1));
        if (i >= frames) continue;
        peak = std::max(peak, std::max(std::fabs(x0), std::fabs(x1)));
        const double y0 = hp.process(0, shelf.process(0, x0));
        const double y1 = hp.process(1, shelf.process(1, x1));
        z[i / hop] += (y0 * y0 + y1 * y1);
    }
    for (auto &v : z) v /= static_cast<double>(hop);
    std::vector<double> cs(n + 1, 0.0);
    for (uint64_t i = 0; i < n; ++i) cs[i + 1] = cs[i] + z[i];
    auto window = [&](uint64_t a, uint64_t b) { b = std::min(b, n); return (cs[b] - cs[a]) / static_cast<double>(std::max<uint64_t>(b - a, 1)); };

    out->sample_peak_dbfs = peak > 0 ? 20 * std::log10(peak) : -999;
    out->true_peak_dbtp = tpeak > 0 ? 20 * std::log10(tpeak) : -999;

    // integrated: 400 ms blocks every 100 ms, absolute gate −70, relative −10
    {
        const uint64_t nb = n > 3 ? n - 3 : 1;
        std::vector<double> m(nb);
        for (uint64_t j = 0; j < nb; ++j) m[j] = window(j, j + 4);
        double sum = 0; uint64_t cnt = 0;
        for (double v : m) if (lk(v) > -70) { sum += v; ++cnt; }
        if (cnt) {
            const double rel = lk(sum / cnt) - 10;
            double s2 = 0; uint64_t c2 = 0;
            for (double v : m) if (lk(v) > -70 && lk(v) > rel) { s2 += v; ++c2; }
            if (c2) out->integrated_lufs = lk(s2 / c2);
        }
    }
    // short-term (3 s) and loudness range
    {
        const uint64_t nb = n > 29 ? n - 29 : 1;
        std::vector<double> m(nb), l30(nb);
        double mx = -999, sum = 0; uint64_t cnt = 0;
        for (uint64_t j = 0; j < nb; ++j) {
            m[j] = window(j, j + 30);
            l30[j] = lk(m[j]);
            if (l30[j] > -70) { mx = std::max(mx, l30[j]); sum += m[j]; ++cnt; }
        }
        out->max_short_term_lufs = mx;
        if (cnt) {
            const double rel = lk(sum / cnt) - 20;
            std::vector<double> g;
            for (double v : l30) if (v > -70 && v > rel) g.push_back(v);
            if (!g.empty()) out->lra_lu = percentile(g, 95) - percentile(g, 10);
        }
    }
}
