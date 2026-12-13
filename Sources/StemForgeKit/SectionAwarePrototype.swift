import Foundation

/// A local experiment for one vocal-to-instrument handoff in an analysed stem project.
enum SectionAwarePrototype {
    enum Treatment: String, Codable { case stronger, eqOnly }

    struct Handoff {
        var time: Double
        var returnTime: Double
        var vocalWindow: Range<Int>
        var instrumentWindow: Range<Int>
    }

    struct Move: Codable {
        var stem: String
        var start: Double
        var end: Double
        var gainDB: Double
        var eq: MixSettings.EQ?
    }

    struct Decisions: Codable {
        var handoffSeconds: Double
        var foregroundAfter: String
        var instrumentSHA256: String
        var instrumentRiseDB: Double
        var instrumentLeadDB: Double
        var moves: [Move]
        var vocalBalanceTrimDB: Double
        var instrumentBalanceTrimDB: Double
        var originalWindowLUFS: [Double]
        var prototypeWindowLUFS: [Double]
        var treatment: Treatment? = nil
    }

    struct SourceStem {
        var name: String
        var hash: String
        var audio: StereoBuffer
        var riseDB: Double
        var level: Double
    }

    struct Layer {
        var move: Move
        var input: StereoBuffer
    }

    static let passageSeconds = 10.0
    static let leadIn = 4.0
    static let fade = 0.3

    static func findHandoff(_ analysis: Analysis, duration: Double) -> Handoff? {
        guard let voice = analysis.tracks["vocals"]?.frames.focusDB,
              let instruments = analysis.tracks["melodic"]?.frames.focusDB,
              analysis.frameS > 0 else { return nil }
        let backing = analysis.tracks["backing_vocals"]?.frames.focusDB ?? []
        let step = analysis.frameS
        func frames(_ seconds: Double) -> Int { max(1, Int((seconds / step).rounded())) }
        let first = frames(leadIn + 0.15)
        let end = min(analysis.frameCount, Int((duration - passageSeconds + leadIn) / step))
        guard end > first else { return nil }
        var best: Handoff?
        var bestScore = -Double.infinity
        for frame in first..<end {
            let time = Double(frame) * step
            let before = (frame - frames(2))..<(frame - frames(0.35))
            let after = (frame + frames(0.2))..<(frame + frames(2.6))
            let voiceBefore = BlindAudition.average(voice, before)
            let voiceAfter = BlindAudition.average(voice, after)
            let musicBefore = BlindAudition.average(instruments, before)
            let musicAfter = BlindAudition.average(instruments, after)
            let voiceDrop = voiceBefore - voiceAfter
            let instrumentRise = musicAfter - musicBefore
            let instrumentLead = musicAfter - max(voiceAfter, BlindAudition.average(backing, after))
            guard voiceBefore >= -42, musicAfter >= -33, voiceDrop >= 12,
                  voiceBefore - musicBefore >= 4, instrumentRise >= 5, instrumentLead >= 9 else { continue }
            // Give real entrances priority over a sustained bed that merely outlasts the singer.
            let entry = frame..<(frame + frames(0.45))
            let immediateRise = BlindAudition.average(instruments, entry) - musicBefore
            guard immediateRise >= 4 else { continue }
            let score = min(voiceDrop, 24) + min(instrumentRise, 20) + min(instrumentLead, 18)
                + min(immediateRise, 20) + musicAfter * 0.35
            guard score > bestScore else { continue }
            let resumeSearch = (frame + frames(1.25))..<(frame + frames(5.3))
            let returns = resumeSearch.first { i in
                let region = i..<(i + frames(0.6))
                let level = BlindAudition.average(voice, region)
                return level > voiceBefore - 7 && level > BlindAudition.average(instruments, region) - 2
            }
            let returnTime = returns.map { Double($0) * step } ?? time + 5.3
            best = Handoff(time: time, returnTime: returnTime, vocalWindow: before, instrumentWindow: after)
            bestScore = score
        }
        return best
    }

    static func build(project: Project, analysis: Analysis, original: StereoBuffer, treatment: Treatment? = nil) throws
        -> (buffer: StereoBuffer, passage: BlindAudition.Passage, decisions: Decisions) {
        let stronger = treatment == .stronger
        let eqOnly = treatment == .eqOnly
        let duration = Double(original.frames) / original.sampleRate
        guard let handoff = findHandoff(analysis, duration: duration) else {
            throw BlindAudition.Failure(message: "No clear vocal-to-instrument handoff was found in the analysed stems.")
        }
        let start = handoff.time - leadIn
        let end = start + passageSeconds
        let range = indices(start..<end, in: original)
        let dry = slice(original, range)
        let voiceWindow = ((handoff.time - 2.0)..<(handoff.time - 0.35))
        let instrumentWindow = ((handoff.time + 0.3)..<min(handoff.time + 2.5, handoff.returnTime - 0.12))
        let (instrument, instrumentRunnerUp) = try sourceInstrument(project, region: range, start: start,
                                                                   before: voiceWindow, after: instrumentWindow)
        let residual = try groupedStem("residual", in: project, region: range)
        let instrumentRisk = cancellationRisk(instrument.audio, residual, window: relative(instrumentWindow, to: start))
        guard instrumentRisk < 0.65 else {
            throw BlindAudition.Failure(message: "The instrument strongly cancels against the original's residual in this passage.")
        }

        let vocalStart = handoff.time - 3.2
        let vocalEnd = handoff.time + 0.05
        let instrumentStart = handoff.time - 0.12
        let instrumentEnd = handoff.returnTime - 0.06
        let body = BlindAudition.average(analysis.tracks["melodic"]?.frames.bandsDB["mid"] ?? [], handoff.instrumentWindow)
        let presence = BlindAudition.average(analysis.tracks["melodic"]?.frames.bandsDB["presence"] ?? [], handoff.instrumentWindow)
        let instrumentHz = body >= presence ? (stronger ? 2100.0 : 900.0) : 2800.0
        let instrumentEQ = MixSettings.EQ("peak", instrumentHz,
                                         gainDB: (eqOnly ? 4.4 : (stronger ? 3.0 : 1.4)) * (1 - instrumentRisk), q: 0.8)
        var layers = [Layer(move: Move(stem: instrument.name, start: instrumentStart, end: instrumentEnd,
                                       gainDB: eqOnly ? 0 : (stronger ? 6.8 : 2.7) * (1 - instrumentRisk), eq: instrumentEQ),
                            input: instrument.audio)]
        if eqOnly {
            // Make room for the lead in the harmonies and bass overtones. Preserve the lead, kick and bass fundamentals.
            if let room = try maskRoom(for: "vocals", competitors: ["backing_vocals"], analysis: analysis, project: project,
                                       region: range, frames: handoff.vocalWindow, start: vocalStart, end: vocalEnd,
                                       frequency: 1550, scale: 2, eqOnly: true) {
                layers.append(room)
            }
            if let room = try maskRoom(for: "vocals", competitors: ["bass"], analysis: analysis, project: project,
                                       region: range, frames: handoff.vocalWindow, start: vocalStart, end: vocalEnd,
                                       frequency: 650, band: "mid", eqOnly: true) {
                layers.append(room)
            }
        } else {
            let voice = try groupedStem("vocals", in: project, region: range)
            let vocalRisk = cancellationRisk(voice, residual, window: relative(voiceWindow, to: start))
            layers.insert(Layer(move: Move(stem: "Lead vocal", start: vocalStart, end: vocalEnd,
                                           gainDB: (stronger ? 2.6 : 1.15) * (1 - vocalRisk), eq: nil), input: voice), at: 0)
            if let room = try maskRoom(for: "vocals", competitors: ["backing_vocals", "melodic", "drums"],
                                       analysis: analysis, project: project, region: range, frames: handoff.vocalWindow,
                                       start: vocalStart, end: vocalEnd, frequency: 2300, scale: stronger ? 1.6 : 1) {
                layers.append(room)
            }
            if !stronger, let room = try maskRoom(for: "melodic", competitors: ["drums", "backing_vocals"],
                                                  analysis: analysis, project: project, region: range, frames: handoff.instrumentWindow,
                                                  start: instrumentStart, end: instrumentEnd, frequency: instrumentHz) {
                layers.append(room)
            }
        }

        var edited = dry
        for layer in layers { apply(layer, to: &edited, regionStart: start) }
        let windows = [voiceWindow, instrumentWindow].map { relative($0, to: start) }
        let referenceLevels = try windows.map { try level(dry, window: $0) }
        let trimLimit = stronger ? 6.0 : 3.0
        var trims = [0.0, 0.0]
        if !eqOnly {
            let editedLevels = try windows.map { try level(edited, window: $0) }
            trims = zip(referenceLevels, editedLevels).map { min(trimLimit, max(-trimLimit, $0 - $1)) }
            for i in 0..<edited.frames {
                let t = start + Double(i) / edited.sampleRate
                let vocal = envelope(at: t, start: vocalStart, end: vocalEnd)
                let reply = envelope(at: t, start: instrumentStart, end: instrumentEnd)
                let gain = Float(pow(10, (vocal * trims[0] + reply * trims[1]) / 20))
                edited.left[i] *= gain
                edited.right[i] *= gain
            }
        }
        let finalLevels = try windows.map { try level(edited, window: $0) }
        var song = original
        song.left.replaceSubrange(range, with: edited.left)
        song.right.replaceSubrange(range, with: edited.right)
        let decisions = Decisions(handoffSeconds: handoff.time, foregroundAfter: instrument.name,
                                  instrumentSHA256: instrument.hash, instrumentRiseDB: instrument.riseDB,
                                  instrumentLeadDB: instrument.level - (instrumentRunnerUp ?? -100),
                                  moves: layers.map(\.move), vocalBalanceTrimDB: trims[0], instrumentBalanceTrimDB: trims[1],
                                  originalWindowLUFS: referenceLevels, prototypeWindowLUFS: finalLevels, treatment: treatment)
        return (song, BlindAudition.Passage(name: "Vocal-to-instrument handoff", start: start, seconds: passageSeconds), decisions)
    }

    static func sourceInstrument(_ project: Project, region: Range<Int>, start: Double,
                                 before: Range<Double>, after: Range<Double>) throws -> (SourceStem, Double?) {
        let source = project.file.worker["source"]
        let files = source?["stems"]?.array ?? []
        let members = Set(project.file.stems.first(where: { $0.group == "melodic" })?.members ?? [])
        guard let cache = source?["cache_dir"]?.string, !members.isEmpty else {
            throw BlindAudition.Failure(message: "The handoff needs individually exported melodic stems.")
        }
        var options: [SourceStem] = []
        var focus = MixSettings()
        focus.master.eq = [.init("high_pass", 300), .init("low_pass", 4500)]
        for file in files {
            guard let name = file["name"]?.string, members.contains(name),
                  let path = file["file"]?.string, let hash = file["sha256"]?.string else { continue }
            let url = URL(fileURLWithPath: cache).appendingPathComponent(path)
            let audio = try clip(url: url, project: project, region: region)
            let filtered = BlindAudition.master(audio, settings: focus)
            let prior = energyDB(filtered, window: relative(before, to: start))
            let reply = energyDB(filtered, window: relative(after, to: start))
            options.append(SourceStem(name: name, hash: hash, audio: audio, riseDB: reply - prior, level: reply))
        }
        options.sort { $0.level == $1.level ? $0.name < $1.name : $0.level > $1.level }
        let second = options.dropFirst().first?.level
        guard let first = options.first, first.level >= -34, first.riseDB >= 6,
              first.level - (second ?? -100) >= 3 else {
            throw BlindAudition.Failure(message: "The melodic stems don't identify a clear instrument taking the lead.")
        }
        let chosenFile = files.first { $0["name"]?.string == first.name }?["file"]?.string
        guard let chosenFile, try SHA256.hex(contentsOf: URL(fileURLWithPath: cache).appendingPathComponent(chosenFile)) == first.hash else {
            throw BlindAudition.Failure(message: "The selected source instrument no longer matches the imported stem.")
        }
        return (first, second)
    }

    static func maskRoom(for foreground: String, competitors: [String], analysis: Analysis, project: Project,
                         region: Range<Int>, frames: Range<Int>, start: Double, end: Double,
                         frequency: Double, scale: Double = 1, band: String? = nil, eqOnly: Bool = false) throws -> Layer? {
        func focus(_ group: String) -> Double {
            guard let series = analysis.tracks[group]?.frames else { return -100 }
            return BlindAudition.average(band.map { series.bandsDB[$0] ?? [] } ?? series.focusDB, frames)
        }
        let reference = focus(foreground)
        guard let competitor = competitors.max(by: { focus($0) < focus($1) }),
              focus(competitor) >= reference - 11 else { return nil }
        let cut = min(2, max(0.8, (focus(competitor) - reference + 13) * 0.22))
        let move = Move(stem: Analysis.groupLabel[competitor] ?? competitor, start: start, end: end,
                        gainDB: eqOnly || competitor == "drums" ? 0 : -0.5 * scale,
                        eq: .init("peak", frequency, gainDB: -cut * scale, q: 0.9))
        return Layer(move: move, input: try groupedStem(competitor, in: project, region: region))
    }

    static func groupedStem(_ group: String, in project: Project, region: Range<Int>) throws -> StereoBuffer {
        guard let file = project.file.stems.first(where: { $0.group == group }) else {
            throw BlindAudition.Failure(message: "The project has no \(group) stem for this handoff.")
        }
        return try clip(url: project.folder.appendingPathComponent(file.file), project: project, region: region)
    }

    static func clip(url: URL, project: Project, region: Range<Int>) throws -> StereoBuffer {
        let audio = try WAV.read(url)
        guard audio.sampleRate == project.file.sampleRate, audio.frames == project.file.frames else {
            throw BlindAudition.Failure(message: "\(url.lastPathComponent) does not align with the original master.")
        }
        return slice(audio, region)
    }

    static func apply(_ layer: Layer, to output: inout StereoBuffer, regionStart: Double) {
        var settings = MixSettings()
        settings.master.driveDB = layer.move.gainDB
        if let eq = layer.move.eq { settings.master.eq = [eq] }
        let shaped = BlindAudition.master(layer.input, settings: settings)
        // Add only the change in each stem to the supplied master. Its residual and all other stems stay in the source.
        for i in 0..<output.frames {
            let time = regionStart + Double(i) / output.sampleRate
            let wet = Float(envelope(at: time, start: layer.move.start, end: layer.move.end))
            output.left[i] += wet * (shaped.left[i] - layer.input.left[i])
            output.right[i] += wet * (shaped.right[i] - layer.input.right[i])
        }
    }

    static func envelope(at time: Double, start: Double, end: Double) -> Double {
        let x = min(1, max(0, min(time - start, end - time) / fade))
        return x * x * (3 - 2 * x)
    }

    static func cancellationRisk(_ stem: StereoBuffer, _ residual: StereoBuffer, window: Range<Double>) -> Double {
        var sourceEnergy = 0.0, residualEnergy = 0.0, cross = 0.0
        let frames = indices(window, in: stem)
        for (src, rest) in [(stem.left, residual.left), (stem.right, residual.right)] {
            for i in frames {
                let x = Double(src[i]), r = Double(rest[i])
                sourceEnergy += x * x
                residualEnergy += r * r
                cross += x * r
            }
        }
        guard sourceEnergy > 0, residualEnergy > 0 else { return 0 }
        return min(0.9, max(0, -cross / sqrt(sourceEnergy * residualEnergy)) * min(1, sqrt(residualEnergy / sourceEnergy)))
    }

    static func energyDB(_ buffer: StereoBuffer, window: Range<Double>) -> Double {
        let frames = indices(window, in: buffer)
        let energy = frames.reduce(0.0) { sum, i in
            let l = Double(buffer.left[i]), r = Double(buffer.right[i])
            return sum + l * l + r * r
        }
        return 10 * log10(max(1e-12, energy / Double(max(1, 2 * frames.count))))
    }

    static func level(_ buffer: StereoBuffer, window: Range<Double>) throws -> Double {
        guard let level = Loudness.measure(slice(buffer, indices(window, in: buffer))).integratedLUFS else {
            throw BlindAudition.Failure(message: "The handoff does not have measurable loudness on both sides.")
        }
        return level
    }

    static func relative(_ window: Range<Double>, to start: Double) -> Range<Double> {
        (window.lowerBound - start)..<(window.upperBound - start)
    }

    static func indices(_ window: Range<Double>, in buffer: StereoBuffer) -> Range<Int> {
        (Int((window.lowerBound * buffer.sampleRate).rounded())..<Int((window.upperBound * buffer.sampleRate).rounded()))
            .clamped(to: 0..<buffer.frames)
    }

    static func slice(_ buffer: StereoBuffer, _ range: Range<Int>) -> StereoBuffer {
        StereoBuffer(left: Array(buffer.left[range]), right: Array(buffer.right[range]), sampleRate: buffer.sampleRate)
    }
}
