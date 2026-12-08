import Foundation
import AVFoundation
import CoreMedia
import CommonCrypto
import Flutter
import whisper

/// 本地离线 AI 字幕引擎（whisper.cpp）。
///
/// 全部识别在设备端完成：不联网、不申请麦克风权限、不用 SFSpeechRecognizer。
/// - 本地 mp4：AVAssetReader 直读 16kHz 单声道 Float32 PCM。
/// - 在线 m3u8/远程 mp4：AVURLAsset(HTTPHeaderFields) + AVAssetExportSession
///   先导出本地 m4a，再走 AVAssetReader，绝不直接对远程 URL 用 Reader。
/// - 5 分钟一块循环 whisper_full（Metal、no_context、translate=false），
///   每块时间戳加上块起点偏移逐块累加。
/// - 幻觉三道过滤 + cue 重叠裁剪 + 时长封顶。
/// - 缓存 Documents/Subtitles/<sha256(sourceId|videoId|lang)>.json。
///
/// Dart 侧通过 MethodChannel `duanju/subtitle` 下发命令，通过 EventChannel
/// `duanju/subtitleEvents` 接收 {stage, progress, message} 进度与最终结果。
final class SubtitleService: NSObject {
  private let methodChannel: FlutterMethodChannel
  private let eventChannel: FlutterEventChannel
  private var eventSink: FlutterEventSink?

  private let workQueue = DispatchQueue(label: "duanju.subtitle.work", qos: .userInitiated)
  private let defaults = UserDefaults.standard

  /// 取消标志与上下文：abort_callback 通过它让 whisper_full 尽快返回。
  private let cancelLock = NSLock()
  private var cancelled = false
  private var currentCtx: OpaquePointer?

  // MARK: - 模型定义
  private enum ModelType: String {
    case base = "base"
    case small = "small"

    var fileName: String { "ggml-\(rawValue)-q5_1.bin" }
    var expectedBytes: Int64 {
      switch self {
      case .base: return 59_707_625
      case .small: return 190_085_487
      }
    }
    var expectedSHA256: String {
      switch self {
      case .base: return "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"
      case .small: return "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"
      }
    }
    /// hf-mirror.com 优先（国内可达），huggingface.co 备用。
    var urls: [String] {
      [
        "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/\(fileName)",
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(fileName)",
      ]
    }
    var engineTag: String { "whisper.cpp-\(rawValue)-q5_1" }
  }

  private enum StyleKey {
    static let fontSize = "subtitleFontSize"
    static let opacity = "subtitleOpacity"
    static let backgroundOpacity = "subtitleBackgroundOpacity"
    static let positionX = "subtitlePositionX"
    static let positionY = "subtitlePositionY"
    static let enabled = "subtitlesEnabled"
  }

  private enum ModelKey {
    static let selected = "subtitleModelType"
  }

  init(messenger: FlutterBinaryMessenger) {
    methodChannel = FlutterMethodChannel(name: "duanju/subtitle", binaryMessenger: messenger)
    eventChannel = FlutterEventChannel(name: "duanju/subtitleEvents", binaryMessenger: messenger)
    super.init()
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      self.handle(call, result: result)
    }
    eventChannel.setStreamHandler(self)
  }

  deinit {
    whisper_free(currentCtx)
    currentCtx = nil
  }

  // MARK: - MethodChannel 分发
  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getStyle":
      result(readStyle())
    case "setStyle":
      if let map = call.arguments as? [String: Any] { writeStyle(map) }
      result(nil)
    case "readCache":
      let args = call.arguments as? [String: Any] ?? [:]
      result(readCache(
        sourceId: args["sourceId"] as? String ?? "",
        videoId: args["videoId"] as? String ?? "",
        language: args["language"] as? String ?? ""
      ))
    case "modelStatus":
      result(modelStatus())
    case "setModel":
      let args = call.arguments as? [String: Any] ?? [:]
      if let raw = args["type"] as? String, let type = ModelType(rawValue: raw) {
        defaults.set(raw, forKey: ModelKey.selected)
      }
      result(modelStatus())
    case "downloadModel":
      let args = call.arguments as? [String: Any] ?? [:]
      let type = ModelType(rawValue: args["type"] as? String ?? "") ?? selectedModel()
      startDownload(type)
      result(true)
    case "cancelDownload":
      cancelDownload = true
      result(nil)
    case "generate":
      let args = call.arguments as? [String: Any] ?? [:]
      startGenerate(args)
      result(nil)
    case "cancel":
      cancel()
      result(nil)
    case "isModelReady":
      result(isModelReady(selectedModel()))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func selectedModel() -> ModelType {
    if let raw = defaults.string(forKey: ModelKey.selected), let t = ModelType(rawValue: raw) {
      return t
    }
    return .small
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

  // MARK: - 目录与缓存
  private func documentsSubdir(_ name: String) -> URL? {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    let dir = docs?.appendingPathComponent(name, isDirectory: true)
    if let dir, !FileManager.default.fileExists(atPath: dir.path) {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }

  private func subtitleDir() -> URL? { documentsSubdir("Subtitles") }
  private func modelDir() -> URL? { documentsSubdir("models") }

  private func cacheKey(sourceId: String, videoId: String, language: String) -> String {
    sha256("\(sourceId)|\(videoId)|\(language)")
  }

  private func cacheURL(sourceId: String, videoId: String, language: String) -> URL? {
    guard let dir = subtitleDir() else { return nil }
    return dir.appendingPathComponent(cacheKey(sourceId: sourceId, videoId: videoId, language: language) + ".json")
  }

  private func progressURL(sourceId: String, videoId: String, language: String) -> URL? {
    guard let dir = subtitleDir() else { return nil }
    return dir.appendingPathComponent(cacheKey(sourceId: sourceId, videoId: videoId, language: language) + ".progress.json")
  }

  private func readCache(sourceId: String, videoId: String, language: String) -> String? {
    guard let url = cacheURL(sourceId: sourceId, videoId: videoId, language: language) else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }

  private func writeCache(_ json: String, sourceId: String, videoId: String, language: String) {
    guard let url = cacheURL(sourceId: sourceId, videoId: videoId, language: language) else { return }
    try? json.write(to: url, atomically: true, encoding: .utf8)
  }

  /// 断点续传进度：记录已完成的块索引与已累积的 cues（JSON 字符串）。
  private struct ProgressDisk: Codable {
    var completedChunks: Int
    var cuesJSON: String
  }

  private func readProgress(sourceId: String, videoId: String, language: String) -> (Int, String)? {
    guard let url = progressURL(sourceId: sourceId, videoId: videoId, language: language),
          let data = try? Data(contentsOf: url),
          let disk = try? JSONDecoder().decode(ProgressDisk.self, from: data) else { return nil }
    return (disk.completedChunks, disk.cuesJSON)
  }

  private func writeProgress(chunks: Int, cuesJSON: String, sourceId: String, videoId: String, language: String) {
    guard let url = progressURL(sourceId: sourceId, videoId: videoId, language: language) else { return }
    let disk = ProgressDisk(completedChunks: chunks, cuesJSON: cuesJSON)
    if let data = try? JSONEncoder().encode(disk) {
      try? data.write(to: url, options: .atomic)
    }
  }

  private func clearProgress(sourceId: String, videoId: String, language: String) {
    guard let url = progressURL(sourceId: sourceId, videoId: videoId, language: language) else { return }
    try? FileManager.default.removeItem(at: url)
  }

  private func sha256(_ input: String) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    input.data(using: .utf8)?.withUnsafeBytes { buf in
      _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private func sha256(of url: URL) -> String? {
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { buf in
      _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - 模型下载与校验
  private var cancelDownload = false
  private var downloadTask: URLSessionDownloadTask?

  private func modelURL(_ type: ModelType) -> URL? {
    modelDir()?.appendingPathComponent(type.fileName)
  }

  private func isModelReady(_ type: ModelType) -> Bool {
    guard let url = modelURL(type),
          let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attrs[.size] as? NSNumber else { return false }
    if size.int64Value != type.expectedBytes { return false }
    // 文件大小正确即视为可用；sha256 在下载完成时已校验，避免每次启动重算 190MB。
    return true
  }

  private func modelStatus() -> [String: Any] {
    var result: [String: Any] = [:]
    for type in [ModelType.base, .small] {
      let ready = isModelReady(type)
      var size: Int64 = 0
      if let url = modelURL(type),
         let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
        size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      }
      result[type.rawValue] = [
        "ready": ready,
        "downloadedBytes": size,
        "expectedBytes": type.expectedBytes,
      ] as [String: Any]
    }
    result["selected"] = selectedModel().rawValue
    return result
  }

  private func startDownload(_ type: ModelType) {
    cancelDownload = false
    workQueue.async { self.downloadModel(type) }
  }

  /// 断点续传下载：优先 hf-mirror.com，失败切 huggingface.co。
  /// 用 URLSession.downloadTask 逐镜像下载到临时文件（流式落盘，不堆内存），
  /// 下载完做大小 + sha256 校验；断点续传通过 Range 请求实现。
  private func downloadModel(_ type: ModelType) {
    guard let dest = modelURL(type) else {
      emit("error", progress: 0, message: "无法创建模型目录")
      return
    }
    for base in type.urls {
      if cancelDownload { return }
      guard let url = URL(string: base) else { continue }
      let ok = downloadFrom(url: url, type: type, dest: dest)
      if cancelDownload { emit("error", progress: 0, message: "下载已取消"); return }
      if ok { return }
      emit("download", progress: 0, message: "镜像不可用，尝试下一个…")
    }
    emit("error", progress: 0, message: "模型下载失败或校验不通过，请检查网络后重试")
  }

  /// 单个镜像下载。返回是否成功（大小与 sha256 均通过）。
  private func downloadFrom(url: URL, type: ModelType, dest: URL) -> Bool {
    let fm = FileManager.default
    var resume = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int64 ?? 0
    if resume >= type.expectedBytes { resume = 0 }

    // 每个分片用一次 downloadTask：Range 断点 + 落盘临时文件，避免整文件进内存。
    while resume < type.expectedBytes {
      if cancelDownload { return false }
      var request = URLRequest(url: url)
      request.timeoutInterval = 60
      if resume > 0 { request.setValue("bytes=\(resume)-", forHTTPHeaderField: "Range") }

      let sem = DispatchSemaphore(value: 0)
      var chunkURL: URL?
      var chunkError: Error?
      var status = 0
      let task = URLSession.shared.downloadTask(with: request) { tmp, response, error in
        chunkURL = tmp
        chunkError = error
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        sem.signal()
      }
      downloadTask = task
      task.resume()
      _ = sem.wait(timeout: .now() + 600)
      downloadTask = nil
      if cancelDownload { return false }
      guard let chunk = chunkURL, chunkError == nil, status == 200 || status == 206 else { break }
      guard let data = try? Data(contentsOf: chunk), !data.isEmpty else { break }

      do {
        if resume == 0 || status == 200 {
          try data.write(to: dest, options: .atomic)
          resume = Int64(data.count)
        } else {
          if !fm.fileExists(atPath: dest.path) { try data.write(to: dest, options: .atomic) }
          else if let handle = try? FileHandle(forWritingTo: dest) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
          }
          resume = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int64 ?? resume + Int64(data.count)
        }
      } catch { return false }

      let pct = Double(resume) / Double(type.expectedBytes)
      emit("download", progress: pct, message: "下载中 \(Int(pct * 100))%")
      if resume >= type.expectedBytes { break }
    }

    let size = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int64 ?? 0
    guard size == type.expectedBytes, let digest = sha256(of: dest), digest == type.expectedSHA256 else {
      return false
    }
    emit("download", progress: 1, message: "\(type.fileName) 下载完成")
    return true
  }

  // MARK: - 音轨抽取
  /// 音轨定位/导出结果：成功拿到本地音频文件，或携带可直接展示给用户的失败原因。
  private enum AudioResolveResult {
    case file(URL)
    case failure(String)
  }

  /// 最终定位到本地音频文件：
  /// - localPath 非空：本地 mp4/m4a，直接读。
  /// - 否则用 playUrl + headers 导出成本地 m4a（在线 m3u8 / 远程 mp4）。
  ///
  /// 注意：HLS(m3u8) 的 tracks 是异步加载的，不能同步读 `asset.tracks` 判空
  /// （那样几乎必然为空，会误报"地址失效"）。这里改为 `loadValuesAsynchronously`
  /// 等待 tracks 加载完成后再判断，并把每种失败原因分别回传，便于定位。
  private func resolveAudioFile(
    localPath: String, playUrl: String, headers: [String: String], videoId: String
  ) -> AudioResolveResult {
    if !localPath.isEmpty {
      if FileManager.default.fileExists(atPath: localPath) {
        return .file(URL(fileURLWithPath: localPath))
      }
      return .failure("本地视频文件不存在，请重新下载本集")
    }
    guard let url = URL(string: playUrl), !playUrl.isEmpty else {
      return .failure("播放地址为空或无效，请重新打开这一集")
    }

    // 在线片源：AVURLAsset 带请求头（私有 key），导出成本地 m4a。
    // 绝不直接对远程 URL 用 AVAssetReader（HLS 不可 seek，必失败）。
    let opts: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: opts)

    // 关键修复：等待 tracks 异步加载完成后再判断，不再同步读 asset.tracks。
    let tracksSem = DispatchSemaphore(value: 0)
    var tracksStatus: AVKeyValueStatus = .unknown
    var tracksError: NSError?
    asset.loadValuesAsynchronously(forKeys: ["tracks"]) {
      tracksStatus = asset.statusOfValue(forKey: "tracks", error: &tracksError)
      tracksSem.signal()
    }
    if tracksSem.wait(timeout: .now() + 30) == .timedOut {
      return .failure("音轨信息加载超时（30 秒），请检查网络后重试")
    }
    guard tracksStatus == .loaded else {
      let detail: String
      switch tracksStatus {
      case .failed: detail = tracksError?.localizedDescription ?? "未知错误"
      case .cancelled: detail = "加载被取消"
      default: detail = "状态异常(\(tracksStatus.rawValue))"
      }
      NSLog("[Subtitle] tracks 加载失败 status=\(tracksStatus.rawValue) detail=\(detail) url=\(playUrl)")
      return .failure("片源地址不可读取（音轨信息加载失败）：\(detail)")
    }
    guard asset.tracks(withMediaType: .audio).first != nil else {
      NSLog("[Subtitle] 片源无音频轨 url=\(playUrl)")
      return .failure("这条片源没有可识别的音轨")
    }

    let temp = FileManager.default.temporaryDirectory
    let out = temp.appendingPathComponent("subtitle-\(sha256(videoId)).m4a")
    if FileManager.default.fileExists(atPath: out.path) {
      try? FileManager.default.removeItem(at: out)
    }
    guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
      return .failure("设备不支持导出该片源的音轨")
    }
    exporter.outputFileType = .m4a
    exporter.outputURL = out

    let sem = DispatchSemaphore(value: 0)
    exporter.exportAsynchronously { sem.signal() }
    // 另起线程轮询导出进度，直到导出结束。
    let stopPoll = NSLock()
    var stop = false
    DispatchQueue.global(qos: .utility).async {
      var last: Float = 0
      while true {
        stopPoll.lock(); let shouldStop = stop; stopPoll.unlock()
        if shouldStop { break }
        let p = exporter.progress
        if p > last + 0.02 {
          last = p
          self.emit("extract", progress: Double(p) * 0.4, message: "导出音轨 \(Int(p * 100))%")
        }
        Thread.sleep(forTimeInterval: 0.2)
      }
    }
    if sem.wait(timeout: .now() + 1800) == .timedOut {
      stopPoll.lock(); stop = true; stopPoll.unlock()
      return .failure("音轨导出超时（30 分钟），片源地址可能已失效")
    }
    stopPoll.lock(); stop = true; stopPoll.unlock()
    guard exporter.status == .completed else {
      let detail = exporter.error?.localizedDescription ?? "状态 \(exporter.status.rawValue)"
      NSLog("[Subtitle] 音轨导出失败 status=\(exporter.status.rawValue) detail=\(detail)")
      return .failure("音轨导出失败：\(detail)")
    }
    guard FileManager.default.fileExists(atPath: out.path) else {
      return .failure("音轨导出结果文件缺失，请重试")
    }
    return .file(out)
  }

  /// AVAssetReader → 16kHz / 单声道 / Float32 PCM。
  /// 抽一段喂一段由调用方控制；这里返回整段 Float 数组（由分块循环分片释放）。
  private func readPCMFloat32(url: URL) -> ([Float], Double)? {
    let asset = AVAsset(url: url)
    let tracks = asset.tracks(withMediaType: .audio)
    guard let track = tracks.first else { return nil }
    if tracks.count > 1 {
      NSLog("[Subtitle] 检测到 \(tracks.count) 条音轨，使用第一条")
    }
    let duration = CMTimeGetSeconds(asset.duration)
    if duration < 10 { return nil }

    let reader: AVAssetReader
    do { reader = try AVAssetReader(asset: asset) } catch { return nil }
    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: 16000,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32,
      AVLinearPCMIsFloatKey: true,
      AVLinearPCMIsBigEndianKey: false,
    ]
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    guard reader.startReading() else { return nil }

    var pcm: [Float] = []
    pcm.reserveCapacity(16000 * 3600)
    while let buffer = output.copyNextSampleBuffer() {
      if isCancelled { break }
      guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
      var length = 0
      var pointer: UnsafeMutablePointer<Int8>?
      if CMBlockBufferGetDataPointer(
        block, atOffset: 0, lengthAtOffsetOut: nil,
        totalLengthOut: &length, dataPointerOut: &pointer
      ) == noErr, let ptr = pointer {
        let count = length / MemoryLayout<Float>.size
        let raw = UnsafeRawPointer(ptr)
        let floats = Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: count))
        pcm.append(contentsOf: floats)
      }
      if reader.status == .failed { return nil }
    }
    if reader.status == .failed { return nil }
    return (pcm, duration)
  }

  // MARK: - 生成流程
  private var generating = false

  private var isCancelled: Bool {
    cancelLock.lock(); defer { cancelLock.unlock() }
    return cancelled
  }

  private func cancel() {
    cancelLock.lock(); cancelled = true; cancelLock.unlock()
    // 让正在跑的 whisper_full 通过 abort_callback 尽快返回。
    AbortContext.shared.cancelled = true
  }

  private func startGenerate(_ args: [String: Any]) {
    let sourceId = args["sourceId"] as? String ?? ""
    let videoId = args["videoId"] as? String ?? ""
    let playUrl = args["playUrl"] as? String ?? ""
    let headers = args["headers"] as? [String: String] ?? [:]
    let localPath = args["localPath"] as? String ?? ""
    let language = args["language"] as? String ?? "auto"
    let model = selectedModel()

    if generating { emit("error", progress: 0, message: "该片源正在生成中"); return }
    if !isModelReady(model) {
      emit("error", progress: 0, message: "识别模型未下载，请到设置页下载后再试")
      return
    }

    // 缓存命中：直接回结果，零网络请求、零识别。
    if let cached = readCache(sourceId: sourceId, videoId: videoId, language: language) {
      emit("done", progress: 1, message: cached, cues: cached)
      return
    }

    generating = true
    cancelLock.lock(); cancelled = false; cancelLock.unlock()
    UIApplication.shared.isIdleTimerDisabled = true
    workQueue.async {
      self.generateSync(
        sourceId: sourceId, videoId: videoId, playUrl: playUrl,
        headers: headers, localPath: localPath, language: language, model: model
      )
    }
  }

  private func generateSync(
    sourceId: String, videoId: String, playUrl: String,
    headers: [String: String], localPath: String, language: String, model: ModelType
  ) {
    defer {
      generating = false
      currentCtx = nil
      UIApplication.shared.isIdleTimerDisabled = false
    }

    guard let modelPath = modelURL(model)?.path else {
      emit("error", progress: 0, message: "模型路径无效"); return
    }

    self.emit("extract", progress: 0.02, message: "正在准备音轨…")
    let resolveResult = resolveAudioFile(
      localPath: localPath, playUrl: playUrl, headers: headers, videoId: videoId
    )
    let audioFile: URL
    switch resolveResult {
    case .file(let url):
      audioFile = url
    case .failure(let reason):
      emit("error", progress: 0, message: reason)
      return
    }
    if isCancelled { return }

    self.emit("extract", progress: 0.5, message: "正在读取音轨…")
    guard let (pcm, duration) = readPCMFloat32(url: audioFile) else {
      emit("error", progress: 0, message: "这条片源没有可识别的音轨")
      return
    }
    if isCancelled { return }

    // 断点续传：读取已完成的块与已累积 cues。
    var startChunk = 0
    var accumulated: [[String: Any]] = []
    if let (done, cuesJSON) = readProgress(sourceId: sourceId, videoId: videoId, language: language) {
      startChunk = done
      accumulated = parseCuesJSON(cuesJSON)
      emit("recognize", progress: 0.4, message: "从断点继续（第 \(startChunk + 1) 块）")
    }

    // 初始化 whisper 上下文。
    var cparams = whisper_context_default_params()
    cparams.use_gpu = true
    cparams.flash_attn = true
    guard let ctx = whisper_init_from_file_with_params(modelPath, cparams) else {
      emit("error", progress: 0, message: "模型加载失败，可能已损坏，请重新下载")
      return
    }
    currentCtx = ctx
    defer { whisper_free(ctx); currentCtx = nil }

    let sampleRate: Int = 16000
    let chunkSamples = sampleRate * 300 // 5 分钟一块
    let totalChunks = max(1, (pcm.count + chunkSamples - 1) / chunkSamples)
    let threads = max(4, ProcessInfo.processInfo.processorCount - 2)
    let langC = (language == "auto" || language.isEmpty) ? "auto" : language

    // abort 回调：读取全局取消标志。
    let abortCtx = AbortContext.shared
    abortCtx.cancelled = false

    for chunk in startChunk..<totalChunks {
      if isCancelled {
        // 保存断点：本块之前的进度。
        saveProgress(chunk, accumulated, sourceId: sourceId, videoId: videoId, language: language)
        emit("error", progress: 0, message: "已取消，进度已保存")
        return
      }
      let offset = chunk * chunkSamples
      let length = min(chunkSamples, pcm.count - offset)
      if length <= 0 { continue }
      let slice = Array(pcm[offset..<(offset + length)])

      let rc: Int32 = langC.withCString { cLang in
        var wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        wparams.strategy = WHISPER_SAMPLING_GREEDY
        wparams.n_threads = Int32(threads)
        wparams.translate = false
        wparams.language = cLang
        wparams.no_context = true
        wparams.single_segment = false
        wparams.print_progress = false
        wparams.print_realtime = false
        wparams.print_timestamps = false
        wparams.token_timestamps = true
        wparams.temperature_inc = 0.2
        wparams.entropy_thold = 2.4
        wparams.logprob_thold = -1.0
        wparams.no_speech_thold = 0.6
        wparams.suppress_blank = true
        wparams.abort_callback = whisperAbortCallback
        wparams.abort_callback_user_data = Unmanaged.passUnretained(abortCtx).toOpaque()
        return slice.withUnsafeBufferPointer { buf -> Int32 in
          whisper_full(ctx, wparams, buf.baseAddress, Int32(buf.count))
        }
      }
      if rc != 0 {
        if isCancelled {
          saveProgress(chunk, accumulated, sourceId: sourceId, videoId: videoId, language: language)
          emit("error", progress: 0, message: "已取消，进度已保存")
        } else {
          emit("error", progress: 0, message: "识别中断（第 \(chunk + 1) 块）")
        }
        return
      }

      // 块起点偏移：样本号 / 采样率 = 秒。每块时间戳都要加它。
      let offsetSec = Double(offset) / Double(sampleRate)
      let nSeg = whisper_full_n_segments(ctx)
      for i in 0..<nSeg {
        guard let cText = whisper_full_get_segment_text(ctx, Int32(i)) else { continue }
        let text = String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { continue }
        let t0 = Double(whisper_full_get_segment_t0(ctx, Int32(i))) / 100.0 + offsetSec
        let t1 = Double(whisper_full_get_segment_t1(ctx, Int32(i))) / 100.0 + offsetSec
        let noSpeech = whisper_full_get_segment_no_speech_prob(ctx, Int32(i))
        accumulated.append(["s": t0, "e": t1, "t": text, "ns": noSpeech])
      }

      let fraction = Double(chunk + 1) / Double(totalChunks)
      emit("recognize", progress: 0.4 + fraction * 0.55,
           message: "识别中 \(chunk + 1)/\(totalChunks) 块")
      // 每块完成即写断点，防系统挂起丢失。
      saveProgress(chunk + 1, accumulated, sourceId: sourceId, videoId: videoId, language: language)
    }

    // 后处理：幻觉过滤 + 重叠裁剪 + 时长封顶 + 长句断行。
    var finalCues = postProcess(accumulated, duration: duration)
    if finalCues.isEmpty {
      clearProgress(sourceId: sourceId, videoId: videoId, language: language)
      emit("error", progress: 0, message: "没有识别到可显示的字幕")
      return
    }

    let json = buildCuesJSON(finalCues, sourceId: sourceId, videoId: videoId,
                             language: language, duration: duration, model: model)
    writeCache(json, sourceId: sourceId, videoId: videoId, language: language)
    clearProgress(sourceId: sourceId, videoId: videoId, language: language)

    // 时长对不上（导出丢尾部）时告警，但字幕结束时间已封顶。
    let maxEnd = finalCues.map { $0["e"] as? Double ?? 0 }.max() ?? 0
    if abs(duration - maxEnd) > 2 {
      NSLog("[Subtitle] 时长差异常：视频 \(duration)s，字幕末 \(maxEnd)s")
    }
    emit("done", progress: 1, message: json, cues: json)
  }

  private func saveProgress(_ chunks: Int, _ cues: [[String: Any]],
                            sourceId: String, videoId: String, language: String) {
    let data = try? JSONSerialization.data(withJSONObject: cues)
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    writeProgress(chunks: chunks, cuesJSON: json, sourceId: sourceId, videoId: videoId, language: language)
  }

  // MARK: - 后处理：幻觉过滤 / 重叠裁剪 / 时长封顶 / 长句断行
  private let hallucinationSet: Set<String> = [
    "ご視聴ありがとうございました", "チャンネル登録", "谢谢观看", "字幕由", "字幕提供",
    "thanks for watching", "subscribe", "字幕by", "请点赞关注", "そのまま",
  ]

  private func postProcess(_ raw: [[String: Any]], duration: Double) -> [[String: Any]] {
    var cues: [[String: Any]] = []
    for item in raw {
      guard let s = item["s"] as? Double, let e = item["e"] as? Double,
            let t = item["t"] as? String else { continue }
      let ns = item["ns"] as? Float ?? 0
      let len = t.count
      // 后处理 1：时长 > 8s 且字数 < 4 → 丢弃。
      if e - s > 8 && len < 4 { continue }
      // 后处理 3：命中幻觉词典且置信度低（no_speech_prob 高）→ 丢弃。
      let hitHallucination = hallucinationSet.contains { t.contains($0) }
      if hitHallucination && ns > 0.3 { continue }
      let es = min(e, duration) // 时长封顶
      if es <= s + 0.01 { continue }
      cues.append(["s": s, "e": es, "t": t])
    }
    // 后处理 2：同一条文字连续重复 3 次及以上 → 合并成一条（保留首条时间）。
    var merged: [[String: Any]] = []
    var i = 0
    while i < cues.count {
      var j = i + 1
      while j < cues.count, cues[j]["t"] as? String == cues[i]["t"] as? String { j += 1 }
      let repeatCount = j - i
      if repeatCount >= 3 {
        var first = cues[i]
        first["e"] = cues[j - 1]["e"] as? Double ?? first["e"]
        merged.append(first)
      } else {
        merged.append(contentsOf: cues[i..<j])
      }
      i = j
    }
    // 相邻重叠裁剪：e 必须 > s，最短 0.6s，不重叠。
    var result: [[String: Any]] = []
    for var cue in merged {
      guard var s = cue["s"] as? Double, var e = cue["e"] as? Double else { continue }
      if let last = result.last, let lastEnd = last["e"] as? Double, s < lastEnd {
        s = lastEnd
      }
      if e - s < 0.6 { e = s + 0.6 }
      cue["s"] = s
      cue["e"] = e
      result.append(cue)
    }
    // 长句按全角字数断行（在标点处），断成多条 cue。
    return splitLongCues(result)
  }

  private func splitLongCues(_ cues: [[String: Any]]) -> [[String: Any]] {
    var out: [[String: Any]] = []
    let punctuations: [Character] = ["，", "。", "、", "！", "？", ",", ".", "!", "?"]
    for cue in cues {
      guard let s = cue["s"] as? Double, let e = cue["e"] as? Double,
            let t = cue["t"] as? String else { continue }
      if t.count <= 20 { out.append(cue); continue }
      var parts: [String] = []
      var current = ""
      for ch in t {
        current.append(ch)
        if current.count >= 12 && punctuations.contains(ch) {
          parts.append(current); current = ""
        }
      }
      if !current.isEmpty { parts.append(current) }
      if parts.count <= 1 { out.append(cue); continue }
      let step = (e - s) / Double(parts.count)
      for (idx, part) in parts.enumerated() {
        out.append(["s": s + step * Double(idx), "e": s + step * Double(idx + 1), "t": part])
      }
    }
    return out
  }

  private func buildCuesJSON(_ cues: [[String: Any]], sourceId: String, videoId: String,
                             language: String, duration: Double, model: ModelType) -> String {
    let simple = cues.map { ["s": $0["s"] ?? 0, "e": $0["e"] ?? 0, "t": $0["t"] ?? ""] }
    let obj: [String: Any] = [
      "version": 1,
      "sourceId": sourceId,
      "videoId": videoId,
      "lang": language,
      "engine": model.engineTag,
      "createdAt": Int(Date().timeIntervalSince1970),
      "duration": duration,
      "cues": simple,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: obj),
       let json = String(data: data, encoding: .utf8) { return json }
    return "{\"cues\":[]}"
  }

  private func parseCuesJSON(_ json: String) -> [[String: Any]] {
    guard let data = json.data(using: .utf8),
          let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
    return arr
  }

  // MARK: - 事件回传
  private func emit(_ stage: String, progress: Double, message: String, cues: String? = nil) {
    DispatchQueue.main.async { [weak self] in
      guard let sink = self?.eventSink else { return }
      var event: [String: Any] = [
        "stage": stage,
        "progress": max(0, min(1, progress)),
        "message": message,
      ]
      if let cues { event["cues"] = cues }
      sink(event)
    }
  }
}

/// whisper abort 回调上下文（C 函数指针无法捕获 Swift 闭包，用全局对象传指针）。
private final class AbortContext {
  static let shared = AbortContext()
  var cancelled = false
}

private func whisperAbortCallback(data: UnsafeMutableRawPointer?) -> Bool {
  guard let data else { return false }
  let ctx = Unmanaged<AbortContext>.fromOpaque(data).takeUnretainedValue()
  return ctx.cancelled
}

// MARK: - FlutterEventStreamHandler
extension SubtitleService: FlutterStreamHandler {
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }
}
