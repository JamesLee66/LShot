import Foundation
import Combine
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AppKit

public extension Notification.Name {
    static let lshotCaptureDidUpdate = Notification.Name("com.lshot.app.captureDidUpdate")
    static let lshotHistoryDidChange = Notification.Name("com.lshot.app.historyDidChange")
}

/// Represents a persisted non-destructive `.lshot` or `.lshotrec` entry on disk.
public struct HistoryRecord: Identifiable, Equatable, Sendable {
    public var manifest: CaptureManifest
    public var bundleURL: URL
    public var byteSize: Int64

    public var id: UUID { manifest.id }

    public var compositeImageURL: URL { bundleURL.appendingPathComponent("composite.png") }
    public var isolatedWindowImageURL: URL { bundleURL.appendingPathComponent("window_isolated.png") }
    public var annotationsURL: URL { bundleURL.appendingPathComponent("annotations.json") }
    public var previewThumbURL: URL { bundleURL.appendingPathComponent("preview_thumb.jpg") }
    public var tilesDirectoryURL: URL { bundleURL.appendingPathComponent("tiles", isDirectory: true) }

    // Recording (.lshotrec) paths
    public var cleanScreenVideoURL: URL { bundleURL.appendingPathComponent("screen_clean.mov") }
    public var webcamVideoURL: URL { bundleURL.appendingPathComponent("webcam.mov") }
    public var systemAudioURL: URL { bundleURL.appendingPathComponent("audio_system.m4a") }
    public var micAudioURL: URL { bundleURL.appendingPathComponent("audio_mic.m4a") }
    public var telemetryURL: URL { bundleURL.appendingPathComponent("telemetry.jsonl") }
    public var cursorsDirectoryURL: URL { bundleURL.appendingPathComponent("cursors", isDirectory: true) }
    public var studioProjectURL: URL { bundleURL.appendingPathComponent("studio_project.json") }
    public var quickExportVideoURL: URL { bundleURL.appendingPathComponent("quick_export.mp4") }
    public var quickExportGIFURL: URL { bundleURL.appendingPathComponent("quick_export.gif") }
}

public enum BundleStoreError: Error, LocalizedError {
    case imageEncodingFailed
    case missingManifest(URL)
    case bundleCopyFailed

    public var errorDescription: String? {
        switch self {
        case .imageEncodingFailed: return "Failed to encode CGImage payload."
        case .missingManifest(let url): return "Missing manifest.json inside \(url.lastPathComponent)."
        case .bundleCopyFailed: return "Failed to export project bundle."
        }
    }
}

/// Low-level atomic `.lshot` & `.lshotrec` bundle serializer/deserializer.
public final class BundleStore: @unchecked Sendable {
    public let rootDirectory: URL
    public let capturesDirectory: URL
    public let recordingsDirectory: URL
    public let tempDragDirectory: URL

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public static let shared = BundleStore()

    public init(rootDirectory: URL? = nil) {
        let base: URL
        if let custom = rootDirectory {
            base = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            base = appSupport.appendingPathComponent("LShot/History", isDirectory: true)
        }
        self.rootDirectory = base
        self.capturesDirectory = base.appendingPathComponent("Captures", isDirectory: true)
        self.recordingsDirectory = base.appendingPathComponent("Recordings", isDirectory: true)
        self.tempDragDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LShotDragExports", isDirectory: true)

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        try? FileManager.default.createDirectory(at: capturesDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: tempDragDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Create & Load .lshot Image Bundles

    public func createImageBundle(
        manifest: CaptureManifest,
        compositeImage: CGImage,
        isolatedWindowImage: CGImage? = nil,
        tiles: [CGImage] = [],
        initialAnnotations: AnnotationDocument = AnnotationDocument()
    ) throws -> HistoryRecord {
        let bundleURL = capturesDirectory.appendingPathComponent("\(manifest.id.uuidString).lshot", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        var finalManifest = manifest
        try Self.writePNG(compositeImage, to: bundleURL.appendingPathComponent("composite.png"), backingScale: manifest.backingScaleFactor)

        if let isolated = isolatedWindowImage {
            try Self.writePNG(isolated, to: bundleURL.appendingPathComponent("window_isolated.png"), backingScale: manifest.backingScaleFactor)
            finalManifest.hasIsolatedWindowLayer = true
        }

        if !tiles.isEmpty {
            let tilesDir = bundleURL.appendingPathComponent("tiles", isDirectory: true)
            try FileManager.default.createDirectory(at: tilesDir, withIntermediateDirectories: true)
            var names: [String] = []
            for (idx, tile) in tiles.enumerated() {
                let name = String(format: "tile_%03d.png", idx)
                try Self.writePNG(tile, to: tilesDir.appendingPathComponent(name), backingScale: manifest.backingScaleFactor)
                names.append(name)
            }
            finalManifest.isTiledScrolling = true
            finalManifest.tileFilenames = names
        }

        let thumbSource = isolatedWindowImage ?? compositeImage
        try Self.writeThumbnailJPEG(thumbSource, maxDimension: 520, to: bundleURL.appendingPathComponent("preview_thumb.jpg"))

        try saveManifest(finalManifest, in: bundleURL)
        try saveAnnotations(initialAnnotations, in: bundleURL)

        let size = Self.directorySize(at: bundleURL)
        return HistoryRecord(manifest: finalManifest, bundleURL: bundleURL, byteSize: size)
    }

    public func prepareRecordingBundleURL(id: UUID = UUID()) throws -> URL {
        let bundleURL = recordingsDirectory.appendingPathComponent("\(id.uuidString).lshotrec", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleURL.appendingPathComponent("cursors", isDirectory: true), withIntermediateDirectories: true)
        return bundleURL
    }

    public func finalizeRecordingBundle(
        bundleURL: URL,
        manifest: CaptureManifest,
        project: StudioProject,
        previewFrame: CGImage?
    ) throws -> HistoryRecord {
        try saveManifest(manifest, in: bundleURL)
        try saveStudioProject(project, in: bundleURL)
        if let frame = previewFrame {
            try? Self.writeThumbnailJPEG(frame, maxDimension: 520, to: bundleURL.appendingPathComponent("preview_thumb.jpg"))
        }
        return HistoryRecord(manifest: manifest, bundleURL: bundleURL, byteSize: Self.directorySize(at: bundleURL))
    }

    public func loadRecord(at bundleURL: URL) throws -> HistoryRecord {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw BundleStoreError.missingManifest(bundleURL)
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try decoder.decode(CaptureManifest.self, from: data)
        return HistoryRecord(manifest: manifest, bundleURL: bundleURL, byteSize: Self.directorySize(at: bundleURL))
    }

    public func saveManifest(_ manifest: CaptureManifest, in bundleURL: URL) throws {
        let data = try encoder.encode(manifest)
        try data.write(to: bundleURL.appendingPathComponent("manifest.json"), options: .atomic)
    }

    public func loadAnnotations(in bundleURL: URL) -> AnnotationDocument {
        let url = bundleURL.appendingPathComponent("annotations.json")
        guard let data = try? Data(contentsOf: url),
              let doc = try? decoder.decode(AnnotationDocument.self, from: data) else {
            return AnnotationDocument()
        }
        return doc
    }

    public func saveAnnotations(_ doc: AnnotationDocument, in bundleURL: URL) throws {
        let data = try encoder.encode(doc)
        try data.write(to: bundleURL.appendingPathComponent("annotations.json"), options: .atomic)
    }

    public func loadStudioProject(in bundleURL: URL, fallbackDuration: Double = 5.0) -> StudioProject {
        let url = bundleURL.appendingPathComponent("studio_project.json")
        guard let data = try? Data(contentsOf: url),
              let project = try? decoder.decode(StudioProject.self, from: data) else {
            return StudioProject(duration: fallbackDuration)
        }
        return project
    }

    public func saveStudioProject(_ project: StudioProject, in bundleURL: URL) throws {
        let data = try encoder.encode(project)
        try data.write(to: bundleURL.appendingPathComponent("studio_project.json"), options: .atomic)
    }

    public func loadTelemetry(in bundleURL: URL) -> [TelemetrySample] {
        let url = bundleURL.appendingPathComponent("telemetry.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lineDecoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? lineDecoder.decode(TelemetrySample.self, from: data)
        }
    }

    public func appendTelemetry(_ samples: [TelemetrySample], in bundleURL: URL) throws {
        let url = bundleURL.appendingPathComponent("telemetry.jsonl")
        let lineEncoder = JSONEncoder()
        var chunk = Data()
        for s in samples {
            if let d = try? lineEncoder.encode(s) {
                chunk.append(d)
                chunk.append(0x0A)
            }
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: chunk)
        } else {
            try chunk.write(to: url, options: .atomic)
        }
    }

    public func exportProjectBundle(from record: HistoryRecord, to destinationURL: URL) throws {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.copyItem(at: record.bundleURL, to: destinationURL)
    }

    public func importProjectBundle(from externalBundleURL: URL) throws -> HistoryRecord {
        let loaded = try loadRecord(at: externalBundleURL)
        let targetDir = loaded.manifest.kind.isVideoOrGIF ? recordingsDirectory : capturesDirectory
        let ext = loaded.manifest.kind.isVideoOrGIF ? "lshotrec" : "lshot"
        var manifest = loaded.manifest
        manifest.id = UUID()
        let dest = targetDir.appendingPathComponent("\(manifest.id.uuidString).\(ext)", isDirectory: true)
        try FileManager.default.copyItem(at: externalBundleURL, to: dest)
        try saveManifest(manifest, in: dest)
        return try loadRecord(at: dest)
    }

    public func loadCGImage(at url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    // MARK: - Image IO Helpers

    public static func writePNG(_ image: CGImage, to url: URL, backingScale: Double = 2.0) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw BundleStoreError.imageEncodingFailed
        }
        let dpi = backingScale >= 1.9 ? 144.0 : 72.0
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw BundleStoreError.imageEncodingFailed
        }
    }

    public static func writeThumbnailJPEG(_ image: CGImage, maxDimension: Int, to url: URL) throws {
        let w = image.width
        let h = image.height
        let scale = min(1.0, Double(maxDimension) / Double(max(w, h, 1)))
        let outW = max(1, Int(Double(w) * scale))
        let outH = max(1, Int(Double(h) * scale))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw BundleStoreError.imageEncodingFailed
        }
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        guard let thumb = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw BundleStoreError.imageEncodingFailed
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82]
        CGImageDestinationAddImage(dest, thumb, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw BundleStoreError.imageEncodingFailed
        }
    }

    public static func directorySize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

public enum HistoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case screenshots
    case scrolling
    case recordings
    case gifs
    case starred

    public var id: String { rawValue }
}

/// Manages 30-day capture history, recently-closed restoration, and tiered multi-track disk quota cleanup (ADR-13).
@MainActor
public final class HistoryManager: ObservableObject {
    public static let shared = HistoryManager()

    @Published public private(set) var records: [HistoryRecord] = []
    @Published public private(set) var recentlyClosedIDs: [UUID] = []

    private let store: BundleStore

    public init(store: BundleStore = .shared) {
        self.store = store
        reloadFromDisk()
    }

    public func reloadFromDisk() {
        var loaded: [HistoryRecord] = []
        for dir in [store.capturesDirectory, store.recordingsDirectory] {
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for url in items where url.pathExtension == "lshot" || url.pathExtension == "lshotrec" {
                if let rec = try? store.loadRecord(at: url) {
                    loaded.append(rec)
                }
            }
        }
        loaded.sort { $0.manifest.createdAt > $1.manifest.createdAt }
        self.records = loaded
    }

    public func registerRecord(_ record: HistoryRecord) {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        NotificationCenter.default.post(name: .lshotHistoryDidChange, object: self)
    }

    public func refreshRecord(id: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == id }),
              let updated = try? store.loadRecord(at: records[idx].bundleURL) else { return }
        records[idx] = updated
        NotificationCenter.default.post(name: .lshotCaptureDidUpdate, object: self, userInfo: ["id": id])
    }

    public func record(for id: UUID) -> HistoryRecord? {
        records.first { $0.id == id }
    }

    public func markRecentlyClosed(id: UUID) {
        recentlyClosedIDs.removeAll { $0 == id }
        recentlyClosedIDs.insert(id, at: 0)
        if recentlyClosedIDs.count > 20 {
            recentlyClosedIDs.removeLast()
        }
    }

    public func popRecentlyClosed() -> HistoryRecord? {
        while let nextID = recentlyClosedIDs.first {
            recentlyClosedIDs.removeFirst()
            if let rec = record(for: nextID) {
                return rec
            }
        }
        return records.first
    }

    public func toggleStar(for id: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        records[idx].manifest.isStarred.toggle()
        try? store.saveManifest(records[idx].manifest, in: records[idx].bundleURL)
    }

    public func updateRecognizedText(_ text: String, for id: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        records[idx].manifest.recognizedTextSnippet = String(text.prefix(1000))
        try? store.saveManifest(records[idx].manifest, in: records[idx].bundleURL)
    }

    public func deleteRecord(id: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let url = records[idx].bundleURL
        try? FileManager.default.removeItem(at: url)
        records.remove(at: idx)
        NotificationCenter.default.post(name: .lshotHistoryDidChange, object: self)
    }

    public func filteredRecords(filter: HistoryFilter, query: String) -> [HistoryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return records.filter { rec in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = true
            case .screenshots: matchesFilter = [.area, .window, .fullscreen].contains(rec.manifest.kind)
            case .scrolling: matchesFilter = rec.manifest.kind == .scrolling
            case .recordings: matchesFilter = rec.manifest.kind == .recording
            case .gifs: matchesFilter = rec.manifest.kind == .gif
            case .starred: matchesFilter = rec.manifest.isStarred
            }
            guard matchesFilter else { return false }
            guard !trimmed.isEmpty else { return true }
            let appHit = rec.manifest.sourceAppName?.lowercased().contains(trimmed) ?? false
            let titleHit = rec.manifest.windowTitle?.lowercased().contains(trimmed) ?? false
            let ocrHit = rec.manifest.recognizedTextSnippet?.lowercased().contains(trimmed) ?? false
            return appHit || titleHit || ocrHit
        }
    }

    public var totalStorageBytes: Int64 {
        records.reduce(0) { $0 + $1.byteSize }
    }

    /// Executes ADR-13 tiered storage lifecycle cleanup:
    /// 1. Deletes unstarred expired captures (> `screenshotRetentionDays`, default 30d).
    /// 2. Slims raw multi-track video tracks (`screen_clean.mov`, `webcam.mov`, `telemetry.jsonl`) older than
    ///    `videoRawSlimDays` (default 7d) or when unstarred raw `.lshotrec` total exceeds `videoQuotaBytes` (LRU),
    ///    whenever `quick_export.mp4` or `quick_export.gif` exists.
    @discardableResult
    public func performLifecycleCleanup(
        now: Date = Date(),
        screenshotRetentionDays: Int? = nil,
        videoRawSlimDays: Int? = nil,
        videoQuotaGB: Double? = nil
    ) -> (deletedCount: Int, slimmedCount: Int) {
        let imgDays = screenshotRetentionDays ?? AppSettings.shared.screenshotRetentionDays
        let slimDays = videoRawSlimDays ?? AppSettings.shared.videoRawSlimDays
        let quotaBytes = Int64((videoQuotaGB ?? AppSettings.shared.videoQuotaGB) * 1_073_741_824.0)

        let imgCutoff = now.addingTimeInterval(-Double(imgDays) * 86400.0)
        let slimCutoff = now.addingTimeInterval(-Double(slimDays) * 86400.0)

        var deleted = 0
        var slimmed = 0

        // Pass 1: Expire old unstarred items
        for rec in records where !rec.manifest.isStarred {
            if rec.manifest.createdAt < imgCutoff {
                try? FileManager.default.removeItem(at: rec.bundleURL)
                deleted += 1
            } else if rec.manifest.kind.isVideoOrGIF,
                      !rec.manifest.isRawTracksSlimmed,
                      rec.manifest.createdAt < slimCutoff {
                if slimRawVideoTracks(for: rec) {
                    slimmed += 1
                }
            }
        }

        if deleted > 0 || slimmed > 0 {
            reloadFromDisk()
        }

        // Pass 2: Enforce total raw video quota via oldest-first LRU slimming
        var currentRawVideoBytes: Int64 = records
            .filter { $0.manifest.kind.isVideoOrGIF && !$0.manifest.isRawTracksSlimmed }
            .reduce(0) { $0 + $1.byteSize }

        if currentRawVideoBytes > quotaBytes {
            let candidates = records
                .filter { $0.manifest.kind.isVideoOrGIF && !$0.manifest.isStarred && !$0.manifest.isRawTracksSlimmed }
                .sorted { $0.manifest.createdAt < $1.manifest.createdAt }

            for rec in candidates where currentRawVideoBytes > quotaBytes {
                let before = rec.byteSize
                if slimRawVideoTracks(for: rec) {
                    let after = BundleStore.directorySize(at: rec.bundleURL)
                    currentRawVideoBytes -= max(0, before - after)
                    slimmed += 1
                }
            }
            if slimmed > 0 {
                reloadFromDisk()
            }
        }

        return (deleted, slimmed)
    }

    private func slimRawVideoTracks(for record: HistoryRecord) -> Bool {
        let hasExport = FileManager.default.fileExists(atPath: record.quickExportVideoURL.path)
            || FileManager.default.fileExists(atPath: record.quickExportGIFURL.path)
        guard hasExport else { return false }

        let rawFiles = [
            record.cleanScreenVideoURL,
            record.webcamVideoURL,
            record.systemAudioURL,
            record.micAudioURL,
            record.telemetryURL,
            record.cursorsDirectoryURL
        ]
        for url in rawFiles {
            try? FileManager.default.removeItem(at: url)
        }
        var updated = record.manifest
        updated.isRawTracksSlimmed = true
        try? store.saveManifest(updated, in: record.bundleURL)
        return true
    }
}

/// Synchronizes capture renders with `NSPasteboard` and notifies Quick Access Overlay cards on edits (ADR-06).
@MainActor
public final class ClipboardSyncBus {
    public static let shared = ClipboardSyncBus()

    public private(set) var lastSyncedCaptureID: UUID?

    public func copyImageToClipboard(_ cgImage: CGImage, backingScale: Double, captureID: UUID? = nil) {
        let effectiveScale = AppSettings.shared.keepRetina2x ? max(backingScale, 1.0) : 1.0
        let logicalSize = NSSize(
            width: Double(cgImage.width) / effectiveScale,
            height: Double(cgImage.height) / effectiveScale
        )
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = logicalSize

        let nsImage = NSImage(size: logicalSize)
        nsImage.addRepresentation(rep)

        let pb = NSPasteboard.general
        pb.clearContents()
        if let pngData = rep.representation(using: .png, properties: [:]) {
            pb.setData(pngData, forType: .png)
        }
        if let tiffData = nsImage.tiffRepresentation {
            pb.setData(tiffData, forType: .tiff)
        }
        lastSyncedCaptureID = captureID
    }

    public func copyFileURLToClipboard(_ fileURL: URL, captureID: UUID? = nil) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([fileURL as NSURL])
        lastSyncedCaptureID = captureID
    }
}
