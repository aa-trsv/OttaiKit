import Foundation
import os

enum ConstantsLog {
    static let subSystem = "ru.artpancreas.OttaiKit"
    static let categoryCGMOttai = "CGMOttai"
    static let categoryBlueToothTransmitter = "BluetoothTransmitter"
}

/// The most recent driver messages, kept in memory so the settings screen can show them
/// on the phone without a Mac. Debug-level messages are left out to keep the buffer readable.
public enum OttaiDiagnosticLog {
    private static let capacity = 500
    private static let lock = NSLock()
    private static var lines: [String] = []

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Oldest first.
    public static func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    public static func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    static func record(category: String, format: String, args: [CVarArg], date: Date = Date()) {
        let line = "\(timeFormatter.string(from: date)) [\(category)] \(render(format, args))"
        lock.lock()
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
        lock.unlock()
    }

    /// Fills an os_log format string by hand. `String(format:)` is avoided on purpose: it
    /// crashes when a specifier and its argument disagree, and this is only a diagnostic view.
    static func render(_ format: String, _ args: [CVarArg]) -> String {
        let conversions = Set("@dDiuUxXoOfFeEgGaAcCsSp")
        let chars = Array(format)
        var out = ""
        var argIndex = 0
        var i = 0
        while i < chars.count {
            guard chars[i] == "%" else {
                out.append(chars[i])
                i += 1
                continue
            }
            i += 1
            guard i < chars.count else {
                out.append("%")
                break
            }
            if chars[i] == "%" {
                out.append("%")
                i += 1
                continue
            }
            if chars[i] == "{" {
                while i < chars.count, chars[i] != "}" { i += 1 }
                i += 1
            }
            // flags, width, precision and length modifiers
            while i < chars.count, !conversions.contains(chars[i]) { i += 1 }
            i += 1
            out += argIndex < args.count ? String(describing: args[argIndex]) : "?"
            argIndex += 1
        }
        return out
    }
}

/// Drop-in replacement for xDrip's trace(): logs to os_log and mirrors the message into
/// `OttaiDiagnosticLog`. xDrip additionally writes an on-device trace file and a
/// troubleshooting store; neither exists in iAPS.
func trace(_ message: StaticString, log: OSLog, category: String, type: OSLogType, _ args: CVarArg...) {
    if type != .debug {
        OttaiDiagnosticLog.record(category: category, format: message.description, args: args)
    }
    switch args.count {
    case 0:
        os_log(message, log: log, type: type)
    case 1:
        os_log(message, log: log, type: type, args[0])
    case 2:
        os_log(message, log: log, type: type, args[0], args[1])
    case 3:
        os_log(message, log: log, type: type, args[0], args[1], args[2])
    case 4:
        os_log(message, log: log, type: type, args[0], args[1], args[2], args[3])
    case 5:
        os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4])
    default:
        os_log("%{public}@", log: log, type: type, String(describing: args))
    }
}
