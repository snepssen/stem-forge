// sfcore: the mix engine. MIT licence.
#pragma STDC FP_CONTRACT OFF

#include "dsp.hpp"

#include <atomic>
#include <chrono>
#include <cstring>
#include <new>
#include <vector>

namespace {

constexpr uint32_t kChunk = 512;  // internal scratch size; results do not depend on it
constexpr uint32_t kTap = 16384;  // spectrum tap ring, a power of two

// A value the audio thread publishes for the UI thread (a seqlock the other
// way round): the writer never waits; a reader retries a torn read.
template <typename T>
struct Published {
    T value{};
    std::atomic<uint32_t> seq{0};
    void write(const T &v) {
        const uint32_t s0 = seq.load(std::memory_order_relaxed);
        seq.store(s0 + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        std::memcpy(&value, &v, sizeof v);
        seq.store(s0 + 2, std::memory_order_release);
    }
    void read(T &out) const {
        for (int tries = 0; tries < 64; ++tries) {
            const uint32_t s1 = seq.load(std::memory_order_acquire);
            if (s1 & 1u) continue;
            T copy;
            std::memcpy(&copy, &value, sizeof copy);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq.load(std::memory_order_relaxed) == s1) { out = copy; return; }
        }
    }
};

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
    sf::Smoothed orig;            // this stem in the original (raw) mix: 1, or 0 when muted
    double peak = 0;              // after the fader, since the last meter hop
    float *ringL = nullptr, *ringR = nullptr;   // Phase 5: the stem export
    uint64_t ringMask = 0;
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
        orig.target = params.mute ? 0.0 : 1.0;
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
        orig.snap();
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

// The listening section's playback simulation.
struct Monitor {
    sf_monitor_params params{};
    sf::Biquad eq[SF_MAX_MONITOR_BANDS];
    double level = 1;
    Mailbox<sf_monitor_params> mail;
    void collect(double fs) {
        if (!mail.collect(params)) return;
        for (int b = 0; b < SF_MAX_MONITOR_BANDS; ++b) eq[b].design(params.eq[b], fs);
        level = sf::dbToGain(params.gain_db);
    }
    void reset() { for (auto &b : eq) b.reset(); }
};

// Live meters of the processed master (BS.1770 like measure.cpp, but
// running): 100 ms hops; momentary is 4 hops, short-term 30; every hop
// from the 4th on adds a 400 ms block for the integrated loudness.
struct Meters {
    sf::Biquad shelf, hp;
    uint32_t hop = 4800, inHop = 0;
    double ms = 0, lr = 0, ll = 0, rr = 0, tp = 0, comp = 0, lim = 0;
    double ringMS[30] = {}, ringLR[4] = {}, ringLL[4] = {}, ringRR[4] = {};
    uint64_t hops = 0;
    double maxTP = 0;
    sf::TruePeakDetector<32> detector;
    std::vector<double> blocks;            // preallocated; mean squares of 400 ms blocks
    std::atomic<uint64_t> blockCount{0};
    Published<sf_meters> out;
    std::atomic<bool> resetRequested{false};

    static double lk(double meanSquare) { return meanSquare <= 1e-20 ? -999.0 : -0.691 + 10.0 * std::log10(meanSquare); }
    static double db(double x) { return x <= 1e-10 ? -999.0 : 20.0 * std::log10(x); }

    void setup(double fs) {
        sf::kWeighting(fs, shelf, hp);
        hop = static_cast<uint32_t>(std::llround(fs * 0.1));
    }
    void reset(int32_t stems) {
        shelf.reset(); hp.reset(); detector.reset();
        inHop = 0; ms = lr = ll = rr = tp = comp = lim = 0;
        for (auto &v : ringMS) v = 0;
        for (int i = 0; i < 4; ++i) ringLR[i] = ringLL[i] = ringRR[i] = 0;
        hops = 0; maxTP = 0;
        blockCount.store(0, std::memory_order_release);
        sf_meters m{};
        m.momentary_lufs = m.short_term_lufs = m.true_peak_dbtp = m.max_true_peak_dbtp = m.correlation = -999;
        for (int i = 0; i < SF_MAX_STEMS; ++i) m.stem_peak_dbfs[i] = -999;
        (void)stems;
        out.write(m);
    }

    inline void push(double l, double r, double compGr, double limGr) {
        const double kl = hp.process(0, shelf.process(0, l)), kr = hp.process(1, shelf.process(1, r));
        ms += kl * kl + kr * kr;
        lr += l * r; ll += l * l; rr += r * r;
        tp = std::max(tp, detector.push(l, r));
        comp = std::max(comp, compGr);
        lim = std::max(lim, limGr);
        ++inHop;
    }

    // At a hop boundary: publish, with the stems' peaks.
    template <typename Stems>
    void publish(Stems &stems, int32_t count) {
        const uint64_t h = hops++;
        ringMS[h % 30] = ms / hop;
        ringLR[h % 4] = lr; ringLL[h % 4] = ll; ringRR[h % 4] = rr;
        maxTP = std::max(maxTP, tp);
        sf_meters m{};
        m.hops = hops;
        const uint64_t nm = std::min<uint64_t>(hops, 4), ns = std::min<uint64_t>(hops, 30);
        double sm = 0, ss = 0, slr = 0, sll = 0, srr = 0;
        for (uint64_t i = 0; i < nm; ++i) { sm += ringMS[(h - i) % 30]; slr += ringLR[(h - i) % 4]; sll += ringLL[(h - i) % 4]; srr += ringRR[(h - i) % 4]; }
        for (uint64_t i = 0; i < ns; ++i) ss += ringMS[(h - i) % 30];
        m.momentary_lufs = hops >= 4 ? lk(sm / 4) : -999;
        m.short_term_lufs = hops >= 30 ? lk(ss / 30) : (hops >= 4 ? lk(ss / ns) : -999);
        if (hops >= 4) {
            const uint64_t k = blockCount.load(std::memory_order_relaxed);
            if (k < blocks.size()) { blocks[k] = sm / 4; blockCount.store(k + 1, std::memory_order_release); }
        }
        m.true_peak_dbtp = db(tp);
        m.max_true_peak_dbtp = db(maxTP);
        m.correlation = (sll > 1e-12 && srr > 1e-12) ? std::clamp(slr / std::sqrt(sll * srr), -1.0, 1.0) : -999;
        m.comp_gr_db = comp;
        m.limiter_gr_db = lim;
        for (int i = 0; i < SF_MAX_STEMS; ++i) m.stem_peak_dbfs[i] = -999;
        for (int32_t i = 0; i < count; ++i) { m.stem_peak_dbfs[i] = db(stems[i].peak); stems[i].peak = 0; }
        out.write(m);
        inHop = 0; ms = lr = ll = rr = tp = comp = lim = 0;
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

    // listening (monitoring only)
    std::atomic<int32_t> listenSource{SF_LISTEN_PROCESSED};
    std::atomic<double> listenGain{1.0};
    sf::Smoothed listenW[3];               // each source's weight: its gain when chosen, else 0
    const float *alt[2] = {nullptr, nullptr};
    uint64_t altFrames = 0;
    Monitor monitor;
    sf::Smoothed monitorLevel;

    Meters meters;
    std::atomic<int32_t> tapTarget{-2};
    int32_t tap = -2;
    float tapPre[kTap], tapPost[kTap];
    std::atomic<uint64_t> tapWritten{0};
    double rawMid[kChunk];

    double mixL[kChunk], mixR[kChunk];
    float procL[kChunk], procR[kChunk];
    double compGr[kChunk], limGr[kChunk];

    float *capL = nullptr, *capR = nullptr;
    uint64_t capCapacity = 0, captured = 0;

    sf_render_stats stats{};

    uint64_t outPos() const { return inPos - master.limiter.latency; }
};

extern "C" {

const char *sf_version(void) { return "sfcore 0.5.0"; }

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
    for (int i = 0; i < 3; ++i) {
        e->listenW[i].setTime(15, sample_rate);
        e->listenW[i].target = i == SF_LISTEN_PROCESSED ? 1.0 : 0.0;
        e->listenW[i].snap();
    }
    e->monitorLevel.setTime(20, sample_rate);
    sf_monitor_params_default(&e->monitor.params);
    e->monitor.mail.post(e->monitor.params);
    e->meters.setup(sample_rate);
    e->meters.blocks.assign(static_cast<size_t>(4 * 3600 * 10), 0.0);   // four hours of 100 ms hops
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
    s.orig.setTime(20, e->fs);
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

void sf_engine_set_listen(sf_engine *e, int32_t source, double gain_db) {
    e->listenGain.store(gain_db == 0.0 ? 1.0 : sf::dbToGain(gain_db), std::memory_order_relaxed);
    e->listenSource.store(std::clamp(source, 0, 2), std::memory_order_release);
}

void sf_engine_set_alt_source(sf_engine *e, const float *left, const float *right, uint64_t frames) {
    const bool ok = left && right && frames > 0;
    e->alt[0] = ok ? left : nullptr;
    e->alt[1] = ok ? right : nullptr;
    e->altFrames = ok ? frames : 0;
}

void sf_monitor_params_default(sf_monitor_params *p) {
    std::memset(p, 0, sizeof *p);
    for (int b = 0; b < SF_MAX_MONITOR_BANDS; ++b) {
        p->eq[b].type = SF_EQ_OFF;
        p->eq[b].freq_hz = 1000;
        p->eq[b].q = 0.707;
    }
}

void sf_engine_set_monitor(sf_engine *e, const sf_monitor_params *p) {
    if (p) e->monitor.mail.post(*p);
}

void sf_engine_meters(const sf_engine *e, sf_meters *out) { e->meters.out.read(*out); }

double sf_engine_integrated_lufs(const sf_engine *e) {
    const uint64_t n = e->meters.blockCount.load(std::memory_order_acquire);
    const double *b = e->meters.blocks.data();
    double sum = 0;
    uint64_t k = 0;
    for (uint64_t i = 0; i < n; ++i) if (Meters::lk(b[i]) > -70.0) { sum += b[i]; ++k; }
    if (k == 0) return -999;
    const double gate = Meters::lk(sum / k) - 10.0;
    sum = 0; k = 0;
    for (uint64_t i = 0; i < n; ++i) { const double l = Meters::lk(b[i]); if (l > -70.0 && l > gate) { sum += b[i]; ++k; } }
    return k == 0 ? -999 : Meters::lk(sum / k);
}

void sf_engine_reset_meters(sf_engine *e) { e->meters.resetRequested.store(true, std::memory_order_release); }

void sf_engine_set_tap(sf_engine *e, int32_t stem) { e->tapTarget.store(stem, std::memory_order_relaxed); }

uint32_t sf_engine_read_tap(const sf_engine *e, float *pre, float *post, uint32_t frames) {
    const uint64_t w = e->tapWritten.load(std::memory_order_acquire);
    const uint32_t n = static_cast<uint32_t>(std::min<uint64_t>({w, frames, kTap / 2}));
    for (uint32_t i = 0; i < n; ++i) {
        const uint64_t at = (w - n + i) & (kTap - 1);
        if (pre) pre[i] = e->tapPre[at];
        if (post) post[i] = e->tapPost[at];
    }
    return n;
}

static void processChunk(sf_engine *e, uint32_t n, bool live);

void sf_engine_reset(sf_engine *e, uint64_t playhead) {
    sf::ScopedFlushToZero ftz;
    for (int32_t i = 0; i < e->stemCount; ++i) {
        e->stems[i].collect(e->fs);
        e->stems[i].reset();
    }
    e->master.collect(e->fs);
    e->master.reset();
    e->monitor.collect(e->fs);
    e->monitor.reset();
    e->monitorLevel.target = e->monitor.level;
    e->monitorLevel.snap();
    {
        const int32_t src = e->listenSource.load(std::memory_order_acquire);
        const double gain = e->listenGain.load(std::memory_order_relaxed);
        for (int i = 0; i < 3; ++i) { e->listenW[i].target = i == src ? gain : 0.0; e->listenW[i].snap(); }
    }
    // Prime the lookahead: run the chain over the frames the output lags by,
    // so the first frame out is the playhead's.
    e->inPos = playhead;
    const sf_master_stats saved = e->master.stats;     // priming isn't playback
    uint32_t left = e->master.limiter.latency;
    while (left > 0) {
        const uint32_t k = std::min(kChunk, left);
        processChunk(e, k, false);
        left -= k;
    }
    e->master.stats = saved;
    e->meters.reset(e->stemCount);
    e->meters.resetRequested.store(false, std::memory_order_relaxed);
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

void sf_engine_set_stem_ring(sf_engine *e, int32_t stem, float *l, float *r, uint32_t capacity) {
    if (stem < 0 || stem >= e->stemCount) return;
    Stem &s = e->stems[stem];
    const bool ok = l && r && capacity > 0 && (capacity & (capacity - 1)) == 0;
    s.ringL = ok ? l : nullptr;
    s.ringR = ok ? r : nullptr;
    s.ringMask = ok ? capacity - 1 : 0;
}

// The mix: stems, then the master, into procL/procR. With `live`, also the
// meters and the spectrum tap (nothing here changes the signal).
static void processChunk(sf_engine *e, uint32_t n, bool live) {
    for (uint32_t i = 0; i < n; ++i) e->mixL[i] = e->mixR[i] = 0.0;
    const int32_t tap = live ? e->tap : -2;
    if (tap == -1) for (uint32_t i = 0; i < n; ++i) e->rawMid[i] = 0.0;
    const uint64_t tapBase = e->tapWritten.load(std::memory_order_relaxed);

    for (int32_t si = 0; si < e->stemCount; ++si) {
        Stem &s = e->stems[si];
        const sf_stem_params &P = s.params;
        for (uint32_t i = 0; i < n; ++i) {
            const uint64_t pos = e->inPos + i;
            double l, r;
            s.source(pos, l, r);
            if (tap == -1) e->rawMid[i] += 0.5 * (l + r);
            else if (tap == si) e->tapPre[(tapBase + i) & (kTap - 1)] = static_cast<float>(0.5 * (l + r));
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
            if (tap == si) e->tapPost[(tapBase + i) & (kTap - 1)] = static_cast<float>(0.5 * (l + r));
            // Stems are summed in index order, one sample at a time: the order
            // of the additions never depends on the chunking.
            const double ol = l * s.gainL.next(), orr = r * s.gainR.next();
            e->mixL[i] += ol;
            e->mixR[i] += orr;
            if (live) s.peak = std::max(s.peak, std::max(std::fabs(ol), std::fabs(orr)));
            if (s.ringL) {
                const uint64_t k = pos & s.ringMask;
                s.ringL[k] = static_cast<float>(ol);
                s.ringR[k] = static_cast<float>(orr);
            }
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
        e->procL[i] = static_cast<float>(l);
        e->procR[i] = static_cast<float>(r);
        auto &st = m.stats;
        st.frames += 1;
        st.comp_gr_sum_db += compGr;
        if (compGr > st.comp_gr_max_db) st.comp_gr_max_db = compGr;
        double limGr = 0;
        if (lg < 1.0) {
            limGr = -sf::toDb(lg);
            st.limiter_gr_sum_db += limGr;
            if (limGr > st.limiter_gr_max_db) st.limiter_gr_max_db = limGr;
            if (limGr > 0.1) st.limiter_active_frames += 1;
        }
        if (live) {
            if (tap == -1) {
                e->tapPre[(tapBase + i) & (kTap - 1)] = static_cast<float>(e->rawMid[i]);
                e->tapPost[(tapBase + i) & (kTap - 1)] = static_cast<float>(0.5 * (e->procL[i] + e->procR[i]));
            }
            Meters &mt = e->meters;
            mt.push(e->procL[i], e->procR[i], compGr, limGr);
            if (mt.inHop >= mt.hop) mt.publish(e->stems, e->stemCount);
        }
    }
    if (tap >= -1 && tap < e->stemCount) e->tapWritten.store(tapBase + n, std::memory_order_release);
    e->inPos += n;
}

// What is heard: the chosen source (crossfaded), then the playback
// simulation. `base` is the output frame of the chunk's first sample.
static void listenChunk(sf_engine *e, uint64_t base, float *outL, float *outR, uint32_t n) {
    sf::Smoothed *w = e->listenW;
    const bool orig = w[1].current != 0.0 || w[1].target != 0.0;
    const bool alt = e->alt[0] && (w[2].current != 0.0 || w[2].target != 0.0);
    Monitor &mon = e->monitor;
    const bool mono = mon.params.mono != 0;
    for (uint32_t i = 0; i < n; ++i) {
        const uint64_t pos = base + i;
        const double w0 = w[0].next(), w1 = w[1].next(), w2 = w[2].next();
        double l = w0 * e->procL[i], r = w0 * e->procR[i];
        if (orig) {
            double ol = 0, orr = 0;
            for (int32_t si = 0; si < e->stemCount; ++si) {
                double a, b;
                e->stems[si].source(pos, a, b);
                const double g = e->stems[si].orig.next();
                ol += a * g;
                orr += b * g;
            }
            l += w1 * ol;
            r += w1 * orr;
        }
        if (alt && pos < e->altFrames) {
            l += w2 * e->alt[0][pos];
            r += w2 * e->alt[1][pos];
        }
        if (mono) l = r = 0.5 * (l + r);
        for (auto &band : mon.eq) {
            if (!band.active) continue;
            l = band.process(0, l);
            r = band.process(1, r);
        }
        const double g = e->monitorLevel.next();
        outL[i] = static_cast<float>(l * g);
        outR[i] = static_cast<float>(r * g);
    }
}

static void capture(sf_engine *e, uint32_t n) {
    if (e->captured < e->capCapacity) {
        const uint64_t room = e->capCapacity - e->captured;
        const uint64_t k = n < room ? n : room;
        std::memcpy(e->capL + e->captured, e->procL, k * sizeof(float));
        std::memcpy(e->capR + e->captured, e->procR, k * sizeof(float));
        e->captured += k;
    }
}

static void collectAll(sf_engine *e) {
    for (int32_t i = 0; i < e->stemCount; ++i) e->stems[i].collect(e->fs);
    e->master.collect(e->fs);
}

void sf_engine_render_export(sf_engine *e, float *out_l, float *out_r, uint32_t nframes) {
    sf::ScopedFlushToZero ftz;
    collectAll(e);
    uint32_t done = 0;
    while (done < nframes) {
        const uint32_t n = std::min(kChunk, nframes - done);
        processChunk(e, n, false);
        capture(e, n);
        std::memcpy(out_l + done, e->procL, n * sizeof(float));
        std::memcpy(out_r + done, e->procR, n * sizeof(float));
        done += n;
    }
}

void sf_engine_render(sf_engine *e, float *out_l, float *out_r, uint32_t nframes) {
    const auto t0 = std::chrono::steady_clock::now();
    {
        sf::ScopedFlushToZero ftz;
        collectAll(e);
        e->monitor.collect(e->fs);
        if (e->meters.resetRequested.exchange(false, std::memory_order_acquire)) e->meters.reset(e->stemCount);
        e->tap = e->tapTarget.load(std::memory_order_relaxed);
        const int32_t src = e->listenSource.load(std::memory_order_acquire);
        const double gain = e->listenGain.load(std::memory_order_relaxed);
        for (int i = 0; i < 3; ++i) e->listenW[i].target = i == src ? gain : 0.0;
        e->monitorLevel.target = e->monitor.level;
        uint32_t done = 0;
        while (done < nframes) {
            const uint32_t n = std::min(kChunk, nframes - done);
            const uint64_t base = e->outPos();
            processChunk(e, n, true);
            capture(e, n);
            listenChunk(e, base, out_l + done, out_r + done, n);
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

void sf_quantize_s24le_tpdf(const float *l, const float *r, uint64_t frames, uint8_t *out, uint64_t *state) {
    uint64_t x = *state ? *state : SF_DITHER_SEED;
    auto uniform = [&x]() -> double {           // xorshift64*, top 53 bits → [0, 1)
        x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
        return static_cast<double>((x * 0x2545F4914F6CDD1Dull) >> 11) * (1.0 / 9007199254740992.0);
    };
    auto q = [&](float v) -> int32_t {
        double d = static_cast<double>(v) * 8388608.0 + (uniform() + uniform() - 1.0);
        d = d >= 0.0 ? std::floor(d + 0.5) : std::ceil(d - 0.5);
        if (d > 8388607.0) d = 8388607.0;
        if (d < -8388608.0) d = -8388608.0;
        return static_cast<int32_t>(d);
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
    *state = x;
}

}  // extern "C"
