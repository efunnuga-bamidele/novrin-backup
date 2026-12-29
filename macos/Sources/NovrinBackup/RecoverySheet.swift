import AppKit

/// The page with the recovery code, to print or to save.
@MainActor enum RecoverySheet {
    static func text(_ code: String, name: String, place: String, made: Date) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, mono: Bool = false, after: CGFloat = 10) {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = after
            p.lineSpacing = 2
            out.append(NSAttributedString(string: s + "\n", attributes: [.font: mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.black, .paragraphStyle: p]))
        }
        let g = code.split(separator: "-").map(String.init), lines = stride(from: 0, to: g.count, by: 3).map { g[$0..<min($0 + 3, g.count)].joined(separator: "  ") }
        add("Recovery sheet", 24, .medium, after: 2)
        add("Novrin Backup", 13, after: 18)
        add("Whoever has this code can open the backup. Keep the sheet in a safe place, not beside the disk and not on this Mac.", 12, .medium, after: 16)
        add("Code", 11, after: 4)
        add(lines.joined(separator: "\n"), 21, .medium, mono: true, after: 18)
        add("Backup “\(name)”, folder \(place)", 12, after: 2)
        add("Sheet made on \(made.formatted(date: .long, time: .shortened)). Older sheets of this backup no longer work.", 12, after: 18)
        add("How to use it", 14, .medium, after: 6)
        for s in ["1.  Connect the disk or server with the backup.", "2.  Open Novrin Backup, and choose “Open an Existing Backup”, or “Unlock” if it is in the list.", "3.  Pick the folder of the backup, choose “Recovery code”, and type the code. Capitals and dashes do not matter; there is no letter O, I or L in it.", "4.  Bring your files back, or choose a new password under Settings."] { add(s, 12, after: 4) }
        return out
    }
    private static func view(_ t: NSAttributedString) -> NSTextView {
        let v = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 640))
        v.appearance = NSAppearance(named: .aqua)
        v.backgroundColor = .white
        v.textStorage?.setAttributedString(t)
        return v
    }
    static func pdf(_ t: NSAttributedString) -> Data { let v = view(t); return v.dataWithPDF(inside: v.bounds) }
    static func save(_ t: NSAttributedString, to u: URL) throws {
        try pdf(t).write(to: u, options: .atomic)
        // Only for the user
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
    }
    /// False when the user cancelled.
    static func print(_ t: NSAttributedString) -> Bool {
        let i = NSPrintInfo()
        (i.topMargin, i.leftMargin, i.rightMargin, i.bottomMargin) = (56, 56, 56, 56)
        i.horizontalPagination = .fit
        let o = NSPrintOperation(view: view(t), printInfo: i)
        o.jobTitle = "Recovery sheet"
        return o.run()
    }
}
