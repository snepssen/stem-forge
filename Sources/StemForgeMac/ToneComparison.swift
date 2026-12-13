import Foundation
import StemForgeKit

extension AppModel {
    var toneComparisonConfiguration: ToneAudition.Configuration {
        var settings = mix?.settings ?? MixSettings()
        for g in effectiveMutes { settings.stems[g, default: .init()].mute = true }
        return .init(settings: settings, monitor: MonitorSim.named(simID), current: tone)
    }

    func suggestTone(another: Bool = false) {
        guard let p = project else { return }
        let options: [ToneDesk.Suggestion]
        let position: Double
        if another, let comparison = toneComparison {
            options = comparison.remaining
            position = toneComparisonPosition
        } else {
            options = toneDesk.creativeOptions(project: p, analysis: analysis)
            position = playhead
        }
        closeToneComparison()
        let configuration = toneComparisonConfiguration
        toneConfiguration = configuration
        toneComparisonPosition = position
        toneComparisonStatus = "Matching levels…"
        toneWork.submit { request in
            ToneAudition.prepare(project: p, configuration: configuration, position: position,
                                 options: options, cancelled: { request.isCancelled })
        } completion: { [weak self] request, result in
            Task { @MainActor in
                guard let self, !request.isCancelled, self.project === p else { return }
                if let prepared = try? result.get() {
                    self.toneComparison = ToneAudition(prepared)
                    self.toneComparisonStatus = nil
                } else {
                    self.toneComparisonStatus = "Current Tone kept. No distinct, level-matched option for this passage."
                }
            }
        }
    }

    func listenToTone(_ side: ToneAudition.Side) {
        guard let comparison = toneComparison else { return }
        if playing { stop() }
        do {
            try comparison.play(side)
            syncToneComparison()
            if toneComparisonTimer == nil {
                toneComparisonTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.syncToneComparison() }
                }
            }
        } catch {
            closeToneComparison()
            toneComparisonStatus = "Couldn’t play the Tone comparison. Current Tone kept."
        }
    }

    private func syncToneComparison() {
        toneComparison?.tick()
        let side = toneComparison?.side
        let canKeep = toneComparison?.canKeep == true
        if toneComparisonSide != side { toneComparisonSide = side }
        if toneCanKeep != canKeep { toneCanKeep = canKeep }
        if side == nil { toneComparisonTimer?.invalidate(); toneComparisonTimer = nil }
    }

    func keepTone(_ side: ToneAudition.Side) {
        guard let comparison = toneComparison, let p = project else { return }
        comparison.tick()
        let heardBoth = comparison.canKeep
        guard side == .current || heardBoth else { return }
        let kept = side == .current ? tone : comparison.option.tone
        closeToneComparison()
        if heardBoth { toneDesk.recordKeep(kept, project: p, analysis: analysis) }
        if side == .suggestion {
            toneDesk.useCustom(label: "Suggested \(comparison.option.name)")
            tone = kept
            toneComparisonStatus = "Suggestion kept."
        } else {
            toneComparisonStatus = "Current Tone kept."
        }
    }

    func closeToneComparison() {
        toneWork.cancel()
        toneComparisonTimer?.invalidate()
        toneComparisonTimer = nil
        toneComparison?.stop()
        if toneComparison != nil { toneComparison = nil }
        if toneComparisonStatus != nil { toneComparisonStatus = nil }
        if toneComparisonSide != nil { toneComparisonSide = nil }
        if toneCanKeep { toneCanKeep = false }
        toneConfiguration = nil
    }
}
