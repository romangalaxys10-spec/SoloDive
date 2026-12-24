import AppKit

// Production entry. Not used by fixture or AgentTest builds.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
