import Foundation
import AppKit
import AVFoundation

final class TTSManager: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = TTSManager()

    @Published var isLoading: Bool = false
    @Published var isSpeaking: Bool = false
    @Published var lastStatusMessage: String = ""

    private var audioPlayer: AVAudioPlayer?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var activeTask: Task<Void, Never>?

    private override init() {
        super.init()
        speechSynthesizer.delegate = self
    }

    func toggleSpeak(_ text: String) {
        if isSpeaking || isLoading {
            stop()
            ToastHUD.shared.show("已停止朗读")
        } else {
            speak(text)
        }
    }

    func speak(_ rawText: String) {
        let cleaned = rawText
            .replacingOccurrences(of: "```[\\s\\S]*?```", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[#*`>_~]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else {
            ToastHUD.shared.show("没有可朗读的文字内容")
            return
        }

        stop()
        let cfg = SettingsStore.shared.ttsConfig

        if cfg.provider == .system {
            speakWithSystem(cleaned, config: cfg)
            return
        }

        let key = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            let msg = "「\(cfg.provider.displayName)」尚未填写 API Key，已自动切换为系统离线朗读"
            AppLogger.shared.warn("TTS API key empty for \(cfg.provider.displayName), falling back to system TTS")
            ToastHUD.shared.show(msg)
            speakWithSystem(cleaned, config: cfg)
            return
        }

        isLoading = true
        lastStatusMessage = "正在合成语音..."
        ToastHUD.shared.show("正在合成语音...", duration: 1.5)

        let truncated = String(cleaned.prefix(1500))
        activeTask = Task {
            do {
                let audioData: Data
                if cfg.provider == .qwenDashScope && cfg.baseURL.lowercased().contains("dashscope.aliyuncs.com") {
                    audioData = try await fetchDashScopeQwenTTS(text: truncated, config: cfg)
                } else {
                    audioData = try await fetchOpenAICompatibleTTS(text: truncated, config: cfg)
                }
                if Task.isCancelled { return }
                await MainActor.run {
                    self.isLoading = false
                    self.playAudioData(audioData)
                }
            } catch {
                if Task.isCancelled { return }
                AppLogger.shared.error("TTS Error [\(cfg.provider.displayName) / \(cfg.modelName)]: \(error.localizedDescription)")
                await MainActor.run {
                    self.isLoading = false
                    self.isSpeaking = false
                    self.lastStatusMessage = "语音合成失败：\(error.localizedDescription)"
                    ToastHUD.shared.show("朗读失败：\(error.localizedDescription.prefix(50))", duration: 3.0)
                }
            }
        }
    }

    func stop() {
        activeTask?.cancel()
        activeTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        DispatchQueue.main.async {
            self.isLoading = false
            self.isSpeaking = false
        }
    }

    // MARK: - System Offline TTS (AVSpeechSynthesizer)

    private func speakWithSystem(_ text: String, config: TTSConfig) {
        let utterance = AVSpeechUtterance(string: text)
        let clampedSpeed = min(max(config.speed, 0.5), 2.0)
        // Map 1.0 -> AVSpeechUtteranceDefaultSpeechRate (~0.5)
        utterance.rate = Float(AVSpeechUtteranceDefaultSpeechRate) * Float(clampedSpeed)

        let langCode: String
        if config.voice == "auto" || config.voice.isEmpty {
            langCode = Self.detectLanguageCode(for: text)
        } else {
            langCode = config.voice
        }
        utterance.voice = AVSpeechSynthesisVoice(language: langCode)

        isSpeaking = true
        lastStatusMessage = "正在使用系统语音朗读（\(langCode)）"
        speechSynthesizer.speak(utterance)
    }

    private static func detectLanguageCode(for text: String) -> String {
        var hangul = 0, kana = 0, cjk = 0, latin = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0xAC00...0xD7A3).contains(v) { hangul += 1 }
            else if (0x3040...0x30FF).contains(v) { kana += 1 }
            else if (0x4E00...0x9FFF).contains(v) { cjk += 1 }
            else if (0x0041...0x007A).contains(v) { latin += 1 }
        }
        if hangul > 2 { return "ko-KR" }
        if kana > 2 { return "ja-JP" }
        if cjk >= latin / 3 && cjk > 0 { return "zh-CN" }
        return "en-US"
    }

    // MARK: - OpenAI / SiliconFlow / Compatible Relay TTS (/audio/speech)

    private func fetchOpenAICompatibleTTS(text: String, config: TTSConfig) async throws -> Data {
        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpoint = trimmedBase.hasSuffix("/audio/speech") ? trimmedBase : "\(trimmedBase)/audio/speech"
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "LuminaTTS", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 TTS 接口地址"])
        }

        let body: [String: Any] = [
            "model": config.modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            "input": text,
            "voice": config.voice.trimmingCharacters(in: .whitespacesAndNewlines),
            "response_format": "mp3",
            "speed": min(max(config.speed, 0.25), 4.0)
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "LuminaTTS", code: -2, userInfo: [NSLocalizedDescriptionKey: "无网络响应"])
        }
        if !(200...299).contains(http.statusCode) {
            let errText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "LuminaTTS", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(errText.prefix(200))"])
        }
        return data
    }

    // MARK: - Alibaba DashScope Qwen TTS

    private func fetchDashScopeQwenTTS(text: String, config: TTSConfig) async throws -> Data {
        let trimmedURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL) else {
            throw NSError(domain: "LuminaTTS", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的百炼 TTS 地址"])
        }

        let body: [String: Any] = [
            "model": config.modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            "input": [
                "text": text,
                "voice": config.voice.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "LuminaTTS", code: -2, userInfo: [NSLocalizedDescriptionKey: "无网络响应"])
        }
        if !(200...299).contains(http.statusCode) {
            let errText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "LuminaTTS", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(errText.prefix(200))"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = json["output"] as? [String: Any],
              let audio = output["audio"] as? [String: Any] else {
            throw NSError(domain: "LuminaTTS", code: -3, userInfo: [NSLocalizedDescriptionKey: "百炼返回格式异常"])
        }

        if let b64 = audio["data"] as? String, !b64.isEmpty, let decoded = Data(base64Encoded: b64) {
            return decoded
        }
        if let audioURLStr = audio["url"] as? String, let audioURL = URL(string: audioURLStr) {
            let (wavData, _) = try await URLSession.shared.data(from: audioURL)
            return wavData
        }
        throw NSError(domain: "LuminaTTS", code: -4, userInfo: [NSLocalizedDescriptionKey: "未在百炼响应中找到音频数据"])
    }

    // MARK: - Playback & Delegates

    private func playAudioData(_ data: Data) {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.enableRate = true
            let speed = SettingsStore.shared.ttsConfig.speed
            if SettingsStore.shared.ttsConfig.provider == .qwenDashScope {
                player.rate = Float(min(max(speed, 0.5), 2.0))
            }
            player.prepareToPlay()
            player.play()
            self.audioPlayer = player
            self.isSpeaking = true
            self.lastStatusMessage = "正在播放语音..."
            AppLogger.shared.info("TTS playback started (\(data.count) bytes)")
        } catch {
            AppLogger.shared.error("AVAudioPlayer failed: \(error.localizedDescription)")
            self.isSpeaking = false
            self.lastStatusMessage = "音频播放失败：\(error.localizedDescription)"
            ToastHUD.shared.show("音频播放失败")
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            self.isSpeaking = false
            self.audioPlayer = nil
            self.lastStatusMessage = ""
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.isSpeaking = false
            self.lastStatusMessage = ""
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.isSpeaking = false
        }
    }
}
