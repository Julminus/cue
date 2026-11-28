//
//  FileImport.swift
//  cluelyopen
//
//  Import a file (image, PDF, or text) to use as context for an answer.
//  Images go to the vision model; PDFs/text are extracted to text context.
//

import AppKit
import PDFKit
import ImageIO
import UniformTypeIdentifiers

enum ImportedFile {
    case image(Data, name: String)   // send to vision model
    case text(String, name: String)  // include as text context
}

enum FileImport {
    /// Show an open panel and return the imported file's content, or nil if
    /// canceled / unsupported.
    @MainActor
    static func pickFile() -> ImportedFile? {
        // Our overlay is a non-activating accessory app. If no ordinary window is
        // already showing (i.e. called from the overlay), briefly become a regular
        // app so the open panel can present and take focus. If a regular window is
        // already up (e.g. the Settings window), DON'T toggle policy — that steals
        // focus and breaks the panel; just activate.
        let hasRegularWindow = NSApp.windows.contains {
            $0.isVisible && $0.canBecomeMain && !($0 is NSPanel)
        }
        var didChangePolicy = false
        if !hasRegularWindow {
            NSApp.setActivationPolicy(.regular)
            didChangePolicy = true
        }
        NSApp.activate(ignoringOtherApps: true)
        defer { if didChangePolicy { NSApp.setActivationPolicy(.accessory) } }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .pdf, .plainText, .sourceCode, .text, .data]
        panel.message = "Choose a file to use as context (image, PDF, or text)"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return load(url)
    }

    /// Load a file URL into an ImportedFile based on its type.
    static func load(_ url: URL) -> ImportedFile? {
        let name = url.lastPathComponent
        let type = UTType(filenameExtension: url.pathExtension)

        // Image → vision.
        if let type, type.conforms(to: .image), let data = try? Data(contentsOf: url) {
            return .image(ImagePreparer.prepare(data), name: name)
        }
        // PDF → extract text.
        if url.pathExtension.lowercased() == "pdf", let doc = PDFDocument(url: url) {
            let text = (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }
                .joined(separator: "\n")
            return .text(text, name: name)
        }
        // Anything else → try as UTF-8 text.
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            return .text(text, name: name)
        }
        return nil
    }
}

/// Gets an image ready to send to a model: a format every provider accepts
/// (PNG or JPEG — not HEIC, TIFF or WebP), no larger than the models can make
/// use of, and the right way up. A full-resolution Retina screenshot or phone
/// photo is otherwise several megabytes of upload for no gain in accuracy.
enum ImagePreparer {
    static func prepare(_ data: Data, maxDimension: Int = 2048) -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return data }

        let sourceType = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let isPNG = sourceType == .png
        let isJPEG = sourceType == .jpeg
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1

        // Already fine as it is.
        if (isPNG || isJPEG), orientation == 1, max(width, height) <= maxDimension, data.count <= 4_000_000 {
            return data
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // apply EXIF rotation
            kCGImageSourceThumbnailMaxPixelSize: min(maxDimension, max(width, height)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return data }

        // Screenshots (PNG) stay PNG so text remains crisp; photos become JPEG.
        let outputType: UTType = isPNG ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, outputType.identifier as CFString, 1, nil) else {
            return data
        }
        let outputOptions: [CFString: Any] = isPNG ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(destination, image, outputOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return data }
        return output as Data
    }
}
