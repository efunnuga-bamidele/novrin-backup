import Foundation

/// What can go wrong, in words for the user.
public enum Trouble: Error, Equatable, LocalizedError {
    case wrongPassword
    case wrongCode
    case notABackup
    case newerFormat
    case damagedKeys
    case anotherBackup
    case full
    /// The disk or server went away.
    case gone
    /// Somebody else writes at the target.
    case busy
    case stopped
    case noFolder
    case damaged(String)
    case missing(String)
    case file(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .wrongPassword: "This password does not open the backup."
        case .wrongCode: "This is not the code from the recovery sheet. Look for a mistyped letter."
        case .notABackup: "This folder is not a Novrin Backup."
        case .newerFormat: "This backup was made by a newer version of the app."
        case .damagedKeys: "Both key files of the backup are damaged. It cannot be opened."
        case .anotherBackup: "There is another backup at this place, not the one that belongs here."
        case .full: "The disk of the backup is full."
        case .gone: "The disk or server of the backup went away."
        case .busy: "Another Mac or app is writing to this backup. If it stopped working, this Mac can go on after an hour."
        case .stopped: "Stopped."
        case .noFolder: "None of the picked folders is there or may be read."
        case .damaged(let what): "Damaged: \(what)."
        case .missing(let what): "Missing in the backup: \(what)."
        case .file(let what, let code): "\(what): \(String(cString: strerror(code)))."
        }
    }
}
