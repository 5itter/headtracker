import UIKit
import Flutter
import AVFoundation
import Network
import CoreImage
import CoreMedia
import CoreVideo
import CoreMotion

// =============================================================================
//  CameraStreamer — STRICT 60fps front‑camera streamer.
// =============================================================================
final class CameraStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    // Highest priority: everything between the camera and the network happens here.
    private let camQueue = DispatchQueue(label: "simtrack.camera.stream", qos: .userInteractive)
    private let ciContext = CIContext()          // reused across frames (creating one per frame is slow)
    private var connection: NWConnection?
    private var listener: NWListener?            // USB mode: the phone is the server
    private var useUsb = false
    private var isReady = false
    private var isSending = false                // one picture at a time is with the network ...
    private var waiting: Data?                   // ... and the newest one made meanwhile waits here (camQueue only)
    private var streaming = false

    private var device: AVCaptureDevice?
    private var camPosition: AVCaptureDevice.Position = .front
    private var zoomFactor: CGFloat = 1.0
    private var lockAEAF = true
    var previewEnabled = false                       // on-phone live preview (throttled)
    var onPreview: ((Data) -> Void)?
    private var lastPreview = Date(timeIntervalSince1970: 0)
    // The phone's own preview is made here, never on camQueue: there it held up every fifth picture for the PC.
    private let previewQueue = DispatchQueue(label: "simtrack.camera.preview", qos: .utility)
    private let previewContext = CIContext(options: [.priorityRequestLow: true])
    private var previewBusy = false                  // camQueue only: one preview at a time, the rest are skipped

    private var watchdog: DispatchSourceTimer?       // auto-reconnect when not connected
    private var lastConnected = Date()
    private var streamIp = ""
    private var streamPort: UInt16 = 4243

    // Stream orientation follows the phone's PHYSICAL orientation, read from the accelerometer.
    // UIDevice rotation events are not enough: iOS stops posting them while Portrait Orientation
    // Lock is on (a very common setting), which left locked phones streaming the wrong way round.
    private let motion = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.name = "simtrack.motion"; return q
    }()
    private var physOrientation: UIDeviceOrientation = .unknown   // motionQueue only
    private var candidate: UIDeviceOrientation = .unknown         // motionQueue only
    private var candidateSince = Date()                           // motionQueue only
    private var currentVO: AVCaptureVideoOrientation = .landscapeRight   // camQueue only
    private var usingRotationEvents = false                       // fallback path active

    private var frameCount = 0
    private var lastFps = Date()
    private var capturedCount = 0          // frames the camera delivered (alive even if not connected)
    private var lastCapReport = Date()

    var onFps: ((Int) -> Void)?            // frames SENT to the PC per second
    var onStopped: (() -> Void)?
    var onStatus: ((String) -> Void)?      // human-readable status for the app UI

    // MARK: - Public control

    func start(ip: String, port: UInt16, quality: CGFloat = 0.5, usb: Bool = false,
               position: AVCaptureDevice.Position = .front, zoom: CGFloat = 1.0, lockAEAF: Bool = true) {
        if streaming { stop() }
        useUsb = usb
        camPosition = position
        zoomFactor = zoom
        self.lockAEAF = lockAEAF
        // follow the phone's physical orientation so the stream is always upright (landscape by default)
        startOrientationTracking()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            guard granted else { DispatchQueue.main.async { self.onStopped?() }; return }
            self.camQueue.async { self.configureAndRun(ip: ip, port: port, quality: quality) }
        }
    }

    // MARK: - Orientation (default landscape, follows the device live)

    private func setVideoOrientation(_ vo: AVCaptureVideoOrientation) {
        guard let conn = output.connection(with: .video), conn.isVideoOrientationSupported else { return }
        conn.videoOrientation = vo
    }
    private func videoOrientation(for dev: UIDeviceOrientation) -> AVCaptureVideoOrientation {
        switch dev {
        case .landscapeLeft:      return .landscapeRight   // (UIDevice and AVCapture landscape are swapped)
        case .landscapeRight:     return .landscapeLeft
        case .portrait:           return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        default:                  return .landscapeRight   // face up/down/unknown -> default landscape
        }
    }
    @objc private func orientationChanged() {
        let vo = videoOrientation(for: UIDevice.current.orientation)
        camQueue.async { self.currentVO = vo; self.setVideoOrientation(vo) }
    }

    private func startOrientationTracking() {
        guard motion.isAccelerometerAvailable else {
            // Fallback: UIDevice rotation events (these do NOT fire under Portrait Orientation Lock).
            usingRotationEvents = true
            DispatchQueue.main.async {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                NotificationCenter.default.addObserver(self, selector: #selector(self.orientationChanged),
                    name: UIDevice.orientationDidChangeNotification, object: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.orientationChanged() }
            }
            return
        }
        motionQueue.addOperation { self.physOrientation = .unknown; self.candidate = .unknown }
        motion.accelerometerUpdateInterval = 0.1
        motion.startAccelerometerUpdates(to: motionQueue) { [weak self] data, _ in
            guard let self = self, let a = data?.acceleration else { return }
            // At rest the reading is gravity (1 g, pointing down in device axes). A phone lying
            // flat says nothing about rotation, and ~45 degrees is ambiguous: keep what we have.
            guard abs(a.z) < 0.8 else { return }
            let o: UIDeviceOrientation
            if abs(a.x) > abs(a.y) + 0.15      { o = a.x > 0 ? .landscapeRight : .landscapeLeft }
            else if abs(a.y) > abs(a.x) + 0.15 { o = a.y > 0 ? .portraitUpsideDown : .portrait }
            else { return }
            let now = Date()
            if o != self.candidate { self.candidate = o; self.candidateSince = now; return }
            // ~0.3 s of agreement first, so a bump or a quick tilt doesn't flip the stream
            guard o != self.physOrientation, now.timeIntervalSince(self.candidateSince) >= 0.3 else { return }
            self.physOrientation = o
            let vo = self.videoOrientation(for: o)
            self.camQueue.async { self.currentVO = vo; self.setVideoOrientation(vo) }
        }
    }

    func stop() {
        streaming = false
        motion.stopAccelerometerUpdates()
        if usingRotationEvents {
            usingRotationEvents = false
            DispatchQueue.main.async {
                NotificationCenter.default.removeObserver(self, name: UIDevice.orientationDidChangeNotification, object: nil)
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
            }
        }
        camQueue.async {
            self.watchdog?.cancel(); self.watchdog = nil
            if self.session.isRunning { self.session.stopRunning() }
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.outputs.forEach { self.session.removeOutput($0) }
            self.connection?.cancel()
            self.connection = nil
            self.listener?.cancel()
            self.listener = nil
            self.listenerReady = false
            self.isReady = false
            self.forgetSends()
        }
    }

    /// The connection is gone or replaced. What was under way on the old one must not block the new one.
    private func forgetSends() { isSending = false; waiting = nil }

    /// Live zoom while streaming — applied straight to the active capture device.
    func setZoom(_ z: CGFloat) {
        camQueue.async { [weak self] in
            guard let self = self, let dev = self.device else { return }
            self.zoomFactor = z
            do {
                try dev.lockForConfiguration()
                dev.videoZoomFactor = max(1.0, min(z, dev.activeFormat.videoMaxZoomFactor))
                dev.unlockForConfiguration()
            } catch { }
        }
    }

    // MARK: - Setup

    private var jpegQuality: CGFloat = 0.5

    private func configureAndRun(ip: String, port: UInt16, quality: CGFloat) {
        jpegQuality = quality
        streamIp = ip
        streamPort = port

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: camPosition) else {
            DispatchQueue.main.async { self.onStatus?("No camera for the selected lens"); self.onStopped?() }
            return
        }
        self.device = device
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) }
        catch {
            DispatchQueue.main.async { self.onStatus?("Camera busy (ARKit still running?)"); self.onStopped?() }
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority                 // we drive the format via activeFormat
        session.inputs.forEach { session.removeInput($0) }     // clean slate on re-start
        session.outputs.forEach { session.removeOutput($0) }
        if session.canAddInput(input) { session.addInput(input) }

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: camQueue)
        if session.canAddOutput(output) { session.addOutput(output) }

        // pick + lock a 60fps-capable format INSIDE the configuration (correct order)
        if let fmt = best60Format(device) {
            do {
                try device.lockForConfiguration()
                device.activeFormat = fmt
                let sixty = CMTimeMake(value: 1, timescale: 60)
                device.activeVideoMinFrameDuration = sixty
                device.activeVideoMaxFrameDuration = sixty
                // Zoom: crops the (high-res) sensor. On the back camera this adds REAL detail on the
                // face since the sensor far exceeds the streamed resolution. Clamped to the format max.
                device.videoZoomFactor = max(1.0, min(zoomFactor, fmt.videoMaxZoomFactor))
                device.unlockForConfiguration()
            } catch { }
        }
        session.commitConfiguration()

        // Last known physical orientation (landscape until the accelerometer has decided). The
        // output connection only exists from here on, so an earlier decision is applied now.
        setVideoOrientation(currentVO)

        if useUsb {
            startServer(port: port)                 // USB: PC dials us via iproxy
        } else {
            pokeLocalNetworkPermission()            // make iOS show the Local Network prompt
            setupConnection(ip: ip, port: port)     // Wi-Fi: we dial the PC
        }

        session.startRunning()
        streaming = true
        startWatchdog()
        frameCount = 0; lastFps = Date()
        capturedCount = 0; lastCapReport = Date()
        let onAir = session.isRunning
        DispatchQueue.main.async {
            self.onStatus?(onAir
                ? (self.useUsb ? "Camera on — USB, waiting for PC on 4243"
                               : "Camera on — Wi-Fi, connecting to \(ip)")
                : "Camera failed to start")
        }

        // Lock auto-exposure & auto-focus after a brief settle so they stop hunting frame-to-frame
        // (a real raw-jitter source). The front camera is fixed-focus; guards skip unsupported modes.
        if lockAEAF {
            camQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self = self, let dev = self.device else { return }
                do {
                    try dev.lockForConfiguration()
                    if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                    if dev.isFocusModeSupported(.locked)    { dev.focusMode = .locked }
                    dev.unlockForConfiguration()
                } catch { }
            }
        }
    }

    private func best60Format(_ device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        // Prefer the HIGHEST resolution that still does 60fps, up to 1920 wide (1080p) — more real
        // pixels on the face = steadier tracking AND a sharper preview. (The old code picked the
        // SMALLEST 60fps format, which is needlessly low-res.) Capped at 1920 so the per-frame JPEG
        // encode still sustains 60fps; 4K@60 would be too heavy. Falls back to the smallest 60fps
        // format if nothing is <= 1920. The back camera will pick 1080p60; the front whatever it can.
        var best: AVCaptureDevice.Format?
        var bestWidth = 0
        var fallback: AVCaptureDevice.Format?
        var fallbackWidth = Int.max
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let w = Int(dims.width)
            for range in format.videoSupportedFrameRateRanges where range.maxFrameRate >= 60.0 {
                if w <= 1920 && w > bestWidth { bestWidth = w; best = format }
                if w < fallbackWidth { fallbackWidth = w; fallback = format }
            }
        }
        return best ?? fallback
    }

    private func setupConnection(ip: String, port: UInt16) {
        let host = NWEndpoint.Host(ip)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        let conn = NWConnection(host: host, port: nwPort, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.isReady = true
                DispatchQueue.main.async { self.onStatus?("Connected — streaming to PC") }
            case .waiting(let err):
                self.isReady = false
                DispatchQueue.main.async { self.onStatus?("Can't reach PC: \(err) — check IP / desktop netcam / Local Network permission") }
            case .failed(let err):
                self.isReady = false; self.streaming = false
                DispatchQueue.main.async { self.onStatus?("Connection failed: \(err)"); self.onStopped?() }
            case .cancelled:
                self.isReady = false
            default: break
            }
        }
        connection = conn
        forgetSends()
        conn.start(queue: camQueue)
    }

    // iOS 14+ requires Local Network permission to reach a LAN IP. A direct
    // NWConnection sometimes doesn't surface the prompt; browsing for a Bonjour
    // service reliably does. If denied, the Wi-Fi connection silently stalls —
    // this makes sure the user gets the prompt (then enable it in Settings).
    private var listenerReady = false            // USB: is our TCP listener actually up?
    private var permBrowser: NWBrowser?
    private func pokeLocalNetworkPermission() {
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { _ in }
        permBrowser = browser
        browser.start(queue: camQueue)
        camQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.permBrowser?.cancel(); self?.permBrowser = nil
        }
    }

    // USB mode: listen on `port`; the PC connects through iproxy and we stream
    // frames down the accepted connection.
    private func startServer(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        listenerReady = false
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        do {
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            DispatchQueue.main.async { self.onStatus?("USB bind failed on \(port): \(error)"); self.onStopped?() }
            return
        }
        listener?.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.listenerReady = true
                DispatchQueue.main.async { self.onStatus?("USB ready on \(port) — waiting for PC") }
            case .failed(let err):
                self.listenerReady = false
                DispatchQueue.main.async { self.onStatus?("USB listener failed: \(err)") }
            case .cancelled:
                self.listenerReady = false
            default: break
            }
        }
        listener?.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            self.connection?.cancel()
            self.isReady = false
            self.connection = conn
            self.forgetSends()
            conn.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.isReady = true
                    DispatchQueue.main.async { self.onStatus?("Connected — streaming to PC (USB)") }
                case .failed, .cancelled:
                    self.isReady = false
                default: break
                }
            }
            conn.start(queue: self.camQueue)
        }
        listener?.start(queue: camQueue)
    }

    /// Auto-reconnect watchdog: while streaming, if we're not connected for a few seconds, rebuild the
    /// connection path (USB listener / Wi-Fi dial) so a stuck or missed connection self-heals — no
    /// manual restart needed. Runs on camQueue (same queue as the connection handlers).
    private func startWatchdog() {
        watchdog?.cancel()
        lastConnected = Date()
        let t = DispatchSource.makeTimerSource(queue: camQueue)
        t.schedule(deadline: .now() + 2.0, repeating: 2.0)
        t.setEventHandler { [weak self] in
            guard let self = self, self.streaming else { return }
            if self.isReady { self.lastConnected = Date(); return }
            if Date().timeIntervalSince(self.lastConnected) < 3.5 { return }
            self.lastConnected = Date()
            if self.useUsb {
                // USB: WE are the server. A listener that is up with no client yet is
                // perfectly healthy — waiting is the normal state. Rebuilding it here on a
                // timer used to fight the PC's own retry loop (which also recycled its
                // iproxy tunnel every few seconds), so the two ends kept tearing down their
                // halves and could only meet by luck. Only rebuild a listener that is DEAD.
                if self.listenerReady { return }
                self.connection?.cancel(); self.connection = nil
                self.listener?.cancel();   self.listener = nil
                self.startServer(port: self.streamPort)
                DispatchQueue.main.async { self.onStatus?("USB: restarting listener…") }
            } else {
                self.connection?.cancel(); self.connection = nil
                self.setupConnection(ip: self.streamIp, port: self.streamPort)
                DispatchQueue.main.async { self.onStatus?("Wi-Fi: reconnecting…") }
            }
        }
        watchdog = t
        t.resume()
    }

    // MARK: - Per‑frame (changed to UIImage encoder)

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from avConnection: AVCaptureConnection) {

        guard streaming, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // The camera IS alive if we get here — report captured fps so 0 "sent"
        // fps doesn't look like a dead camera. (Sent fps comes from onFps below.)
        capturedCount += 1
        let capNow = Date()
        if capNow.timeIntervalSince(lastCapReport) >= 1.0 {
            let cfps = capturedCount; capturedCount = 0; lastCapReport = capNow
            let ready = isReady
            DispatchQueue.main.async {
                self.onStatus?(ready ? "Streaming \(cfps)fps to PC" : "Camera live \(cfps)fps — connecting to PC…")
            }
        }

        // The PC's picture first; the phone's own preview gets what time is left.
        if isReady, let jpeg = pcJPEG(pixelBuffer) { send(jpeg) }

        let nowTs = Date()
        if previewEnabled && !previewBusy && nowTs.timeIntervalSince(lastPreview) >= 0.08 {   // ~12fps preview
            lastPreview = nowTs
            previewBusy = true
            previewQueue.async {
                let jpeg = self.previewJPEG(pixelBuffer)
                self.camQueue.async { self.previewBusy = false }
                DispatchQueue.main.async {
                    // Stopped or hidden meanwhile: showing it now would leave an old picture on the screen.
                    if let jpeg = jpeg, self.streaming, self.previewEnabled { self.onPreview?(jpeg) }
                }
            }
        }
    }

    /// The preview is a SEPARATE, smaller copy just for the phone screen — NOT what the PC gets (the PC
    /// receives the full-resolution stream). ~640px wide at decent quality looks clean for framing and
    /// keeps the platform channel light.
    private func previewJPEG(_ pixelBuffer: CVPixelBuffer) -> Data? {
        let full = CIImage(cvPixelBuffer: pixelBuffer)
        let s = min(1.0, 640 / max(full.extent.width, 1))
        let small = full.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let area = CGRect(x: 0, y: 0, width: floor(small.extent.width), height: floor(small.extent.height))
        guard let cgImage = previewContext.createCGImage(small, from: area) else { return nil }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.55)
    }

    private func pcJPEG(_ pixelBuffer: CVPixelBuffer) -> Data? {
        // --- robust JPEG via UIImage (works every time) ---
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cgImage).jpegData(compressionQuality: jpegQuality)
    }

    /// Hands a picture to the network. While the last one hasn't been accepted yet (a Wi-Fi stall), the new
    /// one waits, a newer one replaces it, and it goes out the moment the network is free. Never more than
    /// one: older pictures are worthless to the tracker. (It used to be dropped, so the PC had to wait for
    /// the camera's next picture and its encoding on top of the stall.)
    private func send(_ jpegData: Data) {
        guard let conn = connection else { return }
        if isSending { waiting = jpegData; return }

        var header = Data(count: 4)
        let len = UInt32(jpegData.count)
        header[0] = UInt8((len >> 24) & 0xff)
        header[1] = UInt8((len >> 16) & 0xff)
        header[2] = UInt8((len >> 8) & 0xff)
        header[3] = UInt8(len & 0xff)

        isSending = true
        conn.send(content: header + jpegData, completion: .contentProcessed { [weak self, weak conn] _ in
            // A late report from a connection that has been replaced says nothing about the new one.
            guard let self = self, let conn = conn, conn === self.connection else { return }
            self.isSending = false
            let next = self.waiting; self.waiting = nil
            if let next = next, self.isReady { self.send(next) }
        })

        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastFps) >= 1.0 {
            let fps = frameCount
            frameCount = 0
            lastFps = now
            DispatchQueue.main.async { self.onFps?(fps) }
        }
    }
}

// -----------------------------------------------------------------------------
//  AppDelegate – proximity + camera channels
// -----------------------------------------------------------------------------
@main
@objc class AppDelegate: FlutterAppDelegate {

    private var initialUserBrightness: CGFloat = 0.5
    private let cameraStreamer = CameraStreamer()

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let controller = window?.rootViewController as! FlutterViewController

        // Proximity channel
        let nativeChannel = FlutterMethodChannel(name: "com.headtracker.app/native",
                                                  binaryMessenger: controller.binaryMessenger)
        nativeChannel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else { return }
            if call.method == "toggleProximity",
               let args = call.arguments as? [String: Any],
               let enable = args["enable"] as? Bool {
                DispatchQueue.main.async {
                    if enable {
                        self.initialUserBrightness = UIScreen.main.brightness
                        UIScreen.main.brightness = 0.0
                    } else {
                        UIScreen.main.brightness = self.initialUserBrightness
                    }
                }
                result(true)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }

        // Camera channel
        let cameraChannel = FlutterMethodChannel(name: "com.headtracker.app/camera",
                                                  binaryMessenger: controller.binaryMessenger)
        cameraChannel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else { result(false); return }
            switch call.method {
            case "start":
                let args = call.arguments as? [String: Any]
                let ip = args?["ip"] as? String ?? ""
                let port = UInt16(args?["port"] as? Int ?? 4243)
                let quality = CGFloat(args?["quality"] as? Double ?? 0.5)
                let usb = (args?["usb"] as? Bool) ?? false
                let useBack = (args?["back"] as? Bool) ?? false
                let zoom = CGFloat(args?["zoom"] as? Double ?? 1.0)
                // Never let iOS auto-lock while streaming — a screen-off suspends capture and kills tracking.
                UIApplication.shared.isIdleTimerDisabled = true
                self.cameraStreamer.start(ip: ip, port: port, quality: quality, usb: usb,
                                          position: useBack ? .back : .front, zoom: zoom)
                result(true)
            case "stop":
                self.cameraStreamer.stop()
                UIApplication.shared.isIdleTimerDisabled = false
                result(true)
            case "setPreview":
                let on = ((call.arguments as? [String: Any])?["enabled"] as? Bool) ?? false
                self.cameraStreamer.previewEnabled = on
                result(true)
            case "setZoom":
                let z = CGFloat(((call.arguments as? [String: Any])?["zoom"] as? Double) ?? 1.0)
                self.cameraStreamer.setZoom(z)
                result(true)
            default:
                result(FlutterMethodNotImplemented)
            }
        }

        cameraStreamer.onFps = { fps in
            cameraChannel.invokeMethod("fps", arguments: fps)
        }
        cameraStreamer.onStatus = { msg in
            cameraChannel.invokeMethod("status", arguments: msg)
        }
        cameraStreamer.onStopped = {
            cameraChannel.invokeMethod("stopped", arguments: nil)
        }
        cameraStreamer.onPreview = { data in
            cameraChannel.invokeMethod("preview", arguments: FlutterStandardTypedData(bytes: data))
        }

        GeneratedPluginRegistrant.register(with: self)
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}