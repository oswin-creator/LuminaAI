import Foundation
import AppKit
import SwiftUI
import AVFoundation

// MARK: - Playback State

enum TTSPlaybackState: Equatable {
    case idle
    case synthesizing
    case playing
    case paused
}

// MARK: - Global Singleton TTS Manager

final class TTSManager: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = TTSManager()

    @Published var state: TTSPlaybackState = .idle
    @Published var lastStatusMessage: String = ""
    @Published var wavePhase: CGFloat = 0

    var isLoading: Bool { state == .synthesizing }
    var isSpeaking: Bool { state == .playing }

    private var audioPlayer: AVAudioPlayer?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var activeTask: Task<Void, Never>?
    private var currentRequestID: UUID = UUID()
    private var waveTimer: Timer?

    private override init() {
        super.init()
        speechSynthesizer.delegate = self
    }

    func togglePreviewSpeak(_ text: String) {
        if state != .idle {
            stopAndDismiss()
        } else {
            speak(text, near: nil, showFloatingCapsule: false)
        }
    }

    func speak(_ rawText: String, near anchorPoint: NSPoint?, showFloatingCapsule: Bool = true) {
        let cleaned = rawText
            .replacingOccurrences(of: "```[\\s\\S]*?```", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[#*`>_~]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else {
            ToastHUD.shared.show("没有可朗读的文字内容")
            return
        }

        // Singleton conflict protection: immediately abort any previous network request or audio
        stopInternal(dismissCapsule: false)
        let reqID = UUID()
        currentRequestID = reqID

        let cfg = SettingsStore.shared.ttsConfig

        if showFloatingCapsule {
            TTSCapsuleController.shared.show(near: anchorPoint ?? NSEvent.mouseLocation)
        }

        if cfg.provider == .system {
            speakWithSystem(cleaned, config: cfg, requestID: reqID)
            return
        }

        let key = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            let msg = "「\(cfg.provider.displayName)」尚未填写 API Key，已切换为系统离线朗读"
            AppLogger.shared.warn("TTS API key empty for \(cfg.provider.displayName), falling back to system TTS")
            ToastHUD.shared.show(msg)
            speakWithSystem(cleaned, config: cfg, requestID: reqID)
            return
        }

        state = .synthesizing
        lastStatusMessage = "正在合成语音..."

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
                    guard self.currentRequestID == reqID else { return }
                    self.playAudioData(audioData, requestID: reqID)
                }
            } catch {
                if Task.isCancelled { return }
                AppLogger.shared.error("TTS Error [\(cfg.provider.displayName) / \(cfg.modelName)]: \(error.localizedDescription)")
                await MainActor.run {
                    guard self.currentRequestID == reqID else { return }
                    self.state = .idle
                    self.stopWaveAnimation()
                    self.lastStatusMessage = "语音合成失败：\(error.localizedDescription)"
                    ToastHUD.shared.show("朗读失败：\(error.localizedDescription.prefix(50))", duration: 2.8)
                    TTSCapsuleController.shared.dismissAnimated()
                }
            }
        }
    }

    func togglePauseResume() {
        switch state {
        case .playing:
            pause()
        case .paused:
            resume()
        default:
            break
        }
    }

    func pause() {
        guard state == .playing else { return }
        if let player = audioPlayer, player.isPlaying {
            player.pause()
        } else if speechSynthesizer.isSpeaking {
            speechSynthesizer.pauseSpeaking(at: .immediate)
        }
        state = .paused
        stopWaveAnimation()
        lastStatusMessage = "已暂停朗读"
    }

    func resume() {
        guard state == .paused else { return }
        if let player = audioPlayer {
            player.play()
        } else if speechSynthesizer.isPaused {
            speechSynthesizer.continueSpeaking()
        }
        state = .playing
        startWaveAnimation()
        lastStatusMessage = "正在朗读..."
    }

    func stopAndDismiss() {
        stopInternal(dismissCapsule: true)
    }

    private func stopInternal(dismissCapsule: Bool) {
        currentRequestID = UUID() // Invalidate any in-flight callbacks
        activeTask?.cancel()
        activeTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        if speechSynthesizer.isSpeaking || speechSynthesizer.isPaused {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        stopWaveAnimation()
        state = .idle
        lastStatusMessage = ""
        if dismissCapsule {
            TTSCapsuleController.shared.dismissAnimated()
        }
    }

    // MARK: - Lightweight Waveform Animation Timer (Runs ONLY While Playing)

    private func startWaveAnimation() {
        stopWaveAnimation()
        let timer = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            guard let self = self, self.state == .playing else { return }
            self.wavePhase += 0.28
            if self.wavePhase > .pi * 2 { self.wavePhase -= .pi * 2 }
        }
        RunLoop.main.add(timer, forMode: .common)
        waveTimer = timer
    }

    private func stopWaveAnimation() {
        waveTimer?.invalidate()
        waveTimer = nil
    }

    // MARK: - System Offline TTS (AVSpeechSynthesizer)

    private func speakWithSystem(_ text: String, config: TTSConfig, requestID: UUID) {
        guard currentRequestID == requestID else { return }
        let utterance = AVSpeechUtterance(string: text)
        let clampedSpeed = min(max(config.speed, 0.5), 2.0)
        utterance.rate = Float(AVSpeechUtteranceDefaultSpeechRate) * Float(clampedSpeed)

        let langCode: String
        if config.voice == "auto" || config.voice.isEmpty {
            langCode = Self.detectLanguageCode(for: text)
        } else {
            langCode = config.voice
        }
        utterance.voice = AVSpeechSynthesisVoice(language: langCode)

        state = .playing
        startWaveAnimation()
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
        if let audioURLStr = audio["url"] as? String {
            // Alibaba DashScope OSS returns http:// links by default; upgrade to https:// cleanly
            let secureStr = audioURLStr.hasPrefix("http://")
                ? "https://" + audioURLStr.dropFirst(7)
                : audioURLStr
            if let httpsURL = URL(string: secureStr),
               let (wavData, resp) = try? await URLSession.shared.data(from: httpsURL),
               let httpResp = resp as? HTTPURLResponse,
               (200...299).contains(httpResp.statusCode) {
                return wavData
            }
            if let origURL = URL(string: audioURLStr) {
                let (wavData, _) = try await URLSession.shared.data(from: origURL)
                return wavData
            }
        }
        throw NSError(domain: "LuminaTTS", code: -4, userInfo: [NSLocalizedDescriptionKey: "未在百炼响应中找到音频数据"])
    }

    // MARK: - Playback & Auto-Dismiss Delegates

    private func playAudioData(_ data: Data, requestID: UUID) {
        guard currentRequestID == requestID else { return }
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
            self.state = .playing
            self.startWaveAnimation()
            self.lastStatusMessage = "正在朗读..."
            AppLogger.shared.info("TTS playback started (\(data.count) bytes)")
        } catch {
            AppLogger.shared.error("AVAudioPlayer failed: \(error.localizedDescription)")
            self.state = .idle
            self.stopWaveAnimation()
            self.lastStatusMessage = "音频播放失败：\(error.localizedDescription)"
            ToastHUD.shared.show("音频播放失败")
            TTSCapsuleController.shared.dismissAnimated()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.state = .idle
            self.stopWaveAnimation()
            self.lastStatusMessage = ""
            TTSCapsuleController.shared.dismissAnimated()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if self.state == .playing || self.state == .paused {
                self.state = .idle
                self.stopWaveAnimation()
                self.lastStatusMessage = ""
                TTSCapsuleController.shared.dismissAnimated()
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.stopWaveAnimation()
        }
    }
}

// MARK: - Floating TTS Control Capsule Controller (Non-Activating, Draggable, Stays Open on Outside Click)

final class TTSCapsuleController {
    static let shared = TTSCapsuleController()

    private var panel: NSPanel?

    private init() {}

    func show(near anchorPoint: NSPoint) {
        DispatchQueue.main.async {
            let width: CGFloat = 204
            let height: CGFloat = 68

            if let existing = self.panel {
                // Smoothly keep or reposition existing capsule when starting a new read-aloud
                existing.alphaValue = 1.0
                existing.orderFrontRegardless()
                return
            }

            let screen = NSScreen.screens.first(where: { NSMouseInRect(anchorPoint, $0.frame, false) }) ?? NSScreen.main
            let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            var x = anchorPoint.x - width / 2
            x = max(bounds.minX + 8, min(x, bounds.maxX - width - 8))
            var y = anchorPoint.y + 8
            if y + height > bounds.maxY - 8 {
                y = anchorPoint.y - height - 8
            }

            let p = NSPanel(
                contentRect: NSRect(x: x, y: y, width: width, height: height),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.identifier = NSUserInterfaceItemIdentifier("LuminaTTSCapsule")
            p.hidesOnDeactivate = false
            p.level = .statusBar
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false // Clean SwiftUI shadow inside transparent padding
            p.isMovableByWindowBackground = true // Freely draggable anywhere
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

            let hosting = NSHostingView(rootView: TTSControlCapsuleView(tts: TTSManager.shared))
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = NSColor.clear.cgColor
            p.contentView = hosting
            p.alphaValue = 0
            p.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().alphaValue = 1.0
            }

            self.panel = p
        }
    }

    func dismissAnimated() {
        DispatchQueue.main.async {
            guard let p = self.panel else { return }
            self.panel = nil
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                p.animator().alphaValue = 0.0
            }, completionHandler: {
                p.orderOut(nil)
                p.contentView = nil
            })
        }
    }
}

// MARK: - Mini Frosted-Glass TTS Control Capsule View (Zero @State)

struct TTSControlCapsuleView: View {
    @ObservedObject var tts: TTSManager

    var body: some View {
        HStack(spacing: 8) {
            switch tts.state {
            case .synthesizing:
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 18, height: 18)

                Text("合成中...")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(Color(red: 0.14, green: 0.15, blue: 0.17))
                    .fixedSize(horizontal: true, vertical: false)

            case .playing:
                Button(action: { tts.togglePauseResume() }) {
                    HStack(spacing: 7) {
                        waveformBars(animated: true)
                        Text("朗读中")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(Color(red: 0.12, green: 0.13, blue: 0.15))
                        Image(systemName: "pause.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(white: 0.42))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.045)))
                }
                .buttonStyle(.plain)
                .help("点击暂停朗读")

            case .paused:
                Button(action: { tts.togglePauseResume() }) {
                    HStack(spacing: 7) {
                        waveformBars(animated: false)
                        Text("已暂停")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(Color(white: 0.36))
                        Image(systemName: "play.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(Color(red: 0.15, green: 0.16, blue: 0.18))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.055)))
                }
                .buttonStyle(.plain)
                .help("点击从断点继续朗读")

            case .idle:
                Text("已停止")
                    .font(.system(size: 12))
                    .foregroundColor(Color(white: 0.45))
            }

            // Always-available close & stop button (single click aborts synthesis or stops playback)
            Button(action: { tts.stopAndDismiss() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color(white: 0.36))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.black.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .help("停止朗读并关闭")
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            ZStack {
                LightGlassBlurView()
                    .clipShape(Capsule())
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.76), Color.white.opacity(0.54)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Capsule()
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.95), Color.white.opacity(0.42)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.1
                    )
            }
            .shadow(color: Color.black.opacity(0.16), radius: 10, x: 0, y: 4)
        )
        .padding(14) // Transparent outer margin for clean shadow
    }

    private func waveformBars(animated: Bool) -> some View {
        let h1: CGFloat = animated ? 5 + 7 * abs(sin(tts.wavePhase)) : 5
        let h2: CGFloat = animated ? 5 + 9 * abs(sin(tts.wavePhase + 1.1)) : 9
        let h3: CGFloat = animated ? 5 + 7 * abs(sin(tts.wavePhase + 2.2)) : 6
        let barColor = animated ? Color(red: 0.16, green: 0.17, blue: 0.20) : Color(white: 0.55)

        return HStack(spacing: 2.2) {
            Capsule().fill(barColor).frame(width: 2.4, height: h1)
            Capsule().fill(barColor).frame(width: 2.4, height: h2)
            Capsule().fill(barColor).frame(width: 2.4, height: h3)
        }
        .frame(width: 14, height: 15, alignment: .center)
    }
}
