import UIKit
import Flutter
import AVFoundation
import Network
import CoreImage
import CoreMedia
import CoreVideo
import CoreMotion
import ImageIO
import Accelerate
import VideoToolbox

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
    private var waiting: (jpeg: Data, times: PictureTimes?)?   // ... and the newest one made meanwhile waits here (camQueue only)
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
    private var timing: TimingLog?         // nil unless "Timing log" is on in iOS Settings (camQueue only)

    // Another way to make the PC's picture (iOS Settings, "Picture path"); nil = as before. camQueue only.
    private var fast: FastJPEG?
    private var fastChecked = false        // its picture was found equal to the normal one, so the PC may get it
    private var fastTries = 0
    private var fastNote = ""              // what the last check said
    private var picturesMade = 0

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

        // Options from iOS Settings (test build). Never set = as before.
        let options = UserDefaults.standard
        switch options.integer(forKey: "picture_path") {
        case 1:  fast = DirectJPEG(context: ciContext)
        case 2:  fast = VideoEncoderJPEG(context: ciContext)
        default: fast = nil
        }
        fastChecked = false; fastTries = 0; fastNote = ""; picturesMade = 0

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: fast?.cameraFormat ?? kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: camQueue)
        timing = options.bool(forKey: "timing_log") ? TimingLog() : nil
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
                if options.bool(forKey: "hdr_off") {
                    device.automaticallyAdjustsVideoHDREnabled = false
                    if fmt.isVideoHDRSupported { device.isVideoHDREnabled = false }
                }
                let limit = options.integer(forKey: "exposure_limit")       // 100 = at most 1/100 s; 0 = no limit
                if limit > 0 {
                    let longest = CMTimeMake(value: 1, timescale: Int32(limit))
                    if longest >= fmt.minExposureDuration && longest < device.activeMaxExposureDuration {
                        device.activeMaxExposureDuration = longest
                    }
                }
                // Measure the light again at every start; the lock below comes 0.8 s later.
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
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
        if UserDefaults.standard.bool(forKey: "wifi_priority") { params.serviceClass = .interactiveVideo }
        let conn = NWConnection(host: host, port: nwPort, using: params)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            // A late report from a connection that has been replaced says nothing about the new one.
            guard let self = self, let conn = conn, conn === self.connection else { return }
            switch state {
            case .ready:
                self.isReady = true
                DispatchQueue.main.async { self.onStatus?("Connected — streaming to PC") }
            case .waiting(let err):
                self.isReady = false
                DispatchQueue.main.async { self.onStatus?("Can't reach PC: \(err) — check IP / desktop netcam / Local Network permission") }
            case .failed(let err):
                self.isReady = false                 // the camera keeps running and the watchdog dials again
                DispatchQueue.main.async { self.onStatus?("Connection lost: \(err) — reconnecting…") }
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

        timing?.arrived(sampleBuffer, session: session)
        guard streaming, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // The camera IS alive if we get here — report captured fps so 0 "sent"
        // fps doesn't look like a dead camera. (Sent fps comes from onFps below.)
        capturedCount += 1
        let capNow = Date()
        if capNow.timeIntervalSince(lastCapReport) >= 1.0 {
            let cfps = capturedCount; capturedCount = 0; lastCapReport = capNow
            let ready = isReady
            let measured = timing?.summary(fps: cfps, device: device, path: pathText)
            DispatchQueue.main.async {
                self.onStatus?(measured ?? (ready ? "Streaming \(cfps)fps to PC" : "Camera live \(cfps)fps — connecting to PC…"))
            }
        }

        // The PC's picture first; the phone's own preview gets what time is left.
        if isReady, let jpeg = pcJPEG(pixelBuffer) { send(jpeg, timing?.current) }
        if let timing = timing, let device = device, timing.stateDue() {
            timing.state = timing.stateBlock(device: device, connection: avConnection, output: self.output, sampleBuffer: sampleBuffer,
                                             quality: jpegQuality, usb: useUsb, previewOn: previewEnabled, path: pathText)
        }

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

    func captureOutput(_ output: AVCaptureOutput,
                       didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        timing?.dropped(sampleBuffer)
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
        if let fast = fast, fastChecked,
           let jpeg = fast.jpeg(pixelBuffer, quality: jpegQuality, ready: { self.timing?.current.drawn = TimingLog.now() }) {
            timing?.current.encoded = TimingLog.now()
            timing?.current.path = fast.number
            return jpeg
        }
        // --- robust JPEG via UIImage (works every time) ---
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        timing?.current.drawn = TimingLog.now()
        let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: jpegQuality)
        timing?.current.encoded = TimingLog.now()
        if let normal = jpeg { tryFast(pixelBuffer, normal: normal) }
        return jpeg
    }

    /// Every half second until it passes: one picture is made both ways and the two are compared, off the
    /// camera queue. The PC keeps getting the normal picture until then, and for good after eight failures.
    private func tryFast(_ pixelBuffer: CVPixelBuffer, normal: Data) {
        guard let fast = fast, !fastChecked, fastTries < 8 else { return }
        picturesMade += 1
        guard picturesMade % 30 == 0 else { return }
        fastTries += 1
        let made = fast.jpeg(pixelBuffer, quality: jpegQuality, ready: {})
        previewQueue.async {
            let result = compareJPEGs(made, normal)
            self.camQueue.async {
                guard fast === self.fast else { return }     // the camera was restarted meanwhile
                self.fastNote = result.note
                self.fastChecked = result.same && !result.coarser
                if result.coarser { fast.raiseQuality() }
            }
        }
    }

    private var pathText: String {
        guard let fast = fast else { return "as before" }
        let inUse = fastChecked ? fast.name : "as before, \(fast.name) not in use"
        return fastNote.isEmpty ? inUse : "\(inUse) (\(fastNote))"
    }

    /// Hands a picture to the network. While the last one hasn't been accepted yet (a Wi-Fi stall), the new
    /// one waits, a newer one replaces it, and it goes out the moment the network is free. Never more than
    /// one: older pictures are worthless to the tracker. (It used to be dropped, so the PC had to wait for
    /// the camera's next picture and its encoding on top of the stall.)
    private func send(_ jpegData: Data, _ times: PictureTimes?) {
        guard let conn = connection else { return }
        if isSending {
            if waiting != nil { timing?.skipped += 1 }
            waiting = (jpeg: jpegData, times: times)
            waiting?.times?.waited = true
            return
        }

        var message = jpegData
        if let timing = timing, let times = times {
            message.append(timing.record(times, jpegBytes: jpegData.count, device: device))
        }
        let number = timing?.sent ?? 0
        var header = Data(count: 4)
        let len = UInt32(message.count)
        header[0] = UInt8((len >> 24) & 0xff)
        header[1] = UInt8((len >> 16) & 0xff)
        header[2] = UInt8((len >> 8) & 0xff)
        header[3] = UInt8(len & 0xff)

        isSending = true
        conn.send(content: header + message, completion: .contentProcessed { [weak self, weak conn] error in
            // A late report from a connection that has been replaced says nothing about the new one.
            guard let self = self, let conn = conn, conn === self.connection else { return }
            self.isSending = false
            if error != nil { self.isReady = false }     // broken: the watchdog (Wi-Fi) or the PC (USB) connects again
            self.timing?.accepted(number)
            let next = self.waiting; self.waiting = nil
            if let next = next, self.isReady { self.send(next.jpeg, next.times) }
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

// =============================================================================
//  Faster ways to make the PC's picture. Options, off by default.
//
//  Today each picture goes to the graphics chip and back before the JPEG encoder gets it. All that trip does is
//  apply a brightness curve (the camera's to sRGB), so a 256-entry table can do it. The table isn't guessed: a
//  grey ramp is sent once through today's conversion on this phone and read back. In the lab's recordings the
//  tracker's angles and shake with such a table were the same as with today's pictures.
// =============================================================================
private protocol FastJPEG: AnyObject {
    var name: String { get }
    var number: UInt32 { get }                       // in the timing log
    var cameraFormat: OSType { get }                 // what the camera should deliver
    /// `ready` is called when the picture is ready for the encoder (for the timing log).
    func jpeg(_ camera: CVPixelBuffer, quality: CGFloat, ready: () -> Void) -> Data?
    /// The check found coarser rounding than in today's JPEG.
    func raiseQuality()
}

private final class DirectJPEG: FastJPEG {
    let name = "Direct"
    let number: UInt32 = 1
    let cameraFormat = kCVPixelFormatType_32BGRA
    private let context: CIContext
    private var tone: ToneCurve?
    private var canvas: Canvas?

    /// Memory for one BGRA picture, reused for all of them.
    private final class Canvas {
        let width: Int, height: Int, rowBytes: Int
        let data: UnsafeMutableRawPointer
        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            rowBytes = (width * 4 + 63) & ~63
            data = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * height, alignment: 64)
        }
        deinit { data.deallocate() }
    }

    init(context: CIContext) { self.context = context }
    func raiseQuality() { }                          // same encoder, same quality value as today

    func jpeg(_ camera: CVPixelBuffer, quality: CGFloat, ready: () -> Void) -> Data? {
        if tone == nil { tone = ToneCurve(like: camera, context: context) }
        let width = CVPixelBufferGetWidth(camera), height = CVPixelBufferGetHeight(camera)
        if canvas?.width != width || canvas?.height != height { canvas = Canvas(width: width, height: height) }
        guard let tone = tone, let canvas = canvas else { return nil }

        CVPixelBufferLockBaseAddress(camera, .readOnly)
        var from = vImage_Buffer(data: CVPixelBufferGetBaseAddress(camera), height: vImagePixelCount(height),
                                 width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(camera))
        var to = vImage_Buffer(data: canvas.data, height: vImagePixelCount(height),
                               width: vImagePixelCount(width), rowBytes: canvas.rowBytes)
        // The tables go by place in memory: blue, green, red, unused (nil = copied).
        let error = tone.table.withUnsafeBufferPointer { t in
            vImageTableLookUp_ARGB8888(&from, &to, t.baseAddress, t.baseAddress, t.baseAddress, nil, vImage_Flags(kvImageNoFlags))
        }
        CVPixelBufferUnlockBaseAddress(camera, .readOnly)
        guard error == kvImageNoError else { return nil }

        let layout = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let provider = CGDataProvider(dataInfo: nil, data: canvas.data, size: canvas.rowBytes * height,
                                            releaseData: { _, _, _ in }),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: canvas.rowBytes, space: tone.space, bitmapInfo: layout, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        ready()
        return UIImage(cgImage: image).jpegData(compressionQuality: quality)
    }
}

/// Apple's video encoder makes the JPEG from the camera's own format, so the picture is never converted to BGRA.
/// Whether this phone has a chip for it, and whether it is faster, only the timing log can tell.
private final class VideoEncoderJPEG: FastJPEG {
    let name = "Video encoder"
    let number: UInt32 = 2
    let cameraFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    private let context: CIContext
    private var tone: ToneCurve?
    private var encoder: VTCompressionSession?
    private var copy: CVPixelBuffer?                 // the camera's picture with today's brightness
    private var extraQuality: Float = 0              // Apple's two encoders needn't mean the same by "0.5"
    private var qualityInUse: Float = -1
    private var count: Int64 = 0

    private final class Box { var jpeg: Data? }

    init(context: CIContext) { self.context = context }
    deinit { if let encoder = encoder { VTCompressionSessionInvalidate(encoder) } }
    func raiseQuality() { extraQuality += 0.1 }

    func jpeg(_ camera: CVPixelBuffer, quality: CGFloat, ready: () -> Void) -> Data? {
        if tone == nil { tone = ToneCurve(like: camera, context: context) }
        guard let tone = tone, prepare(like: camera), let encoder = encoder, let copy = copy else { return nil }
        let wanted = min(1, Float(quality) + extraQuality)
        if wanted != qualityInUse {
            guard VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_Quality,
                                       value: NSNumber(value: wanted)) == noErr else { return nil }
            qualityInUse = wanted
        }

        CVPixelBufferLockBaseAddress(camera, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        var brightness = plane(camera, 0), newBrightness = plane(copy, 0)
        var colour = plane(camera, 1), newColour = plane(copy, 1)
        let first = tone.table.withUnsafeBufferPointer { t in
            vImageTableLookUp_Planar8(&brightness, &newBrightness, t.baseAddress!, vImage_Flags(kvImageNoFlags))
        }
        let second = vImageCopyBuffer(&colour, &newColour, 2, vImage_Flags(kvImageNoFlags))
        CVPixelBufferUnlockBaseAddress(copy, [])
        CVPixelBufferUnlockBaseAddress(camera, .readOnly)
        guard first == kvImageNoError, second == kvImageNoError else { return nil }
        ready()

        let box = Box()
        count += 1
        let started = VTCompressionSessionEncodeFrame(encoder, imageBuffer: copy,
                                                      presentationTimeStamp: CMTimeMake(value: count, timescale: 60),
                                                      duration: .invalid, frameProperties: nil,
                                                      infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample = sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
            let size = CMBlockBufferGetDataLength(block)
            guard size > 4 else { return }
            var data = Data(count: size)
            let copied = data.withUnsafeMutableBytes { memory in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: memory.baseAddress!)
            }
            guard copied == noErr else { return }
            // Some encoders pad the end. The end marker has to come last.
            while data.count > 4, !(data[data.count - 2] == 0xFF && data[data.count - 1] == 0xD9) { data.removeLast() }
            box.jpeg = data
        }
        // Waits until this picture is done; nothing else is ever under way.
        guard started == noErr,
              VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) == noErr else { return nil }
        return box.jpeg
    }

    private func plane(_ picture: CVPixelBuffer, _ i: Int) -> vImage_Buffer {
        return vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(picture, i),
                             height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(picture, i)),
                             width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(picture, i)),
                             rowBytes: CVPixelBufferGetBytesPerRowOfPlane(picture, i))
    }

    /// The encoder and our copy, made for this picture size (it changes when the phone is turned).
    private func prepare(like camera: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(camera), height = CVPixelBufferGetHeight(camera)
        if let copy = copy, encoder != nil,
           CVPixelBufferGetWidth(copy) == width, CVPixelBufferGetHeight(copy) == height { return true }
        if let old = encoder { VTCompressionSessionInvalidate(old) }
        encoder = nil
        copy = nil
        qualityInUse = -1
        guard CVPixelBufferGetPixelFormatType(camera) == cameraFormat else { return false }

        var madeBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, cameraFormat, attributes, &madeBuffer) == kCVReturnSuccess,
              let buffer = madeBuffer else { return false }
        CVBufferPropagateAttachments(camera, buffer)

        var madeSession: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                                         codecType: kCMVideoCodecType_JPEG, encoderSpecification: nil,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                                         refcon: nil, compressionSessionOut: &madeSession) == noErr,
              let session = madeSession else { return false }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
        copy = buffer
        return true
    }
}

/// What today's path does to brightness, measured on this phone.
private struct ToneCurve {
    let table: [UInt8]
    let space: CGColorSpace

    init?(like camera: CVPixelBuffer, context: CIContext) {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, 256, 16, kCVPixelFormatType_32BGRA, attributes, &made) == kCVReturnSuccess,
              let ramp = made else { return nil }
        CVBufferPropagateAttachments(camera, ramp)               // the camera's own colour tags
        CVPixelBufferLockBaseAddress(ramp, [])
        guard let base = CVPixelBufferGetBaseAddress(ramp) else {
            CVPixelBufferUnlockBaseAddress(ramp, [])
            return nil
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(ramp)
        for y in 0..<16 {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<256 {
                let grey = UInt8(x)
                row[4 * x] = grey; row[4 * x + 1] = grey; row[4 * x + 2] = grey; row[4 * x + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(ramp, [])

        let image = CIImage(cvPixelBuffer: ramp)
        guard let result = context.createCGImage(image, from: image.extent), let space = result.colorSpace,
              result.bitsPerComponent == 8, result.bitsPerPixel == 32, let cfData = result.dataProvider?.data else { return nil }
        let bytes = [UInt8](cfData as Data)
        let start = 8 * result.bytesPerRow                       // a row in the middle
        guard bytes.count >= start + 4 * 256 else { return nil }
        // Byte 1 of 4 is a colour in every layout, and a grey's three colours are equal.
        table = (0..<256).map { bytes[start + 4 * $0 + 1] }
        self.space = space
    }
}

/// Is the fast picture as good as the normal one: same size, same colours and brightness, no coarser rounding?
private func compareJPEGs(_ fast: Data?, _ normal: Data) -> (same: Bool, coarser: Bool, note: String) {
    guard let fast = fast else { return (false, false, "no picture") }
    guard let a = SmallCopy(fast), let b = SmallCopy(normal),
          let stepsA = roundingSteps(fast), let stepsB = roundingSteps(normal) else { return (false, false, "not readable") }
    guard a.width == b.width, a.height == b.height else { return (false, false, "other size") }
    var sums = [0, 0, 0]
    for i in 0..<a.pixels.count where i % 4 < 3 { sums[i % 4] += abs(Int(a.pixels[i]) - Int(b.pixels[i])) }
    let difference = Double(sums.max() ?? 0) / 4096
    // In the lab's recordings Direct's picture differs by under 0.1 levels, the video encoder's by about 2 (more in
    // very colourful scenes), a picture with a wrong brightness curve by 8 or more.
    return (difference < 5, stepsA > stepsB, String(format: "differs by %.1f, steps %ld/%ld", difference, stepsA, stepsB))
}

/// A JPEG shrunk to 64x64, red, green, blue, unused.
private struct SmallCopy {
    let width: Int, height: Int
    let pixels: [UInt8]

    init?(_ jpeg: Data) {
        guard let image = UIImage(data: jpeg)?.cgImage else { return nil }
        width = image.width
        height = image.height
        var small = [UInt8](repeating: 0, count: 64 * 64 * 4)
        let drawn = small.withUnsafeMutableBytes { memory -> Bool in
            guard let page = CGContext(data: memory.baseAddress, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            page.interpolationQuality = .medium
            page.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            return true
        }
        guard drawn else { return nil }
        pixels = small
    }
}

/// Sum of a JPEG's brightness rounding steps (bigger = coarser). nil if the header lacks what the PC's decoder needs.
private func roundingSteps(_ jpeg: Data) -> Int? {
    let b = [UInt8](jpeg.prefix(16384))
    var i = 2
    var sum: Int?
    var codeTables = false
    while i + 4 <= b.count, b[i] == 0xFF {
        let marker = b[i + 1]
        let length = Int(b[i + 2]) * 256 + Int(b[i + 3])
        if marker == 0xDA { return codeTables ? sum : nil }                 // the picture data starts here
        if marker == 0xC4 { codeTables = true }
        if marker == 0xDB, i + 69 <= b.count, b[i + 4] == 0 {               // table 0 = brightness, 64 steps
            var total = 0
            for k in (i + 5)..<(i + 69) { total += Int(b[k]) }
            sum = total
        }
        i += 2 + length
    }
    return nil
}

// =============================================================================
//  TimingLog: where a picture's time goes on the phone, by the phone's own clock. Optional.
//
//  Off (the default): no object of this class exists and nothing below runs.
//  On ("Timing log" in iOS Settings > this app): the app's status line shows the last second's medians, and a
//  record follows each JPEG's end marker, inside the 4-byte length. The PC app ignores it; the lab's recording
//  build saves it (reader: phone_timing_log.py). The picture itself stays the same.
//
//  Everything here runs on camQueue. A record is one or two blocks, little-endian. Block header:
//    "STLG", UInt8 version (1), UInt8 kind, UInt16 length of the whole block.
//  Kind 1 = frame (128 bytes, every frame; layout in frameBlock).
//  Kind 2 = state (UTF-8 text, key=value lines, about once a second; made after a send, sent with the
//  next frame, so it never delays the frame it was read on).
//  Times are seconds on the phone's host clock (Double). No names or device identifiers are logged.
// =============================================================================
private struct PictureTimes {
    var raw = 0.0           // capture time on the camera's clock
    var host = Double.nan   // the same on the host clock, which all the others use
    var entry = 0.0         // our code gets the picture
    var drawn = 0.0         // ready for the JPEG encoder
    var encoded = 0.0       // JPEG done
    var waited = false      // the previous send wasn't accepted yet
    var path: UInt32 = 0    // 0 = as before, else FastJPEG.number
}

private final class TimingLog {
    private static var runs: UInt32 = 0
    private let run: UInt32                         // camera starts since the app was opened
    private(set) var sent: UInt32 = 0               // frames handed to the network
    private var captured: UInt32 = 0                // frames iOS delivered
    var skipped: UInt32 = 0                         // replaced by a newer one while waiting for the network
    private var dropLate: UInt32 = 0                // dropped by iOS: our callback was still busy
    private var dropBuffers: UInt32 = 0             // dropped by iOS: out of buffers
    private var dropOther: UInt32 = 0               // dropped by iOS: discontinuity or unknown
    private var acceptedAt = 0.0                    // when an earlier send was accepted, and which one it was
    private var acceptedFrame: UInt32 = 0
    private var madeAt = 0.0                        // when the last record was made
    private var stateAt = -1.0
    var state: Data?                                // waiting to go out with the next frame
    var current = PictureTimes()                    // the picture being worked on

    // the last second, for the status line
    private var inIOS: [Double] = [], drawing: [Double] = [], encoding: [Double] = []
    private var waits: [Double] = [], accepting: [Double] = [], totals: [Double] = []
    private var bytes = 0

    init() {
        TimingLog.runs += 1
        run = TimingLog.runs
    }

    static func now() -> Double { return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) }

    /// First thing in the camera callback.
    func arrived(_ sampleBuffer: CMSampleBuffer, session: AVCaptureSession) {
        current = PictureTimes()
        current.entry = TimingLog.now()
        captured += 1
        // Capture time: on the session's clock, then converted to the host clock used for all other times.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var clock: CMClock?
        if #available(iOS 15.4, *) { clock = session.synchronizationClock } else { clock = session.masterClock }
        current.raw = CMTimeGetSeconds(pts)
        if let clock = clock { current.host = CMTimeGetSeconds(clock.convertTime(pts, to: CMClockGetHostTimeClock())) }
    }

    func dropped(_ sampleBuffer: CMSampleBuffer) {
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        if reason == kCMSampleBufferDroppedFrameReason_FrameWasLate as String { dropLate += 1 }
        else if reason == kCMSampleBufferDroppedFrameReason_OutOfBuffers as String { dropBuffers += 1 }
        else { dropOther += 1 }
    }

    /// The record that travels behind this JPEG. Call it right before the send.
    func record(_ t: PictureTimes, jpegBytes: Int, device: AVCaptureDevice?) -> Data {
        sent += 1
        madeAt = TimingLog.now()
        inIOS.append(t.entry - t.host); drawing.append(t.drawn - t.entry); encoding.append(t.encoded - t.drawn)
        waits.append(madeAt - t.encoded); totals.append(madeAt - t.host); bytes += jpegBytes
        var d = frameBlock(t, made: madeAt, jpegBytes: jpegBytes, device: device)
        if let state = state { d.append(state); self.state = nil }
        return d
    }

    func accepted(_ frame: UInt32) {
        acceptedAt = TimingLog.now()
        acceptedFrame = frame
        if frame == sent { accepting.append(acceptedAt - madeAt) }
    }

    /// True once a second: time for a new state block.
    func stateDue() -> Bool {
        let t = TimingLog.now()
        if t - stateAt < 1.0 { return false }
        stateAt = t
        return true
    }

    /// The last second for the phone's own screen (medians, ms), or nil if nothing was sent.
    func summary(fps: Int, device: AVCaptureDevice?, path: String) -> String? {
        guard !totals.isEmpty else { return nil }
        func ms(_ v: [Double]) -> String {
            return v.isEmpty ? "-" : String(format: "%.1f", v.sorted()[v.count / 2] * 1000)
        }
        let exposure = device.map { String(format: "%.1f ms, ISO %.0f", CMTimeGetSeconds($0.exposureDuration) * 1000, $0.iso) } ?? "-"
        let kB = bytes / totals.count / 1000
        let lost = dropLate + dropBuffers + dropOther
        var lines: [String] = []
        lines.append("TIMING: capture to network \(ms(totals)) ms")
        lines.append("= iOS \(ms(inIOS)) + picture \(ms(drawing)) + JPEG \(ms(encoding)) + wait \(ms(waits))")
        lines.append("accepted after \(ms(accepting)) ms, \(kB) kB")
        lines.append("exposure \(exposure)")
        lines.append("\(fps)/s, sent \(totals.count), heat \(ProcessInfo.processInfo.thermalState.rawValue)")
        lines.append("lost since start: iOS \(lost), network \(skipped)")
        lines.append("path: \(path)")
        inIOS.removeAll(); drawing.removeAll(); encoding.removeAll()
        waits.removeAll(); accepting.removeAll(); totals.removeAll(); bytes = 0
        return lines.joined(separator: "\n")
    }

    private static func block(kind: UInt8, body: Data) -> Data {
        var d = Data("STLG".utf8)
        d.append(1)
        d.append(kind)
        d.addLE(UInt16(8 + body.count))
        d.append(body)
        return d
    }

    // Offsets include the 8-byte block header.
    private func frameBlock(_ t: PictureTimes, made: Double, jpegBytes: Int, device: AVCaptureDevice?) -> Data {
        let exposure: Double = device.map { CMTimeGetSeconds($0.exposureDuration) } ?? -1
        let iso: Float = device?.iso ?? -1
        let offset: Float = device?.exposureTargetOffset ?? 0
        var b = Data(capacity: 120)
        b.addLE(run)                                                          //   8
        b.addLE(sent)                                                         //  12
        b.addLE(captured)                                                     //  16
        b.addLE(skipped)                                                      //  20
        b.addLE(dropLate)                                                     //  24
        b.addLE(dropBuffers)                                                  //  28
        b.addLE(dropOther)                                                    //  32
        b.addLE(acceptedFrame)                                                //  36
        b.addLE(t.raw.bitPattern)                                             //  40 capture time, session clock
        b.addLE(t.host.bitPattern)                                            //  48 the same on the host clock (NaN = unknown)
        b.addLE(t.entry.bitPattern)                                           //  56 callback entered
        b.addLE(t.drawn.bitPattern)                                           //  64 picture ready for the encoder
        b.addLE(t.drawn.bitPattern)                                           //  72 (was: preview done; it no longer comes first)
        b.addLE(t.encoded.bitPattern)                                         //  80 JPEG done
        b.addLE(acceptedAt.bitPattern)                                        //  88 send of acceptedFrame accepted
        b.addLE(exposure.bitPattern)                                          //  96 exposure in use, s
        b.addLE(iso.bitPattern)                                               // 104
        b.addLE(offset.bitPattern)                                            // 108
        b.addLE(UInt32(jpegBytes))                                            // 112
        b.addLE(UInt32(t.waited ? 2 : 0) | t.path << 4)                       // 116 bit 1 = waited, bits 4-5 = path
        b.addLE(made.bitPattern)                                              // 120 record made, just before the send
        return TimingLog.block(kind: 1, body: b)
    }

    func stateBlock(device: AVCaptureDevice, connection: AVCaptureConnection, output: AVCaptureVideoDataOutput,
                    sampleBuffer: CMSampleBuffer, quality: CGFloat, usb: Bool, previewOn: Bool, path: String) -> Data {
        var u = utsname()
        uname(&u)
        let model = withUnsafeBytes(of: &u.machine) { raw -> String in
            return String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let f = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let exif = CMGetAttachment(sampleBuffer, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? [String: Any]
        let exifExposure = exif?[kCGImagePropertyExifExposureTime as String] as? Double
        let formats = output.availableVideoPixelFormatTypes.map { String($0, radix: 16) }.joined(separator: ",")
        let rates = f.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
        var t: [String] = []
        t.append("run=\(run)")
        t.append("model=\(model)")
        t.append("os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        t.append("heat=\(ProcessInfo.processInfo.thermalState.rawValue)")
        t.append("pressure=\(device.systemPressureState.level.rawValue)")
        t.append("pressure_factors=\(device.systemPressureState.factors.rawValue)")
        t.append("exposure_s=\(CMTimeGetSeconds(device.exposureDuration))")
        t.append("exposure_mode=\(device.exposureMode.rawValue)")
        t.append("exif_exposure_s=\(exifExposure ?? -1)")
        t.append("hdr_on=\(device.isVideoHDREnabled)")
        t.append("hdr_auto=\(device.automaticallyAdjustsVideoHDREnabled)")
        t.append("hdr_supported=\(f.isVideoHDRSupported)")
        t.append("color_space=\(device.activeColorSpace.rawValue)")
        t.append("size=\(dims.width)x\(dims.height)")
        t.append("format=\(String(CMFormatDescriptionGetMediaSubType(f.formatDescription), radix: 16))")
        t.append("fov=\(f.videoFieldOfView)")
        t.append("binned=\(f.isVideoBinned)")
        t.append("rates=\(rates)")
        t.append("frame_min_s=\(CMTimeGetSeconds(device.activeVideoMinFrameDuration))")
        t.append("frame_max_s=\(CMTimeGetSeconds(device.activeVideoMaxFrameDuration))")
        t.append("zoom=\(device.videoZoomFactor)")
        t.append("lens=\(device.lensPosition)")
        t.append("back=\(device.position == .back)")
        t.append("orientation=\(connection.videoOrientation.rawValue)")
        t.append("stabilization=\(connection.activeVideoStabilizationMode.rawValue)")
        t.append("output_formats=\(formats)")
        t.append("quality=\(quality)")
        t.append("usb=\(usb)")
        t.append("preview=\(previewOn)")
        t.append("path=\(path)")
        t.append("exposure_max_s=\(CMTimeGetSeconds(device.activeMaxExposureDuration))")
        t.append("wifi_priority=\(UserDefaults.standard.bool(forKey: "wifi_priority"))")
        return TimingLog.block(kind: 2, body: Data(t.joined(separator: "\n").utf8))
    }
}

private extension Data {
    mutating func addLE<T: FixedWidthInteger>(_ value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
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