// VanguardClip: keeps a rolling buffer of the glasses camera; saves the last 60 s to Photos.
// Replace the App file in a new SwiftUI project with this one.
import SwiftUI
import AVFoundation
import Photos
import MWDATCore
import MWDATCamera

// MARK: - Rolling buffer (10 s files on disk, oldest deleted)
final class RollingRecorder: @unchecked Sendable {
    private let q = DispatchQueue(label: "recorder")
    private let segmentLength = 10.0, keep = 60.0
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var start = 0.0
    private var segments: [URL] = []
    private let pending = DispatchGroup()

    func append(_ pixels: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        q.async {
            if self.writer == nil || now - self.start >= self.segmentLength {
                self.closeSegment()
                self.openSegment(pixels, at: now)
            }
            guard let input = self.input, input.isReadyForMoreMediaData else { return }
            _ = self.adaptor?.append(pixels, withPresentationTime:
                CMTime(seconds: now - self.start, preferredTimescale: 600))
        }
    }

    private func openSegment(_ p: CVPixelBuffer, at time: Double) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp4")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CVPixelBufferGetWidth(p),
            AVVideoHeightKey: CVPixelBufferGetHeight(p)])
        i.expectsMediaDataInRealTime = true
        w.add(i)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i,
                                                       sourcePixelBufferAttributes: nil)
        guard w.startWriting() else { return }
        w.startSession(atSourceTime: .zero)
        writer = w; input = i; start = time
    }

    private func closeSegment() {
        guard let w = writer else { return }
        input?.markAsFinished()
        pending.enter()
        w.finishWriting { self.pending.leave() }
        segments.append(w.outputURL)
        writer = nil; input = nil
        // 60 s of full segments, plus one spare
        while segments.count > Int(keep / segmentLength) + 1 {
            try? FileManager.default.removeItem(at: segments.removeFirst())
        }
    }

    func saveLastMinute() async throws {
        let files: [URL] = await withCheckedContinuation { c in
            q.async {
                self.closeSegment()
                let snapshot = self.segments
                self.pending.notify(queue: self.q) { c.resume(returning: snapshot) }
            }
        }
        let movie = AVMutableComposition()
        guard let track = movie.addMutableTrack(withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { return }
        var cursor = CMTime.zero
        for url in files {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: cursor)
            cursor = cursor + range.duration
        }
        guard cursor > .zero,
              let export = AVAssetExportSession(asset: movie,
                  presetName: AVAssetExportPresetHighestQuality)
        else { throw NSError(domain: "Nothing buffered yet", code: 1) }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("clip-\(UUID().uuidString).mp4")
        let length = min(cursor, CMTime(seconds: keep, preferredTimescale: 600))
        export.outputURL = out
        export.outputFileType = .mp4
        export.timeRange = CMTimeRange(start: cursor - length, duration: length)
        await export.export()
        if let error = export.error { throw error }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: out)
        }
        try? FileManager.default.removeItem(at: out)
    }
}

// MARK: - Glasses connection
@MainActor
final class Glasses: ObservableObject {
    @Published var status = "Not connected"
    let recorder = RollingRecorder()
    private var session: DeviceSession?
    private var camera: Camera?
    private var token: Any?

    func register() async {
        do { try await Wearables.shared.startRegistration() }
        catch { status = "Registration: \(error)" }
    }

    func start() async {
        guard session == nil else { return }
        do {
            let wearables = Wearables.shared
            let selector = AutoDeviceSelector(wearables: wearables)
            status = "Looking for glasses..."
            for await device in selector.activeDeviceStream() where device != nil { break }
            status = "Glasses found"
            var permission = try await wearables.checkPermissionStatus(.camera)
            if permission != .granted {
                permission = try await wearables.requestPermission(.camera)
            }
            guard permission == .granted else { status = "Camera permission denied"; return }

            let s = try wearables.createSession(deviceSelector: selector)
            session = s
            let states = s.stateStream()
            try s.start()
            for await state in states where state == .started { break }

            let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 24)
            guard let cam = try s.addCamera(config: config) else {
                status = "Could not open camera"; return
            }
            camera = cam
            let recorder = self.recorder
            token = cam.stream.videoFramePublisher.listen { frame in
                if let pixels = CMSampleBufferGetImageBuffer(frame.sampleBuffer) {
                    recorder.append(pixels)
                }
            }
            await cam.stream.start()
            UIApplication.shared.isIdleTimerDisabled = true   // keep screen awake
            status = "Buffering"
        } catch {
            status = "Error: \(error)"
            session = nil
        }
    }

    func save() async {
        status = "Saving..."
        do { try await recorder.saveLastMinute(); status = "Saved to Photos" }
        catch { status = "Save failed: \(error.localizedDescription)" }
    }
}

// MARK: - App
@main
struct VanguardClipApp: App {
    @StateObject private var glasses = Glasses()
    init() {
        do { try Wearables.configure() } catch { print("Configure failed: \(error)") }
    }
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 24) {
                Text(glasses.status).multilineTextAlignment(.center)
                Button("1. Connect glasses") { Task { await glasses.register() } }
                Button("2. Start buffer") { Task { await glasses.start() } }
                Button { Task { await glasses.save() } } label: {
                    Text("CLIP LAST 60s").font(.largeTitle.bold())
                        .frame(maxWidth: .infinity, minHeight: 220)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .onOpenURL { url in Task { _ = try? await Wearables.shared.handleUrl(url) } }
        }
    }
}
