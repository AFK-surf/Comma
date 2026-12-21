import Foundation

/// Evaluates AX text readback after a background typing attempt so partial text is never resent.
public enum BackgroundPartialLanding {
    public enum Outcome: Equatable, Sendable {
        /// All wanted text landed in the field.
        case complete
        /// Nothing landed at all (`after == before`).
        case unchanged
        /// A strict prefix of `wanted` landed; only `suffix` remains.
        case sendSuffix(String)
        /// Partial or corrupted text landed (not a strict prefix); do not resend.
        case corrupted(inserted: String)
    }

    public static func evaluate(before: String, after: String, wanted: String) -> Outcome {
        if wanted.isEmpty { return .complete }
        if after == before { return .unchanged }

        let normWanted = normalized(wanted)
        let inserted: String
        if !before.isEmpty, after.hasPrefix(before) {
            inserted = String(after.dropFirst(before.count))
        } else if before.isEmpty {
            inserted = after
        } else {
            // Cursor in the middle of existing text: accept when all non-empty wanted lines appear in `after`.
            let normAfter = normalized(after)
            let lines = normWanted.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            if !lines.isEmpty && lines.allSatisfy({ normAfter.contains($0) }) {
                return .complete
            }
            return .corrupted(inserted: after)
        }

        let normInserted = normalized(inserted)
        if inserted == wanted || normInserted == normWanted {
            return .complete
        }
        if !normInserted.isEmpty && normWanted.hasPrefix(normInserted) {
            let suffix = String(normWanted.dropFirst(normInserted.count))
            return suffix.isEmpty ? .complete : .sendSuffix(suffix)
        }
        // Accept multi-line input when every non-empty line of wanted appears in inserted (e.g. editor auto-indent).
        let lines = normWanted.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        if !lines.isEmpty && lines.allSatisfy({ normInserted.contains($0) }) {
            return .complete
        }
        return .corrupted(inserted: inserted)
    }

    private static func normalized(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}
