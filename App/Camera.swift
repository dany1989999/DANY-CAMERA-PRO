import ImageIO
import SwiftUI
import AVFoundation
import Photos
import CoreImage
import UIKit
import CoreMotion

final class Camera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let movie = AVCaptureMovieFileOutput()
    private let motion = CMMotionManager()
    private var pending: DispatchWorkItem?
    private var steadySince: Date?
    @Published var antiShake = true
    @Published var motionText = "Đang đo rung"
    @Published var stable = false
    @Published var recording = false
    @Published var videoMode = false
    @Published var videoStabilization = "Tự động"
    @Published var skin = 0.0
    private var skinConfig = 0.0
    private var movieURL: URL?
    private var videoAvailable = false
    private var motionAvailable = false
    private var active = false
    private var generation = 0
    private let queue = DispatchQueue(label: "dany.capture")
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var device: AVCaptureDevice?
    private var configured = false
    @Published var status = "Đang mở camera…"
    @Published var busy = false
    @Published var ready = false
    @Published var sharp = 0.45
    @Published var denoise = 0.02
    @Published var tone = "Tự nhiên"
    @Published var scale = 1.0
    @Published var original = true
    @Published var thumbnail: UIImage?
    private var config = (0.45, 0.02, "Tự nhiên", 1.0, true)
    func start() {
        active = true
        generation += 1
        let token = generation
        if motion.isDeviceMotionAvailable && !motion.isDeviceMotionActive {
            motionAvailable = true
            motion.deviceMotionUpdateInterval = 0.05
            motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
                guard let self = self, let m = sample else { return }
                let r = m.rotationRate, a = m.userAcceleration
                let quiet = sqrt(r.x*r.x+r.y*r.y+r.z*r.z) < 0.12 && sqrt(a.x*a.x+a.y*a.y+a.z*a.z) < 0.06
                if quiet { if self.steadySince == nil { self.steadySince = Date() } } else { self.steadySince = nil }
                self.stable = self.steadySince.map { Date().timeIntervalSince($0) >= 0.25 } ?? false
                self.motionText = self.stable ? "Ổn định" : "Đang rung"
            }
        }
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            guard allowed else { self.message("Hãy cấp quyền camera trong Cài đặt"); return }
            DispatchQueue.main.async {
                guard self.active && self.generation == token else { return }
                self.queue.async {
                if !self.configured {
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .photo
                    guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back), let input = try? AVCaptureDeviceInput(device: d), self.session.canAddInput(input), self.session.canAddOutput(self.output) else {
                        self.session.commitConfiguration(); self.message("Không mở được camera"); return
                    }
                    self.session.addInput(input); self.session.addOutput(self.output); self.device = d
                    self.output.maxPhotoQualityPrioritization = .quality
                    if let dims = d.activeFormat.supportedMaxPhotoDimensions.max(by: { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }) { self.output.maxPhotoDimensions = dims }
                    self.session.commitConfiguration(); self.configured = true
                }
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { self.ready = self.session.isRunning; self.status = "Sẵn sàng" }
            }
            }
        }
    }
    func stop() {
        active = false; generation += 1; pending?.cancel(); pending = nil
        motion.stopDeviceMotionUpdates(); steadySince = nil; stable = false; ready = false
        if !recording { busy = false }
        queue.async { if self.movie.isRecording { self.movie.stopRecording() }; if self.session.isRunning { self.session.stopRunning() } }
    }
    func switchMode(_ video: Bool) {
        guard !busy && !recording else { return }
        ready = false
        let preference = videoStabilization
        queue.async {
            self.session.beginConfiguration()
            if video {
                if self.session.canSetSessionPreset(.hd1920x1080) { self.session.sessionPreset = .hd1920x1080 }
                if self.session.outputs.contains(self.output) { self.session.removeOutput(self.output) }
                if !self.session.outputs.contains(self.movie), self.session.canAddOutput(self.movie) { self.session.addOutput(self.movie) }
            } else {
                if self.session.outputs.contains(self.movie) { self.session.removeOutput(self.movie) }
                if self.session.canSetSessionPreset(.photo) { self.session.sessionPreset = .photo }
                if !self.session.outputs.contains(self.output), self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                self.output.maxPhotoQualityPrioritization = .quality
                if let dims = self.device?.activeFormat.supportedMaxPhotoDimensions.max(by: { Int64($0.width)*Int64($0.height) < Int64($1.width)*Int64($1.height) }) { self.output.maxPhotoDimensions = dims }
            }
            self.session.commitConfiguration()
            let ok = video ? self.session.outputs.contains(self.movie) : self.session.outputs.contains(self.output)
            if video { self.configureStabilization(preference) }
            DispatchQueue.main.async { self.ready = ok; self.status = ok ? "Sẵn sàng" : "Không hỗ trợ chế độ này" }
        }
    }
    private func configureStabilization(_ preference: String) {
        guard let c = movie.connection(with: .video) else { return }
        if c.isVideoOrientationSupported { c.videoOrientation = .portrait }
        if c.isVideoStabilizationSupported {
            let desired: AVCaptureVideoStabilizationMode = preference == "Tắt" ? .off : preference == "Mạnh" ? .cinematic : .auto
            c.preferredVideoStabilizationMode = device?.activeFormat.isVideoStabilizationModeSupported(desired) == true ? desired : (preference == "Tắt" ? .off : .auto)
        }
    }
    func record() {
        guard ready else { return }
        if recording { queue.async { if self.movie.isRecording { self.movie.stopRecording() } }; return }
        guard !busy else { return }
        busy = true; status = "Đang chuẩn bị video…"
        let preference = videoStabilization
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            self.queue.async {
                self.session.beginConfiguration()
                if allowed, !self.session.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }), let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), self.session.canAddInput(input) { self.session.addInput(input) }
                self.session.commitConfiguration()
                guard self.session.isRunning, self.movie.connection(with: .video) != nil else { self.finish("Không mở được video"); return }
                self.configureStabilization(preference)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
                self.movie.startRecording(to: url, recordingDelegate: self)
            }
        }
    }
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        let mode = movie.connection(with: .video)?.activeVideoStabilizationMode ?? .off
        DispatchQueue.main.async { self.recording = true; self.status = "Đang quay • chống rung: " + (mode == .off ? "Tắt / không hỗ trợ" : "Bật") }
    }
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async { self.recording = false }
        guard error == nil || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true else { try? FileManager.default.removeItem(at: outputFileURL); finish("Quay thất bại"); return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { access in
            guard access == .authorized || access == .limited else { self.finish("Chưa cấp quyền lưu video"); return }
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL) }) { ok, error in
                if ok { try? FileManager.default.removeItem(at: outputFileURL) }
                self.finish(ok ? "Đã lưu video" : (error?.localizedDescription ?? "Lưu video thất bại"))
            }
        }
    }
    func message(_ text: String) { DispatchQueue.main.async { self.status = text } }
    func snap() {
        guard ready && !busy else { return }
        busy = true; status = "Đang chụp…"
        let c = (sharp, denoise, tone, scale, original)
        let skinValue = skin
        let deadline = Date().addingTimeInterval(2)
        func attempt() {
            guard self.active && self.ready else { self.finish("Đã hủy chụp"); return }
            if self.antiShake && self.motionAvailable && !self.stable && Date() < deadline {
                self.status = "Giữ máy ổn định…"
                let task = DispatchWorkItem { attempt() }; self.pending = task
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: task); return
            }
            self.pending = nil
            self.capture(c, skinValue: skinValue)
        }
        attempt()
    }
    private func capture(_ c: (Double, Double, String, Double, Bool), skinValue: Double) {
        queue.async {
            self.skinConfig = skinValue
            self.config = c
            let s = AVCapturePhotoSettings()
            s.photoQualityPrioritization = .quality
            s.maxPhotoDimensions = self.output.maxPhotoDimensions
            if let connection = self.output.connection(with: .video), connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
            self.output.capturePhoto(with: s, delegate: self)
        }
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else { finish("Chụp thất bại"); return }
        queue.async { autoreleasepool { self.process(data) } }
    }
    private func process(_ data: Data) {
        let (sharp, noise, tone, scale, keep) = config
        guard var img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { finish("Không đọc được ảnh"); return }
        let bounds = img.extent
        if skinConfig > 0 {
            // Global subtle smoothing, not face-aware retouch.
            img = img.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": skinConfig * 0.035, "inputSharpness": 0.35])
        }
        if noise > 0 { img = img.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": noise, "inputSharpness": 0.35]) }
        var saturation = 1.0, contrast = 1.0, brightness = 0.0, warmth = 0.0
        switch tone {
        case "Nude": saturation = 0.78; contrast = 0.94; brightness = 0.025; warmth = 450
        case "Film": saturation = 0.82; contrast = 1.12; warmth = 250
        case "Nâu đất": saturation = 0.65; contrast = 1.08; warmth = 850
        case "Sony": saturation = 1.08; contrast = 1.08
        default: break
        }
        img = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation, kCIInputContrastKey: contrast, kCIInputBrightnessKey: brightness])
        if warmth != 0 { img = img.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500 + warmth, y: 0), "inputTargetNeutral": CIVector(x: 6500, y: 0)]) }
        img = img.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: sharp]).cropped(to: bounds)
        let small = img.transformed(by: CGAffineTransform(scaleX: 0.12, y: 0.12))
        if let cg = context.createCGImage(small, from: small.extent) { DispatchQueue.main.async { self.thumbnail = UIImage(cgImage: cg) } }
        if scale > 1 { img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0]) }
        guard let color = CGColorSpace(name: CGColorSpace.sRGB), let result = context.jpegRepresentation(of: img, colorSpace: color, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.98]) else { finish("Không xuất được ảnh; thử mức pixel thấp hơn"); return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { access in
            guard access == .authorized || access == .limited else { self.finish("Chưa cấp quyền lưu ảnh"); return }
            PHPhotoLibrary.shared().performChanges({
                if keep { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: result, options: nil)
            }) { success, error in self.finish(success ? "Đã lưu ảnh \(Int(img.extent.width.rounded())) × \(Int(img.extent.height.rounded()))" : (error?.localizedDescription ?? "Lưu thất bại")) }
        }
    }
    private func finish(_ text: String) { DispatchQueue.main.async { self.busy = false; self.status = text } }
}
final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewView { let v = PreviewView(); v.preview.session = session; v.preview.videoGravity = .resizeAspect; return v }
    func updateUIView(_ view: PreviewView, context: Context) {}
}
@main struct DANYApp: App { var body: some Scene { WindowGroup { CameraScreen() } } }
struct CameraScreen: View {
    @StateObject private var camera = Camera()
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack(spacing: 10) {
            HStack { Text("DANY CAMERA PRO").font(.headline).tracking(2); Spacer(); Text("V1.1").font(.caption).foregroundColor(.orange) }
            Preview(session: camera.session).overlay(alignment: .bottomLeading) { if let t = camera.thumbnail { Image(uiImage: t).resizable().scaledToFit().frame(width: 60, height: 60).padding(8) } }.frame(minHeight: 160)
            HStack {
                Picker("Chế độ", selection: $camera.videoMode) { Text("Ảnh").tag(false); Text("Video").tag(true) }.pickerStyle(.segmented).disabled(camera.busy).onChange(of: camera.videoMode) { camera.switchMode($0) }
                Text(camera.motionText).font(.caption).foregroundColor(camera.stable ? .green : .orange)
            }
            Text(camera.status).font(.caption).foregroundColor(.orange).lineLimit(2)
            if camera.videoMode {
                Picker("Chống rung video", selection: $camera.videoStabilization) { ForEach(["Tắt", "Tự động", "Mạnh"], id: \.self) { Text($0) } }.pickerStyle(.segmented).disabled(camera.busy)
            } else {
            Toggle("Chờ ổn định trước khi chụp", isOn: $camera.antiShake).disabled(camera.busy)
            HStack {
                Picker("Màu", selection: $camera.tone) { ForEach(["Tự nhiên", "Nude", "Film", "Nâu đất", "Sony"], id: \.self) { Text($0) } }.pickerStyle(.menu)
                Spacer()
                Picker("Pixel", selection: $camera.scale) { Text("Gốc 12 MP").tag(1.0); Text("~24 MP").tag(1.41421356237); Text("~48 MP").tag(2.0) }.pickerStyle(.menu)
            }.disabled(camera.busy)
            HStack { Text("Độ nét").frame(width: 90, alignment: .leading); Slider(value: $camera.sharp, in: 0...1); Text(String(format: "%.0f%%", camera.sharp * 100)).monospacedDigit().frame(width: 48) }.disabled(camera.busy)
            HStack { Text("Khử nhiễu").frame(width: 90, alignment: .leading); Slider(value: $camera.denoise, in: 0...0.08); Text(String(format: "%.0f%%", camera.denoise / 0.08 * 100)).monospacedDigit().frame(width: 48) }.disabled(camera.busy)
            HStack { Text("Mềm ảnh").frame(width: 90, alignment: .leading); Slider(value: $camera.skin, in: 0...1) }.disabled(camera.busy)
            Toggle("Lưu kèm ảnh gốc", isOn: $camera.original).disabled(camera.busy)
            }
            
            Button(action: { if camera.videoMode { camera.record() } else { camera.snap() } }) { ZStack { Circle().stroke(.white, lineWidth: 3).frame(width: 72, height: 72); Circle().fill(camera.recording ? Color.red : (camera.busy ? Color.gray : Color.white)).frame(width: 58, height: 58); if camera.busy && !camera.recording { ProgressView().tint(.black) } } }.accessibilityLabel("Chụp ảnh").disabled(!camera.ready || (camera.busy && !camera.recording))
        }.padding().background(Color.black).preferredColorScheme(.dark).onAppear { camera.start() }.onChange(of: phase) { value in if value == .active { camera.start() } else if value == .background { camera.stop() } }
    }
}
