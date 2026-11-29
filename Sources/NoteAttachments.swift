import Cocoa
import ImageIO
import UniformTypeIdentifiers

struct NoteAttachment {
    let filename: String
    let name: String
    let isImage: Bool

    var message: [String: Any] { ["filename": filename, "name": name, "image": isImage] }
}

enum NoteAttachments {
    static let maxImageBytes = 25 * 1024 * 1024
    private static let files = FileManager.default
    private static let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary

    static func importImage(_ encoded: String, named name: String, in root: URL) throws -> NoteAttachment {
        guard encoded.utf8.count <= ((maxImageBytes + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded), data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let suffix = imageExtension(source) else { throw CocoaError(.fileReadCorruptFile) }
        let saved = attachment(named: name.isEmpty ? "Image.\(suffix)" : name, suffix: suffix, isImage: true)
        let folder = try prepareFolder(in: root)
        try NoteFiles.installNewFile(data, at: folder.appendingPathComponent(saved.filename), privateRecord: true)
        return saved
    }

    static func importFile(_ original: URL, in root: URL) throws -> NoteAttachment {
        let source = original.resolvingSymlinksInPath()
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let suffix = CGImageSourceCreateWithURL(source as CFURL, sourceOptions).flatMap(imageExtension)
        let saved = attachment(named: original.lastPathComponent, suffix: suffix ?? source.pathExtension, isImage: suffix != nil)
        let folder = try prepareFolder(in: root)
        let stage = folder.appendingPathComponent(".inkflit-attachment-\(UUID())")
        defer { try? files.removeItem(at: stage) }
        try files.copyItem(at: source, to: stage)
        try files.moveItem(at: stage, to: folder.appendingPathComponent(saved.filename))
        return saved
    }

    static func file(_ filename: String, in root: URL) throws -> URL {
        let parts = filename.split(separator: ".", omittingEmptySubsequences: false)
        guard let stem = parts.first, let id = UUID(uuidString: String(stem)),
              stem == id.uuidString.lowercased(), parts.count <= 2,
              parts.count == 1 || validExtension(String(parts[1])) else { throw CocoaError(.fileReadInvalidFileName) }
        let folder = NoteFiles.attachmentsURL(root)
        try validateFolder(folder)
        let url = folder.appendingPathComponent(filename)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadNoSuchFile) }
        return url
    }

    static func preview(_ url: URL, maxPixels: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let image = thumbnail(source, maxPixels: maxPixels) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    private static func prepareFolder(in root: URL) throws -> URL {
        let folder = NoteFiles.attachmentsURL(root)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try validateFolder(folder)
        return folder
    }

    private static func validateFolder(_ folder: URL) throws {
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
    }

    private static func validExtension(_ value: String) -> Bool {
        value.range(of: #"\A[a-z0-9]{1,16}\z"#, options: .regularExpression) != nil
    }

    private static func attachment(named name: String, suffix: String, isImage: Bool) -> NoteAttachment {
        let id = UUID().uuidString.lowercased()
        let suffix = suffix.lowercased()
        return NoteAttachment(filename: validExtension(suffix) ? "\(id).\(suffix)" : id, name: name, isImage: isImage)
    }

    private static func imageExtension(_ source: CGImageSource) -> String? {
        guard let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type.conforms(to: .image),
              let suffix = type.preferredFilenameExtension,
              thumbnail(source, maxPixels: 64) != nil else { return nil }
        return suffix
    }

    private static func thumbnail(_ source: CGImageSource, maxPixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

final class ImagePreviewPanel: NSPanel {
    var didDismiss: (() -> Void)?
    override var canBecomeKey: Bool { true }

    init(image: NSImage, name: String, screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        title = name
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel(name)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: L("attachment.close"))!,
                                   target: self, action: #selector(dismiss))
        closeButton.bezelStyle = .circular
        closeButton.toolTip = L("attachment.close")
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(imageView)
        container.addSubview(closeButton)
        contentView = container
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 32),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -32),
            imageView.topAnchor.constraint(equalTo: container.topAnchor, constant: 40),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -40),
            closeButton.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16)
        ])
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }
    override func performClose(_ sender: Any?) { dismiss() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismiss() }
        else { super.keyDown(with: event) }
    }

    @objc func dismiss() {
        orderOut(nil)
        didDismiss?()
    }
}
