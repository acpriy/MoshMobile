import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import UIKit
import VideoToolbox

/// Weak-reference box passed to C VideoToolbox callbacks so in-flight frames can never crash with EXC_BAD_ACCESS.
private final class LiveEngineCallbackBox {
    weak var engine: LiveMoshEngine?
    init(_ engine: LiveMoshEngine) {
        self.engine = engine
    }
}

/// Thread-safe live datamosh camera engine inspired by SuperMosh's Live.tsx.
///
/// Key crash-prevention design:
/// 1. Raw camera frames display directly while idle (zero latency, no codec stall).
/// 2. All VTDecompressionSession work runs on a dedicated serial `decodeQueue` — NEVER
///    synchronously inside VTCompressionSession's output callback (avoids hardware deadlock).
/// 3. The decoder is always seeded with the latest keyframe when moshing starts.
/// 4. Repeated Glide/Stretch packets are retimed with strictly monotonic timestamps via
///    `CMSampleBufferCreateCopyWithNewTiming` so VideoToolbox never chokes on duplicate PTS.
@Observable
final class LiveMoshEngine: NSObject {
    var previewImage: UIImage?
    var isRunning = false
    var isRecording = false
    var statusMessage: String?
    var recordedURL: URL?

    var isGliding = false {
        didSet {
            stateLock.withLock {
                glidingFlag = isGliding
                if isGliding { showingMoshOutput = true }
            }
        }
    }
    var isStretching = false {
        didSet {
            stateLock.withLock {
                stretchingFlag = isStretching
                if isStretching { showingMoshOutput = true }
            }
        }
    }
    var isBreaking = false {
        didSet {
            stateLock.withLock {
                breakingFlag = isBreaking
                if isBreaking { showingMoshOutput = true }
            }
        }
    }
    var usingFrontCamera = false

    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private var glidingFlag = false
    @ObservationIgnored private var stretchingFlag = false
    @ObservationIgnored private var breakingFlag = false
    @ObservationIgnored private var showingMoshOutput = false
    @ObservationIgnored private var _decoderHasKeyframe = false
    @ObservationIgnored private var _needsKeyframe = true
    @ObservationIgnored private var _requestKeyframe = false
    @ObservationIgnored private var _allowNextKeyframe = false
    @ObservationIgnored private var _lastKeyframeBuffer: CMSampleBuffer?
    @ObservationIgnored private var _lastSampleBuffer: CMSampleBuffer?
    @ObservationIgnored private var _lastDeltaSampleBuffer: CMSampleBuffer?
    @ObservationIgnored private var _videoWidth = 720
    @ObservationIgnored private var _videoHeight = 1280
    @ObservationIgnored private var _frameIndex: Int64 = 0
    @ObservationIgnored private var _decodeFrameIndex: Int64 = 0

    private let stretchFactor = 4
    private let session = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "com.moshmobile.live.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.moshmobile.live.audio", qos: .userInitiated)
    private let decodeQueue = DispatchQueue(label: "com.moshmobile.live.decode", qos: .userInteractive)
    private let renderQueue = DispatchQueue(label: "com.moshmobile.live.render", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var encoder: VTCompressionSession?
    private var decoder: VTDecompressionSession?
    private var callbackBox: LiveEngineCallbackBox?
    private var isRenderingPreview = false

    // Recording (guarded by stateLock)
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var recordingAccumulatedTime: CMTime = .zero
    private var lastRecordedHostTime: CMTime?
    private var recordingStartedSession = false
    private var recordingOutputURL: URL?

    override init() {
        super.init()
        callbackBox = LiveEngineCallbackBox(self)
    }

    deinit {
        if let oldEncoder = encoder {
            VTCompressionSessionInvalidate(oldEncoder)
            encoder = nil
        }
        if let oldDecoder = decoder {
            VTDecompressionSessionInvalidate(oldDecoder)
            decoder = nil
        }
    }

    func start() {
        #if targetEnvironment(simulator)
        statusMessage = "Camera is unavailable in the iOS Simulator. Use a physical iPhone for Live Mosh, or use the Studio tab to mosh videos right now!"
        return
        #else
        let currentStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch currentStatus {
        case .authorized:
            videoQueue.async { [weak self] in
                guard let self, !self.session.isRunning else { return }
                self.configureSession()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if !granted {
                    DispatchQueue.main.async {
                        self.statusMessage = "Camera permission is required for Live Mosh."
                    }
                    return
                }
                self.videoQueue.async {
                    if !self.session.isRunning {
                        self.configureSession()
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.statusMessage = "Camera access denied. Enable Camera for MoshMobile in Settings."
            }
        }
        #endif
    }

    func stop() {
        isGliding = false
        isStretching = false
        isBreaking = false
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.finishRecordingInternal()
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.tearDownCodecs()
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    func triggerKeyframe() {
        stateLock.withLock {
            _requestKeyframe = true
            _allowNextKeyframe = true
            showingMoshOutput = false
        }
    }

    func switchCamera() {
        usingFrontCamera.toggle()
        let useFront = usingFrontCamera
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.tearDownCodecs()
            self.configureSession(preferFront: useFront)
        }
    }

    func toggleRecording() {
        let recordingNow = stateLock.withLock { writer != nil }
        if recordingNow {
            videoQueue.async { [weak self] in
                self?.finishRecordingInternal()
            }
        } else {
            videoQueue.async { [weak self] in
                self?.startRecordingInternal()
            }
        }
    }

    // MARK: - Session Setup

    private func configureSession(preferFront: Bool? = nil) {
        let useFront = preferFront ?? usingFrontCamera
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720

        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }

        let position: AVCaptureDevice.Position = useFront ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.statusMessage = "Could not access the camera."
            }
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(output) {
            session.addOutput(output)
        }

        if let connection = output.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
            if useFront && connection.isVideoMirroringSupported {
                connection.isVideoMirrored = true
            }
        }

        // Attach microphone input for live audio recording (silently skipped if mic permission denied)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
            let audioOutput = AVCaptureAudioDataOutput()
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
        } else if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted {
                    self?.videoQueue.async {
                        self?.configureSession(preferFront: useFront)
                    }
                }
            }
        }

        session.commitConfiguration()
        session.startRunning()

        DispatchQueue.main.async {
            self.isRunning = true
            self.statusMessage = nil
        }
    }

    // MARK: - VideoToolbox Encoder & Decoder

    private func ensureEncoder(width: Int, height: Int) {
        let needsRecreate = stateLock.withLock {
            encoder == nil || _videoWidth != width || _videoHeight != height
        }
        guard needsRecreate else { return }

        tearDownCodecs()
        guard let box = callbackBox else { return }

        var sessionOut: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard status == noErr, let refcon, let sampleBuffer else { return }
            let box = Unmanaged<LiveEngineCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            box.engine?.enqueueEncodedPacket(sampleBuffer)
        }

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: refcon,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else { return }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 999_999 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 999_999.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 3_500_000 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        stateLock.withLock {
            _videoWidth = width
            _videoHeight = height
            _needsKeyframe = true
            _decoderHasKeyframe = false
            _requestKeyframe = true
            encoder = session
        }
    }

    /// Only ever called on `decodeQueue`.
    private func ensureDecoderOnDecodeQueue(formatDescription: CMFormatDescription) -> VTDecompressionSession? {
        if let existing = stateLock.withLock({ decoder }) {
            return existing
        }
        guard let box = callbackBox else { return nil }

        let (w, h) = stateLock.withLock { (_videoWidth, _videoHeight) }
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, imageBuffer, pts, _ in
                guard status == noErr, let refcon, let imageBuffer else { return }
                let box = Unmanaged<LiveEngineCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
                box.engine?.handleDecodedOutput(imageBuffer, pts: pts)
            },
            decompressionOutputRefCon: refcon
        )
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: w,
            kCVPixelBufferHeightKey: h
        ]
        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let sessionOut else { return nil }
        stateLock.withLock {
            decoder = sessionOut
        }
        return sessionOut
    }

    private func tearDownCodecs() {
        let oldEncoder = stateLock.withLock { () -> VTCompressionSession? in
            let e = encoder
            encoder = nil
            _lastKeyframeBuffer = nil
            _lastSampleBuffer = nil
            _lastDeltaSampleBuffer = nil
            _needsKeyframe = true
            _decoderHasKeyframe = false
            _allowNextKeyframe = false
            showingMoshOutput = false
            return e
        }
        if let oldEncoder {
            VTCompressionSessionInvalidate(oldEncoder)
        }

        decodeQueue.async { [weak self] in
            guard let self else { return }
            let oldDecoder = self.stateLock.withLock { () -> VTDecompressionSession? in
                let d = self.decoder
                self.decoder = nil
                return d
            }
            if let oldDecoder {
                VTDecompressionSessionInvalidate(oldDecoder)
            }
        }
    }

    // MARK: - Packet Interceptor (The Mosh!)

    /// Called on VideoToolbox's internal encoder thread. Immediately hops onto `decodeQueue`
    /// so we NEVER call VTDecompressionSessionDecodeFrame synchronously inside the encoder callback.
    private func enqueueEncodedPacket(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        decodeQueue.async { [weak self] in
            self?.processEncodedPacketOnDecodeQueue(sampleBuffer)
        }
    }

    private func processEncodedPacketOnDecodeQueue(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let isKey = H264Encoder.isKeyframe(sampleBuffer: sampleBuffer)

        // Snapshot state safely
        var toDecode: [CMSampleBuffer] = []
        let shouldEnsureDecoder = stateLock.withLock { () -> Bool in
            if isKey {
                _lastKeyframeBuffer = sampleBuffer
                if _needsKeyframe {
                    _needsKeyframe = false
                }
            }

            // While NO mosh button has been pressed since launch / Reset, keep decoder
            // silently synced with clean frames (allowing keyframes!) so it can never corrupt.
            if !showingMoshOutput {
                _allowNextKeyframe = false
                _lastSampleBuffer = sampleBuffer
                if !isKey { _lastDeltaSampleBuffer = sampleBuffer }
                if isKey {
                    _decoderHasKeyframe = true
                    toDecode.append(sampleBuffer)
                    return true
                }
                if _decoderHasKeyframe {
                    toDecode.append(sampleBuffer)
                    return true
                }
                return false
            }

            // Always seed the decoder with a valid keyframe first
            if !_decoderHasKeyframe {
                if isKey {
                    _decoderHasKeyframe = true
                    _allowNextKeyframe = false
                    _lastSampleBuffer = sampleBuffer
                    toDecode.append(sampleBuffer)
                    return true
                } else if let seedKey = _lastKeyframeBuffer {
                    _decoderHasKeyframe = true
                    toDecode.append(seedKey)
                    toDecode.append(sampleBuffer)
                    _lastSampleBuffer = sampleBuffer
                    _lastDeltaSampleBuffer = sampleBuffer
                    return true
                } else {
                    return false
                }
            }

            // Once moshing is shown, block unsolicited I-frames so it never resets itself
            if isKey && !_allowNextKeyframe {
                return false
            }
            if isKey && _allowNextKeyframe {
                _allowNextKeyframe = false
            }

            if breakingFlag {
                return false
            }

            if glidingFlag, let glideBuffer = _lastDeltaSampleBuffer ?? _lastSampleBuffer {
                toDecode.append(glideBuffer)
                return true
            }

            _lastSampleBuffer = sampleBuffer
            if !isKey { _lastDeltaSampleBuffer = sampleBuffer }

            if stretchingFlag {
                for _ in 0..<stretchFactor {
                    toDecode.append(sampleBuffer)
                }
                return true
            }

            toDecode.append(sampleBuffer)
            return true
        }

        guard shouldEnsureDecoder,
              let dec = ensureDecoderOnDecodeQueue(formatDescription: formatDesc) else { return }

        for buffer in toDecode {
            if let retimed = retimeSampleBuffer(buffer) {
                var flagsOut = VTDecodeInfoFlags()
                VTDecompressionSessionDecodeFrame(
                    dec,
                    sampleBuffer: retimed,
                    flags: [],
                    frameRefcon: nil,
                    infoFlagsOut: &flagsOut
                )
            }
        }
    }

    /// Assigns a strictly increasing presentation timestamp so repeated Glide/Stretch packets
    /// never cause VideoToolbox duplicate-timestamp failures or crashes.
    private func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        let idx = stateLock.withLock { () -> Int64 in
            let current = _decodeFrameIndex
            _decodeFrameIndex += 1
            return current
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: idx, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &retimed
        )
        return status == noErr ? retimed : nil
    }

    private func handleDecodedOutput(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        // NEVER display or record decoder output until a mosh button has actually been pressed.
        let active = stateLock.withLock { showingMoshOutput }
        guard active else { return }
        handleDecodedFrame(pixelBuffer, pts: pts)
    }

    private func handleDecodedFrame(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        stateLock.withLock {
            guard let w = writer, w.status == .writing,
                  let input = writerInput, input.isReadyForMoreMediaData,
                  let ad = adaptor else { return }

            // Match original SuperMosh Live.tsx: skip writing frames while Break is active
            // so the pause is automatically cut out of the recorded video.
            if breakingFlag {
                lastRecordedHostTime = nil
                return
            }

            if !recordingStartedSession {
                w.startSession(atSourceTime: .zero)
                recordingStartedSession = true
                recordingAccumulatedTime = .zero
                lastRecordedHostTime = now
            } else if let last = lastRecordedHostTime {
                let delta = CMTimeSubtract(now, last)
                if delta.seconds > 0 {
                    recordingAccumulatedTime = CMTimeAdd(recordingAccumulatedTime, delta)
                }
                lastRecordedHostTime = now
            } else {
                // Resuming right after a Break: step forward by 1 frame so the cut is seamless with no pause
                recordingAccumulatedTime = CMTimeAdd(recordingAccumulatedTime, CMTime(value: 1, timescale: 30))
                lastRecordedHostTime = now
            }

            ad.append(pixelBuffer, withPresentationTime: recordingAccumulatedTime)
        }

        let shouldRender = stateLock.withLock { () -> Bool in
            if isRenderingPreview { return false }
            isRenderingPreview = true
            return true
        }
        guard shouldRender else { return }

        renderQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock {
                    self.isRenderingPreview = false
                }
            }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            if let cgImage = self.ciContext.createCGImage(ciImage, from: ciImage.extent) {
                let uiImage = UIImage(cgImage: cgImage)
                DispatchQueue.main.async {
                    self.previewImage = uiImage
                }
            }
        }
    }

    // MARK: - Recording

    private func startRecordingInternal() {
        let (w, h) = stateLock.withLock { (_videoWidth, _videoHeight) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoshLive_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: url)

        guard let newWriter = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let newAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ]
        )
        guard newWriter.canAdd(input) else { return }
        newWriter.add(input)

        var newAudioInput: AVAssetWriterInput?
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if newWriter.canAdd(aInput) {
                newWriter.add(aInput)
                newAudioInput = aInput
            }
        }

        newWriter.startWriting()

        stateLock.withLock {
            writer = newWriter
            writerInput = input
            audioWriterInput = newAudioInput
            adaptor = newAdaptor
            recordingAccumulatedTime = .zero
            lastRecordedHostTime = nil
            recordingStartedSession = false
            recordingOutputURL = url
        }

        DispatchQueue.main.async {
            self.recordedURL = nil
            self.isRecording = true
        }
    }

    private func finishRecordingInternal() {
        let (activeWriter, activeInput, activeAudioInput, didStart, url) = stateLock.withLock { () -> (AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, Bool, URL?) in
            let w = writer
            let i = writerInput
            let ai = audioWriterInput
            let started = recordingStartedSession
            let u = recordingOutputURL
            writer = nil
            writerInput = nil
            audioWriterInput = nil
            adaptor = nil
            recordingAccumulatedTime = .zero
            lastRecordedHostTime = nil
            recordingStartedSession = false
            recordingOutputURL = nil
            return (w, i, ai, started, u)
        }

        guard let activeWriter, let activeInput, let url else {
            DispatchQueue.main.async { self.isRecording = false }
            return
        }

        // Prevent empty-session crash if user taps Stop before a single frame was written (e.g. while holding Break)
        guard activeWriter.status == .writing && didStart else {
            activeWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async { self.isRecording = false }
            return
        }

        activeInput.markAsFinished()
        activeAudioInput?.markAsFinished()
        activeWriter.finishWriting { [weak self] in
            DispatchQueue.main.async {
                self?.isRecording = false
                if activeWriter.status == .completed {
                    self?.recordedURL = url
                }
            }
        }
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        stateLock.withLock {
            guard !breakingFlag,
                  recordingStartedSession,
                  let w = writer, w.status == .writing,
                  let aInput = audioWriterInput, aInput.isReadyForMoreMediaData else { return }

            let duration = CMSampleBufferGetDuration(sampleBuffer)
            var timing = CMSampleTimingInfo(
                duration: duration.isValid ? duration : .invalid,
                presentationTimeStamp: recordingAccumulatedTime,
                decodeTimeStamp: .invalid
            )
            var retimed: CMSampleBuffer?
            if CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &retimed
            ) == noErr, let retimed {
                aInput.append(retimed)
            }
        }
    }
}

extension LiveMoshEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            handleAudioSampleBuffer(sampleBuffer)
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        ensureEncoder(width: w, height: h)

        let (pts, showMosh, enc, forceKey) = stateLock.withLock { () -> (CMTime, Bool, VTCompressionSession?, Bool) in
            let time = CMTime(value: _frameIndex, timescale: 30)
            _frameIndex += 1
            let fk = _requestKeyframe
            _requestKeyframe = false
            return (time, showingMoshOutput, encoder, fk)
        }

        // Guarantee crystal-clear raw camera feed whenever no mosh button has been pressed (or after Reset)
        if !showMosh {
            handleDecodedFrame(pixelBuffer, pts: pts)
        }

        guard let enc else { return }
        let props: [CFString: Any]? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] : nil

        VTCompressionSessionEncodeFrame(
            enc,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: props as CFDictionary?,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }
}
