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
} else if CommandLine.arguments.contains("--self-test") {
    runSelfTests()
} else {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.run()
}
