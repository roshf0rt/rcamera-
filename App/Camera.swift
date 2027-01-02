import SwiftUI
import AVFoundation
import LumaCore

struct RollItem: Identifiable, Hashable {
    let url: URL
    var id: String {url.lastPathComponent}
    var sidecar: URL {url.appendingPathExtension("json")}
    static var folder: URL {FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]}
    static func store(_ data: Data, ext: String) throws -> RollItem {
        let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to:url,options:.atomic)
        return RollItem(url:url)
    }
    static func list() -> [RollItem] {
        let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.creationDateKey])) ?? []
        func created(_ url: URL) -> Date {
            let attributes = try? url.resourceValues(forKeys:[.creationDateKey])
            return attributes?.creationDate ?? Date.distantPast
        }
        return files.filter { $0.pathExtension != "json" && !$0.hasDirectoryPath && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { created($0) > created($1) }
            .map { RollItem(url:$0) }
    }
}

final class Camera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label:"camera",qos:.userInitiated)
    private let frames = DispatchQueue(label:"frames",qos:.userInteractive)
    private let lock = NSLock()
    private let output = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private var device: AVCaptureDevice?
    private var stamp = 0.0, period = 0.0
    private var lastMeter = 0.0
    @Published var clipping = false
    @Published var speeds = Exposure.sync
    func meteredManual() -> (Int,Double)? {
        guard let device else {return nil}
        return Exposure.match(seconds:device.exposureDuration.seconds,iso:Double(device.iso),range:rangeISO,speeds:speeds)
    }
    private var generation = 0
    private var settled = false
    @Published var ready = false
    @Published var canRaw = false
    @Published var busy = false
    @Published private(set) var listening = false
    @Published private(set) var pulseCountdown = 0
    private var pulseID: UUID?
    private lazy var optical = OpticalCapture(queue:frames)
    @Published var errorText: String?
    @Published var image: RollItem?
    @Published var rangeISO: ClosedRange<Double> = 32...800
    func start(manual: Bool, iso: Double, speed: Int, ev: Double) {
        AVCaptureDevice.requestAccess(for:.video) { granted in
            guard granted else {return self.fail("Откройте доступ к камере в настройках iOS")}
            self.queue.async {
                do {
                    if self.device == nil {try self.setup()}
                    if !self.session.isRunning {self.session.startRunning()}
                    if let format = self.device?.activeFormat {
                        let available = Exposure.ambient.filter {
                            let t = CMTime(value:1,timescale:Int32($0))
                            return t >= format.minExposureDuration && t <= format.maxExposureDuration
                        }
                        DispatchQueue.main.async {self.speeds = available}
                    }
                    self.configure(manual,iso,speed,ev)
                } catch {self.fail(error.localizedDescription)}
            }
        }
    }
    private func setup() throws {
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.back) else {throw CocoaError(.featureUnsupported)}
        let input = try AVCaptureDeviceInput(device:d)
        session.beginConfiguration()
        defer {session.commitConfiguration()}
        session.sessionPreset = .photo
        guard session.canAddInput(input) else {throw CocoaError(.featureUnsupported)}
        session.addInput(input)
        guard session.canAddOutput(output) else {session.removeInput(input); throw CocoaError(.featureUnsupported)}
        session.addOutput(output)
        if output.isZeroShutterLagSupported {output.isZeroShutterLagEnabled = false}
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = true
        video.setSampleBufferDelegate(self,queue:frames)
        if session.canAddOutput(video) {session.addOutput(video)}
        if let c = output.connection(with:.video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        device = d
        let minISO = Double(d.activeFormat.minISO), maxISO = Double(d.activeFormat.maxISO)
        DispatchQueue.main.async {self.rangeISO = minISO...maxISO}
    }
    private var rawType: OSType? {output.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }}
    func stop() {
        cancelPulse()
        ready = false
        queue.async {
            self.generation += 1
            self.settled = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }
    func configure(_ manual: Bool, _ iso: Double, _ speed: Int, _ ev: Double) {
        DispatchQueue.main.async {self.ready = false}
        queue.async {
            guard let d = self.device, self.session.isRunning else {return}
            self.generation += 1
            let id = self.generation
            self.settled = false
            do {
                try d.lockForConfiguration()
                defer {d.unlockForConfiguration()}
                let applied: (CMTime) -> Void = { _ in
                    self.queue.async {
                        guard id == self.generation else {return}
                        self.settled = true
                        let raw = self.rawType != nil
                        DispatchQueue.main.async {self.canRaw = raw; self.ready = true}
                    }
                }
                if manual {
                    let duration = CMTime(value:1,timescale:Int32(speed))
                    guard d.isExposureModeSupported(.custom), duration >= d.activeFormat.minExposureDuration, duration <= d.activeFormat.maxExposureDuration else {throw CocoaError(.featureUnsupported)}
                    d.setExposureModeCustom(duration:duration,iso:min(max(Float(iso),d.activeFormat.minISO),d.activeFormat.maxISO),completionHandler:applied)
                } else {
                    if d.isExposureModeSupported(.continuousAutoExposure) {d.exposureMode = .continuousAutoExposure}
                    d.setExposureTargetBias(min(max(Float(ev),d.minExposureTargetBias),d.maxExposureTargetBias),completionHandler:applied)
                }
            } catch {self.fail(error.localizedDescription)}
        }
    }
    func focus(_ point: CGPoint, manual: Bool) {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else {return}
            defer {d.unlockForConfiguration()}
            if d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusPointOfInterest = point; d.focusMode = .continuousAutoFocus
            }
            if !manual && d.isExposurePointOfInterestSupported {d.exposurePointOfInterest = point}
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let t = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        optical.accept(buffer,time:t)
        if t-lastMeter > 0.33, let px = CMSampleBufferGetImageBuffer(buffer) {
            lastMeter = t
            let warning = Self.isClipping(px)
            DispatchQueue.main.async {
                if warning != self.clipping {self.clipping = warning}
            }
        }
        lock.lock(); defer {lock.unlock()}
        let dt = t-stamp
        if (0.012...0.075).contains(dt) {
            period = abs(dt-period)<0.002 ? 0.8*period+0.2*dt : dt
        } else {period = 0}
        stamp = t
    }
    // Sparse luma sampling for a warning, independent of the exposure controls.
    private static func isClipping(_ px: CVPixelBuffer) -> Bool {
        let type = CVPixelBufferGetPixelFormatType(px)
        let threshold: UInt8
        switch type {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: threshold = 233
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: threshold = 252
        default: return false
        }
        guard CVPixelBufferLockBaseAddress(px,.readOnly) == kCVReturnSuccess else {return false}
        defer {CVPixelBufferUnlockBaseAddress(px,.readOnly)}
        guard let base = CVPixelBufferGetBaseAddressOfPlane(px,0) else {return false}
        let width = CVPixelBufferGetWidthOfPlane(px,0), height = CVPixelBufferGetHeightOfPlane(px,0)
        let bytes = base.assumingMemoryBound(to:UInt8.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(px,0)
        var clipped = 0, count = 0
        for y in stride(from:0,to:height,by:max(1,height/32)) {
            for x in stride(from:0,to:width,by:max(1,width/40)) {
                if bytes[y*row+x] >= threshold {clipped += 1}
                count += 1
            }
        }
        return count > 0 && clipped*10 > count
    }
    func phase(_ offset: Int, _ speed: Int) -> Phase? {
        lock.lock(); defer {lock.unlock()}
        return Phase(now:host(),pts:stamp,period:period,offsetMS:offset,denominator:speed)
    }
    func shoot(flash: Flash?, stops: Int, offset: Int, speed: Int, raw: Bool, remote: Bool = false) {
        guard ready, !busy, !listening else {return}
        busy = true
        queue.async {
            guard self.session.isRunning, self.settled else {return self.fail("Камера ещё настраивается")}
            if flash != nil {
                guard let device = self.device, device.exposureMode == .custom,
                      abs(device.exposureDuration.seconds * Double(speed) - 1) < 0.06,
                      !self.output.isZeroShutterLagEnabled else {
                    return self.fail("Не удалось подтвердить выдержку. Установите 1/30 с и повторите.")
                }
            }
            let id = self.generation
            let settings: AVCapturePhotoSettings
            if raw {
                guard let type = self.rawType else {return self.fail("RAW недоступен")}
                settings = AVCapturePhotoSettings(rawPixelFormatType:type)
                settings.photoQualityPrioritization = .speed
            } else {
                settings = AVCapturePhotoSettings(format:[AVVideoCodecKey:AVVideoCodecType.jpeg])
                settings.photoQualityPrioritization = (flash == nil && !remote) ? .balanced : .speed
            }
            settings.flashMode = .off
            let run: (Double?) -> Void = { time in
                if flash != nil && time == nil {DispatchQueue.main.async {self.busy = false}; return}
                self.queue.asyncAfter(deadline:.now()+max(0,(time ?? 0)-host())) {
                    guard id == self.generation, self.session.isRunning else {return self.fail("Съёмка прервана")}
                    if let time, host()-time > 0.008 {return self.fail("Камера опоздала к импульсу")}
                    self.output.capturePhoto(with:settings,delegate:self)
                }
            }
            if let flash {
                DispatchQueue.main.async {
                    guard self.phase(offset,speed) != nil else {return self.fail("Нет стабильного видеопотока")}
                    flash.log("Camera 1/\(speed), offset \(offset)ms, RAW \(raw)")
                    flash.fire(stops,plan:{self.phase(offset,speed)},completion:run)
                }
            } else { run(nil) }
        }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil else {return fail(error!.localizedDescription)}
        queue.async {
            do {
                guard let data = photo.fileDataRepresentation() else {throw CocoaError(.fileReadCorruptFile)}
                let item = try RollItem.store(data,ext:photo.isRawPhoto ? "dng" : "jpg")
                DispatchQueue.main.async { self.image = item; self.busy = false }
            } catch {self.fail(error.localizedDescription)}
        }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {fail(error.localizedDescription)}
    }
    private func fail(_ message: String) {DispatchQueue.main.async {self.errorText = message; self.busy = false}}
}

final class FinderView: UIView {
    override class var layerClass: AnyClass {AVCaptureVideoPreviewLayer.self}
    var preview: AVCaptureVideoPreviewLayer {layer as! AVCaptureVideoPreviewLayer}
    var tap: ((CGPoint)->Void)?
    @objc func focus(_ g: UITapGestureRecognizer) {
        tap?(preview.captureDevicePointConverted(fromLayerPoint:g.location(in:self)))
        let marker = UIView(frame:CGRect(x:0,y:0,width:62,height:62))
        marker.center = g.location(in:self)
        marker.layer.borderColor = UIColor.systemYellow.cgColor; marker.layer.borderWidth = 1.5
        marker.layer.cornerRadius = 12; marker.isUserInteractionEnabled = false
        addSubview(marker)
        UIView.animate(withDuration:0.6,delay:0.25,options:[]) {marker.alpha = 0} completion: {_ in marker.removeFromSuperview()}
    }
}
struct Finder: UIViewRepresentable {
    let camera: Camera
    let manual: Bool
    func makeUIView(context:Context) -> FinderView {
        let view = FinderView()
        view.preview.session = camera.session
        view.preview.videoGravity = .resizeAspectFill
        view.clipsToBounds = true
        view.addGestureRecognizer(UITapGestureRecognizer(target:view,action:#selector(FinderView.focus(_:))))
        return view
    }
    func updateUIView(_ view:FinderView,context:Context) {view.tap = {camera.focus($0,manual:manual)}}
}

extension Camera {
    // All UI and request ownership is on main. Only 'frames' touches the detector.
    func listenForPulse(trace: @escaping (String)->Void) {
        guard !busy, !listening else {return}
        let id = UUID()
        pulseID = id
        listening = true
        trace("Optical wait · JPEG")
        queue.async {
            guard self.session.isRunning, self.video.connection(with:.video) != nil else {
                DispatchQueue.main.async {self.noStream(id,trace)}
                return
            }
            self.previewSize(false)
            self.frames.async {
                self.optical.start(onReady:{ width,height in
                    DispatchQueue.main.async {
                        guard self.pulseID == id else {return}
                        trace("Optical ready · \(width)x\(height)")
                        self.pulseCountdown = 15
                        self.tickPulse(id)
                    }
                },finish:{ pixel,rise in
                    DispatchQueue.main.async {
                        guard self.pulseID == id else {return}
                        self.cancelPulse()
                        trace("Optical \(pixel == nil ? "timeout" : "frame") · max rise \(Int(rise))")
                        guard let pixel else {
                            self.errorText = "За 15 секунд камера не заметила импульс. Поднесите A2 ближе к объекту и повторите в менее ярком свете."
                            return
                        }
                        self.busy = true
                        self.queue.async {
                            do {
                                let item = try OpticalCapture.store(pixel)
                                DispatchQueue.main.async {
                                    trace("Optical JPEG saved")
                                    self.image = item
                                    self.busy = false
                                }
                            } catch {self.fail(error.localizedDescription)}
                        }
                    }
                })
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { self.noStream(id,trace) }
    }
    private func noStream(_ id: UUID, _ trace: (String)->Void) {
        guard pulseID == id, pulseCountdown == 0 else {return}
        cancelPulse()
        trace("Optical stream unavailable")
        errorText = "Камера не передала кадры для обнаружения импульса."
    }
    private func tickPulse(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline:.now()+1) {
            guard self.pulseID == id else {return}
            if self.pulseCountdown > 1 {
                self.pulseCountdown -= 1
                self.tickPulse(id)
            } else {
                self.frames.async {self.optical.complete()}
            }
        }
    }
    func cancelPulse() {
        guard listening else {return}
        pulseID = nil
        listening = false
        pulseCountdown = 0
        queue.async {
            self.frames.async {self.optical.stop()}
            self.previewSize(true)
        }
    }
    private func previewSize(_ small: Bool) {
        guard video.deliversPreviewSizedOutputBuffers != small else {return}
        session.beginConfiguration()
        video.deliversPreviewSizedOutputBuffers = small
        session.commitConfiguration()
    }
}
