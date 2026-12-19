import Foundation
import AVFoundation
import Speech
import Combine

/// On-device streaming speech-to-text built on macOS 26 SpeechAnalyzer / SpeechTranscriber.
/// Audio never leaves the machine.
@MainActor
final class VoiceInputService: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var isPreparing = false
    @Published var volatileText = ""
    @Published var finalText = ""
    @Published var errorMessage: String?

    /// Called for in-progress (volatile) recognition text. Also acts as a speech-activity signal.
    var onVolatile: ((String) -> Void)?
    /// Called whenever a finalized segment of speech is produced.
    var onFinal: ((String) -> Void)?

    private var audioEngine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var analyzerContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analysisTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?

    func start(localeIdentifier: String) async {
        guard !isListening, !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        errorMessage = nil
        volatileText = ""
        finalText = ""

        let micGranted = await AVCaptureDevice.requestAccess(for: .audio)
        guard micGranted else {
            errorMessage = "未获得麦克风权限，请在“系统设置 → 隐私与安全性 → 麦克风”中允许 SandWork。"
            return
        }
        let speechStatus: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else {
            errorMessage = "未获得语音识别权限，请在“系统设置 → 隐私与安全性 → 语音识别”中允许 SandWork。"
            return
        }

        let preferred = Locale(identifier: localeIdentifier)
        var resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred)
        if resolvedLocale == nil {
            resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
        }
        guard let resolved = resolvedLocale else {
            errorMessage = "当前系统不支持端侧语音识别。"
            return
        }

        let transcriber = SpeechTranscriber(locale: resolved,
                                            transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [.audioTimeRange])

        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        if assetStatus != .installed {
            if assetStatus == .unsupported {
                errorMessage = "当前语言的端侧语音识别资源不可用。"
                return
            }
            if let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                do {
                    try await request.downloadAndInstall()
                } catch {
                    errorMessage = "下载语音识别资源失败：\(error.localizedDescription)"
                    return
                }
            }
        }
        _ = try? await AssetInventory.reserve(locale: resolved)

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        if let bestFormat {
            do {
                try await analyzer.prepareToAnalyze(in: bestFormat)
            } catch {
                errorMessage = "准备语音识别失败：\(error.localizedDescription)"
                return
            }
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            errorMessage = "未检测到可用的麦克风输入设备。"
            return
        }
        let targetFormat = bestFormat ?? inputFormat
        let converter: AVAudioConverter? = (targetFormat == inputFormat) ? nil : AVAudioConverter(from: inputFormat, to: targetFormat)

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            guard let converter else {
                continuation.yield(AnalyzerInput(buffer: buffer))
                return
            }
            let ratio = targetFormat.sampleRate / inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var provided = false
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            if (status == .haveData || status == .inputRanDry), output.frameLength > 0 {
                continuation.yield(AnalyzerInput(buffer: output))
            }
        }

        self.audioEngine = engine
        self.analyzer = analyzer
        self.transcriber = transcriber
        self.analyzerContinuation = continuation

        resultsTask = Task { @MainActor [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { break }
                    let text = String(result.text.characters)
                    if result.isFinal {
                        if !text.isEmpty {
                            self.finalText += text
                            self.volatileText = ""
                            self.onFinal?(text)
                        }
                    } else {
                        self.volatileText = text
                        if !text.isEmpty { self.onVolatile?(text) }
                    }
                }
            } catch {
                guard let self, !Task.isCancelled, self.isListening else { return }
                self.errorMessage = "语音识别中断：\(error.localizedDescription)"
            }
        }

        analysisTask = Task { [weak analyzer, weak self] in
            guard let analyzer else { return }
            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                await MainActor.run {
                    if let self, self.isListening, !Task.isCancelled {
                        self.errorMessage = "语音识别中断：\(error.localizedDescription)"
                    }
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
            isListening = true
        } catch {
            errorMessage = "启动麦克风失败：\(error.localizedDescription)"
            cleanupAfterFailure()
        }
    }

    func stop() async {
        guard isListening else { return }
        isListening = false
        analyzerContinuation?.finish()
        analyzerContinuation = nil
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil

        if let analyzer {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        try? await Task.sleep(for: .milliseconds(40))
        resultsTask?.cancel()
        analysisTask?.cancel()
        resultsTask = nil
        analysisTask = nil
        analyzer = nil
        transcriber = nil

        // Flush any trailing volatile segment that never received a final result.
        if !volatileText.isEmpty {
            let text = volatileText
            volatileText = ""
            finalText += text
            onFinal?(text)
        }
    }

    private func cleanupAfterFailure() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        analyzerContinuation?.finish()
        resultsTask?.cancel()
        analysisTask?.cancel()
        audioEngine = nil
        analyzer = nil
        transcriber = nil
        analyzerContinuation = nil
        resultsTask = nil
        analysisTask = nil
        isListening = false
    }
}