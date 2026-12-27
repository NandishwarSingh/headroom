import Foundation
import HeadroomCore

/// Says things on screen. macOS only lets apps signed by a paid developer
/// account post their own notifications, so banners go through AppleScript
/// and questions through the system's plain alert.
enum Notifier {
    /// The first button is the harmless one: it's also the answer when nobody
    /// is there and the alert closes itself.
    struct Question {
        var buttons: [(title: String, answer: String?)]
        var timeout: TimeInterval = 0
        static let paused = Question(buttons: [("Keep paused", nil), ("Continue", "resume"), ("Stop it", "stop")])
        static let restarted = Question(buttons: [("Not now", nil), ("Reopen everything", "restore")])
        static let restarting = Question(buttons: [("OK", nil), ("Not tonight", "postpone")], timeout: 280)
    }

    static func tell(_ title: String, _ body: String) {
        log("\(title): \(body)")
        Shell.run("/usr/bin/osascript", ["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", title, body])
    }

    static func ask(_ title: String, _ body: String, _ question: Question, then act: @escaping (String) -> Void) {
        log("\(title): \(body)")
        Thread.detachNewThread {
            func label(_ index: Int) -> CFString? { index < question.buttons.count ? question.buttons[index].title as CFString : nil }
            var pressed: CFOptionFlags = 0
            CFUserNotificationDisplayAlert(question.timeout, kCFUserNotificationNoteAlertLevel, nil, nil, nil, title as CFString, body as CFString, label(0), label(1), label(2), &pressed)
            let index = Int(pressed & 3)
            if index < question.buttons.count, let answer = question.buttons[index].answer { log("answer: \(answer)"); act(answer) }
        }
    }
}

/// launchd sends this to ~/Library/Logs/headroom.log.
func log(_ text: String) {
    var now = time(nil), parts = tm(), stamp = [CChar](repeating: 0, count: 20)
    localtime_r(&now, &parts)
    strftime(&stamp, stamp.count, "%Y-%m-%d %H:%M:%S", &parts)
    print("\(String(cString: stamp)) \(text)")
    fflush(stdout)
}
