import SwiftUI
import AVKit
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
    /// Build 62: canonical ID/type the initial subtitle
    /// list was fetched with (DetailView streamRequestID
    /// + canonicalStreamType). The English-reference
    /// re-query must ask add-ons with THIS id, not the
    /// raw videoID (local/progress identity), which can
    /// be a different form (tmdb:… vs tt…:S:E) that
    /// subtitle add-ons answer empty for. Nil = videoID.
    var subtitleRequestID: String? = nil
    var subtitleRequestType: String? = nil
    /// Remembered subtitle mode from DetailView memory:
    /// "embedded" / "off" / nil (file or automatic).
    /// Without this the handoff dropped embedded/off and
    /// automatic ran over the viewer's choice.
    var preferredSubtitleMode: String? = nil
    var preferredEmbeddedLabel: String? = nil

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
         sourceChangedNotice: Bool = false,
         subtitleRequestID: String? = nil,
         subtitleRequestType: String? = nil,
         preferredSubtitleMode: String? = nil,
         preferredEmbeddedLabel: String? = nil) {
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
        self.subtitleRequestID = subtitleRequestID
        self.subtitleRequestType = subtitleRequestType
        self.preferredSubtitleMode = preferredSubtitleMode
        self.preferredEmbeddedLabel = preferredEmbeddedLabel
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

// MARK: - Best-subtitle pipeline (round 9, item 2)
//
// Four layers, one sequential pipeline (orchestrated in
// PlayerView.syncRemuxSubtitles):
//  (a) embedded preferred-language track first — same release
//      as the video — unless it is SDH/forced;
//  (b) external candidates scored by release match against the
//      playing stream (release group, source WEB-DL/BluRay/…,
//      edition, fps, episode, SDH/forced, format). AddonSubtitle
//      carries only id/url/lang/source, so candidate metadata is
//      parsed from its URL/id and the stream's name/title;
//  (c) top 3–5 downloaded in parallel, cue timings parsed
//      (SRT/VTT/ASS), sync verified by onset correlation
//      against a timing reference, best file chosen, computed
//      offset auto-applied, fps drift detected by linear fit.
//      Honest limit: AetherEngine exposes cues only for the
//      ACTIVE track and no audio/speech-activity API to the
//      host, so embedded-English cue extraction and speech
//      activity are NOT accessible here; the reference is the
//      best-scoring external English file when one exists.
//      Without a reference, selection falls back to metadata
//      score + cue sanity (count/last-cue vs runtime);
//  (d) manual file picks are learned per
//      title+release-group (UserDefaults) and boost later
//      episodes from the same source. Offsets are NOT
//      learned across sources (item 7a): zero on switch
//      except the exact source's saved entry.
// Playback never waits on any of this: the provisional best
// is selected immediately, verification runs in the
// background under a time cap, at most one swap, and a
// timeout simply keeps the provisional file.

struct SubtitleCueTiming: Equatable {
    var start: Double
    var end: Double
}

/// Build 62: a subtitle cue WITH text, on the playback
/// timeline (seconds from episode start). Used for the
/// host fallback overlay (downloaded/parsed by the host
/// for the selected add-on file) and for engine cues
/// reported back to the host (shifted off source PTS),
/// so the two can be compared for duplicate suppression.
struct HostSubtitleCue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

struct SubtitleReferenceResult {
    var score: Double
    var offset: Double
    var span: Double
    var pairs: Int
    /// Embedded-English window reference (same release
    /// as the video by construction).
    var isEmbedded: Bool
    /// Fitted cand≈intercept+slope·ref slope; 1 = none.
    var slope: Double = 1
}

struct SubtitleCandidateAnalysis {
    var subtitle: AddonSubtitle
    var metadataScore: Double
    var cues: [SubtitleCueTiming] = []
    /// Download finished (parse may still have found no cues).
    var downloaded = false
    var sanityScore: Double = 0
    /// Fraction of onsets matching the reference at the best
    /// offset (0…1); nil when no reference was available.
    var correlation: Double? = nil
    /// Candidate minus reference at the current playhead:
    /// positive = candidate cues run late.
    var offsetSeconds: Double? = nil
    /// Linear-fit slope candidate≈a+slope·reference; ≠1 is
    /// frame-rate drift (e.g. 25 fps file on 23.976 video).
    var driftSlope: Double? = nil
    /// Reference-time span covered by the matched pairs
    /// (build 44, item 7a): drift correction is only
    /// trusted over a wide span.
    var driftSpan: Double = 0
    /// Second independent reference (item 7a): an auto
    /// offset needs two-reference agreement where a
    /// second usable reference exists.
    var correlation2: Double? = nil
    var offsetSeconds2: Double? = nil
    var driftSlope2: Double? = nil
    var driftSpan2: Double = 0
    /// Matched onset pairs behind each correlation
    /// (build 52): a translated file merges/splits
    /// cues, so pair count + span distinguish a real
    /// near-zero alignment from a weak coincidence.
    var matchedPairs: Int = 0
    var matchedPairs2: Int = 0
    /// Every reference actually measured (build 54):
    /// embedded-English first when available, then
    /// external English in ranked order. Verification
    /// uses them until two valid ones agree.
    var referenceResults: [SubtitleReferenceResult] = []

    var isUsable: Bool { downloaded && cues.count >= 10 }
    var finalScore: Double {
        var score = metadataScore + sanityScore
        if let correlation { score += correlation * 140 }
        if let driftSlope {
            // A drifting file (25 fps on 23.976 video…)
            // is penalised so a no-drift candidate wins
            // whenever one is usable; drift-rate
            // correction (item 7a) only applies on a
            // strong, wide-span, agreed correlation.
            let drift = abs(driftSlope - 1)
            if drift > 0.002 {
                score -= min(160, 40 + drift * 2400)
            }
        }
        if downloaded && cues.count < 10 { score -= 500 }
        return score
    }
}

/// What manual corrections taught us about one
/// title+release-group: which add-on source / file tokens to
/// prefer, and the offset that worked.
struct SubtitleLearning: Codable {
    var source: String? = nil
    var fileTokens: [String] = []
    var offsetMs: Int? = nil
    var count: Int = 0
    var updatedAt: Double = 0
    /// Build 43, item 9: manual stamp. True when the
    /// stored offset was set by hand; auto-sync must not
    /// fight it in a later session. Optional so older
    /// saved entries still decode.
    var manualOffset: Bool? = nil
}

/// Saved subtitle offset keyed by SOURCE identity
/// (build 43, item 9) — add-on source + language + file
/// tokens, or the embedded track label — never the raw
/// subtitle URL, whose expiring tokens made the saved
/// offset unfindable next session. Item 7a: this exact
/// -source entry is the ONLY saved offset ever applied;
/// legacy per-video / global / learned values no longer
/// seed any source.
enum SubtitleOffsetStore {
    struct Entry: Codable {
        var offsetMs: Int
        var manual: Bool
        var updatedAt: Double
    }

    private static let key = "wamda.subtitleOffsetsBySource.v1"
    private static let maxEntries = 300
    /// Subtitle offset cap (item 9); audio stays ±5 s.
    static let capMs = 15_000

    static func clamped(_ ms: Int) -> Int {
        min(max(ms, -capMs), capMs)
    }

    /// Stable source identity for an external file: the
    /// add-on that served it, its language, and the
    /// meaningful filename tokens (release group etc.).
    /// Query strings / tokens in the URL never enter it.
    static func sourceKey(metaID: String?, videoID: String,
                          subtitle: AddonSubtitle) -> String {
        // Exact identity: this episode + this file URL
        // (hashed; query tokens never stored). Generic
        // filename tokens collided across episodes/files
        // and a manual stamp blocked other episodes.
        var hash: UInt64 = 1469598103934665603
        for byte in subtitle.url.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return [videoID, "ext",
                subtitle.lang ?? "",
                String(hash, radix: 16)]
            .joined(separator: "|")
    }

    /// Clear an entry entirely (manual stamp reset back
    /// to automatic measurement).
    static func clear(key: String) {
        var all = load()
        guard all.removeValue(forKey: key) != nil
        else { return }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    static func embeddedKey(metaID: String?,
                            videoID: String,
                            label: String) -> String {
        let head = label.components(
            separatedBy: " · ").first ?? label
        return [metaID ?? videoID, "emb",
                BestSubtitlePipeline.normalized(head)
                    .trimmingCharacters(in: .whitespaces)]
            .joined(separator: "|")
    }

    static func entry(for key: String) -> Entry? {
        load()[key]
    }

    static func record(key: String, offsetMs: Int,
                       manual: Bool) {
        var all = load()
        // An auto value never overwrites a manual stamp
        // for the same source.
        if !manual, all[key]?.manual == true { return }
        all[key] = Entry(offsetMs: clamped(offsetMs),
                         manual: manual,
                         updatedAt:
                            Date().timeIntervalSince1970)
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

enum SubtitleLearningStore {
    private static let key = "wamda.subtitleLearning.v1"
    private static let maxGroups = 200

    static func groupKey(metaID: String?,
                         stream: AddonStream) -> String {
        let group = BestSubtitlePipeline.releaseGroup(
            in: BestSubtitlePipeline.streamReleaseText(stream))
            ?? BestSubtitlePipeline.sourceType(
                in: BestSubtitlePipeline.streamReleaseText(stream))
            ?? "any"
        return (metaID ?? "unknown") + "|" + group
    }

    static func learning(for groupKey: String)
        -> SubtitleLearning? {
        load()[groupKey]
    }

    static func record(groupKey: String,
                       subtitle: AddonSubtitle?,
                       offsetMs: Int?,
                       manualOffset: Bool = false) {
        var all = load()
        var entry = all[groupKey] ?? SubtitleLearning()
        if let subtitle {
            entry.source = subtitle.source ?? entry.source
            let tokens = BestSubtitlePipeline
                .meaningfulFileTokens(subtitle)
            if !tokens.isEmpty { entry.fileTokens = tokens }
        }
        if let offsetMs {
            entry.offsetMs = SubtitleOffsetStore
                .clamped(offsetMs)
            if manualOffset { entry.manualOffset = true }
        }
        entry.count += 1
        entry.updatedAt = Date().timeIntervalSince1970
        all[groupKey] = entry
        if all.count > maxGroups {
            let sorted = all.sorted {
                $0.value.updatedAt < $1.value.updatedAt
            }
            for (stale, _) in sorted.prefix(all.count - maxGroups) {
                all.removeValue(forKey: stale)
            }
        }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load() -> [String: SubtitleLearning] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder()
                .decode([String: SubtitleLearning].self,
                        from: data)
        else { return [:] }
        return decoded
    }
}

/// Size-capped download (item 9): the cap is enforced DURING
/// the transfer — a server ignoring the Range header used to
/// deliver the whole file into memory before the size check
/// ran. The session resource timeout is a strict overall
/// deadline, not just an idle timeout.
private final class CappedDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private var data = Data()
    private var statusCode = 0
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false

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

    private var session: URLSession?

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
        statusCode = (response as? HTTPURLResponse)?
            .statusCode ?? 0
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

/// One row of the custom subtitle picker (build 44,
/// items 5+6+7b). The snapshot is built once when the
/// picker opens and frozen while it is open: the 1 s
/// playback clock and auto-sync must not rebuild the
/// list under the viewer's focus (the system-Menu
/// flicker). The full subtitle list stays in the
/// request for the English reference / saved choice;
/// only this display snapshot is filtered/deduped.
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
}

struct SubtitlePickerLabels: Equatable {
    var title: String
    var automatic: String
    var off: String
    var embeddedSection: String
    var addonSection: String
    var showAll: String
    var showArabicOnly: String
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
    /// Guard (item 7b): no Arabic found anywhere, so
    /// the picker shows every language plus a notice
    /// instead of an empty Arabic-only list.
    var noArabicFound: Bool
    var arabicUI: Bool
}

enum BestSubtitlePipeline {
    // MARK: Text parsing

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
        // Add-on NAME excluded: an add-on called
        // "Arabic Subs" must not make its English files
        // Arabic candidates (and vice versa).
        return [subtitle.id, decodedURL]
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
        // Work on the raw text: hyphens are the signal and
        // normalization would erase them.
        let candidates = text
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        for raw in candidates.reversed() {
            var cleaned = raw.trimmingCharacters(
                in: CharacterSet(charactersIn: "[](){}<>\"'"))
            // URL tokens: only the last path component can
            // carry the release group, and a subtitle
            // extension must not pollute it (…-FLUX.srt).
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
            // The part before the dash must look like a
            // release name, not a word in prose.
            let head = cleaned[..<dash]
            if head.contains(".") || head.contains("_")
                || head.count >= 18 {
                return tail
            }
        }
        return nil
    }

    /// Coarse source family: disc (BluRay/remux/BDRip) timings
    /// match each other, WEB-DL/WEBRip usually share the web
    /// master, HDTV is its own cut.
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

    // MARK: Layer (b) — metadata scoring

    static func metadataScore(
        subtitle: AddonSubtitle, stream: AddonStream,
        learned: SubtitleLearning?
    ) -> Double {
        let streamText = streamReleaseText(stream)
        let candidate = candidateText(subtitle)
        var score = 0.0

        // Release group: the strongest single signal.
        let streamGroup = releaseGroup(in: streamText)
        let candidateGroup = releaseGroup(in: candidate)
        if let streamGroup, let candidateGroup {
            score += streamGroup == candidateGroup ? 55 : -25
        } else if candidateGroup != nil {
            score += 5
        }

        // Source family (WEB-DL vs BluRay vs HDTV cuts differ
        // by logos/recaps, hence constant offsets).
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

        // Edition (extended/director's/theatrical…).
        let streamEdition = edition(in: streamText)
        let candidateEdition = edition(in: candidate)
        if let streamEdition, let candidateEdition {
            score += streamEdition == candidateEdition
                ? 25 : -35
        } else if streamEdition != nil {
            // A numeric/opaque filename (1184205.srt)
            // carries no edition information; absence
            // of evidence is neutral, not a mismatch
            // (build 54 — it excluded valid English
            // references from verification).
            let opaque = meaningfulFileTokens(subtitle)
                .allSatisfy {
                    $0.allSatisfy { $0.isNumber }
                }
            if !opaque { score -= 10 }
        } else if candidateEdition != nil {
            score -= 15
        }

        // Frame rate, when either side states it.
        if let streamFPS = fps(in: streamText),
           let candidateFPS = fps(in: candidate) {
            score += abs(streamFPS - candidateFPS) < 0.01
                ? 25 : -30
        }

        // Episode identity: a wrong-episode file is useless
        // however good its release match looks.
        if let streamEpisode = episodeTag(in: streamText),
           let candidateEpisode = episodeTag(in: candidate) {
            score += streamEpisode == candidateEpisode
                ? 15 : -160
        }

        // Resolution is only a weak release proxy for subs.
        let streamNorm = normalized(streamText)
        let candidateNorm = normalized(candidate)
        for res in ["2160p", "1080p", "720p", "480p"]
        where streamNorm.contains(" \(res) ")
            && candidateNorm.contains(" \(res) ") {
            score += 6
            break
        }

        // Plain dialogue over SDH/forced.
        if isSDHOrForced(candidate) { score -= 35 }

        // Parseable/verifiable formats first.
        switch URL(string: subtitle.url)?.pathExtension
            .lowercased() ?? "" {
        case "srt", "vtt": score += 6
        case "ass", "ssa": score += 3
        case "zip", "rar", "7z": score -= 20
        default: break
        }

        // Layer (d): learned source/file preference.
        if let learned {
            let weight = min(Double(learned.count), 3)
            if let learnedSource = learned.source,
               subtitle.source == learnedSource {
                score += 14 * weight
            }
            if !learned.fileTokens.isEmpty {
                let candidateTokens = Set(tokens(candidate))
                let overlap = learned.fileTokens.filter {
                    candidateTokens.contains($0)
                }.count
                score += min(Double(overlap) * 7, 42)
                    * (weight / 2)
            }
        }
        return score
    }

    // MARK: Layer (c) — download, parse, verify

    /// Download + parse one candidate. Nil = download failed;
    /// empty = downloaded but no usable cues (zip, HTML error
    /// page, bitmap format…). Capped size/time so verification
    /// can never compete with playback for long.
    static func downloadCues(urlString: String) async
        -> [SubtitleCueTiming]? {
        // Build 62: one download/parse path for timing
        // verification and the host fallback overlay, so
        // a file the pipeline can measure is exactly a
        // file the host can display (and vice versa).
        guard let cues = await downloadTextCues(
            urlString: urlString) else { return nil }
        return cues.map {
            SubtitleCueTiming(start: $0.start, end: $0.end)
        }
    }

    /// Download + parse one add-on file WITH cue text
    /// (build 62 host fallback). Nil = download failed;
    /// empty = downloaded but no usable text cues (zip,
    /// HTML error page, bitmap format…).
    static func downloadTextCues(urlString: String) async
        -> [HostSubtitleCue]? {
        // Build 55: some add-on hosts reject Range or
        // header-less requests while the engine (its
        // own downloader) displays the file fine — a
        // failed/short first attempt retries once
        // without Range before any verdict.
        // Truncation guard (build 62 audit): a Range
        // answer that fills the whole range is a PREFIX,
        // not the file — accepting its >= 10 cues as
        // complete silently cut the fallback (and the
        // verification copy) off mid-episode for files
        // over ~3 MB. A full prefix refetches the whole
        // file up to a 10 MB cap; only if that refetch
        // fails / parses worse does the prefix stand,
        // as a partial display rather than none.
        let rangeBytes = 3_145_728
        if let data = await downloadCapped(
            urlString: urlString, maxBytes: 10_000_000,
            timeout: 8, rangeBytes: rangeBytes) {
            let cues = parseTextCues(data: data)
            if cues.count >= 10,
               data.count < rangeBytes {
                return cues
            }
            if let retry = await downloadCapped(
                urlString: urlString,
                maxBytes: 10_000_000, timeout: 12,
                rangeBytes: nil) {
                let retryCues = parseTextCues(data: retry)
                return retryCues.count > cues.count
                    ? retryCues : cues
            }
            return cues
        }
        guard let data = await downloadCapped(
            urlString: urlString, maxBytes: 10_000_000,
            timeout: 12, rangeBytes: nil)
        else { return nil }
        return parseTextCues(data: data)
    }

    /// Capped, strictly-timed download shared by candidate
    /// verification and the file probe (item 9).
    static func downloadCapped(urlString: String,
                               maxBytes: Int,
                               timeout: TimeInterval,
                               rangeBytes: Int?) async -> Data? {
        guard let url = URL(string: urlString),
              ["http", "https"].contains(
                  url.scheme?.lowercased() ?? "")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("Wamda/0.2.8 (tvOS)",
                         forHTTPHeaderField: "User-Agent")
        if let rangeBytes {
            request.setValue("bytes=0-\(rangeBytes - 1)",
                             forHTTPHeaderField: "Range")
        }
        let delegate = CappedDownloadDelegate(maxBytes: maxBytes)
        return await delegate.run(request: request,
                                  timeout: timeout)
    }

    /// Metadata ranking off the main thread (item 9): scoring
    /// every preferred-language file (regex/token work per
    /// file) used to run on the player UI thread at sync time.
    static func rankedCandidates(
        subtitles: [AddonSubtitle], stream: AddonStream,
        learned: SubtitleLearning?, language: String
    ) async -> [SubtitleCandidateAnalysis] {
        await Task.detached(priority: .utility) {
            subtitles
                .filter {
                    // Language FIELD wins when present:
                    // a file declared English is never an
                    // Arabic candidate because its URL or
                    // title contains "arabic". Filename
                    // tokens only qualify a file whose
                    // lang is missing/undetermined.
                    if wamdaLanguageMatches(
                        $0.lang, preferred: language) {
                        return true
                    }
                    let declared = ($0.lang ?? "")
                        .trimmingCharacters(
                            in: .whitespaces)
                        .lowercased()
                    guard declared.isEmpty
                            || declared == "und"
                            || declared == "unknown"
                    else { return false }
                    return language == "ar"
                        && wamdaLanguageMatches(
                            candidateText($0),
                            preferred: "ar")
                }
                .map {
                    SubtitleCandidateAnalysis(
                        subtitle: $0,
                        metadataScore: metadataScore(
                            subtitle: $0, stream: stream,
                            learned: learned))
                }
                .sorted { $0.metadataScore > $1.metadataScore }
        }.value
    }

    /// External English timing references (item 7a):
    /// up to two INDEPENDENT files, release-name match
    /// preferred (metadata score), SDH/forced excluded
    /// (their cue onsets are not dialogue timing). A
    /// clearly mismatched release (negative score) is
    /// not a reference at all — correlating against a
    /// different cut would invent an offset. The second
    /// reference must differ in source or file tokens
    /// and be reasonably matched, so agreement between
    /// the two is meaningful.
    /// Whole-identity track match (build 50, item 9):
    /// an engine label IS this add-on file's track only
    /// when it is the whole trackName (filename included)
    /// or that plus the engine's language/codec tail.
    /// Head/language matching classified every Arabic
    /// add-on file as embedded in sync.
    static func labelMatchesTrackName(
        _ label: String?, _ trackName: String
    ) -> Bool {
        guard let label else { return false }
        if label == trackName { return true }
        let filePart = trackName
            .components(separatedBy: " | ").last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !filePart.isEmpty else { return false }
        if label.hasPrefix(trackName + " \u{00B7} ") {
            return true
        }
        let nTrack = normalized(trackName)
        guard !nTrack.trimmingCharacters(
            in: .whitespaces).isEmpty else { return false }
        let nLabel = normalized(label)
        return nLabel == nTrack || nLabel.hasPrefix(nTrack)
    }

    /// Lenient identity for ACTIVATION only (build 62):
    /// the engine may rename an external track to just
    /// its filename (or filename + language/codec tail)
    /// instead of the whole trackName, and exact matching
    /// then never selects / never recognises the chosen
    /// file — the label-only activation wedge. Callers
    /// try the strict match over every track FIRST, so a
    /// lenient filename match can never steal a track an
    /// exact match would have claimed. Picker identity
    /// and embedded/Arabic proof stay strict.
    static func labelLenientlyMatchesTrackName(
        _ label: String?, _ trackName: String
    ) -> Bool {
        if labelMatchesTrackName(label, trackName) {
            return true
        }
        guard let label, !label.isEmpty else { return false }
        // trackName = "pickerLabel | fileName #hash".
        let filePart = trackName
            .components(separatedBy: " | ").last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !filePart.isEmpty else { return false }
        var fileName = filePart
        var hashToken: String? = nil
        if let hashRange = filePart.range(
            of: " #", options: .backwards) {
            let tail = String(
                filePart[hashRange.upperBound...])
                .trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty,
               tail.allSatisfy({ $0.isHexDigit }) {
                hashToken = tail.lowercased()
                fileName = String(
                    filePart[..<hashRange.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        let nLabel = normalized(label)
        // The URL hash we embedded in the trackName
        // surviving anywhere in the engine label is
        // whole-file identity on its own.
        if let hashToken, hashToken.count >= 6,
           nLabel.contains(" " + hashToken + " ") {
            return true
        }
        guard !fileName.isEmpty else { return false }
        let nFile = normalized(fileName)
            .trimmingCharacters(in: .whitespaces)
        guard nFile.count >= 3 else { return false }
        // Label IS the filename, or filename + tail
        // ("file.srt · ara · subrip" normalises to
        // " file srt ara subrip ").
        if nLabel == " " + nFile + " "
            || nLabel.hasPrefix(" " + nFile + " ") {
            return true
        }
        // Conflict guard (build 62 audit): NO
        // all-filename-tokens-present branch. An
        // embedded track label carrying the same
        // release/title tokens would token-match the
        // wanted add-on file, stealing activation,
        // falsely reporting it active, and suppressing
        // the host fallback while embedded (possibly
        // English) cues show. Hash identity and
        // filename-at-label-start are the lenient
        // ceiling; anything else stays strict.
        return false
    }

    static func bestReferences(
        subtitles: [AddonSubtitle], stream: AddonStream,
        includeUngated: Bool = false
    ) async -> [AddonSubtitle] {
        await Task.detached(priority: .utility) {
            var plain: [(subtitle: AddonSubtitle,
                         score: Double)] = []
            var sdh: [(subtitle: AddonSubtitle,
                       score: Double)] = []
            // Every English file seen, gated or not
            // (build 62 fallback below).
            var plainAll: [(subtitle: AddonSubtitle,
                            score: Double)] = []
            var sdhAll: [(subtitle: AddonSubtitle,
                          score: Double)] = []
            for subtitle in subtitles {
                let text = candidateText(subtitle)
                let declaredLang = (subtitle.lang ?? "")
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                let english = wamdaLanguageMatches(
                        subtitle.lang, preferred: "en")
                    || ((declaredLang.isEmpty
                         || declaredLang == "und"
                         || declaredLang == "unknown")
                        && wamdaLanguageMatches(
                            text, preferred: "en"))
                guard english else { continue }
                let score = metadataScore(
                    subtitle: subtitle, stream: stream,
                    learned: nil)
                if isSDHOrForced(text) {
                    sdhAll.append((subtitle, score))
                    // SDH onsets are mostly dialogue;
                    // as a FALLBACK reference they beat
                    // no reference at all (build 52).
                    // The -35 SDH penalty is already in
                    // the score, so -20 means the rest
                    // of the release match was decent.
                    if score >= -20 {
                        sdh.append((subtitle, score))
                    }
                } else {
                    plainAll.append((subtitle, score))
                    if score >= 0 {
                        plain.append((subtitle, score))
                    }
                }
            }
            plain.sort { $0.score > $1.score }
            sdh.sort { $0.score > $1.score }
            // Up to six ranked references (build 52):
            // verification promotes the first two that
            // actually download and parse, instead of
            // giving up when the top pick is a dead
            // link / zip / HTML error page.
            var seen = Set<String>()
            var result: [AddonSubtitle] = []
            for entry in plain + sdh
            where seen.insert(entry.subtitle.url).inserted {
                result.append(entry.subtitle)
                if result.count >= 6 { break }
            }
            // Second-chance callers (gated picks all
            // dead on download/parse) ask for the
            // ungated pool even though gated picks
            // exist; first-chance callers keep the
            // gate exactly as before.
            if !result.isEmpty, !includeUngated {
                return result
            }
            // Build 62: the score gate must not turn
            // "English files exist" into REF0. A
            // mismatched-release reference can still be
            // MEASURED — the correlation prominence /
            // coverage / agreement gates decide whether
            // its timing is trusted, and a weak result
            // reports WEAK, not "no reference". Only
            // when NO English passed the gate do the
            // top English files (plain before SDH,
            // best score first) become references
            // regardless of score.
            var fallbackSeen = Set<String>()
            var fallback: [AddonSubtitle] = []
            let ranked = (plainAll.map {
                (subtitle: $0.subtitle, score: $0.score,
                 sdh: false)
            } + sdhAll.map {
                (subtitle: $0.subtitle, score: $0.score,
                 sdh: true)
            }).sorted {
                if $0.sdh != $1.sdh { return !$0.sdh }
                return $0.score > $1.score
            }
            for entry in ranked
            where fallbackSeen.insert(
                entry.subtitle.url).inserted {
                fallback.append(entry.subtitle)
                // 12, not 6: second-chance callers filter
                // out already-tried URLs, and the top 6
                // are usually exactly those dead picks.
                if fallback.count >= 12 { break }
            }
            return fallback
        }.value
    }

    // MARK: Picker snapshot (items 5+6+7b)

    static func isSDH(_ text: String) -> Bool {
        let n = normalized(text)
        return n.contains(" sdh ") || n.contains(" hearing ")
            || n.contains(" closed caption")
    }

    static func isForced(_ text: String) -> Bool {
        let n = normalized(text)
        return n.contains(" forced ") || n.contains(" signs ")
    }

    /// Language tokens that positively identify a
    /// non-Arabic language. Anything else on an embedded
    /// track (und, missing, a bare codec/name) is
    /// unknown-language and may still be Arabic.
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

    static func isArabicText(_ text: String) -> Bool {
        wamdaLanguageMatches(text, preferred: "ar")
    }

    /// True when the text carries no positively known
    /// language (und/missing/unrecognised).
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

    /// Build the frozen picker snapshot off the main
    /// thread: scoring up to ~600 add-on files must not
    /// hitch the chrome. The actually active file is
    /// FIRST (and the only row marked «الحالية» /
    /// checkmarked, with the cursor on it); after it,
    /// embedded Arabic first, then add-on Arabic
    /// (display filter in the picker); add-on rows
    /// sorted by release-match score and near-identical
    /// duplicates (same meaningful file tokens +
    /// language + format from another add-on) collapsed,
    /// keeping the best-scored — or the active one,
    /// which is always shown.
    static func pickerSnapshot(
        id: Int, embeddedLabels: [String],
        subtitles: [AddonSubtitle], stream: AddonStream,
        learned: SubtitleLearning?,
        activeLabel: String?, chosenURL: String?,
        lastTestedURL: String? = nil,
        lastTestedLabel: String? = nil,
        manuallyOff: Bool, arabicUI: Bool,
        labels: SubtitlePickerLabels
    ) async -> SubtitlePickerSnapshot {
        await Task.detached(priority: .utility) {
            let externalTrackNames =
                subtitles.map(\.trackName)
            let trackNameByURL = Dictionary(
                subtitles.map { ($0.url, $0.trackName) },
                uniquingKeysWith: { first, _ in first })
            // File identity (build 47): NEVER compare
            // the head before the first " · ". An add-on
            // trackName is "lang · format · source |
            // filename" and an engine label is "name ·
            // language · codec", so that head is only
            // the LANGUAGE — head-matching marked every
            // Arabic file «الحالية» on device, and also
            // never excluded external tracks from the
            // embedded list (a language never equals a
            // full trackName), duplicating every add-on
            // file as an embedded row. Identity is the
            // WHOLE label (embedded) or the WHOLE
            // trackName, filename included (add-on).
            func sameLabel(_ a: String?, _ b: String?)
                -> Bool {
                guard let a, let b else { return false }
                let na = normalized(a)
                return !na.trimmingCharacters(
                    in: .whitespaces).isEmpty
                    && na == normalized(b)
            }
            /// True when an engine label IS this add-on
            /// file's track: the label is the trackName
            /// itself, or the trackName plus the
            /// engine's " · language · codec" tail.
            /// Prefix matching requires the filename
            /// part, so files sharing only
            /// lang/format/source never match.
            func labelMatchesTrackName(
                _ label: String?, _ trackName: String
            ) -> Bool {
                BestSubtitlePipeline.labelMatchesTrackName(
                    label, trackName)
            }
            func isExternalLabel(_ label: String)
                -> Bool {
                // Lenient: an engine-renamed add-on
                // track (filename label) is still
                // external, never an embedded row.
                externalTrackNames.contains {
                    BestSubtitlePipeline
                        .labelLenientlyMatchesTrackName(
                            label, $0)
                }
            }
            func sameURL(_ a: String?, _ b: String?)
                -> Bool {
                guard let a, let b else { return false }
                return a == b
                    || (a.removingPercentEncoding ?? a)
                        == (b.removingPercentEncoding ?? b)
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

            // Embedded rows (external add-on tracks also
            // appear in the engine label list; exclude
            // them by track name, as sync does).
            var embedded: [SubtitlePickerEntry] = []
            var seenEmbedded = Set<String>()
            var labelPool = embeddedLabels.filter {
                !isExternalLabel($0)
            }
            if let activeLabel, !manuallyOff,
               !isExternalLabel(activeLabel),
               !labelPool.contains(where: {
                   sameLabel($0, activeLabel)
               }) {
                // Currently active is always shown.
                labelPool.append(activeLabel)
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
                    // Candidate only: resolved to exactly
                    // one active row below. Embedded
                    // identity is the whole label — the
                    // pool and the active label come from
                    // the same trackLabel construction.
                    isActive: !manuallyOff
                        && sameLabel(label, activeLabel)))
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

            // Add-on rows, scored + deduped.
            var addon: [SubtitlePickerEntry] = []
            var addonKeys: [String: Int] = [:]
            let scored = subtitles.map { subtitle in
                (subtitle: subtitle,
                 score: metadataScore(
                    subtitle: subtitle, stream: stream,
                    learned: learned))
            }.sorted {
                $0.score != $1.score
                    ? $0.score > $1.score
                    : $0.subtitle.trackName
                        < $1.subtitle.trackName
            }
            for item in scored {
                let subtitle = item.subtitle
                let text = candidateText(subtitle)
                let arabic = isArabicText(subtitle.lang)
                    || isArabicText(text)
                // Candidate only (single winner below).
                // The engine's active label is ground
                // truth when present: this file is active
                // only if that label IS its track. The
                // chosen URL marks a file only when the
                // engine has not reported an active
                // track yet — never in addition to a
                // different active track.
                let active = !manuallyOff
                    && (activeLabel != nil
                        ? BestSubtitlePipeline
                            .labelLenientlyMatchesTrackName(
                                activeLabel,
                                subtitle.trackName)
                        : sameURL(subtitle.url,
                                  chosenURL))
                let fileTokens = meaningfulFileTokens(subtitle)
                let ext = URL(string: subtitle.url)?
                    .pathExtension.lowercased() ?? ""
                let dedupeKey = fileTokens.isEmpty
                    ? "url|" + subtitle.url
                    : fileTokens.joined(separator: "-")
                        + "|" + subtitle.lang.lowercased()
                        + "|" + ext
                // Build 54 naming: the section header
                // carries the add-on name; rows are
                // «ترجمة عربية N» with no ara/SRT/filename
                // repetition. Numbering is assigned
                // after sorting, per section.
                let entry = SubtitlePickerEntry(
                    id: "ext|" + subtitle.url, kind: .addon,
                    title: (arabic
                        ? (arabicUI
                            ? "ترجمة عربية"
                            : "Arabic subtitle")
                        : subtitle.lang + " subtitle")
                        + tags(text, unknown: false),
                    detail: "",
                    subtitleURL: subtitle.url,
                    isArabic: arabic, isActive: active,
                    score: item.score,
                    section: subtitle.source ?? "")
                if let existing = addonKeys[dedupeKey] {
                    // Near-identical duplicate: keep the
                    // best-scored, unless the duplicate
                    // is the active file.
                    if active, !addon[existing].isActive {
                        addon[existing] = entry
                    }
                    continue
                }
                addonKeys[dedupeKey] = addon.count
                addon.append(entry)
            }

            addon.sort {
                if $0.section != $1.section {
                    return $0.section < $1.section
                }
                return $0.score > $1.score
            }
            var sectionCounts: [String: Int] = [:]
            for index in addon.indices {
                let section = addon[index].section
                let number = (sectionCounts[section] ?? 0) + 1
                sectionCounts[section] = number
                // Insert the number before any SDH/forced
                // tag suffix (« — …»).
                if let tagRange = addon[index].title
                    .range(of: " — ") {
                    addon[index].title.insert(
                        contentsOf: " \(number)",
                        at: tagRange.lowerBound)
                } else {
                    addon[index].title += " \(number)"
                }
            }
            // Build 50, item 9 (approved simple order):
            // embedded first, add-on second, then
            // automatic / off. Arabic-only display filter
            // in the picker keeps other languages out.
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
            // Exactly ONE file may carry «الحالية» /
            // the checkmark (build 47): identical
            // trackNames from different add-ons can
            // still produce several candidates, so
            // keep the chosen URL's row when it is
            // among them, else the first (embedded
            // before add-on, then best score), and
            // clear every other candidate. When
            // subtitles are off, no file is active.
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
                                chosenURL)
                    } ?? candidates[0]
                    for index in candidates
                    where index != winner {
                        entries[index].isActive = false
                    }
                }
                // Active file keeps its section place
                // (embedded first, add-on second); only
                // its checkmark/tag and the cursor mark it.
            }
            let noArabic = !entries.contains { $0.isArabic }
            // Cursor stands on (build 45, item 6): the
            // active entry (now first), else the last
            // chosen/tested entry when it is in this
            // list, else off/automatic. Last-tested
            // identity is strict too: exact URL, whole
            // embedded label, or whole trackName.
            let lastTested = entries.first { entry in
                sameURL(entry.subtitleURL, lastTestedURL)
                    || sameLabel(entry.embeddedLabel,
                                 lastTestedLabel)
                    || (entry.kind == .addon
                        && entry.subtitleURL.flatMap {
                            trackNameByURL[$0]
                        }.map {
                            labelMatchesTrackName(
                                lastTestedLabel, $0)
                        } ?? false)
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

    /// Sanity + correlation scoring off the main thread
    /// (item 9): cue correlation over thousands of onsets
    /// must not hitch playback UI.
    static func analyse(
        candidates: [SubtitleCandidateAnalysis],
        downloads: [String: [SubtitleCueTiming]?],
        references: [(url: String?,
                      cues: [SubtitleCueTiming],
                      isEmbedded: Bool)],
        duration: Double, playhead: Double
    ) async -> [SubtitleCandidateAnalysis] {
        await Task.detached(priority: .utility) {
            var analysed = candidates
            for index in analysed.indices {
                let url = analysed[index].subtitle.url
                guard let cues = downloads[url] ?? nil
                else { continue }
                analysed[index].downloaded = true
                analysed[index].cues = cues
                analysed[index].sanityScore = sanityScore(
                    cues: cues, duration: duration)
                for reference in references
                where reference.cues.count >= 12
                    && url != reference.url {
                    guard let result = correlate(
                        candidate: cues,
                        reference: reference.cues,
                        playhead: playhead,
                        windowReference:
                            reference.isEmbedded) else {
                        continue
                    }
                    analysed[index].referenceResults.append(
                        SubtitleReferenceResult(
                            score: result.score,
                            offset: result.offset,
                            span: result.span,
                            pairs: result.pairs,
                            isEmbedded:
                                reference.isEmbedded,
                            slope: result.slope))
                }
                // Legacy fields mirror the best result
                // for ranking/display only.
                if let best = analysed[index]
                    .referenceResults.max(by: {
                        $0.score < $1.score
                    }) {
                    analysed[index].correlation = best.score
                    analysed[index].offsetSeconds = best.offset
                    analysed[index].driftSlope = best.slope
                    analysed[index].driftSpan = best.span
                    analysed[index].matchedPairs = best.pairs
                }
            }
            return analysed
        }.value
    }

    static func parseCues(data: Data) -> [SubtitleCueTiming] {
        parseTextCues(data: data).map {
            SubtitleCueTiming(start: $0.start, end: $0.end)
        }
    }

    /// Decode a subtitle file's bytes (build 62):
    /// UTF-16 (BOM or zero-byte parity heuristic — a
    /// UTF-16 Arabic SRT decoded as windows-1256 is
    /// garbage with no timestamps, which read as
    /// "downloaded, zero cues"), then UTF-8, then
    /// windows-Arabic, then Latin-1. The parity check
    /// runs before the legacy fallbacks because they
    /// never fail, they just mangle.
    static func decodeSubtitleText(data: Data) -> String {
        let bytes = [UInt8](data.prefix(4))
        // UTF-32 BOMs first: UTF-32LE starts with the
        // UTF-16LE BOM (FF FE) plus two zero bytes, so
        // checking UTF-16 first decodes it as garbage
        // with no timestamps.
        if bytes.count >= 4 {
            if bytes[0] == 0xFF, bytes[1] == 0xFE,
               bytes[2] == 0x00, bytes[3] == 0x00 {
                if let text = String(
                    data: data,
                    encoding: .utf32LittleEndian) {
                    return text
                }
            }
            if bytes[0] == 0x00, bytes[1] == 0x00,
               bytes[2] == 0xFE, bytes[3] == 0xFF {
                if let text = String(
                    data: data,
                    encoding: .utf32BigEndian) {
                    return text
                }
            }
        }
        if bytes.count >= 2 {
            if bytes[0] == 0xFF, bytes[1] == 0xFE {
                if let text = String(
                    data: data, encoding: .utf16LittleEndian) {
                    return text
                }
            }
            if bytes[0] == 0xFE, bytes[1] == 0xFF {
                if let text = String(
                    data: data, encoding: .utf16BigEndian) {
                    return text
                }
            }
            if bytes.count >= 3, bytes[0] == 0xEF,
               bytes[1] == 0xBB, bytes[2] == 0xBF,
               let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        // No BOM: ASCII timestamps/newlines put a zero
        // byte on one parity only in UTF-16.
        let sample = [UInt8](data.prefix(4096))
        if sample.count >= 100 {
            var evenZeros = 0
            var oddZeros = 0
            for index in sample.indices
            where sample[index] == 0 {
                if index % 2 == 0 { evenZeros += 1 }
                else { oddZeros += 1 }
            }
            let pairs = max(sample.count / 2, 1)
            if oddZeros * 10 > pairs, evenZeros * 50 < pairs,
               let text = String(
                   data: data, encoding: .utf16LittleEndian) {
                return text
            }
            if evenZeros * 10 > pairs, oddZeros * 50 < pairs,
               let text = String(
                   data: data, encoding: .utf16BigEndian) {
                return text
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsArabic.rawValue))))
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    /// Strip markup from one cue text line: HTML tags
    /// (SRT/VTT <i>, <font …>), ASS override blocks
    /// ({\an8}, {\pos(…)}), ASS line breaks, and the
    /// common HTML entities. Dialogue text itself is
    /// never altered beyond whitespace.
    static func cleanSubtitleText(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(
            of: "\\N", with: "\n")
        text = text.replacingOccurrences(
            of: "\\n", with: "\n")
        text = text.replacingOccurrences(
            of: "\\h", with: " ")
        var result = ""
        var skipping: Character? = nil
        for character in text {
            if let close = skipping {
                if character == close { skipping = nil }
                continue
            }
            if character == "<" { skipping = ">"; continue }
            if character == "{" { skipping = "}"; continue }
            result.append(character)
        }
        result = result
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        return result.trimmingCharacters(
            in: .whitespacesAndNewlines)
    }

    /// Parse SRT/VTT/ASS cue timings AND text (build
    /// 62). Same acceptance gates as the timing-only
    /// parser it replaces (finite, < 12 h, < 120 s per
    /// cue, sorted, 20k cap), so verification counts
    /// do not change for files that parsed before;
    /// UTF-16 files now parse instead of reading zero.
    static func parseTextCues(data: Data)
        -> [HostSubtitleCue] {
        var text = decodeSubtitleText(data: data)
        // A decoded BOM survives as U+FEFF on some
        // paths and would defeat the WEBVTT header
        // check / pollute the first cue.
        if text.hasPrefix("\u{FEFF}") {
            text = String(text.dropFirst())
        }
        // CRLF/CR normalization (build 62 audit, the
        // zero-cue killer): splitting on the .newlines
        // CHARACTER SET treats CR and LF as separate
        // separators, so every CRLF line gained a blank
        // line after it and flush() discarded each cue
        // before its text arrived — CRLF SRT/VTT (the
        // common Windows-authored shape) parsed to 0.
        // Normalize to LF first; genuine blank lines
        // keep their flush semantics.
        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [HostSubtitleCue] = []
        var pendingStart: Double? = nil
        var pendingEnd: Double? = nil
        var pendingLines: [String] = []
        var skippingBlock = false
        // ASS [Events] Format field order (build 62
        // audit): Start/End/Text are not always fields
        // 1/2/9 — a reordered Format silently parsed
        // the wrong fields. Defaults are the standard
        // order when no Format line is seen.
        var inASSEvents = false
        var assStartIndex = 1
        var assEndIndex = 2
        var assTextIndex = 9

        func flush() {
            if let start = pendingStart,
               let end = pendingEnd, end > start {
                let body = pendingLines
                    .map { cleanSubtitleText($0) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                if !body.isEmpty {
                    cues.append(HostSubtitleCue(
                        start: start, end: end, text: body))
                }
            }
            pendingStart = nil
            pendingEnd = nil
            pendingLines = []
        }

        for rawLine in text.components(
            separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(
                in: .whitespaces)
            if line.isEmpty {
                flush()
                skippingBlock = false
                continue
            }
            if cues.count >= 20_000 { break }
            if pendingStart == nil,
               line.hasPrefix("WEBVTT")
                || line.hasPrefix("NOTE")
                || line.hasPrefix("STYLE")
                || line.hasPrefix("REGION") {
                skippingBlock = true
                continue
            }
            if skippingBlock { continue }
            if pendingStart == nil, line.hasPrefix("[") {
                inASSEvents = line.lowercased()
                    .hasPrefix("[events]")
                continue
            }
            if inASSEvents, line.hasPrefix("Format:") {
                let fields = line
                    .dropFirst("Format:".count)
                    .split(separator: ",",
                           omittingEmptySubsequences: false)
                    .map {
                        $0.trimmingCharacters(
                            in: .whitespaces)
                            .lowercased()
                    }
                if let start = fields.firstIndex(
                        of: "start"),
                   let end = fields.firstIndex(of: "end") {
                    let textIndex = fields.firstIndex(
                        of: "text") ?? fields.count
                    // Text must come after Start/End
                    // (it carries commas); a pathological
                    // Text-first Format keeps the
                    // standard-order defaults instead of
                    // parsing to zero cues.
                    if textIndex > start,
                       textIndex > end {
                        assStartIndex = start
                        assEndIndex = end
                        assTextIndex = textIndex
                    }
                }
                continue
            }
            if line.contains("-->") {
                // SRT "00:01:02,500 --> 00:01:05,000" and
                // VTT "00:01:02.500 --> …" (settings after
                // the end time are ignored by the
                // timestamp parse).
                flush()
                let parts = line.components(
                    separatedBy: "-->")
                if parts.count >= 2,
                   let start = parseTimestamp(parts[0]),
                   let end = parseTimestamp(parts[1]),
                   end > start {
                    pendingStart = start
                    pendingEnd = end
                }
            } else if line.hasPrefix("Dialogue:") {
                // ASS: Dialogue: Layer,Start,End,Style,
                // Name,MarginL,MarginR,MarginV,Effect,Text
                // (text itself may contain commas).
                flush()
                // Split only up to the Text field so
                // commas inside the dialogue survive,
                // wherever Format placed Text.
                let fields = line
                    .dropFirst("Dialogue:".count)
                    .split(separator: ",",
                           maxSplits: max(assTextIndex, 0),
                           omittingEmptySubsequences: false)
                if fields.count > assStartIndex,
                   fields.count > assEndIndex,
                   let start = parseTimestamp(
                       String(fields[assStartIndex])),
                   let end = parseTimestamp(
                       String(fields[assEndIndex])),
                   end > start {
                    let body: String
                    if fields.count > assTextIndex {
                        body = String(fields[assTextIndex])
                    } else if fields.count > 3 {
                        body = fields[3...]
                            .map(String.init)
                            .joined(separator: ",")
                    } else {
                        body = ""
                    }
                    let cleaned = cleanSubtitleText(body)
                    if !cleaned.isEmpty {
                        cues.append(HostSubtitleCue(
                            start: start, end: end,
                            text: cleaned))
                    }
                }
            } else if pendingStart != nil {
                pendingLines.append(line)
            }
            // Lines with no pending cue (SRT index
            // numbers, VTT cue identifiers, ASS
            // headers/styles) carry no dialogue.
        }
        flush()
        return cues
            .filter {
                $0.start.isFinite && $0.end.isFinite
                    && $0.start >= 0 && $0.start < 12 * 3600
                    && $0.end - $0.start < 120
            }
            .sorted { $0.start < $1.start }
    }

    /// Host-fallback cues to show at a playhead (build
    /// 62), pure for simulation: constant offset
    /// (+ms = later, so lookup runs behind the
    /// playhead) plus the same capped drift term the
    /// remux overlay applies. At most two cues, like
    /// the engine overlay.
    static func fallbackCues(
        at playhead: Double, cues: [HostSubtitleCue],
        offsetMs: Int, driftRate: Double,
        driftAnchorSeconds: Double
    ) -> [HostSubtitleCue] {
        let effective = fallbackEffectiveTime(
            playhead: playhead, offsetMs: offsetMs,
            driftRate: driftRate,
            driftAnchorSeconds: driftAnchorSeconds)
        // Binary-search window (build 62 audit): this
        // runs on a 0.25 s timeline, so filtering up to
        // 20k cues per tick is needless player load.
        // Parsed cues are start-sorted and capped under
        // 120 s each, so only cues starting inside
        // (effective-120, effective] can be showing.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= effective {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var showing: [HostSubtitleCue] = []
        var index = low - 1
        while index >= 0,
              cues[index].start > effective - 120 {
            let cue = cues[index]
            if cue.start.isFinite, cue.end.isFinite,
               cue.end > cue.start,
               effective <= cue.end {
                showing.append(cue)
            }
            index -= 1
        }
        return Array(showing.reversed().prefix(2))
    }

    static func fallbackEffectiveTime(
        playhead: Double, offsetMs: Int,
        driftRate: Double, driftAnchorSeconds: Double
    ) -> Double {
        let offset = Double(SubtitleOffsetStore.clamped(
            offsetMs)) / 1000
        var effective = wamdaFinite(playhead) - offset
        if driftRate != 0, abs(driftRate) <= 0.05 {
            let term = driftRate
                * (wamdaFinite(playhead)
                   - driftAnchorSeconds)
            effective += min(max(term, -15), 15)
        }
        return effective
    }

    /// Duplicate suppression (build 62): the host
    /// fallback stands down only when the engine is
    /// actually showing a cue at this moment AND that
    /// cue is the selected file's — proven by the
    /// active track matching the wanted trackName, or
    /// by the engine cue text matching the fallback
    /// text (engine renamed the track beyond label
    /// matching). An unrelated active track (embedded
    /// English while Arabic is chosen) never suppresses
    /// the chosen file's display guarantee.
    static func engineSuppressesFallback(
        engineCues: [HostSubtitleCue],
        fallbackCues: [HostSubtitleCue],
        effectiveTime: Double,
        activeMatchesWanted: Bool
    ) -> Bool {
        guard !fallbackCues.isEmpty else { return true }
        let showing = engineCues.filter {
            $0.start.isFinite && $0.end.isFinite
                && $0.end > $0.start
                && $0.start - 0.35 <= effectiveTime
                && effectiveTime <= $0.end + 0.35
        }
        guard !showing.isEmpty else { return false }
        if activeMatchesWanted { return true }
        let fallbackText = normalized(
            fallbackCues.map(\.text)
                .joined(separator: " "))
            .trimmingCharacters(in: .whitespaces)
        guard fallbackText.count >= 2 else { return false }
        return showing.contains { cue in
            let engineText = normalized(cue.text)
                .trimmingCharacters(in: .whitespaces)
            guard engineText.count >= 2 else { return false }
            if engineText == fallbackText { return true }
            // One side may carry an extra line (split /
            // merged cue); containment of a substantial
            // text is still the same dialogue.
            return min(engineText.count,
                       fallbackText.count) >= 8
                && (engineText.contains(fallbackText)
                    || fallbackText.contains(engineText))
        }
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

    /// Intrinsic plausibility vs the known runtime: cue
    /// density, last cue vs duration, first cue, cue lengths.
    static func sanityScore(cues: [SubtitleCueTiming],
                            duration: Double) -> Double {
        guard cues.count >= 10 else { return -500 }
        var score = 0.0
        if duration > 120 {
            let perMinute = Double(cues.count)
                / (duration / 60)
            if perMinute >= 4 && perMinute <= 32 {
                score += 25
            } else if perMinute < 2 || perMinute > 45 {
                score -= 35
            }
            if let last = cues.last {
                let diff = last.end - duration
                if diff >= -300 && diff <= 60 {
                    score += 35
                } else if last.end < duration * 0.55 {
                    score -= 70
                } else if diff > 240 {
                    score -= 60
                } else {
                    score -= 15
                }
            }
        }
        if let first = cues.first, first.start > 900 {
            score -= 20
        }
        let durations = cues.map { $0.end - $0.start }
            .sorted()
        let median = durations[durations.count / 2]
        if median >= 0.7 && median <= 8 {
            score += 10
        } else {
            score -= 15
        }
        return score
    }

    /// Cross-correlation vs a reference file (build 54).
    /// The old nearest-cue vote could not measure an
    /// offset at all: in dense dialogue a cue shifted
    /// by 2 s votes for its neighbour and reads ~0, so
    /// wrong files "synced" and right files failed.
    /// Here every offset on a ±20 s grid (0.1 s step)
    /// is scored by onset matches within ±0.45 s; the
    /// peak must stand out from the second peak and
    /// the chance background, matching is one-to-one,
    /// and coverage counts BOTH sides (candidate cues
    /// inside the reference window, and reference
    /// cues), so split/merged translations pass while
    /// truncated, different-cut, fps-drifted and
    /// wrong-episode files fail. Simulation-verified
    /// before shipping (0, ±2, +3.2, -7, split, merged,
    /// different cut, wrong dense, truncated, fps).
    /// Returns gated score, offset at `playhead`
    /// (constant; slope is always 1 — drift beyond
    /// the correction cap fails honestly), span, pairs.
    static func correlate(
        candidate: [SubtitleCueTiming],
        reference: [SubtitleCueTiming],
        playhead: Double,
        windowReference: Bool = false
    ) -> (score: Double, offset: Double, slope: Double,
          span: Double, pairs: Int)? {
        // Build 55: an embedded-English WINDOW reference
        // is a harvested slice, not a full file — 12+
        // cues can measure when prominence, background
        // and quarter-coverage gates below all pass.
        guard candidate.count >= 20,
              reference.count >= (windowReference ? 12 : 20)
        else { return nil }
        let candOnsets = candidate.map(\.start).sorted()
        let refOnsets = reference.map(\.start).sorted()
        guard let refFirst = refOnsets.first,
              let refLast = refOnsets.last else { return nil }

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

        // All candidate−reference differences within the
        // grid range, sorted for window counting.
        var diffs: [Double] = []
        for onset in candOnsets {
            let lo = lowerBound(refOnsets, onset - 20.45)
            let hi = lowerBound(refOnsets, onset + 20.45)
            for index in lo..<hi {
                diffs.append(onset - refOnsets[index])
            }
        }
        guard !diffs.isEmpty else { return nil }
        diffs.sort()
        var counts: [Int] = []
        counts.reserveCapacity(401)
        for step in -200...200 {
            let offset = Double(step) / 10
            let lo = lowerBound(diffs, offset - 0.45)
            let hi = lowerBound(diffs, offset + 0.450001)
            counts.append(hi - lo)
        }
        guard let peak = counts.max(), peak > 0
        else { return nil }
        // Earliest near-equal peak: a split translation
        // peaks at the true onset and again ~1 s later
        // (second half-cue); the first is the truth.
        // Earliest near-peak ONLY within 1.5 s of the
        // true peak (split-cue plateau); an unbounded
        // earliest search let a spurious far peak win
        // and prominence then rejected a correct file.
        let peakStep = (-200...200).max {
            counts[$0 + 200] < counts[$1 + 200]
        } ?? 0
        var bestStep = peakStep
        for step in max(-200, peakStep - 15)...peakStep
        where Double(counts[step + 200])
            >= 0.92 * Double(peak) {
            bestStep = step
            break
        }
        let roughOffset = Double(bestStep) / 10
        var secondPeak = 0
        var farCounts: [Int] = []
        for step in -200...200
        where abs(Double(step) / 10 - roughOffset) > 2.5 {
            secondPeak = max(secondPeak, counts[step + 200])
            farCounts.append(counts[step + 200])
        }
        farCounts.sort()
        let background = farCounts.isEmpty
            ? 0 : farCounts[farCounts.count / 2]
        let bestCount = counts[bestStep + 200]
        let prominence = Double(bestCount)
            / Double(max(secondPeak, 1))
        let backgroundRatio = Double(bestCount)
            / Double(max(background, 1))

        // One-to-one matched pairs at an offset.
        func matchedPairs(at offset: Double)
            -> [(ref: Double, cand: Double)] {
            var used = [Bool](repeating: false,
                               count: refOnsets.count)
            var pairs: [(ref: Double, cand: Double)] = []
            for onset in candOnsets {
                let centre = lowerBound(
                    refOnsets, onset - offset)
                var bestIndex: Int? = nil
                var bestDistance = Double.greatestFiniteMagnitude
                let from = max(0, centre - 3)
                let to = min(refOnsets.count, centre + 4)
                if from < to {
                    for index in from..<to where !used[index] {
                        let distance = abs(
                            onset - (refOnsets[index] + offset))
                        if distance <= 0.45,
                           distance < bestDistance {
                            bestDistance = distance
                            bestIndex = index
                        }
                    }
                }
                if let bestIndex {
                    used[bestIndex] = true
                    pairs.append((refOnsets[bestIndex], onset))
                }
            }
            return pairs
        }
        // Build 60: a harvested window holds far fewer
        // reference cues than a full file, and a merged
        // translation matches only a fraction of them —
        // 8 one-to-one pairs at a prominent peak (the
        // prominence/background/quarter gates below)
        // is the window floor. Simulation: aligned
        // merged files pass, wrong-cut/wrong-episode/
        // random files still cap at 0.34. Full external
        // references keep the 12-pair floor here and
        // the strict 25/240 usable gate.
        let pairsFloor = windowReference ? 8 : 12
        var pairs = matchedPairs(at: roughOffset)
        guard pairs.count >= pairsFloor else { return nil }
        let matchedDiffs = pairs.map { $0.cand - $0.ref }
            .sorted()
        var medianOffset = matchedDiffs[matchedDiffs.count / 2]
        pairs = matchedPairs(at: medianOffset)
        guard pairs.count >= pairsFloor else { return nil }

        // Two-parameter fit (offset + slope): a constant
        // offset cannot hold an fps-drifted file (24 vs
        // 23.976 drifts 2.7 s over an episode, invisible
        // in a short window). Regress cand on ref over
        // the matched pairs; a real slope re-matches with
        // the predicted offset per cue, then refits.
        // Slope is only trusted over a wide span.
        func fit(_ pairs: [(ref: Double, cand: Double)])
            -> (intercept: Double, slope: Double) {
            let n = Double(pairs.count)
            guard n >= 2 else { return (medianOffset, 1) }
            let meanRef = pairs.map(\.ref).reduce(0, +) / n
            let meanCand = pairs.map(\.cand).reduce(0, +) / n
            var numerator = 0.0
            var denominator = 0.0
            for pair in pairs {
                numerator += (pair.ref - meanRef)
                    * (pair.cand - meanCand)
                denominator += (pair.ref - meanRef)
                    * (pair.ref - meanRef)
            }
            guard denominator > 0 else {
                return (medianOffset, 1)
            }
            let slope = numerator / denominator
            return (meanCand - slope * meanRef, slope)
        }
        var slope = 1.0
        let pairSpan = (pairs.last?.ref ?? 0)
            - (pairs.first?.ref ?? 0)
        if pairSpan >= 600, pairs.count >= 50 {
            let first = fit(pairs)
            if abs(first.slope - 1) > 0.0003,
               abs(first.slope - 1) <= 0.05 {
                // Re-match against predicted timings.
                var used = [Bool](repeating: false,
                                   count: refOnsets.count)
                var rematched: [(ref: Double, cand: Double)] = []
                for onset in candOnsets {
                    let expectedRef = (onset - first.intercept)
                        / first.slope
                    let centre = lowerBound(refOnsets, expectedRef)
                    var bestIndex: Int? = nil
                    var bestDistance = Double.greatestFiniteMagnitude
                    let from = max(0, centre - 3)
                    let to = min(refOnsets.count, centre + 4)
                    if from < to {
                        for index in from..<to where !used[index] {
                            let distance = abs(
                                onset - (first.intercept
                                    + first.slope * refOnsets[index]))
                            if distance <= 0.45,
                               distance < bestDistance {
                                bestDistance = distance
                                bestIndex = index
                            }
                        }
                    }
                    if let bestIndex {
                        used[bestIndex] = true
                        rematched.append(
                            (refOnsets[bestIndex], onset))
                    }
                }
                if rematched.count >= pairs.count {
                    let second = fit(rematched)
                    if abs(second.slope - 1) > 0.0003,
                       abs(second.slope - 1) <= 0.05 {
                        pairs = rematched
                        slope = second.slope
                        medianOffset = second.intercept
                            + (second.slope - 1) * playhead
                    }
                }
            }
        }

        // Two-sided coverage; candidate denominator is
        // only the cues inside the reference window, so
        // an embedded-English window reference measures
        // fairly against a full-length candidate.
        let candidateInWindow = candOnsets.filter {
            $0 >= refFirst - 20 && $0 <= refLast + 20
        }.count
        let candidateCoverage = Double(pairs.count)
            / Double(max(candidateInWindow, 1))
        let referenceCoverage = Double(pairs.count)
            / Double(refOnsets.count)
        let harmonicScore = candidateCoverage
            + referenceCoverage > 0
            ? 2 * candidateCoverage
                * referenceCoverage
                / (candidateCoverage
                    + referenceCoverage)
            : 0
        let rawScore = windowReference
            ? max(referenceCoverage, harmonicScore)
            : harmonicScore
        let windowSpan = refLast - refFirst
        func quarterCoverage(
            _ from: Double, _ to: Double) -> Double {
            let denominator = refOnsets.filter {
                $0 >= from && $0 < to
            }.count
            guard denominator > 0 else { return 1 }
            let matched = pairs.filter {
                $0.ref >= from && $0.ref < to
            }.count
            return Double(matched) / Double(denominator)
        }
        // Segment consistency for BOTH reference kinds:
        // a different cut (scene inserted/deleted midway)
        // matches one side at a constant offset and must
        // not pass on majority coverage. Each third of a
        // wide reference must hold real coverage.
        let segmentsOK: Bool = {
            guard windowSpan >= 600 else { return true }
            for third in 0..<3 {
                let from = refFirst
                    + windowSpan * Double(third) / 3
                let to = refFirst
                    + windowSpan * Double(third + 1) / 3
                let denominator = refOnsets.filter {
                    $0 >= from && $0 < to
                }.count
                if denominator >= 20,
                   quarterCoverage(from, to + 1) < 0.25 {
                    return false
                }
            }
            return true
        }()
        let quartersOK = segmentsOK
            && (!windowReference
                || (quarterCoverage(
                        refFirst, refFirst + windowSpan / 4)
                        >= 0.30
                    && quarterCoverage(
                        refFirst + 3 * windowSpan / 4,
                        refLast + 1) >= 0.30))
        let score = prominence >= 1.35
            && backgroundRatio >= 1.8 && quartersOK
            ? rawScore : min(rawScore, 0.34)
        let span = (pairs.last?.ref ?? 0)
            - (pairs.first?.ref ?? 0)
        return (min(max(score, 0), 1), medianOffset,
                slope, max(span, 0), pairs.count)
    }
}

/// The ONE custom subtitle picker (build 44, items
/// 5+6+7b), serving both the below-bar subtitle button
/// and the subtitle-file panel. Replaces both system
/// Menus, which had no initial focus (always landed on
/// the first row, checkmark was visual only) and whose
/// anchors rebuilt under the presented menu on every
/// 1 s clock tick. Here focus is bound to the selected
/// row's identity and scrolled to it on open; content
/// is the frozen snapshot (Equatable on the snapshot
/// only, so clock-driven host redraws skip this view
/// entirely); Back/Menu closes and the host returns
/// focus to the subtitle button that opened it.
/// Arabic only by default (embedded Arabic, then
/// add-on Arabic; unknown-language embedded rows are
/// shown too — they may be Arabic; the active row is
/// always shown), «إظهار كل اللغات» at the bottom
/// always toggles the full list, and the no-Arabic
/// guard shows everything with a notice. Build 47:
/// the snapshot puts the one actually active file
/// first (sole «الحالية»/checkmark) and selects it,
/// so the focus claim below lands the cursor on it.
struct SubtitlePickerView: View, Equatable {
    var snapshot: SubtitlePickerSnapshot
    var onSelect: (SubtitlePickerEntry) -> Void
    var onClose: () -> Void

    static func == (lhs: SubtitlePickerView,
                    rhs: SubtitlePickerView) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    @State private var showAll = false
    @FocusState private var focusedID: String?
    /// Focus-claim bookkeeping (build 45, item 6): once
    /// focus has LANDED on the selected row, a later
    /// move away is the viewer's and retries stop;
    /// before landing, a competing initial focus (first
    /// row) must not count as the viewer moving.
    @State private var didLandOnSelected = false
    @State private var userMovedFocus = false

    private var visibleEntries: [SubtitlePickerEntry] {
        if showAll || snapshot.noArabicFound {
            return snapshot.entries
        }
        return snapshot.entries.filter { entry in
            entry.kind == .automatic || entry.kind == .off
                || entry.isArabic || entry.isActive
                || entry.id == snapshot.selectedID
                || (entry.kind == .embedded
                    && entry.isUnknownLanguage)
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
                                     : (entry.section.isEmpty
                                         ? snapshot.labels
                                             .addonSection
                                         : entry.section))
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
                    // Land on the selected row, scrolled
                    // to it — never the first row. One
                    // async claim lost to LazyVStack
                    // realization / competing initial
                    // focus, so retry at 0/150/400/800 ms
                    // until landed, unless the viewer has
                    // moved focus after landing.
                    for delayMs in [0, 150, 250, 400] {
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
                    if newValue == snapshot.selectedID {
                        didLandOnSelected = true
                    } else if didLandOnSelected,
                              newValue != nil {
                        userMovedFocus = true
                    } else if newValue == nil,
                              didLandOnSelected {
                        // Focus trap (build 50, item 10):
                        // escape to the timeline behind
                        // reclaims the selected row; only
                        // Back/close leaves the picker.
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.15) {
                            if focusedID == nil {
                                focusedID =
                                    snapshot.selectedID
                            }
                        }
                    }
                }
            }
            Button {
                showAll.toggle()
            } label: {
                Label(showAll
                      ? snapshot.labels.showArabicOnly
                      : snapshot.labels.showAll,
                      systemImage: showAll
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
            .focused($focusedID, equals: "__showAll__")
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
        // No defaultFocus (build 45, item 6): it
        // competed with the selected-row claim above
        // and could land the cursor on the first row.
        .onExitCommand { onClose() }
    }

    /// Section header above the first visible row of
    /// each file section. The promoted active file
    /// sits above both sections (its «الحالية» tag
    /// identifies it), so it gets no header and does
    /// not suppress its own section's header below.
    private func showsSectionHeader(
        _ entry: SubtitlePickerEntry) -> Bool {
        guard entry.kind == .embedded
                || entry.kind == .addon else {
            return false
        }
        return visibleEntries.first {
            $0.kind == entry.kind
                && $0.section == entry.section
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
    @FocusState private var subtitlePanelFocused: Bool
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
    // message (build 43, item 9): checking first, then
    // synced ONLY after a strong match with the offset
    // actually applied, else unverified + manual offer.
    enum SubtitleSyncToast: Equatable {
        case checking
        case synced(offsetMs: Int)
        /// Embedded track active (item 7a): same release
        /// as the video, nothing measured — say so
        /// honestly instead of claiming a verified sync.
        case embedded
        case failed
        /// Fast (AVKit) engine cannot apply an offset;
        /// say so instead of claiming sync.
        case offsetUnsupported
    }
    @State private var subtitleToast: SubtitleSyncToast? = nil
    /// Build 55 diagnostic code appended to a failed
    /// sync toast (REFSPAN/DL0/WEAK/…) so a device
    /// screenshot names the exact gate that failed.
    @State private var subtitleSyncReason: String? = nil
    @State private var subtitleToastTask: Task<Void, Never>?
    @State private var sourceChangedToast = false
    @State private var subtitleSyncAttempted = false
    @State private var embeddedSubtitleLabels: [String] = []
    /// Active-track cues reported by remux, shifted to
    /// the playback timeline (build 62): duplicate
    /// suppression for the host fallback overlay.
    @State private var activeEngineCues:
        [HostSubtitleCue] = []
    /// Build 62 display guarantee: host-downloaded text
    /// cues for the selected add-on file (manual choice
    /// or automatic provisional/winner), rendered by
    /// the host when the engine shows no cue for it.
    /// This bypasses the engine's external-track fetch /
    /// track-name matching / active-but-cueless wedge:
    /// REF0 (no timing reference) can no longer mean
    /// "no subtitle on screen".
    @State private var fallbackSubtitleCues:
        [HostSubtitleCue] = []
    @State private var fallbackSubtitleURL: String?
    @State private var fallbackSubtitleTask:
        Task<Void, Never>?
    /// Playback generation the claimed fallback URL /
    /// in-flight download belongs to. A generation
    /// bump (engine switch/failure/retry) used to
    /// strand the download: its completion guard
    /// failed, yet the URL stayed claimed so every
    /// later refresh was a no-op and no fallback cues
    /// ever arrived on the new engine.
    @State private var fallbackSubtitleGeneration = -1
    /// Embedded-English cue timings harvested via the
    /// engine's secondary track (build 54): the primary
    /// timing reference for add-on sync, same release
    /// as the video by construction. Never displayed.
    @State private var embeddedEnglishCues:
        [SubtitleCueTiming] = []
    @State private var activeSubtitleLabel: String?
    @State private var subtitleSelectionName: String?
    @State private var subtitleSelectionNonce: Int = 0
    @State private var chosenSubtitleURL: String?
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
    /// Remembered embedded pick carried from DetailView;
    /// cleared by any explicit new choice.
    @State private var rememberedEmbeddedLabel: String? = nil
    /// Source identity the current offset belongs to
    /// (item 7a): a manual adjustment for THIS source
    /// survives re-syncs; any other source starts at
    /// its own exact saved entry or zero.
    @State private var subtitleOffsetSourceKey: String? = nil
    /// Verified drift correction (item 7a): rate =
    /// slope-1, anchored at the playhead where the
    /// offset was measured. Zero unless a strong,
    /// wide-span correlation proved drift.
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
    @FocusState private var subtitleFileMenuFocused: Bool
    @FocusState private var subtitleAddonMenuFocused: Bool
    @FocusState private var subtitleVerifyFocused: Bool
    /// Background best-subtitle verification (item 2); separate
    /// from subtitleSyncTask so the provisional pick + toast
    /// never wait on downloads.
    @State private var subtitleVerificationTask: Task<Void, Never>?
    /// Build 60: background re-assert of a manually
    /// chosen file until the engine reports it active
    /// (~60 s). Display only — it never shows a toast
    /// and never discards the viewer's choice.
    @State private var subtitleReassertTask: Task<Void, Never>?
    /// User adjusted the subtitle offset by hand this session:
    /// pipeline auto-offset must not fight them, and the value
    /// is learned per release group (item 2d).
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
                    preferredSubtitleLanguage:
                        store.settings.preferredSubtitleLanguage,
                    subtitlesSuppressed: subtitleManuallyOff
                        || chosenSubtitleURL != nil
                        || rememberedEmbeddedLabel != nil,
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
                    subtitleOffsetMs: subtitleOffsetMs,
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
                    subtitleDriftRate: subtitleDriftRate,
                    subtitleDriftAnchorSeconds:
                        subtitleDriftAnchorSeconds,
                    subtitleOffNonce: subtitleOffNonce,
                    subtitlesExplicitlyOff: subtitleManuallyOff,
                    onSubtitleTracks: { labels, active in
                        if embeddedSubtitleLabels != labels {
                            embeddedSubtitleLabels = labels
                        }
                        if activeSubtitleLabel != active {
                            activeSubtitleLabel = active
                        }
                    },
                    onSubtitleCues: { cues in
                        activeEngineCues = cues
                    },
                    onEmbeddedEnglishCues: { timings in
                        embeddedEnglishCues = timings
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
        // Fallback subtitles draw BELOW skip/countdown
        // (build 62 audit), like the engine overlay
        // draws below transport: never cover the pill.
        hostFallbackSubtitleOverlay
        skipSegmentOverlay
        nextEpisodeCountdownOverlay
        subtitleSyncToast
        sourceChangedToastView
        topChromeOverlay
            .opacity(controlsVisible ? 1 : 0)
            .disabled(!controlsVisible)
            .allowsHitTesting(controlsVisible)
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
            engineSurface

            // Invisible focus anchor while chrome is hidden, so any
            // remote press lands somewhere we can react to (show
            // controls) instead of triggering an invisible button.
            if !controlsVisible, activeSkipSegment == nil {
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
        .onChange(of: playerFocus) { focus in
            // Focus trap (build 50, item 10): while the
            // subtitle panel / picker is open, focus
            // landing on the chrome (timeline etc.) is
            // pulled back inside; only Back/close exits.
            if let focus, focus != 11,
               showSubtitlePanel
                || subtitlePickerSnapshot != nil
                || subtitlePickerPending {
                playerFocus = nil
                if showSubtitlePanel {
                    DispatchQueue.main.async {
                        if showSubtitlePanel {
                            if hasArabicEmbeddedSubtitle {
                                subtitleFileMenuFocused = true
                            } else {
                                subtitleAddonMenuFocused = true
                            }
                        }
                    }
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
        .onChange(of: chosenSubtitleURL) { _ in
            refreshFallbackSubtitle()
        }
        .onChange(of: subtitleSelectionName) { _ in
            refreshFallbackSubtitle()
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
                var selected = PlayerEngineSelector.select(
                    for: request.stream,
                    preference: store.settings.playerPreference)
                // Build 60: the native engine cannot
                // attach an add-on subtitle file at all,
                // so a remembered/manual file choice
                // forces remux instead of instantly
                // failing sync with nothing displayed.
                // An explicit native preference in
                // Settings is still respected.
                if selected == .native,
                   store.settings.playerPreference != .native,
                   let preferred = request
                       .preferredSubtitleURL,
                   request.subtitles.contains(
                       where: { $0.url == preferred }) {
                    selected = .remux
                }
                baseEngine = selected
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
            subtitleSelectionName = request.preferredSubtitleTrackName
            // Remembered embedded/off outrank automatic:
            // the handoff used to drop them entirely.
            if request.preferredSubtitleMode == "off" {
                subtitleManuallyOff = true
                chosenSubtitleURL = nil
                subtitleSelectionName = nil
            } else if request.preferredSubtitleMode
                        == "embedded" {
                rememberedEmbeddedLabel =
                    request.preferredEmbeddedLabel
                chosenSubtitleURL = nil
                if let label = rememberedEmbeddedLabel {
                    subtitleSelectionName = label
                }
            }
            // Remembered/manual file: host fallback cues
            // load from the first frame, not after sync.
            refreshFallbackSubtitle()
            // Saved offset (item 7a): ONLY the entry saved
            // for this exact chosen file. No legacy
            // per-video value, no global setting, no
            // learned release-group offset is inherited;
            // an unknown/automatic source starts at zero
            // and the pipeline applies the exact entry
            // (or zero) when the source becomes known.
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
            subtitleToastTask?.cancel()
            subtitleSyncTask?.cancel()
            subtitleVerificationTask?.cancel()
            subtitleReassertTask?.cancel()
            fallbackSubtitleTask?.cancel()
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
            activeEngineCues = []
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
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
        clearMenuOpen()
        flushProgressWrite()
        engineOverride = failed.other
        // Per-engine state resets so the fallback engine gets
        // its own subtitle selection, stats and pause state
        // instead of inheriting the dead engine's.
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        embeddedSubtitleLabels = []
        activeSubtitleLabel = nil
        stats = PlaybackStats()
        isPaused = false
        didHandleEnd = false
        cancelSkipSeekVerification()
        book.pendingSeekTarget = nil
        book.lastProgressTime = nil
        book.lastProgressAt = Date()
        // Dead engine's cues must not suppress the
        // host fallback on the new engine, and the
        // fallback download re-arms for the bumped
        // generation (its old completion guard would
        // have discarded the result).
        activeEngineCues = []
        refreshFallbackSubtitle(force: true)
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
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
        clearMenuOpen()
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        didHandleEnd = false
        isPaused = false
        cancelSkipSeekVerification()
        book.lastProgressAt = Date()
        engineOverride = nil
        activeEngineCues = []
        refreshFallbackSubtitle(force: true)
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
        activeEngineCues = []
        let generation = exitGeneration
        cancelSkipSeekVerification()
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdownTask = nil
        nextEpisodeCountdown = nil
        book.controlsHideTask?.cancel()
        subtitleSyncTask?.cancel()
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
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
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            if showSubtitlePanel {
                // Land on the subtitle-file row itself:
                // focus used to go to the close X and the
                // file/verify rows were unreachable.
                if hasArabicEmbeddedSubtitle {
                                subtitleFileMenuFocused = true
                            } else {
                                subtitleAddonMenuFocused = true
                            }
            }
        }
    }

    private func closeSubtitlePanel(refocus: Bool) {
        guard showSubtitlePanel else { return }
        beginFocusTransition()
        if refocus, engine == .remux {
            // Target set BEFORE the panel unmounts, so
            // the focus engine never picks a geometric
            // (possibly extreme) candidate (build 55).
            playerFocus = 8
            subtitleFileFocusNonce += 1
        }
        showSubtitlePanel = false
        subtitlePanelFocused = false
        if controlsVisible, !isExiting { showControls() }
        focusSkipButtonSoon()
    }

    /// موازنة الترجمة: manual subtitle offset correction
    /// (cap 15 s, item 9). Stamped manual in both the
    /// source-keyed store and the learning store, so
    /// auto-sync never fights it next session.
    private func adjustSubtitleOffset(_ delta: Int) {
        guard activeSubtitleIsAddon else { return }
        // Reset-to-zero from a manual stamp clears the
        // stamp entirely, returning the file to automatic
        // measurement instead of a permanent manual 0.
        if delta == -subtitleOffsetMs, subtitleOffsetMs != 0,
           manualSubtitleOffsetAdjusted {
            subtitleOffsetMs = 0
            manualSubtitleOffsetAdjusted = false
            subtitleDriftRate = 0
            SubtitleOffsetStore.clear(
                key: currentSubtitleSourceKey())
            persistOffsets()
            return
        }
        subtitleOffsetMs = SubtitleOffsetStore.clamped(
            subtitleOffsetMs + delta)
        manualSubtitleOffsetAdjusted = true
        subtitleOffsetSourceKey = currentSubtitleSourceKey()
        let activeFile = request.subtitles.first {
            $0.url == chosenSubtitleURL
                || $0.trackName == subtitleSelectionName
        }
        // Source/token preference only (item 7a): the
        // learned store must not carry an offset into
        // another source or session. The manual stamp
        // itself lives in the source-keyed store below.
        SubtitleLearningStore.record(
            groupKey: SubtitleLearningStore.groupKey(
                metaID: request.metaID,
                stream: request.stream),
            subtitle: activeFile,
            offsetMs: nil)
        SubtitleOffsetStore.record(
            key: currentSubtitleSourceKey(),
            offsetMs: subtitleOffsetMs, manual: true)
        persistOffsets()
    }

    /// Source identity of the subtitle currently in play
    /// (item 9): chosen/active external file by source +
    /// tokens, else the embedded label, else the release
    /// group. Never a raw URL.
    private func currentSubtitleSourceKey() -> String {
        if let file = request.subtitles.first(where: {
            $0.url == chosenSubtitleURL
                || $0.trackName == subtitleSelectionName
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
        return (request.metaID ?? request.videoID)
            + "|auto|" + SubtitleLearningStore.groupKey(
                metaID: request.metaID,
                stream: request.stream)
    }

    /// Offset on source switch (item 7a): ZERO, except
    /// the entry saved for that exact source. The legacy
    /// per-video value, the global setting and the
    /// learned release-group offset never seed a source
    /// again — that inheritance was the "sync says done
    /// but the delay stayed / moved" bug. A manual
    /// adjustment made this session for the SAME source
    /// identity stands (re-sync must not fight it), and
    /// the manual per-source stamp is preserved in the
    /// store either way.
    private func resetSubtitleOffset(
        external subtitle: AddonSubtitle) {
        applyExactSourceOffset(
            key: SubtitleOffsetStore.sourceKey(
                metaID: request.metaID,
                videoID: request.videoID,
                subtitle: subtitle),
            allowAutoEntry: true)
    }

    /// Embedded tracks never inherit an offset (item
    /// 7a): only this exact track's own manual stamp
    /// applies; an auto entry, legacy, global or
    /// learned value never does.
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

    private func applyExactSourceOffset(
        key: String, allowAutoEntry: Bool) {
        if key == subtitleOffsetSourceKey,
           manualSubtitleOffsetAdjusted {
            // Same source, viewer's hand on it: keep the
            // session value (and any verified drift).
            return
        }
        let entry = SubtitleOffsetStore.entry(for: key)
        if let entry, entry.manual || allowAutoEntry {
            subtitleOffsetMs = SubtitleOffsetStore.clamped(
                entry.offsetMs)
            manualSubtitleOffsetAdjusted = entry.manual
        } else {
            subtitleOffsetMs = 0
            manualSubtitleOffsetAdjusted = false
        }
        subtitleOffsetSourceKey = key
        subtitleDriftRate = 0
        persistOffsets()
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


    // MARK: Subtitle sync (مزامنة الترجمة)
    //
    // Best-subtitle pipeline (item 2, see
    // BestSubtitlePipeline): manual/remembered file first,
    // then embedded preferred (non-SDH/forced), then scored
    // external provisional + background timing verification
    // with at most one swap and auto-offset. Success is
    // never claimed for a wrong-language fallback track.

    /// Single managed sync task: a new request cancels the old,
    /// and fallback/exit/disappear cancel it (generation guard
    /// inside syncSubtitles covers tasks already past cancel).
    private func startSubtitleSync(
        explicitEmbeddedLabel: String? = nil
    ) {
        // «مزامنة الآن» and every sync (re)start also
        // force-refreshes the host fallback: a prior
        // failed/empty download retries here instead
        // of staying claimed-and-empty.
        refreshFallbackSubtitle(force: true)
        subtitleSyncTask?.cancel()
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
        let generation = playbackGeneration
        subtitleSyncTask = Task {
            // Auto-sync is deferred while the picker is
            // open (item 5): its snapshot/selection must
            // not change under the viewer's focus. A
            // picker selection closes the picker first,
            // so its own sync never waits.
            guard await waitForSubtitlePickerClosed(
                generation: generation) else { return }
            await syncSubtitles(
                explicitEmbeddedLabel: explicitEmbeddedLabel,
                generation: generation)
        }
    }

    /// Remember the last chosen/tested subtitle entry
    /// (build 45, item 6) so the picker cursor stands
    /// on it when nothing is currently active.
    private func noteLastTestedSubtitle(
        url: String?, label: String?) {
        if let url { book.lastTestedSubtitleURL = url }
        if let label {
            book.lastTestedSubtitleLabel = label
        }
    }

    /// Automatic subtitle synchronization on playback
    /// start, and manual re-sync from the player subtitle
    /// menu. Two-stage honest message (build 43, item 9):
    /// «جارٍ التحقق» first; «تمت المزامنة» ONLY after a
    /// strong match with the offset actually applied;
    /// otherwise «ما قدرنا نتحقق» with manual offset
    /// offered. Verification runs on every path —
    /// embedded, manual file, and the fast engine (which
    /// must apply the offset or say it cannot).
    private func syncSubtitles(
        explicitEmbeddedLabel: String? = nil,
        generation: Int? = nil
    ) async {
        let explicitEmbeddedLabel = explicitEmbeddedLabel
            ?? (chosenSubtitleURL == nil
                ? rememberedEmbeddedLabel : nil)
        let generation = generation ?? playbackGeneration
        guard !request.isTrailer, !Task.isCancelled,
              generation == playbackGeneration else { return }
        // Build 56: manual-off outranks every automatic
        // layer; a fallback re-entry or «مزامنة الآن»
        // must never re-pick a track the viewer turned
        // off. An explicit embedded pick clears the flag.
        if explicitEmbeddedLabel == nil,
           subtitleManuallyOff { return }
        if explicitEmbeddedLabel == nil,
           (chosenSubtitleURL != nil
            || !hasArabicEmbeddedSubtitle) {
            showSubtitleToast(.checking)
        }
        persistOffsets()
        subtitleSyncReason = nil
        let language = store.settings.preferredSubtitleLanguage
        // Nil outcome = background verification still
        // running; it sets the final toast itself.
        var outcome: SubtitleSyncToast? = .failed

        switch engine {
        case .remux:
            outcome = await syncRemuxSubtitles(
                language: language,
                explicitEmbeddedLabel: explicitEmbeddedLabel,
                generation: generation)
        case .native:
            // Fast engine: external files cannot attach
            // and AVPlayer has no subtitle-offset API.
            // Verify the embedded track actually selected;
            // a nonzero offset is reported as unapplied,
            // never claimed as synced.
            if explicitEmbeddedLabel == nil,
               let chosenURL = chosenSubtitleURL,
               let chosen = request.subtitles.first(
                   where: { $0.url == chosenURL }) {
                // Manual/remembered add-on file on the
                // fast engine (forced-native or fallback):
                // AVKit cannot attach it, so the host
                // fallback is the display — clear any
                // embedded track AVKit would draw under
                // it, keep this file's stored offset
                // (the fallback applies it), and report
                // honestly unmeasured, never synced.
                subtitleSelectionName = chosen.trackName
                resetSubtitleOffset(external: chosen)
                await nativeController
                    .clearEmbeddedSubtitles()
                guard generation == playbackGeneration,
                      !Task.isCancelled else { return }
                refreshFallbackSubtitle(force: true)
                subtitleSyncReason = "REF0 HOST"
                outcome = .failed
            } else {
                let selected = await nativeController
                    .syncEmbeddedSubtitles(
                        preferredLanguage: language,
                        label: explicitEmbeddedLabel)
                embeddedSubtitleLabels = await nativeController
                    .embeddedSubtitleLabels()
                if !selected {
                    if explicitEmbeddedLabel == nil {
                        // No embedded preferred track:
                        // automatic add-on provisional +
                        // host fallback (build 62 audit)
                        // instead of no subtitle at all
                        // on the fast engine. Manual-off
                        // already returned above; a
                        // manual file took the branch
                        // above; embedded preferred took
                        // the else below.
                        outcome = await
                            syncNativeAddonProvisional(
                                language: language,
                                generation: generation)
                    } else {
                        outcome = .failed
                    }
                } else {
                    if explicitEmbeddedLabel == nil {
                        // Embedded preferred wins over
                        // any earlier add-on provisional:
                        // its fallback must not draw
                        // over the embedded track.
                        subtitleSelectionName = nil
                        clearFallbackSubtitle()
                    }
                    // Embedded: no inherited offset ever
                    // (item 7a) — only this track's own
                    // manual stamp, which the fast engine
                    // cannot apply and must say so. With
                    // no stamp the honest message is
                    // "embedded, no sync needed", never a
                    // measured-sync claim.
                    if let explicitEmbeddedLabel {
                        resetSubtitleOffset(
                            embeddedLabel:
                                explicitEmbeddedLabel)
                        activeSubtitleLabel =
                            explicitEmbeddedLabel
                        noteLastTestedSubtitle(
                            url: nil,
                            label: explicitEmbeddedLabel)
                    } else {
                        resetSubtitleOffsetToZero()
                    }
                    outcome = subtitleOffsetMs != 0
                        ? .offsetUnsupported : .embedded
                }
            }
        }
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        // Build 60: a failed sync zeroes the AUTO
        // offset — a stale value from an earlier source
        // must not ride on a subtitle that just failed
        // verification. The viewer's manual stamp is
        // never zeroed here. Build 62 audit: a
        // NON-measurement failure with an add-on
        // selection/fallback in play (native REF0 HOST,
        // no reference) must not erase that file's
        // stored verified offset from the live value
        // either — nothing was measured against it.
        if outcome == .failed,
           !manualSubtitleOffsetAdjusted,
           fallbackTargetSubtitle == nil {
            subtitleOffsetMs = 0
            subtitleDriftRate = 0
            persistOffsets()
        }
        if let outcome {
            showSubtitleToast(outcome)
        }
    }

    /// Automatic add-on provisional on the fast
    /// (native/AVKit) engine (build 62 audit): no
    /// embedded preferred track exists, so rank the
    /// add-on files exactly as the remux automatic
    /// layer does, name candidate 1 as the selection
    /// (the host fallback target), clear AVKit's
    /// embedded selection so nothing draws under the
    /// fallback, and load the fallback cues. No
    /// timing measurement is possible here, so the
    /// honest outcome is failed/REF0 HOST with the
    /// file's stored offset kept — display is the
    /// guarantee, sync is never claimed.
    private func syncNativeAddonProvisional(
        language: String, generation: Int
    ) async -> SubtitleSyncToast {
        let language = language == "original"
            ? "ar" : language
        let groupKey = SubtitleLearningStore.groupKey(
            metaID: request.metaID, stream: request.stream)
        let learned = SubtitleLearningStore.learning(
            for: groupKey)
        let candidates = await BestSubtitlePipeline
            .rankedCandidates(
                subtitles: request.subtitles,
                stream: request.stream, learned: learned,
                language: language)
        guard let provisional = candidates.first,
              generation == playbackGeneration,
              !Task.isCancelled, !subtitleManuallyOff,
              chosenSubtitleURL == nil, !isExiting
        else { return .failed }
        subtitleSelectionName =
            provisional.subtitle.trackName
        subtitleSelectionNonce += 1
        resetSubtitleOffset(
            external: provisional.subtitle)
        await nativeController.clearEmbeddedSubtitles()
        guard generation == playbackGeneration,
              !Task.isCancelled else { return .failed }
        refreshFallbackSubtitle(force: true)
        subtitleSyncReason = "REF0 HOST"
        return .failed
    }

    /// Best-subtitle pipeline, remux path. Layers:
    /// explicit/manual choice wins; then embedded
    /// preferred (non-SDH/forced); then scored external
    /// provisional, selected immediately, with background
    /// verification (download/parse/correlate) that may
    /// swap at most once inside its time cap. Returns the
    /// final toast state, or nil while verification is
    /// still running (it reports the final state).
    /// Playback is never delayed by any of this.
    private func syncRemuxSubtitles(
        language: String,
        explicitEmbeddedLabel: String?,
        generation: Int
    ) async -> SubtitleSyncToast? {
        if let explicitEmbeddedLabel {
            subtitleSelectionName = explicitEmbeddedLabel
            subtitleSelectionNonce += 1
            resetSubtitleOffset(
                embeddedLabel: explicitEmbeddedLabel)
            let active = await waitForActiveSubtitle(
                matching: explicitEmbeddedLabel)
            if active {
                noteLastTestedSubtitle(
                    url: nil, label: explicitEmbeddedLabel)
            }
            guard active else { return .failed }
            return await measureEmbeddedSubtitle(
                label: explicitEmbeddedLabel,
                generation: generation)
        }
        // Manual / remembered file: the user's choice
        // outranks every automatic layer, but it is still
        // VERIFIED (item 9) — timing correlated when a
        // reference exists, and no sync claim until the
        // engine reports the track active (that gate is
        // inside verification, at verdict time).
        // Build 60: a slow activation NEVER discards the
        // choice and never falls through to the automatic
        // layers over it — that discard was the display
        // loss. Verification starts immediately and a
        // background task re-asserts the selection to
        // the engine for ~60 s; whenever the engine
        // activates the track, it displays.
        if let chosenURL = chosenSubtitleURL {
            guard let chosen = request.subtitles.first(
                where: { $0.url == chosenURL }) else {
                // Remembered file is no longer offered
                // for this title at all: only then is
                // the stale choice cleared, so the
                // automatic layers are not blocked by a
                // file that does not exist here.
                self.chosenSubtitleURL = nil
                return await syncRemuxSubtitlesAutomatic(
                    language: language,
                    generation: generation)
            }
            subtitleSelectionName = chosen.trackName
            subtitleSelectionNonce += 1
            resetSubtitleOffset(external: chosen)
            let analysis = SubtitleCandidateAnalysis(
                subtitle: chosen, metadataScore: 0)
            subtitleVerificationTask?.cancel()
            subtitleVerificationTask = Task {
                await verifySubtitleCandidates(
                    [analysis], provisional: chosen,
                    language: language,
                    generation: generation,
                    allowSwap: false)
            }
            subtitleReassertTask?.cancel()
            subtitleReassertTask = Task {
                await reassertManualSubtitle(
                    chosen, generation: generation)
            }
            return nil
        }
        return await syncRemuxSubtitlesAutomatic(
            language: language, generation: generation)
    }

    /// Automatic layers of the remux pipeline (embedded
    /// preferred, then scored add-on provisional +
    /// background verification). Split out in build 60
    /// so the manual path above can never fall through
    /// into it over a live manual choice.
    private func syncRemuxSubtitlesAutomatic(
        language: String,
        generation: Int
    ) async -> SubtitleSyncToast? {

        // Build 56: "original" no longer bails before
        // measurement — with no Arabic embedded the
        // player still auto-picks a synced Arabic add-on
        // file. An explicit other language is respected.
        let language = language == "original"
            ? "ar" : language
        // Track labels publish right after load; give them
        // a brief window so layer (a) can see embedded
        // tracks. Longer when there is no external
        // fallback at all.
        let labelWaitPolls = request.subtitles.isEmpty ? 15 : 6
        for _ in 0..<labelWaitPolls
        where embeddedSubtitleLabels.isEmpty {
            if Task.isCancelled
                || generation != playbackGeneration {
                return .failed
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Layer (a): embedded preferred-language, plain
        // over SDH/forced. External files also appear in
        // the label list; exclude them by trackName.
        let externalTrackNames = Set(
            request.subtitles.map(\.trackName))
        func isEmbeddedLabel(_ label: String) -> Bool {
            !externalTrackNames.contains {
                BestSubtitlePipeline
                    .labelLenientlyMatchesTrackName(
                        label, $0)
            }
        }
        let embeddedPreferred = embeddedSubtitleLabels.filter {
            isEmbeddedLabel($0)
                && wamdaLanguageMatches($0, preferred: language)
        }
        if let plain = embeddedPreferred.first(where: {
            !BestSubtitlePipeline.isSDHOrForced($0)
        }) {
            subtitleSelectionName = plain
            subtitleSelectionNonce += 1
            if await waitForActiveSubtitle(matching: plain) {
                resetSubtitleOffset(embeddedLabel: plain)
                noteLastTestedSubtitle(url: nil, label: plain)
                return await measureEmbeddedSubtitle(
                    label: plain, generation: generation)
            }
            // Embedded selection did not take: fall
            // through to the external pipeline.
        }

        // Layer (b): score external preferred-language files.
        let groupKey = SubtitleLearningStore.groupKey(
            metaID: request.metaID, stream: request.stream)
        let learned = SubtitleLearningStore.learning(
            for: groupKey)
        let candidates = await BestSubtitlePipeline
            .rankedCandidates(
                subtitles: request.subtitles,
                stream: request.stream, learned: learned,
                language: language)

        guard let provisional = candidates.first else {
            // No external file: SDH/forced embedded is
            // better than nothing, then whatever preferred
            // EMBEDDED track the engine already made
            // active. An active external track here was
            // never verified, so it does not claim sync.
            if let fallback = embeddedPreferred.first {
                subtitleSelectionName = fallback
                subtitleSelectionNonce += 1
                let active = await waitForActiveSubtitle(
                    matching: fallback)
                if active {
                    resetSubtitleOffset(
                        embeddedLabel: fallback)
                    noteLastTestedSubtitle(
                        url: nil, label: fallback)
                }
                guard active else { return .failed }
                return await measureEmbeddedSubtitle(
                    label: fallback, generation: generation)
            }
            if let activeSubtitleLabel,
               isEmbeddedLabel(activeSubtitleLabel),
               wamdaLanguageMatches(activeSubtitleLabel,
                                    preferred: language) {
                resetSubtitleOffset(
                    embeddedLabel: activeSubtitleLabel)
                noteLastTestedSubtitle(
                    url: nil, label: activeSubtitleLabel)
                return await measureEmbeddedSubtitle(
                    label: activeSubtitleLabel,
                    generation: generation)
            }
            return .failed
        }

        // Candidate 1 is provisional IMMEDIATELY
        // (build 62 audit): the old loop gated
        // everything on engine activation — up to
        // ~10 s per candidate over the first 3 — and
        // if none activated it returned failed with
        // verification never running, so no measured
        // swap/offset ever happened and the fallback
        // target was whichever dead candidate was
        // tried last. Now the provisional selection +
        // host fallback load at once, verification
        // over the top 5 starts at once, and an
        // unusable provisional (download/parse dead)
        // swaps to the best usable file among those
        // 5 inside verification — beyond the old
        // first-3 activation gate. Engine activation
        // still happens via the selection nonce; it
        // just no longer blocks display/measurement.
        guard generation == playbackGeneration,
              !Task.isCancelled else { return .failed }
        let activeAddon = provisional.subtitle
        subtitleSelectionName = activeAddon.trackName
        subtitleSelectionNonce += 1
        resetSubtitleOffset(external: activeAddon)
        refreshFallbackSubtitle(force: true)

        // Layer (c) in the background: verify the top
        // files against a timing reference; at most one
        // swap, only inside the cap, never over a manual
        // choice made in the meantime. The final toast
        // comes from verification (nil outcome here).
        subtitleVerificationTask?.cancel()
        let top = Array(candidates.prefix(5))
        subtitleVerificationTask = Task {
            await verifySubtitleCandidates(
                top, provisional: activeAddon,
                language: language, generation: generation,
                allowSwap: true)
        }
        return nil
    }

    /// Embedded subtitles need no balancing (build 53):
    /// they are timed at the source. Confirming the
    /// track is active is the caller's job; no offset
    /// is measured or applied here.
    private func measureEmbeddedSubtitle(
        label: String, generation: Int
    ) async -> SubtitleSyncToast {
        guard generation == playbackGeneration,
              !Task.isCancelled else { return .failed }
        noteLastTestedSubtitle(url: nil, label: label)
        return .embedded
    }

    /// Layer (c): download the top candidates plus up
    /// to two independent English timing references
    /// (release-name matched, SDH/forced excluded) in
    /// parallel, parse cue timings, score sanity +
    /// onset correlation, then keep or swap once.
    /// Auto-offset rules (item 7a): NO offset unless a
    /// truly strong correlation (>= 0.60, raised from
    /// 0.35) AND, where a second usable reference
    /// exists, two-reference agreement on offset and
    /// drift slope. Otherwise the offset is zero (a
    /// measured failure also clears the stale auto
    /// entry for that exact source; a manual stamp is
    /// never touched) and the honest unverified message
    /// shows. Drift-rate correction applies only on a
    /// strong match over a wide span, rate capped.
    /// Honest limit: embedded-English cues / speech
    /// activity are not exposed by AetherEngine, so
    /// without an external reference there is no strong
    /// match to claim.
    private func verifySubtitleCandidates(
        _ candidates: [SubtitleCandidateAnalysis],
        provisional: AddonSubtitle,
        language: String,
        generation: Int,
        allowSwap: Bool
    ) async {
        func finish(_ outcome: SubtitleSyncToast,
                    reason: String? = nil) {
            guard generation == playbackGeneration,
                  !isExiting, !Task.isCancelled,
                  !subtitleManuallyOff else { return }
            subtitleSyncReason =
                outcome == .failed ? reason : nil
            showSubtitleToast(outcome)
        }
        // A MEASURED failure (WEAK/DISAGREE/TRUNC/
        // PARSE/CAP) zeroes the auto offset (live,
        // drift, stored entry): the file was measured
        // and found untrustworthy. The viewer's manual
        // stamp is never touched. `record: false`
        // zeroes only the live value.
        func zeroAutoOffsetOnFailure(record: Bool = true) {
            guard !manualSubtitleOffsetAdjusted else { return }
            subtitleOffsetMs = 0
            subtitleDriftRate = 0
            persistOffsets()
            if record {
                SubtitleOffsetStore.record(
                    key: currentSubtitleSourceKey(),
                    offsetMs: 0, manual: false)
            }
        }
        // Build 62 audit: a NON-measurement failure
        // (REF0 no reference, DL0 download dead, NAME0
        // engine never activated, WEAK0 reference
        // present but no correlation possible) proves
        // nothing about this file's timing, so it must
        // not erase the stored verified auto offset —
        // neither the stored entry (no zero recorded
        // over it) nor the live value resetSubtitle-
        // Offset loaded from it. The host fallback
        // keeps displaying with that offset.
        func preserveAutoOffsetOnNonMeasurement() {
            // Intentionally no state change: live
            // offset/drift and the stored entry stand.
        }
        func isNonMeasurement(_ reason: String?) -> Bool {
            guard let reason else { return false }
            return reason.hasPrefix("REF0")
                || reason.hasPrefix("DL0")
                || reason.hasPrefix("NAME0")
                || reason.hasPrefix("WEAK0")
        }
        let duration = durationSeconds
        let playhead = currentSeconds

        // External English references first (build 60):
        // from the list already fetched, and — only
        // when that list has no English at all, the
        // Arabic-only-addon case — one best-effort
        // re-query of the same subtitle endpoint with
        // an English-preferring client. Add-ons whose
        // config bakes Arabic in still answer Arabic
        // only; then the embedded harvest below is the
        // reference, exactly as before. Knowing whether
        // external references exist also decides how
        // long the harvest wait below needs to be.
        // Build 62 diagnostics: how many English files
        // each list actually contained, so a REF0
        // screenshot distinguishes "no English anywhere"
        // (extEN0/0) from "English existed but could
        // not be measured" (extEN>0).
        func englishCount(
            _ subtitles: [AddonSubtitle]) -> Int {
            subtitles.filter {
                wamdaLanguageMatches($0.lang,
                                     preferred: "en")
                    || wamdaLanguageMatches(
                        BestSubtitlePipeline
                            .candidateText($0),
                        preferred: "en")
            }.count
        }
        let initialEnglishCount = englishCount(
            request.subtitles)
        var fetchedEnglishCount = 0
        var fetchedSubtitles: [AddonSubtitle] = []
        var didFetchEnglish = false
        var references = await BestSubtitlePipeline
            .bestReferences(subtitles: request.subtitles,
                            stream: request.stream)
        if references.isEmpty {
            didFetchEnglish = true
            let fetched = await fetchEnglishReferences()
            fetchedSubtitles = fetched
            fetchedEnglishCount = englishCount(fetched)
            if !fetched.isEmpty {
                // Merge, never replace: English files
                // already in the initial list (gated
                // out above) stay in consideration
                // alongside the re-query's answers.
                var seenURLs = Set<String>()
                let merged = (request.subtitles + fetched)
                    .filter {
                        seenURLs.insert($0.url).inserted
                    }
                references = await BestSubtitlePipeline
                    .bestReferences(subtitles: merged,
                                    stream: request.stream)
            }
        }
        var englishReferenceDiag =
            "extEN\(initialEnglishCount)/\(fetchedEnglishCount)"
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }

        // References (build 55): embedded English
        // harvested on the secondary track, same
        // release as the video. The wait polls while
        // playback advances until a measurable window
        // exists; the chosen/provisional file keeps
        // displaying and the toast stays «جاري الموازنة».
        // Build 60: the manual path no longer breaks
        // out of this wait into a guaranteed REF0 —
        // while paused with too little harvest it
        // simply keeps waiting for playback to resume
        // (no failure is reported while paused), and
        // while playing it harvests toward the ready
        // tier (20+ cues over 120+ s; the 12/50
        // measurable tier suffices only with external
        // references to corroborate), bounded by
        // playhead advance (240 s) and playing time
        // (300 s). Paused time counts against neither
        // bound.
        func embeddedSpan() -> Double {
            guard let first = embeddedEnglishCues.first,
                  let last = embeddedEnglishCues.last
            else { return 0 }
            return last.start - first.start
        }
        func embeddedMeasurable() -> Bool {
            embeddedEnglishCues.count >= 12
                && embeddedSpan() >= 50
        }
        func embeddedReferenceReady() -> Bool {
            embeddedEnglishCues.count >= 20
                && embeddedSpan() >= 120
        }
        func hasEmbeddedEnglish() -> Bool {
            embeddedSubtitleLabels.contains { label in
                let external = request.subtitles.contains {
                    BestSubtitlePipeline
                        .labelLenientlyMatchesTrackName(
                            label, $0.trackName)
                }
                // English, or an unknown-language
                // embedded track the harvest may be
                // probing as reference (build 62):
                // either is worth waiting on within
                // the existing bounds.
                return !external
                    && (wamdaLanguageMatches(
                            label, preferred: "en")
                        || (BestSubtitlePipeline
                                .isUnknownLanguageText(label)
                            && !BestSubtitlePipeline
                                .isForced(label)))
            }
        }
        let waitStartedAt = Date()
        var playingSeconds = 0.0
        var lastHarvestCount = embeddedEnglishCues.count
        var lastGrowthPlayingSeconds = 0.0
        while !embeddedReferenceReady() {
            if Task.isCancelled
                || generation != playbackGeneration
                || isExiting {
                return
            }
            // The measurable tier (12+ cues / 50+ s) is
            // enough only when external references can
            // corroborate it or the episode is ending.
            // Otherwise keep harvesting toward the ready
            // tier (20+ / 120+): simulation shows a
            // 12-cue window cannot pass a merged-cue
            // translation however aligned it is, and
            // measuring early would report a false
            // failure — including while paused, where
            // the wait simply continues until playback
            // resumes. Display is unaffected either way.
            if embeddedMeasurable(),
               !references.isEmpty
                || (duration > 0
                    && currentSeconds >= duration - 3) {
                break
            }
            let wall = Date()
                .timeIntervalSince(waitStartedAt)
            // No embedded English and none harvested:
            // external references are the only hope.
            // A short grace lets track labels publish
            // before deciding there is no embedded
            // English; with references in hand there is
            // nothing to wait for at all.
            if !hasEmbeddedEnglish(),
               embeddedEnglishCues.isEmpty,
               (!references.isEmpty || wall > 15) {
                break
            }
            // Paused forever is not a verdict: after
            // 2 minutes with no measurable reference,
            // report honestly (display stays up) instead
            // of «جاري الموازنة» without end. A dead
            // harvest while paused exits the same way.
            if wall > 120, !embeddedMeasurable() {
                break
            }
            if !isPaused {
                if playingSeconds > 300
                    || currentSeconds - playhead > 240 {
                    break
                }
                // Dead harvest (secondary track
                // dropped): no new cues for 45 s of
                // PLAYING time means waiting longer
                // proves nothing — measure what exists
                // and report the reason code.
                if embeddedEnglishCues.count
                    != lastHarvestCount {
                    lastHarvestCount =
                        embeddedEnglishCues.count
                    lastGrowthPlayingSeconds =
                        playingSeconds
                } else if playingSeconds > 45,
                          playingSeconds
                            - lastGrowthPlayingSeconds
                            > 45 {
                    break
                }
                // Episode ending: measure what exists
                // (external refs may still verdict)
                // instead of waiting into the credits.
                if duration > 0,
                   currentSeconds >= duration - 3 {
                    break
                }
            }
            try? await Task.sleep(
                nanoseconds: 500_000_000)
            if !isPaused { playingSeconds += 0.5 }
        }

        var downloads: [String: [SubtitleCueTiming]?] = [:]
        let urls = candidates.map(\.subtitle.url)
            + references.map(\.url)
        await withTaskGroup(
            of: (String, [SubtitleCueTiming]?).self
        ) { group in
            for url in Set(urls) {
                group.addTask {
                    (url, await BestSubtitlePipeline
                        .downloadCues(urlString: url))
                }
            }
            for await (url, cues) in group {
                downloads[url] = cues
            }
        }
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        // Gated references all dead (build 62 audit):
        // every score-gated English pick failed to
        // download/parse and the embedded harvest is
        // not measurable — that used to end as REF0
        // even when ungated English files (initial
        // list or the English re-query) were sitting
        // unused. Promote the ungated/fetched pool
        // now; correlation gates still decide trust.
        let hasUsableExternalReference = references
            .contains {
                ((downloads[$0.url] ?? nil)?.count ?? 0)
                    >= 20
            }
        if !hasUsableExternalReference,
           !embeddedMeasurable() {
            if !didFetchEnglish {
                didFetchEnglish = true
                fetchedSubtitles =
                    await fetchEnglishReferences()
                fetchedEnglishCount =
                    englishCount(fetchedSubtitles)
                englishReferenceDiag =
                    "extEN\(initialEnglishCount)/\(fetchedEnglishCount)"
            }
            guard !Task.isCancelled,
                  generation == playbackGeneration,
                  !isExiting else { return }
            var seenURLs = Set(references.map(\.url))
            seenURLs.formUnion(
                candidates.map(\.subtitle.url))
            var poolSeen = Set<String>()
            let pool = (request.subtitles
                + fetchedSubtitles).filter {
                    poolSeen.insert($0.url).inserted
                }
            let ungated = await BestSubtitlePipeline
                .bestReferences(
                    subtitles: pool,
                    stream: request.stream,
                    includeUngated: true)
                .filter { !seenURLs.contains($0.url) }
                .prefix(6)
            if !ungated.isEmpty {
                await withTaskGroup(
                    of: (String,
                         [SubtitleCueTiming]?).self
                ) { group in
                    for reference in ungated {
                        let url = reference.url
                        group.addTask {
                            (url, await BestSubtitlePipeline
                                .downloadCues(
                                    urlString: url))
                        }
                    }
                    for await (url, cues) in group {
                        downloads[url] = cues
                    }
                }
                guard !Task.isCancelled,
                      generation == playbackGeneration,
                      !isExiting else { return }
                references.append(
                    contentsOf: ungated)
            }
        }
        // Build 60: no collective fetch budget killing
        // the verdict — each file already has its own
        // capped timeout in downloadCues, references
        // are best-effort, and a slow-but-successful
        // download is a measurement, not a TIMEOUT.
        // Promote references that actually downloaded
        // and parsed; dead picks waste no slot.
        references.sort { a, b in
            let aOK = ((downloads[a.url] ?? nil)?.count ?? 0) >= 20
            let bOK = ((downloads[b.url] ?? nil)?.count ?? 0) >= 20
            if aOK != bOK { return aOK }
            return false
        }
        // Auto-sync application (swap/offset/toast) is
        // deferred while the picker is open (item 5).
        guard await waitForSubtitlePickerClosed(
            generation: generation) else { return }
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        var referenceInputs: [(url: String?,
                               cues: [SubtitleCueTiming],
                               isEmbedded: Bool)] = []
        // Measurable tier (build 55): even a window
        // short of the ready tier is measured; the
        // verdict gates decide, not acquisition.
        if embeddedEnglishCues.count >= 12,
           embeddedSpan() >= 50 {
            referenceInputs.append(
                (url: nil, cues: embeddedEnglishCues,
                 isEmbedded: true))
        }
        for reference in references {
            if let cues = downloads[reference.url] ?? nil,
               cues.count >= 20 {
                referenceInputs.append(
                    (url: reference.url, cues: cues,
                     isEmbedded: false))
            }
        }
        let analysed = await BestSubtitlePipeline.analyse(
            candidates: candidates, downloads: downloads,
            references: referenceInputs,
            duration: duration, playhead: playhead)
        guard !Task.isCancelled,
              generation == playbackGeneration, !isExiting
        else { return }
        guard let best = analysed.max(
            by: { $0.finalScore < $1.finalScore })
        else {
            preserveAutoOffsetOnNonMeasurement()
            finish(.failed, reason: "DL0")
            return
        }
        let provisionalAnalysis = analysed.first {
            $0.subtitle.url == provisional.url
        }

        // Strong-match verdict for one candidate: every
        // usable reference (downloaded, >= 20 cues, not
        // the candidate itself) must correlate >= 0.60
        // and agree on offset (<= 0.75 s) and slope.
        // Drift beyond a negligible rate needs a wide
        // matched span and a capped rate, else the file
        // cannot be held in sync and is not strong.
        func strongInfo(
            _ analysis: SubtitleCandidateAnalysis
        ) -> (strong: Bool, measured: Bool,
              offset: Double, driftRate: Double,
              reason: String?) {
            let results = analysis.referenceResults
            let measured = !results.isEmpty
            func usable(
                _ result: SubtitleReferenceResult
            ) -> Bool {
                // Build 55 tiered gates: a harvested
                // embedded window measures at 8+ pairs
                // over 50+ s (prominence/background/
                // quarter gates already inside the
                // score); a full external file keeps
                // the strict 25/240 gate. A weak
                // embedded result no longer vetoes a
                // strong external agreement.
                // Build 60: the embedded-window score
                // floor is 0.38, not 0.45 — coverage
                // alone was rejecting split/merged
                // translations that are truly aligned,
                // while chance matches are already
                // capped at 0.34 by the prominence/
                // background/quarter gates inside the
                // score. External files stay strict.
                let scoreFloor = result.isEmbedded
                    ? 0.38 : 0.45
                guard result.offset.isFinite,
                      result.score >= scoreFloor else {
                    return false
                }
                return result.isEmbedded
                    ? result.pairs >= 8
                        && result.span >= 50
                    : result.pairs >= 25
                        && result.span >= 240
            }
            // Truncated candidate: timing can match an
            // early window while the file ends long
            // before the episode does.
            if duration > 600,
               let lastCue = analysis.cues.last,
               lastCue.end < duration - 300 {
                return (false, measured, 0, 0, "TRUNC")
            }
            let usableResults = results.filter(usable)
            guard analysis.isUsable else {
                return (false, measured, 0, 0,
                        analysis.downloaded
                            ? "PARSE" : "DL0")
            }
            guard let primary = usableResults.first
            else {
                if results.isEmpty {
                    // Build 62: REF0 carries the English
                    // counts and the display state —
                    // NAME0 = chosen track never became
                    // active, CUES0 = active but engine
                    // cueless at the playhead (host
                    // fallback is covering), CUEOK =
                    // engine cue present. Display no
                    // longer depends on this verdict.
                    let displayCode: String
                    if !subtitleTrackIsActive(
                        matching: provisional.trackName) {
                        displayCode = "NAME0"
                    } else if activeEngineCues.contains(
                        where: {
                            $0.start - 0.35 <= currentSeconds
                                && currentSeconds
                                    <= $0.end + 0.35
                        }) {
                        displayCode = "CUEOK"
                    } else {
                        displayCode = "CUES0"
                    }
                    return (false, measured, 0, 0,
                            referenceInputs.isEmpty
                                ? "REF0 \(embeddedEnglishCues.count)/\(Int(embeddedSpan())) \(englishReferenceDiag) \(displayCode)"
                                : "WEAK0")
                }
                let bestResult = results.max {
                    $0.score < $1.score
                }
                let detail = bestResult.map {
                    "WEAK \(Int($0.score * 100))/\($0.pairs)/\(Int($0.span))"
                } ?? "WEAK"
                return (false, measured, 0, 0, detail)
            }
            // Until two valid references agree: when a
            // second usable reference exists, at least
            // two must agree on offset; a strong
            // disagreement vetoes. A single usable
            // reference (embedded, or the only external
            // file that exists) is enough.
            // Majority cluster, not first-result loyalty:
            // the largest set of usable references agreeing
            // within 0.75 s wins; embedded same-release
            // breaks ties. A lone primary outvoted by an
            // agreeing pair no longer vetoes truth, and a
            // disagreeing majority vetoes a minority pair.
            var bestCluster: [SubtitleReferenceResult] = []
            for seed in usableResults {
                let cluster = usableResults.filter {
                    abs($0.offset - seed.offset) <= 0.75
                }
                let clusterEmbedded = cluster.contains {
                    $0.isEmbedded
                }
                let bestEmbedded = bestCluster.contains {
                    $0.isEmbedded
                }
                if cluster.count > bestCluster.count
                    || (cluster.count == bestCluster.count
                        && clusterEmbedded && !bestEmbedded) {
                    bestCluster = cluster
                }
            }
            let agreeing = bestCluster
            if usableResults.count >= 2,
               agreeing.count < 2 {
                return (false, measured, 0, 0, "DISAGREE")
            }
            if agreeing.count * 2 < usableResults.count {
                return (false, measured, 0, 0, "DISAGREE")
            }
            let sortedOffsets = agreeing.map(\.offset).sorted()
            let offset = sortedOffsets[sortedOffsets.count / 2]
            // Beyond the 15 s cap the remainder would be
            // unapplied, so no sync claim.
            guard abs(offset)
                    <= Double(SubtitleOffsetStore.capMs)
                        / 1000
            else { return (false, measured, 0, 0, "CAP") }
            // Drift: median fitted slope of the agreeing
            // cluster, only when every agreeing wide-span
            // result supports a similar rate.
            let slopes = agreeing.map(\.slope).sorted()
            let medianSlope = slopes[slopes.count / 2]
            let driftRate = abs(medianSlope - 1) > 0.0003
                && abs(medianSlope - 1) <= 0.05
                ? medianSlope - 1 : 0
            return (true, measured, offset, driftRate, nil)
        }

        // The viewer may have chosen a file / track
        // manually while verification ran: never override
        // them (the manual path itself passes allowSwap
        // false and its own chosen file as provisional).
        if allowSwap {
            guard chosenSubtitleURL == nil,
                  subtitleSelectionName == provisional.trackName
            else { finish(.failed, reason: "MANUAL"); return }
            // Viewer adjusted موازنة during verification:
            // never swap the file under their hand.
            if manualSubtitleOffsetAdjusted {
                finish(.failed, reason: "MANUAL")
                return
            }
        } else {
            guard chosenSubtitleURL == provisional.url
            else { finish(.failed, reason: "MANUAL"); return }
        }

        // Winner: a strong candidate beats a non-strong
        // provisional outright; a strong provisional is
        // kept (no churn); with no strong candidate the
        // build-43 text-score swap rule stands and the
        // result reports unverified with zero offset.
        var winner = provisionalAnalysis ?? best
        if allowSwap {
            let provisionalStrong = provisionalAnalysis
                .map { strongInfo($0).strong } ?? false
            // Build 56: among STRONG (synced) files pick
            // the clearest; a strong provisional is only
            // swapped when a rival leads it clearly, so
            // the track does not churn for a tie.
            let strongBest = analysed
                .filter({ strongInfo($0).strong })
                .max(by: { $0.finalScore < $1.finalScore })
            if let strongBest,
               !provisionalStrong
                || strongBest.finalScore
                    > (provisionalAnalysis?
                        .finalScore ?? 0) + 10 {
                winner = strongBest
            } else if !provisionalStrong,
                      best.subtitle.url != provisional.url,
                      best.isUsable,
                      (provisionalAnalysis.map {
                          !$0.isUsable
                      } ?? true)
                        || best.finalScore
                            > (provisionalAnalysis?
                                .finalScore ?? 0) + 25 {
                winner = best
            }
        }

        var swapActive = true
        if winner.subtitle.url != provisional.url {
            subtitleSelectionName = winner.subtitle.trackName
            subtitleSelectionNonce += 1
            if winner.isUsable {
                // Host fallback guarantees display of a
                // usable winner (build 62 audit): engine
                // activation no longer gates the swap,
                // so a NAME0 wedge cannot restore an
                // unusable provisional over it. The
                // engine may still activate it later;
                // duplicate suppression covers that.
                refreshFallbackSubtitle(force: true)
                swapActive = true
            } else {
                swapActive = await waitForActiveSubtitle(
                    matching: winner.subtitle.trackName,
                    polls: 40)
            }
            guard generation == playbackGeneration,
                  !isExiting else { return }
        }
        // Source switch (or same source): zero except
        // this exact file's saved entry / manual stamp.
        guard swapActive else {
            // Build 56: a winner that never activates
            // must not strand the viewer — restore the
            // provisional track that was already playing.
            if winner.subtitle.url != provisional.url {
                subtitleSelectionName =
                    provisional.trackName
                subtitleSelectionNonce += 1
                resetSubtitleOffset(external: provisional)
            }
            // NAME0 is non-measurement: the restored
            // provisional's stored/live offset stands.
            preserveAutoOffsetOnNonMeasurement()
            finish(.failed, reason: "NAME0")
            return
        }
        // Build 60 manual gate: no sync claim for a
        // chosen file the engine has not actually made
        // active. Re-assert the selection for up to
        // ~60 s more; if it still never activates the
        // verdict is an honest failure, but the choice
        // itself STAYS — the viewer can re-pick, and
        // if the engine activates it later it displays
        // with the (zeroed) auto offset.
        if !allowSwap,
           provisionalAnalysis?.isUsable != true,
           !subtitleTrackIsActive(
               matching: provisional.trackName) {
            var activated = false
            for _ in 0..<24 {
                if Task.isCancelled
                    || generation != playbackGeneration
                    || isExiting || subtitleManuallyOff {
                    return
                }
                guard chosenSubtitleURL == provisional.url
                else {
                    finish(.failed, reason: "MANUAL")
                    return
                }
                if subtitleSelectionName
                    == provisional.trackName {
                    subtitleSelectionNonce += 1
                }
                if await waitForActiveSubtitle(
                    matching: provisional.trackName,
                    polls: 10) {
                    activated = true
                    break
                }
            }
            guard activated else {
                preserveAutoOffsetOnNonMeasurement()
                finish(.failed, reason: "NAME0")
                return
            }
        }
        resetSubtitleOffset(external: winner.subtitle)

        let info = strongInfo(winner)
        guard info.strong else {
            // Measured weak/disagreeing: zero the auto
            // offset and clear its stored entry. A
            // non-measurement (REF0/DL0/NAME0/WEAK0)
            // keeps the stored verified offset live
            // and stored (build 62 audit). The viewer's
            // manual stamp stands either way.
            if isNonMeasurement(info.reason) {
                preserveAutoOffsetOnNonMeasurement()
            } else {
                zeroAutoOffsetOnFailure()
            }
            finish(.failed, reason: info.reason)
            return
        }

        // Strong + agreed. Sign: candidate cues late by
        // d need offset -d. Drift correction is anchored
        // at the measured playhead, rate already capped
        // in strongInfo.
        subtitleDriftRate = info.driftRate
        subtitleDriftAnchorSeconds = playhead
        // Verification succeeded for this exact file:
        // it is the last tested entry (item 6).
        noteLastTestedSubtitle(
            url: winner.subtitle.url,
            label: winner.subtitle.trackName)
        if manualSubtitleOffsetAdjusted {
            // Manual stamp stands. Claim synced ONLY if
            // the manual value actually matches the
            // measured offset; otherwise say so honestly
            // instead of blessing an unmeasured value.
            let measuredMs = Int(
                (-info.offset * 1000).rounded())
            if abs(subtitleOffsetMs - measuredMs) <= 250 {
                finish(.synced(offsetMs: subtitleOffsetMs))
            } else {
                finish(.failed, reason: "MANUAL")
            }
            return
        }
        let neededMs = Int((-info.offset * 1000).rounded())
        let targetMs = SubtitleOffsetStore.clamped(neededMs)
        subtitleOffsetMs = targetMs
        subtitleOffsetSourceKey = currentSubtitleSourceKey()
        persistOffsets()
        SubtitleOffsetStore.record(
            key: currentSubtitleSourceKey(),
            offsetMs: targetMs, manual: false)
        finish(.synced(offsetMs: targetMs))
    }

    /// Wait until the subtitle picker closes (auto-sync
    /// deferral, item 5). False when cancelled, exited,
    /// or the playback generation moved on.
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

    /// True when the engine currently reports the
    /// wanted track as active. Track labels are
    /// "name · language · codec", so whole-trackName
    /// identity matching applies.
    private func subtitleTrackIsActive(
        matching wanted: String) -> Bool {
        guard let activeSubtitleLabel else { return false }
        // Lenient (build 62): activation may have
        // matched a renamed track; the verdict must
        // recognise that same track as active.
        return BestSubtitlePipeline
            .labelLenientlyMatchesTrackName(
                activeSubtitleLabel, wanted)
    }

    /// Poll for the remux engine to report the wanted
    /// track as active (default ~5 s; build 60 passes
    /// longer waits where a slow activation must not
    /// be mistaken for a dead file).
    private func waitForActiveSubtitle(
        matching wanted: String,
        polls: Int = 20
    ) async -> Bool {
        for _ in 0..<max(polls, 1) {
            if Task.isCancelled { return false }
            if subtitleTrackIsActive(matching: wanted) {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return subtitleTrackIsActive(matching: wanted)
    }

    /// Build 60: keep re-asserting a manually chosen
    /// file to the engine until it reports active or
    /// ~60 s pass. Display only — no toast (the
    /// verification verdict owns that), and the choice
    /// is never discarded here: if the engine
    /// activates the track after this loop ends, it
    /// still displays. Stops the moment the viewer
    /// picks something else or turns subtitles off.
    private func reassertManualSubtitle(
        _ chosen: AddonSubtitle,
        generation: Int
    ) async {
        for step in 0..<24 {
            if Task.isCancelled
                || generation != playbackGeneration
                || isExiting || subtitleManuallyOff {
                return
            }
            guard chosenSubtitleURL == chosen.url
            else { return }
            if subtitleTrackIsActive(
                matching: chosen.trackName) {
                return
            }
            if step > 0, step % 2 == 0,
               subtitleSelectionName == chosen.trackName {
                subtitleSelectionNonce += 1
            }
            try? await Task.sleep(
                nanoseconds: 2_500_000_000)
        }
    }

    /// Best-effort English references (build 60,
    /// fixed build 62): when the fetched subtitle list
    /// yields no usable English reference (Arabic-only
    /// add-on answers), ask the same subtitle endpoint
    /// once more with an English-preferring client —
    /// Accept-Language plus, where the manifest
    /// declares a language surface, the declared
    /// language extra (AddonClient.allSubtitles).
    /// Build 62 fixes two silent killers here: the
    /// query uses the CANONICAL subtitle request ID
    /// the initial list was fetched with (the raw
    /// videoID can be a form add-ons answer empty
    /// for), and already-known files are NOT excluded
    /// — an English file gated out of the initial
    /// list must be reconsidered, not filtered away
    /// a second time. Add-ons whose manifest config
    /// bakes Arabic in will simply answer Arabic
    /// again; the caller merges and the embedded
    /// harvest remains the reference.
    private func fetchEnglishReferences() async
        -> [AddonSubtitle] {
        let client = AddonClient(preferredLanguage: "en")
        return await client.allSubtitles(
            addons: store.enabledAddons,
            type: request.subtitleRequestType
                ?? request.type,
            videoID: request.subtitleRequestID
                ?? request.videoID,
            englishReference: true)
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
        subtitleToastTask?.cancel()
        withAnimation { subtitleToast = state }
        // Checking stays until verification reports;
        // final states dismiss themselves.
        guard state != .checking else { return }
        // REF0 gets longer: host fallback cues may
        // still be downloading when the verdict lands,
        // and the text updates to "subtitle is showing"
        // the moment they arrive.
        let toastSeconds: UInt64 =
            state == .failed
                && (subtitleSyncReason?
                    .hasPrefix("REF0") ?? false)
            ? 6_500_000_000 : 3_500_000_000
        subtitleToastTask = Task {
            try? await Task.sleep(
                nanoseconds: toastSeconds)
            guard !Task.isCancelled else { return }
            withAnimation { subtitleToast = nil }
        }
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

    /// Display proof for the REF0 message: host
    /// fallback cues loaded for the current target, or
    /// the engine actively showing that target's cue.
    private var subtitleDisplayProven: Bool {
        guard let target = fallbackTargetSubtitle
        else { return false }
        if fallbackSubtitleURL == target.url,
           !fallbackSubtitleCues.isEmpty {
            return true
        }
        return !activeEngineCues.isEmpty
            && BestSubtitlePipeline
                .labelLenientlyMatchesTrackName(
                    activeSubtitleLabel, target.trackName)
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
            let base = store.tr(
                "فشلت المزامنة", "Subtitle sync failed")
            // REF0 (incl. fast-engine REF0 HOST and the
            // baked-Arabic-config add-on that can never
            // answer an English reference): the verdict
            // is "unmeasured", not "no subtitle". Say
            // the subtitle is showing ONLY when display
            // is actually proven — host fallback cues
            // loaded for the target file, or the engine
            // reporting that file's cue — never on the
            // strength of the selection alone.
            if let subtitleSyncReason,
               subtitleSyncReason.hasPrefix("REF0"),
               subtitleDisplayProven {
                return store.tr(
                    "فشلت المزامنة — الترجمة ظاهرة، ولا مرجع إنجليزي للقياس",
                    "Sync failed — subtitle is showing, no English reference to measure against")
                    + " · " + subtitleSyncReason
            }
            if let subtitleSyncReason {
                return base + " · " + subtitleSyncReason
            }
            return base
        case .offsetUnsupported:
            return store.tr(
                "المشغّل السريع ما يطبق إزاحة الترجمة — الإزاحة تشتغل في مشغّل الريمكس",
                "The fast player cannot apply a subtitle offset — offsets work in the remux player")
        }
    }

    private func subtitleToastSymbol(
        _ state: SubtitleSyncToast) -> String {
        switch state {
        case .checking: return "arrow.triangle.2.circlepath"
        case .synced(_): return "checkmark.circle.fill"
        case .embedded: return "captions.bubble.fill"
        case .failed, .offsetUnsupported:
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

    /// Player subtitle menu rows: اختيار ملف الترجمة (external files
    /// + embedded tracks) and manual إعادة مزامنة الترجمة.
    /// Simple approved design (build 50, item 9): two
    /// big choices — embedded first, add-on second —
    /// Arabic only, plus «مزامنة الآن». Choosing a file
    /// in the picker auto-syncs it immediately.
    /// Arabic (or unknown-language, may be Arabic)
    /// embedded track exists. External add-on tracks
    /// also appear in the engine label list and are
    /// excluded by whole trackName identity.
    private var hasArabicEmbeddedSubtitle: Bool {
        embeddedSubtitleLabels.contains { label in
            let external = request.subtitles.contains {
                BestSubtitlePipeline
                    .labelLenientlyMatchesTrackName(
                        label, $0.trackName)
            }
            // Lock embedded unless Arabic is positively
            // identified; unknown/codec-only labels and
            // unmatched add-on labels are not Arabic proof.
            return !external
                && BestSubtitlePipeline.isArabicText(label)
        }
    }

    private var activeSubtitleIsAddon: Bool {
        if chosenSubtitleURL != nil { return true }
        // Selection/fallback target is an add-on file
        // even when the engine's active label is
        // wedged on another track (build 62 audit):
        // الموازنة must stay enabled for the subtitle
        // actually being shown by the host fallback.
        if fallbackTargetSubtitle != nil { return true }
        guard let activeSubtitleLabel else { return false }
        return request.subtitles.contains {
            BestSubtitlePipeline
                .labelLenientlyMatchesTrackName(
                    activeSubtitleLabel, $0.trackName)
        }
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
            .focused($subtitleFileMenuFocused)
            Button {
                openSubtitlePicker(returnTo: .panel,
                                   section: .addon)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.tr(
                            "من الإضافات",
                            "From add-ons"))
                        Text(chosenSubtitleMenuLabel)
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
            .focused($subtitleAddonMenuFocused)
            Button {
                // Force a fresh measurement now, even
                // for the already-active file.
                startSubtitleSync()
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
            .focused($subtitleVerifyFocused)
            .foregroundColor(.white)
        }
        .focusSection()
    }

    private var chosenSubtitleMenuLabel: String {
        if let chosenSubtitleURL,
           let chosen = request.subtitles.first(
               where: { $0.url == chosenSubtitleURL }) {
            return chosen.source ?? chosen.pickerLabel
        }
        return activeSubtitleLabel
            ?? store.tr("تلقائي", "Automatic")
    }

    // MARK: Subtitle picker (items 5+6+7b)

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
        let embeddedLabels = embeddedSubtitleLabels
        let activeLabel = activeSubtitleLabel
        let chosenURL = chosenSubtitleURL
        let lastTestedURL = book.lastTestedSubtitleURL
        let lastTestedLabel = book.lastTestedSubtitleLabel
        let manuallyOff = subtitleManuallyOff
        let arabicUI = store.settings.language == .arabic
        let learned = SubtitleLearningStore.learning(
            for: SubtitleLearningStore.groupKey(
                metaID: request.metaID,
                stream: request.stream))
        Task { @MainActor in
            let snapshot = await BestSubtitlePipeline
                .pickerSnapshot(
                    id: nonce,
                    embeddedLabels: embeddedLabels,
                    subtitles: request.subtitles,
                    stream: request.stream,
                    learned: learned,
                    activeLabel: activeLabel,
                    chosenURL: chosenURL,
                    lastTestedURL: lastTestedURL,
                    lastTestedLabel: lastTestedLabel,
                    manuallyOff: manuallyOff,
                    arabicUI: arabicUI, labels: labels)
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
        }
        subtitlePickerPending = false
        subtitlePickerSnapshot = nil
        clearMenuOpen()
        if refocus, !isExiting,
           subtitlePickerReturn == .panel {
            // Panel rows mount only once the picker is
            // gone, so this claim runs next runloop;
            // the transition guard covers recording.
            DispatchQueue.main.async {
                guard !isExiting,
                      subtitlePickerSnapshot == nil,
                      showSubtitlePanel
                else { return }
                if hasArabicEmbeddedSubtitle {
                    subtitleFileMenuFocused = true
                } else {
                    subtitleAddonMenuFocused = true
                }
            }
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

    // MARK: Host fallback subtitles (build 62)

    /// The add-on file whose cues the host guarantees
    /// on screen: the manual/remembered choice first,
    /// else the automatic provisional/winner named by
    /// subtitleSelectionName. An embedded selection
    /// name matches no add-on trackName, so embedded
    /// playback never gets a fallback overlay; manual
    /// off and trailers never do either.
    private var fallbackTargetSubtitle: AddonSubtitle? {
        guard !subtitleManuallyOff, !request.isTrailer
        else { return nil }
        if let chosenSubtitleURL,
           let chosen = request.subtitles.first(
               where: { $0.url == chosenSubtitleURL }) {
            return chosen
        }
        if let subtitleSelectionName {
            return request.subtitles.first {
                $0.trackName == subtitleSelectionName
            }
        }
        return nil
    }

    private func clearFallbackSubtitle() {
        fallbackSubtitleTask?.cancel()
        fallbackSubtitleTask = nil
        fallbackSubtitleCues = []
        fallbackSubtitleURL = nil
        fallbackSubtitleGeneration = -1
    }

    /// Load (or clear) host fallback cues for the
    /// current target. Idempotent per URL while a
    /// download is in flight or cues are loaded:
    /// selection nonce bumps / reasserts never
    /// re-download. A FAILED/EMPTY download is
    /// retryable (build 62 audit): the completed task
    /// clears itself, so the next refresh trigger
    /// (selection change, engine switch, «مزامنة
    /// الآن» via startSubtitleSync) tries again
    /// instead of the claimed URL blocking forever.
    /// `force` (Sync Now) retries a failed/empty
    /// download immediately; loaded cues are kept
    /// (no flicker gap) and an in-flight download is
    /// never duplicated. A generation bump also
    /// re-arms the load for the new engine.
    private func refreshFallbackSubtitle(
        force: Bool = false) {
        guard let target = fallbackTargetSubtitle else {
            if fallbackSubtitleURL != nil
                || !fallbackSubtitleCues.isEmpty {
                clearFallbackSubtitle()
            }
            return
        }
        if fallbackSubtitleURL == target.url,
           fallbackSubtitleGeneration
               == playbackGeneration,
           (!fallbackSubtitleCues.isEmpty
               || fallbackSubtitleTask != nil) {
            return
        }
        fallbackSubtitleTask?.cancel()
        if fallbackSubtitleURL != target.url {
            fallbackSubtitleCues = []
        }
        fallbackSubtitleURL = target.url
        fallbackSubtitleGeneration = playbackGeneration
        let url = target.url
        let generation = playbackGeneration
        fallbackSubtitleTask = Task {
            let cues = await BestSubtitlePipeline
                .downloadTextCues(urlString: url) ?? []
            guard !Task.isCancelled,
                  generation == playbackGeneration,
                  fallbackSubtitleURL == url,
                  !subtitleManuallyOff, !isExiting
            else { return }
            // A failed re-download must not destroy cues
            // already on screen for the same file.
            if !cues.isEmpty || fallbackSubtitleCues.isEmpty {
                fallbackSubtitleCues = cues
            }
            // Completed (loaded or failed/empty):
            // clearing the task is what makes a
            // failed/empty result retryable above.
            fallbackSubtitleTask = nil
        }
    }

    /// Host-drawn fallback cues for the selected
    /// add-on file, shown only while the engine is
    /// not already showing that file's cue at the
    /// playhead (duplicate suppression in the
    /// pipeline). Same position/font/colour/background
    /// settings and offset/drift as the remux overlay.
    /// The drawn clock ticks ~1/s, so the playhead is
    /// extrapolated between ticks (capped, frozen
    /// while paused) on a 0.25 s timeline that
    /// re-renders only this overlay.
    @ViewBuilder
    private var hostFallbackSubtitleOverlay: some View {
        if let target = fallbackTargetSubtitle,
           fallbackSubtitleURL == target.url,
           !fallbackSubtitleCues.isEmpty, !isExiting,
           currentEngineProgressed, !bothEnginesFailed {
            let anchorSeconds = currentSeconds
            let anchorDate = Date()
            let paused = isPaused
            let rate = speed
            let cues = fallbackSubtitleCues
            let engineCues = activeEngineCues
            let activeMatches = BestSubtitlePipeline
                .labelLenientlyMatchesTrackName(
                    activeSubtitleLabel, target.trackName)
            let offsetMs = subtitleOffsetMs
            let driftRate = subtitleDriftRate
            let driftAnchor = subtitleDriftAnchorSeconds
            let duration = durationSeconds
            TimelineView<PeriodicTimelineSchedule, AnyView>(
                .periodic(from: anchorDate, by: 0.25)
            ) { context in
                AnyView(Group {
                let elapsed = paused ? 0 : min(
                    max(context.date
                        .timeIntervalSince(anchorDate), 0),
                    1.5)
                let rawPlayhead = anchorSeconds
                    + elapsed * rate
                let playhead = max(duration > 0
                    ? min(rawPlayhead, duration)
                    : rawPlayhead, 0)
                let effective = BestSubtitlePipeline
                    .fallbackEffectiveTime(
                        playhead: playhead,
                        offsetMs: offsetMs,
                        driftRate: driftRate,
                        driftAnchorSeconds: driftAnchor)
                let showing = BestSubtitlePipeline
                    .fallbackCues(
                        at: playhead, cues: cues,
                        offsetMs: offsetMs,
                        driftRate: driftRate,
                        driftAnchorSeconds: driftAnchor)
                if !showing.isEmpty,
                   !BestSubtitlePipeline
                    .engineSuppressesFallback(
                        engineCues: engineCues,
                        fallbackCues: showing,
                        effectiveTime: effective,
                        activeMatchesWanted: activeMatches) {
                    VStack {
                        if store.settings
                            .subtitlePosition != .center {
                            Spacer()
                        }
                        ForEach(
                            Array(showing.enumerated()),
                            id: \.offset
                        ) { _, cue in
                            fallbackCueView(cue)
                        }
                        if store.settings
                            .subtitlePosition
                            == .lowerThird {
                            Spacer().frame(
                                height: controlsVisible
                                    ? PlayerChromeLayout
                                        .skipBottomPaddingVisible
                                        + 80
                                    : 150)
                        } else if store.settings
                            .subtitlePosition == .center {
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
                } else {
                    EmptyView()
                }
                })
            }
            .allowsHitTesting(false)
        }
    }

    private func fallbackCueView(
        _ cue: HostSubtitleCue
    ) -> some View {
        let subtitleScale = min(max(
            store.settings.subtitleScale
                * store.settings.textScale, 0.3), 2.5)
        return Text(cue.text)
            .font(store.settings.subtitleFontChoice.font(
                size: min(max(40 * subtitleScale, 24), 88),
                weight: .semibold))
            .foregroundColor(
                Color(hex: store.settings
                    .subtitleColorHex) ?? .white)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(store.settings.subtitleBackground
                        ? Color.black.opacity(0.65)
                        : Color.clear)
            .cornerRadius(12)
    }

    private func chooseAutomaticSubtitle() {
        activeEngineCues = []
        clearFallbackSubtitle()
        rememberedEmbeddedLabel = nil
        subtitleManuallyOff = false
        chosenSubtitleURL = nil
        subtitleSelectionName = nil
        // Source unknown until the pipeline picks: zero
        // now, exact entry (or zero) when it is known.
        resetSubtitleOffsetToZero()
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleChoice(
                metaID: key, subtitle: nil)
        }
        startSubtitleSync()
    }

    private func chooseSubtitlesOff() {
        activeEngineCues = []
        clearFallbackSubtitle()
        rememberedEmbeddedLabel = nil
        subtitleManuallyOff = true
        chosenSubtitleURL = nil
        subtitleSelectionName = nil
        activeSubtitleLabel = nil
        resetSubtitleOffsetToZero()
        // Auto-sync must not immediately re-pick a track.
        subtitleSyncTask?.cancel()
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
        subtitleToastTask?.cancel()
        subtitleToast = nil
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleMode(
                metaID: key, mode: "off")
        }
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
        activeEngineCues = []
        // Manual re-pick of the SAME file is a force
        // reload, never a no-op (build 62): drop the
        // claimed URL so the host cues download again
        // even if the first attempt came back empty.
        fallbackSubtitleTask?.cancel()
        fallbackSubtitleTask = nil
        fallbackSubtitleCues = []
        fallbackSubtitleURL = nil
        fallbackSubtitleGeneration = -1
        subtitleManuallyOff = false
        rememberedEmbeddedLabel = nil
        // Layer (d): a manual file pick teaches the
        // pipeline what this release group needs next
        // episode — source/tokens only, never an offset
        // inherited from the previous source (item 7a).
        SubtitleLearningStore.record(
            groupKey: SubtitleLearningStore.groupKey(
                metaID: request.metaID, stream: request.stream),
            subtitle: subtitle, offsetMs: nil)
        chosenSubtitleURL = subtitle.url
        noteLastTestedSubtitle(url: subtitle.url,
                               label: subtitle.trackName)
        subtitleSelectionName = subtitle.trackName
        subtitleSelectionNonce += 1
        refreshFallbackSubtitle()
        resetSubtitleOffset(external: subtitle)
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleChoice(metaID: key,
                                         subtitle: subtitle)
        }
        // Build 60: the native engine cannot attach an
        // add-on file — picking one there used to fail
        // sync instantly with nothing displayed. Switch
        // to remux (resuming at the live position)
        // unless the viewer explicitly forced native
        // in Settings.
        if engine == .native,
           store.settings.playerPreference != .native {
            switchToRemuxForSubtitleFile()
        } else if engine == .native {
            // Forced-native (build 62 audit): the host
            // fallback draws the chosen add-on file, so
            // AVKit's embedded track must not draw a
            // second subtitle under it.
            Task {
                await nativeController
                    .clearEmbeddedSubtitles()
            }
        }
        startSubtitleSync()
    }

    /// Engine switch for a manual add-on file pick on
    /// the native engine, mirroring handleFailure's
    /// per-engine state resets. book.resumeSeconds is
    /// kept live by recordProgress, so remux resumes
    /// at (near) the current position.
    private func switchToRemuxForSubtitleFile() {
        guard engine == .native else { return }
        playbackGeneration += 1
        engineMountGeneration += 1
        subtitleSyncTask?.cancel()
        subtitleVerificationTask?.cancel()
        subtitleReassertTask?.cancel()
        clearMenuOpen()
        flushProgressWrite()
        engineOverride = .remux
        currentEngineProgressed = false
        subtitleSyncAttempted = false
        embeddedSubtitleLabels = []
        activeSubtitleLabel = nil
        embeddedEnglishCues = []
        stats = PlaybackStats()
        isPaused = false
        didHandleEnd = false
        cancelSkipSeekVerification()
        book.pendingSeekTarget = nil
        activeEngineCues = []
        // The generation bump above would strand an
        // in-flight fallback download (completion
        // guard) with its URL claimed; re-arm it for
        // the remux engine now.
        refreshFallbackSubtitle(force: true)
    }

    private func chooseEmbeddedSubtitle(_ label: String) {
        activeEngineCues = []
        rememberedEmbeddedLabel = label
        subtitleManuallyOff = false
        // Selection name FIRST, synchronously (build
        // 62 audit): clearing chosenSubtitleURL while
        // the old add-on trackName still stood made
        // fallbackTargetSubtitle resurrect that add-on
        // file (refresh on the chosen-URL change)
        // over the embedded pick until sync renamed
        // it asynchronously.
        subtitleSelectionName = label
        chosenSubtitleURL = nil
        clearFallbackSubtitle()
        noteLastTestedSubtitle(url: nil, label: label)
        if let key = request.subtitleMemoryKey
            ?? request.metaID {
            store.rememberSubtitleMode(
                metaID: key, mode: "embedded",
                embeddedLabel: label)
        }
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
                        .focused($subtitlePanelFocused)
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
                        enabled: activeSubtitleIsAddon) { delta in
                            adjustSubtitleOffset(delta)
                        }
                    offsetRow(
                        title: store.tr("إزاحة الصوت",
                                        "Audio Offset"),
                        valueMs: audioOffsetMs) { delta in
                            audioOffsetMs = min(
                                max(audioOffsetMs + delta,
                                    -5000), 5000)
                            persistOffsets()
                        }
                    if engine == .native {
                        Text(store.tr(
                            "ملاحظة: ملفات الترجمة الخارجية تظهر هنا بعرض التطبيق وإزاحتها تشتغل؛ إزاحة الصوت غير متاحة في مشغّل Apple السريع. السرعة ومؤقت النوم يشتغلان في الاثنين.",
                            "Note: external subtitle files and audio/subtitle offsets are unavailable in the fast Apple player — they work in the remux player; here the embedded subtitle is selected. Speed and sleep timer work in both."))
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
                           adjust: @escaping (Int) -> Void)
        -> some View {
        HStack(spacing: 16) {
            Text(title).frame(width: 260, alignment: .leading)
            Button("-\(largeStep)") { adjust(-largeStep) }
            Button("-\(smallStep)") { adjust(-smallStep) }
            Text(String(format: "%+d ms", valueMs))
                .font(.system(size: 27, design: .monospaced))
                .foregroundColor(Color.white)
                .frame(width: 170)
            Button("+\(smallStep)") { adjust(smallStep) }
            Button("+\(largeStep)") { adjust(largeStep) }
            Button(store.tr("تصفير", "Reset")) { adjust(-valueMs) }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func persistOffsets() {
        // Audio offset only. The legacy per-video
        // subtitle offset is dead state: writing it
        // kept an inherited-delay value alive for a
        // future reader to resurrect.
        store.setOffsets(videoID: request.videoID,
                         subtitleMs: 0,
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
/// Note: AVPlayer offers no audio-delay or embedded-subtitle offset
/// API — those extras apply to the remux engine only (UI says so).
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
    /// External add-on files cannot be attached on the native path.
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
                    && !BestSubtitlePipeline.isSDHOrForced(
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
                              subtitleLanguage: String,
                              subtitlesSuppressed: Bool = false) async {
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
        if subtitlesSuppressed {
            await clearEmbeddedSubtitles()
        } else if subtitleLanguage != "original" {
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
    /// Host selection (off / add-on file / embedded pick)
    /// owns subtitles; AVKit must not auto-select under it.
    var subtitlesSuppressed: Bool = false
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

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(
            onProgress: onProgress, onFailure: onFailure,
            onStats: onStats, hdrHintLabel: hdrHintLabel,
            onPlayingChange: onPlayingChange)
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
        // Host owns subtitle selection; AVKit criteria
        // must not resurrect a track after off/manual.
        // (Property lives on AVPlayer, not AVPlayerItem.)
        player.appliesMediaSelectionCriteriaAutomatically = false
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
            let suppressed = subtitlesSuppressed
            Task {
                await controller.applyPreferredTracks(
                    audioLanguage: audio,
                    subtitleLanguage: subtitle,
                    subtitlesSuppressed: suppressed)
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
            let suppressed = subtitlesSuppressed
            context.coordinator.onReady = {
                Task {
                    await host.applyPreferredTracks(
                        audioLanguage: audio,
                        subtitleLanguage: subtitle,
                        subtitlesSuppressed: suppressed)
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
        private weak var player: AVPlayer?
        private var didReportFailure = false
        var onProgress: (Double, Double) -> Void
        var onFailure: () -> Void
        var onStats: (PlaybackStats) -> Void
        var onPlayingChange: (Bool) -> Void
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
             onPlayingChange: @escaping (Bool) -> Void = { _ in }) {
            self.onProgress = onProgress
            self.onFailure = onFailure
            self.onStats = onStats
            self.hdrHintLabel = hdrHintLabel
            self.onPlayingChange = onPlayingChange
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
    var subtitleOffsetMs: Int = 0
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
    /// Subtitle track to select (chosen file trackName or embedded
    /// label); bump nonce to re-apply during playback.
    var subtitleSelectionName: String? = nil
    var subtitleSelectionNonce: Int = 0
    /// Verified drift correction (item 7a): rate =
    /// slope-1 anchored at the measured playhead; zero
    /// unless strong wide-span correlation proved it.
    var subtitleDriftRate: Double = 0
    var subtitleDriftAnchorSeconds: Double = 0
    /// Host "subtitles off" command (picker): bump to
    /// clear the active track.
    var subtitleOffNonce: Int = 0
    /// Explicit viewer off: reassertion must never
    /// resurrect a track against it.
    var subtitlesExplicitlyOff: Bool = false
    var onSubtitleTracks: ([String], String?) -> Void = { _, _ in }
    var onSubtitleCues: ([HostSubtitleCue]) -> Void = { _ in }
    var onEmbeddedEnglishCues:
        ([SubtitleCueTiming]) -> Void = { _ in }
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
    @State private var subtitleDriftSourceDelta: Double? = nil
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
    /// Build 62 audit: force clear+reselect cooldown.
    /// Reassert nonce bumps arrive every few seconds;
    /// without this, an active track in a >20 s
    /// dialogue gap (or genuinely cueless) would be
    /// cleared/reselected on every bump, churning the
    /// engine and possibly preventing cues loading.
    @State private var lastForceClearAt: Date? = nil
    @State private var lastForceClearWanted: String? = nil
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
    /// Secondary-track embedded-English reference
    /// harvest (build 54): track id armed once per
    /// load, cues accumulated by onset.
    @State private var referenceTrackID: Int? = nil
    @State private var referenceCuesByOnset:
        [Int: SubtitleCueTiming] = [:]
    /// sourcePTS->playback delta the harvested pool
    /// was shifted by; a changed delta (reload /
    /// discontinuity) invalidates pooled onsets.
    @State private var referenceCueDelta: Double? = nil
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
        cues = []
        onSubtitleCues([])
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
                            armEmbeddedEnglishReference(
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
                        // Build 62: desired is host-written
                        // while a host selection exists. An
                        // engine auto-pick (embedded English
                        // at load) must not overwrite the
                        // wanted track and then fight the
                        // manual choice on every reassert.
                        // With no host selection, recording
                        // the engine's pick still protects
                        // it across audio-switch reloads.
                        if let id = $0,
                           !subtitlesExplicitlyOff,
                           subtitleSelectionName == nil,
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
                            cues = newCues
                            sourceTime = engine.clock.sourceTime
                            // Report on the PLAYBACK
                            // timeline (build 62): engine
                            // cues are stamped in source
                            // PTS, which can sit hours from
                            // the playhead; the host
                            // compares them against its
                            // fallback cues for duplicate
                            // suppression.
                            let delta = engine.clock.sourceTime
                                - engine.clock.currentTime
                            onSubtitleCues(newCues.map {
                                HostSubtitleCue(
                                    start: $0.startTime - delta,
                                    end: $0.endTime - delta,
                                    text: $0.text ?? "")
                            })
                        }
                    }
                    .onReceive(engine.$secondarySubtitleCues) {
                        newCues in
                        guard loadCompleted,
                              referenceTrackID != nil
                        else { return }
                        // Shift by the SAME sourcePTS->
                        // playback delta as the active
                        // cues above (build 62 audit):
                        // secondary cues were pooled in
                        // raw source PTS, which can sit
                        // hours from the playback
                        // timeline candidate cues live
                        // on — correlation then measured
                        // a bogus offset / never matched.
                        let delta = engine.clock.sourceTime
                            - engine.clock.currentTime
                        guard delta.isFinite else { return }
                        if let pooled = referenceCueDelta,
                           abs(pooled - delta) > 0.5 {
                            referenceCuesByOnset = [:]
                        }
                        referenceCueDelta = delta
                        var changed = false
                        for cue in newCues
                        where cue.endTime > cue.startTime {
                            let start = cue.startTime - delta
                            let key = Int(
                                (start * 10).rounded())
                            if referenceCuesByOnset[key] == nil {
                                referenceCuesByOnset[key] =
                                    SubtitleCueTiming(
                                        start: start,
                                        end: cue.endTime
                                            - delta)
                                changed = true
                            }
                        }
                        if changed {
                            onEmbeddedEnglishCues(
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
                    .onChange(of: subtitleOffsetMs) { _ in
                        sourceTime = engine.clock.sourceTime
                    }
                    .onChange(of: subtitleOffNonce) { _ in
                        desiredSubtitleName = nil
                        desiredSubtitleLabel = nil
                        cues = []
                        onSubtitleCues([])
                        engine.clearSubtitle()
                        activeSubtitleID = nil
                        reportSubtitleTracks()
                    }
                    .onChange(of: subtitleDriftRate) { rate in
                        subtitleDriftSourceDelta = rate == 0
                            ? nil : sourceTime - currentTime
                        sourceTime = engine.clock.sourceTime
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
            referenceCueDelta = nil
            onEmbeddedEnglishCues([])
            onSubtitleCues([])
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
            armEmbeddedEnglishReference(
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
        armEmbeddedEnglishReference(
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
        onSubtitleCues([])
        referenceTrackID = nil
        referenceCuesByOnset = [:]
        referenceCueDelta = nil
        onEmbeddedEnglishCues([])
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
        // Engine auto-pick only for automatic mode: an
        // explicit off/file/embedded selection is applied
        // by the host, and a load-time auto-pick would
        // resurrect subtitles after off or draw English
        // under the chosen Arabic file. No English second
        // choice either (Arabic-only rule).
        if !subtitlesExplicitlyOff,
           subtitleSelectionName == nil,
           settings.preferredSubtitleLanguage != "original" {
            options.preferredSubtitleLanguages = [
                settings.preferredSubtitleLanguage]
        }

        // External subtitles from add-ons join the track list (and native
        // renditions for PiP/AirPlay).
        options.externalSubtitles = request.subtitles.compactMap { subtitle in
            guard let subtitleURL = URL(string: subtitle.url) else { return nil }
            return ExternalSubtitleTrack(
                url: subtitleURL, name: subtitle.trackName,
                language: subtitle.lang)
        }
        // Host draws cues itself; preparing native renditions
        // for every external file competes with playback.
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

    /// Codec/format preferences the engine's language pick cannot express:
    /// applied once after load by selecting the matching track.
    /// Arm the embedded-English timing reference on
    /// the engine's SECONDARY subtitle track (build
    /// 54). The host never draws secondary cues, so
    /// nothing appears on screen; timings accumulate
    /// for add-on sync verification. Plain English
    /// preferred over SDH/forced; external add-on
    /// tracks (name == trackName) are excluded.
    private func armEmbeddedEnglishReference(
        _ engine: AetherEngine, tracks: [TrackInfo],
        force: Bool = false) {
        // Build 55: force re-arms after a reload/audio
        // switch, which can silently drop the engine's
        // secondary selection while referenceTrackID
        // stayed set and blocked every later arm.
        guard force || referenceTrackID == nil,
              loadCompleted, !didStopEngine else { return }
        // Exclude external add-on tracks LENIENTLY
        // (build 62 audit): the engine may rename an
        // external track to its filename / hash tail,
        // and exact-name exclusion then let the chosen
        // add-on file itself into the harvest pool —
        // a self-reference that correlates perfectly
        // with itself and invents a zero offset.
        let embedded = tracks.filter { track in
            let label = [track.name, track.language,
                         track.codec]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " \u{00B7} ")
            return !request.subtitles.contains {
                BestSubtitlePipeline
                    .labelLenientlyMatchesTrackName(
                        track.name, $0.trackName)
                    || BestSubtitlePipeline
                        .labelLenientlyMatchesTrackName(
                            label, $0.trackName)
            }
        }
        let english = embedded.filter { track in
            wamdaLanguageMatches(
                    track.language, preferred: "en")
                || wamdaLanguageMatches(
                    track.name, preferred: "en")
        }
        // Rank (build 62): plain dialogue over
        // SDH/forced, and TEXT codecs over bitmap
        // (PGS/HDMV/DVD) — a bitmap secondary track
        // may publish no usable cue timings at all,
        // starving the harvest into REF0 while a text
        // track sat beside it. List order breaks ties.
        func harvestRank(_ track: TrackInfo) -> Int {
            var rank = 0
            if BestSubtitlePipeline.isSDHOrForced(
                track.name + " "
                    + (track.language ?? "")) {
                rank += 4
            }
            let codec = (track.codec ?? "").lowercased()
            let isText = ["subrip", "srt", "ass", "ssa",
                          "webvtt", "vtt", "mov_text",
                          "text"].contains {
                codec.contains($0)
            }
            let isBitmap = ["pgs", "hdmv", "dvdsub",
                            "vobsub", "dvb"].contains {
                codec.contains($0)
            }
            if isBitmap { rank += 2 }
            else if !isText { rank += 1 }
            return rank
        }
        func bestHarvest(
            _ pool: [TrackInfo]) -> TrackInfo? {
            pool.enumerated().min {
                let a = harvestRank($0.element)
                let b = harvestRank($1.element)
                return a != b ? a < b
                    : $0.offset < $1.offset
            }?.element
        }
        // Unknown-language probe (build 62), ONLY when
        // no English embedded track exists: an und
        // embedded track is same-release dialogue in
        // SOME language, so its onsets are a valid
        // timing reference whatever it turns out to
        // be. It is armed on the secondary track only
        // — never displayed, never Arabic proof, the
        // embedded picker row stays locked — and the
        // correlation gates still decide trust, so a
        // forced/commentary und track measures weak
        // and reports honestly instead of inventing
        // an offset.
        let unknown = english.isEmpty
            ? embedded.filter { track in
                BestSubtitlePipeline
                    .isUnknownLanguageText(
                        track.name + " "
                            + (track.language ?? ""))
                    && !BestSubtitlePipeline.isForced(
                        track.name + " "
                            + (track.language ?? ""))
            }
            : []
        guard let pick = bestHarvest(english)
            ?? bestHarvest(unknown) else { return }
        if referenceTrackID != pick.id {
            // Different track than the harvested one:
            // its cues are a different reference.
            referenceCuesByOnset = [:]
            referenceCueDelta = nil
            onEmbeddedEnglishCues([])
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

    /// Select the host-chosen subtitle track by exact track name
    /// (chosen external file) or label/language match (embedded).
    /// One-shot per selection nonce: track-list republishes must
    /// not undo a manual switch / subtitles-off in the bar.
    /// The host seeds subtitleSelectionName from the request
    /// before mount, so there is no request fallback here —
    /// that fallback used to undo "Automatic" clearing it.
    private func applySubtitleSelection(_ engine: AetherEngine) {
        guard subtitleSelectionNonce != lastAppliedSubtitleNonce,
              let wanted = subtitleSelectionName else { return }
        // Exact identity over every track first, then
        // the lenient filename/hash match (build 62):
        // an engine-renamed external track must still
        // be selectable, without a lenient match ever
        // stealing a track an exact match claims.
        let track = engine.subtitleTracks.first(where: {
            ($0.name ?? "") == wanted
                || trackLabel([$0], activeID: $0.id, fallback: "")
                    == wanted
        }) ?? engine.subtitleTracks.first(where: {
            BestSubtitlePipeline
                .labelLenientlyMatchesTrackName(
                    $0.name, wanted)
                || BestSubtitlePipeline
                    .labelLenientlyMatchesTrackName(
                        trackLabel([$0], activeID: $0.id,
                                   fallback: ""),
                        wanted)
        })
        if let track {
            lastAppliedSubtitleNonce = subtitleSelectionNonce
            desiredSubtitleName = track.name
            desiredSubtitleLabel = trackLabel(
                [track], activeID: track.id, fallback: "")
            if track.id != engine.activeSubtitleTrackIndex {
                engine.selectSubtitleTrack(index: track.id)
            } else {
                // Already active (build 62): a re-pick /
                // reassert of an active-but-cueless track
                // was a no-op, so the wedge never cleared.
                // Force clear + reselect ONLY when the
                // engine holds no cue near the playhead —
                // a healthy track in a dialogue gap (cues
                // exist nearby) is left untouched.
                let effective = effectiveSubtitleTime(
                    sourceTime)
                let hasCueNear = cues.contains {
                    $0.startTime.isFinite
                        && $0.endTime.isFinite
                        && $0.endTime >= effective - 20
                        && $0.startTime <= effective + 20
                }
                let forceClearDue =
                    lastForceClearWanted != wanted
                    || lastForceClearAt.map {
                        Date().timeIntervalSince($0) >= 30
                    } ?? true
                if !hasCueNear, forceClearDue {
                    lastForceClearAt = Date()
                    lastForceClearWanted = wanted
                    let nonce = subtitleSelectionNonce
                    let trackID = track.id
                    engine.clearSubtitle()
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 350_000_000)
                        guard !Task.isCancelled,
                              !didStopEngine,
                              !subtitlesExplicitlyOff,
                              subtitleSelectionNonce == nonce,
                              subtitleSelectionName == wanted
                        else { return }
                        engine.selectSubtitleTrack(
                            index: trackID)
                    }
                }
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
              !didStopEngine else { return }
        // Wanted EXCLUSIVELY (build 62): the old
        // wanted-OR-desired match let a stale desired
        // track (engine auto-pick) win reassertion
        // over the host's chosen file, first in list
        // order. Desired is only the fallback when
        // the host has named nothing.
        let wanted = subtitleSelectionName
            ?? desiredSubtitleName ?? desiredSubtitleLabel
        guard let wanted, !wanted.isEmpty else { return }
        let track = engine.subtitleTracks.first(where: {
            ($0.name ?? "") == wanted
                || trackLabel([$0], activeID: $0.id,
                              fallback: "") == wanted
        }) ?? engine.subtitleTracks.first(where: {
            BestSubtitlePipeline
                .labelLenientlyMatchesTrackName(
                    $0.name, wanted)
                || BestSubtitlePipeline
                    .labelLenientlyMatchesTrackName(
                        trackLabel([$0], activeID: $0.id,
                                   fallback: ""),
                        wanted)
        })
        if let track,
           track.id != engine.activeSubtitleTrackIndex {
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
        guard settings.subtitleFormat != .auto,
              !subtitlesExplicitlyOff,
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
            } ?? candidates.first {
                // Engine subtitle fallback is English; format
                // preference applies within it too.
                language != "original" && language != "en"
                    && (wamdaLanguageMatches($0.language,
                                             preferred: "en")
                        || wamdaLanguageMatches($0.name,
                                                preferred: "en"))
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
    /// Cue-lookup time: constant offset plus verified
    /// drift correction (item 7a). Candidate cues run
    /// at slope x reference time, so lookup advances
    /// by rate x (playhead - anchor), term capped.
    private func effectiveSubtitleTime(
        _ source: Double) -> Double {
        let offset = Double(SubtitleOffsetStore.clamped(
            subtitleOffsetMs)) / 1000
        var effective = wamdaFinite(source) - offset
        if subtitleDriftRate != 0,
           abs(subtitleDriftRate) <= 0.05,
           let delta = subtitleDriftSourceDelta {
            let playhead = wamdaFinite(source) - delta
            let term = subtitleDriftRate
                * (playhead - subtitleDriftAnchorSeconds)
            // Cap at the sync offset ceiling: a stale
            // anchor must never push cues minutes away.
            effective += min(max(term, -15), 15)
        }
        return effective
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
        // Subtitle offset: +ms shows subtitles later.
        let effectiveTime = effectiveSubtitleTime(sourceTime)
        let active = Array(cues.filter {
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
