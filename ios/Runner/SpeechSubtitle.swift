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
/// - requiresOnDeviceRecognition = true：端上识别，不联网、不上传音频、不耗流量。
///   若设备不支持端上中文识别则回调 unsupported，安静降级不显示字幕。
/// - 音频抽轨在串行后台队列进行；识别回调切回主线程后统一节流再发往 Dart。
/// - 任何环节失败都只回调 error/unsupported，绝不抛到 UI 线程、绝不影响播放。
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
        result(self.supported)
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

  /// 设备是否支持端上（离线）中文识别。仅端上可用时才启用，保证不耗流量。
  private var supported: Bool {
    guard let recognizer, recognizer.isAvailable else { return false }
    return recognizer.supportsOnDeviceRecognition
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
          let mediaURL = URL(string: url), supported else {
      emit(status: "unsupported")
      return
    }
    let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0

    authorize { [weak self] ok in
      guard let self, ok else {
        self?.emit(status: "denied")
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
    // 用同步的 tracks(withMediaType:)（loadTracks 是 async，不能在串行队列里同步调用）。
    guard let track = asset.tracks(withMediaType: .audio).first else {
      finish(gen: gen, status: "unsupported")
      return
    }
    let reader: AVAssetReader
    do {
      reader = try AVAssetReader(asset: asset)
    } catch {
      finish(gen: gen, status: "error")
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
        AVLinearPCMIsNonInterleavedKey: false,
      ]
    )
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else {
      finish(gen: gen, status: "error")
      return
    }
    reader.add(output)
    guard reader.startReading() else {
      finish(gen: gen, status: "error")
      return
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true  // 端上识别，不耗流量
    request.taskHint = .dictation

    guard let recognizer, recognizer.isAvailable else {
      finish(gen: gen, status: "unsupported")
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
          // 系统已断句：清空累积，等待下一段，避免字幕越接越长。
          self.lastText = ""
          self.request = nil
        }
      }
      if error != nil {
        self.finish(gen: gen, status: "error")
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

  private func finish(gen: Int, status: String) {
    guard generation == gen else { return }
    running = false
    task?.cancel()
    task = nil
    request = nil
    reader?.cancelReading()
    reader = nil
    readerOutput = nil
    emit(status: status, gen: gen)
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

  private func emit(status: String, gen: Int? = nil) {
    if let gen, generation != gen { return }
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("status", arguments: ["status": status])
    }
  }
}
