import AVKit
import Flutter
import UIKit

@available(iOS 15.0, *)
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
  private let channel: FlutterMethodChannel
  private let layer = AVSampleBufferDisplayLayer()
  private lazy var controller = AVPictureInPictureController(contentSource: .init(
    sampleBufferDisplayLayer: layer,
    playbackDelegate: self
  ))
  private var pool: CVPixelBufferPool?
  private var dimensions: CGSize = .zero
  private(set) var selectedHandle: Int64?
  private var playing = false
  private var starting = false
  private var hasFrame = false
  private var possibleObservation: NSKeyValueObservation?

  // 媒体时间轴：PTS 必须由 Dart 传入的 mpv 真实播放位置驱动，系统才能正确
  // 显示进度、启用快进/快退按钮。host 时钟只用于两次位置更新之间的平滑推进；
  // 只用 host 时钟推算会与真实进度脱节，快进时时间轴被 clamp 顶死而失效。
  private var mediaDuration: Double = 0
  private var mediaPosition: Double = 0
  private var timeAnchor: CFTimeInterval = 0
  // 快进/快退后乐观推进了本地时间轴，短时间内忽略真实 position 回传，
  // 避免 seek 完成前的旧 position 把时间轴拉回、使跳转看起来失效。
  private var seekPendingUntil: CFTimeInterval = 0
  // 画中画「返回全屏」期间忽略系统默认的 setPlaying 回调，避免覆盖用户在
  // 小窗里已选择的播放/暂停状态。
  private var restoring = false
  // 用户主动点「返回全屏」后，本次播放会话内抑制自动画中画重进。
  // 日志铁证：返回后 canStartPictureInPictureAutomaticallyFromInline 仍为
  // true，系统会在视频视图重建时反复自动重进（同一会话 DidStart 三次），
  // 每次 flush layer + 重置时间轴，最终把视频输出搞死（画面卡住、handle=nil）。
  // 换集（handle 变化）视为新会话，重新允许自动画中画；手动画中画按钮不受影响。
  private var autoEnterSuppressed = false

  // === 诊断版埋点：Swift 事件经 channel 回写 App 日记，便于真机定位 ===
  private var lastDiag = ""
  private func diag(_ message: String, unique: Bool = false) {
    if unique {
      if message == lastDiag { return }
      lastDiag = message
    }
    channel.invokeMethod("pipDiag", arguments: message)
  }

  // === 全链路诊断：帧心跳。每次原生送帧都计数，每 2 秒汇总一次。===
  // 用途：区分「画面卡住」是 (a) mpv 帧源停了（心跳停止），还是
  // (b) 帧还在送但 Flutter 侧 texture/页面出问题（心跳持续）。
  private var frameBeatCount = 0
  private var lastFrameBeat: CFTimeInterval = 0
  func frameHeartbeat() {
    frameBeatCount += 1
    let now = CACurrentMediaTime()
    if now - lastFrameBeat >= 2.0 {
      lastFrameBeat = now
      diag("[Diag/SW] 帧心跳 \(frameBeatCount)帧 active=\(controller.isPictureInPictureActive) handle=\(selectedHandle.map(String.init) ?? "nil") restoring=\(restoring)")
      frameBeatCount = 0
    }
  }

  var possible: Bool { selectedHandle != nil && hasFrame && controller.isPictureInPicturePossible }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    layer.videoGravity = .resizeAspect
    // 接收 TextureVideoToolbox 送帧看门狗的重启信号，写进日记便于验证修复是否生效。
    NotificationCenter.default.addObserver(
      forName: Notification.Name("guoapp.pip.watchdog"), object: nil, queue: .main
    ) { [weak self] note in
      let gap = (note.userInfo?["gap"] as? Double) ?? 0
      let scheduled = (note.userInfo?["scheduled"] as? Bool) ?? false
      self?.diag("[Diag/SW] ★送帧看门狗重启握手 gap=\(String(format: "%.1f", gap))s scheduled=\(scheduled)")
    }
    controller.delegate = self
    // 允许画中画显示快进/快退按钮（skipByInterval），否则系统不展示跳转控件。
    controller.requiresLinearPlayback = false
    // 系统切集/锁屏控件由 MPNowPlayingInfoCenter 驱动，交由 AppDelegate 的
    // MediaControls 绑定 MPRemoteCommandCenter 命令，这里只控制线性播放开关。
    possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) {
      [weak self] _, _ in
      DispatchQueue.main.async { self?.publishAvailability() }
    }
  }

  func update(
    handle: Int64?, playing: Bool, autoEnter: Bool, duration: Double, position: Double
  ) {
    if self.selectedHandle != handle {
      if self.selectedHandle == nil, handle != nil {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
      }
      self.selectedHandle = handle
      hasFrame = false
      // 新片源：时间轴重置到传入的真实位置，以 host 时钟为插值锚点。
      mediaPosition = position.isFinite && position >= 0 ? position : 0
      timeAnchor = CACurrentMediaTime()
      seekPendingUntil = 0
      layer.flushAndRemoveImage()
      controller.invalidatePlaybackState()
      publishAvailability()
      // 换集/新片源：视为新的观看会话，重新允许自动画中画。
      autoEnterSuppressed = false
      diag("[PiP/SW] 新片源 handle=\(handle.map(String.init) ?? "nil") 起点=\(mediaPosition) 时长=\(duration)")
    }
    if duration.isFinite && duration > 0 && abs(duration - mediaDuration) > 0.5 {
      mediaDuration = duration
      controller.invalidatePlaybackState()
      diag("[PiP/SW] 时长更新=\(mediaDuration)")
    }
    // 用 mpv 的真实位置持续校准时间轴（快进/快退后 position 会跳变）。
    // 只在位置明显变化时重置锚点，避免每次微小抖动都打断平滑插值。
    // 跳转后 1.5 秒内跳过校准，让 mpv 的真实 seek 先完成。
    let now = CACurrentMediaTime()
    if now >= seekPendingUntil,
       position.isFinite && position >= 0, abs(position - mediaPosition) > 0.4 {
      mediaPosition = position
      timeAnchor = now
      controller.invalidatePlaybackState()
    }
    if handle == nil {
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      if controller.isPictureInPictureActive {
        controller.stopPictureInPicture()
      } else if !starting {
        layer.removeFromSuperlayer()
      }
      return
    }
    // 用户主动点「返回全屏」后抑制自动重进，避免返回→视图重建→又自动弹回
    // 小窗的死循环（曾在一会话内重进三次，最终拖垮视频输出致画面卡住）。
    controller.canStartPictureInPictureAutomaticallyFromInline = autoEnter && !autoEnterSuppressed
    // PiP 激活期间，小窗里的播放/暂停是权威状态（由 setPlaying 回调更新）。
    // Dart 回传的 playing 来自 player.pause()/play() 的异步结果，用户在小窗
    // 点暂停后它仍可能是旧值 true；若此时覆盖 self.playing，返回全屏就会把
    // 「暂停」误判成「播放」，被系统默认恢复逻辑翻回去。故激活期间不覆盖。
    // PiP 启动中(starting)、退出恢复中(restoring)、已激活，这三种窗口内
    // self.playing 都是权威（由 setPlaying 回调驱动），不能被 Dart 回传的
    // playing 覆盖。尤其切后台时 Dart 会 pause → update(playing:false)，
    // 若此刻正好落在 willStart→DidStart 或 WillStop→didStop 之间，
    // isPictureInPictureActive 还是 false，旧逻辑会把小窗在播误改成暂停。
    if !starting && !restoring && !controller.isPictureInPictureActive,
       self.playing != playing {
      self.playing = playing
      controller.invalidatePlaybackState()
    }
    attachLayer()
  }

  private func attachLayer() {
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow }),
      let root = window.rootViewController?.view,
      let parent = root.layer.superlayer else { return }
    if layer.superlayer !== parent {
      parent.insertSublayer(layer, below: root.layer)
    }
    layer.frame = root.layer.frame
  }

  func start() -> Bool {
    guard possible else { return false }
    starting = true
    controller.startPictureInPicture()
    return true
  }

  func stop() {
    if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
  }

  private func publishAvailability() {
    channel.invokeMethod("pictureInPicturePossible", arguments: possible)
  }

  func needsFrame(handle: Int64) -> Bool {
    self.selectedHandle == handle && (!hasFrame || starting || controller.isPictureInPictureActive)
  }

  func enqueue(
    _ source: CVPixelBuffer, handle: Int64, refresh: Bool = false, decodedFrame: Bool = false
  ) {
    guard self.selectedHandle == handle, refresh || needsFrame(handle: handle) else { return }
    if layer.superlayer == nil { attachLayer() }
    if layer.status == .failed { layer.flush() }
    guard layer.isReadyForMoreMediaData,
          let buffer = decodedFrame ? source : copyFrame(source) else { return }
    if !decodedFrame {
      CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
    }
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format
    ) == noErr, let format else { return }
    // PTS 以 mpv 真实位置为基准，播放时叠加 host 时钟增量做帧间平滑推进。
    // 这样 timeRange 内当前时间始终跟随真实进度，快进/快退按钮才可用。
    let elapsed = CACurrentMediaTime() - timeAnchor
    var mediaSeconds = mediaPosition + (playing ? max(0, elapsed) : 0)
    if mediaDuration > 0 {
      mediaSeconds = min(max(0, mediaSeconds), mediaDuration)
    }
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMTime(seconds: mediaSeconds, preferredTimescale: 1_000_000),
      decodeTimeStamp: .invalid
    )
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format,
      sampleTiming: &timing, sampleBufferOut: &sample
    ) == noErr, let sample else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
       let entry = CFArrayGetValueAtIndex(attachments, 0) {
      let dictionary = unsafeBitCast(entry, to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }
    layer.enqueue(sample)
    if !hasFrame {
      hasFrame = true
      controller.invalidatePlaybackState()
      publishAvailability()
    }
  }

  // AVKit may retain a sample after mpv has recycled its render buffer.
  private func copyFrame(_ source: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(source)
    let height = CVPixelBufferGetHeight(source)
    let size = CGSize(width: width, height: height)
    if dimensions != size {
      dimensions = size
      pool = nil
    }
    if pool == nil {
      let attributes: [String: Any] = [
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      ]
      CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }
    guard let pool else { return nil }
    let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
    var destination: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
      kCFAllocatorDefault, pool, limits, &destination
    ) == kCVReturnSuccess, let destination else { return nil }
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(destination, []) }
    guard let from = CVPixelBufferGetBaseAddress(source),
          let to = CVPixelBufferGetBaseAddress(destination) else { return nil }
    let sourceStride = CVPixelBufferGetBytesPerRow(source)
    let targetStride = CVPixelBufferGetBytesPerRow(destination)
    for row in 0..<height {
      let input = from.advanced(by: row * sourceStride)
      let output = to.advanced(by: row * targetStride)
      memcpy(output, input, width * 4)
    }
    return destination
  }

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = true
    channel.invokeMethod("pictureInPicturePending", arguments: nil)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    diag("[PiP/SW] DidStart active=true")
    starting = false
    if selectedHandle == nil {
      controller.stopPictureInPicture()
      return
    }
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": true])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
  ) {
    finish()
  }

  // PiP 退出开始：系统在 didStop 之前、恢复全屏的过程中会补发一次
  // setPlaying(false)（默认「恢复即暂停」）。旧实现只在
  // restoreUserInterfaceForStop 回调里置 restoring，而那次补发往往更早到达，
  // 直接把 self.playing 污染成 false → restore 上报 playing=false → Dart
  // 保持暂停 → 按钮显示▶、画面卡住。趁 willStop 第一个信号就锁定恢复期。
  func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
    diag("[PiP/SW] WillStop 锁定恢复期 playing=\(playing)")
    restoring = true
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    finish()
  }

  private func finish() {
    starting = false
    if selectedHandle == nil { layer.removeFromSuperlayer() }
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": false])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void
  ) {
    let restore = selectedHandle != nil
    diag("[PiP/SW] 点返回 fullscreen 触发 restore=\(restore) 小窗playing=\(playing)")
    if restore {
      // 用户主动点「返回全屏」= 明确要看全屏。立即关掉自动重进，
      // 否则返回后视频视图重建会立刻又把小窗弹回来，反复几次拖垮视频输出。
      autoEnterSuppressed = true
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      diag("[PiP/SW] 用户点返回→抑制自动重进(autoEnterSuppressed=true)")
      // 画中画点「返回」：进入恢复期并带上小窗里的播放状态，交由 Dart 决定
      // 「继续播放」还是「保持暂停」，避免系统默认恢复播放覆盖用户意图。
      restoring = true
      channel.invokeMethod("pictureInPictureRestore", arguments: ["playing": playing])
      // 系统可能在恢复回调之后、App 回前台的过程中再发一次 setPlaying，
      // 屏蔽窗口需覆盖这段时间，否则「暂停返回」会被默认恢复播放翻转。
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
        self?.restoring = false
      }
    }
    completion(restore)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    // 恢复期内忽略系统默认的播放指令，保持用户在小窗里选择的状态。
    // 同时同步本地状态：用户在小窗点播放/暂停后，restore 回传的状态必须是最新的。
    diag("[PiP/SW] setPlaying=\(playing) restoring=\(restoring) 本地playing=\(self.playing)")
    guard !restoring else { return }
    if self.playing != playing {
      self.playing = playing
      controller.invalidatePlaybackState()
    }
    channel.invokeMethod("pictureInPictureAction", arguments: ["action": playing ? "play" : "pause"])
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    !playing
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    // 返回有限时间范围，系统才会把画中画识别为点播并启用快进/快退按钮；
    // 无限范围会被判定为直播流，跳转按钮呈灰色禁用。
    guard hasFrame, mediaDuration.isFinite, mediaDuration > 0 else {
      diag("[PiP/SW] timeRange 无效 hasFrame=\(hasFrame) duration=\(mediaDuration)", unique: true)
      return .invalid
    }
    // 【根因修复】Apple 要求有限 timeRange 必须包含 display layer timebase 的
    // currentTime。我们给 sample 加了 kCMSampleAttachmentKey_DisplayImmediately，
    // timebase 走 host 时钟(CACurrentMediaTime，数万秒)，而非媒体时间轴(0~时长)。
    // 若继续返回 [0, mediaDuration]，currentTime 远在 end 之外，系统判定"已到片尾"
    // → 快进按钮永久置灰、快退却正常（与真实时长、position 无关）。
    // 修法(StackOverflow 同案例 + swiftui-pipify)：以 host 时钟为基准构造 range，
    // 末端再预留 20s，保证 skipForward(+10) 永不被判越界而置灰。
    let now = CACurrentMediaTime()
    let start = now - mediaPosition
    let span = mediaDuration + 20
    diag("[PiP/SW] timeRange host基准 pos=\(mediaPosition) start=\(start) span=\(span)", unique: true)
    return CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 1_000_000),
      duration: CMTime(seconds: span, preferredTimescale: 1_000_000)
    )
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    // 系统画中画的快进/快退按钮走这里：把秒数转发给 Dart，由 mpv 执行真实
    // seek（正为快进、负为快退）。seek 后 Dart 的 position 流会经 update 回传，
    // 时间轴由真实位置校准——不再本地推算，避免快进被 clamp 顶死。
    let seconds = skipInterval.seconds.isFinite ? skipInterval.seconds : 0
    diag("[PiP/SW] ★skipByInterval 收到 seconds=\(seconds) mediaPosition=\(mediaPosition) duration=\(mediaDuration) playing=\(playing)")
    if seconds != 0 {
      // 先按目标位置乐观推进本地时间轴，让进度条即时响应；随后被真实位置校正。
      var target = mediaPosition + seconds
      if mediaDuration > 0 {
        target = min(max(0, target), mediaDuration)
      } else {
        target = max(0, target)
      }
      mediaPosition = target
      timeAnchor = CACurrentMediaTime()
      seekPendingUntil = timeAnchor + 1.5
      diag("[PiP/SW] →发seek给Dart seconds=\(seconds) target=\(target)")
      channel.invokeMethod("pictureInPictureAction", arguments: [
        "action": "seek",
        "seconds": seconds,
      ])
    }
    completionHandler()
  }
}
