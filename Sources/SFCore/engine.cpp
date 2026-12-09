// sfcore: the mix engine. MIT licence.
#pragma STDC FP_CONTRACT OFF

#include "dsp.hpp"

#include <atomic>
#include <chrono>
#include <cstring>
#include <new>

namespace {

constexpr uint32_t kChunk = 512;  // internal scratch size; results do not depend on it

struct Stem {
    const float *src[2] = {nullptr, nullptr};
    uint64_t frames = 0;
    sf_stem_params params{};
    sf::Biquad eq[SF_MAX_EQ_BANDS];
    sf::Compressor comp;
    sf::Smoothed gainL, gainR;

    // Parameter mailbox (a seqlock): the UI thread writes `pending`, the audio
    // thread picks it up at the start of its next render call or reset. The
    // audio thread never waits; if it catches a write half-done it keeps the
    // old parameters for one more call. Offline renders set parameters before
    // rendering, so they see them from the first sample, as before.
    sf_stem_params pending{};
    std::atomic<uint32_t> seq{0};
    uint32_t applied = 0;

    void post(const sf_stem_params &p) {
        const uint32_t s0 = seq.load(std::memory_order_relaxed);
        seq.store(s0 + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        std::memcpy(&pending, &p, sizeof p);
        seq.store(s0 + 2, std::memory_order_release);
    }

    void collect(double fs) {
        const uint32_t s1 = seq.load(std::memory_order_acquire);
        if ((s1 & 1u) || s1 == applied) return;
        sf_stem_params copy;
        std::memcpy(&copy, &pending, sizeof copy);
        std::atomic_thread_fence(std::memory_order_acquire);
        if (seq.load(std::memory_order_relaxed) != s1) return;
        params = copy;
        applied = s1;
        design(fs);
    }

    void design(double fs) {
        for (int b = 0; b < SF_MAX_EQ_BANDS; ++b) eq[b].design(params.eq[b], fs);
        comp.design(params.comp, fs);
        const double g = params.mute ? 0.0 : sf::dbToGain(params.gain_db);
        const double pan = std::clamp(params.pan, -1.0, 1.0);
        if (pan == 0.0) {
            // Centre is exactly unity: cos(π/4)·√2 is 1.0000000000000002 in doubles.
            gainL.target = gainR.target = g;
        } else {
            // Constant-power balance, normalised so the centre is unity on both sides.
            const double angle = (pan + 1.0) * sf::kPi / 4.0;
            gainL.target = g * std::cos(angle) * std::sqrt(2.0);
            gainR.target = g * std::sin(angle) * std::sqrt(2.0);
        }
    }

    void reset() {
        for (auto &b : eq) b.reset();
        comp.reset();
        gainL.snap();
        gainR.snap();
    }
};

}  // namespace

struct sf_engine {
    double fs = 48000;
    Stem stems[SF_MAX_STEMS];
    int32_t stemCount = 0;
    uint64_t length = 0;
    uint64_t playhead = 0;

    double mixL[kChunk], mixR[kChunk];

    float *capL = nullptr, *capR = nullptr;
    uint64_t capCapacity = 0, captured = 0;

    sf_render_stats stats{};
};

extern "C" {

const char *sf_version(void) { return "sfcore 0.0.1 (phase 0 spike)"; }

void sf_stem_params_default(sf_stem_params *p) {
    std::memset(p, 0, sizeof *p);
    for (int b = 0; b < SF_MAX_EQ_BANDS; ++b) {
        p->eq[b].type = SF_EQ_OFF;
        p->eq[b].freq_hz = 1000;
        p->eq[b].q = 0.707;
    }
    p->comp.enabled = 0;
    p->comp.threshold_db = -18;
    p->comp.ratio = 2;
    p->comp.knee_db = 6;
    p->comp.attack_ms = 10;
    p->comp.release_ms = 120;
    p->comp.makeup_db = 0;
    p->gain_db = 0;
    p->pan = 0;
    p->mute = 0;
}

sf_engine *sf_engine_create(double sample_rate) {
    auto *e = new (std::nothrow) sf_engine();
    if (!e) return nullptr;
    e->fs = sample_rate;
    sf_engine_reset_stats(e);
    return e;
}

void sf_engine_destroy(sf_engine *e) { delete e; }

int32_t sf_engine_add_stem(sf_engine *e, const float *left, const float *right, uint64_t frames) {
    if (e->stemCount >= SF_MAX_STEMS || !left || !right) return -1;
    Stem &s = e->stems[e->stemCount];
    s.src[0] = left;
    s.src[1] = right;
    s.frames = frames;
    sf_stem_params_default(&s.params);
    s.gainL.setTime(20, e->fs);
    s.gainR.setTime(20, e->fs);
    s.design(e->fs);
    s.reset();
    e->length = std::max(e->length, frames);
    return e->stemCount++;
}

void sf_engine_set_stem_params(sf_engine *e, int32_t stem, const sf_stem_params *p) {
    if (stem < 0 || stem >= e->stemCount || !p) return;
    e->stems[stem].post(*p);
}

void sf_engine_reset(sf_engine *e, uint64_t playhead) {
    for (int32_t i = 0; i < e->stemCount; ++i) {
        e->stems[i].collect(e->fs);
        e->stems[i].reset();
    }
    e->playhead = playhead;
}

uint64_t sf_engine_playhead(const sf_engine *e) { return e->playhead; }
uint64_t sf_engine_length(const sf_engine *e) { return e->length; }

void sf_engine_set_capture(sf_engine *e, float *cap_l, float *cap_r, uint64_t capacity) {
    e->capL = cap_l;
    e->capR = cap_r;
    e->capCapacity = (cap_l && cap_r) ? capacity : 0;
    e->captured = 0;
}

uint64_t sf_engine_captured(const sf_engine *e) { return e->captured; }

static void renderChunk(sf_engine *e, float *outL, float *outR, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) e->mixL[i] = e->mixR[i] = 0.0;

    for (int32_t si = 0; si < e->stemCount; ++si) {
        Stem &s = e->stems[si];
        for (uint32_t i = 0; i < n; ++i) {
            const uint64_t pos = e->playhead + i;
            double l = 0.0, r = 0.0;
            if (pos < s.frames) {
                l = s.src[0][pos];
                r = s.src[1][pos];
            }
            for (auto &band : s.eq) {
                if (!band.active) continue;
                l = band.process(0, l);
                r = band.process(1, r);
            }
            if (s.params.comp.enabled) {
                const double g = s.comp.gain(l, r);
                l *= g;
                r *= g;
            }
            // Stems are summed in index order, one sample at a time: the order
            // of the additions never depends on the chunking.
            e->mixL[i] += l * s.gainL.next();
            e->mixR[i] += r * s.gainR.next();
        }
    }

    for (uint32_t i = 0; i < n; ++i) {
        outL[i] = static_cast<float>(e->mixL[i]);
        outR[i] = static_cast<float>(e->mixR[i]);
    }

    if (e->captured < e->capCapacity) {
        const uint64_t room = e->capCapacity - e->captured;
        const uint64_t k = n < room ? n : room;
        std::memcpy(e->capL + e->captured, outL, k * sizeof(float));
        std::memcpy(e->capR + e->captured, outR, k * sizeof(float));
        e->captured += k;
    }
    e->playhead += n;
}

void sf_engine_render(sf_engine *e, float *out_l, float *out_r, uint32_t nframes) {
    const auto t0 = std::chrono::steady_clock::now();
    {
        sf::ScopedFlushToZero ftz;
        for (int32_t i = 0; i < e->stemCount; ++i) e->stems[i].collect(e->fs);
        uint32_t done = 0;
        while (done < nframes) {
            const uint32_t n = std::min(kChunk, nframes - done);
            renderChunk(e, out_l + done, out_r + done, n);
            done += n;
        }
    }
    const auto ns = static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
    auto &st = e->stats;
    st.calls += 1;
    st.frames += nframes;
    st.total_ns += ns;
    if (ns > st.max_call_ns) st.max_call_ns = ns;
    if (static_cast<double>(ns) > static_cast<double>(nframes) * 1e9 / e->fs) st.over_budget += 1;
    if (nframes < st.min_frames_per_call) st.min_frames_per_call = nframes;
    if (nframes > st.max_frames_per_call) st.max_frames_per_call = nframes;
}

void sf_engine_stats(const sf_engine *e, sf_render_stats *out) { *out = e->stats; }

void sf_engine_reset_stats(sf_engine *e) {
    std::memset(&e->stats, 0, sizeof e->stats);
    e->stats.min_frames_per_call = UINT32_MAX;
}

void sf_quantize_s24le_interleaved(const float *l, const float *r, uint64_t frames, uint8_t *out) {
    auto q = [](float x) -> int32_t {
        double v = static_cast<double>(x) * 8388608.0;
        v = v >= 0.0 ? std::floor(v + 0.5) : std::ceil(v - 0.5);
        if (v > 8388607.0) v = 8388607.0;
        if (v < -8388608.0) v = -8388608.0;
        return static_cast<int32_t>(v);
    };
    for (uint64_t i = 0; i < frames; ++i) {
        const int32_t s[2] = {q(l[i]), q(r[i])};
        for (int c = 0; c < 2; ++c) {
            const uint32_t u = static_cast<uint32_t>(s[c]);
            *out++ = static_cast<uint8_t>(u & 0xff);
            *out++ = static_cast<uint8_t>((u >> 8) & 0xff);
            *out++ = static_cast<uint8_t>((u >> 16) & 0xff);
        }
    }
}

}  // extern "C"
