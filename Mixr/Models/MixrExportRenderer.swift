import AVFoundation
import Foundation

// MARK: - Export Renderer
//
// Offline bounce of the project using AVAudioEngine manual rendering.
// The graph is a mirror of MixrPlaybackEngine's live graph:
//
//   per song track: player → timePitch → EQ → flanger → delay → reverb → mainMixer
//   SFX track:      player → mainMixer
//   master:         mainMixer → peak limiter → output
//
// Every clip is scheduled with the same trim/offset/speed math as live
// playback, and before each render block the per-clip effect parameters
// are recomputed through ClipEffectDSP — the exact slider→parameter
// mapping the live engine uses — so the exported file sounds the same
// as real-time playback. Rendering continues past the last clip
// (ClipEffectDSP.exportTailSeconds) so reverb/echo tails decay
// naturally instead of being cut off.
//
// The source audio files are only ever opened for READING — export is
// fully non-destructive.
//
// nonisolated: the render loop runs inside a detached background task
// so the UI stays responsive while bouncing.
nonisolated enum MixrExportRenderer {

    enum ExportError: LocalizedError {
        case nothingToExport
        case renderFailed(String)
        /// A song's file can't be opened (moved, deleted, or not downloaded).
        case songUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .nothingToExport: "Add a song to the timeline before exporting."
            case .renderFailed(let reason): "Export failed — \(reason)"
            case .songUnavailable(let title):
                "“\(title)” can’t be opened. It may have been moved, deleted or not downloaded yet. Import it again, then export."
            }
        }
    }

    /// One offline effect chain per song track (mirrors TrackChain):
    /// two clip players summed by a head mixer so same-song crossfades
    /// truly overlap, exactly like live playback.
    private final class ExportChain {
        let playerA = AVAudioPlayerNode()
        let playerB = AVAudioPlayerNode()
        let head = AVAudioMixerNode()
        let timePitch = AVAudioUnitTimePitch()
        /// Band 0: Blur / transition low-pass. Band 1: transition high-pass.
        let eq = AVAudioUnitEQ(numberOfBands: 2)
        let flangerNode: AVAudioUnit?
        let flangerKernel: FlangerKernel?
        let delay = AVAudioUnitDelay()
        let reverb = AVAudioUnitReverb()
        let file: AVAudioFile
        var appliedReverbPreset: ReverbPreset?
        var appliedDelayTime: TimeInterval = 0
        /// Smoothed automation state — same time constant as live playback
        /// (ClipEffectDSP.smoothingTimeConstant), stepped once per block.
        var smoothed: ClipEffectDSP.ChainTargets?

        init(file: AVAudioFile) {
            self.file = file
            let node = ClipFlanger.makeNode()
            flangerNode = node
            flangerKernel = ClipFlanger.kernel(of: node)
        }

        var players: [AVAudioPlayerNode] { [playerA, playerB] }

        func player(forLane lane: Int) -> AVAudioPlayerNode {
            lane == 1 ? playerB : playerA
        }

        var allNodes: [AVAudioNode] {
            var nodes: [AVAudioNode] = [playerA, playerB, head, timePitch, eq]
            if let flangerNode { nodes.append(flangerNode) }
            nodes.append(contentsOf: [delay, reverb])
            return nodes
        }
    }

    /// Renders the project to an AAC (.m4a) file and returns its URL.
    /// Runs synchronously — call from a background task so the render
    /// loop stays off the main thread.
    static func export(
        tracks: [MixrTrack],
        projectName: String,
        projectBPM: Int? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> URL {
        // Up to the last clip that can be heard: muted tracks are not rendered, so they must not set the length.
        let contentSeconds = MixrTimeline.audibleDurationSeconds(tracks: tracks)
        guard contentSeconds > 0 else { throw ExportError.nothingToExport }
        let totalSeconds = contentSeconds + ClipEffectDSP.exportTailSeconds(tracks: tracks)

        let engine = AVAudioEngine()
        guard let renderFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else {
            throw ExportError.renderFailed("could not create render format")
        }

        // ── Build the graph (mirror of the live engine) ──
        var chains: [(track: MixrTrack, chain: ExportChain)] = []
        var scopedURLs: [URL] = []
        defer { for url in scopedURLs { url.stopAccessingSecurityScopedResource() } }

        for track in tracks where !track.isSFXTrack && !track.clips.isEmpty {
            // A missing song must stop the export, never silently drop out
            // of the mix.
            guard let url = track.url else { throw ExportError.songUnavailable(track.title) }
            if url.startAccessingSecurityScopedResource() { scopedURLs.append(url) }
            guard let file = try? AVAudioFile(forReading: url) else {
                throw ExportError.songUnavailable(track.title)
            }

            let chain = ExportChain(file: file)
            ClipEffectDSP.configureRestState(
                timePitch: chain.timePitch,
                eq: chain.eq,
                flanger: chain.flangerKernel,
                delay: chain.delay,
                reverb: chain.reverb
            )
            chain.appliedReverbPreset = .smallRoom

            for node in chain.allNodes { engine.attach(node) }
            let fmt = file.processingFormat
            engine.connect(chain.playerA, to: chain.head, format: fmt)
            engine.connect(chain.playerB, to: chain.head, format: fmt)
            engine.connect(chain.head, to: chain.timePitch, format: fmt)
            engine.connect(chain.timePitch, to: chain.eq, format: fmt)
            if let flangerNode = chain.flangerNode {
                engine.connect(chain.eq, to: flangerNode, format: fmt)
                engine.connect(flangerNode, to: chain.delay, format: fmt)
            } else {
                engine.connect(chain.eq, to: chain.delay, format: fmt)
            }
            engine.connect(chain.delay, to: chain.reverb, format: fmt)
            engine.connect(chain.reverb, to: engine.mainMixerNode, format: fmt)
            chains.append((track, chain))
        }

        // SFX track: buffers straight into the mixer (same as live).
        var sfxPlayer: AVAudioPlayerNode?
        var sfxSchedule: [(buffer: AVAudioPCMBuffer, startSeconds: Double)] = []
        if let sfxTrack = tracks.first(where: { $0.isSFXTrack }) {
            for clip in sfxTrack.clips.sorted(by: { $0.start < $1.start }) {
                guard let effectID = clip.soundEffectID,
                      let definition = SoundEffectLibrary.definition(for: effectID),
                      let buffer = sfxBuffer(for: definition)
                else { continue }
                sfxSchedule.append((buffer, MixrTimeline.seconds(fromUnits: clip.start)))
            }
            if let format = sfxSchedule.first?.buffer.format {
                let player = AVAudioPlayerNode()
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                sfxPlayer = player
                sfxSchedule = sfxSchedule.filter { $0.buffer.format == format }
            }
        }

        guard !chains.isEmpty || sfxPlayer != nil else { throw ExportError.nothingToExport }

        // Master output protection — identical placement to live playback.
        let limiter = ClipEffectDSP.makePeakLimiter()
        engine.attach(limiter)
        engine.connect(engine.mainMixerNode, to: limiter, format: renderFormat)
        engine.connect(limiter, to: engine.outputNode, format: renderFormat)

        // ── Offline mode + schedule all clips from t = 0 ──
        try engine.enableManualRenderingMode(.offline, format: renderFormat, maximumFrameCount: 4096)
        do {
            try engine.start()
        } catch {
            throw ExportError.renderFailed(error.localizedDescription)
        }

        for (track, chain) in chains {
            scheduleClips(for: track, chain: chain, timelineSeconds: 0)
            for player in chain.players { player.play() }

            // Pre-arm the playback rate: segment delays are scheduled in
            // the player's INPUT timeline (delay × rate), which assumes
            // the first clip's rate is in effect from render start.
            if let first = track.clips
                .filter({ !$0.isSoundEffect })
                .min(by: { $0.start < $1.start }) {
                chain.timePitch.rate = Float(max(first.playbackSpeed, 0.03125))
                if abs(first.playbackSpeed - 1.0) >= 0.001 { chain.timePitch.bypass = false }
            }
        }
        if let sfxPlayer {
            let sr = sfxSchedule.first?.buffer.format.sampleRate ?? 44_100
            for item in sfxSchedule {
                sfxPlayer.scheduleBuffer(
                    item.buffer,
                    at: AVAudioTime(sampleTime: AVAudioFramePosition(item.startSeconds * sr), atRate: sr)
                )
            }
            sfxPlayer.play()
        }

        // ── Output file ──
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(safeFileName(projectName))
            .appendingPathExtension("m4a")
        try? FileManager.default.removeItem(at: outURL)
        let outFile = try AVAudioFile(
            forWriting: outURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        guard let block = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: engine.manualRenderingMaximumFrameCount
        ) else {
            engine.stop()
            throw ExportError.renderFailed("could not allocate render buffer")
        }

        // ── Render loop ──
        // 1024-frame blocks (~23 ms at 44.1 kHz) so per-clip parameters,
        // transition envelopes, and volume automation track closely.
        //
        // Tail policy (AutoGainPolicy): after the musical content ends,
        // blocks are written only while the tail stays AUDIBLE. Silent
        // blocks are held back and flushed if a later audible block
        // arrives; once the tail stays below the silence threshold for
        // the policy window, the export ends. A fixed silent tail is
        // never appended.
        let outputSR = renderFormat.sampleRate
        let contentFrames = AVAudioFramePosition(contentSeconds * outputSR)
        let totalFrames = AVAudioFramePosition(totalSeconds * outputSR)
        let blockFrames: AVAudioFrameCount = 1024
        var rendered: AVAudioFramePosition = 0
        let silenceLinear = Float(pow(10.0, AutoGainPolicy.silentTailThresholdDB / 20.0))
        let maxHeldFrames = AVAudioFramePosition(AutoGainPolicy.silentTailWindowSeconds * outputSR)
        var heldTail: [AVAudioPCMBuffer] = []
        var heldFrames: AVAudioFramePosition = 0

        renderLoop: while rendered < totalFrames {
            let t = Double(rendered) / outputSR
            applyParameters(
                at: t, tracks: tracks, chains: chains, sfxPlayer: sfxPlayer,
                projectBPM: projectBPM, blockSeconds: Double(blockFrames) / outputSR
            )

            let framesThisBlock = AVAudioFrameCount(min(AVAudioFramePosition(blockFrames), totalFrames - rendered))
            do {
                let status = try engine.renderOffline(framesThisBlock, to: block)
                switch status {
                case .success:
                    if rendered < contentFrames {
                        try outFile.write(from: block)
                    } else if blockRMS(block) >= silenceLinear {
                        for held in heldTail { try outFile.write(from: held) }
                        heldTail.removeAll()
                        heldFrames = 0
                        try outFile.write(from: block)
                    } else {
                        if let copy = copyBuffer(block) {
                            heldTail.append(copy)
                            heldFrames += AVAudioFramePosition(copy.frameLength)
                        }
                        if heldFrames >= maxHeldFrames {
                            // Tail has been silent for the policy window —
                            // drop the held silence and finish.
                            rendered += AVAudioFramePosition(block.frameLength)
                            break renderLoop
                        }
                    }
                    rendered += AVAudioFramePosition(block.frameLength)
                case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                    continue
                case .error:
                    throw ExportError.renderFailed("render error")
                @unknown default:
                    throw ExportError.renderFailed("unknown render status")
                }
            } catch let error as ExportError {
                engine.stop()
                throw error
            } catch {
                engine.stop()
                throw ExportError.renderFailed(error.localizedDescription)
            }

            progress?(Double(rendered) / Double(totalFrames))
        }

        progress?(1.0)
        engine.stop()
        return outURL
    }

    // MARK: - Block helpers (tail policy)

    private static func blockRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        var sum: Double = 0
        for ch in 0..<channels {
            for i in 0..<frames {
                let v = Double(data[ch][i])
                sum += v * v
            }
        }
        return Float((sum / Double(frames * max(channels, 1))).squareRoot())
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: buffer.format,
            frameCapacity: buffer.frameLength
        ) else { return nil }
        copy.frameLength = buffer.frameLength
        guard let src = buffer.floatChannelData, let dst = copy.floatChannelData else { return nil }
        let channels = Int(buffer.format.channelCount)
        for ch in 0..<channels {
            dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
        }
        return copy
    }

    // MARK: - Scheduling (same trim/offset/speed math as live playback)

    private static func scheduleClips(
        for track: MixrTrack,
        chain: ExportChain,
        timelineSeconds: Double
    ) {
        let sr = chain.file.processingFormat.sampleRate
        let fileFrames = chain.file.length
        let lanes = AutoTransitionEnvelope.playerLanes(for: track.clips)

        for clip in track.clips.sorted(by: { $0.start < $1.start }) {
            let clipStart = MixrTimeline.seconds(fromUnits: clip.start)
            let clipEnd = MixrTimeline.seconds(fromUnits: clip.start + clip.length)
            guard timelineSeconds < clipEnd else { continue }

            let speed = max(clip.playbackSpeed, 0.0001)
            let playStart = max(clipStart, timelineSeconds)
            let dur = clipEnd - playStart
            guard dur > 0.001 else { continue }

            let into = playStart - clipStart
            let srcStart = clip.sourceOffsetSeconds + into * speed
            var srcDur = dur * speed
            let startFrame = AVAudioFramePosition(srcStart * sr)
            guard startFrame < fileFrames else { continue }
            srcDur = min(srcDur, Double(fileFrames - startFrame) / sr)
            let frames = AVAudioFrameCount(max(0, srcDur * sr))
            guard frames > 0 else { continue }

            let delaySec = max(0, playStart - timelineSeconds) * speed
            chain.player(forLane: lanes[clip.id] ?? 0).scheduleSegment(
                chain.file,
                startingFrame: startFrame,
                frameCount: frames,
                at: AVAudioTime(sampleTime: AVAudioFramePosition(delaySec * sr), atRate: sr)
            )
        }
    }

    // MARK: - Per-block parameters (mirror of applyTickParameters)

    private static func applyParameters(
        at t: Double,
        tracks: [MixrTrack],
        chains: [(track: MixrTrack, chain: ExportChain)],
        sfxPlayer: AVAudioPlayerNode?,
        projectBPM: Int?,
        blockSeconds: Double
    ) {
        let soloActive = tracks.contains { $0.isSoloed }

        // Policy ducking under major SFX — identical to the live tick.
        var duckGain = 1.0
        if let sfxTrack = tracks.first(where: { $0.isSFXTrack }),
           !sfxTrack.isMuted, !soloActive || sfxTrack.isSoloed {
            let events = sfxTrack.clips.compactMap { clip -> AutoSFXEvent? in
                guard let id = clip.soundEffectID else { return nil }
                return AutoSFXEvent(
                    assetID: id,
                    timelineStart: MixrTimeline.seconds(fromUnits: clip.start),
                    purpose: ""
                )
            }
            duckGain = AutoGainPolicy.duckGain(at: t, sfxEvents: events)
        }

        for (track, chain) in chains {
            let audible = !track.isMuted && (!soloActive || track.isSoloed)
            // Same tempo model as live playback: fade beats and the echo
            // follow each clip's TIMELINE tempo (native BPM × rate).
            let trackBPM = track.bpm ?? projectBPM ?? AutoTransitionEnvelope.defaultTrackBPM

            let songClips = track.clips.filter { !$0.isSoundEffect }
            let lanes = AutoTransitionEnvelope.playerLanes(for: songClips)
            let active = songClips.filter { clip in
                t >= MixrTimeline.seconds(fromUnits: clip.start)
                    && t < MixrTimeline.seconds(fromUnits: clip.start + clip.length)
            }

            var laneVolumes: [Float] = [0, 0]
            var effectsClip: MixrClip?
            var effectsEnvelope = AutoTransitionEnvelope.Value(gain: 1, echoBoost: 0)
            if audible {
                for clip in active {
                    let continuity = AutoTransitionEnvelope.continuity(for: clip, in: songClips)
                    let envelope = ClipEffectDSP.transitionEnvelope(
                        for: clip, at: t,
                        bpm: AutoTransitionEnvelope.timelineBPM(trackBPM: trackBPM, playbackSpeed: clip.playbackSpeed),
                        continuity: continuity
                    )
                    // Clip volume eases across a split (shared with live).
                    let clipGain = AutoTransitionEnvelope.clipVolume(
                        clip.volume,
                        previousVolume: continuity.previous
                            ? AutoTransitionEnvelope.continuedClip(before: clip, in: songClips)?.volume
                            : nil,
                        clipStart: MixrTimeline.seconds(fromUnits: clip.start),
                        at: t,
                        bpm: AutoTransitionEnvelope.timelineBPM(trackBPM: trackBPM, playbackSpeed: clip.playbackSpeed)
                    )
                    let volume = Float(track.volume * clipGain * envelope.gain * duckGain)
                    let lane = lanes[clip.id] ?? 0
                    laneVolumes[lane] = max(laneVolumes[lane], volume)
                    if effectsClip == nil || clip.start > effectsClip!.start {
                        effectsClip = clip
                        effectsEnvelope = envelope
                    }
                }
            }

            if let clip = effectsClip {
                let raw = ClipEffectDSP.targets(
                    for: clip.effects,
                    playbackSpeed: clip.playbackSpeed,
                    bpm: AutoTransitionEnvelope.timelineBPM(trackBPM: trackBPM, playbackSpeed: clip.playbackSpeed),
                    echoBoost: effectsEnvelope.echoBoost,
                    transitionHighPassHz: effectsEnvelope.highPassHz,
                    transitionLowPassHz: effectsEnvelope.lowPassHz
                )
                let targets = smoothedTargets(raw, previous: chain.smoothed, blockSeconds: blockSeconds)
                chain.smoothed = targets
                ClipEffectDSP.apply(
                    targets,
                    timePitch: chain.timePitch,
                    eq: chain.eq,
                    flanger: chain.flangerKernel,
                    delay: chain.delay,
                    reverb: chain.reverb,
                    timelineSeconds: t,
                    appliedReverbPreset: &chain.appliedReverbPreset,
                    appliedDelayTime: &chain.appliedDelayTime
                )
            } else {
                // No clip under this block — make sure the flanger never
                // lingers on the shared track chain.
                chain.flangerKernel?.setTargets(
                    wet: 0, feedback: 0, depthSeconds: 0,
                    baseDelaySeconds: 0.0006, lfoFrequency: 0.25, phase: 0
                )
            }
            chain.playerA.volume = laneVolumes[0]
            chain.playerB.volume = laneVolumes[1]
        }

        if let sfxPlayer, let sfxTrack = tracks.first(where: { $0.isSFXTrack }) {
            let audible = !sfxTrack.isMuted && (!soloActive || sfxTrack.isSoloed)
            // Same rule as the live tick: track × sounding clip volume.
            sfxPlayer.volume = audible
                ? Float(sfxTrack.volume * sfxTrack.sfxClipVolume(atSeconds: t))
                : 0
        }
    }

    /// Steps the ramped parameters toward `raw` by one block with the live
    /// engine's time constant (log domain for filter cutoffs), so export
    /// automation never jumps at a render-block boundary.
    private static func smoothedTargets(
        _ raw: ClipEffectDSP.ChainTargets,
        previous: ClipEffectDSP.ChainTargets?,
        blockSeconds: Double
    ) -> ClipEffectDSP.ChainTargets {
        guard let prev = previous else { return raw }
        let k = ClipEffectDSP.smoothingCoefficient(dt: blockSeconds)
        func lin(_ a: Float, _ b: Float) -> Float { a + (b - a) * k }
        func logStep(_ a: Float, _ b: Float) -> Float { a * pow(b / max(a, 1), k) }
        var out = raw
        out.pitchCents = lin(prev.pitchCents, raw.pitchCents)
        out.lowPassFrequency = logStep(prev.lowPassFrequency, raw.lowPassFrequency)
        out.lowPassBypass = raw.lowPassBypass && out.lowPassFrequency >= 19_999
        out.highPassFrequency = logStep(prev.highPassFrequency, raw.highPassFrequency)
        out.highPassBypass = raw.highPassBypass && out.highPassFrequency <= 20.5
        out.delayWetDryMix = lin(prev.delayWetDryMix, raw.delayWetDryMix)
        out.delayFeedback = lin(prev.delayFeedback, raw.delayFeedback)
        out.reverbWetDryMix = lin(prev.reverbWetDryMix, raw.reverbWetDryMix)
        return out
    }

    // MARK: - SFX buffers (bundled asset → synthesized fallback, like live)

    private static func sfxBuffer(for definition: SoundEffectDefinition) -> AVAudioPCMBuffer? {
        let base = (definition.assetName as NSString).deletingPathExtension
        let url = Bundle.main.url(forResource: base, withExtension: "wav")
            ?? Bundle.main.url(forResource: base, withExtension: "wav", subdirectory: "SFX")
            ?? Bundle.main.url(forResource: base, withExtension: "wav", subdirectory: "Resources/SFX")

        var buffer: AVAudioPCMBuffer?
        if let url,
           let file = try? AVAudioFile(forReading: url),
           let loaded = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
           ),
           (try? file.read(into: loaded)) != nil {
            buffer = loaded
        } else {
            buffer = SFXSynthesizer.buffer(for: definition)
        }
        if let buffer {
            applyNominalGain(to: buffer, sfxID: definition.id)
        }
        return buffer
    }

    /// Bakes the policy's calibrated per-asset gain into the buffer so
    /// SFX ride on the song instead of fighting it (same as live).
    static func applyNominalGain(to buffer: AVAudioPCMBuffer, sfxID: String) {
        let gain = Float(AutoGainPolicy.nominalGain(forSFX: sfxID))
        guard abs(gain - 1) > 0.001, let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        for ch in 0..<Int(buffer.format.channelCount) {
            for i in 0..<frames { data[ch][i] *= gain }
        }
    }

    private static func safeFileName(_ name: String) -> String {
        // No leading dots (hidden files) and a sane length (file systems
        // cap names at 255 bytes).
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." })
        let base = trimmed.isEmpty ? "Mixr Remix" : String(trimmed.prefix(100))
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        return String(base.unicodeScalars.map { invalid.contains($0) ? "-" : Character($0) })
    }
}
