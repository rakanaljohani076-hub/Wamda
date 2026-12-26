import Foundation
import CryptoKit

/// Discovery extras for the detail page and Home preview:
/// cast & crew (طاقم العمل), similar titles (قد يعجبك أيضًا),
/// a person's works, Arabic-subtitle availability, and trailer
/// lookup for poster-focus preview.
///
/// Data honesty: add-on meta usually carries cast/director *names*
/// only. Photos/roles and person filmographies come from TMDB when
/// the user saved a TMDB token (Keychain, Sync section) and the
/// title id maps (tmdb:… or IMDb via /find). Without that, cast
/// shows names with placeholders and a person's works fall back to
/// searching the user's add-on catalogs by name. Nothing is invented.
enum DiscoveryService {

    // MARK: Cast & crew

    /// Source-first, photos always: add-on credits win when
    /// they carry photos; any missing photo/role/person-id is
    /// filled from TMDB (user key) by name; name-only
    /// placeholders are the LAST resort, only when neither the
    /// source nor TMDB produced a photo. (The old code returned
    /// name-only source credits immediately, so the TMDB
    /// fallback never ran for Cinemeta-style metas.)
    @MainActor
    static func cast(for detail: MetaDetail) async -> [PersonCredit] {
        var people = detail.castCredits.map(PersonCredit.init)
        if people.isEmpty {
            for name in detail.director?.values ?? [] {
                people.append(PersonCredit(
                    name: name, role: "إخراج", isDirector: true))
            }
            for name in detail.cast?.values ?? [] {
                people.append(PersonCredit(name: name, role: nil))
            }
        }
        people = sanitizedPeople(people)
        let needsPhotos = people.isEmpty
            || people.contains { $0.photoURL == nil }
        guard needsPhotos,
              let tmdb = await tmdbCredits(for: detail),
              !tmdb.isEmpty else { return people }
        if people.isEmpty { return sanitizedPeople(tmdb) }
        // Fill gaps by (case-insensitive) name, keep source
        // order/spelling; TMDB-only people append after.
        var byName: [String: PersonCredit] = [:]
        for person in tmdb {
            byName[person.name.lowercased()] = person
        }
        var seen = Set<String>()
        for index in people.indices {
            let key = people[index].name.lowercased()
            seen.insert(key)
            guard let match = byName[key] else { continue }
            if people[index].photoURL == nil {
                people[index].photoURL = match.photoURL
            }
            if people[index].role == nil
                || people[index].role == "إخراج" {
                if let role = match.role, !match.isDirector {
                    people[index].role = role
                }
            }
            if people[index].tmdbPersonID == nil {
                people[index].tmdbPersonID = match.tmdbPersonID
            }
        }
        for person in tmdb
        where !seen.contains(person.name.lowercased()) {
            people.append(person)
        }
        // Directors first, then cast in source/TMDB order.
        return sanitizedPeople(
            people.filter(\.isDirector)
                + people.filter { !$0.isDirector })
    }

    private static func tmdbCredits(for detail: MetaDetail) async
        -> [PersonCredit]? {
        guard let token = tmdbToken(),
              let tmdbID = await resolveTMDBID(
                metaID: detail.resolvedIMDbID ?? detail.id,
                type: detail.type, token: token)
        else { return nil }
        let kind = detail.type == "series" ? "tv" : "movie"
        // Series: aggregate_credits carries the full cast with
        // roles[]; plain /credits on TV is often near-empty.
        let endpoint = kind == "tv"
            ? "aggregate_credits" : "credits"
        guard let json = await tmdbGET(
            path: "/\(kind)/\(tmdbID)/\(endpoint)", token: token)
        else { return nil }
        func jobs(_ member: [String: Any]) -> [String] {
            if let job = member["job"] as? String { return [job] }
            return (member["jobs"] as? [[String: Any]] ?? [])
                .compactMap { $0["job"] as? String }
        }
        func character(_ member: [String: Any]) -> String? {
            if let value = member["character"] as? String,
               !value.isEmpty { return value }
            let roles = member["roles"] as? [[String: Any]] ?? []
            return roles.first?["character"] as? String
        }
        var people: [PersonCredit] = []
        for member in (json["crew"] as? [[String: Any]] ?? [])
            .prefix(200)
        where jobs(member).contains("Director") {
            guard let name = member["name"] as? String else { continue }
            people.append(PersonCredit(
                name: name, role: "إخراج",
                photoURL: profileURL(member["profile_path"] as? String),
                tmdbPersonID: (member["id"] as? NSNumber)?.intValue,
                isDirector: true))
        }
        for member in (json["cast"] as? [[String: Any]] ?? []).prefix(18) {
            guard let name = member["name"] as? String else { continue }
            people.append(PersonCredit(
                name: name,
                role: character(member),
                photoURL: profileURL(member["profile_path"] as? String),
                tmdbPersonID: (member["id"] as? NSNumber)?.intValue))
        }
        return people
    }

    /// Cap/dedupe credits and drop non-https photo URLs:
    /// add-on/TMDB payloads are untrusted input rendered
    /// directly as images.
    private static func sanitizedPeople(
        _ people: [PersonCredit]) -> [PersonCredit] {
        var seen = Set<String>()
        var result: [PersonCredit] = []
        for var person in people {
            person.name = String(
                person.name.trimmingCharacters(
                    in: .whitespacesAndNewlines).prefix(120))
            guard !person.name.isEmpty,
                  seen.insert(person.name.lowercased())
                      .inserted else { continue }
            if let role = person.role {
                person.role = String(role.prefix(120))
            }
            if let photo = person.photoURL,
               !SecretRedactor.isAcceptableWebURL(
                   photo, requireHTTPS: true) {
                person.photoURL = nil
            }
            if let id = person.tmdbPersonID,
               !(1...999_999_999).contains(id) {
                person.tmdbPersonID = nil
            }
            result.append(person)
            if result.count >= 40 { break }
        }
        return result
    }

    // MARK: Similar titles (قد يعجبك أيضًا)

    @MainActor
    static func similar(for detail: MetaDetail,
                        store: AppStore) async -> [MetaPreview] {
        // Kids isolation applies to every similar source,
        // not just catalog search.
        if let recs = detail.recommendations, !recs.isEmpty {
            return Array(store.kidsFiltered(
                recs.filter { $0.id != detail.id }).prefix(20))
        }
        if let tmdb = await tmdbSimilar(for: detail), !tmdb.isEmpty {
            return store.kidsFiltered(tmdb)
        }
        return store.kidsFiltered(
            await genreMatched(for: detail, store: store))
    }

    private static func tmdbSimilar(for detail: MetaDetail) async
        -> [MetaPreview]? {
        guard let token = tmdbToken(),
              let tmdbID = await resolveTMDBID(
                metaID: detail.id, type: detail.type, token: token)
        else { return nil }
        let kind = detail.type == "series" ? "tv" : "movie"
        for endpoint in ["recommendations", "similar"] {
            guard let json = await tmdbGET(
                path: "/\(kind)/\(tmdbID)/\(endpoint)", token: token,
                language: "ar-SA"),
                  let results = json["results"] as? [[String: Any]],
                  !results.isEmpty else { continue }
            let items = results.compactMap {
                tmdbPreview($0, type: detail.type)
            }.filter { $0.id != detail.id }
            if !items.isEmpty { return Array(items.prefix(20)) }
        }
        return nil
    }

    /// Fallback: same-genre titles from the user's own catalogs.
    @MainActor
    private static func genreMatched(for detail: MetaDetail,
                                     store: AppStore) async
        -> [MetaPreview] {
        let wanted = Set((detail.genres ?? []).map { $0.lowercased() })
        guard !wanted.isEmpty else { return [] }
        let client = store.addonClient
        var jobs: [(InstalledAddon, AddonCatalog)] = []
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? []
            where catalog.type == detail.type {
                if catalog.extra?.contains(
                    where: { $0.isRequired == true }) == true { continue }
                jobs.append((addon, catalog))
                if jobs.count >= 6 { break }
            }
            if jobs.count >= 6 { break }
        }
        let perCatalog = await withTaskGroup(
            of: [MetaPreview].self
        ) { group in
            for (addon, catalog) in jobs {
                group.addTask {
                    (try? await client.catalog(
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id)) ?? []
                }
            }
            var collected: [[MetaPreview]] = []
            for await items in group { collected.append(items) }
            return collected
        }
        var found: [MetaPreview] = []
        var seen: Set<String> = [detail.id]
        for items in perCatalog {
            for item in items.prefix(100) {
                let genres = Set((item.genres ?? [])
                    .map { $0.lowercased() })
                guard !genres.isDisjoint(with: wanted),
                      seen.insert(item.id).inserted else { continue }
                found.append(item)
                if found.count >= 20 { return found }
            }
        }
        return found
    }

    // MARK: Person works

    @MainActor
    static func personWorks(_ person: PersonRef,
                            store: AppStore) async -> [MetaPreview] {
        if let personID = person.tmdbPersonID,
           let token = tmdbToken(),
           let json = await tmdbGET(
            path: "/person/\(personID)/combined_credits", token: token,
            language: "ar-SA") {
            var seen = Set<String>()
            var works: [(popularity: Double, item: MetaPreview)] = []
            for key in ["cast", "crew"] {
                for entry in (json[key] as? [[String: Any]] ?? [])
                    .prefix(500) {
                    let mediaType = entry["media_type"] as? String
                    let type = mediaType == "tv" ? "series" : "movie"
                    guard let item = tmdbPreview(entry, type: type),
                          seen.insert(item.id).inserted else { continue }
                    let rawPopularity = (entry["popularity"]
                        as? NSNumber)?.doubleValue ?? 0
                    let popularity = rawPopularity.isFinite
                        ? min(max(rawPopularity, 0), 10_000) : 0
                    works.append((popularity, item))
                }
            }
            if !works.isEmpty {
                return store.kidsFiltered(
                    works.sorted { $0.popularity > $1.popularity }
                        .prefix(40).map { $0.item })
            }
        }
        // Fallback: parallel search of the user's add-on catalogs.
        let found = await store.addonClient.search(
            addons: store.enabledAddons, term: person.name,
            deadline: 5)
        return store.kidsFiltered(found)
    }

    // MARK: Arabic subtitle availability

    private struct SubtitleCacheEntry: Codable {
        var available: Bool
        var fetchedAt: Double
    }
    private static let subtitleCacheKey = "wamda.arabicSubtitleCache"

    /// True when an add-on subtitle track is Arabic for one of the
    /// given video ids (title id, first episode id). False/nil both
    /// render as «غير مؤكدة» — other episodes/sources may still have
    /// Arabic, so Wamda never claims definitive absence. Cached 24 h.
    @MainActor
    static func arabicSubtitlesAvailable(store: AppStore, type: String,
                                         videoIDs: [String]) async
        -> Bool {
        // Key carries the enabled add-on set: a cached "no
        // Arabic" from before a subtitle add-on was installed
        // (or enabled) must not stick for 24 h.
        // SHA-256 fingerprint (hash only — manifest URLs
        // carry keys and must not be stored in a cache key).
        // The old djb2 Int hash collided across add-on sets.
        let addonSignature = SHA256.hash(data: Data(
            store.enabledAddons.map(\.manifestURL)
                .joined(separator: ",").utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let cacheID = "\(type):\(videoIDs.first ?? ""):\(addonSignature)"
        var cache = loadSubtitleCache()
        if let entry = cache[cacheID] {
            let age = Date().timeIntervalSince1970
                - entry.fetchedAt
            // Negative answers expire sooner: add-ons gain
            // Arabic tracks without the add-on set changing.
            let limit: Double = entry.available
                ? 24 * 3600 : 3_600
            if age >= 0, age < limit {
                return entry.available
            }
        }
        let client = store.addonClient
        var available = false
        for videoID in videoIDs where !available {
            let subs = await client.allSubtitles(
                addons: store.enabledAddons, type: type, videoID: videoID)
            available = subs.contains { isArabicLanguage($0.lang) }
        }
        cache[cacheID] = SubtitleCacheEntry(
            available: available,
            fetchedAt: Date().timeIntervalSince1970)
        if cache.count > 300 {
            cache = Dictionary(uniqueKeysWithValues:
                cache.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
                    .prefix(300).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(cache),
           data.count <= 60_000 {
            UserDefaults.standard.set(data, forKey: subtitleCacheKey)
        }
        return available
    }

    static func isArabicLanguage(_ lang: String) -> Bool {
        let value = lang.lowercased()
        return value == "ar" || value == "ara" || value == "arabic"
            || value.hasPrefix("ar-") || value.hasPrefix("ar_")
            || value.contains("عربي")
    }

    private static func loadSubtitleCache()
        -> [String: SubtitleCacheEntry] {
        guard let data = UserDefaults.standard.data(
                forKey: subtitleCacheKey),
              data.count <= 256_000 else { return [:] }
        if let decoded = try? JSONDecoder().decode(
            [String: SubtitleCacheEntry].self, from: data) {
            return decoded.filter {
                $0.key.count <= 300
                    && $0.value.fetchedAt.isFinite
                    && $0.value.fetchedAt > 0
            }
        }
        // Per-entry tolerant fallback.
        guard let object = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else { return [:] }
        var result: [String: SubtitleCacheEntry] = [:]
        for (key, value) in object.prefix(600) {
            guard key.count <= 300,
                  let entryData = try? JSONSerialization.data(
                      withJSONObject: value),
                  let entry = try? JSONDecoder().decode(
                      SubtitleCacheEntry.self, from: entryData),
                  entry.fetchedAt.isFinite, entry.fetchedAt > 0
            else { continue }
            result[key] = entry
        }
        return result
    }

    // MARK: Trailer lookup (Home poster-focus preview)

    @MainActor
    private static var trailerCache:
        [String: (stream: AddonStream?, at: Date)] = [:]

    @MainActor
    static func clearTrailerCache() { trailerCache.removeAll() }

    /// TMDB-localized قائمتي previews (see extension at
    /// the bottom of this file); stored here because
    /// extensions cannot hold stored properties.
    @MainActor
    private static var listMetaCache:
        [String: (preview: MetaPreview, at: Date)] = [:]

    @MainActor
    static func clearListMetaCache() { listMetaCache.removeAll() }

    /// A trailer AVPlayer can actually play inline: direct
    /// http(s) media URL. `isPlayable` alone also accepted
    /// youtube.com/vimeo watch pages and .html links, which
    /// AVPlayer fails on silently — the preview "started"
    /// as a black rectangle. Same rule as DetailView.
    /// Build 42: an extracted YouTube *file* URL
    /// (…googlevideo.com, from TrailerService's innertube
    /// lookup of the official trailer) IS direct media and
    /// plays muted in-app; a YouTube watch page never does.
    static func isDirectTrailer(_ stream: AddonStream) -> Bool {
        guard stream.isPlayable, let urlString = stream.url,
              let url = URL(string: urlString.trimmingCharacters(
                in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return false }
        // Watch-page hosts are never direct media. A Vimeo
        // *file* host (…vimeocdn.com / akamaized progressive)
        // and an extracted googlevideo file host are fine;
        // vimeo.com / youtube.com themselves are only pages.
        if host.contains("youtube.") || host == "youtu.be"
            || host == "vimeo.com"
            || host.hasSuffix(".vimeo.com") {
            return false
        }
        let path = url.path.lowercased()
        return !path.hasSuffix(".html") && !path.hasSuffix(".htm")
    }

    /// Build 42 trailer-kind rank from a stream's labels,
    /// source-independent: Official Trailer (0) > Trailer
    /// (1) > Teaser (2) > Clip/Featurette/Spot/… (3). An
    /// unlabelled add-on trailerStream counts as a trailer
    /// (1) — that is what the field means — but a stream
    /// LABELLED clip/teaser can never outrank an official
    /// trailer from any source (the old bug: an add-on's
    /// trivial clip beat the official YouTube trailer
    /// simply because it was direct).
    static func trailerLabelRank(_ stream: AddonStream) -> Int {
        let label = [stream.name, stream.title,
                     stream.description]
            .compactMap { $0 }.joined(separator: " ")
            .lowercased()
        return trailerLabelRank(label: label)
    }

    static func trailerLabelRank(label: String) -> Int {
        let text = label.lowercased()
        let clipWords = ["clip", "featurette", "sneak peek",
                         "behind the scenes", "b-roll",
                         "tv spot", "spot", "promo",
                         "مقطع", "كواليس"]
        let isOfficial = text.contains("official")
            || text.contains("رسمي")
        if text.contains("trailer") || text.contains("إعلان")
            || text.contains("اعلان")
            || text.contains("تريلر") {
            // A non-official "Trailer Clip" is a clip; an
            // official trailer whose description mentions
            // clips stays an official trailer.
            if clipWords.contains(where: { text.contains($0) }),
               !isOfficial {
                return 3
            }
            return isOfficial ? 0 : 1
        }
        if text.contains("teaser") || text.contains("تشويقي") {
            return 2
        }
        if clipWords.contains(where: { text.contains($0) }) {
            return 3
        }
        return 1
    }

    /// Playable trailer for a catalog item: add-on meta and
    /// the official trailer (TMDB/KinoCheck, YouTube
    /// extracted) ranked by kind. Cached 30 min (including
    /// misses) so focus movement doesn't refetch.
    @MainActor
    static func directTrailer(for preview: MetaPreview,
                              store: AppStore) async -> AddonStream? {
        // Add-on set in the key: a miss cached before a
        // trailer-capable add-on was installed must not stick.
        let addonFingerprint = SHA256.hash(data: Data(
            store.enabledAddons.map(\.manifestURL)
                .joined(separator: ",").utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(preview.type):\(preview.id)"
            + "|\(preview.resolvedIMDbID ?? "")"
            + "|\(addonFingerprint)"
        if let cached = trailerCache[key],
           Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.stream
        }
        let client = store.addonClient
        // Round 8: a قائمتي/Home-local preview often keys the
        // title by tmdb:… while the meta add-on only declares
        // tt… prefixes (or vice versa) — querying only
        // preview.id found no candidate and the preview never
        // started. Try the IMDb spelling too when known.
        var candidateIDs = [preview.id]
        if let imdbID = preview.resolvedIMDbID,
           imdbID != preview.id {
            candidateIDs.append(imdbID)
        }
        // (add-on, id spelling that add-on accepts), source
        // add-on first. hasResource checks EVERY meta entry:
        // resource(named:) returned only the first, so a
        // manifest listing meta twice (movie/series split)
        // silently skipped the matching entry.
        var candidates: [(addon: InstalledAddon, id: String)] = []
        if let source = preview.sourceManifestURL,
           let addon = store.enabledAddons.first(
            where: { $0.manifestURL == source }) {
            candidates.append((addon, preview.id))
        }
        for addon in store.enabledAddons
        where !candidates.contains(
            where: { $0.addon.manifestURL == addon.manifestURL }) {
            if let id = candidateIDs.first(where: {
                addon.manifest.hasResource(
                    named: "meta", matchingType: preview.type,
                    id: $0)
            }) {
                candidates.append((addon, id))
            }
        }
        // Bound the fan-out: 100 installed add-ons must not
        // become 100 parallel meta fetches per poster focus.
        candidates = Array(candidates.prefix(6))
        // Build 42: add-on metas and the OFFICIAL trailer
        // (TMDB videos + KinoCheck -> extracted YouTube /
        // Vimeo file, see TrailerService.officialTrailer)
        // are fetched in parallel and ranked by KIND first,
        // source second: Official Trailer > Trailer >
        // Teaser > Clip. The old order returned the first
        // add-on's direct stream whatever it was, so a
        // trivial add-on clip beat the official trailer.
        let officialTask = Task {
            await TrailerService.officialTrailer(
                metaIDs: candidateIDs, type: preview.type)
        }
        // Fetch candidate metas in parallel; every direct
        // trailerStream is kept for ranking (not just the
        // first candidate's best).
        let results = await withTaskGroup(
            of: (Int, [AddonStream]).self
        ) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    // Lightweight single-request meta: the
                    // full Arabic-retry chain outlived the
                    // dwell delay (see AddonClient).
                    let detail = await client.trailerMeta(
                        addon: candidate.addon,
                        type: preview.type, id: candidate.id)
                    let direct = (detail?.trailerStreams ?? [])
                        .filter { Self.isDirectTrailer($0) }
                    return (index, direct)
                }
            }
            var collected: [(Int, [AddonStream])] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        // Best add-on stream: kind rank, then source
        // add-on first, then resolution hint.
        var addonBest: (stream: AddonStream, rank: Int)?
        for (_, streams) in results {
            for stream in streams {
                let rank = Self.trailerLabelRank(stream)
                guard let current = addonBest else {
                    addonBest = (stream, rank)
                    continue
                }
                if rank < current.rank
                    || (rank == current.rank
                        && Self.trailerQualityRank(stream)
                            > Self.trailerQualityRank(
                                current.stream)) {
                    addonBest = (stream, rank)
                }
            }
        }
        // An add-on stream already labelled Official
        // Trailer cannot be beaten on kind; don't make the
        // preview wait on the official lookup for a tie.
        let officialBest: (stream: AddonStream, rank: Int)?
        if addonBest?.rank == 0 {
            officialTask.cancel()
            officialBest = nil
        } else {
            officialBest = await officialTask.value
        }
        var found: AddonStream?
        switch (addonBest, officialBest) {
        case let (.some(addon), .some(official)):
            // Kind decides; on a tie the official source
            // wins (known provenance, known quality) over
            // an add-on stream that merely claims the label.
            found = official.rank <= addon.rank
                ? official.stream : addon.stream
        case let (.some(addon), .none):
            found = addon.stream
        case let (.none, .some(official)):
            found = official.stream
        case (.none, .none):
            found = nil
        }
        if let candidate = found,
           !Self.isDirectTrailer(candidate) {
            found = nil
        }
        if trailerCache.count > 60 {
            // Evict oldest half, not everything.
            let oldest = trailerCache.sorted {
                $0.value.at < $1.value.at
            }.prefix(30).map(\.key)
            for stale in oldest {
                trailerCache.removeValue(forKey: stale)
            }
        }
        if !Task.isCancelled {
            trailerCache[key] = (found, Date())
        }
        return found
    }

    /// Resolution rank from a trailer's title/name
    /// (2160p/4K > 1080p > 720p > 480p > unknown).
    private static func trailerQualityRank(
        _ stream: AddonStream) -> Int {
        let text = ((stream.title ?? "") + " "
            + (stream.name ?? "")).lowercased()
        if text.contains("2160") || text.contains("4k") {
            return 5
        }
        if text.contains("1440") { return 4 }
        if text.contains("1080") { return 3 }
        if text.contains("720") { return 2 }
        if text.contains("480") || text.contains("360") {
            return 1
        }
        return 0
    }

    // MARK: TMDB plumbing (user token, Keychain only)

    static func tmdbToken() -> String? {
        guard let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken),
              !token.isEmpty else { return nil }
        return token
    }

    /// TMDB identify cache (round 10 perf): cast, similar,
    /// ratings, Arabic synopsis and trailer lookup each
    /// resolved the same IMDb -> TMDB id on one title open
    /// (a /find request apiece). Positive answers cache
    /// 30 min, misses 5 min; the key carries a token
    /// fingerprint so swapping the token cannot serve
    /// answers fetched under the old one.
    private static let tmdbIDCacheLock = NSLock()
    nonisolated(unsafe) private static var tmdbIDCache:
        [String: (value: Int?, at: Date)] = [:]

    static func resolveTMDBID(metaID: String, type: String,
                                      token: String) async -> Int? {
        if metaID.hasPrefix("tmdb:") {
            let head = metaID.dropFirst(5)
                .split(separator: ":").first
            guard let head, let value = Int(head),
                  (1...999_999_999).contains(value)
            else { return nil }
            return value
        }
        // Strict IMDb id before path interpolation.
        let imdbID = metaID.trimmingCharacters(in: .whitespaces)
            .lowercased()
        let digits = imdbID.dropFirst(2)
        guard imdbID.hasPrefix("tt"),
              (7...10).contains(digits.count),
              digits.allSatisfy({ $0.isNumber })
        else { return nil }
        let fingerprint = SHA256.hash(
            data: Data(token.utf8)).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let cacheKey = "\(type)|\(imdbID)|\(fingerprint)"
        if let cached = tmdbIDCacheLock.withLock({
            tmdbIDCache[cacheKey]
        }) {
            let ttl: TimeInterval = cached.value == nil
                ? 300 : 1_800
            if Date().timeIntervalSince(cached.at) < ttl {
                return cached.value
            }
        }
        var resolved: Int?
        var answered = false
        if let json = await tmdbGET(
            path: "/find/\(imdbID)?external_source=imdb_id",
            token: token) {
            answered = true
            let key = type == "series"
                ? "tv_results" : "movie_results"
            let first = (json[key] as? [[String: Any]])?.first
            if let value = (first?["id"] as? NSNumber)?
                .intValue,
               (1...999_999_999).contains(value) {
                resolved = value
            }
        }
        // Only cache answers TMDB actually gave: a
        // network failure must not stick as a miss.
        if answered, !Task.isCancelled {
            tmdbIDCacheLock.withLock {
                if tmdbIDCache.count > 300 {
                    tmdbIDCache.removeAll()
                }
                tmdbIDCache[cacheKey] = (resolved, Date())
            }
        }
        return resolved
    }

    private static func tmdbPreview(_ object: [String: Any],
                                    type: String) -> MetaPreview? {
        guard let tmdbID = (object["id"] as? NSNumber)?.intValue,
              (1...999_999_999).contains(tmdbID),
              let rawName = (object["title"] as? String)
                ?? (object["name"] as? String),
              !rawName.isEmpty else { return nil }
        let name = String(rawName.prefix(300))
        let date = (object["release_date"] as? String)
            ?? (object["first_air_date"] as? String)
        let vote = (object["vote_average"] as? NSNumber)?.doubleValue
        return MetaPreview(
            id: "tmdb:\(tmdbID)", type: type, name: name,
            poster: imageURL(object["poster_path"] as? String,
                             size: "w500"),
            background: imageURL(object["backdrop_path"] as? String,
                                 size: "w780"),
            description: (object["overview"] as? String)
                .map { String($0.prefix(2_000)) },
            releaseInfo: date.flatMap {
                let year = String($0.prefix(4))
                return year.allSatisfy({ $0.isNumber })
                    ? year : nil
            },
            imdbRating: vote.flatMap {
                $0 > 0 && $0 <= 10
                    ? FlexibleDouble(value: $0) : nil
            })
    }

    private static func imageURL(_ path: String?, size: String)
        -> String? {
        // TMDB image paths are "/abc.jpg"; anything else
        // (absolute URL, .., query) is not interpolated.
        guard let path, path.hasPrefix("/"),
              path.count <= 300,
              !path.contains(".."), !path.contains("?"),
              !path.contains("#"),
              path.allSatisfy({
                  $0.isLetter || $0.isNumber
                      || "/._-".contains($0)
              }) else { return nil }
        return "https://image.tmdb.org/t/p/\(size)\(path)"
    }

    private static func profileURL(_ path: String?) -> String? {
        imageURL(path, size: "w185")
    }

    static func tmdbGET(path: String, token: String,
                                language: String? = nil) async
        -> [String: Any]? {
        var path = path
        if let language {
            path += (path.contains("?") ? "&" : "?")
                + "language=\(language)"
        }
        var urlString = "https://api.themoviedb.org/3\(path)"
        var request: URLRequest
        if token.count > 40 {
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
            request.setValue("Bearer \(token)",
                             forHTTPHeaderField: "Authorization")
        } else {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            guard let encoded = token.addingPercentEncoding(
                withAllowedCharacters: allowed) else { return nil }
            urlString += (path.contains("?") ? "&" : "?")
                + "api_key=\(encoded)"
            guard let url = URL(string: urlString) else { return nil }
            request = URLRequest(url: url)
        }
        request.timeoutInterval = 15
        // Bounded + ephemeral/no-cache: api_key URLs must not
        // land in a shared URL cache.
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 4_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return json
    }

    // MARK: Season posters (بوستر كل موسم)
    //
    // Rakan, 2026-12-26: the detail poster AND banner switch
    // to the selected season's poster, and أكمل المشاهدة
    // shows the poster of the season reached. Sources, in
    // order: TMDB /tv/{id} seasons[].poster_path when the
    // user saved a TMDB token (existing Keychain plumbing),
    // else TVmaze (keyless public API, IMDb lookup) whose
    // season objects carry a poster image. Titles with no
    // TMDB/IMDb mapping (add-on-only ids) simply get [:] and
    // every caller falls back to the show's main artwork.
    // Results persist in UserDefaults (30 days; 1 day for a
    // miss) so existing continue-watching entries and
    // offline launches keep their season posters.

    private struct SeasonPosterEntry: Codable {
        var posters: [String: String]  // season -> URL
        var fetchedAt: Double          // epoch seconds
    }

    private static let seasonPosterLock = NSLock()
    nonisolated(unsafe) private static var seasonPosterCache:
        [String: SeasonPosterEntry]?

    private static func seasonPosterKey(
        metaID: String, type: String, imdbID: String?
    ) -> String {
        "\(type.lowercased())|\(metaID)|\(imdbID ?? "")"
    }

    private static func seasonPosterEntries()
        -> [String: SeasonPosterEntry] {
        seasonPosterLock.withLock {
            if let seasonPosterCache { return seasonPosterCache }
            var loaded: [String: SeasonPosterEntry] = [:]
            if let data = UserDefaults.standard.data(
                forKey: "wamda.seasonPosters.v1"),
               let decoded = try? JSONDecoder().decode(
                [String: SeasonPosterEntry].self, from: data) {
                loaded = decoded
            }
            seasonPosterCache = loaded
            return loaded
        }
    }

    /// Synchronous cached season posters (may be empty):
    /// Home renders these immediately, then refreshes async.
    static func cachedSeasonPosters(
        metaID: String, type: String, imdbID: String?
    ) -> [Int: String] {
        let key = seasonPosterKey(
            metaID: metaID, type: type, imdbID: imdbID)
        guard let entry = seasonPosterEntries()[key]
        else { return [:] }
        var result: [Int: String] = [:]
        for (season, url) in entry.posters {
            if let number = Int(season) {
                result[number] = url
            }
        }
        return result
    }

    /// Season number -> poster URL for a series. Never
    /// throws; [:] means "use the main poster/backdrop".
    static func seasonPosters(
        metaID: String, type: String, imdbID: String?
    ) async -> [Int: String] {
        guard AddonResource.canonicalType(type) == "series"
        else { return [:] }
        let key = seasonPosterKey(
            metaID: metaID, type: type, imdbID: imdbID)
        if let entry = seasonPosterEntries()[key] {
            let age = Date().timeIntervalSince1970
                - entry.fetchedAt
            let ttl: Double = entry.posters.isEmpty
                ? 86_400 : 30 * 86_400
            if age < ttl {
                return cachedSeasonPosters(
                    metaID: metaID, type: type, imdbID: imdbID)
            }
        }
        var posters: [Int: String] = [:]
        if let token = tmdbToken() {
            // resolveTMDBID understands tmdb:… and tt… ids;
            // an add-on id with a separate imdb_id maps via
            // the IMDb form.
            let lookupID = metaID.hasPrefix("tmdb:")
                || normalizedIMDbID(metaID) != nil
                ? metaID : (imdbID ?? metaID)
            if let tmdbID = await resolveTMDBID(
                metaID: lookupID, type: "series",
                token: token),
               let json = await tmdbGET(
                path: "/tv/\(tmdbID)", token: token),
               let seasons = json["seasons"]
                as? [[String: Any]] {
                for season in seasons {
                    guard let number = (season["season_number"]
                            as? NSNumber)?.intValue,
                          (0...100).contains(number),
                          let url = imageURL(
                            season["poster_path"] as? String,
                            size: "w780")
                    else { continue }
                    posters[number] = url
                }
            }
        }
        if posters.isEmpty,
           let imdb = normalizedIMDbID(imdbID)
            ?? normalizedIMDbID(metaID) {
            posters = await tvmazeSeasonPosters(imdbID: imdb)
        }
        let entry = SeasonPosterEntry(
            posters: Dictionary(uniqueKeysWithValues:
                posters.map { (String($0.key), $0.value) }),
            fetchedAt: Date().timeIntervalSince1970)
        seasonPosterLock.withLock {
            var entries = seasonPosterCache ?? [:]
            if entries.count > 400 { entries.removeAll() }
            entries[key] = entry
            seasonPosterCache = entries
            if let data = try? JSONEncoder().encode(entries) {
                UserDefaults.standard.set(
                    data, forKey: "wamda.seasonPosters.v1")
            }
        }
        return posters
    }

    /// TVmaze fallback (no key): IMDb lookup, then the
    /// show's seasons with their poster images. Only
    /// https artwork on TVmaze's own CDN is accepted —
    /// the payload is untrusted input like any add-on's.
    private static func tvmazeSeasonPosters(
        imdbID: String
    ) async -> [Int: String] {
        func getJSON(_ urlString: String) async -> Any? {
            guard let url = URL(string: urlString)
            else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            guard let (data, response) = try? await
                    BoundedHTTP.data(
                        for: request, limit: 2_000_000),
                  (response as? HTTPURLResponse)?
                    .statusCode == 200
            else { return nil }
            return try? JSONSerialization.jsonObject(
                with: data)
        }
        guard let show = await getJSON(
                "https://api.tvmaze.com/lookup/shows"
                + "?imdb=\(imdbID)") as? [String: Any],
              let showID = (show["id"] as? NSNumber)?
                .intValue,
              (1...999_999_999).contains(showID),
              let seasons = await getJSON(
                "https://api.tvmaze.com/shows/\(showID)"
                + "/seasons") as? [[String: Any]]
        else { return [:] }
        var posters: [Int: String] = [:]
        for season in seasons {
            guard let number = (season["number"]
                    as? NSNumber)?.intValue,
                  (0...100).contains(number),
                  let image = season["image"]
                    as? [String: Any],
                  let urlString = (image["original"]
                    as? String) ?? (image["medium"]
                    as? String),
                  let url = URL(string: urlString),
                  url.scheme == "https",
                  let host = url.host?.lowercased(),
                  host == "static.tvmaze.com"
                    || host.hasSuffix(".tvmaze.com")
            else { continue }
            posters[number] = urlString
        }
        return posters
    }
}



// MARK: - وش أشوف الليلة؟ (tonight picker)

enum TonightMood: String, CaseIterable, Identifiable {
    case any, action, comedy, drama, thriller, family, horror
    case light
    var id: String { rawValue }
    var genreWords: [String] {
        switch self {
        case .any: return []
        case .action: return ["action", "أكشن", "adventure", "مغامرة"]
        case .comedy: return ["comedy", "كوميديا", "ضحك"]
        case .drama: return ["drama", "دراما"]
        // «تشويق»: thriller/crime/mystery, action counts too.
        case .thriller: return ["thriller", "crime", "إثارة", "جريمة",
                              "mystery", "غموض", "action", "أكشن",
                              "تشويق"]
        case .family: return ["family", "animation", "عائلي", "أنيميشن"]
        case .horror: return ["horror", "رعب"]
        // «خفيف»: light fare — comedy/family/animation/romance.
        case .light: return ["comedy", "كوميديا", "family", "عائلي",
                            "animation", "أنيميشن", "romance",
                            "رومانسي"]
        }
    }
}

/// «وش أشوف الليلة» time chip.
enum TonightTime: String, CaseIterable, Identifiable {
    case underHour, oneToTwoHours, longNight
    var id: String { rawValue }
    /// Runtime window in minutes. Series count by episode
    /// (~45 min when unknown), except a long night, where a
    /// series always fits (several episodes).
    func accepts(runtimeMinutes: Int, isSeries: Bool) -> Bool {
        switch self {
        case .underHour: return runtimeMinutes < 60
        case .oneToTwoHours:
            return (55...135).contains(runtimeMinutes)
        case .longNight:
            return isSeries || runtimeMinutes >= 110
        }
    }
}

/// «وش أشوف الليلة» type chip.
enum TonightType: String, CaseIterable, Identifiable {
    case any, movie, series
    var id: String { rawValue }
    func accepts(type: String) -> Bool {
        let value = type.lowercased()
        switch self {
        case .any:
            return ["movie", "film", "series", "tv", "show"]
                .contains(value)
        case .movie: return value == "movie" || value == "film"
        case .series:
            return ["series", "tv", "show"].contains(value)
        }
    }
}

/// «وش أشوف الليلة» condition chips — only conditions the
/// available data can actually honor are offered.
enum TonightCondition: String, CaseIterable, Identifiable {
    case arabicSubtitles, highRating, newRelease, notInMyList
    var id: String { rawValue }
}

/// One tonight suggestion with the facts the card shows
/// (and the why-it-fits line is built from).
struct TonightCandidate: Identifiable, Hashable {
    var preview: MetaPreview
    var runtimeMinutes: Int?
    var isInMyList: Bool
    var id: String { preview.typeScopedID }
}

extension DiscoveryService {
    /// Suggests from قائمتي/library matching available time, mood,
    /// rating. Runtime from item runtime when known; series episodes
    /// count as ~45 min when unknown. Reshuffle = call again with
    /// `excluding` the previous pick.
    @MainActor
    static func tonightPick(store: AppStore, minutes: Int,
                            mood: TonightMood,
                            excluding: String?) -> MetaPreview? {
        let minutes = min(max(minutes, 1), 1_440)
        let candidates = store.myListItems.filter { item in
            item.metaID != excluding
                && !store.isWatched(videoID: item.metaID)
        }
        guard !candidates.isEmpty else { return nil }
        func score(_ item: MediaCollection.Item) -> Double {
            let rating = item.rating.flatMap {
                $0.isFinite ? min(max($0, 0), 10) : nil
            } ?? 6.5
            var value = rating * 10
            let runtime = min(max(
                item.runtimeMinutes
                    ?? (item.type == "series" ? 45 : 110),
                1), 1_440)
            if runtime <= minutes {
                value += 30 - Double(minutes - runtime) * 0.1
            } else {
                value -= Double(runtime - minutes) * 0.8
            }
            if mood != .any {
                let genres = (item.genres ?? []).map { $0.lowercased() }
                if mood.genreWords.contains(where: { word in
                    genres.contains { $0.contains(word) }
                }) {
                    value += 45
                } else if !genres.isEmpty {
                    value -= 25
                }
            }
            // Small randomness so reshuffle feels alive.
            value += Double.random(in: 0...18)
            return value
        }
        guard let best = candidates.max(by: { score($0) < score($1) })
        else { return nil }
        return MetaPreview(
            id: best.metaID, type: best.type, name: best.name,
            poster: best.poster, background: best.background,
            description: best.overview, releaseInfo: best.year.map(String.init),
            imdbRating: best.rating.map(FlexibleDouble.init(value:)),
            genres: best.genres)
    }

    /// Build 42 «وش أشوف الليلة» pool: everything Home/
    /// Discover already loaded (`homeCatalogItems`, junk-
    /// filtered at publish) merged with قائمتي, unwatched
    /// only, filtered by mood genre / time window / type /
    /// conditions, best first with a shuffle inside similar
    /// scores. The view walks the list for «اقتراح ثاني»
    /// without repeats until it is exhausted.
    ///
    /// Honesty rules: a known genre that doesn't match the
    /// mood excludes the title (unknown genres stay, scored
    /// lower, and the why-line never claims them); rating
    /// 7.5+ and «جديد» (this year or last) require known
    /// values; «مو من قائمتي» excludes list ids from the
    /// catalog pool; «ترجمة عربية» is verified per title
    /// against subtitle add-ons (bounded to the best 14
    /// candidates, checked in parallel) — unverified titles
    /// never pass that condition.
    @MainActor
    static func tonightCandidates(
        store: AppStore, mood: TonightMood,
        time: TonightTime, type: TonightType,
        conditions: Set<TonightCondition>
    ) async -> [TonightCandidate] {
        let myList = store.myListItems
        let myListIDs = Set(myList.map(\.metaID))
        var byKey: [String: TonightCandidate] = [:]
        var order: [String] = []
        func ingest(_ candidate: TonightCandidate) {
            let key = candidate.preview.typeScopedID
            if var existing = byKey[key] {
                // Merge: catalog copy for artwork/source,
                // list copy for runtime/genres it may carry.
                if existing.runtimeMinutes == nil {
                    existing.runtimeMinutes =
                        candidate.runtimeMinutes
                }
                if existing.preview.genres?.isEmpty ?? true {
                    existing.preview.genres =
                        candidate.preview.genres
                }
                if existing.preview.description == nil {
                    existing.preview.description =
                        candidate.preview.description
                }
                existing.isInMyList = existing.isInMyList
                    || candidate.isInMyList
                byKey[key] = existing
                return
            }
            byKey[key] = candidate
            order.append(key)
        }
        for item in store.kidsFiltered(store.homeCatalogItems) {
            ingest(TonightCandidate(
                preview: item,
                runtimeMinutes: runtimeMinutes(
                    from: item.runtime),
                isInMyList: myListIDs.contains(item.id)))
        }
        for item in myList {
            ingest(TonightCandidate(
                preview: MetaPreview(
                    id: item.metaID, type: item.type,
                    name: item.name, poster: item.poster,
                    background: item.background,
                    description: item.overview,
                    releaseInfo: item.year.map(String.init),
                    imdbRating: item.rating.map(
                        FlexibleDouble.init(value:)),
                    genres: item.genres,
                    imdbID: item.imdbID),
                runtimeMinutes: item.runtimeMinutes,
                isInMyList: true))
        }
        let currentYear = Calendar.current.component(
            .year, from: Date())
        var scored: [(score: Double, candidate: TonightCandidate)]
            = []
        for key in order {
            guard let candidate = byKey[key] else { continue }
            let preview = candidate.preview
            guard type.accepts(type: preview.type),
                  !store.isWatched(videoID: preview.id)
            else { continue }
            let isSeries = TonightType.series
                .accepts(type: preview.type)
            let runtime = candidate.runtimeMinutes
                ?? (isSeries ? 45 : 110)
            guard time.accepts(runtimeMinutes: runtime,
                               isSeries: isSeries)
            else { continue }
            if conditions.contains(.notInMyList),
               candidate.isInMyList {
                continue
            }
            let rating = preview.imdbRating?.value
            if conditions.contains(.highRating) {
                guard let rating, rating >= 7.5 else { continue }
            }
            if conditions.contains(.newRelease) {
                guard let year = preview.yearValue,
                      year >= currentYear - 1
                else { continue }
            }
            var score = (rating ?? 6.5) * 10
            if mood != .any {
                let genres = (preview.genres ?? [])
                    .map { $0.lowercased() }
                if genres.isEmpty {
                    score -= 10
                } else if mood.genreWords.contains(where: {
                    word in genres.contains { $0.contains(word) }
                }) {
                    score += 45
                } else {
                    continue
                }
            }
            if candidate.isInMyList { score += 8 }
            if preview.poster != nil { score += 4 }
            // Shuffle inside similar scores so «اقتراح ثاني»
            // and re-asking feel alive, best still first-ish.
            score += Double.random(in: 0...22)
            scored.append((score, candidate))
        }
        var ranked = scored
            .sorted { $0.score > $1.score }
            .map(\.candidate)
        if conditions.contains(.arabicSubtitles) {
            // Verify Arabic tracks for the best candidates
            // only (each check is a subtitle add-on sweep);
            // keep verified ones in ranked order.
            let probe = Array(ranked.prefix(14))
            let verified = await withTaskGroup(
                of: (Int, Bool).self
            ) { group in
                for (index, candidate) in probe.enumerated() {
                    group.addTask { @MainActor in
                        // Series subtitles key by episode:
                        // also probe S1E1 for IMDb ids.
                        var videoIDs = [candidate.preview.id]
                        if TonightType.series.accepts(
                            type: candidate.preview.type),
                           candidate.preview.id
                            .hasPrefix("tt") {
                            videoIDs.append(
                                candidate.preview.id + ":1:1")
                        }
                        let available =
                            await arabicSubtitlesAvailable(
                                store: store,
                                type: candidate.preview.type,
                                videoIDs: videoIDs)
                        return (index, available)
                    }
                }
                var flags: [Int: Bool] = [:]
                for await (index, available) in group {
                    flags[index] = available
                }
                return flags
            }
            ranked = probe.enumerated().compactMap {
                verified[$0.offset] == true ? $0.element : nil
            }
        }
        return Array(ranked.prefix(30))
    }

    /// "142 min" / "2h 22m" / "142" -> minutes.
    private static func runtimeMinutes(from raw: String?)
        -> Int? {
        guard let raw else { return nil }
        let text = raw.lowercased()
        let numbers = text
            .components(separatedBy:
                CharacterSet.decimalDigits.inverted)
            .compactMap(Int.init)
        guard let first = numbers.first, first > 0 else {
            return nil
        }
        if text.contains("h") {
            let minutes = numbers.count > 1 ? numbers[1] : 0
            let total = first * 60 + minutes
            return (1...1_440).contains(total) ? total : nil
        }
        return (1...1_440).contains(first) ? first : nil
    }

    /// Finale badge for an episode, from episode data + show status.
    static func finaleBadge(video: MetaVideo, detail: MetaDetail)
        -> String? {
        guard let videos = detail.videos, !videos.isEmpty,
              let season = video.season,
              let episode = video.episodeNumber else { return nil }
        let seasonEpisodes = videos.filter { $0.season == season }
        let isSeasonLast = seasonEpisodes
            .compactMap(\.episodeNumber).max() == episode
        guard isSeasonLast else { return nil }
        let maxSeason = videos.compactMap(\.season).max() ?? season
        let status = (detail.status ?? "").lowercased()
        let ended = status.contains("ended")
            || status.contains("cancel")
            || status.contains("منتهي")
        if season == maxSeason, ended {
            return "نهاية المسلسل"
        }
        return "آخر حلقة بالموسم"
    }
}

// MARK: - Network speed sampling (honest method)

struct SpeedTestResult {
    var mbps: Double
    var bytesSampled: Int
    var seconds: Double
    var recommendationArabic: String {
        switch mbps {
        case 120...:
            return "ممتاز — ريمكس 4K الثقيل (حتى ~110 Mbps) المفروض يشتغل بسلاسة، خصوصًا بسلك."
        case 70..<120:
            return "قوي — أغلب ريمكس 4K يشتغل؛ الأثقل قد يحتاج بافر أعمق أو سلك."
        case 35..<70:
            return "متوسط — 4K مضغوط و1080p ريمكس مناسب؛ ريمكس 4K الثقيل قد يقطّع."
        case 15..<35:
            return "محدود — 1080p مضغوط مناسب؛ تجنّب الريمكس."
        default:
            return "ضعيف — جرّب 720p أو تحقق من الشبكة/السلك."
        }
    }
}

/// Measures throughput by range-downloading a sample from a stream
/// URL the user already has (no third-party speed-test service, no
/// hardcoded endpoint). Cancels after ~12 MB or ~8 s so it never
/// pulls a whole remux file.
enum NetworkSpeedTester {
    static func measure(url: URL, headers: [String: String])
        async -> SpeedTestResult? {
        guard url.scheme == "https" || url.scheme == "http",
              url.host?.isEmpty == false else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-12582911",
                         forHTTPHeaderField: "Range")
        // Only benign playback headers ride along; credential
        // headers from a stream must not leak to whatever
        // host the URL (or a redirect) points at.
        let allowedHeaders: Set<String> = [
            "user-agent", "referer", "origin", "accept",
            "accept-language"
        ]
        for (key, value) in headers
        where allowedHeaders.contains(key.lowercased())
            && value.count <= 1_024 {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.timeoutInterval = 12
        let sampler = SampleDelegate()
        let session = URLSession(
            configuration: .ephemeral, delegate: sampler,
            delegateQueue: nil)
        let start = Date()
        let task = session.dataTask(with: request)
        task.resume()
        // Wait for finish/cancel via the delegate's continuation.
        let bytes = await sampler.waitForCompletion(task: task)
        let seconds = max(Date().timeIntervalSince(start), 0.05)
        session.invalidateAndCancel()
        guard bytes > 200_000 else { return nil }
        return SpeedTestResult(
            mbps: Double(bytes) * 8 / seconds / 1_000_000,
            bytesSampled: bytes, seconds: seconds)
    }

    private final class SampleDelegate: NSObject,
        URLSessionDataDelegate, @unchecked Sendable {
        private var bytes = 0
        private var continuation: CheckedContinuation<Int, Never>?
        private var finished = false
        private let lock = NSLock()

        func waitForCompletion(task: URLSessionDataTask) async -> Int {
            await withCheckedContinuation { continuation in
                lock.lock()
                if finished {
                    let value = bytes
                    lock.unlock()
                    continuation.resume(returning: value)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                    // Hard cap ~8 s.
                    Task {
                        try? await Task.sleep(
                            nanoseconds: 8_000_000_000)
                        task.cancel()
                    }
                }
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void) {
            // Never downgrade to http, never carry headers
            // across hosts.
            guard let url = request.url,
                  url.scheme == "https"
                    || (url.scheme == "http"
                        && task.originalRequest?.url?.scheme
                            == "http") else {
                completionHandler(nil)
                return
            }
            var next = request
            if url.host?.lowercased()
                != task.originalRequest?.url?.host?
                    .lowercased() {
                for field in ["Authorization", "Cookie",
                              "Referer", "Origin"] {
                    next.setValue(nil, forHTTPHeaderField: field)
                }
            }
            completionHandler(next)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock()
            bytes += data.count
            let over = bytes >= 12_582_912
            lock.unlock()
            if over { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            finished = true
            let pending = continuation
            continuation = nil
            let value = bytes
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}

// MARK: - Arabic synopsis (item 36)

extension DiscoveryService {
    /// Arabic synopsis for a title, preferring Arabic per title:
    /// 1. the add-on description when it is already Arabic
    ///    (AIOMetadata configured for Arabic returns this);
    /// 2. TMDB overview with language=ar-SA (user token);
    /// 3. whatever description exists, else nil.
    /// DetailView should display this instead of meta.description
    /// directly.
    @MainActor
    static func arabicSynopsis(for detail: MetaDetail) async
        -> String? {
        if let description = detail.description,
           L10n.containsArabic(description) {
            return description
        }
        if let token = tmdbToken(),
           let tmdbID = await resolveTMDBID(
            metaID: detail.id, type: detail.type, token: token) {
            let kind = detail.type == "series" ? "tv" : "movie"
            if let json = await tmdbGET(
                path: "/\(kind)/\(tmdbID)", token: token,
                language: "ar-SA"),
               let overview = json["overview"] as? String,
               L10n.containsArabic(overview) {
                return overview
            }
        }
        return detail.description
    }
}

// MARK: - قائمتي localization (round 8)
//
// Root cause of "My List is English-only": list items are
// frozen at add time (Trakt watchlist items arrive with the
// English Trakt title, no poster/overview; local adds keep
// whatever language the source meta had then) and the list
// screens rendered that stored name verbatim — no TMDB
// request was ever made for the list, so the user's TMDB
// key could not help. The rest of the app is Arabic because
// catalogs/meta are fetched live with the language applied.
//
// Fix: display-time enrichment. Stored items stay untouched
// (user data is never rewritten/deleted here); when a TMDB
// token exists and the item resolves to a TMDB id (tmdb:…
// directly, tt…/imdbID via /find), title/overview/artwork
// are fetched with language=ar-SA (Arabic UI) or en-US and
// merged over the stored values. No Arabic translation on
// TMDB -> TMDB returns the original title (kept) and the
// overview falls back to en-US, then to the stored text.
// Items with no TMDB mapping keep their stored metadata.

extension DiscoveryService {
    /// Stored item as a preview, keeping every field the
    /// list screens used to drop (overview/year/rating/
    /// genres never reached the card/detail navigation).
    static func storedPreview(
        for item: MediaCollection.Item) -> MetaPreview {
        MetaPreview(
            id: item.metaID, type: item.type, name: item.name,
            poster: item.poster, background: item.background,
            description: item.overview,
            year: item.year.map(FlexibleInt.init(value:)),
            imdbRating: item.rating.map(FlexibleDouble.init(value:)),
            genres: item.genres, imdbID: item.imdbID)
    }

    /// List items as previews localized to the UI language,
    /// order preserved. At most 6 TMDB fetches in flight;
    /// results cached per language for 6 h (titles/overview
    /// translations change rarely). Without a token this is
    /// just `storedPreview` — and deliberately uncached, so
    /// saving a token later takes effect on next appear.
    @MainActor
    static func localizedPreviews(
        for items: [MediaCollection.Item],
        language: AppLanguage) async -> [MetaPreview] {
        let capped = Array(items.prefix(300))
        guard let token = tmdbToken() else {
            return capped.map(storedPreview(for:))
        }
        var results = capped.map(storedPreview(for:))
        var pending: [Int] = []
        for (index, item) in capped.enumerated() {
            let key = listMetaKey(item, language: language)
            if let cached = listMetaCache[key],
               Date().timeIntervalSince(cached.at) < 21_600 {
                results[index] = cached.preview
            } else {
                pending.append(index)
            }
        }
        // Bounded fan-out, progressive in batches so a
        // 300-title list never fires 300 parallel requests.
        var cursor = 0
        while cursor < pending.count {
            if Task.isCancelled { break }
            let batch = Array(pending[cursor..<min(
                cursor + 6, pending.count)])
            cursor += batch.count
            let fetched = await withTaskGroup(
                of: (Int, MetaPreview?).self
            ) { group in
                for index in batch {
                    let item = capped[index]
                    group.addTask {
                        (index, await localizedPreview(
                            for: item, language: language,
                            token: token))
                    }
                }
                var collected: [(Int, MetaPreview?)] = []
                for await entry in group { collected.append(entry) }
                return collected
            }
            for (index, preview) in fetched {
                guard let preview else { continue }
                results[index] = preview
                listMetaCache[listMetaKey(
                    capped[index], language: language)] =
                    (preview, Date())
            }
        }
        if listMetaCache.count > 600 {
            let oldest = listMetaCache.sorted {
                $0.value.at < $1.value.at
            }.prefix(300).map(\.key)
            for stale in oldest {
                listMetaCache.removeValue(forKey: stale)
            }
        }
        return results
    }

    private static func listMetaKey(
        _ item: MediaCollection.Item,
        language: AppLanguage) -> String {
        "\(language.rawValue)|\(item.type.lowercased())"
            + "|\(item.metaID)|\(item.imdbID ?? "")"
    }

    /// One item enriched from TMDB, or nil to keep stored.
    private static func localizedPreview(
        for item: MediaCollection.Item,
        language: AppLanguage, token: String) async
        -> MetaPreview? {
        let type = item.type.lowercased()
        let kind: String
        switch type {
        case "series", "tv", "show", "tvshow": kind = "tv"
        case "movie", "film": kind = "movie"
        // Anime/other namespaces have no safe TMDB kind
        // guess; keep the stored metadata untouched.
        default: return nil
        }
        // resolveTMDBID keys /find results on "series"
        // exactly, so pass the canonical spelling, not a
        // stored "tv"/"show"/"film" variant.
        let canonicalType = kind == "tv" ? "series" : "movie"
        var tmdbID = await resolveTMDBID(
            metaID: item.metaID, type: canonicalType,
            token: token)
        if tmdbID == nil, let imdbID = item.imdbID {
            tmdbID = await resolveTMDBID(
                metaID: imdbID, type: canonicalType,
                token: token)
        }
        guard let tmdbID else { return nil }
        let tmdbLanguage = language == .arabic ? "ar-SA" : "en-US"
        guard let json = await tmdbGET(
            path: "/\(kind)/\(tmdbID)"
                + "?append_to_response=external_ids",
            token: token, language: tmdbLanguage)
        else { return nil }
        let stored = storedPreview(for: item)
        var preview = stored
        // Title: TMDB localized/original. In Arabic UI a
        // stored Arabic title (add-on configured for Arabic)
        // beats a non-Arabic TMDB fallback.
        if let rawName = (json["title"] as? String)
            ?? (json["name"] as? String),
           !rawName.trimmingCharacters(
                in: .whitespaces).isEmpty {
            let name = String(rawName.prefix(300))
            if language != .arabic
                || L10n.containsArabic(name)
                || !L10n.containsArabic(stored.name) {
                preview.name = name
            }
        }
        // Overview: localized; Arabic UI falls back to the
        // English overview (then stored) when TMDB has no
        // Arabic synopsis yet — never to a blank story.
        var overview = (json["overview"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if language == .arabic,
           overview.map({ !L10n.containsArabic($0) }) ?? true,
           stored.description.map({
               !L10n.containsArabic($0)
           }) ?? true,
           let english = await tmdbGET(
                path: "/\(kind)/\(tmdbID)", token: token,
                language: "en-US"),
           let englishOverview = (english["overview"]
                as? String)?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
           !englishOverview.isEmpty {
            overview = englishOverview
        }
        if let overview, !overview.isEmpty,
           language != .arabic
            || L10n.containsArabic(overview)
            || (stored.description.map({
                !L10n.containsArabic($0)
            }) ?? true) {
            preview.description = String(overview.prefix(2_000))
        }
        // Artwork/year/rating/genres fill or refresh; Trakt
        // items arrive poster-less, so this is also what
        // gives them a poster at all.
        if let poster = imageURL(
            json["poster_path"] as? String, size: "w500") {
            preview.poster = poster
        }
        if let background = imageURL(
            json["backdrop_path"] as? String, size: "w780") {
            preview.background = background
        }
        let date = (json["release_date"] as? String)
            ?? (json["first_air_date"] as? String)
        if let date, date.count >= 4,
           let year = Int(date.prefix(4)),
           (1900...2100).contains(year) {
            preview.year = FlexibleInt(value: year)
        }
        if let vote = (json["vote_average"] as? NSNumber)?
            .doubleValue, vote > 0, vote <= 10 {
            preview.imdbRating = FlexibleDouble(value: vote)
        }
        if let genres = json["genres"] as? [[String: Any]] {
            let names = genres.compactMap {
                $0["name"] as? String
            }.filter { !$0.isEmpty }.prefix(12)
            if !names.isEmpty {
                preview.genres = Array(names)
            }
        }
        if preview.imdbID == nil {
            let external = json["external_ids"]
                as? [String: Any]
            preview.imdbID = (json["imdb_id"] as? String)
                ?? (external?["imdb_id"] as? String)
        }
        return preview
    }
}

// MARK: - Trailer service (round 8 item 7, round 9 item 6)

/// A trailer DetailView can present: a direct stream plays
/// in-app (build 42: including the official trailer's
/// extracted googlevideo file, muted, never a redirect to
/// the YouTube app); a bare YouTube id is reported only
/// when extraction failed, as proof a trailer exists.
struct TrailerInfo: Hashable {
    var directStream: AddonStream?
    var youtubeID: String?
    var name: String?
    /// True only for the Apple/iTunes 30-second preview clip
    /// (last resort): it is a preview of the title, not a
    /// full trailer, and the UI must say so.
    var isPreviewClip: Bool = false
    var isPlayableInApp: Bool {
        directStream.map(DiscoveryService.isDirectTrailer)
            ?? false
    }
}

/// Result of the standalone "<title> Trailer" add-on search:
/// a truly direct stream if one exists, else a
/// Debrid-resolvable one, else proof a YouTube-only trailer
/// exists. All nil = the search found no trailer title.
struct StandaloneTrailerResult {
    var direct: AddonStream?
    var debrid: AddonStream?
    var youtubeID: String?
}

enum TrailerService {
    @MainActor
    private static var cache:
        [String: (info: TrailerInfo?, at: Date)] = [:]
    @MainActor
    private static var standaloneCache:
        [String: (result: StandaloneTrailerResult, at: Date)]
        = [:]
    @MainActor
    private static var iTunesCache:
        [String: (stream: AddonStream?, at: Date)] = [:]

    /// Trailer for a loaded detail page, ranked by KIND
    /// across every source (build 42): add-on
    /// trailerStreams (direct or ytId), TMDB videos and
    /// KinoCheck — Official Trailer > Trailer > Teaser >
    /// Clip, whichever source carries it. A direct add-on
    /// clip no longer beats the official YouTube trailer:
    /// the official one is extracted to a playable file.
    @MainActor
    static func trailer(for detail: MetaDetail) async
        -> TrailerInfo? {
        // Token presence in the key: a miss cached before the
        // user saved a TMDB token must not stick for 30 min.
        let key = "\(detail.type):\(detail.id)"
            + "|\(detail.resolvedIMDbID ?? "")"
            + "|tmdb:\(DiscoveryService.tmdbToken() != nil)"
        if let cached = cache[key],
           Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.info
        }
        async let official = officialTrailer(
            metaIDs: [detail.id, detail.resolvedIMDbID]
                .compactMap { $0 },
            type: detail.type)
        // Best add-on direct stream by kind, then quality.
        let addonDirect = (detail.trailerStreams ?? [])
            .filter(DiscoveryService.isDirectTrailer)
            .min(by: {
                let rank0 = DiscoveryService
                    .trailerLabelRank($0)
                let rank1 = DiscoveryService
                    .trailerLabelRank($1)
                if rank0 != rank1 { return rank0 < rank1 }
                return StreamParser.parse($0).qualityRank
                    > StreamParser.parse($1).qualityRank
            })
        let addonRank = addonDirect.map(
            DiscoveryService.trailerLabelRank)
        let officialBest = await official
        var info: TrailerInfo?
        var infoRank = 99
        if let officialBest,
           addonRank == nil
            || officialBest.rank <= (addonRank ?? 99) {
            info = TrailerInfo(
                directStream: officialBest.stream,
                name: officialBest.stream.title
                    ?? officialBest.stream.name)
            infoRank = officialBest.rank
        } else if let addonDirect {
            info = TrailerInfo(
                directStream: addonDirect,
                name: addonDirect.title ?? addonDirect.name)
            infoRank = addonRank ?? 99
        }
        // Add-on ytId entries ranked the same way: an
        // official-trailer ytId extracts and beats a
        // lower-kind direct stream; if extraction fails it
        // is still proof of a YouTube trailer.
        let ytCandidates = (detail.trailerStreams ?? [])
            .filter { $0.ytId != nil }
            .sorted {
                DiscoveryService.trailerLabelRank($0)
                    < DiscoveryService.trailerLabelRank($1)
            }
        if let yt = ytCandidates.first,
           let ytID = yt.ytId,
           DiscoveryService.trailerLabelRank(yt) < infoRank {
            if let extracted = await youtubeDirectStream(
                videoID: ytID,
                name: yt.title ?? yt.name) {
                info = TrailerInfo(
                    directStream: extracted.stream,
                    name: yt.title ?? yt.name)
            } else if info == nil {
                info = TrailerInfo(youtubeID: ytID,
                                   name: yt.title ?? yt.name)
            }
        }
        if cache.count > 60 {
            let oldest = cache.sorted {
                $0.value.at < $1.value.at
            }.prefix(30).map(\.key)
            for stale in oldest { cache.removeValue(forKey: stale) }
        }
        if !Task.isCancelled {
            cache[key] = (info, Date())
        }
        return info
    }

    /// Trailer for a catalog preview (poster focus / hero /
    /// detail press): direct stream via add-on meta (which
    /// itself falls back to a TMDB Vimeo direct trailer),
    /// else TMDB videos (Vimeo direct, else YouTube key).
    @MainActor
    static func trailer(for preview: MetaPreview,
                        store: AppStore) async -> TrailerInfo? {
        if let direct = await DiscoveryService.directTrailer(
            for: preview, store: store) {
            return TrailerInfo(directStream: direct,
                               name: direct.title ?? direct.name)
        }
        return await tmdbTrailer(
            metaIDs: [preview.id, preview.resolvedIMDbID]
                .compactMap { $0 },
            type: preview.type)
    }

    @MainActor
    static func clearCache() {
        cache.removeAll()
        standaloneCache.removeAll()
        iTunesCache.removeAll()
        candidateCacheLock.withLock {
            candidateCache.removeAll()
        }
        extractedCacheLock.withLock {
            extractedCache.removeAll()
        }
        officialCacheLock.withLock {
            officialCache.removeAll()
        }
        DiscoveryService.clearTrailerCache()
    }

    // MARK: Official trailer (TMDB + KinoCheck -> playable file)

    /// One official-source video candidate, ranked by kind
    /// (0 official trailer … 3 clip/featurette).
    private struct TrailerCandidate {
        var rank: Int
        var youtubeID: String?
        var vimeoID: String?
        var name: String?
    }

    private static let candidateCacheLock = NSLock()
    nonisolated(unsafe) private static var candidateCache:
        [String: (candidates: [TrailerCandidate], at: Date)]
        = [:]
    private static let extractedCacheLock = NSLock()
    nonisolated(unsafe) private static var extractedCache:
        [String: (stream: AddonStream, expiresAt: Date)] = [:]
    private static let officialCacheLock = NSLock()
    nonisolated(unsafe) private static var officialCache:
        [String: (result: (stream: AddonStream, rank: Int)?,
                  expiresAt: Date)] = [:]

    /// The official trailer as a directly playable stream,
    /// best kind first across TMDB videos and KinoCheck
    /// (keyless, by TMDB/IMDb id): a YouTube official
    /// trailer is extracted to its best video-only file
    /// (≤1080p, muted preview needs no audio track), a
    /// Vimeo one resolves via its public player config.
    /// Teasers/clips are tried ONLY when no trailer-kind
    /// candidate could be made playable. Best-effort
    /// throughout: any failure returns nil and callers fall
    /// back to add-on streams / poster — never a hang
    /// (every request is timeout-bounded) and never a
    /// watch page. Results (incl. misses, 10 min) cache;
    /// extracted URLs cache until shortly before the
    /// expiry YouTube itself reports.
    static func officialTrailer(metaIDs: [String], type: String)
        async -> (stream: AddonStream, rank: Int)? {
        let key = "\(type)|" + metaIDs.joined(separator: "|")
            + "|tmdb:\(DiscoveryService.tmdbToken() != nil)"
        if let cached = officialCacheLock.withLock({
            officialCache[key]
        }), cached.expiresAt > Date() {
            return cached.result
        }
        let candidates = await trailerCandidates(
            metaIDs: metaIDs, type: type)
        var result: (stream: AddonStream, rank: Int)?
        var expiresAt = Date().addingTimeInterval(600)
        // Bounded attempts, best kind first, deduped ids.
        var tried: Set<String> = []
        for candidate in candidates.prefix(6) {
            if Task.isCancelled { break }
            if let youtubeID = candidate.youtubeID {
                guard tried.insert("yt:" + youtubeID).inserted
                else { continue }
                if let extracted = await youtubeDirectStream(
                    videoID: youtubeID, name: candidate.name) {
                    result = (extracted.stream, candidate.rank)
                    expiresAt = extracted.expiresAt
                    break
                }
            } else if let vimeoID = candidate.vimeoID {
                guard tried.insert("vm:" + vimeoID).inserted
                else { continue }
                if let stream = await vimeoDirectStream(
                    videoID: vimeoID, name: candidate.name) {
                    result = (stream, candidate.rank)
                    expiresAt = Date()
                        .addingTimeInterval(1_800)
                    break
                }
            }
        }
        if !Task.isCancelled {
            officialCacheLock.withLock {
                if officialCache.count > 80 {
                    officialCache.removeAll()
                }
                officialCache[key] = (result, expiresAt)
            }
        }
        return result
    }

    /// Ranked official candidates from TMDB + KinoCheck in
    /// parallel, deduped by video id, best kind first.
    /// Cached 30 min (candidates don't expire; the
    /// extracted file URLs do, handled above).
    private static func trailerCandidates(
        metaIDs: [String], type: String
    ) async -> [TrailerCandidate] {
        let key = "\(type)|" + metaIDs.joined(separator: "|")
            + "|tmdb:\(DiscoveryService.tmdbToken() != nil)"
        if let cached = candidateCacheLock.withLock({
            candidateCache[key]
        }), Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.candidates
        }
        async let tmdb = tmdbVideoCandidates(
            metaIDs: metaIDs, type: type)
        async let kino = kinoCheckCandidates(
            metaIDs: metaIDs, type: type)
        var merged: [TrailerCandidate] = []
        var indexByIdentity: [String: Int] = [:]
        for candidate in (await tmdb) + (await kino) {
            let identity = candidate.youtubeID
                .map { "yt:" + $0 }
                ?? candidate.vimeoID.map { "vm:" + $0 }
            guard let identity else { continue }
            // Same video from both sources: keep the
            // better (lower) kind rank.
            if let index = indexByIdentity[identity] {
                if candidate.rank < merged[index].rank {
                    merged[index] = candidate
                }
                continue
            }
            indexByIdentity[identity] = merged.count
            merged.append(candidate)
        }
        merged.sort { $0.rank < $1.rank }
        if !Task.isCancelled {
            candidateCacheLock.withLock {
                if candidateCache.count > 80 {
                    candidateCache.removeAll()
                }
                candidateCache[key] = (merged, Date())
            }
        }
        return merged
    }

    /// TMDB videos (ar-SA + en-US) as ranked candidates.
    /// Needs the user's saved TMDB token; without one this
    /// is empty and KinoCheck (keyless) still applies.
    private static func tmdbVideoCandidates(
        metaIDs: [String], type: String
    ) async -> [TrailerCandidate] {
        guard let token = DiscoveryService.tmdbToken()
        else { return [] }
        var tmdbID: Int?
        for metaID in metaIDs where tmdbID == nil {
            tmdbID = await DiscoveryService.resolveTMDBID(
                metaID: metaID,
                type: AddonResource.canonicalType(type),
                token: token)
        }
        guard let tmdbID else { return [] }
        let kind = AddonResource.canonicalType(type) == "series"
            ? "tv" : "movie"
        var seen: Set<String> = []
        var candidates: [TrailerCandidate] = []
        for language in ["ar-SA", "en-US"] {
            guard let json = await DiscoveryService.tmdbGET(
                path: "/\(kind)/\(tmdbID)/videos", token: token,
                language: language),
                  let results = json["results"]
                    as? [[String: Any]]
            else { continue }
            for video in results.prefix(100) {
                guard let site = video["site"] as? String,
                      let key = video["key"] as? String,
                      seen.insert(site + "|" + key).inserted
                else { continue }
                let videoType = video["type"] as? String ?? ""
                let official = video["official"] as? Bool
                    ?? false
                let name = (video["name"] as? String)
                    .map { String($0.prefix(200)) }
                let rank: Int
                switch videoType {
                case "Trailer":
                    rank = official ? 0 : 1
                case "Teaser":
                    rank = 2
                default:
                    // Clip / Featurette / Behind the
                    // Scenes / Bloopers / Opening Credits.
                    rank = 3
                }
                // A name that says "Official Trailer" is
                // official even if the flag is missing.
                let labelRank = DiscoveryService
                    .trailerLabelRank(label: name ?? "")
                let effective = videoType == "Trailer"
                    ? min(rank, labelRank) : rank
                if site == "YouTube", Self.isValidYouTubeID(key) {
                    candidates.append(TrailerCandidate(
                        rank: effective, youtubeID: key,
                        name: name))
                } else if site == "Vimeo" {
                    candidates.append(TrailerCandidate(
                        rank: effective, vimeoID: key,
                        name: name))
                }
            }
        }
        return candidates
    }

    /// KinoCheck (api.kinocheck.com, no key, ~1000 req/day
    /// per client): official trailers by TMDB or IMDb id.
    /// `trailer` is their auto-selected sole-Trailer video
    /// (rank 0); `videos` adds the rest, Trailer before
    /// Teaser; clips/featurettes are excluded at the
    /// source via `categories`.
    private static func kinoCheckCandidates(
        metaIDs: [String], type: String
    ) async -> [TrailerCandidate] {
        let isSeries = AddonResource.canonicalType(type)
            == "series"
        var query: URLQueryItem?
        for metaID in metaIDs where query == nil {
            if metaID.hasPrefix("tmdb:"),
               let head = metaID.dropFirst(5)
                .split(separator: ":").first,
               let value = Int(head),
               (1...999_999_999).contains(value) {
                query = URLQueryItem(name: "tmdb_id",
                                     value: String(value))
            }
        }
        if query == nil {
            for metaID in metaIDs where query == nil {
                let imdb = metaID
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                let digits = imdb.dropFirst(2)
                if imdb.hasPrefix("tt"),
                   (7...10).contains(digits.count),
                   digits.allSatisfy({ $0.isNumber }) {
                    query = URLQueryItem(name: "imdb_id",
                                         value: imdb)
                }
            }
        }
        guard let query else { return [] }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.kinocheck.com"
        components.path = isSeries ? "/shows" : "/movies"
        components.queryItems = [
            query,
            URLQueryItem(name: "language", value: "en"),
            URLQueryItem(name: "categories",
                         value: "Trailer,Teaser"),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json",
                         forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 1_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any]
        else { return [] }
        var candidates: [TrailerCandidate] = []
        func add(_ video: [String: Any], rank: Int) {
            guard let youtubeID = video["youtube_video_id"]
                    as? String,
                  Self.isValidYouTubeID(youtubeID)
            else { return }
            let name = (video["title"] as? String)
                .map { String($0.prefix(200)) }
            candidates.append(TrailerCandidate(
                rank: rank, youtubeID: youtubeID, name: name))
        }
        if let trailer = json["trailer"] as? [String: Any] {
            add(trailer, rank: 0)
        }
        for video in (json["videos"] as? [[String: Any]])
            ?? [] {
            let categories = (video["categories"]
                as? [String]) ?? []
            let title = (video["title"] as? String) ?? ""
            if categories.contains("Trailer") {
                add(video, rank: DiscoveryService
                    .trailerLabelRank(label: title) == 0
                    ? 0 : 1)
            } else if categories.contains("Teaser") {
                add(video, rank: 2)
            }
            // Clip/Featurette-only entries never enter.
        }
        return candidates
    }

    private static func isValidYouTubeID(_ key: String) -> Bool {
        (6...20).contains(key.count)
            && key.allSatisfy {
                $0.isLetter || $0.isNumber
                    || $0 == "-" || $0 == "_"
            }
    }

    /// Best silent-playable file for a YouTube video via
    /// the innertube player API (the approach yt-dlp's
    /// clients use): try embedded-TV, Android and iOS
    /// client identities until one returns plain-URL
    /// formats, then pick the best VIDEO-ONLY mp4/avc1
    /// format ≤1080p (the preview is muted, so no audio
    /// track is needed; avc1 because tvOS AVPlayer cannot
    /// decode VP9/AV1 in mp4). Formats offered only as
    /// signatureCipher are skipped — no deciphering.
    /// Any refusal (age/region/embed block, LOGIN_REQUIRED,
    /// bot check) just moves to the next client, then nil.
    private static func youtubeDirectStream(
        videoID: String, name: String?
    ) async -> (stream: AddonStream, expiresAt: Date)? {
        guard Self.isValidYouTubeID(videoID) else { return nil }
        if let cached = extractedCacheLock.withLock({
            extractedCache[videoID]
        }), cached.expiresAt > Date() {
            return cached
        }
        struct Client {
            var name: String
            var version: String
            var numericID: String
            var userAgent: String
            var extra: [String: Any]
        }
        let clients: [Client] = [
            Client(
                name: "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
                version: "2.0", numericID: "85",
                userAgent: "Mozilla/5.0 (PlayStation 4 3.11) "
                    + "AppleWebKit/537.73 (KHTML, like Gecko)",
                extra: ["thirdParty": [
                    "embedUrl": "https://www.youtube.com/"]]),
            Client(
                name: "ANDROID", version: "19.09.37",
                numericID: "3",
                userAgent: "com.google.android.youtube/"
                    + "19.09.37 (Linux; U; Android 11) gzip",
                extra: ["androidSdkVersion": 30]),
            Client(
                name: "IOS", version: "19.09.3",
                numericID: "5",
                userAgent: "com.google.ios.youtube/19.09.3 "
                    + "(iPhone16,2; U; CPU iOS 17_5_1 "
                    + "like Mac OS X)",
                extra: ["deviceModel": "iPhone16,2"]),
        ]
        for client in clients {
            if Task.isCancelled { return nil }
            if let found = await youtubePlayerFormats(
                videoID: videoID, name: name, client: (
                    name: client.name,
                    version: client.version,
                    numericID: client.numericID,
                    userAgent: client.userAgent,
                    extra: client.extra)) {
                extractedCacheLock.withLock {
                    if extractedCache.count > 80 {
                        extractedCache.removeAll()
                    }
                    extractedCache[videoID] = found
                }
                return found
            }
        }
        return nil
    }

    private static func youtubePlayerFormats(
        videoID: String, name: String?,
        client: (name: String, version: String,
                 numericID: String, userAgent: String,
                 extra: [String: Any])
    ) async -> (stream: AddonStream, expiresAt: Date)? {
        var clientObject: [String: Any] = [
            "clientName": client.name,
            "clientVersion": client.version,
            "hl": "en", "gl": "US",
        ]
        for (key, value) in client.extra {
            clientObject[key] = value
        }
        let body: [String: Any] = [
            "context": ["client": clientObject],
            "videoId": videoID,
            "playbackContext": [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS"]],
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        guard let payload = try? JSONSerialization.data(
                withJSONObject: body),
              let url = URL(string:
                "https://www.youtube.com/youtubei/v1/player"
                + "?prettyPrint=false")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.timeoutInterval = 10
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue(client.numericID,
                         forHTTPHeaderField:
                            "X-YouTube-Client-Name")
        request.setValue(client.version,
                         forHTTPHeaderField:
                            "X-YouTube-Client-Version")
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 4_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
              let status = (json["playabilityStatus"]
                as? [String: Any])?["status"] as? String,
              status == "OK",
              let streaming = json["streamingData"]
                as? [String: Any]
        else { return nil }
        let adaptive = (streaming["adaptiveFormats"]
            as? [[String: Any]]) ?? []
        let muxed = (streaming["formats"]
            as? [[String: Any]]) ?? []
        // Video-only first (adaptive without audio), muxed
        // only as a last resort; both mp4/avc1, plain URL,
        // googlevideo host, ≤1080p preferred.
        func best(in formats: [[String: Any]],
                  videoOnly: Bool)
            -> (height: Int, bitrate: Int, url: String)? {
            var winner: (height: Int, bitrate: Int, url: String)?
            for format in formats {
                guard let mime = format["mimeType"] as? String,
                      mime.hasPrefix("video/mp4"),
                      mime.contains("avc1"),
                      let rawURL = format["url"] as? String,
                      let parsed = URL(string: rawURL),
                      parsed.scheme?.lowercased() == "https",
                      let host = parsed.host?.lowercased(),
                      host == "googlevideo.com"
                        || host.hasSuffix(".googlevideo.com")
                else { continue }
                let hasAudio = format["audioQuality"] != nil
                    || format["audioSampleRate"] != nil
                guard hasAudio != videoOnly else { continue }
                let height = (format["height"] as? NSNumber)?
                    .intValue ?? 0
                guard height > 0 else { continue }
                let bitrate = (format["bitrate"] as? NSNumber)?
                    .intValue ?? 0
                // Cap at 1080: taller formats score below
                // every ≤1080 one, smallest overshoot first.
                let capped = height > 1080
                    ? 1080 - (height - 1080) : height
                if winner == nil
                    || capped > (winner?.height ?? 0)
                    || (capped == winner?.height
                        && bitrate > (winner?.bitrate ?? 0)) {
                    winner = (capped, bitrate, rawURL)
                }
            }
            return winner
        }
        guard let chosen = best(in: adaptive, videoOnly: true)
                ?? best(in: muxed, videoOnly: false)
        else { return nil }
        let expiresSeconds: Double = {
            if let number = streaming["expiresInSeconds"]
                as? NSNumber {
                return number.doubleValue
            }
            if let text = streaming["expiresInSeconds"]
                as? String, let value = Double(text) {
                return value
            }
            return 3_600
        }()
        // Refresh two minutes before YouTube's own expiry.
        let ttl = min(max(expiresSeconds - 120, 300), 21_600)
        let stream = AddonStream(
            name: "YouTube",
            title: name ?? "Official Trailer",
            url: chosen.url,
            behaviorHints: AddonStream.BehaviorHints(
                proxyHeaders: AddonStream.BehaviorHints
                    .ProxyHeaders(request: [
                        "User-Agent": client.userAgent])))
        return (stream, Date().addingTimeInterval(ttl))
    }

    /// TMDB/KinoCheck trailer for callers that only need
    /// TrailerInfo: the playable official stream when
    /// extraction works, else the best YouTube id as proof
    /// a trailer exists (never opened as a watch page).
    static func tmdbTrailer(metaIDs: [String], type: String)
        async -> TrailerInfo? {
        if let official = await officialTrailer(
            metaIDs: metaIDs, type: type) {
            return TrailerInfo(
                directStream: official.stream,
                name: official.stream.title)
        }
        let candidates = await trailerCandidates(
            metaIDs: metaIDs, type: type)
        if let best = candidates.first(where: {
            $0.youtubeID != nil
        }), let youtubeID = best.youtubeID {
            return TrailerInfo(youtubeID: youtubeID,
                               name: best.name)
        }
        return nil
    }

    /// Direct file for a public Vimeo video, only when Vimeo's
    /// own public player config (the JSON the official embed
    /// player itself loads, no auth/cookies) explicitly lists
    /// a progressive MP4 / HLS file. Any refusal (401/403,
    /// private, domain-restricted) or a config without files
    /// returns nil — nothing is bypassed and the watch page
    /// is never scraped or opened.
    private static func vimeoDirectStream(
        videoID rawID: String, name: String?
    ) async -> AddonStream? {
        // TMDB Vimeo keys are the numeric video id; anything
        // else is not interpolated into a URL.
        let id = rawID.trimmingCharacters(in: .whitespaces)
        guard (5...15).contains(id.count),
              id.allSatisfy({ $0.isNumber }),
              let url = URL(string:
                "https://player.vimeo.com/video/\(id)/config")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("application/json",
                         forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 2_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
              let requestObject = json["request"]
                as? [String: Any],
              let files = requestObject["files"]
                as? [String: Any]
        else { return nil }

        func validated(_ raw: String?) -> String? {
            guard let raw,
                  let parsed = URL(string: raw),
                  parsed.scheme?.lowercased() == "https",
                  let host = parsed.host?.lowercased(),
                  host.hasSuffix(".vimeocdn.com")
                    || host.hasSuffix(".akamaized.net")
                    || host.hasSuffix(".cloudfront.net")
            else { return nil }
            return raw
        }
        // Best progressive MP4 the config offers (≤1080p is
        // plenty for a trailer; taller renditions only waste
        // bandwidth on the TV).
        var best: (height: Int, url: String)?
        for entry in (files["progressive"]
            as? [[String: Any]]) ?? [] {
            let mime = (entry["mime"] as? String) ?? ""
            guard mime.isEmpty || mime.contains("mp4"),
                  let fileURL = validated(entry["url"] as? String)
            else { continue }
            let height = (entry["height"] as? NSNumber)?
                .intValue ?? 0
            let capped = height > 1080 ? 1080 - (height - 1080)
                : height
            if best == nil || capped > (best?.height ?? 0) {
                best = (capped, fileURL)
            }
        }
        if let best {
            return AddonStream(
                name: "Vimeo",
                title: name ?? "Trailer",
                url: best.url)
        }
        // HLS playlist from the same public config.
        if let hls = files["hls"] as? [String: Any],
           let playlist = validated(
            (hls["cdns"] as? [String: Any])?.values
                .compactMap { ($0 as? [String: Any])?["url"]
                    as? String }.first
                ?? (hls["url"] as? String)) {
            return AddonStream(
                name: "Vimeo",
                title: name ?? "Trailer",
                url: playlist)
        }
        return nil
    }

    // MARK: Standalone "<title> Trailer" add-on search

    /// Search the user's add-on catalogs for "<title> Trailer"
    /// as a standalone title (some stream/Debrid add-ons index
    /// trailers that way), then ask meta + stream add-ons for
    /// that candidate's streams. Only a stream that is truly
    /// direct (isDirectTrailer) — and, from a stream add-on,
    /// actually labelled a trailer/teaser, so a full-movie
    /// file can never pose as the trailer — is returned as
    /// direct. Debrid-resolvable trailer streams are returned
    /// unresolved for the caller to resolve like any stream.
    @MainActor
    static func standaloneTrailer(
        titles: [String], year: Int?, type: String,
        excludingID: String, store: AppStore
    ) async -> StandaloneTrailerResult {
        // Non-Arabic spellings first: trailer catalogs are
        // overwhelmingly indexed in English, and searching an
        // Arabic title + "Trailer" first would burn the
        // deadline before the spelling that can match.
        var ordered: [String] = []
        for title in titles {
            let trimmed = title.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !ordered.contains(trimmed) {
                ordered.append(trimmed)
            }
        }
        ordered.sort {
            !containsArabic($0) && containsArabic($1)
        }
        ordered = Array(ordered.prefix(2))
        guard !ordered.isEmpty else {
            return StandaloneTrailerResult()
        }
        let fingerprint = SHA256.hash(data: Data(
            store.enabledAddons.map(\.manifestURL)
                .joined(separator: ",").utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(type):\(excludingID)|"
            + ordered.joined(separator: "|")
            + "|\(year ?? 0)|\(fingerprint)"
        if let cached = standaloneCache[key],
           Date().timeIntervalSince(cached.at) < 1_800 {
            return cached.result
        }
        let client = store.addonClient
        var candidates: [MetaPreview] = []
        for title in ordered where candidates.isEmpty {
            let found = await client.search(
                addons: store.enabledAddons,
                term: "\(title) Trailer", deadline: 12)
            candidates = trailerCandidates(
                found, titles: ordered, year: year,
                excludingID: excludingID)
        }
        var result = StandaloneTrailerResult()
        // Best-scored candidate first; stop at the first one
        // with a direct trailer (bounded fan-out: ≤4
        // candidates, each one allStreams sweep).
        for candidate in candidates.prefix(4) {
            if Task.isCancelled { break }
            var streams: [AddonStream] = []
            // (i) Its meta trailerStreams, from add-ons that
            // declare meta for the candidate's type/id.
            let metaAddons = store.enabledAddons.filter {
                $0.manifest.hasResource(
                    named: "meta",
                    matchingType: candidate.type,
                    id: candidate.id)
            }.prefix(4)
            let candidateType = candidate.type
            let candidateID = candidate.id
            let metaStreams: [AddonStream] =
                await withTaskGroup(of: [AddonStream].self) {
                    group in
                    for addon in metaAddons {
                        group.addTask {
                            let detail = await client.trailerMeta(
                                addon: addon,
                                type: candidateType,
                                id: candidateID)
                            return detail?.trailerStreams ?? []
                        }
                    }
                    var all: [AddonStream] = []
                    for await batch in group { all += batch }
                    return all
                }
            streams += metaStreams
            // (ii) Stream add-ons for the candidate id — only
            // rows labelled trailer/teaser count (see above).
            let groups = await client.allStreams(
                addons: store.enabledAddons,
                type: candidate.type, videoID: candidate.id)
            streams += groups.flatMap(\.streams).filter {
                mentionsTrailer($0)
            }
            if let direct = streams
                .filter(DiscoveryService.isDirectTrailer)
                .min(by: {
                    let rank0 = DiscoveryService
                        .trailerLabelRank($0)
                    let rank1 = DiscoveryService
                        .trailerLabelRank($1)
                    if rank0 != rank1 { return rank0 < rank1 }
                    return StreamParser.parse($0).qualityRank
                        > StreamParser.parse($1).qualityRank
                }) {
                result.direct = direct
                break
            }
            if result.debrid == nil {
                result.debrid = streams.first {
                    $0.isDebridResolvable
                }
            }
            if result.youtubeID == nil {
                result.youtubeID = streams.first {
                    $0.ytId != nil
                }?.ytId
            }
        }
        if standaloneCache.count > 40 {
            let oldest = standaloneCache.sorted {
                $0.value.at < $1.value.at
            }.prefix(20).map(\.key)
            for stale in oldest {
                standaloneCache.removeValue(forKey: stale)
            }
        }
        // A cancelled sweep must not cache a false miss.
        if !Task.isCancelled {
            standaloneCache[key] = (result, Date())
        }
        return result
    }

    /// Catalog hits that really are "<title> … Trailer":
    /// every significant title token present, a trailer/
    /// teaser word present, never the title itself. Exact
    /// "<title> Trailer" spellings and year matches rank
    /// first, so a sequel's trailer cannot win by accident.
    private static func trailerCandidates(
        _ found: [MetaPreview], titles: [String], year: Int?,
        excludingID: String
    ) -> [MetaPreview] {
        let trailerWords: Set<String> = [
            "trailer", "teaser", "إعلان", "اعلان", "تريلر",
        ]
        let stopWords: Set<String> = ["the", "a", "an"]
        func tokens(_ text: String) -> [String] {
            text.folding(
                    options: [.diacriticInsensitive,
                              .caseInsensitive],
                    locale: Locale(identifier: "en_US"))
                .components(separatedBy:
                    CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        }
        let titleTokenSets = titles.map {
            tokens($0).filter { !stopWords.contains($0) }
        }.filter { !$0.isEmpty }
        guard !titleTokenSets.isEmpty else { return [] }
        var scored: [(score: Int, item: MetaPreview)] = []
        for item in found where item.id != excludingID {
            let itemTokens = tokens(item.name)
            let itemSet = Set(itemTokens)
            guard !itemSet.isDisjoint(with: trailerWords),
                  let base = titleTokenSets.first(where: {
                      Set($0).isSubset(of: itemSet)
                  })
            else { continue }
            var score: Int
            if itemTokens == base + ["trailer"] {
                score = 0
            } else if itemTokens
                == base + ["official", "trailer"] {
                score = 1
            } else if Array(itemTokens.prefix(base.count))
                == base {
                score = 2
            } else {
                score = 3
            }
            if let year, let itemYear = item.yearValue {
                score += itemYear == year ? 0 : 5
            }
            scored.append((score, item))
        }
        return scored.sorted {
            $0.score != $1.score
                ? $0.score < $1.score
                : $0.item.name < $1.item.name
        }.map(\.item)
    }

    private static func mentionsTrailer(
        _ stream: AddonStream
    ) -> Bool {
        let label = [stream.name, stream.title,
                     stream.description]
            .compactMap { $0 }.joined(separator: " ")
            .lowercased()
        return label.contains("trailer")
            || label.contains("teaser")
            || label.contains("إعلان")
            || label.contains("تريلر")
    }

    private static func containsArabic(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x0600...0x06FF).contains($0.value)
        }
    }

    // MARK: Apple/iTunes preview (last resort only)

    /// Apple's public iTunes Search API preview clip (30 s,
    /// low resolution) for the title — a preview of the work,
    /// NOT a trailer. Callers must try every real trailer
    /// route first and label this honestly when presenting.
    /// Exact title (+ year when known) matches only, so a
    /// same-named different work's clip never plays.
    @MainActor
    static func iTunesPreview(
        titles: [String], year: Int?, type: String
    ) async -> AddonStream? {
        var ordered: [String] = []
        for title in titles {
            let trimmed = title.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !ordered.contains(trimmed) {
                ordered.append(trimmed)
            }
        }
        ordered.sort {
            !containsArabic($0) && containsArabic($1)
        }
        ordered = Array(ordered.prefix(2))
        guard !ordered.isEmpty else { return nil }
        let key = "\(type)|" + ordered.joined(separator: "|")
            + "|\(year ?? 0)"
        if let cached = iTunesCache[key],
           Date().timeIntervalSince(cached.at) < 86_400 {
            return cached.stream
        }
        let isSeries = AddonResource.canonicalType(type)
            == "series"
        var found: AddonStream?
        // Saudi storefront first (the user's), then US, whose
        // catalog carries previews the SA store often lacks.
        outer: for title in ordered {
            for country in ["SA", "US"] {
                if Task.isCancelled { break outer }
                found = await iTunesSearch(
                    term: title, year: year,
                    isSeries: isSeries, country: country)
                if found != nil { break outer }
            }
        }
        if iTunesCache.count > 60 {
            let oldest = iTunesCache.sorted {
                $0.value.at < $1.value.at
            }.prefix(30).map(\.key)
            for stale in oldest {
                iTunesCache.removeValue(forKey: stale)
            }
        }
        if !Task.isCancelled {
            iTunesCache[key] = (found, Date())
        }
        return found
    }

    private static func iTunesSearch(
        term: String, year: Int?, isSeries: Bool,
        country: String
    ) async -> AddonStream? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "itunes.apple.com"
        components.path = "/search"
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: country),
            URLQueryItem(name: "media",
                         value: isSeries ? "tvShow" : "movie"),
            URLQueryItem(name: "entity",
                         value: isSeries ? "tvEpisode" : "movie"),
            URLQueryItem(name: "limit", value: "25"),
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await BoundedHTTP.data(
                for: request, limit: 1_000_000),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
              let results = json["results"]
                as? [[String: Any]]
        else { return nil }
        func normalized(_ text: String) -> String {
            text.folding(
                    options: [.diacriticInsensitive,
                              .caseInsensitive],
                    locale: Locale(identifier: "en_US"))
                .components(separatedBy:
                    CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        let wanted = normalized(term)
        var best: (score: Int, stream: AddonStream)?
        for entry in results.prefix(25) {
            guard let preview = entry["previewUrl"] as? String,
                  let parsed = URL(string: preview),
                  parsed.scheme?.lowercased() == "https",
                  let host = parsed.host?.lowercased(),
                  host.hasSuffix(".itunes.apple.com")
                    || host.hasSuffix(".mzstatic.com")
                    || host.hasSuffix(".apple.com")
            else { continue }
            // Movies match on trackName; TV episodes carry
            // the show in collectionName (trackName is the
            // episode). Exact title, or title + season suffix
            // ("… , Season 1"). Anything looser risks playing
            // a different work's clip.
            let names = [entry["collectionName"] as? String,
                         entry["trackName"] as? String]
                .compactMap { $0 }
            guard let name = names.first else { continue }
            var score: Int?
            for candidateName in names {
                let candidate = normalized(candidateName)
                if candidate == wanted {
                    score = 0
                    break
                }
                if isSeries,
                   candidate.hasPrefix(wanted + " season") {
                    score = 1
                }
            }
            guard var score else { continue }
            if isSeries {
                // Prefer the first season's first episode;
                // later episodes still count as a preview of
                // the show, just ranked lower. An episode
                // predating the show's year is a different
                // same-named show.
                let season = (entry["seasonNumber"]
                    as? NSNumber)?.intValue ?? 1
                let track = (entry["trackNumber"]
                    as? NSNumber)?.intValue ?? 1
                score += min(max(season - 1, 0), 3)
                if track > 1 { score += 1 }
                if let year,
                   let release = entry["releaseDate"]
                       as? String,
                   let entryYear = Int(release.prefix(4)),
                   entryYear < year - 1 {
                    score += 5
                }
            } else if let year,
                      let release = entry["releaseDate"]
                          as? String,
                      let entryYear = Int(release.prefix(4)),
                      entryYear != year {
                score += 5
            }
            let stream = AddonStream(
                name: "Apple",
                title: "\(name) — Preview (30s)",
                url: preview)
            if best == nil || score < (best?.score ?? .max) {
                best = (score, stream)
            }
        }
        // A year-mismatched exact title is a different work
        // until proven otherwise: only accept it when no year
        // was known to check against.
        if let best,
           year == nil || best.score < (isSeries ? 6 : 5) {
            return best.stream
        }
        return nil
    }
}
