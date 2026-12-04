import AppKit
if CommandLine.arguments.contains("--performance-test") {
    do {
        performanceParserTests()
        videoFlowTests()
        try performanceRenderingTests()
        try videoTests()
        try latencyTests()
        qualityTests()
        print("PASS performance regression suite (no display creation or input posting)")
        let transport = TLSTest(secret: Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        transport.start(); dispatchMain()
    } catch { print("FAIL performance regression suite: \(error)"); exit(1) }
} else if CommandLine.arguments.contains("--audio-test") {
    do { try audioTests(); print("PASS offline audio and live quality suite (no capture, playback or network)"); exit(0) }
    catch { print("FAIL audio suite: \(error)"); exit(1) }
} else if let i = CommandLine.arguments.firstIndex(where: { $0 == "--audio-capture-probe" || $0 == "--audio-playback-probe" }) {
    let seconds = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Double.init).map { min(30, max(1, $0)) } ?? 3
    if CommandLine.arguments[i] == "--audio-capture-probe" { audioCaptureProbe(seconds: seconds) } else { audioPlaybackProbe(seconds: seconds) }
} else if CommandLine.arguments.contains("--self-test") {
    runSelfTests()
} else {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.run()
}
