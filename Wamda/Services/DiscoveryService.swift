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

    /// Trailer links that already failed in AVPlayer
    /// (build 44): hashed URL -> failure time. A marked
    /// link is rejected by isDirectTrailer for 30 minutes
    /// so focus resting on the same poster again does not
    /// retry the same dead link every time; the caches
    /// holding it are evicted on marking so the next
    /// lookup can pick a different candidate. Hashes
    /// only, never the URL itself. Lock-guarded:
    /// isDirectTrailer runs inside task groups.
    private static let failedTrailerLock = NSLock()
    nonisolated(unsafe) private static var failedTrailerAt:
        [String: Date] = [:]

    private static func trailerURLHash(_ urlString: String)
        -> String {
        SHA256.hash(data: Data(urlString.trimmingCharacters(
            in: .whitespacesAndNewlines).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func isTrailerPlaybackFailed(_ urlString: String)
        -> Bool {
        let hash = trailerURLHash(urlString)
        return failedTrailerLock.withLock {
            guard let at = failedTrailerAt[hash] else {
                return false
            }
            if Date().timeIntervalSince(at) >= 1_800 {
                failedTrailerAt.removeValue(forKey: hash)
                return false
            }
            return true
        }
    }

    /// Mark a trailer link whose playback just failed
    /// (called by the focus-preview player). Evicts every
    /// cached trailer entry holding that link.
    static func markTrailerPlaybackFailed(url: URL) {
        let urlString = url.absoluteString
        failedTrailerLock.withLock {
            if failedTrailerAt.count > 80 {
                failedTrailerAt.removeAll()
            }
            failedTrailerAt[trailerURLHash(urlString)] = Date()
        }
        Task { @MainActor in
            trailerCache = trailerCache.filter {
                $0.value.stream?.url != urlString
            }
            TrailerService.evictCachedTrailer(urlString)
            TrailerService.notePlaybackFailure()
        }
    }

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
    /// watch pages and .html links, which AVPlayer fails
    /// on silently — the preview "started" as a black
    /// rectangle. Same rule as DetailView. Build 43:
    /// YouTube extraction is deleted entirely, so an
    /// extracted-file host (…googlevideo.com) is rejected
    /// too; only add-on direct links (a Vimeo *file* host
    /// among them) and the iTunes preview play.
    static func isDirectTrailer(_ stream: AddonStream) -> Bool {
        guard stream.isPlayable, let urlString = stream.url,
              let url = URL(string: urlString.trimmingCharacters(
                in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return false }
        if host.contains("youtube.") || host == "youtu.be"
            || host == "googlevideo.com"
            || host.hasSuffix(".googlevideo.com")
            || host == "vimeo.com"
            || host.hasSuffix(".vimeo.com") {
            return false
        }
        let path = url.path.lowercased()
        if path.hasSuffix(".html") || path.hasSuffix(".htm") {
            return false
        }
        // Containers AVPlayer cannot play (build 44): an
        // .mkv/.avi/… trailer link only ever failed as a
        // black rectangle. No extension (CDN links) stays
        // allowed — unknown is not proof of unplayable.
        let unplayable: Set<String> = [
            "mkv", "avi", "wmv", "flv", "webm", "ts", "m2ts",
            "mpg", "mpeg", "vob", "asf", "rm", "rmvb",
            "divx", "ogv", "f4v", "swf",
        ]
        if unplayable.contains(url.pathExtension.lowercased()) {
            return false
        }
        // A link that already failed in the player is not
        // retried on every focus (30-minute mark).
        return !isTrailerPlaybackFailed(urlString)
    }

    /// Trailer-kind rank from a stream's labels:
    /// Official Trailer (0) > Trailer (1) > Teaser (2) >
    /// Clip/Featurette/Spot/… (3). An unlabelled add-on
    /// trailerStream counts as a trailer (1) — that is
    /// what the field means — but a stream LABELLED
    /// clip/teaser can never outrank an official full
    /// trailer among the add-on direct links.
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

    /// Build 49 strict trailer identity: an add-on meta's
    /// trailerStreams are trusted ONLY when the returned
    /// meta IS the requested work — exact id echo, or the
    /// same IMDb id. A meta answering a different work
    /// (Breaking Bad focus played a comedy series'
    /// trailer) is rejected whole: its streams AND its
    /// name/year never feed the iTunes spelling list.
    /// Id-less answers must match name exactly and year
    /// within one. Anything unproven = no trailer, never
    /// another work's trailer.
    static func trailerMetaMatches(
        _ detail: MetaDetail, requestedID: String,
        expectedIMDbID: String?, expectedName: String,
        expectedYear: Int?
    ) -> Bool {
        if !requestedID.isEmpty, detail.id == requestedID {
            return true
        }
        if let returned = detail.resolvedIMDbID,
           let expected = expectedIMDbID {
            return returned == expected
        }
        guard detail.id.isEmpty else { return false }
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
        guard normalized(detail.name)
                == normalized(expectedName),
              !normalized(expectedName).isEmpty
        else { return false }
        if let expectedYear, let year = detail.year?.value {
            return abs(year - expectedYear) <= 1
        }
        return true
    }

    /// Where a focus preview will play (build 46).
    /// The surface decides the quality floor: build 45
    /// applied the banner floor to the shared lookup,
    /// which killed poster previews too (series iTunes
    /// rejected outright, diag fail=itunesnomatch, the
    /// poster never expanded). Now: `.posterCard` is
    /// the contained expanded card — iTunes 30-second
    /// preview (series AND movie) and explicit
    /// sub-720p official trailers may play there, at
    /// card size, never stretched. `.banner` is the
    /// full-screen hero — official/high-quality add-on
    /// trailer only, no iTunes, no low-res. `.detail`
    /// is the explicit trailer press (its standalone/
    /// Debrid phases run before its own iTunes last
    /// resort, so it opts out of the fallback here).
    /// A labelled clip/featurette/spot/promo (rank 3)
    /// is rejected on EVERY surface.
    enum TrailerPreviewSurface {
        case posterCard, banner, detail
    }

    /// Playable trailer for a catalog item (build 43):
    /// add-on direct links first, official full trailer
    /// priority among them (kind, then quality); the
    /// iTunes 30-second preview is the fallback when
    /// `includeITunesFallback` AND the surface is the
    /// contained poster card. No YouTube extraction,
    /// no TMDB/KinoCheck video lookup.
    /// Hits cache 30 min; misses only 5 min (build 44:
    /// a 30-minute negative cache kept a title trailer-
    /// less long after an add-on/token change that the
    /// cache key cannot see). The key carries the display
    /// title tried; the iTunes cache key carries every
    /// title spelling actually searched.
    @MainActor
    static func directTrailer(
        for preview: MetaPreview, store: AppStore,
        includeITunesFallback: Bool = true,
        surface: TrailerPreviewSurface = .posterCard
    ) async -> AddonStream? {
        let mode = store.settings.focusPreviewMode
        let delay = store.settings.trailerPreviewDelay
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
            + "|itunes:\(includeITunesFallback)"
            // Surface in the key: a poster-card iTunes hit
            // must never serve the banner, and a banner
            // quality-floor miss must never block the
            // contained poster preview (build 46).
            + "|surface:\(surface)"
            + "|title:\(preview.name)|strict49"
        if let cached = trailerCache[key] {
            let ttl: TimeInterval = cached.stream == nil
                ? 300 : 1_800
            if Date().timeIntervalSince(cached.at) < ttl,
               cached.stream.map(Self.isDirectTrailer) ?? true {
                TrailerService.noteDiag(
                    mode: mode, delay: delay, source: "cache",
                    result: cached.stream == nil
                        ? "fail=negcache" : "ok")
                return cached.stream
            }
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
        // Add-on metas in parallel; every direct
        // trailerStream is kept for ranking (not just the
        // first candidate's best). A ytId-only entry is
        // metadata only (proof a trailer exists on
        // YouTube) — it never plays and never blocks the
        // iTunes fallback. The meta's own name/year ride
        // along (build 44): the English meta name is the
        // first iTunes spelling tried, instead of being
        // discarded while only the (often Arabic) display
        // title was searched.
        let results = await withTaskGroup(
            of: (Int, [AddonStream], Bool, String?, Int?).self
        ) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    // Lightweight single-request meta: the
                    // full Arabic-retry chain outlived the
                    // dwell delay (see AddonClient).
                    let fetched = await client.trailerMeta(
                        addon: candidate.addon,
                        type: preview.type, id: candidate.id)
                    // Build 49: identity gate — a meta for
                    // a different work contributes nothing.
                    let detail = fetched.flatMap { meta in
                        Self.trailerMetaMatches(
                            meta, requestedID: candidate.id,
                            expectedIMDbID:
                                preview.resolvedIMDbID,
                            expectedName: preview.name,
                            expectedYear: preview.yearValue)
                            ? meta : nil
                    }
                    let streams = detail?.trailerStreams ?? []
                    let direct = streams
                        .filter { Self.isDirectTrailer($0) }
                    let hasYTID = streams.contains {
                        !($0.ytId?.isEmpty ?? true)
                    }
                    return (index, direct, hasYTID,
                            detail?.name,
                            detail?.year?.value)
                }
            }
            var collected:
                [(Int, [AddonStream], Bool, String?, Int?)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        // Best add-on stream: kind rank (official full
        // trailer first), then source add-on first, then
        // resolution hint.
        var addonBest: (stream: AddonStream, rank: Int)?
        var sawYTIDOnly = false
        var metaNames: [String] = []
        var metaYear: Int?
        for (_, streams, hasYTID, name, year) in results {
            if hasYTID { sawYTIDOnly = true }
            if let name, !name.isEmpty,
               !metaNames.contains(name) {
                metaNames.append(name)
            }
            if metaYear == nil { metaYear = year }
            for stream in streams {
                let rank = Self.trailerLabelRank(stream)
                // A labelled clip / featurette / spot /
                // promo is a trivial scene, not a
                // preview — never play it anywhere
                // (build 45, kept). Explicit sub-720p is
                // below the BANNER quality floor only
                // (build 46): inside the contained
                // expanded poster card it is not
                // stretched, so it may play there; the
                // full-screen banner rejects it.
                guard rank <= 2,
                      surface != .banner
                        || Self.trailerQualityRank(stream) != 1
                else { continue }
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
        var found = addonBest?.stream
        var source = "addon"
        var failCode = sawYTIDOnly ? "fail=ytidonly"
            : "fail=noaddon"
        if found == nil {
            TrailerService.logDiagnostic(
                sawYTIDOnly
                    ? "poster-preview: addon ytId metadata only, no direct link"
                    : "poster-preview: no addon direct trailer")
            // iTunes ONLY inside the contained expanded
            // poster card (build 46) — never stretched
            // across the full-screen banner/detail hover.
            if includeITunesFallback,
               surface == .posterCard, !Task.isCancelled {
                // Multi-title iTunes search (build 44):
                // meta English name first, then TMDB
                // English/original titles, display title
                // last — an Arabic display title alone
                // almost never matches the iTunes catalog.
                var titles = metaNames.filter {
                    !TrailerService.containsArabic($0)
                }
                titles += await tmdbTrailerTitles(
                    for: preview)
                titles += metaNames.filter {
                    TrailerService.containsArabic($0)
                }
                titles.append(preview.name)
                found = await TrailerService.iTunesPreview(
                    titles: titles,
                    year: preview.yearValue ?? metaYear,
                    type: preview.type, forPreview: true)
                source = "itunes"
                if found == nil {
                    failCode = "fail=itunesnomatch"
                    TrailerService.logDiagnostic(
                        "poster-preview: itunes fallback no match")
                }
            }
        }
        if let candidate = found,
           !Self.isDirectTrailer(candidate) {
            TrailerService.logDiagnostic(
                "poster-preview: candidate rejected as non-direct")
            found = nil
            failCode = "fail=nondirect"
        }
        TrailerService.noteDiag(
            mode: mode, delay: delay,
            source: found == nil && !includeITunesFallback
                ? "addon" : source,
            result: found == nil ? failCode : "ok")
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

    /// TMDB English + original titles for the iTunes
    /// fallback spelling list (user token only, existing
    /// Keychain plumbing; no token / no mapping = []).
    /// Titles only — never a TMDB video lookup.
    private static func tmdbTrailerTitles(
        for preview: MetaPreview) async -> [String] {
        guard let token = tmdbToken() else { return [] }
        let type = AddonResource.canonicalType(preview.type)
        let lookupID = preview.id.hasPrefix("tmdb:")
            || normalizedIMDbID(preview.id) != nil
            ? preview.id
            : (preview.resolvedIMDbID ?? preview.id)
        guard let tmdbID = await resolveTMDBID(
            metaID: lookupID, type: type, token: token),
              let json = await tmdbGET(
                path: "/\(type == "series" ? "tv" : "movie")"
                    + "/\(tmdbID)",
                token: token, language: "en-US")
        else { return [] }
        var titles: [String] = []
        for field in ["title", "name",
                      "original_title", "original_name"] {
            if let title = json[field] as? String,
               !title.isEmpty, !titles.contains(title) {
                titles.append(String(title.prefix(300)))
            }
        }
        return titles
    }

    /// Resolution rank from a trailer's title/name
    /// (2160p/4K > 1080p > 720p > 480p > unknown).
    private static func trailerQualityRank(
        _ stream: AddonStream) -> Int {
        let text = ((stream.title ?? "") + " "
            + (stream.name ?? "") + " "
            + (stream.url ?? "")).lowercased()
        if text.contains("2160") || text.contains("4k") {
            return 5
        }
        if text.contains("1440") { return 4 }
        if text.contains("1080") { return 3 }
        if text.contains("720") { return 2 }
        if text.contains("576") || text.contains("540")
            || text.contains("480") || text.contains("360")
            || text.contains("240") {
            return 1
        }
        return 0
    }

    /// Quality floor for the full-screen banner (build
    /// 45, kept in build 46): never upscale a low-res
    /// clip across 1920pt. The iTunes 30-second preview
    /// (low resolution by construction, series or
    /// movie), explicit sub-720p links and labelled
    /// clip/featurette/spot/promo stay off the banner
    /// — the static backdrop shows instead. An
    /// unlabelled add-on direct trailer (CDN link, no
    /// resolution token) is allowed: unknown is not
    /// proof of low quality, and official trailers
    /// from add-ons are the preferred source. The
    /// contained poster card is the one surface where
    /// the iTunes preview may play.
    static func isBannerQualityPreview(
        _ stream: AddonStream) -> Bool {
        if stream.name == "Apple" { return false }
        if trailerLabelRank(stream) > 2 { return false }
        let quality = trailerQualityRank(stream)
        return quality == 0 || quality >= 2
    }

    // MARK: TMDB plumbing (user token, Keychain only)

    static func tmdbToken() -> String? {
        guard let token = KeychainStore.load(
                KeychainStore.Keys.tmdbToken),
              !token.isEmpty else { return nil }
        return token
    }

    /// TMDB artwork for a title whose add-on poster is
    /// missing/broken (build 46, item 6: 'The Institute'
    /// showed the icon+name placeholder). PosterCard's
    /// chain is add-on poster -> this TMDB poster ->
    /// backdrop (fill-cropped) -> placeholder last.
    /// Existing token plumbing only (Keychain, tmdb:/tt
    /// mapping via resolveTMDBID); no token / no mapping
    /// / anime namespace = (nil, nil), uncached when
    /// there is no token so saving one takes effect on
    /// the next card. Hits cache 24 h (artwork is
    /// stable), misses only 5 min so a transient TMDB/
    /// network failure cannot pin the placeholder; the
    /// key carries a token fingerprint.
    @MainActor
    private static var tmdbArtworkCache:
        [String: (poster: String?, backdrop: String?,
                  at: Date)] = [:]

    @MainActor
    static func tmdbArtworkFallback(
        for preview: MetaPreview
    ) async -> (poster: String?, backdrop: String?) {
        let type = AddonResource.canonicalType(preview.type)
        guard type == "series" || type == "movie",
              let token = tmdbToken() else {
            return (nil, nil)
        }
        let fingerprint = SHA256.hash(
            data: Data(token.utf8)).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(type)|\(preview.id)"
            + "|\(preview.resolvedIMDbID ?? "")"
            + "|\(fingerprint)"
        if let cached = tmdbArtworkCache[key] {
            let hit = cached.poster != nil
                || cached.backdrop != nil
            let ttl: TimeInterval = hit ? 86_400 : 300
            if Date().timeIntervalSince(cached.at) < ttl {
                return (cached.poster, cached.backdrop)
            }
        }
        let lookupID = preview.id.hasPrefix("tmdb:")
            || normalizedIMDbID(preview.id) != nil
            ? preview.id
            : (preview.resolvedIMDbID ?? preview.id)
        var poster: String?
        var backdrop: String?
        if let tmdbID = await resolveTMDBID(
            metaID: lookupID, type: type, token: token),
           let json = await tmdbGET(
            path: "/\(type == "series" ? "tv" : "movie")"
                + "/\(tmdbID)",
            token: token) {
            poster = imageURL(
                json["poster_path"] as? String, size: "w500")
            backdrop = imageURL(
                json["backdrop_path"] as? String,
                size: "w780")
        }
        if !Task.isCancelled {
            if tmdbArtworkCache.count > 300 {
                let oldest = tmdbArtworkCache.sorted {
                    $0.value.at < $1.value.at
                }.prefix(150).map(\.key)
                for stale in oldest {
                    tmdbArtworkCache.removeValue(forKey: stale)
                }
            }
            tmdbArtworkCache[key] = (poster, backdrop, Date())
        }
        return (poster, backdrop)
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


    /// Arabic episode overviews from TMDB, keyed
    /// "sNeN". Only Arabic text is kept/cached.
    static func arabicEpisodeOverviews(
        metaID: String, type: String, imdbID: String?,
        seasons: [Int]
    ) async -> [String: String] {
        guard AddonResource.canonicalType(type) == "series",
              let token = tmdbToken() else { return [:] }
        let wanted = Array(Set(seasons.filter {
            (0...100).contains($0)
        })).sorted()
        guard !wanted.isEmpty else { return [:] }
        let fingerprint = SHA256.hash(
            data: Data(token.utf8)).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let key = "series|\(metaID)|\(imdbID ?? "")|\(fingerprint)"
        let defaultsKey = "wamda.arabicEpisodeOverviews.v1"
        var entries: [String: SeasonPosterEntry] = [:]
        if let data = UserDefaults.standard.data(
            forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(
            [String: SeasonPosterEntry].self, from: data) {
            entries = decoded
        }
        if let entry = entries[key] {
            let age = Date().timeIntervalSince1970
                - entry.fetchedAt
            let ttl: Double = entry.posters.isEmpty
                ? 86_400 : 30 * 86_400
            if age < ttl { return entry.posters }
        }
        let lookupID = metaID.hasPrefix("tmdb:")
            || normalizedIMDbID(metaID) != nil
            ? metaID : (imdbID ?? metaID)
        guard let tmdbID = await resolveTMDBID(
            metaID: lookupID, type: "series", token: token)
        else { return entries[key]?.posters ?? [:] }
        var result: [String: String] = [:]
        for season in wanted.prefix(12) {
            guard let json = await tmdbGET(
                path: "/tv/\(tmdbID)/season/\(season)",
                token: token, language: "ar-SA"),
                  let episodes = json["episodes"]
                    as? [[String: Any]] else { continue }
            for episode in episodes {
                guard let number = (episode["episode_number"]
                        as? NSNumber)?.intValue,
                      (0...1000).contains(number),
                      let overview = episode["overview"]
                        as? String else { continue }
                let text = overview.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                guard !text.isEmpty,
                      text.unicodeScalars.contains(where: {
                          (0x0600...0x06FF).contains(
                              $0.value)
                      }) else { continue }
                result["s\(season)e\(number)"] =
                    String(text.prefix(2_000))
            }
        }
        if entries.count > 200 { entries.removeAll() }
        entries[key] = SeasonPosterEntry(
            posters: result,
            fetchedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        return result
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
    /// Known runtime only. Nil = unknown; the time filter
    /// then uses a stated assumption for eligibility, but
    /// the card must never present it as a fact.
    var runtimeMinutes: Int?
    var isInMyList: Bool
    var id: String { preview.typeScopedID }
    var runtimeIsAssumed: Bool { runtimeMinutes == nil }
}

/// Why tonight found nothing — the empty card names the
/// actual cause instead of one generic "no match".
enum TonightEmptyReason {
    /// Catalog pool has not loaded yet (or TMDB rows
    /// failed) — retrying in a moment may work.
    case poolNotLoaded
    /// No enabled add-ons, no list, no TMDB token: there
    /// is literally nothing to suggest from.
    case noAddons
    /// Everything in the pool is watched/finished or in
    /// أكمل المشاهدة.
    case allWatchedOrInProgress
    /// Titles matched, but Arabic subtitles could not be
    /// verified for any of them (incl. verification
    /// timeout) — not the same as "none have Arabic".
    case subtitlesUnverified
    /// Real pool, real filters, zero matches.
    case noMatch
}

struct TonightResult {
    var candidates: [TonightCandidate]
    var emptyReason: TonightEmptyReason?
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

    /// Build 43 «وش أشوف الليلة» engine. Pool: tonight's
    /// OWN catalog pool (`tonightCatalogItems` — no
    /// backdrop requirement, cap 240, never the screensaver
    /// pool) + قائمتي + TMDB trending/popular rows when a
    /// token exists. Watched/finished and أكمل المشاهدة
    /// titles are excluded across every identity form
    /// (tt / tmdb: / episode forms / separate imdb_id).
    /// Kids filtering applies to every source including
    /// قائمتي, and horror-genre titles never reach a kids
    /// profile. «ترجمة عربية» verifies progressively in
    /// batches beyond the old first-14 cap, under an
    /// overall timeout, so the button can never spin
    /// forever. Empty results name their cause.
    @MainActor
    static func tonightCandidates(
        store: AppStore, mood: TonightMood,
        time: TonightTime, type: TonightType,
        conditions: Set<TonightCondition>
    ) async -> TonightResult {
        let isKids = store.activeProfile.isKidsProfile
        let myList = store.myListItems
        let myListIDs = Set(myList.map(\.metaID))
        let catalogPool = store.kidsFiltered(
            store.tonightCatalogItems)
        let tmdbRows = await tonightTMDBRows(store: store)
        if Task.isCancelled {
            return TonightResult(candidates: [],
                                 emptyReason: .noMatch)
        }
        if catalogPool.isEmpty, myList.isEmpty,
           tmdbRows.isEmpty {
            let nothingToSuggestFrom =
                store.enabledAddons.isEmpty
                && tmdbToken() == nil
            return TonightResult(
                candidates: [],
                emptyReason: nothingToSuggestFrom
                    ? .noAddons : .poolNotLoaded)
        }
        var byKey: [String: TonightCandidate] = [:]
        var order: [String] = []
        func ingest(_ candidate: TonightCandidate) {
            let key = candidate.preview.typeScopedID
            if var existing = byKey[key] {
                // Merge copies: fill whatever one source
                // lacks (runtime/genres/artwork/cert/ids).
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
                if existing.preview.poster == nil {
                    existing.preview.poster =
                        candidate.preview.poster
                }
                if existing.preview.background == nil {
                    existing.preview.background =
                        candidate.preview.background
                }
                if existing.preview.certification == nil {
                    existing.preview.certification =
                        candidate.preview.certification
                }
                if existing.preview.imdbID == nil {
                    existing.preview.imdbID =
                        candidate.preview.imdbID
                }
                if existing.preview.runtime == nil {
                    existing.preview.runtime =
                        candidate.preview.runtime
                    if existing.runtimeMinutes == nil {
                        existing.runtimeMinutes =
                            runtimeMinutes(
                                from: candidate.preview.runtime)
                    }
                }
                existing.isInMyList = existing.isInMyList
                    || candidate.isInMyList
                byKey[key] = existing
                return
            }
            byKey[key] = candidate
            order.append(key)
        }
        for item in catalogPool + tmdbRows {
            ingest(TonightCandidate(
                preview: item,
                runtimeMinutes: runtimeMinutes(
                    from: item.runtime),
                isInMyList: myListIDs.contains(item.id)
                    || (item.resolvedIMDbID.map(
                        myListIDs.contains) ?? false)))
        }
        for item in myList {
            // Kids filter applies to قائمتي too (build 43):
            // a list title the catalog copy marks over the
            // kids limit is dropped at scoring via the
            // merged certification; the preview built here
            // is filtered the same way as catalog items.
            let preview = MetaPreview(
                id: item.metaID, type: item.type,
                name: item.name, poster: item.poster,
                background: item.background,
                description: item.overview,
                releaseInfo: item.year.map(String.init),
                imdbRating: item.rating.map(
                    FlexibleDouble.init(value:)),
                genres: item.genres,
                imdbID: item.imdbID)
            guard store.kidsAllows(preview) else { continue }
            ingest(TonightCandidate(
                preview: preview,
                runtimeMinutes: item.runtimeMinutes,
                isInMyList: true))
        }
        let excluded = tonightExcludedTokens(store: store)
        let currentYear = Calendar.current.component(
            .year, from: Date())
        var poolCount = 0
        var afterExclusionCount = 0
        var scored: [(score: Double, candidate: TonightCandidate)]
            = []
        for key in order {
            guard let candidate = byKey[key] else { continue }
            let preview = candidate.preview
            guard type.accepts(type: preview.type)
            else { continue }
            poolCount += 1
            // Kids gate on the MERGED copy (certification
            // may have arrived from the catalog twin of a
            // قائمتي item), plus horror never for kids.
            guard store.kidsAllows(preview) else { continue }
            let genres = (preview.genres ?? [])
                .map { $0.lowercased() }
            if isKids, genres.contains(where: {
                $0.contains("horror") || $0.contains("رعب")
            }) { continue }
            // Watched/finished + continue-watching, every
            // identity form.
            let tokens = tonightTokens(
                id: preview.id, imdbID: preview.imdbID,
                type: preview.type)
            guard tokens.isDisjoint(with: excluded),
                  !store.isWatched(
                    videoID: preview.id,
                    metaID: preview.imdbID,
                    type: AddonResource.canonicalType(
                        preview.type))
            else { continue }
            afterExclusionCount += 1
            let isSeries = TonightType.series
                .accepts(type: preview.type)
            // Unknown runtime: eligibility uses an explicit
            // assumption (series episode ~45, movie ~110);
            // `runtimeMinutes` stays nil so the card can be
            // honest that the duration is unknown.
            let runtimeForFilter = candidate.runtimeMinutes
                ?? (isSeries ? 45 : 110)
            guard time.accepts(
                runtimeMinutes: runtimeForFilter,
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
            if candidate.runtimeMinutes != nil { score += 2 }
            // Shuffle inside similar scores so «اقتراح ثاني»
            // and re-asking feel alive, best still first-ish.
            score += Double.random(in: 0...22)
            scored.append((score, candidate))
        }
        var ranked = scored
            .sorted { $0.score > $1.score }
            .map(\.candidate)
        if conditions.contains(.arabicSubtitles),
           !ranked.isEmpty {
            ranked = await verifyArabicSubtitles(
                ranked: ranked, store: store)
            if ranked.isEmpty {
                return TonightResult(
                    candidates: [],
                    emptyReason: .subtitlesUnverified)
            }
        }
        let result = Array(ranked.prefix(40))
        if result.isEmpty {
            let reason: TonightEmptyReason =
                poolCount > 0 && afterExclusionCount == 0
                ? .allWatchedOrInProgress : .noMatch
            return TonightResult(candidates: [],
                                 emptyReason: reason)
        }
        return TonightResult(candidates: result,
                             emptyReason: nil)
    }

    /// Progressive Arabic-subtitle verification (build
    /// 43): batches of 7 in ranked order, well beyond the
    /// old first-14 cap, stopping once 10 verified titles
    /// are in hand, 42 candidates were probed, or the
    /// 25-second overall deadline passes — whichever comes
    /// first. A batch that outlives the deadline is
    /// cancelled and counts as unverified, never as a
    /// hang: the suggest button always comes back.
    @MainActor
    private static func verifyArabicSubtitles(
        ranked: [TonightCandidate], store: AppStore
    ) async -> [TonightCandidate] {
        let deadline = Date().addingTimeInterval(25)
        var verified: [TonightCandidate] = []
        var probed = 0
        var index = 0
        while index < ranked.count, verified.count < 10,
              probed < 42, !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            let batch = Array(
                ranked[index..<min(index + 7, ranked.count)])
            index += batch.count
            probed += batch.count
            let flags = await withTaskGroup(
                of: [Int: Bool]?.self
            ) { group in
                group.addTask { @MainActor in
                    var result: [Int: Bool] = [:]
                    await withTaskGroup(
                        of: (Int, Bool).self
                    ) { inner in
                        for (offset, candidate)
                            in batch.enumerated() {
                            inner.addTask { @MainActor in
                                var videoIDs =
                                    [candidate.preview.id]
                                if let imdb =
                                    candidate.preview
                                        .resolvedIMDbID,
                                   imdb != candidate.preview.id {
                                    videoIDs.append(imdb)
                                }
                                if TonightType.series.accepts(
                                    type: candidate.preview
                                        .type),
                                   let imdb = candidate
                                       .preview.resolvedIMDbID {
                                    // Series subtitles key
                                    // by episode: probe S1E1.
                                    videoIDs.append(
                                        imdb + ":1:1")
                                }
                                let available = await
                                    arabicSubtitlesAvailable(
                                        store: store,
                                        type: candidate.preview
                                            .type,
                                        videoIDs: videoIDs)
                                return (offset, available)
                            }
                        }
                        for await (offset, available)
                            in inner {
                            result[offset] = available
                        }
                    }
                    return result
                }
                group.addTask {
                    try? await Task.sleep(
                        nanoseconds: UInt64(
                            max(remaining, 0.1)
                                * 1_000_000_000))
                    return nil
                }
                // First finisher wins; the loser is
                // cancelled (a hung add-on sweep must not
                // hold the picker hostage).
                var outcome: [Int: Bool]?
                for await value in group {
                    outcome = value
                    group.cancelAll()
                    break
                }
                return outcome ?? [:]
            }
            for (offset, candidate) in batch.enumerated()
            where flags[offset] == true {
                verified.append(candidate)
            }
        }
        return verified
    }

    /// TMDB rows for tonight (token only, never kids —
    /// same gate as Home's TMDB content): trending this
    /// week + popular, series and movies. Genres are
    /// mapped from genre_ids so mood filtering works on
    /// these rows exactly like catalog rows.
    @MainActor
    private static func tonightTMDBRows(
        store: AppStore) async -> [MetaPreview] {
        guard !store.activeProfile.isKidsProfile,
              let token = tmdbToken() else { return [] }
        let arabic = store.settings.language == .arabic
        let language = arabic ? "ar-SA" : "en-US"
        let jobs: [(path: String, type: String)] = [
            ("/trending/tv/week?page=1", "series"),
            ("/trending/movie/week?page=1", "movie"),
            ("/discover/tv?sort_by=popularity.desc"
                + "&vote_count.gte=200"
                + "&include_adult=false&page=1", "series"),
            ("/discover/movie?sort_by=popularity.desc"
                + "&vote_count.gte=300"
                + "&include_adult=false&page=1", "movie"),
        ]
        var collected: [MetaPreview] = []
        await withTaskGroup(of: [MetaPreview].self) { group in
            for job in jobs {
                group.addTask {
                    guard let json = await tmdbGET(
                            path: job.path, token: token,
                            language: language),
                          let results = json["results"]
                            as? [[String: Any]]
                    else { return [] }
                    return results.compactMap { object in
                        if let mediaType = object["media_type"]
                            as? String,
                           mediaType != "tv",
                           mediaType != "movie" {
                            return nil
                        }
                        guard var preview = tmdbPreview(
                                object, type: job.type)
                        else { return nil }
                        let genreIDs =
                            (object["genre_ids"]
                                as? [NSNumber])?
                            .map(\.intValue) ?? []
                        preview.genres = tonightGenreNames(
                            genreIDs, arabic: arabic)
                        return preview
                    }
                }
            }
            for await items in group {
                collected.append(contentsOf: items)
            }
        }
        return collected.deduplicatedByTypeScopedID(limit: 120)
    }

    private static func tonightGenreNames(
        _ ids: [Int], arabic: Bool) -> [String]? {
        let english: [Int: String] = [
            28: "Action", 12: "Adventure",
            16: "Animation", 35: "Comedy", 80: "Crime",
            99: "Documentary", 18: "Drama",
            10751: "Family", 14: "Fantasy",
            36: "History", 27: "Horror", 10402: "Music",
            9648: "Mystery", 10749: "Romance",
            878: "Sci-Fi", 10770: "TV Movie",
            53: "Thriller", 10752: "War", 37: "Western",
            10759: "Action & Adventure", 10762: "Kids",
            10763: "News", 10764: "Reality",
            10765: "Sci-Fi & Fantasy", 10766: "Soap",
            10767: "Talk", 10768: "War & Politics",
        ]
        let arabicNames: [Int: String] = [
            28: "أكشن", 12: "مغامرة", 16: "أنيميشن",
            35: "كوميديا", 80: "جريمة", 99: "وثائقي",
            18: "دراما", 10751: "عائلي", 14: "خيال",
            36: "تاريخي", 27: "رعب", 10402: "موسيقى",
            9648: "غموض", 10749: "رومانسي",
            878: "خيال علمي", 10770: "فيلم تلفزيوني",
            53: "إثارة", 10752: "حرب", 37: "غربي",
            10759: "أكشن ومغامرة", 10762: "أطفال",
            10763: "أخبار", 10764: "واقعي",
            10765: "خيال علمي وخيال",
            10766: "دراما يومية", 10767: "حواري",
            10768: "حرب وسياسة",
        ]
        let names = ids.compactMap {
            (arabic ? arabicNames : english)[$0]
        }
        return names.isEmpty ? nil : Array(names.prefix(4))
    }

    /// Identity tokens for one title/episode id in every
    /// spelling the app stores: raw id (type-scoped), IMDb
    /// (bare — one IMDb id is one work), TMDB numeric
    /// (type-scoped — movie/series share the number space),
    /// and episode forms reduced to their title. Two
    /// titles are the same work iff their token sets meet.
    private static func tonightTokens(
        id: String, imdbID: String?, type: String
    ) -> Set<String> {
        var tokens: Set<String> = []
        let canonical = AddonResource.canonicalType(type)
        func add(_ raw: String, scopedType: String?) {
            let value = raw.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
            guard !value.isEmpty else { return }
            if let scopedType {
                tokens.insert(scopedType + "|" + value)
            }
            if let imdb = TraktIdentity.normalizedIMDb(value) {
                tokens.insert("imdb|" + imdb)
            }
            if let tmdb = TraktIdentity.normalizedTMDB(value),
               let scopedType {
                tokens.insert(
                    scopedType + "|tmdb:" + String(tmdb))
            }
            // Episode form tt…:S:E / tmdb:…:S:E reduces to
            // its title tokens (series-scoped for TMDB).
            let parts = value.split(separator: ":")
                .map(String.init)
            if parts.count >= 3,
               Int(parts[parts.count - 2]) != nil,
               Int(parts[parts.count - 1]) != nil {
                let base = parts.dropLast(2)
                    .joined(separator: ":")
                if let imdb = TraktIdentity
                    .normalizedIMDb(base) {
                    tokens.insert("imdb|" + imdb)
                }
                if let tmdb = TraktIdentity
                    .normalizedTMDB(base) {
                    tokens.insert(
                        "series|tmdb:" + String(tmdb))
                }
                tokens.insert("series|" + base)
            }
        }
        add(id, scopedType: canonical)
        if let imdbID { add(imdbID, scopedType: canonical) }
        return tokens
    }

    /// Tokens of everything watched/finished or in أكمل
    /// المشاهدة for the active profile: watched ids,
    /// continue items (meta + video forms), saved progress
    /// keys, and hidden-continue keys.
    @MainActor
    private static func tonightExcludedTokens(
        store: AppStore) -> Set<String> {
        let profile = store.activeProfile
        var tokens: Set<String> = []
        for videoID in profile.watchedVideoIDs {
            // Bare watched id: episode forms scope
            // themselves; a bare tmdb: id is a movie (a
            // watched series is stored per episode).
            let scoped = videoID.lowercased()
                .hasPrefix("tmdb:")
                && videoID.split(separator: ":").count == 2
                ? "movie" : "series"
            tokens.formUnion(tonightTokens(
                id: videoID, imdbID: nil, type: scoped))
            // IMDb watched ids also match bare, either type.
            tokens.formUnion(tonightTokens(
                id: videoID, imdbID: nil, type: "movie"))
        }
        for item in profile.continueItems {
            tokens.formUnion(tonightTokens(
                id: item.metaID, imdbID: nil, type: item.type))
            tokens.formUnion(tonightTokens(
                id: item.videoID, imdbID: item.metaID,
                type: item.type))
        }
        for (videoID, progress) in profile.progress
        where progress > 0 {
            tokens.formUnion(tonightTokens(
                id: videoID, imdbID: nil, type: "series"))
            tokens.formUnion(tonightTokens(
                id: videoID, imdbID: nil, type: "movie"))
        }
        for key in profile.hiddenContinue.keys {
            // Stored as "type|metaID".
            let parts = key.split(
                separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                tokens.formUnion(tonightTokens(
                    id: parts[1], imdbID: nil, type: parts[0]))
            }
        }
        return tokens
    }

    /// Duration text -> minutes. Handles "142 min",
    /// "2h 22m", "142", Arabic "2 ساعة 22 دقيقة" /
    /// "ساعتين" / "45 دقيقة", and clock forms "1:42" /
    /// "1:42:30". Arabic-Indic digits are normalized.
    /// Anything unparseable is nil (unknown), never a
    /// guessed number.
    private static func runtimeMinutes(from raw: String?)
        -> Int? {
        guard let raw else { return nil }
        var text = raw.lowercased()
        // Normalize Arabic-Indic digits ٠-٩ to 0-9.
        text = String(text.map { character in
            if let value = character.unicodeScalars.first?
                .value, (0x660...0x669).contains(value) {
                return Character(
                    UnicodeScalar(value - 0x660 + 48)!)
            }
            return character
        })
        let numbers = text
            .components(separatedBy:
                CharacterSet.decimalDigits.inverted)
            .compactMap(Int.init)
        // Clock form H:MM[:SS] with no unit words.
        if text.contains(":"),
           !text.contains("h"), !text.contains("ساع"),
           numbers.count >= 2,
           text.allSatisfy({
               $0.isNumber || $0 == ":" || $0.isWhitespace
           }) {
            let total = numbers[0] * 60 + numbers[1]
            return (1...1_440).contains(total) ? total : nil
        }
        let hasHours = text.contains("h")
            || text.contains("ساع") || text.contains("ساعة")
        let hasMinutes = text.contains("min")
            || text.contains("دقيق") || text.contains("دقائق")
            || text.contains("m")
        if hasHours {
            // "ساعتين" with no digits means two hours.
            if numbers.isEmpty, text.contains("ساعتين") {
                return 120
            }
            guard let hours = numbers.first, hours > 0
            else { return nil }
            let minutes = numbers.count > 1 ? numbers[1] : 0
            let total = hours * 60 + minutes
            return (1...1_440).contains(total) ? total : nil
        }
        if hasMinutes || !numbers.isEmpty {
            guard let first = numbers.first, first > 0
            else { return nil }
            return (1...1_440).contains(first) ? first : nil
        }
        return nil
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
                var preview = cached.preview
                // Build 50, item 5: the cache must not
                // overwrite a stored Arabic synopsis with
                // a cached English one (cached before the
                // Arabic text was stored). The fresh-fetch
                // path in localizedPreview already guards
                // this; the cache path replaced wholesale.
                if language == .arabic,
                   let stored = results[index].description,
                   L10n.containsArabic(stored),
                   !(preview.description.map(
                       L10n.containsArabic) ?? false) {
                    preview.description = stored
                }
                results[index] = preview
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

// MARK: - Trailer service (build 43: add-on direct + iTunes)

/// A trailer DetailView can present: a direct add-on
/// stream (or the iTunes preview clip) plays in-app,
/// muted for previews, never a redirect out. A bare
/// add-on ytId is carried as metadata only — proof a
/// trailer exists on YouTube for the honest note; it is
/// never extracted or played (build 43 deleted YouTube
/// extraction entirely).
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
/// Debrid-resolvable one, else ytId metadata only (proof
/// a trailer exists; never played). All nil = the search
/// found no trailer title.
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

    /// Bounded diagnostic log of trailer failure reasons
    /// (build 43): reason strings only — never URLs,
    /// tokens, add-on keys or titles. Newest last, capped
    /// at 40 entries so a long session cannot grow it.
    @MainActor
    private(set) static var diagnosticLog: [String] = []

    @MainActor
    static func logDiagnostic(_ reason: String) {
        diagnosticLog.append(reason)
        if diagnosticLog.count > 40 {
            diagnosticLog.removeFirst(
                diagnosticLog.count - 40)
        }
    }

    /// On-screen diagnostic code for the last trailer
    /// attempt (build 44): mode/delay values, candidate
    /// source (addon/iTunes/none) and a failure reason
    /// code — never URLs or titles. Written to
    /// UserDefaults so RootView's «تشخيص على الشاشة»
    /// overlay can show it for a photograph.
    @MainActor
    static func noteDiag(mode: FocusPreviewMode,
                         delay: TrailerPreviewDelay,
                         source: String, result: String) {
        let modeCode: String
        switch mode {
        case .off: modeCode = "off"
        case .shortClips: modeCode = "clips"
        case .trailers: modeCode = "trailers"
        }
        let code = "mode=\(modeCode) delay=\(delay.rawValue) "
            + "src=\(source) \(result)"
        if UserDefaults.standard.string(
            forKey: "wamdaDiagTrailer") != code {
            UserDefaults.standard.set(
                code, forKey: "wamdaDiagTrailer")
        }
    }

    /// Playback of the chosen link failed: keep the last
    /// attempt's mode/delay/source, replace its result
    /// with the failure code.
    @MainActor
    static func notePlaybackFailure() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(
            forKey: "wamdaDiagTrailer") ?? "mode=? delay=? src=?"
        let kept = previous.split(separator: " ")
            .filter { !$0.hasPrefix("fail=")
                && !$0.hasPrefix("ok") }
            .joined(separator: " ")
        defaults.set(kept + " fail=playback",
                     forKey: "wamdaDiagTrailer")
    }

    /// Drop cached entries holding a link that just
    /// failed playback, so the next lookup can choose a
    /// different candidate instead of the same dead link.
    @MainActor
    static func evictCachedTrailer(_ urlString: String) {
        cache = cache.filter {
            $0.value.info?.directStream?.url != urlString
        }
        standaloneCache = standaloneCache.filter {
            $0.value.result.direct?.url != urlString
        }
        iTunesCache = iTunesCache.filter {
            $0.value.stream?.url != urlString
        }
    }

    /// Trailer for a loaded detail page (build 43):
    /// add-on trailerStreams only — best direct link by
    /// kind (official full trailer first), then quality.
    /// A ytId entry is metadata only (honest-note proof),
    /// never extracted/played. The iTunes fallback is the
    /// caller's last phase, after standalone/Debrid.
    @MainActor
    static func trailer(for detail: MetaDetail) async
        -> TrailerInfo? {
        let key = "\(detail.type):\(detail.id)"
            + "|\(detail.resolvedIMDbID ?? "")|strict49"
        if let cached = cache[key] {
            // Hits 30 min, misses 5 min (build 44).
            let ttl: TimeInterval =
                cached.info?.directStream == nil ? 300 : 1_800
            if Date().timeIntervalSince(cached.at) < ttl {
                return cached.info
            }
        }
        let streams = detail.trailerStreams ?? []
        let addonDirect = streams
            .filter {
                DiscoveryService.isDirectTrailer($0)
                    && DiscoveryService
                        .trailerLabelRank($0) <= 2
            }
            .min(by: {
                let rank0 = DiscoveryService
                    .trailerLabelRank($0)
                let rank1 = DiscoveryService
                    .trailerLabelRank($1)
                if rank0 != rank1 { return rank0 < rank1 }
                return StreamParser.parse($0).qualityRank
                    > StreamParser.parse($1).qualityRank
            })
        // Best ytId by kind, metadata only.
        let ytMetadata = streams
            .filter {
                !($0.ytId?.isEmpty ?? true)
                    && DiscoveryService
                        .trailerLabelRank($0) <= 2
            }
            .min(by: {
                DiscoveryService.trailerLabelRank($0)
                    < DiscoveryService.trailerLabelRank($1)
            })
        var info: TrailerInfo?
        if let addonDirect {
            info = TrailerInfo(
                directStream: addonDirect,
                youtubeID: ytMetadata?.ytId,
                name: addonDirect.title ?? addonDirect.name)
        } else if let ytMetadata {
            info = TrailerInfo(
                youtubeID: ytMetadata.ytId,
                name: ytMetadata.title ?? ytMetadata.name)
            logDiagnostic(
                "detail-trailer: addon ytId metadata only, no direct link")
        } else {
            logDiagnostic(
                "detail-trailer: no addon trailer streams")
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

    /// Trailer for a catalog preview: add-on direct link
    /// via DiscoveryService (official full trailer
    /// priority among direct links). iTunes is NOT run
    /// here — the detail press path tries standalone and
    /// Debrid phases before its iTunes last resort; the
    /// poster/banner preview asks DiscoveryService for
    /// the iTunes fallback itself.
    @MainActor
    static func trailer(for preview: MetaPreview,
                        store: AppStore) async -> TrailerInfo? {
        if let direct = await DiscoveryService.directTrailer(
            for: preview, store: store,
            includeITunesFallback: false,
            surface: .detail) {
            return TrailerInfo(directStream: direct,
                               name: direct.title ?? direct.name)
        }
        logDiagnostic(
            "preview-trailer: no addon direct trailer")
        return nil
    }

    @MainActor
    static func clearCache() {
        cache.removeAll()
        standaloneCache.removeAll()
        iTunesCache.removeAll()
        diagnosticLog.removeAll()
        DiscoveryService.clearTrailerCache()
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
            + "|\(year ?? 0)|\(fingerprint)|strict49"
        if let cached = standaloneCache[key] {
            // Hits 30 min, misses 5 min (build 44).
            let ttl: TimeInterval =
                cached.result.direct == nil ? 300 : 1_800
            if Date().timeIntervalSince(cached.at) < ttl {
                return cached.result
            }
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
                            let fetched = await client.trailerMeta(
                                addon: addon,
                                type: candidateType,
                                id: candidateID)
                            // Build 49 identity gate.
                            guard let detail = fetched,
                                  DiscoveryService
                                    .trailerMetaMatches(
                                        detail,
                                        requestedID: candidateID,
                                        expectedIMDbID:
                                            candidate
                                                .resolvedIMDbID,
                                        expectedName:
                                            candidate.name,
                                        expectedYear:
                                            candidate.yearValue)
                            else { return [] }
                            return detail.trailerStreams ?? []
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
            let directCandidates = streams.filter { stream in
                DiscoveryService.isDirectTrailer(stream)
                    && DiscoveryService
                        .trailerLabelRank(stream) <= 2
            }
            let direct = directCandidates.min(by: { lhs, rhs in
                let rank0 = DiscoveryService
                    .trailerLabelRank(lhs)
                let rank1 = DiscoveryService
                    .trailerLabelRank(rhs)
                if rank0 != rank1 { return rank0 < rank1 }
                return StreamParser.parse(lhs).qualityRank
                    > StreamParser.parse(rhs).qualityRank
            })
            if let direct {
                result.direct = direct
                break
            }
            if result.debrid == nil {
                result.debrid = streams.first {
                    $0.isDebridResolvable
                        && DiscoveryService
                            .trailerLabelRank($0) <= 2
                }
            }
            // ytId: metadata only, never played.
            if result.youtubeID == nil {
                result.youtubeID = streams.first {
                    !($0.ytId?.isEmpty ?? true)
                        && DiscoveryService
                            .trailerLabelRank($0) <= 2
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
        if result.direct == nil, result.debrid == nil {
            logDiagnostic(result.youtubeID != nil
                ? "standalone-trailer: ytId metadata only"
                : "standalone-trailer: no trailer title found")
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
            // Build 49 strict: a different year's work is
            // a different work, and every token beyond the
            // title must be trailer vocabulary (or a
            // number) — "Breaking Bad Comedy Trailer" and
            // friends never qualify.
            if let year, let itemYear = item.yearValue,
               abs(itemYear - year) > 1 {
                continue
            }
            let allowedExtra: Set<String> = [
                "trailer", "teaser", "official", "final",
                "season", "part", "إعلان", "اعلان", "تريلر",
            ]
            let extra = itemTokens.filter {
                !base.contains($0)
            }
            guard extra.allSatisfy({
                allowedExtra.contains($0)
                    || Int($0) != nil
            }) else { continue }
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
            if let year, let itemYear = item.yearValue,
               itemYear != year {
                score += 2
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

    static func containsArabic(_ text: String) -> Bool {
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
    /// `forPreview` marks the contained poster-card
    /// preview (build 46): series AND movie previews play
    /// there, inside the expanded card at card size.
    /// Build 45 rejected series previews outright, which
    /// killed every series poster preview (diag
    /// fail=itunesnomatch); the full-screen banner is
    /// gated separately (surface + isBannerQualityPreview)
    /// and never receives this clip.
    @MainActor
    static func iTunesPreview(
        titles: [String], year: Int?, type: String,
        forPreview: Bool = false
    ) async -> AddonStream? {
        _ = forPreview
        // Caller order is the priority (build 44: meta
        // English, TMDB English/original, display last);
        // Arabic spellings sink below non-Arabic ones
        // (stable sort keeps relative order) because the
        // iTunes catalog rarely matches them, and up to
        // four spellings are actually tried.
        var ordered: [String] = []
        for title in titles {
            let trimmed = title.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               !ordered.contains(where: {
                   $0.caseInsensitiveCompare(trimmed)
                       == .orderedSame
               }) {
                ordered.append(trimmed)
            }
        }
        ordered.sort {
            !containsArabic($0) && containsArabic($1)
        }
        ordered = Array(ordered.prefix(4))
        guard !ordered.isEmpty else {
            logDiagnostic("itunes-preview: no title to search")
            return nil
        }
        // Key carries every title spelling tried.
        let key = "\(type)|" + ordered.joined(separator: "|")
            + "|\(year ?? 0)|strict49"
        if let cached = iTunesCache[key] {
            // Hits a day (stable catalog), misses only
            // 5 min (build 44: a 24 h negative cache kept
            // a title clip-less after titles/token changed).
            let ttl: TimeInterval = cached.stream == nil
                ? 300 : 86_400
            if Date().timeIntervalSince(cached.at) < ttl,
               cached.stream.map(
                   DiscoveryService.isDirectTrailer) ?? true {
                return cached.stream
            }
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
        if found == nil, !Task.isCancelled {
            logDiagnostic(
                "itunes-preview: no exact title/year match")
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
            // Build 49 strict: series match ONLY on
            // collectionName (the show) — an episode title
            // (trackName) matching the search term is a
            // different work's episode, never proof. Movies
            // match trackName. Exact title, or title +
            // season suffix ("… , Season 1").
            let names = isSeries
                ? [entry["collectionName"] as? String]
                    .compactMap { $0 }
                : [entry["trackName"] as? String,
                   entry["collectionName"] as? String]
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
                // Build 49 hard year gate: an episode
                // predating the show, or a season-1 episode
                // years after it (same-named remake), is a
                // different work — rejected, not penalised.
                // Later seasons legitimately postdate the
                // show's first year.
                if let year,
                   let release = entry["releaseDate"]
                       as? String,
                   let entryYear = Int(release.prefix(4)) {
                    if entryYear < year - 1 { continue }
                    if season <= 1, entryYear > year + 1 {
                        continue
                    }
                }
            } else if let year,
                      let release = entry["releaseDate"]
                          as? String,
                      let entryYear = Int(release.prefix(4)) {
                // Build 49: same title, different year =
                // different film (one year of festival/
                // release drift tolerated).
                if abs(entryYear - year) > 1 { continue }
                if entryYear != year { score += 2 }
            }
            let stream = AddonStream(
                name: "Apple",
                title: "\(name) — Preview (30s)",
                url: preview)
            if best == nil || score < (best?.score ?? .max) {
                best = (score, stream)
            }
        }
        // Year mismatches were hard-rejected above
        // (build 49); the best exact-title survivor wins.
        return best?.stream
    }
}
