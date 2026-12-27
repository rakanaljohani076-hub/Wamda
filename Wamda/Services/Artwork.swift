import Foundation
import UIKit
import ImageIO
import CryptoKit

// MARK: - Artwork quality (up to 4K) + downsampling cache
//
// Honest note: actual artwork resolution depends on what the add-on
// provides. The quality setting rewrites known CDN size segments to
// request a larger variant when the source offers one:
// - TMDB (image.tmdb.org/t/p/<size>/…): normal w500/w780,
//   high w780/w1280, 4K original/original (poster/backdrop).
// - Metahub (images.metahub.space/poster/<size>/…): medium/large/large
//   (large is the biggest Metahub serves).
// - TMDB crop sizes (w500_and_h282_face, episode stills) too.
// - Amazon _SX300_ tokens, Google =w500 suffixes, YouTube
//   hqdefault thumbnails, and ?width= query sizing are bumped.
// - Generic "/w<digits>/" or "/original/" path segments are rewritten
//   the same way when they look like an image-size segment.
// Anything unrecognised is passed through unchanged.
//
// Images are decoded at display size (ImageIO thumbnail) and kept in
// an NSCache, so requesting original/4K artwork does not blow up
// tvOS memory: the full-size file is downloaded once, downsampled
// to the tile, and only the small bitmap is retained.
//
// Perf (Discover freeze fix):
// - Regexes are compiled once, not per poster.
// - Identical in-flight requests are de-duplicated (a row of the
//   same catalog no longer downloads the same poster N times).
// - Download + ImageIO decode run off the main actor.
// - Recently-failed URLs are negatively cached for a few minutes so
//   scrolling past a broken poster does not refetch it every pass.
// - Cache keys use a coarse size bucket, so near-identical display
//   sizes share one decoded bitmap.

enum ArtworkKind: Sendable {
    case poster, backdrop
}

enum ArtworkURL {
    // Also matches TMDB crop sizes used for episode stills, e.g.
    // /t/p/w500_and_h282_face/… and /t/p/w227_and_h127_bestv2/… —
    // the old pattern missed those, so stills stayed low-res.
    nonisolated(unsafe) private static let tmdbRegex = try? NSRegularExpression(
        pattern: #"/t/p/(w\d+|h\d+|original|w\d+_and_h\d+[a-z0-9_]*)/"#)
    /// Amazon image sizing tokens: _SX300_ / _SY450_ / _UX182_ …
    nonisolated(unsafe) private static let amazonRegex = try? NSRegularExpression(
        pattern: #"_(SX|SY|UX|UY)\d+_"#)
    /// Google-hosted sizing suffix: =w500-h750 / =s500 …
    nonisolated(unsafe) private static let googleRegex = try? NSRegularExpression(
        pattern: #"=[wsh]\d+(-[a-z0-9-]+)?$"#)
    /// Query-param sizing: ?width=300 / &w=300 …
    nonisolated(unsafe) private static let querySizeRegex = try? NSRegularExpression(
        pattern: #"([?&](?:width|w)=)\d+"#)
    // Includes /logo/<size>/ (clearlogo): DetailView used to
    // bump that segment by hand because this regex missed it.
    nonisolated(unsafe) private static let metahubRegex = try? NSRegularExpression(
        pattern: #"/(poster|background|logo)/(small|medium|large)/"#)
    // Generic /wNNN/ segment only — never "original": on an
    // unknown host the w500 variant of an /original/ file may
    // not exist, and rewriting it 404s a working poster.
    nonisolated(unsafe) private static let genericRegex = try? NSRegularExpression(
        pattern: #"/w\d{3,4}/(?=[^/]+\.(?:jpg|jpeg|png|webp))"#,
        options: [.caseInsensitive])

    static func upgraded(_ urlString: String?,
                         quality: PosterQuality,
                         kind: ArtworkKind) -> String? {
        guard let urlString, !urlString.isEmpty else { return urlString }
        var result = urlString
        // Dispatch on the actual HOST, not a substring: a URL
        // merely containing "image.tmdb.org" in its path/query
        // (or as a subdomain of another host) must not get
        // TMDB sizing rewritten into it. Non-http(s) artwork
        // is passed through untouched; the loader rejects it.
        let host = URL(string: result)?.host?.lowercased() ?? ""
        func hostIs(_ domain: String) -> Bool {
            host == domain || host.hasSuffix("." + domain)
        }

        if hostIs("image.tmdb.org") {
            let target: String
            switch (quality, kind) {
            case (.normal, .poster): target = "w500"
            case (.normal, .backdrop): target = "w780"
            case (.high, .poster): target = "w780"
            case (.high, .backdrop): target = "w1280"
            case (.uhd4k, _): target = "original"
            }
            result = replaceSegment(
                in: result, regex: tmdbRegex,
                with: "/t/p/\(target)/")
            return result
        }

        if hostIs("metahub.space") {
            let target = quality == .normal ? "medium" : "large"
            result = replaceSegment(
                in: result, regex: metahubRegex,
                with: "/$1/\(target)/")
            return result
        }

        // YouTube thumbnails: hqdefault (480px) -> maxresdefault.
        if hostIs("ytimg.com") {
            for name in ["hqdefault", "mqdefault", "sddefault",
                         "default"] where quality != .normal {
                result = result.replacingOccurrences(
                    of: "/\(name).jpg", with: "/maxresdefault.jpg")
            }
            return result
        }

        // Amazon (m.media-amazon.com): bump the sizing token.
        if hostIs("media-amazon.com") {
            let px = quality == .uhd4k ? 2000
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: amazonRegex,
                with: "_SX\(px)_")
            return result
        }

        // Google-hosted (lh3.googleusercontent.com etc.): =w… suffix.
        if hostIs("googleusercontent.com") {
            let px = quality == .uhd4k ? 2000
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: googleRegex,
                with: "=w\(px)")
            return result
        }

        // Query-param sizing (?width=300): request a larger width.
        if result.contains("?width=") || result.contains("&width=")
            || result.contains("?w=") || result.contains("&w=") {
            let px = quality == .uhd4k
                ? (kind == .backdrop ? 2560 : 1280)
                : (quality == .high ? 1280 : 500)
            result = replaceSegment(
                in: result, regex: querySizeRegex,
                with: "$1\(px)")
            return result
        }

        // Generic size segment, e.g. …/w500/… or …/original/…
        let genericTarget: String
        switch (quality, kind) {
        case (.normal, .poster): genericTarget = "w500"
        case (.normal, .backdrop): genericTarget = "w780"
        case (.high, .poster): genericTarget = "w780"
        case (.high, .backdrop): genericTarget = "w1280"
        // Unknown host: "original" may not exist as a variant;
        // w1280 is the largest commonly-served size.
        case (.uhd4k, _): genericTarget = "w1280"
        }
        result = replaceSegment(
            in: result, regex: genericRegex,
            with: "/\(genericTarget)/")
        return result
    }

    /// Highest backdrop variant the source offers, ignoring
    /// the user's poster-quality setting (round 9, items
    /// 12/13: home banner + screensaver must never upscale a
    /// w780 backdrop full-screen). TMDB -> `original`,
    /// Metahub background -> `large`, Amazon/Google/query
    /// sizing -> 2000-2560px, unknown hosts -> w1280 (their
    /// `original` variant may not exist; see `upgraded`).
    /// Decode size is the caller's cap (PosterImage
    /// maxPixelSize), so requesting original does not retain
    /// a full-size bitmap. Nil/empty pass through.
    static func highestBackdrop(_ urlString: String?) -> String? {
        upgraded(urlString, quality: .uhd4k, kind: .backdrop)
    }

    /// THE clearlogo variant (build 44): one size for
    /// Home banner, detail page, detail warm and the
    /// player, so every surface shares one cache key and
    /// one download. TMDB -> w780 (was w1280: multi-MB
    /// PNGs for a <=980pt slot, and the player logo sat
    /// behind the whole detail page at that weight);
    /// Metahub logo -> `medium` (was `large`); Amazon/
    /// Google/query/generic sizing capped at 780px.
    /// Same artwork, smaller file. Nil/empty pass
    /// through; unknown hosts pass through unchanged.
    static func logo(_ urlString: String?) -> String? {
        guard let urlString, !urlString.isEmpty
        else { return urlString }
        let host = URL(string: urlString)?.host?
            .lowercased() ?? ""
        func hostIs(_ domain: String) -> Bool {
            host == domain || host.hasSuffix("." + domain)
        }
        if hostIs("image.tmdb.org") {
            return replaceSegment(
                in: urlString, regex: tmdbRegex,
                with: "/t/p/w780/")
        }
        if hostIs("metahub.space") {
            // Only the logo segment: a Metahub poster/
            // background URL handed here by mistake must
            // not be shrunk.
            return urlString
                .replacingOccurrences(
                    of: "/logo/small/",
                    with: "/logo/medium/")
                .replacingOccurrences(
                    of: "/logo/large/",
                    with: "/logo/medium/")
        }
        if hostIs("media-amazon.com") {
            return replaceSegment(
                in: urlString, regex: amazonRegex,
                with: "_SX780_")
        }
        if hostIs("googleusercontent.com") {
            return replaceSegment(
                in: urlString, regex: googleRegex,
                with: "=w780")
        }
        if urlString.contains("?width=")
            || urlString.contains("&width=")
            || urlString.contains("?w=")
            || urlString.contains("&w=") {
            return replaceSegment(
                in: urlString, regex: querySizeRegex,
                with: "$1" + "780")
        }
        return replaceSegment(
            in: urlString, regex: genericRegex,
            with: "/w780/")
    }

    /// Legacy name; now the unified w780 logo variant
    /// above (build 44), not the largest available.
    static func highestLogo(_ urlString: String?) -> String? {
        logo(urlString)
    }

    private static func replaceSegment(in text: String,
                                       regex: NSRegularExpression?,
                                       with replacement: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: replacement)
    }
}

/// Why an artwork load is happening: on-screen work
/// outranks prefetch at the fetch gate, and prefetch is
/// dropped (not queued unboundedly) when the gate is full.
enum ArtworkLoadPriority: Sendable {
    case visible
    case prefetch
    /// Build 43, item 7: the CURRENT title's clearlogo in
    /// the player session only. Jumps the fetch queue
    /// (evicting prefetch) and bypasses the negative
    /// cache, so a transient failure moments earlier does
    /// not block the player's capped retry for five
    /// minutes. Nothing else may use this priority.
    case playerLogo

    var gatePriority: GatePriority {
        switch self {
        case .prefetch: return .low
        case .visible: return .high
        // Build 44: above visible. Joining an in-flight
        // detail warm PROMOTES that fetch to this tier
        // (ArtworkImageCache.image), so the current
        // title's logo no longer queues FIFO behind the
        // detail backdrop/poster/episodes/cast.
        case .playerLogo: return .critical
        }
    }
}

/// THE clearlogo contract (build 44, item 2): one
/// resolved URL (ArtworkURL.logo — TMDB w780, Metahub
/// medium) and one decode size for Home banner, detail
/// page, detail warm and the player, so all four share
/// a single ArtworkImageCache key/download instead of
/// the old w500-AsyncImage / w1280-1600px split that
/// never hit across surfaces. PlayerEngine's
/// ClearLogoArtwork should delegate here:
///   resolvedURL -> LogoArtwork.resolvedURL
///   maxPixelSize -> LogoArtwork.maxPixelSize
///   seed: _logoImage = State(initialValue:
///       LogoArtwork.cachedImage(logoURLString: request.logo))
///   TMDB fallback -> LogoArtwork.fetchTMDBLogoURL(...)
enum LogoArtwork {
    /// THE logo decode size (bucket 800, matching the
    /// w780 source; was 1600 for a w1280 download).
    static let maxPixelSize: CGFloat = 800

    /// Canonical logo URL, or nil for anything that is
    /// not an http(s) URL with a host. Idempotent:
    /// resolving an already-resolved URL returns it.
    static func resolvedURL(_ logoURLString: String?)
        -> String? {
        guard let logoURLString,
              let url = URL(string: logoURLString
                  .trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return ArtworkURL.logo(logoURLString) ?? logoURLString
    }

    /// Synchronous cache seed (no network, no decode):
    /// a surface whose logo is already warm renders it
    /// on the FIRST frame instead of flashing the plain
    /// title text while an async load notices the hit.
    /// Accepts a raw or already-resolved URL.
    static func cachedImage(logoURLString: String?)
        -> UIImage? {
        guard let resolved = resolvedURL(logoURLString)
        else { return nil }
        return ArtworkImageCache.shared.cachedImage(
            urlString: resolved, maxPixelSize: maxPixelSize)
    }

    /// Async load at the shared key. `.playerLogo` is
    /// for the current title in the player only; it
    /// promotes a queued warm of the same URL to the
    /// critical gate tier on join.
    static func image(
        logoURLString: String?,
        priority: ArtworkLoadPriority = .visible)
        async -> UIImage? {
        guard let resolved = resolvedURL(logoURLString)
        else { return nil }
        return await ArtworkImageCache.shared.image(
            urlString: resolved,
            maxPixelSize: maxPixelSize,
            priority: priority)
    }

    /// Fire-and-forget warm in a detached task no view
    /// lifecycle can cancel. Returns the resolved URL
    /// (for ClearLogoRegistry registration) or nil.
    @discardableResult
    static func warm(
        logoURLString: String?,
        priority: ArtworkLoadPriority = .visible)
        -> String? {
        guard let resolved = resolvedURL(logoURLString)
        else { return nil }
        Task.detached(
            priority: priority == .prefetch
                ? .utility : .userInitiated) {
            _ = await ArtworkImageCache.shared.image(
                urlString: resolved,
                maxPixelSize: maxPixelSize,
                priority: priority)
        }
        return resolved
    }

    /// TMDB clearlogo for a title whose meta carries no
    /// logo (Arabic, then English, then neutral — the
    /// ranking Home/player already used), at the unified
    /// w780 size so a detail-page warm, the Home banner
    /// and the player all share the cache entry. Nil
    /// without a saved token or a resolvable id; callers
    /// run this off the playback path — playback never
    /// waits on it.
    static func fetchTMDBLogoURL(metaID: String?,
                                 type: String,
                                 imdbID: String? = nil)
        async -> String? {
        guard let token = DiscoveryService.tmdbToken()
        else { return nil }
        let isSeries = ["series", "tv", "show"]
            .contains(type.lowercased())
        let resolveType = isSeries ? "series" : "movie"
        var tmdbID: Int?
        if let metaID, !metaID.isEmpty {
            tmdbID = await DiscoveryService.resolveTMDBID(
                metaID: metaID, type: resolveType,
                token: token)
        }
        if tmdbID == nil, let imdbID, !imdbID.isEmpty,
           imdbID != metaID {
            tmdbID = await DiscoveryService.resolveTMDBID(
                metaID: imdbID, type: resolveType,
                token: token)
        }
        guard let tmdbID,
              (1...999_999_999).contains(tmdbID),
              let json = await DiscoveryService.tmdbGET(
                path: "/\(isSeries ? "tv" : "movie")"
                    + "/\(tmdbID)/images"
                    + "?include_image_language=ar,en,null",
                token: token),
              let logos = json["logos"]
                as? [[String: Any]],
              !logos.isEmpty else { return nil }
        func languageRank(_ logo: [String: Any]) -> Int {
            switch logo["iso_639_1"] as? String {
            case "ar": return 0
            case "en": return 1
            case nil: return 2
            default: return 3
            }
        }
        let best = logos.sorted { a, b in
            let rankA = languageRank(a)
            let rankB = languageRank(b)
            if rankA != rankB { return rankA < rankB }
            let voteA = (a["vote_average"] as? NSNumber)?
                .doubleValue ?? 0
            let voteB = (b["vote_average"] as? NSNumber)?
                .doubleValue ?? 0
            if voteA != voteB { return voteA > voteB }
            let widthA = (a["width"] as? NSNumber)?
                .intValue ?? 0
            let widthB = (b["width"] as? NSNumber)?
                .intValue ?? 0
            return widthA > widthB
        }.first
        guard let path = best?["file_path"] as? String,
              path.hasPrefix("/"), path.count <= 300,
              !path.contains(".."), !path.contains("?"),
              !path.contains("#"),
              path.allSatisfy({
                  $0.isLetter || $0.isNumber
                      || "/._-".contains($0)
              }) else { return nil }
        return "https://image.tmdb.org/t/p/w780" + path
    }
}

/// Downsampling image cache: decode at (roughly) display size.
final class ArtworkImageCache: @unchecked Sendable {
    static let shared = ArtworkImageCache()
    /// Poster/logo bitmaps.
    private let cache = NSCache<NSString, UIImage>()
    /// Backdrop bitmaps live apart (round 10 perf): one
    /// 4K banner bitmap costs as much as dozens of
    /// posters, and in a shared cache every hero rotation
    /// evicted the poster rows behind it. Large decode
    /// buckets (>= 1800 px: banners/backdrops; posters and
    /// logos stay <= 1600) route here.
    private let backdropCache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let lock = NSLock()
    /// In-flight fetch plus how many callers still want
    /// it: when the last caller goes away (scrolled
    /// offscreen, page left) the fetch is cancelled
    /// instead of downloading artwork nobody will see.
    private struct InFlight {
        var task: Task<FetchOutcome, Never>
        var waiters: Int
        /// Gate handle for this fetch, so a more urgent
        /// joiner can promote it while it is queued.
        var gateToken: ConcurrencyGate.Token
    }
    private enum FetchOutcome {
        case image(UIImage?)
        /// Gate queue full: not a failure, never
        /// negative-cached; a later visible request
        /// retries immediately.
        case dropped
    }
    private var inFlight: [String: InFlight] = [:]
    /// Recently failed URLs -> failure time (negative cache).
    private var failures: [String: Date] = [:]
    private static let failureTTL: TimeInterval = 5 * 60
    /// Hard cap on one artwork download (4K originals are a
    /// few MB; anything past this is not a poster).
    private static let maxDownloadBytes = 24 * 1024 * 1024
    /// Disk entries expire: artwork URLs are not immutable
    /// (a poster can be replaced at the same URL), and the
    /// mtime touch on hit previously kept entries forever.
    private static let diskTTL: TimeInterval = 30 * 24 * 3600
    /// Bounded fetch concurrency across ALL hosts (the
    /// per-host connection cap does not bound total tasks),
    /// with a bounded, priority-ordered, cancellable
    /// queue: visible posters jump prefetch, prefetch is
    /// evicted/dropped when the queue is full, and a
    /// cancelled waiter leaves the queue.
    private static let maxQueuedFetches = 48
    private let fetchGate = ConcurrencyGate(limit: 6)

    /// On-disk layer (items 20/35): original bytes in
    /// Caches/WamdaArtwork keyed by SHA-256 of the URL, capped at
    /// 256 MB with oldest-first pruning. Revisiting a row after
    /// relaunch decodes from disk instead of refetching; the
    /// URLCache alone was opaque and evicted unpredictably.
    private static let diskCapBytes: Int64 = 192 * 1024 * 1024
    private let diskQueue = DispatchQueue(
        label: "wamda.artwork.disk", qos: .utility)
    private var writesSincePrune = 0

    private static var diskDirectory: URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = caches.appendingPathComponent(
            "WamdaArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func diskURL(for urlString: String) -> URL? {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory?.appendingPathComponent(name)
    }

    private init() {
        cache.countLimit = 220
        // ~40 MB of poster bitmaps: rows stay warm without
        // pressuring tvOS memory alongside the player.
        cache.totalCostLimit = 40 * 1024 * 1024
        // Backdrops: few, huge. Their own budget so hero
        // rotation cannot evict posters (and vice versa).
        backdropCache.countLimit = 10
        backdropCache.totalCostLimit = 40 * 1024 * 1024
        let config = URLSessionConfiguration.default
        // No URLCache disk layer: WamdaArtwork already keeps
        // originals on disk (256 MB cap) — the URLCache copy
        // doubled disk + memory for the same bytes.
        config.urlCache = URLCache(
            memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0)
        // Idle timeout 20 s, TOTAL resource timeout 25 s:
        // a slow-drip server resetting the idle timer byte
        // by byte used to hold a fetch slot for minutes.
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: config)
    }

    /// Which memory cache a decode bucket belongs to.
    private func memoryCache(forBucket bucket: Int)
        -> NSCache<NSString, UIImage> {
        bucket >= 1800 ? backdropCache : cache
    }

    /// Coarse size bucket: display sizes within 200px share a bitmap.
    private static func bucket(for maxPixelSize: CGFloat) -> Int {
        // Clamp both ends: an unbounded maxPixelSize (bad
        // layout math) must not decode a gigapixel bitmap.
        min(3840, max(200,
            Int((maxPixelSize / 200).rounded(.up)) * 200))
    }

    private static func key(urlString: String,
                            maxPixelSize: CGFloat) -> String {
        "\(urlString)|\(bucket(for: maxPixelSize))"
    }

    /// Synchronous cache hit (no network, no decode) so scrolling
    /// cells render artwork immediately instead of flashing.
    func cachedImage(urlString: String,
                     maxPixelSize: CGFloat) -> UIImage? {
        let bucket = Self.bucket(for: maxPixelSize)
        return memoryCache(forBucket: bucket).object(
            forKey: Self.key(urlString: urlString,
                             maxPixelSize: maxPixelSize)
                as NSString)
    }

    /// Loads an image downsampled so its longest side is about
    /// `maxPixelSize` (display points × 2 for tvOS rendering).
    /// Memory cache is checked BEFORE any queueing; identical
    /// in-flight loads join one fetch; when the last caller
    /// is cancelled (scrolled offscreen) the fetch itself is
    /// cancelled and the miss is NOT negative-cached.
    func image(urlString: String, maxPixelSize: CGFloat,
               priority: ArtworkLoadPriority = .visible)
        async -> UIImage? {
        let bucket = Self.bucket(for: maxPixelSize)
        let key = Self.key(urlString: urlString,
                           maxPixelSize: maxPixelSize)
        if let cached = memoryCache(forBucket: bucket)
            .object(forKey: key as NSString) {
            return cached
        }
        // Prefetch never piles onto a full queue.
        if priority == .prefetch,
           fetchGate.waiterCount >= Self.maxQueuedFetches {
            return nil
        }
        // NSLock.lock()/unlock() are unavailable from async
        // contexts (noasync); withLock is the async-safe
        // scoped form (tvOS 16+). Never held across an await.
        enum Lookup {
            case joined(Task<FetchOutcome, Never>)
            case recentlyFailed
        }
        let lookup: Lookup = lock.withLock {
            if var existing = inFlight[key] {
                existing.waiters += 1
                inFlight[key] = existing
                // Promotion on join (build 44): the
                // player joining the detail page's queued
                // logo warm raises that fetch above every
                // visible artwork fetch instead of
                // inheriting its FIFO place. No-op when
                // the fetch is already running/granted.
                existing.gateToken.promote(
                    to: priority.gatePriority)
                return .joined(existing.task)
            }
            if priority != .playerLogo,
               let failedAt = failures[urlString],
               Date().timeIntervalSince(failedAt)
                   < Self.failureTTL {
                return .recentlyFailed
            }
            let taskPriority: TaskPriority =
                priority == .prefetch
                ? .utility : .userInitiated
            // Token first, task second: a joiner arriving
            // before the fetch reaches the gate can still
            // promote it (the gate reads the promoted
            // priority when the fetch queues).
            let gateToken = fetchGate.makeToken(
                priority: priority.gatePriority)
            let task = Task.detached(
                priority: taskPriority) { [self] in
                await self.fetch(
                    urlString: urlString,
                    maxPixelSize: CGFloat(bucket),
                    priority: priority,
                    gateToken: gateToken)
            }
            inFlight[key] = InFlight(
                task: task, waiters: 1, gateToken: gateToken)
            return .joined(task)
        }
        let task: Task<FetchOutcome, Never>
        switch lookup {
        case .joined(let joined):
            task = joined
        case .recentlyFailed:
            return nil
        }
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [self] in
            // Last interested caller gone: stop the fetch
            // (queued waiters leave the gate queue, the
            // download itself is cancelled). Other waiters
            // keep it alive.
            var toCancel: Task<FetchOutcome, Never>?
            lock.withLock {
                if let entry = inFlight[key],
                   entry.waiters <= 1 {
                    toCancel = entry.task
                }
            }
            toCancel?.cancel()
        }
        let image: UIImage?
        let dropped: Bool
        switch outcome {
        case .image(let loaded):
            image = loaded
            dropped = false
        case .dropped:
            image = nil
            dropped = true
        }
        lock.withLock {
            if var entry = inFlight[key] {
                entry.waiters -= 1
                if entry.waiters <= 0 {
                    inFlight.removeValue(forKey: key)
                } else {
                    inFlight[key] = entry
                }
            }
            if let image {
                let cost = Int(image.size.width
                    * image.size.height * 4)
                memoryCache(forBucket: bucket).setObject(
                    image, forKey: key as NSString, cost: cost)
                failures.removeValue(forKey: urlString)
            } else if !dropped, !Task.isCancelled {
                // Real failure only: dropped (queue full)
                // and cancelled (offscreen) loads retry
                // immediately next time.
                if failures.count > 400 {
                    let cutoff = Date().addingTimeInterval(
                        -Self.failureTTL)
                    failures = failures.filter {
                        $0.value > cutoff
                    }
                    if failures.count > 400 {
                        let sorted = failures.sorted {
                            $0.value < $1.value
                        }
                        failures = Dictionary(
                            uniqueKeysWithValues:
                                sorted.suffix(200).map {
                                    ($0.key, $0.value)
                                })
                    }
                }
                failures[urlString] = Date()
            }
        }
        return image
    }

    /// Disk first (no gate: a local decode must not queue
    /// behind network downloads), then network + decode
    /// through the bounded priority gate. Always off the
    /// main actor (detached task in `image`).
    private func fetch(urlString: String,
                       maxPixelSize: CGFloat,
                       priority: ArtworkLoadPriority,
                       gateToken: ConcurrencyGate.Token)
        async -> FetchOutcome {
        if Task.isCancelled { return .image(nil) }
        if let disk = diskImage(urlString: urlString,
                                maxPixelSize: maxPixelSize) {
            return .image(disk)
        }
        do {
            try await fetchGate.acquire(
                token: gateToken,
                maxWaiters: Self.maxQueuedFetches,
                evictLowerPriority: priority != .prefetch)
        } catch is ConcurrencyGateError {
            return .dropped
        } catch {
            return .image(nil)
        }
        let image = await networkImage(
            urlString: urlString, maxPixelSize: maxPixelSize)
        fetchGate.release()
        return .image(image)
    }

    /// On-disk original -> decoded bitmap, or nil when
    /// absent/expired/undecodable (expired files are
    /// removed so they cannot shadow the network copy).
    private func diskImage(urlString: String,
                           maxPixelSize: CGFloat) -> UIImage? {
        if let file = Self.diskURL(for: urlString) {
            let values = try? file.resourceValues(forKeys: [
                .fileSizeKey, .creationDateKey])
            let size = values?.fileSize ?? 0
            let age = values?.creationDate.map {
                Date().timeIntervalSince($0)
            } ?? .infinity
            if size > 0, size <= Self.maxDownloadBytes,
               age < Self.diskTTL,
               let data = try? Data(contentsOf: file),
               !data.isEmpty,
               let image = Self.downsample(
                   data: data, maxPixelSize: maxPixelSize) {
                // Touch mtime so pruning keeps recently used
                // artwork (creation date still drives expiry).
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: file.path)
                return image
            }
            if size > 0 {
                // Expired, oversize or undecodable: drop it so
                // it cannot shadow the network copy forever.
                try? FileManager.default.removeItem(at: file)
            }
        }
        return nil
    }

    /// Network download + decode (gate slot held by caller).
    private func networkImage(urlString: String,
                              maxPixelSize: CGFloat)
        async -> UIImage? {
        if Task.isCancelled { return nil }
        // Scheme validation: artwork is http(s) with a host.
        // file:/data: URLs from add-on metadata must never be
        // read by the image loader.
        guard let url = URL(string: urlString
                .trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        do {
            let (data, response) = try await downloadCapped(url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty,
                  let image = Self.downsample(
                    data: data, maxPixelSize: maxPixelSize)
            else { return nil }
            storeOnDisk(data: data, urlString: urlString)
            return image
        } catch {
            return nil
        }
    }

    /// Streaming download enforcing `maxDownloadBytes` during
    /// transfer (delegate chunks), not after buffering.
    private func downloadCapped(_ url: URL)
        async throws -> (Data, URLResponse) {
        let delegate = ArtworkDownloadDelegate(
            maxBytes: Self.maxDownloadBytes)
        // Shared session: reuse connections and TLS handshakes.
        let task = session.dataTask(with: url)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func storeOnDisk(data: Data, urlString: String) {
        guard data.count <= Self.maxDownloadBytes else { return }
        diskQueue.async { [weak self] in
            guard let file = Self.diskURL(for: urlString) else {
                return
            }
            try? data.write(to: file, options: [.atomic])
            guard let self else { return }
            self.writesSincePrune += 1
            if self.writesSincePrune >= 40 {
                self.writesSincePrune = 0
                Self.pruneDiskCache()
            }
        }
    }

    /// Oldest-first prune down to the cap. Runs on diskQueue.
    private static func pruneDiskCache() {
        guard let dir = diskDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [
                    .fileSizeKey, .contentModificationDateKey])
        else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((file, size,
                            values?.contentModificationDate
                                ?? .distantPast))
        }
        // Expired entries go first, cap or no cap. (mtime is
        // the LRU touch; creation-age expiry is enforced on
        // read, this bounds files never read again.)
        let cutoff = Date().addingTimeInterval(-diskTTL)
        for entry in entries where entry.modified < cutoff {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
        guard total > diskCapBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified })
        where total > diskCapBytes
            && entry.modified >= cutoff {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    /// Warm memory+disk for upcoming rows (hero neighbours, next
    /// catalog row). Fire-and-forget, de-duplicated by `image`.
    func prefetch(urlStrings: [String], maxPixelSize: CGFloat) {
        // Cap + dedupe: prefetch is a hint, not a bulk
        // download queue.
        var seen = Set<String>()
        let capped = urlStrings.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }.prefix(24)
        for urlString in capped {
            Task.detached(priority: .utility) { [weak self] in
                _ = await self?.image(
                    urlString: urlString,
                    maxPixelSize: maxPixelSize,
                    priority: .prefetch)
            }
        }
    }

    /// Memory-warning purge: decoded bitmaps + in-flight
    /// bookkeeping go, disk originals stay for fast re-decode.
    func purgeMemory() {
        cache.removeAllObjects()
        backdropCache.removeAllObjects()
        lock.withLock {
            for entry in inFlight.values {
                entry.task.cancel()
            }
            inFlight.removeAll()
            failures.removeAll()
        }
    }

    /// Drop memory + disk artwork (Settings cache clear).
    func clearAll() {
        cache.removeAllObjects()
        backdropCache.removeAllObjects()
        lock.withLock {
            for entry in inFlight.values {
                entry.task.cancel()
            }
            inFlight.removeAll()
            failures.removeAll()
        }
        diskQueue.async {
            if let dir = Self.diskDirectory {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData, options as CFDictionary) else { return nil }
        // Dimension guard before decode: a tiny compressed
        // file can declare gigapixel dimensions (decompression
        // bomb) and thumbnail creation would try to honour it.
        if let properties = CGImageSourceCopyPropertiesAtIndex(
                source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth]
               as? Int,
           let height = properties[kCGImagePropertyPixelHeight]
               as? Int,
           width > 12_000 || height > 12_000
               || width * height > 80_000_000 {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Delegate for ArtworkImageCache.downloadCapped: accumulates
/// at most `maxBytes`, rejects non-http(s) redirects, resumes
/// the continuation exactly once.
private final class ArtworkDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var finished = false
    var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    private func finish(
        _ result: Result<(Data, URLResponse), Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        self.response = response
        lock.unlock()
        if response.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive chunk: Data
    ) {
        lock.lock()
        data.append(chunk)
        let overCap = data.count > maxBytes
        lock.unlock()
        if overCap {
            dataTask.cancel()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let collected = data
        let response = self.response
        lock.unlock()
        if let error {
            finish(.failure(error))
            return
        }
        guard let response else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        finish(.success((collected, response)))
    }
}
