import Foundation

/// Offline evidence already available in the song's analysis. Vocal activity
/// describes phrasing and coverage, so it also works on instrumental music.
struct ToneContext: Codable, Equatable {
    var energy: Double?
    var dynamics: Double?
    var vocals: Double?
    var lowEnd: Double?
    var brightness: Double?
    var bpm: Int?

    init(analysis a: Analysis?) {
        guard let a, a.durationS > 0 else { return }
        let mix = a.tracks["mix"]?.summary
        let full = a.sections.filter { $0.kind == "full" }.reduce(0.0) { $0 + max(0, $1.end - $1.start) } / a.durationS
        let drums = a.tracks["drums"]
        let density = min(1, Double(drums?.onsets.count ?? 0) / a.durationS / 4)
        energy = Self.unit(0.55 * full + 0.30 * density + 0.15 * Self.unit(((mix?.lufsIntegrated ?? -18) + 24) / 14))
        if let range = mix?.lraLU { dynamics = Self.unit(0.65 * range / 12 + 0.35 * ((mix?.crestMedianDB ?? 12) - 7) / 12) }
        if let lead = a.tracks["vocals"], let active = lead.summary.activeShare {
            let pulses = Double(lead.onsets.count) / a.durationS
            vocals = Self.unit(0.78 * active + 0.22 * min(1, pulses / 3))
        } else {
            vocals = 0
        }
        // Analysis writes band energy shares as percentages.
        lowEnd = a.translation.lowEndShare.map { Self.unit($0 / 55) }
        if let bands = mix?.bandShare {
            let top = ((bands["presence"] ?? nil) ?? 0) + ((bands["brilliance"] ?? nil) ?? 0)
            brightness = Self.unit(top / 24)
        }
        let onsets = drums.flatMap { $0.onsets.count >= 12 ? $0.onsets : nil } ?? a.tracks["mix"]?.onsets ?? []
        bpm = Self.estimateTempo(onsets: onsets)
    }

    static func unit(_ x: Double) -> Double { min(1, max(0, x)) }

    /// Use repeated drum/mix attacks to estimate a pulse. With irregular or
    /// sparse attacks, return no BPM rather than force a tempo onto the song.
    static func estimateTempo(onsets: [[Double]]) -> Int? {
        let times = onsets.compactMap(\.first).filter { $0.isFinite && $0 >= 0 }.sorted()
        guard times.count >= 12, let first = times.first, let last = times.last, last - first >= 7 else { return nil }
        let framesPerSecond = 100.0
        let frames = Int((min(600, last - first) * framesPerSecond).rounded()) + 1
        var occupied = [Bool](repeating: false, count: frames)
        for time in times where time - first <= 600 { occupied[Int(((time - first) * framesPerSecond).rounded())] = true }
        let hits = occupied.indices.filter { occupied[$0] }
        guard hits.count >= 12 else { return nil }
        let chance = min(0.9, Double(hits.count) * 5 / Double(frames))
        func match(_ period: Int) -> Double {
            var eligible = 0, matches = 0
            for hit in hits where hit + period + 2 < frames {
                eligible += 1
                let center = hit + period
                if (center - 2...center + 2).contains(where: { occupied[$0] }) { matches += 1 }
            }
            return eligible > 6 ? Double(matches) / Double(eligible) : 0
        }
        // 63–194 BPM. Corroboration at two beats helps discard isolated intervals.
        let candidates = (31...95).map { period in (period, match(period) * 0.8 + match(period * 2) * 0.2) }
        guard let best = candidates.max(by: { $0.1 < $1.1 }), best.1 >= max(0.28, chance + 0.14) else { return nil }
        // Prefer a supported faster pulse over its exact half-tempo alias.
        let related = candidates.filter { abs($0.0 * 2 - best.0) <= 2 && $0.1 >= best.1 * 0.94 }
        let period = related.max(by: { $0.1 < $1.1 })?.0 ?? best.0
        let centered = (period - 2...period + 2).map { ($0, match($0)) }
        let total = centered.reduce(0.0) { $0 + $1.1 }
        let refined = total > 0 ? centered.reduce(0.0) { $0 + Double($1.0) * $1.1 } / total : Double(period)
        return Int((60 * framesPerSecond / refined).rounded())
    }

    func similarity(to other: ToneContext) -> Double {
        let pairs = [(energy, other.energy), (dynamics, other.dynamics), (vocals, other.vocals),
                     (lowEnd, other.lowEnd), (brightness, other.brightness), (bpm.map { Double($0) / 130 }, other.bpm.map { Double($0) / 130 })]
        let distances = pairs.compactMap { a, b in a.flatMap { x in b.map { abs(x - $0) } } }
        guard !distances.isEmpty else { return 0.6 }
        return exp(-2.5 * (distances.reduce(0, +) / Double(distances.count)))
    }
}

/// Store the Tone explicitly kept after comparing, with one choice per song.
public final class ToneDesk {
    public struct Suggestion: Sendable {
        public let tone: WholeMixTone
        public let name: String
    }

    struct Preference: Codable {
        let song: String
        let context: ToneContext
        let tone: WholeMixTone
    }

    struct SaveError: LocalizedError {
        var errorDescription: String? { "A Tone preset already has this name. Choose a different name." }
    }

    static let scope = "tone"
    private static let historyKey = "tonePreferences.kept.v1"
    private let defaults: UserDefaults
    private var history: [Preference]
    public private(set) var presets: [MixPreset]
    public private(set) var selection = "Flat"
    private var cachedContext: (key: String, value: ToneContext)?

    public init(defaults: UserDefaults = .standard, presets: [MixPreset]? = nil) {
        self.defaults = defaults
        self.presets = presets ?? MixPreset.all(Self.scope)
        history = defaults.data(forKey: Self.historyKey).flatMap { try? JSONDecoder().decode([Preference].self, from: $0) } ?? []
    }

    public func projectChanged() {
        cachedContext = nil
    }

    public func select(_ preset: MixPreset, bypass: Bool) -> WholeMixTone? {
        guard var tone = preset.tone else { return nil }
        selection = preset.name
        tone.bypass = bypass
        return tone
    }

    public func useCustom(label: String = "Custom") {
        selection = label
    }

    public func noteEdit() {
        if selection == "Flat" { selection = "Custom" }
        else if selection != "Custom", !selection.hasSuffix(" (edited)") { selection += " (edited)" }
    }

    public func save(_ tone: WholeMixTone, named name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if presets.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { throw SaveError() }
        let preset = MixPreset(scope: Self.scope, id: "user-\(UUID().uuidString.lowercased())", name: name, tone: tone.forMaster)
        try preset.save()
        presets = MixPreset.all(Self.scope)
        selection = name
    }

    public func recordKeep(_ tone: WholeMixTone, project: Project, analysis: Analysis?) {
        recordKeep(tone, song: Self.songKey(project), context: context(analysis))
    }

    func recordKeep(_ tone: WholeMixTone, song: String, context: ToneContext) {
        history.removeAll { $0.song == song }
        let effective = tone.bypass ? WholeMixTone() : tone
        history.append(.init(song: song, context: context, tone: effective))
        if history.count > 90 { history.removeFirst(history.count - 90) }
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: Self.historyKey) }
    }

    public func creativeOptions(project: Project, analysis: Analysis?) -> [Suggestion] {
        creativeOptions(song: Self.songKey(project), context: context(analysis))
    }

    func creativeOptions(song: String, context c: ToneContext) -> [Suggestion] {
        let energy = c.energy ?? 0.5, movement = c.dynamics ?? 0.5, vocals = c.vocals ?? 0.5
        let low = c.lowEnd ?? 0.5, bright = c.brightness ?? 0.5
        let pace = c.bpm.map { ToneContext.unit((Double($0) - 65) / 115) } ?? 0.5
        let styles: [(id: String, score: Double)] = [
            ("warm-smooth", 0.50 + 0.35 * bright + 0.20 * (1 - energy)),
            ("clarity", 0.44 + 0.52 * (1 - bright) + 0.12 * energy),
            ("live", 0.44 + 0.36 * energy + 0.23 * pace),
            ("vocal", 0.35 + 0.58 * vocals + 0.18 * (1 - bright)),
            ("bass-boosted", 0.29 + 0.57 * (1 - low) + 0.11 * energy),
            ("cinematic", 0.42 + 0.55 * movement + 0.10 * (1 - energy)),
        ]
        let prior = history.reversed().enumerated().max { a, b in
            preferenceWeight(a.element, age: a.offset, song: song, context: c)
                < preferenceWeight(b.element, age: b.offset, song: song, context: c)
        }
        let share = prior.map { 0.30 * preferenceWeight($0.element, age: $0.offset, song: song, context: c) } ?? 0
        let strength = 1.03 + 0.14 * movement - 0.10 * energy

        // Similar kept curves rank higher. The blend stays close to each
        // profile so the options retain distinct creative directions.
        return styles.compactMap { style -> (Suggestion, Double)? in
            guard let preset = presets.first(where: { $0.id == style.id }), let factory = preset.tone else { return nil }
            let factoryGains = factory.bandGains
            guard let prior, share > 0 else {
                let tone = WholeMixTone(displaying: factoryGains, strength: strength)
                return (.init(tone: tone, name: preset.name), style.score)
            }
            let pairs = zip(factoryGains, prior.element.tone.bandGains)
            let distance = pairs.reduce(0.0) { $0 + abs($1.0 - $1.1) } / Double(factoryGains.count)
            let curve = pairs.map { a, b in a * (1 - share) + b * share / strength }
            let tone = WholeMixTone(displaying: curve, strength: strength)
            return (.init(tone: tone, name: preset.name), style.score + share * exp(-distance))
        }.sorted { a, b in a.1 == b.1 ? a.0.name < b.0.name : a.1 > b.1 }
            .map(\.0)
    }

    private func preferenceWeight(_ kept: Preference, age: Int, song: String, context: ToneContext) -> Double {
        let recency = max(0.35, 1 - Double(age) * 0.04)
        return recency * (kept.song == song ? 1 : context.similarity(to: kept.context) * 0.75)
    }

    private func context(_ analysis: Analysis?) -> ToneContext {
        guard let analysis else { return ToneContext(analysis: nil) }
        if let cachedContext, cachedContext.key == analysis.key { return cachedContext.value }
        let value = ToneContext(analysis: analysis)
        cachedContext = (analysis.key, value)
        return value
    }

    private static func songKey(_ project: Project) -> String {
        project.file.stems.map(\.sha256).sorted().joined(separator: ":")
    }
}
