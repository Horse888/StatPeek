import AppKit

@main
enum StatPeekApp {
    @MainActor static func main() {
        if let result = CacheCare.command(Array(CommandLine.arguments.dropFirst())) { exit(result) }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let cacheCare = CacheCareSchedule()
    private var controller: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = StatusBarController(cacheCare: cacheCare)
        cacheCare.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        cacheCare.shouldTerminate()
    }
}
