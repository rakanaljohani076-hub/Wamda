import Foundation

/// In-memory add-on response cache (round 10 perf).
/// Add-on answers used to be refetched on every page
/// return / row reappear: the HTTP cache is deliberately
/// bypassed (URL-keyed caching served the pre-Arabic
/// English answer — see `get`), so freshness is bounded
/// here instead, keyed by full URL + Accept-Language:
/// catalogs 15 min, meta 10 min, stream sources 3 min
/// (signed URLs expire), subtitles 10 min. Manifests are
/// never cached (re-import must see the new manifest),
/// errors are never cached, and search catalogs get a
/// short 2 min (results churn; re-typing a term still
/// hits the cache). Bounded by entries and total bytes,
/// oldest evicted first. Bodies only — decoding still
/// happens per call, which is far cheaper than the
/// network round-trip it replaces.
final class AddonResponseCache: @unchecked Sendable {
    static let shared = AddonResponseCache()

    private struct Entry {
        var data: Data
        var storedAt: Date
        var ttl: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var totalBytes = 0
    private static let maxEntries = 96
    private static let maxBytes = 32 * 1024 * 1024

    /// TTL for a resource URL, nil = never cache.
    static func ttl(for urlString: String) -> TimeInterval? {
        if urlString.contains("/manifest.json") {
            return nil
        }
        if urlString.contains("/catalog/") {
            return urlString.contains("search=")
                ? 120 : 15 * 60
        }
        if urlString.contains("/meta/") { return 10 * 60 }
        if urlString.contains("/stream/") { return 3 * 60 }
        if urlString.contains("/subtitles/") {
            return 10 * 60
        }
        return nil
    }

    func data(forKey key: String) -> Data? {
        lock.withLock {
            guard let entry = entries[key] else { return nil }
            if Date().timeIntervalSince(entry.storedAt)
                >= entry.ttl {
                totalBytes -= entry.data.count
                entries.removeValue(forKey: key)
                return nil
            }
            return entry.data
        }
    }

    func store(_ data: Data, forKey key: String,
               ttl: TimeInterval) {
        guard data.count <= 12 * 1024 * 1024 else { return }
        lock.withLock {
            if let old = entries[key] {
                totalBytes -= old.data.count
            }
            entries[key] = Entry(data: data,
                                 storedAt: Date(), ttl: ttl)
            totalBytes += data.count
            // Evict oldest until inside both bounds.
            while entries.count > Self.maxEntries
                    || totalBytes > Self.maxBytes {
                guard let oldest = entries.min(by: {
                    $0.value.storedAt < $1.value.storedAt
                }) else { break }
                totalBytes -= oldest.value.data.count
                entries.removeValue(forKey: oldest.key)
            }
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
            totalBytes = 0
        }
    }
}

/// Generic client for the Stremio add-on protocol (HTTP transport).
/// Spec: https://stremio.github.io/stremio-addon-sdk/protocol.html
///
/// Wamda ships with no add-ons. Every request here goes to a base URL the
/// user imported themselves.
struct AddonClient {
    var session: URLSession = .shared
    /// Preferred metadata language (item 21). Propagation, in
    /// order of safety:
    /// 1. `Accept-Language` header on EVERY request — the route
    ///    Stremio itself relies on for add-ons that localize by
    ///    header, and harmless to add-ons that ignore it. This
    ///    was missing entirely, so header-localizing add-ons
    ///    answered in their English default while the same
    ///    add-on in Stremio answered Arabic.
    /// 2. The protocol `language` extra arg, with the add-on's
    ///    own declared option spelling, ONLY where the manifest
    ///    declares a language surface (catalog extra / config).
    ///    Unknown extras are never sent blindly up front — some
    ///    add-ons 404 on them, which would blank catalogs.
    /// 3. For meta only: when the plain answer is not in the
    ///    preferred language, retry with the extra arg and then
    ///    a `?language=` query, keeping whichever answer is
    ///    actually more Arabic. A failed retry changes nothing.
    /// Add-ons that bake language into their manifest URL config
    /// (AIOMetadata etc.) keep working through all of this: the
    /// config path segment is never touched.
    var preferredLanguage: String? = "ar"

    /// Accept-Language value for the preferred language.
    private var acceptLanguage: String? {
        guard let preferredLanguage, !preferredLanguage.isEmpty
        else { return nil }
        if preferredLanguage.lowercased().hasPrefix("ar") {
            return "ar-SA,ar;q=0.9,en;q=0.5"
        }
        return "\(preferredLanguage),en;q=0.5"
    }

    enum ClientError: LocalizedError {
        case badURL(String)
        case httpStatus(Int, String)
        case emptyResponse
        case invalidManifest(String)
        case badResponse(String)
        case tooLarge(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .badURL(let url): return "رابط غير صالح: \(url)"
            case .httpStatus(let code, let url): return "HTTP \(code) — \(url)"
            case .emptyResponse: return "استجابة فارغة من الإضافة"
            case .invalidManifest(let url):
                return "الرابط ما رجّع manifest إضافة صالح (تأكد أنه رابط manifest.json من صفحة إعداد الإضافة): \(url)"
            case .badResponse(let url):
                return "الإضافة رجّعت ردًا غير مفهوم: \(url)"
            case .tooLarge(let url):
                return "رد الإضافة أكبر من الحد المسموح: \(url)"
            case .timedOut(let url):
                return "الإضافة ما ردّت في الوقت المحدد: \(url)"
            }
        }
    }

    // MARK: Manifest

    func fetchManifest(manifestURL: String) async throws -> AddonManifest {
        let manifest: AddonManifest = try await get(
            manifestURL, timeout: 12, maxBytes: 2_000_000)
        // Tolerant decoding accepts ANY JSON object (an error
        // page, a configure-page API…), which used to import a
        // nameless empty add-on that never produced anything.
        // A real manifest always carries an id and at least
        // catalogs or resources.
        guard !manifest.id.isEmpty,
              (manifest.catalogs?.isEmpty == false)
                || (manifest.resources?.isEmpty == false)
        else {
            throw ClientError.invalidManifest(manifestURL)
        }
        // Cap declared surfaces: a manifest listing thousands
        // of catalogs would fan out into thousands of home
        // rows / search jobs downstream.
        var capped = manifest
        if let catalogs = capped.catalogs, catalogs.count > 200 {
            capped.catalogs = Array(catalogs.prefix(200))
        }
        if let resources = capped.resources, resources.count > 50 {
            capped.resources = Array(resources.prefix(50))
        }
        return capped
    }

    // MARK: Resources

    func catalog(
        addon: InstalledAddon,
        type: String,
        catalogID: String,
        extra: [String: String] = [:]
    ) async throws -> [MetaPreview] {
        var extra = extra
        if extra["language"] == nil, let preferredLanguage,
           let declared = addon.manifest.declaredLanguageValue(
               preferred: preferredLanguage,
               catalogType: type, catalogID: catalogID) {
            extra["language"] = declared
        }
        // Required extras beyond search/language (genre, year…)
        // must be present or the add-on 404s the whole catalog
        // — search into such a catalog silently returned
        // nothing. Fill each from its declared options,
        // preferring an "all/none" choice.
        if let catalog = addon.manifest.catalogs?.first(where: {
            $0.type == type && $0.id == catalogID
        }) {
            for declared in catalog.extra ?? []
            where declared.isRequired == true
                && extra[declared.name] == nil
                && declared.name != "search"
                && declared.name != "language"
                && declared.name != "skip" {
                let options = declared.options ?? []
                if let all = options.first(where: {
                    let value = $0.lowercased()
                    return value.contains("all")
                        || value.contains("none")
                        || $0.contains("الكل")
                }) {
                    extra[declared.name] = all
                } else if let first = options.first {
                    extra[declared.name] = first
                }
            }
        }
        let url = resourceURL(
            addon: addon, resource: "catalog",
            type: type, id: catalogID, extra: extra)
        let response: CatalogResponse = try await get(
            url, timeout: 15, maxBytes: 12_000_000)
        // Drop id-less/name-less rows: duplicate empty IDs
        // collide in SwiftUI lists and posters vanish. The cap
        // keeps a runaway catalog from flooding layout/memory;
        // rows/search cap far below this anyway.
        // Cap AFTER filtering: prefix-then-filter let a
        // catalog whose first 1000 rows were id-less return
        // nothing despite valid rows behind them. Lazy so
        // scanning stops once the cap is filled.
        return Array(response.metas.lazy.compactMap { meta in
            guard !meta.id.isEmpty, !meta.name.isEmpty
            else { return nil }
            var copy = meta
            copy.sourceManifestURL = addon.manifestURL
            return copy
        }.prefix(1000))
    }

    /// Stremio's public Cinemeta, used only when no installed
    /// add-on could describe an IMDb title.
    func cinemetaMeta(type: String, id: String) async -> MetaDetail? {
        let url = "https://v3-cinemeta.strem.io/meta/\(type)/\(id).json"
        let response: MetaResponse? = try? await get(
            url, timeout: 12, maxBytes: 8_000_000)
        guard let meta = response?.meta, !meta.id.isEmpty else {
            return nil
        }
        return meta
    }

    func meta(addon: InstalledAddon, type: String, id: String) async throws -> MetaDetail {
        // Collect every answer this add-on gives (declared-
        // language, plain, extra-arg retry, query retry) and
        // MERGE them field-by-field preferring Arabic. Retries
        // are bounded three ways the old flow lacked: a total
        // time budget (four sequential 20 s requests per add-on
        // blocked the detail page for over a minute), a stop
        // when a retry stops improving the Arabic score (an
        // add-on that simply has no Arabic synopsis was asked
        // four times on every open), and no retry at all for a
        // merely-absent description beyond one extra attempt.
        var answers: [MetaDetail] = []
        var lastError: Error?
        let started = Date()
        func fetch(_ url: String) async {
            guard !Task.isCancelled,
                  Date().timeIntervalSince(started) < 16 else {
                return
            }
            do {
                let response: MetaResponse = try await get(
                    url, timeout: 12, maxBytes: 8_000_000)
                if !response.meta.id.isEmpty
                    || !response.meta.name.isEmpty {
                    answers.append(response.meta)
                }
            } catch {
                lastError = error
            }
        }
        func arabicScore() -> Int {
            Self.mergedMeta(answers).map(Self.metaArabicScore) ?? -1
        }
        let plainURL = resourceURL(
            addon: addon, resource: "meta", type: type, id: id)
        if let preferredLanguage,
           let declared = addon.manifest.declaredLanguageValue(
               preferred: preferredLanguage) {
            await fetch(resourceURL(
                addon: addon, resource: "meta",
                type: type, id: id,
                extra: ["language": declared]))
        }
        if answers.isEmpty || needsArabicRetry(answers) {
            await fetch(plainURL)
        }
        if needsArabicRetry(answers), let preferredLanguage,
           preferredLanguage.lowercased().hasPrefix("ar") {
            // Undeclared surface but a non-Arabic field remains:
            // the add-on may still honour the extra arg or a
            // language query. Each further retry only happens
            // when the previous one actually improved things
            // (or nothing has answered yet — last resort).
            let beforeExtra = arabicScore()
            await fetch(resourceURL(
                addon: addon, resource: "meta",
                type: type, id: id,
                extra: ["language": preferredLanguage]))
            if needsArabicRetry(answers),
               answers.isEmpty || arabicScore() > beforeExtra {
                let separator = plainURL.contains("?") ? "&" : "?"
                await fetch(plainURL
                    + separator + "language=\(preferredLanguage)")
            }
        }
        guard let merged = Self.mergedMeta(answers) else {
            throw lastError ?? ClientError.emptyResponse
        }
        return merged
    }

    /// Single-request meta for trailer lookup (round 8).
    /// The full `meta(...)` Arabic-retry chain (up to four
    /// sequential requests, 16 s budget) is right for the
    /// detail page but made poster-focus preview arrive
    /// long after the dwell delay — the user had already
    /// moved on. A trailer URL does not need localized
    /// fields, so one plain request (Accept-Language still
    /// rides along via `get`) is enough.
    func trailerMeta(addon: InstalledAddon, type: String,
                     id: String) async -> MetaDetail? {
        let url = resourceURL(
            addon: addon, resource: "meta", type: type, id: id)
        let response: MetaResponse? = try? await get(
            url, timeout: 8, maxBytes: 8_000_000)
        guard let meta = response?.meta,
              !meta.id.isEmpty || !meta.name.isEmpty
        else { return nil }
        return meta
    }

    /// True while a headline field is present but not Arabic
    /// (name OR description — either missing Arabic is worth a
    /// retry). A description that is simply absent everywhere
    /// is not, on its own: the old rule retried the full chain
    /// for every title an add-on had no synopsis for.
    private func needsArabicRetry(_ answers: [MetaDetail]) -> Bool {
        guard let preferredLanguage,
              preferredLanguage.lowercased().hasPrefix("ar")
        else { return false }
        if answers.isEmpty { return true }
        guard let best = Self.mergedMeta(answers) else {
            return true
        }
        if Self.arabicScore(best.name) == 0 { return true }
        if let description = best.description,
           !description.trimmingCharacters(
               in: .whitespacesAndNewlines).isEmpty,
           Self.arabicScore(description) == 0 {
            return true
        }
        return false
    }

    /// Build 50, item 5: may `candidate` replace
    /// `current` as a work/episode synopsis on a metadata
    /// refresh? An Arabic synopsis is NEVER overwritten
    /// by an English/non-Arabic one, however the answers
    /// arrive or whichever add-on answered last. A new
    /// Arabic synopsis replaces a non-Arabic or emptier
    /// Arabic one; a non-Arabic one only fills a gap.
    /// (The old arabicScore-only comparison counted
    /// Arabic-Indic digits/punctuation, so a long English
    /// text carrying a few could outscore short Arabic.)
    static func synopsisWins(candidate: String?,
                             over current: String?) -> Bool {
        func present(_ value: String?) -> Bool {
            !(value?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        guard present(candidate) else { return false }
        guard present(current) else { return true }
        let candidateArabic = L10n.containsArabic(
            candidate ?? "")
        let currentArabic = L10n.containsArabic(
            current ?? "")
        if candidateArabic != currentArabic {
            return candidateArabic
        }
        return candidateArabic
            && arabicScore(candidate ?? "")
                > arabicScore(current ?? "")
    }

    /// Field-by-field merge of meta answers, Arabic preferred,
    /// empty treated as missing (an empty-string description
    /// used to block the Arabic one from another answer).
    static func mergedMeta(_ answers: [MetaDetail]) -> MetaDetail? {
        guard var merged = answers.max(by: {
            metaArabicScore($0) < metaArabicScore($1)
        }) else { return nil }
        for other in answers {
            mergeFields(from: other, into: &merged)
        }
        return merged
    }

    static func mergeFields(from other: MetaDetail,
                            into merged: inout MetaDetail) {
        func missing(_ value: String?) -> Bool {
            value?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true
        }
        if arabicScore(other.name) > arabicScore(merged.name)
            || (missing(merged.name) && !missing(other.name)) {
            merged.name = other.name
            // Poster/logo usually carry the localized title
            // art with the Arabic name; take them together.
            if let poster = other.poster { merged.poster = poster }
            if let logo = other.logo { merged.logo = logo }
            if let background = other.background {
                merged.background = background
            }
        }
        if synopsisWins(candidate: other.description,
                        over: merged.description) {
            merged.description = other.description
        }
        if arabicScore((other.genres ?? []).joined())
            > arabicScore((merged.genres ?? []).joined())
            || (merged.genres?.isEmpty ?? true)
                && !(other.genres?.isEmpty ?? true) {
            merged.genres = other.genres
        }
        merged.videos = mergedVideos(
            merged.videos, other.videos)
        // Cast is a UNION, not winner-takes-all: the richer-
        // photo answer used to replace a longer name-only list
        // wholesale, truncating the full cast to whichever
        // add-on had photos. Fill photo/role gaps by name and
        // append people only the other answer knew.
        merged.castCredits = mergedCast(
            merged.castCredits, other.castCredits)
        if merged.cast?.values.isEmpty ?? true {
            merged.cast = other.cast
        }
        if merged.director?.values.isEmpty ?? true {
            merged.director = other.director
        }
        // Fill gaps from any answer, Arabic or not.
        if missing(merged.poster) { merged.poster = other.poster }
        if missing(merged.background) {
            merged.background = other.background
        }
        if missing(merged.logo) { merged.logo = other.logo }
        // Recommendations/trailers union too: a direct-URL
        // trailer in any answer must survive a YouTube-only
        // answer that happened to merge first.
        var recIDs = Set((merged.recommendations ?? []).map(\.id))
        var recommendations = merged.recommendations ?? []
        for rec in other.recommendations ?? []
        where recommendations.count < 60
            && recIDs.insert(rec.id).inserted {
            recommendations.append(rec)
        }
        merged.recommendations = recommendations
        var trailerKeys = Set((merged.trailerStreams ?? []).map {
            $0.url ?? $0.ytId ?? ""
        })
        var trailers = merged.trailerStreams ?? []
        for trailer in other.trailerStreams ?? []
        where trailers.count < 20 {
            let key = trailer.url ?? trailer.ytId ?? ""
            if !key.isEmpty, trailerKeys.insert(key).inserted {
                trailers.append(trailer)
            }
        }
        merged.trailerStreams = trailers
        if merged.imdbRating == nil {
            merged.imdbRating = other.imdbRating
        }
        if missing(merged.imdbID) { merged.imdbID = other.imdbID }
        if missing(merged.runtime) { merged.runtime = other.runtime }
        if missing(merged.releaseInfo) {
            merged.releaseInfo = other.releaseInfo
        }
        if merged.year == nil { merged.year = other.year }
        if missing(merged.certification) {
            merged.certification = other.certification
        }
        if missing(merged.status) { merged.status = other.status }
    }

    /// Union of two cast lists by (case-insensitive) name,
    /// filling photo/role gaps; order = first list, then
    /// newcomers. Directors stay where their source put them.
    static func mergedCast(_ base: [MetaCastCredit],
                           _ other: [MetaCastCredit])
        -> [MetaCastCredit] {
        var result = Array(base.prefix(300))
        var indexByName: [String: Int] = [:]
        for (index, credit) in result.enumerated() {
            indexByName[credit.name.lowercased()] = index
        }
        for credit in other.prefix(300) {
            let key = credit.name.lowercased()
            guard let index = indexByName[key] else {
                indexByName[key] = result.count
                result.append(credit)
                continue
            }
            if result[index].photoURL == nil {
                result[index].photoURL = credit.photoURL
            }
            if result[index].role == nil {
                result[index].role = credit.role
            }
            result[index].isDirector = result[index].isDirector
                || credit.isDirector
        }
        return Array(result.prefix(300))
    }

    /// Episodes in broadcast order (season, then episode,
    /// then air date), duplicates of one season/episode
    /// collapsed to the richer copy. Add-ons return videos in
    /// arbitrary order and merged answers appended missing
    /// episodes at the end, so the row (and next/previous)
    /// ran out of order.
    static func sortedVideos(_ videos: [MetaVideo]?)
        -> [MetaVideo]? {
        guard let videos, !videos.isEmpty else { return videos }
        var byKey: [String: MetaVideo] = [:]
        var order: [String] = []
        // Long-running series pass 1000 episodes; 3000 is a
        // runaway guard, not a content limit.
        for video in videos.prefix(3000) {
            let key: String
            if let season = video.season,
               let episode = video.episodeNumber {
                key = "s\(season)e\(episode)"
            } else {
                key = video.id
            }
            if let existing = byKey[key] {
                func richness(_ v: MetaVideo) -> Int {
                    (v.thumbnail != nil ? 2 : 0)
                        + ((v.overview ?? v.description) != nil
                           ? 1 : 0)
                        + arabicScore(v.displayTitle)
                }
                // Build 50, item 5: collapse by MERGING,
                // not winner-takes-all — the richer copy
                // (a still, say) used to discard the other
                // copy's Arabic episode synopsis/title
                // wholesale when it won on thumbnail alone.
                var winner = richness(video)
                    > richness(existing) ? video : existing
                let loser = richness(video)
                    > richness(existing) ? existing : video
                let loserOverview = [loser.overview,
                                     loser.description]
                    .compactMap { $0 }
                    .first(where: L10n.containsArabic)
                    ?? loser.overview ?? loser.description
                let winnerOverview = [winner.overview,
                                      winner.description]
                    .compactMap { $0 }
                    .first(where: L10n.containsArabic)
                    ?? winner.overview ?? winner.description
                if synopsisWins(candidate: loserOverview,
                                over: winnerOverview) {
                    winner.overview = loserOverview
                }
                if arabicScore(loser.displayTitle)
                    > arabicScore(winner.displayTitle) {
                    winner.title = loser.title ?? loser.name
                    winner.name = loser.name
                }
                if winner.thumbnail == nil {
                    winner.thumbnail = loser.thumbnail
                }
                if winner.released == nil {
                    winner.released = loser.released
                }
                byKey[key] = winner
            } else {
                byKey[key] = video
                order.append(key)
            }
        }
        return order.compactMap { byKey[$0] }.sorted { a, b in
            let seasonA = a.season ?? 1, seasonB = b.season ?? 1
            if seasonA != seasonB { return seasonA < seasonB }
            let epA = a.episodeNumber ?? Int.max
            let epB = b.episodeNumber ?? Int.max
            if epA != epB { return epA < epB }
            return (a.released ?? "") < (b.released ?? "")
        }
    }

    /// Per-episode merge: the Arabic answer's titles/synopses
    /// over the richer answer's stills/dates, matched by
    /// season+episode (then id). Wholesale replacement used
    /// to drop thumbnails or whole seasons.
    static func mergedVideos(_ base: [MetaVideo]?,
                             _ other: [MetaVideo]?)
        -> [MetaVideo]? {
        guard let other, !other.isEmpty else {
            return sortedVideos(base)
        }
        guard var result = base, !result.isEmpty else {
            return sortedVideos(other)
        }
        func key(_ video: MetaVideo) -> String {
            if let season = video.season,
               let episode = video.episodeNumber {
                return "s\(season)e\(episode)"
            }
            return video.id
        }
        var indexByKey: [String: Int] = [:]
        for (index, video) in result.enumerated() {
            indexByKey[key(video)] = index
        }
        for video in other {
            guard let index = indexByKey[key(video)] else {
                indexByKey[key(video)] = result.count
                result.append(video)
                continue
            }
            var current = result[index]
            if arabicScore(video.displayTitle)
                > arabicScore(current.displayTitle) {
                current.title = video.title ?? video.name
                current.name = video.name
            }
            // Best synopsis candidate per side: an Arabic
            // overview/description beats a non-Arabic one
            // on the SAME copy too, blanks count as absent,
            // and synopsisWins keeps Arabic from ever
            // being replaced by English on refresh.
            func bestOverview(
                _ v: MetaVideo) -> String? {
                let candidates = [v.overview, v.description]
                    .compactMap { $0 }
                    .filter {
                        !$0.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                            .isEmpty
                    }
                return candidates.first(
                    where: L10n.containsArabic)
                    ?? candidates.first
            }
            let otherOverview = bestOverview(video)
            if synopsisWins(candidate: otherOverview,
                            over: bestOverview(current)) {
                current.overview = otherOverview
            }
            if current.thumbnail == nil {
                current.thumbnail = video.thumbnail
            }
            if current.released == nil {
                current.released = video.released
            }
            if current.season == nil { current.season = video.season }
            if current.episode == nil {
                current.episode = video.episode
            }
            result[index] = current
        }
        return sortedVideos(result)
    }

    /// Best meta across EVERY enabled meta add-on, merged
    /// field-by-field preferring Arabic (item 21). The old
    /// detail flow took the first answering add-on — usually
    /// the catalog/stream add-on that produced the poster,
    /// in English — and never asked the metadata add-on
    /// (AIOMetadata/Cinemeta/TMDB) that Stremio shows Arabic
    /// from. DetailView should call this instead of its
    /// first-answer loop.
    func bestMeta(addons: [InstalledAddon], type: String,
                  id: String,
                  preview: MetaPreview? = nil,
                  onPartial: (@MainActor (MetaDetail) -> Void)? = nil)
        async -> MetaDetail? {
        // Candidate IDs: the catalog id, plus the IMDb id when
        // the preview carries one separately. A tmdb:-keyed
        // catalog item never matched a meta add-on declaring
        // idPrefixes ["tt"] (and vice versa), so the Arabic
        // metadata add-on was never even asked.
        var candidateIDs = [id]
        if let imdbID = preview?.resolvedIMDbID,
           !candidateIDs.contains(imdbID) {
            candidateIDs.append(imdbID)
        }
        // (addon, idToQuery): first candidate ID the add-on's
        // meta resource claims.
        var jobs: [(InstalledAddon, String)] = []
        for addon in addons where addon.isEnabled {
            guard let resource = addon.manifest
                .resource(named: "meta"),
                  let queryID = candidateIDs.first(where: {
                      resource.matches(type: type, id: $0)
                  }) else { continue }
            jobs.append((addon, queryID))
        }
        guard !jobs.isEmpty else { return nil }
        // Progressive + early exit: each answer is merged and
        // handed to the caller as it lands (the page renders
        // the first good answer instead of waiting for the
        // slowest add-on), and once the merged meta is complete
        // Arabic with episodes for a series, the remaining
        // add-ons are cancelled instead of blocking the page.
        // Each add-on also has its own overall deadline.
        // Bounded concurrency: every installed meta add-on at
        // once (each retrying up to 4 requests) saturated the
        // connection pool and starved artwork/streams.
        let fetched = await withTaskGroup(
            of: (Int, MetaDetail?).self
        ) { group in
            var pending = Array(jobs.enumerated()).makeIterator()
            for _ in 0..<min(6, jobs.count) {
                guard let (index, job) = pending.next() else {
                    break
                }
                group.addTask {
                    (index, try? await self.withDeadline(18) {
                        try await self.meta(
                            addon: job.0, type: type, id: job.1)
                    })
                }
            }
            var collected: [(Int, MetaDetail?)] = []
            for await result in group {
                collected.append(result)
                if let (index, job) = pending.next() {
                    group.addTask {
                        (index, try? await self.withDeadline(18) {
                            try await self.meta(
                                addon: job.0, type: type, id: job.1)
                        })
                    }
                }
                let answers = collected.sorted { $0.0 < $1.0 }
                    .compactMap { $0.1 }
                if let mergedSoFar = Self.mergedMeta(answers) {
                    if let onPartial {
                        await onPartial(mergedSoFar)
                    }
                    if Self.isCompleteMeta(
                        mergedSoFar, type: type,
                        preferredLanguage: preferredLanguage) {
                        group.cancelAll()
                        break
                    }
                }
            }
            return collected.sorted { $0.0 < $1.0 }
                .compactMap { $0.1 }
        }
        guard var merged = Self.mergedMeta(fetched)
        else { return nil }
        // The catalog preview itself may be the Arabic source
        // (Arabic catalog, English meta add-on).
        if let preview {
            if Self.arabicScore(preview.name)
                > Self.arabicScore(merged.name) {
                merged.name = preview.name
                if let poster = preview.poster {
                    merged.poster = poster
                }
            }
            if Self.synopsisWins(
                candidate: preview.description,
                over: merged.description) {
                merged.description = preview.description
            }
            if Self.arabicScore((preview.genres ?? []).joined())
                > Self.arabicScore((merged.genres ?? []).joined())
                || (merged.genres?.isEmpty ?? true)
                    && !(preview.genres?.isEmpty ?? true) {
                merged.genres = preview.genres
            }
            if merged.poster == nil { merged.poster = preview.poster }
            if merged.background == nil {
                merged.background = preview.background
            }
            if merged.imdbID == nil {
                merged.imdbID = preview.resolvedIMDbID
            }
        }
        return merged
    }

    /// Complete enough that waiting for more add-ons cannot
    /// improve the headline page: Arabic name + synopsis (when
    /// Arabic is preferred) and episodes for a series.
    static func isCompleteMeta(_ meta: MetaDetail, type: String,
                               preferredLanguage: String?) -> Bool {
        if type == "series", meta.videos?.isEmpty ?? true {
            return false
        }
        guard let preferredLanguage,
              preferredLanguage.lowercased().hasPrefix("ar")
        else { return true }
        return arabicScore(meta.name) > 0
            && arabicScore(meta.description ?? "") > 0
    }

    // MARK: Arabic scoring (item 21)

    /// Count of Arabic-script letters in a string.
    static func arabicScore(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { count, scalar in
            count + ((0x0600...0x06FF).contains(scalar.value)
                     || (0x0750...0x077F).contains(scalar.value)
                     || (0x08A0...0x08FF).contains(scalar.value)
                     ? 1 : 0)
        }
    }

    static func metaArabicScore(_ meta: MetaDetail) -> Int {
        arabicScore(meta.description ?? "") * 2
            + arabicScore(meta.name) * 3
            + arabicScore((meta.genres ?? []).joined())
            + videosArabicScore(meta.videos)
    }

    static func videosArabicScore(_ videos: [MetaVideo]?) -> Int {
        (videos ?? []).reduce(0) {
            $0 + arabicScore($1.displayTitle)
                + arabicScore($1.overview ?? $1.description ?? "")
        }
    }

    /// Richer cast wins: photos first, then roles, then count.
    static func castScore(_ credits: [MetaCastCredit]) -> Int {
        credits.reduce(0) {
            $0 + 1 + ($1.photoURL != nil ? 10 : 0)
                + ($1.role != nil ? 2 : 0)
        }
    }

    /// Merge two catalog copies of one title: Arabic name /
    /// description / genres win field-by-field, gaps fill
    /// from either (search + catalog dedupe).
    static func mergedPreview(_ base: MetaPreview,
                              _ other: MetaPreview)
        -> MetaPreview {
        var merged = base
        if arabicScore(other.name) > arabicScore(merged.name) {
            merged.name = other.name
            if let poster = other.poster { merged.poster = poster }
        }
        if synopsisWins(candidate: other.description,
                        over: merged.description) {
            merged.description = other.description
        }
        if arabicScore((other.genres ?? []).joined())
            > arabicScore((merged.genres ?? []).joined())
            || (merged.genres?.isEmpty ?? true)
                && !(other.genres?.isEmpty ?? true) {
            merged.genres = other.genres
        }
        if merged.poster == nil { merged.poster = other.poster }
        if merged.background == nil {
            merged.background = other.background
        }
        if merged.logo == nil { merged.logo = other.logo }
        if merged.releaseInfo == nil {
            merged.releaseInfo = other.releaseInfo
        }
        if merged.year == nil { merged.year = other.year }
        if merged.imdbRating == nil {
            merged.imdbRating = other.imdbRating
        }
        if merged.runtime == nil { merged.runtime = other.runtime }
        if merged.certification == nil {
            merged.certification = other.certification
        }
        if merged.imdbID == nil { merged.imdbID = other.imdbID }
        if merged.sourceManifestURL == nil {
            merged.sourceManifestURL = other.sourceManifestURL
        }
        return merged
    }

    func streams(addon: InstalledAddon, type: String, videoID: String) async throws -> [AddonStream] {
        try await streamsDetailed(
            addon: addon, type: type, videoID: videoID).streams
    }

    /// Streams plus the raw row count, so an empty page can
    /// distinguish "add-on returned nothing" from "rows came
    /// back but none had a playable/debrid/YouTube target".
    func streamsDetailed(
        addon: InstalledAddon, type: String, videoID: String
    ) async throws -> (streams: [AddonStream], rawCount: Int) {
        let url = resourceURL(
            addon: addon, resource: "stream",
            type: AddonResource.canonicalType(type), id: videoID)
        let response: StreamResponse = try await get(
            url, timeout: 15, maxBytes: 8_000_000)
        let playable = Array(response.streams.lazy.filter { stream in
            stream.isPlayable || stream.isDebridResolvable
                || !(stream.ytId?.isEmpty ?? true)
        }.prefix(600))
        return (playable, response.streams.count)
    }

    /// Short, secret-free failure category for diagnostics.
    /// ClientError descriptions embed the full manifest-derived
    /// URL (which can carry the user's add-on key), so they
    /// must never reach the UI/breadcrumb verbatim.
    static func streamFailureReason(_ error: Error) -> String {
        if let client = error as? ClientError {
            switch client {
            case .badURL: return "bad-url"
            case .httpStatus(let code, _): return "http-\(code)"
            case .emptyResponse: return "empty-response"
            case .invalidManifest: return "invalid-manifest"
            case .badResponse: return "bad-json"
            case .tooLarge: return "too-large"
            case .timedOut: return "timeout"
            }
        }
        if let urlError = error as? URLError {
            return "network-\(urlError.code.rawValue)"
        }
        if error is CancellationError { return "cancelled" }
        return "error"
    }

    /// Canonical subtitle language family: "ar" / "en" /
    /// the lowercased base code. ar/ara/arabic and
    /// en/eng/english are one family; regional variants
    /// (ar-SA, en_US) reduce to their base.
    static func subtitleLanguageFamily(
        _ lang: String) -> String {
        let base = lang.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? ""
        switch base {
        case "ar", "ara", "arabic", "العربية", "عربي":
            return "ar"
        case "en", "eng", "english":
            return "en"
        default:
            return base
        }
    }

    /// Per-language quotas before the cap, Arabic first:
    /// a plain ar+en prefix let a flood of English (or
    /// other-language) files listed first crowd every
    /// Arabic file past the cap, and a flood of Arabic
    /// could likewise starve the English reference.
    /// Arabic is guaranteed two thirds of the cap and
    /// English the remaining third; whichever quota goes
    /// unused flows first to extra Arabic, then extra
    /// English, then other languages. Input order is
    /// kept inside each language group, and the result
    /// is grouped Arabic, English, others.
    static func cappedSubtitles(
        _ subs: [AddonSubtitle], cap: Int
    ) -> [AddonSubtitle] {
        guard cap > 0 else { return [] }
        var arabic: [AddonSubtitle] = []
        var english: [AddonSubtitle] = []
        var others: [AddonSubtitle] = []
        for sub in subs {
            switch subtitleLanguageFamily(sub.lang) {
            case "ar": arabic.append(sub)
            case "en": english.append(sub)
            default: others.append(sub)
            }
        }
        // cap 1: the single slot is Arabic's (English
        // still fills it when no Arabic exists, via the
        // leftover flow below).
        var arabicQuota = max(1, cap * 2 / 3)
        if cap >= 2 {
            arabicQuota = min(arabicQuota, cap - 1)
        }
        let englishQuota = cap - arabicQuota
        var result: [AddonSubtitle] = []
        result.append(contentsOf: arabic.prefix(arabicQuota))
        result.append(contentsOf: english.prefix(englishQuota))
        // Unused quota: extra Arabic first, then extra
        // English, then other languages.
        if result.count < cap {
            result.append(contentsOf: arabic
                .dropFirst(arabicQuota)
                .prefix(cap - result.count))
        }
        if result.count < cap {
            result.append(contentsOf: english
                .dropFirst(englishQuota)
                .prefix(cap - result.count))
        }
        if result.count < cap {
            result.append(contentsOf: others
                .prefix(cap - result.count))
        }
        return result
    }

    /// Resolve a subtitle URL against the add-on base:
    /// protocol-relative and relative URLs (dropped
    /// outright before) resolve, spaces percent-encode,
    /// and only absolute http(s) with a host survives.
    static func resolvedSubtitleURL(
        _ raw: String, baseURL: String) -> String? {
        let trimmed = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "%20")
        guard !trimmed.isEmpty else { return nil }
        let base = baseURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let candidate: String
        if trimmed.hasPrefix("//") {
            let baseScheme = URL(string: base)?
                .scheme?.lowercased()
            let scheme = (baseScheme == "http"
                || baseScheme == "https")
                ? baseScheme! : "https"
            candidate = scheme + ":" + trimmed
        } else if let parsed = URL(string: trimmed),
                  let scheme = parsed.scheme?.lowercased(),
                  !scheme.isEmpty {
            // Absolute URL: http(s) only, checked below.
            candidate = trimmed
        } else {
            // Relative: resolve against the base as a
            // directory (trailing slash), so "subs/a.srt"
            // lands under the config path and "/subs/a.srt"
            // at the host root.
            let directoryBase = base.hasSuffix("/")
                ? base : base + "/"
            guard let baseParsed = URL(string: directoryBase),
                  let resolved = URL(
                      string: trimmed,
                      relativeTo: baseParsed)?.absoluteString
            else { return nil }
            candidate = resolved
        }
        // Embedded credentials (user[:password]@host) are
        // rejected outright: a subtitle URL is fetched,
        // cached, persisted in choices/diagnostics and
        // handed to the player, none of which may carry
        // or leak a credential. This also covers
        // protocol-relative and relative forms resolving
        // against a credential-bearing base.
        guard let parsed = URL(string: candidate),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty,
              parsed.user == nil, parsed.password == nil
        else { return nil }
        return candidate
    }

    func subtitles(
        addon: InstalledAddon,
        type: String,
        id: String,
        extra: [String: String] = [:],
        manifestLanguageOverride: String? = nil
    ) async throws -> [AddonSubtitle] {
        let url = resourceURL(
            addon: addon, resource: "subtitles",
            type: AddonResource.canonicalType(type),
            id: id, extra: extra,
            manifestLanguageOverride:
                manifestLanguageOverride)
        let response: SubtitlesResponse = try await get(
            url, timeout: 12, maxBytes: 4_000_000)
        let resolved: [AddonSubtitle] =
            response.subtitles.compactMap { sub in
                guard let resolvedURL = Self
                    .resolvedSubtitleURL(
                        sub.url, baseURL: addon.baseURL)
                else { return nil }
                var copy = sub
                copy.url = resolvedURL
                return copy
            }
        return Self.cappedSubtitles(resolved, cap: 300)
    }

    // MARK: Aggregation helpers

    /// Per-add-on stream outcome for the sources sheet
    /// (build 47): why an enabled add-on contributed
    /// nothing, visible even when other add-ons succeed
    /// (previously diagnostics showed only when the whole
    /// list was empty, so a silently-absent add-on was
    /// undiagnosable). Carries the manifest NAME only —
    /// never the manifest URL or any key/token in it.
    struct AddonStreamOutcome: Identifiable, Equatable {
        enum Kind: Equatable {
            case streams(Int)
            /// Answered with zero rows.
            case empty
            /// Rows came back, none playable/debrid/yt.
            case filtered(Int)
            /// Secret-free category from
            /// `streamFailureReason` (timeout, http-404…).
            case failed(String)
        }
        /// Installed-order index; identity without URLs.
        let index: Int
        let addonName: String
        /// Stored manifest declares a matching stream
        /// resource. Display ordering only (declared
        /// add-ons' failures first) — never a fetch gate.
        let declaresStream: Bool
        let kind: Kind
        var id: Int { index }
        var isProblem: Bool {
            if case .streams = kind { return false }
            return true
        }
        /// Best-outcome ranking across primary/alt-ID
        /// phases: a later success erases an earlier
        /// failure line, never the reverse.
        var rank: Int {
            switch kind {
            case .streams(let n): return 3000 + min(n, 999)
            case .filtered(let n): return 2000 + min(n, 999)
            case .empty: return 1000
            case .failed: return 0
            }
        }
    }

    /// Streams from EVERY enabled add-on (build 47): the
    /// stored manifest's stream declaration no longer
    /// gates who gets asked. A stale/partial stored
    /// manifest (types/idPrefixes/resources drifted from
    /// the live add-on) silently hid a working add-on
    /// whenever any declaring add-on succeeded — the
    /// declared/undeclared fallback only asked the rest
    /// when nothing usable came back. Failures from
    /// individual add-ons are skipped so one broken
    /// add-on never blocks the rest, and reported per
    /// add-on via `AddonStreamOutcome`.
    func allStreams(
        addons: [InstalledAddon],
        type: String,
        videoID: String,
        onPartial: (@MainActor (
            [(addon: InstalledAddon, streams: [AddonStream])]
        ) -> Void)? = nil
    ) async -> [(addon: InstalledAddon, streams: [AddonStream])] {
        let wrapped: (@MainActor (
            [(addon: InstalledAddon, streams: [AddonStream])],
            [AddonStreamOutcome]
        ) -> Void)?
        if let partial = onPartial {
            // Assigned directly to the @MainActor-typed
            // variable so the closure itself is
            // main-actor-isolated (via `map` it was
            // nonisolated and could not call `partial`
            // synchronously). Delivery stays synchronous
            // and in order at the awaited call site.
            wrapped = { groups, _ in partial(groups) }
        } else {
            wrapped = nil
        }
        return await allStreamsResult(
            addons: addons, type: type, videoID: videoID,
            onPartial: wrapped).groups
    }

    /// `allStreams` plus how many candidate add-ons failed, so
    /// the detail page can tell "no streams exist" apart from
    /// "every add-on timed out" and offer a retry for the
    /// second. Groups are also delivered progressively via
    /// `onPartial` as each add-on answers — Play and the list
    /// work on the first answers instead of blocking on the
    /// slowest add-on.
    func allStreamsResult(
        addons: [InstalledAddon],
        type: String,
        videoID: String,
        alternateVideoID: String? = nil,
        candidateVideoIDs: [String] = [],
        onPartial: (@MainActor (
            [(addon: InstalledAddon, streams: [AddonStream])],
            [AddonStreamOutcome]
        ) -> Void)? = nil
    ) async -> (groups: [(addon: InstalledAddon,
                          streams: [AddonStream])],
                failures: Int, candidates: Int,
                diagnostics: String,
                outcomes: [AddonStreamOutcome]) {
        var seenAddonIDs: Set<String> = []
        let enabled = addons.enumerated().filter { _, addon in
            addon.isEnabled
                && seenAddonIDs.insert(addon.id).inserted
        }
        let canonicalType = AddonResource.canonicalType(type)
        // Candidate IDs: primary first, then caller-supplied
        // alternates (preview/detail/active-video ids) and the
        // legacy single alternate, deduped, order kept.
        var candidateIDs: [String] = []
        for candidate in [videoID] + candidateVideoIDs
            + [alternateVideoID].compactMap({ $0 }) {
            let trimmed = candidate.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               !candidateIDs.contains(trimmed) {
                candidateIDs.append(trimmed)
            }
        }
        // A bare show ID can return another episode or title:
        // give every alternate the same season and episode.
        if canonicalType == "series" {
            let parts = videoID.split(separator: ":")
            if parts.count >= 3,
               let season = Int(parts[parts.count - 2]),
               let episode = Int(parts[parts.count - 1]) {
                let suffix = ":\(season):\(episode)"
                var fixed: [String] = []
                for id in candidateIDs {
                    let fields = id.split(separator: ":")
                    let bare = fields.count == 1
                        || (fields.count == 2 && Int(fields[0]) == nil)
                    let full = bare ? id + suffix : id
                    if full.hasSuffix(suffix), !fixed.contains(full) {
                        fixed.append(full)
                    }
                }
                candidateIDs = fixed
            }
        }
        // Build 47: no declared/undeclared split — every
        // enabled add-on is asked (see `allStreams` doc).
        // The declaration is kept per outcome for display
        // ordering only.
        typealias Collected = (Int, InstalledAddon,
                               [AddonStream], Bool, String,
                               AddonStreamOutcome)
        var collected: [Collected] = []
        var diagnostics: [String] = []

        func snapshot()
            -> [(addon: InstalledAddon,
                 streams: [AddonStream])] {
            var byAddon: [String: Collected] = [:]
            func usableCount(_ entry: Collected) -> Int {
                entry.2.filter {
                    $0.isPlayable || $0.isDebridResolvable
                }.count
            }
            for entry in collected where !entry.2.isEmpty {
                if let existing = byAddon[entry.1.id] {
                    // A later alternate-ID answer with real
                    // playable/debrid rows beats an earlier
                    // larger junk (ytId-only) answer.
                    let existingUsable = usableCount(existing)
                    let entryUsable = usableCount(entry)
                    if existingUsable > entryUsable
                        || (existingUsable == entryUsable
                            && existing.2.count
                                >= entry.2.count) {
                        continue
                    }
                }
                byAddon[entry.1.id] = entry
            }
            return byAddon.values.sorted { $0.0 < $1.0 }
                .map { (addon: $0.1,
                        streams: Self.deduplicated($0.2)) }
                .filter { !$0.streams.isEmpty }
        }

        /// Best outcome per add-on across phases so far,
        /// installed order kept.
        func outcomeSnapshot() -> [AddonStreamOutcome] {
            var best: [Int: AddonStreamOutcome] = [:]
            for entry in collected {
                let outcome = entry.5
                if let existing = best[outcome.index],
                   existing.rank >= outcome.rank {
                    continue
                }
                best[outcome.index] = outcome
            }
            return best.values.sorted { $0.index < $1.index }
        }

        func fetch(
            _ candidates: [(Int, InstalledAddon)],
            id: String, phase: String
        ) async {
            guard !candidates.isEmpty, !Task.isCancelled
            else { return }
            // Batches of 8: bounded fan-out, progressive
            // delivery between batches.
            var offset = 0
            while offset < candidates.count,
                  !Task.isCancelled {
                let batch = Array(candidates[
                    offset..<min(offset + 8,
                                  candidates.count)])
                offset += batch.count
                await withTaskGroup(
                    of: Collected.self
                ) { group in
                    for (index, addon) in batch {
                        group.addTask {
                            // Name only, scrubbed: a
                            // manifest name must never
                            // smuggle a URL/key into the
                            // sheet or diagnostics.
                            let name = String(
                                SecretRedactor.scrub(
                                    addon.manifest.name)
                                    .prefix(60))
                            let declares = addon.manifest
                                .hasResource(
                                    named: "stream",
                                    matchingType: canonicalType,
                                    id: videoID)
                            func outcome(
                                _ kind: AddonStreamOutcome.Kind
                            ) -> AddonStreamOutcome {
                                AddonStreamOutcome(
                                    index: index,
                                    addonName: name,
                                    declaresStream: declares,
                                    kind: kind)
                            }
                            do {
                                let answer = try await self
                                    .streamsDetailed(
                                        addon: addon,
                                        type: canonicalType,
                                        videoID: id)
                                let reason: String
                                let kind: AddonStreamOutcome.Kind
                                if !answer.streams.isEmpty {
                                    reason = "\(name): \(answer.streams.count)"
                                    kind = .streams(
                                        answer.streams.count)
                                } else if answer.rawCount > 0 {
                                    reason = "\(name): filtered \(answer.rawCount)"
                                    kind = .filtered(
                                        answer.rawCount)
                                } else {
                                    reason = "\(name): empty"
                                    kind = .empty
                                }
                                return (index, addon,
                                        answer.streams,
                                        false, reason,
                                        outcome(kind))
                            } catch {
                                let category = Self
                                    .streamFailureReason(error)
                                return (index, addon, [],
                                        true,
                                        "\(name): \(category)",
                                        outcome(.failed(category)))
                            }
                        }
                    }
                    for await result in group {
                        collected.append(result)
                        diagnostics.append(
                            "[\(phase)] " + result.4)
                        // Per add-on, inside the loop: waiting
                        // for the whole batch (barrier) held
                        // the first answers hostage to the
                        // slowest add-on in the batch.
                        if let onPartial {
                            await onPartial(snapshot(),
                                            outcomeSnapshot())
                        }
                    }
                }
            }
        }

        // Phase 1 (build 47): EVERY enabled add-on, always
        // — declared or not. Batches of 8 with progressive
        // delivery (see `fetch`) keep the fan-out bounded
        // and Play/list unblocked; per-add-on timeout is
        // the existing 15 s in `streamsDetailed`.
        await fetch(enabled, id: videoID, phase: "id")
        // Junk ytId-only rows must not block alt phases:
        // only a playable or debrid-resolvable stream
        // counts as "sources found".
        func hasUsableStream() -> Bool {
            collected.contains { entry in
                entry.2.contains {
                    $0.isPlayable || $0.isDebridResolvable
                }
            }
        }
        // Phase 2: metadata add-ons key titles by tmdb:/etc.
        // while stream add-ons key by tt… (and vice versa).
        // Try each alternate candidate ID sequentially,
        // stopping as soon as one yields a usable stream.
        for alternateID in candidateIDs.dropFirst() {
            if hasUsableStream() || Task.isCancelled { break }
            await fetch(enabled, id: alternateID,
                        phase: "alt-id")
        }
        let groups = snapshot()
        let outcomes = outcomeSnapshot()
        let header = "type=\(canonicalType) candidates=["
            + candidateIDs.joined(separator: ",") + "]"
        return (groups: groups,
                // Per-add-on final failures (an alt-ID
                // success no longer leaves the primary
                // failure counted against the total).
                failures: outcomes.filter {
                    if case .failed = $0.kind {
                        return true
                    }
                    return false
                }.count,
                candidates: enabled.count,
                diagnostics: ([header] + diagnostics).joined(
                    separator: " • "),
                outcomes: outcomes)
    }

    /// Drops exact duplicate streams within one add-on's answer
    /// (same URL, or same infoHash+fileIdx — see
    /// `AddonStream.dedupKey`), keeping the first occurrence so
    /// the add-on's ordering is preserved.
    static func deduplicated(
        _ streams: [AddonStream]) -> [AddonStream] {
        var seen: Set<String> = []
        return streams.filter {
            seen.insert($0.dedupKey).inserted
        }
    }

    /// `englishReference` is the ONLY switch for
    /// English-reference mode (the player's explicit
    /// re-query for a sync reference). It is never
    /// inferred from `preferredLanguage` or the UI
    /// language: an English-UI viewer fetching the main
    /// subtitle list must get the same un-narrowed
    /// answer as an Arabic-UI viewer, or add-ons that
    /// honour the language extra answer English-only
    /// and Arabic files vanish from the picker. The
    /// default (false) main fetch sends no language
    /// extra, so it cannot be narrowed server-side.
    func allSubtitles(
        addons: [InstalledAddon],
        type: String,
        videoID: String,
        englishReference: Bool = false
    ) async -> [AddonSubtitle] {
        let canonicalType = AddonResource.canonicalType(type)
        let englishReferenceMode = englishReference
        // Build 62: ANY subtitles resource may match, not
        // just the first declared one (manifests listing a
        // second subtitles entry for other types/prefixes
        // were silently skipped), and the type is
        // canonicalised (tv -> series) as streams does.
        let candidates = addons.enumerated().filter { _, addon in
            addon.isEnabled
                && addon.manifest.hasResource(
                    named: "subtitles",
                    matchingType: canonicalType,
                    id: videoID)
        }
        // Duplicate add-on instances (same manifest name,
        // different config) must stay distinguishable in
        // the picker/grouping: source gains host + a short
        // config hash (hash only, never the URL/key).
        let nameCounts: [String: Int] = candidates.reduce(
            into: [:]) { counts, entry in
            counts[entry.1.manifest.name, default: 0] += 1
        }
        var sourceByAddonID: [String: String] = [:]
        for entry in candidates {
            let addon = entry.1
            let name = addon.manifest.name
            if (nameCounts[name] ?? 0) > 1 {
                let host = URL(string: addon.baseURL)?.host
                    ?? "addon"
                var hash: UInt64 = 1469598103934665603
                for byte in addon.manifestURL.utf8 {
                    hash ^= UInt64(byte)
                    hash &*= 1099511628211
                }
                let shortHash = String(
                    String(hash, radix: 16).prefix(6))
                sourceByAddonID[addon.id] =
                    name + " (" + host + " #" + shortHash + ")"
            } else {
                sourceByAddonID[addon.id] = name
            }
        }
        let sourceNames = sourceByAddonID
        let perAddon = await boundedResults(
            items: candidates, limit: 8
        ) { entry -> (subs: [AddonSubtitle],
                      englishRequeries: Int) in
            let addon = entry.1
            var firstExtra = ["videoID": videoID]
            var declaredEnglish: String? = nil
            if englishReferenceMode,
               let declared = addon.manifest
                   .declaredLanguageValue(
                       preferred: "en") {
                declaredEnglish = declared
                firstExtra["language"] = declared
            }
            // In English-reference mode every attempt also
            // replaces a baked manifest-query language, or
            // the query re-narrows the answer to Arabic.
            var subs = (try? await self.subtitles(
                addon: addon, type: canonicalType,
                id: videoID, extra: firstExtra,
                manifestLanguageOverride:
                    englishReferenceMode
                        ? (declaredEnglish ?? "en") : nil)) ?? []
            if subs.isEmpty, firstExtra["language"] != nil {
                subs = (try? await self.subtitles(
                    addon: addon, type: canonicalType,
                    id: videoID,
                    extra: ["videoID": videoID],
                    manifestLanguageOverride:
                        englishReferenceMode ? "en" : nil)) ?? []
            }
            if subs.isEmpty {
                subs = (try? await self.subtitles(
                    addon: addon, type: canonicalType,
                    id: videoID,
                    manifestLanguageOverride:
                        englishReferenceMode ? "en" : nil)) ?? []
            }
            // Build 62 (REF0): a non-empty answer with NO
            // English-language file is not a reference.
            // Even when the manifest declared no language
            // surface, try the language extra explicitly
            // (en, then eng) and MERGE — Arabic files
            // already found are kept, never replaced.
            var englishRequeries = 0
            if englishReferenceMode {
                func hasEnglish(
                    _ list: [AddonSubtitle]) -> Bool {
                    list.contains {
                        Self.subtitleLanguageFamily($0.lang)
                            == "en"
                    }
                }
                for value in ["en", "eng"]
                where !hasEnglish(subs)
                    && declaredEnglish != value {
                    englishRequeries += 1
                    let extraSubs = (try? await self.subtitles(
                        addon: addon, type: canonicalType,
                        id: videoID,
                        extra: ["videoID": videoID,
                                "language": value],
                        manifestLanguageOverride: value)) ?? []
                    var seen = Set(subs.map {
                        $0.url + "|" + $0.lang.lowercased()
                    })
                    for sub in extraSubs
                    where seen.insert(
                        sub.url + "|"
                            + sub.lang.lowercased()).inserted {
                        subs.append(sub)
                    }
                }
                subs = Self.cappedSubtitles(subs, cap: 300)
            }
            let source = sourceNames[addon.id]
                ?? addon.manifest.name
            for subIndex in subs.indices {
                subs[subIndex].source = source
            }
            return (subs: subs,
                    englishRequeries: englishRequeries)
        }
        // Dedupe identical files offered by several
        // add-ons (same URL+language), first source wins.
        // Per-language quotas before the total cap
        // (Arabic cannot be crowded out).
        var seen = Set<String>()
        let deduped = perAddon.flatMap { $0.subs }.filter {
            seen.insert(
                $0.url + "|" + $0.lang.lowercased()
            ).inserted
        }
        let result = Self.cappedSubtitles(deduped, cap: 600)
        if englishReferenceMode {
            // Secret-free diagnostic (counts only): did the
            // re-query actually produce an English file?
            let englishCount = result.filter {
                Self.subtitleLanguageFamily($0.lang) == "en"
            }.count
            let arabicCount = result.filter {
                Self.subtitleLanguageFamily($0.lang) == "ar"
            }.count
            let requeries = perAddon.reduce(0) {
                $0 + $1.englishRequeries
            }
            CrashBreadcrumb.mark(
                "subs:en-ref addons=\(candidates.count)"
                + " en=\(englishCount) ar=\(arabicCount)"
                + " total=\(result.count)"
                + " requeries=\(requeries)")
        }
        return result
    }

    /// Parallel search across every search-capable catalog of the
    /// enabled add-ons, deduped by meta id, installed order kept.
    /// SearchView should call this instead of looping catalogs
    /// sequentially (item 17).
    func search(addons: [InstalledAddon],
                term: String,
                deadline: Double = 18) async -> [MetaPreview] {
        var jobs: [(Int, InstalledAddon, AddonCatalog)] = []
        var order = 0
        for addon in addons where addon.isEnabled {
            for catalog in addon.manifest.catalogs ?? []
            where catalog.supportsSearch {
                jobs.append((order, addon, catalog))
                order += 1
            }
        }
        // Cap search fan-out: catalogs beyond the first 60
        // search-capable ones are not queried (installed
        // order), and each contributes at most 200 rows.
        let perCatalog = await boundedResults(
            items: Array(jobs.prefix(60)), limit: 8
        ) { job -> [MetaPreview] in
            let items = (try? await self.withDeadline(deadline) {
                try await self.catalog(
                    addon: job.1, type: job.2.type,
                    catalogID: job.2.id,
                    extra: ["search": term])
            }) ?? []
            return Array(items.prefix(200))
        }
        // Dedupe by id, but a later catalog's Arabic version of
        // the same title replaces an earlier English one
        // (item 21) instead of first-answer-wins.
        var indexByID: [String: Int] = [:]
        var found: [MetaPreview] = []
        for items in perCatalog {
            for item in items {
                if let index = indexByID[item.id] {
                    found[index] = Self.mergedPreview(
                        found[index], item)
                } else if found.count < 500 {
                    indexByID[item.id] = found.count
                    found.append(item)
                }
            }
        }
        return found
    }

    /// Parallel fetch of Home catalog rows: rowID -> items (capped
    /// per row). Rows whose add-on is missing/disabled or whose
    /// fetch fails are simply absent from the result, so callers
    /// keep previously loaded items instead of blanking the row
    /// (items 17/18).
    func catalogRows(addons: [InstalledAddon],
                     rows: [HomeRowConfig],
                     perRowCap: Int = 60)
        async -> [String: [MetaPreview]] {
        let jobs: [(HomeRowConfig, InstalledAddon)] = rows.compactMap {
            row in
            guard row.kind == .catalog,
                  let manifestURL = row.addonManifestURL,
                  row.catalogType != nil, row.catalogID != nil,
                  let addon = addons.first(where: {
                      $0.manifestURL == manifestURL && $0.isEnabled
                  }) else { return nil }
            return (row, addon)
        }
        let fetched = await boundedResults(
            items: jobs, limit: 8
        ) { job -> (String, [MetaPreview]?) in
            guard let type = job.0.catalogType,
                  let catalogID = job.0.catalogID,
                  let items = try? await self.catalog(
                    addon: job.1, type: type,
                    catalogID: catalogID) else {
                return (job.0.id, nil)
            }
            return (job.0.id,
                    Array(items.prefix(max(0, perRowCap))))
        }
        var result: [String: [MetaPreview]] = [:]
        for (rowID, items) in fetched {
            if let items { result[rowID] = items }
        }
        return result
    }

    /// Bounded-concurrency map preserving input order: at
    /// most `limit` jobs run at once, however many add-ons /
    /// catalogs / rows the user has configured. Unbounded
    /// task groups fired every request simultaneously.
    func boundedResults<Item, Output>(
        items: [Item], limit: Int,
        work: @escaping (Item) async -> Output
    ) async -> [Output] {
        await withTaskGroup(of: (Int, Output).self) { group in
            var pending = Array(items.enumerated()).makeIterator()
            for _ in 0..<min(limit, items.count) {
                guard let (index, item) = pending.next() else {
                    break
                }
                group.addTask { (index, await work(item)) }
            }
            var collected: [(Int, Output)] = []
            for await result in group {
                collected.append(result)
                if let (index, item) = pending.next() {
                    group.addTask { (index, await work(item)) }
                }
            }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    // MARK: URL building

    /// `/{resource}/{type}/{id}.json` or `/{resource}/{type}/{id}/{extraArgs}.json`
    /// where extraArgs is a query-stringified object, e.g. `search=…&skip=100`.
    func resourceURL(
        addon: InstalledAddon,
        resource: String,
        type: String,
        id: String,
        extra: [String: String] = [:],
        manifestLanguageOverride: String? = nil
    ) -> String {
        var url = resourceURL(
            base: addon.baseURL, resource: resource,
            type: type, id: id, extra: extra)
        // Config query baked into the manifest URL rides at
        // the end of every resource URL (see InstalledAddon).
        // Build 62: an English-reference re-query must not
        // inherit a baked `language=ar`/`lang=ar` query —
        // it silently re-narrowed the answer to Arabic and
        // starved sync of any English file (REF0). Strip
        // those pairs and append the override instead;
        // every other pair (keys/tokens) rides unchanged.
        // A language baked into the PATH config segment
        // cannot be rewritten safely and is left alone.
        if let manifestLanguageOverride {
            var pairs: [String] = []
            if let query = addon.urlQuery {
                pairs = query.split(
                    separator: "&",
                    omittingEmptySubsequences: true
                ).map(String.init).filter { pair in
                    let key = pair.split(
                        separator: "=",
                        maxSplits: 1).first
                        .map(String.init)?
                        .lowercased() ?? ""
                    return key != "language" && key != "lang"
                }
            }
            pairs.append(
                "language=" + encodePathComponent(
                    manifestLanguageOverride))
            url += "?" + pairs.joined(separator: "&")
        } else if let query = addon.urlQuery {
            url += "?" + query
        }
        return url
    }

    func resourceURL(
        base: String,
        resource: String,
        type: String,
        id: String,
        extra: [String: String] = [:]
    ) -> String {
        let encodedType = encodePathComponent(type)
        let encodedID = encodePathComponent(id)
        if extra.isEmpty {
            return "\(base)/\(resource)/\(encodedType)/\(encodedID).json"
        }
        let extraString = extra
            .sorted { $0.key < $1.key }
            .map { "\(encodePathComponent($0.key))=\(encodePathComponent($0.value))" }
            .joined(separator: "&")
        return "\(base)/\(resource)/\(encodedType)/\(encodedID)/\(extraString).json"
    }

    private func encodePathComponent(_ value: String) -> String {
        // IDs contain ':' (e.g. "tt123:1:2") which must survive; encode the rest.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: Transport

    /// Overall-deadline race: URLSession's timeoutInterval is
    /// an *idle* timeout, so a slow-drip add-on could hold a
    /// request (and every page waiting on it) for minutes.
    /// This bounds the whole operation and cancels the loser.
    func withDeadline<T>(_ seconds: Double,
                         _ operation: @escaping () async throws -> T)
        async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ClientError.timedOut("")
            }
            guard let first = try await group.next() else {
                throw ClientError.emptyResponse
            }
            group.cancelAll()
            return first
        }
    }

    private func get<T: Decodable>(
        _ urlString: String,
        timeout: Double = 15,
        maxBytes: Int = 8_000_000
    ) async throws -> T {
        // Scheme validation: only http(s) with a host is an
        // add-on endpoint. file:/data:/ftp: URLs (pasted or
        // baked into a manifest) must never be fetched.
        let trimmed = urlString.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw ClientError.badURL(urlString)
        }
        // In-memory TTL cache first (AddonResponseCache):
        // keyed by URL + Accept-Language, so the Arabic
        // answer can never be shadowed by a cached English
        // one — the failure that banned URLCache here.
        let cacheTTL = AddonResponseCache.ttl(for: trimmed)
        let cacheKey = trimmed + "|"
            + (acceptLanguage ?? "-")
        if cacheTTL != nil,
           let cached = AddonResponseCache.shared
               .data(forKey: cacheKey),
           !cached.isEmpty,
           let decoded = try? JSONDecoder().decode(
               T.self, from: cached) {
            return decoded
        }
        var request = URLRequest(url: url)
        // Never serve a URLCache body (see above); the
        // in-memory cache above is the only response cache,
        // with explicit TTLs. Connection reuse still
        // happens through the shared session.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let acceptLanguage {
            request.setValue(acceptLanguage,
                             forHTTPHeaderField: "Accept-Language")
        }
        request.timeoutInterval = timeout
        // Gate priority by resource: the user is waiting on
        // streams/meta; subtitles and catalogs yield.
        let priority: GatePriority
        if trimmed.contains("/stream/")
            || trimmed.contains("/meta/") {
            priority = .high
        } else if trimmed.contains("/subtitles/") {
            priority = .low
        } else {
            priority = .normal
        }
        let (data, response): (Data, URLResponse)
        do {
            // Overall deadline (not just idle timeout) around
            // gate queue + transfer; the delegate enforces
            // the byte cap DURING the download and cancels
            // as soon as it is exceeded, instead of buffering
            // an unbounded body and checking afterwards.
            (data, response) = try await withDeadline(timeout) {
                try await self.downloadCapped(
                    request, maxBytes: maxBytes,
                    urlString: urlString, priority: priority)
            }
        } catch let error as ClientError {
            if case .timedOut = error {
                throw ClientError.timedOut(urlString)
            }
            throw error
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ClientError.httpStatus(http.statusCode, urlString)
        }
        guard !data.isEmpty else { throw ClientError.emptyResponse }
        do {
            let decoded = try JSONDecoder().decode(
                T.self, from: data)
            // Cache only bodies that actually decoded —
            // and never near-empty ones ({"streams":[]}):
            // an empty answer must not stick for the TTL
            // and defeat the retry button.
            if let cacheTTL, data.count >= 64 {
                AddonResponseCache.shared.store(
                    data, forKey: cacheKey, ttl: cacheTTL)
            }
            return decoded
        } catch {
            throw ClientError.badResponse(urlString)
        }
    }

    /// Streaming download with a hard byte cap. A per-task
    /// delegate on the shared `session` receives the
    /// body in chunks; exceeding `maxBytes` — by declared
    /// Content-Length or by bytes actually received — cancels
    /// the task immediately. Cancellation of the surrounding
    /// task (deadline, page dismissed) cancels the transfer.
    private func downloadCapped(
        _ request: URLRequest, maxBytes: Int,
        urlString: String, priority: GatePriority
    ) async throws -> (Data, URLResponse) {
        // Shared gate (~12 app-wide service requests) with
        // resource priority; cancellation while queued
        // leaves the queue instead of fetching stale work.
        try await SharedNetworkGate.gate.acquire(
            priority: priority)
        do {
            let result = try await downloadCappedUngated(
                request, maxBytes: maxBytes,
                urlString: urlString, priority: priority)
            SharedNetworkGate.gate.release()
            return result
        } catch {
            SharedNetworkGate.gate.release()
            throw error
        }
    }

    private func downloadCappedUngated(
        _ request: URLRequest, maxBytes: Int,
        urlString: String, priority: GatePriority
    ) async throws -> (Data, URLResponse) {
        let delegate = CappedDownloadDelegate(
            maxBytes: maxBytes, urlString: urlString)
        // The client's own (shared) session with a per-task
        // delegate — the old code built a throwaway
        // URLSession per request, paying a fresh connection
        // + TLS handshake every time and discarding the
        // pool with finishTasksAndInvalidate.
        let task = session.dataTask(with: request)
        task.delegate = delegate
        task.priority = priority == .high
            ? URLSessionTask.highPriority
            : (priority == .low
               ? URLSessionTask.lowPriority
               : URLSessionTask.defaultPriority)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Delegate for `downloadCapped`: accumulates at most
/// `maxBytes`, rejects non-http(s) redirects, and resumes the
/// continuation exactly once.
private final class CappedDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let urlString: String
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var finished = false
    var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(maxBytes: Int, urlString: String) {
        self.maxBytes = maxBytes
        self.urlString = urlString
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
            finish(.failure(
                AddonClient.ClientError.tooLarge(urlString)))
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
            finish(.failure(
                AddonClient.ClientError.tooLarge(urlString)))
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Redirects stay on http(s) with a host, same rule as
        // the initial URL.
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
            // Our own cap/deadline cancellation already
            // finished (or will finish) with the real error;
            // finish() ignores duplicates.
            finish(.failure(error))
            return
        }
        guard let response else {
            finish(.failure(AddonClient.ClientError.emptyResponse))
            return
        }
        finish(.success((collected, response)))
    }
}
