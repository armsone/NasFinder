// HanClip의 실시간 스윙·퍼팅 감지와 앞뒤 구간 녹화를 같은 구현으로 사용한다.
@preconcurrency import AVFoundation
import Combine
@preconcurrency import Vision
import SwiftUI
import UIKit
import os

enum AiShotSensitivity: String, Sendable, CaseIterable, Identifiable {
    case noisy
    case normal
    case quiet
    case automatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .noisy:
            "시끄러움"
        case .normal:
            "일반"
        case .quiet:
            "조용함"
        case .automatic:
            "자동"
        }
    }

    var iconName: String {
        switch self {
        case .noisy:
            "speaker.wave.3.fill"
        case .normal:
            "speaker.wave.2.fill"
        case .quiet:
            "speaker.wave.1.fill"
        case .automatic:
            "wand.and.stars"
        }
    }

}

private extension AiShotSensitivity {
    var audioImpactSensitivity: AudioImpactSensitivity {
        switch self {
        case .noisy: .noisy
        case .normal: .normal
        case .quiet: .quiet
        case .automatic: .automatic
        }
    }
}

enum AiShotPhase {
    case detecting
    case detected
    case saving

    var title: String {
        switch self {
        case .detecting:
            "감지 중"
        case .detected:
            "감지 됨"
        case .saving:
            "저장 중"
        }
    }
}

enum AiShotDurationPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case short
    case normal
    case long

    var id: String { rawValue }

    var title: String {
        switch self {
        case .short: "짧게"
        case .normal: "일반"
        case .long: "길게"
        }
    }

    var beforeShot: CFTimeInterval {
        switch self {
        case .short: 1.5
        case .normal: 2
        case .long: 5
        }
    }

    var afterShot: CFTimeInterval {
        switch self {
        case .short: 1.5
        case .normal: 3
        case .long: 5
        }
    }

    var fullCycle: TimeInterval { beforeShot + afterShot }
    var saveProgressWeight: Double { afterShot / fullCycle }

    var timingDescription: String {
        "앞 \(durationText(beforeShot))초 · 뒤 \(durationText(afterShot))초"
    }

    var totalDurationDescription: String {
        "\(durationText(fullCycle))초"
    }

    func durationText(_ duration: TimeInterval) -> String {
        duration.rounded() == duration
            ? String(Int(duration))
            : String(format: "%.1f", duration)
    }
}

struct AiShotPreviewView: UIViewRepresentable {
    let camera: AiShotCameraController

    func makeUIView(context: Context) -> AiShotPreviewContainerView {
        let view = AiShotPreviewContainerView()
        view.videoPreviewLayer.session = camera.session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        camera.attachPreviewLayer(view.videoPreviewLayer)
        return view
    }

    func updateUIView(_ uiView: AiShotPreviewContainerView, context: Context) {
        uiView.videoPreviewLayer.session = camera.session
        camera.attachPreviewLayer(uiView.videoPreviewLayer)
    }
}

final class AiShotPreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var videoPreviewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

enum AiShotTriggerKind: String, Codable, Sendable { case impact, putt, manual }
struct AiShotResult: Equatable, Sendable {
    let kind: AiShotTriggerKind
    let url: URL
    let triggerTime: Double
}

private struct AiShotVisualFrame {
    let time: CFTimeInterval
    let cells: [Double]
    let averageBrightness: Double
}

private struct AiShotVisualSignal {
    let time: CFTimeInterval
    let score: Double
}

private struct AiShotPendingImpact {
    let time: CFTimeInterval
    let metrics: AudioImpactMetrics
    let decision: AudioImpactDecision
}

private struct AiShotPoseTarget: Sendable {
    let centerX: Double
    let centerY: Double
    let bodyScale: Double
}

private struct AiShotPoseResult: Sendable {
    let sample: GolfSwingPoseSample
    let target: AiShotPoseTarget
}

final class AiShotCameraController: NSObject, ObservableObject,
    @unchecked Sendable
{
    private static let captureRenderSize = CGSize(width: 1080, height: 1440)
    private static let visualAnalysisInterval: CFTimeInterval = 0.10
    private static let poseAnalysisInterval: CFTimeInterval = 0.20
    private static let poseResultMaximumAge: CFTimeInterval = 0.65
    private static let readyPromptSuppressionDuration: CFTimeInterval = 1.05
    private static let defaultDisplayZoomFactor: CGFloat = 1

    private final class ExportSessionBox: @unchecked Sendable {
        let exporter: AVAssetExportSession

        init(_ exporter: AVAssetExportSession) {
            self.exporter = exporter
        }
    }

    let session = AVCaptureSession()

    @Published private(set) var statusText = "준비 중"
    @Published private(set) var soundLevel = 0.0
    @Published private(set) var isReadyForTrigger = false
    @Published private(set) var isTriggered = false
    @Published private(set) var capturePhase = AiShotPhase.detecting
    @Published private(set) var saveProgress = 0.0
    @Published private(set) var preparationProgress = 0.0
    @Published private(set) var captureSaveProgressWeight =
        AiShotDurationPreset.normal.saveProgressWeight
    @Published private(set) var captureAnimationDuration =
        AiShotDurationPreset.normal.fullCycle
    @Published private(set) var captureAnimationSequence = 0
    @Published private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var minimumZoomFactor: CGFloat = 1
    @Published private(set) var maximumZoomFactor: CGFloat = 5
    @Published private(set) var lensZoomFactors: [CGFloat] = [0.5, 1, 2, 4, 8]
    @Published private(set) var isSwitchingCamera = false
    @Published private(set) var pendingExports = 0
    var onCapture: (@MainActor @Sendable (AiShotResult) -> Void)?

    var onProcessingIssue: (@MainActor @Sendable (String) -> Void)?
    private var privateSession = false

    private let sessionQueue = DispatchQueue(
        label: "hanclip.aiShot.session"
    )
    private let audioQueue = DispatchQueue(label: "hanclip.aiShot.audio")
    private let poseQueue = DispatchQueue(label: "hanclip.aiShot.pose")
    private let movieOutput = AVCaptureMovieFileOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var activeCameraPosition: AVCaptureDevice.Position = .back
    private var activeDisplayZoomMultiplier: CGFloat = 1
    private var pendingCameraPosition: AVCaptureDevice.Position?
    private var outputURL: URL?
    private var recordingStartTime: CFTimeInterval?
    private var triggerTime: Double?
    private var baseline = 0.008
    private var recentLevel = 0.008
    private var visualBaseline = 0.04
    private var lastVisualFrame: AiShotVisualFrame?
    private var latestVisualSignal = AiShotVisualSignal(time: 0, score: 0)
    private var swingMotionAnalyzer = GolfSwingMotionAnalyzer()
    private var latestMotionImpactSignal: GolfSwingMotionSignal?
    private var swingPoseAnalyzer = GolfSwingPoseAnalyzer()
    private var puttStrokeAnalyzer = GolfPuttStrokeAnalyzer()
    private var latestPoseSignal: GolfSwingPoseSignal?
    private var latestPoseObservationConfidence = 0.0
    private var poseTarget: AiShotPoseTarget?
    private var lastPoseAnalysisTime: CFTimeInterval = 0
    private var lastValidPoseTime: CFTimeInterval = 0
    private var poseRequestInFlight = false
    private var analysisGeneration = 0
    private var isAutomaticAnalysisSuspended = false
    private var pendingImpact: AiShotPendingImpact?
    private var lastVisualAnalysisTime: CFTimeInterval = 0
    private var lastGlobalSceneChangeTime: CFTimeInterval = 0
    private var didRequestStop = false
    private var didAnnounceReady = false
    private var readyPromptSuppressionUntil: CFTimeInterval = 0
    private var isActive = false
    private var isRecoveringFromInterruption = false
    private var discardNextRecordingResult = false
    private var sensitivity = AiShotSensitivity.automatic
    private var durationPreset = AiShotDurationPreset.normal
    private var triggerKind: AiShotTriggerKind = .impact
    private var activeDurationPreset: AiShotDurationPreset?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var captureRotationAngle: CGFloat = 0

    private let startToken = OSAllocatedUnfairLock(initialState: Optional<UUID>.none)

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionWasInterrupted(_:)),
            name: AVCaptureSession.wasInterruptedNotification,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionInterruptionEnded(_:)),
            name: AVCaptureSession.interruptionEndedNotification,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionRuntimeError(_:)),
            name: AVCaptureSession.runtimeErrorNotification,
            object: session
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start(isPrivate: Bool) async {
        let token = UUID()
        startToken.withLock { $0 = token }
        let allowed = await requestPermissions()
        guard !Task.isCancelled else { return }
        guard allowed else {
            updateStatus("권한 필요")
            return
        }

        sessionQueue.async { [weak self] in
            guard let self, self.startToken.withLock({ $0 == token }) else { return }
            self.privateSession = isPrivate
            self.configureAndStart()
        }
    }

    func cancel() {
        finishCapture(preservingTail: false) {}
    }

    func finishCapture(preservingTail: Bool, stopped: @escaping @MainActor @Sendable () -> Void) {
        startToken.withLock { $0 = nil }
        sessionQueue.async { [self] in
            self.isActive = false
            let tail: TimeInterval = self.audioQueue.sync {
                self.isAutomaticAnalysisSuspended = true
                self.resetVisualAnalysis()
                guard preservingTail, let start = self.recordingStartTime, let trigger = self.triggerTime else { return 0 }
                let after = (self.activeDurationPreset ?? self.durationPreset).afterShot
                return min(after, max(0, start + trigger + after - CACurrentMediaTime()))
            }
            let finish: @Sendable () -> Void = {
                if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
                if self.session.isRunning { self.session.stopRunning() }
                DispatchQueue.main.async { stopped() }
            }
            if tail > 0, self.movieOutput.isRecording {
                self.sessionQueue.asyncAfter(deadline: .now() + tail, execute: finish)
            } else { finish() }
        }
    }

    fileprivate func attachPreviewLayer(
        _ previewLayer: AVCaptureVideoPreviewLayer
    ) {
        guard self.previewLayer !== previewLayer else { return }
        self.previewLayer = previewLayer
        guard let device = rotationCoordinator?.device else { return }
        let angle = installRotationCoordinator(for: device)
        updateCaptureRotationAngle(angle)
    }

    private func installRotationCoordinator(
        for device: AVCaptureDevice
    ) -> CGFloat {
        let install = { [self] in
            let coordinator = AVCaptureDevice.RotationCoordinator(
                device: device,
                previewLayer: previewLayer
            )
            rotationCoordinator = coordinator

            previewRotationObservation = coordinator.observe(
                \.videoRotationAngleForHorizonLevelPreview,
                options: [.initial, .new]
            ) { [weak self] coordinator, _ in
                guard let connection = self?.previewLayer?.connection else {
                    return
                }
                let angle = coordinator
                    .videoRotationAngleForHorizonLevelPreview
                guard connection.isVideoRotationAngleSupported(angle) else {
                    return
                }
                connection.videoRotationAngle = angle
            }

            captureRotationObservation = coordinator.observe(
                \.videoRotationAngleForHorizonLevelCapture,
                options: [.initial, .new]
            ) { [weak self] coordinator, _ in
                self?.updateCaptureRotationAngle(
                    coordinator.videoRotationAngleForHorizonLevelCapture
                )
            }

            return coordinator.videoRotationAngleForHorizonLevelCapture
        }

        if Thread.isMainThread {
            return install()
        }
        return DispatchQueue.main.sync(execute: install)
    }

    private func updateCaptureRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let didRotate = abs(self.captureRotationAngle - angle) >= 1
            self.captureRotationAngle = angle
            self.applyCaptureRotationAngle()
            if didRotate {
                self.audioQueue.async { [weak self] in
                    self?.resetVisualAnalysis()
                }
            }
        }
    }

    private func applyCaptureRotationAngle() {
        for output in [movieOutput, videoOutput] {
            guard let connection = output.connection(with: .video),
                  connection.isVideoRotationAngleSupported(
                    captureRotationAngle
                  )
            else { continue }
            connection.videoRotationAngle = captureRotationAngle
        }
    }

    @objc private func sessionWasInterrupted(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            self?.beginSessionRecovery()
        }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            self?.finishSessionRecovery()
        }
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.beginSessionRecovery()
            self.finishSessionRecovery()
        }
    }

    private func beginSessionRecovery() {
        guard isActive else { return }
        isRecoveringFromInterruption = true
        suspendAutomaticAnalysis()
        discardNextRecordingResult = movieOutput.isRecording
        triggerTime = nil
        didRequestStop = false

        DispatchQueue.main.async {
            self.statusText = "준비 중"
            self.isReadyForTrigger = false
            self.isTriggered = false
            self.capturePhase = .detecting
            self.saveProgress = 0
            self.preparationProgress = 0
        }

        if movieOutput.isRecording {
            movieOutput.stopRecording()
        }
    }

    private func finishSessionRecovery() {
        guard isActive else { return }
        if !session.isRunning {
            session.startRunning()
        }
        isRecoveringFromInterruption = false
        if !movieOutput.isRecording {
            startRecording()
        }
    }

    func setSensitivity(_ sensitivity: AiShotSensitivity) {
        audioQueue.async { [weak self] in
            self?.sensitivity = sensitivity
        }
    }

    func setDurationPreset(_ preset: AiShotDurationPreset) {
        audioQueue.async { [weak self] in
            self?.durationPreset = preset
        }
    }

    func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self, self.isActive, self.pendingCameraPosition == nil
            else { return }

            let isFinishingTriggeredCapture = self.triggerTime != nil
            self.suspendAutomaticAnalysis()
            self.pendingCameraPosition = self.activeCameraPosition == .back
                ? .front
                : .back
            DispatchQueue.main.async {
                self.isSwitchingCamera = true
                if !isFinishingTriggeredCapture {
                    self.isReadyForTrigger = false
                    self.statusText = "전환 중"
                }
            }

            if self.movieOutput.isRecording {
                if !isFinishingTriggeredCapture {
                    self.movieOutput.stopRecording()
                }
            } else {
                self.finishCameraSwitchAndRestart()
            }
        }
    }

    func setZoom(_ factor: Double) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            let displayZoom = CGFloat(factor)
            let rawZoom = displayZoom / self.activeDisplayZoomMultiplier
            let zoom = min(
                device.maxAvailableVideoZoomFactor,
                max(device.minAvailableVideoZoomFactor, rawZoom)
            )

            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = zoom
                device.unlockForConfiguration()
                self.audioQueue.async { [weak self] in
                    self?.resetVisualAnalysis()
                }
                DispatchQueue.main.async {
                    self.zoomFactor = zoom
                        * self.activeDisplayZoomMultiplier
                }
            } catch {
                self.updateStatus("줌 조절 불가")
            }
        }
    }

    func triggerManualCapture() {
        audioQueue.async { [weak self] in
            guard let self,
                  !self.isAutomaticAnalysisSuspended, let recordingStartTime = self.recordingStartTime,
                  self.triggerTime == nil
            else { return }

            let elapsed = CACurrentMediaTime() - recordingStartTime
            guard elapsed >= self.durationPreset.beforeShot else { return }

            self.activeDurationPreset = self.durationPreset
            self.triggerKind = .manual
            self.triggerTime = elapsed
            self.requestStopAfterTrigger()
        }
    }

    private func requestPermissions() async -> Bool {
        async let camera = requestAccess(for: .video)
        async let microphone = requestAccess(for: .audio)
        let cameraAllowed = await camera
        let microphoneAllowed = await microphone
        return cameraAllowed && microphoneAllowed
    }

    private func requestAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }

    private func configureAndStart() {
        do {
            session.beginConfiguration()
            session.sessionPreset = .inputPriority

            guard let videoDevice = cameraDevice(position: .back) ?? AVCaptureDevice.default(for: .video) else {
                throw CameraConfigurationError.cameraUnavailable
            }
            configureFourByThreeFormat(for: videoDevice)
            let input = try AVCaptureDeviceInput(device: videoDevice)
            guard session.canAddInput(input) else {
                throw CameraConfigurationError.cannotAddInput
            }
            session.addInput(input)
            videoInput = input
            activeCameraPosition = videoDevice.position

            if let audioDevice = AVCaptureDevice.default(for: .audio) {
                let input = try AVCaptureDeviceInput(device: audioDevice)
                if session.canAddInput(input) {
                    session.addInput(input)
                }
            }

            if session.canAddOutput(movieOutput) {
                session.addOutput(movieOutput)
            }

            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }

            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA
            ]
            videoOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }

            session.commitConfiguration()
            captureRotationAngle = installRotationCoordinator(
                for: videoDevice
            )
            applyCaptureRotationAngle()
            configureDefaultZoom(for: videoDevice)
            publishCameraState(for: videoDevice)
            isActive = true
            session.startRunning()
            startRecording()
        } catch {
            session.commitConfiguration()
            updateStatus("시작 불가")
        }
    }

    private enum CameraConfigurationError: Error {
        case cameraUnavailable
        case cannotAddInput
    }

    private func cameraDevice(
        position: AVCaptureDevice.Position
    ) -> AVCaptureDevice? {
        guard position == .back else {
            return AVCaptureDevice.default(
                .builtInWideAngleCamera,
                for: .video,
                position: position
            )
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInTripleCamera,
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInWideAngleCamera
            ],
            mediaType: .video,
            position: .back
        )
        let priority: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualWideCamera,
            .builtInDualCamera,
            .builtInWideAngleCamera
        ]
        return priority.lazy.compactMap { type in
            discovery.devices.first { $0.deviceType == type }
        }.first
    }

    private func configureFourByThreeFormat(for device: AVCaptureDevice) {
        let targetArea = 1920.0 * 1440.0
        let candidates = device.formats.compactMap { format -> (
            format: AVCaptureDevice.Format,
            area: Double
        )? in
            let dimensions = CMVideoFormatDescriptionGetDimensions(
                format.formatDescription
            )
            guard dimensions.height > 0 else { return nil }

            let aspectRatio = Double(dimensions.width)
                / Double(dimensions.height)
            guard abs(aspectRatio - (4.0 / 3.0)) < 0.025 else {
                return nil
            }
            guard format.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
            }) else { return nil }

            return (
                format,
                Double(dimensions.width) * Double(dimensions.height)
            )
        }

        guard let selected = candidates.min(by: {
            abs(log($0.area / targetArea)) < abs(log($1.area / targetArea))
        }) else { return }

        do {
            try device.lockForConfiguration()
            device.activeFormat = selected.format
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        } catch {
            updateStatus("3:4 설정 불가")
        }
    }

    private func configureDefaultZoom(for device: AVCaptureDevice) {
        let multiplier = displayZoomMultiplier(for: device)
        let rawZoom = Self.defaultDisplayZoomFactor / multiplier
        let zoom = min(
            device.maxAvailableVideoZoomFactor,
            max(device.minAvailableVideoZoomFactor, rawZoom)
        )

        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = zoom
            device.unlockForConfiguration()
        } catch {
            updateStatus("줌 조절 불가")
        }
    }

    private func finishCameraSwitchAndRestart() {
        guard let position = pendingCameraPosition else { return }
        defer {
            pendingCameraPosition = nil
            DispatchQueue.main.async {
                self.isSwitchingCamera = false
            }
        }

        guard let device = cameraDevice(position: position) else {
            updateStatus("카메라 사용 불가")
            startRecording()
            return
        }

        let previousInput = videoInput
        do {
            configureFourByThreeFormat(for: device)
            let newInput = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            if let previousInput {
                session.removeInput(previousInput)
            }

            guard session.canAddInput(newInput) else {
                if let previousInput, session.canAddInput(previousInput) {
                    session.addInput(previousInput)
                }
                session.commitConfiguration()
                throw CameraConfigurationError.cannotAddInput
            }

            session.addInput(newInput)
            session.commitConfiguration()
            captureRotationAngle = installRotationCoordinator(for: device)
            applyCaptureRotationAngle()
            configureDefaultZoom(for: device)
            videoInput = newInput
            activeCameraPosition = position
            publishCameraState(for: device)
        } catch {
            updateStatus("카메라 전환 불가")
        }

        startRecording()
    }

    private func publishCameraState(for device: AVCaptureDevice) {
        let multiplier = displayZoomMultiplier(for: device)
        activeDisplayZoomMultiplier = multiplier
        let minimum = device.minAvailableVideoZoomFactor * multiplier
        let maximum = device.maxAvailableVideoZoomFactor * multiplier
        let zoom = min(
            maximum,
            max(minimum, device.videoZoomFactor * multiplier)
        )
        let factors = lensZoomFactors(for: device, multiplier: multiplier)

        DispatchQueue.main.async {
            self.cameraPosition = device.position
            self.minimumZoomFactor = minimum
            self.maximumZoomFactor = maximum
            self.zoomFactor = zoom
            self.lensZoomFactors = factors
        }
    }

    private func displayZoomMultiplier(
        for device: AVCaptureDevice
    ) -> CGFloat {
        if #available(iOS 18.0, *) {
            return device.displayVideoZoomFactorMultiplier
        }

        guard let wideIndex = device.constituentDevices.firstIndex(where: {
            $0.deviceType == .builtInWideAngleCamera
        }), wideIndex > 0 else { return 1 }
        let switchIndex = wideIndex - 1
        guard device.virtualDeviceSwitchOverVideoZoomFactors.indices
            .contains(switchIndex)
        else { return 1 }
        let wideSwitch = CGFloat(
            truncating: device.virtualDeviceSwitchOverVideoZoomFactors[
                switchIndex
            ]
        )
        return wideSwitch > 0 ? 1 / wideSwitch : 1
    }

    private func lensZoomFactors(
        for device: AVCaptureDevice,
        multiplier: CGFloat
    ) -> [CGFloat] {
        let minimum = device.minAvailableVideoZoomFactor * multiplier
        let maximum = device.maxAvailableVideoZoomFactor * multiplier
        let standardFactors: [CGFloat] = [0.5, 1, 2, 4, 8]
        return standardFactors.filter {
            $0 >= minimum - 0.05 && $0 <= maximum + 0.05
        }
    }

    private func startRecording() {
        guard isActive, session.isRunning, !movieOutput.isRecording, outputURL == nil else {
            return
        }
        applyCaptureRotationAngle()
        let continuesCaptureCycle = didRequestStop
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("NasFinder-AiShot-Capture", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
        } catch {
            updateStatus("촬영 공간을 준비할 수 없습니다")
            return
        }
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        outputURL = url
        let newRecordingStartTime = CACurrentMediaTime()
        activeDurationPreset = nil
        didRequestStop = false
        didAnnounceReady = false
        readyPromptSuppressionUntil = 0
        audioQueue.sync {
            recordingStartTime = newRecordingStartTime
            triggerTime = nil
            baseline = 0.008
            recentLevel = 0.008
            resetVisualAnalysis()
            isAutomaticAnalysisSuspended = false
        }

        updateStatus("준비 중")
        DispatchQueue.main.async {
            self.isReadyForTrigger = false
            self.capturePhase = .detecting
            if !continuesCaptureCycle {
                self.isTriggered = false
                self.saveProgress = 0
            }
            self.preparationProgress = 0
        }
        movieOutput.startRecording(to: url, recordingDelegate: self)
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, at sampleTime: Double? = nil) {
        guard let recordingStartTime, triggerTime == nil else { return }
        let elapsed = sampleTime ?? (CACurrentMediaTime() - recordingStartTime)
        let metrics = soundMetrics(from: sampleBuffer)
        let score = metrics.impactScore
        let previousRecentLevel = recentLevel

        let baselineSample = min(score, max(0.004, baseline * 1.35))
        let beforeShot = durationPreset.beforeShot
        let baselineWeight = elapsed < beforeShot
            ? 0.04
            : 0.012
        baseline = baseline * (1 - baselineWeight)
            + max(0.002, baselineSample) * baselineWeight
        recentLevel = recentLevel * 0.72 + max(0.002, score) * 0.28
        updateLevel(score)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.preparationProgress = min(
                1,
                elapsed / beforeShot
            )
            self.isReadyForTrigger = elapsed >= beforeShot
        }

        guard elapsed >= beforeShot else { return }
        if !didAnnounceReady {
            didAnnounceReady = true
            readyPromptSuppressionUntil = elapsed
                + Self.readyPromptSuppressionDuration
            updateStatus("")
            DispatchQueue.main.async {
                self.isTriggered = false
            }
        }

        let decision = AudioImpactClassifier.detectImpact(
            metrics: metrics,
            baseline: baseline,
            previousRecentLevel: previousRecentLevel,
            sensitivity: sensitivity.audioImpactSensitivity
        )
        guard !isAutomaticAnalysisSuspended else { return }
        if !AudioImpactClassifier.currentModelVersion
            .usesGolfSwingMotionFusion {
            let visualScore = AudioImpactClassifier
                .currentModelVersion
                .supportsRealtimeVisualAssist
                ? recentVisualScore(at: elapsed)
                : 0
            let isVisuallySupportedImpact = visualScore >= 0.62
                && decision.confidence + visualScore * 0.32 >= 0.96
                && score >= max(0.04, baseline * 1.45)
            let isInsideReadyPromptWindow =
                elapsed < readyPromptSuppressionUntil
            let isClearlyPhysicalImpact = visualScore >= 0.5
                && score >= max(0.16, baseline * 2.4)
                && metrics.peak >= 0.25
            let isAudioTriggerAllowed = decision.isTriggered
                && (!isInsideReadyPromptWindow || isClearlyPhysicalImpact)
            let isVisualTriggerAllowed = isVisuallySupportedImpact
                && (!isInsideReadyPromptWindow || isClearlyPhysicalImpact)
            guard isAudioTriggerAllowed || isVisualTriggerAllowed else {
                return
            }
            activeDurationPreset = durationPreset
            triggerTime = elapsed
            requestStopAfterTrigger()
            return
        }

        if let pendingImpact,
           elapsed - pendingImpact.time > Self.poseResultMaximumAge {
            self.pendingImpact = nil
        }
        let crestFactor = metrics.peak / max(0.001, metrics.rms)
        let canBeWeakVisualBackedImpact = AudioImpactClassifier
            .currentModelVersion.supportsVisualBackedWeakImpact
            && elapsed >= readyPromptSuppressionUntil
            && metrics.peak >= 0.10
            && metrics.impactScore >= 0.065
            && metrics.crossingRate >= 0.08
            && crestFactor >= 3.5
        guard decision.isTriggered || canBeWeakVisualBackedImpact else { return }

        let candidate = AiShotPendingImpact(
            time: elapsed,
            metrics: metrics,
            decision: decision
        )
        pendingImpact = candidate
        _ = attemptAutomaticTrigger(
            candidate,
            referenceTime: elapsed
        )
    }

    private func soundMetrics(
        from sampleBuffer: CMSampleBuffer
    ) -> AudioImpactMetrics {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescription =
                CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else {
            return AudioImpactMetrics(rms: 0, peak: 0, crossingRate: 0)
        }

        var audioBufferList = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr,
              let data = audioBufferList.mBuffers.mData
        else {
            return AudioImpactMetrics(rms: 0, peak: 0, crossingRate: 0)
        }

        let byteCount = Int(audioBufferList.mBuffers.mDataByteSize)
        let flags = streamDescription.pointee.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        var squared = 0.0
        var peak = 0.0
        var crossings = 0
        var previousSign = 0
        var sampleCount = 0

        if isFloat {
            let values = data.assumingMemoryBound(to: Float.self)
            sampleCount = byteCount / MemoryLayout<Float>.size
            for index in 0..<sampleCount {
                let value = Double(values[index])
                let sign = value >= 0 ? 1 : -1
                squared += value * value
                peak = max(peak, abs(value))
                if index > 0, sign != previousSign {
                    crossings += 1
                }
                previousSign = sign
            }
        } else {
            let values = data.assumingMemoryBound(to: Int16.self)
            sampleCount = byteCount / MemoryLayout<Int16>.size
            for index in 0..<sampleCount {
                let value = Double(values[index]) / Double(Int16.max)
                let sign = value >= 0 ? 1 : -1
                squared += value * value
                peak = max(peak, abs(value))
                if index > 0, sign != previousSign {
                    crossings += 1
                }
                previousSign = sign
            }
        }

        let rms = sqrt(squared / Double(max(1, sampleCount)))
        let crossingRate = Double(crossings) / Double(max(1, sampleCount))
        return AudioImpactMetrics(
            rms: min(1, rms),
            peak: min(1, peak),
            crossingRate: crossingRate
        )
    }

    private func resetVisualAnalysis() {
        analysisGeneration += 1
        lastVisualFrame = nil
        latestVisualSignal = AiShotVisualSignal(time: 0, score: 0)
        lastVisualAnalysisTime = 0
        visualBaseline = 0.04
        swingMotionAnalyzer.reset()
        latestMotionImpactSignal = nil
        swingPoseAnalyzer.reset()
        puttStrokeAnalyzer.reset()
        latestPoseSignal = nil
        latestPoseObservationConfidence = 0
        poseTarget = nil
        lastPoseAnalysisTime = 0
        lastValidPoseTime = 0
        lastGlobalSceneChangeTime = 0
        pendingImpact = nil
    }

    private func suspendAutomaticAnalysis() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.isAutomaticAnalysisSuspended = true
            self.resetVisualAnalysis()
        }
    }

    private func recentVisualScore(at elapsed: CFTimeInterval) -> Double {
        guard elapsed - latestVisualSignal.time <= 0.75 else { return 0 }
        return latestVisualSignal.score
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer, at sampleTime: Double? = nil) {
        guard !isAutomaticAnalysisSuspended,
              let recordingStartTime,
              triggerTime == nil
        else { return }
        let elapsed = sampleTime ?? (CACurrentMediaTime() - recordingStartTime)
        if sampleTime == nil {
            schedulePoseAnalysisIfNeeded(sampleBuffer, elapsed: elapsed)
        }
        guard elapsed - lastVisualAnalysisTime
            >= Self.visualAnalysisInterval
        else { return }
        lastVisualAnalysisTime = elapsed

        guard let frame = visualFrame(
            from: sampleBuffer,
            elapsed: elapsed
        ) else { return }

        defer {
            lastVisualFrame = frame
        }
        guard let previous = lastVisualFrame,
              previous.cells.count == frame.cells.count
        else { return }

        let differences = frame.cells.indices.map {
            abs(frame.cells[$0] - previous.cells[$0])
        }
        let motion = differences.reduce(0, +)
            / Double(max(1, differences.count))

        let brightnessChange = abs(
            frame.averageBrightness - previous.averageBrightness
        )
        let rawVisualEnergy = motion * 2.6 + brightnessChange * 1.4
        visualBaseline = visualBaseline * 0.92
            + min(rawVisualEnergy, max(0.015, visualBaseline * 1.45)) * 0.08
        let contrast = rawVisualEnergy / max(0.018, visualBaseline)
        let score = min(
            1,
            max(0, contrast - 1) * 0.28
                + min(1, motion * 4.0) * 0.48
                + min(1, brightnessChange * 3.0) * 0.24
        )
        latestVisualSignal = AiShotVisualSignal(time: elapsed, score: score)

        let swingSample = golfSwingVisualSample(
            frame: frame,
            previous: previous,
            differences: differences
        )
        if swingSample.globalMotion >= 0.16
            || swingSample.widespreadMotion >= 0.68
            || swingSample.brightnessChange >= 0.14 {
            lastGlobalSceneChangeTime = elapsed
        }
        let swingSignal = swingMotionAnalyzer.observe(swingSample)
        if swingSignal.isImpactWindow {
            latestMotionImpactSignal = swingSignal
        }
        guard swingSignal.isImpactWindow,
              let pendingImpact,
              elapsed - pendingImpact.time <= 0.20
        else { return }
        _ = attemptAutomaticTrigger(
            pendingImpact,
            referenceTime: elapsed
        )
    }

    private func schedulePoseAnalysisIfNeeded(
        _ sampleBuffer: CMSampleBuffer,
        elapsed: CFTimeInterval
    ) {
        guard AudioImpactClassifier.currentModelVersion.usesBodyPoseAssist,
              !poseRequestInFlight,
              ProcessInfo.processInfo.thermalState != .critical,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let interval: CFTimeInterval
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            interval = 0.33
        } else if ProcessInfo.processInfo.thermalState == .serious {
            interval = 0.40
        } else {
            interval = Self.poseAnalysisInterval
        }
        guard elapsed - lastPoseAnalysisTime >= interval else { return }

        lastPoseAnalysisTime = elapsed
        poseRequestInFlight = true
        let generation = analysisGeneration
        let target = poseTarget

        poseQueue.async { [weak self] in
            guard let self else { return }
            let result = Self.detectGolfPose(
                in: pixelBuffer,
                elapsed: elapsed,
                target: target
            )
            self.audioQueue.async { [weak self] in
                guard let self else { return }
                self.poseRequestInFlight = false
                guard generation == self.analysisGeneration,
                      self.isActive,
                      self.triggerTime == nil,
                      let recordingStartTime = self.recordingStartTime
                else { return }
                let now = CACurrentMediaTime() - recordingStartTime
                guard now - elapsed <= Self.poseResultMaximumAge else {
                    return
                }

                guard let result else {
                    if elapsed - self.lastValidPoseTime > 0.35 {
                        self.swingPoseAnalyzer.reset()
                        self.puttStrokeAnalyzer.reset()
                        self.latestPoseSignal = nil
                        self.latestPoseObservationConfidence = 0
                        if elapsed - self.lastValidPoseTime > 0.60 {
                            self.poseTarget = nil
                        }
                        if let pendingImpact = self.pendingImpact,
                           elapsed - pendingImpact.time <= 0.42 {
                            _ = self.attemptAutomaticTrigger(
                                pendingImpact,
                                referenceTime: elapsed
                            )
                        }
                    }
                    return
                }

                self.poseTarget = result.target
                self.lastValidPoseTime = elapsed
                self.latestPoseObservationConfidence =
                    result.sample.confidence
                self.latestPoseSignal = self.swingPoseAnalyzer.observe(
                    result.sample
                )
                let puttStroke = self.puttStrokeAnalyzer.observe(
                    result.sample
                )
                if let pendingImpact = self.pendingImpact,
                   elapsed - pendingImpact.time
                       <= Self.poseResultMaximumAge,
                   self.attemptAutomaticTrigger(
                       pendingImpact,
                       referenceTime: elapsed
                   ) {
                    return
                }
                _ = self.attemptSoundlessPuttTrigger(
                    puttStroke,
                    referenceTime: elapsed
                )
            }
        }
    }

    private static func detectGolfPose(
        in pixelBuffer: CVPixelBuffer,
        elapsed: CFTimeInterval,
        target: AiShotPoseTarget?
    ) -> AiShotPoseResult? {
        let request = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: .up,
            options: [:]
        )
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        let candidates = (request.results ?? []).compactMap {
            golfPoseCandidate(from: $0, elapsed: elapsed)
        }
        guard !candidates.isEmpty else { return nil }

        if let target {
            let rankedByDistance = candidates.sorted {
                poseTargetDistance($0.target, target)
                    < poseTargetDistance($1.target, target)
            }
            let bestDistance = poseTargetDistance(
                rankedByDistance[0].target,
                target
            )
            guard bestDistance <= 0.65 else { return nil }
            if rankedByDistance.count > 1 {
                let secondDistance = poseTargetDistance(
                    rankedByDistance[1].target,
                    target
                )
                guard secondDistance - bestDistance >= 0.25 else {
                    return nil
                }
            }
            return rankedByDistance[0].result
        }

        let ranked = candidates.sorted { $0.score > $1.score }
        if ranked.count > 1,
           ranked[0].score - ranked[1].score < 0.08 {
            return nil
        }
        return ranked[0].result
    }

    private static func golfPoseCandidate(
        from observation: VNHumanBodyPoseObservation,
        elapsed: CFTimeInterval
    ) -> (result: AiShotPoseResult, target: AiShotPoseTarget, score: Double)? {
        func point(
            _ name: VNHumanBodyPoseObservation.JointName,
            minimumConfidence: Float
        ) -> VNRecognizedPoint? {
            guard let recognized = try? observation.recognizedPoint(name),
                  recognized.confidence >= minimumConfidence
            else { return nil }
            return recognized
        }

        let leftShoulder = point(.leftShoulder, minimumConfidence: 0.35)
        let rightShoulder = point(.rightShoulder, minimumConfidence: 0.35)
        let leftHip = point(.leftHip, minimumConfidence: 0.35)
        let rightHip = point(.rightHip, minimumConfidence: 0.35)
        let shoulders = [leftShoulder, rightShoulder].compactMap { $0 }
        let hips = [leftHip, rightHip].compactMap { $0 }
        guard shoulders.count + hips.count >= 3,
              !shoulders.isEmpty,
              !hips.isEmpty
        else { return nil }

        func average(_ points: [VNRecognizedPoint]) -> (Double, Double) {
            let divisor = Double(points.count)
            return (
                points.reduce(0) { $0 + Double($1.location.x) } / divisor,
                points.reduce(0) { $0 + Double($1.location.y) } / divisor
            )
        }
        let midShoulder = average(shoulders)
        let midHip = average(hips)
        let axisX = midShoulder.0 - midHip.0
        let axisY = midShoulder.1 - midHip.1
        let bodyScale = hypot(axisX, axisY)
        guard bodyScale >= 0.04 else { return nil }

        let leftWrist = point(.leftWrist, minimumConfidence: 0.30)
        let rightWrist = point(.rightWrist, minimumConfidence: 0.30)
        let wristPoints = [leftWrist, rightWrist].compactMap { $0 }
        let hand: (Double, Double)
        if let leftWrist, let rightWrist {
            hand = average([leftWrist, rightWrist])
        } else if let leftWrist {
            guard leftWrist.confidence >= 0.55,
                  point(.leftElbow, minimumConfidence: 0.40) != nil
            else {
                return nil
            }
            hand = (
                Double(leftWrist.location.x),
                Double(leftWrist.location.y)
            )
        } else if let rightWrist {
            guard rightWrist.confidence >= 0.55,
                  point(.rightElbow, minimumConfidence: 0.40) != nil
            else {
                return nil
            }
            hand = (
                Double(rightWrist.location.x),
                Double(rightWrist.location.y)
            )
        } else {
            return nil
        }

        let unitX = axisX / bodyScale
        let unitY = axisY / bodyScale
        let lateralX = unitY
        let lateralY = -unitX
        let relativeX = hand.0 - midHip.0
        let relativeY = hand.1 - midHip.1
        let handX = (relativeX * lateralX + relativeY * lateralY)
            / bodyScale
        let handY = (relativeX * unitX + relativeY * unitY)
            / bodyScale
        let confidences = shoulders + hips + wristPoints
        let confidence = confidences.reduce(0) {
            $0 + Double($1.confidence)
        } / Double(confidences.count)
        guard observation.confidence >= 0.50 else { return nil }

        let target = AiShotPoseTarget(
            centerX: midHip.0,
            centerY: midHip.1,
            bodyScale: bodyScale
        )
        let sample = GolfSwingPoseSample(
            time: elapsed,
            handX: handX,
            handY: handY,
            coreX: midHip.0,
            coreY: midHip.1,
            bodyScale: bodyScale,
            confidence: confidence
        )
        let centerDistance = hypot(midHip.0 - 0.5, midHip.1 - 0.48)
        let score = confidence * 0.52
            + min(1, bodyScale * 3.2) * 0.33
            + max(0, 1 - centerDistance * 1.8) * 0.15
        return (
            result: AiShotPoseResult(sample: sample, target: target),
            target: target,
            score: score
        )
    }

    private static func poseTargetDistance(
        _ lhs: AiShotPoseTarget,
        _ rhs: AiShotPoseTarget
    ) -> Double {
        let centerDistance = hypot(
            lhs.centerX - rhs.centerX,
            lhs.centerY - rhs.centerY
        ) / max(0.04, rhs.bodyScale)
        let scaleDistance = abs(lhs.bodyScale - rhs.bodyScale)
            / max(0.04, rhs.bodyScale)
        return centerDistance + scaleDistance * 0.65
    }

    private func attemptAutomaticTrigger(
        _ candidate: AiShotPendingImpact,
        referenceTime: CFTimeInterval
    ) -> Bool {
        guard !isAutomaticAnalysisSuspended,
              pendingCameraPosition == nil,
              !isRecoveringFromInterruption
        else { return false }
        let currentMotion = swingMotionAnalyzer.currentSignal(
            at: referenceTime
        )
        func isAlignedMotion(_ signal: GolfSwingMotionSignal) -> Bool {
            guard signal.isImpactWindow,
                  let impactTime = signal.impactTime
            else { return false }
            let alignment = candidate.time - impactTime
            return alignment >= -0.20 && alignment <= 0.32
        }
        let motion: GolfSwingMotionSignal
        if isAlignedMotion(currentMotion) {
            motion = currentMotion
        } else if let latestMotionImpactSignal,
                  isAlignedMotion(latestMotionImpactSignal) {
            motion = latestMotionImpactSignal
        } else {
            motion = GolfSwingMotionSignal(
                phase: .seekingAddress,
                confidence: 0,
                impactTime: nil
            )
        }
        let pose = latestPoseSignal
        let requiresPoseConfirmation = pose.map {
            referenceTime - lastValidPoseTime <= 0.35
                && latestPoseObservationConfidence >= 0.72
                && $0.phase != .seekingAddress
        } ?? false
        let hasRecentVisualFrame = lastVisualFrame.map {
            referenceTime - $0.time <= 0.35
        } ?? false
        if hasRecentVisualFrame {
            let hasAlignedMotion = motion.isImpactWindow
                && motion.confidence >= 0.72
                && (candidate.time - (motion.impactTime ?? candidate.time)) >= -0.20
                && (candidate.time - (motion.impactTime ?? candidate.time)) <= 0.32
            let hasAlignedPose = pose?.isImpactWindow(at: candidate.time)
                == true
            guard hasAlignedMotion || hasAlignedPose else { return false }
        }

        let shouldTrigger = GolfSwingFusionPolicy.shouldTrigger(
            decision: candidate.decision,
            metrics: candidate.metrics,
            motion: motion,
            pose: pose,
            referenceTime: candidate.time,
            requiresPoseConfirmation: requiresPoseConfirmation,
            hasRecentVisualFrame: hasRecentVisualFrame,
            isInsideReadyPromptWindow:
                candidate.time < readyPromptSuppressionUntil
        )
        guard shouldTrigger else { return false }

        pendingImpact = nil
        activeDurationPreset = durationPreset
        triggerKind = .impact
        triggerTime = candidate.time
        requestStopAfterTrigger()
        return true
    }

    private func attemptSoundlessPuttTrigger(
        _ stroke: GolfPuttStrokeSignal,
        referenceTime: CFTimeInterval
    ) -> Bool {
        guard !isAutomaticAnalysisSuspended,
              pendingCameraPosition == nil,
              !isRecoveringFromInterruption,
              didAnnounceReady,
              triggerTime == nil
        else { return false }
        let puttEvidenceAge = AudioImpactClassifier.currentModelVersion == .v0_7_0
            ? 0.55 : 0.35
        let hasRecentVisualFrame = lastVisualFrame.map {
            referenceTime - $0.time <= puttEvidenceAge
        } ?? false
        let strokeTime = stroke.strokeTime ?? referenceTime
        let shouldTrigger = GolfPuttFusionPolicy.shouldTrigger(
            stroke: stroke,
            poseObservationConfidence: latestPoseObservationConfidence,
            hasRecentPose: referenceTime - lastValidPoseTime <= puttEvidenceAge,
            hasRecentVisualFrame: hasRecentVisualFrame,
            isSceneStable:
                referenceTime - lastGlobalSceneChangeTime >= 1.0,
            isInsideReadyPromptWindow:
                strokeTime < readyPromptSuppressionUntil
        )
        guard shouldTrigger else { return false }

        pendingImpact = nil
        activeDurationPreset = durationPreset
        triggerKind = .putt
        triggerTime = min(referenceTime, max(0, strokeTime))
        requestStopAfterTrigger()
        return true
    }

    private func golfSwingVisualSample(
        frame: AiShotVisualFrame,
        previous: AiShotVisualFrame,
        differences: [Double]
    ) -> GolfSwingVisualSample {
        let globalComponent = median(differences)
        let residuals = differences.map {
            max(0, $0 - globalComponent * 0.65)
        }
        let activeThreshold = max(0.025, globalComponent * 1.8)
        let widespreadMotion = Double(
            differences.filter { $0 >= activeThreshold }.count
        ) / Double(max(1, differences.count))

        let regionStarts = [0, 2, 4]
        var bestRegion = 1
        var bestRegionMotion = 0.0
        for (region, startColumn) in regionStarts.enumerated() {
            var values: [Double] = []
            for row in 1...6 {
                for column in startColumn..<(startColumn + 4) {
                    values.append(residuals[row * 8 + column])
                }
            }
            let strongest = values.sorted(by: >).prefix(10)
            let motion = strongest.reduce(0, +)
                / Double(max(1, strongest.count)) * 4.0
            if motion > bestRegionMotion {
                bestRegionMotion = motion
                bestRegion = region
            }
        }

        let totalResidual = residuals.reduce(0, +)
        let strongestResidual = residuals.sorted(by: >)
            .prefix(16)
            .reduce(0, +)
        let concentration = totalResidual > 0.0001
            ? strongestResidual / totalResidual
            : 0

        return GolfSwingVisualSample(
            time: frame.time,
            localMotion: min(1, bestRegionMotion),
            globalMotion: min(1, globalComponent * 4.0),
            widespreadMotion: widespreadMotion,
            concentration: min(1, concentration),
            brightnessChange: abs(
                frame.averageBrightness - previous.averageBrightness
            ),
            dominantRegion: bestRegion
        )
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private func visualFrame(
        from sampleBuffer: CMSampleBuffer,
        elapsed: CFTimeInterval
    ) -> AiShotVisualFrame? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }

        guard CVPixelBufferGetPixelFormatType(pixelBuffer)
            == kCVPixelFormatType_32BGRA,
              let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let gridWidth = 8
        let gridHeight = 8
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        var cells: [Double] = []
        cells.reserveCapacity(gridWidth * gridHeight)
        var brightnessTotal = 0.0

        for yCell in 0..<gridHeight {
            let y = min(
                height - 1,
                max(0, (yCell * height + height / 2) / gridHeight)
            )
            for xCell in 0..<gridWidth {
                let x = min(
                    width - 1,
                    max(0, (xCell * width + width / 2) / gridWidth)
                )
                let offset = y * bytesPerRow + x * 4
                let blue = Double(bytes[offset])
                let green = Double(bytes[offset + 1])
                let red = Double(bytes[offset + 2])
                let brightness = (
                    red * 0.299 + green * 0.587 + blue * 0.114
                ) / 255.0
                cells.append(brightness)
                brightnessTotal += brightness
            }
        }

        return AiShotVisualFrame(
            time: elapsed,
            cells: cells,
            averageBrightness: brightnessTotal / Double(max(1, cells.count))
        )
    }

    private func requestStopAfterTrigger() {
        // A recorded test input has no capture device to stop.
        guard isActive else { return }
        guard !didRequestStop else { return }
        didRequestStop = true
        let timing = activeDurationPreset ?? durationPreset

        DispatchQueue.main.async {
            self.isTriggered = true
            self.statusText = ""
            self.capturePhase = .detected
            self.saveProgress = 0
            self.preparationProgress = 0
            self.captureSaveProgressWeight = timing.saveProgressWeight
            self.captureAnimationDuration = timing.fullCycle
            self.captureAnimationSequence += 1
            withAnimation(.linear(duration: timing.afterShot)) {
                self.saveProgress = 1
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.isTriggered else { return }
            self.capturePhase = .saving
        }

        sessionQueue.asyncAfter(
            deadline: .now() + timing.afterShot
        ) { [weak self] in
            guard let self, self.movieOutput.isRecording else { return }
            self.movieOutput.stopRecording()
        }

        sessionQueue.asyncAfter(
            deadline: .now() + timing.afterShot + 4
        ) { [weak self] in
            guard let self, self.isActive, self.triggerTime != nil,
                  self.movieOutput.isRecording
            else { return }
            self.beginSessionRecovery()
            self.finishSessionRecovery()
        }
    }

    private func updateStatus(_ text: String) {
        DispatchQueue.main.async {
            self.statusText = text
        }
    }

    private func updateLevel(_ score: Double) {
        DispatchQueue.main.async {
            self.soundLevel = min(1, max(0.04, score * 4.5))
        }
    }

    static func trimCapture(
        at sourceURL: URL,
        triggerTime: Double,
        timing: AiShotDurationPreset, kind: AiShotTriggerKind
    ) async throws -> AiShotResult {
        let asset = AVURLAsset(url: sourceURL)
        let assetDuration = try await asset.load(.duration)
        let duration = assetDuration.seconds
        let start = max(0, triggerTime - timing.beforeShot)
        let end = min(duration, triggerTime + timing.afterShot)
        guard triggerTime.isFinite, duration.isFinite, end - start >= 0.5 else {
            throw AiShotExportError.invalidTimeRange
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("AiShot-Cut-" + UUID().uuidString)
            .appendingPathExtension("mov")
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
        guard let exporter = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw AiShotExportError.cannotCreateExporter
        }

        exporter.outputURL = destination
        exporter.outputFileType = .mov
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: end - start, preferredTimescale: 600)
        )

        guard let videoTrack = try await asset.loadTracks(
            withMediaType: .video
        ).first else {
            throw AiShotExportError.videoTrackUnavailable
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = captureRenderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(
            start: .zero,
            duration: assetDuration
        )
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(
            assetTrack: videoTrack
        )
        layerInstruction.setTransform(
            aspectFillTransform(
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                renderSize: captureRenderSize
            ),
            at: .zero
        )
        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]
        exporter.videoComposition = videoComposition
        let exporterBox = ExportSessionBox(exporter)

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            exporterBox.exporter.exportAsynchronously {
                switch exporterBox.exporter.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
                    continuation.resume(
                        throwing: exporterBox.exporter.error
                            ?? AiShotExportError.exportFailed
                    )
                default:
                    continuation.resume(
                        throwing: AiShotExportError.exportFailed
                    )
                }
            }
        }

        let outputLength = try await AVURLAsset(url: destination).load(.duration).seconds
        guard outputLength.isFinite, outputLength > 0, outputLength <= end - start + 0.1 else {
            throw AiShotExportError.invalidTimeRange
        }
        completed = true
        return AiShotResult(
            kind: kind, url: destination,
            triggerTime: triggerTime - start
        )
    }

    private static func aspectFillTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let originalRect = CGRect(origin: .zero, size: naturalSize)
        let orientedRect = originalRect.applying(preferredTransform)
        let orientedSize = CGSize(
            width: abs(orientedRect.width),
            height: abs(orientedRect.height)
        )
        let scale = max(
            renderSize.width / max(1, orientedSize.width),
            renderSize.height / max(1, orientedSize.height)
        )
        let scaled = preferredTransform.concatenating(
            CGAffineTransform(scaleX: scale, y: scale)
        )
        let scaledRect = originalRect.applying(scaled)
        let translation = CGAffineTransform(
            translationX:
                (renderSize.width - scaledRect.width) / 2 - scaledRect.minX,
            y:
                (renderSize.height - scaledRect.height) / 2 - scaledRect.minY
        )
        return scaled.concatenating(translation)
    }

    /// Reads a user-selected movie without opening a camera or microphone.
    /// Both inputs enter the same frame differencer, sound classifier and impact fusion used during capture.
    static func detectRecordedSwing(at url: URL) async throws -> AiShotResult {
        let asset = AVURLAsset(url: url)
        guard let picture = try await asset.loadTracks(withMediaType: .video).first,
              let sound = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AiShotExportError.videoTrackUnavailable
        }
        let reader = try AVAssetReader(asset: asset)
        let video = AVAssetReaderTrackOutput(track: picture, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let audio = AVAssetReaderTrackOutput(track: sound, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32
        ])
        reader.add(video)
        reader.add(audio)
        guard reader.startReading() else { throw reader.error ?? AiShotExportError.exportFailed }
        defer { reader.cancelReading() }
        let detector = AiShotCameraController()
        detector.recordingStartTime = 0
        detector.isAutomaticAnalysisSuspended = false
        var frame = video.copyNextSampleBuffer()
        var block = audio.copyNextSampleBuffer()
        while (frame != nil || block != nil) && detector.triggerTime == nil {
            try Task.checkCancellation()
            let frameTime = frame.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? .infinity
            let blockTime = block.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? .infinity
            if frameTime <= blockTime, let buffer = frame {
                detector.handleVideoSample(buffer, at: frameTime)
                frame = video.copyNextSampleBuffer()
            } else if let buffer = block {
                detector.handleAudioSample(buffer, at: blockTime)
                block = audio.copyNextSampleBuffer()
            }
        }
        try Task.checkCancellation()
        if reader.status == .failed { throw reader.error ?? AiShotExportError.exportFailed }
        guard let time = detector.triggerTime else { throw AiShotExportError.noImpact }
        return try await trimCapture(at: url, triggerTime: time, timing: detector.durationPreset, kind: detector.triggerKind)
    }

    private enum AiShotExportError: LocalizedError {
        var errorDescription: String? {
            switch self {
            case .noImpact: "이 영상에서 스윙과 타격음을 찾지 못했습니다."
            case .videoTrackUnavailable: "영상과 소리가 담긴 파일을 선택하세요."
            case .invalidTimeRange: "감지한 장면의 앞뒤 구간이 너무 짧습니다."
            case .cannotCreateExporter, .exportFailed: "감지한 구간을 저장하지 못했습니다."
            }
        }
        case noImpact
        case invalidTimeRange
        case cannotCreateExporter
        case videoTrackUnavailable
        case exportFailed
    }
}

extension AiShotCameraController: AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate
{
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === audioOutput {
            handleAudioSample(sampleBuffer)
        } else if output === videoOutput {
            handleVideoSample(sampleBuffer)
        }
    }
}

extension AiShotCameraController: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        sessionQueue.async { [self] in
            guard outputURL?.lastPathComponent == outputFileURL.lastPathComponent else { return }
            outputURL = nil
            finishRecording(at: outputFileURL, error: error)
        }
    }

    private func finishRecording(at outputFileURL: URL, error: Error?) {
        guard isActive || triggerTime != nil else {
            try? FileManager.default.removeItem(at: outputFileURL)
            return
        }

        if discardNextRecordingResult {
            discardNextRecordingResult = false
            try? FileManager.default.removeItem(at: outputFileURL)
            sessionQueue.async { [weak self] in
                guard let self, self.isActive,
                      !self.isRecoveringFromInterruption,
                      self.session.isRunning,
                      !self.movieOutput.isRecording
                else { return }
                self.startRecording()
            }
            return
        }

        guard let triggerTime else {
            try? FileManager.default.removeItem(at: outputFileURL)
            sessionQueue.async { [weak self] in
                guard let self, self.isActive, self.session.isRunning else {
                    return
                }
                if self.pendingCameraPosition != nil {
                    self.finishCameraSwitchAndRestart()
                } else {
                    self.startRecording()
                }
            }
            return
        }
        let captureTiming = activeDurationPreset ?? durationPreset
        let kind = triggerKind
        let isPrivate = privateSession

        let finishedNormally = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
        guard error == nil || finishedNormally == true else {
            try? FileManager.default.removeItem(at: outputFileURL)
            updateStatus("촬영 파일을 마무리할 수 없습니다")
            sessionQueue.async { [weak self] in
                guard let self, self.isActive, self.session.isRunning else {
                    return
                }
                self.startRecording()
            }
            return
        }

        // 화면이 닫혀도 이미 감지한 장면은 저장소에 전달될 때까지 소유한다.
        Task { [self] in
            await MainActor.run { self.pendingExports += 1 }
            do {
                let capture = try await Self.trimCapture(
                    at: outputFileURL,
                    triggerTime: triggerTime,
                    timing: captureTiming, kind: kind
                )
                try? FileManager.default.removeItem(at: outputFileURL)
                await MainActor.run {
                    self.onCapture?(capture)
                    self.pendingExports -= 1
                }
            } catch {
                let message: String
                do {
                    _ = try AiShotPendingTrim.retain(recording: outputFileURL, trigger: triggerTime, timing: captureTiming,
                                                     kind: kind, isPrivate: isPrivate)
                    message = "촬영 구간을 자르지 못했습니다. 후보 화면에서 다시 시도할 수 있습니다."
                } catch {
                    try? FileManager.default.removeItem(at: outputFileURL)
                    message = "촬영 구간을 보관할 수 없습니다. 기기의 여유 공간을 확인해 주세요."
                }
                await MainActor.run {
                    self.onProcessingIssue?(message)
                    self.pendingExports -= 1
                }
            }
        }

        sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.isActive, self.session.isRunning else { return }
            if self.pendingCameraPosition != nil {
                self.finishCameraSwitchAndRestart()
            } else {
                self.startRecording()
            }
        }
    }
}
