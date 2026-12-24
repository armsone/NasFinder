#if !targetEnvironment(macCatalyst)
import SwiftUI

enum AiShotCaptureDestination { case exit, candidates }

struct AiShotCaptureView: View {
    let isPrivate: Bool
    let processingIssue: @MainActor @Sendable (String) -> Void
    let captured: @MainActor @Sendable (AiShotResult) -> Void
    let close: @MainActor @Sendable (AiShotCaptureDestination) -> Void
    @StateObject private var camera = AiShotCameraController()
    @AppStorage("nasfinder.aishot.sensitivity") private var sensitivity = AiShotSensitivity.automatic
    @AppStorage("nasfinder.aishot.duration") private var duration = AiShotDurationPreset.normal
    @State private var closing = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { leave(.exit) } label: {
                    Label("AiShot 나가기", systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(minHeight: 44)
                }.accessibilityHint("촬영을 끝내고 이전 화면으로 돌아갑니다")
                Spacer()
                Button("후보 보기") { leave(.candidates) }
                    .frame(minHeight: 44).accessibilityHint("이번 촬영에서 감지한 장면을 봅니다")
            }.font(.headline).disabled(closing).padding(.horizontal, 18).frame(minHeight: 52)
            AiShotPreviewView(camera: camera)
                .overlay(alignment: .topLeading) {
                    Label(closing ? "촬영 마치는 중" : (camera.statusText.isEmpty ? camera.capturePhase.title : camera.statusText),
                          systemImage: camera.isTriggered ? "record.circle" : "waveform")
                        .padding(8).background(.black.opacity(0.7), in: Capsule()).padding(12)
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                        ProgressView(value: camera.soundLevel).frame(width: 72).tint(.white)
                    }.padding(8).background(.black.opacity(0.7), in: Capsule()).padding(12)
                        .accessibilityLabel("현장음 입력")
                }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(camera.lensZoomFactors, id: \.self) { factor in
                        Button(String(format: "%g×", factor)) { camera.setZoom(factor) }
                            .fontWeight(abs(camera.zoomFactor - factor) < 0.05 ? .bold : .regular)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    Button { camera.switchCamera() } label: { Image(systemName: "camera.rotate").frame(width: 44, height: 44) }
                        .accessibilityLabel("카메라 전환").disabled(camera.isSwitchingCamera)
                }.padding(.horizontal, 14)
            }
            HStack {
                Menu { Picker("민감도", selection: $sensitivity) { ForEach(AiShotSensitivity.allCases) { Text($0.title).tag($0) } } }
                    label: { Label(sensitivity.title, systemImage: "waveform") }
                Spacer()
                Menu { Picker("타격 전후 촬영 길이", selection: $duration) { ForEach(AiShotDurationPreset.allCases) { Text($0.timingDescription).tag($0) } } }
                    label: { Text(duration.timingDescription).monospacedDigit() }
            }.padding(.horizontal, 18).frame(minHeight: 44)
            Button { camera.triggerManualCapture() } label: {
                Label("지금 장면 담기", systemImage: "record.circle").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).tint(MoviePalette.teal)
                .disabled(!camera.isReadyForTrigger || camera.isTriggered).padding(.horizontal, 16)
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-NasFinderAiShotFixture") {
                Button("확인용 장면 감지") {
                    let deliver = captured, issue = processingIssue
                    Task {
                        do { deliver(try await AiShotCameraController.detectFixture(at: URL.documentsDirectory.appendingPathComponent("NF2430-AiShot-control.mp4"))) }
                        catch { issue(error.localizedDescription) }
                    }
                }
            }
            #endif
        }
        .foregroundStyle(.white).tint(.white).background(.black).interactiveDismissDisabled()
        .task {
            camera.onCapture = captured
            camera.onProcessingIssue = processingIssue
            camera.setSensitivity(sensitivity)
            camera.setDurationPreset(duration)
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-NasFinderAiShotFixture") { return }
            #endif
            await camera.start(isPrivate: isPrivate)
        }
        .onChange(of: sensitivity) { _, value in camera.setSensitivity(value) }
        .onChange(of: duration) { _, value in camera.setDurationPreset(value) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                if closing { camera.cancel() } else { leave(.candidates, preservingTail: false) }
            }
        }
        .onDisappear { camera.cancel() }
    }

    private func leave(_ destination: AiShotCaptureDestination, preservingTail: Bool = true) {
        guard !closing else { return }
        closing = true
        camera.finishCapture(preservingTail: preservingTail) { close(destination) }
    }
}
#endif
