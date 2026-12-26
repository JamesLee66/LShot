import Foundation
import AppKit
import SwiftUI
import LShotCore
import LShotGraphics

/// Manages the Capture History timeline browser window with 12-language instant hot-switch,
/// app/OCR search, type/starred filtering, and non-destructive `.lshot` / `.lshotrec` reopening.
@MainActor
public final class CaptureHistoryWindowManager {
    public static let shared = CaptureHistoryWindowManager()

    public var onOpenStudioRecord: ((HistoryRecord) -> Void)?
    public var onPinRecord: ((HistoryRecord) -> Void)?

    private var window: NSWindow?
    private var langObserver: Any?

    public init() {
        langObserver = NotificationCenter.default.addObserver(
            forName: .lshotLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.window?.title = LocalizationManager.shared.tr(.windowTitleHistory)
            }
        }
    }

    public func showHistoryWindow() {
        HistoryManager.shared.reloadFromDisk()
        if let existing = window {
            existing.title = LocalizationManager.shared.tr(.windowTitleHistory)
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = LocalizationManager.shared.tr(.windowTitleHistory)
        win.minSize = NSSize(width: 740, height: 480)
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: CaptureHistoryBrowserView(
            onEditRecord: { [weak self] rec in
                if rec.manifest.kind.isVideoOrGIF {
                    self?.onOpenStudioRecord?(rec)
                } else {
                    AnnotateWindowManager.shared.openEditor(for: rec)
                }
            },
            onPinRecord: { [weak self] rec in
                self?.onPinRecord?(rec)
            }
        ))
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

private struct CaptureHistoryBrowserView: View {
    let onEditRecord: (HistoryRecord) -> Void
    let onPinRecord: (HistoryRecord) -> Void

    @ObservedObject private var history = HistoryManager.shared
    @ObservedObject private var l10n = LocalizationManager.shared
    @State private var selectedFilter: HistoryFilter = .all
    @State private var searchQuery: String = ""

    private let columns = [
        GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 14)
    ]

    var body: some View {
        let _ = l10n.revision
        let items = history.filteredRecords(filter: selectedFilter, query: searchQuery)
        let usageStr = ByteCountFormatter.string(fromByteCount: history.totalStorageBytes, countStyle: .file)

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("", selection: $selectedFilter) {
                    Text(l10n.tr(.historyFilterAll)).tag(HistoryFilter.all)
                    Text(l10n.tr(.historyFilterScreenshots)).tag(HistoryFilter.screenshots)
                    Text(l10n.tr(.historyFilterScrolling)).tag(HistoryFilter.scrolling)
                    Text(l10n.tr(.historyFilterRecordings)).tag(HistoryFilter.recordings)
                    Text(l10n.tr(.historyFilterGIFs)).tag(HistoryFilter.gifs)
                    Text(l10n.tr(.historyFilterStarred)).tag(HistoryFilter.starred)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 520)

                Spacer()

                TextField(l10n.tr(.historySearchPlaceholder), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 250)
            }
            .padding(14)
            .background(.bar)

            Divider()

            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(l10n.tr(.historyEmptyState))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(items) { rec in
                            HistoryGridCardView(
                                record: rec,
                                onEdit: { onEditRecord(rec) },
                                onPin: { onPinRecord(rec) }
                            )
                        }
                    }
                    .padding(16)
                }
            }

            Divider()
            HStack {
                Text(l10n.tr(.historyStorageSummaryFormat, history.records.count, usageStr))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(l10n.tr(.settingsRunCleanupNow)) {
                    _ = history.performLifecycleCleanup()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

private struct HistoryGridCardView: View {
    let record: HistoryRecord
    let onEdit: () -> Void
    let onPin: () -> Void

    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var history = HistoryManager.shared

    var body: some View {
        let _ = l10n.revision
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let img = NSImage(contentsOf: record.previewThumbURL) {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                    }
                }
                .frame(height: 136)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .onTapGesture(count: 2) { onEdit() }

                Button {
                    history.toggleStar(for: record.id)
                } label: {
                    Image(systemName: record.manifest.isStarred ? "star.fill" : "star")
                        .foregroundStyle(record.manifest.isStarred ? .yellow : .white)
                        .padding(6)
                        .background(.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(6)
                .help(record.manifest.isStarred ? l10n.tr(.historyUnstarItem) : l10n.tr(.historyStarItem))
            }

            HStack {
                Text(record.manifest.sourceAppName ?? localizedKindTitle(record.manifest.kind))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(record.manifest.pixelWidth)×\(record.manifest.pixelHeight)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Text(l10n.relativeDateString(for: record.manifest.createdAt))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button(l10n.tr(.actionCopy)) {
                    if let cg = AnnotationRenderer.render(record: record, document: BundleStore.shared.loadAnnotations(in: record.bundleURL)) {
                        ClipboardSyncBus.shared.copyImageToClipboard(cg, backingScale: record.manifest.backingScaleFactor, captureID: record.id)
                    }
                }
                .controlSize(.small)

                Button(l10n.tr(.historyReopenLayers)) {
                    onEdit()
                }
                .controlSize(.small)

                if !record.manifest.kind.isVideoOrGIF {
                    Button {
                        onPin()
                    } label: {
                        Image(systemName: "pin")
                    }
                    .controlSize(.small)
                    .help(l10n.tr(.actionPin))
                }

                Spacer()

                Button(role: .destructive) {
                    history.deleteRecord(id: record.id)
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .help(l10n.tr(.actionDelete))
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func localizedKindTitle(_ kind: CaptureKind) -> String {
        switch kind {
        case .area: return l10n.tr(.menuCaptureArea)
        case .window: return l10n.tr(.menuCaptureWindow)
        case .fullscreen: return l10n.tr(.menuCaptureFullscreen)
        case .scrolling: return l10n.tr(.menuScrollingCapture)
        case .recording: return l10n.tr(.menuRecordScreen)
        case .gif: return l10n.tr(.menuRecordGIF)
        }
    }
}
