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

  // 点播时间轴：仅用于让系统识别为点播、显示快进/快退按钮并支持相对跳转。
  // 注意：送帧 PTS 仍走基座原来的 host 时钟 + DisplayImmediately，绝不改成
  // 跟随 mpv 位置插值——那套机制（79 的做法）会引入 seek 时的 PTS 跳变与
  // Dart→Swift 高频位置回传，是画中画返回卡死的主因，这里坚决不碰。
  private var mediaDuration: Double = 0
  private var mediaPosition: Double = 0
  // 用户点「返回全屏」后，本次会话内抑制自动画中画重进：掐断「返回→视图
  // 重建→系统又自动重进→flush layer→视频输出被拖死」的死循环。换集
  // (handle 变化)视为新会话，重新允许；手动点画中画按钮不受影响。
  private var autoEnterSuppressed = false
  // 原生侧记住的「是否允许自动画中画」。系统拉起 PiP 往往早于 Dart 收到进后台
  // 回调并暂停，因此不能用 Dart 即时传值，必须用上一次 update 同步到原生的值。
  private var autoEnterAllowed = false
  // 用户主动点画中画按钮发起的启动：绕过自动进入拦截（手动进入始终允许）。
  private var manualStart = false

  var possible: Bool { selectedHandle != nil && hasFrame && controller.isPictureInPicturePossible }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    layer.videoGravity = .resizeAspect
    controller.delegate = self
    // 关闭线性播放，系统才会显示快进/快退按钮（skipByInterval 才有意义）。
    controller.requiresLinearPlayback = false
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
      // 时间轴仅用于 timeRange；换集时重置到新片子的起点。
      mediaPosition = position.isFinite && position >= 0 ? position : 0
      layer.flushAndRemoveImage()
      controller.invalidatePlaybackState()
      publishAvailability()
      // 换集/新片源视为新会话，重新允许自动画中画。
      autoEnterSuppressed = false
    }
    // 时长与真实位置用于点播 timeRange；只在明显变化时刷新，避免频繁失效。
    if duration.isFinite && duration > 0, abs(duration - mediaDuration) > 0.5 {
      mediaDuration = duration
      controller.invalidatePlaybackState()
    }
    if position.isFinite && position >= 0, abs(position - mediaPosition) > 0.5 {
      mediaPosition = position
      controller.invalidatePlaybackState()
    }
    if handle == nil {
      autoEnterAllowed = false
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      if controller.isPictureInPictureActive {
        controller.stopPictureInPicture()
      } else if !starting {
        layer.removeFromSuperlayer()
      }
      return
    }
    // 记住当前是否允许「自动」进入画中画，供 willStart 最终拦截使用。
    // 后台播放 / 离开即暂停时 autoEnter=false；用户手动点按钮走 start()，不受此限。
    autoEnterAllowed = autoEnter && !autoEnterSuppressed
    // 用户点过「返回全屏」的会话内不再自动重进，掐断返回卡死的死循环。
    controller.canStartPictureInPictureAutomaticallyFromInline = autoEnterAllowed
    if self.playing != playing {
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
    // 用户主动点画中画按钮：标记手动启动，willStart 不拦截。
    manualStart = true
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
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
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
    // 最后一道闸：系统拉起画中画时，若不是用户手动点按钮、且当前不允许自动画中画
    // （后台播放 / 离开即暂停），立即掐断。系统自动拉起常早于 Dart 收到进后台回调，
    // 因此这里用原生已同步的 autoEnterAllowed，不依赖即时 Dart 传值。
    if !manualStart && !autoEnterAllowed {
      controller.stopPictureInPicture()
      return
    }
    // 这里不重置 manualStart：didStart 还要据此放行用户手动启动的画中画。
    starting = true
    channel.invokeMethod("pictureInPicturePending", arguments: nil)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = false
    if selectedHandle == nil {
      controller.stopPictureInPicture()
      return
    }
    // 兜底：极少数 iOS 版本 willStart 里的 stop 不生效，didStart 再拦一次。
    if !manualStart && !autoEnterAllowed {
      controller.stopPictureInPicture()
      return
    }
    manualStart = false
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": true])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
  ) {
    finish()
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    finish()
  }

  private func finish() {
    starting = false
    manualStart = false
    if selectedHandle == nil { layer.removeFromSuperlayer() }
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": false])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void
  ) {
    let restore = selectedHandle != nil
    if restore {
      // 用户明确点「返回全屏」= 要看全屏。立即关掉自动重进，否则返回后
      // 视频视图重建会反复自动重进（曾在一会话内 DidStart 三次），每次
      // flush layer + 重置时间轴，最终拖垮视频输出导致画面卡住。
      autoEnterSuppressed = true
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      // 画中画点「返回全屏」：通知 Dart 解除播放器应用内锁屏（非系统锁屏）。
      channel.invokeMethod("pictureInPictureAction", arguments: ["action": "restore"])
    }
    completion(restore)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    channel.invokeMethod("pictureInPictureAction", arguments: ["action": playing ? "play" : "pause"])
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    !playing
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    // 有限 timeRange 才会被系统判定为点播、显示可用的快进/快退按钮；
    // 无限范围（直播）会让跳转按钮置灰。
    guard hasFrame, mediaDuration.isFinite, mediaDuration > 0 else {
      return .invalid
    }
    // 送帧 timebase 走 host 时钟(CACurrentMediaTime)，故 timeRange 也须以
    // host 时钟为基准构造：start = now - 当前位置，长度 = 时长 + 余量。
    // 这样系统 currentTime 落在区间内，快进(+N)不会越界被判灰。
    let now = CACurrentMediaTime()
    let start = now - mediaPosition
    let span = mediaDuration + 20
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
    // 系统画中画的快进/快退按钮：把秒数转发给 Dart，由 mpv 执行真实 seek。
    // 只做相对跳转转发，不在此重塑送帧时间轴——PTS 仍走 host 时钟，
    // seek 后由真实位置校准 mediaPosition，避免 79 那套插值导致的卡死。
    let seconds = skipInterval.seconds.isFinite ? skipInterval.seconds : 0
    if seconds != 0 {
      // 本地乐观推进 timeRange 基准，让进度与按钮状态即时跟随；随后由真实
      // position 校准。仅更新 timeRange 用的 mediaPosition，绝不触碰送帧 PTS。
      var target = mediaPosition + seconds
      if mediaDuration > 0 {
        target = min(max(0, target), mediaDuration)
      } else {
        target = max(0, target)
      }
      mediaPosition = target
      controller.invalidatePlaybackState()
      channel.invokeMethod("pictureInPictureAction", arguments: [
        "action": "seek",
        "seconds": seconds,
      ])
    }
    completionHandler()
  }
}
