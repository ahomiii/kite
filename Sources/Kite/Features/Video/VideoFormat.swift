import Foundation

enum VideoFormat: String, CaseIterable {
    case automatic = "Automatic"
    case mp4 = "MP4", mov = "MOV", mkv = "MKV"
    case m4a = "M4A", mp3 = "MP3", wav = "WAV", flac = "FLAC"

    static func choices(for tracks: VideoTracks) -> [Self] {
        tracks == .audio ? [.automatic, .m4a, .mp3, .wav, .flac] : [.automatic, .mp4, .mov, .mkv]
    }

    /// Normalize yt-dlp codec identifiers (e.g. "avc1.640028", "mp4a.40.2")
    /// and ffprobe codec names ("h264", "aac") to one canonical form.
    static func canonicalCodec(_ raw: String?) -> String {
        guard let raw else { return "" }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty || value == "none" || value == "unknown" { return "" }
        if value.hasPrefix("avc") || value.hasPrefix("h264") || value == "x264" { return "h264" }
        if value.hasPrefix("hev") || value.hasPrefix("hvc") || value.hasPrefix("h265") || value.hasPrefix("hevc") { return "hevc" }
        if value.hasPrefix("av01") || value.hasPrefix("av1") { return "av1" }
        if value.hasPrefix("vp09") || value.hasPrefix("vp9") { return "vp9" }
        if value.hasPrefix("vp08") || value.hasPrefix("vp8") { return "vp8" }
        if value.hasPrefix("mp4v") || value.hasPrefix("mpeg4") { return "mpeg4" }
        if value == "mp4a.69" || value == "mp4a.6b" || value.hasPrefix("mp3") { return "mp3" }
        if value.hasPrefix("mp4a") || value.hasPrefix("aac") { return "aac" }
        if value.hasPrefix("alac") { return "alac" }
        if value.hasPrefix("opus") { return "opus" }
        if value.hasPrefix("vorbis") { return "vorbis" }
        if value.hasPrefix("flac") { return "flac" }
        if value.hasPrefix("ec-3") || value.hasPrefix("eac3") { return "eac3" }
        if value.hasPrefix("ac-3") || value.hasPrefix("ac3") { return "ac3" }
        if value.hasPrefix("prores") { return "prores" }
        if value.hasPrefix("mjpeg") { return "mjpeg" }
        if value.hasPrefix("pcm_") { return value }
        return value
    }

    /// Byte estimates multiply durations and bitrates the site supplies (extractor JSON,
    /// HLS/DASH manifests). A hostile value pushes the product past Int64 or to infinity,
    /// and `Int64(_:)` traps on those, which would crash Kite while it only shows a size.
    /// Estimates saturate instead.
    static func estimateBytes(_ value: Double) -> Int64 {
        guard !value.isNaN, value > 0 else { return 0 }
        return value < 1e18 ? Int64(value.rounded()) : 1_000_000_000_000_000_000
    }

    /// Saturating sum of two byte counts (site-supplied file sizes can be near Int64.max).
    static func addBytes(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    static func videoBitrateKbps(forHeight height: Int?) -> Int {
        guard let h = height, h > 0 else { return 8000 }
        if h <= 360 { return 1800 }
        if h <= 480 { return 3000 }
        if h <= 720 { return 6000 }
        if h <= 1080 { return 9000 }
        if h <= 1440 { return 16000 }
        return 24000
    }

    func videoCodecCompatible(_ codec: String) -> Bool {
        let c = Self.canonicalCodec(codec)
        switch self {
        case .mov: return ["h264", "hevc", "mpeg4", "prores", "mjpeg"].contains(c)
        case .mp4: return ["h264", "hevc", "mpeg4", "av1", "vp9"].contains(c)
        case .mkv, .automatic: return true
        default: return false
        }
    }

    func audioCodecCompatible(_ codec: String) -> Bool {
        let c = Self.canonicalCodec(codec)
        if c.isEmpty { return true }
        switch self {
        case .mp4, .mov: return ["aac", "alac", "mp3", "ac3", "eac3"].contains(c)
        case .m4a: return ["aac", "alac"].contains(c)
        case .mp3: return c == "mp3"
        case .flac: return c == "flac"
        case .wav: return false
        case .mkv, .automatic: return true
        }
    }

    /// yt-dlp selector clauses that prefer natively compatible codecs so Kite
    /// can stream-copy without slow re-encoding whenever the site offers them.
    var preferredVideoFilter: String? {
        switch self {
        case .mov: return "[vcodec~='^(?:avc|h264|hev|hvc|h265|mp4v|prores|mjpeg)']"
        case .mp4: return "[vcodec~='^(?:avc|h264|hev|hvc|h265|av01|av1|mp4v|vp0?9)']"
        default: return nil
        }
    }

    var preferredAudioFilter: String? {
        switch self {
        case .mp4, .mov: return "[acodec~='^(?:mp4a|aac|alac|mp3|ac-?3|ec-?3|eac3)']"
        case .m4a: return "[acodec~='^(?:mp4a|aac|alac)']"
        case .mp3: return "[acodec~='^mp3']"
        case .flac: return "[acodec~='^flac']"
        default: return nil
        }
    }

    func predictedExtension(tracks: VideoTracks, video: String, audio: String) -> String {
        output(tracks: tracks, video: Self.canonicalCodec(video), audio: Self.canonicalCodec(audio)).ext
    }

    func needsTranscode(tracks: VideoTracks, video: String, audio: String) -> Bool {
        let v = Self.canonicalCodec(video), a = Self.canonicalCodec(audio)
        switch self {
        case .automatic, .mkv: return false
        case .mp4, .mov:
            let videoTranscode = tracks != .audio && !v.isEmpty && !videoCodecCompatible(v)
            let audioTranscode = tracks == .both && !a.isEmpty && !audioCodecCompatible(a)
            return videoTranscode || audioTranscode
        case .m4a, .mp3, .flac:
            return !audioCodecCompatible(a)
        case .wav:
            return true
        }
    }

    /// Estimate finished file size accounting for stream copy vs transcoding.
    func estimatedOutputBytes(tracks: VideoTracks, videoBytes: Int64?, audioBytes: Int64?,
                              videoCodec: String, audioCodec: String, height: Int?, duration: Double?) -> (bytes: Int64, exact: Bool)? {
        let v = Self.canonicalCodec(videoCodec), a = Self.canonicalCodec(audioCodec)
        func kbpsBytes(_ kbps: Double) -> Int64? {
            guard let duration, duration > 0 else { return nil }
            return Self.estimateBytes(kbps * 1000.0 / 8.0 * duration)
        }
        switch tracks {
        case .audio:
            switch self {
            case .wav:
                guard let duration, duration > 0 else { return nil }
                // 48 kHz * 2 ch * 24-bit PCM = 288,000 bytes/s
                return (Self.estimateBytes(duration * 288_000.0), false)
            case .mp3 where !audioCodecCompatible(a):
                return kbpsBytes(245).map { ($0, false) } ?? audioBytes.map { ($0, false) }
            case .m4a where !audioCodecCompatible(a):
                return kbpsBytes(256).map { ($0, false) } ?? audioBytes.map { ($0, false) }
            case .flac where !audioCodecCompatible(a):
                return kbpsBytes(850).map { ($0, false) } ?? audioBytes.map { ($0, false) }
            default:
                return audioBytes.map { ($0, true) }
            }
        case .video:
            if (self == .mp4 || self == .mov), !v.isEmpty, !videoCodecCompatible(v) {
                return kbpsBytes(Double(Self.videoBitrateKbps(forHeight: height))).map { ($0, false) } ?? videoBytes.map { ($0, false) }
            }
            return videoBytes.map { ($0, true) }
        case .both:
            let outVideo: (Int64, Bool)? = {
                if (self == .mp4 || self == .mov), !v.isEmpty, !videoCodecCompatible(v) {
                    return kbpsBytes(Double(Self.videoBitrateKbps(forHeight: height))).map { ($0, false) } ?? videoBytes.map { ($0, false) }
                }
                return videoBytes.map { ($0, true) }
            }()
            let outAudio: (Int64, Bool)? = {
                if (self == .mp4 || self == .mov), !a.isEmpty, !audioCodecCompatible(a) {
                    return kbpsBytes(256).map { ($0, false) } ?? audioBytes.map { ($0, false) }
                }
                return audioBytes.map { ($0, true) }
            }()
            switch (outVideo, outAudio) {
            case let (v?, a?): return (Self.addBytes(v.0, a.0), v.1 && a.1)
            case let (v?, nil): return v
            case let (nil, a?): return a
            case (nil, nil): return nil
            }
        }
    }

    /// Keep every selected stream at its original quality when the container
    /// supports it. Convert only incompatible tracks for an explicit format.
    func output(tracks: VideoTracks, video: String, audio: String, height: Int? = nil) -> (ext: String, codecs: [String]) {
        let copy = ["-c", "copy"]
        let v = Self.canonicalCodec(video), a = Self.canonicalCodec(audio)
        if self == .automatic {
            if tracks == .audio {
                let ext = ["aac": "m4a", "alac": "m4a", "mp3": "mp3", "opus": "ogg", "vorbis": "ogg", "flac": "flac"][a] ?? "mka"
                return (ext, copy)
            }
            let mp4 = ["h264", "hevc", "av1", "mpeg4"].contains(v)
                && (tracks == .video || ["", "aac", "alac", "mp3", "ac3", "eac3"].contains(a))
            return (mp4 ? "mp4" : "mkv", copy)
        }
        let ext = rawValue.lowercased()
        switch self {
        case .mp4, .mov:
            let compatible = videoCodecCompatible(v)
            let bitrate = "\(Self.videoBitrateKbps(forHeight: height))k"
            var codecs = compatible ? ["-c:v", "copy"] : ["-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", bitrate]
            if v == "hevc" { codecs += ["-tag:v", "hvc1"] }
            if tracks == .both && !a.isEmpty {
                codecs += audioCodecCompatible(a) ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "256k"]
            }
            return (ext, codecs)
        case .m4a: return (ext, audioCodecCompatible(a) ? copy : ["-c:a", "aac", "-b:a", "256k"])
        case .mp3: return (ext, audioCodecCompatible(a) ? copy : ["-c:a", "libmp3lame", "-q:a", "0"])
        case .wav: return (ext, ["-c:a", "pcm_s24le"])
        case .flac: return (ext, audioCodecCompatible(a) ? copy : ["-c:a", "flac"])
        case .mkv, .automatic: return (ext, copy)
        }
    }
}
