import AppKit
import ServiceManagement

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@main struct Fixture {
    @MainActor static func main() throws {
        let env = ProcessInfo.processInfo.environment
        if env["OFFICE_RESUME_REMOVE_LOGIN_ITEM"] == "1" {
            try OpenAtLogin.removeRegistration()
        } else if env["FIXTURE_REGISTER"] == "1" {
            try SMAppService.mainApp.register()
            guard OpenAtLogin.state == .on || OpenAtLogin.state == .needsApproval else { throw Failure("Registration failed") }
        } else if env["FIXTURE_EXPECT_REGISTERED"] == "1" {
            guard OpenAtLogin.state == .on || OpenAtLogin.state == .needsApproval else { throw Failure("Update lost login registration") }
        } else if env["FIXTURE_CHECK_LOGIN"] == "1" {
            guard OpenAtLogin.state == .off else { throw Failure("Registration survived uninstall") }
        } else {
            let bundle = Bundle.main.bundleURL
            let witness = bundle.deletingLastPathComponent().appendingPathComponent("onboarding-request")
            let mode = env["OFFICE_RESUME_REVIEW_AUTOMATION"] == "1" ? "review" : "normal"
            try Data("\(mode) \(bundle.path)".utf8).write(to: witness, options: .atomic)
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }
}
