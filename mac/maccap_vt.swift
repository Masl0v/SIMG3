// maccap_vt.swift — ScreenCaptureKit + VideoToolbox low-latency screen streamer.
//
// Replaces the ImageIO-JPEG path of maccap.swift. Frames are captured with
// ScreenCaptureKit, letterboxed by SCK to the requested size, encoded by the
// Apple Silicon hardware H.264 or H.265 encoder through VTCompressionSession
// (--codec avc|hevc, default avc) and sent to a TCP receiver as an Annex-B
// elementary stream.
//
// BUILD (verified on macOS 27.2, Xcode command line tools):
//   xcrun swiftc -O -o maccap_vt maccap_vt.swift \
//       -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
//       -framework VideoToolbox -framework CoreImage
//
// RUN:
//   ./maccap_vt --test --fps 100 --width 1920 --height 1080 --port 9199 --duration 15
//   ./maccap_vt --fps 100 --port 9100 --bitrate-mbps 20 --keyframe-seconds 3
//
//   --host HOST              TCP destination, default 127.0.0.1
//   --port PORT              TCP destination port, default 9100
//   --fps N                  target frame rate, default 100
//   --width N / --height N   output (and encoder) size, default 1920x1080
//   --bitrate-mbps F         average bitrate target, default 20
//   --codec avc|hevc         encoder codec, default avc (H.264)
//   --keyframe-seconds F     keyframe period, default 3
//   --display N              display index (sorted by display id), default main display
//   --test                   synthesize 1920x1080 NV12 frames instead of screen capture
//   --no-low-latency         do not request VT low-latency rate control
//   --duration F             exit cleanly after F seconds (0 = run until SIGINT)
//
// WIRE FORMAT — this replaces the old JPEG framing ("G3S2" magic + LE length):
//
//   [ 4-byte big-endian unsigned length N ][ N bytes = one access unit ]
//   repeated for every encoded frame.  N counts only the access-unit bytes, not
//   the 4-byte prefix.  Each access unit starts with an AUD NAL
//   (AVC: 00 00 00 01 09 F0, HEVC: 00 00 00 01 46 01); an access unit that is a
//   keyframe also carries the parameter sets from the CMFormatDescription
//   (AVC: SPS/PPS, HEVC: VPS/SPS/PPS) before the IRAP slice.  The stream is
//   Annex-B (4-byte start codes, no AVCC length prefixes), so a receiver can split
//   on start codes; the 4-byte length prefix is only there to make reframing on a
//   byte stream trivial.  The receiver must read exactly N bytes per access unit.
//
//   VideoToolbox does not emit access-unit delimiters, so we prepend an AUD for
//   every access unit.  Keyframes are forced by this program every
//   --keyframe-seconds seconds (kVTEncodeFrameOptionKey_ForceKeyFrame), even when
//   the low-latency rate-control mode asks the encoder for an infinite GOP.
//   A frame counts as a keyframe when VT marks it as a sync sample or when it
//   carries an H.264 IDR slice (nal type 5) / an HEVC IRAP slice (types 16...23).
//
// SCREEN RECORDING PERMISSION: the first real (non --test) run triggers the macOS
// TCC prompt for Screen Recording.  Grant it in System Settings > Privacy &
// Security > Screen Recording (the permission is attached to the process that
// launched the binary).  Frames are not delivered until it is granted; --test does
// not need it.
//
// VIDEO FORMAT: capture is requested as NV12 ('420v', kCVPixelFormatType_420
// YCbCr8BiPlanarVideoRange), which is the hardware encoder's native input, so no
// BGRA->YUV conversion happens on either side.  SCK does the display scaling and,
// with preservesAspectRatio = true, adds black pillarbox/letterbox bars when the
// display aspect ratio differs from --width/--height.
//
// measured on this machine (macOS 27.2, Apple M1 Pro 16 GB, Swift 6.4.2, -O):
//
//   --test --fps 100 --width 1920 --height 1080 --port 9199 --duration 15
//     socket drain:  1482 access units / 15.03 s = 98.60 fps, 14.27 Mbit/s
//     steady state:  97-100.9 fps encoded per second (the first ~1 s is a
//                    startup ramp; the 15 s average including it is 95.9 fps)
//     encoder:       com.apple.videotoolbox.videoencoder.ave.avc (hardware),
//                    High profile, level 5.2, 1920x1080, 6 keyframes / 15 s
//                    (one IDR every ~3 s)
//     latency:       ~26 ms steady (2-frame encoder pipeline), max 71.5 ms at
//                    startup; RSS flat at ~61.5 MB
//                    (latency is measured from the moment the frame is handed to
//                    the encoder - SCK sample-buffer callback or synthetic frame -
//                    to the VT encoded-output callback, not from window-server
//                    display time)
//
//   --fps 100 --width 1920 --height 1080 --port 9199 --duration 15 (screen)
//     display:       main display 1352x878 pt (2704x1756 px, 2x) at 120 Hz;
//                    Screen Recording permission was already granted
//     capture:       SCK delivered 110.9 fps average (native refresh, animated
//                    test window); the rate gate dropped the 240/s total above
//                    the 100 fps target and kept enqueue <= 100 fps
//     socket drain:  1473 access units / 14.94 s = 98.60 fps, 3.45 Mbit/s
//                    (with a moving test window; a static desktop compresses
//                    to ~0.4 Mbit/s and SCK only delivers ~9 fps, and nothing
//                    stale is re-encoded)
//     letterbox:     source aspect 1.540 vs 1.778 -> ~128 px black bars per
//                    side; first frame left/right 32 px luma max = 16 (black)
//     latency:       ~26 ms steady, max 38.9 ms; RSS flat at ~44.4 MB
//
//   SIGINT: clean exit code 0 with the final summary line.
//
// NOTE (important): --low-latency is tried first, but on this machine low-latency
//   rate control selects the SOFTWARE H.264 encoder
//   (com.apple.videotoolbox.videoencoder.h264.rtvc, UsingHardwareAccelerated=no):
//   1080p100 then encodes only ~25-50 fps and VT drops most frames.  The tool
//   detects that the session is not hardware, invalidates it and recreates a
//   hardware session with a normal real-time rate controller (RealTime, no
//   B-frames, forced keyframes).  The default run therefore logs one fallback
//   line; --no-low-latency skips the probe.  The resulting SPS is High profile,
//   level 5.2 (level 5.1/5.2 is required for 1080p100).
//
// Nothing else in the repository is touched by this file.
import Foundation
import CoreGraphics
import CoreText
import CoreMedia
import CoreVideo
import VideoToolbox
import ScreenCaptureKit

// MARK: - logging

private let logLock = NSLock()

func logLine(_ message: String) {
    logLock.lock()
    defer { logLock.unlock() }
    if let data = ("maccap_vt: " + message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func fourCC(_ code: OSStatus) -> String {
    let value = UInt32(bitPattern: code)
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
    ]
    let text = String(bytes: bytes, encoding: .isoLatin1) ?? "?"
    return "\(code) '\(text)'"
}

@inline(__always) func monotonicNs() -> UInt64 {
    return DispatchTime.now().uptimeNanoseconds
}

private func fmt(_ value: Double, _ digits: Int = 1) -> String {
    return String(format: "%.\(digits)f", value)
}

// MARK: - options

/// Wire codec.  AVC/H.264 is the long-tested default; HEVC/H.265 sends the same
/// pictures at a smaller bitrate (or cleaner pictures at the same bitrate) and
/// the goggles' VC8000D has a HEVC decoder component next to the AVC one.
enum VideoCodec: String {
    case avc
    case hevc

    var displayName: String { return self == .avc ? "H.264" : "H.265" }

    var codecType: CMVideoCodecType {
        return self == .avc ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
    }
}

struct Options {
    var host = "127.0.0.1"
    var port: Int32 = 9100
    var fps = 100
    /// Exact pacer rate.  The goggles panel runs at 100.079187 Hz (VOP 0,
    /// /proc/display/timing), and a frame rate that is merely "about 100" beats
    /// against it: 100.000 fps slips one full frame per 12.6 s, which shows up
    /// as a periodic hitch.  --rate takes the fractional value; 0 means --fps.
    var rate = 0.0
    var width = 1920
    var height = 1080
    var bitrateMbps = 20.0
    var codec: VideoCodec = .avc
    /// 30 s, not 3 s: every forced IDR is a 3-10x larger access unit that takes
    /// the decoder longer, and the link is TCP, so there is nothing to recover
    /// from -- a periodic keyframe only buys a periodic hitch.
    var keyframeSeconds = 30.0
    var displayIndex: Int? = nil
    var test = false
    var lowLatency = true
    var duration = 0.0
    var osd = true
    var osdDumpPath: String? = nil
    var pace = true
    var window: String? = nil
    /// --window-crop-top: "" = keep the chrome, "auto" = drop the title bar the
    /// output aspect implies, otherwise points to cut off the top.
    var cropTopSpec = ""
    var listWindows = false
}

func usageText() -> String {
    return """
    usage: maccap_vt [options]

      --host HOST              TCP destination (default 127.0.0.1)
      --port PORT              TCP destination port (default 9100)
      --fps N                  target frame rate (default 100)
      --rate F                 exact pacer rate in Hz, fractional allowed; use the
                               goggles' panel rate 100.079187 for a 1:1 lock.
                               0 (default) means "same as --fps"
      --width N                output width  (default 1920, must be even)
      --height N               output height (default 1080, must be even)
      --bitrate-mbps F         average bitrate in Mbit/s (default 20)
      --codec avc|hevc         video codec (default avc = H.264; hevc = H.265,
                               needs the hevc-capable receiver on the goggles)
      --keyframe-seconds F     keyframe period in seconds (default 30)
      --display N              display index, 0 = first by display id (default: main display)
      --test                   synthesize frames instead of capturing the screen
      --no-low-latency         disable VT low-latency rate control
      --no-pace                hand SCK frames to the encoder immediately instead
                               of re-timing them to a fixed 1/--fps lattice
      --window SUBSTR          capture one window instead of a whole display; the
                               largest window whose owning application name or
                               title contains SUBSTR (case-insensitive) is used
      --window-crop-top SPEC   window mode: cut the title bar off the capture;
                               "auto" removes exactly the rows the output aspect
                               says are chrome, or give points.  With a window
                               whose client area is 1920x1080 px the picture then
                               reaches the encoder 1:1, without bars
      --list-windows           print the windows --window can pick, then exit
      --no-osd                 do not burn the frame-rate badge into the video
      --osd-dump PATH          write the first composited frame as raw NV12 (debug)
      --duration F             stop after F seconds (default 0 = until SIGINT)
      --help                   show this help

    Wire format (protocol 2): [4-byte BE length | 0x80000000][Annex-B access
    unit][8-byte BE capture time, ns], repeated.  The stamp lets the goggles
    time the frame end to end without a shared clock.

    The OSD badge (bottom-right) shows the encoded frame rate and the average
    encoder latency of the last half second.
    maccap_vt --test --osd-dump writes one composited frame: ffmpeg -f rawvideo
    -pix_fmt nv12 -s WxH -i dump.nv12 out.png renders it.
    """
}

func failUsage(_ message: String) -> Never {
    logLine(message)
    exit(2)
}

func parseOptions() -> Options {
    var options = Options()
    var args = Array(CommandLine.arguments.dropFirst())

    func takeValue(_ flag: String) -> String {
        if args.isEmpty { failUsage("option \(flag) requires a value") }
        return args.removeFirst()
    }

    while !args.isEmpty {
        let arg = args.removeFirst()
        switch arg {
        case "--help", "-h":
            FileHandle.standardOutput.write(usageText().data(using: .utf8)!)
            exit(0)
        case "--host":
            options.host = takeValue(arg)
        case "--port":
            guard let value = Int32(takeValue(arg)), value > 0, value <= 65535 else {
                failUsage("invalid --port")
            }
            options.port = value
        case "--fps":
            guard let value = Int(takeValue(arg)), value >= 1, value <= 240 else {
                failUsage("--fps must be 1...240")
            }
            options.fps = value
        case "--rate":
            guard let value = Double(takeValue(arg)), value > 0, value <= 480 else {
                failUsage("--rate must be 0 < rate <= 480")
            }
            options.rate = value
        case "--width":
            guard let value = Int(takeValue(arg)), value >= 16, value <= 7680 else {
                failUsage("--width must be 16...7680")
            }
            options.width = value
        case "--height":
            guard let value = Int(takeValue(arg)), value >= 16, value <= 4320 else {
                failUsage("--height must be 16...4320")
            }
            options.height = value
        case "--bitrate-mbps":
            guard let value = Double(takeValue(arg)), value >= 0.1, value <= 2000 else {
                failUsage("--bitrate-mbps must be 0.1...2000")
            }
            options.bitrateMbps = value
        case "--codec":
            let value = takeValue(arg)
            guard let codec = VideoCodec(rawValue: value) else {
                failUsage("--codec must be avc or hevc")
            }
            options.codec = codec
        case "--keyframe-seconds":
            guard let value = Double(takeValue(arg)), value > 0, value <= 600 else {
                failUsage("--keyframe-seconds must be > 0")
            }
            options.keyframeSeconds = value
        case "--display":
            guard let value = Int(takeValue(arg)), value >= 0, value <= 16 else {
                failUsage("invalid --display")
            }
            options.displayIndex = value
        case "--test":
            options.test = true
        case "--low-latency":
            options.lowLatency = true
        case "--no-low-latency":
            options.lowLatency = false
        case "--osd":
            options.osd = true
        case "--no-osd":
            options.osd = false
        case "--pace":
            options.pace = true
        case "--no-pace":
            options.pace = false
        case "--window":
            let value = takeValue(arg)
            options.window = value.isEmpty ? nil : value
        case "--window-crop-top":
            options.cropTopSpec = takeValue(arg)
        case "--list-windows":
            options.listWindows = true
        case "--osd-dump":
            options.osdDumpPath = takeValue(arg)
        case "--duration":
            guard let value = Double(takeValue(arg)), value >= 0 else {
                failUsage("--duration must be >= 0")
            }
            options.duration = value
        default:
            failUsage("unknown option: \(arg) (try --help)")
        }
    }

    if options.width % 2 != 0 || options.height % 2 != 0 {
        failUsage("--width/--height must be even for 4:2:0 video")
    }
    return options
}

// MARK: - stop flag

final class StopFlag {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

// MARK: - frame rate gate
//
// Fractional-credit token bucket: one second of wall time earns --fps tokens,
// one frame costs one token.  Unlike a fixed 1/fps schedule this tolerates normal
// frame-arrival jitter (a frame that is 2 ms early does not cost the next frame),
// and unlike a bursty one-second window it spreads the frames evenly, which keeps
// the encoder pipeline from filling up.  If ScreenCaptureKit delivers no new frame
// (.idle) nothing is encoded at all: there is no timer-driven re-encoding.
final class RateGate {
    private let lock = NSLock()
    private let framesPerSecond: Double
    private let earlyAllowance = 0.90   // accept a frame up to 10% "early"
    private var credit = 0.0
    private var lastNs: UInt64 = 0
    private var primed = false

    init(fps: Int) {
        framesPerSecond = Double(max(1, fps))
    }

    func allow(_ now: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !primed {
            primed = true
            lastNs = now
            credit = 0
            return true
        }
        let deltaSeconds = Double(now - lastNs) / 1_000_000_000.0
        lastNs = now
        credit = min(2.0, credit + deltaSeconds * framesPerSecond)
        if credit >= earlyAllowance {
            credit -= 1.0
            return true
        }
        return false
    }
}

// MARK: - metrics

struct WindowStats {
    var dt: Double = 0
    var captured = 0
    var idle = 0
    var pacedDrops = 0
    var busyDrops = 0
    var submitted = 0
    var encoded = 0
    var encodeErrors = 0
    var encoderDrops = 0
    var keyframes = 0
    var bytes = 0
    var latencyAvgMs = 0.0
    var latencyMaxMs = 0.0
    /// capture -> the frame's last socket write, one clock: the Mac's half of
    /// the glass-to-glass latency.
    var captureToSentAvgMs = 0.0
    var captureToSentMaxMs = 0.0
    var ioDropped = 0
    var disconnects = 0
    var reconnects = 0
    var sentFrames = 0
    var sentBytes = 0
    var pendingIO = 0
    var pendingEncoder = 0
    var pacerTicks = 0
    var pacerHits = 0
    var pacerOfferAvgMs = 0.0
    var pacerOfferMaxMs = 0.0
    var pacerRepeats = 0
    var pacerFallbacks = 0
    /// Frames published out of order: a repeat of a picture older than the one
    /// that had already reached the lenses.  Non-zero means the goggles show a
    /// second, lagging stream between the live frames.
    var pacerStale = 0
    var distinct = 0
    var captureGapMaxMs = 0.0
    var captureGapLong = 0
    var encodeGapMaxMs = 0.0
    var encodeGapLong = 0
}

struct TotalStats {
    var elapsed = 0.0
    var captured = 0
    var idle = 0
    var pacedDrops = 0
    var busyDrops = 0
    var submitted = 0
    var encoded = 0
    var encodeErrors = 0
    var encoderDrops = 0
    var keyframes = 0
    var bytes = 0
    var latencyAvgMs = 0.0
    var latencyMaxMs = 0.0
    var captureToSentAvgMs = 0.0
    var captureToSentMaxMs = 0.0
    var ioDropped = 0
    var disconnects = 0
    var reconnects = 0
    var sentFrames = 0
    var sentBytes = 0
    var pacerRepeats = 0
    var pacerStale = 0
    var distinct = 0
}

final class Metrics {
    private let lock = NSLock()
    private let startNs = monotonicNs()
    private var lastSnapshotNs = monotonicNs()

    private var wCaptured = 0
    private var wIdle = 0
    private var wPacedDrops = 0
    private var wBusyDrops = 0
    private var wSubmitted = 0
    private var wEncoded = 0
    private var wEncodeErrors = 0
    private var wEncoderDrops = 0
    private var wKeyframes = 0
    private var wBytes = 0
    private var wLatencySum = 0.0
    private var wLatencyMax = 0.0
    private var wLatencyCount = 0
    private var wToSentSum = 0.0
    private var wToSentMax = 0.0
    private var wToSentCount = 0
    private var wIODrops = 0
    private var wDisconnects = 0
    private var wReconnects = 0
    private var wSentFrames = 0
    private var wSentBytes = 0
    private var pendingIO = 0
    private var pendingEncoder = 0
    private var wPacerTicks = 0
    private var wPacerHits = 0
    private var wPacerOfferSum = 0.0
    private var wPacerOfferMax = 0.0
    private var wPacerOfferCount = 0
    private var tPacerTicks = 0
    private var tPacerHits = 0
    private var wPacerRepeats = 0
    private var tPacerRepeats = 0
    private var wPacerFallback = 0
    private var tPacerFallback = 0
    private var wPacerStale = 0
    private var tPacerStale = 0
    private var wDistinct = 0
    private var tDistinct = 0
    private var wCaptureGapMaxMs = 0.0
    private var wCaptureGapLong = 0
    private var wEncodeGapMaxMs = 0.0
    private var wEncodeGapLong = 0

    private var tCaptured = 0
    private var tIdle = 0
    private var tPacedDrops = 0
    private var tBusyDrops = 0
    private var tSubmitted = 0
    private var tEncoded = 0
    private var tEncodeErrors = 0
    private var tEncoderDrops = 0
    private var tKeyframes = 0
    private var tBytes = 0
    private var tLatencySum = 0.0
    private var tLatencyMax = 0.0
    private var tLatencyCount = 0
    private var tToSentSum = 0.0
    private var tToSentMax = 0.0
    private var tToSentCount = 0
    private var tIODrops = 0
    private var tDisconnects = 0
    private var tReconnects = 0
    private var tSentFrames = 0
    private var tSentBytes = 0

    func notePacerOffer(ns: UInt64) {
        lock.lock()
        let ms = Double(ns) / 1_000_000.0
        wPacerOfferSum += ms
        wPacerOfferMax = max(wPacerOfferMax, ms)
        wPacerOfferCount += 1
        lock.unlock()
    }

    func notePacerTick(hit: Bool) {
        lock.lock()
        wPacerTicks += 1
        tPacerTicks += 1
        if hit { wPacerHits += 1; tPacerHits += 1 }
        lock.unlock()
    }

    func notePacerRepeat() {
        lock.lock(); wPacerRepeats += 1; tPacerRepeats += 1; lock.unlock()
    }

    /// A frame published by the capture callback because the pacer timer was
    /// deferred (Game Mode throttles timers of background processes).
    func notePacerFallback() {
        lock.lock(); wPacerFallback += 1; tPacerFallback += 1; lock.unlock()
    }

    /// A frame published after a newer one had already reached the lenses.
    func notePacerStale() {
        lock.lock(); wPacerStale += 1; tPacerStale += 1; lock.unlock()
    }

    /// A captured frame whose content really differs from the previous one.
    /// ScreenCaptureKit can hand over repeated frames while the game re-renders
    /// the same image, so the encoder rate alone does not say how much new
    /// motion reaches the lenses.
    func noteDistinct() {
        lock.lock(); wDistinct += 1; tDistinct += 1; lock.unlock()
    }

    func noteCaptureGap(ns: UInt64, longThresholdNs: UInt64) {
        lock.lock()
        let ms = Double(ns) / 1_000_000.0
        if ms > wCaptureGapMaxMs { wCaptureGapMaxMs = ms }
        if ns > longThresholdNs { wCaptureGapLong += 1 }
        lock.unlock()
    }

    func noteEncodeGap(ns: UInt64, longThresholdNs: UInt64) {
        lock.lock()
        let ms = Double(ns) / 1_000_000.0
        if ms > wEncodeGapMaxMs { wEncodeGapMaxMs = ms }
        if ns > longThresholdNs { wEncodeGapLong += 1 }
        lock.unlock()
    }

    func noteCaptured() {
        lock.lock(); wCaptured += 1; tCaptured += 1; lock.unlock()
    }

    func noteIdle() {
        lock.lock(); wIdle += 1; tIdle += 1; lock.unlock()
    }

    func notePacedDrop() {
        lock.lock(); wPacedDrops += 1; tPacedDrops += 1; lock.unlock()
    }

    func noteBusyDrop() {
        lock.lock(); wBusyDrops += 1; tBusyDrops += 1; lock.unlock()
    }

    func noteSubmitted() {
        lock.lock(); wSubmitted += 1; tSubmitted += 1; lock.unlock()
    }

    func noteEncodeError() {
        lock.lock(); wEncodeErrors += 1; tEncodeErrors += 1; lock.unlock()
    }

    func noteEncoderDrop() {
        lock.lock(); wEncoderDrops += 1; tEncoderDrops += 1; lock.unlock()
    }

    func noteEncoded(bytes: Int, keyframe: Bool, latencyMs: Double) {
        lock.lock()
        wEncoded += 1
        tEncoded += 1
        wBytes += bytes
        tBytes += bytes
        if keyframe {
            wKeyframes += 1
            tKeyframes += 1
        }
        wLatencySum += latencyMs
        wLatencyCount += 1
        wLatencyMax = max(wLatencyMax, latencyMs)
        tLatencySum += latencyMs
        tLatencyCount += 1
        tLatencyMax = max(tLatencyMax, latencyMs)
        lock.unlock()
    }

    func notePendingEncoder(_ value: Int) {
        lock.lock(); pendingEncoder = value; lock.unlock()
    }

    func notePendingIO(_ delta: Int) {
        lock.lock(); pendingIO += delta; lock.unlock()
    }

    func noteIODrop() {
        lock.lock(); wIODrops += 1; tIODrops += 1; lock.unlock()
    }

    func noteDisconnect() {
        lock.lock(); wDisconnects += 1; tDisconnects += 1; lock.unlock()
    }

    func noteReconnect() {
        lock.lock(); wReconnects += 1; tReconnects += 1; lock.unlock()
    }

    func noteSent(bytes: Int) {
        lock.lock()
        wSentFrames += 1
        wSentBytes += bytes
        tSentFrames += 1
        tSentBytes += bytes
        lock.unlock()
    }

    /// The frame just left for the goggles: `ns` is how long it lived on the
    /// Mac, from capture to the completed socket write.
    func noteCaptureToSent(ns: UInt64) {
        let ms = Double(ns) / 1_000_000.0
        lock.lock()
        wToSentSum += ms
        wToSentCount += 1
        wToSentMax = max(wToSentMax, ms)
        tToSentSum += ms
        tToSentCount += 1
        tToSentMax = max(tToSentMax, ms)
        lock.unlock()
    }

    func snapshot() -> WindowStats {
        lock.lock()
        defer { lock.unlock() }
        let now = monotonicNs()
        var s = WindowStats()
        s.dt = Double(now - lastSnapshotNs) / 1_000_000_000.0
        lastSnapshotNs = now
        s.captured = wCaptured; wCaptured = 0
        s.idle = wIdle; wIdle = 0
        s.pacedDrops = wPacedDrops; wPacedDrops = 0
        s.busyDrops = wBusyDrops; wBusyDrops = 0
        s.submitted = wSubmitted; wSubmitted = 0
        s.encoded = wEncoded; wEncoded = 0
        s.encodeErrors = wEncodeErrors; wEncodeErrors = 0
        s.encoderDrops = wEncoderDrops; wEncoderDrops = 0
        s.keyframes = wKeyframes; wKeyframes = 0
        s.bytes = wBytes; wBytes = 0
        s.latencyAvgMs = wLatencyCount > 0 ? wLatencySum / Double(wLatencyCount) : 0
        s.latencyMaxMs = wLatencyMax
        wLatencySum = 0; wLatencyMax = 0; wLatencyCount = 0
        s.captureToSentAvgMs = wToSentCount > 0 ? wToSentSum / Double(wToSentCount) : 0
        s.captureToSentMaxMs = wToSentMax
        wToSentSum = 0; wToSentMax = 0; wToSentCount = 0
        s.ioDropped = wIODrops; wIODrops = 0
        s.disconnects = wDisconnects; wDisconnects = 0
        s.reconnects = wReconnects; wReconnects = 0
        s.sentFrames = wSentFrames; wSentFrames = 0
        s.sentBytes = wSentBytes; wSentBytes = 0
        s.pendingIO = pendingIO
        s.pendingEncoder = pendingEncoder
        s.pacerTicks = wPacerTicks; wPacerTicks = 0
        s.pacerHits = wPacerHits; wPacerHits = 0
        s.pacerOfferAvgMs = wPacerOfferCount > 0 ? wPacerOfferSum / Double(wPacerOfferCount) : 0
        s.pacerOfferMaxMs = wPacerOfferMax
        wPacerOfferSum = 0; wPacerOfferMax = 0; wPacerOfferCount = 0
        s.pacerRepeats = wPacerRepeats; wPacerRepeats = 0
        s.pacerFallbacks = wPacerFallback; wPacerFallback = 0
        s.pacerStale = wPacerStale; wPacerStale = 0
        s.distinct = wDistinct; wDistinct = 0
        s.captureGapMaxMs = wCaptureGapMaxMs
        s.captureGapLong = wCaptureGapLong
        wCaptureGapMaxMs = 0; wCaptureGapLong = 0
        s.encodeGapMaxMs = wEncodeGapMaxMs
        s.encodeGapLong = wEncodeGapLong
        wEncodeGapMaxMs = 0; wEncodeGapLong = 0
        return s
    }

    func totals() -> TotalStats {
        lock.lock()
        defer { lock.unlock() }
        var s = TotalStats()
        s.elapsed = Double(monotonicNs() - startNs) / 1_000_000_000.0
        s.captured = tCaptured
        s.idle = tIdle
        s.pacedDrops = tPacedDrops
        s.busyDrops = tBusyDrops
        s.submitted = tSubmitted
        s.encoded = tEncoded
        s.encodeErrors = tEncodeErrors
        s.encoderDrops = tEncoderDrops
        s.keyframes = tKeyframes
        s.bytes = tBytes
        s.latencyAvgMs = tLatencyCount > 0 ? tLatencySum / Double(tLatencyCount) : 0
        s.latencyMaxMs = tLatencyMax
        s.captureToSentAvgMs = tToSentCount > 0 ? tToSentSum / Double(tToSentCount) : 0
        s.captureToSentMaxMs = tToSentMax
        s.ioDropped = tIODrops
        s.disconnects = tDisconnects
        s.reconnects = tReconnects
        s.sentFrames = tSentFrames
        s.sentBytes = tSentBytes
        s.pacerRepeats = tPacerRepeats
        s.pacerStale = tPacerStale
        s.distinct = tDistinct
        return s
    }
}

// MARK: - on-screen frame-rate badge
//
// The goggles display only the H.264 video plane (their own UI planes are made
// transparent), so the one place a number can be shown on the lenses is inside
// the video itself.  The badge is drawn into the NV12 frame right before it is
// handed to VideoToolbox: a rounded dark box in the bottom-right corner with
// monospaced white text, refreshed twice per second.
//
// The values are read from the encoder path, so the rate shown is the rate the
// goggles actually receive, not the rate ScreenCaptureKit happens to deliver.
/// One ScreenCaptureKit frame with the moment it was captured.  Publishing
/// carries the whole record rather than the bare buffer, so a repeat can be
/// recognised as a step back in time: the pacer thread and the capture fallback
/// both publish, and a path that repeats its own last frame keeps showing a
/// picture the other path has long superseded.
struct CapturedFrame {
    let buffer: CVPixelBuffer
    let sequence: UInt64
    let capturedNs: UInt64
}

struct OSDBitmap {
    let width: Int
    let height: Int
    let rgba: [UInt8]        // premultiplied RGBA, row-major, top-down
}

final class OSDOverlay {
    private let lock = NSLock()
    private let font: CTFont
    private let padding: CGFloat = 14
    private let margin = 20
    private let textColor = CGColor(gray: 1, alpha: 1)

    private var windowStartNs: UInt64
    private var encodedInWindow = 0
    private var latencySumMs = 0.0
    private var latencyCount = 0
    private var distinctInWindow = 0
    private var shownText = ""
    private var bitmap: OSDBitmap?
    private let dumpPath: String?
    private var dumped = false
    private var loggedLockFailure = false
    private let startNs: UInt64

    init(dumpPath: String?) {
        self.dumpPath = dumpPath
        self.font = CTFontCreateWithName("Menlo-Bold" as CFString, 32, nil)
        self.windowStartNs = monotonicNs()
        self.startNs = monotonicNs()
    }

    func noteEncoded(latencyMs: Double) {
        lock.lock()
        encodedInWindow += 1
        latencySumMs += max(0, latencyMs)
        latencyCount += 1
        lock.unlock()
    }

    /// Counted once per genuinely new picture (content hash changed), so the
    /// badge can show how many of the encoded frames carry new pixels at all.
    func noteDistinct() {
        lock.lock()
        distinctInWindow += 1
        lock.unlock()
    }

    /// Called on the capture thread for every frame that is about to be encoded.
    func draw(into pixelBuffer: CVPixelBuffer) {
        let now = monotonicNs()
        lock.lock()
        var text = shownText
        let dt = Double(now - windowStartNs) / 1_000_000_000.0
        if dt >= 0.5 {
            let fps = Double(encodedInWindow) / max(dt, 0.001)
            let uniq = Double(distinctInWindow) / max(dt, 0.001)
            let latency = latencyCount > 0 ? latencySumMs / Double(latencyCount) : 0
            text = String(format: "%4.1f fps  %4.1f new  %3.0f ms", fps, uniq, latency)
            windowStartNs = now
            encodedInWindow = 0
            distinctInWindow = 0
            latencySumMs = 0
            latencyCount = 0
        }
        if text != shownText {
            shownText = text
            bitmap = renderBitmap(lines: [text], color: textColor, centered: true)
        }
        let active = bitmap
        let elapsed = Double(now - startNs) / 1_000_000_000.0
        let shouldDump = dumpPath != nil && !dumped && elapsed > 1.5
        if shouldDump { dumped = true }
        lock.unlock()

        if let bitmap = active { composite(bitmap, into: pixelBuffer) }
        if shouldDump, let path = dumpPath {
            writeRawNV12(pixelBuffer, to: path)
        }
    }

    // MARK: private

    /// Renders a dark rounded plate with monospaced text, centred.
    private func renderBitmap(lines: [String], color: CGColor, centered: Bool) -> OSDBitmap? {
        guard !lines.isEmpty else { return nil }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        var lineObjects: [CTLine] = []
        var lineWidths: [CGFloat] = []
        for text in lines {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            lineObjects.append(line)
            lineWidths.append(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        }
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let lineGap: CGFloat = 4
        let step = ascent + descent + lineGap
        let textHeight = CGFloat(lines.count) * (ascent + descent)
            + CGFloat(lines.count - 1) * lineGap
        let maxWidth = lineWidths.max() ?? 0

        var width = Int(ceil(maxWidth + padding * 2))
        var height = Int(ceil(textHeight + padding * 2))
        if width % 2 != 0 { width += 1 }    // even size keeps the chroma mapping exact
        if height % 2 != 0 { height += 1 }
        guard width > 0, height > 0, width * height < 4_000_000 else { return nil }

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress,
                                          width: width, height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: width * 4,
                                          space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue) else {
                return false
            }
            let frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            let box = CGPath(roundedRect: frame, cornerWidth: 12, cornerHeight: 12, transform: nil)
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            context.addPath(box)
            context.fillPath()
            let blockTop = (CGFloat(height) + textHeight) * 0.5
            for (index, line) in lineObjects.enumerated() {
                let baseline = blockTop - CGFloat(index) * step - ascent
                let x = centered
                    ? padding + (CGFloat(width) - padding * 2 - lineWidths[index]) * 0.5
                    : padding
                context.textPosition = CGPoint(x: x, y: baseline)
                CTLineDraw(line, context)
            }
            return true
        }
        guard drawn else { return nil }
        return OSDBitmap(width: width, height: height, rgba: bytes)
    }

    private func composite(_ bitmap: OSDBitmap, into pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }
        let flags = CVPixelBufferLockFlags(rawValue: 0)
        guard CVPixelBufferLockBaseAddress(pixelBuffer, flags) == kCVReturnSuccess else {
            if !loggedLockFailure {
                loggedLockFailure = true
                logLine("osd: cannot lock the pixel buffer for drawing; badge disabled")
            }
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, flags) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return }
        let pictureWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pictureHeight = CVPixelBufferGetHeight(pixelBuffer)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let bw = bitmap.width
        let bh = bitmap.height
        guard bw <= pictureWidth, bh <= pictureHeight else { return }
        let x0 = pictureWidth - bw - margin
        let y0 = pictureHeight - bh - margin
        guard x0 >= 0, y0 >= 0 else { return }

        let yp = yBase.assumingMemoryBound(to: UInt8.self)
        let uvp = uvBase.assumingMemoryBound(to: UInt8.self)
        let rgba = bitmap.rgba

        // Luma: video range 16...235, RGB overlay converted to luma, alpha blend.
        rgba.withUnsafeBufferPointer { src in
            guard let pixels = src.baseAddress else { return }
            for j in 0..<bh {
                let srcRow = j * bw * 4
                let yRow = yp + (y0 + j) * yStride + x0
                for i in 0..<bw {
                    let p = srcRow + i * 4
                    let alpha = Double(pixels[p + 3]) / 255.0
                    if alpha <= 0 { continue }
                    let luma = (0.299 * Double(pixels[p]) + 0.587 * Double(pixels[p + 1])
                                + 0.114 * Double(pixels[p + 2])) / 255.0
                    let base = Double(yRow[i])
                    let linear = max(0.0, min(1.0, (base - 16.0) / 219.0))
                    let out = linear * (1.0 - alpha) + luma
                    yRow[i] = UInt8(max(0.0, min(255.0, (16.0 + 219.0 * out).rounded())))
                }
            }

            // Chroma: one interleaved U/V sample per 2x2 block, neutralised where
            // the overlay is opaque so the white text stays white on any content.
            let uvX0 = x0 >> 1
            let uvY0 = y0 >> 1
            let uvX1 = (x0 + bw) >> 1
            let uvY1 = (y0 + bh) >> 1
            guard uvX1 > uvX0, uvY1 > uvY0 else { return }
            for vj in 0..<(uvY1 - uvY0) {
                let uvRow = uvp + (uvY0 + vj) * uvStride + uvX0 * 2
                let sourceJ = min(bh - 1, (vj * 2 + 1))
                for vi in 0..<(uvX1 - uvX0) {
                    let sourceI = min(bw - 1, (vi * 2 + 1))
                    let p = sourceJ * bw * 4 + sourceI * 4
                    let alpha = Double(pixels[p + 3]) / 255.0
                    if alpha <= 0 { continue }
                    let u = Double(uvRow[vi * 2])
                    let v = Double(uvRow[vi * 2 + 1])
                    uvRow[vi * 2] = UInt8(max(0.0, min(255.0, (u * (1.0 - alpha) + 128.0 * alpha).rounded())))
                    uvRow[vi * 2 + 1] = UInt8(max(0.0, min(255.0, (v * (1.0 - alpha) + 128.0 * alpha).rounded())))
                }
            }
        }
    }

    /// Debug helper: dump the composited frame as raw NV12 (Y plane, then
    /// interleaved UV) so ffmpeg can turn it into a PNG.
    private func writeRawNV12(_ pixelBuffer: CVPixelBuffer, to path: String) {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }
        let flags = CVPixelBufferLockFlags(rawValue: CVPixelBufferLockFlags.readOnly.rawValue)
        guard CVPixelBufferLockBaseAddress(pixelBuffer, flags) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, flags) }
        var data = Data()
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) else { return }
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
            // NV12: plane 0 is one byte per luma sample, plane 1 interleaves U and
            // V, so its row (and the raw-video row) is two bytes per chroma sample.
            let rowBytes = plane == 0 ? width : width * 2
            guard rowBytes <= stride else { return }
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                data.append(UnsafeBufferPointer(start: pixels + row * stride, count: rowBytes))
            }
        }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            logLine("osd: wrote \(data.count) bytes of composited NV12 to \(path)")
        } catch {
            logLine("osd: dump failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - TCP sender
//
// One serialized socket queue.  Access units are queued with a bounded semaphore
// (96 pending AUs) so a stalled network can never grow memory without bound: when
// the queue is full the frame is counted and dropped instead of blocking the
// encoder callback.  Framing is preserved because a whole access unit is written
// by one worker; a partial write/timeout closes the socket (and the receiver sees
// a fresh connection, hence fresh framing).
final class StreamSender {
    private let host: String
    private let port: Int32
    private let metrics: Metrics

    private var fd: Int32 = -1
    private var connected = false
    private var lastConnectAttemptNs: UInt64 = 0
    /// Called whenever a (re)connection is established: the receiver has no
    /// reference frames then, so the encoder must emit an IDR next.
    var onConnected: (() -> Void)?

    private let ioQueue = DispatchQueue(label: "maccap_vt.socket", qos: .userInitiated)
    private let ioGroup = DispatchGroup()
    private let gate = DispatchSemaphore(value: 96)

    init(host: String, port: Int32, metrics: Metrics) {
        self.host = host
        self.port = port
        self.metrics = metrics
        if let socketFD = StreamSender.makeConnectedSocket(host: host, port: port) {
            fd = socketFD
            connected = true
            logLine("TCP connected to \(host):\(port); framing = 4-byte big-endian length + Annex-B access unit")
        } else {
            logLine("TCP connect to \(host):\(port) failed; will retry while encoding")
        }
    }

    private static func makeConnectedSocket(host: String, port: Int32) -> Int32? {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            logLine("socket() failed: \(String(cString: strerror(errno)))")
            return nil
        }
        var one: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(socketFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            logLine("invalid destination address \(host)")
            close(socketFD)
            return nil
        }
        let result = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            close(socketFD)
            return nil
        }
        return socketFD
    }

    /// Non-blocking hand-off from the encoder callback.  Never blocks the caller.
    func enqueue(_ wire: Data) {
        guard gate.wait(timeout: .now()) == .success else {
            metrics.noteIODrop()
            return
        }
        metrics.notePendingIO(+1)
        ioGroup.enter()
        ioQueue.async { [self] in
            write(wire)
            metrics.notePendingIO(-1)
            gate.signal()
            ioGroup.leave()
        }
    }

    private func write(_ wire: Data) {
        if !connected {
            let now = monotonicNs()
            if lastConnectAttemptNs == 0 || now &- lastConnectAttemptNs >= 1_000_000_000 {
                lastConnectAttemptNs = now
                if let socketFD = StreamSender.makeConnectedSocket(host: host, port: port) {
                    fd = socketFD
                    connected = true
                    metrics.noteReconnect()
                    logLine("TCP reconnected to \(host):\(port)")
                    onConnected?()
                }
            }
            if !connected {
                metrics.noteIODrop()
                return
            }
        }

        var error: Int32 = 0
        let ok = wire.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else {
                error = EINVAL
                return false
            }
            var sent = 0
            while sent < wire.count {
                let written = Darwin.send(fd, base + sent, wire.count - sent, 0)
                if written > 0 {
                    sent += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    error = errno
                    return false
                }
            }
            return true
        }
        if ok {
            metrics.noteSent(bytes: wire.count)
        } else {
            metrics.noteDisconnect()
            logLine("TCP send failed (\(String(cString: strerror(error)))); dropping connection")
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
            fd = -1
            connected = false
        }
    }

    /// Flush pending writes (bounded) and close the socket.
    func finish() {
        if ioGroup.wait(timeout: DispatchTime.now() + 2.0) == .timedOut {
            logLine("TCP: timed out flushing pending access units")
            if fd >= 0 {
                Darwin.shutdown(fd, SHUT_RDWR)
                _ = ioGroup.wait(timeout: DispatchTime.now() + 1.0)
            }
        }
        if fd >= 0 {
            close(fd)
            fd = -1
            connected = false
        }
    }
}

// MARK: - AVC/HEVC Annex-B helpers

private struct NALReference {
    let offset: Int
    let length: Int
    let type: UInt8
}

final class VideoEncoder {
    private let options: Options
    private let metrics: Metrics
    private let sender: StreamSender
    private let gate: RateGate
    private let osd: OSDOverlay?
    private let hostClock = CMClockGetHostTimeClock()

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var finished = false
    private var lastPTS = CMTime.invalid
    private var lastKeyframeNs: UInt64 = 0
    private var keyframeRequested = false
    private var lastEncodedNs: UInt64 = 0
    /// Capture times of the frames handed to VT, in submission order.  The
    /// session runs with AllowFrameReordering=false, so the callback order
    /// matches and every AU can be stamped with the moment its pixels existed.
    /// That stamp rides in the wire tail and comes back as the goggles' e2e.
    private let submissionLock = NSLock()
    private let captureOrderLock = NSLock()
    private var pendingCaptureNs: [UInt64] = []
    /// Last stamp actually put on the wire: a frame the pacer repeats carries
    /// the previous stamp, and its age says nothing about the pipeline.
    private var lastSentCaptureNs: UInt64 = 0
    private var encodedGapThresholdNs: UInt64 = 15_000_000
    private var missingParameterSetsLogged = false
    private var lastIssueLogNs: UInt64 = 0

    private let maxPendingFrames = 4
    private(set) var lowLatencyActive = false
    private(set) var hardwareActive = false
    private(set) var encoderIdentity = "unknown"
    private(set) var profileName = "encoder default"

    init(options: Options, metrics: Metrics, sender: StreamSender, gate: RateGate, osd: OSDOverlay?) {
        self.options = options
        self.metrics = metrics
        self.sender = sender
        self.gate = gate
        self.osd = osd
    }

    func start() throws {
        let rate = options.rate > 0 ? options.rate : Double(max(1, options.fps))
        encodedGapThresholdNs = UInt64(1.5e9 / rate)
        // Fast path: no low-latency request, hardware encoder only.
        if !options.lowLatency, let created = createSession(lowLatency: false, requireHardware: true, quiet: false) {
            session = created
            logEncoderSelection()
            return
        }

        // "Low latency if available": try it, but only accept the session if the
        // selected encoder is the hardware one.  On Apple Silicon the low-latency
        // rate controller is only implemented by the software H.264 encoder
        // (h264.rtvc), which cannot sustain 1080p100, so in practice this attempt
        // is rejected and we use the hardware encoder with a normal real-time rate
        // controller (RealTime + no B-frames + forced 3 s keyframes is the low
        // latency path that actually works here).
        if options.lowLatency {
            if let lowLatencySession = createSession(lowLatency: true, requireHardware: true, quiet: true) {
                if hardwareActive {
                    session = lowLatencySession
                    logEncoderSelection()
                    return
                }
                logLine("encoder: low-latency rate control selected the software encoder " +
                        "\(encoderIdentity); falling back to the hardware \(options.codec.displayName) encoder")
                VTCompressionSessionInvalidate(lowLatencySession)
            }
            if let created = createSession(lowLatency: false, requireHardware: true, quiet: false) {
                session = created
                logEncoderSelection()
                return
            }
        }

        // Last resort (no hardware H.264 encoder): software encoding still works.
        logLine("encoder: no hardware \(options.codec.displayName) encoder available; falling back to software encoding")
        if let created = createSession(lowLatency: false, requireHardware: false, quiet: false) {
            session = created
            logEncoderSelection()
            return
        }
        throw NSError(domain: "maccap_vt", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "could not create a VideoToolbox \(options.codec.displayName) session"])
    }

    private func logEncoderSelection() {
        logLine("encoder: \(options.codec.displayName) \(options.width)x\(options.height) profile=\(profileName) " +
                "hardware=\(hardwareActive ? "yes" : "no") lowLatencyRateControl=\(lowLatencyActive ? "yes" : "no") " +
                "encoder=\(encoderIdentity)")
    }

    private func createSession(lowLatency: Bool, requireHardware: Bool, quiet: Bool) -> VTCompressionSession? {
        lowLatencyActive = false
        hardwareActive = false
        encoderIdentity = "unknown"
        profileName = "encoder default"

        var specification: [String: Any] = [:]
        specification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String] = true
        if requireHardware {
            // The target is the Apple Silicon hardware H.264/H.265 encoder.  Without this
            // "require" key VideoToolbox silently falls back to the software encoder.
            specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true
        }
        if lowLatency {
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true
        }

        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(options.width),
            height: Int32(options.height),
            codecType: options.codec.codecType,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let newSession = created else {
            if !quiet {
                logLine("VTCompressionSessionCreate failed: \(fourCC(status))")
            }
            return nil
        }

        var coreFailures = 0
        func setProperty(_ key: CFString, _ value: CFTypeRef?, _ name: String, core: Bool = false) {
            let result = VTSessionSetProperty(newSession, key: key, value: value)
            if result != noErr {
                if !quiet {
                    logLine("encoder: \(name) not accepted (\(fourCC(result)))")
                }
                if core { coreFailures += 1 }
            }
        }

        setProperty(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, "RealTime", core: true)
        setProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering", core: true)
        setProperty(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: options.fps), "ExpectedFrameRate")

        let bitsPerSecond = Int(options.bitrateMbps * 1_000_000.0)
        setProperty(kVTCompressionPropertyKey_AverageBitRate,
                    NSNumber(value: bitsPerSecond), "AverageBitRate", core: true)
        let rateLimits = [NSNumber(value: Double(bitsPerSecond) / 8.0), NSNumber(value: 1.0)] as CFArray
        setProperty(kVTCompressionPropertyKey_DataRateLimits, rateLimits, "DataRateLimits", core: true)

        // GOP length is enforced by forcing a keyframe from the frame loop every
        // --keyframe-seconds seconds.  With no GOP properties the hardware encoder
        // still inserts its own IDR about every 120 frames, and setting a 3 s GOP
        // here makes it emit a second IDR next to the forced one.  A very long GOP
        // suppresses the encoder's own IDRs so the forced cadence is the only one.
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval,
                    NSNumber(value: max(1, Int(Double(options.fps) * 60.0))),
                    "MaxKeyFrameInterval(long)")
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                    NSNumber(value: 60.0), "MaxKeyFrameIntervalDuration(long)")

        // Speed matters more than quality at 100 fps on a real-time link.
        setProperty(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                    kCFBooleanTrue, "PrioritizeEncodingSpeedOverQuality")

        let profileCandidates: [CFString]
        if options.codec == .avc {
            profileCandidates = lowLatency
                ? [kVTProfileLevel_H264_High_AutoLevel, kVTProfileLevel_H264_High_5_2, kVTProfileLevel_H264_High_4_2]
                : [kVTProfileLevel_H264_High_5_2, kVTProfileLevel_H264_High_AutoLevel, kVTProfileLevel_H264_High_4_2]
        } else {
            // Main 8-bit is the only HEVC profile a 4:2:0 8-bit screen stream
            // needs; Apple exposes it with an automatic level.
            profileCandidates = [kVTProfileLevel_HEVC_Main_AutoLevel]
        }
        var profileSelected = false
        for candidate in profileCandidates {
            if VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ProfileLevel, value: candidate) == noErr {
                profileName = candidate as String
                profileSelected = true
                break
            }
        }
        if !profileSelected && !quiet {
            logLine("encoder: no \(options.codec.displayName) profile level accepted; leaving the level to the encoder")
        }

        // Low-latency rate control forces an infinite GOP and (per Apple docs) only
        // supports High profile with automatic level; if the bitrate/GOP properties
        // are rejected, fall back to the normal real-time rate controller.
        if lowLatency && coreFailures > 0 {
            if !quiet {
                logLine("encoder: low-latency mode rejected core rate-control properties; discarding session")
            }
            VTCompressionSessionInvalidate(newSession)
            return nil
        }
        if coreFailures > 0 && !quiet {
            logLine("encoder: \(coreFailures) core property/properties rejected; continuing with encoder defaults")
        }

        if let hardwareValue = copySessionProperty(newSession,
                                                   key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder),
           let number = hardwareValue as? NSNumber {
            hardwareActive = number.boolValue
        }
        if let identityValue = copySessionProperty(newSession, key: kVTCompressionPropertyKey_EncoderID),
           let identity = identityValue as? String {
            encoderIdentity = identity
        }

        VTCompressionSessionPrepareToEncodeFrames(newSession)
        lowLatencyActive = lowLatency
        return newSession
    }

    /// Offer one captured/rendered frame.  Returns true if it was handed to VT.
    /// `paced` frames come from the fixed-rate dispatch timer: the lattice has
    /// already limited them to --fps, so the token-bucket gate is skipped.
    @discardableResult
    func offer(_ pixelBuffer: CVPixelBuffer, captureNs: UInt64, paced: Bool = false) -> Bool {
        let now = monotonicNs()
        if !paced {
            guard gate.allow(now) else {
                metrics.notePacedDrop()
                return false
            }
        }
        lock.lock()
        let currentSession = session
        let isFinished = finished
        lock.unlock()
        guard !isFinished, let activeSession = currentSession else { return false }

        let pending = pendingFrameCount(activeSession)
        metrics.notePendingEncoder(pending)
        guard pending < maxPendingFrames else {
            metrics.noteBusyDrop()
            return false
        }
        encode(pixelBuffer, captureNs: captureNs, session: activeSession, now: now)
        return true
    }

    private func pendingFrameCount(_ activeSession: VTCompressionSession) -> Int {
        if let value = copySessionProperty(activeSession, key: kVTCompressionPropertyKey_NumberOfPendingFrames),
           let number = value as? NSNumber {
            return max(0, number.intValue)
        }
        return 0
    }

    /// Safe wrapper for VTSessionCopyProperty (void * out-parameter, Copy rule:
    /// the returned object is +1 and is transferred to Swift).
    private func copySessionProperty(_ activeSession: VTCompressionSession, key: CFString) -> CFTypeRef? {
        let storage = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<UnsafeRawPointer?>.size,
                                                       alignment: MemoryLayout<UnsafeRawPointer?>.alignment)
        defer { storage.deallocate() }
        storage.storeBytes(of: nil as UnsafeRawPointer?, as: UnsafeRawPointer?.self)
        let status = VTSessionCopyProperty(activeSession, key: key,
                                           allocator: kCFAllocatorDefault, valueOut: storage)
        guard status == noErr,
              let pointer = storage.load(as: UnsafeRawPointer?.self) else { return nil }
        return Unmanaged<CFTypeRef>.fromOpaque(pointer).takeRetainedValue()
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, captureNs: UInt64,
                        session activeSession: VTCompressionSession, now: UInt64) {
        // The badge is burned into the frame that is about to be encoded, so it
        // travels with the video and appears on the goggles lenses.
        osd?.draw(into: pixelBuffer)
        var presentationTime = CMClockGetTime(hostClock)
        lock.lock()
        if lastPTS.isValid && CMTimeCompare(presentationTime, lastPTS) <= 0 {
            presentationTime = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1_000_000_000))
        }
        lastPTS = presentationTime
        let keyframeIntervalNs = UInt64(options.keyframeSeconds * 1_000_000_000.0)
        let forceKeyframe = lastKeyframeNs == 0 || keyframeRequested ||
                            (now &- lastKeyframeNs) >= keyframeIntervalNs
        if forceKeyframe {
            lastKeyframeNs = now
            keyframeRequested = false
        }
        lock.unlock()

        let frameProperties: CFDictionary? = forceKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary)
            : nil
        let duration = CMTime(value: 1, timescale: CMTimeScale(options.fps))
        var infoFlags = VTEncodeInfoFlags()

        captureOrderLock.lock()
        submissionLock.lock()
        pendingCaptureNs.append(captureNs)
        submissionLock.unlock()
        let status = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: duration,
            frameProperties: frameProperties,
            infoFlagsOut: &infoFlags,
            outputHandler: { [weak self] status, flags, sampleBuffer in
                self?.handleEncodedFrame(status: status, flags: flags, sampleBuffer: sampleBuffer)
            })
        if status != noErr {
            submissionLock.lock()
            if let last = pendingCaptureNs.last, last == captureNs { pendingCaptureNs.removeLast() }
            submissionLock.unlock()
            metrics.noteEncodeError()
            logIssue("EncodeFrame failed: \(fourCC(status))")
        } else {
            metrics.noteSubmitted()
        }
        captureOrderLock.unlock()
    }

    private func handleEncodedFrame(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        if status != noErr {
            metrics.noteEncodeError()
            logIssue("encode callback status \(fourCC(status))")
            return
        }
        let callbackNs = monotonicNs()
        if lastEncodedNs != 0 {
            metrics.noteEncodeGap(ns: callbackNs - lastEncodedNs, longThresholdNs: encodedGapThresholdNs)
        }
        lastEncodedNs = callbackNs
        if flags.contains(.frameDropped) {
            metrics.noteEncoderDrop()
            return
        }
        guard let sampleBuffer = sampleBuffer else { return }

        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let latencyMs = max(0.0, CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(hostClock), presentationTime)) * 1000.0)
        guard let accessUnit = makeAccessUnit(from: sampleBuffer) else {
            metrics.noteEncodeError()
            logIssue("could not convert encoded sample buffer to Annex-B")
            return
        }

        var captureNs: UInt64
        submissionLock.lock()
        if pendingCaptureNs.isEmpty {
            captureNs = callbackNs
        } else {
            captureNs = pendingCaptureNs.removeFirst()
        }
        submissionLock.unlock()

        var wire = Data(capacity: accessUnit.data.count + 20)
        // Protocol 2: bit 31 of the length word announces an 8-byte capture
        // stamp after the access unit.  The stamp is what lets the goggles time
        // a frame end to end without a shared clock; the AU itself stays a
        // plain Annex-B access unit, so the decoder never sees the tail.
        let length = UInt32(accessUnit.data.count) | 0x8000_0000
        wire.append(UInt8((length >> 24) & 0xFF))
        wire.append(UInt8((length >> 16) & 0xFF))
        wire.append(UInt8((length >> 8) & 0xFF))
        wire.append(UInt8(length & 0xFF))
        wire.append(accessUnit.data)
        // capture stamp and send stamp; both on this machine's clock, so the
        // receiver can split the path into "Mac" and "goggles" halves
        for stamp in [captureNs, callbackNs] {
            for shift in stride(from: 56, through: 0, by: -8) {
                wire.append(UInt8((stamp >> UInt64(shift)) & 0xFF))
            }
        }

        let repeated = (captureNs == lastSentCaptureNs)
        lastSentCaptureNs = captureNs
        if !repeated {
            metrics.noteCaptureToSent(ns: callbackNs &- captureNs)
        }
        metrics.noteEncoded(bytes: accessUnit.data.count, keyframe: accessUnit.keyframe, latencyMs: latencyMs)
        osd?.noteEncoded(latencyMs: latencyMs)
        sender.enqueue(wire)
    }

    private func logIssue(_ message: String) {
        let now = monotonicNs()
        lock.lock()
        let mayLog = lastIssueLogNs == 0 || now &- lastIssueLogNs >= 1_000_000_000
        if mayLog { lastIssueLogNs = now }
        lock.unlock()
        if mayLog { logLine("encoder: " + message) }
    }

    // MARK: Annex-B access units

    private func makeAccessUnit(from sampleBuffer: CMSampleBuffer) -> (data: Data, keyframe: Bool)? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let nalLength = nalUnitHeaderLength(format)
        let syncSample = isSyncSample(sampleBuffer)

        var dataPointer: UnsafeMutablePointer<Int8>?
        var lengthAtOffset = 0
        var totalLength = 0
        let pointerStatus = CMBlockBufferGetDataPointer(blockBuffer,
                                                        atOffset: 0,
                                                        lengthAtOffsetOut: &lengthAtOffset,
                                                        totalLengthOut: &totalLength,
                                                        dataPointerOut: &dataPointer)
        guard pointerStatus == noErr, totalLength > 0 else { return nil }

        if let dataPointer = dataPointer, lengthAtOffset == totalLength {
            return buildAccessUnit(pointer: UnsafePointer<UInt8>(OpaquePointer(dataPointer)),
                                   totalLength: totalLength,
                                   nalLength: nalLength,
                                   format: format,
                                   syncSample: syncSample)
        }

        var copy = [UInt8](repeating: 0, count: totalLength)
        let copyStatus = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0,
                                                    dataLength: totalLength,
                                                    destination: &copy)
        guard copyStatus == noErr else { return nil }
        return copy.withUnsafeBufferPointer { buffer -> (data: Data, keyframe: Bool)? in
            guard let base = buffer.baseAddress else { return nil }
            return buildAccessUnit(pointer: base,
                                   totalLength: totalLength,
                                   nalLength: nalLength,
                                   format: format,
                                   syncSample: syncSample)
        }
    }

    private func buildAccessUnit(pointer: UnsafePointer<UInt8>,
                                 totalLength: Int,
                                 nalLength: Int,
                                 format: CMFormatDescription,
                                 syncSample: Bool) -> (data: Data, keyframe: Bool)? {
        guard nalLength >= 1 && nalLength <= 4 else { return nil }
        var references: [NALReference] = []
        references.reserveCapacity(8)
        var offset = 0
        while offset + nalLength <= totalLength {
            var length = 0
            for index in 0..<nalLength {
                length = (length << 8) | Int(pointer[offset + index])
            }
            offset += nalLength
            guard length > 0, offset + length <= totalLength else { return nil }
            let firstByte = pointer[offset]
            // H.264: nal_unit_type is the low 5 bits of the header byte.
            // HEVC:   nal_unit_type is bits 1..6 (forbidden_zero bit + 6-bit type).
            let type = options.codec == .avc ? (firstByte & 0x1F) : ((firstByte >> 1) & 0x3F)
            references.append(NALReference(offset: offset, length: length, type: type))
            offset += length
        }
        guard offset == totalLength, !references.isEmpty else { return nil }

        // H.264 IRAP slice is type 5; HEVC IRAP slices are types 16...23
        // (BLA_W_LP ... CRA_NUT, i.e. IDR_W_RADL, IDR_N_LP and CRA).
        let containsKeyframe = references.contains { reference in
            options.codec == .avc ? reference.type == 5 : (16...23).contains(reference.type)
        }
        let keyframe = syncSample || containsKeyframe

        var accessUnit = Data(capacity: totalLength + 128)
        if options.codec == .avc {
            // Access unit delimiter: nal_ref_idc=0, nal_unit_type=9, primary_pic_type=7.
            accessUnit.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x09, 0xF0])
        } else {
            // HEVC AUD: nal_unit_type=35, nuh_layer_id=0, nuh_temporal_id_plus1=1.
            accessUnit.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x46, 0x01])
        }
        if keyframe {
            if let parameterSets = parameterSets(format) {
                for parameterSet in parameterSets {
                    accessUnit.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                    accessUnit.append(contentsOf: parameterSet)
                }
            } else if !missingParameterSetsLogged {
                missingParameterSetsLogged = true
                logLine("warning: \(options.codec.displayName) format description carries no parameter sets")
            }
        }
        for reference in references {
            accessUnit.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            accessUnit.append(pointer + reference.offset, count: reference.length)
        }
        return (accessUnit, keyframe)
    }

    private func nalUnitHeaderLength(_ format: CMFormatDescription) -> Int {
        var count = 0
        var nalLength: Int32 = 0
        let status: OSStatus
        if options.codec == .avc {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength)
        } else {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength)
        }
        if status == noErr, nalLength >= 1, nalLength <= 4 {
            return Int(nalLength)
        }
        return 4
    }

    /// H.264: SPS/PPS; HEVC: VPS/SPS/PPS, in the order CoreMedia reports them.
    private func parameterSets(_ format: CMFormatDescription) -> [[UInt8]]? {
        var count = 0
        var nalLength: Int32 = 0
        let status: OSStatus
        if options.codec == .avc {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength)
        } else {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength)
        }
        guard status == noErr, count > 0 else { return nil }

        var sets: [[UInt8]] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let setStatus: OSStatus
            if options.codec == .avc {
                setStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
            } else {
                setStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
            }
            guard setStatus == noErr, let base = pointer, size > 0 else { continue }
            sets.append(Array(UnsafeBufferPointer(start: base, count: size)))
        }
        return sets.isEmpty ? nil : sets
    }

    private func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              let dictionary = (attachments as NSArray).firstObject as? NSDictionary,
              let notSync = dictionary[kCMSampleAttachmentKey_NotSync] as? Bool else {
            return false
        }
        return !notSync
    }

    /// Ask for an IDR on the next frame: after a reconnect the receiver has no
    /// reference pictures, and without an IDR it shows nothing until the next
    /// scheduled keyframe (up to --keyframe-seconds).
    func requestKeyframe() {
        lock.lock()
        keyframeRequested = true
        lock.unlock()
    }

    func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let currentSession = session
        session = nil
        lock.unlock()

        if let currentSession = currentSession {
            let status = VTCompressionSessionCompleteFrames(currentSession, untilPresentationTimeStamp: CMTime.invalid)
            if status != noErr {
                logLine("encoder: CompleteFrames returned \(fourCC(status))")
            }
            VTCompressionSessionInvalidate(currentSession)
        }
    }
}

// MARK: - test frame source (no screen capture, no permission required)

final class TestFrameSource {
    private let width: Int
    private let height: Int
    private let fps: Int
    private let encoder: VideoEncoder
    private let metrics: Metrics

    private let stopFlag = StopFlag()
    private let finishedSemaphore = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "maccap_vt.test", qos: .userInteractive)

    private var buffers: [CVPixelBuffer] = []
    private var baseLuma: [UInt8] = []
    private var nextBuffer = 0
    private var frameIndex = 0

    init(width: Int, height: Int, fps: Int, encoder: VideoEncoder, metrics: Metrics) throws {
        self.width = width
        self.height = height
        self.fps = fps
        self.encoder = encoder
        self.metrics = metrics
        try allocateBuffers()
        generateBaseLuma()
    }

    private func allocateBuffers() throws {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        for _ in 0..<8 {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                             attributes as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
                throw NSError(domain: "maccap_vt", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "CVPixelBufferCreate failed: \(status)"])
            }
            buffers.append(pixelBuffer)
        }
    }

    private func generateBaseLuma() {
        baseLuma = [UInt8](repeating: 16, count: width * height)
        baseLuma.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var y = 0
            while y < height {
                var x = 0
                while x < width {
                    var hash = UInt32(truncatingIfNeeded: x &* 374_761_393)
                    hash = hash &+ UInt32(truncatingIfNeeded: y &* 668_265_263)
                    hash = (hash ^ (hash >> 13)) &* 1_274_126_177
                    hash = hash ^ (hash >> 16)
                    let noise = Int(hash & 0x1F)
                    let gradientX = x * 96 / max(1, width)
                    let gradientY = y * 72 / max(1, height)
                    let value = 16 + gradientX / 3 + gradientY / 3 + noise
                    base[y * width + x] = UInt8(min(235, max(16, value)))
                    x += 1
                }
                y += 1
            }
        }
    }

    func start() {
        queue.async { [self] in
            runLoop()
            finishedSemaphore.signal()
        }
    }

    func stop() {
        stopFlag.set()
        _ = finishedSemaphore.wait(timeout: .now() + 2.0)
    }

    private func runLoop() {
        let interval = 1_000_000_000 / UInt64(max(1, fps))
        var next = monotonicNs()
        while !stopFlag.isSet {
            let now = monotonicNs()
            if now < next {
                let waitMicroseconds = min((next - now) / 1000, 2000)
                usleep(useconds_t(max(1, waitMicroseconds)))
                continue
            }

            let pixelBuffer = buffers[nextBuffer]
            renderFrame(into: pixelBuffer)
            if encoder.offer(pixelBuffer, captureNs: monotonicNs()) {
                nextBuffer = (nextBuffer + 1) % buffers.count
            }
            metrics.noteCaptured()

            frameIndex += 1
            next &+= interval
            if next < now {
                next = now &+ interval
            }
        }
    }

    private func renderFrame(into pixelBuffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        guard planeCount >= 2,
              let lumaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let luma = lumaBase.assumingMemoryBound(to: UInt8.self)
        let chroma = chromaBase.assumingMemoryBound(to: UInt8.self)
        let frame = frameIndex
        let phase = Double(frame) * 0.05

        // Static textured background (copy row by row to honour the row stride).
        baseLuma.withUnsafeBufferPointer { source in
            guard let sourceBase = source.baseAddress else { return }
            for y in 0..<height {
                memcpy(luma + y * lumaStride, sourceBase + y * width, width)
            }
        }

        // Moving bright vertical bar.
        let barWidth = 96
        let barX = (frame * 13) % max(1, width - barWidth)
        for y in 0..<height {
            memset(luma + y * lumaStride + barX, 235, barWidth)
        }

        // Moving bright disc.
        let centerX = width / 2 + Int(cos(phase) * Double(width) / 3.0)
        let centerY = height / 2 + Int(sin(phase * 1.3) * Double(height) / 3.0)
        let radius = 170
        let minY = max(0, centerY - radius)
        let maxY = min(height - 1, centerY + radius)
        let minX = max(0, centerX - radius)
        let maxX = min(width - 1, centerX + radius)
        if minY <= maxY && minX <= maxX {
            let radiusSquared = radius * radius
            for y in minY...maxY {
                let dy = y - centerY
                let row = luma + y * lumaStride
                for x in minX...maxX {
                    let dx = x - centerX
                    if dx * dx + dy * dy <= radiusSquared {
                        row[x] = 215
                    }
                }
            }
        }

        // A moving high-entropy patch: keeps the encoder busy at the configured rate.
        let patchWidth = min(800, width)
        let patchHeight = min(450, height)
        let patchX = (frame * 7) % max(1, width - patchWidth)
        let patchY = (frame * 5) % max(1, height - patchHeight)
        for y in 0..<patchHeight {
            let row = luma + (patchY + y) * lumaStride + patchX
            var x = 0
            while x < patchWidth {
                var hash = UInt32(truncatingIfNeeded: (x &+ patchX) &* 73_856_093)
                hash = hash ^ UInt32(truncatingIfNeeded: (y &+ patchY) &* 19_349_663)
                hash = hash ^ UInt32(truncatingIfNeeded: frame &* 83_492_791)
                hash = (hash ^ (hash >> 15)) &* 2_246_822_519
                hash = hash ^ (hash >> 13)
                row[x] = UInt8(16 + Int(hash & 0xDF))
                x += 1
            }
        }

        // Moving chroma gradient (colour), one 2-byte-per-texel row replicated.
        var chromaRow = [UInt8](repeating: 128, count: chromaWidth * 2)
        for x in 0..<chromaWidth {
            let angle = Double(x) / Double(max(1, chromaWidth)) * 2.0 * Double.pi + phase
            let cb = 128.0 + 70.0 * sin(angle)
            let cr = 128.0 + 70.0 * cos(angle * 0.7 + 0.9)
            chromaRow[x * 2] = UInt8(max(16, min(240, Int(cb))))
            chromaRow[x * 2 + 1] = UInt8(max(16, min(240, Int(cr))))
        }
        chromaRow.withUnsafeBufferPointer { rowBuffer in
            guard let rowBase = rowBuffer.baseAddress else { return }
            for y in 0..<chromaHeight {
                memcpy(chroma + y * chromaStride, rowBase, chromaWidth * 2)
            }
        }
    }
}

// MARK: - screen capture

/// Crops the title bar off a window capture, at no resampling cost.
///
/// ScreenCaptureKit always includes a window's title bar, and it can only scale
/// the whole window into the requested output size.  A windowed game therefore
/// arrives as "picture + chrome" squeezed into the panel frame, which shows up
/// as a title bar plus black bars on the goggles.  Capturing at the window's own
/// pixel size and copying the client area out here keeps the game's pixels
/// exactly as rendered: one source pixel per panel pixel, no scaling at all.
///
/// The copy is a plain row memcpy of the NV12 planes (about 3 MB per frame), so
/// it costs well under a millisecond on Apple Silicon.
final class FrameCropper {
    let sourceWidth: Int
    let sourceHeight: Int
    let cropTop: Int
    let targetWidth: Int
    let targetHeight: Int

    private let pool: CVPixelBufferPool

    init?(sourceWidth: Int, sourceHeight: Int, cropTop: Int,
          targetWidth: Int, targetHeight: Int) {
        guard sourceWidth > 0, sourceHeight > 0,
              targetWidth > 0, targetHeight > 0,
              cropTop >= 0, cropTop < sourceHeight,
              sourceWidth == targetWidth,
              sourceHeight - cropTop == targetHeight else { return nil }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey: targetWidth,
            kCVPixelBufferHeightKey: targetHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                             attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let pool = created else { return nil }
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.cropTop = cropTop
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.pool = pool
    }

    /// Copies the client area of `source` into a pooled panel-sized buffer.
    func crop(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(source) == 2,
              CVPixelBufferGetWidth(source) == sourceWidth,
              CVPixelBufferGetHeight(source) == sourceHeight else { return nil }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let destination = created else { return nil }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else {
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            return nil
        }
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let sourceY = CVPixelBufferGetBaseAddressOfPlane(source, 0),
              let sourceUV = CVPixelBufferGetBaseAddressOfPlane(source, 1),
              let targetY = CVPixelBufferGetBaseAddressOfPlane(destination, 0),
              let targetUV = CVPixelBufferGetBaseAddressOfPlane(destination, 1) else { return nil }
        let sourceYStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        let targetYStride = CVPixelBufferGetBytesPerRowOfPlane(destination, 0)
        let sourceUVStride = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        let targetUVStride = CVPixelBufferGetBytesPerRowOfPlane(destination, 1)
        let rowBytes = min(targetWidth, min(sourceYStride, targetYStride))
        let uvRowBytes = min(targetWidth, min(sourceUVStride, targetUVStride))
        for row in 0..<targetHeight {
            memcpy(targetY + row * targetYStride,
                   sourceY + (row + cropTop) * sourceYStride,
                   rowBytes)
        }
        let chromaTop = cropTop / 2
        for row in 0..<(targetHeight / 2) {
            memcpy(targetUV + row * targetUVStride,
                   sourceUV + (row + chromaTop) * sourceUVStride,
                   uvRowBytes)
        }
        return destination
    }
}

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let options: Options
    private let encoder: VideoEncoder
    private let metrics: Metrics
    private let shutdown: Shutdown
    private let queue = DispatchQueue(label: "maccap_vt.capture", qos: .userInteractive)

    private var stream: SCStream?
    private var pacerThread: Thread?
    private let frameLock = NSLock()
    private var pendingFrame: CapturedFrame?
    /// The newest frame that actually reached the encoder, whichever path handed
    /// it over.  A tick that has no new capture repeats this one; keeping it per
    /// path instead made one path repeat a picture the other had long superseded,
    /// so the goggles showed a second, seconds-old stream wedged between the live
    /// frames.
    private var lastPublishedFrame: CapturedFrame?
    /// Monotonic capture counter and the newest sequence that reached the
    /// encoder; a publish that carries a smaller one is a step back in time.
    private var captureSequence: UInt64 = 0
    private var lastPublishedSequence: UInt64 = 0
    private var pacerStop = false
    private var letterboxColor: CGColor?
    private var displayDescription = ""
    private var checkedLetterbox = false
    /// Window mode: drops the title bar rows captured above the picture.
    private var cropper: FrameCropper?
    private var cropMismatchLogged = false
    private var lastCaptureNs: UInt64 = 0
    private var lastContentHash: UInt64 = 0
    private var hasContentHash = false
    private var captureGapThresholdNs: UInt64 = 15_000_000
    /// Nominal lattice period in ns; 0 until the pacer starts.
    private var pacerPeriodNs: Double = 0
    /// When the last frame went to the encoder on the lattice (ns).
    private var lastLatticeNs: UInt64 = 0
    /// Deadline of the next lattice slot (ns); 0 before the first publish.  Both
    /// the pacer thread and the capture callback publish against it, so the
    /// stream keeps its 100 Hz cadence even when Game Mode defers the timer.
    private var nextSlotNs: UInt64 = 0
    /// When the pacer thread last completed a wake-up (ns).  Compared with
    /// `lastLatticeNs` to detect a throttled timer.
    private var lastPacerTickNs: UInt64 = 0
    /// Kept alive for the whole run: asks macOS not to coalesce our timers.
    private var pacingActivity: NSObjectProtocol?
    /// Test hook (env MACCAP_PACER_STALL_MS): makes the pacer thread wake that
    /// many milliseconds late, which is what macOS Game Mode does to a
    /// background process' timers.  It exists to exercise the capture fallback
    /// without a game running; unset (the normal case) changes nothing.
    private var pacerStallMs = 0

    init(options: Options, encoder: VideoEncoder, metrics: Metrics, shutdown: Shutdown) {
        self.options = options
        self.encoder = encoder
        self.metrics = metrics
        self.shutdown = shutdown
        if let raw = ProcessInfo.processInfo.environment["MACCAP_PACER_STALL_MS"],
           let value = Int(raw), value > 0 {
            self.pacerStallMs = value
            logLine("pacer: MACCAP_PACER_STALL_MS=\(value) ms (test hook, simulating a throttled timer)")
        }
    }

    func start() async throws {
        let permission = CGPreflightScreenCaptureAccess()
        logLine("screen recording permission (preflight): \(permission ? "granted" : "not granted")")

        let wantsWindow = options.window != nil
        // A fullscreen game runs in its own Space; with onScreenWindowsOnly it is
        // invisible to SCK, so window mode has to see offscreen windows as well.
        // Touching AppKit first makes CoreGraphics initialise its WindowServer
        // connection; without it SCContentFilter(desktopIndependentWindow:)
        // asserts CGS_REQUIRE_INIT in a plain command-line process.
        _ = NSScreen.main?.backingScaleFactor
        let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: !wantsWindow)

        let filter: SCContentFilter
        let sourceDescription: String
        var sourceAspect: Double
        var captureWidth = options.width
        var captureHeight = options.height

        if let needle = options.window?.lowercased() {
            guard let window = ScreenCapture.pickWindow(in: content, matching: needle) else {
                logWindowCandidates(from: content)
                throw NSError(domain: "maccap_vt", code: 5, userInfo: [
                    NSLocalizedDescriptionKey:
                        "no window matches \"\(needle)\"; run --list-windows to see the candidates"])
            }
            let app = window.owningApplication?.applicationName ?? "?"
            let title = window.title ?? ""
            filter = SCContentFilter(desktopIndependentWindow: window)
            // The window's display scale, not the main screen's: a window can sit
            // on a display with a different backing scale.
            let scale = filter.pointPixelScale
            let pixelWidth = max(2, Int((Double(window.frame.width) * Double(scale)).rounded()) & ~1)
            let pixelHeight = max(2, Int((Double(window.frame.height) * Double(scale)).rounded()) & ~1)
            sourceDescription = "window \(app) \"\(title)\" \(Int(window.frame.width))x\(Int(window.frame.height)) pt " +
                                "(\(pixelWidth)x\(pixelHeight) px @\(fmt(Double(scale), 1))x)"
            sourceAspect = Double(window.frame.width) / max(1.0, Double(window.frame.height))
            logLine("window id=\(window.windowID) layer=\(window.windowLayer) onScreen=\(window.isOnScreen)")

            // A window capture always carries the title bar, and SCK can only
            // scale the whole window into the requested size -- so a windowed
            // game arrives with chrome above the picture and black bars on all
            // four sides.  Crop the chrome here and capture at the window's own
            // pixel size instead: then the game's pixels reach the encoder
            // untouched, exactly one per panel pixel.
            var cropTopPx = 0
            var cropProblem: String? = nil
            if !options.cropTopSpec.isEmpty {
                if options.cropTopSpec == "auto" {
                    let targetAspect = Double(options.width) / Double(options.height)
                    let chromePt = Double(window.frame.height) - Double(window.frame.width) / targetAspect
                    let chromePx = Int((chromePt * Double(scale)).rounded()) & ~1
                    if chromePt >= 0.5 && chromePt <= 60.0 && chromePx < pixelHeight - 2 {
                        cropTopPx = chromePx
                    } else {
                        cropProblem = "window is \(Int(window.frame.width))x\(Int(window.frame.height)) pt; " +
                                      "auto-crop needs a 16:9 picture plus a title bar of at most 60 pt"
                    }
                } else if let points = Double(options.cropTopSpec), points >= 0, points <= 400 {
                    cropTopPx = Int((points * Double(scale)).rounded()) & ~1
                } else {
                    cropProblem = "--window-crop-top wants points or \"auto\""
                }
            }
            let croppedWidth = pixelWidth
            let croppedHeight = pixelHeight - cropTopPx
            if cropTopPx > 0 && cropProblem == nil {
                if croppedWidth == options.width && croppedHeight == options.height,
                   let created = FrameCropper(sourceWidth: pixelWidth, sourceHeight: pixelHeight,
                                              cropTop: cropTopPx,
                                              targetWidth: options.width, targetHeight: options.height) {
                    cropper = created
                    captureWidth = pixelWidth
                    captureHeight = pixelHeight
                    sourceAspect = Double(options.width) / Double(options.height)
                    logLine("window crop: \(cropTopPx) px of title bar removed; " +
                            "\(pixelWidth)x\(pixelHeight) px -> \(options.width)x\(options.height) 1:1")
                } else {
                    cropProblem = "cropped window is \(croppedWidth)x\(croppedHeight) px, " +
                                  "not \(options.width)x\(options.height)"
                }
            }
            if let cropProblem {
                logLine("window crop: \(cropProblem); falling back to SCK scaling, " +
                        "which letterboxes and resamples the picture until the game window is " +
                        "\(options.width / 2)x\(options.height / 2) pt with a 16:9 client area")
            }
        } else {
            guard !content.displays.isEmpty else {
                throw NSError(domain: "maccap_vt", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "no displays available"])
            }
            let displays = content.displays.sorted { $0.displayID < $1.displayID }
            let display: SCDisplay
            if let index = options.displayIndex {
                guard index >= 0 && index < displays.count else {
                    throw NSError(domain: "maccap_vt", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: "display index \(index) out of range (0..<\(displays.count - 1))"])
                }
                display = displays[index]
            } else if let main = displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                display = main
            } else {
                display = displays[0]
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            sourceDescription = "display id=\(display.displayID) \(display.width)x\(display.height)"
            sourceAspect = Double(display.width) / max(1.0, Double(display.height))
        }
        let configuration = SCStreamConfiguration()
        // In crop mode this is the window's own pixel size: unchanged content, so
        // SCK performs no scaling at all and FrameCropper below drops the chrome.
        configuration.width = captureWidth
        configuration.height = captureHeight
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // Capture at the display's native refresh rate; the RateGate below admits
        // at most --fps frames per second, so SCK's own 1/fps throttle (which can
        // round down to a lower effective rate) is not used.
        configuration.minimumFrameInterval = CMTime.zero
        configuration.queueDepth = 5
        configuration.showsCursor = !wantsWindow
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        letterboxColor = black
        configuration.backgroundColor = black

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        let rate = options.rate > 0 ? options.rate : Double(max(1, options.fps))
        captureGapThresholdNs = UInt64(1.5e9 / rate)
        if options.pace { startPacer() }

        displayDescription = sourceDescription
        if let cropper = cropper {
            logLine("capturing \(sourceDescription) -> \(options.width)x\(options.height) NV12 @\(options.fps) fps: " +
                    "window pixels \(cropper.sourceWidth)x\(cropper.sourceHeight) with the top " +
                    "\(cropper.cropTop) px of chrome dropped, no scaling, no bars")
        } else {
            logLine("capturing \(sourceDescription) -> \(captureWidth)x\(captureHeight) NV12 @\(options.fps) fps, " +
                    "scalesToFit=true preservesAspectRatio=true")
        }
        if cropper == nil && sourceAspect > 0 {
            let targetAspect = Double(captureWidth) / Double(captureHeight)
            if sourceAspect < targetAspect {
                let bars = Int((Double(captureWidth) - Double(captureHeight) * sourceAspect) / 2.0)
                logLine("aspect: source \(fmt(sourceAspect, 3)) < target \(fmt(targetAspect, 3)); " +
                        "expected ~\(bars) px black pillarbox per side")
            } else if sourceAspect > targetAspect {
                let bars = Int((Double(captureHeight) - Double(captureWidth) / sourceAspect) / 2.0)
                logLine("aspect: source \(fmt(sourceAspect, 3)) > target \(fmt(targetAspect, 3)); " +
                        "expected ~\(bars) px black letterbox per side")
            }
        }
    }

    func stop() {
        stopPacer()
        guard let stream = stream else { return }
        self.stream = nil
        let semaphore = DispatchSemaphore(value: 0)
        stream.stopCapture { error in
            if let error = error {
                logLine("stopCapture error: \(error.localizedDescription)")
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 3.0)
    }

    // MARK: window selection

    static func describe(_ window: SCWindow) -> String {
        let app = window.owningApplication?.applicationName ?? "?"
        let title = window.title ?? ""
        return "\(app) | \(title) | \(Int(window.frame.width))x\(Int(window.frame.height)) pt | " +
               "layer \(window.windowLayer) | onScreen \(window.isOnScreen)"
    }

    static func candidates(in content: SCShareableContent) -> [SCWindow] {
        content.windows
            .filter { $0.windowLayer == 0 && $0.frame.width >= 64 && $0.frame.height >= 64 }
            .sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
    }

    /// The largest window whose owning-application name or title contains `needle`.
    static func pickWindow(in content: SCShareableContent, matching needle: String) -> SCWindow? {
        candidates(in: content).first { window in
            let app = (window.owningApplication?.applicationName ?? "").lowercased()
            let title = (window.title ?? "").lowercased()
            return app.contains(needle) || title.contains(needle)
        }
    }

    private func logWindowCandidates(from content: SCShareableContent) {
        let list = ScreenCapture.candidates(in: content)
        logLine("no window matched; \(list.count) candidates (largest first, top 12):")
        for window in list.prefix(12) {
            logLine("  " + ScreenCapture.describe(window))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        var status: SCFrameStatus? = nil
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
           let dictionary = (attachments as NSArray).firstObject as? NSDictionary,
           let raw = dictionary[SCStreamFrameInfo.status.rawValue] as? Int {
            status = SCFrameStatus(rawValue: raw)
        }

        switch status {
        case .complete, .started:
            break
        case .some(.idle):
            metrics.noteIdle()
            return
        case .some(.blank), .some(.suspended), .some(.stopped):
            metrics.noteIdle()
            return
        case .some(_):
            break
        case .none:
            // No status attachment (older system): encode whatever arrived.
            break
        }

        var frame = imageBuffer
        if let cropper = cropper {
            guard let cropped = cropper.crop(imageBuffer) else {
                if !cropMismatchLogged {
                    cropMismatchLogged = true
                    logLine("window crop: frame is not \(cropper.sourceWidth)x\(cropper.sourceHeight) px; " +
                            "dropping frames until the window is back to that size")
                }
                metrics.noteIdle()
                return
            }
            frame = cropped
        }

        metrics.noteCaptured()
        let captureNow = monotonicNs()
        if lastCaptureNs != 0 {
            metrics.noteCaptureGap(ns: captureNow - lastCaptureNs, longThresholdNs: captureGapThresholdNs)
        }
        lastCaptureNs = captureNow
        let hash = ScreenCapture.contentHash(frame)
        if hasContentHash && hash != lastContentHash {
            metrics.noteDistinct()
            osd?.noteDistinct()
        }
        lastContentHash = hash
        hasContentHash = true
        if !checkedLetterbox {
            checkedLetterbox = true
            // In crop mode the picture is exactly the panel frame; the game's own
            // dark edges are not bars, so the probe would only mislead.
            if cropper == nil { inspectLetterboxOnce(frame) }
        }
        if options.pace {
            // Publish from here only when the pacer's timer has been throttled.
            // macOS Game Mode (on while a game is in the foreground) defers
            // timers of background processes by ~100 ms, which silently dropped
            // the stream to 9-10 fps with the whole encode path idle.  Screen
            // capture deliveries keep their own clock, so a new frame can claim
            // the lattice slot instead of waiting for a dead timer.  Both paths
            // publish through publishLatticeFrame(), so the frame a tick repeats
            // is always the newest either path has sent.
            let now = monotonicNs()
            frameLock.lock()
            let superseded = pendingFrame != nil
            captureSequence &+= 1
            pendingFrame = CapturedFrame(buffer: frame,
                                         sequence: captureSequence,
                                         capturedNs: captureNow)
            frameLock.unlock()
            if superseded { metrics.notePacedDrop() }
            if publishLatticeFrame(now: now) != nil {
                metrics.notePacerFallback()
            }
        } else {
            encoder.offer(frame, captureNs: captureNow)
        }
    }

    /// Publish the newest captured frame on the shared lattice grid, or repeat
    /// the newest one already published when ScreenCaptureKit has nothing newer.
    ///
    /// The grid, not the caller, decides when a frame may go out: a slot is a
    /// deadline and whoever reaches it first -- the pacer thread or the capture
    /// callback -- publishes it, then the deadline advances by one period.  A
    /// throttled timer therefore cannot starve the stream, a burst of captures
    /// cannot publish faster than the goggles panel, and the two paths can never
    /// show pictures of different ages: whichever repeats sends what the other
    /// just delivered.
    /// Returns nil when no slot is due (or nothing was captured yet), otherwise
    /// whether the frame was a repeat of the previous one.
    @discardableResult
    private func publishLatticeFrame(now: UInt64) -> Bool? {
        frameLock.lock()
        let period = pacerPeriodNs
        guard period > 0 else { frameLock.unlock(); return nil }
        if nextSlotNs != 0 && now < nextSlotNs {
            frameLock.unlock()
            return nil
        }
        var next = (nextSlotNs == 0 ? now : nextSlotNs) &+ UInt64(period)
        if next < now, Double(now &- next) > period * 2 {
            // A long stall (sleep/wake, a system hitch): resynchronise to the
            // next slot instead of firing a burst of catch-up frames.
            next = now &+ UInt64(period)
        }
        nextSlotNs = next
        let newest = pendingFrame
        let frame = newest ?? lastPublishedFrame
        var outOfOrder = false
        if let frame = frame {
            if frame.sequence < lastPublishedSequence { outOfOrder = true }
            lastPublishedSequence = max(lastPublishedSequence, frame.sequence)
            lastPublishedFrame = frame
            pendingFrame = nil
            lastLatticeNs = now
        }
        frameLock.unlock()
        if outOfOrder { metrics.notePacerStale() }
        guard let chosen = frame else { return nil }
        let offerStart = monotonicNs()
        encoder.offer(chosen.buffer, captureNs: chosen.capturedNs, paced: true)
        metrics.notePacerOffer(ns: monotonicNs() - offerStart)
        return newest == nil
    }

    /// Fixed-rate pacing on a dedicated thread.  SCK delivers frames on the
    /// display's own 120 Hz grid, but the goggles panel runs at 100 Hz:
    /// forwarding whatever arrives leaves 8.3/16.7 ms gaps that read as judder
    /// on fast FPV motion.  The pacer keeps only the newest frame and hands it
    /// to the encoder on an exact 1/--fps lattice.  It runs on its own thread so
    /// a slow encode submission can never hold up the capture callback.
    private func startPacer() {
        let rate = options.rate > 0 ? options.rate : Double(max(1, options.fps))
        frameLock.lock()
        pacerStop = false
        pacerPeriodNs = 1_000_000_000.0 / rate
        lastLatticeNs = 0
        lastPacerTickNs = 0
        nextSlotNs = 0
        pendingFrame = nil
        lastPublishedFrame = nil
        frameLock.unlock()
        // Game Mode (macOS turns it on when a game comes to the foreground)
        // deprioritises background processes and defers their timers by ~100 ms:
        // measured here as the pacer waking 9-10 times a second instead of 100,
        // with the whole encode path sitting idle.  A latency-critical activity
        // asks the system not to coalesce ours; the capture-driven fallback in
        // the stream callback keeps frames flowing even if that is ignored.
        pacingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.latencyCritical, .userInitiated],
            reason: "goggles stream pacing")
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            Thread.current.qualityOfService = .userInteractive
            Thread.current.name = "maccap_vt.pacer"
            self.pacerLoop(rate: rate, periodNs: 1_000_000_000.0 / rate)
        }
        pacerThread = thread
        thread.start()
        logLine("pacer: \(fmt(rate, 4)) fps (period \(fmt(1_000_000_000.0 / rate / 1000.0, 3)) ms), newest frame per tick, repeat on idle")
    }

    /// One frame per deadline, newest captured frame first, previous frame if
    /// ScreenCaptureKit has nothing newer.  Sending the previous frame again is
    /// deliberate: the display scans whatever buffer is newest at each vsync, so
    /// a tick without a fresh buffer becomes a held frame *at a time the display
    /// did not choose*.  A repeat keeps the buffer arriving on the lattice.
    ///
    /// Two things make the lattice exact:
    ///   * a time-constraint scheduling policy, so the thread is woken for its
    ///     periodic slot (measured: mach_wait_until on a plain user thread wakes
    ///     1.5 ms late with a 3.6 ms p99 tail; with the policy it is within 30 us);
    ///   * deadlines computed as start + n * period in double precision, because
    ///     the period is fractional (9.992087 ms) and integer rounding would drift.
    private func pacerLoop(rate: Double, periodNs: Double) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func toTicks(_ ns: UInt64) -> UInt64 {
            return ns &* UInt64(timebase.denom) / UInt64(timebase.numer)
        }

        let periodTicks = toTicks(UInt64(periodNs))
        // The SDK marks thread_time_constraint_policy_data_t unavailable, so the
        // four integers are built here and handed to the same Mach call:
        // period, computation, constraint, preemptible (ticks).
        let computationTicks = min(max(periodTicks / 4, 1), toTicks(2_000_000))
        var policy = (UInt32(truncatingIfNeeded: periodTicks),
                      UInt32(truncatingIfNeeded: computationTicks),
                      UInt32(truncatingIfNeeded: min(periodTicks / 2, computationTicks &* 4)),
                      UInt32(0))
        withUnsafeMutablePointer(to: &policy) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: 4) { raw in
                _ = thread_policy_set(mach_thread_self(), 2, raw, 4)
            }
        }

        let start = monotonicNs()
        var tick: UInt64 = 1
        while true {
            frameLock.lock()
            let stop = pacerStop
            frameLock.unlock()
            if stop { break }

            var deadline = start &+ UInt64(periodNs * Double(tick))
            let now = monotonicNs()
            if now > deadline &+ UInt64(periodNs * 2) {
                // A long stall (sleep/wake, a system hitch): resynchronise to the
                // next slot instead of firing a burst of catch-up frames, which
                // the display would coalesce anyway.
                let skipped = UInt64((Double(now - deadline) / periodNs).rounded()) &+ 1
                tick &+= skipped
                deadline = start &+ UInt64(periodNs * Double(tick))
            }
            tick &+= 1
            mach_wait_until(toTicks(deadline))
            if pacerStallMs > 0 { usleep(UInt32(pacerStallMs) * 1000) }

            let wokeNs = monotonicNs()
            frameLock.lock()
            lastPacerTickNs = wokeNs
            frameLock.unlock()
            guard let repeated = publishLatticeFrame(now: wokeNs) else {
                metrics.notePacerTick(hit: false)
                continue
            }
            metrics.notePacerTick(hit: !repeated)
            if repeated { metrics.notePacerRepeat() }
        }
    }

    private func stopPacer() {
        frameLock.lock()
        pacerStop = true
        pendingFrame = nil
        lastPublishedFrame = nil
        frameLock.unlock()
        pacerThread = nil
    }

    /// Cheap content fingerprint of one luma plane (FNV-1a over a 96x54 grid).
    /// Two frames with the same fingerprint carry the same picture as far as the
    /// eye is concerned, so counting the changes tells how many *distinct*
    /// frames per second ScreenCaptureKit is really offering.
    static func contentHash(_ pixelBuffer: CVPixelBuffer) -> UInt64 {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return 0 }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0 }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0 else { return 0 }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 96)
        let stepY = max(1, height / 54)
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var y = 0
        while y < height {
            let row = pixels + y * stride
            var x = 0
            while x < width {
                hash = (hash ^ UInt64(row[x])) &* 0x1000_0000_01b3
                x += stepX
            }
            y += stepY
        }
        return hash
    }

    /// One-shot diagnostic: SCK letterboxes with the configured background colour;
    /// report whether the outer columns of the first frame are black.
    private func inspectLetterboxOnce(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let planeWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let planeHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        guard planeWidth > 64, planeHeight > 0 else { return }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        func columnMax(from start: Int, count: Int) -> Int {
            var maximum = 0
            for y in 0..<planeHeight {
                let row = pixels + y * stride
                for x in start..<(start + count) {
                    maximum = max(maximum, Int(row[x]))
                }
            }
            return maximum
        }
        let leftMax = columnMax(from: 0, count: 32)
        let rightMax = columnMax(from: planeWidth - 32, count: 32)
        let verdict = (leftMax <= 20 && rightMax <= 20) ? "black bars detected" : "no black bars detected"
        logLine("first-frame letterbox check: left 32px maxY=\(leftMax), right 32px maxY=\(rightMax) -> \(verdict)")
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stopPacer()
        logLine("SCStream stopped: \(error.localizedDescription)")
        shutdown.request("SCStream stopped")
    }
}

// MARK: - telemetry and shutdown

final class Telemetry {
    private let metrics: Metrics
    private let fpsTarget: Int
    private var timer: DispatchSourceTimer?

    init(metrics: Metrics, fpsTarget: Int) {
        self.metrics = metrics
        self.fpsTarget = fpsTarget
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "maccap_vt.telemetry"))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let window = metrics.snapshot()
        let totals = metrics.totals()
        guard window.dt > 0 else { return }

        let capturedFps = Double(window.captured) / window.dt
        let encodedFps = Double(window.encoded) / window.dt
        let instantMbps = Double(window.bytes) * 8.0 / window.dt / 1_000_000.0
        let averageMbps = totals.elapsed > 0
            ? Double(totals.bytes) * 8.0 / totals.elapsed / 1_000_000.0 : 0
        let drops = "pace=\(window.pacedDrops) busy=\(window.busyDrops) " +
                    "enc=\(window.encoderDrops) err=\(window.encodeErrors) io=\(window.ioDropped)"

        let paceInfo = window.pacerTicks > 0
            ? " pace=\(window.pacerHits)/\(window.pacerTicks) rep=\(window.pacerRepeats) fb=\(window.pacerFallbacks)" +
              " stale=\(window.pacerStale)" +
              " offer=\(fmt(window.pacerOfferAvgMs, 1))/\(fmt(window.pacerOfferMaxMs, 1))ms" : ""
        let contentInfo = " uniq=\(fmt(Double(window.distinct) / window.dt))fps" +
                          " gapC=\(fmt(window.captureGapMaxMs, 1))ms/\(window.captureGapLong)" +
                          " gapE=\(fmt(window.encodeGapMaxMs, 1))ms/\(window.encodeGapLong)"
        logLine("t=\(fmt(totals.elapsed, 0))s cap=\(fmt(capturedFps))fps enc=\(fmt(encodedFps))fps" + paceInfo + " " +
                "bitrate=\(fmt(instantMbps, 2))Mbps avg=\(fmt(averageMbps, 2))Mbps " +
                "queue=\(window.pendingEncoder)+\(window.pendingIO) dropped[\(drops)] " +
                "lat=\(fmt(window.latencyAvgMs, 1))/\(fmt(window.latencyMaxMs, 1))ms " +
                "send=\(fmt(window.captureToSentAvgMs, 1))/\(fmt(window.captureToSentMaxMs, 1))ms " +
                "kf=\(window.keyframes) idle=\(window.idle)" + contentInfo)
    }

    func finalSummary() -> String {
        let totals = metrics.totals()
        let fps = totals.elapsed > 0 ? Double(totals.encoded) / totals.elapsed : 0
        let capturedFps = totals.elapsed > 0 ? Double(totals.captured) / totals.elapsed : 0
        let averageMbps = totals.elapsed > 0 ? Double(totals.bytes) * 8.0 / totals.elapsed / 1_000_000.0 : 0
        return "final: \(fmt(totals.elapsed))s captured=\(totals.captured) (\(fmt(capturedFps))fps) " +
               "encoded=\(totals.encoded) (\(fmt(fps))fps, target \(fpsTarget)) " +
               "avg=\(fmt(averageMbps, 2))Mbps total=\(fmt(Double(totals.bytes) / 1_000_000.0, 1))MB " +
               "lat=\(fmt(totals.latencyAvgMs, 1))/\(fmt(totals.latencyMaxMs, 1))ms " +
               "send=\(fmt(totals.captureToSentAvgMs, 1))/\(fmt(totals.captureToSentMaxMs, 1))ms " +
               "keyframes=\(totals.keyframes) idle=\(totals.idle) " +
               "dropped[pace=\(totals.pacedDrops) busy=\(totals.busyDrops) " +
               "enc=\(totals.encoderDrops) err=\(totals.encodeErrors) io=\(totals.ioDropped)] " +
               "sent=\(totals.sentFrames) AU/\(fmt(Double(totals.sentBytes) / 1_000_000.0, 2))MB " +
               "reconnects=\(totals.reconnects) disconnects=\(totals.disconnects) stale=\(totals.pacerStale)"
    }
}

final class Shutdown {
    private let lock = NSLock()
    private var started = false
    var onStop: (() -> Void)?

    func request(_ reason: String) {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()
        logLine("shutting down (\(reason))")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.onStop?()
        }
    }
}

// MARK: - main

let options = parseOptions()
/// Print the windows that --window can pick from (run: maccap_vt --list-windows).
func listShareableWindows() {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let list = ScreenCapture.candidates(in: content)
            logLine("windows available to --window (\(list.count), largest first):")
            for window in list {
                logLine("  " + ScreenCapture.describe(window))
            }
        } catch {
            logLine("could not list windows: \(error.localizedDescription)")
        }
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 15)
}

if options.listWindows {
    listShareableWindows()
    exit(0)
}

let metrics = Metrics()
let gate = RateGate(fps: options.fps)
let shutdown = Shutdown()

if options.test {
    logLine("mode=test (synthetic frames) \(options.width)x\(options.height) NV12 codec=\(options.codec.rawValue) fps=\(options.fps) " +
            "bitrate=\(fmt(options.bitrateMbps, 1))Mbps keyframe=\(fmt(options.keyframeSeconds, 2))s " +
            "duration=\(fmt(options.duration, 0))s")
} else {
    logLine("mode=capture \(options.width)x\(options.height) NV12 codec=\(options.codec.rawValue) fps=\(options.fps) " +
            "bitrate=\(fmt(options.bitrateMbps, 1))Mbps keyframe=\(fmt(options.keyframeSeconds, 2))s " +
            "duration=\(fmt(options.duration, 0))s pace=\(options.pace ? "on" : "off")")
}

let sender = StreamSender(host: options.host, port: options.port, metrics: metrics)
let osd = options.osd ? OSDOverlay(dumpPath: options.osdDumpPath) : nil
if osd != nil {
    logLine("osd: fps/latency badge in the bottom-right corner of the video")
}
let encoder = VideoEncoder(options: options, metrics: metrics, sender: sender, gate: gate, osd: osd)
sender.onConnected = { encoder.requestKeyframe() }
do {
    try encoder.start()
} catch {
    logLine("encoder setup failed: \(error.localizedDescription)")
    exit(1)
}

var testSource: TestFrameSource?
var capture: ScreenCapture?

if options.test {
    do {
        testSource = try TestFrameSource(width: options.width, height: options.height,
                                         fps: options.fps, encoder: encoder, metrics: metrics)
    } catch {
        logLine("test frame source setup failed: \(error.localizedDescription)")
        exit(1)
    }
} else {
    capture = ScreenCapture(options: options, encoder: encoder, metrics: metrics, shutdown: shutdown)
}

let telemetry = Telemetry(metrics: metrics, fpsTarget: options.fps)

shutdown.onStop = {
    testSource?.stop()
    capture?.stop()
    encoder.finish()
    sender.finish()
    telemetry.stop()
    logLine(telemetry.finalSummary())
    exit(0)
}

telemetry.start()
if let testSource = testSource {
    testSource.start()
} else if let capture = capture {
    Task {
        do {
            try await capture.start()
        } catch {
            logLine("screen capture setup failed: \(error.localizedDescription)")
            logLine("grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording")
            exit(1)
        }
    }
}

if options.duration > 0 {
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + options.duration) {
        shutdown.request("duration \(fmt(options.duration, 1))s reached")
    }
}

// Ctrl-C / SIGTERM: clean stop, flush and final summary.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler { shutdown.request("SIGINT") }
sigintSource.resume()
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler { shutdown.request("SIGTERM") }
sigtermSource.resume()

RunLoop.main.run()
