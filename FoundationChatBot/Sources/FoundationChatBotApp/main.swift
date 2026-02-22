import SwiftUI
import FoundationModels
@preconcurrency import Speech
import AVFoundation
import ImagePlayground
import ImageIO

@available(macOS 16.0, *)
@MainActor
final class VoiceAssistantModel: ObservableObject {
    @Published var transcript: String = ""
    @Published var responseText: String = ""
    @Published var isListening: Bool = false
    @Published var statusText: String = "Idle"
    @Published var isSpeechEnabled: Bool = true
    @Published var generatedImage: CGImage?
    @Published var isGeneratingImage: Bool = false

    var captureReferenceImage: (() async -> CGImage?)?

    private let session = LanguageModelSession()

    private let audioEngine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var shouldSendOnStop: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private var responseTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?

    func requestPermissions() async {
        statusText = "Requesting permissions…"

        let micGranted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }

        guard micGranted else {
            statusText = "Microphone permission denied"
            return
        }

        let speechAuth = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }

        guard speechAuth == .authorized else {
            statusText = "Speech recognition not authorized"
            return
        }

        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                continuation.resume(returning: granted)
            }
        }

        statusText = "Ready"
    }

    func toggleListening() {
        if isListening {
            stopListening()
        } else {
            startListening()
        }
    }

    func startListening() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            statusText = "Speech recognizer unavailable"
            return
        }

        transcript = ""
        statusText = "Listening…"
        isListening = true
        shouldSendOnStop = true

        recognitionTask?.cancel()
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()

        do {
            try audioEngine.start()
        } catch {
            statusText = "Audio engine failed: \(error.localizedDescription)"
            isListening = false
            inputNode.removeTap(onBus: 0)
            recognitionRequest = nil
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }

            if let error {
                let nsError = error as NSError
                // Cancellation is expected when we stop the engine / endAudio / cancel the task.
                if nsError.code == 216 || (nsError.domain == "SFSpeechRecognizerErrorDomain" && nsError.code == 216) {
                    return
                }

                self.statusText = "STT error: \(error.localizedDescription)"
                self.shouldSendOnStop = false
                self.stopListening()
                return
            }

            if let result {
                self.transcript = result.bestTranscription.formattedString
                if result.isFinal {
                    self.shouldSendOnStop = false
                    self.stopListening()
                    Task { await self.sendToModelAndSpeak(self.transcript) }
                }
            }
        }
    }

    func stopListening() {
        guard isListening else { return }

        isListening = false
        statusText = "Processing…"

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil

        if shouldSendOnStop {
            shouldSendOnStop = false
            let text = transcript
            Task { await self.sendToModelAndSpeak(text) }
        }
    }

    func sendToModelAndSpeak(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusText = "Ready"
            return
        }

        if isImageRequest(trimmed) {
            await generateImage(from: trimmed)
            return
        }

        responseTask?.cancel()
        responseTask = Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await session.respond(to: trimmed)
                var reply = String(describing: response.rawContent).trimmingCharacters(in: .whitespacesAndNewlines)
                if reply.hasPrefix("\"") && reply.hasSuffix("\"") && reply.count >= 2 {
                    reply = String(reply.dropFirst().dropLast())
                }

                if Task.isCancelled { return }

                await MainActor.run {
                    self.responseText = reply
                }

                await MainActor.run {
                    if self.isSpeechEnabled {
                        self.statusText = "Speaking…"
                        self.speak(reply)
                        self.statusText = "Ready"
                    } else {
                        self.statusText = "Ready"
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.statusText = "Model error: \(error.localizedDescription)"
                }
            }
        }
    }

    func toggleSpeech() {
        isSpeechEnabled.toggle()
        if !isSpeechEnabled {
            stopSpeaking()
        }
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    func cancelResponse() {
        responseTask?.cancel()
        responseTask = nil
    }

    private func isImageRequest(_ text: String) -> Bool {
        let t = text.lowercased()

        let direct = [
            "generate an image",
            "generate image",
            "create an image",
            "make an image",
            "create a picture",
            "make a picture",
            "generate a picture",
            "create a photo",
            "generate a photo",
            "ai photo",
            "profile picture",
            "avatar",
            "headshot",
            "portrait"
        ]

        if direct.contains(where: { t.contains($0) }) {
            return true
        }

        // Common "me" transformation phrasing.
        // Examples:
        // - "make me look like a superhero"
        // - "generate an image of me to look like an anime character"
        // - "turn me into a cyborg"
        let hasMe = t.contains(" me ") || t.hasPrefix("me ") || t.hasSuffix(" me") || t.contains(" my ")
        let hasTransformVerb = t.contains("make me")
            || t.contains("turn me")
            || t.contains("transform me")
            || t.contains("convert me")
            || t.contains("reimagine me")
            || t.contains("redesign me")
        let hasImageCue = t.contains("look like")
            || t.contains("as a ")
            || t.contains("into a ")
            || t.contains("in the style of")
            || t.contains("style of")
            || t.contains("photo")
            || t.contains("picture")
            || t.contains("image")
            || t.contains("avatar")

        if hasMe && hasTransformVerb && hasImageCue {
            return true
        }

        // "image of me" / "picture of me" / "photo of me" patterns.
        if (t.contains("image of me") || t.contains("picture of me") || t.contains("photo of me")) {
            return true
        }

        return false
    }

    private func generateImage(from prompt: String) async {
        imageTask?.cancel()
        responseTask?.cancel()
        stopSpeaking()

        await MainActor.run {
            isGeneratingImage = true
            statusText = "Capturing photo…"
            generatedImage = nil
        }

        let reference = await captureReferenceImage?()

        await MainActor.run {
            statusText = "Generating image…"
        }

        imageTask = Task { [weak self] in
            guard let self else { return }
            do {
                let creator = try await ImageCreator()
                guard let style = creator.availableStyles.first else {
                    await MainActor.run {
                        self.statusText = "No image styles available"
                        self.isGeneratingImage = false
                    }
                    return
                }

                var concepts: [ImagePlaygroundConcept] = [.text(prompt)]
                if let reference {
                    concepts.append(.image(reference))
                }

                let stream = creator.images(for: concepts, style: style, limit: 1)
                for try await created in stream {
                    if Task.isCancelled { return }
                    await MainActor.run {
                        self.generatedImage = created.cgImage
                        self.isGeneratingImage = false
                        self.statusText = "Ready"
                    }
                    return
                }

                await MainActor.run {
                    self.statusText = "No image returned"
                    self.isGeneratingImage = false
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.statusText = "Image error: \(error.localizedDescription)"
                    self.isGeneratingImage = false
                }
            }
        }
    }

    private func speak(_ text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)
        synthesizer.speak(utterance)
    }
}

@available(macOS 16.0, *)
final class CameraPreviewModel: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "CameraPreviewModel.session")
    @Published var isAuthorized: Bool = false

    private let photoOutput = AVCapturePhotoOutput()
    private var photoContinuation: CheckedContinuation<CGImage?, Never>?

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        isAuthorized = (status == .authorized)

        sessionQueue.async { [weak self] in
            guard let self else { return }

            let status = AVCaptureDevice.authorizationStatus(for: .video)
            guard status == .authorized else { return }

            if !self.session.inputs.isEmpty {
                if !self.session.isRunning { self.session.startRunning() }
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                return
            }

            self.session.addInput(input)

            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }

            self.session.commitConfiguration()
            self.session.startRunning()
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func capturePhotoCGImage() async -> CGImage? {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else { return nil }

        return await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }

                guard self.photoContinuation == nil else {
                    continuation.resume(returning: nil)
                    return
                }

                self.photoContinuation = continuation
                let settings = AVCapturePhotoSettings()
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }
}

@available(macOS 16.0, *)
extension CameraPreviewModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let continuation = photoContinuation
        photoContinuation = nil

        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            continuation?.resume(returning: nil)
            return
        }

        continuation?.resume(returning: image)
    }
}

@available(macOS 16.0, *)
struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = PreviewContainerView(frame: .zero)
        view.wantsLayer = true
        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer = previewLayer
        view.layer?.addSublayer(previewLayer)
        context.coordinator.containerView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.containerView?.needsLayout = true
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var containerView: PreviewContainerView?
    }

    final class PreviewContainerView: NSView {
        var previewLayer: AVCaptureVideoPreviewLayer?

        override func layout() {
            super.layout()
            previewLayer?.frame = bounds
        }
    }
}

@available(macOS 16.0, *)
struct ContentView: View {
    @StateObject private var model = VoiceAssistantModel()
    @StateObject private var camera = CameraPreviewModel()

    var body: some View {
        ZStack {
            DottedGridBackground()
                .ignoresSafeArea()

            VStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Foundation Assistant")
                            .font(.system(size: 22, weight: .semibold))
                        Text("Space: start/stop listening")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text(model.statusText)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                        )
                }

                HStack(spacing: 12) {
                    Button {
                        model.toggleListening()
                    } label: {
                        Label(model.isListening ? "Stop" : "Start Listening", systemImage: model.isListening ? "stop.fill" : "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryVoiceButtonStyle(isListening: model.isListening))
                    .keyboardShortcut(.space, modifiers: [])

                    Button {
                        model.toggleSpeech()
                    } label: {
                        Label(model.isSpeechEnabled ? "Stop Speaking" : "Enable Speaking", systemImage: model.isSpeechEnabled ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryPillButtonStyle())

                    Button {
                        model.transcript = ""
                        model.responseText = ""
                    } label: {
                        Label("Clear", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryPillButtonStyle())
                }

                HStack(alignment: .top, spacing: 12) {
                    CardView(title: "Transcript", systemImage: "waveform") {
                        ScrollView {
                            Text(model.transcript.isEmpty ? "—" : model.transcript)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .font(.system(size: 14, weight: .regular))
                        }
                    }
                    .frame(height: 96)

                    CardView(title: "Assistant", systemImage: "sparkles") {
                        ScrollView {
                            Text(model.responseText.isEmpty ? "—" : model.responseText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .font(.system(size: 14, weight: .regular))
                        }
                    }
                    .frame(height: 120)
                }

                CardView(title: "Generated Image", systemImage: "photo") {
                    ZStack {
                        if let image = model.generatedImage {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else if model.isGeneratingImage {
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("Generating…")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text("Say: ‘generate an image…’")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                .frame(height: 220)
            }
            .padding(18)
            .frame(minWidth: 760, minHeight: 480)

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    ZStack(alignment: .bottomLeading) {
                        Group {
                            if camera.isAuthorized {
                                CameraPreviewView(session: camera.session)
                            } else {
                                ZStack {
                                    Color.black.opacity(0.35)
                                    VStack(spacing: 8) {
                                        Image(systemName: "video.slash")
                                            .font(.system(size: 22, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                        Text("Camera Off")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        )

                        Text("You")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(10)
                    }
                    .frame(width: 200, height: 140)
                    .shadow(color: .black.opacity(0.35), radius: 18, x: 0, y: 10)
                    .padding(18)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await model.requestPermissions()
            camera.start()
            model.captureReferenceImage = { await camera.capturePhotoCGImage() }
        }
    }
}

@available(macOS 16.0, *)
private struct DottedGridBackground: View {
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Canvas { context, _ in
                let spacing: CGFloat = 18
                let dot: CGFloat = 1.2

                for y in stride(from: 0, through: size.height, by: spacing) {
                    for x in stride(from: 0, through: size.width, by: spacing) {
                        let rect = CGRect(x: x, y: y, width: dot, height: dot)
                        context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.07)))
                    }
                }
            }
            .background(
                LinearGradient(
                    colors: [Color.black, Color(red: 0.03, green: 0.03, blue: 0.05)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                RadialGradient(
                    colors: [Color.white.opacity(0.10), Color.clear],
                    center: .topLeading,
                    startRadius: 40,
                    endRadius: max(size.width, size.height)
                )
                .blendMode(.screen)
            )
        }
    }
}

@available(macOS 16.0, *)
private struct CardView<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }

            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.thinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }
}

@available(macOS 16.0, *)
private struct PrimaryVoiceButtonStyle: ButtonStyle {
    let isListening: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .foregroundStyle(.white)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isListening ? Color.red.opacity(0.85) : Color.blue.opacity(0.85))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(configuration.isPressed ? 0.25 : 0.15), lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

@available(macOS 16.0, *)
private struct SecondaryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(configuration.isPressed ? 0.20 : 0.12), lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

@available(macOS 16.0, *)
@main
struct FoundationChatBotApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
