import Foundation

/// A short, gain-matched comparison rendered independently of the song transport.
public final class ToneAudition {
    public enum Side: CaseIterable, Hashable { case current, suggestion }

    public struct Prepared: Sendable {
        let current: StereoBuffer
        let suggestion: StereoBuffer
        public let option: ToneDesk.Suggestion
        public let remaining: [ToneDesk.Suggestion]
    }

    public struct Configuration: Equatable, Sendable {
        public let settings: MixSettings
        public let monitor: MonitorSim
        public let current: WholeMixTone

        public init(settings: MixSettings, monitor: MonitorSim, current: WholeMixTone) {
            self.settings = settings
            self.monitor = monitor
            self.current = current
        }
    }

    public static func prepare(project: Project, configuration: Configuration, position: Double,
                               options: [ToneDesk.Suggestion], cancelled: () -> Bool = { false }) -> Prepared? {
        prepare(project: project, settings: configuration.settings, monitor: configuration.monitor,
                position: position, current: configuration.current, options: options, cancelled: cancelled)
    }

    private static func prepare(project: Project, settings: MixSettings, monitor: MonitorSim,
                                position: Double, current: WholeMixTone,
                                options: [ToneDesk.Suggestion], cancelled: () -> Bool) -> Prepared? {
        let mixer = Mixer(sharing: project.mixer)
        let rate = mixer.sampleRate
        let length = min(mixer.length, Int(12 * rate))
        guard length >= Int(rate) else { return nil }
        let start = min(max(0, Int(position * Double(mixer.length))), mixer.length - length)
        let preroll = min(start, Int(3 * rate))
        settings.apply(to: mixer, groups: project.file.stems.map(\.group))
        mixer.setMonitor(monitor.core)
        mixer.reset(playhead: start - preroll)
        let input = mixer.renderLive(frames: preroll + length).heard
        var dry = input
        if !current.bypass { current.apply(to: &dry) }
        let passage = BlindAudition.Passage(name: "", start: Double(preroll) / rate, seconds: Double(length) / rate)
        dry = BlindAudition.excerpt(dry, passage: passage, monitor: .flat)
        guard Loudness.measure(dry).integratedLUFS != nil else { return nil }
        for (index, option) in options.enumerated() {
            if cancelled() { return nil }
            var wet = input
            option.tone.apply(to: &wet)
            wet = BlindAudition.excerpt(wet, passage: passage, monitor: .flat)
            guard let matched = try? BlindAudition.match([dry, wet]),
                  isDistinct(matched.buffers[0], matched.buffers[1]) else { continue }
            let levels = matched.buffers.map(Loudness.measure)
            let loudness = levels.compactMap(\.integratedLUFS)
            guard loudness.count == 2, BlindAudition.spread(loudness) <= BlindAudition.toleranceLU,
                  levels.allSatisfy({ ($0.truePeakDBTP ?? .infinity) <= -0.99 }) else { continue }
            return Prepared(current: matched.buffers[0], suggestion: matched.buffers[1],
                            option: option, remaining: Array(options.dropFirst(index + 1)))
        }
        return nil
    }

    // Reject near-identical audio in this monitor setup after removing the
    // level difference. This check does not score musical quality.
    static func isDistinct(_ a: StereoBuffer, _ b: StereoBuffer) -> Bool {
        let difference = StereoBuffer(left: zip(a.left, b.left).map(-),
                                      right: zip(a.right, b.right).map(-), sampleRate: a.sampleRate)
        guard let level = Loudness.measure(a).integratedLUFS,
              let delta = Loudness.measure(difference).integratedLUFS else { return false }
        return delta >= level - 24
    }

    public let option: ToneDesk.Suggestion
    public let remaining: [ToneDesk.Suggestion]
    private let mixer: Mixer
    private var output: LiveOutput?
    private var heard = Set<Side>()
    private var since = 0
    public private(set) var side: Side?
    public var canKeep: Bool { heard.count == Side.allCases.count }

    public init(_ prepared: Prepared) {
        option = prepared.option
        remaining = prepared.remaining
        mixer = Mixer(sampleRate: prepared.current.sampleRate)
        mixer.addStem("Current Tone", prepared.current)
        mixer.setAlt(prepared.suggestion)
    }

    public func play(_ side: Side) throws {
        tick()
        if self.side == side { return }
        let source: Mixer.Source = side == .current ? .processed : .alt
        mixer.setListen(source, gainDB: 0)
        // Switch in place while there is time to hear the other side. Near
        // the end, restart the same excerpt so either choice gets a fair listen.
        if mixer.length - mixer.playhead < Int(0.75 * mixer.sampleRate) { stop() }
        if output == nil {
            mixer.reset()
            let newOutput = LiveOutput(mixer: mixer)
            try newOutput.start()
            output = newOutput
            since = 0
        } else {
            since = mixer.playhead
        }
        self.side = side
    }

    public func tick() {
        guard let side else { return }
        if mixer.playhead - since >= Int(0.6 * mixer.sampleRate) { heard.insert(side) }
        if mixer.playhead >= mixer.length { stop() }
    }

    public func stop() {
        output?.stop()
        output = nil
        side = nil
    }
}
