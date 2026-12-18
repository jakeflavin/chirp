import AppKit
import SwiftUI

/// A plain-text record of what Chirp did and why, at ~/Library/Logs/Chirp/chirp.log.
/// It exists so a problem can be diagnosed afterwards. It never holds what was said, typed or
/// selected: only sizes, timings and outcomes.
///
/// Two switches in Settings › General add to it for finding a fault (Docs/PRIVACY.md, The log):
/// - **Detailed logging** adds `detail` lines to the same file: how each underline was placed, which rule
///   made each suggestion, why reading stopped, each scroll. Still no content.
/// - **Include the words being checked** writes `words` lines to a second file, chirp-words.log: the sentence
///   around each suggestion, what was read aloud, a dictation before and after clean-up. This file does hold
///   the user's text. It is deleted when the switch goes off.
enum Log {
    static let detailedKey = "log.detailed"
    static let wordsKey = "log.words"

    /// Detailed logging is on.
    static var detailed: Bool {
        get { UserDefaults.standard.bool(forKey: detailedKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: detailedKey)
            write("log", "detailed logging switched \(newValue ? "on" : "off")")
            // The words belong to detailed logging: they go off with it.
            if !newValue, words { words = false }
        }
    }

    /// The words being checked, read and dictated are recorded too. Only while detailed logging is on.
    static var words: Bool {
        get { UserDefaults.standard.bool(forKey: wordsKey) && UserDefaults.standard.bool(forKey: detailedKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: wordsKey)
            write("log", "recording the words switched \(newValue ? "on" : "off")")
            if !newValue { queue.async { removeWordsFiles() } }
        }
    }

    static let url: URL = {
        // A test copy can keep its own log (`CHIRP_LOG=<file>`), so its lines are not mixed with the real Chirp's.
        if let other = ProcessInfo.processInfo.environment["CHIRP_LOG"], !other.isEmpty { return URL(fileURLWithPath: other) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Chirp/chirp.log")
    }()

    /// The file that holds the user's own words, beside the log.
    static var wordsURL: URL { url.deletingLastPathComponent().appendingPathComponent("chirp-words.log") }

    private static let queue = DispatchQueue(label: "chirp.log")
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// The log starts a new file at this size and keeps this many older ones (chirp.1.log is the newest).
    private static let fileBytes = 1_000_000
    private static let kept = 3
    /// The words file is allowed more room: whole sentences take it.
    private static let wordsBytes = 5_000_000

    /// Adds one line to the log, from any thread. `area` says which part of Chirp it is from.
    static func write(_ area: String, _ message: String) {
        append(area, message, to: url, limit: fileBytes, kept: kept)
    }

    /// A line only written while detailed logging is on. It must hold no content, as `write`'s lines.
    /// The message is only built when it will be written.
    static func detail(_ area: String, _ message: @autoclosure () -> String) {
        guard UserDefaults.standard.bool(forKey: detailedKey) else { return }
        append(area, "· " + message(), to: url, limit: fileBytes, kept: kept)
    }

    /// A line that holds the user's own text, written to chirp-words.log only while "Include the words being
    /// checked" is on. Line breaks in the text are written as ⏎ so each entry stays on one line.
    static func words(_ area: String, _ message: @autoclosure () -> String) {
        guard words else { return }
        append(area, message().replacingOccurrences(of: "\n", with: " ⏎ "), to: wordsURL, limit: wordsBytes, kept: 1)
    }

    private static func append(_ area: String, _ message: String, to file: URL, limit: Int, kept: Int) {
        let now = Date()
        queue.async {
            let line = "\(stamp.string(from: now)) [\(area)] \(message)\n"
            // The folder is made again whenever it is missing: a cleaner that empties ~/Library/Logs while Chirp
            // runs once stopped every line after it from being written.
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size > limit { rotate(file, kept: kept) }
            if let handle = try? FileHandle(forWritingTo: file) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: file)
                // Only this user reads it.
                chmod(file.path, 0o600)
            }
        }
    }

    /// chirp.log becomes chirp.1.log, chirp.1.log becomes chirp.2.log, and the oldest goes.
    private static func rotate(_ file: URL, kept: Int) {
        let name = file.deletingPathExtension().lastPathComponent
        let folder = file.deletingLastPathComponent()
        func older(_ n: Int) -> URL { folder.appendingPathComponent("\(name).\(n).log") }
        try? FileManager.default.removeItem(at: older(kept))
        for n in stride(from: kept - 1, through: 1, by: -1) { try? FileManager.default.moveItem(at: older(n), to: older(n + 1)) }
        try? FileManager.default.moveItem(at: file, to: older(1))
    }

    private static func removeWordsFiles() {
        let folder = wordsURL.deletingLastPathComponent()
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent.hasPrefix("chirp-words") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The sentence around a range of `text`, for a `words` line: back to the last sentence end or line
    /// break and on to the next, at most 600 characters.
    static func sentence(around range: NSRange, in text: String) -> String {
        let ns = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= ns.length else { return "" }
        let ends = CharacterSet(charactersIn: ".!?\n")
        var start = range.location
        while start > 0, range.location - start < 300 {
            let c = ns.substring(with: NSRange(location: start - 1, length: 1))
            if c.rangeOfCharacter(from: ends) != nil { break }
            start -= 1
        }
        var end = NSMaxRange(range)
        while end < ns.length, end - NSMaxRange(range) < 300 {
            let c = ns.substring(with: NSRange(location: end, length: 1))
            end += 1
            if c.rangeOfCharacter(from: ends) != nil { break }
        }
        return ns.substring(with: NSRange(location: start, length: end - start)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A short message shown on top of whatever app is in front, for things that happen outside
/// Chirp's window (a shortcut that had nothing to work on, a missing permission).
@MainActor
enum Toast {
    private static let panel = FloatingPanel()
    /// Counts toasts, so an older one's timer does not hide a newer one.
    private static var current = 0
    /// The most recent message (for automated runs).
    private(set) static var lastMessage = ""

    /// Shows `message` for a few seconds: in the perch when there is one, otherwise in a floating panel.
    static func show(_ message: String, seconds: Double = 4) {
        // The message can name an item the user saved, so only its length is logged.
        Log.write("notice", "shown: \(message.count) characters")
        lastMessage = message
        if let perch = PerchController.shared {
            perch.say(message, seconds: seconds)
            return
        }
        current += 1
        let mine = current
        panel.show(ToastView(message: message), size: NSSize(width: 420, height: 64), corner: .bottomCenter)
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if mine == current { panel.hide() }
        }
    }
}

/// How a toast looks when there is no perch to say it.
private struct ToastView: View {
    let message: String

    var body: some View {
        HStack(spacing: 10) {
            Bird(mood: .idle, size: 34)
            Text(message).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.ink)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(width: 420, height: 64)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.ink.opacity(0.1)))
        .accessibilityElement(children: .combine)
    }
}

/// Tells macOS that Chirp is doing something the user is waiting for. Without this, an app whose
/// window is hidden (Chirp's normal state while dictating into another app) is slowed down to save
/// power, and transcription takes many times longer.
@MainActor
final class FullSpeed {
    private var token: NSObjectProtocol?

    /// Starts telling macOS the user is waiting. Does nothing if already begun.
    func begin(_ reason: String) {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: reason)
    }

    /// Stops telling macOS the user is waiting.
    func end() {
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
    }
}
