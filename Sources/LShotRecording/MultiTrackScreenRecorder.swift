import Foundation
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import AVFoundation
import ScreenCaptureKit
import AppKit
import LShotCore
import LShotGraphics

public enum RecordingTargetSpec: Sendable {
    case area(cocoaRect: CGRect)
    case window(windowID: CGWindowID)
    case fullscreen(displayID: CGDirectDisplayID?)
}

public struct RecordingSessionConfig: Sendable {
    public var target: RecordingTargetSpec
    public var preferGIFOutput: Bool
    public var frameRate: Int
    public var recordSystemAudio: Bool
    public var microphoneDeviceID: String?
    public var webcamDeviceID: String?
    public var highlightClicks: Bool
    public var showKeystrokes: Bool

    public init(
        target: RecordingTargetSpec,
        preferGIFOutput: Bool = false,
        frameRate: Int = 60,
        recordSystemAudio: Bool = true,
        microphoneDeviceID: String? = nil,
        webcamDeviceID: String? = nil,
        highlightClicks: Bool = true,
        showKeystrokes: Bool = true
    ) {
        self.target = target
        self.preferGIFOutput = preferGIFOutput
        self.frameRate = frameRate
        self.recordSystemAudio = recordSystemAudio
        self.microphoneDeviceID = microphoneDeviceID
        self.webcamDeviceID = webcamDeviceID
        self.highlightClicks = highlightClicks
        self.showKeystrokes = showKeystrokes
    }
}

/// ADR-08 Multi-Track Lossless Sidecar Screen Recorder (`.lshotrec`).
/// Records clean un-cursored HEVC screen video (`showsCursor = false`), separated system audio, separated mic audio,
/// separated webcam video, and a 120Hz mouse/cursor-shape/keystroke JSONL telemetry sidecar synchronized to HostTime.
@MainActor
public final class MultiTrackScreenRecorder: NSObject, ObservableObject {
    public static let shared = MultiTrackScreenRecorder()

    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var elapsedSeconds: Double = 0
    @Published public private(set) var latestKeystrokeLabel: String?
    @Published public var isLivePenEnabled: Bool = false {
        didSet { onLivePenToggled?(isLivePenEnabled) }
    }

    public var onRecordingFinished: ((HistoryRecord) -> Void)?
    public var onLivePenToggled: ((Bool) -> Void)?

    private var activeBundleURL: URL?
    private var activeConfig: RecordingSessionConfig?
    private var captureAreaCocoaRect: CGRect = .zero
    private var backingScale: Double = 2.0
    private var pixelWidth: Int = 1920
    private var pixelHeight: Int = 1080
    private var sourceAppName: String?

    private var scStream: SCStream?
    private var streamOutputProxy: StreamSampleRouter?
    private var webcamRecorder: DedicatedWebcamRecorder?
    private var legacyMicRecorder: DedicatedMicrophoneRecorder?
    private var telemetrySampler: HighFreqTelemetrySampler?
    private var elapsedTimer: Timer?
    private var firstPreviewFrame: CGImage?

    public override init() {
        super.init()
    }

    public static func availableMicrophones() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.microphone, .external]
        } else {
            types = [.builtInMicrophone, .externalUnknown]
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    public static func availableCameras() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.builtInWideAngleCamera, .external, .continuityCamera]
        } else {
            types = [.builtInWideAngleCamera, .externalUnknown]
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    public func startRecording(
        config: RecordingSessionConfig,
        excludedWindowNumbers: [Int] = []
    ) async throws {
        guard !isRecording else { return }

        let recID = UUID()
        let bundleURL = try BundleStore.shared.prepareRecordingBundleURL(id: recID)
        self.activeBundleURL = bundleURL
        self.activeConfig = config
        self.firstPreviewFrame = nil
        self.elapsedSeconds = 0
        self.isPaused = false

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let primaryH = NSScreen.screens.first?.frame.height ?? 1080

        let filter: SCContentFilter
        let streamCfg = SCStreamConfiguration()

        switch config.target {
        case .window(let windowID):
            guard let win = content.windows.first(where: { $0.windowID == windowID }) else {
                throw NSError(domain: "LShotRecording", code: 404, userInfo: [NSLocalizedDescriptionKey: "Target window unavailable"])
            }
            let scale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
            self.backingScale = scale
            self.pixelWidth = max(16, Int(round(win.frame.width * scale)) & ~1)
            self.pixelHeight = max(16, Int(round(win.frame.height * scale)) & ~1)
            self.sourceAppName = win.owningApplication?.applicationName
            self.captureAreaCocoaRect = CGRect(
                x: win.frame.minX,
                y: primaryH - win.frame.maxY,
                width: win.frame.width,
                height: win.frame.height
            )
            filter = SCContentFilter(desktopIndependentWindow: win)

        case .area(let cocoaRect):
            let matchedScreen = NSScreen.screens.max(by: {
                $0.frame.intersection(cocoaRect).width * $0.frame.intersection(cocoaRect).height <
                $1.frame.intersection(cocoaRect).width * $1.frame.intersection(cocoaRect).height
            }) ?? NSScreen.main ?? NSScreen.screens.first!
            let dispID = (matchedScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            guard let scDisplay = content.displays.first(where: { $0.displayID == dispID }) ?? content.displays.first else {
                throw NSError(domain: "LShotRecording", code: 405, userInfo: nil)
            }
            let scale = Double(matchedScreen.backingScaleFactor)
            self.backingScale = scale
            let clipped = cocoaRect.intersection(matchedScreen.frame)
            self.captureAreaCocoaRect = clipped
            self.pixelWidth = max(16, Int(round(clipped.width * scale)) & ~1)
            self.pixelHeight = max(16, Int(round(clipped.height * scale)) & ~1)

            // Quartz rect relative to scDisplay
            let localX = clipped.minX - matchedScreen.frame.minX
            let localTopY = matchedScreen.frame.maxY - clipped.maxY
            streamCfg.sourceRect = CGRect(x: localX, y: localTopY, width: clipped.width, height: clipped.height)

            let excludedSCWindows = content.windows.filter { excludedWindowNumbers.contains(Int($0.windowID)) }
            filter = SCContentFilter(display: scDisplay, excludingApplications: [], exceptingWindows: excludedSCWindows)

        case .fullscreen(let explicitID):
            let screen = NSScreen.screens.first(where: {
                guard let explicitID else { return $0 == NSScreen.main }
                return ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == explicitID
            }) ?? NSScreen.main ?? NSScreen.screens.first!
            let dispID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            guard let scDisplay = content.displays.first(where: { $0.displayID == dispID }) ?? content.displays.first else {
                throw NSError(domain: "LShotRecording", code: 406, userInfo: nil)
            }
            let scale = Double(screen.backingScaleFactor)
            self.backingScale = scale
            self.captureAreaCocoaRect = screen.frame
            self.pixelWidth = max(16, Int(round(screen.frame.width * scale)) & ~1)
            self.pixelHeight = max(16, Int(round(screen.frame.height * scale)) & ~1)

            let excludedSCWindows = content.windows.filter { excludedWindowNumbers.contains(Int($0.windowID)) }
            filter = SCContentFilter(display: scDisplay, excludingApplications: [], exceptingWindows: excludedSCWindows)
        }

        // Clean un-cursored high-bitrate screen configuration (ADR-08)
        streamCfg.width = pixelWidth
        streamCfg.height = pixelHeight
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.frameRate, 15)))
        streamCfg.showsCursor = false
        streamCfg.scalesToFit = false
        streamCfg.queueDepth = 6
        streamCfg.capturesAudio = config.recordSystemAudio
        streamCfg.sampleRate = 48_000
        streamCfg.channelCount = 2

        let requestedMicID = (config.microphoneDeviceID?.isEmpty == false) ? config.microphoneDeviceID : nil
        var useSCStreamMic = false
        if #available(macOS 15.0, *) {
            if let micID = requestedMicID {
                streamCfg.captureMicrophone = true
                streamCfg.microphoneCaptureDeviceID = micID
                useSCStreamMic = true
            } else {
                streamCfg.captureMicrophone = false
            }
        }

        let proxy = try StreamSampleRouter(
            bundleURL: bundleURL,
            width: pixelWidth,
            height: pixelHeight,
            enableSystemAudio: config.recordSystemAudio,
            enableMicAudio: useSCStreamMic
        ) { [weak self] firstCG in
            Task { @MainActor in
                if self?.firstPreviewFrame == nil {
                    self?.firstPreviewFrame = firstCG
                }
            }
        }
        self.streamOutputProxy = proxy

        let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
        let videoQueue = DispatchQueue(label: "com.lshot.rec.video", qos: .userInteractive)
        let audioQueue = DispatchQueue(label: "com.lshot.rec.audio", qos: .userInteractive)
        try stream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: videoQueue)
        if config.recordSystemAudio {
            try stream.addStreamOutput(proxy, type: .audio, sampleHandlerQueue: audioQueue)
        }
        if #available(macOS 15.0, *), useSCStreamMic {
            try stream.addStreamOutput(proxy, type: .microphone, sampleHandlerQueue: audioQueue)
        } else if let micID = requestedMicID {
            let micRec = DedicatedMicrophoneRecorder(
                deviceID: micID,
                outputURL: bundleURL.appendingPathComponent("audio_mic.m4a")
            )
            try? micRec.start()
            self.legacyMicRecorder = micRec
        }

        // Optional independent Webcam track (`webcam.mov`)
        if let camID = config.webcamDeviceID, !camID.isEmpty {
            let camRec = DedicatedWebcamRecorder(deviceID: camID, outputURL: bundleURL.appendingPathComponent("webcam.mov"))
            try? camRec.start()
            self.webcamRecorder = camRec
        }

        // Start 120Hz Telemetry & Cursor Snapshot Sidecar
        let sampler = HighFreqTelemetrySampler(
            bundleURL: bundleURL,
            captureCocoaRect: captureAreaCocoaRect,
            recordClicks: config.highlightClicks,
            recordKeystrokes: config.showKeystrokes
        ) { [weak self] keyLabel in
            Task { @MainActor in
                self?.latestKeystrokeLabel = keyLabel
            }
        }
        sampler.start()
        self.telemetrySampler = sampler

        SoundEffectsPlayer.play(.recordStart)
        try await stream.startCapture()
        self.scStream = stream
        self.isRecording = true

        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, !self.isPaused else { return }
                self.elapsedSeconds += 0.25
            }
        }
    }

    public func togglePause() {
        guard isRecording else { return }
        isPaused.toggle()
        streamOutputProxy?.setPaused(isPaused)
        webcamRecorder?.setPaused(isPaused)
        legacyMicRecorder?.setPaused(isPaused)
        telemetrySampler?.setPaused(isPaused)
    }

    public func cancelAndDiscard() async {
        guard isRecording else { return }
        await teardownActiveCapture()
        if let url = activeBundleURL {
            try? FileManager.default.removeItem(at: url)
        }
        activeBundleURL = nil
    }

    public func stopAndFinalize() async {
        guard isRecording, let bundleURL = activeBundleURL, let config = activeConfig else { return }
        let recordedDuration = max(0.5, elapsedSeconds)
        await teardownActiveCapture()
        SoundEffectsPlayer.play(.recordStop)

        let id = UUID(uuidString: bundleURL.deletingPathExtension().lastPathComponent) ?? UUID()
        let kind: CaptureKind = config.preferGIFOutput ? .gif : .recording
        let manifest = CaptureManifest(
            id: id,
            kind: kind,
            sourceAppName: sourceAppName,
            backingScaleFactor: backingScale,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            durationSeconds: recordedDuration
        )

        var studioProj = StudioProject(
            duration: recordedDuration,
            frameRate: config.frameRate,
            showClickRipples: config.highlightClicks,
            webcam: WebcamStudioConfig(isEnabled: config.webcamDeviceID != nil),
            keystrokes: KeystrokeStudioConfig(isEnabled: config.showKeystrokes),
            backgroundStyle: BackgroundStyle(windowBackdropMode: .transparent, fillStyle: .none, padding: 0, cornerRadius: 0, shadowIntensity: 0)
        )

        // Pre-populate automatic Smart Zoom keyframes from click clusters in telemetry
        let samples = BundleStore.shared.loadTelemetry(in: bundleURL)
        studioProj.zoomBlocks = AutoZoomClusterGenerator.detectZoomBlocks(from: samples, duration: recordedDuration)

        if let record = try? BundleStore.shared.finalizeRecordingBundle(
            bundleURL: bundleURL,
            manifest: manifest,
            project: studioProj,
            previewFrame: firstPreviewFrame
        ) {
            // Generate fast default quick_export.mp4 or quick_export.gif for immediate Quick Access drag-out
            await QuickDefaultRecordingCompositor.generateDefaultQuickExport(for: record, asGIF: config.preferGIFOutput)
            let refreshed = (try? BundleStore.shared.loadRecord(at: bundleURL)) ?? record
            HistoryManager.shared.registerRecord(refreshed)
            if AppSettings.shared.autoCopyToClipboard {
                let targetURL = config.preferGIFOutput ? refreshed.quickExportGIFURL : refreshed.quickExportVideoURL
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    ClipboardSyncBus.shared.copyFileURLToClipboard(targetURL, captureID: refreshed.id)
                }
            }
            onRecordingFinished?(refreshed)
        }
        activeBundleURL = nil
    }

    private func teardownActiveCapture() async {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        telemetrySampler?.stop()
        telemetrySampler = nil

        if let stream = scStream {
            try? await stream.stopCapture()
        }
        scStream = nil

        await streamOutputProxy?.finishWriting()
        streamOutputProxy = nil

        await webcamRecorder?.stop()
        webcamRecorder = nil

        await legacyMicRecorder?.stop()
        legacyMicRecorder = nil

        isRecording = false
        isPaused = false
        isLivePenEnabled = false
    }
}

// MARK: - Synchronized AVAssetWriter Multi-Track Router (Screen + System Audio + Mic)

private final class StreamSampleRouter: NSObject, SCStreamOutput, @unchecked Sendable {
    private let screenWriter: AVAssetWriter
    private let screenInput: AVAssetWriterInput
    private var sysAudioWriter: AVAssetWriter?
    private var sysAudioInput: AVAssetWriterInput?
    private var micAudioWriter: AVAssetWriter?
    private var micAudioInput: AVAssetWriterInput?

    private let lock = NSLock()
    private var sessionStartPTS: CMTime?
    private var isPaused = false
    private var pauseStartPTS: CMTime?
    private var totalPausedOffset: CMTime = .zero
    private var capturedFirstPreview = false
    private let onFirstFrame: (CGImage) -> Void
    private let ciContext = CIContext()

    init(
        bundleURL: URL,
        width: Int,
        height: Int,
        enableSystemAudio: Bool,
        enableMicAudio: Bool,
        onFirstFrame: @escaping (CGImage) -> Void
    ) throws {
        self.onFirstFrame = onFirstFrame

        let screenURL = bundleURL.appendingPathComponent("screen_clean.mov")
        self.screenWriter = try AVAssetWriter(outputURL: screenURL, fileType: .mov)
        let bitrate = max(6_000_000, width * height * 4)
        let hevcSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]
        ]
        let h264Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]
        ]
        let videoSettings = screenWriter.canApply(outputSettings: hevcSettings, forMediaType: .video)
            ? hevcSettings
            : h264Settings
        self.screenInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        self.screenInput.expectsMediaDataInRealTime = true
        if screenWriter.canAdd(screenInput) { screenWriter.add(screenInput) }

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]

        if enableSystemAudio {
            let sysURL = bundleURL.appendingPathComponent("audio_system.m4a")
            let w = try AVAssetWriter(outputURL: sysURL, fileType: .m4a)
            let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            inp.expectsMediaDataInRealTime = true
            if w.canAdd(inp) { w.add(inp) }
            self.sysAudioWriter = w
            self.sysAudioInput = inp
        }

        if enableMicAudio {
            let micURL = bundleURL.appendingPathComponent("audio_mic.m4a")
            let w = try AVAssetWriter(outputURL: micURL, fileType: .m4a)
            let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            inp.expectsMediaDataInRealTime = true
            if w.canAdd(inp) { w.add(inp) }
            self.micAudioWriter = w
            self.micAudioInput = inp
        }

        super.init()
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if paused && !isPaused {
            isPaused = true
            pauseStartPTS = nil
        } else if !paused && isPaused {
            isPaused = false
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete else {
                return
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        lock.lock()
        if isPaused {
            if pauseStartPTS == nil { pauseStartPTS = pts }
            lock.unlock()
            return
        }
        if let pStart = pauseStartPTS {
            let delta = CMTimeSubtract(pts, pStart)
            if delta.seconds > 0 {
                totalPausedOffset = CMTimeAdd(totalPausedOffset, delta)
            }
            pauseStartPTS = nil
        }

        let adjustedPTS = CMTimeSubtract(pts, totalPausedOffset)
        if sessionStartPTS == nil {
            sessionStartPTS = adjustedPTS
            screenWriter.startWriting()
            screenWriter.startSession(atSourceTime: adjustedPTS)
            sysAudioWriter?.startWriting()
            sysAudioWriter?.startSession(atSourceTime: adjustedPTS)
            micAudioWriter?.startWriting()
            micAudioWriter?.startSession(atSourceTime: adjustedPTS)
        }
        let needThumb = !capturedFirstPreview && type == .screen
        if needThumb { capturedFirstPreview = true }
        let offset = totalPausedOffset
        lock.unlock()

        if needThumb, let cvBuf = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let ci = CIImage(cvPixelBuffer: cvBuf)
            if let cg = ciContext.createCGImage(ci, from: ci.extent) {
                onFirstFrame(cg)
            }
        }

        let finalBuffer = (offset.seconds > 0.0001)
            ? (Self.shiftSampleBuffer(sampleBuffer, bySubtracting: offset) ?? sampleBuffer)
            : sampleBuffer

        if #available(macOS 15.0, *), type == .microphone {
            if let inp = micAudioInput, inp.isReadyForMoreMediaData {
                inp.append(finalBuffer)
            }
            return
        }

        switch type {
        case .screen:
            if screenInput.isReadyForMoreMediaData {
                screenInput.append(finalBuffer)
            }
        case .audio:
            if let inp = sysAudioInput, inp.isReadyForMoreMediaData {
                inp.append(finalBuffer)
            }
        default:
            break
        }
    }

    func finishWriting() async {
        screenInput.markAsFinished()
        sysAudioInput?.markAsFinished()
        micAudioInput?.markAsFinished()

        if screenWriter.status == .writing {
            await screenWriter.finishWriting()
        }
        if let sw = sysAudioWriter, sw.status == .writing {
            await sw.finishWriting()
        }
        if let mw = micAudioWriter, mw.status == .writing {
            await mw.finishWriting()
        }
    }

    private static func shiftSampleBuffer(_ sample: CMSampleBuffer, bySubtracting offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
        for i in 0..<timings.count {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMTimeSubtract(timings[i].presentationTimeStamp, offset)
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeSubtract(timings[i].decodeTimeStamp, offset)
            }
        }
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timings,
            sampleBufferOut: &copy
        )
        return copy
    }
}

// MARK: - Dedicated Webcam Track Recorder (`webcam.mov`)

private final class DedicatedWebcamRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let outputURL: URL
    private let deviceID: String
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var startedSession = false
    private var isPaused = false

    init(deviceID: String, outputURL: URL) {
        self.deviceID = deviceID
        self.outputURL = outputURL
        super.init()
    }

    func start() throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        let devInput = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if session.canAddInput(devInput) { session.addInput(devInput) }

        let out = AVCaptureVideoDataOutput()
        out.setSampleBufferDelegate(self, queue: DispatchQueue(label: "com.lshot.rec.webcam"))
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()

        let w = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let hevcCam: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720
        ]
        let h264Cam: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720
        ]
        let camSettings = w.canApply(outputSettings: hevcCam, forMediaType: .video) ? hevcCam : h264Cam
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: camSettings)
        inp.expectsMediaDataInRealTime = true
        if w.canAdd(inp) { w.add(inp) }
        self.writer = w
        self.input = inp
        session.startRunning()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !isPaused, let writer, let input, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !startedSession {
            startedSession = true
            writer.startWriting()
            writer.startSession(atSourceTime: pts)
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }

    func stop() async {
        session.stopRunning()
        input?.markAsFinished()
        if let writer, writer.status == .writing {
            await writer.finishWriting()
        }
    }
}

// MARK: - Dedicated Microphone Track Recorder (`audio_mic.m4a`, macOS 13 & 14 Fallback)

private final class DedicatedMicrophoneRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let outputURL: URL
    private let deviceID: String
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var startedSession = false
    private var isPaused = false

    init(deviceID: String, outputURL: URL) {
        self.deviceID = deviceID
        self.outputURL = outputURL
        super.init()
    }

    func start() throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        let devInput = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        if session.canAddInput(devInput) { session.addInput(devInput) }

        let out = AVCaptureAudioDataOutput()
        out.setSampleBufferDelegate(self, queue: DispatchQueue(label: "com.lshot.rec.mic"))
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()

        let w = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ])
        inp.expectsMediaDataInRealTime = true
        if w.canAdd(inp) { w.add(inp) }
        self.writer = w
        self.input = inp
        session.startRunning()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !isPaused, let writer, let input, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !startedSession {
            startedSession = true
            writer.startWriting()
            writer.startSession(atSourceTime: pts)
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }

    func stop() async {
        session.stopRunning()
        input?.markAsFinished()
        if let writer, writer.status == .writing {
            await writer.finishWriting()
        }
    }
}

// MARK: - 120Hz Telemetry & System Cursor Shape Snapshotter

private final class HighFreqTelemetrySampler: @unchecked Sendable {
    private let bundleURL: URL
    private let captureRect: CGRect
    private let recordClicks: Bool
    private let recordKeystrokes: Bool
    private let onKeystroke: (String) -> Void

    private var timer: DispatchSourceTimer?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var startEpoch: CFAbsoluteTime = 0
    private var pauseStart: CFAbsoluteTime?
    private var pausedTotal: Double = 0
    private var isPaused = false

    private var pendingSamples: [TelemetrySample] = []
    private var savedCursorIDs: Set<String> = []
    private let lock = NSLock()

    init(
        bundleURL: URL,
        captureCocoaRect: CGRect,
        recordClicks: Bool,
        recordKeystrokes: Bool,
        onKeystroke: @escaping (String) -> Void
    ) {
        self.bundleURL = bundleURL
        self.captureRect = captureCocoaRect
        self.recordClicks = recordClicks
        self.recordKeystrokes = recordKeystrokes
        self.onKeystroke = onKeystroke
    }

    func start() {
        startEpoch = CFAbsoluteTimeGetCurrent()
        ensureDefaultVectorCursorSnapshot()

        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.lshot.rec.telemetry", qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: .milliseconds(8)) // ~120Hz
        t.setEventHandler { [weak self] in
            self?.sampleTick()
        }
        t.resume()
        self.timer = t

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .keyDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] ev in
            self?.handleInputEvent(ev)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] ev in
            self?.handleInputEvent(ev)
            return ev
        }
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if paused && !isPaused {
            isPaused = true
            pauseStart = CFAbsoluteTimeGetCurrent()
        } else if !paused && isPaused {
            if let ps = pauseStart {
                pausedTotal += max(0, CFAbsoluteTimeGetCurrent() - ps)
            }
            pauseStart = nil
            isPaused = false
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let gm = globalMonitor { NSEvent.removeMonitor(gm); globalMonitor = nil }
        if let lm = localMonitor { NSEvent.removeMonitor(lm); localMonitor = nil }
        flushBuffer()
    }

    private func currentTimestamp() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if isPaused { return nil }
        return max(0, CFAbsoluteTimeGetCurrent() - startEpoch - pausedTotal)
    }

    private func normalizedCursorPoint() -> (Double, Double) {
        let loc = NSEvent.mouseLocation
        let w = max(captureRect.width, 1)
        let h = max(captureRect.height, 1)
        let nx = Double((loc.x - captureRect.minX) / w)
        // Normalized top-left Y [0 = top, 1 = bottom]
        let ny = Double((captureRect.maxY - loc.y) / h)
        return (min(max(nx, -0.1), 1.1), min(max(ny, -0.1), 1.1))
    }

    private func sampleTick() {
        guard let ts = currentTimestamp() else { return }
        let (nx, ny) = normalizedCursorPoint()
        let sample = TelemetrySample(timestamp: ts, normalizedX: nx, normalizedY: ny, cursorID: "arrow", event: .move)

        lock.lock()
        pendingSamples.append(sample)
        let shouldFlush = pendingSamples.count >= 60
        lock.unlock()

        if shouldFlush {
            flushBuffer()
        }
    }

    private func handleInputEvent(_ event: NSEvent) {
        guard let ts = currentTimestamp() else { return }
        let (nx, ny) = normalizedCursorPoint()

        var kind: TelemetryEventKind? = nil
        switch event.type {
        case .leftMouseDown where recordClicks: kind = .leftDown
        case .leftMouseUp where recordClicks: kind = .leftUp
        case .rightMouseDown where recordClicks: kind = .rightDown
        case .rightMouseUp where recordClicks: kind = .rightUp
        case .keyDown where recordKeystrokes:
            // Privacy-safe: only record shortcut combinations with Command/Control/Option or Return/Esc/Tab
            let flags = event.modifierFlags
            let hasMod = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)
            let isSpecialKey = [36, 48, 51, 53].contains(event.keyCode)
            if hasMod || isSpecialKey {
                var label = ""
                if flags.contains(.control) { label += "⌃" }
                if flags.contains(.option) { label += "⌥" }
                if flags.contains(.shift) { label += "⇧" }
                if flags.contains(.command) { label += "⌘" }
                label += (event.charactersIgnoringModifiers?.uppercased() ?? "")
                if !label.isEmpty {
                    kind = .keystroke(label: label)
                    onKeystroke(label)
                }
            }
        default:
            break
        }

        if let kind {
            lock.lock()
            pendingSamples.append(TelemetrySample(timestamp: ts, normalizedX: nx, normalizedY: ny, cursorID: "arrow", event: kind))
            lock.unlock()
        }
    }

    private func flushBuffer() {
        lock.lock()
        let batch = pendingSamples
        pendingSamples.removeAll(keepingCapacity: true)
        lock.unlock()

        if !batch.isEmpty {
            try? BundleStore.shared.appendTelemetry(batch, in: bundleURL)
        }
    }

    private func ensureDefaultVectorCursorSnapshot() {
        let cursorURL = bundleURL.appendingPathComponent("cursors/arrow.png")
        let size = 96
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // Crisp high-DPI macOS-style vector pointer cursor (top-left tip at (8, 88) in CG bottom-left space)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 10, y: 88))
        path.addLine(to: CGPoint(x: 10, y: 24))
        path.addLine(to: CGPoint(x: 27, y: 39))
        path.addLine(to: CGPoint(x: 40, y: 12))
        path.addLine(to: CGPoint(x: 50, y: 17))
        path.addLine(to: CGPoint(x: 37, y: 44))
        path.addLine(to: CGPoint(x: 58, y: 44))
        path.closeSubpath()

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98))
        ctx.setLineWidth(4.5)
        ctx.setLineJoin(.round)
        ctx.addPath(path)
        ctx.strokePath()

        if let cg = ctx.makeImage() {
            try? BundleStore.writePNG(cg, to: cursorURL)
        }
    }
}

// MARK: - Smart Zoom Click-Cluster Analyzer & Fast Quick-Export Helper

public enum AutoZoomClusterGenerator {
    /// Automatically detects click/interaction clusters in `telemetry.jsonl` and generates non-overlapping Smart Zoom blocks.
    public static func detectZoomBlocks(from samples: [TelemetrySample], duration: Double) -> [StudioZoomBlock] {
        let clicks = samples.filter {
            if case .leftDown = $0.event { return true }
            return false
        }
        guard !clicks.isEmpty else { return [] }

        var blocks: [StudioZoomBlock] = []
        for click in clicks {
            let start = max(0, click.timestamp - 0.35)
            let end = min(duration, click.timestamp + 1.65)
            if var last = blocks.last, start <= last.endTime + 0.45 {
                last.endTime = max(last.endTime, end)
                blocks[blocks.count - 1] = last
            } else if end - start >= 0.5 {
                blocks.append(StudioZoomBlock(
                    startTime: start,
                    endTime: end,
                    scale: 1.75,
                    mode: .followCursor,
                    transitionDuration: 0.36
                ))
            }
        }
        return blocks
    }
}

enum QuickDefaultRecordingCompositor {
    static func generateDefaultQuickExport(for record: HistoryRecord, asGIF: Bool) async {
        guard FileManager.default.fileExists(atPath: record.cleanScreenVideoURL.path) else { return }
        if !asGIF {
            // Copy clean HEVC track to quick_export.mp4 immediately for 0-wait Quick Access drag,
            // while full Studio render overwrites quick_export.mp4 with zoomed/blurred output when exported!
            let asset = AVURLAsset(url: record.cleanScreenVideoURL)
            if let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) {
                try? FileManager.default.removeItem(at: record.quickExportVideoURL)
                if #available(macOS 15.0, *) {
                    try? await exporter.export(to: record.quickExportVideoURL, as: .mp4)
                } else {
                    exporter.outputURL = record.quickExportVideoURL
                    exporter.outputFileType = .mp4
                    await exporter.export()
                }
            }
            return
        }

        // Fast High-Res GIF generation via LShotGIFEncoder sampling at 12fps
        let asset = AVURLAsset(url: record.cleanScreenVideoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let dur = max(0.3, min(record.manifest.durationSeconds ?? 4.0, 20.0))
        let fps = 12.0
        let step = 1.0 / fps
        var frames: [LShotGIFEncoder.Frame] = []
        var t = 0.0
        while t < dur {
            let cm = CMTime(seconds: t, preferredTimescale: 600)
            if let (cg, _) = try? await generator.image(at: cm) {
                frames.append(.init(image: cg, delaySeconds: step))
            }
            t += step
        }
        if let gifData = try? LShotGIFEncoder.encode(frames: frames, loopCount: 0, maxDimension: 960, enableDithering: true) {
            try? gifData.write(to: record.quickExportGIFURL, options: .atomic)
        }
    }
}
