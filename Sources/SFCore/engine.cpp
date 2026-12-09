// sfcore: the mix engine. MIT licence.
#pragma STDC FP_CONTRACT OFF

#include "dsp.hpp"

#include <atomic>
#include <chrono>
#include <cstring>
#include <new>

namespace {

constexpr uint32_t kChunk = 512;  // internal scratch size; results do not depend on it

// Parameter mailbox (a seqlock): the UI thread writes `pending`, the audio
// thread picks it up at the start of its next render call or reset. The
// audio thread never waits; if it catches a write half-done it keeps the
// old parameters for one more call. Offline renders set parameters before
// rendering, so they see them from the first sample.
template <typename P>
struct Mailbox {
    P pending{};
    std::atomic<uint32_t> seq{0};
    uint32_t applied = 0;

    void post(const P &p) {
        const uint32_t s0 = seq.load(std::memory_order_relaxed);
        seq.store(s0 + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        std::memcpy(&pending, &p, sizeof p);
        seq.store(s0 + 2, std::memory_order_release);
    }

    bool collect(P &into) {
        const uint32_t s1 = seq.load(std::memory_order_acquire);
        if ((s1 & 1u) || s1 == applied) return false;
        P copy;
        std::memcpy(&copy, &pending, sizeof copy);
        std::atomic_thread_fence(std::memory_order_acquire);
        if (seq.load(std::memory_order_relaxed) != s1) return false;
        into = copy;
        applied = s1;
        return true;
    }
};

struct Stem {
    const float *src[2] = {nullptr, nullptr};
    uint64_t frames = 0;
    sf_stem_params params{};
    sf::MonoBelow mono;
    sf::DynBand dyn[SF_MAX_DYN_BANDS];
    sf::Biquad eq[SF_MAX_EQ_BANDS];
    sf::Harmonics harmonics;
    sf::TransientShaper transient;
    sf::Compressor comp;
    sf::Smoothed gainL, gainR;
    Mailbox<sf_stem_params> mail;

    inline void source(uint64_t pos, double &l, double &r) const {
        if (pos < frames) { l = src[0][pos]; r = src[1][pos]; } else { l = r = 0.0; }
    }

    void collect(double fs) {
        if (mail.collect(params)) design(fs);
    }

    void design(double fs) {
        mono.design(params.mono_below_hz, fs);
        for (int d = 0; d < SF_MAX_DYN_BANDS; ++d) dyn[d].design(params.dyn[d], fs);
        for (int b = 0; b < SF_MAX_EQ_BANDS; ++b) eq[b].design(params.eq[b], fs);
        harmonics.design(params.harmonics, fs);
        transient.design(params.transient, fs);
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
        mono.reset();
        for (auto &d : dyn) d.reset();
        for (auto &b : eq) b.reset();
        harmonics.reset();
        transient.reset();
        comp.reset();
        gainL.snap();
        gainR.snap();
    }
};

struct Master {
    sf_master_params params{};
    sf::Biquad eq[SF_MAX_EQ_BANDS];
    sf::Compressor comp;
    sf::Smoothed drive;
    sf::Limiter limiter;
    Mailbox<sf_master_params> mail;
    sf_master_stats stats{};

    void collect(double fs) {
        if (mail.collect(params)) design(fs);
    }
    void design(double fs) {
        for (int b = 0; b < SF_MAX_EQ_BANDS; ++b) eq[b].design(params.eq[b], fs);
        comp.design(params.comp, fs);
        drive.target = params.drive_db == 0.0 ? 1.0 : sf::dbToGain(params.drive_db);
        limiter.design(params.limiter, fs);
    }
    void reset() {
        for (auto &b : eq) b.reset();
        comp.reset();
        drive.snap();
        limiter.reset();
    }
};

}  // namespace

struct sf_engine {
    double fs = 48000;
    Stem stems[SF_MAX_STEMS];
    int32_t stemCount = 0;
    uint64_t length = 0;
    uint64_t inPos = 0;        // next input frame; the output lags it by the latency
    Master master;
    std::atomic<double> monitorTarget{1.0};
    sf::Smoothed monitor;

    double mixL[kChunk], mixR[kChunk];

    float *capL = nullptr, *capR = nullptr;
    uint64_t capCapacity = 0, captured = 0;

    sf_render_stats stats{};

    uint64_t outPos() const { return inPos - master.limiter.latency; }
};

extern "C" {

const char *sf_version(void) { return "sfcore 0.3.0"; }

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
    p->mono_below_hz = 0;
    for (int d = 0; d < SF_MAX_DYN_BANDS; ++d) {
        sf_dyn_band &b = p->dyn[d];
        b.shape = SF_DYN_OFF;
        b.freq_hz = 1000; b.q = 1;
        b.key_stem = -1; b.key_freq_hz = 0; b.key_q = 1;
        b.threshold_db = -30; b.ratio = 4; b.max_cut_db = 3;
        b.attack_ms = 5; b.release_ms = 80;
    }
    p->harmonics.enabled = 0;
    p->harmonics.cutoff_hz = 120;
    p->harmonics.amount = 0;
    p->harmonics.second = 0.6;
    p->transient.enabled = 0;
    p->transient.attack = 0;
    p->transient.sustain = 0;
    p->transient.max_db = 6;
}

void sf_master_params_default(sf_master_params *p) {
    std::memset(p, 0, sizeof *p);
    for (int b = 0; b < SF_MAX_EQ_BANDS; ++b) {
        p->eq[b].type = SF_EQ_OFF;
        p->eq[b].freq_hz = 1000;
        p->eq[b].q = 0.707;
    }
    p->comp.enabled = 0;
    p->comp.threshold_db = -12;
    p->comp.ratio = 1.5;
    p->comp.knee_db = 6;
    p->comp.attack_ms = 30;
    p->comp.release_ms = 200;
    p->comp.makeup_db = 0;
    p->drive_db = 0;
    p->limiter.enabled = 0;
    p->limiter.ceiling_dbtp = -1;
    p->limiter.release_ms = 120;
}

sf_engine *sf_engine_create(double sample_rate) {
    auto *e = new (std::nothrow) sf_engine();
    if (!e) return nullptr;
    e->fs = sample_rate;
    e->master.limiter.setup(sample_rate);
    sf_master_params_default(&e->master.params);
    e->master.drive.setTime(20, sample_rate);
    e->monitor.setTime(20, sample_rate);
    e->master.design(sample_rate);
    e->master.reset();
    sf_engine_reset_stats(e);
    sf_engine_reset_master_stats(e);
    sf_engine_reset(e, 0);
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
    e->length = std::max(e->length, frames);
    const int32_t index = e->stemCount++;
    sf_engine_reset(e, e->outPos());
    return index;
}

void sf_engine_set_stem_params(sf_engine *e, int32_t stem, const sf_stem_params *p) {
    if (stem < 0 || stem >= e->stemCount || !p) return;
    e->stems[stem].mail.post(*p);
}

void sf_engine_set_master_params(sf_engine *e, const sf_master_params *p) {
    if (p) e->master.mail.post(*p);
}

uint32_t sf_engine_latency(const sf_engine *e) { return e->master.limiter.latency; }

void sf_engine_set_monitor_gain(sf_engine *e, double db) {
    e->monitorTarget.store(db == 0.0 ? 1.0 : sf::dbToGain(db), std::memory_order_relaxed);
}

static void processChunk(sf_engine *e, float *outL, float *outR, uint32_t n);

void sf_engine_reset(sf_engine *e, uint64_t playhead) {
    sf::ScopedFlushToZero ftz;
    for (int32_t i = 0; i < e->stemCount; ++i) {
        e->stems[i].collect(e->fs);
        e->stems[i].reset();
    }
    e->master.collect(e->fs);
    e->master.reset();
    e->monitor.target = e->monitorTarget.load(std::memory_order_relaxed);
    e->monitor.snap();
    // Prime the lookahead: run the chain over the frames the output lags by,
    // so the first frame out is the playhead's.
    e->inPos = playhead;
    float scratchL[kChunk], scratchR[kChunk];
    const sf_master_stats saved = e->master.stats;     // priming isn't playback
    uint32_t left = e->master.limiter.latency;
    while (left > 0) {
        const uint32_t k = std::min(kChunk, left);
        processChunk(e, scratchL, scratchR, k);
        left -= k;
    }
    e->master.stats = saved;
}

uint64_t sf_engine_playhead(const sf_engine *e) { return e->outPos(); }
uint64_t sf_engine_length(const sf_engine *e) { return e->length; }

void sf_engine_set_capture(sf_engine *e, float *cap_l, float *cap_r, uint64_t capacity) {
    e->capL = cap_l;
    e->capR = cap_r;
    e->capCapacity = (cap_l && cap_r) ? capacity : 0;
    e->captured = 0;
}

uint64_t sf_engine_captured(const sf_engine *e) { return e->captured; }

static void processChunk(sf_engine *e, float *outL, float *outR, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) e->mixL[i] = e->mixR[i] = 0.0;

    for (int32_t si = 0; si < e->stemCount; ++si) {
        Stem &s = e->stems[si];
        const sf_stem_params &P = s.params;
        for (uint32_t i = 0; i < n; ++i) {
            const uint64_t pos = e->inPos + i;
            double l, r;
            s.source(pos, l, r);
            if (s.mono.active) s.mono.process(l, r);
            for (auto &d : s.dyn) {
                if (d.p.shape == SF_DYN_OFF) continue;
                double kl = l, kr = r;
                const int32_t ks = d.p.key_stem;
                if (ks >= 0 && ks < e->stemCount) e->stems[ks].source(pos, kl, kr);
                d.apply(d.gain(kl, kr), l, r);
            }
            for (auto &band : s.eq) {
                if (!band.active) continue;
                l = band.process(0, l);
                r = band.process(1, r);
            }
            if (P.harmonics.enabled) s.harmonics.process(l, r);
            if (P.transient.enabled) {
                const double g = s.transient.gain(l, r);
                l *= g;
                r *= g;
            }
            if (P.comp.enabled) {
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

    Master &m = e->master;
    const sf_master_params &M = m.params;
    for (uint32_t i = 0; i < n; ++i) {
        double l = e->mixL[i], r = e->mixR[i];
        for (auto &band : m.eq) {
            if (!band.active) continue;
            l = band.process(0, l);
            r = band.process(1, r);
        }
        double compGr = 0;
        if (M.comp.enabled) {
            const double g = m.comp.gain(l, r);
            compGr = m.comp.reductionDb;
            l *= g;
            r *= g;
        }
        const double d = m.drive.next();
        l *= d;
        r *= d;
        const double lg = m.limiter.process(l, r);
        const double mon = e->monitor.next();
        outL[i] = static_cast<float>(l * mon);
        outR[i] = static_cast<float>(r * mon);
        auto &st = m.stats;
        st.frames += 1;
        st.comp_gr_sum_db += compGr;
        if (compGr > st.comp_gr_max_db) st.comp_gr_max_db = compGr;
        if (lg < 1.0) {
            const double gr = -sf::toDb(lg);
            st.limiter_gr_sum_db += gr;
            if (gr > st.limiter_gr_max_db) st.limiter_gr_max_db = gr;
            if (gr > 0.1) st.limiter_active_frames += 1;
        }
    }
    e->inPos += n;
}

static void renderChunk(sf_engine *e, float *outL, float *outR, uint32_t n) {
    processChunk(e, outL, outR, n);
    if (e->captured < e->capCapacity) {
        const uint64_t room = e->capCapacity - e->captured;
        const uint64_t k = n < room ? n : room;
        std::memcpy(e->capL + e->captured, outL, k * sizeof(float));
        std::memcpy(e->capR + e->captured, outR, k * sizeof(float));
        e->captured += k;
    }
}

void sf_engine_render(sf_engine *e, float *out_l, float *out_r, uint32_t nframes) {
    const auto t0 = std::chrono::steady_clock::now();
    {
        sf::ScopedFlushToZero ftz;
        for (int32_t i = 0; i < e->stemCount; ++i) e->stems[i].collect(e->fs);
        e->master.collect(e->fs);
        e->monitor.target = e->monitorTarget.load(std::memory_order_relaxed);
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

void sf_engine_master_stats(const sf_engine *e, sf_master_stats *out) { *out = e->master.stats; }

void sf_engine_reset_master_stats(sf_engine *e) { std::memset(&e->master.stats, 0, sizeof e->master.stats); }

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
