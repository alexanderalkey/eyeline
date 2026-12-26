import AVKit
import SwiftUI

@main struct EyelineApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

/// Draws the script as live video frames, which iOS can float over other apps.
/// The layer's timebase is the only clock: pause, rewind and scrolling all read it.
final class Prompter: NSObject, ObservableObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static let width = 960, height = 540, lead = 10.0 // lead: seconds to open Camera and press record

    @Published var floating = false
    @Published var message = ""
    let layer = AVSampleBufferDisplayLayer()

    private let clock = try! CMTimebase(sourceClock: .hostTimeClock)
    private var pip: AVPictureInPictureController?
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var lines: [String] = []
    private var font = UIFont.systemFont(ofSize: 70, weight: .semibold)
    private var lineHeight = 91.0, total = 1.0, speed = 0.0
    private var lastTick = 0.0, longestGap = 0.0, floatedAt = 0.0
    private var interrupted = false

    override init() {
        super.init()
        layer.videoGravity = .resizeAspect
        layer.controlTimebase = clock
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Self.width, kCVPixelBufferHeightKey: Self.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ] as CFDictionary, &pool)
        do {
            // Mixing lets Camera take the microphone without shutting this window down.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { message = "Sound setup failed: \(error.localizedDescription)" }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in self?.interrupted = true }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { message = "This device can't float windows."; return }
        let pip = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        pip.delegate = self
        self.pip = pip
    }

    func load(script: String, wpm: Double, textSize: Double) {
        font = .systemFont(ofSize: textSize * 2.2, weight: .semibold)
        lineHeight = textSize * 2.2 * 1.3
        lines = []
        for paragraph in script.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines) {
            var line = ""
            for word in paragraph.split(separator: " ") {
                let next = line.isEmpty ? String(word) : line + " " + word
                if !line.isEmpty, (next as NSString).size(withAttributes: [.font: font]).width > CGFloat(Self.width - 60) {
                    lines.append(line); line = String(word)
                } else { line = next }
            }
            lines.append(line)
        }
        let words = script.split(whereSeparator: \.isWhitespace).count
        let reading = max(1, Double(words) / wpm * 60)
        speed = Double(lines.count) * lineHeight / reading
        total = Self.lead + reading + 3
        seek(0); draw(); pip?.invalidatePlaybackState()
    }

    func startFloating() {
        message = ""
        guard let pip, pip.isPictureInPicturePossible else { message = "The window isn't ready yet. Wait a second and try again."; return }
        seek(0); play(true); pip.startPictureInPicture()
    }
    func stopFloating() { pip?.stopPictureInPicture() }

    func play(_ on: Bool) {
        try? clock.setRate(on ? 1 : 0)
        timer?.cancel(); timer = nil
        lastTick = CACurrentMediaTime()
        if on {
            // A display link stops in the background, a dispatch timer does not.
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now(), repeating: 1.0 / 30)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume(); timer = t
        }
        pip?.invalidatePlaybackState()
    }

    private func seek(_ seconds: Double) {
        try? clock.setTime(CMTime(seconds: min(max(0, seconds), total), preferredTimescale: 600))
    }

    private func tick() {
        let now = CACurrentMediaTime()
        longestGap = max(longestGap, now - lastTick); lastTick = now
        draw()
        if clock.time.seconds >= total { play(false) }
    }

    private func draw() {
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        let w = CGFloat(Self.width), h = CGFloat(Self.height), t = clock.time.seconds
        CVPixelBufferLockBaseAddress(buffer, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Self.width, height: Self.height, bitsPerComponent: 8,
                               bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.translateBy(x: 0, y: h); ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            UIColor.black.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let offset = min(max(0, t - Self.lead) * speed, Double(max(0, lines.count - 1)) * lineHeight)
            var i = Int(offset / lineHeight)
            while i < lines.count, Double(i) * lineHeight - offset < Double(h) {
                centered(lines[i], font, .white, y: 12 + Double(i) * lineHeight - offset)
                i += 1
            }
            if t < Self.lead {
                UIColor(red: 1, green: 0.77, blue: 0.24, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: h - 92, width: w, height: 92))
                centered("Starts in \(Int((Self.lead - t).rounded(.up)))", .systemFont(ofSize: 52, weight: .semibold), .black, y: Double(h) - 78)
            }
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        guard let format = try? CMVideoFormatDescription(imageBuffer: buffer),
              let sample = try? CMSampleBuffer(imageBuffer: buffer, formatDescription: format,
                                               sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: clock.time, decodeTimeStamp: .invalid))
        else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        layer.enqueue(sample)
    }

    private func centered(_ text: String, _ font: UIFont, _ color: UIColor, y: Double) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let width = (text as NSString).size(withAttributes: attributes).width
        (text as NSString).draw(at: CGPoint(x: (CGFloat(Self.width) - width) / 2, y: CGFloat(y)), withAttributes: attributes)
    }

    // MARK: floating window buttons
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing, clock.time.seconds >= total { seek(0) }
        play(playing)
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: total, preferredTimescale: 600))
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { clock.rate == 0 }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) {
        seek(clock.time.seconds + interval.seconds); draw(); c.invalidatePlaybackState(); completion()
    }

    // MARK: floating window state
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        floating = true; floatedAt = CACurrentMediaTime(); longestGap = 0; interrupted = false
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        play(false); floating = false
        message = String(format: "Floated for %.0f seconds. Longest freeze: %.1f seconds.", CACurrentMediaTime() - floatedAt, longestGap)
            + (interrupted ? " Another app interrupted it." : "")
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        play(false); message = "The window didn't float: \(error.localizedDescription)"
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) { done(true) }
}

struct Preview: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
    func makeUIView(context: Context) -> Host { let v = Host(); v.layer.addSublayer(layer); return v }
    func updateUIView(_ view: Host, context: Context) {}
}

struct ContentView: View {
    @StateObject private var prompter = Prompter()
    @AppStorage("script") private var script = "Paste your script here. Then tap Start floating, open Camera, and press record. The words begin to move after the countdown."
    @AppStorage("wpm") private var wpm = 140.0
    @AppStorage("textSize") private var textSize = 32.0
    @FocusState private var typing: Bool

    private func reload() { prompter.load(script: script, wpm: wpm, textSize: textSize) }

    var body: some View {
        VStack(spacing: 14) {
            Preview(layer: prompter.layer).aspectRatio(16 / 9, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 14))
                .accessibilityLabel("Script preview")
            TextEditor(text: $script).focused($typing).font(.body).accessibilityLabel("Your script")
                .scrollContentBackground(.hidden).padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
            LabeledContent("Speed") { Slider(value: $wpm, in: 60...240, step: 5).accessibilityLabel("Speed") }
            LabeledContent("Text size") { Slider(value: $textSize, in: 20...60, step: 1).accessibilityLabel("Text size") }
            if !prompter.message.isEmpty { Text(prompter.message).font(.callout).frame(maxWidth: .infinity, alignment: .leading) }
            Button { typing = false; prompter.floating ? prompter.stopFloating() : prompter.startFloating() } label: {
                Text(prompter.floating ? "Stop floating" : "Start floating").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent).tint(Color(red: 1, green: 0.77, blue: 0.24))
            .disabled(script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .preferredColorScheme(.dark)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { typing = false } } }
        .onAppear {
            reload()
            if CommandLine.arguments.contains("--play") { prompter.play(true) } // used by the build check
        }
        .onChange(of: script) { reload() }
        .onChange(of: wpm) { reload() }
        .onChange(of: textSize) { reload() }
    }
}
