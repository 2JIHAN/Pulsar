import Foundation
import AVFoundation

// Offline audio and live-quality checks: real Opus/AAC encode+decode, wire bounds, mailbox, playout bounds,
// negotiation and revisions. No capture, no output device, no network.
func tonePCM(frames: Int, start: Int, amplitude: Float = 0.05) -> AVAudioPCMBuffer {
    let b = AVAudioPCMBuffer(pcmFormat: AudioCodec.pcm, frameCapacity: AVAudioFrameCount(frames))!
    b.frameLength = AVAudioFrameCount(frames)
    for c in 0..<2 { for n in 0..<frames { b.floatChannelData![c][n] = amplitude * Float(sin(2 * Double.pi * 440 * Double(start + n) / 48000)) } }
    return b
}
func audioTests() throws {
    precondition(AudioCodec.supported.contains(.opus) && AudioCodec.supported.contains(.aac), "FAIL native Opus/AAC unavailable: \(AudioCodec.supported)")
    for codec in AudioCodec.supported {
        let enc = try AudioEncoder(codec: codec)
        var packets = [(payload: Data, timestamp: UInt64)](), fed = 0
        // Odd block size, like ScreenCaptureKit delivers, to exercise the FIFO.
        while fed < 48000 { packets += enc.encode(tonePCM(frames: 700, start: fed)); fed += 700 }
        let config = AudioConfig(epoch: 1, codec: codec, magicCookie: enc.magicCookie)
        let wireConfig = try require2(AudioConfig.decodeWire(config.wireMessage()), "config roundtrip")
        precondition(wireConfig == config && config.wireMessage().count <= AudioConfig.maxWireBytes && !config.magicCookie.isEmpty, "FAIL \(codec) config/cookie")
        let dec = try AudioDecoder(config: wireConfig)
        var decoded = 0, energy = 0.0, seq: UInt32 = 0
        for p in packets {
            seq += 1
            let wire = AudioPacket(epoch: 1, sequence: seq, timestamp: p.timestamp, payload: p.payload).wireMessage()
            let back = try require2(AudioPacket.decodeWire(wire), "packet roundtrip")
            guard let pcm = dec.decode(back.payload) else { continue }
            decoded += Int(pcm.frameLength)
            for n in 0..<Int(pcm.frameLength) { energy += Double(pcm.floatChannelData![0][n] * pcm.floatChannelData![0][n]) }
        }
        let rms = decoded > 0 ? sqrt(energy / Double(decoded)) : 0
        precondition(packets.count >= 40 && decoded >= 40000 && rms > 0.01, "FAIL \(codec) roundtrip packets=\(packets.count) decoded=\(decoded) rms=\(rms)")
        precondition(packets.allSatisfy { !$0.payload.isEmpty && $0.payload.count <= AudioPacket.maxPayload })
        print("PASS \(codec) 128 kbps roundtrip: \(packets.count) packets, \(decoded) frames, rms \(String(format: "%.4f", rms)), cookie \(config.magicCookie.count) B")
    }
    // Config bounds and malformed input.
    let good = AudioConfig(epoch: 3, codec: .opus, magicCookie: Data(repeating: 1, count: 28))
    var badCodec = good; badCodec.codec = "vorbis"
    var badRate = good; badRate.sampleRate = 44100
    var badChannels = good; badChannels.channels = 1
    var badFrames = good; badFrames.framesPerPacket = 1024
    var bigCookie = good; bigCookie.magicCookie = Data(count: AudioConfig.maxCookieBytes + 1)
    for (i, c) in [badCodec, badRate, badChannels, badFrames, bigCookie].enumerated() { precondition(AudioConfig.decodeWire(c.wireMessage()) == nil, "bad config \(i)") }
    precondition(AudioConfig.decodeWire(Data([15])) == nil && AudioConfig.decodeWire(Data([16]) + good.wireMessage().dropFirst()) == nil
        && AudioConfig.decodeWire(Data([15]) + Data("{".utf8)) == nil && AudioConfig.decodeWire(Data([15]) + Data(repeating: 32, count: 8200)) == nil)
    precondition((try? AudioDecoder(config: badCodec)) == nil)
    // Packet bounds.
    let pkt = AudioPacket(epoch: 0xA1B2C3D4, sequence: 7, timestamp: 0x0102030405060708, payload: Data([9, 8, 7]))
    precondition(AudioPacket.decodeWire(pkt.wireMessage()) == pkt && pkt.wireMessage().count == AudioPacket.headerBytes + 3)
    var empty = pkt; empty.payload = Data()
    var huge = pkt; huge.payload = Data(count: AudioPacket.maxPayload + 1)
    var maxed = pkt; maxed.payload = Data(count: AudioPacket.maxPayload)
    precondition(AudioPacket.decodeWire(empty.wireMessage()) == nil && AudioPacket.decodeWire(huge.wireMessage()) == nil && AudioPacket.decodeWire(maxed.wireMessage()) == maxed
        && AudioPacket.decodeWire(Data([16, 0, 0])) == nil && AudioPacket.decodeWire(Data([15]) + pkt.wireMessage().dropFirst()) == nil)
    let dec = try AudioDecoder(config: AudioConfig(epoch: 1, codec: .opus, magicCookie: try AudioEncoder(codec: .opus).magicCookie))
    precondition(dec.decode(Data()) == nil && dec.decode(Data(count: AudioPacket.maxPayload + 1)) == nil)
    _ = dec.decode(Data(repeating: 0xFF, count: 50)) // garbage must not crash; result may be nil or noise
    print("PASS audio config/packet roundtrip, bounds, unknown codec, wrong rate/channels/frames, oversized cookie and payload rejected")
    // Epoch and sequence gate.
    var gate = AudioReceiveGate()
    precondition(!gate.accept(pkt))
    precondition(gate.accept(good) && !gate.accept(good))
    precondition(gate.accept(AudioPacket(epoch: 3, sequence: 1, timestamp: 0, payload: Data([1]))))
    precondition(!gate.accept(AudioPacket(epoch: 3, sequence: 1, timestamp: 0, payload: Data([1]))))
    precondition(gate.accept(AudioPacket(epoch: 3, sequence: 5, timestamp: 0, payload: Data([1]))) && !gate.accept(AudioPacket(epoch: 3, sequence: 4, timestamp: 0, payload: Data([1]))))
    precondition(!gate.accept(AudioPacket(epoch: 2, sequence: 9, timestamp: 0, payload: Data([1]))))
    var older = good; older.epoch = 2
    precondition(!gate.accept(older) && !gate.accept(badCodec))
    var newer = good; newer.epoch = 4
    precondition(gate.accept(newer) && !gate.accept(AudioPacket(epoch: 3, sequence: 2, timestamp: 0, payload: Data([1])))
        && gate.accept(AudioPacket(epoch: 4, sequence: 1, timestamp: 0, payload: Data([1]))))
    print("PASS audio gate: no packet before config, stale epochs and repeated sequences ignored, newer epoch resets")
    // Sender mailbox: one in flight plus one latest.
    var box = AudioSendMailbox()
    precondition(box.offer(Data([1])) == Data([1]) && box.offer(Data([2])) == nil && box.offer(Data([3])) == nil && box.replaced == 1)
    precondition(box.completed() == Data([3]) && box.inFlight && box.completed() == nil && !box.inFlight && box.offer(Data([4])) == Data([4]))
    print("PASS audio mailbox: 1 in flight + 1 latest, older pending replaced, idle after drain")
    // Capture -> main hand-off: 1000 offers schedule one drain and keep only the newest.
    var hand = AudioMainHandoff(), drains = 0
    for i in 0..<1000 { if hand.offer(Data([UInt8(i % 256)])) { drains += 1 } }
    precondition(drains == 1 && hand.replaced == 999 && hand.take() == Data([UInt8(999 % 256)]) && hand.take() == nil && !hand.scheduled)
    precondition(hand.offer(Data([1])) && !hand.offer(Data([2])))
    hand.clear(); precondition(hand.take() == nil)
    // Real HostAudioCapture with main blocked (this test holds it): one config first, then exactly one latest packet.
    let cap = try HostAudioCapture(codec: .opus, epoch: 9)
    var seen = [String]()
    cap.onConfig = { seen.append("config\($0.epoch)") }
    cap.onPacket = { seen.append("packet\(AudioPacket.decodeWire($0)!.sequence)") }
    for i in 0..<1000 { cap.deliver(Data([1]), timestamp: UInt64(i) * 960) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(seen == ["config9", "packet1000"], "FAIL capture hand-off \(seen)")
    cap.deliver(Data([1]), timestamp: 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(seen == ["config9", "packet1000", "packet1001"], "FAIL capture hand-off rearm \(seen)")
    cap.deliver(Data([1]), timestamp: 0); cap.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(seen.count == 3, "FAIL capture delivered after stop \(seen)")
    print("PASS audio capture hand-off: 1000 packets -> 1 main drain with the latest, config first, rearms, nothing after stop")
    // Player inbox: never above its cap, even for configs only; the newest config survives.
    var inbox = AudioInbox()
    for i in 0..<1000 { _ = inbox.push(.config(AudioConfig(epoch: UInt32(i), codec: .opus, magicCookie: Data()))); precondition(inbox.items.count <= AudioInbox.maxItems) }
    guard case .config(let lastConfig) = inbox.items.last! else { preconditionFailure() }
    precondition(lastConfig.epoch == 999 && inbox.drops == 1000 - AudioInbox.maxItems)
    var mixed = AudioInbox()
    precondition(mixed.push(.config(good)))
    for i in 0..<1000 {
        precondition(!mixed.push(i % 100 == 0 ? .config(newer) : .packet(AudioPacket(epoch: 4, sequence: UInt32(i), timestamp: 0, payload: Data([1])))))
        precondition(mixed.items.count <= AudioInbox.maxItems)
    }
    let kept = mixed.takeAll()
    precondition(kept.count == AudioInbox.maxItems && mixed.items.isEmpty && kept.contains { if case .config = $0 { return true }; return false })
    guard case .packet(let lastPacket) = kept.last! else { preconditionFailure() }
    precondition(lastPacket.sequence == 999)
    print("PASS audio player inbox: <= \(AudioInbox.maxItems) items for 1000 configs or mixed frames, oldest dropped first, newest config and packets kept")
    // Engine build timing: startup failure retries, a late route change still runs once, nothing after stop.
    let ms: UInt64 = 1_000_000
    var life = AudioEngineSchedule()
    precondition(life.request(now: 0) == .build) // first attempt (say it fails)
    precondition(life.request(now: 20 * ms) == .delayed(ns: 480 * ms)) // next packet retries after the gap
    precondition(life.request(now: 40 * ms) == .none && life.request(now: 60 * ms) == .none) // coalesced
    precondition(life.fire(now: 500 * ms) && !life.fire(now: 501 * ms)) // the retry runs once
    precondition(life.request(now: 700 * ms) == .delayed(ns: 300 * ms)) // route change 200 ms after a build is not lost
    precondition(life.fire(now: 1000 * ms) && life.request(now: 1600 * ms) == .build)
    precondition(life.request(now: 1700 * ms) == .delayed(ns: 400 * ms))
    life.stop()
    precondition(!life.fire(now: 2100 * ms) && life.request(now: 9000 * ms) == .none)
    // A stopped player never builds an engine (no output device is touched).
    let stoppedPlayer = AudioPlayer()
    stoppedPlayer.stop()
    stoppedPlayer.configure(good)
    for i in 1...20 { stoppedPlayer.receive(AudioPacket(epoch: 3, sequence: UInt32(i), timestamp: 0, payload: Data([1]))) }
    let st = stoppedPlayer.stats()
    precondition(!st.running && st.builds == 0 && st.buffers == 0 && st.inboxDrops <= 21 - AudioInbox.maxItems, "FAIL stopped player \(st)")
    print("PASS audio engine schedule: failed start retried after 500 ms, requests coalesce, late route change runs once, stopped never restarts")
    // Playout bounds: prefill, cap, flush and stale completions.
    var play = AudioPlayout()
    precondition(play.admit(960) == (false, false) && play.admit(960) == (false, true))
    for _ in 0..<4 { _ = play.admit(960) }
    precondition(play.scheduled == 5760)
    let g = play.generation
    let over = play.admit(960)
    precondition(over.flush && !over.start && play.scheduled == 960 && play.flushes == 1)
    play.consumed(960, generation: g); precondition(play.scheduled == 960)
    play.consumed(960, generation: play.generation); precondition(play.scheduled == 0)
    var bounded = AudioPlayout()
    for _ in 0..<1000 { _ = bounded.admit(1024); precondition(bounded.scheduled <= AudioPlayout.maxFrames) }
    print("PASS audio playout: 40 ms prefill, never above 120 ms scheduled, flush drops old audio, stale completions ignored")
    try liveQualityTests()
}
func liveQualityTests() throws {
    // Legacy JSON in both directions keeps working and decodes to "no audio, not live".
    let legacyReq = try require2(QualityRequest.decodeWire(Data([5]) + Data(#"{"codec":"auto","chroma":"420","bitrate":0,"maxResolution":"1080p","fps":30,"hevcDecode":true}"#.utf8)), "legacy request")
    precondition(legacyReq.audio == nil && legacyReq.live == nil && legacyReq.revision == nil && AudioCodec.choose(legacyReq.audio) == nil)
    let legacyEff = try require2(EffectiveQuality.decodeWire(Data([6]) + Data(#"{"codec":"h264","chroma":"420","bitrateMbps":8,"maxResolution":"1080p","fps":30,"ack":true}"#.utf8)), "legacy effective")
    precondition(legacyEff.audio == nil && !legacyEff.live && legacyEff.revision == nil && legacyEff.ack)
    // Unknown codec names are skipped, not rejected; a host only picks what it can encode.
    let future = try require2(QualityRequest.decodeWire(Data([5]) + Data(#"{"codec":"auto","chroma":"420","bitrate":0,"maxResolution":"1080p","fps":30,"hevcDecode":true,"audio":["lyra","aac","opus"],"live":true,"revision":2}"#.utf8)), "future codecs")
    precondition(AudioCodec.known(future.audio) == [.aac, .opus] && AudioCodec.choose(future.audio) == .aac && AudioCodec.choose(future.audio, host: [.opus]) == .opus && AudioCodec.choose(["lyra"]) == nil)
    precondition(QualityRequest.decodeWire(Data([5]) + Data(#"{"codec":"auto","chroma":"420","bitrate":0,"maxResolution":"1080p","fps":30,"hevcDecode":true,"audio":[""]}"#.utf8)) == nil)
    let unknownEff = try require2(EffectiveQuality.decodeWire(Data([6]) + Data(#"{"codec":"h264","chroma":"420","bitrateMbps":8,"maxResolution":"1080p","fps":30,"audio":"lyra","live":true,"revision":3}"#.utf8)), "unknown audio answer")
    precondition(AudioCodec(rawValue: unknownEff.audio!) == nil && unknownEff.live && unknownEff.revision == 3)
    // New fields round trip within the old size limits.
    let screens = (0..<4).map { ClientScreen(id: $0, isMain: $0 == 0, x: Double($0) * 3000, y: 0, width: 3008, height: 1692, pixelWidth: 6016, pixelHeight: 3384, scale: 2, show: "virtual") }
    let req = StreamQualityPreferences().request(hevcDecode: true, virtualDisplay: VirtualDisplayRequest(enabled: false, width: 3024, height: 1890, scale: 2), screens: screens, dockGesture: "25A354")
    precondition(req.live == true && req.revision == 0 && AudioCodec.known(req.audio) == AudioCodec.supported && req.wireMessage().count <= QualityRequest.maxWireBytes && QualityRequest.decodeWire(req.wireMessage()) == req)
    var eff = EffectiveQuality(codec: .hevc, chroma: .yuv444, bitrateMbps: 50, maxResolution: .native, fps: .fps60, virtualDisplay: true, timing: true, cursor: true, dockGesture: true, ack: true)
    eff.priority = .quality; eff.audio = "opus"; eff.live = true; eff.revision = .max
    precondition(eff.wireMessage().count <= EffectiveQuality.maxWireBytes && EffectiveQuality.decodeWire(eff.wireMessage()) == eff)
    // Live classification.
    var p = StreamQualityPreferences()
    precondition(QualityRequest.liveChange(from: req, to: req.withLiveSettings(p)) == .none && req.withLiveSettings(p).revision == 1)
    p.bitrate = .mbps20; precondition(QualityRequest.liveChange(from: req, to: req.withLiveSettings(p)) == .bitrate)
    p = StreamQualityPreferences(); p.adaptiveBitrate = false; precondition(QualityRequest.liveChange(from: req, to: req.withLiveSettings(p)) == .bitrate)
    for change in [{ (q: inout StreamQualityPreferences) in q.fps = .fps60 }, { $0.codec = .hevc }, { $0.maxResolution = .native }, { $0.priority = .quality }, { $0.chroma = .yuv444; $0.codec = .hevc }] {
        var q = StreamQualityPreferences(); change(&q)
        precondition(QualityRequest.liveChange(from: req, to: req.withLiveSettings(q)) == .restart)
    }
    var p2 = StreamQualityPreferences(); p2.codec = .h264; p2.chroma = .yuv444
    precondition(req.withLiveSettings(p2).chroma == .yuv420)
    var topo = req; topo.virtualDisplay?.enabled = true; precondition(QualityRequest.liveChange(from: req, to: topo) == .reconnect)
    var fewer = req; fewer.screens = Array(screens.prefix(1)); precondition(QualityRequest.liveChange(from: req, to: fewer) == .reconnect)
    var noAudio = req; noAudio.audio = nil; precondition(QualityRequest.liveChange(from: req, to: noAudio) == .reconnect)
    // Revisions: only strictly newer requests apply.
    precondition(QualityRequest.isNewer(1, than: 0) && QualityRequest.isNewer(1, than: nil) && !QualityRequest.isNewer(1, than: 1) && !QualityRequest.isNewer(0, than: 2) && !QualityRequest.isNewer(nil, than: nil))
    // A live retune keeps the ACK ledger: counters continue and earlier frames still acknowledge.
    var w = VideoSendWindow(fps: 30, streams: 1, bitrateBps: 8_000_000, now: 1_000)
    for i in 0..<3 { w.register(1000, now: 1_000 + UInt64(i)) }
    precondition(w.acknowledge(1, now: 5_000_000))
    w.fps = 60; w.streams = 2; w.bitrateBps = 20_000_000; w.burstMultiplier = 2.5
    precondition(w.sent == 3 && w.acked == 1 && w.outstandingFrames == 2 && w.acknowledge(3, now: 6_000_000) && !w.acknowledge(4, now: 7_000_000))
    print("PASS live quality: legacy JSON defaults, unknown audio names skipped, size limits, bitrate/restart/reconnect classification, strict revisions, ACK ledger continuity across retune")
}

// Opt-in, quiet probes for a person to run on a real Mac. Neither touches the microphone.
// --audio-capture-probe [seconds]: captures system sound (needs Screen Recording), encodes and decodes it, prints
// packet count and decoded RMS. Nothing is played.
func audioCaptureProbe(seconds: Double) {
    guard let codec = AudioCodec.supported.first, let capture = try? HostAudioCapture(codec: codec, epoch: 1) else { print("FAIL audio capture probe: no codec"); exit(1) }
    var decoder: AudioDecoder?, packets = 0, frames = 0, energy = 0.0
    capture.onConfig = { c in decoder = try? AudioDecoder(config: c); print("config \(c.codec) cookie \(c.magicCookie.count) B") }
    capture.onPacket = { wire in
        guard let p = AudioPacket.decodeWire(wire), let pcm = decoder?.decode(p.payload) else { return }
        packets += 1; frames += Int(pcm.frameLength)
        for n in 0..<Int(pcm.frameLength) { energy += Double(pcm.floatChannelData![0][n] * pcm.floatChannelData![0][n]) }
    }
    capture.onError = { print("capture error: \($0)") }
    Task { @MainActor in
        do { try await capture.start() } catch { print("FAIL audio capture probe start: \(error)"); exit(1) }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        capture.stop()
        let ok = packets > 0 && frames > 0
        print("\(ok ? "PASS" : "FAIL") audio capture probe \(codec): packets=\(packets) frames=\(frames) rms=\(frames > 0 ? sqrt(energy / Double(frames)) : 0) (rms 0 means silence was playing)")
        exit(ok ? 0 : 1)
    }
    dispatchMain()
}
// --audio-playback-probe [seconds]: a quiet 440 Hz tone (about -34 dBFS) through encode -> wire -> AudioPlayer on the
// default output, paced in real time. Prints player stats. Run it with the volume low.
func audioPlaybackProbe(seconds: Double) {
    guard let codec = AudioCodec.supported.first, let enc = try? AudioEncoder(codec: codec) else { print("FAIL audio playback probe: no codec"); exit(1) }
    let player = AudioPlayer()
    var fed = 0, seq: UInt32 = 0, configured = false
    let total = Int(seconds * 48000)
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now(), repeating: .milliseconds(10))
    timer.setEventHandler {
        guard fed < total else {
            timer.cancel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let s = player.stats()
                // Pass only when the output engine ran and actually consumed decoded sound, not merely scheduled it.
                let ok = s.running && s.buffers > 0 && s.decodeFailures == 0 && s.playedFrames > 0
                print("\(ok ? "PASS" : "FAIL") audio playback probe \(codec): buffers=\(s.buffers) playedFrames=\(s.playedFrames) flushes=\(s.flushes) decodeFailures=\(s.decodeFailures) rebuilds=\(s.rebuilds) inboxDrops=\(s.inboxDrops) running=\(s.running)")
                player.stop(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(ok ? 0 : 1) }
            }
            return
        }
        for p in enc.encode(tonePCM(frames: 480, start: fed, amplitude: 0.02)) {
            if !configured { configured = true; player.configure(AudioConfig(epoch: 1, codec: codec, magicCookie: enc.magicCookie)) }
            seq += 1
            if let a = AudioPacket.decodeWire(AudioPacket(epoch: 1, sequence: seq, timestamp: p.timestamp, payload: p.payload).wireMessage()) { player.receive(a) }
        }
        fed += 480
    }
    timer.resume()
    dispatchMain()
}
