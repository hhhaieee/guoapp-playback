import Foundation
import AVFoundation
import Speech
import Flutter

/// AI 实时识别字幕（iOS）。
///
/// 采用「麦克风听外放」方案（与市面上字幕 App 一致）：
/// - 视频经扬声器播放，App 用麦克风采集环境音，交给 SFSpeechRecognizer 识别。
///   这样无论网络流、本地文件、HLS 还是外语片都能识别，不依赖 AVAssetReader
///   去解析播放器正在用的媒体地址（那条路对网络流根本读不到音轨）。
/// - 支持中文/日语/英语，在线识别（端上未必下载了对应语言模型，在线才可靠）。
/// - 采集在串行后台队列启停；识别回调切回主线程后节流再发往 Dart。
/// - 任何失败只回调 status（带 reason），绝不影响播放器播放。
final class SpeechSubtitle: NSObject {
  private let channel: FlutterMethodChannel
  private let workQueue = DispatchQueue(label: "duanju.speech.work", qos: .utility)

  private var recognizer: SFSpeechRecognizer?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private let audioEngine = AVAudioEngine()

  private var generation: Int = 0
  private var running = false
  private var lastEmit: Date = .distantPast
  private var lastText = ""
  private var language = "zh-CN"

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "duanju/speech", binaryMessenger: messenger)
    super.init()
    applyLanguage("zh-CN")
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "supported":
        result(true)
      case "authorize":
        self.authorize { result($0) }
      case "start":
        let args = call.arguments as? [String: Any] ?? [:]
        self.start(args)
        result(true)
      case "stop":
        self.stop()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    stopLocked()
  }

  private func applyLanguage(_ code: String) {
    language = code
    recognizer = SFSpeechRecognizer(locale: Locale(identifier: code))
  }

  private var recognitionAvailable: Bool {
    guard let recognizer, recognizer.isAvailable else { return false }
    return true
  }

  /// 语音识别 + 麦克风双重授权。
  private func authorize(_ completion: @escaping (Bool) -> Void) {
    func speechAuth() {
      switch SFSpeechRecognizer.authorizationStatus() {
      case .authorized:
        completion(true)
      case .notDetermined:
        SFSpeechRecognizer.requestAuthorization { status in
          DispatchQueue.main.async { completion(status == .authorized) }
        }
      default:
        completion(false)
      }
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      speechAuth()
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .audio) { ok in
        DispatchQueue.main.async {
          if ok { speechAuth() } else { completion(false) }
        }
      }
    default:
      completion(false)
    }
  }

  func start(_ args: [String: Any]) {
    if let code = args["language"] as? String, !code.isEmpty, code != language {
      applyLanguage(code)
    }
    guard recognitionAvailable else {
      emit(status: "unsupported", reason: "recognizer unavailable for \(language)")
      return
    }
    authorize { [weak self] ok in
      guard let self else { return }
      guard ok else {
        self.emit(status: "denied", reason: "speech/mic authorization denied")
        return
      }
      self.workQueue.async { self.begin() }
    }
  }

  private func begin() {
    stopLocked()
    generation += 1
    let gen = generation
    running = true
    lastText = ""
    lastEmit = .distantPast

    guard let recognizer, recognizer.isAvailable else {
      finish(gen: gen, status: "unsupported", reason: "recognizer unavailable")
      return
    }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    // 在线识别：端上未必有中文/日语/英语模型，用在线保证多语种都能识别。
    request.requiresOnDeviceRecognition = false
    request.taskHint = .dictation

    let inputNode = audioEngine.inputNode
    let format = inputNode.outputFormat(forBus: 0)
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      guard let self, self.generation == gen, self.running else { return }
      request.append(buffer)
    }

    audioEngine.prepare()
    do {
      try audioEngine.start()
    } catch {
      finish(gen: gen, status: "error", reason: "audio engine start failed: \(error.localizedDescription)")
      return
    }

    let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self, self.generation == gen, self.running else { return }
      if let result {
        let text = result.bestTranscription.formattedString
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
          self.emit(text: text, final: result.isFinal, gen: gen)
        }
        if result.isFinal {
          // 系统已断句：清空累积，等待下一段。
          self.lastText = ""
        }
      }
      if let error {
        self.finish(gen: gen, status: "error", reason: error.localizedDescription)
      }
    }

    self.request = request
    self.task = task
  }

  func stop() {
    workQueue.async { [weak self] in self?.stopLocked() }
  }

  private func stopLocked() {
    running = false
    generation += 1
    if audioEngine.isRunning {
      audioEngine.stop()
      audioEngine.inputNode.removeTap(onBus: 0)
    }
    task?.cancel()
    task = nil
    request?.endAudio()
    request = nil
    lastText = ""
  }

  private func finish(gen: Int, status: String, reason: String? = nil) {
    guard generation == gen else { return }
    running = false
    if audioEngine.isRunning {
      audioEngine.stop()
      audioEngine.inputNode.removeTap(onBus: 0)
    }
    task?.cancel()
    task = nil
    request = nil
    emit(status: status, reason: reason, gen: gen)
  }

  // MARK: - 回传 Dart

  private func emit(text: String, final: Bool, gen: Int) {
    guard generation == gen else { return }
    let now = Date()
    if text == lastText, now.timeIntervalSince(lastEmit) < 0.18 { return }
    lastText = text
    lastEmit = now
    DispatchQueue.main.async { [weak self] in
      guard self?.generation == gen else { return }
      self?.channel.invokeMethod("text", arguments: [
        "text": text,
        "final": final,
      ])
    }
  }

  private func emit(status: String, reason: String? = nil, gen: Int? = nil) {
    if let gen, generation != gen { return }
    DispatchQueue.main.async { [weak self] in
      var args: [String: Any] = ["status": status]
      if let reason { args["reason"] = reason }
      self?.channel.invokeMethod("status", arguments: args)
    }
  }
}
