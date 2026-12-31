import Foundation

func meetingNotice(_ type: String?, _ text: String, hasFile: Bool) -> String? {
    switch type {
    case "meeting_context" where text == "Meeting detected. Waiting for recording.":
        return String(localized: "meeting_context_awaiting_recording")
    case "meeting_recording" where text.hasPrefix("Process this saved meeting recording"):
        return hasFile ? "" : String(localized: "meeting_recording_saved")
    case "meeting_recording" where text == "Meeting audio saved. Smart summary is off.":
        return String(localized: "meeting_recording_saved_summary_off")
    case "meeting_recording_failed":
        return String(localized: "meeting_recording_import_failed")
    default:
        return nil
    }
}

/// A server excerpt has no message type. Match only known desktop copy.
func meetingNoticePlainText(_ text: String) -> String? {
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if body.hasPrefix("Could not import the meeting recording from the desktop device after retries.") {
        return String(localized: "meeting_recording_import_failed")
    }
    return meetingNotice("meeting_context", body, hasFile: false)
        ?? meetingNotice("meeting_recording", body, hasFile: false)
}
