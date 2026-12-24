import AppKit
import Foundation

// LANE-SET staged test entry. Never NSApp.run. Never orderFront a production
// island. AGENT_TEST_DIR is an isolated temp dir so saveConfig cannot touch home.
@main
struct SetTestMain {
    static func main() {
        let iso = "/tmp/set-build/agent-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: iso, withIntermediateDirectories: true)
        setenv("AGENT_TEST_DIR", iso, 1)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Do not assign a production AppDelegate. SettingsWindowController is
        // exercised directly. No island, no hotkeys, no Agent!, no speech, no menu.
        let code = runSetLaneTests()
        exit(code)
    }
}
