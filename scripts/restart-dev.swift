import AppKit
import Darwin

func fail(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("Pass the Termish Dev bundle path.") }
let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let identifier = "com.agentdouble.termish.dev"
guard let bundle = Bundle(url: url), bundle.bundleIdentifier == identifier,
      let executable = bundle.executableURL?.resolvingSymlinksInPath() else {
    fail("Only a Termish Dev bundle can be restarted by this script.")
}

let old = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
for app in old where !app.isTerminated {
    if kill(app.processIdentifier, SIGTERM) != 0 && errno != ESRCH {
        fail("Could not stop Termish Dev (PID \(app.processIdentifier)).")
    }
}
let quitDeadline = Date().addingTimeInterval(10)
while old.contains(where: { !$0.isTerminated }) {
    guard Date() < quitDeadline else { fail("Termish Dev did not stop.") }
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}

let config = NSWorkspace.OpenConfiguration()
// Log capture disables colors in build tools; do not pass that setting to the GUI shell.
config.environment = ProcessInfo.processInfo.environment.filter { $0.key != "NO_COLOR" }
var launched: NSRunningApplication?
var failure: Error?
NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
    DispatchQueue.main.async {
        launched = app
        failure = error
    }
}

let launchDeadline = Date().addingTimeInterval(10)
while launched == nil && failure == nil && Date() < launchDeadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
if let failure { fail(failure.localizedDescription) }
guard let launched, !launched.isTerminated,
      launched.executableURL?.resolvingSymlinksInPath() == executable,
      NSRunningApplication.runningApplications(withBundleIdentifier: identifier).count == 1 else {
    fail("Could not verify the new Termish Dev instance.")
}
print("Termish Dev (PID \(launched.processIdentifier)) — \(url.path)")
