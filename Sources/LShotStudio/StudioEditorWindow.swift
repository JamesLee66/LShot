import Foundation
import Combine
import AppKit
import SwiftUI
import AVFoundation
import LShotCore
import LShotGraphics
import LShotRecording

/// Manages LShot Studio Mode non-linear video editor windows with instant 12-language hot-switching.
@MainActor
public final class StudioWindowManager {
    public static let shared = StudioWindowManager()

    private var openWindows: [UUID: NSWindow] = [:]
    private var langObserver: Any?

    public init() {
        langObserver = NotificationCenter.default.addObserver(
            forName: .lshotLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                let title = LocalizationManager.shared.tr(.windowTitleStudio)
                for win in self?.openWindows.values ?? [:].values {
                    win.title = title
                }
            }
        }
    }

    public func openStudio(for record: HistoryRecord) {
        if let existing = openWindows[record.id] {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let vm = StudioEditorViewModel(record: record)
        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1240, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = LocalizationManager.shared.tr(.windowTitleStudio)
        win.minSize = NSSize(width: 960, height: 660)
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: StudioEditorWorkbenchView(vm: vm))

        openWindows[record.id] = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Studio Editor ViewModel

@MainActor
public final class StudioEditorViewModel: ObservableObject {
    public let record: HistoryRecord
    @Published public var project: StudioProject {
        didSet {
            try? BundleStore.shared.saveStudioProject(project, in: record.bundleURL)
            requestPreviewFrameRender()
        }
    }
    @Published public var playheadOutputTime: Double = 0 {
        didSet { requestPreviewFrameRender() }
    }
    @Published public var isPlayingPreview: Bool = false
    @Published public var selectedZoomBlockID: UUID?
    @Published public var selectedSegmentID: UUID?
    @Published public private(set) var previewCGImage: CGImage?
    @Published public private(set) var isExporting: Bool = false
    @Published public private(set) var exportProgress: Double = 0

    public let telemetry: [TelemetrySample]
    public let systemWaveform: [Float]
    public let micWaveform: [Float]

    private let screenGenerator: AVAssetImageGenerator?
    private let webcamGenerator: AVAssetImageGenerator?
    private let cursorSprite: CGImage?
    private var playbackTimer: Timer?
    private var renderTask: Task<Void, Never>?

    public init(record: HistoryRecord) {
        self.record = record
        let fallbackDur = record.manifest.durationSeconds ?? 5.0
        let proj = BundleStore.shared.loadStudioProject(in: record.bundleURL, fallbackDuration: fallbackDur)
        self.project = proj
        self.telemetry = BundleStore.shared.loadTelemetry(in: record.bundleURL)
        self.cursorSprite = BundleStore.shared.loadCGImage(at: record.cursorsDirectoryURL.appendingPathComponent("arrow.png"))
        self.systemWaveform = StudioMotionSolver.extractAudioWaveform(from: record.systemAudioURL)
        self.micWaveform = StudioMotionSolver.extractAudioWaveform(from: record.micAudioURL)

        if FileManager.default.fileExists(atPath: record.cleanScreenVideoURL.path) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: record.cleanScreenVideoURL))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1440, height: 1440)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.03, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.03, preferredTimescale: 600)
            self.screenGenerator = gen
        } else {
            self.screenGenerator = nil
        }

        if FileManager.default.fileExists(atPath: record.webcamVideoURL.path) {
            let wgen = AVAssetImageGenerator(asset: AVURLAsset(url: record.webcamVideoURL))
            wgen.appliesPreferredTrackTransform = true
            wgen.maximumSize = CGSize(width: 480, height: 480)
            self.webcamGenerator = wgen
        } else {
            self.webcamGenerator = nil
        }

        self.selectedSegmentID = proj.segments.first?.id
        self.selectedZoomBlockID = proj.zoomBlocks.first?.id
        requestPreviewFrameRender()
    }

    public func togglePlayPause() {
        isPlayingPreview.toggle()
        playbackTimer?.invalidate()
        if isPlayingPreview {
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlayingPreview else { return }
                    let next = self.playheadOutputTime + (1.0 / 24.0)
                    if next >= self.project.totalOutputDuration {
                        self.playheadOutputTime = 0
                        self.isPlayingPreview = false
                        self.playbackTimer?.invalidate()
                    } else {
                        self.playheadOutputTime = next
                    }
                }
            }
        }
    }

    public func autoDetectSmartZooms() {
        project.zoomBlocks = AutoZoomClusterGenerator.detectZoomBlocks(from: telemetry, duration: project.duration)
        selectedZoomBlockID = project.zoomBlocks.first?.id
    }

    public func addZoomBlockAtPlayhead() {
        let srcTime = StudioMotionSolver.mapOutputTimeToSourceTime(playheadOutputTime, segments: project.segments)
        let block = StudioZoomBlock(
            startTime: max(0, srcTime - 0.1),
            endTime: min(project.duration, srcTime + 1.8),
            scale: 1.85,
            mode: .followCursor
        )
        project.zoomBlocks.append(block)
        project.zoomBlocks.sort { $0.startTime < $1.startTime }
        selectedZoomBlockID = block.id
    }

    public func deleteSelectedZoomBlock() {
        guard let id = selectedZoomBlockID else { return }
        project.zoomBlocks.removeAll { $0.id == id }
        selectedZoomBlockID = project.zoomBlocks.first?.id
    }

    public func splitAtPlayhead() {
        project.segments = StudioMotionSolver.splitSegments(project.segments, atOutputTime: playheadOutputTime)
    }

    public func toggleCutOnSelectedSegment() {
        guard let id = selectedSegmentID,
              let idx = project.segments.firstIndex(where: { $0.id == id }) else { return }
        // Keep at least one active segment
        let activeCount = project.segments.filter { !$0.isCut }.count
        if !project.segments[idx].isCut && activeCount <= 1 { return }
        project.segments[idx].isCut.toggle()
        playheadOutputTime = min(playheadOutputTime, project.totalOutputDuration)
    }

    public func export(asGIF: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FilenameTemplateEngine.formatFilename(
            template: AppSettings.shared.filenameTemplate,
            date: record.manifest.createdAt,
            appName: record.manifest.sourceAppName,
            kind: asGIF ? .gif : .recording,
            keepRetina2xTag: false,
            fileExtension: asGIF ? "gif" : "mp4"
        )
        guard panel.runModal() == .OK, let dst = panel.url else { return }

        isExporting = true
        exportProgress = 0.02
        let rec = record
        let proj = project

        Task {
            do {
                try await StudioOfflineExporter.export(record: rec, project: proj, to: dst, asGIF: asGIF) { prog in
                    Task { @MainActor in
                        self.exportProgress = prog
                    }
                }
                await MainActor.run {
                    self.isExporting = false
                    HistoryManager.shared.refreshRecord(id: rec.id)
                    if AppSettings.shared.autoCopyToClipboard {
                        ClipboardSyncBus.shared.copyFileURLToClipboard(dst, captureID: rec.id)
                    }
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                }
            }
        }
    }

    private func requestPreviewFrameRender() {
        renderTask?.cancel()
        let tOut = playheadOutputTime
        let proj = project
        let tel = telemetry
        let gen = screenGenerator
        let wgen = webcamGenerator
        let sprite = cursorSprite
        let scale = record.manifest.backingScaleFactor
        let thumbFallbackURL = record.previewThumbURL

        renderTask = Task {
            let tSrc = StudioMotionSolver.mapOutputTimeToSourceTime(tOut, segments: proj.segments)
            let cm = CMTime(seconds: tSrc, preferredTimescale: 600)
            let rawCG: CGImage?
            if let gen, let (img, _) = try? await gen.image(at: cm) {
                rawCG = img
            } else {
                rawCG = BundleStore.shared.loadCGImage(at: thumbFallbackURL)
            }
            guard !Task.isCancelled, let rawCG else { return }
            let camCG = try? await wgen?.image(at: cm).image
            let comp = StudioFrameCompositor.compositeFrame(
                cleanScreenFrame: rawCG,
                webcamFrame: camCG,
                cursorSprite: sprite,
                sourceTime: tSrc,
                project: proj,
                telemetry: tel,
                backingScale: scale
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.previewCGImage = comp
            }
        }
    }
}

// MARK: - SwiftUI Studio Mode Workbench (Canvas + Inspector + Multi-Track Waveform Timeline)

private struct StudioEditorWorkbenchView: View {
    @ObservedObject var vm: StudioEditorViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                previewStage
                Divider()
                studioInspector
                    .frame(width: 315)
            }
            Divider()
            multiTrackTimeline
                .frame(height: 235)
        }
    }

    private var previewStage: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let cg = vm.previewCGImage {
                        let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .shadow(radius: 10)
                            .overlay(manualZoomDragOverlay(in: geo.size))
                            .padding(18)
                    }
                }
            }

            HStack(spacing: 14) {
                Button {
                    vm.togglePlayPause()
                } label: {
                    Image(systemName: vm.isPlayingPreview ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                }
                .keyboardShortcut(.space, modifiers: [])

                Text(String(format: "%.2fs / %.2fs", vm.playheadOutputTime, vm.project.totalOutputDuration))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                if vm.isExporting {
                    ProgressView(value: vm.exportProgress)
                        .frame(width: 140)
                    Text(l10n.tr(.statusExporting)).font(.caption)
                } else {
                    Button(l10n.tr(.studioExportGIF)) { vm.export(asGIF: true) }
                    Button(l10n.tr(.studioExportVideo)) { vm.export(asGIF: false) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    @ViewBuilder
    private func manualZoomDragOverlay(in stageSize: CGSize) -> some View {
        if let zID = vm.selectedZoomBlockID,
           let idx = vm.project.zoomBlocks.firstIndex(where: { $0.id == zID }),
           case let .manual(center) = vm.project.zoomBlocks[idx].mode {
            Circle()
                .strokeBorder(Color.yellow, lineWidth: 2.5)
                .background(Circle().fill(Color.yellow.opacity(0.25)))
                .frame(width: 34, height: 34)
                .position(
                    x: max(20, min(stageSize.width - 20, center.x * stageSize.width)),
                    y: max(20, min(stageSize.height - 20, center.y * stageSize.height))
                )
                .gesture(
                    DragGesture().onChanged { val in
                        let nx = min(max(val.location.x / max(stageSize.width, 1), 0.05), 0.95)
                        let ny = min(max(val.location.y / max(stageSize.height, 1), 0.05), 0.95)
                        vm.project.zoomBlocks[idx].mode = .manual(normalizedCenter: CGPoint(x: nx, y: ny))
                    }
                )
        }
    }

    private var studioInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 1. Smart Zooms
                GroupBox(l10n.tr(.studioSmartZoomTrack)) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button(l10n.tr(.studioAutoGenerateZooms)) { vm.autoDetectSmartZooms() }
                                .controlSize(.small)
                            Button(l10n.tr(.studioAddZoomBlock)) { vm.addZoomBlockAtPlayhead() }
                                .controlSize(.small)
                            if vm.selectedZoomBlockID != nil {
                                Button(role: .destructive) { vm.deleteSelectedZoomBlock() } label: {
                                    Image(systemName: "trash")
                                }
                                .controlSize(.small)
                            }
                        }

                        if let zID = vm.selectedZoomBlockID,
                           let idx = vm.project.zoomBlocks.firstIndex(where: { $0.id == zID }) {
                            let isManual: Bool = {
                                if case .manual = vm.project.zoomBlocks[idx].mode { return true }
                                return false
                            }()

                            Picker("", selection: Binding(
                                get: { isManual },
                                set: { manual in
                                    vm.project.zoomBlocks[idx].mode = manual
                                        ? .manual(normalizedCenter: CGPoint(x: 0.5, y: 0.5))
                                        : .followCursor
                                }
                            )) {
                                Text(l10n.tr(.studioZoomFollowCursor)).tag(false)
                                Text(l10n.tr(.studioZoomManualFrame)).tag(true)
                            }
                            .pickerStyle(.segmented)

                            HStack {
                                Text(l10n.tr(.studioZoomScale)).font(.caption)
                                Slider(value: $vm.project.zoomBlocks[idx].scale, in: 1.20...3.0)
                                Text(String(format: "%.1fx", vm.project.zoomBlocks[idx].scale))
                                    .font(.caption.monospacedDigit())
                            }
                        }
                    }
                    .padding(4)
                }

                // 2. Cursor Smoothing, Scale & Cinematic Motion Blur
                GroupBox(l10n.tr(.studioCursorSection)) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(l10n.tr(.studioCursorScale)).font(.caption)
                            Slider(value: $vm.project.cursorScale, in: 1.0...3.0)
                        }
                        HStack {
                            Text(l10n.tr(.studioCursorSmoothing)).font(.caption)
                            Slider(value: $vm.project.cursorSmoothing, in: 0.0...1.0)
                        }
                        Toggle(l10n.tr(.studioCursorAutoHide), isOn: $vm.project.autoHideIdleCursor)
                            .font(.caption)
                        Toggle(l10n.tr(.studioClickRipple), isOn: $vm.project.showClickRipples)
                            .font(.caption)

                        Picker(l10n.tr(.studioMotionBlur), selection: $vm.project.motionBlur) {
                            Text(l10n.tr(.studioBlurOff)).tag(MotionBlurLevel.off)
                            Text(l10n.tr(.studioBlurSubtle)).tag(MotionBlurLevel.subtle)
                            Text(l10n.tr(.studioBlurBalanced)).tag(MotionBlurLevel.balanced)
                            Text(l10n.tr(.studioBlurCinematic)).tag(MotionBlurLevel.cinematic)
                        }
                        .font(.caption)
                    }
                    .padding(4)
                }

                // 3. Background & Output Aspect Ratio
                GroupBox(l10n.tr(.toolBackground)) {
                    VStack(alignment: .leading, spacing: 8) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 4), spacing: 5) {
                            ForEach(GradientPresetID.allCases.prefix(8)) { preset in
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(LinearGradient(
                                        colors: preset.gradientStops.map { Color(nsColor: $0.nsColor) },
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ))
                                    .frame(height: 22)
                                    .onTapGesture {
                                        vm.project.backgroundStyle.windowBackdropMode = .styled
                                        vm.project.backgroundStyle.fillStyle = .gradient(preset)
                                        if vm.project.backgroundStyle.padding < 12 {
                                            vm.project.backgroundStyle.padding = 48
                                        }
                                    }
                            }
                        }

                        HStack {
                            Text(l10n.tr(.bgPadding)).font(.caption)
                            Slider(value: $vm.project.backgroundStyle.padding, in: 0...140)
                        }
                        HStack {
                            Text(l10n.tr(.bgCornerRadius)).font(.caption)
                            Slider(value: $vm.project.backgroundStyle.cornerRadius, in: 0...36)
                        }
                        Picker(l10n.tr(.bgAspectRatio), selection: $vm.project.outputAspectRatio) {
                            ForEach(AspectRatioPreset.allCases) { r in
                                Text(r == .auto ? l10n.tr(.bgRatioAuto) : r.rawValue).tag(r)
                            }
                        }
                        .font(.caption)
                    }
                    .padding(4)
                }

                // 4. Webcam PIP & Keystrokes & Dual Audio Mixer
                GroupBox(l10n.tr(.studioWebcamSection)) {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(l10n.tr(.recWebcam), isOn: $vm.project.webcam.isEnabled).font(.caption)
                        Picker("", selection: $vm.project.webcam.shape) {
                            Text(l10n.tr(.studioWebcamShapeCircle)).tag(WebcamShapeStyle.circle)
                            Text(l10n.tr(.studioWebcamShapeSquircle)).tag(WebcamShapeStyle.squircle)
                        }
                        .pickerStyle(.segmented)
                        Toggle(l10n.tr(.studioWebcamAutoDuck), isOn: $vm.project.webcam.autoDuckDuringZoom).font(.caption)
                        Toggle(l10n.tr(.studioKeystrokesSection), isOn: $vm.project.keystrokes.isEnabled).font(.caption)
                    }
                    .padding(4)
                }

                GroupBox(l10n.tr(.studioAudioMixer)) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(l10n.tr(.studioSystemVolume)).font(.caption)
                            Slider(value: $vm.project.systemAudioGain, in: 0...2.0)
                        }
                        HStack {
                            Text(l10n.tr(.studioMicVolume)).font(.caption)
                            Slider(value: $vm.project.micAudioGain, in: 0...2.0)
                        }
                    }
                    .padding(4)
                }
            }
            .padding(12)
        }
    }

    private var multiTrackTimeline: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Timeline toolbar: Scrubber + Split & Cut + Segment Speed Ramp (1x ~ 8x)
            HStack(spacing: 12) {
                Button {
                    vm.splitAtPlayhead()
                } label: {
                    Label(l10n.tr(.studioTimelineSplitCut), systemImage: "scissors")
                }
                .controlSize(.small)

                if let segID = vm.selectedSegmentID,
                   let idx = vm.project.segments.firstIndex(where: { $0.id == segID }) {
                    Button(vm.project.segments[idx].isCut ? l10n.tr(.actionUndo) : l10n.tr(.actionDelete)) {
                        vm.toggleCutOnSelectedSegment()
                    }
                    .controlSize(.small)

                    HStack(spacing: 4) {
                        Text(l10n.tr(.studioTimelineSpeed)).font(.caption)
                        ForEach([1.0, 2.0, 4.0, 8.0], id: \.self) { spd in
                            Button("\(Int(spd))x") {
                                vm.project.segments[idx].speedMultiplier = spd
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        }
                    }
                }

                Spacer()
                Slider(value: $vm.playheadOutputTime, in: 0...max(0.1, vm.project.totalOutputDuration))
                    .frame(width: 340)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            // Track 1: Video Segments
            HStack(spacing: 4) {
                ForEach(vm.project.segments) { seg in
                    let isSel = (vm.selectedSegmentID == seg.id)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(seg.isCut ? Color.red.opacity(0.22) : Color.blue.opacity(isSel ? 0.55 : 0.32))
                        .overlay(
                            Text(seg.isCut ? l10n.tr(.actionDelete) : String(format: "%.1fs · %.0fx", seg.effectiveDuration, seg.speedMultiplier))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        )
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isSel ? Color.white : Color.clear, lineWidth: 1.5))
                        .frame(height: 36)
                        .onTapGesture { vm.selectedSegmentID = seg.id }
                }
            }
            .padding(.horizontal, 14)

            // Track 2: Smart Zoom Blocks
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text(l10n.tr(.studioSmartZoomTrack))
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                    ForEach(vm.project.zoomBlocks) { zb in
                        let sel = (vm.selectedZoomBlockID == zb.id)
                        Button {
                            vm.selectedZoomBlockID = zb.id
                        } label: {
                            Text(String(format: "🔍 %.1fx (%.1f–%.1fs)", zb.scale, zb.startTime, zb.endTime))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(sel ? Color.purple : Color.purple.opacity(0.28), in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }

            // Track 3 & 4: Dual System Audio & Microphone Waveforms
            WaveformStripView(title: l10n.tr(.recSystemAudio), peaks: vm.systemWaveform, color: .cyan)
                .frame(height: 26)
                .padding(.horizontal, 14)
            WaveformStripView(title: l10n.tr(.recMicrophone), peaks: vm.micWaveform, color: .green)
                .frame(height: 26)
                .padding(.horizontal, 14)
        }
        .background(.bar)
    }
}

private struct WaveformStripView: View {
    let title: String
    let peaks: [Float]
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)

            GeometryReader { geo in
                let bars = peaks.isEmpty ? Array(repeating: Float(0.06), count: 80) : peaks
                let barW = max(1.5, (geo.size.width / CGFloat(bars.count)) - 1.5)
                HStack(alignment: .center, spacing: 1.5) {
                    ForEach(bars.indices, id: \.self) { idx in
                        Capsule()
                            .fill(color.opacity(0.75))
                            .frame(width: barW, height: max(3, geo.size.height * CGFloat(bars[idx])))
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }
}
