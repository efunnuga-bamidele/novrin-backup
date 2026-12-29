import NovrinKit
import NovrinUI
import Quartz
import SwiftUI

/// A file of the backup that is looked at.
struct Look: Identifiable {
    let id = UUID()
    let url: URL, title: String

    private static func root(_ f: AppFolder) -> URL { f.url.appendingPathComponent("Look", isDirectory: true) }
    @MainActor static func place(_ f: AppFolder) -> URL { cleanUp(f); return root(f).appendingPathComponent(UUID().uuidString, isDirectory: true) }
    /// Deletes the copies. Only ever the app's own folder for them.
    @MainActor static func cleanUp(_ f: AppFolder) {
        let r = root(f)
        guard let e = FileManager.default.enumerator(at: r, includingPropertiesForKeys: nil) else { return }
        // A copy of a locked file is locked too
        for case let u as URL in e { lchflags(u.path, 0) }
        try? FileManager.default.removeItem(at: r)
    }
}
struct LookSheet: View {
    let look: Look, done: () -> Void
    var body: some View {
        SheetBox(title: look.title, width: 720) {
            Preview(url: look.url).frame(height: 440).clipShape(.rect(cornerRadius: 10))
            HStack { Note("A copy from the backup, deleted when you close this."); Spacer(); Button("Close", action: done).modifier(PaneButton()).keyboardShortcut(.defaultAction) }
        }
    }
    private struct Preview: NSViewRepresentable {
        let url: URL
        func makeNSView(context: Context) -> QLPreviewView { let v = QLPreviewView(frame: .zero, style: .normal)!; v.shouldCloseWithWindow = false; v.previewItem = url as NSURL; return v }
        func updateNSView(_ v: QLPreviewView, context: Context) {}
        static func dismantleNSView(_ v: QLPreviewView, coordinator: ()) { v.close() }
    }
}
