import Foundation
import CGtk
import StemForgeKit

extension Model {
    var toneComparisonConfiguration: ToneAudition.Configuration {
        var settings = mix?.settings ?? MixSettings()
        for g in effectiveMutes { settings.stems[g, default: .init()].mute = true }
        return .init(settings: settings, monitor: MonitorSim.named(prefs.simID), current: tone)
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
        emit(.tone)
        toneWork.submit { request in
            ToneAudition.prepare(project: p, configuration: configuration, position: position,
                                 options: options, cancelled: { request.isCancelled })
        } completion: { [weak self] request, result in
            onMain {
                guard let self, !request.isCancelled, self.project === p else { return }
                if let prepared = try? result.get() {
                    self.toneComparison = ToneAudition(prepared)
                    self.toneComparisonStatus = nil
                } else {
                    self.toneComparisonStatus = "Current Tone kept. No distinct, level-matched option for this passage."
                }
                self.emit(.tone)
            }
        }
    }

    func listenToTone(_ side: ToneAudition.Side) {
        guard let comparison = toneComparison else { return }
        if playing { stop() }
        do {
            try comparison.play(side)
            emit(.tone)
            if toneComparisonTimer == 0 {
                toneComparisonTimer = every(100) { [weak self, weak comparison] in
                    guard let self, let comparison else { return false }
                    let wasReady = comparison.canKeep
                    comparison.tick()
                    if comparison.side == nil { self.toneComparisonTimer = 0 }
                    if wasReady != comparison.canKeep || comparison.side == nil { self.emit(.tone) }
                    return comparison.side != nil
                }
            }
        } catch {
            closeToneComparison()
            toneComparisonStatus = "Couldn’t play the Tone comparison. Current Tone kept."
            emit(.tone)
        }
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
        emit(.tone)
    }

    func closeToneComparison() {
        toneWork.cancel()
        if toneComparisonTimer != 0 { g_source_remove(toneComparisonTimer); toneComparisonTimer = 0 }
        let changed = toneComparison != nil || toneComparisonStatus != nil
        toneComparison?.stop()
        toneComparison = nil
        toneComparisonStatus = nil
        toneConfiguration = nil
        if changed { emit(.tone) }
    }
}
