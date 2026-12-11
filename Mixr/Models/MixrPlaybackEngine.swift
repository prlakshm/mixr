import AVFoundation
import Combine

// MARK: - Playback Engine
//
// Real DSP graph — every song track renders through its own effect chain:
//
//   player → timePitch → EQ (blur LPF) → flanger → delay → reverb
//          → mainMixer → peak limiter → output
//
// The flanger is a custom modulated fractional-delay unit (ClipFlanger);
// its parameters ramp inside the kernel, and its LFO phase is pinned to
// the project timeline every tick so sweeps are deterministic.
//
// All clips of a track are scheduled (not just the first). Per-clip volume,
// effect settings (MixrClip.effects — see ClipEffectSettings), and transition
// envelopes are applied live by a 60 fps parameter tick:
//
//   • Each tick finds the clip under the playhead on every track and maps
//     that clip's stored slider levels/presets to audio-unit parameters via
//     ClipEffectDSP (the same mapping MixrExportRenderer uses offline, so
//     playback and export sound identical).
//   • Smoothable parameters (wet mixes, EQ gain/frequency, pitch, volume)
//     are RAMPED toward their targets instead of jumped, so live slider
//     moves are click-free and clip boundaries don't pop.
//   • Effects at 0 resolve to true bypasses (EQ band/vocoder bypass, 0 wet)
//     so untouched clips pay no processing cost and sound bit-identical.
//   • The SFX track plays real audio buffers (bundled generated assets,
//     procedurally synthesized as a fallback).
//
// A master peak limiter after the main mixer protects the summed output
// when several boosted clips overlap.

@MainActor
final class MixrPlaybackEngine: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTimeSeconds: Double = 0
    @Published private(set) var totalDurationSeconds: Double = 0

    private let engine = AVAudioEngine()
    /// Master output protection — mainMixer → limiter → output. Keeps the
    /// summed mix transparent when several boosted clips overlap.
    private let limiter = ClipEffectDSP.makePeakLimiter()
    private var limiterInstalled = false
    private var chains: [UUID: TrackChain] = [:]
    private var sfxChain: SFXChain?
    private var sfxBufferCache: [String: AVAudioPCMBuffer] = [:]

    /// (timelineSeconds at sync point, wall-clock seconds at sync point)
    private var anchor: (timeline: Double, wall: Double)?
    private var ticker: Timer?
    private var snapshot: [MixrTrack] = []
    /// Project tempo for echo sync + flanger sweep rate (fallback 124).
    private var projectBPM: Double = 124
    private var audioSessionReady = false
    private var systemObservers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        // Calls, Siri, alarms: the system stops our audio. Pause so the UI
        // and the playhead match what you hear.
        systemObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init) == .began else { return }
            MainActor.assumeIsolated { self?.handleSystemStop() }
        })
        // Headphones unplugged / AirPods disconnected: pause, as iOS
        // expects, rather than continuing out of the speaker.
        systemObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.handleSystemStop() }
        })
        // The engine stops itself when the hardware format changes.
        systemObservers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemStop() }
        })
    }

    /// The system stopped (or will stop) audio: pause cleanly and make the
    /// next Play reactivate the session.
    private func handleSystemStop() {
        pause()
        audioSessionReady = false
    }

    /// Visual QA runs with a populated project in Simulator, where the current
    /// CoreAudio host can abort on an output-node RPC timeout. This Debug-only
    /// launch argument keeps screenshot capture deterministic without changing
    /// normal builds or the project/playback state visible to the UI.
    private var isPartyModeScreenshotVerification: Bool {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-MixrPartyModeScreenshot")
            || arguments.contains("-MixrVisualQAScreenshot")
            || arguments.contains("-MixrPartyModeCaptureProgress")
            || arguments.contains("-MixrPartyModeCaptureSequence")
#else
        false
#endif
    }

    // MARK: - Per-track effect chain

    private final class TrackChain {
        /// TWO clip players summed by `head` so adjacent same-song clips
        /// can OVERLAP with independently controlled gains — a true
        /// equal-power crossfade instead of a sequential fade hole.
        let playerA = AVAudioPlayerNode()
        let playerB = AVAudioPlayerNode()
        let head = AVAudioMixerNode()
        let timePitch = AVAudioUnitTimePitch()
        /// Band 0: Blur / transition low-pass. Band 1: transition high-pass.
        let eq = AVAudioUnitEQ(numberOfBands: 2)
        /// Custom modulated fractional-delay flanger (nil if instantiation failed).
        let flangerNode: AVAudioUnit?
        let flangerKernel: FlangerKernel?
        let delay = AVAudioUnitDelay()
        let reverb = AVAudioUnitReverb()
        let file: AVAudioFile
        let url: URL
        let securityScoped: Bool

        // Live-parameter state (tick-driven). Smoothable parameters ramp
        // toward their ClipEffectDSP targets each tick so slider moves and
        // clip boundaries never click or zipper.
        var appliedClipID: UUID?
        var appliedReverbPreset: ReverbPreset?
        var appliedDelayTime: TimeInterval = 0
        var smoothedVolumeA: Float = 0
        var smoothedVolumeB: Float = 0
        var smoothedPitch: Float = 0
        var smoothedLowPassFreq: Float = 20000
        var smoothedHighPassFreq: Float = 20
        var smoothedDelayWet: Float = 0
        var smoothedDelayFeedback: Float = 0
        var smoothedReverbWet: Float = 0

        init(file: AVAudioFile, url: URL, securityScoped: Bool) {
            self.file = file
            self.url = url
            self.securityScoped = securityScoped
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

    private final class SFXChain {
        let player = AVAudioPlayerNode()
        var format: AVAudioFormat?
        var smoothedVolume: Float = 0
    }

    // MARK: - Public API

    /// Full sync: called when tracks are added, removed, or clip geometry changes.
    func syncTracks(_ tracks: [MixrTrack], projectBPM: Int? = nil) {
        snapshot = tracks
        if let projectBPM { self.projectBPM = Double(projectBPM) }
        if tracks.isEmpty && isPlaying { pause() }
        refreshDuration(tracks)

        guard !isPartyModeScreenshotVerification else { return }

        // Remove chains whose track was deleted
        let live = Set(tracks.map(\.id))
        for id in chains.keys where !live.contains(id) {
            removeChain(id: id)
        }

        // Defer AVAudioEngine graph construction so launch UI can paint first.
        let pendingAdds = tracks.filter { !$0.isSFXTrack && chains[$0.id] == nil }
        guard !pendingAdds.isEmpty else {
            if isPlaying { startPlayback(from: currentTimeSeconds) }
            return
        }

        Task { @MainActor in
            await Task.yield()
            for track in pendingAdds where chains[track.id] == nil {
                addChain(for: track)
            }
            if isPlaying {
                startPlayback(from: currentTimeSeconds)
            }
        }
    }

    /// Lightweight sync: mix settings (volume/mute/solo) or per-clip
    /// settings (effect levels, presets, clip volume, transitions)
    /// changed. No reschedule needed — while playing the 60 fps tick
    /// picks the new snapshot up and ramps parameters live, so effect
    /// slider moves are audible immediately without restarting playback.
    func applyMixSettings(from tracks: [MixrTrack], projectBPM: Int? = nil) {
        snapshot = tracks
        if let projectBPM { self.projectBPM = Double(projectBPM) }
        // Mute and solo change where the audible audio ends.
        refreshDuration(tracks)
        if !isPlaying {
            // Keep node parameters current so play() starts correct.
            applyTickParameters(at: currentTimeSeconds, force: true)
        }
    }

    /// The project plays (and exports) up to the end of the last clip that
    /// can be heard: a muted song that runs longer than the rest adds no
    /// silence. A playhead left past the new end moves back to it.
    private func refreshDuration(_ tracks: [MixrTrack]) {
        let total = MixrTimeline.audibleDurationSeconds(tracks: tracks)
        if total != totalDurationSeconds { totalDurationSeconds = total }
        if currentTimeSeconds > total {
            currentTimeSeconds = total
            if isPlaying { pause() }
        }
    }

    func togglePlayPause() { isPlaying ? pause() : play() }

    func play() {
        guard totalDurationSeconds > 0 else { return }
        if currentTimeSeconds >= totalDurationSeconds { currentTimeSeconds = 0 }
        startPlayback(from: currentTimeSeconds)
    }

    func pause() {
        if isPlaying { syncAnchorToCurrentTime() }
        stopAllNodes()
        if engine.isRunning { engine.pause() }
        isPlaying = false
        anchor = nil
        stopTicker()
    }

    func seek(to seconds: Double) {
        let t = seconds.clamped(to: 0...totalDurationSeconds)
        currentTimeSeconds = t
        if isPlaying { startPlayback(from: t) }
    }

    func skipToStart() { seek(to: 0) }

    func skipToEnd() {
        currentTimeSeconds = totalDurationSeconds
        if isPlaying { pause() }
    }

    // MARK: - Graph construction

    private func setupAudioSession() {
        guard !audioSessionReady else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default)
            try s.setActive(true)
            audioSessionReady = true
        } catch {
            print("MixrPlaybackEngine: AVAudioSession error — \(error.localizedDescription)")
        }
    }

    /// Reroutes mainMixer → peak limiter → output (once). Output gain
    /// protection for combined boosted clips — mirrored in export.
    private func installLimiterIfNeeded() {
        guard !limiterInstalled else { return }
        limiterInstalled = true
        engine.attach(limiter)
        engine.connect(engine.mainMixerNode, to: limiter, format: nil)
        engine.connect(limiter, to: engine.outputNode, format: nil)
    }

    private func addChain(for track: MixrTrack) {
        guard let url = track.url else { return }
        // No audio-session activation here: loading a project must not stop
        // the user's Music. Play activates it (startPlayback).
        installLimiterIfNeeded()
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let file = try AVAudioFile(forReading: url)
            let chain = TrackChain(file: file, url: url, securityScoped: scoped)

            // Configure the chain's units into their bypassed rest state.
            // ClipEffectDSP drives every parameter from the clip under the
            // playhead — see applyEffects(clip:chain:...).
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

            chains[track.id] = chain
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            print("MixrPlaybackEngine: cannot load \(url.lastPathComponent) — \(error.localizedDescription)")
        }
    }

    private func removeChain(id: UUID) {
        guard let chain = chains.removeValue(forKey: id) else { return }
        for player in chain.players { player.stop() }
        for node in chain.allNodes { engine.detach(node) }
        if chain.securityScoped { chain.url.stopAccessingSecurityScopedResource() }
    }

    private func ensureSFXChain(format: AVAudioFormat) -> SFXChain {
        if let sfxChain, sfxChain.format == format { return sfxChain }
        if let old = sfxChain {
            old.player.stop()
            engine.detach(old.player)
        }
        let chain = SFXChain()
        chain.format = format
        engine.attach(chain.player)
        engine.connect(chain.player, to: engine.mainMixerNode, format: format)
        sfxChain = chain
        return chain
    }

    // MARK: - SFX buffers (bundled assets, synthesized fallback)

    private func sfxBuffer(for definition: SoundEffectDefinition) -> AVAudioPCMBuffer? {
        if let cached = sfxBufferCache[definition.id] { return cached }

        var buffer: AVAudioPCMBuffer?
        if let url = definition.bundledURL,
           let file = try? AVAudioFile(forReading: url),
           let loaded = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
           ),
           (try? file.read(into: loaded)) != nil {
            buffer = loaded
        } else {
            // Asset missing — regenerate procedurally so SFX never fail silently.
            buffer = SFXSynthesizer.buffer(for: definition)
        }

        // Calibrated per-asset gain (AutoGainPolicy) — identical in export.
        if let buffer {
            MixrExportRenderer.applyNominalGain(to: buffer, sfxID: definition.id)
        }

        sfxBufferCache[definition.id] = buffer
        return buffer
    }

    /// Sub-range copy used when the playhead starts inside an SFX clip.
    private func slice(_ buffer: AVAudioPCMBuffer, fromFrame: AVAudioFramePosition) -> AVAudioPCMBuffer? {
        let total = AVAudioFramePosition(buffer.frameLength)
        guard fromFrame > 0 else { return buffer }
        guard fromFrame < total,
              let out = AVAudioPCMBuffer(
                pcmFormat: buffer.format,
                frameCapacity: AVAudioFrameCount(total - fromFrame)
              )
        else { return nil }
        let frames = Int(total - fromFrame)
        out.frameLength = AVAudioFrameCount(frames)
        for ch in 0..<Int(buffer.format.channelCount) {
            if let src = buffer.floatChannelData?[ch], let dst = out.floatChannelData?[ch] {
                dst.update(from: src + Int(fromFrame), count: frames)
            }
        }
        return out
    }

    // MARK: - Playback scheduling

    private func startPlayback(from timelineSeconds: Double) {
        // ── 1. Tear down previous playback ──
        stopAllNodes()

        // ── 2. Start engine FIRST (nodes cannot render on a stopped engine) ──
        setupAudioSession()
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                print("MixrPlaybackEngine: engine.start() failed — \(error.localizedDescription)")
                return
            }
        }

        // ── 3. Common host-time sync point 50 ms out ──
        let bufferSec  = 0.05
        let syncTicks  = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: bufferSec)
        let syncWall   = CACurrentMediaTime() + bufferSec
        var scheduled  = false

        // ── 4. Song tracks: schedule EVERY clip as a segment, split onto
        // two player lanes so overlapping clips (true crossfades) sound
        // simultaneously with independent gains ──
        for track in snapshot where !track.isSFXTrack {
            guard let chain = chains[track.id] else { continue }
            let sr = chain.file.processingFormat.sampleRate
            let fileFrames = chain.file.length
            let lanes = AutoTransitionEnvelope.playerLanes(for: track.clips)
            var laneHasAudio = [false, false]

            for clip in track.clips.sorted(by: { $0.start < $1.start }) {
                let lane = lanes[clip.id] ?? 0
                let scheduled = scheduleSongClip(
                    clip,
                    player: chain.player(forLane: lane),
                    chain: chain,
                    timelineSeconds: timelineSeconds,
                    syncTicks: syncTicks,
                    sampleRate: sr,
                    fileFrames: fileFrames
                )
                if scheduled { laneHasAudio[lane] = true }
            }

            if laneHasAudio[0] { chain.playerA.play() }
            if laneHasAudio[1] { chain.playerB.play() }
            if laneHasAudio[0] || laneHasAudio[1] { scheduled = true }
        }

        // ── 5. SFX track: schedule each clip's buffer at its host time ──
        if let sfxTrack = snapshot.first(where: { $0.isSFXTrack }) {
            var pending: [(buffer: AVAudioPCMBuffer, delaySec: Double)] = []

            for clip in sfxTrack.clips.sorted(by: { $0.start < $1.start }) {
                guard let effectID = clip.soundEffectID,
                      let definition = SoundEffectLibrary.definition(for: effectID),
                      let full = sfxBuffer(for: definition)
                else { continue }

                let clipStart = MixrTimeline.seconds(fromUnits: clip.start)
                let clipEnd = MixrTimeline.seconds(fromUnits: clip.start + clip.length)
                guard timelineSeconds < clipEnd else { continue }

                if timelineSeconds > clipStart {
                    // Playhead is inside this SFX — play the remainder.
                    let offsetFrames = AVAudioFramePosition(
                        (timelineSeconds - clipStart) * full.format.sampleRate
                    )
                    if let part = slice(full, fromFrame: offsetFrames) {
                        pending.append((part, 0))
                    }
                } else {
                    pending.append((full, clipStart - timelineSeconds))
                }
            }

            if let format = pending.first?.buffer.format {
                let chain = ensureSFXChain(format: format)
                for item in pending where item.buffer.format == format {
                    chain.player.scheduleBuffer(
                        item.buffer,
                        at: AVAudioTime(hostTime: syncTicks + AVAudioTime.hostTime(forSeconds: item.delaySec))
                    )
                }
                chain.player.play()
                scheduled = true
            }
        }

        guard scheduled else {
            if engine.isRunning { engine.pause() }
            return
        }

        // ── 6. Anchor, first parameter pass, ticker ──
        anchor = (timelineSeconds, syncWall)
        isPlaying = true
        applyTickParameters(at: timelineSeconds, force: true)

        // Pre-arm the playback rate for tracks whose next clip starts later:
        // segment delays were scheduled in the player's INPUT timeline
        // (delay × rate), which assumes the clip's rate is in effect from
        // the sync point — not only once the clip is reached.
        for track in snapshot where !track.isSFXTrack {
            guard let chain = chains[track.id] else { continue }
            let underPlayhead = track.clips.contains { clip in
                !clip.isSoundEffect
                    && timelineSeconds >= MixrTimeline.seconds(fromUnits: clip.start)
                    && timelineSeconds < MixrTimeline.seconds(fromUnits: clip.start + clip.length)
            }
            if !underPlayhead,
               let next = track.clips
                   .filter({ !$0.isSoundEffect && MixrTimeline.seconds(fromUnits: $0.start) >= timelineSeconds })
                   .min(by: { $0.start < $1.start }) {
                chain.timePitch.rate = Float(max(next.playbackSpeed, 0.03125))
                if abs(next.playbackSpeed - 1.0) >= 0.001 { chain.timePitch.bypass = false }
            }
        }

        startTicker()
    }

    /// Schedules one song clip as a single dry segment (trim/offset/speed
    /// aware) on the given player lane. Returns true if any audio was queued.
    @discardableResult
    private func scheduleSongClip(
        _ clip: MixrClip,
        player: AVAudioPlayerNode,
        chain: TrackChain,
        timelineSeconds: Double,
        syncTicks: UInt64,
        sampleRate sr: Double,
        fileFrames: AVAudioFramePosition
    ) -> Bool {
        let clipStart = MixrTimeline.seconds(fromUnits: clip.start)
        let clipEnd = MixrTimeline.seconds(fromUnits: clip.start + clip.length)
        guard timelineSeconds < clipEnd else { return false }

        let speed = max(clip.playbackSpeed, 0.0001)
        let playStart = max(clipStart, timelineSeconds)
        let dur = clipEnd - playStart
        guard dur > 0.001 else { return false }

        let into = playStart - clipStart
        let srcStart = clip.sourceOffsetSeconds + into * speed
        var srcDur = dur * speed
        let startFrame = AVAudioFramePosition(srcStart * sr)
        guard startFrame < fileFrames else { return false }
        srcDur = min(srcDur, Double(fileFrames - startFrame) / sr)
        let frames = AVAudioFrameCount(max(0, srcDur * sr))
        guard frames > 0 else { return false }

        let delaySec = max(0, playStart - timelineSeconds) * speed
        let nodeTime = AVAudioTime(hostTime: syncTicks + AVAudioTime.hostTime(forSeconds: delaySec))
        player.scheduleSegment(
            chain.file,
            startingFrame: startFrame,
            frameCount: frames,
            at: nodeTime
        )
        return true
    }

    private func stopAllNodes() {
        for chain in chains.values {
            for player in chain.players { player.stop() }
        }
        sfxChain?.player.stop()
    }

    // MARK: - Live parameters (60 fps)
    // Per tick: find the clip under the playhead on each track and drive
    // volume (track × clip × transition envelope × audibility) plus the
    // effect chain from that clip's settings. Light smoothing avoids
    // zipper noise on volume moves.

    private func applyTickParameters(at t: Double, force: Bool = false) {
        let soloAware = snapshot

        // Policy ducking: the song bus dips smoothly under major SFX hits.
        var duckGain = 1.0
        if let sfxTrack = snapshot.first(where: { $0.isSFXTrack }),
           TrackLibrary.isAudible(sfxTrack, in: soloAware) {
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

        for track in snapshot where !track.isSFXTrack {
            guard let chain = chains[track.id] else { continue }
            let audible = TrackLibrary.isAudible(track, in: soloAware)
            // Fade beats and the echo are measured at each clip's TIMELINE
            // tempo (native BPM × rate) — the same model the planner, the
            // exporter, and the offline mixdown use.
            let trackBPM = track.bpm ?? Int(projectBPM.rounded())

            let songClips = track.clips.filter { !$0.isSoundEffect }
            let lanes = AutoTransitionEnvelope.playerLanes(for: songClips)
            let active = songClips.filter { clip in
                t >= MixrTimeline.seconds(fromUnits: clip.start)
                    && t < MixrTimeline.seconds(fromUnits: clip.start + clip.length)
            }

            // Per-lane gains: during a crossfade BOTH clips sound, each on
            // its own player, each with its own (equal-power) envelope.
            var laneTargets: [Float] = [0, 0]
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
                    // Clip volume eases across a split (shared with export).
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
                    laneTargets[lane] = max(laneTargets[lane], volume)
                    // Effects follow the incoming clip during an overlap.
                    if effectsClip == nil || clip.start > effectsClip!.start {
                        effectsClip = clip
                        effectsEnvelope = envelope
                    }
                }
            }

            if let clip = effectsClip, audible {
                applyEffects(
                    clip: clip, chain: chain, at: t,
                    bpm: AutoTransitionEnvelope.timelineBPM(trackBPM: trackBPM, playbackSpeed: clip.playbackSpeed),
                    envelope: effectsEnvelope, force: force
                )
            } else if audible {
                // Between clips: silent input, but let delay/reverb tails ring.
                // The flanger has no tail — release it so it never stays
                // active on the shared track chain after a clip ends.
                chain.flangerKernel?.setTargets(
                    wet: 0, feedback: 0, depthSeconds: 0,
                    baseDelaySeconds: 0.0006, lfoFrequency: 0.25, phase: 0
                )
                chain.appliedClipID = nil
            }

            if force {
                chain.smoothedVolumeA = laneTargets[0]
                chain.smoothedVolumeB = laneTargets[1]
            } else {
                chain.smoothedVolumeA += (laneTargets[0] - chain.smoothedVolumeA) * 0.45
                chain.smoothedVolumeB += (laneTargets[1] - chain.smoothedVolumeB) * 0.45
            }
            chain.playerA.volume = chain.smoothedVolumeA
            chain.playerB.volume = chain.smoothedVolumeB
        }

        if let sfxTrack = snapshot.first(where: { $0.isSFXTrack }), let sfxChain {
            let audible = TrackLibrary.isAudible(sfxTrack, in: soloAware)
            // Track volume × the sounding sound-effect clip's own volume.
            let target: Float = audible
                ? Float(sfxTrack.volume * sfxTrack.sfxClipVolume(atSeconds: t))
                : 0
            if force {
                sfxChain.smoothedVolume = target
            } else {
                sfxChain.smoothedVolume += (target - sfxChain.smoothedVolume) * 0.45
            }
            sfxChain.player.volume = sfxChain.smoothedVolume
        }
    }

    /// Drives this track chain's audio units from the clip under the
    /// playhead. Targets come from ClipEffectDSP (the shared slider→
    /// parameter mapping); smoothable values ramp toward them each tick
    /// (~55 ms time constant at 60 fps) so live slider moves and clip
    /// boundaries never click. `force` snaps instantly (playback start,
    /// seek) — a fresh schedule has no audible state to protect.
    private func applyEffects(
        clip: MixrClip,
        chain: TrackChain,
        at timelineSeconds: Double,
        bpm: Double,
        envelope: AutoTransitionEnvelope.Value,
        force: Bool
    ) {
        let t = ClipEffectDSP.targets(
            for: clip.effects,
            playbackSpeed: clip.playbackSpeed,
            bpm: bpm,
            echoBoost: envelope.echoBoost,
            transitionHighPassHz: envelope.highPassHz,
            transitionLowPassHz: envelope.lowPassHz
        )
        let coeff: Float = force ? 1.0 : ClipEffectDSP.smoothingCoefficient(dt: 1.0 / 60.0)

        // ── Pitch (AVAudioUnitTimePitch) ──
        // Pitch ramps in cents → smooth glide between slider values and
        // when flipping Up ↔ Down (signed cents).
        chain.smoothedPitch += (t.pitchCents - chain.smoothedPitch) * coeff
        if abs(t.pitchCents - chain.smoothedPitch) < 0.5 { chain.smoothedPitch = t.pitchCents }
        chain.timePitch.pitch = chain.smoothedPitch
        chain.timePitch.rate = t.playbackRate
        // Bypassing the phase vocoder changes its latency, so only
        // re-engage the bypass on force applies (start/seek) — engaging
        // it mid-stream would cause an audible timing jump.
        let pitchAtRest = t.timePitchBypass && abs(chain.smoothedPitch) < 0.5
        if !pitchAtRest {
            chain.timePitch.bypass = false
        } else if force {
            chain.timePitch.bypass = true
        }

        // ── Blur (EQ low-pass) — ramp the cutoff in the log domain ──
        let lowPass = chain.eq.bands[0]
        if chain.smoothedLowPassFreq > 0 {
            chain.smoothedLowPassFreq *= pow(t.lowPassFrequency / chain.smoothedLowPassFreq, coeff)
        } else {
            chain.smoothedLowPassFreq = t.lowPassFrequency
        }
        if abs(t.lowPassFrequency - chain.smoothedLowPassFreq) < 1 {
            chain.smoothedLowPassFreq = t.lowPassFrequency
        }
        lowPass.frequency = chain.smoothedLowPassFreq
        lowPass.bypass = t.lowPassBypass && chain.smoothedLowPassFreq >= 19_999

        // ── Transition high-pass (bass swap / build) — log-domain ramp ──
        let highPass = chain.eq.bands[1]
        chain.smoothedHighPassFreq *= pow(t.highPassFrequency / max(chain.smoothedHighPassFreq, 1), coeff)
        if abs(t.highPassFrequency - chain.smoothedHighPassFreq) < 0.5 {
            chain.smoothedHighPassFreq = t.highPassFrequency
        }
        highPass.frequency = chain.smoothedHighPassFreq
        highPass.bypass = t.highPassBypass && chain.smoothedHighPassFreq <= 20.5

        // ── Flanger (custom modulated fractional delay) ──
        // Targets go straight to the kernel — it ramps wet/feedback/depth
        // per sample itself, and the timeline-derived phase keeps the sweep
        // deterministic across seeks, restarts, and export.
        ClipEffectDSP.applyFlanger(t, kernel: chain.flangerKernel, timelineSeconds: timelineSeconds)

        // ── Echo (AVAudioUnitDelay) ──
        // Wet mix and feedback ramp; delay TIME is set only when the
        // preset/BPM changes (time jumps smear the delay line audibly).
        if chain.appliedDelayTime != t.delayTime {
            chain.delay.delayTime = t.delayTime
            chain.appliedDelayTime = t.delayTime
        }
        chain.smoothedDelayWet += (t.delayWetDryMix - chain.smoothedDelayWet) * coeff
        if abs(t.delayWetDryMix - chain.smoothedDelayWet) < 0.05 { chain.smoothedDelayWet = t.delayWetDryMix }
        chain.smoothedDelayFeedback += (t.delayFeedback - chain.smoothedDelayFeedback) * coeff
        if abs(t.delayFeedback - chain.smoothedDelayFeedback) < 0.05 { chain.smoothedDelayFeedback = t.delayFeedback }
        chain.delay.lowPassCutoff = t.delayLowPassCutoff
        chain.delay.wetDryMix = chain.smoothedDelayWet
        chain.delay.feedback = chain.smoothedDelayFeedback
        // Un-bypass the moment any wet is requested; never re-bypass
        // mid-flight (that would cut a ringing tail abruptly).
        if chain.smoothedDelayWet > 0.01 { chain.delay.bypass = false }

        // ── Reverb (AVAudioUnitReverb) ──
        if chain.appliedReverbPreset != t.reverbPreset {
            chain.reverb.loadFactoryPreset(ClipEffectDSP.factoryPreset(for: t.reverbPreset))
            chain.appliedReverbPreset = t.reverbPreset
        }
        chain.smoothedReverbWet += (t.reverbWetDryMix - chain.smoothedReverbWet) * coeff
        if abs(t.reverbWetDryMix - chain.smoothedReverbWet) < 0.05 { chain.smoothedReverbWet = t.reverbWetDryMix }
        chain.reverb.wetDryMix = chain.smoothedReverbWet
        if chain.smoothedReverbWet > 0.01 { chain.reverb.bypass = false }

        chain.appliedClipID = clip.id
    }

    // MARK: - Timer

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        // Common modes: keep fades and the playhead moving while a scroll
        // view is being dragged (tracking mode).
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard isPlaying else { return }
        syncAnchorToCurrentTime()
        applyTickParameters(at: currentTimeSeconds)
        if currentTimeSeconds >= totalDurationSeconds {
            pause()
            currentTimeSeconds = totalDurationSeconds
        }
    }

    private func syncAnchorToCurrentTime() {
        guard let a = anchor else { return }
        let elapsed = CACurrentMediaTime() - a.wall
        currentTimeSeconds = min(a.timeline + elapsed, totalDurationSeconds)
    }
}

// MARK: - Comparable clamp helper

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
