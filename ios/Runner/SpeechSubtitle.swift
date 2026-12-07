import Foundation
import AVFoundation
import Speech
import Flutter

/// AI 实时识别字幕（iOS）。
///
/// 设计要点（不卡优先）：
/// - 用 SFSpeechAudioBufferRecognitionRequest + appendAudioSampleBuffer 直接喂
///   AVAssetReader 读出的音频 CMSampleBuffer，**不走麦克风**，因此不抢占播放器的
///   AVAudioSession，不影响 mpv 的正常播放与后台播放。
/// - 端上识别优先；设备不支持端上中文识别时自动降级到系统在线识别，保证功能真正可用。
/// - 音频抽轨在串行后台队列进行；识别回调切回主线程后统一节流再发往 Dart。
/// - 任何环节失败都只回调 error/unsupported（带 reason），绝不抛到 UI 线程、绝不影响播放。
final class SpeechSubtitle: NSObject {
  private let channel: FlutterMethodChannel
  private let workQueue = DispatchQueue(label: "duanju.speech.work", qos: .utility)

  private var recognizer: SFSpeechRecognizer?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var reader: AVAssetReader?
  private var readerOutput: AVAssetReaderTrackOutput?

  // 每次 start 递增，用于丢弃旧会话的异步回调（切集/暂停后不串字）。
  private var generation: Int = 0
  private var running = false
  private var lastEmit: Date = .distantPast
  private var lastText = ""

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "duanju/speech", binaryMessenger: messenger)
    super.init()
    recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "supported":
        result(self.recognitionAvailable)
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

  /// 语音识别是否可用。只要系统识别器可用即可：端上不支持时走在线兜底。
  private var recognitionAvailable: Bool {
    guard let recognizer, recognizer.isAvailable else { return false }
    return true
  }

  /// 是否优先使用端上（离线）识别。端上不可用时回退在线，避免功能完全失效。
  private var preferOnDevice: Bool {
    recognizer?.supportsOnDeviceRecognition ?? false
  }

  private func authorize(_ completion: @escaping (Bool) -> Void) {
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

  func start(_ args: [String: Any]) {
    guard let url = args["url"] as? String, !url.isEmpty,
          let mediaURL = URL(string: url), recognitionAvailable else {
      emit(status: "unsupported", reason: "recognition unavailable or bad url")
      return
    }
    let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0

    authorize { [weak self] ok in
      guard let self else { return }
      guard ok else {
        self.emit(status: "denied", reason: "speech authorization denied")
        return
      }
      self.workQueue.async { self.begin(mediaURL: mediaURL, positionMs: positionMs) }
    }
  }

  private func begin(mediaURL: URL, positionMs: Double) {
    // 串行队列内先清理上一次，保证同一时刻只有一个会话。
    stopLocked()
    generation += 1
    let gen = generation
    running = true
    lastText = ""
    lastEmit = .distantPast

    let asset = AVURLAsset(url: mediaURL)

    // 关键修复：网络视频的音轨信息必须异步加载。同步的 tracks(withMediaType:)
    // 在远端资源尚未就绪时返回空数组，会直接误判 unsupported，字幕永远不出。
    // 用 loadValuesAsynchronously（全 iOS 版本支持）+ 信号量在后台队列等待，
    // completion 由 AVFoundation 在自己的队列回调，不会与 workQueue 死锁。
    let trackSem = DispatchSemaphore(value: 0)
    asset.loadValuesAsynchronously(forKeys: ["tracks"]) { trackSem.signal() }
    if trackSem.wait(timeout: .now() + 10) == .timedOut {
      finish(gen: gen, status: "error", reason: "load audio track timeout")
      return
    }
    var trackError: NSError?
    let status = asset.statusOfValue(forKey: "tracks", error: &trackError)
    guard status == .loaded, let track = asset.tracks(withMediaType: .audio).first else {
      let detail = trackError?.localizedDescription ?? "no audio track (HLS/live may be unsupported)"
      finish(gen: gen, status: "unsupported", reason: detail)
      return
    }

    let reader: AVAssetReader
    do {
      reader = try AVAssetReader(asset: asset)
    } catch {
      finish(gen: gen, status: "error", reason: error.localizedDescription)
      return
    }
    // 从当前播放位置开始抽音频，避免从头识别导致字幕与画面错位。
    if positionMs > 0 {
      reader.timeRange = CMTimeRange(
        start: CMTimeMakeWithSeconds(positionMs / 1000, preferredTimescale: 600),
        duration: .positiveInfinity
      )
    }
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
      ]
    )
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else {
      finish(gen: gen, status: "error", reason: "cannot add reader output")
      return
    }
    reader.add(output)
    guard reader.startReading() else {
      finish(gen: gen, status: "error", reason: "reader start failed (stream may be HLS)")
      return
    }

    guard let recognizer, recognizer.isAvailable else {
      finish(gen: gen, status: "unsupported", reason: "recognizer unavailable")
      return
    }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    // 端上优先，端上模型不可用时回退在线识别，保证功能可用。
    request.requiresOnDeviceRecognition = self.preferOnDevice
    request.taskHint = .dictation

    let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self, self.generation == gen, self.running else { return }
      if let result {
        let text = result.bestTranscription.formattedString
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
          self.emit(text: text, final: result.isFinal, gen: gen)
        }
        if result.isFinal {
          // 系统已断句：清空累积，等待下一段，避免字幕越接越长。
          self.lastText = ""
          self.request = nil
        }
      }
      if let error {
        self.finish(gen: gen, status: "error", reason: error.localizedDescription)
      }
    }

    self.reader = reader
    self.readerOutput = output
    self.request = request
    self.task = task

    // 后台逐帧抽音频喂给识别器。控制节奏避免纯 CPU 空转：按音频时间戳 sleep。
    var lastPTS: TimeInterval = positionMs / 1000
    var seenFirst = false
    while self.generation == gen, self.running, reader.status == .reading {
      guard let buffer = output.copyNextSampleBuffer() else { break }
      let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
      if seenFirst {
        let gap = pts - lastPTS
        if gap > 0 && gap < 1 {
          Thread.sleep(forTimeInterval: gap)
        }
      } else {
        seenFirst = true
      }
      lastPTS = pts
      if self.generation == gen, self.running {
        request.appendAudioSampleBuffer(buffer)
      }
    }
    // 音频读完（换集/EOF）：通知系统收尾，保留已出字幕一小段时间由 Dart 侧清除。
    if self.generation == gen {
      request.endAudio()
      self.emit(status: "eof", gen: gen)
    }
  }

  func stop() {
    workQueue.async { [weak self] in self?.stopLocked() }
  }

  private func stopLocked() {
    running = false
    generation += 1
    task?.cancel()
    task = nil
    request?.endAudio()
    request = nil
    if let reader, reader.status == .reading {
      reader.cancelReading()
    }
    reader = nil
    readerOutput = nil
    lastText = ""
  }

  private func finish(gen: Int, status: String, reason: String? = nil) {
    guard generation == gen else { return }
    running = false
    task?.cancel()
    task = nil
    request = nil
    reader?.cancelReading()
    reader = nil
    readerOutput = nil
    emit(status: status, reason: reason, gen: gen)
  }

  // MARK: - 回传 Dart

  private func emit(text: String, final: Bool, gen: Int) {
    guard generation == gen else { return }
    // 节流：同样文字或 180ms 内的重复回调不发，降低 MethodChannel 压力。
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
