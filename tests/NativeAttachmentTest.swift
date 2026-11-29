import AppKit
import WebKit

@MainActor
enum NativeAttachmentTest {
    private enum Failure: Error { case check(String) }

    static func start(_ app: AppDelegate) {
        Task {
            do {
                try await run(app)
                print("PASS attachment paste, drop marker, preview, file picker, storage and migration")
                app.restoreInputSource()
                exit(0)
            } catch {
                fputs("FAIL attachments: \(error as NSError)\n", stderr)
                app.restoreInputSource()
                exit(1)
            }
        }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure.check(message) }
    }

    private static func run(_ app: AppDelegate) async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+Zl2cAAAAASUVORK5CYII="
        let editorResult = try await app.web.callAsyncJavaScript(#"""
            const assert = (ok, message) => { if (!ok) throw Error(message); };
            const waitFor = async (find, message) => {
              for (let attempt = 0; attempt < 100; attempt++) {
                const found = find();
                if (found) return found;
                await new Promise(resolve => setTimeout(resolve, 20));
              }
              throw Error(message);
            };
            const content = () => JSON.parse(window.exportNotesJSON()).notes[0].content;
            const file = new File([Uint8Array.from(atob(png), c => c.charCodeAt(0))], 'shot [1].png', { type: 'image/png' });
            const transfer = new DataTransfer();
            transfer.items.add(file);
            const editor = await waitFor(() => document.querySelector('.cm-content'), 'editor');
            window.setVimEnabled(false);
            const paste = new ClipboardEvent('paste', { clipboardData: transfer, bubbles: true, cancelable: true });
            assert(!editor.dispatchEvent(paste), 'image paste intercepted');
            await waitFor(() => content().startsWith('![shot \\[1\\].png](../attachments/'), 'image pasted as an escaped Markdown reference');
            const links = () => [...editor.querySelectorAll('.cm-attachment-link')];
            await waitFor(() => links()[0]?.textContent === file.name, 'image reference filename');
            const attachmentLine = links()[0].closest('.cm-line');
            const bodyText = [...attachmentLine.childNodes].find(node => node.textContent === 'First line');
            const labelText = links()[0].querySelector('.cm-attachment-label').firstChild;
            const boundsOf = node => {
              const range = document.createRange();
              range.selectNodeContents(node);
              return range.getBoundingClientRect();
            };
            assert(Math.abs(boundsOf(labelText).top - boundsOf(bodyText).top) < .5, 'attachment text shares body baseline');
            const line = editor.querySelector('.cm-line:nth-child(2)');
            assert(Math.abs(attachmentLine.getBoundingClientRect().height - line.getBoundingClientRect().height) < .5, 'attachment preserves line height');
            const range = document.createRange();
            range.setStart(line.firstChild, 5);
            range.collapse(true);
            const point = range.getBoundingClientRect();
            const drag = type => line.dispatchEvent(new DragEvent(type, {
              bubbles: true, cancelable: true, dataTransfer: transfer, clientX: point.x, clientY: point.y + point.height / 2
            }));
            assert(!drag('dragover'), 'image drag accepted');
            const marker = await waitFor(() => editor.parentElement.querySelector('.cm-attachment-drop'), 'visible drop marker');
            assert(Math.abs(point.x - marker.getBoundingClientRect().x) <= 4, 'marker at drop position');
            drag('dragleave');
            await waitFor(() => !editor.parentElement.querySelector('.cm-attachment-drop'), 'clear marker after drag leaves');
            assert(!drag('drop'), 'image drop accepted');
            await waitFor(() => content().includes('\nDrop ![shot \\[1\\].png](../attachments/') && links().length === 2, 'insert at marker');
            links()[1].click();
            return true;
            """#, arguments: ["png": png], contentWorld: .page)
        try check(editorResult as? Bool == true, "editor did not finish testing paste and drop")

        var preview: ImagePreviewPanel?
        for _ in 0..<100 {
            preview = NSApp.windows.compactMap { $0 as? ImagePreviewPanel }.first(where: \.isVisible)
            if preview != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let preview else { throw Failure.check("image preview did not open") }
        try check(preview.parent == nil && preview.frame == app.window.screen?.frame && !preview.isOpaque &&
                  preview.backgroundColor == .clear && preview.title == "shot [1].png", "preview window frame, transparency or title")
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: preview.windowNumber, context: nil, characters: "\u{1b}",
                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        preview.sendEvent(escape)
        try check(!preview.isVisible, "Escape did not close preview")

        _ = try await app.web.callAsyncJavaScript(#"""
            window.inkflitSelectNote('picker');
            document.execCommand('insertText', false, '@');
            for (let attempt = 0; attempt < 100; attempt++) {
              const row = [...document.querySelectorAll('.cm-tooltip-autocomplete li')].find(row => row.textContent.includes('@attach'));
              if (row) {
                row.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true }));
                return true;
              }
              await new Promise(resolve => setTimeout(resolve, 20));
            }
            throw Error('@attach missing');
            """#, contentWorld: .page)
        var picker: NSOpenPanel?
        for _ in 0..<100 {
            picker = app.window.attachedSheet as? NSOpenPanel
            if picker != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let picker else { throw Failure.check("@attach did not open the file picker") }
        try check(picker.canChooseFiles && picker.allowsMultipleSelection && !picker.canChooseDirectories, "file picker options")
        picker.cancel(nil)

        let root = app.storageURL.deletingLastPathComponent()
        let snapshot = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NoteSnapshot, Error>) in
            app.requestFlush { success, message in
                do {
                    try check(success, message ?? "flush failed")
                    continuation.resume(returning: try NoteFiles.read(root))
                } catch { continuation.resume(throwing: error) }
            }
        }
        try check(snapshot.notes[0].content.contains("\nDrop ![") && snapshot.notes[1].content == "@", "saved references or picker cancellation")

        let files = FileManager.default
        let ordinary = root.appendingPathComponent("meeting notes.txt")
        try Data("notes".utf8).write(to: ordinary)
        let attachment = try NoteAttachments.importFile(ordinary, in: root)
        try check(!attachment.isImage && attachment.name == "meeting notes.txt", "regular file metadata")

        let migrated = root.deletingLastPathComponent().appendingPathComponent("migrated")
        try NoteFiles.copy(snapshot, from: root, to: migrated)
        let copied = try NoteAttachments.file(attachment.filename, in: migrated)
        try check(try Data(contentsOf: copied) == Data("notes".utf8), "attachment bytes changed")
        let stored = try files.contentsOfDirectory(atPath: NoteFiles.attachmentsURL(migrated).path)
        try check(stored.count == 3, "image or other attachment missing after migration")
    }
}
