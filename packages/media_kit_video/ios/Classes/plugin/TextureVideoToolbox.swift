import CoreVideo
import Flutter
import QuartzCore

/// Pulls decoded buffers from the optional GuoApp libmpv backend on the video worker.
final class TextureVideoToolbox: NSObject, FlutterTexture, ResizableTextureProtocol {
  private struct Frame {
    var buffer: Unmanaged<CVPixelBuffer>?
    var pts: Double = 0
  }

  private let updateCallback: () -> Void
  private let frameLock = NSLock()
  private let updateLock = NSLock()
  private var updateScheduled = false
  private var latest: CVPixelBuffer?
  private var loggedFirstFrame = false
  private var context: OpaquePointer?

  // === 送帧看门狗 ===
  // mpv 渲染是逐帧握手：吐一帧 → update_callback → scheduleUpdate → render →
  // mpv_render_context_render 取走 → mpv 才吐下一帧。PiP 退出/恢复期间主线程
  // 忙会让 main.async 的 render block 延迟，而 updateScheduled 卡在 true 后
  // 后续所有 callback 被 guard 丢弃 → mpv 收不到 render，永远不再吐帧 →
  // 画面定格（播放状态/字幕/时间轴照常）。看门狗检测这种停滞并主动重启握手。
  private var lastCallbackTime: CFTimeInterval = 0
  private var watchdog: DispatchSourceTimer?
  private let watchdogQueue = DispatchQueue(label: "guoapp.frame.watchdog")

  init?(handle: OpaquePointer, updateCallback: @escaping () -> Void) {
    self.updateCallback = updateCallback
    super.init()

    let status = "guoapp-ios-pixelbuffer".withCString { api in
      var parameters = [
        mpv_render_param(
          type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
      ]
      return mpv_render_context_create(&context, handle, &parameters)
    }
    guard status >= 0, let context else {
      NSLog("GuoApp VideoToolbox frame backend unavailable: %d", status)
      return nil
    }

    mpv_render_context_set_update_callback(context, { opaque in
      guard let opaque else { return }
      let output = Unmanaged<TextureVideoToolbox>.fromOpaque(opaque).takeUnretainedValue()
      output.scheduleUpdate()
    }, Unmanaged.passUnretained(self).toOpaque())

    startWatchdog()
  }

  private func scheduleUpdate() {
    // 每次 mpv 吐帧都刷新心跳时间（即使被去抖挡掉，也说明 mpv 还在正常出帧）。
    lastCallbackTime = CACurrentMediaTime()
    updateLock.lock()
    guard !updateScheduled else {
      updateLock.unlock()
      return
    }
    updateScheduled = true
    updateLock.unlock()
    DispatchQueue.main.async { [weak self] in self?.updateCallback() }
  }

  // MARK: - 送帧看门狗
  // 【结构性修复】旧实现用 Timer 挂在 RunLoop.main(.common)：PiP 返回恢复期主线程
  // 被系统 UI / widget 重建占满时，Timer 回调本身要等主线程空闲 → 看门狗失效，
  // 与本应救的拉帧链一起卡死（这是 2.0.78 看门狗没触发的真正原因）。改用
  // DispatchSourceTimer 跑在专属后台队列，完全不依赖主线程，主线程卡死也能踢。
  private func startWatchdog() {
    let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
    timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
    timer.setEventHandler { [weak self] in self?.checkStalled() }
    timer.resume()
    watchdog = timer
  }

  private func checkStalled() {
    guard let context else { return }
    let now = CACurrentMediaTime()
    // 从未收到任何帧（首帧尚未到达）不干预，交给正常流程。
    guard lastCallbackTime > 0 else { return }
    // 超过 2 秒没有 mpv 吐帧回调：拉帧链很可能已卡死。
    let gap = now - lastCallbackTime
    guard gap > 2.0 else { return }
    updateLock.lock()
    let wasScheduled = updateScheduled
    updateScheduled = false  // 清掉可能卡死的去抖标志
    updateLock.unlock()
    // 真正停滞（gap>2s）才上报，避免暂停期刷屏。日志带 scheduled 便于下次
    // 区分「去抖标志卡死」还是「worker 卡在 main.sync」——两种都在此重启。
    NotificationCenter.default.post(
      name: Notification.Name("guoapp.pip.watchdog"),
      object: nil,
      userInfo: ["gap": gap, "scheduled": wasScheduled]
    )
    // 主动踢一次握手链：worker → _updateCallback → render → mpv_render_context_render，
    // 迫使 mpv 吐出下一帧，重启拉帧链。
    updateCallback()
  }

  deinit {
    watchdog?.cancel()
    watchdog = nil
    if let context {
      mpv_render_context_set_update_callback(context, nil, nil)
      mpv_render_context_free(context)
    }
  }

  func resize(_ size: CGSize) {}

  func render(_ size: CGSize) {
    guard let context else { return }
    updateLock.lock()
    updateScheduled = false
    updateLock.unlock()
    var frame = Frame()
    let status = withUnsafeMutablePointer(to: &frame) { output in
      var parameters = [
        mpv_render_param(
          type: mpv_render_param_type(rawValue: 1000), data: UnsafeMutableRawPointer(output)),
        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
      ]
      return mpv_render_context_render(context, &parameters)
    }
    guard status >= 0 else { return }
    let buffer = frame.buffer?.takeRetainedValue()
    if !loggedFirstFrame, let buffer {
      loggedFirstFrame = true
      NSLog("GuoApp VideoToolbox first frame: %dx%d pts=%f",
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), frame.pts)
    }
    frameLock.lock()
    latest = buffer
    frameLock.unlock()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    frameLock.lock()
    defer { frameLock.unlock() }
    return latest.map { Unmanaged.passRetained($0) }
  }
}
