import SwiftUI
import AVKit
import AVFoundation
import CoreMedia
import Combine
import UIKit
import AetherEngine

// MARK: - Engine abstraction
//
// Wamda has two playback engines:
//
// 1. Native (AVPlayerViewController) — the fast path for streams Apple
//    already handles: HLS, MP4/MOV with H.264/HEVC, Dolby Vision
//    Profile 5 / 8.1, E-AC-3 Atmos. System UI, system HDR handling.
//
// 2. Remux (AetherEngine 7.86.0) — FFmpeg demux + VideoToolbox decode +
//    AVPlayer presentation. This is the priority engine for heavy 4K UHD
//    remux files: MKV, Dolby Vision Profile 7 (FEL folded into the
//    Profile 8.1 RPU via the DolbyVisionFelCurves trait), HDR10/HLG,
//    TrueHD/DTS/DTS-HD decoded internally and downmixed for TV speakers
//    (Rakan's LG C2 does not decode DTS), PGS/ASS subtitles.
//
// Unlike VLCKit/libmpv, AetherEngine keeps Apple's Dolby Vision / HDR /
// Match Content handling intact instead of tone-mapping around it.
// See SPEC.md → Remux support for the full matrix and licensing notes.

enum PlayerEngineKind: String, CaseIterable, Identifiable {
    case native   // AVPlayer — HLS/MP4, DV P5/P8.1, E-AC-3 Atmos
    case remux    // AetherEngine — MKV/remux, DV P7, TrueHD/DTS, PGS
    var id: String { rawValue }

    var other: PlayerEngineKind { self == .native ? .remux : .native }
}

/// Everything an engine needs to start playback.
struct PlaybackRequest: Identifiable, Hashable {
    var id: String { stream.id + "|" + videoID }
    var stream: AddonStream
    var title: String
    var subtitleLine: String = ""
    var type: String
    var videoID: String
    /// Title id (for Trakt identity + continue-watching); defaults to
    /// the video id for movies.
    var metaID: String? = nil
    var poster: String? = nil
    /// Clearlogo artwork (meta `logo`) for the pause overlay
    /// and pre-playback loading screen; nil = title text.
    /// DetailView plumbing: pass `meta.logo` here.
    var logo: String? = nil
    /// Backdrop artwork (meta `background`) for the
    /// pre-playback loading screen; nil = poster fallback.
    /// DetailView plumbing: pass `meta.background` here.
    var backdrop: String? = nil
    /// Resume position in seconds (from local/Trakt progress × runtime),
    /// seeded into the engine on first load.
    var resumeSeconds: Double = 0
    var subtitles: [AddonSubtitle] = []
    /// Genres for viewing statistics.
    var genres: [String] = []
    /// Trailer playback: no progress/watched/Trakt/stats recording.
    var isTrailer: Bool = false
    /// A next episode exists, so تخطي النهاية can jump straight to it.
    var hasNextEpisode: Bool = false
    /// A previous episode exists (player previous-episode control).
    var hasPreviousEpisode: Bool = false
    /// Subtitle file chosen in اختيار ملف الترجمة (remembered per
    /// title); nil = automatic preferred-language sync.
    var preferredSubtitleURL: String? = nil
    /// Build 48: the exact per-episode subtitle-memory
    /// key the sources page used, so a manual pick (or
    /// «تلقائي») inside the player writes the SAME key
    /// DetailView restores from. Nil = metaID key.
    var subtitleMemoryKey: String? = nil
    var preferredSubtitleTrackName: String? = nil
    /// Original dialogue language (ISO code, e.g. "ja"),
    /// when the metadata knows it; nil = unknown, and
    /// original-audio preference simply does not apply.
    var originalLanguageCode: String? = nil
    /// Build 58: next episode had no same source as the
    /// previous one, so the next-best source was chosen
    /// automatically; player shows «تم تغيير المصدر».
    var sourceChangedNotice: Bool = false

    /// Canonical content type. Add-ons spell series as
    /// tv/show/tvshow and movie as film; every player gate
    /// (skip badge, chapters, episode controls) must see
    /// one spelling or a "tv" episode silently loses its
    /// تخطي المقدمة badge. Canonicalized on init below and
    /// re-derived here so a later mutation cannot reopen
    /// the hole.
    var canonicalType: String {
        AddonResource.canonicalType(type)
    }
    var isSeries: Bool { canonicalType == "series" }

    init(stream: AddonStream,
         title: String,
         subtitleLine: String = "",
         type: String,
         videoID: String,
         metaID: String? = nil,
         poster: String? = nil,
         logo: String? = nil,
         backdrop: String? = nil,
         resumeSeconds: Double = 0,
         subtitles: [AddonSubtitle] = [],
         genres: [String] = [],
         isTrailer: Bool = false,
         hasNextEpisode: Bool = false,
         hasPreviousEpisode: Bool = false,
         preferredSubtitleURL: String? = nil,
         subtitleMemoryKey: String? = nil,
         preferredSubtitleTrackName: String? = nil,
         originalLanguageCode: String? = nil,
         sourceChangedNotice: Bool = false) {
        self.stream = stream
        self.title = title
        self.subtitleLine = subtitleLine
        self.type = AddonResource.canonicalType(type)
        self.videoID = videoID
        self.metaID = metaID
        self.poster = poster
        self.logo = logo
        self.backdrop = backdrop
        self.resumeSeconds = resumeSeconds
        self.subtitles = subtitles
        self.genres = genres
        self.isTrailer = isTrailer
        self.hasNextEpisode = hasNextEpisode
        self.hasPreviousEpisode = hasPreviousEpisode
        self.preferredSubtitleURL = preferredSubtitleURL
        self.subtitleMemoryKey = subtitleMemoryKey
        self.preferredSubtitleTrackName =
            preferredSubtitleTrackName
        self.originalLanguageCode = originalLanguageCode
        self.sourceChangedNotice = sourceChangedNotice
    }
}

/// Live playback statistics for the overlay. Values the engine cannot
/// measure directly are labelled estimates in the UI.
struct PlaybackStats: Equatable {
    var bitrateMbps: Double? = nil
    var bitrateIsEstimate: Bool = true
    var resolutionLabel: String = ""
    var codecLabel: String = ""
    var hdrLabel: String = ""
    /// DV profile + FEL handling, for screenshot verification.
    var dvDetailLabel: String = ""
    var bufferSeconds: Double? = nil
    var droppedFrames: Int? = nil
}

/// Finite/clamped numeric guard: engine clocks, parsed stream
/// facts and stored settings can all carry NaN/inf, and
/// Int(NaN) traps. Every time/fraction/speed entering state
/// or a label goes through here.
func wamdaFinite(_ value: Double, fallback: Double = 0) -> Double {
    value.isFinite ? value : fallback
}
func wamdaClamped(_ value: Double, _ low: Double,
                  _ high: Double, fallback: Double = 0) -> Double {
    min(max(wamdaFinite(value, fallback: fallback), low), high)
}

/// Language-code matching for audio/subtitle preferences.
/// Add-on and container metadata spell languages many ways
/// ("ar", "ara", "ar-SA", "Arabic", "العربية"), so match on
/// whole tokens / known aliases — never a raw substring, which
/// matched "ar" inside unrelated words. "original" means the
/// viewer asked us NOT to force a language, so it matches
/// nothing here; explicit user picks bypass this check.
func wamdaLanguageMatches(_ candidate: String?,
                          preferred: String) -> Bool {
    // Region suffixes ("en-US", "pt-BR") match on the
    // base language; original-language codes arrive in
    // ISO 639-1, 639-2 or plain-name spellings, so each
    // known language matches on any of its spellings.
    let pref = preferred.lowercased()
        .split(whereSeparator: { !$0.isLetter })
        .first.map(String.init) ?? ""
    guard pref != "original", !pref.isEmpty,
          let candidate else { return false }
    let groups: [[String]] = [
        ["ar", "ara", "arab", "arabic", "العربية", "عربي"],
        ["en", "eng", "english"],
        ["ja", "jpn", "japanese"],
        ["ko", "kor", "korean"],
        ["zh", "zho", "chi", "chinese", "mandarin",
         "cantonese"],
        ["hi", "hin", "hindi"],
        ["fr", "fra", "fre", "french"],
        ["de", "deu", "ger", "german"],
        ["es", "spa", "spanish", "castilian"],
        ["it", "ita", "italian"],
        ["pt", "por", "portuguese"],
        ["ru", "rus", "russian"],
        ["tr", "tur", "turkish"],
        ["nl", "nld", "dut", "dutch"],
        ["sv", "swe", "swedish"],
        ["da", "dan", "danish"],
        ["no", "nor", "norwegian", "nb", "nn"],
        ["fi", "fin", "finnish"],
        ["pl", "pol", "polish"],
        ["cs", "ces", "cze", "czech"],
        ["hu", "hun", "hungarian"],
        ["el", "ell", "gre", "greek"],
        ["he", "heb", "hebrew"],
        ["th", "tha", "thai"],
        ["vi", "vie", "vietnamese"],
        ["id", "ind", "indonesian"],
        ["ms", "msa", "may", "malay"],
        ["fa", "fas", "per", "persian", "farsi"],
        ["ur", "urd", "urdu"],
        ["bn", "ben", "bengali"],
        ["ta", "tam", "tamil"],
        ["te", "tel", "telugu"],
        ["ml", "mal", "malayalam"],
        ["kn", "kan", "kannada"],
        ["mr", "mar", "marathi"],
        ["pa", "pan", "punjabi"],
        ["uk", "ukr", "ukrainian"],
        ["ro", "ron", "rum", "romanian"],
        ["bg", "bul", "bulgarian"],
        ["hr", "hrv", "croatian"],
        ["sr", "srp", "serbian"],
        ["sk", "slk", "slovak"],
        ["sl", "slv", "slovenian"],
        ["lt", "lit", "lithuanian"],
        ["lv", "lav", "latvian"],
        ["et", "est", "estonian"]
    ]
    let aliases = Set(groups.first { $0.contains(pref) }
                      ?? [pref])
    let tokens = candidate.lowercased()
        .split(whereSeparator: { !$0.isLetter })
        .map(String.init)
    return tokens.contains { aliases.contains($0) }
}

enum SleepTimerOption: Equatable {
    case off
    case minutes(Int)
    case endOfEpisode

    var next: SleepTimerOption {
        switch self {
        case .off: return .minutes(15)
        case .minutes(15): return .minutes(30)
        case .minutes(30): return .minutes(45)
        case .minutes(45): return .minutes(60)
        case .minutes(60): return .minutes(90)
        case .minutes(90): return .endOfEpisode
        default: return .off
        }
    }
}

enum PlayerEngineSelector {
    /// Containers AVPlayer handles well natively.
    private static let nativeExtensions: Set<String> = ["m3u8", "mp4", "mov", "m4v"]
    /// Containers that need the remux engine.
    private static let remuxExtensions: Set<String> = [
        "mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mpg", "mpeg", "3gp", "iso"
    ]
    /// Title/description hints that a stream needs the remux engine
    /// even when the URL hides the container (common with debrid-style
    /// direct links) or wraps it in MP4/MOV. AVPlayer cannot decode
    /// TrueHD, any DTS flavour, or FLAC-in-MP4 reliably, cannot show
    /// PGS bitmap subtitles, has no AV1/VP9 hardware decode on
    /// current Apple TV, and cannot present Dolby Vision Profile 7
    /// (UHD Blu-ray FEL) — AetherEngine handles all of these, so any
    /// of these hints wins over a native-looking extension. Generic
    /// "DV"/"HDR" alone does NOT force remux: a DV P5/P8.1 WEB-DL
    /// MP4 is exactly AVPlayer's fast path, and a real P7 remux
    /// virtually always also says REMUX/BluRay/TrueHD/FEL.
    private static let remuxHints: [String] = [
        "remux", "bdremux", "truehd", "true hd", " dts", "dts-", "dts ", " pgs ", "pgs ",
        "profile 7", "dv p7", "p7 fel", " fel ", "bluray", "blu-ray",
        "uhd bd", " flac ", " av1 ", " vp9 ", " mkv ", " m2ts "
    ]

    static func select(
        for stream: AddonStream,
        preference: PlayerPreference
    ) -> PlayerEngineKind {
        switch preference {
        case .native: return .native
        case .wideCompat: return .remux
        case .externalInfuse:
            // DetailView intercepts this preference and opens Infuse
            // instead of PlayerView. If PlayerView is reached anyway
            // (e.g. Infuse unavailable), the remux engine is the
            // closest internal equivalent.
            return .remux
        case .auto:
            guard let urlString = stream.url,
                  let url = URL(string: urlString),
                  ["http", "https"].contains(
                      url.scheme?.lowercased() ?? "")
            else { return .remux }
            let ext = url.pathExtension.lowercased()
            if ext == "m3u8" { return .native }          // HLS → AVPlayer
            if remuxExtensions.contains(ext) { return .remux }
            // Debrid links often hide the container in the path/query
            // (…/dl/<token>?file=Movie.mkv) or only in the stream
            // title, so search the decoded URL plus name/title/
            // description for a remux container anywhere.
            let decodedURL = urlString.removingPercentEncoding
                ?? urlString
            let hintText = " " + ([stream.name, stream.title,
                                   stream.description]
                .compactMap { $0 } + [decodedURL])
                .joined(separator: " ").lowercased() + " "
            for remuxExt in remuxExtensions
            where hintText.contains(".\(remuxExt)") {
                return .remux
            }
            if remuxHints.contains(where: { hintText.contains($0) }) {
                return .remux
            }
            // Parsed title facts (StreamRanking): a labelled remux or
            // TrueHD/DTS audio track needs AetherEngine even inside
            // MP4/MOV; a very large file is a remux in all but name.
            let info = StreamParser.parse(stream)
            let audio = info.audioLabel.lowercased()
            if info.isRemux || audio.contains("truehd")
                || audio.contains("dts") {
                return .remux
            }
            if let sizeGB = info.sizeGB, sizeGB.isFinite,
               sizeGB >= 25 {
                return .remux
            }
            if nativeExtensions.contains(ext) { return .native }
            // Unknown container with no extension: direct-file links are
            // usually MKV remuxes, and remux playback is the priority.
            // PlayerView falls back to AVPlayer if this load fails.
            return .remux
        }
    }
}

// MARK: - External player (Infuse)

/// Opens a stream in Infuse via its documented x-callback-url API
/// (Firecore support: "API for Third-Party Apps & Services", available
/// on Apple TV with Infuse 8.4.7+):
///   infuse://x-callback-url/play?url=<encoded>&position=<seconds>
///     &filename=<name>&sub=<encoded subtitle URL>
///     &x-success=wamda://success&x-error=wamda://error
///
/// Honest limitations:
/// - Add-on proxy headers (behaviorHints.proxyHeaders) cannot be passed
///   through the URL API, so streams that require custom headers may
///   fail in Infuse while working in Wamda's internal engines.
/// - Progress bridges through Trakt, not the URL API: Infuse scrobbles
///   to Trakt (same account in both apps; two-way sync in Infuse needs
///   Infuse Pro) and Wamda pulls it back on return. Matching depends
///   on IMDb/TMDB ids being present on the title.
/// - Infuse must be installed on the Apple TV.
enum ExternalPlayerService {
    static var isInfuseAvailable: Bool {
        guard let url = URL(string: "infuse://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// Builds the Infuse play URL with every query value percent-encoded.
    /// Warning callers must show BEFORE opening Infuse when the
    /// stream needs proxy headers (they cannot be forwarded).
    static func headersWarning(hasProxyHeaders: Bool) -> String? {
        hasProxyHeaders
            ? "هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل Wamda الداخلي يدعمها."
            : nil
    }

    static func infuseURL(
        streamURL: String,
        positionSeconds: Int? = nil,
        filename: String? = nil,
        subtitleURL: String? = nil,
        durationSeconds: Int? = nil,
        hasProxyHeaders: Bool = false
    ) -> URL? {
        // hasProxyHeaders cannot be forwarded; it is accepted so
        // callers surface headersWarning instead of silently
        // handing Infuse a stream that will 403.
        _ = hasProxyHeaders
        guard let parsed = URL(string: streamURL),
              ["http", "https"].contains(
                  parsed.scheme?.lowercased() ?? "")
        else { return nil }
        var pairs: [(String, String)] = [("url", streamURL)]
        if let positionSeconds, positionSeconds > 0 {
            // Clamp: never resume at/past the credits or beyond
            // a sane runtime; >=95% restarts from the beginning.
            var position = min(positionSeconds, 12 * 3600)
            if let durationSeconds, durationSeconds > 0 {
                if Double(position)
                    >= Double(durationSeconds) * 0.95 {
                    position = 0
                } else {
                    position = min(position,
                                   max(durationSeconds - 10, 0))
                }
            }
            if position > 0 {
                pairs.append(("position", String(position)))
            }
        }
        if let filename, !filename.isEmpty {
            pairs.append(("filename",
                          String(filename.prefix(200))))
        }
        if let subtitleURL, !subtitleURL.isEmpty {
            pairs.append(("sub", subtitleURL))
        }
        pairs.append(("x-success", "wamda://success"))
        pairs.append(("x-error", "wamda://error"))

        let query = pairs
            .map { "\($0.0)=\(percentEncode($0.1))" }
            .joined(separator: "&")
        return URL(string: "infuse://x-callback-url/play?\(query)")
    }

    /// Opens Infuse. Returns false when Infuse is not installed or the
    /// system refused the URL, so the caller can explain in Arabic.
    @MainActor
    static func openInInfuse(
        streamURL: String,
        positionSeconds: Int? = nil,
        filename: String? = nil,
        subtitleURL: String? = nil,
        durationSeconds: Int? = nil,
        hasProxyHeaders: Bool = false
    ) async -> Bool {
        guard isInfuseAvailable,
              let url = infuseURL(
                streamURL: streamURL,
                positionSeconds: positionSeconds,
                filename: filename,
                subtitleURL: subtitleURL,
                durationSeconds: durationSeconds,
                hasProxyHeaders: hasProxyHeaders)
        else { return false }
        return await UIApplication.shared.open(url)
    }

    private static func percentEncode(_ value: String) -> String {
        // Encode everything that could break the query string, including
        // characters URLComponents leaves alone (&, =, +, ?, #).
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}


// MARK: - Skip segments (المقدمة / الملخص / النهاية)

enum SkipSegmentKind: String, Hashable {
    case recap    // الملخص — previously on
    case intro    // المقدمة — opening titles
    case outro    // النهاية — credits
}

/// A resolved skip segment for the current playback.
/// Detection priority: stream chapter/metadata markers, then learned
/// per-show timings, then sensible defaults. `isDefault` segments are
/// only ever offered as a manual button — auto-skip never guesses.
struct SkipSegment: Equatable {
    /// Where the timing came from. Only `.chapter` timings are
    /// ground truth worth learning from: learning from a
    /// `.default` guess (or re-learning a `.learned` mark)
    /// poisons the per-show marks with our own assumptions.
    enum Source: Equatable { case chapter, learned, `default` }
    var kind: SkipSegmentKind
    /// Button shows while currentTime is inside [windowStart, windowEnd).
    var windowStart: Double
    var windowEnd: Double
    /// Seek destination when skipped (outro: near the very end).
    var targetSeconds: Double
    var source: Source = .default
    var isDefault: Bool { source == .default }
}

// MARK: - Player chrome layout + seek previews + remote presses
//
// One geometry for the slim glass control bar so the host's skip
// pill can sit DIRECTLY above the bar's right edge and the
// audio / subtitles / source row directly below it, all sharing
// the same centred column width.
enum PlayerChromeLayout {
    static let barMaxWidth: CGFloat = 1540
    static let barHeight: CGFloat = 212
    static let belowRowHeight: CGFloat = 46
    static let belowRowSpacing: CGFloat = 10
    static let bottomPadding: CGFloat = 40
    /// Skip pill bottom inset while the bar is on screen: exactly
    /// one small gap above the bar's top edge.
    static var skipBottomPaddingVisible: CGFloat {
        bottomPadding + belowRowHeight + belowRowSpacing
            + barHeight + 12
    }
    /// Skip pill bottom inset while the bar is hidden (platform
    /// position, low in the corner); it glides up over the bar
    /// when any remote press brings the bar back.
    static let skipBottomPaddingHidden: CGFloat = 52
}

/// Seek-preview thumbnails (build 43, item 14).
///
/// Source order: the engine's session-cache still first
/// (`scrubPreviewFrame` — bytes the session already holds,
/// so single-connection debrid links work and no second
/// connection competes with playback), then a silent
/// `FrameExtractor.thumbnail` fallback for positions the
/// cache does not hold. Any failure is a time-only bubble;
/// scrubbing itself never waits on or breaks over a still.
///
/// Bandwidth discipline (single-connection sources): one
/// request at a time, latest target only, 120 ms debounce,
/// NO prefetch, and the extractor (a second demuxer) is
/// disabled for the session after two nil answers instead
/// of retrying against a refusing origin on every press.
/// The extractor is created lazily, never before the first
/// frame, and its lifetime is tied to the engine surface
/// generation: a surface remount (audio-switch recovery /
/// fresh engine) shuts the old extractor down and clears
/// every cached frame, so no still from a dead session can
/// land on the new one.
@MainActor
final class SeekThumbnailProvider: ObservableObject {
    @Published private(set) var image: CGImage?
    /// Actual presentation time of `image` (the session
    /// still reports its own; the extractor fallback is
    /// labelled with the requested time). The bubble hides
    /// the frame when this drifts too far from the target.
    @Published private(set) var imageTime: Double?

    private weak var engine: AetherEngine?
    private var surfaceGeneration: Int?
    private var firstFrameReady = false
    private var extractor: FrameExtractor?
    private var extractorFailures = 0
    private var extractorDisabled = false
    private var cache: [Int: (image: CGImage, time: Double)] = [:]
    private var task: Task<Void, Never>?
    private var generation = 0
    private var cancelFlag: ThumbnailCancelFlag?

    nonisolated init() {}

    /// Bind to the engine surface. Called on appear, on
    /// first frame, and before each scrub request; cheap
    /// and idempotent for the same generation. A new
    /// generation retires the old extractor + frames.
    func attach(engine: AetherEngine?,
                surfaceGeneration: Int,
                firstFrameReady: Bool) {
        if self.surfaceGeneration != surfaceGeneration {
            self.surfaceGeneration = surfaceGeneration
            retireExtractor()
            cache = [:]
            image = nil
            imageTime = nil
            extractorFailures = 0
            extractorDisabled = false
            generation += 1
            task?.cancel()
            task = nil
            cancelFlag?.cancel()
            cancelFlag = nil
        }
        self.engine = engine
        if firstFrameReady { self.firstFrameReady = true }
    }

    /// Request the frame at `time`. `tolerance`/`direction`/
    /// `step` are kept for call-site compatibility; the
    /// session still is keyframe-accurate enough for the
    /// bubble and prefetch is deliberately gone (above).
    func request(time: Double, tolerance: Double,
                 direction: Double, step: Double) {
        guard firstFrameReady, engine != nil,
              time.isFinite, time >= 0 else { return }
        generation += 1
        let token = generation
        cancelFlag?.cancel()
        let flag = ThumbnailCancelFlag()
        cancelFlag = flag
        let bucket = Self.bucket(for: time)
        if let cached = cache[bucket] {
            image = cached.image
            imageTime = cached.time
            task?.cancel()
            task = nil
            return
        }
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            // Debounce: rapid scrub presses coalesce for
            // 120 ms; only the latest target decodes.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, token == self.generation
            else { return }
            await self.loadFrame(at: time, bucket: bucket,
                                 token: token, flag: flag)
        }
    }

    /// Scrub ended / surface going away: drop in-flight
    /// work and the shown frame. The extractor itself is
    /// retired on generation change / detach, not here —
    /// recreating it per scrub would reopen the demuxer.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        cancelFlag?.cancel()
        cancelFlag = nil
        image = nil
        imageTime = nil
    }

    /// Presentation teardown: extractor shutdown is final.
    func detach() {
        cancel()
        retireExtractor()
        engine = nil
        surfaceGeneration = nil
        firstFrameReady = false
        cache = [:]
    }

    private func retireExtractor() {
        guard let extractor else { return }
        self.extractor = nil
        Task { await extractor.shutdown() }
    }

    private func loadFrame(at time: Double, bucket: Int,
                           token: Int,
                           flag: ThumbnailCancelFlag) async {
        guard let engine, firstFrameReady,
              token == generation else { return }
        // 1. Session-cache still (no second connection).
        if engine.supportsCacheBackedStills {
            let frame = await engine.scrubPreviewFrame(
                atSeconds: time, refined: false,
                maxWidth: 480,
                isCancelled: { flag.isCancelled })
            guard token == generation, !Task.isCancelled
            else { return }
            if let frame {
                let actual = frame.actualSeconds
                if actual.isFinite, abs(actual - time) <= 10 {
                    publish(frame.image, at: actual,
                            bucket: bucket, token: token)
                    return
                }
            }
        }
        // 2. Silent extractor fallback (second demuxer):
        // created only here — after the first frame, on
        // first actual need — and given up on after two
        // nils so a single-connection origin is not
        // hammered for the rest of the session.
        guard !extractorDisabled else { return }
        if extractor == nil {
            extractor = engine.makeFrameExtractor()
            if extractor == nil {
                extractorDisabled = true
                return
            }
        }
        guard let extractor else { return }
        let still = await extractor.thumbnail(
            at: time, maxWidth: 480)
        guard token == generation, !Task.isCancelled
        else { return }
        if let still {
            extractorFailures = 0
            publish(still, at: time, bucket: bucket,
                    token: token)
        } else {
            extractorFailures += 1
            if extractorFailures >= 2 {
                extractorDisabled = true
                retireExtractor()
            }
            // Failure = time-only bubble (image stays as
            // the previous frame only while it still
            // matches the target window; the bubble
            // itself enforces that).
        }
    }

    private func publish(_ image: CGImage, at time: Double,
                         bucket: Int, token: Int) {
        cache[bucket] = (image, time)
        while cache.count > 24,
              let farthest = cache.keys.max(by: {
                  abs($0 - bucket) < abs($1 - bucket)
              }) {
            cache.removeValue(forKey: farthest)
        }
        guard token == generation else { return }
        self.image = image
        imageTime = time
    }

    private static func bucket(for time: Double) -> Int {
        Int((wamdaClamped(time, 0, 12 * 3600) / 2).rounded())
    }
}

/// Thread-safe cancellation flag handed to the engine's
/// scrub-still decode, which may poll it off the main
/// actor; a newer scrub request cancels the older decode
/// instead of letting it land late.
private final class ThumbnailCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Any-remote-press observer: a non-consuming gesture recognizer
/// on the window that reports select / play-pause / arrow presses
/// the moment they begin, wherever focus currently sits (hidden
/// anchor, skip pill, transport edge, top chrome). It fails
/// immediately and never cancels the real press, so focus
/// movement and button activation proceed untouched; the proven
/// focus/move/play-pause paths still run alongside it. Menu is
/// deliberately excluded: Menu/Back is handled by the
/// host's onExitCommand (close open menu/panel/picker,
/// else exit — build 44, item 9).
private final class RemotePressGestureRecognizer:
    UIGestureRecognizer {
    var onPress: ((UIPress.PressType) -> Void)?
    var onPressEnded: ((UIPress.PressType, TimeInterval) -> Void)?
    private var beganAt: [UIPress.PressType: Date] = [:]

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        // Build 53 root cause: without allowedPressTypes
        // tvOS delivers ONLY .select to a gesture
        // recognizer, so arrow presses never reached
        // the tap/hold state machine at all. The only
        // live seek was the timeline swipe tap (±10,
        // repeated once on hold = 20, then stop).
        allowedPressTypes = [
            UIPress.PressType.select, .playPause,
            .upArrow, .downArrow, .leftArrow, .rightArrow
        ].map { NSNumber(value: $0.rawValue) }
    }

    override func pressesBegan(_ presses: Set<UIPress>,
                               with event: UIPressesEvent?) {
        let watched: Set<UIPress.PressType> = [
            .select, .playPause,
            .upArrow, .downArrow, .leftArrow, .rightArrow
        ]
        for press in presses where watched.contains(press.type) {
            beganAt[press.type] = Date()
            onPress?(press.type)
        }
        // Stay .possible so pressesEnded is delivered;
        // failing here killed tap-seek and left the
        // hold timer running after release.
        if beganAt.isEmpty { state = .failed }
    }

    override func pressesEnded(_ presses: Set<UIPress>,
                               with event: UIPressesEvent?) {
        endPresses(presses)
    }

    override func pressesCancelled(_ presses: Set<UIPress>,
                                   with event: UIPressesEvent?) {
        endPresses(presses)
    }

    private func endPresses(_ presses: Set<UIPress>) {
        defer { if beganAt.isEmpty { state = .failed } }
        for press in presses {
            if let start = beganAt.removeValue(
                forKey: press.type) {
                onPressEnded?(
                    press.type,
                    Date().timeIntervalSince(start))
            }
        }
    }
}

private struct RemotePressObserver: UIViewRepresentable {
    var onPress: (UIPress.PressType) -> Void
    var onPressEnded: (UIPress.PressType, TimeInterval) -> Void = { _, _ in }

    final class Coordinator: NSObject,
        UIGestureRecognizerDelegate {
        var onPress: (UIPress.PressType) -> Void
        var onPressEnded: (UIPress.PressType, TimeInterval) -> Void = { _, _ in }
        private var recognizer: RemotePressGestureRecognizer?
        private var detached = false

        init(onPress: @escaping (UIPress.PressType) -> Void) {
            self.onPress = onPress
        }

        func attach(to view: UIView) {
            guard !detached, recognizer == nil,
                  let window = view.window else { return }
            let recognizer = RemotePressGestureRecognizer(
                target: nil, action: nil)
            recognizer.onPress = { [weak self] type in
                self?.onPress(type)
            }
            recognizer.onPressEnded = { [weak self] type, duration in
                self?.onPressEnded(type, duration)
            }
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            detached = true
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(onPress: onPress)
        coordinator.onPressEnded = onPressEnded
        return coordinator
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(to: view) }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onPress = onPress
        context.coordinator.onPressEnded = onPressEnded
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(to: uiView) }
    }

    static func dismantleUIView(_ uiView: UIView,
                                coordinator: Coordinator) {
        coordinator.detach()
    }
}


// MARK: - Clearlogo / loading artwork (build 43, item 7)
//
// One requested size and one URL resolution for the detail
// page and the player, so the artwork cache key actually
// hits across the two (both were 1600 px but resolved the
// URL in duplicated code that could drift). The player
// session owns the download (PlayerView), not the loading
// overlay: the overlay unmounting at the first frame used
// to cancel the fetch as its last waiter. DetailView warms
// the cache (and registers the URL) as soon as it knows
// the logo, so a logo that arrives after playback started
// still reaches the player session.

enum ClearLogoArtwork {
    /// THE logo decode size, detail and player alike.
    static let maxPixelSize: CGFloat = LogoArtwork.maxPixelSize

    /// Canonical logo URL: Metahub large variant, TMDB
    /// w1280 (via ArtworkURL high/backdrop). Nil for
    /// anything that is not an http(s) URL with a host.
    static func resolvedURL(_ logoURLString: String?)
        -> String? {
        // Build 44, item 2: one logo variant (w780 /
        // Metahub medium / 800px) shared by detail warm,
        // Home banner and player — same cache key.
        LogoArtwork.resolvedURL(logoURLString)
    }

    /// Detail-page warm-up (build 43, item 7): register
    /// the logo URL for this title/profile and warm the
    /// shared cache at the player's exact size, in a
    /// detached task no view lifecycle can cancel. The
    /// player session picks the registration up even when
    /// the logo only arrived after playback started.
    @MainActor
    static func warmCache(logoURLString: String?,
                          metaID: String?, type: String,
                          profileID: String?) {
        guard let resolved = resolvedURL(logoURLString)
        else { return }
        if let metaID, !metaID.isEmpty {
            ClearLogoRegistry.shared.register(
                urlString: resolved, metaID: metaID,
                type: type, profileID: profileID)
        }
        LogoArtwork.warm(logoURLString: resolved,
                         priority: .visible)
    }
}

/// Late-arriving logo URLs, keyed by title + profile so a
/// logo warmed under one profile/title can never surface
/// in another's player session. Bounded; registrations
/// are hints, the player still validates by generation.
@MainActor
final class ClearLogoRegistry {
    static let shared = ClearLogoRegistry()
    private var urls: [String: String] = [:]
    private var order: [String] = []

    private func key(metaID: String, type: String,
                     profileID: String?) -> String {
        "\(profileID ?? "-")|\(type)|\(metaID)"
    }

    func register(urlString: String, metaID: String,
                  type: String, profileID: String?) {
        let key = key(metaID: metaID, type: type,
                      profileID: profileID)
        if urls[key] == nil { order.append(key) }
        urls[key] = urlString
        while order.count > 64 {
            urls.removeValue(forKey: order.removeFirst())
        }
    }

    func url(metaID: String?, type: String,
             profileID: String?) -> String? {
        guard let metaID, !metaID.isEmpty else { return nil }
        return urls[key(metaID: metaID, type: type,
                        profileID: profileID)]
    }
}

/// Transparent clearlogo title artwork. Pure rendering:
/// the image is owned by the player session (PlayerView)
/// so it survives the loading overlay unmounting, and the
/// plain title text shows while it loads and as the
/// permanent fallback. Used large in the pause overlay
/// and centred on the pre-playback loading screen.
struct PlayerClearLogoView: View {
    let image: UIImage?
    let title: String
    var maxWidth: CGFloat = 760
    var maxHeight: CGFloat = 150
    var alignment: Alignment = .leading
    var titleFontSize: CGFloat = 44

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: maxWidth,
                           maxHeight: maxHeight,
                           alignment: alignment)
                    .shadow(color: .black.opacity(0.6),
                            radius: 10, y: 3)
                    .accessibilityLabel(title)
            } else {
                Text(title)
                    .font(.system(size: titleFontSize,
                                  weight: .heavy))
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: maxWidth,
                           alignment: alignment)
                    .shadow(color: .black.opacity(0.8),
                            radius: 6, y: 2)
            }
        }
    }
}

/// Pre-playback loading screen: the title's backdrop
/// dimmed, its clearlogo large in the centre, until the
/// first frame — instead of a black screen with a lone
/// spinner. Backdrop falls back to the poster, logo to
/// the title text, so this never shows less than the old
/// black screen did.
struct PlayerLoadingArtworkView: View {
    let request: PlaybackRequest
    var logoImage: UIImage? = nil

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if request.backdrop != nil || request.poster != nil {
                PosterImage(
                    urlString: request.backdrop ?? request.poster,
                    title: request.title, kind: .backdrop,
                    fallbackURLString: request.poster,
                    qualityOverride: .uhd4k,
                    maxPixelSize: 3840)
                    .ignoresSafeArea()
                Color.black.opacity(0.45).ignoresSafeArea()
            }
            VStack(spacing: 36) {
                PlayerClearLogoView(
                    image: logoImage,
                    title: request.title,
                    maxWidth: 980, maxHeight: 280,
                    alignment: .center, titleFontSize: 72)
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.4)
                    .shadow(color: .black.opacity(0.6),
                            radius: 8)
            }
            .padding(.horizontal, 120)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}

// MARK: - Player chrome perf (build 43, item 8)
//
// Solid translucent fill instead of glass blur IN THE
// PLAYER ONLY (Rakan approved the fast solution): the
// ultra-thin material over moving video was the chrome's
// main compositing cost. Glassy clock elsewhere and the
// splash skip button are untouched — nothing here is
// shared with them.

extension View {
    /// Player-only solid fill: translucent black, hairline
    /// stroke, small shadow. Replaces frostedGlass inside
    /// PlayerEngine.swift only.
    func playerSolid(cornerRadius: CGFloat) -> some View {
        background(
            RoundedRectangle(cornerRadius: cornerRadius,
                             style: .continuous)
                .fill(Color.black.opacity(0.72))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: cornerRadius,
                        style: .continuous)
                        .stroke(Color.white.opacity(0.18),
                                lineWidth: 1))
                .shadow(color: .black.opacity(0.45),
                        radius: 8, y: 3))
    }
}

/// Player-only focus style (build 44, item 10; build
/// 45, item 11): NO gold outline, NO fill, NO focus
/// shadow — snow-white icons and scale-up as the SOLE
/// focus indicator, everywhere in the episode player
/// (transport, below-bar icons, close X, skip pill,
/// panel buttons). Transport / below-bar / close call
/// sites ask for 1.38 so the focused icon reads
/// clearly larger; the skip pill stays at 1.18 and
/// picker/panel rows keep their small asks (the 1.18
/// floor below still applies to them, as before).
/// cornerRadius stays in the API for call-site
/// compatibility; it no longer draws anything.
struct PlayerFocusButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 18
    var scale: CGFloat = 1.18

    func makeBody(configuration: Configuration) -> some View {
        PlayerFocusBody(configuration: configuration,
                        scale: scale)
    }

    private struct PlayerFocusBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let scale: CGFloat

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                .foregroundColor(.white)
                .scaleEffect(configuration.isPressed
                             ? 0.98
                             : (isFocused
                                ? min(scale, 1.45)
                                : 1))
                .animation(.easeOut(duration: 0.12),
                           value: isFocused)
                .animation(.easeOut(duration: 0.08),
                           value: configuration.isPressed)
        }
    }
}

/// Remaining / ends-at clock, isolated as a small
/// Equatable component (build 43, item 8): the 1 s
/// playback tick re-renders only this text, never the
/// whole player tree around it. Compared on whole
/// seconds + finish minute + label language.
struct PlayerRemainingClockView: View, Equatable {
    var remainingSeconds: Int
    var finishMinute: Int
    var arabic: Bool
    var fontSize: CGFloat = 20

    static func == (lhs: PlayerRemainingClockView,
                    rhs: PlayerRemainingClockView) -> Bool {
        lhs.remainingSeconds == rhs.remainingSeconds
            && lhs.finishMinute == rhs.finishMinute
            && lhs.arabic == rhs.arabic
            && lhs.fontSize == rhs.fontSize
    }

    var body: some View {
        let remaining = Double(max(remainingSeconds, 0))
        let finish = Date(timeIntervalSince1970:
            Double(finishMinute) * 60)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let finishText = formatter.string(from: finish)
        return Text(arabic
            ? "المتبقي \(Self.clockText(remaining)) • ينتهي الساعة \(finishText)"
            : "\(Self.clockText(remaining)) left • Ends at \(finishText)")
            .font(.readex(size: fontSize, weight: .medium))
            .foregroundColor(.white.opacity(0.85))
            .lineLimit(1)
            .shadow(color: .black.opacity(0.8),
                    radius: 5, y: 1)
    }

    static func clockText(_ seconds: Double) -> String {
        let total = Int(wamdaClamped(seconds, 0, 12 * 3600))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d",
                          total / 3600, (total % 3600) / 60,
                          total % 60)
        }
        return String(format: "%d:%02d", total / 60,
                      total % 60)
    }
}

// MARK: - App-owned subtitle engine (build 63)
//
// Clean replacement for the build-58 subtitle sync system,
// which is deleted entirely: no external English reference,
// no engine-hosted add-on tracks, no learned-offset layer.
// The app itself downloads, parses and draws the chosen
// add-on Arabic subtitle (SRT/VTT/ASS/SSA, CRLF and UTF-16
// included), so the file the viewer picked is the file on
// screen even when timing measurement fails. Embedded
// Arabic still displays through the playback engine and
// keeps priority; manual offset, appearance and off are
// preserved exactly as approved.
//
// Timing reference, in order:
//  1. the embedded subtitle track's own index inside the
//     playing Matroska file (Tracks + Cues parsed over HTTP
//     range requests; cluster block headers sampled when
//     the cue index carries no subtitle entries);
//  2. embedded subtitle cues harvested from the engine's
//     secondary track (any dialogue language — timing is
//     language-independent, no English dependency);
//  3. speech activity decoded by AVFoundation from a
//     bounded stream slice when the container allows it;
//     otherwise no measurement is fabricated.
// Measurement fits offset + drift (candidate ≈ a + slope·
// reference) and the overlay retimes by that fit. A weak
// or missing measurement never removes the chosen file:
// it keeps playing at the manual/saved offset or zero and
// the toast says the sync failed.

/// One parsed subtitle cue with its text (the old system
/// parsed timings only and let the engine draw the file).
struct AppSubtitleCue: Identifiable, Equatable {
    var id: Int
    var start: Double
    var end: Double
    var text: String
}

/// Intrinsic text/completeness quality of one parsed file,
/// used to rank add-on Arabic files beside release match
/// and measured timing.
struct AppSubtitleQuality: Equatable {
    var cueCount: Int = 0
    var firstStart: Double = 0
    var lastEnd: Double = 0
    /// Arabic-script share of all letters (0...1).
    var arabicRatio: Double = 0
    /// Latin-script share of all letters (0...1).
    var latinRatio: Double = 0
    var duplicateRatio: Double = 0
    var mojibakeRatio: Double = 0
    var overlapRatio: Double = 0
    var averageCharacters: Double = 0
    var medianDuration: Double = 0

    /// Completeness + text-quality score. `language` is
    /// the preferred subtitle language ("ar" normally):
    /// a file whose letters are not in that script is the
    /// wrong language or mojibake, however it was labelled.
    func score(duration: Double, language: String) -> Double {
        guard cueCount >= 10 else { return -500 }
        var score = 0.0
        if duration > 120 {
            let perMinute = Double(cueCount) / (duration / 60)
            if perMinute >= 4 && perMinute <= 32 {
                score += 25
            } else if perMinute < 2 || perMinute > 45 {
                score -= 35
            }
            let coverage = lastEnd / duration
            if coverage >= 0.85 && coverage <= 1.05 {
                score += 35
            } else if coverage < 0.55 {
                score -= 70
            } else if coverage > 1.15 {
                score -= 40
            } else {
                score += coverage * 20
            }
        }
        if firstStart > 900 { score -= 20 }
        if medianDuration >= 0.7 && medianDuration <= 8 {
            score += 10
        } else {
            score -= 15
        }
        let scriptRatio = language == "ar"
            ? arabicRatio : latinRatio
        if scriptRatio >= 0.5 {
            score += 30
        } else if scriptRatio >= 0.25 {
            score += 12
        } else if scriptRatio < 0.05 {
            score -= 70
        } else {
            score -= 20
        }
        score -= duplicateRatio * 60
        score -= mojibakeRatio * 120
        score -= overlapRatio * 30
        if averageCharacters >= 8 && averageCharacters <= 60 {
            score += 10
        } else if averageCharacters > 90
                    || averageCharacters < 3 {
            score -= 15
        }
        return score
    }
}

/// A downloaded + parsed add-on subtitle file, ready for
/// the host overlay. `contentKey` identifies identical
/// content served by different add-ons (dedupe).
struct AppSubtitleDocument: Equatable {
    var url: String
    var cues: [AppSubtitleCue]
    var contentKey: String
    var quality: AppSubtitleQuality

    var timings: [SubtitleCueTiming] {
        cues.map {
            SubtitleCueTiming(start: $0.start, end: $0.end)
        }
    }
}

/// Timing reference onsets from inside the playing file.
struct SubtitleReferenceTimings {
    enum Source: Equatable {
        case matroskaIndex
        case embeddedHarvest
        case speechActivity
    }
    var cues: [SubtitleCueTiming]
    var source: Source
    /// True when the reference covers only a window of the
    /// programme (harvested slice / sampled clusters), so
    /// coverage is judged against the reference side only.
    var isWindow: Bool
    var span: Double {
        guard let first = cues.first, let last = cues.last
        else { return 0 }
        return max(last.start - first.start, 0)
    }
}

/// Fitted retiming: candidate onsets run at
/// `offsetAtAnchor + (slope - 1)·(t - anchor)` seconds
/// relative to the reference at playhead time t.
struct SubtitleRetimeMeasurement {
    var score: Double
    var offsetAtAnchor: Double
    var slope: Double
    var anchor: Double
    var pairs: Int
    var span: Double
    /// Wide-search evidence (build 64): the peak's
    /// prominence over the second peak and over the
    /// chance background, whether both outer quarters
    /// of the reference matched, and one-sided coverage
    /// (the better of candidate/reference coverage).
    /// Defaults keep older construction sites honest:
    /// no evidence recorded = no evidence claimed.
    var prominence: Double = 0
    var backgroundRatio: Double = 0
    var quartersOK: Bool = false
    var oneSidedCoverage: Double = 0

    private var plausibleFit: Bool {
        offsetAtAnchor.isFinite
            && abs(offsetAtAnchor) <= 180
            && slope >= 0.94 && slope <= 1.06
    }

    /// Strong enough to apply and claim «تمت المزامنة»
    /// on the harmonic score alone.
    var isStrong: Bool {
        score >= 0.50 && pairs >= 12 && span >= 50
            && plausibleFit
    }

    /// Actually synced (build 64): the harmonic score
    /// alone called a perfectly timed file «فشلت
    /// المزامنة» whenever the reference was sparse
    /// (forced/signs track, short harvest window) or
    /// the translation's segmentation differed enough
    /// (split/merged cues) — one side then covers
    /// ~100% while the harmonic mean stays under 0.50.
    /// Simulation (split/merged, sparse reference,
    /// window, wrong episode, different cut,
    /// truncated): a true alignment has a prominent
    /// wide-search peak (prominence >= 1.35,
    /// background >= 1.8), both outer quarters
    /// matched, and one-sided coverage >= 0.80;
    /// wrong-episode peaks sit at prominence ~0.95
    /// and different-cut/truncated files fail the
    /// quarters, so neither can claim sync here.
    var isSynced: Bool {
        if isStrong { return true }
        return plausibleFit
            && pairs >= 8 && span >= 60
            && prominence >= 1.35
            && backgroundRatio >= 1.8
            && quartersOK
            && oneSidedCoverage >= 0.80
    }
}

/// One add-on candidate with its ranking evidence.
struct RankedAddonSubtitle {
    var subtitle: AddonSubtitle
    var metadataScore: Double
    var document: AppSubtitleDocument? = nil
    var measurement: SubtitleRetimeMeasurement? = nil
    var downloadFailed = false

    func finalScore(duration: Double,
                    language: String) -> Double {
        var score = metadataScore * 0.7
        if let document {
            score += document.quality.score(
                duration: duration, language: language)
        } else if downloadFailed {
            score -= 500
        }
        if let measurement {
            // A sparse-reference alignment scores low
            // harmonically yet is proven synced; rank
            // it by its one-sided coverage too, or the
            // picker/auto-pick undervalues the file
            // that actually matches the picture.
            let timingScore = measurement.isSynced
                ? max(measurement.score,
                      min(measurement.oneSidedCoverage,
                          1) * 0.85)
                : measurement.score
            score += timingScore * 130
            score -= min(abs(measurement.offsetAtAnchor),
                         120) * 0.15
            if abs(measurement.slope - 1) > 0.002 {
                score -= 8
            }
        }
        return score
    }
}

/// Saved subtitle offset keyed by SOURCE identity (add-on
/// source + language + file tokens, or the embedded track
/// label) — never the raw subtitle URL, whose expiring
/// tokens made the saved offset unfindable next session.
/// This is the manual-offset store: a manual stamp is
/// never overwritten by an automatic retime.
enum SubtitleOffsetStore {
    struct Entry: Codable {
        var offsetMs: Int
        var manual: Bool
        var updatedAt: Double
        /// Verified drift (slope - 1) and its anchor, when
        /// the saved offset came from a retime fit. Optional
        /// so entries saved by older builds still decode.
        var driftRate: Double? = nil
        var driftAnchor: Double? = nil
    }

    private static let key = "wamda.subtitleOffsetsBySource.v1"
    private static let maxEntries = 300
    /// Total constant-offset cap. Build 63 retiming can
    /// legitimately measure logo/recap offsets beyond the
    /// old 15 s manual cap, so the store cap is 180 s; the
    /// manual stepper still moves in ±100/±1000 ms steps.
    static let capMs = 180_000

    static func clamped(_ ms: Int) -> Int {
        min(max(ms, -capMs), capMs)
    }

    static func sourceKey(metaID: String?, videoID: String,
                          subtitle: AddonSubtitle) -> String {
        let tokens = AppSubtitles
            .meaningfulFileTokens(subtitle)
            .joined(separator: "-")
        return [metaID ?? videoID, "ext",
                subtitle.source ?? "addon",
                subtitle.lang, tokens]
            .joined(separator: "|")
    }

    static func embeddedKey(metaID: String?,
                            videoID: String,
                            label: String) -> String {
        let head = label.components(
            separatedBy: " · ").first ?? label
        return [metaID ?? videoID, "emb",
                AppSubtitles.normalized(head)
                    .trimmingCharacters(in: .whitespaces)]
            .joined(separator: "|")
    }

    static func entry(for key: String) -> Entry? {
        load()[key]
    }

    static func record(key: String, offsetMs: Int,
                       manual: Bool,
                       driftRate: Double = 0,
                       driftAnchor: Double = 0) {
        var all = load()
        if !manual, all[key]?.manual == true { return }
        all[key] = Entry(
            offsetMs: clamped(offsetMs), manual: manual,
            updatedAt: Date().timeIntervalSince1970,
            driftRate: driftRate == 0 ? nil : driftRate,
            driftAnchor: driftRate == 0 ? nil : driftAnchor)
        if all.count > maxEntries {
            let sorted = all.sorted {
                $0.value.updatedAt < $1.value.updatedAt
            }
            for (stale, _) in sorted.prefix(
                all.count - maxEntries) {
                all.removeValue(forKey: stale)
            }
        }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(
                forKey: key),
              let decoded = try? JSONDecoder()
                .decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }
}

/// Size-capped download: the cap is enforced DURING the
/// transfer — a server ignoring the Range header used to
/// deliver the whole file into memory before the size
/// check ran. The session resource timeout is a strict
/// overall deadline, not just an idle timeout. Response
/// status / Content-Range are captured for the Matroska
/// range reader, which must know whether a range was
/// honoured and where the returned bytes actually start.
private final class CappedDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private var data = Data()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var session: URLSession?
    private(set) var statusCode = 0
    private(set) var rangeStart: Int64? = nil
    private(set) var totalBytes: Int64? = nil

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
        super.init()
    }

    func run(request: URLRequest, timeout: TimeInterval) async
        -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config,
                                 delegate: self,
                                 delegateQueue: nil)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            // Session retains the delegate until invalidated;
            // finish() invalidates it.
            self.session = session
            session.dataTask(with: request).resume()
        }
    }

    private func finish(_ result: Data?) {
        guard !finished else { return }
        finished = true
        session?.invalidateAndCancel()
        session = nil
        continuation?.resume(returning: result)
        continuation = nil
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping
                        (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        statusCode = http?.statusCode ?? 0
        if let header = http?.value(
            forHTTPHeaderField: "Content-Range") {
            // "bytes 0-99/1234" or "bytes */1234"
            let parts = header.split(separator: "/")
            if parts.count == 2,
               let total = Int64(parts[1].trimmingCharacters(
                   in: .whitespaces)) {
                totalBytes = total
            }
            if let dash = header.firstIndex(of: "-") {
                let head = header[..<dash]
                if let space = head.lastIndex(of: " ") {
                    rangeStart = Int64(
                        head[head.index(after: space)...])
                }
            }
        } else if response.expectedContentLength > 0 {
            totalBytes = response.expectedContentLength
        }
        if !(200...299).contains(statusCode) {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        self.data.append(data)
        if self.data.count > maxBytes {
            // Over cap mid-download: stop the transfer now.
            dataTask.cancel()
            finish(Data(self.data.prefix(maxBytes)))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if error != nil || data.isEmpty {
            finish(nil)
        } else {
            finish(data)
        }
    }
}

/// One row of the custom subtitle picker. The snapshot is
/// built once when the picker opens and frozen while it
/// is open: the playback clock and background ranking must
/// not rebuild the list under the viewer's focus.
struct SubtitlePickerEntry: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case automatic, off, embedded, addon
    }
    var id: String
    var kind: Kind
    var title: String
    var detail: String = ""
    var embeddedLabel: String? = nil
    var subtitleURL: String? = nil
    var isArabic: Bool = false
    /// Embedded track whose language is und/missing:
    /// it may be Arabic, so it is never hidden silently.
    var isUnknownLanguage: Bool = false
    var isActive: Bool = false
    var score: Double = 0
    var section: String = ""
    /// 0-based rank among preferred-language add-on files
    /// (build 63 best-8 list); nil for other rows.
    var rank: Int? = nil
    /// Rank 0: labelled «الأفضل».
    var isBest: Bool = false
}

struct SubtitlePickerLabels: Equatable {
    var title: String
    var automatic: String
    var off: String
    var embeddedSection: String
    var addonSection: String
    var showAll: String
    var showArabicOnly: String
    var showAllEntries: String
    var showBestOnly: String
    var bestTag: String
    var noArabicNotice: String
    var sdhTag: String
    var forcedTag: String
    var unknownTag: String
    var activeTag: String
}

struct SubtitlePickerSnapshot: Equatable {
    var id: Int
    var labels: SubtitlePickerLabels
    var entries: [SubtitlePickerEntry]
    var selectedID: String
    /// Guard: no Arabic found anywhere, so the picker
    /// shows every language plus a notice instead of an
    /// empty Arabic-only list.
    var noArabicFound: Bool
    var arabicUI: Bool
}

/// Cue timing pair for reference/measurement work.
struct SubtitleCueTiming: Equatable {
    var start: Double
    var end: Double
}

enum AppSubtitles {
    // MARK: Text normalisation / release parsing

    /// Release-name text for the playing stream (name/title
    /// carry the release; description is prose/file lists and
    /// only a fallback).
    static func streamReleaseText(_ stream: AddonStream)
        -> String {
        let head = [stream.name, stream.title]
            .compactMap { $0 }.joined(separator: " ")
        if head.count >= 12 { return head }
        return head + " " + (stream.description ?? "")
    }

    static func candidateText(_ subtitle: AddonSubtitle)
        -> String {
        let decodedURL = subtitle.url
            .removingPercentEncoding ?? subtitle.url
        return [subtitle.id, decodedURL, subtitle.source]
            .compactMap { $0 }.joined(separator: " ")
    }

    /// Lowercased, separators folded to spaces, padded so
    /// token checks can use " token " containment.
    static func normalized(_ text: String) -> String {
        var result = " "
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result += " "
            }
        }
        return result + " "
    }

    static func tokens(_ text: String) -> [String] {
        normalized(text).split(separator: " ").map(String.init)
    }

    private static let groupStopTokens: Set<String> = [
        "webdl", "web", "dl", "webrip", "bluray", "blu", "ray",
        "bdrip", "brrip", "remux", "hdtv", "dvdrip", "x264",
        "x265", "h264", "h265", "hevc", "avc", "aac", "ac3",
        "eac3", "dts", "truehd", "atmos", "2160p", "1080p",
        "720p", "480p", "4k", "uhd", "hdr", "hdr10", "dv",
        "srt", "vtt", "ass", "ssa", "sub", "subs", "subtitle",
        "subtitles", "arabic", "english", "ara", "eng", "ar",
        "en", "forced", "sdh", "hi", "cc", "proper", "repack",
        "extended", "theatrical", "unrated", "imax", "amzn",
        "nf", "dsnp", "hmax", "atvp", "pcok", "hulu"
    ]

    /// Release group = trailing "-GROUP" segment of a release
    /// name / subtitle filename (…WEB-DL.DDP5.1.H.264-FLUX).
    static func releaseGroup(in text: String) -> String? {
        let candidates = text
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        for raw in candidates.reversed() {
            var cleaned = raw.trimmingCharacters(
                in: CharacterSet(charactersIn: "[](){}<>\"'"))
            if let slash = cleaned.lastIndex(of: "/") {
                cleaned = String(
                    cleaned[cleaned.index(after: slash)...])
            }
            for ext in [".srt", ".vtt", ".ass", ".ssa",
                        ".sub", ".zip"]
            where cleaned.lowercased().hasSuffix(ext) {
                cleaned = String(cleaned.dropLast(ext.count))
            }
            guard let dash = cleaned.lastIndex(of: "-")
            else { continue }
            let tail = cleaned[cleaned.index(after: dash)...]
                .lowercased()
                .filter { $0.isLetter || $0.isNumber }
            guard tail.count >= 2, tail.count <= 16,
                  tail.contains(where: { $0.isLetter }),
                  !groupStopTokens.contains(tail)
            else { continue }
            let head = cleaned[..<dash]
            if head.contains(".") || head.contains("_")
                || head.count >= 18 {
                return tail
            }
        }
        return nil
    }

    /// Coarse source family: disc (BluRay/remux/BDRip)
    /// timings match each other, WEB-DL/WEBRip usually
    /// share the web master, HDTV is its own cut.
    static func sourceType(in text: String) -> String? {
        let n = normalized(text)
        if n.contains(" web dl ") || n.contains(" webdl ") {
            return "webdl"
        }
        if n.contains(" webrip ") || n.contains(" web rip ") {
            return "webrip"
        }
        if n.contains(" bluray ") || n.contains(" blu ray ")
            || n.contains(" bdrip ") || n.contains(" brrip ")
            || n.contains(" bdremux ") || n.contains(" remux ") {
            return "disc"
        }
        if n.contains(" hdtv ") { return "hdtv" }
        if n.contains(" dvdrip ") || n.contains(" dvd ") {
            return "dvd"
        }
        if n.contains(" cam ") || n.contains(" hdcam ")
            || n.contains(" telesync ") {
            return "cam"
        }
        return nil
    }

    static func edition(in text: String) -> String? {
        let n = normalized(text)
        if n.contains(" director") && n.contains(" cut ") {
            return "directors"
        }
        if n.contains(" extended ") { return "extended" }
        if n.contains(" theatrical ") { return "theatrical" }
        if n.contains(" unrated ") { return "unrated" }
        if n.contains(" imax ") { return "imax" }
        if n.contains(" remastered ") { return "remastered" }
        return nil
    }

    static func fps(in text: String) -> Double? {
        let lower = text.lowercased()
        if lower.contains("23.976") || lower.contains("23 976")
            || lower.contains("23976") {
            return 23.976
        }
        if lower.contains("29.97") || lower.contains("29970") {
            return 29.97
        }
        if lower.contains("59.94") { return 59.94 }
        if lower.contains("25fps") || lower.contains("25 fps") {
            return 25
        }
        if lower.contains("24fps") || lower.contains("24 fps") {
            return 24
        }
        return nil
    }

    static func episodeTag(in text: String) -> String? {
        let lower = text.lowercased()
        if let range = lower.range(
            of: #"s\d{1,2}e\d{1,3}"#,
            options: .regularExpression) {
            return String(lower[range])
        }
        if let range = lower.range(
            of: #"\b\d{1,2}x\d{1,3}\b"#,
            options: .regularExpression) {
            return String(lower[range])
        }
        return nil
    }

    static func isSDH(_ text: String) -> Bool {
        let n = normalized(text)
        return n.contains(" sdh ") || n.contains(" hearing ")
            || n.contains(" closed caption")
    }

    static func isForced(_ text: String) -> Bool {
        let n = normalized(text)
        return n.contains(" forced ") || n.contains(" signs ")
    }

    static func isSDHOrForced(_ text: String) -> Bool {
        let n = normalized(text)
        return n.contains(" sdh ") || n.contains(" forced ")
            || n.contains(" hearing ") || n.contains(" signs ")
            || n.contains(" commentary ")
            || n.contains(" closed caption")
    }

    static func meaningfulFileTokens(
        _ subtitle: AddonSubtitle
    ) -> [String] {
        let fileName = URL(string: subtitle.url)?
            .lastPathComponent ?? subtitle.url
        let decoded = fileName.removingPercentEncoding
            ?? fileName
        var seen = Set<String>()
        return tokens(decoded).filter { token in
            token.count >= 3
                && !groupStopTokens.contains(token)
                && seen.insert(token).inserted
        }.prefix(12).map { $0 }
    }

    static func isArabicText(_ text: String) -> Bool {
        wamdaLanguageMatches(text, preferred: "ar")
    }

    /// Language tokens that positively identify a
    /// non-Arabic language. Anything else on an embedded
    /// track (und, missing, a bare codec/name) is
    /// unknown-language and may still be Arabic — shown
    /// in the picker, never auto-selected as proven Arabic.
    private static let knownLanguageTokens: Set<String> = [
        "en", "eng", "english", "fr", "fra", "fre", "french",
        "es", "spa", "spanish", "de", "deu", "ger", "german",
        "it", "ita", "italian", "pt", "por", "portuguese",
        "ru", "rus", "russian", "tr", "tur", "turkish",
        "fa", "per", "fas", "persian", "farsi",
        "ur", "urd", "urdu", "hi", "hin", "hindi",
        "zh", "chi", "zho", "chinese", "ja", "jpn",
        "japanese", "ko", "kor", "korean", "nl", "nld",
        "dutch", "sv", "swe", "swedish", "da", "dan",
        "danish", "no", "nor", "norwegian", "fi", "fin",
        "finnish", "pl", "pol", "polish", "cs", "ces",
        "czech", "hu", "hun", "hungarian", "el", "ell",
        "greek", "he", "heb", "hebrew", "id", "ind",
        "indonesian", "th", "tha", "thai", "vi", "vie",
        "vietnamese", "uk", "ukr", "ukrainian", "ro",
        "ron", "romanian", "bg", "bul", "bulgarian",
        "hr", "hrv", "croatian", "sr", "srp", "serbian",
        "sk", "slk", "slovak", "sl", "slv", "slovenian",
        "ms", "msa", "malay", "bn", "ben", "bengali",
        "ta", "tam", "tamil", "te", "tel", "telugu",
        "ml", "mal", "malayalam", "kn", "kan", "kannada",
        "mr", "mar", "marathi", "pa", "pan", "punjabi",
        "gu", "guj", "gujarati", "or", "ori", "oriya",
        "as", "asm", "assamese", "ne", "nep", "nepali",
        "si", "sin", "sinhala", "km", "khm", "khmer",
        "my", "mya", "burmese", "lo", "lao", "am",
        "amh", "amharic", "sw", "swa", "swahili",
        "ha", "hau", "hausa", "yo", "yor", "yoruba",
        "ig", "ibo", "igbo", "zu", "zul", "zulu",
        "af", "afr", "afrikaans", "eu", "eus", "basque",
        "ca", "cat", "catalan", "gl", "glg", "galician",
        "lt", "lit", "lithuanian", "lv", "lav", "latvian",
        "et", "est", "estonian", "is", "isl", "icelandic",
        "ga", "gle", "irish", "cy", "cym", "welsh",
        "mt", "mlt", "maltese", "sq", "sqi", "albanian",
        "mk", "mkd", "macedonian", "bs", "bos", "bosnian",
        "az", "aze", "azerbaijani", "ka", "kat", "georgian",
        "hy", "hye", "armenian", "kk", "kaz", "kazakh",
        "uz", "uzb", "uzbek", "tg", "tgk", "tajik",
        "ky", "kir", "kyrgyz", "mn", "mon", "mongolian",
        "ps", "pus", "pashto", "ku", "kur", "kurdish",
        "sd", "snd", "sindhi", "so", "som", "somali",
        "tl", "tgl", "tagalog", "filipino"
    ]

    static func isUnknownLanguageText(_ text: String)
        -> Bool {
        if isArabicText(text) { return false }
        let toks = tokens(text)
        if toks.contains("und") || toks.contains("unknown")
            || text.contains("غير معروف") {
            return true
        }
        return !toks.contains {
            knownLanguageTokens.contains($0)
        }
    }

    // MARK: Release-match scoring (ranking input)

    /// Release/episode match against the playing stream:
    /// release group, source family, edition, fps, episode
    /// identity, SDH/forced, parseable format. Timing,
    /// completeness and text quality are scored separately
    /// once the file is downloaded (RankedAddonSubtitle).
    static func metadataScore(subtitle: AddonSubtitle,
                              stream: AddonStream) -> Double {
        let streamText = streamReleaseText(stream)
        let candidate = candidateText(subtitle)
        var score = 0.0

        let streamGroup = releaseGroup(in: streamText)
        let candidateGroup = releaseGroup(in: candidate)
        if let streamGroup, let candidateGroup {
            score += streamGroup == candidateGroup ? 55 : -25
        } else if candidateGroup != nil {
            score += 5
        }

        let streamSource = sourceType(in: streamText)
        let candidateSource = sourceType(in: candidate)
        if let streamSource, let candidateSource {
            if streamSource == candidateSource {
                score += 35
            } else if Set([streamSource, candidateSource])
                        == ["webdl", "webrip"] {
                score += 10
            } else {
                score -= 30
            }
        }

        let streamEdition = edition(in: streamText)
        let candidateEdition = edition(in: candidate)
        if let streamEdition, let candidateEdition {
            score += streamEdition == candidateEdition
                ? 25 : -35
        } else if streamEdition != nil {
            // A numeric/opaque filename (1184205.srt)
            // carries no edition information; absence
            // of evidence is neutral, not a mismatch.
            let opaque = meaningfulFileTokens(subtitle)
                .allSatisfy {
                    $0.allSatisfy { $0.isNumber }
                }
            if !opaque { score -= 10 }
        } else if candidateEdition != nil {
            score -= 15
        }

        if let streamFPS = fps(in: streamText),
           let candidateFPS = fps(in: candidate) {
            score += abs(streamFPS - candidateFPS) < 0.01
                ? 25 : -30
        }

        if let streamEpisode = episodeTag(in: streamText),
           let candidateEpisode = episodeTag(in: candidate) {
            score += streamEpisode == candidateEpisode
                ? 15 : -160
        }

        let streamNorm = normalized(streamText)
        let candidateNorm = normalized(candidate)
        for res in ["2160p", "1080p", "720p", "480p"]
        where streamNorm.contains(" \(res) ")
            && candidateNorm.contains(" \(res) ") {
            score += 6
            break
        }

        if isSDHOrForced(candidate) { score -= 35 }

        switch URL(string: subtitle.url)?.pathExtension
            .lowercased() ?? "" {
        case "srt", "vtt": score += 6
        case "ass", "ssa": score += 3
        case "zip", "rar", "7z", "gz": score -= 40
        default: break
        }
        return score
    }

    /// Dedupe identity before download: meaningful file
    /// tokens + language + format + variant (SDH/forced/
    /// edition/fps/episode), so the same release served by
    /// several add-ons collapses while genuinely different
    /// variants stay. Opaque numeric filenames dedupe by
    /// URL only — two different files can share a number.
    static func dedupeKey(_ subtitle: AddonSubtitle)
        -> String {
        let fileTokens = meaningfulFileTokens(subtitle)
        let opaque = fileTokens.isEmpty
            || fileTokens.allSatisfy {
                $0.allSatisfy { $0.isNumber }
            }
        if opaque { return "url|" + subtitle.url }
        let text = candidateText(subtitle)
        let ext = URL(string: subtitle.url)?
            .pathExtension.lowercased() ?? ""
        var parts = [fileTokens.joined(separator: "-"),
                     subtitle.lang.lowercased(), ext]
        if isSDH(text) { parts.append("sdh") }
        if isForced(text) { parts.append("forced") }
        if let edition = edition(in: text) {
            parts.append(edition)
        }
        if let fps = fps(in: text) {
            parts.append(String(fps))
        }
        if let episode = episodeTag(in: text) {
            parts.append(episode)
        }
        return parts.joined(separator: "|")
    }

    /// Preferred-language add-on candidates, release-ranked
    /// and deduped. Language field first; a language token
    /// in the filename/id also qualifies when the add-on's
    /// lang is wrong or missing.
    static func rankedCandidates(
        subtitles: [AddonSubtitle], stream: AddonStream,
        language: String
    ) -> [RankedAddonSubtitle] {
        let scored = subtitles
            .filter {
                wamdaLanguageMatches($0.lang,
                                     preferred: language)
                    || wamdaLanguageMatches(
                        candidateText($0),
                        preferred: language)
            }
            .map {
                RankedAddonSubtitle(
                    subtitle: $0,
                    metadataScore: metadataScore(
                        subtitle: $0, stream: stream))
            }
            .sorted {
                $0.metadataScore != $1.metadataScore
                    ? $0.metadataScore > $1.metadataScore
                    : $0.subtitle.trackName
                        < $1.subtitle.trackName
            }
        var seen = Set<String>()
        return scored.filter {
            seen.insert(dedupeKey($0.subtitle)).inserted
        }
    }

    // MARK: Download

    struct RangeFetchResult {
        var data: Data
        var status: Int
        var rangeStart: Int64?
        var totalBytes: Int64?
    }

    /// Capped, strictly-timed download. `rangeStart`/
    /// `rangeLength` issue an HTTP Range request; callers
    /// that need bytes at an offset must check the result
    /// status/rangeStart (a server may ignore Range).
    static func downloadRange(
        urlString: String, headers: [String: String] = [:],
        rangeStart: Int64? = nil, rangeLength: Int? = nil,
        maxBytes: Int, timeout: TimeInterval
    ) async -> RangeFetchResult? {
        guard let url = URL(string: urlString),
              ["http", "https"].contains(
                  url.scheme?.lowercased() ?? "")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("Wamda/0.2.8 (tvOS)",
                         forHTTPHeaderField: "User-Agent")
        for (field, value) in headers
        where field.lowercased() != "range" {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let rangeStart, let rangeLength, rangeLength > 0 {
            request.setValue(
                "bytes=\(rangeStart)-\(rangeStart + Int64(rangeLength) - 1)",
                forHTTPHeaderField: "Range")
        }
        let delegate = CappedDownloadDelegate(maxBytes: maxBytes)
        guard let data = await delegate.run(
            request: request, timeout: timeout)
        else { return nil }
        return RangeFetchResult(
            data: data, status: delegate.statusCode,
            rangeStart: delegate.rangeStart,
            totalBytes: delegate.totalBytes)
    }

    /// Download + parse one add-on subtitle file. Nil =
    /// download failed or no usable cues (zip, HTML error
    /// page, bitmap format…); the caller keeps the chosen
    /// file selected either way and reports honestly.
    /// Some add-on hosts reject Range or header-less
    /// requests, so a failed/short first attempt retries
    /// once without Range before any verdict.
    static func downloadDocument(urlString: String) async
        -> AppSubtitleDocument? {
        if let result = await downloadRange(
            urlString: urlString, rangeStart: 0,
            rangeLength: 3_145_728, maxBytes: 3_200_000,
            timeout: 8) {
            let document = parseDocument(
                data: result.data, url: urlString)
            if let document, document.cues.count >= 10 {
                return document
            }
            if let retry = await downloadRange(
                urlString: urlString, maxBytes: 3_200_000,
                timeout: 12),
               let retryDocument = parseDocument(
                   data: retry.data, url: urlString),
               retryDocument.cues.count
                   > (document?.cues.count ?? 0) {
                return retryDocument
            }
            return document
        }
        guard let result = await downloadRange(
            urlString: urlString, maxBytes: 3_200_000,
            timeout: 12)
        else { return nil }
        return parseDocument(data: result.data, url: urlString)
    }

    // MARK: Parsing (SRT / VTT / ASS / SSA / MicroDVD)

    /// Decode subtitle bytes: UTF-8/UTF-16/UTF-32 BOMs,
    /// BOM-less UTF-16 (null-byte pattern), strict UTF-8,
    /// Windows-1256 (Arabic), then Latin-1. The old parser
    /// had no UTF-16 path and produced mojibake or nothing
    /// for the many Arabic files saved as UTF-16LE.
    static func decodeText(data: Data) -> String? {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3,
           bytes[0] == 0xEF, bytes[1] == 0xBB,
           bytes[2] == 0xBF {
            return String(data: data.dropFirst(3),
                          encoding: .utf8)
        }
        if bytes.count >= 4,
           bytes[0] == 0xFF, bytes[1] == 0xFE,
           bytes[2] == 0x00, bytes[3] == 0x00 {
            return String(data: data.dropFirst(4),
                          encoding: .utf32LittleEndian)
        }
        if bytes.count >= 4,
           bytes[0] == 0x00, bytes[1] == 0x00,
           bytes[2] == 0xFE, bytes[3] == 0xFF {
            return String(data: data.dropFirst(4),
                          encoding: .utf32BigEndian)
        }
        if bytes.count >= 2,
           bytes[0] == 0xFF, bytes[1] == 0xFE {
            return String(data: data.dropFirst(2),
                          encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2,
           bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: data.dropFirst(2),
                          encoding: .utf16BigEndian)
        }
        // BOM-less UTF-16: ASCII structure characters
        // (digits, ':', '-', '>') leave a null in every
        // second byte. Sample the head and decide.
        let sample = [UInt8](data.prefix(512))
        if sample.count >= 64 {
            var evenNulls = 0
            var oddNulls = 0
            for index in sample.indices where sample[index] == 0 {
                if index % 2 == 0 { evenNulls += 1 }
                else { oddNulls += 1 }
            }
            let pairs = sample.count / 2
            if oddNulls > pairs / 4, evenNulls == 0 {
                if let text = String(
                    data: data, encoding: .utf16LittleEndian) {
                    return text
                }
            }
            if evenNulls > pairs / 4, oddNulls == 0 {
                if let text = String(
                    data: data, encoding: .utf16BigEndian) {
                    return text
                }
            }
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        let windowsArabic = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(
                    CFStringEncodings.windowsArabic.rawValue)))
        return String(data: data, encoding: windowsArabic)
            ?? String(data: data, encoding: .isoLatin1)
    }

    /// Parse a full subtitle document with text. Returns
    /// nil when fewer than one usable cue survives.
    static func parseDocument(data: Data, url: String)
        -> AppSubtitleDocument? {
        // Zip/gzip containers are not subtitle text; fail
        // honestly instead of parsing binary noise.
        let head = [UInt8](data.prefix(4))
        if head.count >= 4, head[0] == 0x50, head[1] == 0x4B,
           head[2] == 0x03, head[3] == 0x04 {
            return nil
        }
        if head.count >= 2, head[0] == 0x1F, head[1] == 0x8B {
            return nil
        }
        guard let rawText = decodeText(data: data)
        else { return nil }
        // CRLF / CR / LF all become LF before line work.
        let text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let lines = text.components(separatedBy: "\n")
        var cues: [AppSubtitleCue] = []
        if text.contains("[Events]")
            || lines.contains(where: {
                $0.hasPrefix("Dialogue:")
            }) {
            cues = parseASS(lines: lines)
        } else {
            cues = parseSRTOrVTT(lines: lines)
            if cues.isEmpty {
                cues = parseMicroDVD(lines: lines)
            }
        }
        let cleaned = cues
            .filter {
                $0.start.isFinite && $0.end.isFinite
                    && $0.start >= 0 && $0.start < 12 * 3600
                    && $0.end > $0.start
                    && $0.end - $0.start < 120
                    && !$0.text.isEmpty
            }
            .sorted {
                $0.start != $1.start
                    ? $0.start < $1.start
                    : $0.end < $1.end
            }
        // Drop exact adjacent duplicates (same timing+text
        // repeated by broken muxers/converters).
        var deduped: [AppSubtitleCue] = []
        for cue in cleaned {
            if let last = deduped.last,
               abs(last.start - cue.start) < 0.01,
               abs(last.end - cue.end) < 0.01,
               last.text == cue.text {
                continue
            }
            deduped.append(AppSubtitleCue(
                id: deduped.count, start: cue.start,
                end: cue.end, text: cue.text))
            if deduped.count >= 20_000 { break }
        }
        guard !deduped.isEmpty else { return nil }
        return AppSubtitleDocument(
            url: url, cues: deduped,
            contentKey: contentKey(cues: deduped),
            quality: quality(cues: deduped))
    }

    private static func parseSRTOrVTT(lines: [String])
        -> [AppSubtitleCue] {
        var cues: [AppSubtitleCue] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
                .trimmingCharacters(in: .whitespaces)
            // VTT blocks that carry no cues.
            if line == "WEBVTT" || line.hasPrefix("WEBVTT ")
                || line.hasPrefix("NOTE")
                || line == "STYLE" || line == "REGION" {
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(
                          in: .whitespaces).isEmpty {
                    index += 1
                }
                continue
            }
            guard line.contains("-->") else {
                index += 1
                continue
            }
            let parts = line.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]),
                  end > start else {
                index += 1
                continue
            }
            index += 1
            var textLines: [String] = []
            while index < lines.count {
                let textLine = lines[index]
                if textLine.trimmingCharacters(
                    in: .whitespaces).isEmpty {
                    break
                }
                textLines.append(textLine)
                index += 1
            }
            let text = cleanCueText(
                textLines.joined(separator: "\n"))
            if !text.isEmpty {
                cues.append(AppSubtitleCue(
                    id: cues.count, start: start, end: end,
                    text: text))
            }
        }
        return cues
    }

    private static func parseASS(lines: [String])
        -> [AppSubtitleCue] {
        // [Events] Format: declares the Dialogue field
        // order; Text is last and may contain commas.
        var format: [String] = [
            "layer", "start", "end", "style", "name",
            "marginl", "marginr", "marginv", "effect", "text"
        ]
        var inEvents = false
        var cues: [AppSubtitleCue] = []
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(
                in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            if inEvents, line.lowercased().hasPrefix("format:") {
                let fields = line.dropFirst("Format:".count)
                    .split(separator: ",")
                    .map {
                        $0.trimmingCharacters(
                            in: .whitespaces).lowercased()
                    }
                if fields.contains("start"),
                   fields.contains("end"),
                   fields.contains("text") {
                    format = fields
                }
                continue
            }
            guard line.hasPrefix("Dialogue:") else { continue }
            let body = String(line.dropFirst("Dialogue:".count))
            // Split into format.count fields; the last
            // field (Text) keeps its commas.
            var fields: [String] = []
            var rest = body
            while fields.count < format.count - 1,
                  let comma = rest.firstIndex(of: ",") {
                fields.append(String(rest[..<comma]))
                rest = String(rest[rest.index(after: comma)...])
            }
            fields.append(rest)
            guard fields.count == format.count,
                  let startIndex = format.firstIndex(of: "start"),
                  let endIndex = format.firstIndex(of: "end"),
                  let textIndex = format.firstIndex(of: "text"),
                  let start = parseTimestamp(fields[startIndex]),
                  let end = parseTimestamp(fields[endIndex]),
                  end > start else { continue }
            let text = cleanCueText(fields[textIndex])
            if !text.isEmpty {
                cues.append(AppSubtitleCue(
                    id: cues.count, start: start, end: end,
                    text: text))
            }
        }
        return cues
    }

    private static func parseMicroDVD(lines: [String])
        -> [AppSubtitleCue] {
        var fps = 23.976
        var cues: [AppSubtitleCue] = []
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(
                in: .whitespaces)
            guard line.hasPrefix("{"),
                  let firstClose = line.firstIndex(of: "}"),
                  let secondOpen = line[line.index(
                      after: firstClose)...].firstIndex(of: "{"),
                  let secondClose = line[secondOpen...]
                      .firstIndex(of: "}")
            else { continue }
            let startRange = line.index(after: line.startIndex)..<firstClose
            let endRange = line.index(after: secondOpen)..<secondClose
            let startFrame = Double(String(line[startRange]))
            let endFrame = Double(String(line[endRange]))
            guard let startFrame, let endFrame else { continue }
            let rawText = String(
                line[line.index(after: secondClose)...])
            if startFrame == 1, endFrame == 1,
               let declared = Double(rawText
                   .trimmingCharacters(in: .whitespaces)),
               declared >= 10, declared <= 60 {
                fps = declared
                continue
            }
            guard endFrame > startFrame else { continue }
            let text = cleanCueText(
                rawText.replacingOccurrences(
                    of: "|", with: "\n"))
            if !text.isEmpty {
                cues.append(AppSubtitleCue(
                    id: cues.count,
                    start: startFrame / fps,
                    end: endFrame / fps, text: text))
            }
        }
        return cues
    }

    /// Strip markup (HTML/VTT tags, ASS override blocks),
    /// decode the common entities, and normalise to at
    /// most three display lines.
    static func cleanCueText(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        // ASS override blocks {\pos(...)...}
        var stripped = ""
        var braceDepth = 0
        for character in text {
            if character == "{" {
                braceDepth += 1
                continue
            }
            if character == "}" {
                if braceDepth > 0 { braceDepth -= 1 }
                continue
            }
            if braceDepth == 0 { stripped.append(character) }
        }
        text = stripped
        // HTML/VTT tags <i>, <c.class>, <00:01:02.500>…
        stripped = ""
        var inTag = false
        for character in text {
            if character == "<" {
                inTag = true
                continue
            }
            if character == ">" {
                inTag = false
                continue
            }
            if !inTag { stripped.append(character) }
        }
        text = stripped
        for (entity, replacement) in [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
            ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
            ("&apos;", "'")
        ] {
            text = text.replacingOccurrences(
                of: entity, with: replacement)
        }
        var lines = text.components(separatedBy: "\n")
            .map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
        if lines.count > 3 {
            lines = Array(lines.prefix(2))
                + [lines.dropFirst(2).joined(separator: " ")]
        }
        return lines.joined(separator: "\n")
    }

    private static func parseTimestamp(_ raw: String)
        -> Double? {
        // First whitespace-delimited token, hh:mm:ss,mmm /
        // mm:ss.mmm / h:mm:ss.cc shapes.
        let token = raw.trimmingCharacters(
                in: .whitespaces)
            .split(whereSeparator: { $0.isWhitespace })
            .first.map(String.init) ?? ""
        let colonParts = token.split(separator: ":")
        guard colonParts.count == 2 || colonParts.count == 3
        else { return nil }
        var seconds = 0.0
        for (index, part) in colonParts.enumerated() {
            let cleaned = part.replacingOccurrences(
                of: ",", with: ".")
            guard let value = Double(cleaned),
                  value.isFinite, value >= 0 else { return nil }
            let isLast = index == colonParts.count - 1
            if isLast {
                seconds += value
            } else {
                seconds = (seconds + value) * 60
            }
        }
        return seconds
    }

    static func quality(cues: [AppSubtitleCue])
        -> AppSubtitleQuality {
        var quality = AppSubtitleQuality()
        quality.cueCount = cues.count
        quality.firstStart = cues.first?.start ?? 0
        quality.lastEnd = cues.last?.end ?? 0
        var arabicLetters = 0
        var latinLetters = 0
        var totalLetters = 0
        var mojibake = 0
        var totalCharacters = 0
        var seenTexts = Set<String>()
        var duplicates = 0
        var overlaps = 0
        var durations: [Double] = []
        for (index, cue) in cues.enumerated() {
            durations.append(cue.end - cue.start)
            totalCharacters += cue.text.count
            if !seenTexts.insert(cue.text).inserted {
                duplicates += 1
            }
            if index > 0, cue.start < cues[index - 1].end - 0.05 {
                overlaps += 1
            }
            for scalar in cue.text.unicodeScalars {
                let value = scalar.value
                if (0x0600...0x06FF).contains(value)
                    || (0x0750...0x077F).contains(value)
                    || (0x08A0...0x08FF).contains(value)
                    || (0xFB50...0xFDFF).contains(value)
                    || (0xFE70...0xFEFF).contains(value) {
                    arabicLetters += 1
                    totalLetters += 1
                } else if (0x41...0x5A).contains(value)
                            || (0x61...0x7A).contains(value)
                            || (0xC0...0x24F).contains(value) {
                    latinLetters += 1
                    totalLetters += 1
                }
                if value == 0xFFFD {
                    mojibake += 1
                }
            }
            // Classic UTF-8-as-Latin1 mojibake markers.
            if cue.text.contains("Ã") || cue.text.contains("Ø")
                || cue.text.contains("Ù") {
                mojibake += 2
            }
        }
        if totalLetters > 0 {
            quality.arabicRatio = Double(arabicLetters)
                / Double(totalLetters)
            quality.latinRatio = Double(latinLetters)
                / Double(totalLetters)
        }
        if !cues.isEmpty {
            quality.duplicateRatio = Double(duplicates)
                / Double(cues.count)
            quality.overlapRatio = Double(overlaps)
                / Double(cues.count)
            quality.averageCharacters = Double(totalCharacters)
                / Double(cues.count)
            quality.mojibakeRatio = Double(mojibake)
                / Double(max(totalCharacters, 1))
            let sortedDurations = durations.sorted()
            quality.medianDuration =
                sortedDurations[sortedDurations.count / 2]
        }
        return quality
    }

    /// FNV-1a over cue timings + text: identical content
    /// from different add-ons shares one key.
    static func contentKey(cues: [AppSubtitleCue]) -> String {
        var hash: UInt64 = 1469598103934665603
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        for cue in cues {
            let stamp = "\(Int((cue.start * 10).rounded()))"
                + "-\(Int((cue.end * 10).rounded()))|"
            for byte in stamp.utf8 { mix(byte) }
            for byte in cue.text.utf8 { mix(byte) }
            mix(0x0A)
        }
        return "doc|" + String(hash, radix: 16)
            + "|" + String(cues.count)
    }

    // MARK: Timing measurement (offset + drift)

    /// Cross-correlation of candidate onsets against a
    /// reference from inside the playing file. Every offset
    /// on a grid is scored by onset matches within ±0.45 s;
    /// the peak must stand out from the second peak and the
    /// chance background, matching is one-to-one, and
    /// coverage counts both sides (candidate cues inside
    /// the reference window, and reference cues), so
    /// split/merged translations pass while truncated,
    /// different-cut and wrong-episode files fail.
    /// Simulation-verified (0, ±2, +3.2, -7, +45, split,
    /// merged, different cut, wrong dense, truncated,
    /// fps drift both ways, sparse window).
    private struct CorrelationResult {
        var score: Double
        var offset: Double
        var pairs: Int
        var span: Double
        var prominence: Double = 0
        var backgroundRatio: Double = 0
        var quartersOK: Bool = false
        var oneSidedCoverage: Double = 0
    }

    private static func correlate(
        candidateOnsets: [Double],
        referenceOnsets: [Double],
        windowReference: Bool,
        offsetRange: Double
    ) -> CorrelationResult? {
        guard candidateOnsets.count >= 12,
              referenceOnsets.count >= 12,
              let refFirst = referenceOnsets.first,
              let refLast = referenceOnsets.last
        else { return nil }

        func lowerBound(_ values: [Double],
                        _ target: Double) -> Int {
            var low = 0
            var high = values.count
            while low < high {
                let mid = (low + high) / 2
                if values[mid] < target {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        var diffs: [Double] = []
        for onset in candidateOnsets {
            let lo = lowerBound(
                referenceOnsets, onset - offsetRange - 0.45)
            let hi = lowerBound(
                referenceOnsets, onset + offsetRange + 0.45)
            for index in lo..<hi {
                diffs.append(onset - referenceOnsets[index])
            }
            // Bounded work: a pathological density must not
            // turn measurement into a memory problem.
            if diffs.count > 2_000_000 { break }
        }
        guard !diffs.isEmpty else { return nil }
        diffs.sort()
        let steps = Int((offsetRange * 10).rounded())
        var counts: [Int] = []
        counts.reserveCapacity(steps * 2 + 1)
        for step in -steps...steps {
            let offset = Double(step) / 10
            let lo = lowerBound(diffs, offset - 0.45)
            let hi = lowerBound(diffs, offset + 0.450001)
            counts.append(hi - lo)
        }
        guard let peak = counts.max(), peak > 0,
              let peakIndex = counts.firstIndex(of: peak)
        else { return nil }
        // Earliest near-equal peak NEAR the maximum: a
        // split translation peaks at the true onset and
        // again ~1 s later; the first is the truth. The
        // search stays within 2.5 s of the maximum so a
        // far alias can never win on a wide offset grid.
        var bestIndex = peakIndex
        let searchFrom = max(0, peakIndex - 25)
        for index in searchFrom...peakIndex
        where Double(counts[index]) >= 0.92 * Double(peak) {
            bestIndex = index
            break
        }
        let roughOffset = Double(bestIndex - steps) / 10
        var secondPeak = 0
        var farCounts: [Int] = []
        for step in -steps...steps
        where abs(Double(step) / 10 - roughOffset) > 2.5 {
            secondPeak = max(secondPeak, counts[step + steps])
            farCounts.append(counts[step + steps])
        }
        farCounts.sort()
        let background = farCounts.isEmpty
            ? 0 : farCounts[farCounts.count / 2]
        let bestCount = counts[bestIndex]
        let prominence = Double(bestCount)
            / Double(max(secondPeak, 1))
        let backgroundRatio = Double(bestCount)
            / Double(max(background, 1))

        func matchedPairs(at offset: Double)
            -> [(ref: Double, cand: Double)] {
            var used = [Bool](repeating: false,
                               count: referenceOnsets.count)
            var pairs: [(ref: Double, cand: Double)] = []
            for onset in candidateOnsets {
                let centre = lowerBound(
                    referenceOnsets, onset - offset)
                var bestPairIndex: Int? = nil
                var bestDistance = Double.greatestFiniteMagnitude
                let from = max(0, centre - 3)
                let to = min(referenceOnsets.count, centre + 4)
                if from < to {
                    for index in from..<to where !used[index] {
                        let distance = abs(
                            onset - (referenceOnsets[index]
                                     + offset))
                        if distance <= 0.45,
                           distance < bestDistance {
                            bestDistance = distance
                            bestPairIndex = index
                        }
                    }
                }
                if let bestPairIndex {
                    used[bestPairIndex] = true
                    pairs.append(
                        (referenceOnsets[bestPairIndex], onset))
                }
            }
            return pairs
        }
        var pairs = matchedPairs(at: roughOffset)
        guard pairs.count >= 8 else { return nil }
        let matchedDiffs = pairs.map { $0.cand - $0.ref }
            .sorted()
        let medianOffset = matchedDiffs[matchedDiffs.count / 2]
        pairs = matchedPairs(at: medianOffset)
        guard pairs.count >= 8 else { return nil }

        let candidateInWindow = candidateOnsets.filter {
            $0 >= refFirst - offsetRange - 1
                && $0 <= refLast + offsetRange + 1
        }.count
        let candidateCoverage = Double(pairs.count)
            / Double(max(candidateInWindow, 1))
        let referenceCoverage = Double(pairs.count)
            / Double(referenceOnsets.count)
        // For a harvested/sampled window the harmonic mean
        // punishes a sparse reference; the window score is
        // reference coverage, with chance excluded by
        // prominence/background plus outer-quarter coverage
        // (a different cut matches only one side).
        let rawScore = windowReference
            ? referenceCoverage
            : (candidateCoverage + referenceCoverage > 0
                ? 2 * candidateCoverage * referenceCoverage
                    / (candidateCoverage + referenceCoverage)
                : 0)
        let windowSpan = refLast - refFirst
        func quarterCoverage(
            _ from: Double, _ to: Double) -> Double {
            let denominator = referenceOnsets.filter {
                $0 >= from && $0 < to
            }.count
            guard denominator > 0 else { return 1 }
            let matched = pairs.filter {
                $0.ref >= from && $0.ref < to
            }.count
            return Double(matched) / Double(denominator)
        }
        // Outer quarters must both match: a different
        // cut matches only one side of the programme
        // and must never claim a whole-file sync.
        let quartersOK = windowSpan < 120
            || (quarterCoverage(
                    refFirst, refFirst + windowSpan / 4)
                    >= 0.30
                && quarterCoverage(
                    refFirst + 3 * windowSpan / 4,
                    refLast + 1) >= 0.30)
        let score = prominence >= 1.35
            && backgroundRatio >= 1.8 && quartersOK
            ? rawScore : min(rawScore, 0.34)
        let span = (pairs.last?.ref ?? 0)
            - (pairs.first?.ref ?? 0)
        return CorrelationResult(
            score: min(max(score, 0), 1),
            offset: medianOffset, pairs: pairs.count,
            span: max(span, 0),
            prominence: prominence,
            backgroundRatio: backgroundRatio,
            quartersOK: quartersOK,
            oneSidedCoverage: max(candidateCoverage,
                                  referenceCoverage))
    }

    /// Measure offset + drift of a candidate against an
    /// embedded reference. A constant-offset fit competes
    /// with a coarse-to-fine slope search (fps drift);
    /// the winner is verified by re-correlating the
    /// retimed candidate against the whole reference.
    static func measureRetime(
        candidate: [SubtitleCueTiming],
        reference: SubtitleReferenceTimings
    ) -> SubtitleRetimeMeasurement? {
        let candOnsets = candidate.map(\.start).sorted()
        let refOnsets = reference.cues.map(\.start).sorted()
        guard candOnsets.count >= 20,
              refOnsets.count >= (reference.isWindow ? 12 : 20),
              let refFirst = refOnsets.first,
              let refLast = refOnsets.last
        else { return nil }
        let refSpan = refLast - refFirst
        let anchor = (refFirst + refLast) / 2

        func verify(offsetAtAnchor: Double, slope: Double,
                    search: CorrelationResult? = nil)
            -> SubtitleRetimeMeasurement? {
            guard slope >= 0.94, slope <= 1.06,
                  abs(offsetAtAnchor) <= 240 else { return nil }
            // Candidate onsets mapped back to reference time.
            let retimed = candOnsets.map {
                anchor + ($0 - offsetAtAnchor - anchor) / slope
            }
            guard let result = correlate(
                candidateOnsets: retimed,
                referenceOnsets: refOnsets,
                windowReference: reference.isWindow,
                offsetRange: 2.0)
            else { return nil }
            // Residual is measured in retimed space;
            // scale it back by the slope. Prominence /
            // background come from the WIDE search:
            // inside this ±2 s verify window there is
            // no far peak to compare against, so its
            // own ratios are meaningless (~pairs/1).
            // Quarters and one-sided coverage are
            // judged here, on the retimed candidate.
            return SubtitleRetimeMeasurement(
                score: result.score,
                offsetAtAnchor: offsetAtAnchor
                    + result.offset * slope,
                slope: slope, anchor: anchor,
                pairs: result.pairs, span: result.span,
                prominence: search?.prominence ?? 0,
                backgroundRatio:
                    search?.backgroundRatio ?? 0,
                quartersOK: result.quartersOK,
                oneSidedCoverage:
                    result.oneSidedCoverage)
        }

        var best: SubtitleRetimeMeasurement? = nil
        func consider(_ measurement: SubtitleRetimeMeasurement?) {
            guard let measurement else { return }
            // A proven-synced fit outranks a marginally
            // higher harmonic score without evidence:
            // picking by score alone could discard the
            // only verdict that may claim sync.
            if let current = best {
                if measurement.isSynced
                    && !current.isSynced {
                    best = measurement
                } else if measurement.isSynced
                            == current.isSynced,
                          measurement.score > current.score {
                    best = measurement
                }
            } else {
                best = measurement
            }
        }

        // Constant offset over the whole reference.
        if let whole = correlate(
            candidateOnsets: candOnsets,
            referenceOnsets: refOnsets,
            windowReference: reference.isWindow,
            offsetRange: 180) {
            consider(verify(offsetAtAnchor: whole.offset,
                            slope: 1, search: whole))
        }

        // Drift fit by slope search. Segmented
        // constant-offset correlation cannot measure
        // fps drift: at 23.976<->25 the offset moves
        // ~49 s inside one third of a film, smearing
        // the peak away (simulation-proved). Instead
        // retime the candidate by each trial slope
        // around the anchor and correlate the constant
        // remainder; coarse-to-fine around the winner.
        // A slope must beat the constant fit clearly,
        // so chance peaks cannot invent drift.
        if refSpan >= 360 {
            let constantScore = best?.score ?? 0
            var trialSlopes: [Double] = []
            var slopeStep = 0.95
            while slopeStep <= 1.0501 {
                trialSlopes.append(slopeStep)
                slopeStep += 0.005
            }
            // Exact fps ratios first-class candidates.
            trialSlopes += [23.976 / 25, 25 / 23.976,
                            23.976 / 24, 24 / 23.976,
                            24 / 25, 25 / 24]
            var slopeWinner: (slope: Double,
                              offset: Double,
                              score: Double,
                              search: CorrelationResult)? = nil
            func trySlope(_ slope: Double) {
                guard slope >= 0.94, slope <= 1.06,
                      abs(slope - 1) > 0.0005 else { return }
                let retimed = candOnsets.map {
                    anchor + ($0 - anchor) / slope
                }
                guard let result = correlate(
                    candidateOnsets: retimed,
                    referenceOnsets: refOnsets,
                    windowReference: reference.isWindow,
                    offsetRange: 180),
                      result.pairs >= 12
                else { return }
                if slopeWinner == nil
                    || result.score
                        > (slopeWinner?.score ?? 0) {
                    slopeWinner = (slope, result.offset,
                                   result.score, result)
                }
            }
            for slope in trialSlopes { trySlope(slope) }
            if let winner = slopeWinner {
                var refine = winner.slope - 0.004
                while refine <= winner.slope + 0.0041 {
                    trySlope(refine)
                    refine += 0.001
                }
            }
            if let winner = slopeWinner,
               winner.score >= constantScore + 0.05 {
                // Search retiming maps the candidate to
                // reference + offsetAtAnchor/slope, so
                // the correlated offset scales back up.
                consider(verify(
                    offsetAtAnchor: winner.offset
                        * winner.slope,
                    slope: winner.slope,
                    search: winner.search))
            }
        }
        return best
    }

    /// Speech-energy fallback scoring, ready for a provider
    /// that can supply speech onsets: the same offset+drift
    /// measurement against onset timings. No shipped
    /// provider returns onsets today (see
    /// AVFoundationSpeechActivityProvider), so this path
    /// never fabricates a sync claim.
    static func measureAgainstSpeechOnsets(
        candidate: [SubtitleCueTiming],
        speechOnsets: [Double]
    ) -> SubtitleRetimeMeasurement? {
        let reference = SubtitleReferenceTimings(
            cues: speechOnsets.sorted().map {
                SubtitleCueTiming(start: $0, end: $0 + 1)
            },
            source: .speechActivity, isWindow: true)
        return measureRetime(candidate: candidate,
                             reference: reference)
    }
}

/// Speech-activity fallback interface. A provider returns
/// speech onset times for the playing stream, or nil when
/// it cannot measure them.
protocol SubtitleSpeechActivityProviding: Sendable {
    func speechOnsets(streamURL: String?,
                      headers: [String: String],
                      duration: Double) async -> [Double]?
}

/// Speech-activity fallback using AVFoundation's decoder
/// on a bounded slice of the stream. This works for
/// containers AVFoundation can open (MP4/MOV/HLS); for
/// MKV/remux streams it returns nil honestly and the
/// chosen subtitle remains displayed without a sync claim.
struct AVFoundationSpeechActivityProvider:
    SubtitleSpeechActivityProviding {
    func speechOnsets(streamURL: String?,
                      headers: [String: String],
                      duration: Double) async -> [Double]? {
        guard let streamURL,
              let url = URL(string: streamURL),
              url.scheme == "http" || url.scheme == "https"
        else { return nil }
        let options: [String: Any] = headers.isEmpty
            ? [:]
            : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(
                withMediaType: .audio)
        } catch {
            return nil
        }
        guard let track = tracks.first else { return nil }
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return nil
        }
        let start = duration > 180 ? 60.0 : 0.0
        let slice = min(480.0, max(60.0, duration - start))
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start,
                          preferredTimescale: 600),
            duration: CMTime(seconds: slice,
                             preferredTimescale: 600))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var windows: [Double] = []
        var sumSquares = 0.0
        var sampleCount = 0
        let windowSamples = 1_600 // 100 ms at 16 kHz
        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let sample = output.copyNextSampleBuffer()
            else { break }
            if let block = CMSampleBufferGetDataBuffer(sample) {
                let length = CMBlockBufferGetDataLength(block)
                if length >= 2 {
                    var bytes = [UInt8](repeating: 0,
                                        count: length)
                    let status = bytes.withUnsafeMutableBytes {
                        raw -> OSStatus in
                        guard let base = raw.baseAddress
                        else { return -1 }
                        return CMBlockBufferCopyDataBytes(
                            block, atOffset: 0,
                            dataLength: length,
                            destination: base)
                    }
                    if status == noErr {
                        var index = 0
                        while index + 1 < length {
                            let value = Int16(bitPattern:
                                UInt16(bytes[index])
                                | (UInt16(bytes[index + 1]) << 8))
                            let normalized =
                                Double(value) / 32_768.0
                            sumSquares += normalized * normalized
                            sampleCount += 1
                            if sampleCount >= windowSamples {
                                windows.append(
                                    sqrt(sumSquares
                                         / Double(sampleCount)))
                                sumSquares = 0
                                sampleCount = 0
                            }
                            index += 2
                        }
                    }
                }
            }
            if windows.count >= 4_800 { break }
        }
        reader.cancelReading()
        guard windows.count >= 600 else { return nil }
        let sorted = windows.sorted()
        let median = sorted[sorted.count / 2]
        let loud = sorted[Int(Double(sorted.count) * 0.9)]
        let threshold = max(0.02, median + (loud - median) * 0.45)
        var onsets: [Double] = []
        var wasLoud = false
        for (index, level) in windows.enumerated() {
            let isLoud = level >= threshold
            if isLoud, !wasLoud {
                let time = start + Double(index) * 0.1
                if onsets.last.map({ time - $0 >= 1.0 }) ?? true {
                    onsets.append(time)
                }
            }
            wasLoud = isLoud
        }
        return onsets.count >= 12 ? onsets : nil
    }
}

// MARK: - Matroska embedded-subtitle index reference
//
// Parses the playing MKV/WebM file's own index over HTTP
// range requests: Tracks identifies the embedded subtitle
// track, Cues gives its cue times directly when the muxer
// indexed subtitle entries. mkvmerge usually indexes only
// video keyframes, so when no subtitle cue entries exist
// the reader samples cluster positions from the cue index
// and scans bounded cluster heads for subtitle block
// headers (track + timestamp). Every fetch is size- and
// time-capped and runs beside playback; any failure
// returns nil and the harvested-cues fallback takes over.

enum MatroskaSubtitleIndex {
    struct Track {
        var number: Int = 0
        var type: Int = 0
        var language: String = ""
        var name: String = ""
        var codec: String = ""
        var isForced = false
        var isDefault = false
    }

    struct CueEntry {
        var timeTicks: Int64 = 0
        var track: Int = 0
        var clusterPosition: Int64 = 0
        var relativePosition: Int64? = nil
    }

    struct Head {
        var segmentDataStart: Int64 = 0
        var seekPositions: [UInt32: Int64] = [:]
        var timestampScaleSeconds: Double = 0.001
        var durationSeconds: Double? = nil
        var tracks: [Track] = []
        var cues: [CueEntry] = []
        var clusterBlocks: [(track: Int, time: Double)] = []
    }

    // Element IDs (EBML / Matroska).
    private static let idEBML: UInt32 = 0x1A45_DFA3
    private static let idSegment: UInt32 = 0x1853_8067
    private static let idSeekHead: UInt32 = 0x114D_9B74
    private static let idSeek: UInt32 = 0x4DBB
    private static let idSeekID: UInt32 = 0x53AB
    private static let idSeekPosition: UInt32 = 0x53AC
    private static let idInfo: UInt32 = 0x1549_A966
    private static let idTimestampScale: UInt32 = 0x2AD7_B1
    private static let idDuration: UInt32 = 0x4489
    private static let idTracks: UInt32 = 0x1654_AE6B
    private static let idTrackEntry: UInt32 = 0xAE
    private static let idTrackNumber: UInt32 = 0xD7
    private static let idTrackType: UInt32 = 0x83
    private static let idFlagDefault: UInt32 = 0x88
    private static let idFlagForced: UInt32 = 0x55AA
    private static let idName: UInt32 = 0x536E
    private static let idLanguage: UInt32 = 0x22B5_9C
    private static let idLanguageIETF: UInt32 = 0x22B5_9D
    private static let idCodecID: UInt32 = 0x86
    private static let idCues: UInt32 = 0x1C53_BB6B
    private static let idCuePoint: UInt32 = 0xBB
    private static let idCueTime: UInt32 = 0xB3
    private static let idCueTrackPositions: UInt32 = 0xB7
    private static let idCueTrack: UInt32 = 0xF7
    private static let idCueClusterPosition: UInt32 = 0xF1
    private static let idCueRelativePosition: UInt32 = 0xF0
    private static let idCluster: UInt32 = 0x1F43_B675
    private static let idTimestamp: UInt32 = 0xE7
    private static let idSimpleBlock: UInt32 = 0xA3
    private static let idBlockGroup: UInt32 = 0xA0
    private static let idBlock: UInt32 = 0xA1

    /// Bounded EBML reader over one fetched byte range.
    /// Every read is bounds-checked; malformed input ends
    /// parsing instead of trapping.
    struct Reader {
        var bytes: [UInt8]
        var pos: Int
        var end: Int

        mutating func readID() -> UInt32? {
            guard pos < end else { return nil }
            let first = bytes[pos]
            guard first != 0 else { return nil }
            var length = 1
            var mask: UInt8 = 0x80
            while length <= 4, first & mask == 0 {
                length += 1
                mask >>= 1
            }
            guard length <= 4, pos + length <= end
            else { return nil }
            var value: UInt32 = 0
            for index in 0..<length {
                value = (value << 8) | UInt32(bytes[pos + index])
            }
            pos += length
            return value
        }

        /// EBML variable-size integer; nil = unknown size
        /// (all data bits set), the Matroska streaming form.
        mutating func readSize() -> Int64? {
            guard pos < end else { return nil }
            let first = bytes[pos]
            guard first != 0 else { return nil }
            var length = 1
            var mask: UInt8 = 0x80
            while length <= 8, first & mask == 0 {
                length += 1
                mask >>= 1
            }
            guard length <= 8, pos + length <= end
            else { return nil }
            var value = Int64(first & (mask - 1))
            var allOnes = value == Int64(mask - 1)
            for index in 1..<length {
                let byte = bytes[pos + index]
                if byte != 0xFF { allOnes = false }
                value = (value << 8) | Int64(byte)
            }
            pos += length
            return allOnes ? nil : value
        }

        /// Element header: id, payload range, and whether
        /// the payload extends past this fetched buffer.
        mutating func readElement()
            -> (id: UInt32, start: Int, end: Int,
                truncated: Bool)? {
            guard let id = readID() else { return nil }
            let size = readSize()
            let start = pos
            guard let size else {
                return (id, start, end, false)
            }
            guard size >= 0 else { return nil }
            let declaredEnd = Int64(start) + size
            if declaredEnd > Int64(end) {
                return (id, start, end, true)
            }
            return (id, start, Int(declaredEnd), false)
        }

        func uint(from start: Int, to end: Int) -> Int64 {
            var value: Int64 = 0
            var index = start
            while index < end, index - start < 8 {
                value = (value << 8) | Int64(bytes[index])
                index += 1
            }
            return value
        }

        func floatValue(from start: Int, to end: Int)
            -> Double? {
            let count = end - start
            if count == 4 {
                var bits: UInt32 = 0
                for index in start..<end {
                    bits = (bits << 8) | UInt32(bytes[index])
                }
                return Double(Float(bitPattern: bits))
            }
            if count == 8 {
                var bits: UInt64 = 0
                for index in start..<end {
                    bits = (bits << 8) | UInt64(bytes[index])
                }
                return Double(bitPattern: bits)
            }
            return nil
        }

        func string(from start: Int, to end: Int) -> String {
            guard start < end, end <= bytes.count else {
                return ""
            }
            return String(
                bytes: Array(bytes[start..<end]),
                encoding: .utf8) ?? ""
        }
    }

    private static func parseSeekHead(
        reader: inout Reader, end: Int,
        into head: inout Head
    ) {
        while reader.pos < end {
            guard let element = reader.readElement()
            else { return }
            if element.id == idSeek {
                var seekID: UInt32? = nil
                var seekPosition: Int64? = nil
                var inner = Reader(
                    bytes: reader.bytes, pos: element.start,
                    end: element.end)
                while inner.pos < element.end {
                    guard let child = inner.readElement()
                    else { break }
                    if child.id == idSeekID,
                       child.end - child.start <= 4 {
                        var value: UInt32 = 0
                        for index in child.start..<child.end {
                            value = (value << 8)
                                | UInt32(inner.bytes[index])
                        }
                        seekID = value
                    } else if child.id == idSeekPosition {
                        seekPosition = inner.uint(
                            from: child.start, to: child.end)
                    }
                    inner.pos = child.end
                }
                if let seekID, let seekPosition {
                    head.seekPositions[seekID] = seekPosition
                }
            }
            reader.pos = element.end
            if element.truncated { return }
        }
    }

    private static func parseInfo(
        reader: inout Reader, end: Int,
        into head: inout Head
    ) {
        while reader.pos < end {
            guard let element = reader.readElement()
            else { return }
            if element.id == idTimestampScale {
                let scale = reader.uint(
                    from: element.start, to: element.end)
                if scale > 0 {
                    head.timestampScaleSeconds =
                        Double(scale) / 1_000_000_000
                }
            } else if element.id == idDuration,
                      let duration = reader.floatValue(
                          from: element.start, to: element.end),
                      duration.isFinite, duration > 0 {
                head.durationSeconds = duration
                    * head.timestampScaleSeconds
            }
            reader.pos = element.end
            if element.truncated { return }
        }
    }

    private static func parseTracks(
        reader: inout Reader, end: Int,
        into head: inout Head
    ) {
        while reader.pos < end {
            guard let element = reader.readElement()
            else { return }
            if element.id == idTrackEntry {
                var track = Track()
                var inner = Reader(
                    bytes: reader.bytes, pos: element.start,
                    end: element.end)
                while inner.pos < element.end {
                    guard let child = inner.readElement()
                    else { break }
                    switch child.id {
                    case idTrackNumber:
                        track.number = Int(inner.uint(
                            from: child.start, to: child.end))
                    case idTrackType:
                        track.type = Int(inner.uint(
                            from: child.start, to: child.end))
                    case idFlagDefault:
                        track.isDefault = inner.uint(
                            from: child.start, to: child.end) != 0
                    case idFlagForced:
                        track.isForced = inner.uint(
                            from: child.start, to: child.end) != 0
                    case idName:
                        track.name = inner.string(
                            from: child.start, to: child.end)
                    case idLanguage:
                        if track.language.isEmpty {
                            track.language = inner.string(
                                from: child.start, to: child.end)
                        }
                    case idLanguageIETF:
                        track.language = inner.string(
                            from: child.start, to: child.end)
                    case idCodecID:
                        track.codec = inner.string(
                            from: child.start, to: child.end)
                    default:
                        break
                    }
                    inner.pos = child.end
                    if child.truncated { break }
                }
                if track.number > 0 {
                    head.tracks.append(track)
                }
            }
            reader.pos = element.end
            if element.truncated { return }
        }
    }

    private static func parseCues(
        reader: inout Reader, end: Int,
        into head: inout Head
    ) {
        while reader.pos < end, head.cues.count < 200_000 {
            guard let element = reader.readElement()
            else { return }
            if element.id == idCuePoint {
                var cueTime: Int64 = 0
                var entries: [CueEntry] = []
                var inner = Reader(
                    bytes: reader.bytes, pos: element.start,
                    end: element.end)
                while inner.pos < element.end {
                    guard let child = inner.readElement()
                    else { break }
                    if child.id == idCueTime {
                        cueTime = inner.uint(
                            from: child.start, to: child.end)
                    } else if child.id == idCueTrackPositions {
                        var entry = CueEntry()
                        var positions = Reader(
                            bytes: inner.bytes,
                            pos: child.start, end: child.end)
                        while positions.pos < child.end {
                            guard let field = positions
                                .readElement() else { break }
                            switch field.id {
                            case idCueTrack:
                                entry.track = Int(positions.uint(
                                    from: field.start,
                                    to: field.end))
                            case idCueClusterPosition:
                                entry.clusterPosition =
                                    positions.uint(
                                        from: field.start,
                                        to: field.end)
                            case idCueRelativePosition:
                                entry.relativePosition =
                                    positions.uint(
                                        from: field.start,
                                        to: field.end)
                            default:
                                break
                            }
                            positions.pos = field.end
                            if field.truncated { break }
                        }
                        entries.append(entry)
                    }
                    inner.pos = child.end
                    if child.truncated { break }
                }
                for entry in entries {
                    var timed = entry
                    timed.timeTicks = cueTime
                    head.cues.append(timed)
                }
            }
            reader.pos = element.end
            if element.truncated { return }
        }
    }

    /// Block header: track vint + int16 relative timestamp.
    private static func blockHeader(
        bytes: [UInt8], start: Int, end: Int
    ) -> (track: Int, relativeTicks: Int)? {
        guard start < end else { return nil }
        let first = bytes[start]
        guard first != 0 else { return nil }
        var length = 1
        var mask: UInt8 = 0x80
        while length <= 8, first & mask == 0 {
            length += 1
            mask >>= 1
        }
        guard length <= 8, start + length + 2 <= end
        else { return nil }
        var track = Int(first & (mask - 1))
        for index in 1..<length {
            track = (track << 8) | Int(bytes[start + index])
        }
        let raw = Int(bytes[start + length]) << 8
            | Int(bytes[start + length + 1])
        let relative = raw >= 0x8000 ? raw - 0x10000 : raw
        return (track, relative)
    }

    /// Scan one Cluster payload for block headers. Only
    /// headers are read; payloads are skipped by size, so
    /// a bounded cluster head yields the subtitle blocks
    /// muxed near its start.
    private static func scanCluster(
        reader: inout Reader, end: Int,
        timestampScaleSeconds: Double,
        into blocks: inout [(track: Int, time: Double)]
    ) {
        var clusterTicks: Int64 = 0
        var scanned = 0
        while reader.pos < end, scanned < 20_000 {
            guard let element = reader.readElement()
            else { return }
            scanned += 1
            switch element.id {
            case idTimestamp:
                clusterTicks = reader.uint(
                    from: element.start, to: element.end)
            case idSimpleBlock:
                if let header = blockHeader(
                    bytes: reader.bytes,
                    start: element.start, end: element.end) {
                    let time = Double(
                        clusterTicks
                            + Int64(header.relativeTicks))
                        * timestampScaleSeconds
                    blocks.append((header.track, time))
                }
            case idBlockGroup:
                var inner = Reader(
                    bytes: reader.bytes, pos: element.start,
                    end: element.end)
                while inner.pos < element.end {
                    guard let child = inner.readElement()
                    else { break }
                    if child.id == idBlock,
                       let header = blockHeader(
                           bytes: inner.bytes,
                           start: child.start, end: child.end) {
                        let time = Double(
                            clusterTicks
                                + Int64(header.relativeTicks))
                            * timestampScaleSeconds
                        blocks.append((header.track, time))
                    }
                    inner.pos = child.end
                    if child.truncated { break }
                }
            default:
                break
            }
            reader.pos = element.end
            if element.truncated { return }
        }
    }

    /// Parse the fetched head range (EBML + Segment start).
    static func parseHead(data: Data) -> Head? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4,
              bytes[0] == 0x1A, bytes[1] == 0x45,
              bytes[2] == 0xDF, bytes[3] == 0xA3
        else { return nil }
        var reader = Reader(bytes: bytes, pos: 0,
                            end: bytes.count)
        guard let ebml = reader.readElement(),
              ebml.id == idEBML else { return nil }
        reader.pos = ebml.end
        guard let segment = reader.readElement(),
              segment.id == idSegment else { return nil }
        var head = Head()
        head.segmentDataStart = Int64(segment.start)
        reader.pos = segment.start
        let segmentEnd = segment.end
        var scanned = 0
        while reader.pos < segmentEnd, scanned < 1_000 {
            guard let element = reader.readElement()
            else { break }
            scanned += 1
            var child = Reader(
                bytes: bytes, pos: element.start,
                end: element.end)
            switch element.id {
            case idSeekHead:
                parseSeekHead(reader: &child,
                              end: element.end, into: &head)
            case idInfo:
                parseInfo(reader: &child,
                          end: element.end, into: &head)
            case idTracks:
                parseTracks(reader: &child,
                            end: element.end, into: &head)
            case idCues:
                parseCues(reader: &child,
                          end: element.end, into: &head)
            case idCluster:
                var blocks: [(track: Int, time: Double)] = []
                scanCluster(
                    reader: &child, end: element.end,
                    timestampScaleSeconds:
                        head.timestampScaleSeconds,
                    into: &blocks)
                head.clusterBlocks = blocks
                // Clusters are the programme data; nothing
                // index-like follows inside this head range
                // except a trailing SeekHead/Cues the seek
                // map already points to.
                return head
            default:
                break
            }
            reader.pos = element.end
            if element.truncated { break }
        }
        return head
    }

    /// Parse one fetched element range (Tracks/Info/Cues/
    /// Cluster located through the SeekHead).
    private static func parseLocatedElement(
        data: Data, expectedID: UInt32, into head: inout Head
    ) -> [(track: Int, time: Double)] {
        let bytes = [UInt8](data)
        var reader = Reader(bytes: bytes, pos: 0,
                            end: bytes.count)
        guard let element = reader.readElement(),
              element.id == expectedID else { return [] }
        var child = Reader(bytes: bytes, pos: element.start,
                           end: element.end)
        switch expectedID {
        case idTracks:
            parseTracks(reader: &child, end: element.end,
                        into: &head)
        case idInfo:
            parseInfo(reader: &child, end: element.end,
                      into: &head)
        case idCues:
            parseCues(reader: &child, end: element.end,
                      into: &head)
        case idCluster:
            var blocks: [(track: Int, time: Double)] = []
            scanCluster(
                reader: &child, end: element.end,
                timestampScaleSeconds:
                    head.timestampScaleSeconds,
                into: &blocks)
            return blocks
        default:
            break
        }
        return []
    }

    private static func fetchLocated(
        urlString: String, headers: [String: String],
        head: Head, elementID: UInt32, length: Int,
        timeout: TimeInterval
    ) async -> Data? {
        guard let position = head.seekPositions[elementID],
              position >= 0 else { return nil }
        let start = head.segmentDataStart + position
        guard start >= 0, start < 9_000_000_000_000
        else { return nil }
        guard let result = await AppSubtitles.downloadRange(
            urlString: urlString, headers: headers,
            rangeStart: start, rangeLength: length,
            maxBytes: length, timeout: timeout),
              result.status == 206,
              result.rangeStart == nil
                || result.rangeStart == start
        else { return nil }
        return result.data
    }

    /// Choose the embedded dialogue subtitle track whose
    /// timings reference the programme: plain over SDH,
    /// SDH over forced (forced/signs cues are sparse).
    static func referenceTrack(tracks: [Track]) -> Track? {
        let subtitles = tracks.filter { $0.type == 17 }
        guard !subtitles.isEmpty else { return nil }
        func rank(_ track: Track) -> Int {
            let text = track.name + " " + track.language
            if track.isForced
                || AppSubtitles.isForced(text) {
                return 3
            }
            if AppSubtitles.isSDH(text) { return 2 }
            if track.language.isEmpty
                || track.language == "und" {
                return 1
            }
            return 0
        }
        return subtitles.min {
            rank($0) != rank($1)
                ? rank($0) < rank($1)
                : $0.number < $1.number
        }
    }

    /// Fetch the embedded reference timings for a playing
    /// Matroska stream, or nil when the container, index
    /// or range support does not allow it.
    static func fetchReference(
        urlString: String, headers: [String: String]
    ) async -> SubtitleReferenceTimings? {
        let path = URL(string: urlString)?.path
            .lowercased() ?? ""
        let looksMatroska = path.hasSuffix(".mkv")
            || path.hasSuffix(".webm")
            || path.hasSuffix(".mka")
            || !path.contains(".")
        guard looksMatroska,
              let headResult = await AppSubtitles.downloadRange(
                  urlString: urlString, headers: headers,
                  rangeStart: 0, rangeLength: 2_097_152,
                  maxBytes: 2_097_152, timeout: 10),
              var head = parseHead(data: headResult.data)
        else { return nil }

        if head.tracks.isEmpty,
           let data = await fetchLocated(
               urlString: urlString, headers: headers,
               head: head, elementID: idTracks,
               length: 1_048_576, timeout: 8) {
            _ = parseLocatedElement(
                data: data, expectedID: idTracks, into: &head)
        }
        guard let track = referenceTrack(tracks: head.tracks)
        else { return nil }

        if head.cues.isEmpty,
           let data = await fetchLocated(
               urlString: urlString, headers: headers,
               head: head, elementID: idCues,
               length: 6_291_456, timeout: 12) {
            _ = parseLocatedElement(
                data: data, expectedID: idCues, into: &head)
        }

        func reference(from times: [Double])
            -> SubtitleReferenceTimings? {
            var unique: [Double] = []
            for time in times.sorted()
            where time.isFinite && time >= 0
                && time < 12 * 3600 {
                if let last = unique.last,
                   time - last < 0.05 {
                    continue
                }
                unique.append(time)
            }
            guard unique.count >= 12,
                  let first = unique.first,
                  let last = unique.last,
                  last - first >= 50 else { return nil }
            return SubtitleReferenceTimings(
                cues: unique.map {
                    SubtitleCueTiming(start: $0, end: $0 + 1)
                },
                source: .matroskaIndex,
                isWindow: last - first < 480)
        }

        // Direct subtitle cue index, when the muxer wrote it.
        let indexedTimes = head.cues
            .filter { $0.track == track.number }
            .map {
                Double($0.timeTicks)
                    * head.timestampScaleSeconds
            }
        if let indexed = reference(from: indexedTimes) {
            return indexed
        }

        // Otherwise sample cluster heads at cue-indexed
        // cluster positions and scan for subtitle blocks.
        var times = head.clusterBlocks
            .filter { $0.track == track.number }
            .map(\.time)
        var clusterPositions: [Int64] = []
        var seenPositions = Set<Int64>()
        for cue in head.cues.sorted(
            by: { $0.clusterPosition < $1.clusterPosition })
        where seenPositions.insert(
            cue.clusterPosition).inserted {
            clusterPositions.append(cue.clusterPosition)
        }
        if clusterPositions.count > 20 {
            let stride = Double(clusterPositions.count) / 20
            var sampled: [Int64] = []
            for index in 0..<20 {
                sampled.append(clusterPositions[
                    min(Int(Double(index) * stride),
                        clusterPositions.count - 1)])
            }
            clusterPositions = sampled
        }
        let segmentStart = head.segmentDataStart
        let scale = head.timestampScaleSeconds
        let trackNumber = track.number
        var chunkStart = 0
        while chunkStart < clusterPositions.count {
            let chunk = Array(clusterPositions[
                chunkStart..<min(chunkStart + 4,
                                  clusterPositions.count)])
            chunkStart += chunk.count
            let fetched = await withTaskGroup(
                of: [Double].self
            ) { group in
                for position in chunk {
                    group.addTask {
                        let start = segmentStart + position
                        guard start >= 0,
                              start < 9_000_000_000_000,
                              let result = await AppSubtitles
                                  .downloadRange(
                                      urlString: urlString,
                                      headers: headers,
                                      rangeStart: start,
                                      rangeLength: 327_680,
                                      maxBytes: 327_680,
                                      timeout: 6),
                              result.status == 206,
                              result.rangeStart == nil
                                || result.rangeStart == start
                        else { return [] }
                        var localHead = Head()
                        localHead.timestampScaleSeconds = scale
                        let blocks = parseLocatedElement(
                            data: result.data,
                            expectedID: idCluster,
                            into: &localHead)
                        return blocks
                            .filter { $0.track == trackNumber }
                            .map(\.time)
                    }
                }
                var collected: [Double] = []
                for await batch in group {
                    collected += batch
                }
                return collected
            }
            times += fetched
            if Task.isCancelled { return nil }
        }
        return reference(from: times)
    }
}

extension AppSubtitles {
    /// Build the frozen picker snapshot off the main
    /// thread: scoring up to ~600 add-on files must not
    /// hitch the chrome.
    ///
    /// Order: embedded first (Arabic, unknown, other),
    /// then preferred-language add-on files ranked by
    /// measured timing / release / completeness / text
    /// quality (rankingScores when the background ranking
    /// has run, release score before that) — the best 8
    /// show first, rank 0 labelled «الأفضل», the rest
    /// under «عرض الكل» — then other languages, automatic,
    /// off. Duplicates collapse by identical content when
    /// known, else by release identity, always keeping
    /// the actually selected file as representative.
    ///
    /// The cursor and the sole checkmark stand on the
    /// file actually selected (chosen/displayed add-on
    /// file first, then the active embedded track), never
    /// on a stale engine label or the first row.
    static func pickerSnapshot(
        id: Int, embeddedLabels: [String],
        subtitles: [AddonSubtitle], stream: AddonStream,
        preferredLanguage: String,
        activeEmbeddedLabel: String?,
        selectedAddonURL: String?,
        lastTestedURL: String? = nil,
        lastTestedLabel: String? = nil,
        manuallyOff: Bool, arabicUI: Bool,
        labels: SubtitlePickerLabels,
        rankingScores: [String: Double] = [:],
        contentKeys: [String: String] = [:]
    ) async -> SubtitlePickerSnapshot {
        await Task.detached(priority: .utility) {
            func sameURL(_ a: String?, _ b: String?)
                -> Bool {
                guard let a, let b else { return false }
                return a == b
                    || (a.removingPercentEncoding ?? a)
                        == (b.removingPercentEncoding ?? b)
            }
            func sameLabel(_ a: String?, _ b: String?)
                -> Bool {
                guard let a, let b else { return false }
                let na = normalized(a)
                return !na.trimmingCharacters(
                    in: .whitespaces).isEmpty
                    && na == normalized(b)
            }
            func tags(_ text: String,
                      unknown: Bool) -> String {
                var parts: [String] = []
                if isSDH(text),
                   !text.lowercased().contains("sdh") {
                    parts.append(labels.sdhTag)
                }
                if isForced(text),
                   !text.lowercased().contains("forced") {
                    parts.append(labels.forcedTag)
                }
                if unknown { parts.append(labels.unknownTag) }
                return parts.isEmpty
                    ? "" : " — " + parts.joined(separator: " · ")
            }

            // Embedded rows. Engine labels are embedded
            // only in build 63 (add-on files never join
            // the engine track list), so no external-track
            // exclusion is needed or wanted.
            var embedded: [SubtitlePickerEntry] = []
            var seenEmbedded = Set<String>()
            var labelPool = embeddedLabels
            if let activeEmbeddedLabel, !manuallyOff,
               selectedAddonURL == nil,
               !labelPool.contains(where: {
                   sameLabel($0, activeEmbeddedLabel)
               }) {
                labelPool.append(activeEmbeddedLabel)
            }
            for label in labelPool {
                let key = normalized(label)
                guard seenEmbedded.insert(key).inserted
                else { continue }
                let arabic = isArabicText(label)
                let unknown = !arabic
                    && isUnknownLanguageText(label)
                embedded.append(SubtitlePickerEntry(
                    id: "emb|" + label, kind: .embedded,
                    title: label + tags(label,
                                        unknown: unknown),
                    embeddedLabel: label,
                    isArabic: arabic,
                    isUnknownLanguage: unknown,
                    isActive: !manuallyOff
                        && selectedAddonURL == nil
                        && sameLabel(label,
                                     activeEmbeddedLabel)))
            }
            func embeddedRank(
                _ entry: SubtitlePickerEntry) -> Int {
                let variant = isSDHOrForced(
                    entry.embeddedLabel ?? "") ? 1 : 0
                if entry.isArabic { return variant }
                if entry.isUnknownLanguage { return 2 + variant }
                return 4 + variant
            }
            embedded.sort {
                let (a, b) = (embeddedRank($0),
                              embeddedRank($1))
                return a != b ? a < b : $0.title < $1.title
            }

            // Add-on rows, ranked + deduped.
            struct Scored {
                var subtitle: AddonSubtitle
                var score: Double
                var isPreferred: Bool
                var isArabic: Bool
                var isSelected: Bool
            }
            let scored: [Scored] = subtitles.map { subtitle in
                let text = candidateText(subtitle)
                let preferred = wamdaLanguageMatches(
                        subtitle.lang,
                        preferred: preferredLanguage)
                    || wamdaLanguageMatches(
                        text, preferred: preferredLanguage)
                return Scored(
                    subtitle: subtitle,
                    score: rankingScores[subtitle.url]
                        ?? metadataScore(
                            subtitle: subtitle,
                            stream: stream),
                    isPreferred: preferred,
                    isArabic: isArabicText(subtitle.lang)
                        || isArabicText(text),
                    isSelected: !manuallyOff
                        && sameURL(subtitle.url,
                                   selectedAddonURL))
            }.sorted {
                if $0.isPreferred != $1.isPreferred {
                    return $0.isPreferred
                }
                return $0.score != $1.score
                    ? $0.score > $1.score
                    : $0.subtitle.trackName
                        < $1.subtitle.trackName
            }
            var addon: [SubtitlePickerEntry] = []
            var addonKeys: [String: Int] = [:]
            for item in scored {
                let subtitle = item.subtitle
                let text = candidateText(subtitle)
                let key = contentKeys[subtitle.url]
                    ?? dedupeKey(subtitle)
                let entry = SubtitlePickerEntry(
                    id: "ext|" + subtitle.url, kind: .addon,
                    title: (item.isArabic
                        ? (arabicUI
                            ? "ترجمة عربية"
                            : "Arabic subtitle")
                        : subtitle.lang + " subtitle")
                        + tags(text, unknown: false),
                    detail: subtitle.source ?? "",
                    subtitleURL: subtitle.url,
                    isArabic: item.isArabic,
                    isActive: item.isSelected,
                    score: item.score,
                    section: subtitle.source ?? "")
                if let existing = addonKeys[key] {
                    // Duplicate: keep the best-ranked,
                    // unless the duplicate is the file
                    // actually selected — that exact row
                    // must exist for the cursor.
                    if item.isSelected,
                       !addon[existing].isActive {
                        addon[existing] = entry
                    }
                    continue
                }
                addonKeys[key] = addon.count
                addon.append(entry)
            }
            // Rank + numbering among preferred-language
            // add-on files, in ranked order. The detail
            // line carries the add-on name per row.
            var rank = 0
            for index in addon.indices {
                let url = addon[index].subtitleURL ?? ""
                let isPreferred = scored.first {
                    $0.subtitle.url == url
                }?.isPreferred ?? false
                guard isPreferred else { continue }
                addon[index].rank = rank
                addon[index].isBest = rank == 0
                if let tagRange = addon[index].title
                    .range(of: " — ") {
                    addon[index].title.insert(
                        contentsOf: " \(rank + 1)",
                        at: tagRange.lowerBound)
                } else {
                    addon[index].title += " \(rank + 1)"
                }
                rank += 1
            }

            var entries: [SubtitlePickerEntry] = []
            entries += embedded
            entries += addon
            entries.append(SubtitlePickerEntry(
                id: "automatic", kind: .automatic,
                title: labels.automatic))
            entries.append(SubtitlePickerEntry(
                id: "off", kind: .off,
                title: labels.off,
                isActive: manuallyOff))
            // Exactly one file carries the checkmark: the
            // selected add-on file, else the active
            // embedded track, else none (automatic/off).
            if manuallyOff {
                for index in entries.indices
                where entries[index].kind != .off {
                    entries[index].isActive = false
                }
            } else {
                let candidates = entries.indices.filter {
                    entries[$0].isActive
                        && entries[$0].kind != .off
                }
                if candidates.count > 1 {
                    let winner = candidates.first {
                        sameURL(entries[$0].subtitleURL,
                                selectedAddonURL)
                    } ?? candidates[0]
                    for index in candidates
                    where index != winner {
                        entries[index].isActive = false
                    }
                }
            }
            let noArabic = !entries.contains { $0.isArabic }
            // Cursor: actually selected file, else last
            // chosen/tested entry in this list, else
            // automatic (off when manually off).
            let lastTested = entries.first { entry in
                sameURL(entry.subtitleURL, lastTestedURL)
                    || sameLabel(entry.embeddedLabel,
                                 lastTestedLabel)
            }
            let selected = manuallyOff
                ? "off"
                : (entries.first {
                        $0.isActive && $0.kind != .off
                    }?.id
                   ?? lastTested?.id
                   ?? "automatic")
            return SubtitlePickerSnapshot(
                id: id, labels: labels, entries: entries,
                selectedID: selected,
                noArabicFound: noArabic, arabicUI: arabicUI)
        }.value
    }
}

/// Playhead clock for the host-drawn add-on subtitle
/// overlay. Engines report into it; only the overlay
/// observes it, so clock ticks never redraw the player
/// chrome. `note` also stamps arrival time so the overlay
/// can interpolate between ticks without drifting past
/// the last reported position by more than a second.
final class AppSubtitleClock: ObservableObject {
    @Published var playhead: Double = 0
    private(set) var lastReported: Double = 0
    private(set) var lastReportAt = Date.distantPast

    func note(_ time: Double) {
        guard time.isFinite, time >= 0 else { return }
        lastReported = time
        lastReportAt = Date()
        if abs(time - playhead) >= 0.04 {
            playhead = time
        }
    }

    func reset(to time: Double) {
        let value = time.isFinite ? max(time, 0) : 0
        playhead = value
        lastReported = value
        lastReportAt = Date()
    }

    /// Interpolated playhead for display: reported time
    /// plus elapsed×speed while playing, capped one
    /// second past the last report (buffering freeze).
    func estimatedPlayhead(now: Date, isPaused: Bool,
                           speed: Double) -> Double {
        if isPaused { return playhead }
        let elapsed = now.timeIntervalSince(lastReportAt)
        guard elapsed > 0, elapsed < 5 else {
            return playhead
        }
        let rate = speed.isFinite
            ? min(max(speed, 0.25), 3) : 1
        return min(playhead + elapsed * rate,
                   lastReported + 1)
    }
}

/// Host-drawn add-on subtitle overlay (build 63): the app
/// draws the chosen file itself, honouring the approved
/// appearance settings (font, size, colour, background,
/// position) and the manual offset + verified drift.
/// Lookup time = playhead − offset + drift·(playhead −
/// anchor); a positive offset shows subtitles later.
struct AppSubtitleOverlayView: View {
    @ObservedObject var clock: AppSubtitleClock
    var document: AppSubtitleDocument
    var offsetMs: Int
    var driftRate: Double
    var driftAnchorSeconds: Double
    var settings: CustomizationSettings
    var controlsVisible: Bool
    var isPaused: Bool
    var speed: Double

    private func activeCues(at playhead: Double)
        -> [AppSubtitleCue] {
        let offset = Double(
            SubtitleOffsetStore.clamped(offsetMs)) / 1000
        var lookup = playhead - offset
        if driftRate != 0, abs(driftRate) <= 0.06 {
            lookup += driftRate
                * (playhead - driftAnchorSeconds)
        }
        let cues = document.cues
        // Binary search: last cue starting at/before lookup.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= lookup {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var active: [AppSubtitleCue] = []
        var index = low - 1
        // Walk back over overlapping cues (signs + dialogue),
        // bounded so a pathological file cannot stall draw.
        while index >= 0, active.count < 2,
              low - index <= 8 {
            let cue = cues[index]
            if cue.start <= lookup, lookup < cue.end {
                active.append(cue)
            }
            index -= 1
        }
        return Array(active.reversed())
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 0.1)) {
            context in
            let playhead = clock.estimatedPlayhead(
                now: context.date, isPaused: isPaused,
                speed: speed)
            let active = activeCues(at: playhead)
            if !active.isEmpty {
                VStack {
                    if settings.subtitlePosition != .center {
                        Spacer()
                    }
                    ForEach(active) { cue in
                        cueView(cue)
                    }
                    if settings.subtitlePosition
                        == .lowerThird {
                        Spacer().frame(
                            height: controlsVisible
                                ? PlayerChromeLayout
                                    .skipBottomPaddingVisible + 80
                                : 150)
                    } else if settings.subtitlePosition
                                == .center {
                        Spacer()
                    } else {
                        Spacer().frame(
                            height: controlsVisible
                                ? PlayerChromeLayout
                                    .skipBottomPaddingVisible
                                : 64)
                    }
                }
                .padding(.horizontal, 90)
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func cueView(_ cue: AppSubtitleCue) -> some View {
        let subtitleScale = min(max(
            settings.subtitleScale * settings.textScale,
            0.3), 2.5)
        Text(cue.text)
            .font(settings.subtitleFontChoice.font(
                size: min(max(40 * subtitleScale, 24), 88),
                weight: .semibold))
            .foregroundColor(
                Color(hex: settings.subtitleColorHex)
                    ?? .white)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(settings.subtitleBackground
                        ? Color.black.opacity(0.65)
                        : Color.clear)
            .cornerRadius(12)
    }
}

/// The ONE custom subtitle picker, serving both the
/// below-bar subtitle button and the subtitle-file panel.
/// Focus is bound to the actually selected row's identity
/// and scrolled to it on open; content is the frozen
/// snapshot (Equatable on the snapshot only, so
/// clock-driven host redraws skip this view entirely);
/// Back/Menu closes and the host returns focus to the
/// subtitle button that opened it.
///
/// Build 63 list: embedded Arabic first, then the best 8
/// ranked add-on Arabic files (rank 1 labelled «الأفضل»),
/// the rest under «عرض الكل». Other languages stay behind
/// «إظهار كل اللغات»; the no-Arabic guard shows everything
/// with a notice. If the selected file sits beyond the
/// best 8 (or in another language), the list opens already
/// expanded so the cursor lands on that exact file.
struct SubtitlePickerView: View, Equatable {
    var snapshot: SubtitlePickerSnapshot
    var onSelect: (SubtitlePickerEntry) -> Void
    var onClose: () -> Void

    static func == (lhs: SubtitlePickerView,
                    rhs: SubtitlePickerView) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    @State private var showAllEntries = false
    @State private var showAllLanguages = false
    @FocusState private var focusedID: String?
    /// Focus-claim bookkeeping: once focus has LANDED on
    /// the selected row, a later move away is the
    /// viewer's and retries stop; before landing, a
    /// competing initial focus (first row) must not count
    /// as the viewer moving.
    @State private var didLandOnSelected = false
    @State private var userMovedFocus = false
    /// Last row actually stood on (build 64): a focus
    /// drop reclaims THIS row, not always the selected
    /// one the viewer had already walked away from.
    @State private var lastFocusedID: String? = nil

    private var rankedAddonCount: Int {
        snapshot.entries.filter { $0.rank != nil }.count
    }

    private var hasOtherLanguages: Bool {
        snapshot.entries.contains {
            ($0.kind == .addon || $0.kind == .embedded)
                && !$0.isArabic && !$0.isUnknownLanguage
        }
    }

    private var visibleEntries: [SubtitlePickerEntry] {
        snapshot.entries.filter { entry in
            if entry.kind == .automatic || entry.kind == .off {
                return true
            }
            if entry.id == snapshot.selectedID
                || entry.isActive {
                return true
            }
            let languageVisible = showAllLanguages
                || snapshot.noArabicFound
                || entry.isArabic
                || (entry.kind == .embedded
                    && entry.isUnknownLanguage)
            guard languageVisible else { return false }
            // Best 8 ranked add-on files first; the rest
            // wait under «عرض الكل».
            if let rank = entry.rank, rank >= 8,
               !showAllEntries {
                return false
            }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(snapshot.labels.title)
                .font(.readex(size: 30, weight: .bold))
                .foregroundColor(.white)
            if snapshot.noArabicFound {
                Text(snapshot.labels.noArabicNotice)
                    .font(.readex(size: 24, weight: .semibold))
                    .foregroundColor(
                        Color(red: 233 / 255, green: 196 / 255,
                              blue: 106 / 255))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading,
                               spacing: 10) {
                        ForEach(visibleEntries) { entry in
                            if showsSectionHeader(entry) {
                                Text(entry.kind == .embedded
                                     ? snapshot.labels
                                         .embeddedSection
                                     : snapshot.labels
                                         .addonSection)
                                    .font(.readex(
                                        size: 23,
                                        weight: .bold))
                                    .foregroundColor(
                                        Color(red: 233 / 255,
                                              green: 196 / 255,
                                              blue: 106 / 255))
                                    .padding(.top, 8)
                            }
                            row(entry)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 4)
                }
                .frame(height: 430)
                .task {
                    // Expand first when the selected file
                    // is beyond the best 8 / another
                    // language, so its row exists for the
                    // focus claim below.
                    if let selected = snapshot.entries.first(
                        where: { $0.id == snapshot.selectedID }) {
                        if let rank = selected.rank, rank >= 8 {
                            showAllEntries = true
                        }
                        if !selected.isArabic,
                           !selected.isUnknownLanguage,
                           selected.kind == .addon
                            || selected.kind == .embedded {
                            showAllLanguages = true
                        }
                    }
                    // Land on the selected row, scrolled
                    // to it — never the first row. Retry
                    // while LazyVStack realizes the row,
                    // unless the viewer has moved focus
                    // after landing.
                    for delayMs in [0, 150, 250, 400, 600] {
                        if delayMs > 0 {
                            try? await Task.sleep(
                                for: .milliseconds(delayMs))
                        }
                        guard !Task.isCancelled,
                              !userMovedFocus else { return }
                        if focusedID == snapshot.selectedID {
                            didLandOnSelected = true
                            return
                        }
                        proxy.scrollTo(snapshot.selectedID,
                                       anchor: .center)
                        focusedID = snapshot.selectedID
                    }
                }
                .onChange(of: focusedID) { newValue in
                    if let newValue {
                        lastFocusedID = newValue
                    }
                    if newValue == snapshot.selectedID {
                        didLandOnSelected = true
                    } else if didLandOnSelected,
                              newValue != nil {
                        userMovedFocus = true
                    } else if newValue == nil,
                              didLandOnSelected {
                        // Focus trap backstop (build 64:
                        // the surface underneath is
                        // disabled while the picker is
                        // open, so this should not fire):
                        // reclaim the row last stood on;
                        // only Back/close leaves.
                        let reclaim = lastFocusedID
                            ?? snapshot.selectedID
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.15) {
                            if focusedID == nil {
                                focusedID = reclaim
                            }
                        }
                    }
                }
            }
            if rankedAddonCount > 8 {
                Button {
                    showAllEntries.toggle()
                } label: {
                    Label(showAllEntries
                          ? snapshot.labels.showBestOnly
                          : snapshot.labels.showAllEntries,
                          systemImage: showAllEntries
                              ? "star"
                              : "list.bullet")
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
                .buttonStyle(PlayerFocusButtonStyle(
                    cornerRadius: 12, scale: 1.03))
                .foregroundColor(.white)
                .focused($focusedID,
                         equals: "__showAllEntries__")
            }
            if hasOtherLanguages {
                Button {
                    showAllLanguages.toggle()
                } label: {
                    Label(showAllLanguages
                          ? snapshot.labels.showArabicOnly
                          : snapshot.labels.showAll,
                          systemImage: showAllLanguages
                              ? "captions.bubble"
                              : "globe")
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
                .buttonStyle(PlayerFocusButtonStyle(
                    cornerRadius: 12, scale: 1.03))
                .foregroundColor(.white)
                .focused($focusedID,
                         equals: "__showAllLanguages__")
            }
        }
        .font(.readex(size: 26))
        .padding(28)
        .frame(width: 880)
        .playerSolid(cornerRadius: 22)
        .background(
            Color.black.opacity(0.55),
            in: RoundedRectangle(cornerRadius: 22,
                                 style: .continuous))
        .environment(\.layoutDirection,
                     snapshot.arabicUI
                         ? .rightToLeft : .leftToRight)
        .focusSection()
        // No defaultFocus: it competed with the
        // selected-row claim above and could land the
        // cursor on the first row.
        .onExitCommand { onClose() }
    }

    /// Section header above the first visible embedded
    /// row and the first visible add-on row. Add-on rows
    /// carry their add-on name in the detail line.
    private func showsSectionHeader(
        _ entry: SubtitlePickerEntry) -> Bool {
        guard entry.kind == .embedded
                || entry.kind == .addon else {
            return false
        }
        return visibleEntries.first {
            $0.kind == entry.kind
        }?.id == entry.id
    }

    private func row(_ entry: SubtitlePickerEntry)
        -> some View {
        Button {
            onSelect(entry)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: entry.isActive
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(entry.isActive
                        ? Color(red: 233 / 255,
                                green: 196 / 255,
                                blue: 106 / 255)
                        : .white.opacity(0.6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !entry.detail.isEmpty {
                        Text(entry.detail)
                            .font(.readex(size: 21))
                            .foregroundColor(
                                .white.opacity(0.65))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                if entry.isBest {
                    Text(snapshot.labels.bestTag)
                        .font(.readex(size: 21,
                                      weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(
                            Color(red: 233 / 255,
                                  green: 196 / 255,
                                  blue: 106 / 255),
                            in: Capsule())
                }
                if entry.isActive,
                   entry.kind != .off {
                    Text(snapshot.labels.activeTag)
                        .font(.readex(size: 21,
                                      weight: .bold))
                        .foregroundColor(
                            Color(red: 233 / 255,
                                  green: 196 / 255,
                                  blue: 106 / 255))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(PlayerFocusButtonStyle(
            cornerRadius: 12, scale: 1.02))
        .foregroundColor(.white)
        .focused($focusedID, equals: entry.id)
        .id(entry.id)
    }
}

/// The ONE focus identity inside the subtitle panel
/// (build 64). It used to be four separate Bool
/// FocusStates (close / embedded / add-ons / sync):
/// setting one true programmatically never cleared
/// the others, so the highlighted row and the row
/// that actually held focus could disagree — OK on
/// «مزامنة» opened the add-ons, OK on «من الإضافات»
/// did nothing. One enum value cannot disagree with
/// itself, and the offset steppers are bound too so
/// a focus reclaim can never steal from them.
enum SubtitlePanelFocus: Hashable {
    case close
    case embedded
    case addon
    case sync
    /// Offset stepper: row 0 = balance, 1 = audio;
    /// index 0...4 = -large, -small, +small, +large,
    /// reset.
    case offset(row: Int, index: Int)
}

// MARK: - Player screen (engine host + fallback ladder)

/// Non-rendering player bookkeeping (item 1 flicker / item 9
/// perf). These values change on every remote press and every
/// progress tick; as @State each write invalidated PlayerView
/// (and with it the remux chrome + its Menu anchors) — browsing
/// an open audio/subtitle menu redrew the anchor under the
/// presented menu on every arrow press, and the per-second
/// progress writes did the same once a second. A plain class
/// held in @State mutates without invalidating anything; only
/// values the body actually draws stay @State.
final class PlayerBookkeeping {
    var resumeSeconds: Double = 0
    var watchedSeconds: Double = 0
    var lastProgressTime: Double? = nil
    var lastScrobbleCheckpoint: Date = .distantPast
    var lastFraction: Double = 0
    var lastProgressAt = Date()
    var controlsHideTask: Task<Void, Never>? = nil
    var menuOpenSince = Date.distantPast
    var lastMenuActivityAt = Date.distantPast
    var menuExpiryTask: Task<Void, Never>? = nil
    var lastMenuClosedAt = Date.distantPast
    var lastRemotePressType: UIPress.PressType? = nil
    var lastRemotePressAt = Date.distantPast
    var lastProgressWriteAt = Date.distantPast
    var lastWrittenFraction: Double = -1
    var pendingSeekTarget: Double? = nil
    var pendingSeekAt = Date.distantPast
    // Single focus owner (build 43, items 6+10): the
    // control-bar position the viewer last chose, so
    // chrome hide/show and skip-pill appearance/hiding
    // restore THEIR place instead of forcing the timeline
    // (focusedControl = 0) or zero. Values are the shared
    // playerFocus ids (see PlayerView; build 44 remap,
    // no play button): 0 timeline, 1 previous episode,
    // 2 back-10, 3 forward-10, 4 next episode,
    // 5 audio, 6 subtitles, 7 source, 8 subtitle-file,
    // 9 close, 10 skip pill, 11 hidden anchor.
    var lastBarFocus: Int? = nil
    /// Last transport-bar button landed on (build 53):
    /// Down from timeline returns here. Build 55:
    /// first use is the middle slot (8, subtitles),
    /// never an extreme end.
    var lastTransportFocus: Int = {
        // Build 57: last-used slot survives across
        // presentations/episodes, so entry starts
        // directly there — never left/play by default.
        let stored = UserDefaults.standard.integer(
            forKey: "wamda.player.lastTransportFocus")
        return [12, 4, 13, 8, 5, 7, 14].contains(stored)
            ? stored : 8
    }()
    /// Build 55: while a panel close / chrome wake
    /// transaction settles, geometric focus landings
    /// must not be recorded as the viewer's last slot.
    var suppressFocusRecordingUntil = Date.distantPast
    /// Focus value held before the skip pill took focus;
    /// restored when the pill hides (never zero-forced).
    var preSkipFocus: Int? = nil
    /// Pending skip-pill focus steal (build 45,
    /// item 1): an arrow press must NOT cancel it —
    /// the pill always takes focus when it appears,
    /// except while a menu / subtitle panel / picker
    /// is open or the player is exiting, and it
    /// re-steals when that blocker closes.
    var skipFocusTask: Task<Void, Never>? = nil
    /// Last subtitle entry chosen in the picker or
    /// verified by sync (build 45, item 6): the
    /// picker's cursor stands here when no entry is
    /// currently active. Identity only — URL and/or
    /// track label, never an offset.
    var lastTestedSubtitleURL: String? = nil
    var lastTestedSubtitleLabel: String? = nil
    /// Build 63 app-owned subtitles: parsed add-on
    /// documents cached by URL (picker re-picks and
    /// ranking reuse them; bounded), the embedded
    /// reference timings fetched once per presentation,
    /// and whether background ranking has completed.
    var subtitleDocumentCache: [String: AppSubtitleDocument] = [:]
    var subtitleDocumentCacheOrder: [String] = []
    var subtitleReference: SubtitleReferenceTimings? = nil
    var subtitleReferenceAttempted = false
    var subtitleRankingCompleted = false
    /// Toast expiry generation (build 64): each toast
    /// schedules its own hard dismissal; a newer toast
    /// bumps the generation so a stale timer can never
    /// clear it, and no cancellation path can strand
    /// the current toast on screen.
    var subtitleToastGeneration = 0
    /// Last subtitle-panel row the viewer stood on, so
    /// picker return / focus reclaim land back there
    /// instead of always resetting to the first row.
    var lastSubtitlePanelFocus: SubtitlePanelFocus? = nil
    var skipFocusGeneration = 0
    /// Skip pressed (or auto-skip due) before the engine
    /// reported its first progress: target stored and
    /// applied at first progress, never seeking a
    /// not-yet-ready engine (item 10).
    var pendingSkipSegment: SkipSegment? = nil
    var pendingSkipAutomatic = false
    var pendingSkipForceNext = false
    /// Skip-seek verification (build 46, chunk A): a
    /// skip seek is fire-and-forget on both engines
    /// (remux nonce -> Task, native player.seek with
    /// no completion), so a seek dropped by a
    /// not-ready / reloading engine was final and the
    /// segment replayed until a second press. The
    /// press now verifies the playhead reached the
    /// target and re-issues the SAME seek, bounded.
    var skipSeekVerifyTask: Task<Void, Never>? = nil
    var skipSeekGeneration = 0
    /// Logo session generation (item 7): bumped per
    /// presentation/profile/title check so a late logo
    /// can never write into another title's session.
    var logoGeneration = 0
    /// Start badge (build 44, item 11) shown once per
    /// presentation, at first progress; never re-shown
    /// on chrome wake or engine fallback.
    var startBadgeShown = false
}

struct PlayerEpisodeRow: Identifiable, Equatable {
    var id: String
    var season: Int
    var title: String
    var detail: String
    var isCurrent: Bool
}

struct PlayerSourceRow: Identifiable, Equatable {
    var id: String
    var title: String
    var detail: String
    var isCurrent: Bool
    var playable: Bool
}

struct PlayerView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let request: PlaybackRequest
    /// Next/previous episode (transport buttons, and تخطي النهاية
    /// for next): the detail page closes this player, selects
    /// that episode and auto-plays the «إعداداتي» match. Nil when
    /// there is no such episode.
    var onNextEpisode: (() -> Void)? = nil
    var onPreviousEpisode: (() -> Void)? = nil
    var episodeRows: [PlayerEpisodeRow] = []
    var sourceRows: [PlayerSourceRow] = []
    var onSelectEpisode: ((String) -> Void)? = nil
    var onSelectSource: ((String, Double) -> Void)? = nil

    @State private var engineOverride: PlayerEngineKind?
    @State private var didFallback = false
    @State private var book = PlayerBookkeeping()
    /// Cached engine selection + native HDR hint (item 9):
    /// the selector parses the stream title, and `engine` is
    /// read many times per body pass — recomputing it (and
    /// the HDR parse) on every clock tick was pure waste.
    @State private var baseEngine: PlayerEngineKind?
    @State private var cachedHDRHint: String
    /// Resume position at entry (sanitized in onAppear).
    /// Skip-default windows derive from this, NOT the live
    /// resumeSeconds, which advances with the playhead and
    /// made the default intro target chase currentTime + 85.
    @State private var initialResumeSeconds: Double

    init(request: PlaybackRequest,
         onNextEpisode: (() -> Void)? = nil,
         onPreviousEpisode: (() -> Void)? = nil,
         episodeRows: [PlayerEpisodeRow] = [],
         sourceRows: [PlayerSourceRow] = [],
         onSelectEpisode: ((String) -> Void)? = nil,
         onSelectSource: ((String, Double) -> Void)? = nil) {
        self.request = request
        self.onNextEpisode = onNextEpisode
        self.onPreviousEpisode = onPreviousEpisode
        self.episodeRows = episodeRows
        self.sourceRows = sourceRows
        self.onSelectEpisode = onSelectEpisode
        self.onSelectSource = onSelectSource
        _initialResumeSeconds = State(
            initialValue: request.resumeSeconds)
        _cachedHDRHint = State(
            initialValue: Self.nativeHDRHint(request.stream))
        // Build 44, item 2: seed synchronously from the
        // shared cache so a warm logo renders on the
        // first frame instead of flashing title text.
        let seededLogo = LogoArtwork.cachedImage(
            logoURLString: request.logo)
        _logoImage = State(initialValue: seededLogo)
        _logoLoadedURL = State(
            initialValue: seededLogo != nil
                ? LogoArtwork.resolvedURL(request.logo)
                : nil)
    }
    @State private var failureMessage: String?
    @State private var failureMessageTask: Task<Void, Never>?
    /// Engine views mount only after onAppear has sanitized
    /// the resume position and loaded speed/offsets: mounting
    /// first raced those (native started at 1x and at a
    /// completed title's credits before the fix-ups ran).
    @State private var engineReady = false
    /// True once the CURRENT engine has reported progress;
    /// gates the pause emblem and clears the fallback banner.
    @State private var currentEngineProgressed = false
    // Player extras: speed, sleep timer, offsets, stats overlay.
    @StateObject private var nativeController = NativePlaybackController()
    @State private var speed: Double = 1.0
    @State private var sleepOption: SleepTimerOption = .off
    @State private var sleepDeadline: Date?
    /// Subtitle-file panel (item 3): opened by the ⇄ button in
    /// the below-bar row (remux) — file list + موازنة offset.
    @State private var showSubtitlePanel = false
    enum PlayerListPanel { case episodes, sources }
    @State private var listPanel: PlayerListPanel? = nil
    @State private var listPanelSeason: Int? = nil
    @FocusState private var listPanelFocus: String?
    @State private var subtitleFileFocusNonce = 0
    @FocusState private var subtitlePanelFocus:
        SubtitlePanelFocus?
    @State private var showStats = false
    @State private var stats = PlaybackStats()
    @State private var subtitleOffsetMs: Int = 0
    @State private var audioOffsetMs: Int = 0
    @State private var extrasLoaded = false
    @State private var pauseCommand = 0
    // Trakt scrobble state (throttled; see recordProgress/onDisappear).
    @State private var scrobbleStarted = false
    // Pause card / finish time / cinema
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var isPaused = false
    // Skip segments (المقدمة / الملخص / النهاية)
    @State private var chapterSegments: [SkipSegment] = []
    @State private var autoSkippedSegments: Set<SkipSegmentKind> = []
    @State private var dismissedSegments: Set<SkipSegmentKind> = []
    // Build 43, item 10 (root fix): no consumed-pill
    // keep-alive, no press shield, no interception flags.
    // The skip pill is a real focused button under the
    // single playerFocus owner below; one native press
    // activates it and nothing else can fire for that
    // press, because focus was actually on the pill.
    @State private var remuxSeekTarget: Double = 0
    @State private var remuxSeekNonce: Int = 0
    // Subtitle sync (مزامنة الترجمة), two-stage honest
    // message: «جاري الموازنة» first, then «تمت المزامنة»
    // ONLY after a strong embedded-reference measurement
    // with the retime actually applied, else
    // «فشلت المزامنة» — with the chosen file still shown.
    enum SubtitleSyncToast: Equatable {
        case checking
        case synced(offsetMs: Int)
        /// Embedded track active: same release as the
        /// video, nothing measured — say so honestly
        /// instead of claiming a verified sync.
        case embedded
        case failed
    }
    @State private var subtitleToast: SubtitleSyncToast? = nil
    @State private var subtitleToastTask: Task<Void, Never>?
    @State private var sourceChangedToast = false
    @State private var subtitleSyncAttempted = false
    @State private var embeddedSubtitleLabels: [String] = []
    /// Embedded cue timings harvested via the engine's
    /// secondary track (any dialogue language): the
    /// fallback timing reference when the Matroska index
    /// cannot be read. Never displayed.
    @State private var embeddedReferenceCues:
        [SubtitleCueTiming] = []
    /// Active EMBEDDED track label (engine-drawn), nil
    /// while an add-on file is selected/displayed.
    @State private var activeSubtitleLabel: String?
    /// Embedded label the host asked the remux engine to
    /// select; add-on files never travel this path.
    @State private var subtitleSelectionName: String?
    @State private var subtitleSelectionNonce: Int = 0
    /// Manually chosen / remembered add-on file. Stays
    /// selected even when download or sync fails.
    @State private var chosenSubtitleURL: String?
    /// Add-on file actually selected for display (manual
    /// or automatic pick); the picker cursor/checkmark
    /// stand here.
    @State private var activeAddonSubtitleURL: String?
    /// Parsed add-on document the host overlay draws.
    @State private var appSubtitleDocument:
        AppSubtitleDocument? = nil
    @StateObject private var appSubtitleClock =
        AppSubtitleClock()
    /// Background ranking evidence for the picker:
    /// final score + content identity per add-on URL.
    @State private var subtitleRankingScores:
        [String: Double] = [:]
    @State private var subtitleContentKeys:
        [String: String] = [:]
    // Custom subtitle picker (items 5+6+7b): one frozen
    // snapshot serving the bar button and the panel;
    // return focus goes back to whichever opened it.
    enum SubtitlePickerReturn { case bar, panel }
    @State private var subtitlePickerSnapshot:
        SubtitlePickerSnapshot? = nil
    @State private var subtitlePickerReturn:
        SubtitlePickerReturn = .bar
    @State private var subtitlePickerPending = false
    @State private var subtitlePickerOpenNonce = 0
    /// Viewer explicitly turned subtitles off in the
    /// picker (focus/checkmark state for the next open).
    @State private var subtitleManuallyOff = false
    /// Source identity the current offset belongs to:
    /// a manual adjustment for THIS source survives
    /// re-syncs; any other source starts at its own
    /// exact saved entry or zero.
    @State private var subtitleOffsetSourceKey: String? = nil
    /// Verified drift correction: rate = slope-1,
    /// anchored where the offset was measured. Zero
    /// unless a strong embedded-reference fit proved it.
    @State private var subtitleDriftRate: Double = 0
    @State private var subtitleDriftAnchorSeconds: Double = 0
    /// Host -> remux "subtitles off" command (picker).
    @State private var subtitleOffNonce = 0
    // Controls chrome (item 28): visible on entry / any press, hides
    // after a few seconds, paused included (build 44, item 8);
    // Back closes an open menu/panel/picker, else exits.
    @State private var controlsVisible = true
    // Menu-open chrome suspension (round 9, item 1): while an
    // audio/subtitle/source Menu is
    // open, auto-hide is suspended entirely. SwiftUI Menu has
    // no open/close callback on tvOS, so openness is inferred
    // from focus leaving the menu anchor right after a Select
    // press (see setMenuOpen / RemuxPlayerView focus tracking)
    // and cleared on focus return, selection, exit, fallback,
    // disappear, or an inactivity expiry — chrome can never
    // stick visible forever.
    @State private var menuOpen = false
    /// Last remote press (type + time) from the press observer;
    /// validates menu-open inference (Select just before focus
    /// left the anchor = menu opened; arrows = focus moved).
    /// Which panel row opened the picker, so closing
    /// it returns the cursor to that exact row
    /// («من الإضافات» back to «من الإضافات»).
    @State private var subtitlePickerReturnFocus:
        SubtitlePanelFocus? = nil
    /// Background ranking + retime measurement; separate
    /// from subtitleSyncTask so the provisional pick and
    /// its display never wait on downloads.
    @State private var subtitleRankingTask: Task<Void, Never>?
    /// Identity guard: a cancelled ranking task must
    /// never clear/complete its replacement.
    @State private var subtitleRankingToken = 0
    /// User adjusted the subtitle offset by hand this
    /// session: automatic retiming must not fight them.
    @State private var manualSubtitleOffsetAdjusted = false
    @State private var togglePlayNonce = 0
    // Smooth exit (Infuse-like): fade to black first, tear
    // the engine down under the black, then dismiss — see
    // exitPlayer. isExiting also locks out chrome/failure
    // handling once the exit starts.
    @State private var isExiting = false
    @State private var remuxStopNonce = 0
    /// Generation isolation: bumped on fallback/exit so async
    /// work (subtitle sync, chapter load, failure banner) from
    /// a dead engine/presentation cannot act on the new one.
    @State private var playbackGeneration = 0
    @State private var exitGeneration = 0
    @State private var subtitleSyncTask: Task<Void, Never>?
    @State private var bothEnginesFailed = false
    @State private var didMarkWatched = false
    @State private var didHandleEnd = false
    @State private var nextEpisodeCountdown: Int? = nil
    @State private var nextEpisodeCountdownTask:
        Task<Void, Never>? = nil
    @State private var engineMountGeneration = 0
    /// THE single focus owner for the whole player
    /// (build 43, items 6+10; build 44 remap, no play
    /// button): 0 timeline, 1 previous, 2 back-10,
    /// 3 forward-10, 4 next, 5 audio, 6 subtitles,
    /// 7 source, 8 subtitle-file, 9 close, 10 skip
    /// pill, 11 hidden anchor — all in this one
    /// FocusState, handed to RemuxPlayerView as a
    /// binding. No second Bool focus state competes
    /// with it, so focus can never be in two places.
    @FocusState private var playerFocus: Int?
    /// Clearlogo owned by the player SESSION (item 7):
    /// survives the loading overlay unmounting at the
    /// first frame; nil = title-text fallback.
    @State private var logoImage: UIImage?
    @State private var logoLoadedURL: String?
    /// Start badge (item 11): resolution + audio, first
    /// seconds of the episode only.
    @State private var startBadgeVisible = false
    @State private var startBadgeLabel = ""
    @State private var startBadgeTask: Task<Void, Never>?
    /// Diagnostics overlay (Settings toggle, off by
    /// default): last press / skip-seek samples, written
    /// ONLY while the toggle is on.
    @State private var diagLastPress = "-"
    @State private var diagSeekSample = "seek=- t1=- t2=-"
    @State private var diagSeekTask: Task<Void, Never>?

    /// Original dialogue language to prefer (build
    /// 45, item 12): the request's code, only while
    /// the setting is on and the code is known.
    /// Nil = current preferred-language behaviour.
    private var originalAudioCode: String? {
        guard store.settings.originalAudioPreferred,
              let raw = request.originalLanguageCode?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
                .lowercased(),
              !raw.isEmpty, raw != "original"
        else { return nil }
        return raw
    }

    /// Preferred subtitle language for selection/ranking:
    /// "original" means Arabic add-on subtitles (build 56
    /// rule preserved); an explicit other language stands.
    private var preferredSubtitleLanguage: String {
        let language = store.settings.preferredSubtitleLanguage
        return language == "original" ? "ar" : language
    }

    /// An add-on file is the selected subtitle (manual,
    /// remembered or automatic): the engine must not draw
    /// an embedded track over the host overlay, and the
    /// picker cursor stands on that file.
    private var addonSubtitleSelected: Bool {
        !subtitleManuallyOff
            && activeSubtitleLabel == nil
            && (activeAddonSubtitleURL != nil
                || chosenSubtitleURL != nil)
    }

    private var traktIdentity: TraktIdentity? {
        TraktIdentity.parse(videoID: request.videoID,
                            metaID: request.metaID, type: request.type)
    }

    private var engine: PlayerEngineKind {
        engineOverride ?? baseEngine
            ?? PlayerEngineSelector.select(
                for: request.stream,
                preference: store.settings.playerPreference)
    }

    /// Diagnostics overlay switch (Settings, another
    /// agent's toggle). Read live; off = no overlay and
    /// no diagnostic state writes anywhere below.
    private var diagnosticsEnabled: Bool {
        UserDefaults.standard
            .bool(forKey: "wamdaDiagnosticsOverlay")
    }

    private func noteDiagPress(_ code: String) {
        guard diagnosticsEnabled else { return }
        diagLastPress = code + "@f"
            + (playerFocus.map(String.init) ?? "-")
    }

    /// Sample the playhead 1 s and 2 s after a skip seek
    /// (diagnostics only; the seek itself is unchanged).
    private func noteDiagSkipSeek(target: Double) {
        guard diagnosticsEnabled, target.isFinite else {
            return
        }
        diagSeekTask?.cancel()
        diagSeekSample = "seek=\(Int(target)) t1=- t2=-"
        diagSeekTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            let t1 = Int(currentSeconds)
            diagSeekSample = "seek=\(Int(target))"
                + " t1=\(t1) t2=-"
            try? await Task.sleep(
                nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            diagSeekSample = "seek=\(Int(target))"
                + " t1=\(t1) t2=\(Int(currentSeconds))"
        }
    }

    /// Why a skip-pill focus steal would / would not be
    /// allowed right now, mirroring skipStealAllowed's
    /// conditions in order (build 45, item 1: the pill
    /// always steals except menu/panel/picker/exiting;
    /// navigation, focus position, chrome visibility
    /// and engine no longer block it).
    private var diagStealCode: String {
        guard let segment = activeSkipSegment else {
            return "blocked:no-seg"
        }
        guard skipPillIsManual(segment) else {
            return "blocked:auto"
        }
        if menuOpen { return "blocked:menu" }
        if showSubtitlePanel { return "blocked:panel" }
        if subtitlePickerSnapshot != nil
            || subtitlePickerPending {
            return "blocked:picker"
        }
        if isExiting { return "blocked:exiting" }
        return playerFocus == 10
            ? "allowed:focused" : "allowed:always"
    }

    /// Photographable diagnostic codes, top-trailing
    /// (physical right). Codes/numbers only — never
    /// URLs, tokens or titles.
    private var diagnosticsOverlay: some View {
        let skip = activeSkipSegment.map {
            "\($0.kind.rawValue)@\(Int($0.targetSeconds))"
        } ?? "-"
        return VStack(alignment: .trailing, spacing: 2) {
            Text("DIAG eng=\(engine.rawValue)"
                 + " chrome=\(controlsVisible ? 1 : 0)"
                 + " menu=\(menuOpen ? 1 : 0)"
                 + " panel=\(showSubtitlePanel ? 1 : 0)"
                 + " paused=\(isPaused ? 1 : 0)")
            Text("focus="
                 + (playerFocus.map(String.init) ?? "-")
                 + " last=\(diagLastPress)")
            Text("skip=\(skip) steal=\(diagStealCode)")
            Text("\(diagSeekSample)"
                 + " t=\(Int(currentSeconds))"
                 + "/\(Int(durationSeconds))")
        }
        .font(.system(size: 20, weight: .semibold,
                      design: .monospaced))
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.78))
        .clipShape(RoundedRectangle(cornerRadius: 12,
                                    style: .continuous))
        .padding(.top, 56)
        .padding(.trailing, 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topTrailing)
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
    }

    /// Start badge (item 11): resolution + audio ONLY,
    /// top-left (physical), non-focusable, ~4 s at the
    /// first episode start, then gone for the session.
    private var startBadge: some View {
        Text(startBadgeLabel)
            .font(.readex(size: 24, weight: .semibold))
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.8),
                    radius: 6, y: 1)
            .padding(.top, 56)
            .padding(.leading, 60)
            .frame(maxWidth: .infinity,
                   maxHeight: .infinity,
                   alignment: .topLeading)
            .environment(\.layoutDirection, .leftToRight)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    /// Show the start badge once, at first progress.
    /// Labels are title-derived, so they carry the same
    /// honest "(source)" mark as the stats overlay; no
    /// measured resolution is available this early on
    /// either engine without the stats pipeline.
    private func showStartBadgeOnce() {
        guard !book.startBadgeShown, !request.isTrailer,
              !isExiting else { return }
        book.startBadgeShown = true
        let info = StreamParser.parse(request.stream)
        // Photo-exact top-left, no box: 4K Dolby Vision
        // E-AC-3 5.1 (only stated parts, never guessed).
        let audio = [info.audioLabel, info.audioChannels]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let label = [info.qualityLabel,
                     info.hdr.isHDR ? info.hdr.label : "",
                     audio]
            .filter { !$0.isEmpty }
            .joined(separator: "   ")
        guard !label.isEmpty else { return }
        startBadgeLabel = label
        withAnimation(.easeOut(duration: 0.25)) {
            startBadgeVisible = true
        }
        startBadgeTask?.cancel()
        startBadgeTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) {
                startBadgeVisible = false
            }
        }
    }

    private func handleRemotePress(
        _ type: UIPress.PressType) {
        book.lastRemotePressType = type
        book.lastRemotePressAt = Date()
        noteDiagPress(
            type == .select ? "select"
            : type == .playPause ? "playPause"
            : type == .upArrow ? "up"
            : type == .downArrow ? "down"
            : type == .leftArrow ? "left"
            : type == .rightArrow ? "right"
            : "press")
        if menuOpen {
            // Browsing inside an open menu is
            // activity: it extends the menu-open
            // expiry, and the chrome is already
            // pinned by setMenuOpen. Build 44,
            // item 8: the inference can never
            // stick over hidden chrome — if the
            // chrome is somehow gone, the state
            // is stale by definition: zero it
            // and bring the bar back.
            book.lastMenuActivityAt = Date()
            if !controlsVisible {
                clearMenuOpen()
                showControls()
            }
            return
        }
        // Build 46, chunk A: an arrow press is
        // manual navigation — the viewer has
        // taken over, so a pending skip-seek
        // verification must not re-issue its
        // seek under them.
        if type == .upArrow || type == .downArrow
            || type == .leftArrow
            || type == .rightArrow {
            cancelSkipSeekVerification()
        }
        // Build 45, item 1: an arrow press does
        // NOT cancel a pending skip-pill steal
        // and does not block later steals — the
        // pill always takes focus when it
        // appears (menu/panel/picker/exiting
        // excepted). Once it has landed the
        // viewer can still arrow away freely;
        // no pending steal remains to fight.
        showControls()
    }

    @ViewBuilder
    private var engineSurface: some View {
        if !engineReady {
            Color.black.ignoresSafeArea()
        } else if let urlString = request.stream.url, let url = URL(string: urlString) {
            switch engine {
            case .native:
                NativePlayerView(
                    url: url,
                    headers: request.stream.requestHeaders,
                    hdrHintLabel: cachedHDRHint,
                    startPosition: book.resumeSeconds,
                    controller: nativeController,
                    speed: speed,
                    // Build 45, item 12: original
                    // dialogue language wins while the
                    // setting is on and known.
                    preferredAudioLanguage:
                        originalAudioCode
                        ?? store.settings
                            .preferredAudioLanguage,
                    // A remembered add-on file is drawn
                    // by the host overlay; AVKit must not
                    // also select an embedded track.
                    preferredSubtitleLanguage:
                        chosenSubtitleURL == nil
                            && !addonSubtitleSelected
                        ? store.settings
                            .preferredSubtitleLanguage
                        : "original",
                    // Build 43, item 10 (fast engine,
                    // conservative): AVKit's transport
                    // is NEVER hidden for the skip pill
                    // — hiding it would cut the audio /
                    // subtitle menus. The pill is a
                    // focusable host button above it;
                    // chrome visibility alone drives
                    // showsPlaybackControls, as before.
                    controlsVisible: controlsVisible,
                    statsVisible: controlsVisible
                        && showStats,
                    matchContentEnabled:
                        store.settings.matchContentEnabled,
                    onProgress: { time, duration in
                        recordProgress(currentTime: time,
                                       duration: duration,
                                       from: .native)
                    },
                    onFailure: { handleFailure(of: .native) },
                    onStats: { if engine == .native, controlsVisible,
                               showStats,
                               stats != $0 { stats = $0 } },
                    onPlayingChange: { playing in
                        if engine == .native, engineReady,
                           isPaused == playing {
                            isPaused = !playing
                        }
                    },
                    onSubtitleClock: { time in
                        appSubtitleClock.note(time)
                    }
                )
                .ignoresSafeArea()
                .id(engineMountGeneration)
            case .remux:
                RemuxPlayerView(
                    request: request,
                    url: url,
                    startPosition: book.resumeSeconds,
                    speed: speed,
                    audioOffsetMs: audioOffsetMs,
                    pauseCommand: pauseCommand,
                    togglePlayNonce: togglePlayNonce,
                    controlsVisible: controlsVisible,
                    playerFocus: $playerFocus,
                    lastTransportFocus: { book.lastTransportFocus },
                    skipPillVisible: activeSkipSegment
                        .map { skipPillIsManual($0) }
                        ?? false,
                    logoImage: logoImage,
                    statsVisible: showStats,
                    // Build 45, item 5: a remux
                    // interaction ping may only restart
                    // the hide timer while chrome is
                    // up; it can never resurrect a
                    // hidden bar. Waking is the press
                    // observer's / hidden anchor's job.
                    onInteraction: {
                        if controlsVisible {
                            showControls()
                        }
                    },
                    seekTarget: remuxSeekTarget,
                    seekNonce: remuxSeekNonce,
                    // Build 46, chunk A: a manual
                    // scrub/scan in the remux chrome
                    // is a user seek — it cancels a
                    // pending skip-seek verification
                    // (host seekPlayback covers the
                    // hidden-anchor and native paths).
                    onManualSeek: {
                        cancelSkipSeekVerification()
                    },
                    onOKTogglePlay: {
                        togglePlaybackFromOK()
                    },
                    subtitleSelectionName: subtitleSelectionName,
                    subtitleSelectionNonce: subtitleSelectionNonce,
                    engineSubtitlesSuppressed:
                        addonSubtitleSelected,
                    subtitleOffNonce: subtitleOffNonce,
                    subtitlesExplicitlyOff: subtitleManuallyOff,
                    onSubtitleTracks: { labels, active in
                        if embeddedSubtitleLabels != labels {
                            embeddedSubtitleLabels = labels
                        }
                        // While an add-on file is selected
                        // the engine's active embedded
                        // track is not the viewer's
                        // subtitle; never let it claim the
                        // picker checkmark/cursor.
                        let reported = addonSubtitleSelected
                            ? nil : active
                        if activeSubtitleLabel != reported {
                            activeSubtitleLabel = reported
                        }
                    },
                    onEmbeddedReferenceCues: { timings in
                        embeddedReferenceCues = timings
                    },
                    onSubtitleClock: { time in
                        appSubtitleClock.note(time)
                    },
                    onProgress: { time, duration in
                        recordProgress(currentTime: time,
                                       duration: duration,
                                       from: .remux)
                    },
                    onFailure: { handleFailure(of: .remux) },
                    onPlayingChange: { playing in
                        if engine == .remux, engineReady,
                           isPaused == playing {
                            isPaused = !playing
                        }
                    },
                    stopNonce: remuxStopNonce,
                    onMenuOpenChange: { open in
                        setMenuOpen(open)
                    },
                    onSubtitleFileTap: {
                        toggleSubtitlePanel()
                    },
                    onSubtitlePickerTap: {
                        openSubtitlePicker(returnTo: .bar)
                    },
                    onEpisodesTap: {
                        openListPanel(.episodes)
                    },
                    onSourcesTap: {
                        openListPanel(.sources)
                    },
                    subtitleFileFocusNonce:
                        subtitleFileFocusNonce,
                    onNextEpisode: onNextEpisode.map {
                        next in {
                            exitPlayer(next,
                                       advancingToNext: true)
                        }
                    },
                    onPreviousEpisode:
                        onPreviousEpisode.map {
                            previous in
                            { exitPlayer(previous) }
                        },
                    onClose: { exitPlayer { dismiss() } },
                    onStats: { if engine == .remux, controlsVisible,
                              showStats,
                              stats != $0 { stats = $0 } }
                )
                .ignoresSafeArea()
                .id(engineMountGeneration)
            }
        } else {
            unplayableView
        }
    }

    @ViewBuilder
    private var playerOverlays: some View {
        // Build 63: host-drawn add-on subtitle, under the
        // panel/picker/toast but over either engine.
        if let appSubtitleDocument, !subtitleManuallyOff,
           !isExiting {
            AppSubtitleOverlayView(
                clock: appSubtitleClock,
                document: appSubtitleDocument,
                offsetMs: subtitleOffsetMs,
                driftRate: subtitleDriftRate,
                driftAnchorSeconds:
                    subtitleDriftAnchorSeconds,
                settings: store.settings,
                controlsVisible: controlsVisible,
                isPaused: isPaused, speed: speed)
        }
        // Pre-playback loading (item 5): dimmed backdrop +
        // large clearlogo until the first frame. The remux
        // path draws its own (it owns hasFirstFrame); the
        // host covers engine-not-ready and the native path,
        // whose first progress tick is the first-frame
        // signal available here.
        if !isExiting, !bothEnginesFailed,
           !engineReady
            || (engine == .native
                && !currentEngineProgressed) {
            PlayerLoadingArtworkView(request: request,
                                     logoImage: logoImage)
        }
        // Pause emblem cancelled by Rakan — do not display.
        skipSegmentOverlay
            .disabled(subtitlePageOpen)
        nextEpisodeCountdownOverlay
        subtitleSyncToast
        sourceChangedToastView
        topChromeOverlay
            .opacity(controlsVisible ? 1 : 0)
            .disabled(!controlsVisible || subtitlePageOpen)
            .allowsHitTesting(controlsVisible
                              && !subtitlePageOpen)
        if showSubtitlePanel, controlsVisible, !isExiting,
           subtitlePickerSnapshot == nil, listPanel == nil {
            subtitleFilePanel
        }
        if let subtitlePickerSnapshot, !isExiting {
            // Frozen snapshot + Equatable view: the
            // 1 s clock rebuilds the host, not this.
            SubtitlePickerView(
                snapshot: subtitlePickerSnapshot,
                onSelect: { entry in
                    selectSubtitlePickerEntry(entry)
                },
                onClose: {
                    closeSubtitlePicker(refocus: true)
                })
                .equatable()
                .id(subtitlePickerSnapshot.id)
                .transition(.opacity)
        }
        if listPanel != nil, !isExiting {
            playerListPanel
                .transition(.opacity)
        }
        if showStats, controlsVisible,
           !store.cinemaModeActive { statsOverlay }
        // Remux shows remaining / ends-at in the row under
        // its glass bar; the badge remains for the native
        // (AVKit) path, which has no custom bar.
        if engine == .native, controlsVisible,
           !request.isTrailer {
            VStack(alignment: .leading, spacing: 6) {
                Spacer()
                // Build 45, item 4: ALWAYS the
                // clearlogo (title text only inside
                // the logo view when no logo loaded),
                // paused large / playing smaller —
                // never logo-when-paused vs
                // plain-text-when-playing. Reserved
                // height keeps the episode line from
                // jumping while the logo loads.
                PlayerClearLogoView(
                    image: logoImage,
                    title: request.title,
                    maxWidth: isPaused ? 820 : 560,
                    maxHeight: isPaused ? 170 : 76,
                    titleFontSize: isPaused ? 56 : 44)
                    .frame(height: isPaused ? 170 : 76,
                           alignment: .bottomLeading)
                if !request.subtitleLine.isEmpty {
                    Text(request.subtitleLine)
                        .font(.readex(size: 24, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 90).padding(.bottom, PlayerChromeLayout.skipBottomPaddingVisible)
            .shadow(color: .black.opacity(0.8), radius: 8, y: 2)
            .animation(.easeOut(duration: 0.25),
                       value: isPaused)
            .allowsHitTesting(false)
        }
        if engine == .native, durationSeconds > 0,
           !request.isTrailer {
            finishTimeBadge
                .opacity(controlsVisible ? 1 : 0)
        }
        if startBadgeVisible, !isExiting {
            startBadge
        }
        // Exit fade: picture + chrome dissolve to black
        // over 0.25 s before teardown/dismissal, so
        // leaving an episode never cuts abruptly to a
        // black hang (see exitPlayer).
        Color.black
            .ignoresSafeArea()
            .opacity(isExiting ? 1 : 0)
            .animation(.easeInOut(duration: 0.25),
                       value: isExiting)
            .allowsHitTesting(false)
        if let failureMessage, !isExiting {
            VStack {
                Text(failureMessage)
                    .font(.readex(size: 22, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 16)
                    .playerSolid(cornerRadius: 16)
                Spacer()
            }
            .padding(.horizontal, 90)
            .padding(.top, 60)
            .allowsHitTesting(bothEnginesFailed)
        }
        if bothEnginesFailed, !isExiting {
            VStack {
                Spacer()
                Button(store.tr("إعادة المحاولة", "Retry")) {
                    retryAfterFailure()
                }
                .font(.readex(size: 27, weight: .semibold))
                .buttonStyle(PlayerFocusButtonStyle(
                    cornerRadius: 14, scale: 1.06))
                .foregroundColor(.white)
                .disabled(subtitlePageOpen)
            }
            .padding(.bottom, 120)
        }
        if diagnosticsEnabled {
            diagnosticsOverlay
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Any remote press brings the control bar back
            // and restarts its hide timer, wherever focus
            // sits. Build 43, item 10: that is ALL this
            // observer does now — the Select-interception
            // skip branch is deleted. The skip pill is a
            // real focused button; Select skips only when
            // focus is actually on it, natively, once.
            RemotePressObserver { type in
                handleRemotePress(type)
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            // Build 64 focus trap: while the subtitle
            // page is open the engine surface (bar,
            // timeline, menus, AVKit transport) is
            // disabled, so the cursor cannot walk out
            // of the page onto the episode controls.
            // Playback itself is unaffected; the close
            // paths re-enable and refocus together.
            engineSurface
                .disabled(subtitlePageOpen)

            // Invisible focus anchor while chrome is hidden, so any
            // remote press lands somewhere we can react to (show
            // controls) instead of triggering an invisible button.
            if !controlsVisible, activeSkipSegment == nil,
               !subtitlePageOpen {
                Button {
                    // Build 57: OK with chrome hidden
                    // pauses/resumes, not just opens
                    // the bar. Remux routes through its
                    // select observer (scrub-commit
                    // gate); native toggles here.
                    if engine == .native {
                        togglePlaybackFromOK()
                    } else {
                        showControls()
                    }
                } label: {
                    Color.clear.frame(maxWidth: .infinity,
                                      maxHeight: .infinity)
                }
                // No glass border: this anchor fills the screen, so
                // its focus ring framed the picture.
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.0, glassBorder: false))
                .focused($playerFocus, equals: 11)
                .opacity(0.01)
                // Move handling lives ONLY on this hidden anchor:
                // a player-wide onMoveCommand competed with focus
                // movement between transport controls. While
                // chrome is hidden, left/right seek and show the
                // bar; up/down just show it. The time bar is
                // always LTR (start at the left in both
                // languages), so left = back, right = forward.
                .onMoveCommand { direction in
                    switch direction {
                    case .left:
                        // Remux: the press observer owns
                        // tap/hold seek (build 52) — this
                        // anchor seeking too doubled every
                        // hidden-chrome arrow. Native has
                        // no observer seek, so it seeks here.
                        if engine == .native {
                            seekPlayback(by: -10)
                        }
                    case .right:
                        if engine == .native {
                            seekPlayback(by: 10)
                        }
                    default:
                        break
                    }
                    showControls()
                }
            }

            playerOverlays
        }
        .background(Color.black)
        // Back (build 44, item 9): an open menu / panel /
        // picker closes, once; otherwise one press exits
        // directly, bar visible or not. No player-wide
        // onMoveCommand:
        // it competed with transport focus movement; showing
        // the bar is driven by focus changes, button presses,
        // play/pause, and the hidden anchor's move handler.
        .onPlayPauseCommand {
            showControls()
            // AVKit toggles play/pause itself on the native path;
            // the remux surface has no system handling, so drive it.
            if engine == .remux { togglePlayNonce += 1 }
        }
        .onExitCommand {
            noteDiagPress("menu")
            guard !isExiting else { return }
            // Build 44, items 5+8+9: Back with the
            // subtitle picker open closes only the picker
            // and returns focus to its subtitle button.
            if listPanel != nil {
                closeListPanel()
                return
            }
            if subtitlePickerSnapshot != nil
                || subtitlePickerPending {
                closeSubtitlePicker(refocus: true)
                return
            }
            // Back with a menu open closes THAT only,
            // once. Zeroing the inferred state here
            // (instead of swallowing the press) means it
            // can never stick, and re-arming via
            // showControls restarts the auto-hide.
            if menuOpen {
                clearMenuOpen()
                if controlsVisible { showControls() }
                // Blocker closed: a manual pill that
                // appeared under the menu steals now
                // (build 45, item 1).
                focusSkipButtonSoon()
                return
            }
            if showSubtitlePanel {
                closeSubtitlePanel(refocus: true)
            } else {
                // Mid-episode: exit directly on one press,
                // regardless of bar visibility.
                exitPlayer { dismiss() }
            }
        }
        .onChange(of: isPaused) { paused in
            if paused {
                showControls()
                // Resume plumbing: pausing (remote toggle
                // on either engine, watchdog, end) saves
                // the position immediately, bypassing the
                // recordProgress write throttle.
                flushProgressWrite()
            }
        }
        .onChange(of: activeSkipSegment?.kind) { kind in
            // Build 45, item 1: a manual pill ALWAYS
            // takes focus when it appears — navigation,
            // focus position, chrome visibility and
            // engine do not block it. Only an open
            // menu / subtitle panel / picker or exiting
            // defers the steal to that blocker's close.
            cancelSkipFocusSteal()
            guard kind != nil else {
                // Pill hid: restore the pre-pill focus
                // value (or the saved bar position), never
                // a forced timeline/zero.
                if playerFocus == 10 {
                    let restore = [book.preSkipFocus,
                                   book.lastBarFocus]
                        .compactMap { $0 }
                        .first { $0 != 10 && $0 != 11 }
                    playerFocus = controlsVisible
                        ? (restore
                            ?? validatedTransportFocus(
                                book.lastTransportFocus))
                        : 11
                }
                book.preSkipFocus = nil
                return
            }
            if menuOpen || showSubtitlePanel
                || subtitlePickerSnapshot != nil
                || subtitlePickerPending {
                return
            }
            focusSkipButtonSoon()
        }
        .onChange(of: showSubtitlePanel) { open in
            if !open { focusSkipButtonSoon() }
        }
        .onChange(of: subtitlePanelFocus) { focus in
            if let focus {
                book.lastSubtitlePanelFocus = focus
            } else if showSubtitlePanel,
                      subtitlePickerSnapshot == nil,
                      !subtitlePickerPending, !isExiting {
                // Focus dropped inside the page (the
                // focused row was disabled/unmounted,
                // e.g. balance steppers when an embedded
                // track took over): reclaim the
                // remembered row instead of stranding
                // the cursor nowhere / on the player.
                claimSubtitlePanelFocus(
                    validSubtitlePanelFocus(
                        book.lastSubtitlePanelFocus))
            }
        }
        .onChange(of: playerFocus) { focus in
            // Focus trap (build 50, item 10): while the
            // subtitle panel / picker is open, focus
            // landing on the chrome (timeline etc.) is
            // pulled back inside; only Back/close exits.
            if let focus, focus != 11, subtitlePageOpen {
                // Backstop only: the surface underneath
                // is disabled while the page is open, so
                // this should never fire. If it does,
                // reclaim the row the viewer was on —
                // not always the first row — and never
                // claim a panel row under the picker.
                playerFocus = nil
                if showSubtitlePanel,
                   subtitlePickerSnapshot == nil {
                    claimSubtitlePanelFocus(
                        validSubtitlePanelFocus(
                            book.lastSubtitlePanelFocus))
                }
                return
            }
            // Track the viewer's bar position for
            // hide/show restore (item 6). Skip pill and
            // hidden anchor are not bar positions.
            // Build 55: landings during a panel-close /
            // wake transaction are the focus engine's,
            // not the viewer's — never record them.
            guard Date() >= book.suppressFocusRecordingUntil
            else { return }
            if let focus, focus != 10, focus != 11 {
                book.lastBarFocus = focus
            }
            if let focus,
               [12, 4, 13, 8, 5, 7, 14].contains(focus) {
                book.lastTransportFocus = focus
                UserDefaults.standard.set(
                    focus,
                    forKey: "wamda.player.lastTransportFocus")
            }
        }
        .onChange(of: showStats) { open in
            // Fresh stats immediately on open (item 8):
            // publishing pauses while hidden, so opening
            // asks the native engine for a value now;
            // the remux view republishes on the same
            // signal via statsVisible.
            if open, engine == .native {
                nativeController.publishStatsNow()
            }
        }
        .onAppear {
            // Build 57: claim the last-used button slot
            // before the engine/bar mount, so the focus
            // engine never parks on left/play first.
            beginFocusTransition()
            if playerFocus == nil || playerFocus == 11 {
                playerFocus = validatedTransportFocus(
                    book.lastTransportFocus)
            }
            if baseEngine == nil {
                baseEngine = PlayerEngineSelector.select(
                    for: request.stream,
                    preference: store.settings.playerPreference)
            }
            showControls()
            if request.sourceChangedNotice {
                withAnimation { sourceChangedToast = true }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 3.5) {
                    withAnimation {
                        sourceChangedToast = false
                    }
                }
            }
            store.isPlaybackActive = true
            store.cinemaModeActive = store.settings.cinemaModeEnabled
            guard !extrasLoaded else {
                engineReady = true
                return
            }
            extrasLoaded = true
            speed = wamdaClamped(
                store.settings.defaultPlaybackSpeed, 0.5, 2,
                fallback: 1)
            book.resumeSeconds = wamdaClamped(
                request.resumeSeconds, 0, 12 * 3600)
            showStats = store.settings.showPlaybackStats
                && !store.cinemaModeActive
            chosenSubtitleURL = request.preferredSubtitleURL
            activeAddonSubtitleURL = request.preferredSubtitleURL
            // Build 63: the remembered add-on file is
            // downloaded/parsed/drawn by the app; its
            // track name never goes to the engine.
            subtitleSelectionName = nil
            book.lastTestedSubtitleURL =
                request.preferredSubtitleURL
            book.lastTestedSubtitleLabel =
                request.preferredSubtitleTrackName
            appSubtitleClock.reset(to: book.resumeSeconds)
            // Saved offset: ONLY the entry saved for this
            // exact chosen file. No legacy per-video
            // value, no global setting is inherited; an
            // unknown/automatic source starts at zero and
            // sync applies the exact entry (or zero) when
            // the source becomes known.
            if let chosen = request.subtitles.first(
                where: { $0.url == chosenSubtitleURL }) {
                resetSubtitleOffset(external: chosen)
            } else {
                resetSubtitleOffsetToZero()
            }
            audioOffsetMs = min(max(store.audioOffsetMs(
                videoID: request.videoID), -5000), 5000)
            // Resume-after-complete: a stored fraction at/over
            // the completion threshold (legacy saves kept
            // ~0.97) must restart from the beginning, not
            // reopen on the credits and instantly re-complete.
            if !request.isTrailer,
               let fraction = store.activeProfile
                   .progress[request.videoID],
               fraction.isFinite, fraction >= 0.95 {
                book.resumeSeconds = 0
            }
            initialResumeSeconds = book.resumeSeconds
            engineReady = true
        }
        .task {
            // Sleep-timer watchdog (minute options).
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Pause detection fallback (engines also report
                // play/pause directly): progress stopped
                // advancing. Threshold must exceed the native
                // 1 s progress tick plus jitter — at 2.5 s
                // against the old 5 s tick the pause emblem
                // blinked on/off during normal playback.
                if durationSeconds > 0, currentEngineProgressed,
                   !isExiting,
                   Date().timeIntervalSince(book.lastProgressAt) > 8,
                   book.lastFraction < 0.99 {
                    if !isPaused { isPaused = true }
                }
                if let sleepDeadline, Date() >= sleepDeadline {
                    self.sleepDeadline = nil
                    sleepOption = .off
                    pausePlayback()
                }
            }
        }
        .task { await loadChapterSegments() }
        // Logo session (item 7): owned here, not by the
        // loading overlay, so first frame cannot cancel
        // it. Playback never waits on it (or on TMDB).
        .task { await loadSessionLogo() }
        .onDisappear {
            playbackGeneration += 1
            exitGeneration += 1
            book.controlsHideTask?.cancel()
            cancelSkipFocusSteal()
            cancelSkipSeekVerification()
            book.logoGeneration += 1
            failureMessageTask?.cancel()
            startBadgeTask?.cancel()
            diagSeekTask?.cancel()
            book.subtitleToastGeneration += 1
            subtitleToastTask?.cancel()
            subtitleSyncTask?.cancel()
            subtitleRankingTask?.cancel()
            clearMenuOpen()
            store.isPlaybackActive = false
            store.cinemaModeActive = false
            guard !request.isTrailer else { return }
            flushProgressWrite()
            store.recordWatchSession(
                videoID: request.videoID, metaID: request.metaID,
                type: request.type, name: request.title,
                genres: request.genres, seconds: book.watchedSeconds,
                completed: book.lastFraction >= 0.9)
            // Exit scrobble: >=90% counts as watched on Trakt; below
            // that, pause saves the playback position for Infuse/Wamda.
            guard scrobbleStarted, !store.isGuestMode,
                  traktIdentity != nil,
                  book.lastFraction.isFinite, book.lastFraction > 0
            else { return }
            store.trakt.scrobble(
                book.lastFraction >= 0.9 ? .stop : .pause,
                identity: traktIdentity,
                progressPercent: wamdaClamped(
                    book.lastFraction, 0, 1) * 100)
        }
    }

    /// One automatic fallback to the other engine; after that, stop and
    /// explain instead of looping. Manual preference is respected first,
    /// fallback only happens on an actual load failure.
    private func handleFailure(of failed: PlayerEngineKind) {
        // Never resurrect/swap engines mid-exit, and ignore a
        // late failure from the engine we already left (it
        // must not declare "both failed" over a fallback that
        // is playing fine).
        guard !isExiting, failed == engine else { return }
        guard !didFallback else {
            bothEnginesFailed = true
            showControls()
            showFailureMessage(store.tr(
                "تعذّر تشغيل هذا الرابط بالمشغّلين. جرّب رابطًا آخر أو تحقق من الشبكة — ملفات الريمكس الثقيلة تحتاج اتصالًا سلكيًا سريعًا.",
                "This stream failed in both players. Try another stream or check the network — heavy remux files need a fast wired connection."))
            return
        }
        didFallback = true
        playbackGeneration += 1
        engineMountGeneration += 1
        subtitleSyncTask?.cancel()
        subtitleRankingTask?.cancel()
        clearMenuOpen()
        flushProgressWrite()
        engineOverride = failed.other
        // Per-engine state resets so the fallback engine gets
        // its own subtitle selection, stats and pause state
        // instead of inheriting the dead engine's.
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        embeddedSubtitleLabels = []
        embeddedReferenceCues = []
        if activeAddonSubtitleURL == nil {
            activeSubtitleLabel = nil
        }
        // The host-drawn add-on document and its manual
        // offset survive the engine fallback untouched.
        stats = PlaybackStats()
        isPaused = false
        didHandleEnd = false
        cancelSkipSeekVerification()
        book.pendingSeekTarget = nil
        book.lastProgressTime = nil
        book.lastProgressAt = Date()
        showFailureMessage(failed == .remux
            ? store.tr("تعذّر التشغيل بمشغّل الريمكس، جارٍ التجربة بالمشغّل السريع…",
                       "Remux player failed; trying the fast player…")
            : store.tr("تعذّر التشغيل بالمشغّل السريع، جارٍ التجربة بمشغّل الريمكس…",
                       "Fast player failed; trying the remux player…"))
    }

    /// Manual recovery after both engines failed: restart the
    /// ladder from the selector's engine at the saved resume.
    private func retryAfterFailure() {
        guard bothEnginesFailed, !isExiting else { return }
        bothEnginesFailed = false
        didFallback = false
        playbackGeneration += 1
        engineMountGeneration += 1
        subtitleSyncTask?.cancel()
        subtitleRankingTask?.cancel()
        clearMenuOpen()
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        didHandleEnd = false
        isPaused = false
        cancelSkipSeekVerification()
        book.lastProgressAt = Date()
        engineOverride = nil
        clearFailureMessage()
        showControls()
    }

    /// Write the latest position now (pause/exit/fallback),
    /// bypassing the recordProgress write throttle.
    /// Seconds + duration ride along (resume plumbing) so
    /// resume never has to reconstruct seconds from a
    /// fraction × a possibly-wrong runtime; a cleared
    /// (completed) point writes 0/0.
    private func flushProgressWrite() {
        guard !request.isTrailer, durationSeconds > 0,
              book.lastFraction.isFinite, book.lastFraction > 0,
              book.lastFraction != book.lastWrittenFraction else { return }
        book.lastWrittenFraction = book.lastFraction
        book.lastProgressWriteAt = Date()
        // Auto-watched at the ~90% threshold (item 7) also
        // clears the resume point: exiting on the credits
        // must not leave a continue-watching entry behind
        // alongside the watched eye.
        let cleared = book.lastFraction >= 0.95
            || didMarkWatched
        store.setProgress(
            videoID: request.videoID,
            fraction: cleared ? 0 : book.lastFraction,
            seconds: cleared ? 0 : book.resumeSeconds,
            duration: cleared ? 0 : durationSeconds,
            metaID: request.metaID, type: request.type,
            name: request.title, poster: request.poster)
    }

    /// Failure/fallback banner with a lifetime: it clears as
    /// soon as the (fallback) engine reports progress, and
    /// auto-dismisses after 8 s either way — it used to stay
    /// on screen for the whole episode.
    private func showFailureMessage(_ message: String) {
        failureMessage = message
        failureMessageTask?.cancel()
        failureMessageTask = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            failureMessage = nil
        }
    }

    private func clearFailureMessage() {
        failureMessageTask?.cancel()
        failureMessageTask = nil
        failureMessage = nil
    }

    /// Smooth episode exit, Infuse-style — order matters:
    ///   1. Pause immediately (audio stops now, last frame
    ///      freezes) and lock the chrome out.
    ///   2. Fade picture + chrome to black over 0.25 s.
    ///      The old path dismissed instantly (or, from the
    ///      remux close button, stopped the engine first),
    ///      so the surface cut to black and hung there
    ///      while teardown + the TV's Match Content mode
    ///      switch ran on screen.
    ///   3. Only once black: tear the engine down (remux
    ///      stop / native item release) so the display-
    ///      criteria restore starts under the black cover.
    ///   4. Dismiss with animations disabled — no cover
    ///      slide over black; the detail page is simply
    ///      there when the mode switch settles.
    /// `action` is dismiss, or next/previous episode (which
    /// closes this player the same way). Re-entry is locked.
    private func exitPlayer(_ action: @escaping () -> Void,
                            advancingToNext: Bool = false) {
        guard !isExiting else { return }
        // Advancing to the next episode from the credits /
        // near the end counts as watched (item 7), even when
        // the 90% threshold was not quite reached.
        if advancingToNext { markWatchedOnAdvance() }
        exitGeneration += 1
        playbackGeneration += 1
        let generation = exitGeneration
        cancelSkipSeekVerification()
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdownTask = nil
        nextEpisodeCountdown = nil
        book.controlsHideTask?.cancel()
        subtitleSyncTask?.cancel()
        subtitleRankingTask?.cancel()
        book.subtitleToastGeneration += 1
        subtitleToastTask?.cancel()
        clearMenuOpen()
        flushProgressWrite()
        showSubtitlePanel = false
        controlsVisible = false
        pausePlayback()
        withAnimation(.easeInOut(duration: 0.25)) {
            isExiting = true
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.27) {
            guard generation == exitGeneration else { return }
            nativeController.teardown()
            remuxStopNonce += 1
            // One runloop with the black cover still up so
            // teardown/criteria-restore starts before the
            // cover goes away, then dismiss unanimated.
            DispatchQueue.main.async {
                guard generation == exitGeneration else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { action() }
            }
        }
    }

    // MARK: Controls chrome (auto-hide / Menu)

    /// Show controls + time indicator and (re)start the
    /// hide timer. Called on entry, any remote press, and
    /// every control action.
    ///
    /// Focus (build 43, item 6): chrome appearing restores
    /// the viewer's saved bar position — never a forced
    /// timeline (0) — and a focused skip pill keeps focus
    /// (waking chrome must not move Select off تخطي). The
    /// restore runs next runloop, after the chrome is
    /// actually mounted/visible, and only if focus is
    /// still on the hidden anchor / nowhere: an arrow
    /// press that woke the chrome also moves focus
    /// geometrically, and that move is the viewer's.
    /// Build 55: open a focus-transition window in
    /// which onChange landings are not recorded as
    /// the viewer's last slot (panel close / wake).
    private func beginFocusTransition() {
        book.suppressFocusRecordingUntil =
            Date().addingTimeInterval(0.45)
    }

    /// Build 57: OK on the timeline / hidden chrome
    /// pauses/resumes (it used to only open the bar).
    /// Bar buttons, skip pill, panels, menus and the
    /// picker keep their own OK behaviour — callers
    /// gate on focus, and this re-checks blockers.
    /// Scrub commit is handled in Remux before this
    /// is ever called, so one OK never does both.
    private func togglePlaybackFromOK() {
        guard !isExiting, !menuOpen,
              !showSubtitlePanel,
              subtitlePickerSnapshot == nil,
              !subtitlePickerPending,
              listPanel == nil else { return }
        showControls()
        if engine == .remux {
            togglePlayNonce += 1
        } else if engine == .native {
            if isPaused { nativeController.play() }
            else { nativeController.pause() }
        }
    }

    /// Last-used transport slot, adjusted when Next
    /// is disabled (nearest slot, never an extreme).
    private func validatedTransportFocus(
        _ id: Int) -> Int {
        if id == 4, onNextEpisode == nil { return 13 }
        return [12, 4, 13, 8, 5, 7, 14].contains(id)
            ? id : 8
    }

    private func showControls() {
        guard !isExiting else { return }
        if !controlsVisible {
            beginFocusTransition()
            withAnimation(.easeOut(duration: 0.25)) {
                controlsVisible = true
            }
            if playerFocus == 11 || playerFocus == nil {
                // Build 57: wake lands directly on the
                // last-used BUTTON slot (a saved timeline
                // position resolves to that button too),
                // never left/play or an extreme flash.
                let restore = validatedTransportFocus(
                    book.lastBarFocus.flatMap {
                        [4, 5, 7, 8, 12, 13, 14]
                            .contains($0) ? $0 : nil
                    } ?? book.lastTransportFocus)
                // Build 55: claim the restore slot in
                // the SAME transaction that unhides the
                // chrome, so no geometric landing on an
                // extreme button can flash first. The
                // async pass below stays as a backup
                // only if focus is still nowhere.
                if activeSkipSegment != nil,
                   skipPillIsManual(activeSkipSegment!),
                   !menuOpen, !showSubtitlePanel,
                   subtitlePickerSnapshot == nil,
                   !subtitlePickerPending {
                    takeSkipFocus()
                } else {
                    playerFocus = restore
                }
                DispatchQueue.main.async {
                    guard controlsVisible, !isExiting,
                          playerFocus == 11
                            || playerFocus == nil
                    else { return }
                    // Skip pill showing and focus was the
                    // anchor: the pill is the landing
                    // spot, not the bar (item 10).
                    if activeSkipSegment != nil,
                       skipPillIsManual(activeSkipSegment!),
                       !menuOpen, !showSubtitlePanel,
                       subtitlePickerSnapshot == nil,
                       !subtitlePickerPending {
                        takeSkipFocus()
                    } else {
                        playerFocus = restore
                    }
                }
            }
            // Fresh stats value on chrome open (item 8).
            // Publishing stats never shows chrome itself
            // (build 45, item 5 audit).
            if engine == .native, showStats {
                nativeController.publishStatsNow()
            }
        }
        book.controlsHideTask?.cancel()
        // No hide timer at all while a menu or the
        // subtitle-file panel is open — that guard is
        // the anti-flicker pin (item 8).
        guard !menuOpen, !showSubtitlePanel
        else { return }
        book.controlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            // Build 44, item 8: the bar hides on the
            // timer INCLUDING while paused, and any
            // press brings it back (press observer /
            // hidden anchor / play-pause). Only an open
            // menu/panel or the both-failed retry
            // surface pins it.
            guard !Task.isCancelled,
                  !menuOpen, !showSubtitlePanel,
                  !bothEnginesFailed else { return }
            hideControls()
        }
    }

    /// Menu-open state. Opening is inferred: focus left a
    /// menu anchor (reported by RemuxPlayerView)
    /// shortly after a Select
    /// press, while chrome is visible. Anything else
    /// (arrow focus moves, chrome hiding, skip-pill focus
    /// landing — focus value 10, reported as a landing,
    /// not a departure to nowhere) is not a menu opening
    /// and must not pin the chrome. Closing is reported
    /// on focus return / selection; clearMenuOpen also
    /// runs on exit, fallback, disappear, and an
    /// inactivity expiry, so the state cannot stick.
    /// (Inference unchanged in shape, build 43 item 6:
    /// only the deleted shield/consumed guards are gone,
    /// because focus now really is where it reports.)
    private func setMenuOpen(_ open: Bool) {
        // The subtitle picker pins the chrome itself
        // (menuOpen) with no expiry watchdog; focus
        // leaving/returning to the bar anchor while it
        // opens/closes must not start the menu-open
        // inference or its 75 s expiry under it.
        if subtitlePickerSnapshot != nil
            || subtitlePickerPending {
            return
        }
        if open {
            guard controlsVisible, !isExiting else { return }
            if !menuOpen {
                guard book.lastRemotePressType == .select,
                      Date().timeIntervalSince(
                          book.lastRemotePressAt) < 5
                else { return }
                book.menuOpenSince = Date()
            }
            menuOpen = true
            book.lastMenuActivityAt = Date()
            book.controlsHideTask?.cancel()
            book.controlsHideTask = nil
            startMenuExpiryWatchdog()
        } else if menuOpen {
            clearMenuOpen()
            // Resume the normal auto-hide from the close,
            // then re-evaluate a skip pill that appeared
            // under the menu under the usual steal rules.
            if controlsVisible, !isExiting { showControls() }
            focusSkipButtonSoon()
        }
    }

    private func clearMenuOpen() {
        if menuOpen { book.lastMenuClosedAt = Date() }
        menuOpen = false
        book.menuExpiryTask?.cancel()
        book.menuExpiryTask = nil
    }

    /// Safety net: a menu-open inference whose focus never
    /// returns (focus stolen by another surface, system
    /// dismissed the menu without restoring focus) expires
    /// after 30 s without a remote press (build 44,
    /// item 8: shortened from 75 s so a stuck inference
    /// cannot pin the chrome), and chrome auto-hide
    /// resumes. Browsing a menu presses arrows, which
    /// extend the deadline, so a genuinely open menu is
    /// never cut while it is being used; Back also
    /// zeroes the state immediately (onExitCommand).
    private func startMenuExpiryWatchdog() {
        book.menuExpiryTask?.cancel()
        book.menuExpiryTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, menuOpen else { return }
                let idle = Date().timeIntervalSince(
                    max(book.lastMenuActivityAt,
                        book.menuOpenSince))
                if idle > 30 {
                    clearMenuOpen()
                    if controlsVisible, !isExiting {
                        showControls()
                    }
                    focusSkipButtonSoon()
                    return
                }
            }
        }
    }

    /// May a timer move focus to the skip pill right
    /// now? Build 45, item 1: ALWAYS, when a manual
    /// pill is showing — bar navigation, current focus,
    /// chrome visibility and engine (native included;
    /// AVKit's transport is never hidden for this, the
    /// pill is a host button above it) no longer block
    /// the steal. The only blockers are an open menu /
    /// subtitle panel / picker and exiting; when one
    /// closes, its close path re-steals.
    private var skipStealAllowed: Bool {
        guard let segment = activeSkipSegment,
              skipPillIsManual(segment),
              !menuOpen, !showSubtitlePanel,
              subtitlePickerSnapshot == nil,
              !subtitlePickerPending,
              !isExiting else { return false }
        return true
    }

    /// Take skip-pill focus now, remembering where focus
    /// was so the pill hiding restores it (item 10).
    private func takeSkipFocus() {
        if playerFocus != 10, playerFocus != 11,
           let current = playerFocus {
            book.preSkipFocus = current
        } else if book.preSkipFocus == nil {
            book.preSkipFocus = book.lastBarFocus
        }
        playerFocus = 10
    }

    /// Focus the skip pill shortly after it appears /
    /// chrome wakes / a blocker closes, IF the steal
    /// rules still allow it when the timer lands. One
    /// cancellable task; an arrow press does NOT cancel
    /// it (build 45, item 1) — only a newer steal, the
    /// segment ending, chrome hiding onto the pill
    /// itself, exit or disappear supersede it, and the
    /// generation guard drops stale landings.
    private func focusSkipButtonSoon() {
        cancelSkipFocusSteal()
        guard skipStealAllowed else { return }
        book.skipFocusGeneration += 1
        let generation = book.skipFocusGeneration
        book.skipFocusTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled,
                  generation == book.skipFocusGeneration,
                  skipStealAllowed else { return }
            takeSkipFocus()
        }
    }

    private func cancelSkipFocusSteal() {
        book.skipFocusGeneration += 1
        book.skipFocusTask?.cancel()
        book.skipFocusTask = nil
    }

    // MARK: Subtitle-file panel (item 3)

    /// The subtitle page (panel, picker, or the picker
    /// on its way in) owns the remote (build 64):
    /// everything underneath — engine chrome, timeline,
    /// top row, skip pill, hidden anchor — is disabled
    /// while this is true, so geometric focus movement
    /// physically cannot leave the page. `.focusSection`
    /// alone never trapped anything; it only groups.
    /// Only Back / close / a selection exits, and the
    /// close paths re-enable the surface and hand focus
    /// back in the same transaction.
    private var subtitlePageOpen: Bool {
        showSubtitlePanel
            || subtitlePickerSnapshot != nil
            || subtitlePickerPending
    }

    /// Row the panel cursor lands on when it has no
    /// remembered place: embedded when proven Arabic
    /// exists (it is enabled then), else add-ons.
    private var defaultSubtitlePanelFocus:
        SubtitlePanelFocus {
        hasArabicEmbeddedSubtitle ? .embedded : .addon
    }

    /// A remembered row that is currently disabled
    /// (embedded without proven Arabic, balance
    /// steppers while an embedded track plays) cannot
    /// take focus; claiming it would strand the
    /// cursor nowhere inside the trapped page.
    private func validSubtitlePanelFocus(
        _ focus: SubtitlePanelFocus?
    ) -> SubtitlePanelFocus {
        switch focus {
        case .embedded where !hasArabicEmbeddedSubtitle:
            return .addon
        case .offset(let row, _) where row == 0
            && !activeSubtitleIsAddon:
            return defaultSubtitlePanelFocus
        case let focus?:
            return focus
        case nil:
            return defaultSubtitlePanelFocus
        }
    }

    /// Claim a panel row next runloop (rows mount in
    /// the same pass that opens the panel / closes the
    /// picker), with a short backup claim only if focus
    /// is still nowhere — never fighting a row the
    /// viewer already reached.
    private func claimSubtitlePanelFocus(
        _ target: SubtitlePanelFocus) {
        DispatchQueue.main.async {
            guard showSubtitlePanel,
                  subtitlePickerSnapshot == nil,
                  !isExiting else { return }
            if subtitlePanelFocus == nil {
                subtitlePanelFocus = target
            }
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.2) {
            guard showSubtitlePanel,
                  subtitlePickerSnapshot == nil,
                  !isExiting,
                  subtitlePanelFocus == nil else { return }
            subtitlePanelFocus = target
        }
    }

    private func toggleSubtitlePanel() {
        if showSubtitlePanel {
            closeSubtitlePanel(refocus: true)
            return
        }
        beginFocusTransition()
        playerFocus = nil
        showSubtitlePanel = true
        book.controlsHideTask?.cancel()
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.25)) {
                controlsVisible = true
            }
        }
        // Land on the remembered row, else the first
        // usable row — never the close X, and without
        // the old 180 ms focusless gap in which an
        // arrow press landed geometrically.
        let target = validSubtitlePanelFocus(
            book.lastSubtitlePanelFocus)
        subtitlePanelFocus = nil
        claimSubtitlePanelFocus(target)
    }

    private func closeSubtitlePanel(refocus: Bool) {
        guard showSubtitlePanel else { return }
        beginFocusTransition()
        if let current = subtitlePanelFocus {
            book.lastSubtitlePanelFocus = current
        }
        if refocus, engine == .remux {
            // Target set BEFORE the panel unmounts, so
            // the focus engine never picks a geometric
            // (possibly extreme) candidate (build 55).
            // The surface is disabled while the page is
            // open, so re-assert next runloop if the
            // claim did not take on re-enable.
            playerFocus = 8
            subtitleFileFocusNonce += 1
            DispatchQueue.main.async {
                guard !isExiting, !showSubtitlePanel,
                      subtitlePickerSnapshot == nil,
                      playerFocus != 8 else { return }
                playerFocus = 8
            }
        }
        showSubtitlePanel = false
        subtitlePanelFocus = nil
        if controlsVisible, !isExiting { showControls() }
        focusSkipButtonSoon()
    }

    /// موازنة الترجمة: manual subtitle offset correction
    /// for the displayed add-on file, applied by the host
    /// overlay on both engines. Stamped manual in the
    /// source-keyed store so automatic retiming never
    /// fights it, this session or the next.
    private func adjustSubtitleOffset(_ delta: Int) {
        guard activeSubtitleIsAddon else { return }
        subtitleOffsetMs = SubtitleOffsetStore.clamped(
            subtitleOffsetMs + delta)
        manualSubtitleOffsetAdjusted = true
        subtitleOffsetSourceKey = currentSubtitleSourceKey()
        SubtitleOffsetStore.record(
            key: currentSubtitleSourceKey(),
            offsetMs: subtitleOffsetMs, manual: true,
            driftRate: subtitleDriftRate,
            driftAnchor: subtitleDriftAnchorSeconds)
        persistOffsets()
    }

    /// Source identity of the subtitle currently in play:
    /// active/chosen add-on file by source + tokens, else
    /// the embedded label. Never a raw URL.
    private func currentSubtitleSourceKey() -> String {
        if let file = request.subtitles.first(where: {
            $0.url == activeAddonSubtitleURL
                || $0.url == chosenSubtitleURL
        }) {
            return SubtitleOffsetStore.sourceKey(
                metaID: request.metaID,
                videoID: request.videoID, subtitle: file)
        }
        if let label = activeSubtitleLabel
            ?? subtitleSelectionName {
            return SubtitleOffsetStore.embeddedKey(
                metaID: request.metaID,
                videoID: request.videoID, label: label)
        }
        return (request.metaID ?? request.videoID) + "|auto"
    }

    /// Offset on source switch: ZERO, except the entry
    /// saved for that exact source. No legacy per-video
    /// value and no global setting ever seeds a source —
    /// that inheritance was the "sync says done but the
    /// delay stayed / moved" bug. A manual adjustment
    /// made this session for the SAME source identity
    /// stands (re-sync must not fight it).
    @discardableResult
    private func resetSubtitleOffset(
        external subtitle: AddonSubtitle) -> Bool {
        applyExactSourceOffset(
            key: SubtitleOffsetStore.sourceKey(
                metaID: request.metaID,
                videoID: request.videoID,
                subtitle: subtitle))
    }

    /// Embedded tracks are balanced at the source and
    /// are NOT balanceable here — no manual/auto offset
    /// ever applies to them.
    private func resetSubtitleOffset(embeddedLabel: String) {
        // Build 53: embedded subtitles are balanced at
        // the source and are NOT balanceable here — no
        // manual/auto offset ever applies to them.
        subtitleOffsetMs = 0
        manualSubtitleOffsetAdjusted = false
        subtitleOffsetSourceKey =
            SubtitleOffsetStore.embeddedKey(
                metaID: request.metaID,
                videoID: request.videoID,
                label: embeddedLabel)
        subtitleDriftRate = 0
        persistOffsets()
    }

    private func resetSubtitleOffsetToZero() {
        subtitleOffsetMs = 0
        manualSubtitleOffsetAdjusted = false
        subtitleOffsetSourceKey = nil
        subtitleDriftRate = 0
        persistOffsets()
    }

    /// Returns true when a saved entry for this exact
    /// source was applied (manual stamp or verified
    /// retime), so a weak re-measurement keeps it instead
    /// of zeroing a known-good offset.
    @discardableResult
    private func applyExactSourceOffset(key: String) -> Bool {
        if key == subtitleOffsetSourceKey,
           manualSubtitleOffsetAdjusted {
            // Same source, viewer's hand on it: keep the
            // session value (and any verified drift).
            return true
        }
        let entry = SubtitleOffsetStore.entry(for: key)
        if let entry {
            subtitleOffsetMs = SubtitleOffsetStore.clamped(
                entry.offsetMs)
            manualSubtitleOffsetAdjusted = entry.manual
            subtitleDriftRate = entry.driftRate ?? 0
            subtitleDriftAnchorSeconds =
                entry.driftAnchor ?? 0
        } else {
            subtitleOffsetMs = 0
            manualSubtitleOffsetAdjusted = false
            subtitleDriftRate = 0
            subtitleDriftAnchorSeconds = 0
        }
        subtitleOffsetSourceKey = key
        persistOffsets()
        return entry != nil
    }

    private func hideControls() {
        // Never tear the chrome (and its menu anchors)
        // down under an open menu — the flicker loop.
        // Exit paths set controlsVisible directly after
        // clearMenuOpen.
        guard !menuOpen else { return }
        book.controlsHideTask?.cancel()
        cancelSkipFocusSteal()
        // Relocate focus BEFORE the chrome fades: the
        // container is never disabled while holding
        // focus (item 6), and the saved bar position
        // (book.lastBarFocus) is what showControls
        // restores. Skip pill showing = pill owns the
        // remote while hidden; else the hidden anchor.
        if let segment = activeSkipSegment,
           skipPillIsManual(segment) {
            takeSkipFocus()
        } else {
            playerFocus = 11
        }
        withAnimation(.easeOut(duration: 0.25)) {
            controlsVisible = false
            showSubtitlePanel = false
        }
    }

    // MARK: Clearlogo session (build 43, item 7)

    /// Session-owned logo load. Order: request logo /
    /// detail-warmed registration (same resolved URL +
    /// 1600 px size as the detail page, so the cache
    /// hits), capped retries on transient failure, then
    /// the TMDB saved-token fallback when there is no
    /// logo or it never lands. A late registration (logo
    /// arriving on the detail page after playback
    /// started) is polled for a bounded window. Every
    /// write is fenced by generation + profile + title,
    /// and playback never waits on any of it.
    private func loadSessionLogo() async {
        book.logoGeneration += 1
        let generation = book.logoGeneration
        let profileID = store.activeProfileID
        func stillCurrent() -> Bool {
            generation == book.logoGeneration
                && profileID == store.activeProfileID
                && !Task.isCancelled && !isExiting
        }
        var attempts = 0
        var triedTMDB = false
        // Bounded session window (~60 s of polling for a
        // late logo / transient retry); after that the
        // title text simply stands.
        for round in 0..<20 {
            guard stillCurrent() else { return }
            let registered = ClearLogoRegistry.shared.url(
                metaID: request.metaID, type: request.type,
                profileID: profileID)
            let requestLogo = ClearLogoArtwork.resolvedURL(
                request.logo)
            // A late-registered logo replaces a request
            // logo that already failed its capped retries.
            let candidate = attempts >= 3
                ? (registered ?? requestLogo)
                : (requestLogo ?? registered)
            if let candidate, candidate != logoLoadedURL {
                if let cached = ArtworkImageCache.shared
                    .cachedImage(
                        urlString: candidate,
                        maxPixelSize:
                            ClearLogoArtwork.maxPixelSize) {
                    logoImage = cached
                    logoLoadedURL = candidate
                    return
                }
                if attempts < 3 {
                    attempts += 1
                    // Priority ONLY for the current
                    // title's logo (item 7).
                    let loaded = await ArtworkImageCache
                        .shared.image(
                            urlString: candidate,
                            maxPixelSize:
                                ClearLogoArtwork
                                    .maxPixelSize,
                            priority: .playerLogo)
                    guard stillCurrent() else { return }
                    if let loaded {
                        logoImage = loaded
                        logoLoadedURL = candidate
                        return
                    }
                }
            }
            // No logo URL at all, or it failed its capped
            // retries: TMDB fallback via the saved token,
            // once, in the background.
            if candidate == nil || attempts >= 3,
               !triedTMDB {
                triedTMDB = true
                if let tmdbURL = await fetchTMDBLogoURL(),
                   stillCurrent() {
                    let loaded = await ArtworkImageCache
                        .shared.image(
                            urlString: tmdbURL,
                            maxPixelSize:
                                ClearLogoArtwork
                                    .maxPixelSize,
                            priority: .playerLogo)
                    guard stillCurrent() else { return }
                    if let loaded {
                        logoImage = loaded
                        logoLoadedURL = tmdbURL
                        return
                    }
                }
            }
            if logoImage != nil { return }
            // Wait for a late registration / retry backoff.
            let delay: UInt64 = round < 2
                ? 1_500_000_000 : 3_000_000_000
            try? await Task.sleep(nanoseconds: delay)
        }
    }

    /// TMDB clearlogo for this title via the saved token
    /// (Arabic, then English, then neutral — same ranking
    /// as the Home banner). Nil without a token or id;
    /// never blocks playback.
    private func fetchTMDBLogoURL() async -> String? {
        // Build 44, item 2: shared w780 fetch (detail
        // warm, Home banner and player one cache key).
        await LogoArtwork.fetchTMDBLogoURL(
            metaID: request.metaID, type: request.type)
    }

    /// Native path has no host-visible video-format publisher, so
    /// the stats-overlay format label comes from the parsed
    /// stream title; the remux path reports the real presented
    /// format instead. (No Dolby/HDR badge is drawn over
    /// playback — format lives in the stats overlay only.)
    private static func nativeHDRHint(_ stream: AddonStream) -> String {
        let info = StreamParser.parse(stream)
        return info.hdr.isHDR ? info.hdr.label : ""
    }

    // MARK: Skip segments (المقدمة / الملخص / النهاية)

    private func skipEnabled(_ kind: SkipSegmentKind) -> Bool {
        switch kind {
        case .recap: return store.settings.skipRecapEnabled
        case .intro: return store.settings.skipIntroEnabled
        case .outro: return store.settings.skipOutroEnabled
        }
    }

    private func skipMode(_ kind: SkipSegmentKind) -> SkipSegmentMode {
        switch kind {
        case .recap: return store.settings.skipRecapMode
        case .intro: return store.settings.skipIntroMode
        case .outro: return store.settings.skipOutroMode
        }
    }

    /// Segments resolved for this playback, in priority order:
    /// chapters/metadata markers > learned per-show marks > defaults
    /// (recap button in the first ~90s, intro button early skipping
    /// ~85s, outro button in the last ~2 minutes).
    private var resolvedSkipSegments: [SkipSegment] {
        guard request.isSeries, !request.isTrailer,
              durationSeconds > 120 else { return [] }
        let marks = request.metaID.flatMap { store.skipMarks(showID: $0) }
        var segments: [SkipSegment] = []

        func chapter(_ kind: SkipSegmentKind) -> SkipSegment? {
            chapterSegments.first { $0.kind == kind }
        }

        // Defaults are guesses for a fresh start only: resuming
        // mid-episode must not offer تخطي المقدمة at minute 20.
        let freshStart = initialResumeSeconds < 180
        if skipEnabled(.recap) {
            if let segment = chapter(.recap) {
                segments.append(segment)
            } else if let end = marks?.recapEndSeconds,
                      end > 10, end < 300 {
                segments.append(SkipSegment(
                    kind: .recap, windowStart: 0, windowEnd: end - 3,
                    targetSeconds: end, source: .learned))
            } else if freshStart {
                segments.append(SkipSegment(
                    kind: .recap, windowStart: 0, windowEnd: 87,
                    targetSeconds: 90, source: .default))
            }
        }
        if skipEnabled(.intro) {
            if let segment = chapter(.intro) {
                segments.append(segment)
            } else if let end = marks?.introEndSeconds,
                      end > 10, end < 600 {
                // Window opens ~2 min before the learned end,
                // not at 0: an automatic intro skip must not
                // also swallow a recap that precedes it.
                segments.append(SkipSegment(
                    kind: .intro,
                    windowStart: max(0, end - 120),
                    windowEnd: end - 3,
                    targetSeconds: end, source: .learned))
            } else if freshStart {
                // Default intro, sequential after recap (item
                // 8): with a recap segment the intro window
                // opens at the recap end and jumps a typical
                // intro length (~85 s) from there — recap
                // 0-87→90, then intro 90-172→175. The old
                // window (0…base+240, target base+85) put the
                // intro target BEHIND the recap landing point,
                // so تخطي المقدمة could never follow تخطي
                // الملخص. Without recap it anchors at the
                // resume position as before.
                let recapTarget = segments.first {
                    $0.kind == .recap
                }?.targetSeconds
                let base = max(initialResumeSeconds, 0)
                let start = recapTarget.map { max($0, base) }
                    ?? base
                let target = start + 85
                segments.append(SkipSegment(
                    kind: .intro,
                    windowStart: recapTarget ?? 0,
                    windowEnd: target - 3,
                    targetSeconds: target, source: .default))
            }
        }
        if skipEnabled(.outro) {
            if let segment = chapter(.outro) {
                segments.append(segment)
            } else if let beforeEnd = marks?.outroStartBeforeEndSeconds,
                      beforeEnd > 15, beforeEnd < 600,
                      beforeEnd < durationSeconds / 3 {
                segments.append(SkipSegment(
                    kind: .outro,
                    windowStart: durationSeconds - beforeEnd,
                    windowEnd: durationSeconds - 12,
                    targetSeconds: durationSeconds - 5,
                    source: .learned))
            } else {
                segments.append(SkipSegment(
                    kind: .outro,
                    windowStart: durationSeconds - 120,
                    windowEnd: durationSeconds - 12,
                    targetSeconds: durationSeconds - 5,
                    source: .default))
            }
        }
        return Self.sequentialSkipSegments(segments)
    }

    /// Recap and intro are sequential, never overlapping
    /// (item 8): the intro button appears only at/after the
    /// recap end (skipped to, or reached naturally), whatever
    /// source each timing came from. Chapter/learned intro
    /// timings ending at/inside the recap target are dropped
    /// — the recap skip already lands past them. One ending
    /// shortly AFTER the recap is kept: dropping it (the old
    /// +10 s rule) squeezed the learned window to nothing,
    /// so no تخطي المقدمة badge ever appeared and the recap
    /// press could not chain through it. Defaults are
    /// pre-anchored above.
    private static func sequentialSkipSegments(
        _ segments: [SkipSegment]
    ) -> [SkipSegment] {
        guard let recap = segments.first(
            where: { $0.kind == .recap }) else { return segments }
        var result: [SkipSegment] = []
        for segment in segments {
            guard segment.kind == .intro else {
                result.append(segment)
                continue
            }
            if segment.source != .default,
               segment.targetSeconds <= recap.targetSeconds + 0.5 {
                continue
            }
            var intro = segment
            intro.windowStart = max(intro.windowStart,
                                    recap.targetSeconds)
            // Squeezed learned/chapter window: guarantee a
            // usable badge window after the recap landing
            // instead of windowEnd collapsing behind
            // windowStart (target - 3 can precede it).
            intro.windowEnd = max(
                intro.windowEnd,
                min(intro.targetSeconds - 0.5,
                    intro.windowStart + 10))
            result.append(intro)
        }
        return result
    }

    /// True when this segment is offered as a manual pill
    /// (not auto-skipped): only then does Select intercept.
    /// Automatic segments skip on their own; Select during
    /// one belongs to whatever control the viewer is on.
    private func skipPillIsManual(
        _ segment: SkipSegment) -> Bool {
        !(skipMode(segment.kind) == .automatic
          && !segment.isDefault
          // Credits never advance on their own.
          && segment.kind != .outro)
    }

    /// The segment whose window contains the playhead.
    /// Recap and intro windows no longer overlap (see
    /// above). No consumed keep-alive (build 43, item
    /// 10): once the seek lands past the window the pill
    /// simply hides and focus restores to the pre-pill
    /// value — the press that skipped it already fired
    /// natively on the focused pill, so no release can
    /// land on the transport.
    private var activeSkipSegment: SkipSegment? {
        let order: [SkipSegmentKind] = [.recap, .intro, .outro]
        let segments = resolvedSkipSegments
        for kind in order {
            guard let segment = segments.first(
                where: { $0.kind == kind }) else { continue }
            // A learned/chapter window squeezed behind the
            // recap may only be seconds long; retiring it
            // 3 s before its target erased the badge.
            // Measured timings stay until 0.5 s before the
            // target (applySkip's own no-backwards floor);
            // default guesses keep the 3 s lead.
            let lead: Double = segment.isDefault ? 3 : 0.5
            if currentSeconds >= segment.windowStart,
               // Credits button stays until the very end.
               (kind == .outro
                || (currentSeconds < segment.windowEnd
                    && segment.targetSeconds
                        > currentSeconds + lead)),
               !dismissedSegments.contains(kind),
               !autoSkippedSegments.contains(kind) {
                return segment
            }
        }
        return nil
    }

    @ViewBuilder
    private var skipSegmentOverlay: some View {
        if let segment = activeSkipSegment {
            if !skipPillIsManual(segment) {
                Color.clear
                    .id(segment.kind)
                    .onAppear { applySkip(segment, automatic: true) }
            } else {
                // Skip pill DIRECTLY above the control bar,
                // aligned to the bar's physical right edge (same
                // centred column as the bar), in both languages.
                // Primary skip is rightmost, then next-episode,
                // then dismiss. While the bar is hidden the pill
                // rests low in the corner and glides up over the
                // bar when any press brings the bar back.
                VStack {
                    Spacer()
                    HStack(alignment: .center, spacing: 12) {
                        Spacer()
                        Button {
                            applySkip(segment, automatic: false,
                                      forceNextEpisode:
                                        segment.kind == .outro)
                        } label: {
                            Label(skipTitle(segment.kind),
                                  systemImage: "forward.end.fill")
                                .font(.readex(size: 22, weight: .semibold))
                                .padding(.horizontal, 22)
                                .padding(.vertical, 10)
                                .playerSolid(cornerRadius: 999)
                                .foregroundColor(.white)
                        }
                        .buttonStyle(PlayerFocusButtonStyle(
                            cornerRadius: 999, scale: 1.18))
                        .focused($playerFocus, equals: 10)
                        .id(segment.kind)
                    }
                    .frame(maxWidth: PlayerChromeLayout.barMaxWidth)
                }
                .frame(maxWidth: .infinity)
                .environment(\.layoutDirection, .leftToRight)
                .padding(.horizontal, 60)
                .padding(.bottom, controlsVisible
                         ? PlayerChromeLayout.skipBottomPaddingVisible
                            // Pause clearlogo grows the remux bar.
                            + (isPaused && engine == .remux
                               ? 92 : 0)
                         : PlayerChromeLayout.skipBottomPaddingHidden)
                .animation(.easeOut(duration: 0.25),
                           value: controlsVisible)
            }
        }
    }

    private func startNextEpisodeCountdown() {
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdown = 3
        nextEpisodeCountdownTask = Task { @MainActor in
            for value in [2, 1] {
                try? await Task.sleep(
                    nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, !isExiting,
                      nextEpisodeCountdown != nil
                else { return }
                nextEpisodeCountdown = value
            }
            try? await Task.sleep(
                nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, !isExiting,
                  nextEpisodeCountdown != nil,
                  let onNextEpisode else { return }
            nextEpisodeCountdown = nil
            nextEpisodeCountdownTask = nil
            exitPlayer(onNextEpisode,
                       advancingToNext: true)
        }
    }

    private func cancelNextEpisodeCountdown() {
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdownTask = nil
        nextEpisodeCountdown = nil
    }

    @ViewBuilder
    private var nextEpisodeCountdownOverlay: some View {
        if let nextEpisodeCountdown {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Text(store.tr(
                        "الحلقة التالية خلال \(nextEpisodeCountdown)",
                        "Next episode in \(nextEpisodeCountdown)"))
                        .font(.readex(size: 24,
                                      weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .background(
                            Color.black.opacity(0.72),
                            in: Capsule())
                }
            }
            .padding(.horizontal, 60)
            .padding(.bottom, 150)
            .allowsHitTesting(false)
        }
    }

    private func skipTitle(_ kind: SkipSegmentKind) -> String {
        switch kind {
        case .recap:
            return store.tr("تخطي الملخص", "Skip Recap")
        case .intro:
            return store.tr("تخطي المقدمة", "Skip Intro")
        case .outro:
            return store.tr("تخطي الشارة", "Skip Credits")
        }
    }

    /// Apply a skip (build 43, item 10 root fix). The
    /// manual path is reached ONLY by the focused pill's
    /// native button activation — one press, one skip,
    /// no interception, no de-duplication, no shield.
    /// Build 45, item 1: a manual recap press CHAINS
    /// through a sequential intro whose window starts
    /// at/near the recap target (<= +3 s) in the same
    /// press — recap 0-87->90 then intro 90-172->175
    /// used to land at the intro start and replay it
    /// until a second press. Automatic recap does NOT
    /// chain (conservative): it lands at the intro
    /// start, where an automatic intro skips itself or
    /// the manual intro pill steals focus. Outro /
    /// force-next is unchanged. A skip asked for before
    /// the engine's first progress is stored and applied
    /// at first progress (recordProgress), never seeking
    /// a not-yet-ready engine; chaining is computed at
    /// application time, so the stored path chains too.
    private func applySkip(_ segment: SkipSegment,
                           automatic: Bool,
                           forceNextEpisode: Bool = false) {
        cancelSkipFocusSteal()
        if automatic {
            guard !autoSkippedSegments.contains(segment.kind)
            else { return }
            autoSkippedSegments.insert(segment.kind)
        }
        guard currentEngineProgressed else {
            cancelSkipSeekVerification()
            book.pendingSkipSegment = segment
            book.pendingSkipAutomatic = automatic
            book.pendingSkipForceNext = forceNextEpisode
            return
        }
        // Outro -> next episode exits smoothly (fade +
        // teardown); showing the chrome first would flash
        // it over the fade, so only in-episode skips do.
        // Build 45, item 5 audit: an AUTOMATIC skip is
        // not a press and must not resurrect a hidden
        // bar; a manual press already woke it via the
        // press observer, showControls only re-arms.
        let exitsToNext = segment.kind == .outro
            && (automatic || forceNextEpisode)
            && request.hasNextEpisode
            && store.settings.showNextEpisode
            && onNextEpisode != nil
        if !exitsToNext, !automatic { showControls() }
        if exitsToNext, let onNextEpisode {
            if !automatic { learnSkip(segment) }
            exitPlayer(onNextEpisode, advancingToNext: true)
            return
        }
        // Chained intro (manual recap only, see above):
        // sequential segments guarantee the intro window
        // starts at/after the recap target; chain only
        // when it starts within +3 s of it, so a recap
        // ending well before a later intro never jumps
        // over real episode content between them.
        var chainedIntro: SkipSegment? = nil
        if !automatic, segment.kind == .recap,
           let intro = resolvedSkipSegments.first(
               where: { $0.kind == .intro }),
           intro.windowStart <= segment.targetSeconds + 3,
           intro.targetSeconds > segment.targetSeconds + 0.5,
           !dismissedSegments.contains(.intro),
           !autoSkippedSegments.contains(.intro) {
            chainedIntro = intro
        }
        let target = chainedIntro?.targetSeconds
            ?? segment.targetSeconds
        if !automatic {
            learnSkip(segment)
            if let chainedIntro { learnSkip(chainedIntro) }
        }
        // A skip NEVER seeks backwards: if the target is
        // already behind the playhead (stale segment after
        // a seek landed past it), seeking there would
        // restart the segment. The segment's own window
        // check retires the pill, and focus restores.
        guard target > currentSeconds + 0.5
        else {
            cancelSkipSeekVerification()
            return
        }
        seekPlayback(to: target)
        noteDiagSkipSeek(target: target)
        // Build 46, chunk A: verify this press's seek
        // actually landed (see PlayerBookkeeping).
        // Success floor: target minus a few seconds,
        // or past the (chained) segment's window end,
        // whichever is later — a keyframe landing a
        // little early still counts, a playhead still
        // inside the segment does not.
        let endSegment = chainedIntro ?? segment
        startSkipSeekVerification(
            target: target,
            successFloor: min(
                target,
                max(endSegment.windowEnd, target - 5)),
            kinds: chainedIntro == nil
                ? [segment.kind]
                : [segment.kind, .intro])
    }

    /// Verify-after-seek for one skip press (build 46,
    /// chunk A), shared by recap / intro / outro and
    /// by both engines (the host owns seekPlayback).
    /// Checks at ~0.6 s, ~1.5 s and ~3 s after the
    /// press: playhead at/past `successFloor` = the
    /// seek landed, done. Still short of it (dropped
    /// by a reloading/not-ready engine, reverted to
    /// the press position, or stalled inside the
    /// segment) = re-issue the SAME seek. At most
    /// three re-issues, then the press is left as-is
    /// (a second manual press still works, as before).
    /// Cancelled by: a user seek (seekPlayback not
    /// flagged as this retry, remux scrub/scan via
    /// onManualSeek), manual arrow navigation, exit /
    /// disappear / engine fallback, a newer skip
    /// press, or a different skip segment becoming
    /// active before this one landed.
    private func startSkipSeekVerification(
        target: Double, successFloor: Double,
        kinds: [SkipSegmentKind]
    ) {
        cancelSkipSeekVerification()
        book.skipSeekGeneration += 1
        let generation = book.skipSeekGeneration
        let seekEngine = engine
        book.skipSeekVerifyTask = Task { @MainActor in
            // Cumulative checkpoints: 0.6 / 1.5 / 3.0 s.
            for delayMs: UInt64 in [600, 900, 1500] {
                try? await Task.sleep(
                    nanoseconds: delayMs * 1_000_000)
                guard !Task.isCancelled,
                      generation == book.skipSeekGeneration,
                      !isExiting, engine == seekEngine,
                      currentEngineProgressed
                else { return }
                if currentSeconds >= successFloor {
                    break
                }
                // A different segment is now the active
                // one and this press never landed: the
                // content/viewer moved on — do not
                // drag the playhead to a stale target.
                if let active = activeSkipSegment,
                   !kinds.contains(active.kind) {
                    break
                }
                // Never seek backwards (same rule as
                // applySkip): a playhead already past
                // the target needs no re-issue.
                guard target > currentSeconds + 0.5
                else { break }
                seekPlayback(to: target,
                             isSkipSeekRetry: true)
                noteDiagSkipSeek(target: target)
            }
            if generation == book.skipSeekGeneration {
                book.skipSeekVerifyTask = nil
            }
        }
    }

    private func cancelSkipSeekVerification() {
        book.skipSeekGeneration += 1
        book.skipSeekVerifyTask?.cancel()
        book.skipSeekVerifyTask = nil
    }

    /// First-progress application of a skip stored before
    /// the engine was ready (item 10). Re-validated
    /// against the live playhead by applySkip itself.
    private func applyPendingSkipIfNeeded() {
        guard let segment = book.pendingSkipSegment
        else { return }
        let automatic = book.pendingSkipAutomatic
        let forceNext = book.pendingSkipForceNext
        book.pendingSkipSegment = nil
        book.pendingSkipAutomatic = false
        book.pendingSkipForceNext = false
        // Auto-skip already marked the kind when stored;
        // unmark so applySkip's own guard passes once.
        if automatic {
            autoSkippedSegments.remove(segment.kind)
        }
        applySkip(segment, automatic: automatic,
                  forceNextEpisode: forceNext)
    }

    /// Only chapter timings teach the per-show marks. Learning
    /// from a default guess (90 s recap, resume+85 s intro,
    /// 120 s outro) or re-learning a learned mark poisons the
    /// marks with our own assumptions and inflates their
    /// sample counts until auto-skip trusts a fiction.
    private func learnSkip(_ segment: SkipSegment) {
        guard segment.source == .chapter,
              segment.windowStart.isFinite,
              segment.targetSeconds.isFinite,
              segment.targetSeconds > segment.windowStart,
              durationSeconds <= 0
                || segment.targetSeconds <= durationSeconds,
              let showID = request.metaID else { return }
        switch segment.kind {
        case .recap:
            guard segment.targetSeconds > 10,
                  segment.targetSeconds < 300 else { return }
            store.learnRecapEnd(showID: showID,
                                landedSeconds: segment.targetSeconds)
        case .intro:
            guard segment.targetSeconds > 10,
                  segment.targetSeconds < 600 else { return }
            store.learnIntroEnd(showID: showID,
                                landedSeconds: segment.targetSeconds)
        case .outro:
            // Credits start at the chapter start, not wherever
            // in the window the button happened to be pressed
            // (pressing late used to shrink the mark).
            let beforeEnd = durationSeconds - segment.windowStart
            guard beforeEnd > 15, beforeEnd < 600,
                  durationSeconds <= 0
                    || beforeEnd < durationSeconds / 3
            else { return }
            store.learnOutroStart(
                showID: showID, secondsBeforeEnd: beforeEnd)
        }
    }

    private func seekPlayback(by delta: Double) {
        guard delta.isFinite else { return }
        // Rapid presses accumulate from the pending target,
        // not the stale playhead (native seeks are async).
        let base = book.pendingSeekTarget != nil
            && Date().timeIntervalSince(book.pendingSeekAt) < 2
            ? book.pendingSeekTarget! : currentSeconds
        seekPlayback(to: base + delta)
    }

    private func seekPlayback(
        to seconds: Double,
        isSkipSeekRetry: Bool = false
    ) {
        guard seconds.isFinite else { return }
        // Any seek that is not the skip verification
        // re-issuing its own press supersedes it: a
        // user seek (hidden-anchor +/-10, a newer
        // skip press) must never be fought by a
        // pending retry landing afterwards.
        if !isSkipSeekRetry {
            cancelSkipSeekVerification()
        }
        let upper = durationSeconds > 1
            ? durationSeconds - 1 : max(seconds, 0)
        let target = wamdaClamped(seconds, 0, upper)
        book.pendingSeekTarget = target
        book.pendingSeekAt = Date()
        switch engine {
        case .native:
            nativeController.seek(to: target)
        case .remux:
            remuxSeekTarget = target
            remuxSeekNonce += 1
        }
    }

    /// Chapter/metadata markers, when the stream exposes them.
    /// AVFoundation reads chapters from MP4/MOV/HLS; MKV remux
    /// chapters are not exposed to the host by AetherEngine, so
    /// those fall through to learned marks / defaults honestly.
    private func loadChapterSegments() async {
        let generation = playbackGeneration
        // Only the native engine's containers: an AVURLAsset
        // probe of an MKV remux opens a competing connection
        // against playback bandwidth and finds no chapters.
        guard request.isSeries, !request.isTrailer,
              engine == .native,
              let urlString = request.stream.url,
              let url = URL(string: urlString),
              ["mp4", "mov", "m4v", "m3u8"].contains(
                  url.pathExtension.lowercased())
        else { return }
        let headers = request.stream.requestHeaders
        let asset = headers.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        guard let groups = try? await asset
            .loadChapterMetadataGroups(
                bestMatchingPreferredLanguages: ["ar", "en"]),
              groups.count > 1 else { return }
        var parsed: [(start: Double, title: String)] = []
        for group in groups {
            let start = CMTimeGetSeconds(group.timeRange.start)
            guard start.isFinite, start >= 0 else { continue }
            var title = ""
            for item in group.items
            where item.commonKey == .commonKeyTitle {
                if let value = try? await item.load(.stringValue) {
                    title = value ?? ""
                }
            }
            parsed.append((start, title.lowercased()))
        }
        parsed.sort { $0.start < $1.start }
        var segments: [SkipSegment] = []
        for (index, chapter) in parsed.enumerated() {
            let end = index + 1 < parsed.count
                ? parsed[index + 1].start
                : (durationSeconds > 0 ? durationSeconds
                                       : chapter.start + 120)
            guard end.isFinite, end - chapter.start > 8,
                  chapter.start < 12 * 3600 else { continue }
            let title = chapter.title
            let kind: SkipSegmentKind?
            if title.contains("recap") || title.contains("previously")
                || title.contains("ملخص") || title.contains("سابق") {
                kind = .recap
            } else if title.contains("intro")
                || title.contains("opening")
                || title.contains("مقدمة") || title.contains("شارة") {
                kind = .intro
            } else if title.contains("credit")
                || title.contains("outro") || title.contains("ending")
                || title.contains("نهاية") || title.contains("ختام") {
                kind = .outro
            } else {
                kind = nil
            }
            if let kind, !segments.contains(where: { $0.kind == kind }) {
                segments.append(SkipSegment(
                    kind: kind, windowStart: chapter.start,
                    windowEnd: end - 3, targetSeconds: end,
                    source: .chapter))
            }
        }
        guard !Task.isCancelled,
              generation == playbackGeneration else { return }
        // Sanitize: window must be non-empty and inside duration.
        let clean = segments.filter {
            $0.windowEnd > $0.windowStart
                && $0.targetSeconds > $0.windowStart
                && (durationSeconds <= 0
                    || $0.targetSeconds <= durationSeconds + 5)
        }
        if !clean.isEmpty { chapterSegments = clean }
    }


    // MARK: Subtitle selection + sync (مزامنة الترجمة)
    //
    // Build 63 clean architecture (old external-reference
    // sync deleted): embedded Arabic first through the
    // engine; otherwise the app downloads, parses and
    // draws the add-on file itself — manual/remembered
    // file first, else the best-ranked automatic pick —
    // and timing is measured against the embedded track
    // inside the playing file (Matroska index, then
    // harvested embedded cues, then the speech-activity
    // interface). Display never waits on measurement and
    // a failed measurement never removes the chosen file.

    /// Single managed sync task: a new request cancels the
    /// old, and fallback/exit/disappear cancel it
    /// (generation guard inside covers tasks already past
    /// cancel). Background ranking is separate and guarded
    /// by selection identity.
    private func startSubtitleSync(
        explicitEmbeddedLabel: String? = nil,
        forceReferenceRetry: Bool = false
    ) {
        subtitleSyncTask?.cancel()
        let generation = playbackGeneration
        subtitleSyncTask = Task {
            // Auto-sync is deferred while the picker is
            // open: its snapshot/selection must not change
            // under the viewer's focus. A picker selection
            // closes the picker first, so its own sync
            // never waits.
            guard await waitForSubtitlePickerClosed(
                generation: generation) else { return }
            await syncSubtitles(
                explicitEmbeddedLabel: explicitEmbeddedLabel,
                generation: generation,
                forceReferenceRetry: forceReferenceRetry)
        }
    }

    /// Remember the last chosen/tested subtitle entry so
    /// the picker cursor stands on it when nothing is
    /// currently active. Identity only, never an offset.
    private func noteLastTestedSubtitle(
        url: String?, label: String?) {
        if let url { book.lastTestedSubtitleURL = url }
        if let label {
            book.lastTestedSubtitleLabel = label
        }
    }

    private func syncSubtitles(
        explicitEmbeddedLabel: String? = nil,
        generation: Int? = nil,
        forceReferenceRetry: Bool = false
    ) async {
        let generation = generation ?? playbackGeneration
        guard !request.isTrailer, !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        // Manual-off outranks every automatic layer; an
        // explicit embedded pick clears the flag first.
        if explicitEmbeddedLabel == nil,
           subtitleManuallyOff { return }
        // A fresh sync supersedes any ranking still in
        // flight: its late toast/retime must not land
        // after this sync's verdict (build 64). The
        // ranking this sync starts replaces it below.
        subtitleRankingTask?.cancel()
        subtitleRankingToken += 1
        persistOffsets()
        let language = preferredSubtitleLanguage

        if let explicitEmbeddedLabel {
            let active = await selectEmbeddedSubtitle(
                label: explicitEmbeddedLabel,
                generation: generation)
            guard generation == playbackGeneration,
                  !isExiting else { return }
            showSubtitleToast(active ? .embedded : .failed)
            return
        }

        // Manual / remembered file: the viewer's choice
        // outranks every automatic layer and is displayed
        // by the app itself. It stays selected even when
        // the download or the timing measurement fails —
        // never cleared, never swapped.
        if let chosenSubtitleURL,
           let chosen = request.subtitles.first(
               where: { $0.url == chosenSubtitleURL }) {
            showSubtitleToast(.checking)
            let hadSavedEntry = resetSubtitleOffset(
                external: chosen)
            let displayed = await displayAddonSubtitle(
                chosen, generation: generation)
            guard generation == playbackGeneration,
                  !isExiting else { return }
            if displayed {
                startRankingAndRetime(
                    provisional: chosen, manual: true,
                    hadSavedEntry: hadSavedEntry,
                    generation: generation,
                    forceReferenceRetry:
                        forceReferenceRetry)
            } else {
                showSubtitleToast(.failed)
                startPickerRanking(generation: generation)
            }
            return
        }

        // Automatic: embedded preferred-language plain
        // track first (proven language only — an
        // unknown-language track is never auto-selected
        // as Arabic), then ranked add-on files, then
        // SDH/forced embedded as a last resort.
        await waitForEmbeddedLabels(generation: generation)
        guard generation == playbackGeneration,
              !Task.isCancelled, !isExiting else { return }
        let embeddedPreferred = embeddedSubtitleLabels.filter {
            wamdaLanguageMatches($0, preferred: language)
        }
        if let plain = embeddedPreferred.first(where: {
            !AppSubtitles.isSDHOrForced($0)
        }) {
            if await selectEmbeddedSubtitle(
                label: plain, generation: generation) {
                guard generation == playbackGeneration,
                      !isExiting else { return }
                showSubtitleToast(.embedded)
                return
            }
            // Embedded selection did not take: fall
            // through to the add-on files.
        }

        let candidates = AppSubtitles.rankedCandidates(
            subtitles: request.subtitles,
            stream: request.stream, language: language)
        guard let first = candidates.first else {
            if let fallback = embeddedPreferred.first {
                let active = await selectEmbeddedSubtitle(
                    label: fallback, generation: generation)
                guard generation == playbackGeneration,
                      !isExiting else { return }
                showSubtitleToast(active ? .embedded : .failed)
            } else {
                showSubtitleToast(.failed)
            }
            return
        }

        showSubtitleToast(.checking)
        // Provisional best displays as soon as it parses;
        // ranking/measurement continue in the background
        // and may swap once to a clearly better file.
        var provisional: AddonSubtitle? = nil
        var hadSavedEntry = false
        for candidate in candidates.prefix(4) {
            if Task.isCancelled
                || generation != playbackGeneration
                || subtitleManuallyOff {
                return
            }
            let saved = resetSubtitleOffset(
                external: candidate.subtitle)
            if await displayAddonSubtitle(
                candidate.subtitle, generation: generation) {
                provisional = candidate.subtitle
                hadSavedEntry = saved
                break
            }
        }
        guard generation == playbackGeneration,
              !isExiting else { return }
        guard let provisional else {
            // No candidate parsed. An SDH/forced embedded
            // track in the preferred language still beats
            // no subtitle at all; otherwise keep the
            // best-ranked file selected (picker
            // cursor/checkmark) and say so honestly.
            if let fallback = embeddedPreferred.first,
               await selectEmbeddedSubtitle(
                   label: fallback, generation: generation) {
                guard generation == playbackGeneration,
                      !isExiting else { return }
                showSubtitleToast(.embedded)
                startPickerRanking(generation: generation)
                return
            }
            activeAddonSubtitleURL = first.subtitle.url
            activeSubtitleLabel = nil
            showSubtitleToast(.failed)
            startPickerRanking(generation: generation)
            return
        }
        startRankingAndRetime(
            provisional: provisional, manual: false,
            hadSavedEntry: hadSavedEntry,
            generation: generation,
            forceReferenceRetry: forceReferenceRetry)
    }

    /// Give embedded track labels a brief window to
    /// publish so embedded priority can see them. Longer
    /// when there is no add-on fallback at all.
    private func waitForEmbeddedLabels(
        generation: Int) async {
        if engine == .native {
            embeddedSubtitleLabels = await nativeController
                .embeddedSubtitleLabels()
            return
        }
        let polls = request.subtitles.isEmpty ? 15 : 6
        for _ in 0..<polls where embeddedSubtitleLabels.isEmpty {
            if Task.isCancelled
                || generation != playbackGeneration {
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Select an embedded track through the engine.
    /// Returns true only when the engine reports it
    /// active (remux) or the media selection took
    /// (native). The label stays the selected entry
    /// either way so the picker cursor stands on it.
    private func selectEmbeddedSubtitle(
        label: String, generation: Int) async -> Bool {
        appSubtitleDocument = nil
        activeAddonSubtitleURL = nil
        subtitleSelectionName = label
        subtitleSelectionNonce += 1
        resetSubtitleOffset(embeddedLabel: label)
        noteLastTestedSubtitle(url: nil, label: label)
        var active = false
        switch engine {
        case .remux:
            active = await waitForActiveEmbedded(label: label)
        case .native:
            active = await nativeController
                .syncEmbeddedSubtitles(
                    preferredLanguage:
                        preferredSubtitleLanguage,
                    label: label)
            embeddedSubtitleLabels = await nativeController
                .embeddedSubtitleLabels()
        }
        guard generation == playbackGeneration else {
            return false
        }
        activeSubtitleLabel = label
        return active
    }

    /// Download (or reuse the cached parse), then draw
    /// the add-on file in the host overlay. The file is
    /// the selected entry from the attempt start, so the
    /// engine suppresses embedded drawing immediately and
    /// the picker cursor stands on it even on failure.
    @discardableResult
    private func displayAddonSubtitle(
        _ subtitle: AddonSubtitle,
        generation: Int) async -> Bool {
        activeAddonSubtitleURL = subtitle.url
        activeSubtitleLabel = nil
        subtitleSelectionName = nil
        noteLastTestedSubtitle(url: subtitle.url,
                               label: subtitle.trackName)
        if engine == .native {
            Task {
                await nativeController
                    .clearEmbeddedSubtitles()
            }
        }
        let document: AppSubtitleDocument?
        if let cached = book.subtitleDocumentCache[
            subtitle.url] {
            document = cached
        } else {
            document = await AppSubtitles.downloadDocument(
                urlString: subtitle.url)
            if let document {
                cacheSubtitleDocument(document)
            }
        }
        guard generation == playbackGeneration,
              !subtitleManuallyOff,
              activeAddonSubtitleURL == subtitle.url
        else { return false }
        guard let document, document.cues.count >= 1 else {
            if appSubtitleDocument?.url != subtitle.url {
                appSubtitleDocument = nil
            }
            return false
        }
        appSubtitleDocument = document
        subtitleContentKeys[subtitle.url] =
            document.contentKey
        return true
    }

    private func cacheSubtitleDocument(
        _ document: AppSubtitleDocument) {
        if book.subtitleDocumentCache[document.url] == nil {
            book.subtitleDocumentCacheOrder.append(document.url)
        }
        book.subtitleDocumentCache[document.url] = document
        while book.subtitleDocumentCacheOrder.count > 16 {
            let oldest = book.subtitleDocumentCacheOrder
                .removeFirst()
            if oldest != appSubtitleDocument?.url {
                book.subtitleDocumentCache
                    .removeValue(forKey: oldest)
            }
        }
    }

    // MARK: Background ranking + retime

    private func startRankingAndRetime(
        provisional: AddonSubtitle, manual: Bool,
        hadSavedEntry: Bool, generation: Int,
        forceReferenceRetry: Bool = false
    ) {
        subtitleRankingTask?.cancel()
        subtitleRankingToken += 1
        let token = subtitleRankingToken
        subtitleRankingTask = Task {
            await rankAndRetime(
                provisional: provisional, manual: manual,
                hadSavedEntry: hadSavedEntry,
                pickerOnly: false, generation: generation,
                forceReferenceRetry: forceReferenceRetry,
                token: token)
        }
    }

    /// Ranking for the picker best-8 list only: no swap,
    /// no toast, no retime application.
    private func startPickerRanking(generation: Int) {
        guard !book.subtitleRankingCompleted,
              subtitleRankingTask == nil else { return }
        subtitleRankingToken += 1
        let token = subtitleRankingToken
        subtitleRankingTask = Task {
            await rankAndRetime(
                provisional: nil, manual: false,
                hadSavedEntry: false, pickerOnly: true,
                generation: generation, token: token)
        }
    }

    /// Picker open: give background ranking a brief
    /// chance to land so the best 8 are evidence-ranked;
    /// after the bound the snapshot uses the scores
    /// already published and ranking continues for the
    /// next open. Build 64: the bound was 4 s, and
    /// ranking routinely runs longer (reference harvest
    /// wait), so «من الإضافات» looked hung/dead on
    /// every first open. Half a second, then it opens.
    private func ensureSubtitleRankingForPicker() async {
        if book.subtitleRankingCompleted { return }
        if subtitleRankingTask == nil {
            startPickerRanking(
                generation: playbackGeneration)
        }
        for _ in 0..<5 {
            if book.subtitleRankingCompleted
                || subtitleRankingTask == nil {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Download the top candidates, score completeness /
    /// text quality, measure timing against the embedded
    /// reference, publish picker ranking, then (unless
    /// picker-only) apply the retime and report honestly.
    /// Automatic mode may swap once to a clearly better
    /// strong file; manual mode never swaps.
    private func rankAndRetime(
        provisional: AddonSubtitle?, manual: Bool,
        hadSavedEntry: Bool, pickerOnly: Bool,
        generation: Int,
        forceReferenceRetry: Bool = false,
        token: Int
    ) async {
        defer {
            if token == subtitleRankingToken {
                if !Task.isCancelled {
                    book.subtitleRankingCompleted = true
                }
                subtitleRankingTask = nil
            }
        }
        let language = preferredSubtitleLanguage
        var candidates = Array(AppSubtitles.rankedCandidates(
            subtitles: request.subtitles,
            stream: request.stream, language: language)
            .prefix(12))
        if let provisional,
           !candidates.contains(where: {
               $0.subtitle.url == provisional.url
           }) {
            candidates.append(RankedAddonSubtitle(
                subtitle: provisional,
                metadataScore: AppSubtitles.metadataScore(
                    subtitle: provisional,
                    stream: request.stream)))
        }
        guard !candidates.isEmpty else { return }

        // Reference fetch and candidate downloads run
        // beside each other; display already happened.
        async let referenceFetch = fetchReferenceTimings(
            generation: generation,
            forceRetry: forceReferenceRetry)
        var documents: [String: AppSubtitleDocument] = [:]
        var failedURLs = Set<String>()
        let urls = candidates.map(\.subtitle.url)
        var chunkStart = 0
        while chunkStart < urls.count {
            let chunk = Array(urls[
                chunkStart..<min(chunkStart + 4, urls.count)])
            chunkStart += chunk.count
            let fetched = await withTaskGroup(
                of: (String, AppSubtitleDocument?).self
            ) { group in
                for url in chunk {
                    if let cached = book
                        .subtitleDocumentCache[url] {
                        group.addTask { (url, cached) }
                    } else {
                        group.addTask {
                            (url, await AppSubtitles
                                .downloadDocument(
                                    urlString: url))
                        }
                    }
                }
                var collected:
                    [(String, AppSubtitleDocument?)] = []
                for await entry in group {
                    collected.append(entry)
                }
                return collected
            }
            for (url, document) in fetched {
                if let document {
                    documents[url] = document
                    cacheSubtitleDocument(document)
                    subtitleContentKeys[url] =
                        document.contentKey
                } else {
                    failedURLs.insert(url)
                }
            }
            if Task.isCancelled { return }
        }
        for index in candidates.indices {
            let url = candidates[index].subtitle.url
            candidates[index].document = documents[url]
            candidates[index].downloadFailed =
                failedURLs.contains(url)
        }
        publishRankingScores(candidates, language: language)

        let reference = await referenceFetch
        if let reference {
            let measurable = candidates.filter {
                $0.document != nil
            }
            let timingsByURL = Dictionary(
                uniqueKeysWithValues: measurable.map {
                    ($0.subtitle.url,
                     $0.document?.timings ?? [])
                })
            let measurements = await Task.detached(
                priority: .utility
            ) {
                var result:
                    [String: SubtitleRetimeMeasurement] = [:]
                for (url, timings) in timingsByURL {
                    if let measurement = AppSubtitles
                        .measureRetime(
                            candidate: timings,
                            reference: reference) {
                        result[url] = measurement
                    }
                }
                return result
            }.value
            for index in candidates.indices {
                candidates[index].measurement =
                    measurements[candidates[index].subtitle.url]
            }
            publishRankingScores(candidates,
                                 language: language)
        }
        guard !pickerOnly, let provisional else { return }

        // Applying a swap/retime/toast defers while the
        // picker is open; ranking scores above already
        // published for its next snapshot.
        guard await waitForSubtitlePickerClosed(
            generation: generation),
              generation == playbackGeneration,
              !isExiting, !subtitleManuallyOff else { return }
        if manual {
            guard chosenSubtitleURL == provisional.url,
                  activeAddonSubtitleURL == provisional.url
            else { return }
        } else {
            guard chosenSubtitleURL == nil,
                  activeAddonSubtitleURL == provisional.url,
                  activeSubtitleLabel == nil else { return }
        }

        let provisionalCandidate = candidates.first {
            $0.subtitle.url == provisional.url
        }
        var winner = provisionalCandidate
        if !manual {
            let strongBest = candidates
                .filter {
                    $0.document != nil
                        && ($0.measurement?.isSynced ?? false)
                }
                .max {
                    $0.finalScore(
                        duration: durationSeconds,
                        language: language)
                        < $1.finalScore(
                            duration: durationSeconds,
                            language: language)
                }
            if let strongBest,
               strongBest.subtitle.url != provisional.url {
                let provisionalStrong =
                    provisionalCandidate?.measurement?
                        .isSynced ?? false
                let provisionalScore = provisionalCandidate?
                    .finalScore(duration: durationSeconds,
                                language: language) ?? 0
                if !provisionalStrong
                    || strongBest.finalScore(
                        duration: durationSeconds,
                        language: language)
                        > provisionalScore + 12 {
                    winner = strongBest
                }
            }
        }
        guard let winner, let winnerDocument = winner.document
        else {
            showSubtitleToast(.failed)
            return
        }
        var winnerHadSavedEntry = hadSavedEntry
        if winner.subtitle.url != provisional.url {
            winnerHadSavedEntry = resetSubtitleOffset(
                external: winner.subtitle)
            activeAddonSubtitleURL = winner.subtitle.url
            appSubtitleDocument = winnerDocument
            noteLastTestedSubtitle(
                url: winner.subtitle.url,
                label: winner.subtitle.trackName)
        }
        let strong = applyRetime(
            measurement: winner.measurement,
            hadSavedEntry: winnerHadSavedEntry)
        showSubtitleToast(
            strong ? .synced(offsetMs: subtitleOffsetMs)
                   : .failed)
    }

    private func publishRankingScores(
        _ candidates: [RankedAddonSubtitle],
        language: String
    ) {
        for candidate in candidates {
            subtitleRankingScores[candidate.subtitle.url] =
                candidate.finalScore(
                    duration: durationSeconds,
                    language: language)
        }
    }

    /// Apply a synced retime fit (offset + drift) or keep
    /// the manual/saved offset on a weak/missing one.
    /// Returns true only when sync may be claimed:
    /// a proven measurement, OR the offset already on
    /// screen is the viewer's manual balance / a
    /// previously verified saved entry for this exact
    /// source — that timing was already right, and
    /// calling it «فشلت المزامنة» because today's
    /// measurement came back weak was the device bug.
    private func applyRetime(
        measurement: SubtitleRetimeMeasurement?,
        hadSavedEntry: Bool
    ) -> Bool {
        guard let measurement, measurement.isSynced else {
            if !hadSavedEntry,
               !manualSubtitleOffsetAdjusted {
                subtitleOffsetMs = 0
                subtitleDriftRate = 0
                persistOffsets()
                return false
            }
            return true
        }
        subtitleDriftRate =
            abs(measurement.slope - 1) < 0.0005
            ? 0 : measurement.slope - 1
        subtitleDriftAnchorSeconds = measurement.anchor
        if manualSubtitleOffsetAdjusted {
            // The viewer's manual offset stands; verified
            // drift still helps hold it.
            SubtitleOffsetStore.record(
                key: currentSubtitleSourceKey(),
                offsetMs: subtitleOffsetMs, manual: true,
                driftRate: subtitleDriftRate,
                driftAnchor: subtitleDriftAnchorSeconds)
            return true
        }
        // Candidate late by d needs offset -d (positive
        // offset shows subtitles later).
        subtitleOffsetMs = SubtitleOffsetStore.clamped(
            Int((-measurement.offsetAtAnchor * 1000)
                .rounded()))
        subtitleOffsetSourceKey = currentSubtitleSourceKey()
        persistOffsets()
        SubtitleOffsetStore.record(
            key: currentSubtitleSourceKey(),
            offsetMs: subtitleOffsetMs, manual: false,
            driftRate: subtitleDriftRate,
            driftAnchor: subtitleDriftAnchorSeconds)
        return true
    }

    /// Embedded timing reference, in order: Matroska
    /// index inside the playing file, harvested embedded
    /// cues from the secondary track, speech-activity
    /// provider. Cached per presentation; a grown harvest
    /// is re-checked even after an earlier failure.
    ///
    /// Build 64 `forceRetry` («مزامنة الآن»): the first
    /// attempt used to be final — if the index read
    /// failed or only a short harvest window landed,
    /// every later manual sync re-measured against the
    /// same weak/nil reference and said «فشلت» forever,
    /// however good the timing on screen was. A manual
    /// press now re-reads the Matroska index once
    /// (bounded, no 40 s harvest wait) and falls back
    /// to the current harvest / cached window.
    private func fetchReferenceTimings(
        generation: Int, forceRetry: Bool = false
    ) async -> SubtitleReferenceTimings? {
        if let cached = book.subtitleReference,
           !forceRetry || !cached.isWindow {
            return cached
        }
        func harvestedReference()
            -> SubtitleReferenceTimings? {
            let cues = embeddedReferenceCues
            guard cues.count >= 12,
                  let first = cues.first,
                  let last = cues.last,
                  last.start - first.start >= 50
            else { return nil }
            return SubtitleReferenceTimings(
                cues: cues, source: .embeddedHarvest,
                isWindow: last.start - first.start < 480)
        }
        // Reference order is fixed: Matroska index
        // first, harvested embedded cues second. A
        // ready harvest is only used once the index
        // attempt has already been made (and failed).
        if book.subtitleReferenceAttempted, !forceRetry {
            if let harvested = harvestedReference() {
                book.subtitleReference = harvested
                return harvested
            }
            return nil
        }
        book.subtitleReferenceAttempted = true

        if let streamURL = request.stream.url,
           let indexed = await MatroskaSubtitleIndex
               .fetchReference(
                   urlString: streamURL,
                   headers: request.stream.requestHeaders) {
            book.subtitleReference = indexed
            return indexed
        }
        if Task.isCancelled
            || generation != playbackGeneration {
            return nil
        }
        if forceRetry {
            // Manual press: report in seconds, not after
            // the long harvest wait. Current harvest if
            // it is ready, else whatever window was
            // already cached, else honestly nil.
            if let harvested = harvestedReference(),
               harvested.span
                   > (book.subtitleReference?.span ?? 0) {
                book.subtitleReference = harvested
                return harvested
            }
            return book.subtitleReference
        }
        // Harvest fallback: secondary-track cues accumulate
        // in real time. Bounded wait while playing; a
        // paused playhead cannot grow the harvest, and no
        // embedded track means nothing to harvest.
        let waitStartedAt = Date()
        while true {
            if let harvested = harvestedReference() {
                book.subtitleReference = harvested
                return harvested
            }
            if Task.isCancelled
                || generation != playbackGeneration
                || isExiting {
                return nil
            }
            let elapsed = Date()
                .timeIntervalSince(waitStartedAt)
            if elapsed > 40 { break }
            if isPaused, elapsed > 6 { break }
            if embeddedSubtitleLabels.isEmpty, elapsed > 8 {
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // Speech-activity fallback for containers
        // AVFoundation can decode directly.
        let provider = AVFoundationSpeechActivityProvider()
        if let onsets = await provider.speechOnsets(
            streamURL: request.stream.url,
            headers: request.stream.requestHeaders,
            duration: durationSeconds),
           onsets.count >= 12 {
            let reference = SubtitleReferenceTimings(
                cues: onsets.sorted().map {
                    SubtitleCueTiming(start: $0, end: $0 + 1)
                },
                source: .speechActivity, isWindow: true)
            book.subtitleReference = reference
            return reference
        }
        return nil
    }

    /// Wait until the subtitle picker closes (apply
    /// deferral). False when cancelled, exited, or the
    /// playback generation moved on.
    private func waitForSubtitlePickerClosed(
        generation: Int) async -> Bool {
        while subtitlePickerSnapshot != nil
            || subtitlePickerPending {
            if Task.isCancelled || isExiting
                || generation != playbackGeneration {
                return false
            }
            try? await Task.sleep(
                nanoseconds: 250_000_000)
        }
        return !Task.isCancelled
            && generation == playbackGeneration
            && !isExiting
    }

    /// Poll (up to ~5 s) for the remux engine to report
    /// the wanted embedded track as active.
    private func waitForActiveEmbedded(
        label: String) async -> Bool {
        for _ in 0..<20 {
            if Task.isCancelled { return false }
            if let activeSubtitleLabel,
               activeSubtitleLabel == label
                || AppSubtitles.normalized(activeSubtitleLabel)
                    == AppSubtitles.normalized(label) {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    @ViewBuilder
    private var sourceChangedToastView: some View {
        if sourceChangedToast {
            VStack {
                Label(
                    store.tr("تم تغيير المصدر",
                             "Source changed"),
                    systemImage:
                        "arrow.triangle.2.circlepath")
                    .font(.readex(size: 27,
                                  weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .playerSolid(cornerRadius: 999)
                Spacer()
            }
            .frame(maxWidth: .infinity,
                   alignment: .trailing)
            .padding(.horizontal, 80)
            .padding(.top, 60)
            .environment(\.layoutDirection,
                         .leftToRight)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func showSubtitleToast(
        _ state: SubtitleSyncToast) {
        // Build 64: EVERY toast carries a hard expiry,
        // scheduled on the main queue under a generation
        // token. The old shape cancelled the dismiss
        // task whenever a new toast arrived and gave
        // «جاري الموازنة» no expiry at all, so a sync
        // that then returned early (selection changed,
        // picker wait cancelled, ranking superseded)
        // stranded its message on screen; a failure
        // toast re-shown/cancelled the same way stuck
        // too. Final states go after a few seconds;
        // checking gets a generous bound and the final
        // toast still replaces it whenever it lands.
        book.subtitleToastGeneration += 1
        let generation = book.subtitleToastGeneration
        subtitleToastTask?.cancel()
        subtitleToastTask = nil
        let show = {
            withAnimation { subtitleToast = state }
        }
        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
        let lifetime: TimeInterval =
            state == .checking ? 25 : 4
        DispatchQueue.main.asyncAfter(
            deadline: .now() + lifetime) {
            guard generation
                    == book.subtitleToastGeneration
            else { return }
            withAnimation { subtitleToast = nil }
        }
    }

    /// Clear the toast now and invalidate its pending
    /// expiry (subtitles turned off / exit paths that
    /// used to cancel the dismiss task directly).
    private func clearSubtitleToast() {
        book.subtitleToastGeneration += 1
        subtitleToastTask?.cancel()
        subtitleToastTask = nil
        subtitleToast = nil
    }

    @ViewBuilder
    private var subtitleSyncToast: some View {
        if let subtitleToast {
            VStack {
                Label(
                    subtitleToastText(subtitleToast),
                    systemImage: subtitleToastSymbol(
                        subtitleToast))
                    .font(.readex(size: 27, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .playerSolid(cornerRadius: 999)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 80)
            .padding(.top, 60)
            .environment(\.layoutDirection, .leftToRight)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func subtitleToastText(
        _ state: SubtitleSyncToast) -> String {
        switch state {
        case .checking:
            return store.tr(
                "جاري الموازنة",
                "Balancing subtitles…")
        case .synced:
            return store.tr(
                "تمت المزامنة", "Subtitles synced")
        case .embedded:
            return store.tr(
                "ترجمة مدمجة — ما تحتاج مزامنة",
                "Embedded subtitles — no sync needed")
        case .failed:
            return store.tr(
                "فشلت المزامنة", "Subtitle sync failed")
        }
    }

    private func subtitleToastSymbol(
        _ state: SubtitleSyncToast) -> String {
        switch state {
        case .checking: return "arrow.triangle.2.circlepath"
        case .synced(_): return "checkmark.circle.fill"
        case .embedded: return "captions.bubble.fill"
        case .failed:
            return "exclamationmark.circle.fill"
        }
    }

    private var playerListPanel: some View {
        let isEpisodes = listPanel == .episodes
        let seasons = Array(Set(episodeRows.map(\.season))).sorted()
        let season = listPanelSeason
            ?? episodeRows.first(where: \.isCurrent)?.season
            ?? seasons.first ?? 1
        let episodes = episodeRows.filter { $0.season == season }
        return VStack(alignment: .leading, spacing: 14) {
            Text(isEpisodes
                 ? store.tr("الحلقات", "Episodes")
                 : store.tr("المصادر", "Sources"))
                .font(.readex(size: 30, weight: .bold))
                .foregroundColor(.white)
            if isEpisodes, seasons.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(seasons, id: \.self) { value in
                            Button {
                                listPanelSeason = value
                            } label: {
                                Text(store.tr(
                                    "الموسم \(value)",
                                    "Season \(value)"))
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                                    .background(
                                        value == season
                                            ? Color(red: 0.93,
                                                    green: 0.08,
                                                    blue: 0.14)
                                            : Color.white.opacity(0.16),
                                        in: Capsule())
                            }
                            .buttonStyle(PlayerFocusButtonStyle(
                                cornerRadius: 999, scale: 1.03))
                            .focused($listPanelFocus,
                                     equals: "season-\(value)")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if isEpisodes {
                            ForEach(episodes) { row in
                                listRow(id: row.id,
                                        title: row.title,
                                        detail: row.detail,
                                        current: row.isCurrent) {
                                    if row.isCurrent {
                                        closeListPanel()
                                    } else if let onSelectEpisode {
                                        exitPlayer {
                                            onSelectEpisode(row.id)
                                        }
                                    }
                                }
                            }
                        } else {
                            ForEach(sourceRows) { row in
                                listRow(id: row.id,
                                        title: row.title,
                                        detail: row.detail,
                                        current: row.isCurrent) {
                                    if row.isCurrent {
                                        closeListPanel()
                                    } else if row.playable,
                                              let onSelectSource {
                                        let seconds = currentSeconds
                                        exitPlayer {
                                            onSelectSource(
                                                row.id, seconds)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 6)
                }
                .frame(height: 500)
                .task {
                    let target = isEpisodes
                        ? episodes.first(where: \.isCurrent)?.id
                        : sourceRows.first(where: \.isCurrent)?.id
                    if let target {
                        proxy.scrollTo(target, anchor: .center)
                        listPanelFocus = target
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 980)
        .playerSolid(cornerRadius: 22)
        .background(Color.black.opacity(0.72),
                    in: RoundedRectangle(cornerRadius: 22,
                                         style: .continuous))
        .focusSection()
        .onExitCommand { closeListPanel() }
    }

    private func listRow(id: String, title: String,
                         detail: String, current: Bool,
                         action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: current
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(current
                        ? Color(red: 0.93, green: 0.08,
                                blue: 0.14)
                        : .white.opacity(0.6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(2)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.readex(size: 21))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(2)
                    }
                }
                Spacer()
                if current {
                    Text(store.tr("الحالية", "Current"))
                        .font(.readex(size: 21, weight: .bold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(PlayerFocusButtonStyle(
            cornerRadius: 12, scale: 1.02))
        .foregroundColor(.white)
        .focused($listPanelFocus, equals: id)
        .id(id)
    }

    private func openListPanel(_ panel: PlayerListPanel) {
        beginFocusTransition()
        playerFocus = nil
        showSubtitlePanel = false
        listPanelSeason = episodeRows
            .first(where: \.isCurrent)?.season
        listPanel = panel
        menuOpen = true
        book.controlsHideTask?.cancel()
        book.controlsHideTask = nil
    }

    private func closeListPanel() {
        let panel = listPanel
        beginFocusTransition()
        // Target BEFORE unmount (build 55): assigning
        // the same value after removal does not move
        // focus and the engine lands geometrically.
        playerFocus = panel == .episodes ? 14 : 7
        listPanel = nil
        menuOpen = false
        showControls()
        focusSkipButtonSoon()
    }

    /// Player subtitle menu rows: اختيار ملف الترجمة
    /// (embedded tracks / add-on files) and manual
    /// «مزامنة الآن». Two big choices — embedded first,
    /// add-on second — Arabic only. Choosing a file in
    /// the picker displays and syncs it immediately.
    ///
    /// Proven Arabic embedded track exists. An
    /// unknown-language track is NOT proof of Arabic:
    /// «ترجمات مدمجة» stays locked until Arabic is
    /// proven (the unknown track still lists in the
    /// bar picker, where it can be tried manually).
    private var hasArabicEmbeddedSubtitle: Bool {
        embeddedSubtitleLabels.contains {
            AppSubtitles.isArabicText($0)
        }
    }

    private var activeSubtitleIsAddon: Bool {
        activeAddonSubtitleURL != nil
            || chosenSubtitleURL != nil
    }

    private var subtitleMenuRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                openSubtitlePicker(returnTo: .panel,
                                   section: .embedded)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.tr(
                            "ترجمات مدمجة",
                            "Embedded in file"))
                        Text(hasArabicEmbeddedSubtitle
                            ? store.tr(
                                "الأفضل والأسرع",
                                "Best and fastest")
                            : store.tr(
                                "لا توجد عربية مدمجة",
                                "No Arabic embedded"))
                            .font(.readex(size: 21))
                            .foregroundColor(
                                .white.opacity(0.65))
                    }
                    Spacer()
                    Image(systemName: hasArabicEmbeddedSubtitle
                            ? "chevron.left" : "lock.fill")
                }
                .frame(maxWidth: .infinity,
                       alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
           
                .background(
                    Color(red: 233 / 255,
                          green: 196 / 255,
                          blue: 106 / 255)
                        .opacity(0.12),
                    in: RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous)
                        .stroke(
                            Color(red: 233 / 255,
                                  green: 196 / 255,
                                  blue: 106 / 255)
                                .opacity(0.35),
                            lineWidth: 1))
            }
            .buttonStyle(PlayerFocusButtonStyle(
                cornerRadius: 16, scale: 1.03))
            .foregroundColor(.white)
            .disabled(!hasArabicEmbeddedSubtitle)
            .opacity(hasArabicEmbeddedSubtitle ? 1 : 0.45)
            .focused($subtitlePanelFocus, equals: .embedded)
            Button {
                openSubtitlePicker(returnTo: .panel,
                                   section: .addon)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.tr(
                            "من الإضافات",
                            "From add-ons"))
                        Text(subtitlePickerPending
                             ? store.tr("جاري الفتح…",
                                        "Opening…")
                             : chosenSubtitleMenuLabel)
                            .font(.readex(size: 21))
                            .foregroundColor(
                                .white.opacity(0.65))
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.left")
                }
                .frame(maxWidth: .infinity,
                       alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
           
                .background(
                    Color(red: 233 / 255,
                          green: 196 / 255,
                          blue: 106 / 255)
                        .opacity(0.12),
                    in: RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous)
                        .stroke(
                            Color(red: 233 / 255,
                                  green: 196 / 255,
                                  blue: 106 / 255)
                                .opacity(0.35),
                            lineWidth: 1))
            }
            .buttonStyle(PlayerFocusButtonStyle(
                cornerRadius: 16, scale: 1.03))
            .foregroundColor(.white)
            .focused($subtitlePanelFocus, equals: .addon)
            Button {
                syncNowFromSubtitlePanel()
            } label: {
                Label(store.tr("مزامنة الآن", "Sync Now"),
                      systemImage:
                        "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
           
                .background(
                    Color(red: 233 / 255,
                          green: 196 / 255,
                          blue: 106 / 255)
                        .opacity(0.12),
                    in: RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous)
                        .stroke(
                            Color(red: 233 / 255,
                                  green: 196 / 255,
                                  blue: 106 / 255)
                                .opacity(0.35),
                            lineWidth: 1))
            }
            .buttonStyle(PlayerFocusButtonStyle(
                cornerRadius: 16, scale: 1.03))
            .focused($subtitlePanelFocus, equals: .sync)
            .foregroundColor(.white)
        }
        .focusSection()
    }

    private var chosenSubtitleMenuLabel: String {
        let selectedURL = activeAddonSubtitleURL
            ?? chosenSubtitleURL
        if let selectedURL,
           let chosen = request.subtitles.first(
               where: { $0.url == selectedURL }) {
            return chosen.source ?? chosen.pickerLabel
        }
        if subtitleManuallyOff {
            return store.tr("إيقاف الترجمة",
                            "Subtitles Off")
        }
        return activeSubtitleLabel
            ?? store.tr("تلقائي", "Automatic")
    }

    // MARK: Subtitle picker

    /// «مزامنة الآن» (build 64): one press, one
    /// action — a fresh measurement with a forced
    /// reference retry, focus staying on this row.
    /// It never opens the picker: a picker still on
    /// its way in is cancelled first (the old shape
    /// queued the sync behind the picker, so the
    /// press looked like it opened the add-ons or
    /// did nothing), and subtitles-off is turned
    /// back on automatic instead of silently
    /// returning.
    private func syncNowFromSubtitlePanel() {
        guard subtitlePickerSnapshot == nil,
              !isExiting else { return }
        if subtitlePickerPending {
            subtitlePickerOpenNonce += 1
            subtitlePickerPending = false
            clearMenuOpen()
            if controlsVisible { showControls() }
        }
        subtitleManuallyOff = false
        startSubtitleSync(forceReferenceRetry: true)
    }

    /// Open the one custom picker from either entry
    /// point. The snapshot is built once (off-main) and
    /// frozen while open; chrome is pinned via menuOpen
    /// with no expiry watchdog, and auto-sync defers
    /// until it closes.
    private func openSubtitlePicker(
        returnTo: SubtitlePickerReturn,
        section: SubtitlePickerEntry.Kind? = nil) {
        guard subtitlePickerSnapshot == nil,
              !subtitlePickerPending, !isExiting else { return }
        beginFocusTransition()
        playerFocus = nil
        subtitlePickerReturn = returnTo
        subtitlePickerReturnFocus =
            returnTo == .panel
            ? (section == .embedded
               ? SubtitlePanelFocus.embedded
               : SubtitlePanelFocus.addon)
            : nil
        subtitlePickerPending = true
        menuOpen = true
        book.controlsHideTask?.cancel()
        book.controlsHideTask = nil
        subtitlePickerOpenNonce += 1
        let nonce = subtitlePickerOpenNonce
        let labels = SubtitlePickerLabels(
            title: store.tr("اختيار ملف الترجمة",
                            "Choose Subtitle File"),
            automatic: store.tr(
                "تلقائي (اللغة المفضلة)",
                "Automatic (preferred)"),
            off: store.tr("إيقاف الترجمة", "Subtitles Off"),
            embeddedSection: store.tr(
                "ترجمات مدمجة", "Embedded subtitles"),
            addonSection: store.tr(
                "من الإضافات", "From add-ons"),
            showAll: store.tr("إظهار كل اللغات",
                              "Show All Languages"),
            showArabicOnly: store.tr(
                "إظهار العربية فقط", "Show Arabic Only"),
            showAllEntries: store.tr(
                "عرض الكل", "Show All"),
            showBestOnly: store.tr(
                "عرض الأفضل فقط", "Show Best Only"),
            bestTag: store.tr("الأفضل", "Best"),
            noArabicNotice: store.tr(
                "ما لقينا ترجمة عربية — نعرض كل اللغات",
                "No Arabic subtitles found — showing all languages"),
            sdhTag: "SDH",
            forcedTag: store.tr("قسرية (Forced)",
                                "Forced"),
            unknownTag: store.tr(
                "لغة غير معروفة — قد تكون عربية",
                "Unknown language — may be Arabic"),
            activeTag: store.tr("الحالية", "Current"))
        let manuallyOff = subtitleManuallyOff
        let arabicUI = store.settings.language == .arabic
        Task { @MainActor in
            // Bounded chance for background ranking to
            // land so the best 8 are evidence-ranked;
            // selection state is read AFTER the wait so
            // the cursor stands on the file actually
            // selected at open time.
            await ensureSubtitleRankingForPicker()
            guard nonce == subtitlePickerOpenNonce else {
                return
            }
            let snapshot = await AppSubtitles
                .pickerSnapshot(
                    id: nonce,
                    embeddedLabels: embeddedSubtitleLabels,
                    subtitles: request.subtitles,
                    stream: request.stream,
                    preferredLanguage:
                        preferredSubtitleLanguage,
                    activeEmbeddedLabel:
                        addonSubtitleSelected
                        ? nil : activeSubtitleLabel,
                    selectedAddonURL:
                        activeAddonSubtitleURL
                        ?? chosenSubtitleURL,
                    lastTestedURL:
                        book.lastTestedSubtitleURL,
                    lastTestedLabel:
                        book.lastTestedSubtitleLabel,
                    manuallyOff: manuallyOff,
                    arabicUI: arabicUI, labels: labels,
                    rankingScores: subtitleRankingScores,
                    contentKeys: subtitleContentKeys)
            guard nonce == subtitlePickerOpenNonce else {
                return
            }
            subtitlePickerPending = false
            guard !isExiting else {
                clearMenuOpen()
                return
            }
            // One merged subtitle button, no doubled
            // options: «مدمجة» lists embedded files
            // only, «من الإضافات» lists add-on files
            // only (automatic/off stay reachable in
            // the add-on list; off also in embedded).
            var filtered = snapshot
            if let section {
                filtered.entries = snapshot.entries
                    .filter { entry in
                        entry.kind == section
                            || entry.kind == .off
                            || (section == .addon
                                && entry.kind
                                    == .automatic)
                    }
                if !filtered.entries.contains(
                    where: {
                        $0.id == filtered.selectedID
                    }) {
                    filtered.selectedID =
                        filtered.entries.first(
                            where: { $0.isActive })?.id
                        ?? filtered.entries.first?.id
                        ?? filtered.selectedID
                }
            }
            subtitlePickerSnapshot = filtered
        }
    }

    /// Close the picker (Back/Menu, selection, or a
    /// cancelled open) and return focus to the subtitle
    /// button that opened it.
    private func closeSubtitlePicker(refocus: Bool) {
        guard subtitlePickerSnapshot != nil
                || subtitlePickerPending else { return }
        beginFocusTransition()
        subtitlePickerOpenNonce += 1
        // Target BEFORE the picker unmounts (build
        // 55): a same-value assignment afterwards
        // does not move focus, and the engine's
        // geometric landing could be an extreme slot.
        if refocus, !isExiting,
           subtitlePickerReturn == .bar {
            playerFocus = 8
            // The surface was disabled under the page;
            // re-assert once it re-enables if the
            // pre-unmount claim did not take.
            DispatchQueue.main.async {
                guard !isExiting,
                      subtitlePickerSnapshot == nil,
                      !showSubtitlePanel,
                      playerFocus != 8 else { return }
                playerFocus = 8
            }
        }
        subtitlePickerPending = false
        subtitlePickerSnapshot = nil
        clearMenuOpen()
        if refocus, !isExiting,
           subtitlePickerReturn == .panel {
            // Panel rows mount only once the picker is
            // gone, so this claim runs next runloop;
            // the transition guard covers recording.
            let target = validSubtitlePanelFocus(
                subtitlePickerReturnFocus
                    ?? book.lastSubtitlePanelFocus)
            subtitlePanelFocus = nil
            claimSubtitlePanelFocus(target)
        }
        if controlsVisible, !isExiting { showControls() }
        focusSkipButtonSoon()
    }

    private func selectSubtitlePickerEntry(
        _ entry: SubtitlePickerEntry) {
        closeSubtitlePicker(refocus: true)
        switch entry.kind {
        case .automatic:
            chooseAutomaticSubtitle()
        case .off:
            chooseSubtitlesOff()
        case .embedded:
            if let label = entry.embeddedLabel {
                chooseEmbeddedSubtitle(label)
            }
        case .addon:
            if let url = entry.subtitleURL,
               let subtitle = request.subtitles.first(
                   where: { $0.url == url }) {
                chooseSubtitleFile(subtitle)
            }
        }
    }

    private func chooseAutomaticSubtitle() {
        subtitleManuallyOff = false
        chosenSubtitleURL = nil
        activeAddonSubtitleURL = nil
        appSubtitleDocument = nil
        activeSubtitleLabel = nil
        subtitleSelectionName = nil
        subtitleRankingTask?.cancel()
        // Source unknown until sync picks: zero now,
        // exact entry (or zero) when it is known.
        resetSubtitleOffsetToZero()
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleChoice(
                metaID: key, subtitle: nil)
        }
        startSubtitleSync()
    }

    private func chooseSubtitlesOff() {
        subtitleManuallyOff = true
        chosenSubtitleURL = nil
        activeAddonSubtitleURL = nil
        appSubtitleDocument = nil
        subtitleSelectionName = nil
        activeSubtitleLabel = nil
        resetSubtitleOffsetToZero()
        // Auto-sync must not immediately re-pick a track.
        subtitleSyncTask?.cancel()
        subtitleRankingTask?.cancel()
        clearSubtitleToast()
        switch engine {
        case .remux:
            subtitleOffNonce += 1
        case .native:
            Task {
                await nativeController
                    .clearEmbeddedSubtitles()
            }
        }
    }

    private func chooseSubtitleFile(_ subtitle: AddonSubtitle) {
        subtitleManuallyOff = false
        subtitleRankingTask?.cancel()
        // The chosen file displays from the app overlay
        // and stays selected even if download/sync fails.
        if appSubtitleDocument?.url != subtitle.url {
            appSubtitleDocument = nil
        }
        chosenSubtitleURL = subtitle.url
        activeAddonSubtitleURL = subtitle.url
        activeSubtitleLabel = nil
        noteLastTestedSubtitle(url: subtitle.url,
                               label: subtitle.trackName)
        subtitleSelectionName = nil
        resetSubtitleOffset(external: subtitle)
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleChoice(metaID: key,
                                         subtitle: subtitle)
        }
        startSubtitleSync()
    }

    private func chooseEmbeddedSubtitle(_ label: String) {
        subtitleManuallyOff = false
        subtitleRankingTask?.cancel()
        chosenSubtitleURL = nil
        activeAddonSubtitleURL = nil
        appSubtitleDocument = nil
        noteLastTestedSubtitle(url: nil, label: label)
        resetSubtitleOffset(embeddedLabel: label)
        // Verified through syncSubtitles (engine must
        // report the track active); announced honestly
        // as embedded, never as measured sync.
        startSubtitleSync(explicitEmbeddedLabel: label)
    }

    private func pausePlayback() {
        nativeController.pause()
        pauseCommand += 1
        // Save the resume position immediately on pause,
        // bypassing the write throttle (resume plumbing).
        // The remote play/pause toggle reaches the same
        // flush via onChange(of: isPaused).
        flushProgressWrite()
    }

    private func recordProgress(currentTime: Double,
                                duration: Double,
                                from source: PlayerEngineKind) {
        // Stale ticks from an engine we already fell back from
        // must not move the playhead/resume or clear banners.
        guard source == engine, !isExiting,
              duration.isFinite, duration > 0,
              currentTime.isFinite, currentTime >= 0
        else { return }
        let currentTime = min(currentTime, duration)
        appSubtitleClock.note(currentTime)
        if !currentEngineProgressed {
            currentEngineProgressed = true
            // Fallback engine is playing: the "trying…" banner
            // has done its job.
            if failureMessage != nil { clearFailureMessage() }
            // Skip stored before the engine was ready
            // applies now, at first progress (item 10).
            // currentSeconds is set below first so the
            // never-seek-backwards guard sees the truth.
            currentSeconds = currentTime
            durationSeconds = duration
            showStartBadgeOnce()
            applyPendingSkipIfNeeded()
        }
        if !subtitleSyncAttempted, !request.isTrailer {
            subtitleSyncAttempted = true
            startSubtitleSync()
        }
        // Drawn clock state updates ~1/s (item 9): writing it
        // on every engine tick redrew the whole chrome (and
        // any open menu anchor) several times a second. A
        // seek backwards or the final second still lands
        // immediately so skip windows/end handling stay exact.
        if Int(currentTime) != Int(currentSeconds)
            || currentTime < currentSeconds - 1
            || duration - currentTime <= 1 {
            currentSeconds = currentTime
        }
        if abs(duration - durationSeconds) > 0.5 {
            durationSeconds = duration
        }
        book.lastProgressAt = Date()
        if isPaused { isPaused = false }
        if request.isTrailer {
            // Keep resume/sleep bookkeeping, record nothing.
            book.resumeSeconds = currentTime
            book.lastFraction = currentTime / duration
            return
        }
        if let lastProgressTime = book.lastProgressTime {
            let delta = currentTime - lastProgressTime
            if delta > 0, delta < 5 { book.watchedSeconds += delta }
        }
        book.lastProgressTime = currentTime
        // End handling once: sleep-at-end pauses at the end
        // (not 8 s early); watched/progress settle below.
        if duration - currentTime <= 1, !didHandleEnd {
            didHandleEnd = true
            if sleepOption == .endOfEpisode {
                sleepOption = .off
                sleepDeadline = nil
                pausePlayback()
            } else if request.hasNextEpisode,
                      store.settings.showNextEpisode,
                      onNextEpisode != nil, !isExiting {
                // Timeline reached its end without the
                // credits badge being pressed: only now
                // show a small 3-second countdown, then
                // advance directly to the next episode.
                startNextEpisodeCountdown()
            }
            isPaused = true
        } else if duration - currentTime > 5 {
            didHandleEnd = false
            cancelNextEpisodeCountdown()
        }
        let fraction = wamdaClamped(currentTime / duration, 0, 1)
        book.lastFraction = fraction
        // Throttle store writes: progress ticks every second,
        // persistence needs ~10 s (flush on exit/fallback).
        let writeDue = Date().timeIntervalSince(
                book.lastProgressWriteAt) >= 10
            || abs(fraction - book.lastWrittenFraction) >= 0.02
        // Auto-watched (item 7): ~90%, or the chapter-marked
        // credits start when that is earlier (clamped so a
        // long credits roll on a short episode still needs
        // most of the episode watched). autoMarkWatched
        // respects a manual unmark (item 7).
        let watchedThreshold = autoWatchedThreshold(
            duration: duration)
        if fraction >= watchedThreshold, !didMarkWatched {
            didMarkWatched = true
            store.autoMarkWatched(
                videoID: request.videoID,
                metaID: request.metaID, type: request.type)
        }
        if fraction >= 0.95 {
            // Completed: clear the stored resume point instead
            // of saving ~0.97, which reopened the title on its
            // credits and instantly re-completed it. Seeking
            // back below the threshold resumes normal saving.
            book.resumeSeconds = 0
            if writeDue {
                book.lastProgressWriteAt = Date()
                book.lastWrittenFraction = fraction
                store.setProgress(
                    videoID: request.videoID, fraction: 0,
                    seconds: 0, duration: 0,
                    metaID: request.metaID, type: request.type,
                    name: request.title, poster: request.poster)
            }
        } else {
            book.resumeSeconds = currentTime
            if fraction < watchedThreshold - 0.05 {
                didMarkWatched = false
            }
            // Once auto-watched, stop re-adding the
            // continue-watching entry setWatched removed:
            // exiting on the credits leaves the eye, not a
            // resume-at-credits row. Seeking back below the
            // threshold re-arms normal progress saving above.
            if writeDue,
               !(didMarkWatched
                 && fraction >= watchedThreshold) {
                book.lastProgressWriteAt = Date()
                book.lastWrittenFraction = fraction
                store.setProgress(
                    videoID: request.videoID, fraction: fraction,
                    seconds: currentTime, duration: duration,
                    metaID: request.metaID, type: request.type,
                    name: request.title, poster: request.poster)
            }
        }
        // Trakt scrobbling, throttled: start once, then a pause
        // checkpoint at most every 60 s while playing. Exit sends the
        // final pause/stop (see onDisappear). Never per-second spam.
        if store.isGuestMode {
            // Guest: local resume only, no Trakt scrobble.
        } else if !scrobbleStarted, fraction > 0,
                  traktIdentity != nil {
            scrobbleStarted = true
            book.lastScrobbleCheckpoint = Date()
            store.trakt.scrobble(.start, identity: traktIdentity,
                                 progressPercent: fraction * 100)
        } else if scrobbleStarted,
                  Date().timeIntervalSince(book.lastScrobbleCheckpoint) >= 60 {
            book.lastScrobbleCheckpoint = Date()
            store.trakt.scrobble(.pause, identity: traktIdentity,
                                 progressPercent: fraction * 100)
        }
    }

    /// Credits-aware auto-watched threshold (item 7).
    private func autoWatchedThreshold(duration: Double)
        -> Double {
        if duration > 120,
           let outro = chapterSegments.first(
               where: { $0.kind == .outro }),
           outro.windowStart.isFinite,
           outro.windowStart > 0 {
            return min(max(outro.windowStart / duration,
                           0.85), 0.92)
        }
        return 0.9
    }

    /// Advancing to the next episode from the credits / near
    /// the end marks this one watched (item 7). Advancing
    /// early (skipping an episode barely started) does not.
    private func markWatchedOnAdvance() {
        guard !request.isTrailer, !didMarkWatched else { return }
        let nearEnd = durationSeconds > 0
            && durationSeconds - currentSeconds <= 240
        let inOutro = activeSkipSegment?.kind == .outro
        guard book.lastFraction >= 0.8 || nearEnd || inOutro
        else { return }
        didMarkWatched = true
        store.autoMarkWatched(
            videoID: request.videoID,
            metaID: request.metaID, type: request.type)
    }

    /// Item 18: pause emblem — a yellow play triangle centred
    /// in a clear arched doorway opening with golden light
    /// inside, on a black background. Title + remaining /
    /// ends-at sit under the emblem in a frosted capsule.
    /// Non-interactive: chrome drawn above it stays focusable.
    private var pauseEmblem: some View {
        let remaining = max(durationSeconds - currentSeconds, 0)
        let finish = Date().addingTimeInterval(
            remaining / max(speed, 0.1))
        return ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 34) {
                PauseDoorwayEmblem()
                    .frame(width: 340, height: 440)
                VStack(spacing: 8) {
                    Text(request.title)
                        .font(.readex(size: 34, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(store.tr(
                        "المتبقي \(Self.clockText(remaining)) — ينتهي الساعة \(Self.timeText(finish))",
                        "\(Self.clockText(remaining)) left — finishes at \(Self.timeText(finish))"))
                        .font(.readex(size: 24, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 18)
                .playerSolid(cornerRadius: 999)
            }
            .padding(.horizontal, 90)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Remaining-time indicator: TRAILING bottom corner
    /// (physical left in Arabic), opposite the skip pill
    /// (item 9), frosted snowy glass. Updates on seek/speed
    /// because it derives from live progress + speed.
    private var finishTimeBadge: some View {
        let remaining = max(durationSeconds - currentSeconds, 0)
        return VStack {
            Spacer()
            HStack {
                Spacer()
                // Isolated clock component (item 8).
                PlayerRemainingClockView(
                    remainingSeconds: Int(remaining),
                    finishMinute: Int(Date()
                        .addingTimeInterval(
                            remaining / max(speed, 0.1))
                        .timeIntervalSince1970 / 60),
                    arabic: store.settings.language == .arabic,
                    fontSize: 24)
                    .equatable()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .playerSolid(cornerRadius: 14)
            }
        }
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .padding(.horizontal, 90)
        .padding(.bottom, 250)
        .allowsHitTesting(false)
        .opacity(store.cinemaModeActive ? 0.35 : 1)
    }

    private static func clockText(_ seconds: Double) -> String {
        let total = Int(wamdaClamped(seconds, 0, 12 * 3600))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d",
                          total / 3600, (total % 3600) / 60,
                          total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    // MARK: Player extras UI (speed / sleep / offsets / stats)

    /// Subtitle-file panel (item 3): bottom-right above the
    /// below-bar row, opened by ⇄. File list (auto best
    /// system stays the default) + موازنة offset ± controls.
    private var subtitleFilePanel: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 16) {
                        Text(store.tr(
                            "الترجمة العربية",
                            "Arabic Subtitles"))
                            .font(.readex(size: 28, weight: .bold))
                            .foregroundColor(
                                Color(red: 233 / 255,
                                      green: 196 / 255,
                                      blue: 106 / 255))
                        Spacer()
                        Button {
                            closeSubtitlePanel(refocus: true)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 34))
                        }
                        .focused($subtitlePanelFocus, equals: .close)
                        .accessibilityLabel(store.tr(
                            "إغلاق", "Close"))
                    }
                    subtitleMenuRows
                    offsetRow(
                        title: store.tr("الموازنة",
                                        "Balance"),
                        valueMs: subtitleOffsetMs,
                        largeStep: 1000,
                        smallStep: 100,
                        enabled: activeSubtitleIsAddon,
                        focusRow: 0) { delta in
                            adjustSubtitleOffset(delta)
                        }
                    offsetRow(
                        title: store.tr("إزاحة الصوت",
                                        "Audio Offset"),
                        valueMs: audioOffsetMs,
                        focusRow: 1) { delta in
                            audioOffsetMs = min(
                                max(audioOffsetMs + delta,
                                    -5000), 5000)
                            persistOffsets()
                        }
                    if engine == .native {
                        Text(store.tr(
                            "ملاحظة: إزاحة الصوت تشتغل في مشغّل الريمكس فقط. ملفات ترجمة الإضافات وموازنتها تشتغل في المشغّلين.",
                            "Note: audio offset works in the remux player only. Add-on subtitle files and their balance work in both players."))
                            .font(.readex(size: 23))
                            .foregroundColor(
                                .white.opacity(0.75))
                    }
                }
                .font(.readex(size: 26))
                .foregroundColor(.white)
                .padding(28)
                .playerSolid(cornerRadius: 22)
                // Dark backing so panel text stays readable
                // over the playing subtitle line behind it.
                .background(
                    Color.black.opacity(0.55),
                    in: RoundedRectangle(
                        cornerRadius: 22,
                        style: .continuous))
                .buttonStyle(PlayerFocusButtonStyle(
                    cornerRadius: 12, scale: 1.06))
                .frame(maxWidth: 1080)
                .focusSection()
                .environment(\.layoutDirection,
                             store.settings.language
                                 .layoutDirection)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .padding(.horizontal, 60)
        .padding(.bottom, PlayerChromeLayout.bottomPadding
                 + PlayerChromeLayout.belowRowHeight
                 + PlayerChromeLayout.belowRowSpacing + 12)
    }

    /// Top chrome row (build 45, item 7): the
    /// player-tools menu is DELETED. Speed and sleep
    /// timer are compact cycle buttons here (both
    /// engines); audio offset moved into the
    /// subtitle-file panel; cinema mode and playback
    /// stats are Settings-driven (cinemaModeEnabled /
    /// showPlaybackStats seed the session in onAppear).
    /// Native prev/next episode and the native
    /// subtitle-file button stay in this row.
    private var topChromeOverlay: some View {
        VStack(alignment: .trailing, spacing: 16) {
            HStack(spacing: 18) {
                // Native (AVKit) path has no custom transport
                // bar, so episode controls live here in the
                // chrome; the remux bar carries its own. RTL:
                // previous episode is first (physical right in
                // Arabic), speed/sleep at the trailing edge.
                if engine == .native, request.isSeries {
                    episodeChromeButton(
                        title: store.tr("الحلقة السابقة",
                                        "Previous Episode"),
                        symbol: "backward.end.fill",
                        enabled: onPreviousEpisode != nil) {
                        if let onPreviousEpisode {
                            exitPlayer(onPreviousEpisode)
                        }
                    }
                    episodeChromeButton(
                        title: store.tr("الحلقة التالية",
                                        "Next Episode"),
                        symbol: "forward.end.fill",
                        enabled: onNextEpisode != nil) {
                        if let onNextEpisode {
                            exitPlayer(onNextEpisode,
                                       advancingToNext: true)
                        }
                    }
                }
                Spacer()
                if engine == .native {
                    Button {
                        toggleSubtitlePanel()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 28, weight: .semibold))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .playerSolid(cornerRadius: 14)
                    }
                    .buttonStyle(PlayerFocusButtonStyle(
                        cornerRadius: 14, scale: 1.06))
                    .foregroundColor(.white)
                    .accessibilityLabel(store.tr(
                        "ملف الترجمة وموازنتها",
                        "Subtitle file and balance"))
                }
                speedCycleButton
                sleepCycleButton
            }
            Spacer()
        }
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .padding(.horizontal, 90)
        .padding(.top, 130)
    }

    /// Speed cycle (build 45, item 7): one press steps
    /// 0.5 -> 0.75 -> 1 -> 1.25 -> 1.5 -> 1.75 -> 2 ->
    /// 0.5, driving the same `speed` var the remux
    /// engine observes and nativeController for AVKit.
    /// The current value is the button's label.
    private var speedCycleButton: some View {
        Button {
            let steps = [0.5, 0.75, 1.0, 1.25, 1.5,
                         1.75, 2.0]
            let index = steps.firstIndex {
                abs($0 - speed) < 0.01
            } ?? 2
            speed = wamdaClamped(
                steps[(index + 1) % steps.count],
                0.5, 2, fallback: 1)
            nativeController.setRate(speed)
            showControls()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "speedometer")
                Text(speed == 1
                     ? "1x"
                     : String(format: "%.2gx", speed))
                    .font(.readex(size: 24,
                                  weight: .semibold))
            }
            .font(.system(size: 26, weight: .semibold))
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .playerSolid(cornerRadius: 14)
        }
        .buttonStyle(PlayerFocusButtonStyle(
            cornerRadius: 14, scale: 1.18))
        .foregroundColor(.white)
        .accessibilityLabel(store.tr(
            "السرعة", "Speed"))
    }

    /// Sleep-timer cycle (build 45, item 7): one press
    /// steps off -> 15 -> 30 -> 45 -> 60 -> 90 ->
    /// end-of-episode -> off, same sleepOption /
    /// sleepDeadline the watchdog and end handling
    /// already drive. Label shows the armed value.
    private var sleepCycleButton: some View {
        Button {
            sleepOption = sleepOption.next
            if case .minutes(let minutes) = sleepOption {
                sleepDeadline = Date().addingTimeInterval(
                    Double(minutes) * 60)
            } else {
                sleepDeadline = nil
            }
            showControls()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: sleepOption == .off
                      ? "moon" : "moon.fill")
                if sleepOption != .off {
                    Text(sleepLabel)
                        .font(.readex(size: 24,
                                      weight: .semibold))
                }
            }
            .font(.system(size: 26, weight: .semibold))
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .playerSolid(cornerRadius: 14)
        }
        .buttonStyle(PlayerFocusButtonStyle(
            cornerRadius: 14, scale: 1.18))
        .foregroundColor(.white)
        .accessibilityLabel(store.tr(
            "مؤقت النوم", "Sleep Timer"))
    }

    private func episodeChromeButton(
        title: String, symbol: String, enabled: Bool,
        action: @escaping () -> Void) -> some View {
        Button {
            showControls()
            action()
        } label: {
            Label(title, systemImage: symbol)
                .font(.readex(size: 25, weight: .semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .playerSolid(cornerRadius: 14)
        }
        .buttonStyle(PlayerFocusButtonStyle(
            cornerRadius: 14, scale: 1.06))
        .foregroundColor(.white)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(title)
    }

    private var sleepLabel: String {
        switch sleepOption {
        case .off: return store.tr("مغلق", "Off")
        case .minutes(let minutes):
            return store.tr("\(minutes) دقيقة", "\(minutes) min")
        case .endOfEpisode:
            return store.tr("نهاية الحلقة", "End of episode")
        }
    }

    /// Offset stepper. Subtitle steps are larger
    /// (build 43, item 9): reaching the 15 s cap by
    /// remote at ±500 ms was thirty presses; ±1000/±100
    /// gets there in fifteen with fine control kept.
    /// Audio keeps ±500/±50 inside its ±5 s cap.
    private func offsetRow(title: String, valueMs: Int,
                           largeStep: Int = 500,
                           smallStep: Int = 50,
                           enabled: Bool = true,
                           focusRow: Int = 0,
                           adjust: @escaping (Int) -> Void)
        -> some View {
        HStack(spacing: 16) {
            Text(title).frame(width: 260, alignment: .leading)
            Button("-\(largeStep)") { adjust(-largeStep) }
                .focused($subtitlePanelFocus,
                         equals: .offset(row: focusRow,
                                         index: 0))
            Button("-\(smallStep)") { adjust(-smallStep) }
                .focused($subtitlePanelFocus,
                         equals: .offset(row: focusRow,
                                         index: 1))
            Text(String(format: "%+d ms", valueMs))
                .font(.system(size: 27, design: .monospaced))
                .foregroundColor(Color.white)
                .frame(width: 170)
            Button("+\(smallStep)") { adjust(smallStep) }
                .focused($subtitlePanelFocus,
                         equals: .offset(row: focusRow,
                                         index: 2))
            Button("+\(largeStep)") { adjust(largeStep) }
                .focused($subtitlePanelFocus,
                         equals: .offset(row: focusRow,
                                         index: 3))
            Button(store.tr("تصفير", "Reset")) {
                adjust(-valueMs)
            }
            .focused($subtitlePanelFocus,
                     equals: .offset(row: focusRow,
                                     index: 4))
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func persistOffsets() {
        store.setOffsets(videoID: request.videoID,
                         subtitleMs: subtitleOffsetMs,
                         audioMs: audioOffsetMs)
    }

    private var statsOverlay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(store.tr("إحصائيات التشغيل", "Playback Stats"))
                .font(.readex(size: 27, weight: .bold))
                .foregroundColor(Color.white)
            if let bitrate = stats.bitrateMbps,
               bitrate.isFinite, bitrate > 0 {
                statLine(store.tr("معدل البت", "Bitrate"),
                         String(format: "%.1f Mbps%@", bitrate,
                                stats.bitrateIsEstimate
                                    ? store.tr(" (تقديري)", " (est.)")
                                    : ""))
            }
            if !stats.resolutionLabel.isEmpty {
                statLine(store.tr("الدقة", "Resolution"),
                         stats.resolutionLabel)
            }
            if !stats.codecLabel.isEmpty {
                statLine(store.tr("الترميز", "Codec"), stats.codecLabel)
            }
            if !stats.hdrLabel.isEmpty {
                statLine("HDR", stats.hdrLabel)
            }
            if !stats.dvDetailLabel.isEmpty {
                statLine("Dolby Vision", stats.dvDetailLabel)
            }
            if let buffer = stats.bufferSeconds,
               buffer.isFinite, buffer >= 0 {
                statLine(store.tr("البافر", "Buffer"),
                         String(format: "%.0f s", buffer))
            }
            statLine(store.tr("إطارات ساقطة", "Dropped Frames"),
                     stats.droppedFrames.map(String.init) ?? "—")
            statLine(store.tr("المشغّل", "Engine"),
                     engine == .remux
                        ? store.tr("الريمكس", "Remux")
                        : store.tr("السريع", "Fast"))
            Spacer()
        }
        .padding(24)
        .playerSolid(cornerRadius: 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 90)
        .padding(.top, 130)
        .allowsHitTesting(false)
    }

    private func statLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 220, alignment: .leading)
            Text(value).foregroundColor(.white)
        }
        .font(.system(size: 24, design: .monospaced))
    }


    private var unplayableView: some View {
        VStack(spacing: 24) {
            Image(systemName: "play.slash")
                .font(.system(size: 64))
            Text(store.tr("هذا الرابط غير قابل للتشغيل مباشرة",
                          "This stream has no direct playable URL"))
                .font(.readex(size: 34, weight: .semibold))
                .multilineTextAlignment(.center)
            Button(store.tr("رجوع", "Back")) { dismiss() }
                .font(.readex(size: 28, weight: .semibold))
                .buttonStyle(PlayerFocusButtonStyle(cornerRadius: 16, scale: 1.06))
        }
        .foregroundColor(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pause emblem (item 18)

/// Arched doorway, doors open, golden light spilling out, with
/// a yellow play triangle in the centre of the opening.
struct PauseDoorwayEmblem: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                // Golden light inside the opening.
                ArchShape()
                    .fill(LinearGradient(
                        colors: [Color(red: 1.0, green: 0.92,
                                       blue: 0.55),
                                 Color(red: 1.0, green: 0.72,
                                       blue: 0.18),
                                 Color(red: 0.85, green: 0.48,
                                       blue: 0.05)],
                        startPoint: .top, endPoint: .bottom))
                // Bright core of the light.
                ArchShape()
                    .fill(RadialGradient(
                        colors: [Color.white.opacity(0.85),
                                 Color.clear],
                        center: .center,
                        startRadius: 10,
                        endRadius: w * 0.62))
                    .padding(.horizontal, w * 0.10)
                    .padding(.top, h * 0.06)
                // Open door panels, angled inward.
                DoorPanelShape(mirrored: false)
                    .fill(Color.black.opacity(0.62))
                DoorPanelShape(mirrored: true)
                    .fill(Color.black.opacity(0.62))
                DoorPanelShape(mirrored: false)
                    .stroke(Color(red: 1.0, green: 0.78,
                                  blue: 0.25).opacity(0.9),
                            lineWidth: 3)
                DoorPanelShape(mirrored: true)
                    .stroke(Color(red: 1.0, green: 0.78,
                                  blue: 0.25).opacity(0.9),
                            lineWidth: 3)
                // Clear arched frame.
                ArchShape()
                    .stroke(LinearGradient(
                        colors: [Color(red: 1.0, green: 0.85,
                                       blue: 0.35),
                                 Color(red: 0.80, green: 0.52,
                                       blue: 0.08)],
                        startPoint: .top, endPoint: .bottom),
                            lineWidth: 7)
                // Threshold step the light falls on.
                Capsule()
                    .fill(Color(red: 1.0, green: 0.75,
                                blue: 0.22).opacity(0.55))
                    .frame(width: w * 0.86, height: 10)
                    .offset(y: h * 0.50)
                    .blur(radius: 4)
                // Yellow play triangle, centred in the opening.
                PlayTriangleShape()
                    .fill(Color(red: 1.0, green: 0.82, blue: 0.10))
                    .overlay(PlayTriangleShape().stroke(
                        Color.black.opacity(0.35), lineWidth: 3))
                    .frame(width: w * 0.34, height: w * 0.38)
                    .offset(x: w * 0.03, y: h * 0.04)
                    .shadow(color: Color(red: 1.0, green: 0.75,
                                         blue: 0.15).opacity(0.8),
                            radius: 22)
            }
        }
        .accessibilityLabel("Paused")
    }
}

/// Rectangle with a semicircular arch top.
struct ArchShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = rect.width / 2
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX,
                                 y: rect.minY + radius))
        path.addArc(center: CGPoint(x: rect.midX,
                                    y: rect.minY + radius),
                    radius: radius,
                    startAngle: .degrees(180),
                    endAngle: .degrees(0),
                    clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// One open door leaf, foreshortened toward the centre.
struct DoorPanelShape: Shape {
    var mirrored: Bool
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: mirrored ? rect.maxX - x * w
                                : rect.minX + x * w,
                    y: rect.minY + y * h)
        }
        var path = Path()
        path.move(to: point(0.03, 0.99))
        path.addLine(to: point(0.30, 0.90))
        path.addLine(to: point(0.30, 0.34))
        path.addLine(to: point(0.03, 0.46))
        path.closeSubpath()
        return path
    }
}

struct PlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Native engine (AVPlayer)

/// AVPlayerViewController wrapper. Custom HTTP headers from the add-on's
/// behaviorHints are passed via AVURLAsset options. Reports load failure
/// (item status .failed) so PlayerView can fall back to the remux engine.
/// Control channel for the native engine (speed / sleep pause).
/// Note: AVPlayer offers no audio-delay API (remux only).
/// Add-on subtitle files are downloaded/parsed/drawn by
/// the host overlay on both engines (build 63).
final class NativePlaybackController: ObservableObject {
    weak var player: AVPlayer?

    func setRate(_ rate: Double) {
        guard let player else { return }
        let rate = wamdaClamped(rate, 0.5, 2, fallback: 1)
        player.defaultRate = Float(rate)
        if player.rate != 0 {
            player.rate = Float(rate)
        }
    }

    func pause() {
        player?.pause()
    }

    func play() {
        player?.play()
    }

    /// Fresh stats value on demand (build 43, item 8):
    /// publishing pauses while the stats UI is hidden,
    /// so opening it asks for a value immediately.
    var statsVisible = false
    func publishStatsNow() {
        coordinator?.publishStats()
    }
    fileprivate weak var coordinator: NativePlayerView.Coordinator?

    /// Exit teardown, run under the exit fade before
    /// dismissal: pause + release the item so AVKit starts
    /// restoring display criteria while the screen is
    /// already black, not after the cover is gone.
    func teardown() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        // Drop our reference too: a stale AVPlayer must never
        // be re-driven (rate/seek) by a later presentation.
        player = nil
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        player?.seek(to: CMTime(
            seconds: wamdaClamped(seconds, 0, 12 * 3600),
            preferredTimescale: 600))
    }

    /// Embedded (legible) subtitle options as display labels.
    func embeddedSubtitleLabels() async -> [String] {
        guard let item = player?.currentItem,
              let group = try? await item.asset
                .loadMediaSelectionGroup(for: .legible)
        else { return [] }
        return group.options.map { $0.displayName }
    }

    /// Select the embedded subtitle track matching the preferred
    /// language (or a specific label). Returns true only when a
    /// matching option exists and is the selected one — no
    /// silent fallback to the first track in another language.
    /// Add-on files are host-drawn, never attached here.
    func syncEmbeddedSubtitles(preferredLanguage: String,
                               label: String? = nil) async -> Bool {
        guard let item = player?.currentItem,
              let group = try? await item.asset
                .loadMediaSelectionGroup(for: .legible),
              !group.options.isEmpty else { return false }
        func matches(_ option: AVMediaSelectionOption) -> Bool {
            if let label { return option.displayName == label }
            let code = option.locale?.language.languageCode?
                .identifier ?? ""
            return wamdaLanguageMatches(code,
                                        preferred: preferredLanguage)
                || wamdaLanguageMatches(option.displayName,
                                        preferred: preferredLanguage)
        }
        // Layer (a) on the native path too: plain dialogue
        // over SDH/forced within the preferred language.
        let pick = group.options.first {
                matches($0)
                    && !AppSubtitles.isSDHOrForced(
                        $0.displayName)
            } ?? group.options.first(where: matches)
        guard let pick else { return false }
        item.select(pick, in: group)
        return item.currentMediaSelection.selectedMediaOption(
            in: group)?.displayName == pick.displayName
    }

    /// Subtitles off on the native path (picker).
    func clearEmbeddedSubtitles() async {
        guard let item = player?.currentItem,
              let group = try? await item.asset
                .loadMediaSelectionGroup(for: .legible)
        else { return }
        item.select(nil, in: group)
    }

    /// Apply the preferred audio/subtitle languages to the
    /// native item's media-selection groups. "original" leaves
    /// the stream's own default untouched; a language with no
    /// matching track also leaves the default (never forces a
    /// wrong-language track).
    func applyPreferredTracks(audioLanguage: String,
                              subtitleLanguage: String) async {
        guard let item = player?.currentItem else { return }
        if audioLanguage != "original",
           let group = try? await item.asset
               .loadMediaSelectionGroup(for: .audible),
           let pick = group.options.first(where: { option in
               let code = option.locale?.language.languageCode?
                   .identifier ?? ""
               return wamdaLanguageMatches(
                   code, preferred: audioLanguage)
                   || wamdaLanguageMatches(
                       option.displayName,
                       preferred: audioLanguage)
           }) {
            item.select(pick, in: group)
        }
        if subtitleLanguage != "original" {
            _ = await syncEmbeddedSubtitles(
                preferredLanguage: subtitleLanguage)
        }
    }
}

struct NativePlayerView: UIViewControllerRepresentable {
    let url: URL
    var headers: [String: String] = [:]
    /// Parsed DV/HDR label for the stats overlay (AVKit
    /// exposes no presented-format publisher to the host).
    var hdrHintLabel: String = ""
    var startPosition: Double = 0
    var controller: NativePlaybackController? = nil
    var speed: Double = 1.0
    var preferredAudioLanguage: String = "original"
    var preferredSubtitleLanguage: String = "original"
    /// Host chrome visibility drives AVKit's own controls so
    /// the two never compete / show independently.
    var controlsVisible: Bool = true
    /// Stats gate (item 8): no publishing while hidden.
    var statsVisible: Bool = false
    var matchContentEnabled: Bool = true
    var onProgress: (Double, Double) -> Void = { _, _ in }
    var onFailure: () -> Void = {}
    var onStats: (PlaybackStats) -> Void = { _ in }
    var onPlayingChange: (Bool) -> Void = { _ in }
    /// Fine playhead for the host subtitle overlay.
    var onSubtitleClock: (Double) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(
            onProgress: onProgress, onFailure: onFailure,
            onStats: onStats, hdrHintLabel: hdrHintLabel,
            onPlayingChange: onPlayingChange,
            onSubtitleClock: onSubtitleClock)
        controller?.coordinator = coordinator
        controller?.statsVisible = statsVisible
        return coordinator
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        // Items 29/39: never downscale or cap bitrate on the
        // native path either — .zero resolution / 0 peak bitrate
        // mean "no limit", so DV P5/P8.1 and 4K HLS reach the
        // LG C2 untouched. Deep forward buffer rides out spikes;
        // stalling-minimisation stays on for smooth start.
        item.preferredMaximumResolution = .zero
        item.preferredPeakBitRate = 0
        item.preferredForwardBufferDuration = 30
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = controlsVisible
        // Match Content only when the user enabled it (was
        // forced on, ignoring the setting the remux path honours).
        controller.appliesPreferredDisplayCriteriaAutomatically =
            matchContentEnabled
        context.coordinator.observe(player: player, item: item)
        context.coordinator.desiredSpeed = speed
        self.controller?.player = player
        if let controller = self.controller {
            let audio = preferredAudioLanguage
            let subtitle = preferredSubtitleLanguage
            Task {
                await controller.applyPreferredTracks(
                    audioLanguage: audio,
                    subtitleLanguage: subtitle)
            }
        }
        let start = wamdaClamped(startPosition, 0, 12 * 3600)
        if start > 1 {
            player.seek(to: CMTime(seconds: start,
                                   preferredTimescale: 600))
        }
        let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
        player.defaultRate = Float(rate)
        player.play()
        if rate != 1.0 {
            player.rate = Float(rate)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        self.controller?.player = controller.player
        self.controller?.coordinator = context.coordinator
        self.controller?.statsVisible = statsVisible
        context.coordinator.statsGateOpen = statsVisible
        if controller.showsPlaybackControls != controlsVisible {
            controller.showsPlaybackControls = controlsVisible
        }
        controller.appliesPreferredDisplayCriteriaAutomatically =
            matchContentEnabled
        // Refresh callbacks so they see current host state,
        // and actually apply speed changes: this used to be a
        // no-op, so the settings default speed (loaded after
        // the view was created) never reached AVPlayer.
        context.coordinator.onProgress = onProgress
        context.coordinator.onFailure = onFailure
        context.coordinator.onStats = onStats
        context.coordinator.onPlayingChange = onPlayingChange
        context.coordinator.onSubtitleClock = onSubtitleClock
        // Apply only when the HOST speed changed, so a rate
        // picked in AVKit's own menu is not fought every
        // re-render.
        let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
        if abs(context.coordinator.desiredSpeed - rate) > 0.001,
           let player = controller.player {
            player.defaultRate = Float(rate)
            if player.rate != 0 {
                player.rate = Float(rate)
            }
        }
        context.coordinator.desiredSpeed = rate
        // Re-apply track preferences once ready (make-time
        // attempt can race item readiness and find no groups).
        if let host = self.controller {
            let audio = preferredAudioLanguage
            let subtitle = preferredSubtitleLanguage
            context.coordinator.onReady = {
                Task {
                    await host.applyPreferredTracks(
                        audioLanguage: audio,
                        subtitleLanguage: subtitle)
                }
            }
        }
    }

    static func dismantleUIViewController(
        _ controller: AVPlayerViewController, coordinator: Coordinator
    ) {
        coordinator.stop()
        controller.player?.pause()
        controller.player = nil
    }

    final class Coordinator {
        private var statusObservation: NSKeyValueObservation?
        private var rateObservation: NSKeyValueObservation?
        private var timeObserver: Any?
        private var subtitleClockObserver: Any?
        private weak var player: AVPlayer?
        private var didReportFailure = false
        var onProgress: (Double, Double) -> Void
        var onFailure: () -> Void
        var onStats: (PlaybackStats) -> Void
        var onPlayingChange: (Bool) -> Void
        var onSubtitleClock: (Double) -> Void
        private let hdrHintLabel: String
        private var statsTimer: Timer?
        /// Host-chosen speed, re-asserted when the item becomes
        /// ready (AVPlayer can drop a rate set before then).
        var desiredSpeed: Double = 1.0
        var onReady: (() -> Void)?
        var statsGateOpen = false
        private var didApplyReady = false
        private var endObserver: NSObjectProtocol?
        private var loadStartedAt = Date()
        private var lastAdvanceAt = Date()
        private var lastAdvanceTime: Double = -1

        init(onProgress: @escaping (Double, Double) -> Void,
             onFailure: @escaping () -> Void,
             onStats: @escaping (PlaybackStats) -> Void = { _ in },
             hdrHintLabel: String = "",
             onPlayingChange: @escaping (Bool) -> Void = { _ in },
             onSubtitleClock: @escaping (Double) -> Void = { _ in }) {
            self.onProgress = onProgress
            self.onFailure = onFailure
            self.onStats = onStats
            self.hdrHintLabel = hdrHintLabel
            self.onPlayingChange = onPlayingChange
            self.onSubtitleClock = onSubtitleClock
        }

        func observe(player: AVPlayer, item: AVPlayerItem) {
            self.player = player
            statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if item.status == .readyToPlay,
                       let player = self.player {
                        let rate = wamdaClamped(
                            self.desiredSpeed, 0.5, 2, fallback: 1)
                        player.defaultRate = Float(rate)
                        if player.rate != 0 {
                            player.rate = Float(rate)
                        }
                        if !self.didApplyReady {
                            self.didApplyReady = true
                            self.onReady?()
                        }
                    }
                    guard item.status == .failed,
                          !self.didReportFailure else { return }
                    self.didReportFailure = true
                    self.onFailure()
                }
            }
            // Real play/pause state for the host emblem:
            // waiting-to-play (rebuffering) is not paused.
            rateObservation = player.observe(
                \.timeControlStatus, options: [.new]
            ) { [weak self] player, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.onPlayingChange(
                        player.timeControlStatus != .paused)
                }
            }
            loadStartedAt = Date()
            lastAdvanceAt = Date()
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: .main
            ) { [weak self] _ in
                guard let self,
                      let item = self.player?.currentItem
                else { return }
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0 {
                    self.onProgress(duration, duration)
                }
                self.onPlayingChange(false)
            }
            statsTimer = Timer.scheduledTimer(
                withTimeInterval: 1, repeats: true
            ) { [weak self] _ in
                // Item 8: no stats work while hidden;
                // publishStatsNow covers the open moment.
                if self?.statsGateOpen == true {
                    self?.publishStats()
                }
                self?.watchdog()
            }
            // 1 s tick: at 5 s the host's pause watchdog fired
            // between ticks (emblem blink) and skip windows /
            // resume / remaining time all moved in 5 s jumps.
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 1, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                guard let self, let item = self.player?.currentItem else { return }
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0,
                   time.seconds.isFinite {
                    self.onProgress(
                        wamdaClamped(time.seconds, 0, duration),
                        duration)
                }
            }
            // Fine clock for host-drawn add-on subtitles:
            // cue boundaries need better than the 1 s
            // progress tick, without touching its cadence.
            subtitleClockObserver = player
                .addPeriodicTimeObserver(
                    forInterval: CMTime(
                        seconds: 0.25,
                        preferredTimescale: 600),
                    queue: .main
                ) { [weak self] time in
                    guard let self, time.seconds.isFinite
                    else { return }
                    self.onSubtitleClock(
                        max(time.seconds, 0))
                }
        }

        /// Native hang watchdog (remux already had one): no
        /// ready item in 45 s, or playhead frozen 60 s while
        /// supposedly playing, reports failure for fallback.
        /// Paused/waiting-at-end are exempt.
        private func watchdog() {
            guard !didReportFailure, let player,
                  let item = player.currentItem else { return }
            let now = player.currentTime().seconds
            if now.isFinite,
               abs(now - lastAdvanceTime) > 0.5 {
                lastAdvanceTime = now
                lastAdvanceAt = Date()
            }
            if item.status != .readyToPlay {
                if Date().timeIntervalSince(loadStartedAt) > 45 {
                    didReportFailure = true
                    onFailure()
                }
                return
            }
            let duration = item.duration.seconds
            if player.timeControlStatus != .paused,
               duration.isFinite, now < duration - 10,
               Date().timeIntervalSince(lastAdvanceAt) > 60 {
                didReportFailure = true
                onFailure()
            }
        }

        func publishStats() {
            guard let player, let item = player.currentItem else { return }
            var stats = PlaybackStats()
            // Title-parsed hint, not a measured presented
            // format: label it as source info, honestly.
            stats.hdrLabel = hdrHintLabel.isEmpty
                ? "" : hdrHintLabel + " (source)" 
            if let event = item.accessLog()?.events.last {
                let observed = event.observedBitrate
                let indicated = event.indicatedBitrate
                let bitrate = observed > 0 ? observed : indicated
                if bitrate.isFinite, bitrate > 0 {
                    stats.bitrateMbps = bitrate / 1_000_000
                    stats.bitrateIsEstimate = observed <= 0
                }
                if event.numberOfDroppedVideoFrames >= 0 {
                    stats.droppedFrames = event.numberOfDroppedVideoFrames
                }
            }
            let size = item.presentationSize
            if size.width.isFinite, size.height.isFinite,
               size.width > 0, size.height > 0 {
                stats.resolutionLabel =
                    "\(Int(size.width))×\(Int(size.height))"
            }
            // Buffer ahead = end of the loaded range that
            // CONTAINS the playhead, minus the playhead. The
            // first range is often behind the playhead after a
            // seek/resume, which reported 0 (or a stale span).
            let now = player.currentTime().seconds
            if let range = item.loadedTimeRanges
                .map(\.timeRangeValue)
                .first(where: {
                    $0.start.seconds <= now + 1
                        && now <= $0.start.seconds
                            + $0.duration.seconds + 1
                }) {
                let buffer = range.start.seconds
                    + range.duration.seconds - now
                stats.bufferSeconds = buffer.isFinite
                    ? min(max(0, buffer), 3600) : nil
            }
            if let track = item.tracks.first(where: {
                $0.assetTrack?.mediaType == .video
            }), let format = track.assetTrack?
                .formatDescriptions.first {
                let subtype = CMFormatDescriptionGetMediaSubType(
                    format as! CMFormatDescription)
                stats.codecLabel = Self.fourCC(subtype)
            }
            onStats(stats)
        }

        private static func fourCC(_ value: FourCharCode) -> String {
            let chars: [Character] = [24, 16, 8, 0].map {
                Character(UnicodeScalar(
                    UInt8((value >> $0) & 0xFF)))
            }
            switch String(chars) {
            case "hvc1", "hev1": return "HEVC"
            case "avc1": return "H.264"
            case "av01": return "AV1"
            case "vp09": return "VP9"
            default: return String(chars)
            }
        }

        func stop() {
            if let endObserver {
                NotificationCenter.default
                    .removeObserver(endObserver)
            }
            endObserver = nil
            onReady = nil
            statsTimer?.invalidate()
            statsTimer = nil
            statusObservation?.invalidate()
            rateObservation?.invalidate()
            rateObservation = nil
            if let timeObserver, let player {
                player.removeTimeObserver(timeObserver)
            }
            timeObserver = nil
            if let subtitleClockObserver, let player {
                player.removeTimeObserver(
                    subtitleClockObserver)
            }
            subtitleClockObserver = nil
        }
    }
}

// MARK: - Remux engine (AetherEngine)

/// One AetherEngine reused for every title, per the host guide,
/// instead of rebuilding the audio session and display criteria
/// controller per playback. Reuse is only safe while the instance
/// is healthy, though: the engine keeps per-instance session state
/// (remembered per-URL carriage verdicts, loopback server, audio
/// bridge, display-criteria controller), so an instance wedged by
/// a failed mid-playback audio-track reload stays wedged for every
/// later load in the process — every player then fails on links
/// that played fine before the switch. A poisoned instance is
/// therefore stopped and replaced with a fresh one (see
/// markPoisoned / recreateEngine); healthy instances are still
/// reused exactly as the guide prescribes.
@MainActor
final class RemuxEngineHost {
    static let shared = RemuxEngineHost()
    private(set) var engine: AetherEngine?
    /// True after a load/switch failure left the shared instance
    /// in a state no later load may inherit. Cleared only by
    /// recreateEngine().
    private(set) var isPoisoned = false

    func markPoisoned() { isPoisoned = true }

    /// Stop the current instance (releasing its audio session,
    /// display criteria and loopback server) and replace it with
    /// a freshly configured one. Callers that are on screen must
    /// remount their surface afterwards so publishers rebind to
    /// the new instance; callers tearing down get a clean engine
    /// waiting for the next presentation.
    func recreateEngine() {
        engine?.stop()
        engine = Self.makeEngine()
        isPoisoned = false
    }

    private static func makeEngine() -> AetherEngine? {
        do {
            let engine = try AetherEngine()
            // Bare AetherPlayerSurface (no AVPlayerViewController), so the
            // engine activates the audio session itself after the TV's
            // mode switch, right before play.
            engine.nativeAudioSessionActivationEnabled = true
            // Wamda plays no audio of its own; release the session on stop
            // so a receiver/TV does not hold the last audio frame.
            engine.deactivatesAudioSessionOnStop = true
            return engine
        } catch {
            return nil
        }
    }
    /// Lease: only the presentation that most recently claimed
    /// the shared engine may stop it. An old view disappearing
    /// after a new title claimed the engine must not stop the
    /// new playback.
    private var ownerID: UUID?
    func claim() -> UUID {
        let id = UUID()
        ownerID = id
        return id
    }
    func isOwner(_ id: UUID?) -> Bool {
        id != nil && id == ownerID
    }

    private init() {
        engine = Self.makeEngine()
    }
}

/// Custom transport UI over AetherPlayerSurface. AetherEngine ships no
/// controls; the host draws them and reads published state.
/// One audio/subtitle menu entry, pre-labelled by the parent
/// so the menu row can compare by value.
struct MenuTrackItem: Equatable {
    var id: Int
    var label: String
    /// True for built-in/embedded tracks (from the stream
    /// file itself); false for add-on subtitle files.
    /// Subtitle menus list embedded sources first.
    var isEmbedded: Bool = true
}

/// Below-bar menu row (source / ⇄ / subtitles / audio),
/// isolated from clock-driven redraws (item 1 flicker).
/// The parent body re-evaluates on every progress tick; as a
/// plain computed subview the Menu anchors were rebuilt under
/// a presented menu several times a second — the remaining
/// flicker after round 9 pinned the chrome. As an Equatable
/// view compared on its data only (callbacks/focus binding
/// excluded), SwiftUI skips re-rendering the anchors entirely
/// while a menu is open; they update only when track lists,
/// the active track, or labels actually change.
/// Photo bar pill: grey circle icon-only at rest;
/// focused expands smoothly into a red capsule with
/// the option name. No gold, no outline ring.
struct PlayerBarPill: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .bold))
            if isFocused {
                Text(title)
                    .font(.readex(size: 24, weight: .bold))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundColor(.white)
        .frame(minWidth: 72, minHeight: 72)
        .padding(.horizontal, isFocused ? 24 : 0)
        // Build 55 material only — same shape, size
        // and order: a vertical glass gradient with a
        // top gloss sheen and a bright top rim, so the
        // pill reads as lit glass IN the scene instead
        // of a flat printed sticker. No blur (perf),
        // no glow.
        .background(
            LinearGradient(
                colors: isFocused
                    ? [Color(red: 0.96, green: 0.22,
                             blue: 0.26).opacity(0.97),
                       Color(red: 0.72, green: 0.04,
                             blue: 0.09).opacity(0.97)]
                    : [Color.white.opacity(0.22),
                       Color.black.opacity(0.62)],
                startPoint: .top, endPoint: .bottom),
            in: Capsule())
        .overlay(
            Capsule()
                .fill(LinearGradient(
                    colors: [Color.white.opacity(
                                isFocused ? 0.38 : 0.30),
                             Color.white.opacity(0.02)],
                    startPoint: .top,
                    endPoint: .center))
                .padding(1.5)
                .allowsHitTesting(false))
        .overlay(Capsule().stroke(
            LinearGradient(
                colors: [Color.white.opacity(0.55),
                         Color.white.opacity(0.08)],
                startPoint: .top, endPoint: .bottom),
            lineWidth: 1))
        .shadow(color: .black.opacity(0.40),
                radius: 10, y: 4)
        .animation(.easeOut(duration: 0.22), value: isFocused)
    }
}

struct PlayerBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .focusEffectDisabled()
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.08),
                       value: configuration.isPressed)
    }
}

struct BelowBarMenuRow: View, Equatable {
    var audioItems: [MenuTrackItem]
    var subtitleItems: [MenuTrackItem]
    var activeAudioID: Int?
    var activeSubtitleID: Int?
    var audioPillLabel: String
    var subtitlePillLabel: String
    var sourceName: String
    var sourceDetail: String
    var sourcePillLabel: String
    var audioEmptyLabel: String
    var sourceNoteLabel: String
    var subtitleFileLabel: String
    var isPaused: Bool
    var nextEnabled: Bool
    var previousEnabled: Bool
    var pauseLabel: String
    var nextLabel: String
    var restartLabel: String
    var subtitleLabel: String
    var audioLabel: String
    var sourcesLabel: String
    var episodesLabel: String
    var previousLabel: String
    var focusedControl: FocusState<Int?>.Binding
    var onTogglePlay: () -> Void
    var onNextEpisode: () -> Void
    var onRestart: () -> Void
    var onPreviousEpisode: () -> Void
    var onSelectAudio: (Int) -> Void
    /// Opens the host's one custom subtitle picker
    /// (items 5+6+7b) — no system Menu here anymore.
    var onSubtitlePickerTap: () -> Void
    var onSubtitleFileTap: () -> Void
    var onEpisodesTap: () -> Void = {}
    var onSourcesTap: () -> Void = {}

    static func == (lhs: BelowBarMenuRow,
                    rhs: BelowBarMenuRow) -> Bool {
        lhs.audioItems == rhs.audioItems
            && lhs.subtitleItems == rhs.subtitleItems
            && lhs.activeAudioID == rhs.activeAudioID
            && lhs.activeSubtitleID == rhs.activeSubtitleID
            && lhs.audioPillLabel == rhs.audioPillLabel
            && lhs.subtitlePillLabel == rhs.subtitlePillLabel
            && lhs.sourceName == rhs.sourceName
            && lhs.sourceDetail == rhs.sourceDetail
            && lhs.sourcePillLabel == rhs.sourcePillLabel
            && lhs.audioEmptyLabel == rhs.audioEmptyLabel
            && lhs.sourceNoteLabel == rhs.sourceNoteLabel
            && lhs.subtitleFileLabel == rhs.subtitleFileLabel
            && lhs.isPaused == rhs.isPaused
            && lhs.nextEnabled == rhs.nextEnabled
            && lhs.previousEnabled == rhs.previousEnabled
            && lhs.pauseLabel == rhs.pauseLabel
            && lhs.nextLabel == rhs.nextLabel
            && lhs.restartLabel == rhs.restartLabel
            && lhs.subtitleLabel == rhs.subtitleLabel
            && lhs.audioLabel == rhs.audioLabel
            && lhs.sourcesLabel == rhs.sourcesLabel
            && lhs.episodesLabel == rhs.episodesLabel
            && lhs.previousLabel == rhs.previousLabel
    }

    var body: some View {
        // Photo order, left to right: pause, next,
        // restart, subtitle (merged arrows), audio,
        // sources, episodes. Focused expands red with
        // its name; one press acts / opens, and system
        // menus + the host panel trap focus inside.
        HStack(spacing: 14) {
            barButton(symbol: isPaused ? "play.fill"
                          : "pause.fill",
                      title: pauseLabel, focus: 12,
                      action: onTogglePlay)
            barButton(symbol: "chevron.right",
                      title: nextLabel, focus: 4,
                      enabled: nextEnabled,
                      action: onNextEpisode)
            barButton(symbol: "arrow.counterclockwise",
                      title: restartLabel, focus: 13,
                      action: onRestart)
            subtitleFileButton
            audioMenu
            sourceMenu
            episodesMenu
        }
        .font(.readex(size: 22, weight: .semibold))
        .foregroundColor(.white)
        .buttonStyle(PlayerBarButtonStyle())
        .environment(\.layoutDirection, .leftToRight)
        .animation(.easeOut(duration: 0.22),
                   value: focusedControl.wrappedValue)
    }

    /// Visual order, left to right (build 52):
    /// play, next, restart, subtitle, audio,
    /// sources, episodes. Left/right walk THIS
    /// order one step, never wrap or jump ends;
    /// Up returns to the timeline.
    private func moveBarFocus(from focus: Int,
                              direction: MoveCommandDirection) {
        let order = nextEnabled
            ? [12, 4, 13, 8, 5, 7, 14]
            : [12, 13, 8, 5, 7, 14]
        guard let index = order.firstIndex(of: focus)
        else { return }
        switch direction {
        case .left:
            if index > 0 {
                focusedControl.wrappedValue = order[index - 1]
            }
        case .right:
            if index < order.count - 1 {
                focusedControl.wrappedValue = order[index + 1]
            }
        case .up:
            focusedControl.wrappedValue = 0
        default:
            break
        }
    }

    private func barButton(symbol: String, title: String,
                           focus: Int, enabled: Bool = true,
                           action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            PlayerBarPill(symbol: symbol, title: title)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .focused(focusedControl, equals: focus)
        .onMoveCommand { moveBarFocus(from: focus,
                                      direction: $0) }
        .accessibilityLabel(title)
    }

    private func pill(_ title: String,
                      symbol: String) -> some View {
        PlayerBarPill(symbol: symbol, title: title)
            .accessibilityLabel(title)
    }

    private var episodesMenu: some View {
        Button { onEpisodesTap() } label: {
            pill(episodesLabel, symbol: "list.bullet")
        }
        .focused(focusedControl, equals: 14)
        .onMoveCommand { moveBarFocus(from: 14,
                                      direction: $0) }
        .accessibilityLabel(episodesLabel)
    }

    private var audioMenu: some View {
        Menu {
            if audioItems.isEmpty {
                Text(audioEmptyLabel)
            }
            ForEach(audioItems, id: \.id) { item in
                Button {
                    onSelectAudio(item.id)
                } label: {
                    Label(item.label,
                          systemImage: item.id == activeAudioID
                              ? "checkmark.circle.fill" : "circle")
                }
            }
        } label: {
            pill(audioLabel, symbol: "waveform")
        }
        .focused(focusedControl, equals: 5)
        .onMoveCommand { moveBarFocus(from: 5,
                                      direction: $0) }
        .opacity(audioItems.isEmpty ? 0.45 : 1)
        .accessibilityLabel(audioPillLabel)
    }

    /// ⇄ subtitle-file button (item 3): opens the host panel
    /// with the file list + موازنة offset, next to sources.
    private var subtitleFileButton: some View {
        Button {
            onSubtitleFileTap()
        } label: {
            pill(subtitleLabel,
                 symbol: "arrow.left.arrow.right")
        }
        .focused(focusedControl, equals: 8)
        .onMoveCommand { moveBarFocus(from: 8,
                                      direction: $0) }
        .accessibilityLabel(subtitleFileLabel)
    }

    private var sourceMenu: some View {
        Button { onSourcesTap() } label: {
            pill(sourcesLabel,
                 symbol: "square.stack.3d.up.fill")
        }
        .focused(focusedControl, equals: 7)
        .onMoveCommand { moveBarFocus(from: 7,
                                      direction: $0) }
        .accessibilityLabel(sourcePillLabel)
    }
}

struct RemuxPlayerView: View {
    @EnvironmentObject private var store: AppStore
    let request: PlaybackRequest
    let url: URL
    var startPosition: Double = 0
    var speed: Double = 1.0
    var audioOffsetMs: Int = 0
    var pauseCommand: Int = 0
    /// Remote play/pause press (host command): bump to toggle.
    var togglePlayNonce: Int = 0
    /// Host chrome state (item 28 auto-hide) + interaction ping
    /// that restarts the host's hide timer on any control press.
    var controlsVisible: Bool = true
    /// Single focus owner (build 43, items 6+10; build 44
    /// remap, NO play button — resume is the remote
    /// play/pause press): the host's playerFocus binding.
    /// 0 = time bar, 1 = previous episode, 2 = back-10,
    /// 3 = forward-10, 4 = next episode, 5 = audio,
    /// 6 = subtitles, 7 = source, 8 = ⇄ subtitle-file,
    /// 9 = close, 10 = skip pill, 11 = hidden anchor.
    var playerFocus: FocusState<Int?>.Binding
    /// Host-recorded last transport button, read LIVE
    /// at the Down press (build 54): bookkeeping is a
    /// class in @State, so mutating it does not redraw
    /// the host — a value snapshot stayed at the
    /// initial 14 and Down flashed Episodes before a
    /// later restore landed on the real last button.
    var lastTransportFocus: () -> Int = { 8 }
    /// Manual skip pill currently showing (host): the
    /// timeline's Up move lands on it (focus 10) instead
    /// of jumping past it to Close, so the pill is
    /// always reachable by remote (item 10).
    var skipPillVisible: Bool = false
    /// Session clearlogo owned by the host (item 7).
    var logoImage: UIImage? = nil
    /// Stats publishing gate (item 8): publish only
    /// while chrome + stats are actually visible.
    var statsVisible: Bool = false
    var onInteraction: () -> Void = {}
    /// Host-driven seek (skip segments): set target, bump nonce.
    var seekTarget: Double = 0
    var seekNonce: Int = 0
    /// Manual scrub/scan started in this chrome
    /// (build 46, chunk A): the host cancels any
    /// pending skip-seek verification.
    var onManualSeek: () -> Void = {}
    /// Build 57: OK on timeline/hidden anchor with no
    /// scrub open — host pauses/resumes.
    var onOKTogglePlay: () -> Void = {}
    /// Embedded subtitle track to select by label;
    /// bump nonce to re-apply during playback.
    /// Add-on files never enter the engine (build 63):
    /// the host downloads/parses/draws them itself.
    var subtitleSelectionName: String? = nil
    var subtitleSelectionNonce: Int = 0
    /// True while a host-drawn add-on subtitle is
    /// selected: engine embedded subtitles must stay
    /// cleared and undrawn so the two never overlap.
    var engineSubtitlesSuppressed: Bool = false
    /// Host "subtitles off" command (picker): bump to
    /// clear the active track.
    var subtitleOffNonce: Int = 0
    /// Explicit viewer off: reassertion must never
    /// resurrect a track against it.
    var subtitlesExplicitlyOff: Bool = false
    var onSubtitleTracks: ([String], String?) -> Void = { _, _ in }
    /// Harvested embedded dialogue cue timings
    /// (programme time), timing reference fallback.
    var onEmbeddedReferenceCues:
        ([SubtitleCueTiming]) -> Void = { _ in }
    /// Programme playhead for the host subtitle overlay.
    var onSubtitleClock: (Double) -> Void = { _ in }
    var onProgress: (Double, Double) -> Void = { _, _ in }
    var onFailure: () -> Void = {}
    var onPlayingChange: (Bool) -> Void = { _ in }
    /// Host exit teardown: bump to stop the engine (under
    /// the host's exit fade, before dismissal).
    var stopNonce: Int = 0
    /// Menu open/close inference for chrome suspension
    /// (item 1): true when focus leaves a below-bar menu
    /// anchor, false on focus return / selection / hide /
    /// disappear. Host validates the opening (Select press).
    var onMenuOpenChange: (Bool) -> Void = { _ in }
    /// ⇄ button (item 3): host opens the subtitle-file panel.
    var onSubtitleFileTap: () -> Void = {}
    /// Subtitle button: host opens the custom picker.
    var onSubtitlePickerTap: () -> Void = {}
    var onEpisodesTap: () -> Void = {}
    var onSourcesTap: () -> Void = {}
    /// Host bumps this when the panel closes so focus returns
    /// to the ⇄ button (focus value 8).
    var subtitleFileFocusNonce: Int = 0
    /// Episode controls (nil = no such episode, button disabled).
    var onNextEpisode: (() -> Void)? = nil
    var onPreviousEpisode: (() -> Void)? = nil
    var onClose: () -> Void = {}
    var onStats: (PlaybackStats) -> Void = { _ in }

    @State private var state: PlaybackState = .idle
    @State private var currentTime: Double = 0
    @State private var sourceTime: Double = 0
    @State private var duration: Double = 0
    @State private var videoFormatLabel: String = ""
    /// Parsed stream labels, cached once (item 9): the source
    /// menu and per-second stats used to re-parse the stream
    /// title on every body pass / stats publish.
    @State private var cachedStreamInfo: StreamInfo?
    @State private var audioTracks: [TrackInfo] = []
    @State private var subtitleTracks: [TrackInfo] = []
    /// sourceTime - currentTime captured when a drift
    /// rate lands, so the overlay can recover playhead
    /// time from source PTS (which may offset by hours).
    @State private var activeAudioID: Int?
    @State private var activeSubtitleID: Int?
    /// Persistent desired subtitle track (build 50):
    /// survives audio-switch reloads / recovery loads
    /// that clear the engine's active track. Identity
    /// by name+label, id only as a same-load hint.
    @State private var desiredSubtitleName: String?
    @State private var desiredSubtitleLabel: String?
    @State private var cues: [SubtitleCue] = []
    @State private var hasFirstFrame = false
    @State private var loadError: String?
    @State private var didReportFailure = false
    @State private var lastProgressSecond = -1
    @State private var bufferedPosition: Double = 0
    /// Previous focus value, for menu-open inference (the
    /// single-parameter onChange used in this file has no
    /// old value).
    @State private var previousFocusedControl: Int?
    // Audio-delay application (item 3): debounced/coalesced,
    // last-applied tracking, wedge watchdog + recovery.
    @State private var audioDelayTask: Task<Void, Never>?
    @State private var audioDelayWatchdogTask: Task<Void, Never>?
    @State private var lastAppliedAudioDelayMs: Int?
    @State private var audioDelayRecoveryCount = 0
    // Scrubbing: presses accumulate into scrubTarget with a
    // preview bubble; the engine seek commits after a short
    // idle pause (or Select), so rapid presses glide instead
    // of stutter-seeking the remux engine on every press.
    @State private var scrubTarget: Double?
    /// -4...4: continuous scan speed (sign = direction), 0 = off.
    @State private var scanLevel = 0
    @State private var scanTask: Task<Void, Never>?
    @State private var scrubStartTime: Double = 0
    @State private var scrubDirection: Double = 1
    @State private var scrubRepeatCount = 0
    @State private var lastScrubPressAt = Date.distantPast
    @State private var scrubGeneration = 0
    @State private var scrubCommitTask: Task<Void, Never>?
    /// Arrow tap vs hold (build 50, items 7-8).
    @State private var arrowHoldTask: Task<Void, Never>?
    @State private var arrowPressBeganAt = Date.distantPast
    @State private var arrowHoldStarted = false
    /// Build 52 arrow ownership: one physical press,
    /// one owner. Repeated pressesBegan / move
    /// commands while held are the SAME press, never
    /// new taps; the preview stops advancing the
    /// moment the arrow is released.
    @State private var arrowPressDirection = 0
    @State private var arrowPressSeekValid = false
    @State private var scrubAutoCommitTask: Task<Void, Never>?
    @State private var lastSwipeSeekAt = Date.distantPast
    /// Last hold-scan level/direction (build 52):
    /// a further long press in the same direction
    /// while the preview is open raises the level.
    @State private var scrubScanLevel = 0
    @State private var scrubScanDirection = 0
    @StateObject private var thumbnailProvider =
        SeekThumbnailProvider()
    /// Engine stopped once per presentation: the host exit
    /// teardown stops it under the fade; onDisappear must
    /// not stop it AGAIN during dismissal (a second heavy
    /// stop on the dismissal frame was part of the black
    /// hang). Engine-fallback disappearance still stops.
    @State private var didStopEngine = false
    /// Preference application is one-shot per load: re-applying
    /// on every track-list publish would undo the viewer's
    /// manual audio/subtitle switch (incl. subtitles off).
    @State private var lastAppliedSubtitleNonce = -1
    @State private var didApplyAudioPreference = false
    /// Original-audio pick (build 45, item 12):
    /// one-shot per load, and a manual audio-menu
    /// choice for this episode is never fought.
    @State private var didApplyOriginalAudio = false
    @State private var manualAudioChoice = false
    @State private var didApplySubtitleFormatPreference = false
    /// Hang watchdog bookkeeping (see loadWatchdog).
    @State private var loadStartedAt = Date()
    @State private var lastAdvanceAt = Date()
    @State private var lastAdvanceTime: Double = -1
    @State private var lastPublishedBufferSecond = -1
    /// The shared engine still publishes the PREVIOUS title's
    /// track lists until this load completes; preference
    /// application and host track reporting wait for it.
    @State private var loadCompleted = false
    /// Secondary-track embedded reference harvest:
    /// any dialogue language, track id armed once
    /// per load, cues accumulated by onset.
    @State private var referenceTrackID: Int? = nil
    @State private var referenceCuesByOnset:
        [Int: SubtitleCueTiming] = [:]
    @State private var engineOwnerID: UUID?
    @State private var seekTask: Task<Void, Never>?
    /// Host seek (skip) that arrived while the engine
    /// could not take it — audio-switch reload in
    /// flight, recovery load not completed (build 46,
    /// chunk A). It used to be silently DROPPED by
    /// the seekNonce guard, which is how a recap
    /// press at t=0 (original-audio switch reloading
    /// underneath) replayed the recap until a second
    /// press. Latest wins; applied when the switch /
    /// load settles; cleared by a manual scrub/scan
    /// and on stop.
    @State private var pendingHostSeekTarget: Double?
    // Mid-playback audio switch (selectAudioTrack costs an
    // internal reload): tracked explicitly so a failed/wedged
    // reload is recovered in place instead of poisoning the
    // shared engine for every later playback. One switch at a
    // time; a second pick while one is in flight is queued
    // (latest wins) and applied when the first settles.
    @State private var audioSwitchTargetID: Int?
    @State private var audioSwitchPreviousID: Int?
    @State private var audioSwitchStartedAt: Date?
    /// Playhead/transport at switch start: the reload may reset
    /// the clock before erroring, and recovery must resume
    /// where the viewer actually was, paused if they were.
    @State private var audioSwitchPosition: Double = 0
    @State private var audioSwitchWasPaused = false
    @State private var resumePausedAfterRecovery = false
    @State private var pendingAudioTrackID: Int?
    @State private var audioSwitchTask: Task<Void, Never>?
    /// Bounded in-place recovery: at most one fresh-engine
    /// reload per presentation after a failed switch; a second
    /// failure falls back to the native engine and leaves a
    /// recreated shared engine for the next presentation.
    @State private var audioRecoveryCount = 0
    @State private var isRecoveringAudioSwitch = false
    /// Recovery reloads at the switch position, not the
    /// presentation's original start position.
    @State private var loadStartOverride: Double?
    /// The codec preference must not re-select the track whose
    /// switch just failed, on the recovery load.
    @State private var suppressAudioPreferenceOnce = false
    /// Bumped when the shared engine instance is replaced so
    /// the surface, its publishers and its load task remount
    /// against the fresh instance.
    @State private var engineSurfaceGeneration = 0

    private func stopEngineOnce(forSurfaceGeneration generation: Int? = nil) {
        // A stale surface identity (replaced during audio-switch
        // recovery) disappearing must not stop the fresh engine
        // the new identity is loading on.
        if let generation, generation != engineSurfaceGeneration {
            return
        }
        guard !didStopEngine else { return }
        didStopEngine = true
        // Scrub/scan loops must not outlive the presentation:
        // the scan loop previously kept ticking (and pinging
        // the host) after exit if the viewer left mid-scan.
        stopScan()
        scrubCommitTask?.cancel()
        scrubCommitTask = nil
        scrubTarget = nil
        thumbnailProvider.detach()
        audioDelayTask?.cancel()
        audioDelayTask = nil
        audioDelayWatchdogTask?.cancel()
        audioDelayWatchdogTask = nil
        seekTask?.cancel()
        pendingHostSeekTarget = nil
        audioSwitchTask?.cancel()
        audioSwitchTask = nil
        let switchWasInFlight = audioSwitchTargetID != nil
        audioSwitchTargetID = nil
        pendingAudioTrackID = nil
        if RemuxEngineHost.shared.isOwner(engineOwnerID) {
            if switchWasInFlight
                || RemuxEngineHost.shared.isPoisoned {
                // Stopping mid-reload (or after a failure) can
                // leave the shared instance wedged; hand the
                // next presentation a fresh engine instead.
                RemuxEngineHost.shared.recreateEngine()
            } else {
                engine?.clearSecondarySubtitle()
                engine?.stop()
            }
        }
    }

    /// Bind seek thumbnails to this engine surface
    /// (build 43, item 14): lifetime tied to the surface
    /// generation, extractor never created before the
    /// first frame (the provider enforces both).
    private func attachThumbnailProvider() {
        thumbnailProvider.attach(
            engine: engine,
            surfaceGeneration: engineSurfaceGeneration,
            firstFrameReady: hasFirstFrame)
    }

    /// What the time bar / labels show: the scrub target while
    /// scrubbing, otherwise the live playhead.
    private var displayTime: Double { scrubTarget ?? currentTime }

    private var engine: AetherEngine? { RemuxEngineHost.shared.engine }
    private var isPlaying: Bool { state == .playing }
    private var isLoading: Bool {
        !hasFirstFrame || state == .loading || state == .seeking
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let engine {
                AetherPlayerSurface(engine: engine)
                    .ignoresSafeArea()
                    .onReceive(engine.$state) { newState in
                        // Previous title's state replays on the
                        // shared engine; ignore until our load.
                        guard loadCompleted else { return }
                        if state != newState { state = newState }
                        if newState == .playing {
                            onPlayingChange(true)
                        } else if String(describing: newState)
                            .contains("paused") {
                            onPlayingChange(false)
                        }
                        if case .error(let message) = newState {
                            guard !didStopEngine else { return }
                            if audioSwitchTargetID != nil {
                                // The switch reload failed: recover
                                // in place on a fresh engine at the
                                // current position instead of
                                // declaring the whole link dead.
                                failAudioSwitch()
                                return
                            }
                            // Any other terminal error leaves the
                            // shared instance suspect: no later
                            // load may inherit it.
                            RemuxEngineHost.shared.markPoisoned()
                            loadError = message
                            reportFailureOnce()
                        }
                    }
                    .onReceive(engine.clock.$currentTime) { time in
                        guard loadCompleted, time.isFinite
                        else { return }
                        let clamped = max(time, 0)
                        onSubtitleClock(clamped)
                        // ~1/s drawn clock (item 9); exact while
                        // scrubbing/paused so landing positions
                        // and pause labels stay precise.
                        if Int(clamped) != Int(currentTime)
                            || scrubTarget != nil
                            || isPausedState
                            || clamped < currentTime - 1 {
                            currentTime = clamped
                        }
                        let second = Int(clamped)
                        if second != lastProgressSecond, duration > 0 {
                            lastProgressSecond = second
                            onProgress(clamped, duration)
                            publishStats()
                        }
                    }
                    .onReceive(engine.clock.$sourceTime) { time in
                        guard loadCompleted, time.isFinite
                        else { return }
                        // Subtitle clock: update only when the
                        // active cue set actually changes (or
                        // 1/s with no cues), instead of redrawing
                        // the whole chrome at clock rate.
                        // Never freeze: a long cue / gap
                        // keeps the same signature, and a
                        // frozen sourceTime then strands
                        // the overlay on stale timing.
                        if abs(time - sourceTime) >= 0.5
                            || cueSignature(at: time)
                                != cueSignature(at: sourceTime) {
                            sourceTime = time
                        }
                    }
                    .onReceive(engine.clock.$bufferedPosition) {
                        guard loadCompleted, $0.isFinite
                        else { return }
                        let clamped = max($0, 0)
                        if Int(clamped) != Int(bufferedPosition) {
                            bufferedPosition = clamped
                        }
                        // Stats must keep moving while paused /
                        // buffering (buffer grows, playhead does
                        // not), throttled to whole seconds.
                        let second = Int(clamped)
                        if second != lastPublishedBufferSecond {
                            lastPublishedBufferSecond = second
                            publishStats()
                        }
                    }
                    .onReceive(engine.$duration) {
                        if loadCompleted, $0.isFinite, $0 >= 0,
                           abs($0 - duration) > 0.5 {
                            duration = $0
                        }
                    }
                    .onReceive(engine.$videoFormat) {
                        if loadCompleted {
                            let label = Self.formatLabel($0)
                            if label != videoFormatLabel {
                                videoFormatLabel = label
                            }
                        }
                    }
                    .onReceive(engine.$audioTracks) { tracks in
                        guard loadCompleted else { return }
                        if tracks.map(\.id) != audioTracks.map(\.id) {
                            audioTracks = tracks
                        }
                        if loadCompleted {
                            applyAudioPreference(engine,
                                                 tracks: tracks)
                        }
                    }
                    .onReceive(engine.$subtitleTracks) { tracks in
                        guard loadCompleted else { return }
                        if tracks.map(\.id)
                            != subtitleTracks.map(\.id) {
                            subtitleTracks = tracks
                        }
                        if loadCompleted {
                            reportSubtitleTracks()
                            applySubtitleSelection(engine)
                            reassertDesiredSubtitle(engine)
                            applySubtitleFormatPreference(
                                engine, tracks: tracks)
                            armEmbeddedReference(
                                engine, tracks: tracks)
                        }
                    }
                    .onReceive(engine.$activeAudioTrackIndex) {
                        if loadCompleted, activeAudioID != $0 {
                            activeAudioID = $0
                        }
                    }
                    .onReceive(engine.$activeSubtitleTrackIndex) {
                        guard loadCompleted else { return }
                        if activeSubtitleID != $0 {
                            activeSubtitleID = $0
                        }
                        if engineSubtitlesSuppressed {
                            // Host add-on file owns the
                            // screen: embedded must not
                            // resurrect underneath it.
                            if $0 != nil {
                                desiredSubtitleName = nil
                                desiredSubtitleLabel = nil
                                cues = []
                                activeSubtitleID = nil
                                engine.clearSubtitle()
                            }
                        } else if let id = $0,
                           !subtitlesExplicitlyOff,
                           let track = engine.subtitleTracks
                               .first(where: { $0.id == id }) {
                            desiredSubtitleName = track.name
                            desiredSubtitleLabel = trackLabel(
                                [track], activeID: track.id,
                                fallback: "")
                        } else if $0 == nil,
                                  audioSwitchTargetID == nil {
                            reassertDesiredSubtitle(engine)
                        }
                        reportSubtitleTracks()
                    }
                    .onReceive(engine.$subtitleCues) { newCues in
                        guard loadCompleted else { return }
                        let signature = Self.cueSetSignature(newCues)
                        let current = Self.cueSetSignature(cues)
                        if signature != current {
                            cues = engineSubtitlesSuppressed
                                ? [] : newCues
                            sourceTime = engine.clock.sourceTime
                        }
                    }
                    .onReceive(engine.$secondarySubtitleCues) {
                        newCues in
                        guard loadCompleted,
                              referenceTrackID != nil
                        else { return }
                        // Engine cue stamps are source
                        // PTS, which can sit hours from
                        // programme time; normalise by
                        // the live source/playhead delta
                        // or every correlation is offset
                        // by the PTS origin.
                        let delta = engine.clock.sourceTime
                            - engine.clock.currentTime
                        var changed = false
                        for cue in newCues
                        where cue.endTime > cue.startTime {
                            let start = cue.startTime - delta
                            let end = cue.endTime - delta
                            guard start >= -1, end > start
                            else { continue }
                            let key = Int(
                                (start * 10).rounded())
                            if referenceCuesByOnset[key] == nil {
                                referenceCuesByOnset[key] =
                                    SubtitleCueTiming(
                                        start: max(start, 0),
                                        end: end)
                                changed = true
                            }
                        }
                        if changed {
                            onEmbeddedReferenceCues(
                                referenceCuesByOnset.values
                                    .sorted {
                                        $0.start < $1.start
                                    })
                        }
                    }
                    .onReceive(engine.$hasFirstFrameReadyForDisplay) {
                        if loadCompleted, hasFirstFrame != $0 {
                            hasFirstFrame = $0
                            if $0 { attachThumbnailProvider() }
                        }
                    }
                    .task {
                        engineOwnerID =
                            RemuxEngineHost.shared.claim()
                        await load(engine)
                    }
                    .onChange(of: speed) { newSpeed in
                        engine.setRate(Float(wamdaClamped(
                            newSpeed, 0.5, 2, fallback: 1)))
                    }
                    .onChange(of: audioOffsetMs) { newValue in
                        scheduleAudioDelay(engine,
                                           valueMs: newValue)
                    }
                    .onChange(of: pauseCommand) { _ in
                        engine.pause()
                    }
                    .onChange(of: togglePlayNonce) { _ in
                        // While scanning, play/pause lands the seek.
                        if scanLevel != 0 {
                            commitScrub()
                            return
                        }
                        // No on-screen play button (item 11):
                        // the remote press is the resume path,
                        // and it first lands a pending ±10
                        // scrub exactly as the old button did.
                        if scrubTarget != nil { commitScrub() }
                        if isPlaying { engine.pause() }
                        else { engine.play() }
                    }
                    .onChange(of: seekNonce) { _ in
                        guard seekTarget.isFinite else { return }
                        cancelScrub()
                        let upper = duration > 1
                            ? duration - 1 : max(seekTarget, 0)
                        let target = wamdaClamped(
                            seekTarget, 0, upper)
                        // A seek into the switch reload /
                        // recovery load competes with the
                        // engine's own repositioning — but
                        // dropping it lost the skip press
                        // entirely (build 46, chunk A).
                        // Queue it (latest wins) and land
                        // it when the switch/load settles
                        // (finishAudioSwitch / load).
                        guard audioSwitchTargetID == nil,
                              loadCompleted,
                              !isRecoveringAudioSwitch
                        else {
                            pendingHostSeekTarget = target
                            return
                        }
                        seekTask?.cancel()
                        seekTask = Task {
                            await engine.seek(to: target)
                        }
                    }
                    .onChange(of: subtitleSelectionNonce) { _ in
                        applySubtitleSelection(engine)
                    }
                    .onChange(of: stopNonce) { _ in
                        stopEngineOnce()
                    }
                    .onChange(of: engineSubtitlesSuppressed) {
                        suppressed in
                        if suppressed {
                            desiredSubtitleName = nil
                            desiredSubtitleLabel = nil
                            cues = []
                            activeSubtitleID = nil
                            engine.clearSubtitle()
                            reportSubtitleTracks()
                        } else {
                            reassertDesiredSubtitle(engine)
                        }
                    }
                    .onChange(of: subtitleOffNonce) { _ in
                        desiredSubtitleName = nil
                        desiredSubtitleLabel = nil
                        cues = []
                        engine.clearSubtitle()
                        activeSubtitleID = nil
                        reportSubtitleTracks()
                    }
                    .onChange(of: subtitleFileFocusNonce) { _ in
                        playerFocus.wrappedValue = 8
                    }
                    .onDisappear {
                        onMenuOpenChange(false)
                        cancelScrub()
                        seekTask?.cancel()
                        thumbnailProvider.cancel()
                        stopEngineOnce(
                            forSurfaceGeneration:
                                engineSurfaceGeneration)
                    }
                    // Fresh engine instance (audio-switch recovery
                    // / poisoned predecessor): remount surface,
                    // publishers and load task against it.
                    .id(engineSurfaceGeneration)
            }

            // Cinematic bottom fade (build 52): the
            // chrome sits in a gradient that dissolves
            // into the scene instead of floating
            // printed over it. Under the subtitles,
            // never hit-testable, fades with chrome.
            VStack(spacing: 0) {
                Spacer()
                LinearGradient(
                    colors: [.clear,
                             Color.black.opacity(0.55),
                             Color.black.opacity(0.88)],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: 460)
            }
            .ignoresSafeArea()
            .opacity(controlsVisible ? 1 : 0)
            .animation(.easeOut(duration: 0.25),
                       value: controlsVisible)
            .allowsHitTesting(false)
            subtitleOverlay
            RemotePressObserver(onPress: { type in
                handleArrowPressBegan(type)
            }, onPressEnded: { type, duration in
                handleArrowPressEnded(type, duration: duration)
            })
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            if isLoading, loadError == nil { loadingOverlay }
            VStack(spacing: 0) {
                topBar
                Spacer()
                transportBar
            }
            .frame(maxWidth: PlayerChromeLayout.barMaxWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 60)
            .padding(.top, 56)
            .padding(.bottom, PlayerChromeLayout.bottomPadding)
            // Chrome + time indicator auto-hide together.
            // Build 43, item 6: never .disabled while the
            // container may hold focus — the host relocates
            // focus to the skip pill / hidden anchor before
            // hiding, and hit testing alone gates presses.
            // Any remote press brings it back (host press
            // observer + focus moves + play/pause).
            .opacity(controlsVisible ? 1 : 0)
            .disabled(!controlsVisible)
            .allowsHitTesting(controlsVisible)
            .animation(.easeOut(duration: 0.25),
                       value: controlsVisible)
            .environment(\.layoutDirection,
                         store.settings.language.layoutDirection)
            .onChange(of: playerFocus.wrappedValue) { control in
                // Menu-open inference (item 1): focus leaving
                // a below-bar menu anchor (5/6/7) for nowhere
                // while chrome is visible means the Menu opened
                // and focus moved inside it — the exact state
                // the old keep-alive missed, letting auto-hide
                // tear the anchor down in a loop. Focus landing
                // anywhere again means the menu closed.
                let previous = previousFocusedControl
                previousFocusedControl = control
                if control == nil, controlsVisible,
                   let previous, [5, 7, 14].contains(previous) {
                    onMenuOpenChange(true)
                } else if control != nil {
                    onMenuOpenChange(false)
                }
                // Build 45, item 5 (bar-flash root): only
                // a USER focus arrival on a bar control
                // (0...9) while chrome is visible is
                // activity. Programmatic focus — skip
                // pill 10, hidden anchor 11, nil — is set
                // BY hideControls / the steal, and
                // counting it called showControls, which
                // resurrected the bar on a 4 s loop.
                if let control, control != 10, control != 11,
                   controlsVisible {
                    onInteraction()
                }
                if control != 0, scanLevel != 0 {
                    stopScan()
                    scheduleScrubAutoCommit()
                }
            }
            .onChange(of: controlsVisible) { visible in
                if visible {
                    // Build 43, item 6: NO forced timeline
                    // landing. The host restores the
                    // viewer's saved bar position (or keeps
                    // the skip pill); this view only
                    // republishes fresh stats on open.
                    if statsVisible { publishStats() }
                } else {
                    onMenuOpenChange(false)
                    previousFocusedControl = nil
                    // Focus was already relocated by the
                    // host (skip pill / hidden anchor)
                    // before the fade; never nil it here —
                    // that dropped focus with nowhere to
                    // land. A scrub still open when chrome
                    // hides (Menu) is discarded.
                    cancelScrub()
                }
            }
            .onChange(of: statsVisible) { visible in
                // Fresh value immediately on open (item 8).
                if visible, controlsVisible { publishStats() }
            }
            .onAppear {
                // Initial landing only: if focus is
                // nowhere (fresh presentation), land on
                // the timeline; a skip pill appearing
                // under the steal rules may still take it,
                // and any saved position the host holds
                // is never overwritten here (item 6).
                if controlsVisible,
                   playerFocus.wrappedValue == nil {
                    // Build 57: last-used button slot
                    // directly, never timeline/left-play.
                    let last = lastTransportFocus()
                    playerFocus.wrappedValue =
                        [12, 4, 13, 8, 5, 7, 14]
                            .contains(last) ? last : 8
                }
                if cachedStreamInfo == nil {
                    cachedStreamInfo = StreamParser.parse(
                        request.stream)
                }
                attachThumbnailProvider()
                if engine == nil {
                    // Engine failed to initialise: fall back
                    // instead of hanging on a black screen.
                    loadError = "engine unavailable"
                    reportFailureOnce()
                }
            }
            .task { await loadWatchdog() }
            // Build 44, item 8: the 2 s keep-alive loop that
            // re-pinged the host while focus rested on a
            // below-bar icon is DELETED. Resting focus is
            // not activity: the bar auto-hides on the host
            // timer and any press brings it back. An OPEN
            // menu still pins the chrome via the host's
            // menuOpen guard (anti-flicker), and that state
            // now zeroes on Back / expiry instead of
            // sticking.
        }
    }

    // MARK: Loading

    private func load(_ engine: AetherEngine) async {
        // A predecessor presentation poisoned the shared engine
        // and its teardown never recreated it (e.g. it was no
        // longer the owner): replace the instance and remount
        // against the fresh one instead of loading into the
        // wedged session — that inheritance is what made every
        // later playback fail after one bad audio switch.
        if RemuxEngineHost.shared.isPoisoned {
            loadStartOverride = loadStartOverride ?? startPosition
            RemuxEngineHost.shared.recreateEngine()
            loadCompleted = false
            hasFirstFrame = false
            loadError = nil
            didReportFailure = false
            referenceTrackID = nil
            referenceCuesByOnset = [:]
            onEmbeddedReferenceCues([])
            engineSurfaceGeneration += 1
            return
        }
        loadStartedAt = Date()
        lastAdvanceAt = Date()
        do {
            let start = wamdaClamped(
                loadStartOverride ?? startPosition, 0, 12 * 3600)
            try await engine.load(
                url: url,
                startPosition: start > 1 ? start : 0,
                options: makeLoadOptions())
            guard !Task.isCancelled,
                  RemuxEngineHost.shared.isOwner(engineOwnerID)
            else { return }
            // Seed from the engine now that publishers are ours.
            duration = wamdaFinite(engine.duration)
            currentTime = wamdaFinite(engine.clock.currentTime)
            hasFirstFrame = engine.hasFirstFrameReadyForDisplay
            state = engine.state
            audioTracks = engine.audioTracks
            subtitleTracks = engine.subtitleTracks
            activeAudioID = engine.activeAudioTrackIndex
            activeSubtitleID = engine.activeSubtitleTrackIndex
            loadCompleted = true
            armEmbeddedReference(
                engine, tracks: engine.subtitleTracks,
                force: true)
            loadStartOverride = nil
            isRecoveringAudioSwitch = false
            if resumePausedAfterRecovery {
                resumePausedAfterRecovery = false
                engine.pause()
            }
            applyTrackPreferences(engine)
            reassertDesiredSubtitle(engine)
            reportSubtitleTracks()
            // A skip seek queued during this (recovery)
            // load lands now — unless the preference
            // pass just started an audio-switch reload,
            // in which case finishAudioSwitch lands it.
            applyPendingHostSeek()
            // Offset changed while this load was in flight
            // (debounced apply deferred): apply it now that
            // the session is settled.
            if lastAppliedAudioDelayMs
                != min(max(audioOffsetMs, -5000), 5000) {
                scheduleAudioDelay(engine,
                                   valueMs: audioOffsetMs)
            }
            let rate = wamdaClamped(speed, 0.5, 2, fallback: 1)
            if rate != 1.0 {
                engine.setRate(Float(rate))
            }
            publishStats()
        } catch is CancellationError {
            // A newer load/stop superseded this one — not a failure.
        } catch {
            // A failed load leaves the shared instance suspect
            // (half-open session, remembered verdicts); the next
            // presentation must start from a fresh engine.
            RemuxEngineHost.shared.markPoisoned()
            isRecoveringAudioSwitch = false
            loadError = "\(error)"
            reportFailureOnce()
        }
    }

    private func reportFailureOnce() {
        guard !didReportFailure else { return }
        didReportFailure = true
        onFailure()
    }

    // MARK: Mid-playback audio switch

    /// Single entry point for every audio-track change after
    /// load (menu pick and codec preference alike).
    /// selectAudioTrack reloads the session internally; doing
    /// it bare — no in-flight tracking, no deadline, no error
    /// interception — meant a reload that wedged or errored
    /// left the ONE shared engine instance in that state, and
    /// every later load (any link, either presentation) failed
    /// until the app was restarted. Here the switch is
    /// serialized, watched to a deadline, and a failure
    /// recovers in place on a fresh engine (failAudioSwitch).
    private func requestAudioSwitch(
        _ engine: AetherEngine, trackID: Int
    ) {
        guard loadCompleted, !didStopEngine,
              !isRecoveringAudioSwitch else { return }
        if audioSwitchTargetID != nil {
            // Serialize: queue the latest pick; it is applied
            // once the in-flight reload settles. Firing a
            // second select into a running reload is exactly
            // how the session wedges.
            pendingAudioTrackID = trackID
            return
        }
        guard trackID != engine.activeAudioTrackIndex,
              audioTracks.contains(where: { $0.id == trackID })
        else { return }
        audioSwitchTargetID = trackID
        audioSwitchPreviousID = engine.activeAudioTrackIndex
        audioSwitchStartedAt = Date()
        audioSwitchPosition = currentTime
        audioSwitchWasPaused = String(describing: engine.state)
            .contains("paused")
        // The reload freezes the playhead legitimately; the
        // stall watchdog must not read that as a hang (it is
        // also explicitly exempt while a switch is in flight).
        lastAdvanceAt = Date()
        engine.selectAudioTrack(index: trackID)
        audioSwitchTask?.cancel()
        audioSwitchTask = Task { @MainActor in
            // Poll for settlement: the active-track publisher
            // can update optimistically before the reload has
            // actually landed, so success requires the target
            // active AND a settled transport state after a
            // minimum settle window.
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 500_000_000)
                guard !Task.isCancelled,
                      audioSwitchTargetID == trackID,
                      !didStopEngine else { return }
                let elapsed = Date().timeIntervalSince(
                    audioSwitchStartedAt ?? Date())
                if case .error = engine.state {
                    failAudioSwitch()
                    return
                }
                let settled = engine.state == .playing
                    || String(describing: engine.state)
                        .contains("paused")
                if elapsed >= 1, settled,
                   engine.activeAudioTrackIndex == trackID {
                    finishAudioSwitch(engine)
                    return
                }
                if elapsed >= 3, settled,
                   engine.activeAudioTrackIndex
                       == audioSwitchPreviousID {
                    // Engine rejected the switch and kept the
                    // old track playing: valid state, no
                    // recovery needed.
                    finishAudioSwitch(engine)
                    return
                }
                if elapsed > 45 {
                    // Reload never settled: treat as wedged
                    // rather than spinning on a dead session.
                    failAudioSwitch()
                    return
                }
            }
        }
    }

    private func finishAudioSwitch(_ engine: AetherEngine) {
        audioSwitchTask?.cancel()
        audioSwitchTask = nil
        audioSwitchTargetID = nil
        audioSwitchPreviousID = nil
        audioSwitchStartedAt = nil
        audioSwitchWasPaused = false
        reassertDesiredSubtitle(engine)
        armEmbeddedReference(
            engine, tracks: engine.subtitleTracks,
            force: true)
        // Re-arm both watchdog deadlines from the settled
        // switch: the reload may have reset the first-frame
        // latch, and the original load start is long past.
        loadStartedAt = Date()
        lastAdvanceAt = Date()
        lastAdvanceTime = currentTime
        if let pending = pendingAudioTrackID {
            pendingAudioTrackID = nil
            if pending != engine.activeAudioTrackIndex {
                requestAudioSwitch(engine, trackID: pending)
            }
        }
        // A skip seek queued behind this reload lands
        // now (build 46, chunk A); if a queued audio
        // pick just started another switch, the guard
        // inside keeps it queued for that settle.
        applyPendingHostSeek()
    }

    /// Land a host (skip) seek that arrived while an
    /// audio-switch reload / recovery load owned the
    /// engine. No-op until the engine can take it;
    /// the queue survives past the host verification
    /// window, so a long reload cannot lose the press.
    private func applyPendingHostSeek() {
        guard let target = pendingHostSeekTarget,
              loadCompleted, audioSwitchTargetID == nil,
              !isRecoveringAudioSwitch, !didStopEngine,
              let engine else { return }
        pendingHostSeekTarget = nil
        let upper = duration > 1
            ? duration - 1 : max(target, 0)
        let clamped = wamdaClamped(target, 0, upper)
        seekTask?.cancel()
        seekTask = Task {
            await engine.seek(to: clamped)
        }
    }

    /// A switch reload errored or never settled. Recover in
    /// place exactly once: stop and replace the shared engine
    /// instance (clearing its wedged session, remembered
    /// per-URL verdicts, audio bridge and display-criteria
    /// state), then reload the same link at the current
    /// position on the fresh instance. The load-time language
    /// pick chooses the audio; the codec preference is
    /// suppressed once so it cannot immediately re-select the
    /// track whose switch just failed. A second failure gives
    /// up to the native fallback and still leaves a recreated
    /// engine behind, so later playbacks are never poisoned.
    private func failAudioSwitch() {
        guard !didStopEngine else { return }
        audioSwitchTask?.cancel()
        audioSwitchTask = nil
        audioSwitchTargetID = nil
        audioSwitchPreviousID = nil
        audioSwitchStartedAt = nil
        pendingAudioTrackID = nil
        guard audioRecoveryCount < 1,
              !isRecoveringAudioSwitch else {
            RemuxEngineHost.shared.markPoisoned()
            loadError = "audio switch failed"
            reportFailureOnce()
            return
        }
        audioRecoveryCount += 1
        isRecoveringAudioSwitch = true
        // Clock may have reset during the failed reload; never
        // resume materially behind where the switch began.
        let position = currentTime < audioSwitchPosition - 5
            ? audioSwitchPosition : currentTime
        let wasPaused = audioSwitchWasPaused
        audioSwitchWasPaused = false
        performEngineRecovery(
            position: position, wasPaused: wasPaused,
            suppressAudioPreference: true)
    }

    // MARK: Audio delay (item 3)
    //
    // Pressing +50 used to call engine.setAudioDelay live on
    // every press and wedge the session until exit/re-enter.
    // Now: presses coalesce for 600 ms, only the final value
    // is applied, once, and only on a settled session (load
    // completed, no audio-switch reload in flight, value
    // actually changed). A watchdog then verifies the
    // playhead keeps advancing; a wedged session recovers in
    // place on a fresh engine (same machinery as the round-8
    // audio-switch recovery) instead of needing exit/re-enter.

    private func scheduleAudioDelay(_ engine: AetherEngine,
                                    valueMs: Int) {
        let clamped = min(max(valueMs, -5000), 5000)
        let generation = engineSurfaceGeneration
        audioDelayTask?.cancel()
        audioDelayTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, !didStopEngine else {
                return
            }
            // Defer while a switch reload / recovery owns the
            // session; re-check until it settles (bounded).
            for _ in 0..<40 {
                if loadCompleted, audioSwitchTargetID == nil,
                   !isRecoveringAudioSwitch {
                    break
                }
                try? await Task.sleep(
                    nanoseconds: 500_000_000)
                guard !Task.isCancelled, !didStopEngine
                else { return }
            }
            guard loadCompleted, audioSwitchTargetID == nil,
                  !isRecoveringAudioSwitch,
                  generation == engineSurfaceGeneration,
                  lastAppliedAudioDelayMs != clamped
            else { return }
            lastAppliedAudioDelayMs = clamped
            let wasPlaying = state == .playing
            let positionAtApply = currentTime
            engine.setAudioDelay(Double(clamped) / 1000)
            if wasPlaying {
                watchAudioDelayWedge(
                    positionAtApply: positionAtApply)
            }
        }
    }

    /// After a live delay change while playing, the playhead
    /// must keep moving. Frozen for ~6 s in a playing/loading
    /// state (not paused, not scrubbing, no switch reload)
    /// means setAudioDelay wedged the session: recover once
    /// in place at the current position.
    private func watchAudioDelayWedge(positionAtApply: Double) {
        audioDelayWatchdogTask?.cancel()
        audioDelayWatchdogTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, !didStopEngine,
                  loadCompleted, !isRecoveringAudioSwitch,
                  audioSwitchTargetID == nil,
                  scrubTarget == nil else { return }
            let stalled = state == .playing
                || state == .loading || state == .seeking
            guard stalled,
                  currentTime - positionAtApply < 0.5,
                  duration <= 0
                    || currentTime < duration - 10
            else { return }
            recoverFromAudioDelayWedge()
        }
    }

    private func recoverFromAudioDelayWedge() {
        guard !didStopEngine,
              audioDelayRecoveryCount < 1,
              !isRecoveringAudioSwitch else {
            // Second wedge: leave a fresh engine for the next
            // presentation and fall back like other failures.
            RemuxEngineHost.shared.markPoisoned()
            loadError = "audio delay wedge"
            reportFailureOnce()
            return
        }
        audioDelayRecoveryCount += 1
        isRecoveringAudioSwitch = true
        // The delay itself rides in the recovery load options
        // (makeLoadOptions reads audioOffsetMs), so the
        // viewer's offset survives the fresh engine; no live
        // setAudioDelay call is needed on the new session.
        lastAppliedAudioDelayMs = min(
            max(audioOffsetMs, -5000), 5000)
        performEngineRecovery(
            position: currentTime, wasPaused: false,
            suppressAudioPreference: false)
    }

    /// Shared in-place recovery: replace the shared engine
    /// instance and reload the same link at `position` on the
    /// fresh one (surface remount rebinds publishers and
    /// reruns the load task). Callers own their counters and
    /// set isRecoveringAudioSwitch before calling.
    private func performEngineRecovery(
        position: Double, wasPaused: Bool,
        suppressAudioPreference: Bool
    ) {
        let resumeAt = duration > 1
            ? min(max(position, 0), duration - 1)
            : max(position, 0)
        loadStartOverride = resumeAt
        resumePausedAfterRecovery = wasPaused
        suppressAudioPreferenceOnce = suppressAudioPreference
        RemuxEngineHost.shared.recreateEngine()
        guard RemuxEngineHost.shared.engine != nil else {
            isRecoveringAudioSwitch = false
            loadError = "engine unavailable"
            reportFailureOnce()
            return
        }
        // Per-load state resets for the fresh instance.
        loadCompleted = false
        hasFirstFrame = false
        loadError = nil
        didReportFailure = false
        state = .idle
        cues = []
        referenceTrackID = nil
        referenceCuesByOnset = [:]
        onEmbeddedReferenceCues([])
        audioTracks = []
        subtitleTracks = []
        activeAudioID = nil
        activeSubtitleID = nil
        loadStartedAt = Date()
        lastAdvanceAt = Date()
        lastAdvanceTime = -1
        engineSurfaceGeneration += 1
    }

    /// Hang watchdog: a remux load/stall that never errors
    /// used to spin forever with no fallback. Two deadlines:
    /// no first frame within 45 s of load start, or the
    /// playhead not advancing for 60 s while the engine
    /// claims to be playing/loading/seeking (paused, scrub
    /// preview and near-end are exempt). Either reports
    /// failure once, so the host falls back to the native
    /// player at the current resume position (or explains
    /// that both failed).
    private func loadWatchdog() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, !didReportFailure,
                  !didStopEngine, loadError == nil else { return }
            // An audio-switch reload (or its recovery reload)
            // legitimately freezes the playhead and may reset
            // the first-frame latch, while loadStartedAt is the
            // ORIGINAL load — without this exemption the 45 s
            // first-frame deadline fired mid-switch and killed
            // a healthy session. The switch has its own 45 s
            // settlement deadline (requestAudioSwitch).
            if audioSwitchTargetID != nil
                || isRecoveringAudioSwitch {
                lastAdvanceAt = Date()
                continue
            }
            if abs(currentTime - lastAdvanceTime) > 0.5 {
                lastAdvanceTime = currentTime
                lastAdvanceAt = Date()
            }
            if !hasFirstFrame {
                if Date().timeIntervalSince(loadStartedAt) > 45 {
                    loadError = "load timeout"
                    reportFailureOnce()
                    return
                }
                continue
            }
            let stalled = state == .playing
                || state == .loading || state == .seeking
            if !stalled || scrubTarget != nil {
                // Paused / scrub-preview time never counts
                // toward the stall deadline.
                lastAdvanceAt = Date()
                continue
            }
            if duration > 0,
               currentTime < duration - 10,
               Date().timeIntervalSince(lastAdvanceAt) > 60 {
                loadError = "playback stall timeout"
                reportFailureOnce()
                return
            }
        }
    }

    private func makeLoadOptions() -> LoadOptions {
        let settings = store.settings
        var options = LoadOptions()

        // Add-on proxy headers (Referer/User-Agent/Authorization…) are sent
        // with every demux/range/segment fetch.
        options.httpHeaders = request.stream.requestHeaders
        // Per-title audio offset (lip-sync), adjustable live via
        // engine.setAudioDelay.
        options.audioDelaySeconds = Double(min(max(audioOffsetMs, -5000), 5000)) / 1000
        lastAppliedAudioDelayMs = min(max(audioOffsetMs, -5000), 5000)

        // Deep forward buffer for 55–110+ Mbps remux spikes.
        // Caps: maximum preset (75 segments / 4 GB) can starve
        // tvOS storage/memory on long remuxes; bound both and
        // do not retain the session cache after stop. Computed
        // in locals first: the LoadOptions fields are optional,
        // so reading them back into min/max does not type-check.
        let bufferChoice = store.cinemaModeActive
            ? BufferSizeChoice.maximum
            : settings.bufferSize
        options.forwardBufferSegments = min(
            max(bufferChoice.forwardBufferSegments, 5), 45)
        options.sessionCacheByteBudget = min(
            max(Int(bufferChoice.sessionCacheByteBudget),
                64 * 1024 * 1024),
            2 * 1024 * 1024 * 1024)
        options.retainsSessionCacheAfterStop = false

        // Display: engine drives the Match Content switch (frame rate +
        // dynamic range) before the item loads — required for reliable
        // DV/HDR on current tvOS. LG C2 presents Dolby Vision, HDR10, HLG;
        // it has no HDR10+, so HDR10+ sources present their HDR10 base
        // layer (strip the dynamic metadata so nothing half-applies).
        options.matchContentEnabled = settings.matchContentEnabled
        options.panelPresentsDolbyVision = settings.panelPresentsDolbyVision
        options.hdr10PlusHandling = .strip
        // Profile 7 FEL: fold the enhancement layer into the 8.1 RPU
        // (DolbyVisionFelCurves trait) instead of the dual-layer composer.
        options.foldsDolbyVisionFEL = true

        // Languages: pick audio at load (a later switch costs a
        // reload). Audio gets NO English fallback — an English
        // dub must not beat the original track when the
        // preferred language is absent. Subtitles keep English
        // as second choice. "original" sets no preference.
        // Build 45, item 12: with original-audio preferred
        // and the original language known, it is the load
        // pick; applyAudioPreference then only corrects a
        // non-original landing. A manual choice already
        // made this episode (recovery reload) keeps the
        // current behaviour instead of re-forcing original.
        if !manualAudioChoice,
           settings.originalAudioPreferred,
           let original = request.originalLanguageCode?
               .trimmingCharacters(
                   in: .whitespacesAndNewlines)
               .lowercased(),
           !original.isEmpty, original != "original" {
            options.preferredAudioLanguages = [original]
        } else if settings.preferredAudioLanguage
                    != "original" {
            options.preferredAudioLanguages = [
                settings.preferredAudioLanguage]
        }
        // Embedded preference only, and only while no
        // host add-on file is selected. No English
        // fallback: an English embedded track must
        // never beat the viewer's Arabic add-on file.
        if !engineSubtitlesSuppressed,
           settings.preferredSubtitleLanguage != "original" {
            options.preferredSubtitleLanguages =
                [settings.preferredSubtitleLanguage]
        }
        // Build 63: add-on subtitle files are NOT
        // handed to the engine. The host downloads,
        // parses and draws the chosen file itself, so
        // selection/display never depends on engine
        // track activation.
        options.prepareNativeSubtitles = false

        // Audio for TV speakers: decode TrueHD/DTS internally (the C2
        // cannot), downmix to stereo. No height rendering.
        //
        // Build 50, item 4 (gentle dialogue): the engine's
        // dialogueGainDB is TWO different operations — on a
        // source WITH a front centre it raises that centre
        // channel in the remix matrix, but on a stereo
        // source it runs dialogue EXTRACTION
        // (dialoguenhance) and folds the result back over
        // both sides, which is what made voices sound
        // dubbed/strange. There is no separate knob to
        // disable the extraction half, so the gain is
        // passed ONLY when the stream explicitly states a
        // centre-bearing layout (5.1 / 7.1 in the
        // name/title/description, the same parse the
        // source card shows as «القنوات»). Stereo, mono
        // and unstated layouts get 0: untouched, never
        // extracted. The lift itself is gentler too
        // (was +3 dB on TV speakers, now +2).
        //
        // No lfeMixDB either: nil drops the LFE in the
        // stereo fold (the engine default). The old
        // lfeMixDB: -6 mixed sub-bass into TV speakers
        // that cannot reproduce it, muddying dialogue.
        // The settings toggle stays exactly as the user
        // left it — off stays off; this only changes what
        // ON does.
        let statedChannels = StreamParser.parse(
            request.stream).audioChannels
        let hasCentreChannel = statedChannels == "5.1"
            || statedChannels == "7.1"
        let dialogueBoostActive = settings.dialogueBoost
            && hasCentreChannel
        switch settings.audioOutput {
        case .tvSpeakers, .tvSpeakersNight:
            options.audioBridgeMode = .surroundCompat
            options.audioShaping = AudioShaping(
                maxChannels: 2,
                dialogueGainDB: dialogueBoostActive ? 2 : 0,
                compressor: settings.audioOutput == .tvSpeakersNight
                    ? AudioShaping.Compressor.night : nil,
                loudnessTargetLUFS: settings.loudnessNormalization ? -23 : nil)
        case .surround:
            options.audioBridgeMode = .surroundCompat
            options.audioShaping = AudioShaping(
                dialogueGainDB: dialogueBoostActive ? 2 : 0,
                loudnessTargetLUFS: settings.loudnessNormalization ? -23 : nil)
        case .losslessPCM:
            options.audioBridgeMode = .lossless
            // Lossless means unshaped: no dialogue gain or
            // loudness processing on this path.
            options.audioShaping = AudioShaping(
                dialogueGainDB: 0, loudnessTargetLUFS: nil)
        }
        return options
    }

    /// Arm the embedded timing reference on the
    /// engine's SECONDARY subtitle track. The host
    /// never draws secondary cues, so nothing appears
    /// on screen; timings accumulate as the fallback
    /// reference for add-on retiming. Any dialogue
    /// language qualifies (timing only); plain tracks
    /// beat SDH, which beats forced/signs.
    private func armEmbeddedReference(
        _ engine: AetherEngine, tracks: [TrackInfo],
        force: Bool = false) {
        // Force re-arms after a reload/audio switch,
        // which can silently drop the engine's
        // secondary selection while referenceTrackID
        // stayed set and blocked every later arm.
        guard force || referenceTrackID == nil,
              loadCompleted, !didStopEngine,
              !tracks.isEmpty else { return }
        func rank(_ track: TrackInfo) -> Int {
            let text = (track.name ?? "") + " "
                + (track.language ?? "")
            if AppSubtitles.isForced(text) {
                return 2
            }
            return AppSubtitles.isSDHOrForced(text)
                ? 1 : 0
        }
        let pick = tracks.enumerated().min {
            (rank($0.element), $0.offset)
                < (rank($1.element), $1.offset)
        }?.element
        guard let pick else { return }
        if referenceTrackID != pick.id {
            // Different track than the harvested one:
            // its cues are a different reference.
            referenceCuesByOnset = [:]
            onEmbeddedReferenceCues([])
        }
        referenceTrackID = pick.id
        engine.selectSecondarySubtitleTrack(index: pick.id)
    }

    private func reportSubtitleTracks() {
        let labels = subtitleTracks.map {
            trackLabel([$0], activeID: $0.id, fallback: "—")
        }
        let active = subtitleTracks
            .first { $0.id == activeSubtitleID }
            .map { trackLabel([$0], activeID: $0.id, fallback: "—") }
        onSubtitleTracks(labels, active)
    }

    /// Select the host-chosen embedded track by label.
    /// One-shot per selection nonce: track-list republishes must
    /// not undo a manual switch / subtitles-off in the bar.
    /// The host seeds subtitleSelectionName from the request
    /// before mount, so there is no request fallback here —
    /// that fallback used to undo "Automatic" clearing it.
    private func applySubtitleSelection(_ engine: AetherEngine) {
        guard !engineSubtitlesSuppressed,
              subtitleSelectionNonce != lastAppliedSubtitleNonce,
              let wanted = subtitleSelectionName else { return }
        if let track = engine.subtitleTracks.first(where: {
            ($0.name ?? "") == wanted
                || trackLabel([$0], activeID: $0.id, fallback: "")
                    == wanted
        }) {
            lastAppliedSubtitleNonce = subtitleSelectionNonce
            desiredSubtitleName = track.name
            desiredSubtitleLabel = trackLabel(
                [track], activeID: track.id, fallback: "")
            if track.id != engine.activeSubtitleTrackIndex {
                engine.selectSubtitleTrack(index: track.id)
            }
        }
        // Track not in the list yet: leave the nonce unapplied
        // so the next track-list publish retries.
    }

    /// Reassert the persistent desired track after an
    /// audio-switch reload / recovery load cleared it.
    /// Explicit off always wins; no desired = no-op.
    private func reassertDesiredSubtitle(
        _ engine: AetherEngine) {
        guard loadCompleted, !subtitlesExplicitlyOff,
              !engineSubtitlesSuppressed,
              !didStopEngine else { return }
        let wanted = subtitleSelectionName
            ?? desiredSubtitleName ?? desiredSubtitleLabel
        guard let wanted, !wanted.isEmpty else { return }
        if let track = engine.subtitleTracks.first(where: {
            ($0.name ?? "") == wanted
                || trackLabel([$0], activeID: $0.id,
                              fallback: "") == wanted
                || ($0.name ?? "") == desiredSubtitleName
                || trackLabel([$0], activeID: $0.id,
                              fallback: "")
                    == desiredSubtitleLabel
        }), track.id != engine.activeSubtitleTrackIndex {
            engine.selectSubtitleTrack(index: track.id)
        }
    }

    private func applyTrackPreferences(_ engine: AetherEngine) {
        // Force re-evaluation against THIS title's tracks,
        // whatever the shared engine published before load.
        lastAppliedSubtitleNonce = -1
        didApplySubtitleFormatPreference = false
        applySubtitleSelection(engine)
        if suppressAudioPreferenceOnce {
            // Recovery load after a failed switch: keep the
            // load-time language pick instead of re-selecting
            // the track that just wedged the session.
            suppressAudioPreferenceOnce = false
            didApplyAudioPreference = true
            didApplyOriginalAudio = true
        } else {
            // Re-apply on a fresh load unless the viewer
            // already chose audio manually this episode:
            // neither original nor codec preference may
            // fight that choice on a recovery reload.
            didApplyAudioPreference = manualAudioChoice
            didApplyOriginalAudio = manualAudioChoice
            applyAudioPreference(engine, tracks: engine.audioTracks)
        }
        applySubtitleFormatPreference(
            engine, tracks: engine.subtitleTracks)
    }

    /// Original-language track test (build 45,
    /// item 12): the language field decides when it is
    /// known; the track name is only a fallback for
    /// missing/und language metadata, so a name token
    /// can never override a stated language.
    private func isOriginalAudioTrack(
        _ track: TrackInfo, code: String) -> Bool {
        let language = (track.language ?? "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        if !language.isEmpty, language != "und",
           language != "unknown" {
            return wamdaLanguageMatches(
                track.language, preferred: code)
        }
        return wamdaLanguageMatches(
            track.name, preferred: code)
    }

    /// Original code when the setting is on and the
    /// code is known, regardless of manual choice:
    /// drives menu ordering (item 12).
    private var knownOriginalAudioCode: String? {
        guard store.settings.originalAudioPreferred,
              let raw = request.originalLanguageCode?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
                .lowercased(),
              !raw.isEmpty, raw != "original"
        else { return nil }
        return raw
    }

    /// Original code to AUTO-select: known code plus
    /// no manual audio choice this episode.
    private var originalAudioCode: String? {
        manualAudioChoice ? nil : knownOriginalAudioCode
    }

    /// Codec quality rank for choosing among
    /// original-language tracks (higher = better);
    /// unknown codecs rank last, ties keep list order.
    private func audioCodecRank(_ track: TrackInfo)
        -> Int {
        let text = ((track.codec ?? "") + " "
                    + (track.profile ?? "")).lowercased()
        if text.contains("truehd") || text.contains("mlp") {
            return 5
        }
        if text.contains("dts") || text.contains("dca") {
            return 4
        }
        if text.contains("eac3") || text.contains("e-ac-3")
            || text.contains("ec-3") {
            return 3
        }
        if text.contains("ac3") || text.contains("ac-3") {
            return 2
        }
        if text.contains("aac") || text.contains("opus")
            || text.contains("flac") {
            return 1
        }
        return 0
    }

    /// Audio preference at load (build 45, item 12 +
    /// codec preference): original dialogue language
    /// first when preferred and known — keep the
    /// engine's pick if it already landed on original,
    /// else switch once to the best-codec original
    /// track. Then preferred codec, within the
    /// effective language (original when it applies,
    /// else the preferred language): codec must never
    /// pull in a wrong-language track. Each step is
    /// one-shot per load, retried when the track list
    /// first arrives, and neither fights a manual
    /// audio-menu choice.
    private func applyAudioPreference(_ engine: AetherEngine,
                                      tracks: [TrackInfo]) {
        guard !tracks.isEmpty else { return }
        let settings = store.settings
        if !didApplyOriginalAudio {
            didApplyOriginalAudio = true
            if let code = originalAudioCode {
                let originals = tracks.filter {
                    isOriginalAudioTrack($0, code: code)
                }
                let activeIsOriginal = tracks.first {
                    $0.id == engine.activeAudioTrackIndex
                }.map {
                    isOriginalAudioTrack($0, code: code)
                } ?? false
                if !activeIsOriginal,
                   let pick = originals.max(by: {
                       audioCodecRank($0)
                           < audioCodecRank($1)
                   }) {
                    // One switch only: the codec step
                    // must not immediately re-switch.
                    didApplyAudioPreference = true
                    requestAudioSwitch(
                        engine, trackID: pick.id)
                    return
                }
                // Already original (keep engine pick) or
                // no original track exists: fall through
                // to the codec step within the original
                // language / current behaviour.
            }
        }
        guard !didApplyAudioPreference else { return }
        didApplyAudioPreference = true
        guard settings.preferredAudioCodec != .auto else { return }
        let wanted: [String]
        switch settings.preferredAudioCodec {
        case .trueHD: wanted = ["truehd", "true hd", "mlp"]
        case .dts: wanted = ["dts", "dca"]
        case .eac3: wanted = ["eac3", "e-ac-3", "ec-3"]
        case .auto: wanted = []
        }
        let codecMatches = tracks.filter { track in
            let codec = (track.codec ?? "").lowercased()
            let profile = (track.profile ?? "").lowercased()
            return wanted.contains {
                codec.contains($0) || profile.contains($0)
            }
        }
        // Codec preference stays inside the original
        // language while original-audio applies, so it
        // can never pull a dubbed track back in.
        let language = originalAudioCode
            ?? settings.preferredAudioLanguage
        let activeLanguage = tracks.first {
            $0.id == engine.activeAudioTrackIndex
        }?.language
        let pick = codecMatches.first {
                language != "original" && (
                    wamdaLanguageMatches($0.language,
                                         preferred: language)
                    || wamdaLanguageMatches($0.name,
                                            preferred: language))
            } ?? codecMatches.first {
                // Keep the engine's chosen language; codec
                // preference alone must not switch language.
                activeLanguage != nil
                    && $0.language == activeLanguage
            } ?? (language == "original"
                  ? codecMatches.first : nil)
        // No codec match in the preferred language: keep the
        // engine's language pick instead of switching language
        // for a codec.
        if let pick, pick.id != engine.activeAudioTrackIndex {
            requestAudioSwitch(engine, trackID: pick.id)
        }
    }

    /// Preferred subtitle format, within the preferred
    /// language, and never overriding an explicitly chosen
    /// subtitle file/track. One-shot per load.
    private func applySubtitleFormatPreference(
        _ engine: AetherEngine, tracks: [TrackInfo]
    ) {
        guard !didApplySubtitleFormatPreference,
              !tracks.isEmpty else { return }
        didApplySubtitleFormatPreference = true
        let settings = store.settings
        guard !engineSubtitlesSuppressed,
              settings.subtitleFormat != .auto,
              subtitleSelectionName == nil else { return }
        let wanted: [String]
        switch settings.subtitleFormat {
        case .pgs: wanted = ["pgs", "hdmv"]
        case .ass: wanted = ["ass", "ssa"]
        case .text: wanted = ["subrip", "srt", "webvtt", "vtt", "mov_text"]
        case .auto: wanted = []
        }
        let language = settings.preferredSubtitleLanguage
        let candidates = tracks.filter { track in
            let codec = (track.codec ?? "").lowercased()
            return wanted.contains { codec.contains($0) }
        }
        let pick = candidates.first {
                language != "original" && (
                    wamdaLanguageMatches($0.language,
                                         preferred: language)
                    || wamdaLanguageMatches($0.name,
                                            preferred: language))
            } ?? (language == "original"
                  ? candidates.first : nil)
        if let pick, pick.id != engine.activeSubtitleTrackIndex {
            engine.selectSubtitleTrack(index: pick.id)
        }
    }

    // MARK: Overlays

    private var topBar: some View {
        HStack(spacing: 24) {
            // Title lives above the time bar only (was
            // duplicated here and in the transport bar).
            Spacer()
            Button {
                // Host fades to black, THEN stops the engine
                // and dismisses. Stopping here first cut the
                // surface to black and hung on it.
                onClose()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 44))
                    .padding(6)
            }
            // Build 45, item 11: close X focuses at 1.38.
            .buttonStyle(PlayerFocusButtonStyle(cornerRadius: 26, scale: 1.38))
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.8),
                    radius: 6, y: 1)
            .focused(playerFocus, equals: 9)
        }
    }

    /// Pre-first-frame: dimmed backdrop + large clearlogo
    /// (item 5). Mid-playback buffering/seeking keeps the
    /// lone spinner over the picture — no artwork takeover.
    @ViewBuilder
    private var loadingOverlay: some View {
        if !hasFirstFrame {
            PlayerLoadingArtworkView(request: request,
                                     logoImage: logoImage)
        } else {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.8)
                .shadow(color: .black.opacity(0.6), radius: 12)
                .allowsHitTesting(false)
        }
    }

    private var isPausedState: Bool {
        String(describing: state).contains("paused")
    }

    /// Host-drawn subtitles: text cues styled per settings, PGS bitmap
    /// cues drawn as images. Cues are stamped in source PTS, so they are
    /// filtered against clock.sourceTime.
    /// Identity of the cue set active at a source time, for
    /// throttling sourceTime writes (item 9).
    /// Cue-lookup time for EMBEDDED cues: source PTS
    /// as stamped. Embedded tracks are balanced at
    /// the source; the add-on retime offset/drift
    /// belongs to the host overlay only and must
    /// never shift embedded cues.
    private func effectiveSubtitleTime(
        _ source: Double) -> Double {
        wamdaFinite(source)
    }

    /// Cue identity: id + timing + text, so a same-timing
    /// text change (track switch / corrected file) is
    /// never mistaken for the old cue set.
    private static func cueSetSignature(
        _ cues: [SubtitleCue]) -> String {
        cues.map {
            "\($0.id)|\($0.startTime)-\($0.endTime)|\($0.text ?? "")"
        }.joined(separator: ",")
    }

    private func cueSignature(at time: Double) -> String {
        let effective = effectiveSubtitleTime(time)
        let active = cues.filter {
            $0.startTime.isFinite && $0.endTime.isFinite
                && $0.endTime > $0.startTime
                && $0.startTime <= effective
                && effective <= $0.endTime
        }
        return Self.cueSetSignature(active)
    }

    @ViewBuilder
    private var subtitleOverlay: some View {
        // Embedded cues only; suppressed entirely
        // while a host add-on file is selected.
        let effectiveTime = effectiveSubtitleTime(sourceTime)
        let visibleCues = engineSubtitlesSuppressed
            ? [] : cues
        let active = Array(visibleCues.filter {
            $0.startTime.isFinite && $0.endTime.isFinite
                && $0.endTime > $0.startTime
                && $0.startTime <= effectiveTime
                && effectiveTime <= $0.endTime
        }.prefix(2))
        if !active.isEmpty {
            VStack {
                if store.settings.subtitlePosition != .center { Spacer() }
                ForEach(active, id: \.id) { cue in
                    cueView(cue)
                }
                if store.settings.subtitlePosition == .lowerThird {
                    Spacer().frame(height: controlsVisible
                        ? PlayerChromeLayout.skipBottomPaddingVisible + 80
                        : 150)
                } else if store.settings.subtitlePosition == .center {
                    Spacer()
                } else {
                    // Bottom is BELOW lower-third in both states.
                    Spacer().frame(height: controlsVisible
                        ? PlayerChromeLayout.skipBottomPaddingVisible
                        : 64)
                }
            }
            .padding(.horizontal, 90)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func cueView(_ cue: SubtitleCue) -> some View {
        // Audit fix: host-drawn subtitles honour the chosen
        // subtitle font and the 30–200% text size, on top of the
        // dedicated subtitle-size step (clamped to stay readable).
        let subtitleScale = min(max(
            store.settings.subtitleScale
                * store.settings.textScale, 0.3), 2.5)
        switch cue.body {
        case .image(let image):
            // PGS bitmap: no font to apply, size still follows.
            Image(decorative: image.cgImage, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 1500,
                       maxHeight: min(max(220 * subtitleScale, 120), 300))
        case .text, .richText:
            if let text = cue.text, !text.isEmpty {
                Text(text)
                    .font(store.settings.subtitleFontChoice.font(
                        size: min(max(40 * subtitleScale, 24), 88),
                        weight: .semibold))
                    .foregroundColor(
                        Color(hex: store.settings.subtitleColorHex) ?? .white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(store.settings.subtitleBackground
                                ? Color.black.opacity(0.65) : Color.clear)
                    .cornerRadius(12)
            }
        }
    }

    /// Time bar: ALWAYS left-to-right, in both languages —
    /// start at the left, fill grows rightwards, current time
    /// at the left, remaining at the right. Focusable: with the
    /// bar focused, left/right scrub (accelerating, with the
    /// preview bubble), Select commits, Up goes to the skip
    /// pill when showing else close (explicit reachability),
    /// Down returns to the LAST transport button focused
    /// (item 1) — there is no play button to land on.
    private var progressBar: some View {
        let fraction: CGFloat = duration > 0
            && displayTime.isFinite
            ? CGFloat(min(max(displayTime / duration, 0), 1)) : 0
        let bufferedFraction: CGFloat = duration > 0
            && bufferedPosition.isFinite
            ? CGFloat(min(max(bufferedPosition / duration, 0), 1)) : 0
        let scrubbing = scrubTarget != nil
        let focused = playerFocus.wrappedValue == 0
        let trackHeight: CGFloat = focused || scrubbing ? 10 : 6
        let knobSize: CGFloat = focused || scrubbing ? 22 : 15
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.25))
                    .frame(height: trackHeight)
                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: geometry.size.width
                           * bufferedFraction, height: trackHeight)
                Rectangle()
                    .fill(Color(red: 0.9, green: 0.04, blue: 0.08))
                    .frame(width: geometry.size.width * fraction,
                           height: trackHeight)
                Circle()
                    .fill(Color(red: 0.9, green: 0.04, blue: 0.08))
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: .black.opacity(0.45), radius: 5)
                    .offset(x: geometry.size.width * fraction
                            - knobSize / 2)
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if scrubbing {
                    scrubPreviewBubble
                        .offset(
                            x: min(max(geometry.size.width * fraction
                                       - 150, -100),
                                   max(geometry.size.width - 200,
                                       -100)),
                            y: -188)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: scrubbing)
        }
        .frame(height: 26)
        .environment(\.layoutDirection, .leftToRight)
        .focusable(true)
        .focused(playerFocus, equals: 0)
        .onMoveCommand { direction in
            switch direction {
            case .left:
                // Press path owns tap/hold (build 52).
                // Repeated move commands during a hold
                // used to fire extra ±10 taps on top of
                // the scan — minutes of jump from one
                // press. Only a bare swipe (no press
                // active, debounced) is a 10 s tap.
                if arrowPressDirection == 0,
                   Date().timeIntervalSince(
                       lastSwipeSeekAt) > 0.6 {
                    lastSwipeSeekAt = Date()
                    tapSeek(-10)
                }
            case .right:
                if arrowPressDirection == 0,
                   Date().timeIntervalSince(
                       lastSwipeSeekAt) > 0.6 {
                    lastSwipeSeekAt = Date()
                    tapSeek(10)
                }
            case .up:
                playerFocus.wrappedValue =
                    skipPillVisible ? 10 : 9
            case .down:
                // Down lands on the LAST transport
                // button used (build 52); before any
                // use that is the rightmost (episodes),
                // so traversal goes right then left —
                // never a direct drop to bottom-left.
                let lastButton = lastTransportFocus()
                if lastButton == 4,
                   onNextEpisode == nil {
                    // Next disabled: nearest slot, not
                    // an extreme end (build 55).
                    playerFocus.wrappedValue = 13
                } else if [12, 4, 13, 8, 5, 7, 14]
                    .contains(lastButton) {
                    playerFocus.wrappedValue = lastButton
                } else {
                    playerFocus.wrappedValue = 8
                }
            @unknown default:
                break
            }
        }
        .onTapGesture { commitScrub() }
        .accessibilityLabel(store.tr(
            "شريط الوقت — يمين ويسار للتنقل",
            "Time bar — left and right to scrub"))
    }

    /// Seek preview bubble floating over the scrub
    /// position (build 43, item 14): session-cache still
    /// first, extractor fallback, and ANY failure is a
    /// time-only bubble — never a placeholder box, never
    /// a broken scrub. The frame shows only while it
    /// actually depicts (near) the labelled target; a
    /// stale frame from an earlier position is a wrong
    /// preview. 10 s window: keyframe spacing on direct
    /// links routinely puts the nearest frame 5-10 s
    /// from the target.
    private var scrubPreviewBubble: some View {
        let target = scrubTarget ?? currentTime
        let frameMatchesTarget = thumbnailProvider.imageTime
            .map { abs($0 - target) <= 10 } ?? false
        let label = "\(Self.formatTime(target))  "
            + "\(Self.deltaText(target - scrubStartTime))"
            + (scanLevel == 0 ? "" : "  x\(abs(scanLevel))")
        if frameMatchesTarget,
           let image = thumbnailProvider.image {
            return AnyView(ZStack(alignment: .bottom) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 300, height: 169)
                    .clipped()
                Text(label)
                    .font(.system(size: 22, weight: .semibold,
                                  design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.72))
                    .clipShape(Capsule())
                    .padding(.bottom, 10)
            }
            .frame(width: 300, height: 169)
            .clipShape(RoundedRectangle(cornerRadius: 18,
                                        style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18,
                                      style: .continuous)
                .stroke(Color.white.opacity(0.35),
                        lineWidth: 1))
            .shadow(color: .black.opacity(0.5),
                    radius: 10, y: 5)
            .allowsHitTesting(false))
        }
        return AnyView(
            Text(label)
                .font(.system(size: 24, weight: .semibold,
                              design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Color.black.opacity(0.78))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(
                    Color.white.opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.5),
                        radius: 8, y: 4)
                .allowsHitTesting(false))
    }

    private static func deltaText(_ delta: Double) -> String {
        let delta = wamdaFinite(delta)
        let sign = delta < 0 ? "-" : "+"
        let total = Int(min(abs(delta).rounded(), 12 * 3600))
        if total >= 3600 {
            return String(format: "%@%d:%02d:%02d", sign,
                          total / 3600, (total % 3600) / 60,
                          total % 60)
        }
        return String(format: "%@%d:%02d", sign,
                      total / 60, total % 60)
    }

    /// Control bar (build 44, item 8): NO background, NO
    /// border, NO bar shadow — title / time / icons sit
    /// directly over the picture with text shadow only
    /// (the build-43 solid capsule was rejected). LTR
    /// time bar on top, compact transport under it, no
    /// play/pause button (item 11: remote press resumes).
    /// Audio / subtitles / source live in the row below
    /// the bar (belowBarRow), skip directly above it.
    /// Layout geometry is unchanged, so the skip pill's
    /// host padding still lands directly above the bar.
    private var transportBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Title above the time bar, episode line under it.
            // Build 45, item 4: ALWAYS the clearlogo —
            // paused large, playing smaller-but-logo —
            // with title text only inside the logo view
            // when no logo is loaded. Same view identity
            // in both states plus a reserved height, so
            // pause/play and a late logo load never swap
            // text<->logo or jump the bar's contents; the
            // fixed bar frame height below animates with
            // isPausedState as before.
            PlayerClearLogoView(
                image: logoImage,
                title: request.title,
                maxWidth: isPausedState ? 780 : 520,
                maxHeight: isPausedState ? 128 : 56,
                titleFontSize: isPausedState ? 58 : 44)
                .frame(height: isPausedState ? 128 : 56,
                       alignment: .bottomLeading)
            if !request.subtitleLine.isEmpty {
                Text(request.subtitleLine)
                    .font(.readex(size: 24, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.8), radius: 6, y: 1)
            }
            HStack(spacing: 16) {
                progressBar
                Text(Self.formatTime(displayTime) + " / "
                        + Self.formatTime(duration))
                    .font(.system(size: 20, design: .monospaced))
                    .shadow(color: .black.opacity(0.8),
                            radius: 5, y: 1)
                    .frame(minWidth: 92, alignment: .trailing)
                    .accessibilityLabel(store.tr(
                        "الوقت", "Time"))
            }
            .foregroundColor(.white)

            belowBarMenus
                .frame(maxWidth: .infinity,
                       alignment: .leading)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 14)
        // Pause overlay grows the bar for the large clearlogo;
        // skip-pill padding in the host compensates via
        // isPaused (see skipSegmentOverlay).
        .frame(height: isPausedState
               ? PlayerChromeLayout.barHeight + 92
               : PlayerChromeLayout.barHeight)
        // Build 44, item 8: no background / border / bar
        // shadow at all (episode player only; the fast
        // engine's AVKit chrome is untouched). Legibility
        // over the picture is text/icon shadow only.
        .animation(.easeOut(duration: 0.25),
                   value: isPausedState)
        .opacity(store.cinemaModeActive ? 0.85 : 1)
        .environment(\.layoutDirection, .leftToRight)
    }

    private static func clockText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// Menu row data, pre-labelled; the row itself is
    /// Equatable-isolated from clock redraws (item 1).
    /// Source labels come from the cached parse (item 9).
    /// Switching source needs the stream list (the player is
    /// handed one stream), so that menu states it plainly.
    private var belowBarMenus: some View {
        let info = cachedStreamInfo
            ?? StreamParser.parse(request.stream)
        let quality = [info.qualityLabel,
                       info.hdr.isHDR ? info.hdr.label : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let audioFallback = store.tr("الصوت", "Audio")
        let subtitleFallback = store.tr("الترجمة", "Subtitles")
        // Build 45, item 12: original-language audio
        // tracks first in the menu (stable within each
        // group) while original-audio is preferred and
        // known; otherwise the engine's order stands.
        // Ordering only — selection rules are in
        // applyAudioPreference, and a manual pick below
        // is never fought.
        let orderedAudioTracks: [TrackInfo]
        if let code = knownOriginalAudioCode {
            orderedAudioTracks =
                audioTracks.filter {
                    isOriginalAudioTrack($0, code: code)
                }
                + audioTracks.filter {
                    !isOriginalAudioTrack($0, code: code)
                }
        } else {
            orderedAudioTracks = audioTracks
        }
        return BelowBarMenuRow(
            audioItems: orderedAudioTracks.map { track in
                MenuTrackItem(
                    id: track.id,
                    label: trackLabel([track],
                                      activeID: track.id,
                                      fallback: audioFallback))
            },
            subtitleItems: {
                // Embedded (built-in) tracks first, then
                // add-on files, stable within each group.
                // External add-on tracks are the ones whose
                // name matches a requested subtitle file.
                let externalNames = Set(
                    request.subtitles.map(\.trackName))
                let items = subtitleTracks.map { track in
                    MenuTrackItem(
                        id: track.id,
                        label: trackLabel(
                            [track], activeID: track.id,
                            fallback: subtitleFallback),
                        isEmbedded: !externalNames.contains(
                            track.name ?? ""))
                }
                return items.filter(\.isEmbedded)
                    + items.filter { !$0.isEmbedded }
            }(),
            activeAudioID: activeAudioID,
            activeSubtitleID: activeSubtitleID,
            audioPillLabel: shortTrackLabel(
                audioTracks, activeID: activeAudioID,
                fallback: audioFallback),
            subtitlePillLabel: activeSubtitleID == nil
                ? store.tr("الترجمة: إيقاف", "Subtitles: Off")
                : shortTrackLabel(
                    subtitleTracks, activeID: activeSubtitleID,
                    fallback: subtitleFallback),
            sourceName: request.stream.displayName,
            sourceDetail: [quality, info.codecLabel,
                           info.audioLabel]
                .filter { !$0.isEmpty }
                .joined(separator: " • "),
            sourcePillLabel: quality.isEmpty
                ? store.tr("المصدر", "Source")
                : store.tr("المصدر • \(quality)",
                           "Source • \(quality)"),
            audioEmptyLabel: store.tr("لا مسارات صوت",
                                      "No audio tracks"),
            sourceNoteLabel: store.tr(
                "المصدر الحالي — التبديل لمصدر آخر من قائمة الروابط",
                "Current source — switch from the stream list"),
            subtitleFileLabel: store.tr(
                "ملف الترجمة وموازنتها",
                "Subtitle file and balance"),
            isPaused: isPausedState,
            nextEnabled: onNextEpisode != nil,
            previousEnabled: onPreviousEpisode != nil,
            pauseLabel: isPausedState
                ? store.tr("تشغيل", "Play")
                : store.tr("إيقاف مؤقت", "Pause"),
            nextLabel: store.tr("الحلقة التالية",
                                 "Next Episode"),
            restartLabel: store.tr("تشغيل من البداية",
                                    "Play from Start"),
            subtitleLabel: store.tr("الترجمة",
                                     "Subtitles"),
            audioLabel: store.tr("الصوت", "Audio"),
            sourcesLabel: store.tr("المصادر", "Sources"),
            episodesLabel: store.tr("الحلقات",
                                     "Episodes"),
            previousLabel: store.tr("الحلقة السابقة",
                                     "Previous Episode"),
            focusedControl: playerFocus,
            onTogglePlay: { togglePlayback() },
            onNextEpisode: { onNextEpisode?() },
            onRestart: { restartPlayback() },
            onPreviousEpisode: { onPreviousEpisode?() },
            onSelectAudio: { trackID in
                // Manual choice persists for the episode
                // (item 12): auto original/codec picks
                // never fight it, recovery included.
                manualAudioChoice = true
                didApplyOriginalAudio = true
                onMenuOpenChange(false)
                onInteraction()
                if let engine {
                    requestAudioSwitch(engine, trackID: trackID)
                }
            },
            onSubtitlePickerTap: {
                onInteraction()
                onSubtitlePickerTap()
            },
            onSubtitleFileTap: {
                onInteraction()
                onSubtitleFileTap()
            },
            onEpisodesTap: {
                onInteraction()
                onEpisodesTap()
            },
            onSourcesTap: {
                onInteraction()
                onSourcesTap()
            }
        )
        .equatable()
    }

    /// Compact pill label: language + codec when known.
    private func shortTrackLabel(_ tracks: [TrackInfo],
                                 activeID: Int?,
                                 fallback: String) -> String {
        guard let activeID,
              let track = tracks.first(where: { $0.id == activeID })
        else { return fallback }
        let parts = [track.language, track.codec]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return fallback + " • " + parts.joined(separator: " ")
        }
        return trackLabel(tracks, activeID: activeID,
                          fallback: fallback)
    }

    /// Bar pause/play: one press, same landing rules
    /// as the remote play/pause press.
    private func togglePlayback() {
        onInteraction()
        if scanLevel != 0 { commitScrub(); return }
        if scrubTarget != nil { commitScrub() }
        if isPlaying { engine?.pause() }
        else { engine?.play() }
    }

    /// Bar restart: one press seeks to zero at once.
    private func restartPlayback() {
        onInteraction()
        onManualSeek()
        pendingHostSeekTarget = nil
        guard duration.isFinite, duration > 0 else { return }
        scrubStartTime = currentTime
        scrubTarget = 0
        commitScrub()
    }

    // MARK: Transport helpers

    /// One scrub press. Presses accumulate into a preview
    /// target instead of seeking the engine every time; the
    /// step accelerates with press cadence (rapid repeats
    /// ×2/×4/×8) and the bubble glides with an animation
    /// matched to that cadence, thumbnails coalescing to the
    /// latest target (see SeekThumbnailProvider). The real
    /// seek commits after ~0.85 s without a press, or on
    /// Select / play-pause.
    private func scrub(by baseStep: Double) {
        stopScan()
        onInteraction()
        // User seek: cancel host skip verification
        // and drop any queued skip seek (chunk A).
        onManualSeek()
        pendingHostSeekTarget = nil
        guard duration.isFinite, duration > 0,
              baseStep.isFinite, currentTime.isFinite
        else { return }
        let now = Date()
        let direction: Double = baseStep >= 0 ? 1 : -1
        let interval = now.timeIntervalSince(lastScrubPressAt)
        if scrubTarget != nil, direction == scrubDirection,
           interval < 0.85 {
            scrubRepeatCount += 1
        } else {
            scrubRepeatCount = 0
            if scrubTarget == nil { scrubStartTime = currentTime }
        }
        scrubDirection = direction
        lastScrubPressAt = now
        let multiplier: Double = scrubRepeatCount >= 7 ? 8
            : scrubRepeatCount >= 4 ? 4
            : scrubRepeatCount >= 2 ? 2 : 1
        let step = min(abs(baseStep) * multiplier, 240)
        let base = scrubTarget ?? currentTime
        let target = min(max(base + direction * step, 0),
                         max(duration - 1, 0))
        scrubGeneration += 1
        // Glide duration follows press cadence: fast presses,
        // fast glide; a lone press settles gently.
        withAnimation(.easeOut(
            duration: min(max(interval, 0.12), 0.32))) {
            scrubTarget = target
        }
        attachThumbnailProvider()
        thumbnailProvider.request(
            time: target,
            tolerance: 3,
            direction: direction, step: step)
        scrubCommitTask?.cancel()
        let generation = scrubGeneration
        scrubCommitTask = Task {
            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled,
                  generation == scrubGeneration else { return }
            commitScrub()
        }
    }

    /// Arrow tap = exactly ±10 s, committed at once
    /// (build 50, item 7). No acceleration multiplier.
    private func tapSeek(_ delta: Double) {
        stopScan()
        onInteraction()
        onManualSeek()
        pendingHostSeekTarget = nil
        guard duration.isFinite, duration > 0 else { return }
        // Exact playhead from the engine clock, not
        // the 1 s-throttled drawn clock (build 52).
        let exact = engine?.clock.currentTime
        let playhead = (exact?.isFinite == true)
            ? max(exact ?? currentTime, 0.0) : currentTime
        guard playhead.isFinite else { return }
        let adjustingPreview = scrubTarget != nil
            && scrubAutoCommitTask != nil
        if scrubTarget == nil {
            scrubStartTime = playhead
        }
        let base = scrubTarget ?? playhead
        scrubTarget = wamdaClamped(
            base + delta, 0.0, max(duration - 1.0, 0.0))
        attachThumbnailProvider()
        thumbnailProvider.request(
            time: scrubTarget ?? playhead,
            tolerance: 3,
            direction: delta >= 0 ? 1 : -1, step: 10)
        if adjustingPreview {
            // Tap nudges an open hold-preview by
            // exactly 10 s; OK (or the idle timer)
            // still commits it.
            scheduleScrubAutoCommit()
        } else {
            commitScrub()
        }
    }

    /// Hold-preview idle commit (build 52): the
    /// preview never advances after release; one
    /// light OK commits at once, otherwise it lands
    /// by itself after a short idle pause so it can
    /// never hang over playback.
    private func scheduleScrubAutoCommit() {
        scrubAutoCommitTask?.cancel()
        let generation = scrubGeneration
        scrubAutoCommitTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 2_500_000_000)
            guard !Task.isCancelled,
                  generation == scrubGeneration,
                  scrubTarget != nil else { return }
            commitScrub()
        }
    }

    /// Press began (build 50, items 7-8): Select lands
    /// a hold-scrub on the FIRST light press, at press
    /// began — never needing a harder/second press.
    /// Left/right on the timeline (or hidden chrome)
    /// start the hold timer; release before 0.35 s is
    /// a ±10 tap, holding starts the scan scrub which
    /// then runs until Select.
    private func handleArrowPressBegan(
        _ type: UIPress.PressType
    ) {
        let focus = playerFocus.wrappedValue
        if type == .select {
            // One light OK commits an open preview —
            // only from the timeline / hidden anchor,
            // so OK on a bar button never both commits
            // AND activates that button (build 52).
            if scrubTarget != nil,
               focus == 0 || focus == 11 {
                commitScrub()
            } else if scrubTarget == nil,
                      focus == 0 || focus == 11 {
                // Build 57: no scrub open — OK pauses/
                // resumes. Bar buttons (12/4/13/8/5/7/
                // 14), skip pill (10) and close (9)
                // keep their native OK action.
                onOKTogglePlay()
            }
            return
        }
        guard type == .leftArrow || type == .rightArrow,
              focus == 0 || focus == 11 else { return }
        let direction = type == .rightArrow ? 1 : -1
        // Repeated began events while held are the
        // same physical press (build 52): they must
        // not restart the hold timer or raise the
        // scan speed — that was the runaway.
        guard arrowPressDirection != direction else {
            return
        }
        arrowPressDirection = direction
        arrowPressSeekValid = true
        arrowPressBeganAt = Date()
        arrowHoldStarted = false
        arrowHoldTask?.cancel()
        arrowHoldTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 450_000_000)
            guard !Task.isCancelled,
                  arrowPressDirection == direction
            else { return }
            arrowHoldStarted = true
            onInteraction()
            pressScan(direction)
        }
    }

    private func handleArrowPressEnded(
        _ type: UIPress.PressType, duration: TimeInterval
    ) {
        guard type == .leftArrow || type == .rightArrow
        else { return }
        let direction = type == .rightArrow ? 1 : -1
        guard arrowPressDirection == direction else {
            return
        }
        arrowPressDirection = 0
        let seekValid = arrowPressSeekValid
        arrowPressSeekValid = false
        arrowHoldTask?.cancel()
        arrowHoldTask = nil
        if arrowHoldStarted {
            // Approved spec (build 52): the hold scan
            // keeps running at its level after release
            // until one light OK commits it. What made
            // it run away before was taps/repeats
            // feeding it, not the scan itself.
            arrowHoldStarted = false
            onInteraction()
            return
        }
        guard seekValid else { return }
        tapSeek(direction > 0 ? 10 : -10)
    }

    /// Hold scan (build 52): four progressive
    /// speed levels — x1 10 s/s, x2 30, x3 60,
    /// x4 120 — shown in the preview bubble.
    /// Holding raises the level over time; a
    /// further long press in the same direction
    /// while the preview is open raises it too.
    /// After release the scan continues at its
    /// level until one light OK commits (approved
    /// spec), bounded by the episode ends and a
    /// 60 s ceiling. A light tap is never a scan:
    /// it is exactly ±10 s, once.
    private func pressScan(_ direction: Int) {
        onInteraction()
        onManualSeek()
        pendingHostSeekTarget = nil
        guard duration.isFinite, duration > 0 else { return }
        scrubAutoCommitTask?.cancel()
        scrubAutoCommitTask = nil
        let startLevel: Int
        if scrubTarget != nil,
           scrubScanDirection == direction,
           scrubScanLevel > 0 {
            startLevel = min(scrubScanLevel + 1, 4)
        } else {
            startLevel = 1
        }
        scrubScanDirection = direction
        scrubScanLevel = startLevel
        scanLevel = direction * startLevel
        if scrubTarget == nil {
            let exact = engine?.clock.currentTime
            let playhead = (exact?.isFinite == true)
                ? max(exact ?? currentTime, 0.0)
                : currentTime
            scrubStartTime = playhead
            scrubTarget = playhead
        }
        scrubCommitTask?.cancel()
        scrubGeneration += 1
        let generation = scrubGeneration
        scanTask?.cancel()
        scanTask = Task { @MainActor in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 100_000_000)
                guard !Task.isCancelled,
                      generation == scrubGeneration,
                      scanLevel != 0,
                      !didStopEngine else { return }
                ticks += 1
                // Level rises only while physically
                // held; after release it freezes at
                // the level reached.
                if arrowPressDirection == direction {
                    let heldLevel = ticks <= 15 ? 1
                        : ticks <= 30 ? 2
                        : ticks <= 50 ? 3 : 4
                    let level = max(startLevel, heldLevel)
                    if level != scrubScanLevel {
                        scrubScanLevel = level
                        scanLevel = direction * level
                    }
                }
                let rates: [Double] = [0, 10, 30, 60, 120]
                let rate = rates[min(abs(scanLevel), 4)]
                let step = rate * 0.1
                    * Double(direction)
                let raw = (scrubTarget ?? currentTime) + step
                let target: Double = wamdaClamped(
                    raw, 0.0, max(duration - 1.0, 0.0))
                scrubTarget = target
                if ticks % 5 == 0 {
                    attachThumbnailProvider()
                    thumbnailProvider.request(
                        time: target, tolerance: 5.0,
                        direction: Double(direction),
                        step: abs(step) * 5.0)
                    onInteraction()
                }
                // Episode bound or 60 s ceiling:
                // land the preview, never run past.
                if target != raw || ticks >= 600 {
                    commitScrub()
                    return
                }
            }
        }
    }

    private func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        scanLevel = 0
    }

    /// Commit the preview target to the engine. The bubble
    /// stays up until the seek lands, so the bar never snaps
    /// back to the pre-scrub position in between.
    private func commitScrub() {
        arrowHoldTask?.cancel()
        arrowHoldTask = nil
        arrowPressDirection = 0
        arrowPressSeekValid = false
        arrowHoldStarted = false
        stopScan()
        scrubScanLevel = 0
        scrubScanDirection = 0
        scrubAutoCommitTask?.cancel()
        scrubAutoCommitTask = nil
        // No seek into a running audio-switch reload.
        guard audioSwitchTargetID == nil else {
            cancelScrub()
            return
        }
        guard let target = scrubTarget, let engine else { return }
        scrubCommitTask?.cancel()
        scrubCommitTask = nil
        // Ordinary scrubs teach nothing about skip segments:
        // seeking past a boring scene is not a recap/intro/
        // outro mark (that inference poisoned the marks).
        scrubGeneration += 1
        let generation = scrubGeneration
        seekTask?.cancel()
        seekTask = Task {
            // A hung seek must not pin the preview bubble
            // forever: race it against a 10 s deadline, then
            // drop the preview (the stall watchdog handles a
            // truly wedged engine from there).
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await engine.seek(to: target) }
                group.addTask {
                    try? await Task.sleep(
                        nanoseconds: 10_000_000_000)
                }
                _ = await group.next()
                group.cancelAll()
            }
            guard generation == scrubGeneration else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                scrubTarget = nil
            }
            thumbnailProvider.cancel()
        }
    }

    private func cancelScrub() {
        stopScan()
        scrubScanLevel = 0
        scrubScanDirection = 0
        scrubAutoCommitTask?.cancel()
        scrubAutoCommitTask = nil
        arrowHoldTask?.cancel()
        arrowHoldTask = nil
        arrowPressDirection = 0
        arrowPressSeekValid = false
        arrowHoldStarted = false
        scrubCommitTask?.cancel()
        scrubCommitTask = nil
        scrubGeneration += 1
        scrubTarget = nil
        thumbnailProvider.cancel()
    }

    private func trackLabel(_ tracks: [TrackInfo], activeID: Int?,
                            fallback: String) -> String {
        guard let activeID,
              let track = tracks.first(where: { $0.id == activeID }) else {
            return fallback
        }
        let parts = [track.name, track.language, track.codec]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? fallback : parts.joined(separator: " · ")
    }

    private func publishStats() {
        // Item 8: no stats publishing while hidden; the
        // open signals (chrome/statsVisible) republish a
        // fresh value immediately.
        guard controlsVisible, statsVisible else { return }
        let info = cachedStreamInfo
            ?? StreamParser.parse(request.stream)
        var stats = PlaybackStats()
        if let bitrate = info.bitrateMbps,
           bitrate.isFinite, bitrate > 0 {
            stats.bitrateMbps = bitrate
            stats.bitrateIsEstimate = true
        } else if let sizeGB = info.sizeGB, sizeGB.isFinite,
           sizeGB > 0, duration > 0 {
            stats.bitrateMbps = sizeGB * 8192 / duration
            stats.bitrateIsEstimate = true
        }
        // Parsed from the stream title, not measured output.
        stats.resolutionLabel = info.qualityLabel.isEmpty
            ? "" : info.qualityLabel + " (source)" 
        let audioCodec = audioTracks
            .first { $0.id == activeAudioID }?.codec ?? ""
        stats.codecLabel = [
            info.codecLabel.isEmpty ? "" : info.codecLabel + " (source)",
            audioCodec]
            .filter { !$0.isEmpty }.joined(separator: " + ")
        // HDR10+ metadata is stripped (C2 has no HDR10+), so
        // presentation is HDR10 — say so, not "HDR10+".
        stats.hdrLabel = videoFormatLabel == "HDR10+"
            ? "HDR10+ → HDR10" : videoFormatLabel
        // FEL handling actually in effect: curve fold into the
        // 8.1 RPU on the native route (DolbyVisionFelCurves),
        // which recovers the FEL brightness effect per scene
        // while Apple's licensed DV decoder does per-pixel work.
        if videoFormatLabel == "Dolby Vision" {
            // FEL fold only exists for Profile 7; P5/P8.1 have
            // no FEL to fold, and a non-DV panel setting means
            // DV presentation is not claimed either.
            let profile = info.dvProfileLabel
            let isP7 = profile.contains("7")
                || profile.lowercased().contains("fel")
            if !store.settings.panelPresentsDolbyVision {
                stats.dvDetailLabel = store.tr(
                    "لوحة بدون Dolby Vision في الإعدادات",
                    "Panel DV off in settings")
            } else if isP7 {
                stats.dvDetailLabel = "\(profile) — "
                    + store.tr("طي منحنى FEL", "FEL curve fold")
            } else {
                stats.dvDetailLabel = profile.isEmpty
                    ? store.tr("البروفايل غير معروف من المصدر",
                               "Profile unknown from source")
                    : profile
            }
        }
        // bufferedPosition is on the playback timeline (the
        // progress bar divides it by duration), so buffer
        // ahead is measured from currentTime — sourceTime is
        // source PTS, which can be offset by hours and made
        // this read 0 or a huge span. Unknown before load.
        stats.bufferSeconds = duration > 0
            && bufferedPosition.isFinite
            && currentTime.isFinite
            ? min(max(0, bufferedPosition - currentTime),
                  duration) : nil
        // AetherEngine does not publish dropped-frame counts to the
        // host; the overlay shows — rather than inventing a number.
        stats.droppedFrames = nil
        onStats(stats)
    }

    private static func formatLabel(_ format: VideoFormat) -> String {
        switch String(describing: format).lowercased() {
        case let value where value.contains("dolby"): return "Dolby Vision"
        case let value where value.contains("hdr10plus"): return "HDR10+"
        case let value where value.contains("hdr"): return "HDR10"
        case let value where value.contains("hlg"): return "HLG"
        default: return ""
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(min(seconds, 12 * 3600))
        return String(format: "%d:%02d:%02d",
                      total / 3600, (total % 3600) / 60, total % 60)
    }
}
