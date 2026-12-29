import AppKit
import Foundation
import NovrinKit
import Security

/// Everything of macOS that a trial must not touch: the Keychain, the login items, the Trash, the file dialogs.
@MainActor struct Outside {
    var password: @MainActor (String) -> String?
    var remember: @MainActor (String, String) throws -> Void
    var forget: @MainActor (String) -> Void
    var isLoginItem: @MainActor () -> Bool
    var setLoginItem: @MainActor (Bool) throws -> Void
    var discard: @Sendable (URL) throws -> Void
    var pickFolders: @MainActor (_ title: String, _ button: String, _ several: Bool) -> [URL]
    var pickFile: @MainActor (_ name: String) -> URL?
    var show: @MainActor ([URL]) -> Void

    private static func query(_ id: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "org.novrin.backup", kSecAttrAccount: id] }
    static let real = Outside(
        password: { id in
            var out: CFTypeRef?
            guard SecItemCopyMatching(query(id).merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess else { return nil }
            return (out as? Data).flatMap { String(data: $0, encoding: .utf8) }
        },
        remember: { id, word in
            SecItemDelete(query(id) as CFDictionary)
            let s = SecItemAdd(query(id).merging([kSecValueData: Data(word.utf8), kSecAttrLabel: "Novrin Backup"]) { $1 } as CFDictionary, nil)
            guard s == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(s), userInfo: [NSLocalizedDescriptionKey: SecCopyErrorMessageString(s, nil) as String? ?? "The Keychain refused"]) }
        },
        forget: { SecItemDelete(query($0) as CFDictionary) },
        isLoginItem: { LoginItem.isOn }, setLoginItem: { try LoginItem.set($0) },
        discard: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
        pickFolders: { title, button, several in
            let p = NSOpenPanel()
            (p.canChooseDirectories, p.canChooseFiles, p.allowsMultipleSelection, p.canCreateDirectories, p.message, p.prompt) = (true, false, several, true, title, button)
            return p.runModal() == .OK ? p.urls : []
        },
        pickFile: { name in
            let p = NSSavePanel()
            p.nameFieldStringValue = name
            return p.runModal() == .OK ? p.url : nil
        },
        show: { NSWorkspace.shared.activateFileViewerSelecting($0) })

    /// For trials: nothing real. `trash` is a folder of the trial.
    static func invented(trash: URL?) -> Outside {
        final class Memory { var words: [String: String] = [:]; var isOn = false }
        let m = Memory()
        return Outside(password: { m.words[$0] }, remember: { m.words[$0] = $1 }, forget: { m.words[$0] = nil }, isLoginItem: { m.isOn }, setLoginItem: { m.isOn = $0 },
                       discard: { guard let trash else { throw CocoaError(.featureUnsupported) }; try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true); try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent(UUID().uuidString)) },
                       pickFolders: { _, _, _ in [] }, pickFile: { _ in nil }, show: { _ in })
    }
}
