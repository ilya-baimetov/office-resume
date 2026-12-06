import AppKit

@main struct Acceptance {
    static func main() async throws {
        let args = CommandLine.arguments
        let home = URL(fileURLWithPath: args[1], isDirectory: true)
        let id = "local.office-resume.setup-fixture"
        let l = Lifecycle(home: home, payload: URL(fileURLWithPath: args[2]), id: id, folder: "fixture")
        let newer = Lifecycle(home: home, payload: URL(fileURLWithPath: args[3]), id: id, folder: "fixture")
        let fm = FileManager.default
        if args.dropFirst(4).first == "--onboarding-only" {
            let witness = newer.applications.appendingPathComponent("onboarding-request")
            try await newer.install(reviewAutomation: true)
            defer {
                for process in NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    where process.bundleURL?.path == newer.app.path { process.terminate() }
            }
            func verify(_ mode: String) async throws {
                for _ in 0..<100 {
                    if fm.fileExists(atPath: witness.path) { break }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                guard try String(contentsOf: witness, encoding: .utf8) == "\(mode) \(newer.app.path)" else {
                    throw SetupError("Unexpected launch mode or bundle path")
                }
            }
            try await verify("review")
            try fm.removeItem(at: witness)
            try await newer.install()
            try await verify("normal")
            print("Installed bundle received the selected permission review. A normal update omitted it.")
            return
        }
        let unrelated = home.appendingPathComponent("unrelated")
        try Data("unrelated".utf8).write(to: unrelated)
        try fm.createSymbolicLink(at: l.root, withDestinationURL: home)
        do { try await l.remove(); throw SetupError("Unexpected removal through link") }
        catch let error as SetupError where error.message.contains("symbolic link") {}
        try fm.removeItem(at: l.root)
        try fm.createDirectory(at: l.root, withIntermediateDirectories: false)
        try fm.copyItem(at: l.payload, to: l.legacyApp)
        try await l.remove()
        guard !fm.fileExists(atPath: l.root.path) else { throw SetupError("Legacy uninstall left data behind") }
        try fm.createDirectory(at: l.root, withIntermediateDirectories: false)
        try fm.copyItem(at: l.payload, to: l.legacyApp)
        let checkpoint = l.root.appendingPathComponent("checkpoint")
        let bytes = Data("saved session".utf8)
        try bytes.write(to: checkpoint)
        var env = ProcessInfo.processInfo.environment
        env["FIXTURE_REGISTER"] = "1"
        let exe = "Contents/MacOS/OfficeResume"
        try l.run(l.legacyApp.appendingPathComponent(exe).path, [], environment: env)
        try await newer.install()
        guard l.app.path == home.appendingPathComponent("Applications/Office Resume.app").path,
              fm.fileExists(atPath: l.app.path), !fm.fileExists(atPath: l.legacyApp.path) else {
            throw SetupError("Migration failed")
        }
        try await newer.install()
        env.removeValue(forKey: "FIXTURE_REGISTER")
        env["FIXTURE_EXPECT_REGISTERED"] = "1"
        try l.run(newer.app.appendingPathComponent(exe).path, [], environment: env)
        env.removeValue(forKey: "FIXTURE_EXPECT_REGISTERED")
        guard try Data(contentsOf: checkpoint) == bytes else { throw SetupError("Lost checkpoint") }
        do { try await l.install(); throw SetupError("Unexpected downgrade") }
        catch let error as SetupError where error.message.contains("newer version") {}
        try await newer.remove()
        guard !fm.fileExists(atPath: l.root.path), !fm.fileExists(atPath: l.app.path) else { throw SetupError("Installed files survived") }
        env.removeValue(forKey: "FIXTURE_REGISTER")
        env["FIXTURE_CHECK_LOGIN"] = "1"
        try l.run(newer.payload.appendingPathComponent(exe).path, [], environment: env)
        print("Install, registered login item, upgrade, checkpoint retention, downgrade refusal and full removal passed.")
        try await newer.install()
        env.removeValue(forKey: "FIXTURE_CHECK_LOGIN")
        env["FIXTURE_REGISTER"] = "1"
        try l.run(newer.app.appendingPathComponent(exe).path, [], environment: env)
        for p in NSRunningApplication.runningApplications(withBundleIdentifier: id) { p.terminate() }
        for _ in 0..<50 {
            if NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try fm.removeItem(at: l.app)
        try await newer.remove()
        env.removeValue(forKey: "FIXTURE_REGISTER")
        env["FIXTURE_CHECK_LOGIN"] = "1"
        try l.run(newer.payload.appendingPathComponent(exe).path, [], environment: env)
        try await newer.remove()
        guard !fm.fileExists(atPath: l.root.path), fm.fileExists(atPath: unrelated.path) else { throw SetupError("Cleanup failure") }
        print("Removal after manually deleting the app, repeated cleanup, and unrelated-file preservation passed.")
    }
}
