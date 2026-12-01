import AppKit

enum VimClipboard {
    private static let registerType = NSPasteboard.PasteboardType("xyz.phpz.app.inkflit.vim-register")

    private struct Contents: Codable {
        let text: String
        let linewise: Bool?
        let blockwise: Bool?
    }

    static func read(from pasteboard: NSPasteboard) -> String? {
        let item = pasteboard.pasteboardItems?.first { $0.types.contains(.string) }
        guard let text = item?.string(forType: .string) ?? pasteboard.string(forType: .string) else { return nil }
        let flags = item?.string(forType: registerType).flatMap(UInt8.init).flatMap { $0 < 4 ? $0 : nil }
        let contents = Contents(text: text, linewise: flags.map { $0 & 1 != 0 }, blockwise: flags.map { $0 & 2 != 0 })
        guard let data = try? JSONEncoder().encode(contents) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String, to pasteboard: NSPasteboard) -> Bool {
        guard let contents = try? JSONDecoder().decode(Contents.self, from: Data(value.utf8)), !contents.text.isEmpty else { return false }
        let item = NSPasteboardItem()
        let flags = (contents.linewise == true ? 1 : 0) | (contents.blockwise == true ? 2 : 0)
        guard item.setString(contents.text, forType: .string), item.setString(String(flags), forType: registerType) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}
