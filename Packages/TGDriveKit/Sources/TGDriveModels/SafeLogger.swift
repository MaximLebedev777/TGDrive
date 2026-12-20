import Foundation
import os

/// Safe structured logger that strips sensitive material (API hashes, auth codes,
/// passwords, phone numbers, long hex secrets) before forwarding to OSLog.
public enum TGLog {
    private static let subsystem = "com.tgdrive.ios"

    private static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    public static func info(_ category: String, _ message: String) {
        let sanitized = redact(message)
        logger(category: category).info("\(sanitized, privacy: .public)")
    }

    public static func warning(_ category: String, _ message: String) {
        let sanitized = redact(message)
        logger(category: category).warning("\(sanitized, privacy: .public)")
    }

    public static func error(_ category: String, _ message: String) {
        let sanitized = redact(message)
        logger(category: category).error("\(sanitized, privacy: .public)")
    }

    public static func debug(_ category: String, _ message: String) {
        let sanitized = redact(message)
        logger(category: category).debug("\(sanitized, privacy: .public)")
    }

    /// Redacts sensitive key-value patterns and 32+ char hex tokens (API hash, secrets, keys).
    public static func redact(_ input: String) -> String {
        var output = input
        // Redact explicit sensitive JSON/log fields
        let sensitiveKeys = [
            "api_hash", "apiHash", "password", "code", "secret",
            "phone_number", "phoneNumber", "encryption_key", "databaseEncryptionKey"
        ]
        for key in sensitiveKeys {
            let pattern = "(?i)\"?\(key)\"?\\s*[:=]\\s*\"?[^\\s,\"}\\]\\n]+\"?"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(
                    in: output,
                    range: range,
                    withTemplate: "\(key)=[REDACTED]"
                )
            }
        }
        // Redact standalone 32-char hex tokens (Telegram API hash / MTProto secrets)
        if let hexRegex = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{32,64}\\b") {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = hexRegex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "[HEX_REDACTED]"
            )
        }
        return output
    }
}
