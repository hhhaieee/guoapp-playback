import Foundation
import AVFoundation
import CoreMedia
import CommonCrypto
import Flutter

/// AI 自动生成字幕（路线 A：自建服务端）的 iOS 客户端。
///
/// 职责严格限定为「提交 + 轮询 + 缓存 + 样式」：
/// - 在线视频：把播放地址 + 请求头 POST 给服务端，服务端用 ffmpeg 拉流识别；
/// - 本地 mp4：用 AVAssetReader 抽 16kHz 单声道 PCM，作为 multipart 上传；
/// - 所有语音识别都在服务端完成，本地不申请麦克风/语音识别权限；
/// - 字幕 JSON 缓存到 Documents/Subtitles/<sha256(videoKey+lang)>.json。
///
/// 不触碰播放器音频会话，不影响播放。
final class SubtitleService: NSObject {
  private let channel: FlutterMethodChannel
  private let workQueue = DispatchQueue(label: "duanju.subtitle.work", qos: .utility)
  private let defaults = UserDefaults.standard

  private var task: URLSessionDataTask?
  private var cancelled = false

  // MARK: - 样式默认值
  private enum StyleKey {
    static let fontSize = "subtitleFontSize"
    static let opacity = "subtitleOpacity"
    static let backgroundOpacity = "subtitleBackgroundOpacity"
    static let positionX = "subtitlePositionX"
    static let positionY = "subtitlePositionY"
    static let enabled = "subtitlesEnabled"
  }

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "duanju/subtitle", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "getStyle":
        result(self.readStyle())
      case "setStyle":
        if let map = call.arguments as? [String: Any] { self.writeStyle(map) }
        result(nil)
      case "readCache":
        let args = call.arguments as? [String: Any] ?? [:]
        result(self.readCache(
          videoKey: args["videoKey"] as? String ?? "",
          language: args["language"] as? String ?? ""
        ))
      case "writeCache":
        let args = call.arguments as? [String: Any] ?? [:]
        self.writeCache(
          args["cues"] as? String ?? "",
          videoKey: args["videoKey"] as? String ?? "",
          language: args["language"] as? String ?? ""
        )
        result(nil)
      case "generate":
        let args = call.arguments as? [String: Any] ?? [:]
        self.generate(args, result: result)
      case "poll":
        let args = call.arguments as? [String: Any] ?? [:]
        self.poll(args, result: result)
      case "cancel":
        self.cancel()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    task?.cancel()
  }

  // MARK: - 样式

  private func readStyle() -> [String: Any] {
    func num(_ key: String, _ fallback: Double) -> Double {
      guard let v = defaults.object(forKey: key) as? NSNumber else { return fallback }
      return v.doubleValue
    }
    return [
      StyleKey.fontSize: num(StyleKey.fontSize, 17),
      StyleKey.opacity: num(StyleKey.opacity, 1),
      StyleKey.backgroundOpacity: num(StyleKey.backgroundOpacity, 0.55),
      StyleKey.positionX: num(StyleKey.positionX, 0.5),
      StyleKey.positionY: num(StyleKey.positionY, 0.86),
      StyleKey.enabled: defaults.object(forKey: StyleKey.enabled) as? Bool ?? true,
    ]
  }

  private func writeStyle(_ map: [String: Any]) {
    if let v = map[StyleKey.fontSize] as? NSNumber { defaults.set(v.doubleValue, forKey: StyleKey.fontSize) }
    if let v = map[StyleKey.opacity] as? NSNumber { defaults.set(v.doubleValue, forKey: StyleKey.opacity) }
    if let v = map[StyleKey.backgroundOpacity] as? NSNumber { defaults.set(v.doubleValue, forKey: StyleKey.backgroundOpacity) }
    if let v = map[StyleKey.positionX] as? NSNumber { defaults.set(v.doubleValue, forKey: StyleKey.positionX) }
    if let v = map[StyleKey.positionY] as? NSNumber { defaults.set(v.doubleValue, forKey: StyleKey.positionY) }
    if let v = map[StyleKey.enabled] as? Bool { defaults.set(v, forKey: StyleKey.enabled) }
  }

  // MARK: - 缓存

  private func subtitleDirectory() -> URL? {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    let dir = docs?.appendingPathComponent("Subtitles", isDirectory: true)
    if let dir, !FileManager.default.fileExists(atPath: dir.path) {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }

  private func cacheURL(videoKey: String, language: String) -> URL? {
    guard let dir = subtitleDirectory() else { return nil }
    let name = sha256(videoKey + "|" + language) + ".json"
    return dir.appendingPathComponent(name)
  }

  private func readCache(videoKey: String, language: String) -> String? {
    guard let url = cacheURL(videoKey: videoKey, language: language) else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }

  private func writeCache(_ json: String, videoKey: String, language: String) {
    guard let url = cacheURL(videoKey: videoKey, language: language) else { return }
    try? json.write(to: url, atomically: true, encoding: .utf8)
  }

  private func sha256(_ input: String) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    input.data(using: .utf8)?.withUnsafeBytes { buf in
      _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - 生成

  private func generate(_ args: [String: Any], result: @escaping FlutterResult) {
    let videoKey = args["videoKey"] as? String ?? ""
    let sourceId = args["sourceId"] as? String ?? ""
    let language = args["language"] as? String ?? "ja"
    let baseUrl = args["baseUrl"] as? String ?? ""
    let token = args["token"] as? String ?? ""
    let localPath = args["localPath"] as? String ?? ""
    let url = args["url"] as? String ?? ""
    let headers = args["headers"] as? [String: String] ?? [:]

    // 客户端侧缓存已在 Dart 层查过；这里只做服务端提交。
    cancelled = false
    workQueue.async {
      if self.cancelled { result(nil); return }
      if !localPath.isEmpty {
        self.generateLocal(
          videoKey: videoKey, sourceId: sourceId, language: language, baseUrl: baseUrl,
          token: token, localPath: localPath, result: result
        )
      } else {
        self.generateOnline(
          videoKey: videoKey, sourceId: sourceId, language: language, baseUrl: baseUrl,
          token: token, url: url, headers: headers, result: result
        )
      }
    }
  }

  /// 在线：把播放地址 + 请求头交给服务端，由服务端 ffmpeg 拉流抽音轨识别。
  private func generateOnline(
    videoKey: String, sourceId: String, language: String, baseUrl: String, token: String,
    url: String, headers: [String: String], result: @escaping FlutterResult
  ) {
    guard let endpoint = URL(string: joined(baseUrl, "/subtitle")) else {
      fail("服务地址无效", result: result); return
    }
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.timeoutInterval = 30
    let body: [String: Any] = [
      "video_key": videoKey,
      "source_id": sourceId,
      "language": language,
      "mode": "online",
      "url": url,
      "headers": headers,
    ]
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)

    self.emit(progress: "已提交片源，等待服务端拉取…")
    perform(request) { data, error in
      if let error { self.fail("提交失败：\(error.localizedDescription)", result: result); return }
      guard let data, let json = self.parseObject(data) else {
        self.fail("服务返回格式错误", result: result); return
      }
      self.handleSubmit(json: json, videoKey: videoKey, language: language, result: result)
    }
  }

  /// 本地：AVAssetReader 抽 16kHz 单声道 PCM WAV，multipart 上传。
  private func generateLocal(
    videoKey: String, sourceId: String, language: String, baseUrl: String, token: String,
    localPath: String, result: @escaping FlutterResult
  ) {
    self.emit(progress: "正在抽取音轨…")
    guard let wav = extractPCM16MonoWav(path: localPath) else {
      self.fail("本地视频没有可识别的音轨", result: result); return
    }
    guard let endpoint = URL(string: joined(baseUrl, "/subtitle")) else {
      fail("服务地址无效", result: result); return
    }

    let boundary = "----duanju\(UUID().uuidString)"
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.timeoutInterval = 60

    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append("--\(boundary)\r\n".data(using: .utf8)!)
      body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
      body.append("\(value)\r\n".data(using: .utf8)!)
    }
    field("video_key", videoKey)
    field("source_id", sourceId)
    field("language", language)
    field("mode", "local")
    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
    body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
    body.append(wav)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
    request.httpBody = body

    self.emit(progress: "正在上传音频…")
    perform(request) { data, error in
      if let error { self.fail("上传失败：\(error.localizedDescription)", result: result); return }
      guard let data, let json = self.parseObject(data) else {
        self.fail("服务返回格式错误", result: result); return
      }
      self.handleSubmit(json: json, videoKey: videoKey, language: language, result: result)
    }
  }

  private func handleSubmit(
    json: [String: Any], videoKey: String, language: String, result: @escaping FlutterResult
  ) {
    // 服务端可能直接返回现成字幕（命中它的缓存）。
    if let cues = json["cues"] as? String, !cues.isEmpty {
      self.writeCache(cues, videoKey: videoKey, language: language)
      result(["cues": cues])
      return
    }
    let taskId = json["task_id"] as? String ?? json["taskId"] as? String ?? ""
    if taskId.isEmpty {
      self.fail("服务未返回任务号", result: result)
      return
    }
    result(["taskId": taskId])
  }

  // MARK: - 轮询

  private func poll(_ args: [String: Any], result: @escaping FlutterResult) {
    let baseUrl = args["baseUrl"] as? String ?? ""
    let token = args["token"] as? String ?? ""
    let taskId = args["taskId"] as? String ?? ""
    guard let endpoint = URL(string: joined(baseUrl, "/subtitle/\(taskId)")) else {
      result(["status": "failed", "reason": "任务地址无效"]); return
    }
    var request = URLRequest(url: endpoint)
    request.httpMethod = "GET"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 20

    // Dart 每 1.5s 轮询一次，这里用短超时避免叠加。
    workQueue.async {
      self.perform(request) { data, error in
        if let error {
          result(["status": "waiting", "reason": error.localizedDescription])
          return
        }
        guard let data, let json = self.parseObject(data) else {
          result(["status": "waiting", "reason": "bad response"])
          return
        }
        let status = json["status"] as? String ?? "waiting"
        if status == "done" {
          let raw = json["cues"] as? String ?? ""
          // 用任务号反查缓存 key：客户端在提交时已写入 mapping，这里由 Dart 携 key 轮询，
          // 简化为：服务端回报的 cues 直接透传，Dart 负责落盘。
          result(["status": "done", "cues": raw])
        } else if status == "failed" {
          result(["status": "failed", "reason": json["reason"] as? String ?? "生成失败"])
        } else {
          result(["status": "waiting", "progress": json["progress"] ?? 0])
        }
      }
    }
  }

  private func cancel() {
    cancelled = true
    task?.cancel()
    task = nil
  }

  // MARK: - 工具

  private func joined(_ base: String, _ path: String) -> String {
    var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
    while b.hasSuffix("/") { b.removeLast() }
    return b + path
  }

  private func perform(
    _ request: URLRequest, completion: @escaping (Data?, Error?) -> Void
  ) {
    task?.cancel()
    let session = URLSession.shared
    let t = session.dataTask(with: request) { data, response, error in
      if let http = response as? HTTPURLResponse, http.statusCode < 200 || http.statusCode >= 300 {
        let msg = "HTTP \(http.statusCode)"
        completion(nil, NSError(domain: "subtitle", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg]))
        return
      }
      completion(data, error)
    }
    task = t
    t.resume()
  }

  private func parseObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private func emit(progress: String) {
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("progress", arguments: ["text": progress])
    }
  }

  private func fail(_ message: String, result: @escaping FlutterResult) {
    result(["error": message])
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("progress", arguments: ["text": message])
    }
  }

  /// AVAssetReader → 16kHz / 单声道 / 16bit PCM WAV。
  private func extractPCM16MonoWav(path: String) -> Data? {
    let url = URL(fileURLWithPath: path)
    let asset = AVAsset(url: url)
    let reader: AVAssetReader
    do {
      reader = try AVAssetReader(asset: asset)
    } catch {
      return nil
    }
    guard let track = asset.tracks(withMediaType: .audio).first else { return nil }
    // 只写必要 key：16bit 整型 PCM 默认就是 little-endian、非浮点，
    // 避免 AVLinearPCMIsFloatKey / AVLinearPCMIsBigEndianKey 在某些 SDK 下的可用性问题。
    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: 16000,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
    ]
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    guard reader.startReading() else { return nil }

    let pcm = NSMutableData()
    while let buffer = output.copyNextSampleBuffer() {
      if let dataBuffer = CMSampleBufferGetDataBuffer(buffer) {
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        if CMBlockBufferGetDataPointer(
          dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
          totalLengthOut: &length, dataPointerOut: &pointer
        ) == noErr, let ptr = pointer {
          pcm.append(UnsafeRawPointer(ptr), length: length)
        }
      }
      if reader.status == .failed { return nil }
    }

    let sampleRate: UInt32 = 16000
    let channels: UInt32 = 1
    let bits: UInt16 = 16
    let bytesPerSample = UInt32(bits / 8)
    let byteRate = sampleRate * channels * bytesPerSample
    let blockAlign: UInt16 = UInt16(channels * bytesPerSample)
    var wav = Data()
    func appendLE<T: FixedWidthInteger>(_ value: T) {
      var v = value
      withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
    }
    wav.append(contentsOf: Array("RIFF".utf8))
    appendLE(UInt32(36 + pcm.length))
    wav.append(contentsOf: Array("WAVE".utf8))
    wav.append(contentsOf: Array("fmt ".utf8))
    appendLE(UInt32(16))
    appendLE(UInt16(1))
    appendLE(UInt16(channels))
    appendLE(sampleRate)
    appendLE(byteRate)
    appendLE(blockAlign)
    appendLE(bits)
    wav.append(contentsOf: Array("data".utf8))
    appendLE(UInt32(pcm.length))
    wav.append(pcm as Data)
    return wav
  }
}
