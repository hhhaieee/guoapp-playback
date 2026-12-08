import Flutter
import UIKit
import DuanjuCore
import CFNetwork
import AVFoundation
import AVKit
import CoreMedia
import MediaPlayer
import LocalAuthentication
import Network

/// 播放器/画中画激活 .playback 会话时广播：会话切换会让 outputVolume 跳变，
/// 这不是用户按音量键。VolumeKeyWatcher 据此开静默窗口吞掉跳变，避免刚进
/// 视频图标自己弹出；静默从「会话激活时刻」算，而非进页面时刻。
private let volumeSessionWillActivate = Notification.Name("duanju/volume/sessionWillActivate")
private func notifyVolumeSessionWillActivate() {
  NotificationCenter.default.post(name: volumeSessionWillActivate, object: nil)
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var originalBrightness: CGFloat?
  private let volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
  private var mediaControls: MediaControls?
  private var volumeWatcher: VolumeKeyWatcher?
  // iOS 系统隔空播放（AirPlay）：AVPlayer 播放本机流服务地址，系统自带的
  // AVPlayerViewController 右上角隔空播放按钮可弹出图二系统面板，投到 Apple TV。
  private var airplayChannel: FlutterMethodChannel?
  private var airplayPlayer: AVPlayer?
  private var airplayVC: AirplayPlayerViewController?
  private var externalKeepAliveChannel: FlutterMethodChannel?
  private var externalKeepAlivePlayer: AVAudioPlayer?
  private var externalKeepAliveTask: UIBackgroundTaskIdentifier = .invalid

  private var keyWindow: UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }

  private var screen: UIScreen? { keyWindow?.screen }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    ZgjEnsureCoreLinked()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// 只在播放器内抑制系统音量 HUD（把 MPVolumeView 挂到屏幕外），
  /// 其余页面放开系统 HUD，由 iOS 自己弹出音量图标。
  private func setSystemHudSuppressed(_ suppressed: Bool) {
    if suppressed {
      guard volumeView.superview == nil, let window = keyWindow else { return }
      window.addSubview(volumeView)
    } else {
      volumeView.removeFromSuperview()
    }
  }

  /// 通过 MPVolumeView 的 slider 设置系统媒体音量（App 手势调音量 / 音量边界重置用）。
  private func setSystemVolume(_ value: Float) {
    if volumeView.superview == nil { keyWindow?.addSubview(volumeView) }
    let slider = volumeView.subviews.first { $0 is UISlider } as? UISlider
    slider?.value = min(max(value, 0), 1)
  }

  /// 触发 iOS 本地网络授权弹窗。系统只在 App 首次用系统网络 API 访问局域网时
  /// 弹框，Go 层 BSD socket 的 SSDP 多播不会触发；因此在投屏搜索前主动探测一次。
  /// 用 Bonjour 浏览 + NWConnection 双保险，确保系统弹出授权框（仅首次）。
  private static var localNetworkBrowser: NetServiceBrowser?
  private static var localNetworkProbe: NWConnection?
  static func requestLocalNetworkPermission() {
    // Bonjour 浏览是最可靠的本地网络授权触发方式。
    if localNetworkBrowser == nil {
      let browser = NetServiceBrowser()
      browser.searchForServices(ofType: "_services._dns-sd._udp.", inDomain: "local.")
      localNetworkBrowser = browser
    }
    // 再向本地多播地址发一个探测包兜底。
    guard localNetworkProbe == nil else { return }
    let connection = NWConnection(
      host: NWEndpoint.Host("239.255.255.250"),
      port: NWEndpoint.Port(integerLiteral: 1900),
      using: .udp,
    )
    localNetworkProbe = connection
    connection.stateUpdateHandler = { state in
      switch state {
      case .ready:
        connection.send(
          content: Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n".utf8),
          completion: .contentProcessed { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
              connection.cancel()
              localNetworkProbe = nil
            }
          },
        )
      case .failed, .cancelled:
        DispatchQueue.main.async { localNetworkProbe = nil }
      default:
        break
      }
    }
    connection.start(queue: .main)
  }

  // MARK: - iOS 系统隔空播放（AirPlay）
  // 片源由 Go 层转成局域网可播放地址后交给 AVPlayer。AVPlayerViewController 顶部
  // 自带系统的隔空播放路由按钮：点击弹出的正是系统「隔空播放」面板（可列出
  // Apple TV / 支持 AirPlay 的电视与音箱），选择后视频由系统投到该设备。
  private func airplayPlay(_ args: [String: Any]) -> Bool {
    guard let url = args["url"] as? String, let mediaURL = URL(string: url) else { return false }
    DispatchQueue.main.async {
      // 先释放上一次会话，避免多个 AVPlayer 同时占用音频会话。
      self.airplayStopLocked()
      let item = AVPlayerItem(url: mediaURL)
      let player = AVPlayer(playerItem: item)
      player.allowsExternalPlayback = true
      player.usesExternalPlaybackWhileExternalScreenIsActive = true
      if let startMs = args["positionMs"] as? Double, startMs > 0 {
        player.seek(
          to: CMTimeMakeWithSeconds(startMs / 1000, preferredTimescale: 600),
          toleranceBefore: .zero,
          toleranceAfter: .zero,
        )
      }
      let controller = AirplayPlayerViewController()
      controller.player = player
      controller.title = args["title"] as? String ?? ""
      controller.modalPresentationStyle = .fullScreen
      self.airplayPlayer = player
      self.airplayVC = controller
      // 用户点系统隔空播放按钮选设备后，系统自动把画面路由到电视。
      // 同时把音频会话切到 playback 并激活，确保 AirPlay 音频路由可用。
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
      try? AVAudioSession.sharedInstance().setActive(true)
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(self.airplayPlayerDidEnd(_:)),
        name: .AVPlayerItemDidPlayToEndTime,
        object: item
      )
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(self.airplayPlayerDismissed(_:)),
        name: .airplayDismissed,
        object: nil
      )
      self.keyWindow?.rootViewController?.present(controller, animated: true) {
        player.play()
      }
    }
    return true
  }

  @objc private func airplayPlayerDidEnd(_ note: Notification) {
    // 播放结束回传给 Dart，用于自动下一集。
    airplayChannel?.invokeMethod("ended", arguments: nil)
  }

  @objc private func airplayPlayerDismissed(_ note: Notification) {
    // 用户点系统播放器的「完成」关闭：回传给 Dart 结束投屏并释放 Go 流会话。
    airplayChannel?.invokeMethod("dismissed", arguments: nil)
    airplayStopLocked()
  }

  private func airplayStatus() -> [String: Any] {
    guard let player = airplayPlayer else {
      return ["state": "stopped", "positionMs": 0, "durationMs": 0]
    }
    var state = "stopped"
    switch player.timeControlStatus {
    case .playing: state = "playing"
    case .paused: state = "paused"
    case .waitingToPlayAtSpecifiedRate: state = "loading"
    @unknown default: state = "stopped"
    }
    let position = player.currentTime()
    let duration = player.currentItem?.duration ?? .zero
    let positionMs = position.isValid ? position.seconds * 1000 : 0
    let durationMs = duration.isValid ? duration.seconds * 1000 : 0
    return ["state": state, "positionMs": positionMs, "durationMs": durationMs]
  }

  private func airplayStop() {
    DispatchQueue.main.async { self.airplayStopLocked() }
  }

  private func airplayStopLocked() {
    NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
    if let player = airplayPlayer {
      player.pause()
      player.replaceCurrentItem(with: nil)
    }
    if let controller = airplayVC, controller.presentingViewController != nil {
      controller.dismiss(animated: true)
    }
    airplayPlayer = nil
    airplayVC = nil
  }

  // 外部播放器接管期间本 App 退后台，Go 流服务的 goroutine 会被 iOS 挂起，
  // 外部播放器逐片取流时拿不到响应。用静音音频 + playback 会话维持后台运行。
  private func startExternalKeepAlive() {
    DispatchQueue.main.async {
      let session = AVAudioSession.sharedInstance()
      try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try? session.setActive(true)
      if self.externalKeepAlivePlayer == nil {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duanju-external-keepalive.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
          Self.writeSilentWav(to: url)
        }
        self.externalKeepAlivePlayer = try? AVAudioPlayer(contentsOf: url)
        self.externalKeepAlivePlayer?.numberOfLoops = -1
        self.externalKeepAlivePlayer?.volume = 0
      }
      self.externalKeepAlivePlayer?.prepareToPlay()
      self.externalKeepAlivePlayer?.play()
      if self.externalKeepAliveTask == .invalid {
        self.externalKeepAliveTask = UIApplication.shared.beginBackgroundTask {
          [weak self] in self?.endExternalKeepAliveTask()
        }
      }
    }
  }

  private func stopExternalKeepAlive() {
    DispatchQueue.main.async {
      self.externalKeepAlivePlayer?.stop()
      self.externalKeepAlivePlayer = nil
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      self.endExternalKeepAliveTask()
    }
  }

  private func endExternalKeepAliveTask() {
    guard externalKeepAliveTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(externalKeepAliveTask)
    externalKeepAliveTask = .invalid
  }

  // 0.2 秒 8kHz 单声道 16bit PCM 静音 wav，仅用于保活，可重复覆盖写入。
  private static func writeSilentWav(to url: URL) {
    let sampleRate: Int32 = 8000
    let frames = Int32(1600)
    let dataBytes = frames * 2
    var data = Data()
    func appendLE<T: FixedWidthInteger>(_ value: T) {
      var v = value
      data.append(withUnsafeBytes(of: &v) { Data($0) })
    }
    func tag(_ s: String) {
      data.append(s.data(using: .ascii)!)
    }
    tag("RIFF")
    appendLE(UInt32(36 + dataBytes))
    tag("WAVE")
    tag("fmt ")
    appendLE(UInt32(16))
    appendLE(UInt16(1))
    appendLE(UInt16(1))
    appendLE(sampleRate)
    appendLE(sampleRate * 2)
    appendLE(UInt16(2))
    appendLE(UInt16(16))
    tag("data")
    appendLE(UInt32(dataBytes))
    data.append(Data(count: Int(dataBytes)))
    try? data.write(to: url)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MediaControls") {
      mediaControls = MediaControls(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VolumeWatcher") {
      volumeWatcher = VolumeKeyWatcher(
        messenger: registrar.messenger(),
        setSystemHudSuppressed: { [weak self] in self?.setSystemHudSuppressed($0) },
        setSystemVolume: { [weak self] value in self?.setSystemVolume(value) },
      )
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AirPlay") {
      let channel = FlutterMethodChannel(name: "duanju/airplay", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self else { result(nil); return }
        let arguments = call.arguments as? [String: Any]
        switch call.method {
        case "play":
          result(self.airplayPlay(arguments ?? [:]))
        case "status":
          result(self.airplayStatus())
        case "stop":
          self.airplayStop()
          result(true)
        case "supported":
          result(true)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      airplayChannel = channel
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ExternalKeepAlive") {
      let channel = FlutterMethodChannel(name: "duanju/externalKeepAlive", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self else { result(nil); return }
        switch call.method {
        case "start":
          self.startExternalKeepAlive()
          result(true)
        case "stop":
          self.stopExternalKeepAlive()
          result(true)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      externalKeepAliveChannel = channel
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DeviceSettings") {
      let channel = FlutterMethodChannel(name: "duanju/device", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        if call.method == "battery" {
          let device = UIDevice.current
          device.isBatteryMonitoringEnabled = true
          guard device.batteryLevel >= 0 else {
            result(nil)
            return
          }
          result(["level": Int((device.batteryLevel * 100).rounded()),
                  "charging": device.batteryState == .charging || device.batteryState == .full])
          return
        }
        let arguments = call.arguments as? [String: Any]
        switch call.method {
        case "getBrightness":
          result(self.screen.map { Double($0.brightness) })
          return
        case "setBrightness":
          guard let screen = self.screen, let value = arguments?["brightness"] as? Double else {
            result(nil)
            return
          }
          if self.originalBrightness == nil { self.originalBrightness = screen.brightness }
          screen.brightness = CGFloat(min(max(value, 0.01), 1))
          result(true)
          return
        case "resetBrightness":
          if let original = self.originalBrightness { self.screen?.brightness = original }
          self.originalBrightness = nil
          result(true)
          return
        case "volume":
          result(Double(AVAudioSession.sharedInstance().outputVolume))
          return
        case "setVolume":
          if let value = arguments?["volume"] as? Double {
            self.setSystemVolume(Float(value))
          }
          result(nil)
          return
        case "biometricSupported":
          var biometricError: NSError?
          let biometricContext = LAContext()
          result(biometricContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: &biometricError))
          return
        case "biometricAuthenticate":
          let reason = (arguments?["reason"] as? String) ?? "验证身份"
          var biometricError: NSError?
          let biometricContext = LAContext()
          guard biometricContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: &biometricError) else {
            // 无生物识别且无设备密码（模拟器等）：直接放行，避免卡死用户。
            result(true)
            return
          }
          biometricContext.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            DispatchQueue.main.async { result(success) }
          }
          return
        case "requestLocalNetwork":
          // iOS 14+ 本地网络权限只能由系统网络 API 触发弹窗；Go 层的 BSD UDP
          // 多播不会触发，导致投屏发现被静默丢弃。这里用 NWConnection 向本地
          // 网段发一个探测包，强制系统弹出授权框（仅首次，之后系统记住选择）。
          Self.requestLocalNetworkPermission()
          result(true)
          return
        default:
          break
        }
        guard call.method == "systemProxy" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        func address(_ prefix: String) -> String {
          guard (settings["\(prefix)Enable"] as? NSNumber)?.boolValue == true,
                let host = settings["\(prefix)Proxy"] as? String,
                let port = settings["\(prefix)Port"] as? NSNumber,
                !host.isEmpty, port.intValue > 0 else { return "" }
          let name = host.contains(":") ? "[\(host)]" : host
          return "http://\(name):\(port.intValue)"
        }
        let http = address("HTTP")
        let https = address("HTTPS")
        result(["http": http, "https": https.isEmpty ? http : https,
                "bypass": settings["ExceptionsList"] as? [String] ?? [],
                "pac": (settings["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue == true])
      }
    }
  }
}

final class MediaControls {
  private let channel: FlutterMethodChannel
  private var targets: [(MPRemoteCommand, Any)] = []
  private var observers: [NSObjectProtocol] = []
  private var artworkPath = ""
  private var artwork: MPMediaItemArtwork?
  private var playing = false
  private var resumeAfterInterruption = false

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "duanju/media", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "update":
        self?.update(call.arguments as? [String: Any] ?? [:])
      case "clear":
        self?.clear()
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
    }
    let center = NotificationCenter.default
    observers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self, !self.targets.isEmpty,
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      if type == .began {
        self.resumeAfterInterruption = self.playing
        if self.playing { self.send("pause") }
        return
      }
      let options = AVAudioSession.InterruptionOptions(
        rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
      if self.resumeAfterInterruption && options.contains(.shouldResume) { self.send("play") }
      self.resumeAfterInterruption = false
    })
    observers.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self, self.playing,
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
      self.send("pause")
    })
  }

  private func send(_ command: String, positionMs: Double? = nil) {
    var arguments: [String: Any] = ["command": command]
    if let positionMs { arguments["positionMs"] = positionMs }
    channel.invokeMethod("command", arguments: arguments)
  }

  private func bind(_ command: MPRemoteCommand, _ handler: @escaping (MPRemoteCommandEvent) -> Void) {
    let token = command.addTarget { event in
      handler(event)
      return .success
    }
    targets.append((command, token))
  }

  private func update(_ args: [String: Any]) {
    let commands = MPRemoteCommandCenter.shared()
    if targets.isEmpty {
      let session = AVAudioSession.sharedInstance()
      // 会话激活会令 outputVolume 跳变（非物理按键）：先广播，让音量监听开静默窗口吞掉。
      notifyVolumeSessionWillActivate()
      try? session.setCategory(.playback, mode: .moviePlayback)
      try? session.setActive(true)
      bind(commands.playCommand) { [weak self] _ in self?.send("play") }
      bind(commands.pauseCommand) { [weak self] _ in self?.send("pause") }
      bind(commands.togglePlayPauseCommand) { [weak self] _ in self?.send("toggle") }
      bind(commands.nextTrackCommand) { [weak self] _ in self?.send("next") }
      bind(commands.previousTrackCommand) { [weak self] _ in self?.send("previous") }
      bind(commands.changePlaybackPositionCommand) { [weak self] event in
        guard let event = event as? MPChangePlaybackPositionCommandEvent else { return }
        self?.send("seek", positionMs: event.positionTime * 1000)
      }
    }
    playing = args["playing"] as? Bool ?? false
    commands.previousTrackCommand.isEnabled = args["hasPrevious"] as? Bool ?? false
    commands.nextTrackCommand.isEnabled = args["hasNext"] as? Bool ?? false
    let path = args["artwork"] as? String ?? ""
    if path != artworkPath {
      artworkPath = path
      artwork = path.isEmpty ? nil : UIImage(contentsOfFile: path).map { image in
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      }
    }
    let rate = (args["rate"] as? NSNumber)?.doubleValue ?? 1
    let duration = ((args["durationMs"] as? NSNumber)?.doubleValue ?? 0) / 1000
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: args["title"] as? String ?? "",
      MPMediaItemPropertyArtist: args["subtitle"] as? String ?? "",
      MPNowPlayingInfoPropertyElapsedPlaybackTime: ((args["positionMs"] as? NSNumber)?.doubleValue ?? 0) / 1000,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
    ]
    if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    let center = MPNowPlayingInfoCenter.default()
    center.nowPlayingInfo = info
  }

  private func clear() {
    for (command, token) in targets { command.removeTarget(token) }
    targets.removeAll()
    playing = false
    resumeAfterInterruption = false
    let center = MPNowPlayingInfoCenter.default()
    center.nowPlayingInfo = nil
    try? AVAudioSession.sharedInstance().setActive(false)
  }
}

// MARK: - 实体音量键提示（仅播放器内自绘，其余页面交给系统 HUD）
final class VolumeKeyWatcher: NSObject {
  private let channel: FlutterMethodChannel
  private var observation: NSKeyValueObservation?
  private var volumeToken: NSObjectProtocol?
  private var sessionToken: NSObjectProtocol?
  private let setSystemHudSuppressed: (Bool) -> Void
  private let setSystemVolume: (Float) -> Void
  private var playerActive = false
  private var suppress = false
  private var lastVolume: Float = 0
  // 静默期：吸收音频会话激活导致的 outputVolume 跳变（非物理按键），避免
  // "刚进播放器图标就自己跳出来"。静默期内只更新基准值，不弹自绘图标。
  private var quietUntil: Date = .distantPast
  // 到音量上/下限后系统不再改变 outputVolume，继续按同方向键不会再发通知。
  // 到边界时安排一次「往内微调一档」，保证下一次同方向按键仍能触发提示。
  private var boundaryResetWork: DispatchWorkItem?
  // 微调本身引起的音量变化用独立时间戳吞掉，避免与 App 手势调音量的 suppress 冲突。
  private var boundarySuppressUntil: Date = .distantPast

  init(
    messenger: FlutterBinaryMessenger,
    setSystemHudSuppressed: @escaping (Bool) -> Void,
    setSystemVolume: @escaping (Float) -> Void
  ) {
    channel = FlutterMethodChannel(name: "duanju/volume", binaryMessenger: messenger)
    self.setSystemHudSuppressed = setSystemHudSuppressed
    self.setSystemVolume = setSystemVolume
    super.init()
    lastVolume = AVAudioSession.sharedInstance().outputVolume
    // 开启远程控制事件接收：AVSystemController 私有通知作为 KVO 之外的补充触发，
    // 但该通知在 .playback 会话下不稳定（曾因只依赖它导致视频内图标不弹），
    // 因此主信号仍是下面的 outputVolume KVO。
    UIApplication.shared.beginReceivingRemoteControlEvents()
    volumeToken = NotificationCenter.default.addObserver(
      forName: NSNotification.Name("AVSystemController_SystemVolumeDidChangeNotification"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self, self.playerActive else { return }
      self.onVolumeChanged(AVAudioSession.sharedInstance().outputVolume)
    }
    // 会话激活（setCategory/setActive）会让 outputVolume 跳变，这不是物理按键。
    // 播放器/PiP 在激活会话前广播此通知，我们据此开 1.2s 静默窗口吞掉跳变。
    // 关键：静默从「会话激活时刻」算，而非进页面时刻——跳变就发生在激活瞬间，
    // 这样既能彻底误弹，又不影响之后用户真实按键弹图标。
    sessionToken = NotificationCenter.default.addObserver(
      forName: volumeSessionWillActivate, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.quietUntil = Date().addingTimeInterval(1.2)
      self.lastVolume = AVAudioSession.sharedInstance().outputVolume
    }
    // KVO 是物理音量键最可靠的信号（AVSystemController 私有通知在 .playback
    // 会话下并不可靠，不能作为唯一来源）。恢复据此弹图标，配合上面的会话静默
    // 窗口区分「会话跳变」与「真实按键」：跳变被静默吞掉，按键正常弹出。
    observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] session, _ in
      guard let self, self.playerActive else { return }
      self.onVolumeChanged(session.outputVolume)
    }
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "setPlayerMode":
        let args = call.arguments as? [String: Any] ?? [:]
        let active = args["active"] as? Bool ?? false
        let hudEnabled = args["hud"] as? Bool ?? true
        let useCustomHud = active && hudEnabled
        self.playerActive = useCustomHud
        self.lastVolume = AVAudioSession.sharedInstance().outputVolume
        // 只留极短的 0.3s 切页残留吸收；真正的会话激活跳变由 volumeSessionWillActivate
        // 通知开的静默窗口覆盖（从激活时刻算，而非进页面时刻）。不设过长静默，
        // 否则进播放器后马上按音量键会被误吞。退出播放器恢复即时响应。
        self.quietUntil = useCustomHud
          ? Date().addingTimeInterval(0.3)
          : .distantPast
        self.setSystemHudSuppressed(useCustomHud)
        result(nil)
      case "beginSuppressed", "endSuppressed":
        self.suppress = call.method == "beginSuppressed"
        result(nil)
      case "volume":
        result(Double(AVAudioSession.sharedInstance().outputVolume))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// KVO 与私有通知的统一入口：静默期/抑制态只更新基准，不弹图标。
  private func onVolumeChanged(_ value: Float) {
    if abs(value - lastVolume) < 0.001 { return }
    lastVolume = value
    guard Date() >= quietUntil, Date() >= boundarySuppressUntil, !suppress else { return }
    emit(value)
    scheduleBoundaryResetIfNeeded(value)
  }

  /// 音量到顶/到底后，系统不再改变 outputVolume，继续按同方向键不会再触发
  /// KVO/通知。这里在到达边界的瞬间安排一次「往内微调一档」，保证下一次同
  /// 方向按键仍能改变音量、从而弹出提示图标。微调本身用独立抑制窗口吞掉，不弹图标。
  private func scheduleBoundaryResetIfNeeded(_ value: Float) {
    guard value >= 0.995 || value <= 0.005 else { return }
    boundaryResetWork?.cancel()
    let target: Float = value >= 0.995 ? 0.97 : 0.03
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.playerActive else { return }
      // 先开独立抑制窗口，再微调，避免这次微调被当成用户按键弹图标。
      self.boundarySuppressUntil = Date().addingTimeInterval(0.4)
      self.setSystemVolume(target)
      self.lastVolume = target
    }
    boundaryResetWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
  }

  private func emit(_ value: Float) {
    channel.invokeMethod("changed", arguments: ["volume": Double(value)])
  }
}

// MARK: - 系统隔空播放播放器
/// 用系统标准播放器承载 Go 层转出的局域网视频流。AVPlayerViewController 顶部
/// 自带系统的「隔空播放」路由按钮，弹出的面板与系统一致（可列出 Apple TV 等
/// AirPlay 设备）；allowsExternalPlayback 让视频可被路由到外部设备。
final class AirplayPlayerViewController: AVPlayerViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    player?.allowsExternalPlayback = true
    player?.usesExternalPlaybackWhileExternalScreenIsActive = true
    showsPlaybackControls = true
  }

  override var prefersStatusBarHidden: Bool { true }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    // 用户点「完成」关闭系统播放器时，通知 Dart 结束投屏并释放流会话。
    if isBeingDismissed || isMovingFromParent {
      NotificationCenter.default.post(name: .airplayDismissed, object: nil)
    }
  }
}

extension Notification.Name {
  static let airplayDismissed = Notification.Name("duanju/airplay/dismissed")
}
