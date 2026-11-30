import AppKit
import WebKit

@MainActor
enum NativeAttachmentTest {
    private enum Failure: Error { case check(String) }

    static func start(_ app: AppDelegate) {
        Task {
            do {
                try await run(app)
                print("PASS note-local attachments, trash recovery, hover thumbnails, cursor boundaries, commands and list, and hiding after a failed save")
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
        fputs("Testing attachment paste and drop\n", stderr)
        let editorResult = try await app.web.callAsyncJavaScript(#"""
            const assert = (ok, message) => { if (!ok) throw Error(message); };
            const waitFor = async (find, message) => {
              const deadline = performance.now() + 3000;
              while (performance.now() < deadline) {
                const found = find();
                if (found) return found;
                await new Promise(resolve => setTimeout(resolve, 20));
              }
              throw Error(message);
            };
            const content = () => JSON.parse(window.exportNotesJSON()).notes[0].content;
            const canvas = document.createElement('canvas');
            canvas.width = 900; canvas.height = 600;
            canvas.getContext('2d').fillRect(20, 20, 860, 560);
            const png = await new Promise(resolve => canvas.toBlob(resolve, 'image/png'));
            const file = new File([png], 'shot [1].png', { type: 'image/png' });
            const transfer = new DataTransfer();
            transfer.items.add(file);
            const editor = await waitFor(() => document.querySelector('.cm-content'), 'editor');
            const view = editor.cmTile.root.view;
            window.setVimEnabled(false);
            const paste = new ClipboardEvent('paste', { clipboardData: transfer, bubbles: true, cancelable: true });
            assert(!editor.dispatchEvent(paste), 'image paste intercepted');
            await waitFor(() => content().startsWith('![shot \\[1\\].png](../attachments/dGVzdA/'), 'image pasted as an escaped note-local Markdown reference');
            const links = () => [...editor.querySelectorAll('.cm-attachment-link')];
            await waitFor(() => links()[0]?.getAttribute('aria-label') === file.name, 'accessible image filename');
            assert(links()[0].querySelector('.attachment-image') && !editor.textContent.includes(file.name), 'only an icon is displayed');
            assert(links()[0].getBoundingClientRect().width > 1.5 * view.defaultCharacterWidth, 'image has a larger icon and hit area');
            const attachmentLine = links()[0].closest('.cm-line');
            const bodyText = [...attachmentLine.childNodes].find(node => node.textContent === 'First line');
            const labelText = links()[0].firstChild;
            const boundsOf = node => {
              const range = document.createRange();
              range.selectNodeContents(node);
              return range.getBoundingClientRect();
            };
            assert(Math.abs(boundsOf(labelText).top - boundsOf(bodyText).top) < .5, 'attachment text shares body baseline');
            const line = editor.querySelector('.cm-line:nth-child(2)');
            assert(Math.abs(attachmentLine.getBoundingClientRect().height - line.getBoundingClientRect().height) < .5, 'attachment preserves line height');
            view.coordsAtPos(0);
            const saved = content();
            const pointer = type => links()[0].dispatchEvent(new PointerEvent(type, { pointerType: 'mouse' }));
            pointer('pointerenter');
            const thumbnail = await waitFor(() => document.querySelector('.attachment-hover-preview'), 'hover thumbnail');
            const card = thumbnail.getBoundingClientRect();
            assert(thumbnail.naturalWidth === 480 && thumbnail.naturalHeight === 320 &&
              card.left >= 0 && card.right <= window.innerWidth && card.top >= 0 && card.bottom <= window.innerHeight,
              'thumbnail is downsampled, keeps the aspect ratio and fits inside the window');
            assert(content() === saved, 'hover does not edit the note');
            pointer('pointerleave');
            assert(!thumbnail.isConnected, 'the thumbnail closes when the pointer leaves');
            pointer('pointerenter'); pointer('pointerleave');
            await new Promise(resolve => setTimeout(resolve, 400));
            assert(!document.querySelector('.attachment-hover-preview'), 'a quick pass over the icon does not show a late thumbnail');
            const range = document.createRange();
            range.setStart(line.firstChild, 5);
            range.collapse(true);
            const point = range.getBoundingClientRect();
            const drag = type => line.dispatchEvent(new DragEvent(type, {
              bubbles: true, cancelable: true, dataTransfer: transfer, clientX: point.x, clientY: point.y + point.height / 2
            }));
            assert(!drag('dragover'), 'image drag accepted');
            view.coordsAtPos(0); // Flush the layer measurement even when WebKit suspends animation frames.
            const marker = await waitFor(() => editor.parentElement.querySelector('.cm-attachment-drop'), 'visible drop marker');
            assert(Math.abs(point.x - marker.getBoundingClientRect().x) <= 4, 'marker at drop position');
            drag('dragleave');
            view.coordsAtPos(0);
            await waitFor(() => !editor.parentElement.querySelector('.cm-attachment-drop'), 'clear marker after drag leaves');
            assert(!drag('drop'), 'image drop accepted');
            await waitFor(() => content().includes('\nDrop ![shot \\[1\\].png](../attachments/dGVzdA/') && links().length === 2, 'insert into the same note at the marker');
            document.querySelector('#attachments').click();
            document.querySelector('#attachment-input').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
            return true;
            """#, contentWorld: .page)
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
        try testPreviewZoom(preview)
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: preview.windowNumber, context: nil, characters: "\u{1b}",
                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        preview.sendEvent(escape)
        try check(!preview.isVisible, "Escape did not close preview")

        fputs("Testing the attachment picker and storage\n", stderr)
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
        _ = try await app.web.callAsyncJavaScript("""
            document.querySelector('.cm-content').dispatchEvent(new KeyboardEvent('keydown', {
              key: 'Dead', code: 'KeyA', altKey: true, metaKey: true, bubbles: true, cancelable: true
            }));
            """, contentWorld: .page)
        var shortcutPicker: NSOpenPanel?
        for _ in 0..<100 {
            shortcutPicker = app.window.attachedSheet as? NSOpenPanel
            if shortcutPicker != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let shortcutPicker else { throw Failure.check("Command-Option-A did not open the file picker") }
        shortcutPicker.cancel(nil)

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
        let attachment = try NoteAttachments.importFile(ordinary, noteID: "test", in: root)
        try check(!attachment.isImage && attachment.name == "meeting notes.txt", "regular file metadata")

        let migrated = root.deletingLastPathComponent().appendingPathComponent("migrated")
        try NoteFiles.copy(snapshot, from: root, to: migrated)
        let copied = try NoteAttachments.file(attachment.path, in: migrated)
        try check(try Data(contentsOf: copied) == Data("notes".utf8), "attachment bytes changed")
        let stored = try files.contentsOfDirectory(atPath: NoteFiles.attachmentFolder(migrated, key: attachment.key).path)
        try check(stored.count == 3, "image or other attachment missing after migration")

        fputs("Testing attachment cursor positions\n", stderr)
        app.showWindow()
        let imageReference = String(snapshot.notes[0].content.prefix(while: { $0 != "\n" }).dropLast("First line".count))
        let fileReference = "[meeting notes.txt](../attachments/\(attachment.path))"
        _ = try await app.web.callAsyncJavaScript(#"""
            const content = 'list: Cursor test\n\n  [x] left ' + 'wrapped text '.repeat(12) + image + ' ' + file +
              ' right\nPunctuation.' + file + ' tail\n:::inkflit sum\n7\n:::end\nTrailing ' + image;
            await window.inkflitNotesOperation({ action: 'replace', id: 'test', content });
            window.inkflitSelectNote('test');
            window.setVimEnabled(true);
            window.focusEditor();
            let editor = document.querySelector('.cm-content'), view = editor.cmTile.root.view;
            const assert = (ok, message) => { if (!ok) throw Error(message); };
            const move = anchor => view.dispatch({ selection: { anchor } });
            const head = () => view.state.selection.main.head;
            const key = (key, modifiers) => (document.activeElement || editor).dispatchEvent(new KeyboardEvent('keydown', {
              key, bubbles: true, cancelable: true, ...modifiers
            }));
            const from = content.indexOf(image), to = from + image.length, fileStart = content.indexOf(file);
            const fileEnd = fileStart + file.length;
            assert(editor.querySelectorAll('.cm-attachment-link').length === 4 && !editor.textContent.includes('../attachments/'), 'links replace their entire source text');
            const toolbar = document.querySelector('#attachments'), panel = document.querySelector('#attachment-panel');
            const rows = () => [...panel.querySelectorAll('.attachment-row')];
            const input = document.querySelector('#attachment-input');
            assert(!toolbar.hidden, 'note with attachments shows its toolbar button');
            toolbar.click();
            assert(!panel.hidden && rows().length === 2 && rows()[0].title === 'shot [1].png' &&
              rows()[1].title === 'meeting notes.txt', 'list shows unique attachments in document order');
            assert(rows()[0].querySelector('.attachment-image') && rows()[1].querySelector('.attachment-file'),
              'images and other files use distinct icons');
            input.value = 'meeting';
            input.dispatchEvent(new Event('input'));
            assert(rows().length === 1 && rows()[0].title === 'meeting notes.txt', 'attachment list filters by filename');
            key('Escape');
            assert(panel.hidden, 'Escape closes the attachment list');
            key('a', { metaKey: true, shiftKey: true });
            assert(!panel.hidden && rows().length === 2, 'Command-Shift-A opens and resets the list');
            key('p', { metaKey: true, shiftKey: true });
            assert(panel.hidden && !document.querySelector('#command-panel').hidden, 'command palette replaces the attachment list');
            const command = document.querySelector('#command-input');
            command.value = 'list note attachments';
            command.dispatchEvent(new Event('input'));
            const commandRows = document.querySelectorAll('#command-results .command-row');
            assert(commandRows.length === 1 && commandRows[0].querySelector('kbd').textContent === '⌘⇧A', 'command palette lists attachment shortcut');
            key('Enter');
            assert(!panel.hidden, 'the command palette opens the attachment list');
            window.inkflitSelectNote('picker');
            assert(panel.hidden && toolbar.hidden, 'switching notes closes the list and hides the toolbar button');
            window.inkflitSelectNote('test');
            assert(!toolbar.hidden && panel.hidden, 'returning to the original note restores only its toolbar button');
            editor = document.querySelector('.cm-content');
            view = editor.cmTile.root.view;
            view.focus();
            const imageLink = editor.querySelector('.cm-attachment-link');
            const wrappedLine = imageLink.closest('.cm-line');
            const wrapsAtIcon = () => imageLink.getBoundingClientRect().top - view.coordsForChar(from - 2).top > view.defaultLineHeight / 2;
            for (let width = 120; width <= 380 && !wrapsAtIcon(); width++) {
              wrappedLine.style.maxWidth = width + 'px';
            }
            assert(wrapsAtIcon(), 'fixture puts the image icon on the next visual row');
            // A locked desktop hides the unfocused cursor layer. Measure its geometry independently of window focus.
            const cursorLayer = view.dom.querySelector('.cm-vimCursorLayer');
            const hiddenCursorLayer = getComputedStyle(cursorLayer).display === 'none';
            if (hiddenCursorLayer) cursorLayer.style.display = 'block';
            move(from - 1);
            view.coordsAtPos(head());
            const textCursor = view.dom.querySelector('.cm-fat-cursor')?.getBoundingClientRect();
            key('l');
            assert(head() === from, 'l lands at the image boundary');
            view.coordsAtPos(head());
            const cursor = view.dom.querySelector('.cm-fat-cursor');
            assert(cursor && getComputedStyle(cursor).color === 'rgba(0, 0, 0, 0)', 'Vim cursor does not paint the hidden character');
            assert(getComputedStyle(cursor, '::after').webkitMaskImage.includes('svg'), 'Vim cursor displays the icon on top of the block');
            const cursorRect = cursor.getBoundingClientRect(), iconRect = imageLink.getBoundingClientRect();
            assert(textCursor?.width > 2 && Math.abs(cursorRect.width - iconRect.width) < 1 &&
              Math.abs(cursorRect.height - textCursor.height) < 1 &&
              Math.abs(cursorRect.left - iconRect.left) < 1 && cursorRect.top >= iconRect.top && cursorRect.bottom <= iconRect.bottom,
              'Vim cursor has normal height and covers the enlarged attachment: ' + JSON.stringify({ textCursor, cursorRect, iconRect }));
            if (hiddenCursorLayer) cursorLayer.style.removeProperty('display');
            wrappedLine.style.removeProperty('max-width');
            key('l');
            assert(head() === to, 'l crosses the image in one step');
            key('h');
            assert(head() === from, 'h crosses the image in one step');
            key('a');
            assert(head() === to, 'Vim append enters insert mode after the image');
            key('Escape');
            assert(head() === from, 'escaping insert mode lands at the image boundary');
            key('w');
            assert(head() === fileStart, 'w jumps from the image to the next attachment');
            key('b');
            assert(head() === from, 'b jumps back to the image');
            const punctuation = content.indexOf('Punctuation.') + 'Punctuation'.length;
            move(punctuation);
            key('w');
            assert(head() === punctuation + 1, 'a file icon is a separate word when it follows punctuation');
            key('w');
            assert(head() === content.indexOf('tail'), 'w moves from an adjacent file icon to the next word');
            move(fileStart - 1);
            key('2'); key('l');
            assert(head() === fileEnd, 'counted motion treats the file as one position');
            key('h');
            assert(head() === fileStart, 'file reference is atomic backwards');
            key('x');
            assert(view.state.doc.toString() === content.replace(file, ''), 'x removes the whole file reference');
            key('u');
            assert(view.state.doc.toString() === content, 'undo restores the reference');
            move(from);
            key('v'); key('d');
            assert(view.state.doc.toString() === content.replace(image, ''), 'visual delete removes the entire attachment');
            key('u');
            view.dispatch({ changes: { from: from + 1, to: from + 2 } });
            assert(view.state.doc.toString() === content, 'partial edits cannot reveal the markdown');
            move(content.indexOf('[x]') + 1);
            assert(head() === content.indexOf('left'), 'checklist prefix still skips hidden marker');
            move(content.indexOf(':::inkflit') + 2);
            assert(head() === content.indexOf('\n7') + 1, 'feature block still skips hidden header');
            move(content.indexOf('Trailing'));
            key('$');
            assert(head() === content.lastIndexOf(image), 'line end lands on the final attachment rather than its Markdown delimiter');
            key('l');
            assert(head() === content.length, 'l crosses an attachment at the very end');
            key('l');
            assert(head() === content.length, 'l at the end stays after the attachment');
            key('h');
            assert(head() === content.lastIndexOf(image), 'h returns across the final attachment');
            key('w');
            assert(head() === content.length, 'w skips the final attachment rather than its Markdown words');
            move(fileStart);
            key('w');
            assert(view.state.sliceDoc(head(), head() + 5) === 'right', 'w reaches the first word after the file');
            move(content.indexOf('right'));
            key('v'); key('l');
            assert(view.state.sliceDoc(view.state.selection.main.from, view.state.selection.main.to) === 'ri', 'text after the attachment can be selected');
            key('Escape');

            const link = [...editor.querySelectorAll('.cm-attachment-link')].find(link => link.title === 'meeting notes.txt');
            const labelRect = link.getBoundingClientRect();
            const after = view.coordsAtPos(content.indexOf('right') + 3);
            const mouse = (target, type, x, y, buttons) => target.dispatchEvent(new MouseEvent(type, {
              clientX: x, clientY: y, bubbles: true, cancelable: true, button: 0, buttons
            }));
            mouse(link, 'mousedown', labelRect.left + 2, labelRect.top + labelRect.height / 2, 1);
            mouse(document, 'mousemove', after.left, (after.top + after.bottom) / 2, 1);
            mouse(document, 'mouseup', after.left, (after.top + after.bottom) / 2, 0);
            assert(view.state.selection.main.to > content.indexOf('right'), 'mouse selection crosses the attachment into following text');
            move(from);
            key('Enter', { metaKey: true, shiftKey: true });
            return true;
            """#, arguments: ["image": imageReference, "file": fileReference], contentWorld: .page)
        var shortcutPreview: ImagePreviewPanel?
        for _ in 0..<100 {
            shortcutPreview = NSApp.windows.compactMap { $0 as? ImagePreviewPanel }.first(where: \.isVisible)
            if shortcutPreview != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let shortcutPreview else { throw Failure.check("Command-Shift-Return did not open the attachment at the cursor") }
        shortcutPreview.sendEvent(escape)
        try await testHideAfterSaveFailure(app, root: root)
        try await testAttachmentRecovery(app, root: root, attachment: attachment, otherFile: ordinary)
    }

    private static func testAttachmentRecovery(_ app: AppDelegate, root: URL, attachment: NoteAttachment, otherFile: URL) async throws {
        fputs("Testing per-note attachment folders and trash restore\n", stderr)
        let files = FileManager.default
        let second = try NoteAttachments.importFile(otherFile, noteID: "picker", in: root)
        _ = try await app.web.callAsyncJavaScript(#"""
            await window.inkflitNotesOperation({ action: 'append', id: 'test', content: '[from another note](../attachments/' + otherPath + ')' });
            await window.inkflitNotesOperation({ action: 'delete', id: 'test' });
            """#, arguments: ["otherPath": second.path], contentWorld: .page)
        let live = NoteFiles.attachmentFolder(root, key: attachment.key)
        try check(!files.fileExists(atPath: live.path), "deleting the note removes its active attachment folder")
        let archived = try NoteAttachments.file(attachment.path, in: root)
        try check(archived.deletingLastPathComponent().pathExtension == "attachments", "references resolve to the archived attachment")
        try check(try NoteAttachments.file(second.path, in: root).deletingLastPathComponent() == NoteFiles.attachmentFolder(root, key: second.key),
                  "deleting one note does not move another note's attachments")
        _ = try await app.web.callAsyncJavaScript("document.querySelector('.delete-notice-undo').click();", contentWorld: .page)
        let undone = await withCheckedContinuation { continuation in
            app.requestFlush { success, _ in continuation.resume(returning: success) }
        }
        try check(undone && (try NoteAttachments.file(attachment.path, in: root)).deletingLastPathComponent() == live,
                  "undo restores the original note's attachment folder")
        _ = try await app.web.callAsyncJavaScript("await window.inkflitNotesOperation({ action: 'delete', id: 'test' });", contentWorld: .page)
        let archive = try NoteAttachments.file(attachment.path, in: root).deletingLastPathComponent()
            .deletingPathExtension().appendingPathExtension("md")
        app.showSettings()
        guard let restore = app.settingsController?.restoreNote else { throw Failure.check("missing Settings restore action") }
        restore(archive.resolvingSymlinksInPath(), try Data(contentsOf: archive))
        for _ in 0..<100 {
            let snapshot = try NoteFiles.read(root)
            if let restored = snapshot.notes.first(where: { $0.id == snapshot.selected }),
               restored.id != "test", restored.id != "picker" {
                let key = NoteFiles.noteKey(restored.id)
                try check(restored.content.contains("../attachments/\(key)/\(attachment.filename)") &&
                          restored.content.contains("../attachments/\(key)/\(second.filename)"), "restore rewrites references owned by both notes")
                try check(try Data(contentsOf: NoteAttachments.file("\(key)/\(attachment.filename)", in: root)) == Data("notes".utf8),
                          "restored note owns a copy of its archived file")
                try check(try Data(contentsOf: NoteAttachments.file("\(key)/\(second.filename)", in: root)) == Data("notes".utf8),
                          "restored note owns a copy of the file referenced from another note")
                try check(files.fileExists(atPath: NoteFiles.archivedAttachmentFolder(archive).path), "restore preserves the trash copy")
                let backup = root.appendingPathComponent("backups/\(attachment.key)/previous.md")
                let backupRestored = try NoteAttachments.restore(restored.content, from: backup, noteID: "backup-test", in: root)
                let backupKey = NoteFiles.noteKey("backup-test")
                try check(backupRestored.contains("../attachments/\(backupKey)/\(attachment.filename)"), "backup restore moves its references into the copy")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure.check("Settings restore did not save the restored note")
    }

    private static func testPreviewZoom(_ preview: ImagePreviewPanel) throws {
        try check(preview.contentView?.subviews.contains {
            guard let backdrop = $0 as? NSVisualEffectView else { return false }
            return backdrop.blendingMode == .behindWindow && backdrop.alphaValue < 1
        } == true, "preview has a translucent backdrop")
        guard let screen = preview.screen ?? NSScreen.main else { throw Failure.check("preview screen unavailable") }
        let image = NSImage(size: NSSize(width: 960, height: 1440))
        let tall = ImagePreviewPanel(image: image, name: "Portrait fixture", screen: screen)
        let canvas = tall.canvas, fitted = canvas.imageRect
        try check(tall.contentView?.bounds.contains(canvas.frame) == true &&
                  !fitted.isEmpty && canvas.bounds.insetBy(dx: -0.5, dy: -0.5).contains(fitted) &&
                  abs(fitted.width / fitted.height - 2.0 / 3.0) < 0.001, "portrait preview's full extent fits at its original aspect ratio")
        func send(_ key: String, code: UInt16) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: tall.windowNumber, context: nil, characters: key,
                                         charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            tall.keyDown(with: event)
        }
        send("+", code: 24)
        try check(canvas.imageRect.height > fitted.height, "plus zooms in")
        send("-", code: 27)
        send("-", code: 27)
        try check(canvas.imageRect.height < fitted.height, "minus zooms out")
        canvas.zoomBy(3)
        let zoomed = canvas.imageRect
        func mouse(_ type: NSEvent.EventType, y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 260, y: y), modifierFlags: [], timestamp: 0,
                               windowNumber: tall.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        canvas.mouseDown(with: mouse(.leftMouseDown, y: 260))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, y: 292))
        canvas.mouseUp(with: mouse(.leftMouseUp, y: 292))
        try check(abs(canvas.imageRect.midY - zoomed.midY - 32) < 0.5, "dragging moves the zoomed image")
        send("0", code: 29)
        try check(canvas.imageRect == fitted, "fit resets zoom and pan")
    }

    private static func testHideAfterSaveFailure(_ app: AppDelegate, root: URL) async throws {
        fputs("Testing hiding while a save fails\n", stderr)
        _ = try await app.web.callAsyncJavaScript(
            "await window.inkflitNotesOperation({ action: 'append', id: 'test', content: 'before conflict' });",
            contentWorld: .page
        )
        let file = NoteFiles.noteURL(root, "test")
        let saved = try Data(contentsOf: file), external = Data("external change".utf8)
        try external.write(to: file, options: .atomic)
        _ = try await app.web.callAsyncJavaScript(#"""
            const view = document.querySelector('.cm-content').cmTile.root.view;
            view.dispatch({ changes: { from: view.state.doc.length, insert: '\nunsaved draft' } });
            """#, contentWorld: .page)
        app.hideWindow()
        for _ in 0..<100 {
            if !app.window.isVisible { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(!app.window.isVisible && app.testSaveRetryScheduled, "save failure must allow hiding and retain the retry")
        try check(try Data(contentsOf: file) == external, "hiding must preserve the external change")
        app.showWindow()
        let stillEditing = try await app.web.callAsyncJavaScript(#"""
            const note = JSON.parse(window.exportNotesJSON()).notes.find(note => note.id === 'test');
            return note.content.endsWith('\nunsaved draft') && document.getElementById('save').classList.contains('error');
            """#, contentWorld: .page)
        try check(stillEditing as? Bool == true, "reopening must keep edits and the error visible")
        try saved.write(to: file, options: .atomic)
        let flushed = await withCheckedContinuation { continuation in
            app.requestFlush { success, _ in continuation.resume(returning: success) }
        }
        try check(flushed && (try String(contentsOf: file, encoding: .utf8)).hasSuffix("\nunsaved draft"),
                  "retry must save the retained draft after the conflict is cleared")
    }
}
