import SwiftUI
import UIKit
import AVFoundation
import AVKit

/// Outcome of DetailView's expanded trailer search,
/// shared between the hover preview and an explicit
/// press (one in-flight search, memoised phases).
struct ExpandedTrailerResult {
    var direct: AddonStream?
    var debrid: AddonStream?
    var youtubeID: String?
    var isPreviewClip: Bool
}

/// Detail page: meta from the source add-on (falling back to the preview),
/// episodes for series, and streams aggregated across all enabled add-ons.
struct DetailView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let preview: MetaPreview
    /// Build 57: pressed from «أكمل المشاهدة» — play
    /// the episode (defaultVideo: last stopped-at, or
    /// next when finished) directly behind a black
    /// cover; the work page itself never shows, and
    /// leaving the player returns Home, not here.
    var autoPlayFromContinue: Bool = false

    @State private var autoPlayGraceGeneration = -1
    @State private var detail: MetaDetail?
    @State private var streamGroups: [(addon: InstalledAddon, streams: [AddonStream])] = []
    @State private var subtitles: [AddonSubtitle] = []
    @State private var selectedVideoID: String?
    @State private var isLoadingStreams = false
    @State private var playback: PlaybackRequest?
    @State private var currentRankedID: String? = nil
    @State private var externalPlayerMessage: String?
    /// Debrid resolve progress/error (Arabic), shown by the
    /// actions and the stream list.
    @State private var debridStatus: String?
    @State private var debridResolving = false
    /// Uncached-debrid confirmation is bound to provider +
    /// torrent + file + episode: a bare hash let confirming
    /// one episode/file silently authorise adding another.
    @State private var pendingUncachedKey: String?
    // Default = the add-ons' own order; onAppear replaces this
    // with the saved setting (itself migrated to addonOrder).
    @State private var sortOrder: StreamSortOrder = .addonOrder
    @State private var sortOrderLoaded = false
    @State private var qualityFilter: Int? = nil   // qualityRank
    @State private var hdrFilter: HDRKind? = nil
    @State private var remuxOnlyFilter = false
    /// Add-on source filter (build 46): empty = «الكل»
    /// (every add-on, current behaviour). One id = that
    /// add-on's sources only; several = merged into one
    /// list, still ordered by the existing preference
    /// sort (original+Arabic first, quality inside the
    /// category, dubbed/season-pack last). Per-title,
    /// like the other chips; pruned when its add-on is
    /// no longer in the results (episode change).
    @State private var selectedAddonIDs: Set<String> = []
    @State private var filtersLoaded = false
    /// True once the user taps a filter chip on THIS title:
    /// global «جودة المحتوى» changes then stop overriding the
    /// per-title choice (and only this title is affected).
    @State private var filtersOverridden = false
    /// Filtered+sorted streams and the auto picks, cached:
    /// bestStream/mySettingsStream/displayedStreams used to
    /// re-scan and re-sort every stream on every render pass
    /// (focus moves included).
    @State private var cachedDisplayed: [RankedStream] = []
    @State private var cachedBest: RankedStream?
    @State private var cachedMySettings: RankedStream?
    /// Parsed+scored streams, computed once per stream load /
    /// settings change. `rankedStreams` used to re-parse every
    /// stream's name/title/description on EVERY render pass
    /// (focus moves included) — the detail page's main lag.
    @State private var cachedRanked: [RankedStream] = []
    @State private var rankedSignature = 0
    /// Detail/streams failure + retry (a failed load used to
    /// leave a silent preview-only page with no way back).
    @State private var detailFailed = false
    @State private var detailRetryToken = 0
    @State private var streamsFailed = false
    @State private var streamDiagnostics = ""
    /// Per-add-on stream outcomes (build 47): add-ons
    /// that contributed nothing and why, shown compactly
    /// in the sources panel even when other add-ons
    /// succeed. Names + failure categories only.
    @State private var streamAddonOutcomes:
        [AddonClient.AddonStreamOutcome] = []
    @State private var streamsRetryToken = 0
    /// Cached default episode (in-progress / first unwatched):
    /// computing it scans progress aliases for every episode,
    /// far too heavy to redo on each render via activeVideoID.
    @State private var defaultVideoID: String?
    @State private var ratings: [TitleRating] = []
    @State private var trailerPreviewActive = false
    @State private var trailerFocusTask: Task<Void, Never>?
    /// Direct trailer found by the round-9 expanded search
    /// (other meta add-ons / TMDB Vimeo / standalone
    /// "<title> Trailer" / iTunes preview clip), kept so the
    /// muted hover preview and a later press reuse it instead
    /// of re-searching. `expandedTrailerSearched` memoises a
    /// completed search (incl. a miss) for this page visit;
    /// a Debrid-only candidate is kept unresolved — resolving
    /// it (possibly adding a torrent) only happens on an
    /// explicit trailer press, never on hover.
    @State private var discoveredTrailer: AddonStream?
    @State private var discoveredTrailerIsPreviewClip = false
    @State private var discoveredDebridTrailer: AddonStream?
    @State private var discoveredYouTubeTrailerID: String?
    @State private var expandedTrailerSearched = false
    /// Standalone "<title> Trailer" phase done (press
    /// only — hover never runs it, round 10 perf).
    @State private var standaloneTrailerSearched = false
    /// Single shared in-flight expanded search: a press
    /// during/after a hover search joins it instead of
    /// starting a duplicate sweep.
    @State private var expandedTrailerTask:
        Task<ExpandedTrailerResult, Never>?
    @State private var expandedTrailerTaskToken = 0
    /// No-reload-on-return guards (round 10 perf): when
    /// this page's detail/streams last loaded, and for
    /// which retry token / request key. Returning from
    /// the player or a pushed page within the TTL reuses
    /// what's on screen instead of refetching everything.
    @State private var detailLoadedAt: Date?
    @State private var detailLoadedToken = -1
    @State private var detailLoadedProfileID = ""
    @State private var streamsLoadedAt: Date?
    @State private var streamsLoadedKey = ""
    /// Very long synopsis expanded by the remote (item 10).
    @State private var synopsisExpanded = false
    /// Generation tokens + cancellable handles for every
    /// unstructured task this page spawns. A completion whose
    /// generation/profile/episode no longer matches is
    /// discarded instead of writing stale state (ratings,
    /// subtitles, speed, trailer, playback) over the new one.
    @State private var detailGeneration = 0
    @State private var streamsGeneration = 0
    @State private var playGeneration = 0
    @State private var trailerGeneration = 0
    @State private var speedGeneration = 0
    @State private var playTask: Task<Void, Never>?
    @State private var trailerSearchTask: Task<Void, Never>?
    @State private var speedTask: Task<Void, Never>?
    @State private var extrasTasks: [Task<Void, Never>] = []
    @State private var subtitleTask: Task<Void, Never>?
    /// Double-press guard: one play attempt at a time across
    /// Play / episode / stream row / «إعداداتي» / comparison.
    @State private var playInFlight = false
    @State private var actionNote: String?
    @State private var selectedSeason: Int?
    /// Season posters (بوستر كل موسم): season -> URL from
    /// TMDB/TVmaze via DiscoveryService; empty = main
    /// poster/backdrop everywhere (fallback).
    @State private var seasonPosters: [Int: String] = [:]
    @State private var tmdbEpisodeOverviews: [String: String] = [:]
    /// Dynamic work colour (build 42): vibrant colour
    /// extracted from the CURRENT poster (season poster
    /// when one is showing), detail page only. The URL it
    /// was extracted from guards against a stale colour
    /// surviving a season/title switch.
    @State private var extractedWorkColor: WorkColorValue?
    @State private var extractedWorkColorURL: String?
    /// Work's country (build 42), Arabic display name from
    /// TMDB origin/production country; nil hides the row.
    @State private var countryName: String?
    /// Work's original dialogue language (build 43):
    /// TMDB `original_language` from the same fetch that
    /// loads the country (it was fetched and discarded).
    /// Nil = unknown (no token / no mapping): source
    /// ordering then punishes no stated language.
    @State private var originalLanguageCode: String?
    /// Build 45: TMDB keyword says this work is a
    /// spin-off («مسلسل مشتق» beside the status line).
    /// Set only from the explicit keyword in loadCountry
    /// — never guessed from title/franchise.
    @State private var isSpinoff = false
    /// «☰ مشابه» overlay panel (build 42).
    @State private var showSimilar = false
    @FocusState private var similarCloseFocused: Bool
    // Discovery extras (cast / similar / Arabic subtitles)
    @State private var castMembers: [PersonCredit] = []
    @State private var castLoaded = false
    @State private var similarTitles: [MetaPreview] = []
    @State private var similarLoaded = false
    @State private var arabicSubtitles: Bool? = nil
    @State private var showComparison = false
    @State private var speedTestText: String?
    @State private var speedTesting = false
    /// تخطي النهاية asked for the next episode: auto-play its best
    /// stream as soon as its streams finish loading.
    @State private var pendingAutoPlayNext = false
    /// Build 58: identity of the source playing the
    /// previous episode (bingeGroup + signature),
    /// captured when moving to the next episode. If
    /// that same source is truly unavailable there,
    /// autoplay takes the next-best source directly
    /// and shows «تم تغيير المصدر»; if it IS
    /// available it is kept, with no message.
    @State private var pendingPreviousSourceGroup: String?
    @State private var pendingPreviousSourceSignature: String?
    @State private var pendingNextEpisodeAutoPlay = false
    /// Black transition cover while the next/previous
    /// episode's streams load and autoplay resolves, so
    /// dismissing the player never flashes this page.
    @State private var episodeTransitionCover = false
    @State private var sourceSwitchInFlight = false
    /// Build 57: the continue-autoplay actually reached
    /// the player once (so leaving it pops Home, while
    /// a sources-panel detour stays manual-choice).
    @State private var continueAutoPlayStarted = false
    /// Chosen subtitle file URL (اختيار ملف الترجمة); nil = automatic
    /// preferred-language sync. Restored from per-title memory.
    @State private var selectedSubtitleURL: String?
    /// Language of the chosen file: the same URL can be
    /// offered in two languages, URL alone is ambiguous.
    @State private var selectedSubtitleLanguage: String?
    /// Candidate ID the current subtitle list actually
    /// answered for (build 62): the player's English
    /// re-query must reuse THIS id, not a form add-ons
    /// answered empty for.
    @State private var subtitleAnsweringID: String?
    /// False while the subtitle fetch is in flight, so
    /// play can wait for it (bounded) instead of handing
    /// the player an empty list.
    @State private var subtitleLoadFinished = true
    @State private var subtitleChoiceLoaded = false
    /// Memory key the current selection was restored for, so
    /// a late detail load cannot overwrite a choice the user
    /// already made for the same episode.
    @State private var subtitleRestoredKey: String?
    /// Focus starts on Play so the remote lands on the primary
    /// action (previously nothing owned initial focus and the
    /// disabled Play button could not be reached at all).
    @FocusState private var focusedAction: DetailAction?
    /// Focus target inside the stream list (RankedStream.id, or
    /// "my-settings"). Source / episode-source presses move FOCUS
    /// here, not just scroll — scrolling alone left focus behind
    /// on the action row (audit item).
    @FocusState private var focusedStreamID: String?
    /// Source was pressed before streams arrived: focus the list
    /// as soon as loadStreams finishes.
    @State private var pendingStreamFocus = false
    /// Sources live in a side panel (Stremio-style overlay),
    /// opened by pressing an episode (series) or Play/Source
    /// (movies); they are never listed under the title anymore.
    @State private var showSourcesPanel = false
    /// Where focus returns when the panel closes with Menu:
    /// the episode card that opened it, else an action button.
    @State private var sourcesReturnAction: DetailAction? = .source
    @State private var sourcesReturnEpisodeID: String?
    @FocusState private var focusedEpisodeID: String?
    /// The panel's close button: focus home while streams are
    /// still loading / empty, so focus is never nowhere (the
    /// page underneath is disabled while the panel is open).
    @FocusState private var sourcesCloseFocused: Bool
    /// Note under the «إعداداتي» card when no link matches.
    @State private var mySettingsNote: String?
    @State private var didSetInitialFocus = false
    enum DetailAction: Hashable {
        case play, source, trailer, myList, like, dislike, watched, similar
    }

    /// Persisted verdict (Profile.verdicts via AppStore.setVerdict);
    /// legacy star ratings migrate on read for old saves.
    private var verdict: PersonalVerdict? {
        if let stored = store.activeProfile.verdicts[preview.id] {
            return stored
        }
        if let stars = store.personalRating(metaID: preview.id) {
            return PersonalVerdict(stars: stars)
        }
        return nil
    }

    private func toggleVerdict(_ choice: PersonalVerdict) {
        let next: PersonalVerdict? = verdict == choice ? nil : choice
        store.setVerdict(metaID: preview.id, type: preview.type,
                         verdict: next)
    }

    /// A trailer that can actually play in-app: a direct media
    /// URL, not a YouTube watch page wearing an https URL
    /// (isPlayable alone accepted those, and the player then
    /// failed on an HTML page). Best stated quality wins.
    static func isDirectTrailer(_ stream: AddonStream) -> Bool {
        guard stream.isPlayable, let urlString = stream.url,
              let url = URL(string: urlString),
              let host = url.host?.lowercased() else { return false }
        // Watch-page hosts are never direct media; a Vimeo
        // file host (…vimeocdn.com) is. Extracted YouTube
        // file hosts (googlevideo.com) are rejected too —
        // Wamda never plays extracted YouTube streams.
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
        return true
    }

    /// Direct-URL trailer from add-on meta, if any:
    /// official full trailer priority among direct links
    /// (kind first, then stated quality — build 43).
    private var directTrailer: AddonStream? {
        detail?.trailerStreams?
            .filter {
                Self.isDirectTrailer($0)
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
    }
    /// Add-on ytId, metadata only (build 43: never
    /// extracted or played; honest-note proof only).
    private var youtubeTrailerID: String? {
        detail?.trailerStreams?.first {
            $0.ytId != nil
                && DiscoveryService.trailerLabelRank($0) <= 2
        }?.ytId
    }
    /// Trailer sent as a torrent hash: playable in-app after
    /// Debrid resolution, like any other stream.
    private var debridTrailer: AddonStream? {
        detail?.trailerStreams?.first {
            $0.isDebridResolvable
                && DiscoveryService.trailerLabelRank($0) <= 2
        }
    }
    /// Meta direct trailer, else the expanded search's find.
    private var effectiveDirectTrailer: AddonStream? {
        directTrailer ?? discoveredTrailer
    }
    private var hasTrailer: Bool {
        effectiveDirectTrailer != nil || debridTrailer != nil
            || discoveredDebridTrailer != nil
            || youtubeTrailerID != nil
            || discoveredYouTubeTrailerID != nil
    }

    private var rankedStreams: [RankedStream] { cachedRanked }

    /// Episode context for season-pack detection
    /// (build 45, StreamInfo.isSeasonPack): the typical
    /// episode runtime from meta for a series — 0 when
    /// the runtime is unknown, so the title marker alone
    /// decides — and nil for a movie, which is never a
    /// season pack. Threaded through rank/sorted and
    /// the auto picks so a pack is 🎁-marked, demoted
    /// to the end of the list (size sort included), and
    /// never auto-selected while a real episode exists.
    private var episodeRuntimeMinutes: Int? {
        isEpisodicTitle ? (parsedRuntimeMinutes ?? 0) : nil
    }

    /// Recompute the parsed/scored cache when the groups or a
    /// ranking-relevant setting changed (called on stream
    /// arrival and on appear after returning from Settings).
    private func refreshRankedCache(force: Bool = false) {
        let settings = store.settings
        // Identity, not just counts: a same-count
        // replacement set (retry / settings return) used
        // to keep stale scores, and several ranking
        // settings were missing. Hashed incrementally
        // (round 10): building one giant joined string of
        // every stream id on every partial arrival was
        // itself main-thread work proportional to sources.
        var hasher = Hasher()
        for group in streamGroups {
            hasher.combine(group.addon.id)
            hasher.combine(group.streams.count)
            for stream in group.streams {
                hasher.combine(stream.id)
            }
        }
        hasher.combine(settings.preferredQuality)
        hasher.combine(settings.preferRemuxStreams)
        hasher.combine(settings.preferDolbyVision)
        hasher.combine(settings.preferredAudioCodec)
        hasher.combine(settings.preferredAudioLanguage)
        hasher.combine(settings.maxStreamSizeGB)
        hasher.combine(settings.playerPreference)
        hasher.combine(settings.autoPreferredHDR)
        hasher.combine(settings.debridProvider)
        hasher.combine(settings.debridAutoResolve)
        hasher.combine(settings.autoOnly4KRemux)
        hasher.combine(settings.autoMinQualityRank)
        hasher.combine(settings.autoMaxQualityRank)
        hasher.combine(settings.autoExcludeLowQuality)
        hasher.combine(settings.routeProfile7ToInfuse)
        hasher.combine(store.activeProfileID)
        // Original language in the sort-cache signature:
        // when it arrives (TMDB country fetch) the sources
        // re-rank/re-sort with the real original first.
        hasher.combine(originalLanguageCode)
        // Episode runtime likewise: when detail lands
        // with the runtime, season packs re-rank last.
        hasher.combine(episodeRuntimeMinutes)
        let signature = hasher.finalize()
        if force || signature != rankedSignature {
            rankedSignature = signature
            // RankedStream.id is addonID|stream.id and stream
            // ids omit proxy headers, so header variants of one
            // URL collided: duplicate ForEach ids and a focus
            // state matching two rows (dual cursor). Keep the
            // first of each id.
            var seenIDs = Set<String>()
            cachedRanked = StreamRanker.rank(
                groups: streamGroups, settings: settings,
                originalLanguage: originalLanguageCode,
                episodeRuntimeMinutes: episodeRuntimeMinutes)
                .filter { seenIDs.insert($0.id).inserted }
        }
        refreshDisplayedCache()
    }

    /// Recompute displayed/best/«إعداداتي» once per change
    /// instead of per render.
    private func refreshDisplayedCache() {
        // Drop add-on selections whose add-on left the
        // results (new episode / reload): a stale id
        // would silently empty the list.
        let presentAddonIDs = Set(
            streamGroups.map { $0.addon.id })
        if !selectedAddonIDs.isSubset(of: presentAddonIDs) {
            selectedAddonIDs.formIntersection(presentAddonIDs)
        }
        // Same pruning for the quality filter (build 50):
        // a quality the new episode does not have at all
        // resets to «الكل» once loading finished, instead
        // of silently emptying the list. Kept while
        // loading, when it may still arrive.
        if let qualityFilter, !isLoadingStreams,
           !rankedStreams.isEmpty,
           !rankedStreams.contains(where: {
               $0.info.qualityRank == qualityFilter }) {
            self.qualityFilter = nil
        }
        cachedDisplayed = StreamRanker.sorted(
            rankedStreams.filter { passesChipFilters($0) },
            // A selected quality shows ONLY that quality,
            // size largest→smallest inside it (build 50):
            // .quality keys category > quality > size
            // strictly, packs last; .smart could let a
            // language tier outrank a small size gap.
            order: qualityFilter == nil ? sortOrder : .quality,
            originalLanguage: originalLanguageCode,
            episodeRuntimeMinutes: episodeRuntimeMinutes)
        cachedBest = computeBestStream()
        cachedMySettings = computeMySettingsStream()
    }

    /// The on-page filter chips (quality / HDR / remux-only).
    /// Play, episode press, «إعداداتي» and the list all obey
    /// the same predicate — Play used to ignore the chips.
    private func passesChipFilters(
        _ ranked: RankedStream,
        ignoringQuality: Bool = false,
        ignoringAddon: Bool = false) -> Bool {
        if !ignoringQuality, let qualityFilter,
           ranked.info.qualityRank != qualityFilter {
            return false
        }
        if let hdrFilter {
            // HDR10+ streams carry an HDR10 base layer, so an
            // HDR10 filter must not hide them; every other
            // chip is exact (unknown HDR never passes a chip).
            let matches = hdrFilter == .hdr10
                ? (ranked.info.hdr == .hdr10
                   || ranked.info.hdr == .hdr10Plus)
                : ranked.info.hdr == hdrFilter
            if !matches { return false }
        }
        if remuxOnlyFilter, !ranked.info.isRemux {
            return false
        }
        if !ignoringAddon, !selectedAddonIDs.isEmpty,
           !selectedAddonIDs.contains(ranked.addonID) {
            return false
        }
        return true
    }

    private var displayedStreams: [RankedStream] {
        cachedDisplayed
    }

    private var bestStream: RankedStream? { cachedBest }

    private var activeSeasonEpisode: String? {
        guard let episode = activeVideo,
              let season = episode.season,
              let number = episode.episodeNumber
        else { return nil }
        return "\(season):\(number)"
    }

    /// Build 59: the exact source last played for THIS
    /// episode/movie, from persisted identity. Beats
    /// quality/chip/auto filters (it was the user's own
    /// manual choice); only playability/debrid-provider
    /// gates apply. Nil when absent or another episode.
    private func exactLastSourcePick() -> RankedStream? {
        let memory = store.serverMemory(metaID: preview.id)
            ?? preview.resolvedIMDbID.flatMap {
                store.serverMemory(metaID: $0)
            }
        guard let memory,
              memory.lastSeasonEpisode
                == activeSeasonEpisode,
              memory.lastInfoHash != nil
                || memory.lastStreamName != nil
        else { return nil }
        let debridOK = !DebridService.activeProviders(
            preferred: store.settings.debridProvider)
            .isEmpty
        return rankedStreams.first { ranked in
            guard ranked.addonID == memory.addonName
                    || ranked.addonName == memory.addonName,
                  ranked.stream.isPlayable
                    || (ranked.stream.isDebridResolvable
                        && debridOK)
            else { return false }
            if let hash = memory.lastInfoHash {
                return ranked.stream.infoHash?
                        .lowercased() == hash
                    && ranked.stream.fileIdx
                        == memory.lastFileIdx
            }
            let name = [ranked.stream.name,
                        ranked.stream.title,
                        ranked.stream.description]
                .compactMap { $0 }
                .joined(separator: "|").lowercased()
            return name == memory.lastStreamName
        }
    }

    private func computeBestStream() -> RankedStream? {
        if let exact = exactLastSourcePick() {
            return exact
        }
        // Build 43: quality ALWAYS wins and breaks
        // release/binge continuity. Continuity (same
        // bingeGroup as the previous episode, server
        // memory, remembered quality) is only a
        // tiebreaker INSIDE the highest quality tier
        // actually available among eligible sources —
        // it never pulls a lower-quality source above a
        // higher-quality one, and a continuity candidate
        // must itself be auto-playable and pass the
        // chip/auto filters (the old binge shortcut
        // checked neither).
        let allEligible = rankedStreams.filter { ranked in
            StreamRanker.isAutoCandidate(
                stream: ranked.stream, settings: store.settings)
                && passesChipFilters(ranked)
                && StreamRanker.passesAutoFilters(
                    info: ranked.info, settings: store.settings)
        }
        // Build 45: a season pack is never the auto pick
        // while a real episode is eligible. The score
        // band alone cannot guarantee that here — the
        // top-quality/continuity steps below filter by
        // quality first, so a 4K pack could beat every
        // 1080p real episode through continuity. Packs
        // stay eligible only when nothing real exists.
        let realEligible = allEligible.filter { ranked in
            !ranked.info.isSeasonPack(
                episodeRuntimeMinutes: episodeRuntimeMinutes)
        }
        let eligible = realEligible.isEmpty
            ? allEligible : realEligible
        guard let topQuality = eligible
            .map(\.info.qualityRank).max() else { return nil }
        func continuityPick(
            _ candidates: [RankedStream]
        ) -> RankedStream? {
            candidates
                .filter { $0.info.qualityRank == topQuality }
                .enumerated().max {
                    ($0.element.score, -$0.offset)
                        < ($1.element.score, -$1.offset)
                }?.element
        }
        // Same release as the previous episode, top
        // quality tier only.
        if let group = store.lastBingeGroups[preview.id],
           let same = continuityPick(eligible.filter {
               $0.stream.behaviorHints?.bingeGroup == group
           }) {
            return same
        }
        // Server memory: if last chosen signature is
        // available again at the top quality, prefer it
        // (auto-restore).
        if let memory = store.serverMemory(metaID: preview.id),
           !memory.signature.isEmpty {
            let remembered = continuityPick(
                eligible.filter { ranked in
                    ranked.signature == memory.signature
                        || StreamRanker.signature(
                            addonName: ranked.addonID,
                            info: ranked.info)
                            == memory.signature
                })
            if let remembered { return remembered }
            // Same quality/HDR as last time on this show
            // (item 38) — only when that remembered
            // quality IS the top quality now available;
            // a better quality breaks the continuity.
            // Signature is
            // addon|qualityLabel|remux|hdr|codec|audio.
            let parts = memory.signature
                .split(separator: "|", omittingEmptySubsequences: false)
                .map(String.init)
            if parts.count >= 4, !parts[1].isEmpty,
               let sameQuality = continuityPick(
                eligible.filter { ranked in
                    ranked.info.qualityLabel == parts[1]
                        && (parts[3].isEmpty
                            || ranked.info.hdr.rawValue == parts[3])
                }) {
                return sameQuality
            }
        }
        // Best auto candidate, earliest in add-on order
        // on ties (score bands: quality, language,
        // preferences).
        return eligible.enumerated().max {
            ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset)
        }?.element
    }

    /// Move focus into the stream list: the FIRST stream in
    /// displayed order (the filter/sort order the panel shows),
    /// else the «إعداداتي» card. Focusing the best-scored stream
    /// instead opened the panel scrolled mid-list, which read
    /// as if the list itself were in arrival order. If streams
    /// have not arrived
    /// yet and `allowPending` is set, remember the intent and
    /// apply it in loadStreams; once loading has finished a
    /// missing target clears the intent instead of leaving a
    /// stale pending flag that would yank focus on a later
    /// episode load. Returns true when focus moved or the move
    /// was deferred, false when there is nowhere to land (the
    /// caller then explains in place and focus stays put, so
    /// the remote is never trapped or silently dropped).
    @discardableResult
    private func focusStreamList(allowPending: Bool = true)
        -> Bool {
        let focusable = displayedStreams.filter {
            $0.stream.isPlayable || $0.stream.isDebridResolvable
        }
        let target: String?
        if let first = focusable.first {
            target = first.id
        } else if mySettingsStream != nil {
            target = "my-settings"
        } else {
            target = nil
        }
        guard let target else {
            pendingStreamFocus = allowPending
            return allowPending
        }
        pendingStreamFocus = false
        // Let the scroll settle, then hand focus over; the focus
        // engine keeps the focused row on screen (scroll
        // follows focus into the list). Guarded: an episode/
        // profile change inside the delay cancels the yank.
        let episodeID = activeVideoID
        let profileID = store.activeProfileID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard episodeID == activeVideoID,
                  profileID == store.activeProfileID,
                  // Panel closed inside the delay: never yank
                  // focus into a list that is no longer on screen.
                  showSourcesPanel else {
                return
            }
            focusedAction = nil
            focusedStreamID = target
        }
        return true
    }

    private static func containsArabic(_ text: String) -> Bool {
        // Arabic LETTERS only (L10n): Arabic-Indic digits
        // or punctuation in an English synopsis must not
        // count as Arabic (build 50, item 5).
        L10n.containsArabic(text)
    }

    /// Build 50, item 5: a metadata refresh (a later
    /// partial answer, the final merged answer, a retry,
    /// the Cinemeta fallback) must never overwrite an
    /// Arabic work/episode synopsis already on screen
    /// with an English/non-Arabic one. Wholesale
    /// `detail = refreshed` did exactly that whenever
    /// the Arabic answer arrived first and a later
    /// refresh answered English-only. Arabic UI only:
    /// an English UI keeps following the refresh.
    private func preservingArabicSynopses(
        from previous: MetaDetail?,
        into refreshed: MetaDetail) -> MetaDetail {
        guard store.settings.language == .arabic
        else { return refreshed }
        var result = refreshed
        func arabicCandidate(
            _ values: [String?]) -> String? {
            values.compactMap { $0 }.first {
                Self.containsArabic($0)
                    && !$0.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
            }
        }
        func isArabic(_ value: String?) -> Bool {
            value.map(Self.containsArabic) ?? false
        }
        // Work synopsis: previous detail, else the
        // preview that opened the page.
        if !isArabic(result.description),
           let kept = arabicCandidate(
               [previous?.description,
                preview.description]) {
            result.description = kept
        }
        // Episode synopses, matched by season+episode
        // (then id, mirroring AddonClient.mergedVideos).
        if let previousVideos = previous?.videos,
           var videos = result.videos {
            func key(_ video: MetaVideo) -> String {
                if let season = video.season,
                   let episode = video.episodeNumber {
                    return "s\(season)e\(episode)"
                }
                return video.id
            }
            var keptByKey: [String: String] = [:]
            for video in previousVideos {
                if let kept = arabicCandidate(
                    [video.overview, video.description]) {
                    keptByKey[key(video)] = kept
                }
            }
            if !keptByKey.isEmpty {
                for index in videos.indices {
                    let current = arabicCandidate(
                        [videos[index].overview,
                         videos[index].description])
                    if current == nil,
                       let kept = keptByKey[
                           key(videos[index])] {
                        videos[index].overview = kept
                    }
                }
                result.videos = videos
            }
        }
        return result
    }

    /// Synopsis choice (items 33/36): when the UI is Arabic and
    /// any candidate description is Arabic, prefer it over an
    /// English one from another add-on/preview.
    private var preferredDescription: String? {
        let candidates = [detail?.description, preview.description]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty }
        if store.settings.language == .arabic {
            if let arabic = candidates.first(
                where: Self.containsArabic) {
                return arabic
            }
        }
        return candidates.first
    }

    private func runSpeedTest() {
        guard !speedTesting else { return }
        // Direct streams only: a Debrid (infoHash) pick has no URL
        // to sample until resolved.
        guard let candidate = bestStream
                ?? displayedStreams
                    .filter({ $0.stream.isPlayable })
                    .max(by: { $0.score < $1.score }),
              let urlString = candidate.stream.url,
              let url = URL(string: urlString) else {
            speedTestText = store.tr(
                "ما في رابط مباشر نقيس عليه. القياس يتم بسحب عيّنة من رابط تشغيل عندك، بدون أي خدمة خارجية.",
                "No direct stream to measure. The test samples a stream URL you already have; no external service.")
            return
        }
        speedTesting = true
        speedTestText = store.tr(
            "جارٍ سحب عيّنة صغيرة من الرابط لقياس السرعة الفعلية…",
            "Sampling the stream to measure real throughput…")
        speedGeneration += 1
        let generation = speedGeneration
        let episodeID = activeVideoID
        let profileID = store.activeProfileID
        speedTask?.cancel()
        speedTask = Task { @MainActor in
            let result = await NetworkSpeedTester.measure(
                url: url, headers: candidate.stream.requestHeaders)
            guard generation == speedGeneration,
                  episodeID == activeVideoID,
                  profileID == store.activeProfileID else {
                return
            }
            speedTesting = false
            if let result {
                speedTestText = store.tr(
                    "السرعة المقاسة من هذا الرابط: \(String(format: "%.0f", result.mbps)) Mbps (عيّنة \(result.bytesSampled / 1_000_000) MB خلال \(String(format: "%.1f", result.seconds)) ثانية). \(result.recommendationArabic)",
                    "Measured from this stream: \(String(format: "%.0f", result.mbps)) Mbps. \(result.recommendationArabic)")
            } else {
                speedTestText = store.tr(
                    "ما قدرنا نقيس من هذا الرابط (قد يرفض طلبات العيّنة). جرّب رابطًا آخر.",
                    "Could not measure from this stream (it may reject sample requests). Try another stream.")
            }
        }
    }

    /// Detail fields, but an Arabic preview name/genres are
    /// not overwritten by an English detail answer when the
    /// UI is Arabic (description already preferred Arabic;
    /// title/genres were not).
    private var meta: MetaPreview {
        guard var merged = detail?.asPreview else {
            return preview
        }
        if store.settings.language == .arabic {
            if !Self.containsArabic(merged.name),
               Self.containsArabic(preview.name) {
                merged.name = preview.name
            }
            let detailGenres = merged.genres ?? []
            let previewGenres = preview.genres ?? []
            if !detailGenres.contains(where: Self.containsArabic),
               previewGenres.contains(where: Self.containsArabic) {
                merged.genres = previewGenres
            }
            // Build 50, item 5: an Arabic preview synopsis
            // wins over a non-Arabic detail answer too —
            // filling only a nil let an English refresh
            // overwrite the Arabic story on this surface
            // (preferredDescription already preferred
            // Arabic; `meta` feeds the other surfaces).
            if AddonClient.synopsisWins(
                candidate: preview.description,
                over: merged.description) {
                merged.description = preview.description
            }
        }
        if merged.poster == nil { merged.poster = preview.poster }
        if merged.logo == nil { merged.logo = preview.logo }
        if merged.background == nil {
            merged.background = preview.background
        }
        if merged.runtime == nil {
            merged.runtime = preview.runtime
        }
        if merged.certification == nil {
            merged.certification = preview.certification
        }
        return merged
    }

    /// Detail artwork defaults to maximum quality (TMDB original /
    /// largest CDN variant), decoded at display size. The Layout
    /// setting can turn this off to follow poster quality instead.
    private var detailQuality: PosterQuality? {
        store.settings.detailArtworkMaxQuality ? .uhd4k : nil
    }
    private var videos: [MetaVideo] { detail?.videos ?? [] }
    private var isSeries: Bool { !videos.isEmpty }

    /// Every local key one episode's progress/watched state
    /// may be stored under: the add-on video id, the IMDb-form
    /// request id, and the Trakt-canonical id. Reading only
    /// `video.id` showed no progress (or another episode's)
    /// whenever Trakt/Infuse had written under the canonical
    /// form and the metadata add-on keyed videos differently.
    private func episodeKeys(_ video: MetaVideo) -> [String] {
        let imdbID = detail?.resolvedIMDbID
            ?? preview.resolvedIMDbID
        let requestID = video.streamRequestID(imdbID: imdbID)
        var keys = [video.id, requestID]
        // Fold every tt/tmdb spelling of this episode: the
        // player/Trakt may have stored watched/progress under
        // tt…:S:E while this meta keys videos tmdb:…:S:E (or
        // the reverse), and reading only video.id left the
        // eye off for episodes actually watched (item 7).
        let metaIDs = [preview.id, detail?.id, imdbID]
            .compactMap { $0 }
        for metaID in metaIDs {
            for baseID in [video.id, requestID] {
                if let identity = TraktIdentity.parse(
                    videoID: baseID, metaID: metaID,
                    type: "series") {
                    keys += identity.allLocalVideoIDs
                }
            }
        }
        // Bare title id + coordinates, for namespaces
        // TraktIdentity cannot parse (and for a video id
        // that carries no S:E suffix of its own).
        if let season = video.season,
           let episode = video.episodeNumber {
            for base in metaIDs {
                keys.append("\(base):\(season):\(episode)")
            }
        }
        var seen: Set<String> = []
        return keys.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }
    }

    private func episodeProgress(_ video: MetaVideo) -> Double {
        // Most-recent write across identity aliases
        // (build 44, item 3): MAX let an older 90% under
        // one alias shadow a newer rewind-and-stop at
        // 20% under another (wrong resume, wrong default
        // episode). Unstamped legacy entries still take
        // the furthest among themselves (AppStore).
        store.storedProgress(keys: episodeKeys(video))?
            .fraction ?? 0
    }

    /// Absolute resume seconds for an episode: stored
    /// file seconds first, fraction x meta runtime only
    /// for legacy/Trakt entries (AppStore.resumeSeconds).
    private func episodeResumeSeconds(
        _ video: MetaVideo) -> Double {
        store.resumeSeconds(
            keys: episodeKeys(video),
            metaRuntimeMinutes: parsedRuntimeMinutes)
    }

    /// Movie identity aliases: preview/detail ids, the IMDb
    /// id, and both Trakt spellings (tt… and tmdb:…) folded
    /// together, so a watched mark stored under either
    /// spelling shows the eye (item 7).
    private var movieKeys: [String] {
        let imdbID = detail?.resolvedIMDbID
            ?? preview.resolvedIMDbID
        var keys = [preview.id, detail?.id, imdbID]
            .compactMap { $0 }
        for videoID in keys {
            for metaID in keys where metaID != videoID {
                if let identity = TraktIdentity.parse(
                    videoID: videoID, metaID: metaID,
                    type: "movie") {
                    keys += identity.allLocalVideoIDs
                }
            }
        }
        var seen: Set<String> = []
        return keys.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }
    }

    private func movieProgress() -> Double {
        // Most-recent across aliases, as episodes above.
        store.storedProgress(keys: movieKeys)?.fraction ?? 0
    }

    private func movieResumeSeconds() -> Double {
        store.resumeSeconds(
            keys: movieKeys,
            metaRuntimeMinutes: parsedRuntimeMinutes)
    }

    // MARK: Watched eye + manual off (item 7)
    //
    // Automatic marking (player threshold / next-episode
    // advance) lives in PlayerEngine/AppStore. The detail
    // page's half: reflect the stored IDs under every alias
    // spelling, and respect a manual eye-off — AppStore
    // records manual unmarks (setWatched source .manual)
    // and auto-marking must never undo them; the eye here
    // also stays off if a Trakt pull re-added the mark
    // underneath a manual off.
    private func isManualWatchedOff(keys: [String],
                                    type: String) -> Bool {
        keys.contains {
            store.isAutoWatchedSuppressed(
                videoID: $0, metaID: preview.id, type: type)
        }
    }

    private func isEpisodeWatched(_ video: MetaVideo) -> Bool {
        let keys = episodeKeys(video)
        return keys.contains { store.isWatched(videoID: $0) }
            && !isManualWatchedOff(keys: keys, type: "series")
    }

    private func toggleEpisodeWatched(_ video: MetaVideo) {
        let keys = episodeKeys(video)
        if isEpisodeWatched(video) {
            // Manual off under the video id AND every stored
            // alias spelling, so neither the canonical key
            // nor the next auto-mark resurrects the eye.
            store.setWatched(
                videoID: video.id, watched: false,
                metaID: preview.id, type: preview.type)
            for key in keys where key != video.id
                && store.isWatched(videoID: key) {
                store.setWatched(
                    videoID: key, watched: false,
                    metaID: preview.id, type: preview.type)
            }
        } else {
            // Manual mark: clears AppStore's manual-off
            // record for these aliases and stores the
            // canonical spelling.
            store.setWatched(
                videoID: video.id, watched: true,
                metaID: preview.id, type: preview.type)
        }
        refreshDefaultEpisode()
    }

    private func toggleMovieWatched() {
        if activeWatched {
            store.setWatched(
                videoID: preview.id, watched: false,
                metaID: preview.id, type: preview.type)
            for key in movieKeys where key != preview.id
                && store.isWatched(videoID: key) {
                store.setWatched(
                    videoID: key, watched: false,
                    metaID: preview.id, type: preview.type)
            }
        } else {
            store.setWatched(
                videoID: preview.id, watched: true,
                metaID: preview.id, type: preview.type)
        }
    }

    /// Default episode / season on entry (Rakan,
    /// 2026-12-26): an unwatched show opens on season 1;
    /// a show being watched opens on the season reached.
    /// The old logic took the FIRST in-progress / first
    /// unwatched episode in list order, so any order or
    /// watched-state slip (add-on list order, a stray
    /// watched mark in season 1) landed unwatched shows
    /// on season 2. Now the pool is explicitly sorted by
    /// (season, episode) and the default is derived from
    /// the FURTHEST point reached: the latest in-progress
    /// episode, or the next unwatched after the latest
    /// watched one; with no progress at all it is simply
    /// the first regular episode (S1E1). Specials
    /// (season 0) only when nothing regular exists.
    private var defaultVideo: MetaVideo? {
        func broadcastOrder(_ list: [MetaVideo])
            -> [MetaVideo] {
            list.sorted { a, b in
                let seasonA = a.season ?? 1
                let seasonB = b.season ?? 1
                if seasonA != seasonB {
                    return seasonA < seasonB
                }
                return (a.episodeNumber ?? Int.max)
                    < (b.episodeNumber ?? Int.max)
            }
        }
        let regular = broadcastOrder(
            videos.filter { ($0.season ?? 1) >= 1 })
        let pool = regular.isEmpty
            ? broadcastOrder(videos) : regular
        guard !pool.isEmpty else { return nil }
        var reachedIndex: Int?
        for (index, video) in pool.enumerated() {
            let progress = episodeProgress(video)
            if progress > 0, progress < 0.95,
               !isEpisodeWatched(video) {
                reachedIndex = index
            }
        }
        if let lastWatched = pool.lastIndex(where: {
            isEpisodeWatched($0)
        }) {
            let nextUp = pool.indices.first {
                $0 > lastWatched
                    && !isEpisodeWatched(pool[$0])
            } ?? lastWatched
            reachedIndex = max(reachedIndex ?? nextUp,
                               nextUp)
        }
        if let reachedIndex {
            return pool[reachedIndex]
        }
        return pool.first
    }

    private func refreshDefaultEpisode() {
        defaultVideoID = defaultVideo?.id
    }

    /// Local identity of the active item: selected episode,
    /// else the default episode, else the item itself.
    private var activeVideoID: String {
        selectedVideoID ?? defaultVideoID
            ?? videos.first?.id ?? preview.id
    }

    private var activeVideo: MetaVideo? {
        videos.first { $0.id == activeVideoID }
    }

    private var activeWatched: Bool {
        if let activeVideo { return isEpisodeWatched(activeVideo) }
        return movieKeys.contains {
            store.isWatched(videoID: $0)
        } && !isManualWatchedOff(keys: movieKeys,
                                       type: "movie")
    }

    /// Series-ness before episodes load too (type says series
    /// even while `videos` is still empty): Play on a series
    /// keeps one-click best-stream behaviour, Play on a movie
    /// opens the sources panel.
    private var isEpisodicTitle: Bool {
        AddonResource.canonicalType(preview.type) == "series"
            || AddonResource.canonicalType(
                detail?.type ?? "") == "series"
            || !videos.isEmpty
    }

    /// ID add-ons are queried with for streams/subtitles, or
    /// nil when there is nothing legitimate to ask for yet.
    /// For a series that means: no episode known/selected yet
    /// (detail still loading, or meta carried no videos) —
    /// never fall back to the series-level ID, which stream
    /// add-ons either reject or answer with wrong/season-pack
    /// results that then flash/replace the episode's streams.
    /// Episode IDs prefer IMDb form `tt…:S:E` (see
    /// `MetaVideo.streamRequestID`).
    private var streamRequestID: String? {
        if let activeVideo {
            return activeVideo.streamRequestID(
                imdbID: detail?.resolvedIMDbID
                    ?? preview.resolvedIMDbID)
        }
        if isEpisodicTitle { return nil }
        // Movies: stream add-ons key by IMDb tt… even when
        // the catalog/meta ID is tmdb:/etc. Episodes already
        // converted above; movies used to send the raw
        // catalog ID and every tt-only add-on answered empty.
        return detail?.resolvedIMDbID
            ?? preview.resolvedIMDbID ?? preview.id
    }

    /// Canonical type for stream/subtitle requests: tv/show/
    /// tvshow -> series, film -> movie (detail wins over
    /// preview, as before).
    private var canonicalStreamType: String {
        AddonResource.canonicalType(detail?.type ?? preview.type)
    }

    /// Candidate stream IDs in try order: primary request ID,
    /// then preview/detail/active-video IDs, deduped. Stream
    /// add-ons key by different forms (tt… vs tmdb:… vs the
    /// raw episode id); alternates are tried sequentially
    /// only while no playable/debrid stream has arrived.
    private var candidateStreamIDs: [String] {
        var ids: [String] = []
        for candidate in [streamRequestID, preview.id,
                          detail?.id, activeVideo?.id] {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !ids.contains(trimmed) {
                ids.append(trimmed)
            }
        }
        return ids
    }

    /// The other ID form (catalog/meta ID vs IMDb ID), tried
    /// only when the primary form returns no usable streams.
    private var alternateStreamRequestID: String? {
        candidateStreamIDs.dropFirst().first
    }

    /// Episode after the active one, for تخطي النهاية والحلقة التالية.
    private var nextVideo: MetaVideo? {
        guard let index = videos.firstIndex(
            where: { $0.id == activeVideoID }),
              index + 1 < videos.count else { return nil }
        return videos[index + 1]
    }

    /// Episode before the active one, for the player's
    /// previous-episode control.
    private var previousVideo: MetaVideo? {
        guard let index = videos.firstIndex(
            where: { $0.id == activeVideoID }),
              index > 0 else { return nil }
        return videos[index - 1]
    }

    /// Player next/previous (and outro skip → next): close the
    /// player, select that episode, and auto-play the link
    /// matching «إعداداتي» once its streams finish loading
    /// (pendingAutoPlayNext in loadStreams; no match = focus
    /// lands in the source list instead of a dead end).
    private var playerEpisodeRows: [PlayerEpisodeRow] {
        videos.map { video in
            let season = video.season ?? 1
            let number = video.episodeNumber ?? 0
            return PlayerEpisodeRow(
                id: video.id, season: season,
                title: "S\(season)E\(number) · "
                    + video.displayTitle,
                detail: episodeOverview(video) ?? "",
                isCurrent: video.id == activeVideoID)
        }
    }

    private var playerSourceRows: [PlayerSourceRow] {
        displayedStreams.map { ranked in
            PlayerSourceRow(
                id: ranked.id,
                title: streamServerLine(ranked)
                    + " · " + ranked.addonName,
                detail: streamDetailLines(ranked.info)
                    .joined(separator: " · "),
                isCurrent: ranked.id == currentRankedID,
                playable: ranked.stream.isPlayable
                    || ranked.stream.isDebridResolvable)
        }
    }

    private func switchSourceFromPlayer(
        _ rankedID: String, seconds: Double) {
        guard let ranked = displayedStreams.first(
            where: { $0.id == rankedID }) else { return }
        // The player may have changed the subtitle choice
        // (file/automatic/embedded/off): re-read memory
        // before replaying, never the stale selection.
        restoreSubtitleChoice(force: true)
        sourceSwitchInFlight = true
        playback = nil
        playInFlight = false
        openSourcesPanel(returnEpisodeID: activeVideoID)
        playStream(ranked.stream,
                   addonName: ranked.addonName,
                   addonID: ranked.addonID,
                   rankedID: ranked.id,
                   resumeOverride: seconds)
    }

    private func moveToEpisode(_ video: MetaVideo?) {
        guard let video else { return }
        let current = displayedStreams.first {
            $0.id == currentRankedID
        }
        let group = current?.stream.behaviorHints?
            .bingeGroup ?? store.lastBingeGroups[preview.id]
        let signature = current?.signature
            ?? store.serverMemory(metaID: preview.id)?
                .signature
        episodeTransitionCover = true
        playback = nil
        playInFlight = false
        selectEpisode(video)
        // Set AFTER selectEpisode, which clears stale intents.
        pendingPreviousSourceGroup =
            (group?.isEmpty == false) ? group : nil
        pendingPreviousSourceSignature =
            (signature?.isEmpty == false)
                ? signature : nil
        pendingNextEpisodeAutoPlay = true
        pendingAutoPlayNext = true
    }

    /// Build 58 autoplay pick for a next episode: keep
    /// the previous episode's source when it exists
    /// here (bestStream already prefers it); only when
    /// it is truly unavailable fall to the next-best
    /// source in the established ordering/preferences
    /// and flag the change for «تم تغيير المصدر».
    private func nextEpisodeAutoPlayPick(
        final: Bool = true)
        -> (ranked: RankedStream, changed: Bool)? {
        let group = pendingPreviousSourceGroup
        let signature = pendingPreviousSourceSignature
        let sameAvailable = rankedStreams.contains {
            ranked in
            (group != nil && !group!.isEmpty
                && ranked.stream.behaviorHints?
                    .bingeGroup == group)
                || (signature != nil
                    && !signature!.isEmpty
                    && (ranked.signature == signature
                        || StreamRanker.signature(
                            addonName: ranked.addonID,
                            info: ranked.info)
                            == signature))
        }
        // Partial answers cannot prove the same source
        // is unavailable — its add-on may not have
        // answered yet. Wait for the final load before
        // declaring a change.
        if !final,
           (group != nil || signature != nil
            || exactLastSourcePick() == nil
                && store.serverMemory(
                    metaID: preview.id)?
                    .lastStreamName != nil),
           !sameAvailable,
           exactLastSourcePick() == nil {
            return nil
        }
        if let best = bestStream {
            let changed = pendingNextEpisodeAutoPlay
                && (group != nil || signature != nil)
                && !sameAvailable
            return (best, changed)
        }
        // Nothing auto-qualifies under preferences:
        // still play the next-best displayed source
        // directly instead of dead-ending in the panel.
        guard pendingNextEpisodeAutoPlay,
              let fallback = displayedStreams.first(where: {
                  $0.stream.isPlayable
                      || $0.stream.isDebridResolvable
              }) else { return nil }
        return (fallback, !sameAvailable
            && (group != nil || signature != nil))
    }

    /// Single episode-switch path: per-episode state that must
    /// not leak into the next episode is reset here (the
    /// previous episode's subtitle file, Arabic-subtitle flag,
    /// notes and speed result used to carry over).
    private func selectEpisode(_ video: MetaVideo) {
        let changed = video.id != activeVideoID
        let previousRequestID = streamRequestID
        selectedVideoID = video.id
        if let season = video.season,
           seasons.contains(season) {
            selectedSeason = season
        }
        guard changed else { return }
        // The previous episode's streams must not stay visible/
        // playable under the new selection (the sources panel
        // opens immediately on episode press, before the new
        // loadStreams run clears them). Only when the request
        // actually changes, or no load would ever refill them.
        if streamRequestID != previousRequestID {
            streamGroups = []
            cachedRanked = []
            cachedDisplayed = []
            cachedBest = nil
            cachedMySettings = nil
            rankedSignature = 0
            subtitles = []
            subtitleAnsweringID = nil
            isLoadingStreams = true
        }
        // Intents belong to the press that created them: a
        // season-chip/manual switch must not inherit a pending
        // auto-play/focus from the previous episode, and
        // per-episode notes/confirmations must not leak.
        pendingAutoPlayNext = false
        pendingNextEpisodeAutoPlay = false
        pendingPreviousSourceGroup = nil
        pendingPreviousSourceSignature = nil
        pendingStreamFocus = false
        focusedStreamID = nil
        pendingUncachedKey = nil
        debridStatus = nil
        externalPlayerMessage = nil
        streamsFailed = false
        speedGeneration += 1
        speedTask?.cancel()
        speedTesting = false
        arabicSubtitles = nil
        actionNote = nil
        mySettingsNote = nil
        speedTestText = nil
        restoreSubtitleChoice()
    }

    /// Subtitle-file memory is per EPISODE (files are
    /// episode-specific); the remembered subtitle LANGUAGE
    /// stays per show in server memory.
    private var subtitleMemoryKey: String {
        isSeries ? preview.id + "|" + activeVideoID : preview.id
    }

    /// Alias forms of the memory key (IMDb-id and detail-id
    /// bases): a choice written under one form must
    /// restore under the other, and writes/clears cover
    /// both (build 62).
    private var subtitleAliasMemoryKeys: [String] {
        var bases: [String] = []
        for base in [detail?.resolvedIMDbID,
                     preview.resolvedIMDbID,
                     detail?.id] {
            guard let base, !base.isEmpty,
                  base != preview.id,
                  !bases.contains(base) else { continue }
            bases.append(base)
        }
        return bases.map {
            isSeries ? $0 + "|" + activeVideoID : $0
        }
    }

    /// Memory for the exact episode key, alias forms as
    /// fallback (first entry carrying any subtitle state).
    private var subtitleMemory: ServerMemory? {
        let keys = [subtitleMemoryKey]
            + subtitleAliasMemoryKeys
        for key in keys {
            if let memory = store.serverMemory(metaID: key),
               memory.subtitleURL != nil
                   || memory.subtitleMode != nil {
                return memory
            }
        }
        return keys.lazy.compactMap {
            store.serverMemory(metaID: $0)
        }.first
    }

    /// Candidate IDs for subtitle fetches, in try order,
    /// with the same series S:E suffix rule streams use:
    /// a bare show ID gets this episode's suffix, a form
    /// already carrying a different suffix is dropped.
    private var subtitleCandidateIDs: [String] {
        var ids = candidateStreamIDs
        if canonicalStreamType == "series",
           let primary = streamRequestID {
            let parts = primary.split(separator: ":")
            if parts.count >= 3,
               let season = Int(parts[parts.count - 2]),
               let episode = Int(parts[parts.count - 1]) {
                let suffix = ":\(season):\(episode)"
                var fixed: [String] = []
                for id in ids {
                    let fields = id.split(separator: ":")
                    let bare = fields.count == 1
                        || (fields.count == 2
                            && Int(fields[0]) == nil)
                    let full = bare ? id + suffix : id
                    if full.hasSuffix(suffix),
                       !fixed.contains(full) {
                        fixed.append(full)
                    }
                }
                ids = fixed
            }
        }
        return ids
    }

    private func restoreSubtitleChoice(force: Bool = false) {
        let key = subtitleMemoryKey
        // Guest picks are never persisted; a force-restore
        // for the same episode must not wipe the in-session
        // selection memory never stored.
        if force, store.isGuestMode,
           subtitleRestoredKey == key {
            return
        }
        guard force || subtitleRestoredKey != key else {
            return
        }
        subtitleRestoredKey = key
        let memory = subtitleMemory
        // Explicit embedded/off/automatic state must not
        // resurrect a stale file URL.
        if let mode = memory?.subtitleMode,
           mode != "file" {
            selectedSubtitleURL = nil
            selectedSubtitleLanguage = nil
            return
        }
        selectedSubtitleURL = memory?.subtitleURL
        selectedSubtitleLanguage =
            memory?.subtitleLanguage
    }

    // MARK: Global stream filters
    //
    // Quality/HDR/remux chips persist across titles (they used
    // to reset on every detail page); sort already lives in
    // Settings and is written back on change below.

    private func loadGlobalFilters() {
        // Global default from Settings > جودة المحتوى; chips
        // below are a per-title override for this page only.
        // Re-applied on appear/settings change until the user
        // overrides on this title (previously read once, so a
        // global change never reached an already-open page).
        guard !filtersOverridden else { return }
        let rank = store.settings.contentQualityRank
        qualityFilter = (1...4).contains(rank) ? rank : nil
        hdrFilter = HDRKind(rawValue: store.settings.contentHDRFilter)
        remuxOnlyFilter = store.settings.contentRemuxOnly
        refreshDisplayedCache()
    }
    /// Chip tap: per-title override only; never writes the
    /// global setting, so it cannot leak to other titles.
    private func saveGlobalFilters() {
        filtersOverridden = true
        refreshDisplayedCache()
    }

    /// Shown when no metadata add-on answered: the preview
    /// still renders, but episodes/cast/ratings need a retry
    /// instead of a silent dead page.
    private var detailRetryBanner: some View {
        HStack(spacing: 24) {
            Text(store.tr(
                "ما قدرنا نجلب تفاصيل هذا العنوان من إضافاتك (الحلقات/الطاقم/التقييمات).",
                "Could not load this title's details from your add-ons (episodes/cast/ratings)."))
                .font(.readex(size: 27))
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                detailFailed = false
                detailRetryToken += 1
            } label: {
                DetailPillLabel(
                    title: store.tr("إعادة المحاولة", "Retry"),
                    symbol: "arrow.clockwise",
                    palette: store.palette)
            }
            .buttonStyle(SnowyGlassFocusButtonStyle(
                cornerRadius: 38, scale: 1.04))
        }
        .padding(24)
        .frostedGlass(cornerRadius: 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
    }

    var body: some View {
        ScrollView {
            // Approved mockup order, rich but organized:
            // hero (poster + transparent right-side
            // title/ratings/synopsis/cast/icon actions), then
            // seasons/episodes, cast and similar. Sources are
            // NOT on this page anymore: pressing an episode
            // (or Play/Source on a movie) opens them in the
            // side panel below, Stremio-style.
            VStack(alignment: .leading, spacing: 48) {
                header
                if detailFailed { detailRetryBanner }
                if isSeries { episodesSection }
                // Full cast (the header row is only the
                // first 8 circles; this section existed but
                // was never placed on the page).
                if !castMembers.isEmpty { castSection }
                similarSection
            }
            // Shared tvOS margins, measured from the screen
            // edge (the scroll view ignores the safe area
            // below, so these are the true 90/60 insets and
            // are not stacked on top of the system inset).
            .padding(.horizontal, WamdaMetrics.sideMargin)
            .padding(.vertical, WamdaMetrics.verticalMargin)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Full-screen page over the full-screen backdrop;
        // content carries the 90/60 margins itself. Focus
        // starts on Play and the scroll view follows focus
        // in all four directions from there.
        .ignoresSafeArea()
        .focusSection()
        // Item 5: exactly ONE focus indicator. No
        // .defaultFocus here — it competed with the manual
        // initial-focus assignment in onAppear and could
        // paint a second highlighted element. Initial focus
        // is set once, manually, below; every button draws
        // its single snowy-glass ring via
        // SnowyGlassFocusButtonStyle and labels draw none.
        // While the sources panel is open the page underneath
        // leaves the focus path entirely, so directional
        // presses can never land behind the panel.
        .disabled(showSourcesPanel || showSimilar)
        .background { detailBackdrop }
        .overlay {
            if showSourcesPanel {
                sourcesPanel
                    .transition(.move(edge: .leading)
                        .combined(with: .opacity))
            }
            if showSimilar {
                similarPanel
                    .transition(.opacity)
            }
            if episodeTransitionCover, playback == nil,
               !showSourcesPanel {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 24) {
                        ProgressView()
                            .controlSize(.large)
                        Text(autoPlayFromContinue
                            ? store.tr(
                                "جارٍ تجهيز التشغيل…",
                                "Preparing playback…")
                            : store.tr(
                                "جارٍ تجهيز الحلقة التالية…",
                                "Preparing the next episode…"))
                            .font(.readex(size: 28,
                                          weight: .semibold))
                            .foregroundColor(.white)
                        Button {
                            episodeTransitionCover = false
                            pendingAutoPlayNext = false
                            openSourcesPanel(
                                returnEpisodeID:
                                    activeVideoID)
                        } label: {
                            Text(store.tr(
                                "اختيار مصدر يدوياً",
                                "Choose a source manually"))
                                .font(.readex(size: 24,
                                              weight: .semibold))
                                .padding(.horizontal, 28)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(
                            SnowyGlassFocusButtonStyle(
                                cornerRadius: 999,
                                scale: 1.04))
                    }
                }
                .transition(.opacity)
            }
        }
        // Menu/back closes the sources panel first (focus
        // returns to the episode/action that opened it);
        // with no panel it pops exactly this page (never
        // exits the app).
        .onExitCommand {
            if showSourcesPanel {
                closeSourcesPanel()
            } else if showSimilar {
                closeSimilar()
            } else {
                dismiss()
            }
        }
        .fullScreenCover(item: $playback) { request in
            PlayerView(request: request,
                       onNextEpisode: nextVideo == nil
                           ? nil : { moveToEpisode(nextVideo) },
                       onPreviousEpisode: previousVideo == nil
                           ? nil : { moveToEpisode(previousVideo) },
                       episodeRows: playerEpisodeRows,
                       sourceRows: playerSourceRows,
                       onSelectEpisode: { id in
                           moveToEpisode(videos.first {
                               $0.id == id
                           })
                       },
                       onSelectSource: { id, seconds in
                           switchSourceFromPlayer(
                               id, seconds: seconds)
                       })
                .environmentObject(store)
                .environment(\.detailWorkTint, nil)
                .environment(\.detailWorkOnTint, nil)
        }
        .onChange(of: playback?.id) { _, id in
            if id != nil { episodeTransitionCover = false }
        }
        .onChange(of: showSourcesPanel) { _, shown in
            if shown { episodeTransitionCover = false }
        }
        .sheet(isPresented: $showComparison) {
            ServerComparisonView(
                streams: displayedStreams,
                arabicSubtitles: arabicSubtitles) { ranked in
                showComparison = false
                playStream(ranked.stream, addonName: ranked.addonName, addonID: ranked.addonID, rankedID: ranked.id)
            }
            .environmentObject(store)
            .environment(\.detailWorkTint, nil)
            .environment(\.detailWorkOnTint, nil)
        }
        .task {
            // Automatic Trakt pull when opening a title (debounced).
            await store.trakt.pullSync()
        }
        .onAppear {
            // Hide RootView's clock on the title page, from
            // ANY entry route (Root/Home/Browse destinations,
            // similar titles, person works). Posted by the
            // page itself so no destination can bypass it;
            // RootView counts, so stacked detail pages keep
            // it hidden until the last one leaves.
            NotificationCenter.default.post(
                name: .wamdaDetailPageAppeared, object: nil)
            CrashBreadcrumb.mark("detail:appear")
            // Land focus on Play once the hierarchy exists
            // (first appearance only, so returning from the
            // player does not yank focus back).
            if !didSetInitialFocus {
                didSetInitialFocus = true
                DispatchQueue.main.async { focusedAction = .play }
            }
            // Sort is global (chip writes Settings), so a
            // change made in Settings reaches this page on
            // return instead of the first-appear snapshot.
            if autoPlayFromContinue,
               !continueAutoPlayStarted {
                // Arm before streams land; loadStreams
                // consumes pendingAutoPlayNext exactly
                // once (partial grace or final), and the
                // black cover hides this page meanwhile.
                episodeTransitionCover = true
                pendingAutoPlayNext = true
            }
            sortOrderLoaded = true
            sortOrder = store.settings.streamSortOrder
            filtersLoaded = true
            loadGlobalFilters()
            refreshRankedCache()
            refreshDefaultEpisode()
            if !subtitleChoiceLoaded {
                subtitleChoiceLoaded = true
                restoreSubtitleChoice()
            }
        }
        .onChange(of: preview.id) { _, _ in
            // View state reused for another title must not
            // carry the previous show's season/episode
            // selection into this one.
            selectedSeason = nil
            selectedVideoID = nil
            seasonPosters = [:]
            extractedWorkColor = nil
            extractedWorkColorURL = nil
            countryName = nil
            originalLanguageCode = nil
            isSpinoff = false
            showSimilar = false
            refreshDefaultEpisode()
        }
        .onChange(of: focusedAction) { _, action in
            // One focus owner at a time: returning to the action
            // row clears any stale stream-list/episode target.
            if action != nil {
                focusedStreamID = nil
                focusedEpisodeID = nil
            }
        }
        .onChange(of: focusedStreamID) { _, streamID in
            // Symmetric: focus entering the stream list clears
            // the action-row/episode targets (dual-cursor guard).
            if streamID != nil {
                focusedAction = nil
                focusedEpisodeID = nil
            }
        }
        .onChange(of: focusedEpisodeID) { _, episodeID in
            if episodeID != nil {
                focusedAction = nil
                focusedStreamID = nil
            }
        }
        .onChange(of: store.settings) { _, _ in
            // Global filter/ranking/trailer changes apply to
            // the open page; a per-title chip override stands.
            loadGlobalFilters()
            refreshRankedCache()
            if store.settings.trailerPreviewDelay.seconds == nil
                || store.settings.focusPreviewMode == .off {
                stopTrailerPreview()
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Profile switch under an open page: nothing from
            // the previous profile (intents, confirmations,
            // subtitle choice, in-flight play) may carry over.
            playGeneration += 1
            playTask?.cancel()
            playInFlight = false
            trailerGeneration += 1
            trailerSearchTask?.cancel()
            expandedTrailerTask?.cancel()
            expandedTrailerTask = nil
            discoveredTrailer = nil
            discoveredTrailerIsPreviewClip = false
            discoveredDebridTrailer = nil
            discoveredYouTubeTrailerID = nil
            expandedTrailerSearched = false
            standaloneTrailerSearched = false
            synopsisExpanded = false
            speedGeneration += 1
            speedTask?.cancel()
            speedTesting = false
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            showSourcesPanel = false
            showSimilar = false
            pendingUncachedKey = nil
            debridStatus = nil
            subtitleRestoredKey = nil
            restoreSubtitleChoice()
            refreshDefaultEpisode()
            refreshRankedCache(force: true)
            stopTrailerPreview()
        }
        .onDisappear {
            NotificationCenter.default.post(
                name: .wamdaDetailPageDisappeared, object: nil)
            stopTrailerPreview()
            // Cancel every unstructured task; generation bumps
            // make any completion that still lands a no-op.
            detailGeneration += 1
            streamsGeneration += 1
            playGeneration += 1
            trailerGeneration += 1
            speedGeneration += 1
            playTask?.cancel()
            trailerSearchTask?.cancel()
            expandedTrailerTask?.cancel()
            expandedTrailerTask = nil
            speedTask?.cancel()
            subtitleTask?.cancel()
            subtitleLoadFinished = true
            extrasTasks.forEach { $0.cancel() }
            extrasTasks = []
            playInFlight = false
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            showSourcesPanel = false
        }
        .onChange(of: playback) { _, newValue in
            if newValue != nil {
                sourceSwitchInFlight = false
                stopTrailerPreview()
                if autoPlayFromContinue {
                    continueAutoPlayStarted = true
                }
            } else {
                // Player dismissed: next press may play again,
                // and watched/progress/default refresh.
                playInFlight = false
                // Subtitle choice may have changed inside
                // the player: force-restore from memory so
                // the picker/next play are not stale.
                restoreSubtitleChoice(force: true)
                refreshDefaultEpisode()
                // Build 57: entered from أكمل المشاهدة —
                // leaving the player goes back Home,
                // never lands on the work page. Episode
                // switches set the cover/pending first,
                // so they are not mistaken for leaving.
                if autoPlayFromContinue,
                   continueAutoPlayStarted,
                   !pendingAutoPlayNext,
                   !sourceSwitchInFlight,
                   !episodeTransitionCover {
                    DispatchQueue.main.async {
                        dismiss()
                    }
                }
            }
        }
        .task(id: detailRetryToken) { await loadDetail() }
        .task(id: "arabicEpisodes|\(preview.id)|\(videos.count)|\(store.settings.language.rawValue)") {
            guard isEpisodicTitle,
                  store.settings.language == .arabic
            else { return }
            let fetched = await DiscoveryService
                .arabicEpisodeOverviews(
                    metaID: preview.id, type: preview.type,
                    imdbID: detail?.resolvedIMDbID
                        ?? preview.resolvedIMDbID,
                    seasons: seasons)
            guard !Task.isCancelled else { return }
            tmdbEpisodeOverviews = fetched
        }
        // Season posters for the poster switch ONLY
        // (build 42: the banner stays the official
        // backdrop, it no longer follows the season);
        // keyed on the IMDb id too so a detail answer that
        // supplies it re-runs the lookup once.
        .task(id: "seasonPosters|\(preview.id)|\(detail?.resolvedIMDbID ?? preview.resolvedIMDbID ?? "")") {
            guard isEpisodicTitle else { return }
            let fetched = await DiscoveryService
                .seasonPosters(
                    metaID: preview.id, type: preview.type,
                    imdbID: detail?.resolvedIMDbID
                        ?? preview.resolvedIMDbID)
            guard !Task.isCancelled else { return }
            seasonPosters = fetched
            // Prefetch every season poster so switching
            // seasons crossfades instantly, no pop-in.
            ArtworkImageCache.shared.prefetch(
                urlStrings: Array(fetched.values),
                maxPixelSize: 1600)
        }
        // Keyed on the request ID, not the local video ID: a
        // series issues no request at all until an episode is
        // known (nil), and switching episode cancels/restarts.
        // The retry token lets the streams retry button re-run
        // the same episode's load.
        .task(id: "\(canonicalStreamType)|\(streamRequestID ?? "-")|\(streamsRetryToken)|\(store.activeProfileID)") {
            await loadStreams()
        }
        // Dynamic work colour follows the CURRENT poster:
        // switching season (new season poster) re-extracts.
        .task(id: currentPosterURL ?? "") {
            await loadWorkColor()
        }
        .task(id: countryTaskID) {
            await loadCountry()
        }
        // Work colour lives in the environment of THIS page
        // only (labels + focus style read it); the player
        // cover and comparison sheet reset it above, and
        // Home/top-nav never see it.
        .environment(\.detailWorkTint, workColor)
        .environment(\.detailWorkOnTint, workOnColor)
        .animation(.easeInOut(duration: 0.5),
                   value: workColorValue)
    }

    // MARK: Sources panel (side overlay)

    /// Open the sources panel for the active episode/movie.
    /// Focus lands on the close button immediately (the page
    /// underneath is disabled, so focus must have a home even
    /// while streams load), then moves to the first stream in
    /// displayed order as soon as one exists.
    private func openSourcesPanel(
        returnAction: DetailAction? = nil,
        returnEpisodeID: String? = nil
    ) {
        sourcesReturnAction = returnAction
        sourcesReturnEpisodeID = returnEpisodeID
        stopTrailerPreview()
        actionNote = nil
        withAnimation(.easeOut(duration: 0.25)) {
            showSourcesPanel = true
        }
        DispatchQueue.main.async {
            if showSourcesPanel { sourcesCloseFocused = true }
        }
        // Streams still arriving: pending intent moves focus
        // into the list when loadStreams finishes (cleared if
        // the panel closes first, in closeSourcesPanel).
        _ = focusStreamList(allowPending: isLoadingStreams)
    }

    /// Menu/back (or the close button): panel away, focus back
    /// on the episode card / action that opened it.
    private func closeSourcesPanel() {
        guard showSourcesPanel else { return }
        pendingStreamFocus = false
        if autoPlayFromContinue,
           !continueAutoPlayStarted {
            // Manual-choice detour from أكمل المشاهدة:
            // backing out returns Home, not the page.
            showSourcesPanel = false
            DispatchQueue.main.async { dismiss() }
            return
        }
        withAnimation(.easeOut(duration: 0.25)) {
            showSourcesPanel = false
        }
        // Let the page re-enable (disabled while panel open)
        // before handing focus back to it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard !showSourcesPanel, playback == nil else { return }
            applySourcesReturnFocus()
        }
    }

    /// «☰ مشابه»: overlay over this same work; Menu/back
    /// closes it (root onExitCommand) and focus returns to
    /// the pill, so the user lands exactly where they were.
    private func openSimilar() {
        stopTrailerPreview()
        withAnimation(.easeOut(duration: 0.25)) {
            showSimilar = true
        }
        DispatchQueue.main.async {
            if showSimilar { similarCloseFocused = true }
        }
    }

    private func closeSimilar() {
        guard showSimilar else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            showSimilar = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard !showSimilar, playback == nil else { return }
            focusedAction = .similar
        }
    }

    private func applySourcesReturnFocus() {
        if let episodeID = sourcesReturnEpisodeID,
           videos.contains(where: { $0.id == episodeID }) {
            focusedEpisodeID = episodeID
        } else if let action = sourcesReturnAction {
            focusedAction = action
        } else {
            focusedAction = .source
        }
    }

    /// Playback starting from the panel: close it and park
    /// focus on the return target underneath, so dismissing
    /// the player lands back on the episode/action instead of
    /// on a stream row that no longer exists.
    private func closeSourcesPanelForPlayback() {
        guard showSourcesPanel else { return }
        pendingStreamFocus = false
        showSourcesPanel = false
        applySourcesReturnFocus()
    }

    /// Compact per-add-on failure lines (build 47):
    /// every enabled add-on that brought no streams —
    /// empty / filtered N / timeout / http-XXX — stays
    /// visible in the sheet even when others succeed,
    /// so an absent add-on (e.g. Torrentio) is
    /// diagnosable on the spot. Declared-stream add-ons
    /// first (catalog/meta-only add-ons now also get
    /// asked and may 404 — they sort last), capped with
    /// a remainder line. Non-focusable text: never in
    /// the remote's path. Names/categories only, no
    /// URLs or keys (scrubbed in AddonClient).
    @ViewBuilder
    private var addonOutcomeLines: some View {
        let problems = streamAddonOutcomes
            .filter(\.isProblem)
            .sorted {
                if $0.declaresStream != $1.declaresStream {
                    return $0.declaresStream
                }
                return $0.index < $1.index
            }
        if !problems.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(store.tr(
                    "إضافات ما جابت روابط:",
                    "Add-ons with no streams:"))
                    .font(.readex(size: 22, weight: .semibold))
                    .foregroundColor(
                        Color.white.opacity(0.55))
                ForEach(Array(problems.prefix(8))) { outcome in
                    Text("\(outcome.addonName): "
                         + addonOutcomeLabel(outcome.kind))
                        .font(.readex(size: 22))
                        .foregroundColor(
                            Color.white.opacity(0.75))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if problems.count > 8 {
                    Text(store.tr(
                        "و\(problems.count - 8) إضافة أخرى",
                        "and \(problems.count - 8) more"))
                        .font(.readex(size: 22))
                        .foregroundColor(
                            Color.white.opacity(0.55))
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func addonOutcomeLabel(
        _ kind: AddonClient.AddonStreamOutcome.Kind
    ) -> String {
        switch kind {
        case .streams(let count):
            return store.tr("\(count) مصدر",
                            "\(count) sources")
        case .empty:
            return store.tr("ما رجّعت روابط", "no streams")
        case .filtered(let count):
            return store.tr(
                "\(count) نتيجة غير قابلة للتشغيل",
                "\(count) unplayable results")
        case .failed(let category):
            if category == "timeout" {
                return store.tr("انتهت المهلة", "timed out")
            }
            if category.hasPrefix("http-") {
                return store.tr(
                    "خطأ HTTP \(category.dropFirst(5))",
                    "HTTP \(category.dropFirst(5))")
            }
            switch category {
            case "bad-url":
                return store.tr("رابط غير صالح",
                                "bad URL")
            case "empty-response":
                return store.tr("رد فارغ", "empty response")
            case "bad-json":
                return store.tr("رد غير مفهوم",
                                "unreadable response")
            case "too-large":
                return store.tr("رد كبير جدًا",
                                "response too large")
            case "invalid-manifest":
                return store.tr("manifest غير صالح",
                                "invalid manifest")
            case "cancelled":
                return store.tr("أُلغي الطلب", "cancelled")
            default:
                if category.hasPrefix("network-") {
                    return store.tr("خطأ شبكة",
                                    "network error")
                }
                return store.tr("خطأ", "error")
            }
        }
    }

    /// Stremio-style side panel: physical-left column over a
    /// dimmed detail page, same stream cards/filters as the
    /// old under-title list, in filter/sort order.
    private var sourcesPanel: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(store.tr("المصادر", "Sources"))
                            .font(.readex(size: 26, weight: .semibold))
                            .foregroundColor(
                                Color.white.opacity(0.65))
                        Text(meta.name)
                            .font(.readex(size: 40, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let activeVideo {
                            let hideTitle = store.settings
                                .hideSpoilers
                                && !isEpisodeWatched(activeVideo)
                            Text(episodeLabel(activeVideo)
                                 + " • "
                                 + (hideTitle
                                    ? store.tr(
                                        "حلقة لم تشاهدها بعد",
                                        "Unwatched episode")
                                    : activeVideo.displayTitle))
                                .font(.readex(size: 27, weight: .medium))
                                .foregroundColor(
                                    Color.white.opacity(0.85))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        } else if let year = meta.displayYear,
                                  !year.isEmpty {
                            Text(year)
                                .font(.readex(size: 27, weight: .medium))
                                .foregroundColor(
                                    Color.white.opacity(0.85))
                                .lineLimit(1)
                        }
                        if !displayedStreams.isEmpty {
                            Text(store.tr(
                                "\(displayedStreams.count) مصدر",
                                "\(displayedStreams.count) sources"))
                                .font(.readex(size: 24))
                                .foregroundColor(
                                    Color.white.opacity(0.6))
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        closeSourcesPanel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 28,
                                          weight: .semibold))
                            .foregroundColor(workOnColor)
                            .frame(width: 72, height: 72)
                            .background(Circle().fill(workColor))
                    }
                    .buttonStyle(SnowyGlassFocusButtonStyle(
                        cornerRadius: 36, scale: 1.05))
                    .focused($sourcesCloseFocused)
                    .accessibilityLabel(store.tr(
                        "إغلاق المصادر", "Close Sources"))
                }
                addonOutcomeLines
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        streamControls
                        streamsSection
                    }
                    .padding(.vertical, 8)
                    // Focus-scale headroom so the focused
                    // card's ring is never clipped.
                    .padding(.horizontal, 8)
                }
                .focusSection()
            }
            .padding(36)
            .frame(width: 980)
            .frame(maxHeight: .infinity)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.13, green: 0.15,
                                   blue: 0.28).opacity(0.97),
                             Color(red: 0.05, green: 0.06,
                                   blue: 0.12).opacity(0.98)],
                    startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 1)
            }
            .shadow(color: .black.opacity(0.6),
                    radius: 40, x: 16)
            .environment(\.layoutDirection,
                         store.settings.language
                            .layoutDirection)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.45))
        // Panel pinned to the physical left in both languages
        // (reference photo); its content follows the UI
        // direction via the environment above.
        .environment(\.layoutDirection, .leftToRight)
        .focusSection()
        // No onExitCommand here: the root handler branches on
        // showSourcesPanel, and two handlers could both fire
        // (close panel + pop page on one Menu press).
    }

    /// Detail artwork as a full-screen background (both layouts),
    /// scrimmed into the theme background so text stays readable.
    /// Hit-testing off: artwork/gradient/preview must never sit in
    /// the focus path or swallow remote presses.
    /// Poster of the currently selected season, when the
    /// source provided one and it differs from the main
    /// poster; nil keeps the main poster. Build 42: this
    /// drives the POSTER only — the banner/backdrop always
    /// stays the official backdrop.
    private var activeSeasonPosterURL: String? {
        guard isSeries,
              let url = seasonPosters[activeSeason],
              url != meta.poster else { return nil }
        return url
    }

    private var detailBackdrop: some View {
        ZStack {
            Color.black
            // Banner: the WHOLE artwork, uncropped (.fit —
            // .fill was cropping it to the screen), at the
            // highest quality the source offers regardless of
            // the poster-quality/detail toggles.
            PosterImage(urlString: meta.background ?? meta.poster,
                        title: meta.name, kind: .backdrop,
                        fallbackURLString: meta.poster,
                        qualityOverride: .uhd4k,
                        maxPixelSize: 3840,
                        contentMode: .fit)
                .ignoresSafeArea()
            // Build 42: NO season banner. The banner is
            // always the official backdrop above; only the
            // poster card follows the selected season.
            if trailerPreviewActive,
               let trailer = effectiveDirectTrailer,
               let url = trailer.url.flatMap(URL.init(string:)) {
                FocusTrailerPreviewView(
                    url: url,
                    headers: trailer.requestHeaders,
                    mode: store.settings.focusPreviewMode,
                    onFailure: {
                        if effectiveDirectTrailer?.url
                            == trailer.url {
                            stopTrailerPreview()
                        }
                    })
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
            // Black cinematic scrims: gentle at the top so the
            // artwork breathes, deep at the bottom where the
            // sections scroll, and darkened on the physical
            // right where the title text sits (both languages
            // keep the text right of the poster).
            LinearGradient(
                colors: [Color.black.opacity(0.30),
                         Color.black.opacity(0.62),
                         Color.black],
                startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            LinearGradient(
                colors: [Color.black.opacity(0.58), .clear],
                startPoint: UnitPoint(x: 1, y: 0.5),
                endPoint: UnitPoint(x: 0.42, y: 0.5))
                .ignoresSafeArea()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: Dynamic work colour + country (build 42)

    /// Poster currently on screen: the selected season's
    /// poster when it has one, else the main poster.
    private var currentPosterURL: String? {
        activeSeasonPosterURL ?? meta.poster
    }

    /// Extracted colour for the current poster, else the
    /// current (gold) focus colour as fallback.
    private var workColorValue: WorkColorValue {
        if let extractedWorkColor,
           extractedWorkColorURL == currentPosterURL {
            return extractedWorkColor.adjusted
        }
        return WorkColorValue(red: 233 / 255, green: 196 / 255,
                              blue: 106 / 255)
    }
    private var workColor: Color { workColorValue.color }
    /// Readable text/glyph colour on top of `workColor`.
    private var workOnColor: Color { workColorValue.onColor }
    /// Brighter variant for text on the dark page
    /// (finished-episode titles).
    private var workTextColor: Color { workColorValue.textColor }

    @MainActor
    private func loadWorkColor() async {
        guard let url = currentPosterURL, !url.isEmpty else {
            extractedWorkColor = nil
            extractedWorkColorURL = nil
            return
        }
        if extractedWorkColorURL == url,
           extractedWorkColor != nil { return }
        if let cached = WorkColorExtractor.cached(for: url) {
            extractedWorkColor = cached
            extractedWorkColorURL = url
            return
        }
        // Small decode through the existing artwork cache;
        // sampling itself is a 40x60 pass (WorkColorExtractor).
        let image = await ArtworkImageCache.shared.image(
            urlString: url, maxPixelSize: 200)
        guard !Task.isCancelled,
              currentPosterURL == url else { return }
        let value = image.flatMap {
            WorkColorExtractor.extract(from: $0)
        }
        if let value {
            WorkColorExtractor.store(value, for: url)
        }
        // nil = extraction failed: fallback colour shows.
        extractedWorkColor = value
        extractedWorkColorURL = url
    }

    private var logoWarmTaskID: String {
        "logo|\(preview.id)|\(preview.type)"
            + "|\(meta.logo ?? "")"
            + "|\(detail?.resolvedIMDbID ?? preview.resolvedIMDbID ?? "")"
            + "|\(store.activeProfileID)"
    }

    /// Warm + register this title's clearlogo for the
    /// player (build 44, item 2). Meta logo first; when
    /// it is empty/missing, the TMDB fallback is fetched
    /// and warmed from the detail page so the player
    /// session finds it cached/registered instead of
    /// starting the TMDB lookup after playback begins.
    /// Fenced by task cancellation (title/logo/profile
    /// change re-keys the task) and an explicit profile
    /// re-check after the TMDB await, so a logo warmed
    /// under one profile/title can never register into
    /// another's player session.
    @MainActor
    private func warmPlayerLogo() async {
        let profileID = store.activeProfileID
        let metaID = preview.id
        let type = preview.type
        if let resolved = LogoArtwork.warm(
            logoURLString: meta.logo, priority: .visible) {
            ClearLogoRegistry.shared.register(
                urlString: resolved, metaID: metaID,
                type: type, profileID: profileID)
            return
        }
        guard let tmdbURL = await LogoArtwork
            .fetchTMDBLogoURL(
                metaID: metaID, type: type,
                imdbID: detail?.resolvedIMDbID
                    ?? preview.resolvedIMDbID),
              !Task.isCancelled,
              profileID == store.activeProfileID
        else { return }
        if let resolved = LogoArtwork.warm(
            logoURLString: tmdbURL, priority: .visible) {
            ClearLogoRegistry.shared.register(
                urlString: resolved, metaID: metaID,
                type: type, profileID: profileID)
        }
    }

    private var countryTaskID: String {
        "country|\(preview.id)"
            + "|\(detail?.resolvedIMDbID ?? preview.resolvedIMDbID ?? "")"
            + "|\(store.settings.language.rawValue)"
    }

    /// Country + original language from TMDB (the add-on
    /// model has neither field): origin_country first,
    /// else the first production country; and
    /// `original_language` (build 43) for source ordering
    /// — same response, previously discarded. Build 45
    /// appends `keywords` to the same fetch for the
    /// spin-off label («مسلسل مشتق»): only an explicit
    /// TMDB "spin-off" keyword counts, never a guess —
    /// so the label needs a TMDB token and keyword
    /// coverage is incomplete (many spin-offs carry no
    /// such keyword and simply show no label). Uses the
    /// existing token helpers; no token / no mapping =
    /// country row stays hidden and the original language
    /// stays unknown (no stated language is punished).
    @MainActor
    private func loadCountry() async {
        let kind: String
        switch preview.type {
        case "series": kind = "tv"
        case "movie": kind = "movie"
        default: return
        }
        guard let token = DiscoveryService.tmdbToken()
        else { return }
        var tmdbID = await DiscoveryService.resolveTMDBID(
            metaID: preview.id, type: preview.type, token: token)
        if tmdbID == nil,
           let imdbID = detail?.resolvedIMDbID
               ?? preview.resolvedIMDbID {
            tmdbID = await DiscoveryService.resolveTMDBID(
                metaID: imdbID, type: preview.type, token: token)
        }
        guard let tmdbID,
              let json = await DiscoveryService.tmdbGET(
                path: "/\(kind)/\(tmdbID)"
                    + "?append_to_response=keywords",
                token: token),
              !Task.isCancelled else { return }
        // Spin-off keyword (build 45): TV keywords arrive
        // as keywords.results[], movie keywords as
        // keywords.keywords[]. Exact keyword only
        // ("spin-off" / "spinoff" / "spin off").
        let keywordBox = json["keywords"]
            as? [String: Any] ?? [:]
        let keywordList = (keywordBox["results"]
            as? [[String: Any]])
            ?? (keywordBox["keywords"]
                as? [[String: Any]]) ?? []
        isSpinoff = keywordList.contains { keyword in
            let name = (keyword["name"] as? String ?? "")
                .lowercased()
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: " ", with: "")
            return name == "spinoff"
        }
        // Original language first: when it lands, the
        // ranked-cache signature changes and the sources
        // re-sort original-first inside each quality.
        let fetchedOriginal = StreamLanguage.normalize(
            json["original_language"] as? String)
        if fetchedOriginal != originalLanguageCode {
            originalLanguageCode = fetchedOriginal
            refreshRankedCache()
        }
        let production = json["production_countries"]
            as? [[String: Any]] ?? []
        var code = (json["origin_country"] as? [String])?.first
        if code == nil {
            code = production.first?["iso_3166_1"] as? String
        }
        let englishName = production.first {
            ($0["iso_3166_1"] as? String) == code
        }?["name"] as? String
            ?? production.first?["name"] as? String
        if let code, code.count == 2 {
            countryName = Self.countryDisplayName(
                code: code.uppercased(),
                englishName: englishName,
                arabic: store.settings.language == .arabic)
        } else if let englishName, !englishName.isEmpty {
            countryName = englishName
        }
    }

    /// ISO code -> Arabic country name (common overrides,
    /// then the system Arabic locale, then TMDB's English).
    private static func countryDisplayName(
        code: String, englishName: String?, arabic: Bool
    ) -> String? {
        guard arabic else {
            return englishName
                ?? Locale(identifier: "en")
                    .localizedString(forRegionCode: code)
        }
        let overrides: [String: String] = [
            "GB": "المملكة المتحدة", "US": "الولايات المتحدة",
            "KR": "كوريا الجنوبية", "KP": "كوريا الشمالية",
            "RU": "روسيا", "TR": "تركيا", "IR": "إيران",
            "SA": "السعودية", "AE": "الإمارات",
            "EG": "مصر", "LB": "لبنان", "SY": "سوريا",
            "IQ": "العراق", "JO": "الأردن", "KW": "الكويت",
            "QA": "قطر", "BH": "البحرين", "OM": "عُمان",
            "YE": "اليمن", "PS": "فلسطين", "MA": "المغرب",
            "DZ": "الجزائر", "TN": "تونس", "LY": "ليبيا",
            "SD": "السودان", "IN": "الهند", "PK": "باكستان",
            "JP": "اليابان", "CN": "الصين", "HK": "هونغ كونغ",
            "TW": "تايوان", "TH": "تايلاند",
            "ID": "إندونيسيا", "MY": "ماليزيا",
            "PH": "الفلبين", "VN": "فيتنام",
            "FR": "فرنسا", "DE": "ألمانيا", "IT": "إيطاليا",
            "ES": "إسبانيا", "PT": "البرتغال",
            "NL": "هولندا", "BE": "بلجيكا", "CH": "سويسرا",
            "AT": "النمسا", "SE": "السويد", "NO": "النرويج",
            "DK": "الدنمارك", "FI": "فنلندا",
            "IE": "أيرلندا", "IS": "آيسلندا",
            "PL": "بولندا", "CZ": "التشيك", "HU": "المجر",
            "GR": "اليونان", "UA": "أوكرانيا",
            "CA": "كندا", "MX": "المكسيك",
            "BR": "البرازيل", "AR": "الأرجنتين",
            "AU": "أستراليا", "NZ": "نيوزيلندا",
            "ZA": "جنوب أفريقيا", "NG": "نيجيريا",
            "KE": "كينيا", "IL": "إسرائيل",
        ]
        if let name = overrides[code] { return name }
        if let name = Locale(identifier: "ar")
            .localizedString(forRegionCode: code),
           !name.isEmpty {
            return name
        }
        return englishName
    }

    // MARK: Header (reference layout over full-screen backdrop)
    //
    // Rakan's reference (The Mentalist): full-screen backdrop,
    // poster card floating at the physical LEFT, right side has
    // the big title, one meta line (genres • duration • years •
    // IMDb), a country/awards-style line when data exists (the
    // add-on model carries director/status/certification, so
    // those show here — country/awards are not in the model),
    // Arabic synopsis, circular cast headshots + names, then the
    // icon action row below, season chips, episode cards.
    // Other linked ratings sit as Origin-style boxes near the
    // meta line. No nav bar is hardcoded here — the top bar in
    // the reference is the user's optional navigation style.
    // Both detailLayout settings use this layout now;
    // posterFirst only enlarges the floating poster.

    private var header: some View {
        // Poster 360x540 (poster-first layout: 400x600) — the
        // old 320 read small next to the backdrop/title.
        let posterWidth: CGFloat =
            store.settings.detailLayout == .posterFirst ? 400 : 360
        // LTR HStack pins the poster to the physical left and the
        // text column to its right in both UI languages; the text
        // column itself follows the UI direction (Arabic aligns
        // to the right edge of the column).
        return HStack(alignment: .bottom, spacing: 48) {
            // Poster fills its frame, cropped (build 46,
            // item 4: .fit letterboxed a landscape
            // fallback in the portrait frame with black
            // bars); quality follows the poster-quality
            // setting.
            ZStack {
                PosterImage(urlString: meta.poster,
                            title: meta.name,
                            fallbackURLString: meta.background,
                            maxPixelSize: posterWidth * 2,
                            contentMode: .fill)
                // Selected season's poster crossfades over
                // the main poster (بوستر كل موسم).
                if let seasonPoster = activeSeasonPosterURL {
                    PosterImage(urlString: seasonPoster,
                                title: meta.name,
                                maxPixelSize: posterWidth * 2,
                                showsPlaceholder: false,
                                contentMode: .fill)
                        .id(seasonPoster)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.7),
                       value: activeSeasonPosterURL)
                .frame(width: posterWidth,
                       height: posterWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 24,
                                            style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24,
                                     style: .continuous)
                        .stroke(LinearGradient(
                            colors: [Color.white.opacity(0.45),
                                     Color.white.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                                lineWidth: 1.5))
                .shadow(color: .black.opacity(0.65),
                        radius: 32, y: 16)
                // قائمتي fly animation starts from this poster
                // when toggled from the detail action row.
                .background(PosterFrameReporter(metaID: preview.id))
                .allowsHitTesting(false)
            // Right side, no box: title, meta, ratings,
            // synopsis, cast circles and the icon action row
            // sit transparent directly over the backdrop
            // (Rakan, 2026-12-22 — the frosted panel/frame
            // around the title + synopsis is removed; the
            // backdrop's right-side scrim keeps text readable).
            titleBlock
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
        }
        .environment(\.layoutDirection, .leftToRight)
        // First screen: backdrop visible above, hero header
        // fits inside the 60pt top/bottom margins so initial
        // focus on Play never scrolls the title away; episodes
        // peek below. A tall header (two-line title + cast)
        // simply grows past the minimum.
        .frame(minHeight: 680, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// genres • duration • years • IMDb on one wrapping line.
    private var metaLine: String {
        var parts: [String] = []
        if let genres = meta.genres, !genres.isEmpty {
            parts.append(genres.prefix(3).joined(separator: "، "))
        }
        if let runtime = meta.runtime, !runtime.isEmpty {
            parts.append(runtime)
        }
        if let year = meta.displayYear, !year.isEmpty {
            parts.append(year)
        }
        // The rating beside this line is metaLineRating
        // (IMDb/TMDB-labelled, toggle-respecting).
        return parts.joined(separator: "  •  ")
    }

    /// Meta-line rating, only while the ratings row has not
    /// loaded. The old yellow IMDb star ignored the
    /// hide-IMDb setting, duplicated the IMDb box once
    /// ratings arrived, and — for tmdb:-keyed previews, whose
    /// `imdbRating` field actually carries the TMDB vote —
    /// labelled a TMDB score as IMDb. Now: IMDb only from
    /// loaded detail with IMDb enabled; a tmdb: preview score
    /// is labelled TMDB and follows the TMDB toggle.
    private var metaLineRating: (label: String, value: String)? {
        guard ratings.isEmpty else { return nil }
        if let rating = detail?.imdbRating,
           store.settings.showIMDbRating,
           rating.value > 0, rating.value <= 10 {
            return ("IMDb", String(format: "%.1f", rating.value))
        }
        if detail == nil, preview.id.hasPrefix("tmdb:"),
           store.settings.showTMDBRating,
           let rating = preview.imdbRating,
           rating.value > 0, rating.value <= 10 {
            return ("TMDB", String(format: "%.1f", rating.value))
        }
        return nil
    }

    /// Director / status / spin-off / certification when
    /// the data exists (country/awards are not in the
    /// add-on model). Build 45: the raw English status
    /// («Returning Series») is mapped to Arabic; an
    /// unmapped English status is hidden in the Arabic
    /// UI rather than shown raw (the English UI still
    /// shows it), and an already-Arabic status passes
    /// through. «مسلسل مشتق» joins the same line for a
    /// series TMDB explicitly keywords as a spin-off
    /// (loadCountry), or whose own description says so
    /// explicitly — no guessing from franchise/title.
    /// Both labels can show together:
    /// «مسلسل مستمر • مسلسل مشتق».
    private var secondaryMetaLine: String? {
        var parts: [String] = []
        if let directors = detail?.director?.values,
           !directors.isEmpty {
            parts.append(store.tr("إخراج: ", "Director: ")
                         + directors.prefix(2)
                            .joined(separator: "، "))
        }
        if let status = detail?.status,
           !status.trimmingCharacters(
               in: .whitespaces).isEmpty,
           let label = statusLabel(status) {
            parts.append(label)
        }
        if isEpisodicTitle, isSpinoffLabel {
            parts.append(store.tr("مسلسل مشتق", "Spin-off"))
        }
        if let certification = meta.certification,
           !certification.isEmpty {
            parts.append(certification)
        }
        return parts.isEmpty
            ? nil : parts.joined(separator: "  •  ")
    }

    /// Arabic label for an add-on/TMDB status string;
    /// nil hides it (unmapped English in the Arabic UI).
    private func statusLabel(_ status: String) -> String? {
        let trimmed = status.trimmingCharacters(
            in: .whitespaces)
        // Already Arabic: the add-on's own words stand.
        if trimmed.unicodeScalars.contains(where: {
            $0.value >= 0x0600 && $0.value <= 0x06FF
        }) {
            return trimmed
        }
        let arabic: String?
        switch trimmed.lowercased() {
        case "returning series", "running", "continuing":
            arabic = "مسلسل مستمر"
        case "ended":
            arabic = "مسلسل منتهي"
        case "canceled", "cancelled":
            arabic = "مسلسل ملغي"
        case "in production":
            arabic = "قيد الإنتاج"
        case "planned":
            arabic = "قيد التخطيط"
        case "pilot":
            arabic = "حلقة تجريبية"
        case "rumored", "rumoured":
            arabic = "غير مؤكد"
        case "in development":
            arabic = "قيد التطوير"
        case "to be determined":
            arabic = "غير محدد بعد"
        case "released":
            arabic = "صدر"
        case "post production":
            arabic = "في مرحلة ما بعد الإنتاج"
        default:
            arabic = nil
        }
        guard let arabic else {
            // Unmapped: hide the English in the Arabic
            // UI; the English UI keeps the raw status.
            return store.settings.language == .arabic
                ? nil : trimmed
        }
        return store.tr(arabic, trimmed)
    }

    /// Explicit spin-off evidence only: the TMDB keyword
    /// (loadCountry) or the work's own description
    /// stating it («spin-off» / «مسلسل مشتق»), with a
    /// plain negation excluded.
    private var isSpinoffLabel: Bool {
        if isSpinoff { return true }
        let text = (detail?.description
            ?? preview.description ?? "").lowercased()
        if text.contains("مسلسل مشتق") { return true }
        guard text.contains("spin-off")
                || text.contains("spinoff")
                || text.contains("spin off")
        else { return false }
        return !text.contains("not a spin-off")
            && !text.contains("not a spinoff")
            && !text.contains("not a spin off")
            && !text.contains("isn't a spin")
            && !text.contains("is not a spin")
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Clearlogo (transparent title artwork from the
            // meta `logo` field) like Stremio; plain title text
            // while it loads, and as the fallback when there is
            // no logo or it fails to load.
            DetailClearLogoView(
                logoURLString: meta.logo, title: meta.name,
                fontDesign: store.settings.fontChoice.design)
                // Build 44, item 2: warm the SHARED logo
                // cache (LogoArtwork w780/800px — Home,
                // detail and player now share one key) +
                // register the URL, so the logo is ready
                // in the player and a late-arriving logo
                // still reaches it. When meta.logo is
                // empty the TMDB fallback is warmed from
                // HERE instead of starting sequentially
                // inside the player. Keyed on logo + IMDb
                // id + profile so a detail answer or a
                // profile switch re-warms under the right
                // fence; playback never waits on any of it.
                .task(id: logoWarmTaskID) {
                    await warmPlayerLogo()
                }

            if !metaLine.isEmpty || metaLineRating != nil {
                HStack(spacing: 18) {
                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    if let metaLineRating {
                        if metaLineRating.label == "IMDb" {
                            IMDbStarRating(
                                text: metaLineRating.value,
                                size: 29)
                        } else {
                            Text("TMDB \(metaLineRating.value)")
                                .foregroundColor(Color(
                                    red: 0.05, green: 0.71,
                                    blue: 0.85))
                        }
                    }
                }
                .font(.readex(size: 29, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1320, alignment: .leading)
            }
            if let countryName {
                Label(countryName, systemImage: "globe")
                    .font(.readex(size: 27, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.85))
                    .lineLimit(1)
                    .frame(maxWidth: 1320, alignment: .leading)
            }
            if let secondaryMetaLine {
                Text(secondaryMetaLine)
                    .font(.readex(size: 27, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.75))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1320, alignment: .leading)
            }

            if !ratings.isEmpty {
                // Origin-style boxes near the meta line; only
                // linked + enabled sources reach this row.
                RatingsChipsRow(ratings: ratings)
            }

            synopsisView

            headerCastRow

            // Icon action row closes the header (play, trailer,
            // source, list, watched, like, dislike).
            actions
        }
    }

    /// Full synopsis, never truncated (item 10): short and
    /// medium overviews render complete and non-focusable,
    /// expanding the header so cast/buttons reflow below
    /// with no overlap. A very long overview (≳8 lines)
    /// starts at 5 lines as a focusable button — the remote
    /// reaches it above the cast row, select expands it to
    /// the complete text (page scrolls, everything below
    /// reflows), select again folds it back. Focus order is
    /// unchanged for short synopses: no extra stop is added.
    @ViewBuilder
    private var synopsisView: some View {
        if let description = preferredDescription,
           !description.isEmpty {
            if description.count > 620 {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        synopsisExpanded.toggle()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(description)
                            .font(.readex(size: 27))
                            .foregroundColor(
                                Color.white.opacity(0.92))
                            .lineSpacing(6)
                            .lineLimit(synopsisExpanded
                                       ? nil : 5)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                        HStack(spacing: 8) {
                            Text(store.tr(
                                synopsisExpanded
                                    ? "طيّ القصة"
                                    : "قراءة القصة كاملة",
                                synopsisExpanded
                                    ? "Show less"
                                    : "Read the full synopsis"))
                            Image(systemName: synopsisExpanded
                                  ? "chevron.up"
                                  : "chevron.down")
                        }
                        .font(.system(size: 24,
                                      weight: .semibold))
                        .foregroundColor(
                            Color.white.opacity(0.75))
                    }
                    .padding(14)
                    .frame(maxWidth: 1240, alignment: .leading)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(
                    cornerRadius: 18, scale: 1.0))
                .accessibilityLabel(store.tr(
                    synopsisExpanded
                        ? "طيّ القصة" : "قراءة القصة كاملة",
                    synopsisExpanded
                        ? "Show less synopsis"
                        : "Read the full synopsis"))
                .onChange(of: description) { _, _ in
                    synopsisExpanded = false
                }
            } else {
                Text(description)
                    .font(.readex(size: 27))
                    .foregroundColor(Color.white.opacity(0.92))
                    .lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1240, alignment: .leading)
            }
        }
    }

    /// Circular cast headshots + names (first 6), each focusable
    /// to the person's works. Falls back to cast names text while
    /// photos load / when the add-on sent names only.
    @ViewBuilder
    private var headerCastRow: some View {
        if !castMembers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 24) {
                    ForEach(Array(castMembers.prefix(8))) { person in
                        NavigationLink(value: PersonRef(
                            name: person.name,
                            tmdbPersonID: person.tmdbPersonID,
                            photoURL: person.photoURL)) {
                            DetailFocusRing(
                                palette: store.palette,
                                cornerRadius: 24, maxScale: 1.05) {
                                VStack(spacing: 10) {
                                    PosterImage(
                                        urlString: person.photoURL,
                                        title: "",
                                        maxPixelSize: 340)
                                        .frame(width: 112,
                                               height: 112)
                                        .clipShape(Circle())
                                        .overlay(
                                            Circle().stroke(
                                                LinearGradient(
                                                    colors: [
                                                        Color.white
                                                            .opacity(0.5),
                                                        Color.white
                                                            .opacity(0.12)],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing),
                                                lineWidth: 1.5))
                                        .shadow(color: .black
                                                    .opacity(0.45),
                                                radius: 12, y: 6)
                                    Text(person.name)
                                        .font(.system(
                                            size: 24,
                                            weight: .semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.8)
                                        .multilineTextAlignment(
                                            .center)
                                        .frame(width: 156)
                                    if let role = person.role,
                                       !role.isEmpty {
                                        Text(person.isDirector
                                             ? store.tr("إخراج",
                                                        "Director")
                                             : role)
                                            .font(.readex(size: 23))
                                            .foregroundColor(
                                                Color.white
                                                    .opacity(0.65))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.8)
                                            .multilineTextAlignment(
                                                .center)
                                            .frame(width: 156)
                                    }
                                }
                                .padding(10)
                            }
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 24, scale: 1.04))
                    }
                }
                // Headroom inside the row so the focused cast
                // card's scale + ring are never clipped by the
                // horizontal scroll view; the negative padding
                // below cancels the leading inset so the first
                // card still rests on the text column's edge.
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            // Cast starts at the panel's leading edge —
            // physical right in Arabic, like seasons/episodes.
            .defaultScrollAnchor(.leading)
            .padding(.horizontal, -16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        } else if let cast = detail?.cast?.values,
                  !cast.isEmpty {
            Text(store.tr("بطولة: ", "Cast: ")
                 + cast.prefix(6).joined(separator: "، "))
                .font(.readex(size: 27))
                .foregroundColor(Color.white.opacity(0.8))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1240, alignment: .leading)
        } else if castLoaded {
            Text(store.tr(
                "الإضافة ما وفّرت طاقم عمل لهذا العنوان. الصور والأدوار تظهر إذا حفظت توكن TMDB في قسم ربط خدمات التقييم/المزامنة وكان للعنوان معرّف IMDb/TMDB.",
                "The add-on provided no cast for this title. Photos and roles appear with a TMDB token saved in Rating Services/Sync and an IMDb/TMDB id."))
                .font(.readex(size: 25))
                .foregroundColor(store.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1240, alignment: .leading)
        }
    }

    // MARK: Actions (icon-only row)

    /// One row of circular icon-only actions (reference order):
    /// play, trailer, المصدر/info (source list), add-to-list,
    /// watched (checkmark), like, dislike. Play is
    /// NEVER disabled — a disabled button is unfocusable on tvOS,
    /// which is why Play could not be reached while streams were
    /// loading or filtered out; tapping it explains/scrolls
    /// instead. Every button is a real plain-style Button with
    /// the single snowy-glass focus ring, and the row is narrow enough
    /// to always fit on screen.
    private var actions: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                // تشغيل — movies: opens the sources panel (same
                // as Source) so the link is chosen there, in
                // filter order. Series: one-click play of the
                // «إعداداتي» match for the active episode; with
                // no auto-qualifying link it opens the panel
                // instead of dead-ending.
                Button {
                    if !isEpisodicTitle {
                        openSourcesPanel(returnAction: .play)
                    } else if let target = defaultVideo,
                              target.id != activeVideoID {
                        // Build 54: Play is Continue Watching
                        // inside the work page — always the
                        // last episode stopped at, or the
                        // next one when finished (defaultVideo),
                        // even if another episode is selected.
                        // Switch first, then auto-play once
                        // that episode's streams land.
                        selectEpisode(target)
                        pendingAutoPlayNext = true
                    } else if let best = bestStream {
                        playStream(best.stream,
                                   addonName: best.addonName, addonID: best.addonID, rankedID: best.id)
                    } else {
                        openSourcesPanel(returnAction: .play)
                    }
                } label: {
                    DetailIconLabel(
                        symbol: "play.fill", palette: store.palette,
                        isPrimary: true, isActive: false)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .play)
                .accessibilityLabel(store.settings.playerPreference
                    == .externalInfuse
                    ? store.tr("تشغيل في Infuse", "Play in Infuse")
                    : store.tr("تشغيل", "Play"))

                trailerButton

                // المصدر — icon-only; opens the sources panel
                // (loading/empty states live inside it now).
                Button {
                    openSourcesPanel(returnAction: .source)
                } label: {
                    DetailIconLabel(
                        symbol: "server.rack",
                        palette: store.palette,
                        isPrimary: false, isActive: false)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .source)
                .accessibilityLabel(store.tr("المصدر", "Source"))

                // إضافة للقائمة / في قائمتي
                Button {
                    store.toggleMyList(MediaCollection.Item(
                        metaID: preview.id, type: preview.type,
                        name: meta.name, poster: meta.poster,
                        year: meta.year?.value,
                        rating: meta.imdbRating?.value,
                        background: meta.background,
                        overview: meta.description,
                        genres: meta.genres,
                        runtimeMinutes: parsedRuntimeMinutes,
                        imdbID: meta.resolvedIMDbID
                            ?? preview.resolvedIMDbID))
                } label: {
                    DetailIconLabel(
                        symbol: store.isInMyList(metaID: preview.id)
                            ? "bookmark.fill" : "plus",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: store.isInMyList(metaID: preview.id))
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .myList)
                .accessibilityLabel(
                    store.isInMyList(metaID: preview.id)
                        ? store.tr("في قائمتي", "In My List")
                        : store.tr("إضافة للقائمة", "Add to List"))

                // علّم كمشاهَد — checkmark icon (build 42, no eye).
                Button {
                    if let activeVideo {
                        // Otherwise the default jumps to the next
                        // episode and the mark looks un-toggled.
                        selectedVideoID = activeVideo.id
                        toggleEpisodeWatched(activeVideo)
                    } else {
                        toggleMovieWatched()
                    }
                } label: {
                    DetailIconLabel(
                        symbol: activeWatched
                            ? "checkmark.circle.fill"
                            : "checkmark.circle",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: activeWatched)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .watched)
                .accessibilityLabel(
                    activeWatched
                        ? store.tr("شفته", "Watched")
                        : store.tr("علّم كمشاهَد", "Mark Watched"))

                // أعجبني / ما أعجبني (replaces the star rating;
                // like = Trakt 10, dislike = Trakt 2, tap again
                // to clear).
                Button {
                    toggleVerdict(.like)
                } label: {
                    DetailIconLabel(
                        symbol: verdict == .like
                            ? "hand.thumbsup.fill" : "hand.thumbsup",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: verdict == .like)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .like)
                .accessibilityLabel(store.tr("أعجبني", "Like"))

                Button {
                    toggleVerdict(.dislike)
                } label: {
                    DetailIconLabel(
                        symbol: verdict == .dislike
                            ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                        palette: store.palette,
                        isPrimary: false,
                        isActive: verdict == .dislike)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .dislike)
                .accessibilityLabel(store.tr("ما أعجبني", "Dislike"))

                // «☰ مشابه» (build 43): circular, same
                // shape/size/full work-colour fill as every
                // other action button (wide pill deleted);
                // opens similar works over this page.
                Button {
                    openSimilar()
                } label: {
                    DetailIconLabel(
                        symbol: "line.3.horizontal",
                        palette: store.palette,
                        isPrimary: false, isActive: false)
                }
                .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
                .focused($focusedAction, equals: .similar)
                .accessibilityLabel(store.tr(
                    "أعمال مشابهة", "Similar titles"))

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()

            // Best-stream badges / loading state under the row.
            if let best = bestStream {
                HStack(spacing: 16) {
                    Text(store.tr("أفضل رابط: \(best.addonName)",
                                  "Best stream: \(best.addonName)"))
                        .font(.readex(size: 24, weight: .medium))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    badgeRow(best.info.badges)
                }
            } else if isLoadingStreams {
                Text(store.tr("جارٍ جلب الروابط…",
                              "Loading streams…"))
                    .font(.readex(size: 24))
                    .foregroundColor(store.palette.secondaryText)
            }

            // Arabic subtitles: only the positive is shown;
            // absence of proof is not presented as a warning.
            if arabicSubtitles == true {
                Label(store.tr("ترجمة عربية متوفرة",
                               "Arabic subtitles available"),
                      systemImage: "captions.bubble.fill")
                    .font(.readex(size: 24, weight: .medium))
                    .foregroundColor(Color.white)
                    .lineLimit(1)
            }

            if let actionNote {
                Text(actionNote)
                    .font(.readex(size: 25))
                    .foregroundColor(store.palette.secondaryText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1400, alignment: .leading)
            }

            if let debridStatus {
                HStack(spacing: 14) {
                    if debridResolving { ProgressView() }
                    Text(debridStatus)
                        .font(.readex(size: 25, weight: .medium))
                        .foregroundColor(Color.white)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 1400, alignment: .leading)
            }
        }
    }

    /// Trailer icon button — always present and focusable.
    /// Focus resting for the configured preview delay (off/1/3/5 s,
    /// default 3) starts a muted inline preview in the full-screen
    /// backdrop; moving focus stops it, select plays fullscreen
    /// with sound. YouTube-only / missing trailers say so honestly
    /// instead of the button vanishing or doing nothing — and
    /// NEVER redirect out to YouTube (Rakan's rule).
    private var trailerButton: some View {
        Button {
            stopTrailerPreview()
            playTrailerInApp()
        } label: {
            DetailIconLabel(
                symbol: "video.fill", palette: store.palette,
                isPrimary: false, isActive: hasTrailer)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 48, scale: 1.05))
        .focused($focusedAction, equals: .trailer)
        .accessibilityLabel(store.tr("الإعلان", "Trailer"))
        .onChange(of: focusedAction) { _, focused in
            if focused == .trailer {
                scheduleTrailerPreview()
            } else {
                stopTrailerPreview()
            }
        }
        // Trailer metadata arriving while focus already rests
        // on the button must still start the preview.
        .onChange(of: effectiveDirectTrailer?.url) { _, _ in
            if focusedAction == .trailer {
                scheduleTrailerPreview()
            } else if trailerPreviewActive {
                stopTrailerPreview()
            }
        }
    }

    /// The trailer plays IN-APP only, never by redirecting
    /// out (Rakan's rule: no YouTube app / link, ever;
    /// build 43 deleted YouTube extraction entirely).
    /// Route order: (1) direct stream from this title's
    /// meta trailerStreams, (2) direct stream from ANY
    /// other add-on's meta, (3) TrailerService cached
    /// add-on direct, (4) standalone "<title> Trailer"
    /// search across catalog/stream/Debrid add-ons,
    /// (5) a torrent-hash trailer resolved via Debrid,
    /// (6) Apple/iTunes 30-second preview clip as the
    /// fallback. Official full trailer wins among direct
    /// links. All play fullscreen in Wamda's own player;
    /// the muted hover preview uses the same direct finds
    /// (never a Debrid resolve on hover). A ytId-only
    /// result is metadata for the honest note, never
    /// played.
    private func scheduleTrailerPreview() {
        trailerFocusTask?.cancel()
        guard store.settings.focusPreviewMode != .off,
              let delay = store.settings
                .trailerPreviewDelay.seconds,
              playback == nil else {
            return
        }
        // No direct trailer known yet and the expanded search
        // already ran this visit: hovering again must not
        // re-hammer every add-on for a known miss.
        if effectiveDirectTrailer == nil
            && expandedTrailerSearched {
            return
        }
        let generation = trailerGeneration
        let profileID = store.activeProfileID
        trailerFocusTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled,
                  focusedAction == .trailer,
                  playback == nil else { return }
            // Full-screen hover preview (build 46): only
            // a banner-quality trailer plays stretched
            // over the backdrop — no iTunes clip, no
            // low-res, no trivial clip. Those remain
            // for the contained poster card / explicit
            // press (labelled) respectively.
            if let trailer = effectiveDirectTrailer,
               !discoveredTrailerIsPreviewClip,
               DiscoveryService
                .isBannerQualityPreview(trailer) {
                withAnimation { trailerPreviewActive = true }
                return
            }
            // A known trailer below the banner floor does
            // not end the search: another add-on may hold
            // a banner-quality one (gate below decides).
            // Hover preview uses the cheap expanded sources
            // (other meta add-ons' direct links only —
            // build 46: no iTunes clip on the full-screen
            // backdrop; it plays only in the contained
            // poster card, or on explicit press). The
            // standalone "<title> Trailer" catalog sweep is
            // press-only (round 10 perf): resting focus on
            // the trailer button must not fan out a search
            // across every catalog/stream add-on. A
            // Debrid-only trailer is NOT resolved on hover
            // either — that can add a torrent to the user's
            // account; it resolves on an explicit press.
            let found = await searchExpandedTrailer(
                includeStandalone: false,
                includeITunesPreview: false)
            guard !Task.isCancelled,
                  generation == trailerGeneration,
                  profileID == store.activeProfileID,
                  focusedAction == .trailer,
                  playback == nil,
                  let foundTrailer = found.direct,
                  !found.isPreviewClip,
                  DiscoveryService
                    .isBannerQualityPreview(foundTrailer)
            else { return }
            withAnimation { trailerPreviewActive = true }
        }
    }

    /// Memoised result so far, in result form.
    private var expandedTrailerMemo: ExpandedTrailerResult {
        ExpandedTrailerResult(
            direct: discoveredTrailer,
            debrid: discoveredDebridTrailer ?? debridTrailer,
            youtubeID: discoveredYouTubeTrailerID
                ?? youtubeTrailerID,
            isPreviewClip: discoveredTrailerIsPreviewClip)
    }

    /// Expanded direct-trailer search shared by the press
    /// and the hover preview (round 10 perf):
    /// - ONE in-flight search: a press during/after a
    ///   hover search joins it instead of duplicating the
    ///   sweep; if the joined search was hover-scoped and
    ///   found nothing direct, the press then runs only
    ///   the remaining standalone phase.
    /// - Standalone "<title> Trailer" runs ONLY on press
    ///   (`includeStandalone`), never on hover/focus rest.
    /// - Total deadline 14 s across all phases; a timed
    ///   out phase is not memoised as a miss, so a later
    ///   press can still complete it.
    /// Route order: (2) every meta add-on's
    /// trailerStreams (direct only), (3) TrailerService
    /// cached add-on direct, (4) standalone search, and
    /// — only when `includeITunesPreview` and no Debrid
    /// candidate exists — (6) Apple's 30-second preview
    /// clip. ytId is metadata only; never redirects.
    @MainActor
    private func searchExpandedTrailer(
        includeStandalone: Bool,
        includeITunesPreview: Bool
    ) async -> ExpandedTrailerResult {
        // At most two rounds: join the in-flight search,
        // then (press only) run whatever phase it skipped.
        for _ in 0..<3 {
            if expandedTrailerSearched,
               !includeStandalone
                   || standaloneTrailerSearched
                   || (discoveredTrailer != nil
                       && !discoveredTrailerIsPreviewClip) {
                return expandedTrailerMemo
            }
            if let task = expandedTrailerTask {
                let token = expandedTrailerTaskToken
                _ = await task.value
                if expandedTrailerTaskToken == token {
                    expandedTrailerTask = nil
                }
                continue
            }
            expandedTrailerTaskToken += 1
            let token = expandedTrailerTaskToken
            let task = Task { @MainActor in
                await self.performExpandedTrailerSearch(
                    includeStandalone: includeStandalone,
                    includeITunesPreview:
                        includeITunesPreview)
            }
            expandedTrailerTask = task
            let result = await task.value
            if expandedTrailerTaskToken == token {
                expandedTrailerTask = nil
            }
            return result
        }
        return expandedTrailerMemo
    }

    /// One search sweep under a 14 s total deadline. The
    /// deadline race cancels the loser; phases check
    /// cancellation and only completed phases memoise.
    @MainActor
    private func performExpandedTrailerSearch(
        includeStandalone: Bool,
        includeITunesPreview: Bool
    ) async -> ExpandedTrailerResult {
        let result = await withTaskGroup(
            of: ExpandedTrailerResult?.self
        ) { group in
            group.addTask { @MainActor in
                await self.expandedTrailerPhases(
                    includeStandalone: includeStandalone,
                    includeITunesPreview:
                        includeITunesPreview)
            }
            group.addTask {
                try? await Task.sleep(
                    nanoseconds: 14_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // Timed out: return whatever phases memoised,
        // without claiming the search completed.
        return result ?? expandedTrailerMemo
    }

    @MainActor
    private func expandedTrailerPhases(
        includeStandalone: Bool,
        includeITunesPreview: Bool
    ) async -> ExpandedTrailerResult {
        var debrid = discoveredDebridTrailer ?? debridTrailer
        var youtubeID = discoveredYouTubeTrailerID
            ?? youtubeTrailerID
        if !expandedTrailerSearched {
            // (2) Every meta add-on's trailerStreams,
            // direct only, best stated quality.
            let searched =
                await searchTrailerStreamsAcrossAddons()
            if Task.isCancelled {
                return expandedTrailerMemo
            }
            if debrid == nil { debrid = searched.debrid }
            if youtubeID == nil {
                youtubeID = searched.youtubeID
            }
            if let found = searched.direct {
                rememberExpandedTrailer(
                    direct: found, debrid: debrid,
                    youtubeID: youtubeID,
                    isPreviewClip: false)
                return expandedTrailerMemo
            }
            // (3) TrailerService: cached add-on direct
            // (official full trailer priority).
            let info = await TrailerService.trailer(
                for: preview, store: store)
            if Task.isCancelled {
                return expandedTrailerMemo
            }
            if let found = info?.directStream,
               Self.isDirectTrailer(found) {
                rememberExpandedTrailer(
                    direct: found, debrid: debrid,
                    youtubeID: youtubeID,
                    isPreviewClip: false)
                return expandedTrailerMemo
            }
            if youtubeID == nil {
                youtubeID = info?.youtubeID
            }
            // Cheap phases complete: memoise even when the
            // standalone phase is still owed to a press.
            rememberExpandedTrailer(
                direct: nil, debrid: debrid,
                youtubeID: youtubeID, isPreviewClip: false)
        }
        if includeStandalone, !standaloneTrailerSearched,
           discoveredTrailer == nil
               || discoveredTrailerIsPreviewClip {
            // (4) Standalone "<title> Trailer" title
            // search — explicit press only.
            let standalone = await TrailerService
                .standaloneTrailer(
                    titles: [meta.name, preview.name,
                             detail?.name]
                        .compactMap { $0 },
                    year: meta.yearValue,
                    type: preview.type,
                    excludingID: preview.id, store: store)
            if Task.isCancelled {
                return expandedTrailerMemo
            }
            standaloneTrailerSearched = true
            if debrid == nil { debrid = standalone.debrid }
            if youtubeID == nil {
                youtubeID = standalone.youtubeID
            }
            if let found = standalone.direct,
               Self.isDirectTrailer(found) {
                rememberExpandedTrailer(
                    direct: found, debrid: debrid,
                    youtubeID: youtubeID,
                    isPreviewClip: false)
                return expandedTrailerMemo
            }
            rememberExpandedTrailer(
                direct: discoveredTrailer, debrid: debrid,
                youtubeID: youtubeID,
                isPreviewClip:
                    discoveredTrailerIsPreviewClip)
        }
        // (6) Apple/iTunes 30-second preview clip — last
        // resort, and never ahead of a resolvable Debrid
        // trailer (a full trailer beats a 30 s clip; the
        // press path resolves Debrid first, then asks
        // here via its own iTunes call).
        if includeITunesPreview, debrid == nil,
           discoveredTrailer == nil,
           let clip = await TrailerService.iTunesPreview(
               titles: [meta.name, preview.name,
                        detail?.name].compactMap { $0 },
               year: meta.yearValue, type: preview.type),
           Self.isDirectTrailer(clip) {
            if Task.isCancelled {
                return expandedTrailerMemo
            }
            rememberExpandedTrailer(
                direct: clip, debrid: debrid,
                youtubeID: youtubeID, isPreviewClip: true)
        }
        return expandedTrailerMemo
    }

    private func rememberExpandedTrailer(
        direct: AddonStream?, debrid: AddonStream?,
        youtubeID: String?, isPreviewClip: Bool
    ) {
        discoveredTrailer = direct
        discoveredTrailerIsPreviewClip = isPreviewClip
        discoveredDebridTrailer = debrid
        discoveredYouTubeTrailerID = youtubeID
        expandedTrailerSearched = true
    }

    private func playTrailerInApp() {
        guard store.kidsAllows(meta) else {
            actionNote = store.tr(
                "هذا العنوان غير متاح في ملف الأطفال.",
                "This title is not available in the kids profile.")
            return
        }
        // Double-press / already-playing guard.
        guard playback == nil, trailerSearchTask == nil
        else { return }
        // A hover-found iTunes preview clip does not end
        // the press search: the standalone phase (press
        // only) may still find the full trailer.
        if let trailer = effectiveDirectTrailer,
           directTrailer != nil
               || !discoveredTrailerIsPreviewClip
               || standaloneTrailerSearched {
            presentTrailer(
                trailer,
                isPreviewClip: directTrailer == nil
                    && discoveredTrailerIsPreviewClip)
            return
        }
        actionNote = store.tr(
            "جارٍ البحث عن إعلان يشتغل داخل التطبيق عند إضافاتك…",
            "Looking for a trailer that plays in-app from your add-ons…")
        trailerGeneration += 1
        let generation = trailerGeneration
        let profileID = store.activeProfileID
        trailerSearchTask = Task { @MainActor in
            defer {
                if generation == trailerGeneration {
                    trailerSearchTask = nil
                }
            }
            @MainActor func stillCurrent() -> Bool {
                generation == trailerGeneration
                    && profileID == store.activeProfileID
                    && playback == nil
            }
            // Routes (2)–(4): meta add-ons' direct links,
            // standalone "<title> Trailer" search.
            let found = await searchExpandedTrailer(
                includeStandalone: true,
                includeITunesPreview: false)
            guard stillCurrent() else { return }
            // A preserved preview clip yields to a Debrid
            // full trailer below; it presents only when
            // no Debrid candidate exists (or via the
            // iTunes last resort after a Debrid failure).
            if let direct = found.direct,
               !found.isPreviewClip || found.debrid == nil {
                actionNote = nil
                presentTrailer(
                    direct,
                    isPreviewClip: found.isPreviewClip)
                return
            }
            // (5) Torrent-hash trailer via the user's Debrid,
            // exactly like a stream row.
            var debridNote: String?
            if let hashTrailer = found.debrid {
                if let resolved = await debridResolved(
                    hashTrailer,
                    contextID: preview.id + "-trailer") {
                    guard stillCurrent() else { return }
                    actionNote = nil
                    debridStatus = nil
                    presentTrailer(resolved)
                    return
                }
                guard stillCurrent() else { return }
                // Uncached-confirm is awaiting a second press:
                // surface it and stop, so the confirming press
                // still gets the full trailer. Other Debrid
                // failures (no provider/key, resolve error)
                // fall through to the iTunes last resort; the
                // actionable Debrid note is shown if that also
                // finds nothing.
                if pendingUncachedKey != nil {
                    actionNote = debridStatus
                    return
                }
                debridNote = debridStatus
            }
            // (6) Apple/iTunes preview clip, last resort.
            if let clip = await TrailerService.iTunesPreview(
                   titles: [meta.name, preview.name,
                            detail?.name].compactMap { $0 },
                   year: meta.yearValue, type: preview.type),
               Self.isDirectTrailer(clip) {
                guard stillCurrent() else { return }
                rememberExpandedTrailer(
                    direct: clip, debrid: found.debrid,
                    youtubeID: found.youtubeID,
                    isPreviewClip: true)
                presentTrailer(clip, isPreviewClip: true)
                return
            }
            guard stillCurrent() else { return }
            if let debridNote {
                actionNote = debridNote
            } else if found.youtubeID != nil {
                // ytId metadata only after searching every
                // route: honest note, NO redirect out and
                // no extraction (build 43).
                actionNote = store.tr(
                    "بحثنا عند إضافاتك (بما فيها بحث «\(meta.name) Trailer») وفي Apple وما لقينا إعلانًا مباشرًا؛ المتوفر على يوتيوب فقط، ولا يمكن تشغيله داخل التطبيق.",
                    "We searched your add-ons (including a \"\(meta.name) Trailer\" title search) and Apple and found no direct trailer; it is only on YouTube and cannot play inside the app.")
            } else {
                actionNote = store.tr(
                    "ما لقينا إعلانًا لهذا العمل عند إضافاتك ولا Apple، بعد بحث كل الطرق.",
                    "No trailer found from your add-ons or Apple, after searching every route.")
            }
        }
    }

    /// Fan out over the enabled meta add-ons (bounded, in
    /// parallel) collecting every trailerStreams entry:
    /// best DIRECT trailer (official full trailer first,
    /// then quality), else a Debrid-resolvable one, else
    /// ytId metadata only. Tries the catalog id and the
    /// IMDb id, whichever each add-on declares.
    @MainActor
    private func searchTrailerStreamsAcrossAddons() async
        -> (direct: AddonStream?, debrid: AddonStream?,
            youtubeID: String?)
    {
        let client = store.addonClient
        let ids = [preview.id, detail?.resolvedIMDbID
                   ?? preview.resolvedIMDbID]
            .compactMap { $0 }
        var candidates: [(addon: InstalledAddon, id: String)] = []
        for addon in store.enabledAddons {
            guard let resource = addon.manifest
                .resource(named: "meta") else { continue }
            if let id = ids.first(where: {
                resource.matches(type: preview.type, id: $0)
            }) {
                candidates.append((addon, id))
            }
        }
        candidates = Array(candidates.prefix(8))
        let type = preview.type
        let expectedIMDbID = preview.resolvedIMDbID
        let expectedName = preview.name
        let expectedYear = preview.yearValue
        let collected: [AddonStream] = await withTaskGroup(
            of: [AddonStream].self
        ) { group in
            for candidate in candidates {
                group.addTask {
                    // Single-request trailer meta: the full
                    // Arabic-retry meta() chain (up to four
                    // requests per add-on) is for the detail
                    // page, not a trailer lookup.
                    let fetched = await client.trailerMeta(
                        addon: candidate.addon, type: type,
                        id: candidate.id)
                    // Build 49 identity gate: only the
                    // requested work's own trailerStreams.
                    guard let detail = fetched,
                          DiscoveryService.trailerMetaMatches(
                            detail,
                            requestedID: candidate.id,
                            expectedIMDbID: expectedIMDbID,
                            expectedName: expectedName,
                            expectedYear: expectedYear)
                    else { return [] }
                    return detail.trailerStreams ?? []
                }
            }
            var all: [AddonStream] = []
            for await streams in group { all += streams }
            return all
        }
        let all = (detail?.trailerStreams ?? []) + collected
        let direct = all.filter {
                Self.isDirectTrailer($0)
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
        return (direct,
                all.first {
                    $0.isDebridResolvable
                        && DiscoveryService
                            .trailerLabelRank($0) <= 2
                },
                all.first {
                    !($0.ytId?.isEmpty ?? true)
                        && DiscoveryService
                            .trailerLabelRank($0) <= 2
                }?.ytId)
    }

    private func presentTrailer(
        _ stream: AddonStream, isPreviewClip: Bool = false
    ) {
        guard playback == nil else { return }
        stopTrailerPreview()
        closeSourcesPanelForPlayback()
        if isPreviewClip {
            // Honest labelling: Apple's clip is a 30-second
            // preview of the title, not the full trailer.
            // The note is waiting on the page when the player
            // closes; the player title says it too.
            actionNote = store.tr(
                "ما لقينا إعلانًا كاملًا يشتغل داخل التطبيق، فهذا مقطع معاينة ٣٠ ثانية من Apple بجودة منخفضة.",
                "No full in-app trailer was found, so this is Apple's 30-second low-resolution preview clip.")
        }
        playback = PlaybackRequest(
            stream: stream,
            title: meta.name + (isPreviewClip
                ? store.tr(" — معاينة Apple (٣٠ ثانية)",
                           " — Apple preview (30s)")
                : store.tr(" — الإعلان", " — Trailer")),
            type: preview.type,
            videoID: preview.id + "-trailer",
            metaID: preview.id, poster: meta.poster,
            logo: meta.logo, backdrop: meta.background,
            isTrailer: true,
            originalLanguageCode: originalLanguageCode)
    }

    private func stopTrailerPreview() {
        trailerFocusTask?.cancel()
        trailerFocusTask = nil
        if trailerPreviewActive {
            withAnimation { trailerPreviewActive = false }
        }
    }

    // MARK: Episodes

    /// All seasons including Season 0 specials (previously
    /// hidden whenever a regular season existed, making
    /// specials unreachable). The DEFAULT season/episode
    /// still prefers regular seasons (see activeSeason).
    private var seasons: [Int] {
        Array(Set(videos.map { $0.season ?? 1 })).filter { $0 >= 0 }.sorted()
    }

    private var activeSeason: Int {
        if let selectedSeason, seasons.contains(selectedSeason) {
            return selectedSeason
        }
        if let season = videos.first(
            where: { $0.id == defaultVideoID })?.season,
           seasons.contains(season) {
            return season
        }
        return seasons.first { $0 >= 1 } ?? seasons.first ?? 1
    }

    private var seasonVideos: [MetaVideo] {
        videos.filter { ($0.season ?? 1) == activeSeason }
    }

    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("الحلقات", "Episodes"))
                .font(.readex(size: 38, weight: .bold))
                .foregroundColor(.white)
            // Seasons selector chips (الموسم 1، الموسم 2…)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(seasons, id: \.self) { season in
                        Button {
                            selectedSeason = season
                            if let first = videos.first(where: {
                                ($0.season ?? 1) == season
                            }) {
                                // videos are broadcast-sorted
                                // on load, so this is E1.
                                selectEpisode(first)
                            }
                        } label: {
                            SeasonChipLabel(
                                title: season == 0
                                    ? store.tr("حلقات خاصة",
                                               "Specials")
                                    : store.tr("الموسم \(season)",
                                                "Season \(season)"),
                                isSelected: season == activeSeason,
                                palette: store.palette)
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 999, scale: 1.05))
                    }
                }
                // Focus-scale headroom inside the row (see the
                // cast row); negative padding on the scroll
                // view keeps the first chip resting exactly on
                // the 90pt side margin.
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            // Item 7: RTL — chips start at the physical RIGHT
            // in Arabic (leading = right) and run leftwards.
            .defaultScrollAnchor(.leading)
            .padding(.horizontal, -24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()

            // Horizontal landscape episode cards (reference layout).
            // Finale badges precomputed once for the season —
            // per-card computation rescanned every episode of
            // the show on every render pass.
            let finaleByVideoID = finaleBadges()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top,
                           spacing: WamdaMetrics.itemSpacing) {
                    ForEach(seasonVideos) { video in
                        episodeCard(
                            video,
                            finale: finaleByVideoID[video.id])
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 24)
            }
            // Item 7: episode 1 rests at the physical RIGHT in
            // Arabic; later episodes run leftwards and the row
            // scrolls that way. defaultScrollAnchor(.leading)
            // pins the initial offset to the leading (right)
            // edge so the row never opens pre-scrolled.
            .defaultScrollAnchor(.leading)
            .padding(.horizontal, -24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
        // Item 7 (supersedes the old LTR pin): the whole
        // section follows the UI language — Arabic is fully
        // RTL starting from the right, English LTR from the
        // left. Card text alignment follows automatically.
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Season/series finale label per video id, computed in
    /// one pass over the (broadcast-sorted) episode list.
    private func finaleBadges() -> [String: String] {
        var lastBySeason: [Int: MetaVideo] = [:]
        for video in videos {
            if let season = video.season {
                lastBySeason[season] = video
            }
        }
        guard let maxSeason = lastBySeason.keys.max()
        else { return [:] }
        let status = (detail?.status ?? "").lowercased()
        let ended = status.contains("ended")
            || status.contains("cancel")
            || status.contains("منتهي")
        var result: [String: String] = [:]
        for (season, video) in lastBySeason where season >= 1 {
            result[video.id] = season == maxSeason && ended
                ? store.tr("نهاية المسلسل", "Series finale")
                : store.tr("آخر حلقة بالموسم", "Season finale")
        }
        return result
    }

    private func episodeCard(_ video: MetaVideo,
                             finale: String? = nil) -> some View {
        let watched = isEpisodeWatched(video)
        let hideDetails = store.settings.hideSpoilers && !watched
        let progress = episodeProgress(video)
        let isSelected = video.id == activeVideoID
        return Button {
            // Press = sources panel for this episode
            // (Stremio-style): select it (streams reload if it
            // changed; the previous episode's are cleared in
            // selectEpisode) and open the panel over the page.
            // Menu closes it and focus returns to this card.
            // Auto-play-next from the player is a separate path
            // (moveToEpisode) and is cancelled by this press.
            selectEpisode(video)
            pendingAutoPlayNext = false
            openSourcesPanel(returnEpisodeID: video.id)
        } label: {
            DetailFocusRing(palette: store.palette,
                            cornerRadius: 18, maxScale: 1.04) {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        // Still -> backdrop -> poster -> dark
                        // gradient + episode title (PosterImage
                        // placeholder). Never blank white.
                        // Spoiler-hidden episodes skip the still
                        // and use the title artwork instead.
                        PosterImage(
                            urlString: hideDetails
                                ? (meta.background ?? meta.poster)
                                : video.thumbnail,
                            title: hideDetails
                                ? store.tr("حلقة لم تشاهدها بعد",
                                           "Unwatched episode")
                                : video.displayTitle,
                            kind: .backdrop,
                            fallbackURLString: hideDetails
                                ? meta.poster
                                : (meta.background ?? meta.poster),
                            qualityOverride: detailQuality,
                            maxPixelSize: 960,
                            contentMode: .fill)
                            .frame(width: 480, height: 270)
                        if hideDetails {
                            Color.black.opacity(0.45)
                                .frame(width: 480, height: 270)
                                .allowsHitTesting(false)
                        }
                        // Finished mark (build 43): SMALL
                        // checkmark at the PHYSICAL left
                        // (explicit LTR frame — topLeading
                        // is the physical right in RTL),
                        // finished episodes only. The old
                        // large right-hand check is gone.
                        if watched {
                            Image(systemName: "checkmark")
                                .font(.system(size: 20,
                                              weight: .bold))
                                .foregroundColor(workOnColor)
                                .padding(8)
                                .background(
                                    Circle().fill(workColor))
                                .padding(12)
                                .frame(width: 480, height: 270,
                                       alignment: .topLeading)
                                .environment(\.layoutDirection,
                                             .leftToRight)
                                .accessibilityLabel(store.tr(
                                    "مشاهَدة", "Watched"))
                        }
                        // Selected episode (build 43): a
                        // light dot in the work colour at
                        // the physical right instead of
                        // the old checkmark.
                        if isSelected {
                            Circle()
                                .fill(workColor)
                                .frame(width: 16, height: 16)
                                .overlay(
                                    Circle().strokeBorder(
                                        Color.white.opacity(0.45),
                                        lineWidth: 1))
                                .shadow(color: .black.opacity(0.45),
                                        radius: 4, y: 1)
                                .padding(14)
                                .frame(width: 480, height: 270,
                                       alignment: .topTrailing)
                                .environment(\.layoutDirection,
                                             .leftToRight)
                                .accessibilityLabel(store.tr(
                                    "الحلقة المختارة",
                                    "Selected episode"))
                        }
                        if progress > 0 && progress < 0.95 {
                            // Custom bar (build 43): fill in
                            // the season colour, track
                            // white. Leading-anchored, so
                            // it fills from the right in
                            // Arabic and the left in English.
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: 448, height: 6)
                                Capsule()
                                    .fill(workColor)
                                    .frame(
                                        width: 448 * CGFloat(min(max(progress, 0), 1)),
                                        height: 6)
                            }
                            .padding(.bottom, 12)
                            .frame(width: 480, height: 270,
                                   alignment: .bottom)
                        }
                    }
                    .frame(width: 480, height: 270)
                    .cornerRadius(18)
                    // Same gloss sweep as focused posters
                    // (build 42), focused state only.
                    .overlay { EpisodeCardShine() }
                    // Focused indication (build 43): work-
                    // colour border INSIDE the still bounds
                    // (+ thin dark inner line so it reads
                    // on a same-colour still). No coloured
                    // background/wash/glass behind the card.
                    .overlay {
                        EpisodeCardFocusBorder(color: workColor)
                    }
                    // White cursor line under the episode
                    // still, focused only; its height is
                    // always reserved so cards never jump.
                    EpisodeCardCursorLine()

                    Text(hideDetails
                         ? "\(video.episodeNumber ?? 0). "
                            + store.tr("حلقة لم تشاهدها بعد",
                                       "Unwatched episode")
                         : "\(video.episodeNumber ?? 0). "
                            + video.displayTitle)
                        .font(.readex(size: 30, weight: .semibold))
                        // Build 43: EVERY episode title in
                        // the current season-poster work
                        // colour (finished included).
                        .foregroundColor(workTextColor)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 480, alignment: .leading)
                    if let finale {
                        Text(finale)
                            .font(.readex(size: 24, weight: .bold))
                            .foregroundColor(.black)
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .background(Color.white)
                            .cornerRadius(8)
                    }
                    // Under the still: synopsis first, then the
                    // release date (Rakan's order).
                    if !hideDetails,
                       let overview = episodeOverview(video) {
                        Text(overview)
                            .font(.readex(size: 24))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineSpacing(4)
                            .lineLimit(3)
                            .minimumScaleFactor(0.9)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                            .frame(width: 480, alignment: .leading)
                    }
                    if let released = video.released {
                        Text(airDateText(released))
                            .font(.readex(size: 24))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .lineLimit(1)
                    }
                }
                .frame(width: 480, alignment: .leading)
                .padding(8)
            }
        }
        // Scale only from the style: the card draws its
        // own focus border + white line (above), and no
        // wash/glass/shadow sits behind it (build 43).
        .buttonStyle(SnowyGlassFocusButtonStyle(
            cornerRadius: 18, scale: 1.04,
            drawsFocusOutline: false))
        .focused($focusedEpisodeID, equals: video.id)
        .contextMenu {
            Button {
                // Same as pressing the episode: sources panel.
                selectEpisode(video)
                pendingAutoPlayNext = false
                openSourcesPanel(returnEpisodeID: video.id)
            } label: {
                Label(store.tr("اختيار المصدر", "Choose Source"),
                      systemImage: "server.rack")
            }
            Button {
                toggleEpisodeWatched(video)
            } label: {
                Label(watched
                      ? store.tr("علّم كغير مشاهَدة",
                                 "Mark Unwatched")
                      : store.tr("علّم كمشاهَدة", "Mark Watched"),
                      systemImage: watched ? "xmark.circle" : "checkmark.circle.fill")
            }
        }
    }

    /// Arabic episode synopsis when one candidate is Arabic
    /// and the UI is Arabic (items 33/36).
    private func episodeOverview(_ video: MetaVideo) -> String? {
        let candidates = [video.overview, video.description]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty }
        if store.settings.language == .arabic {
            if let arabic = candidates.first(
                where: Self.containsArabic) {
                return arabic
            }
            let key = "s\(video.season ?? 1)e\(video.episodeNumber ?? 0)"
            if let arabic = tmdbEpisodeOverviews[key] {
                return arabic
            }
        }
        return candidates.first
    }

    // Formatters are expensive to build; per-card/per-render
    // construction was part of the detail-page lag.
    private static let isoParser = ISO8601DateFormatter()
    private static let isoFractionalParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        return formatter
    }()
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    private static let arabicDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ar")
        // Gregorian explicitly: an ar_SA-style locale would
        // otherwise render Hijri dates for episode releases.
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateStyle = .medium
        return formatter
    }()
    private static let englishDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateStyle = .medium
        return formatter
    }()

    private func airDateText(_ released: String) -> String {
        let formatter = store.settings.language == .arabic
            ? Self.arabicDateFormatter
            : Self.englishDateFormatter
        if let date = Self.isoParser.date(from: released)
            ?? Self.isoFractionalParser.date(from: released) {
            return formatter.string(from: date)
        }
        // Date-only: parse and render in UTC so the stated
        // day never shifts with the viewer's time zone.
        guard let date = Self.dayParser.date(
            from: String(released.prefix(10))) else {
            return released
        }
        let utcFormatter = DateFormatter()
        utcFormatter.locale = formatter.locale
        utcFormatter.calendar = Calendar(identifier: .gregorian)
        utcFormatter.dateStyle = .medium
        utcFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        return utcFormatter.string(from: date)
    }

    private func episodeLabel(_ video: MetaVideo) -> String {
        if video.season == 0, let episode = video.episodeNumber {
            return store.tr("حلقة خاصة \(episode)",
                            "Special \(episode)")
        }
        if let season = video.season, let episode = video.episodeNumber {
            return "S\(season) E\(episode)"
        }
        if let episode = video.episodeNumber {
            return store.tr("حلقة \(episode)", "Episode \(episode)")
        }
        return video.id
    }


    // MARK: Cast / similar

    @ViewBuilder
    private var castSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(store.tr("طاقم العمل", "Cast & Crew"))
                .font(.readex(size: 38, weight: .bold))
                .foregroundColor(store.palette.primaryText)
            if !castLoaded {
                ProgressView()
            } else if castMembers.isEmpty {
                Text(store.tr(
                    "الإضافة ما وفّرت طاقم عمل لهذا العنوان. الصور والأدوار تظهر إذا حفظت توكن TMDB في قسم المزامنة وكان للعنوان معرّف IMDb/TMDB.",
                    "The add-on provided no cast for this title. Photos and roles appear with a TMDB token saved in Sync and an IMDb/TMDB id."))
                    .font(.readex(size: 27))
                    .foregroundColor(store.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1500, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 30) {
                        ForEach(castMembers) { person in
                            NavigationLink(value: PersonRef(
                                name: person.name,
                                tmdbPersonID: person.tmdbPersonID,
                                photoURL: person.photoURL)) {
                                DetailFocusRing(
                                    palette: store.palette,
                                    cornerRadius: 18,
                                    maxScale: 1.04) {
                                VStack(spacing: 12) {
                                    PosterImage(
                                        urlString: person.photoURL,
                                        title: "",
                                        maxPixelSize: 560)
                                        .frame(width: 240,
                                               height: 360)
                                        .cornerRadius(18)
                                    Text(person.name)
                                        .font(.readex(size: 26, weight: .semibold))
                                        .foregroundColor(
                                            store.palette.primaryText)
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.8)
                                        .fixedSize(horizontal: false,
                                                   vertical: true)
                                        .multilineTextAlignment(.center)
                                    if let role = person.role,
                                       !role.isEmpty {
                                        Text(person.isDirector
                                             ? store.tr("إخراج", "Director")
                                             : role)
                                            .font(.readex(size: 23))
                                            .foregroundColor(
                                                store.palette.secondaryText)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                    }
                                }
                                .frame(width: 240)
                                .padding(6)
                                }
                            }
                            .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 18, scale: 1.04))
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 24)
                }
                .defaultScrollAnchor(.leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
                .padding(.horizontal, -24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            }
        }
    }

    @ViewBuilder
    private var similarSection: some View {
        if similarLoaded, !similarTitles.isEmpty {
            PosterRow(
                title: store.tr("قد يعجبك أيضًا", "You May Also Like"),
                items: similarTitles)
                // PosterRow carries its own 90pt side margin;
                // cancel the page margin so similar titles rest
                // on the same 90pt line as everything else.
                .padding(.horizontal, -WamdaMetrics.sideMargin)
        } else if similarLoaded {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.tr("قد يعجبك أيضًا", "You May Also Like"))
                    .font(.readex(size: 38, weight: .bold))
                    .foregroundColor(.white)
                Text(store.tr(
                    "ما لقينا عناوين مشابهة من إضافاتك لهذا العمل.",
                    "No similar titles found from your add-ons for this title."))
                    .font(.readex(size: 27))
                    .foregroundColor(.white.opacity(0.7))
            }
        }
    }

    /// «مشابه» overlay: focusable poster grid over this
    /// work, using the already-loaded similar titles
    /// (DiscoveryService TMDB recommendations/similar, or
    /// add-on genre matches). Selecting a poster pushes
    /// its detail page; Menu/back closes the panel first
    /// (root onExitCommand) and returns focus to the pill.
    private var similarPanel: some View {
        ZStack {
            Color.black.opacity(0.78)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(store.tr("مشابه", "Similar"))
                            .font(.readex(size: 40, weight: .bold))
                            .foregroundColor(.white)
                        Text(store.tr(
                            "أعمال تشبه \(meta.name)",
                            "Titles like \(meta.name)"))
                            .font(.readex(size: 27))
                            .foregroundColor(
                                Color.white.opacity(0.7))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 0)
                    Button {
                        closeSimilar()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 28,
                                          weight: .semibold))
                            .foregroundColor(workOnColor)
                            .frame(width: 72, height: 72)
                            .background(Circle().fill(workColor))
                    }
                    .buttonStyle(SnowyGlassFocusButtonStyle(
                        cornerRadius: 36, scale: 1.05))
                    .focused($similarCloseFocused)
                    .accessibilityLabel(store.tr(
                        "إغلاق المشابه", "Close Similar"))
                }
                if !similarTitles.isEmpty {
                    ScrollView {
                        LazyVGrid(
                            columns: WamdaMetrics
                                .posterGridColumns(store.settings),
                            spacing: WamdaMetrics.itemSpacing
                        ) {
                            ForEach(similarTitles,
                                    id: \.typeScopedID) { item in
                                NavigationLink(value: item) {
                                    PosterCard(
                                        meta: item,
                                        showsTitleBelow: false)
                                }
                                .buttonStyle(
                                    WamdaPosterFocusButtonStyle())
                            }
                        }
                        .padding(.vertical, 16)
                        .padding(.horizontal, 8)
                    }
                    // Poster grids scroll LTR like poster
                    // rows (focus geometry); the header above
                    // follows the UI language.
                    .focusSection()
                } else if !similarLoaded {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text(store.tr(
                            "جارٍ جلب الأعمال المشابهة…",
                            "Loading similar titles…"))
                            .font(.readex(size: 27))
                            .foregroundColor(.white)
                    }
                    Spacer(minLength: 0)
                } else {
                    Text(store.tr(
                        "ما لقينا عناوين مشابهة من إضافاتك لهذا العمل.",
                        "No similar titles found from your add-ons for this title."))
                        .font(.readex(size: 27))
                        .foregroundColor(.white.opacity(0.7))
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, WamdaMetrics.sideMargin)
            .padding(.vertical, WamdaMetrics.verticalMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: .topLeading)
            .environment(\.layoutDirection,
                         store.settings.language.layoutDirection)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    // MARK: Streams

    private var streamsSection: some View {
        // Filter+sort once per render, not per group.
        let displayed = displayedStreams
        return VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("المصدر — روابط المشاهدة من إضافاتك", "Source — streams from your add-ons"))
                .font(.readex(size: 38, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)

            if let externalPlayerMessage {
                Text(externalPlayerMessage)
                    .font(.readex(size: 27))
                    .foregroundColor(Color.white)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1500, alignment: .leading)
            }

            if let debridStatus {
                HStack(spacing: 14) {
                    if debridResolving { ProgressView() }
                    Text(debridStatus)
                        .font(.readex(size: 27, weight: .medium))
                        .foregroundColor(Color.white)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 1500, alignment: .leading)
            }

            if store.enabledAddons.isEmpty {
                Text(store.tr("لا توجد إضافات مثبتة بعد.",
                              "No add-ons installed yet."))
                    .font(.readex(size: 27))
                    .foregroundColor(store.palette.secondaryText)
            } else if streamGroups.isEmpty {
                if isLoadingStreams {
                    ProgressView()
                } else {
                    // Distinguish "add-ons timed out" (retry
                    // helps) from "no streams exist".
                    VStack(alignment: .leading, spacing: 18) {
                        Text(streamsFailed
                             ? store.tr(
                                "إضافاتك ما ردّت في الوقت المحدد. تحقق من الاتصال وجرّب مرة ثانية.",
                                "Your add-ons did not answer in time. Check the connection and retry.")
                             : store.tr(
                                "إضافاتك ما رجّعت روابط لهذا العنوان.",
                                "Your add-ons returned no streams for this title."))
                            .font(.readex(size: 27))
                            .foregroundColor(
                                store.palette.secondaryText)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                        if !streamDiagnostics.isEmpty {
                            Text(streamDiagnostics)
                                .font(.readex(size: 23))
                                .foregroundColor(
                                    store.palette
                                        .secondaryText)
                                .lineLimit(6)
                                .fixedSize(
                                    horizontal: false,
                                    vertical: true)
                        }
                        Button {
                            streamsFailed = false
                            streamsRetryToken += 1
                        } label: {
                            DetailPillLabel(
                                title: store.tr(
                                    "إعادة جلب الروابط",
                                    "Reload Streams"),
                                symbol: "arrow.clockwise",
                                palette: store.palette)
                        }
                        .buttonStyle(SnowyGlassFocusButtonStyle(
                            cornerRadius: 38, scale: 1.04))
                    }
                    .focusSection()
                }
            } else {
                if isLoadingStreams {
                    // Progressive: arrived groups are already
                    // playable below while the rest load.
                    HStack(spacing: 14) {
                        ProgressView()
                        Text(store.tr(
                            "جارٍ جلب روابط إضافية من باقي إضافاتك…",
                            "Still loading streams from your other add-ons…"))
                            .font(.readex(size: 25))
                            .foregroundColor(
                                store.palette.secondaryText)
                    }
                }
                mySettingsCard
                if let mySettingsNote {
                    Text(mySettingsNote)
                        .font(.readex(size: 27))
                        .foregroundColor(.white.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 1500, alignment: .leading)
                }
                // Stacked, not a row: three 360-wide pills do
                // not fit the panel side by side.
                VStack(alignment: .leading, spacing: 16) {
                    Button {
                        showComparison = true
                    } label: {
                        DetailPillLabel(
                            title: store.tr("مقارنة المصادر",
                                            "Compare Sources"),
                            symbol: "tablecells",
                            palette: store.palette)
                    }
                    .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
                    subtitleFilePicker
                    Button {
                        runSpeedTest()
                    } label: {
                        DetailPillLabel(
                            title: speedTesting
                                ? store.tr("جارٍ القياس…",
                                           "Measuring…")
                                : store.tr("قياس سرعة هذا الرابط",
                                           "Test This Stream's Speed"),
                            symbol: "speedometer",
                            palette: store.palette)
                    }
                    .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
                }
                .focusSection()
                if let speedTestText {
                    Text(speedTestText)
                        .font(.readex(size: 27))
                        .foregroundColor(store.palette.secondaryText)
                        .frame(maxWidth: 1500, alignment: .leading)
                }
                addonFilterBar
                if displayed.isEmpty {
                    Text(store.tr(
                        "ما في روابط تطابق الفلترة الحالية.",
                        "No streams match the current filters."))
                        .font(.readex(size: 27))
                        .foregroundColor(store.palette.secondaryText)
                } else {
                    // ONE flat list in displayed order.
                    // `displayedStreams` is already chip-filtered
                    // and sorted by StreamRanker.sorted(sortOrder)
                    // (إعداداتي/الجودة/الحجم/حسب الإضافة). The old
                    // per-add-on grouping here re-imposed add-on
                    // arrival order on top of that sort, so any
                    // order except «حسب الإضافة» was silently
                    // ignored in the list.
                    // Lazy: hundreds of stream cards in a plain
                    // VStack all laid out up front.
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(displayed) { ranked in
                            streamRow(ranked)
                        }
                    }
                }
            }
        }
    }


    /// اختيار ملف الترجمة beside server selection: external files
    /// from add-ons (language · format · source) or automatic
    /// preferred-language sync. Embedded tracks are selectable in
    /// the player. The choice is remembered per title.
    private var subtitleFilePicker: some View {
        Menu {
            Button {
                selectedSubtitleURL = nil
                selectedSubtitleLanguage = nil
                store.rememberSubtitleChoice(
                    metaID: subtitleMemoryKey, subtitle: nil,
                    alternateMetaIDs:
                        subtitleAliasMemoryKeys)
            } label: {
                Label(store.tr("تلقائي (اللغة المفضلة)",
                               "Automatic (preferred language)"),
                      systemImage: selectedSubtitleURL == nil
                          ? "checkmark.circle.fill" : "circle")
            }
            ForEach(subtitles, id: \.listID) { subtitle in
                Button {
                    selectedSubtitleURL = subtitle.url
                    selectedSubtitleLanguage = subtitle.lang
                    store.rememberSubtitleChoice(
                        metaID: subtitleMemoryKey,
                        subtitle: subtitle,
                        alternateMetaIDs:
                            subtitleAliasMemoryKeys)
                } label: {
                    Label(subtitle.pickerLabel,
                          systemImage: selectedSubtitleURL == subtitle.url
                              && (selectedSubtitleLanguage == nil
                                  || selectedSubtitleLanguage
                                      == subtitle.lang)
                              ? "checkmark.circle.fill" : "captions.bubble")
                }
            }
            if subtitles.isEmpty {
                Text(store.tr(
                    "لا ملفات ترجمة خارجية من الإضافات — المدمجة تُختار من المشغّل",
                    "No external subtitle files from add-ons — embedded tracks are picked in the player"))
            }
        } label: {
            DetailPillLabel(title: chosenSubtitleLabel,
                            symbol: "captions.bubble.fill",
                            palette: store.palette)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 38, scale: 1.04))
    }

    private var chosenSubtitleLabel: String {
        if let chosen = chosenSubtitle {
            return store.tr("الترجمة: \(chosen.pickerLabel)",
                            "Subtitles: \(chosen.pickerLabel)")
        }
        return store.tr("اختيار ملف الترجمة", "Choose Subtitle File")
    }

    private var chosenSubtitle: AddonSubtitle? {
        // Only a file from THIS episode's subtitle list: a
        // remembered URL from another episode must never be
        // handed to the player for this one. URL+language:
        // the same URL in two languages is two choices.
        if let selectedSubtitleURL {
            return subtitles.first {
                $0.url == selectedSubtitleURL
                    && (selectedSubtitleLanguage == nil
                        || $0.lang.lowercased()
                            == selectedSubtitleLanguage!
                                .lowercased())
            }
        }
        return nil
    }

    /// Explicit embedded/off state for this episode: no
    /// addon file may be auto-picked over it.
    private var subtitleExplicitNonFileMode: Bool {
        guard let mode = subtitleMemory?.subtitleMode
        else { return false }
        return mode == "embedded" || mode == "off"
    }

    /// Subtitle to actually play with (item 38): the chosen file,
    /// else a file in the language remembered for this show,
    /// else nil = player's preferred-language automatic pick.
    /// ar/ara/arabic and en/eng/english are the same choice;
    /// a raw hasPrefix missed ara<->ar and matched unrelated
    /// codes sharing a prefix.
    static func subtitleLanguageMatches(_ lang: String,
                                        _ wanted: String) -> Bool {
        func canonical(_ value: String) -> String {
            let base = value.lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .first.map(String.init) ?? value.lowercased()
            switch base {
            case "ar", "ara", "arabic", "العربية", "عربي":
                return "ar"
            case "en", "eng", "english":
                return "en"
            default:
                return base
            }
        }
        return canonical(lang) == canonical(wanted)
    }

    private var effectiveSubtitle: AddonSubtitle? {
        if subtitleExplicitNonFileMode { return nil }
        if let chosenSubtitle { return chosenSubtitle }
        if let language = (store.serverMemory(
                metaID: preview.id)?.subtitleLanguage
                ?? subtitleMemory?.subtitleLanguage),
           !language.isEmpty {
            return subtitles.first {
                Self.subtitleLanguageMatches($0.lang, language)
            }
        }
        return nil
    }

    /// Item 12: «إعداداتي» card (replaces «تشغيل ذكي»). It
    /// shows the link that matches the user's chosen filters —
    /// the auto-select filters from Settings AND the quality /
    /// HDR filter chips below the card — with the matched link
    /// named under the title. Pressing it auto-plays exactly
    /// that source (through playStream, so Debrid resolution,
    /// server memory and the Infuse preference all still apply).
    /// No match: the card stays, says so, and pressing it
    /// explains instead of playing something off-filter.
    private var mySettingsStream: RankedStream? {
        cachedMySettings
    }

    private func computeMySettingsStream() -> RankedStream? {
        // Candidates must pass the Settings auto filters and be
        // auto-playable; the chips below narrow them further.
        let allCandidates = rankedStreams.filter { ranked in
            StreamRanker.isAutoCandidate(
                stream: ranked.stream, settings: store.settings)
                && StreamRanker.passesAutoFilters(
                    info: ranked.info, settings: store.settings)
                && passesChipFilters(ranked)
        }
        // Season pack never the «إعداداتي» pick while a
        // real episode matches (build 45; same rule as
        // computeBestStream).
        let realCandidates = allCandidates.filter { ranked in
            !ranked.info.isSeasonPack(
                episodeRuntimeMinutes: episodeRuntimeMinutes)
        }
        let candidates = realCandidates.isEmpty
            ? allCandidates : realCandidates
        // Server memory wins inside the matching set (same rule
        // as bestStream), else the highest-ranked match.
        if let best = bestStream,
           candidates.contains(where: { $0.id == best.id }) {
            return best
        }
        return candidates.enumerated().max {
            ($0.element.score, -$0.offset)
                < ($1.element.score, -$1.offset)
        }?.element
    }

    /// Human summary of the filters the card matched against.
    private var mySettingsFilterSummary: String {
        let settings = store.settings
        var parts: [String] = []
        func rankLabel(_ rank: Int) -> String {
            switch rank {
            case 4: return "4K"
            case 3: return "1080p"
            case 2: return "720p"
            case 1: return "SD"
            default: return store.tr("أي جودة", "Any quality")
            }
        }
        if remuxOnlyFilter {
            parts.append(store.tr("ريمكس فقط", "Remux only"))
        }
        if let qualityFilter {
            parts.append(rankLabel(qualityFilter))
        } else if settings.autoOnly4KRemux {
            parts.append(store.tr("4K ريمكس فقط", "4K remux only"))
        } else {
            if settings.autoMinQualityRank > 0 {
                parts.append(store.tr(
                    "من \(rankLabel(settings.autoMinQualityRank))",
                    "From \(rankLabel(settings.autoMinQualityRank))"))
            }
            if settings.autoMaxQualityRank < 4 {
                parts.append(store.tr(
                    "حتى \(rankLabel(settings.autoMaxQualityRank))",
                    "Up to \(rankLabel(settings.autoMaxQualityRank))"))
            }
            if parts.isEmpty {
                parts.append(settings.preferredQuality == .auto
                    ? store.tr("أفضل جودة متاحة", "Best available")
                    : settings.preferredQuality.label)
            }
        }
        if let hdrFilter {
            parts.append(hdrFilter.label)
        } else {
            switch settings.autoPreferredHDR {
            case .any:
                if settings.preferDolbyVision {
                    parts.append("Dolby Vision")
                }
            case .dolbyVision: parts.append("Dolby Vision")
            case .hdr10: parts.append("HDR10")
            case .hdr10Plus: parts.append("HDR10+")
            case .sdr: parts.append("SDR")
            }
        }
        if settings.preferRemuxStreams, !settings.autoOnly4KRemux {
            parts.append("Remux")
        }
        if settings.autoExcludeLowQuality {
            parts.append(store.tr("بدون جودة رديئة",
                                  "No low quality"))
        }
        if settings.maxStreamSizeGB > 0 {
            parts.append(store.tr(
                "حتى \(String(format: "%.0f", settings.maxStreamSizeGB)) GB",
                "Up to \(String(format: "%.0f", settings.maxStreamSizeGB)) GB"))
        }
        return parts.joined(separator: " • ")
    }

    @ViewBuilder
    private var mySettingsCard: some View {
        let matched = mySettingsStream
        Button {
            if let matched {
                mySettingsNote = nil
                playStream(matched.stream,
                           addonName: matched.addonName, addonID: matched.addonID, rankedID: matched.id)
            } else {
                mySettingsNote = store.tr(
                    "ما في رابط يطابق إعداداتك والفلاتر المختارة في اللوحة (\(mySettingsFilterSummary)). غيّر الفلاتر أعلى اللوحة أو عدّلها من الإعدادات، أو اختر رابطًا يدويًا من القائمة.",
                    "No stream matches your settings and the filters chosen in the panel (\(mySettingsFilterSummary)). Change the filters at the top of the panel or in Settings, or pick a stream manually.")
            }
        } label: {
            HStack(spacing: 24) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundColor(.white)
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.settings.playerPreference
                            == .externalInfuse
                         ? store.tr("إعداداتي — تشغيل في Infuse",
                                    "My Settings — Play in Infuse")
                         : store.tr("إعداداتي", "My Settings"))
                        .font(.readex(size: 36, weight: .bold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    Text(mySettingsFilterSummary)
                        .font(.readex(size: 24, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    // The matched link, below the filters.
                    if let matched {
                        Text(store.tr(
                            "الرابط المطابق: \(matched.stream.displayName) — \(matched.addonName)",
                            "Matching stream: \(matched.stream.displayName) — \(matched.addonName)"))
                            .font(.readex(size: 25, weight: .semibold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                        badgeRow(matched.info.badges)
                    } else {
                        Text(store.tr(
                            "لا رابط مطابق حاليًا — اضغط للتفاصيل",
                            "No matching stream right now — press for details"))
                            .font(.readex(size: 25, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                    }
                }
                Spacer()
                Image(systemName: "play.fill")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 88, height: 88)
                    .background(Circle().fill(Color.white))
            }
            .foregroundColor(.white)
            .padding(24)
            .frostedGlass(cornerRadius: 20)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 20, scale: 1.02))
        .focused($focusedStreamID, equals: "my-settings")
        .accessibilityLabel(store.tr(
            "إعداداتي — تشغيل الرابط المطابق لفلاترك",
            "My Settings — play the stream matching your filters"))
    }

    private func badgeRow(_ badges: [String]) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(badges.prefix(5).enumerated()),
                    id: \.offset) { _, badge in
                Text(badge)
                    .font(.readex(size: 23, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(8)
            }
        }
    }

    /// Quality filter bar (build 50), directly above
    /// the add-on filter bar and in the same card/chip
    /// style: «الكل» (default) + one chip per quality
    /// PRESENT in the results, highest to lowest
    /// (4K, 1080p, 720p, SD, unknown last), each with
    /// its count. Qualities are never merged: pressing
    /// a quality shows only that quality, size
    /// largest→smallest, gift-box season packs below
    /// episode-size files; pressing it again (or
    /// «الكل») restores every quality. Combines with
    /// the add-on filter: counts here respect the
    /// selected add-ons, and vice versa.
    private var qualityFilterRow: some View {
        let base = rankedStreams.filter {
            passesChipFilters($0, ignoringQuality: true)
        }
        let counts = Dictionary(
            grouping: base,
            by: { $0.info.qualityRank }).mapValues { $0.count }
        var ranks = [4, 3, 2, 1, 0].filter {
            (counts[$0] ?? 0) > 0
        }
        if let qualityFilter, !ranks.contains(qualityFilter) {
            ranks.append(qualityFilter)
            ranks.sort(by: >)
        }
        func label(_ rank: Int) -> String {
            switch rank {
            case 4: return "4K"
            case 3: return "1080p"
            case 2: return "720p"
            case 1: return "SD"
            default: return store.tr("غير معروف", "Unknown")
            }
        }
        return filterRow(
            title: store.tr("فلتر الجودة", "Quality Filter")) {
            filterChip(
                store.tr("الكل", "All") + " (\(base.count))",
                selected: qualityFilter == nil) {
                qualityFilter = nil
                saveGlobalFilters()
            }
            ForEach(ranks, id: \.self) { rank in
                filterChip(
                    label(rank) + " (\(counts[rank] ?? 0))",
                    selected: qualityFilter == rank) {
                    qualityFilter =
                        qualityFilter == rank ? nil : rank
                    saveGlobalFilters()
                }
            }
        }
    }

    /// Add-on filter bar (build 46), under «قياس سرعة
    /// هذا الرابط», same card style as the source
    /// cards/controls: «الكل» + one chip per add-on
    /// present in the results, with its source count.
    /// Multi-select: pressing chips toggles add-ons in
    /// or out of the merged list; «الكل» (or toggling
    /// the last one off) restores every add-on. The
    /// list itself keeps the existing preference order
    /// via displayedStreams/StreamRanker.sorted.
    private var addonFilterBar: some View {
        let groups = streamGroups.filter {
            !$0.streams.isEmpty
        }
        // Counts respect the quality filter (build 50)
        // so the two bars combine honestly: a chip's
        // number is what pressing it would show.
        let addonBase = rankedStreams.filter {
            passesChipFilters($0, ignoringAddon: true)
        }
        let counts = Dictionary(
            grouping: addonBase,
            by: { $0.addonID }).mapValues { $0.count }
        return VStack(alignment: .leading, spacing: 10) {
            Text(store.tr("فلتر الإضافات", "Add-on Filter"))
                .font(.readex(size: 25, weight: .bold))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    filterChip(
                        store.tr("الكل", "All")
                            + " (\(addonBase.count))",
                        selected: selectedAddonIDs.isEmpty) {
                        selectedAddonIDs = []
                        refreshDisplayedCache()
                    }
                    ForEach(groups, id: \.addon.id) { group in
                        filterChip(
                            group.addon.manifest.name
                                + " (\(counts[group.addon.id] ?? 0))",
                            selected: selectedAddonIDs
                                .contains(group.addon.id)) {
                            if selectedAddonIDs
                                .contains(group.addon.id) {
                                selectedAddonIDs
                                    .remove(group.addon.id)
                            } else {
                                selectedAddonIDs
                                    .insert(group.addon.id)
                            }
                            refreshDisplayedCache()
                        }
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
            }
            .focusSection()
        }
        .padding(24)
        .frostedGlass(cornerRadius: 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Sort / HDR / source as press-to-apply chip rows
    /// (quality moved to qualityFilterBar, build 50).
    /// The old tvOS Pickers changed value on left/right arrow
    /// navigation (4K -> Dolby -> 1080 wrap bug, item 23): here
    /// arrows only move focus between chips, and the filter
    /// changes ONLY on press. Selected = snowy fill, focus =
    /// the single frosted snowy-glass ring (items 5/8).
    private var streamControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            filterRow(title: store.tr("الترتيب", "Sort")) {
                filterChip(store.tr("إعداداتي", "My Settings"),
                           selected: sortOrder == .smart) {
                    setSortOrder(.smart)
                }
                filterChip(store.tr("الجودة", "Quality"),
                           selected: sortOrder == .quality) {
                    setSortOrder(.quality)
                }
                filterChip(store.tr("الحجم", "Size"),
                           selected: sortOrder == .size) {
                    setSortOrder(.size)
                }
                filterChip(store.tr("حسب الإضافة", "By Add-on"),
                           selected: sortOrder == .addonOrder) {
                    setSortOrder(.addonOrder)
                }
            }
            qualityFilterRow
            filterRow(title: "HDR") {
                filterChip(store.tr("الكل", "All"),
                           selected: hdrFilter == nil) {
                    hdrFilter = nil; saveGlobalFilters()
                }
                filterChip("Dolby Vision",
                           selected: hdrFilter == .dolbyVision) {
                    hdrFilter = .dolbyVision; saveGlobalFilters()
                }
                filterChip("HDR10+",
                           selected: hdrFilter == .hdr10Plus) {
                    hdrFilter = .hdr10Plus; saveGlobalFilters()
                }
                filterChip("HDR10",
                           selected: hdrFilter == .hdr10) {
                    hdrFilter = .hdr10; saveGlobalFilters()
                }
                filterChip("HLG", selected: hdrFilter == .hlg) {
                    hdrFilter = .hlg; saveGlobalFilters()
                }
            }
            filterRow(title: store.tr("المصدر", "Source")) {
                filterChip(store.tr("الكل", "All"),
                           selected: !remuxOnlyFilter) {
                    remuxOnlyFilter = false
                    saveGlobalFilters()
                }
                filterChip("REMUX", selected: remuxOnlyFilter) {
                    remuxOnlyFilter = true
                    saveGlobalFilters()
                }
            }
        }
        .padding(24)
        .frostedGlass(cornerRadius: 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func setSortOrder(_ order: StreamSortOrder) {
        sortOrder = order
        // Global: the choice survives leaving the title.
        store.settings.streamSortOrder = order
        refreshDisplayedCache()
    }

    private func filterRow<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content) -> some View {
        // Title above its chips: title + four chips in one row
        // overflowed the sources panel's width.
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.readex(size: 25, weight: .bold))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
            HStack(spacing: 14) {
                content()
                Spacer(minLength: 0)
            }
        }
        .focusSection()
    }

    private func filterChip(_ title: String, selected: Bool,
                            action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            SeasonChipLabel(title: title, isSelected: selected,
                            palette: store.palette)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 999, scale: 1.05))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Turns an infoHash stream into a direct-URL stream via the
    /// configured Debrid provider (user's own key). Direct streams
    /// pass through unchanged. Progress/errors are Arabic and land
    /// in `debridStatus`; nil means "do not play".
    @MainActor
    private func debridResolved(_ stream: AddonStream,
                                contextID: String? = nil) async
        -> AddonStream? {
        if stream.isPlayable { return stream }
        guard stream.isDebridResolvable,
              let infoHash = stream.infoHash else { return nil }
        let provider = store.settings.debridProvider
        // Both saved keys are active together; the selector
        // is only the try order (preferred, then fallback).
        let providers = DebridService.activeProviders(
            preferred: provider)
        guard provider != .none else {
            debridStatus = store.tr(
                "هذا رابط تورنت (infoHash) ويحتاج خدمة Debrid عشان يتحوّل لرابط مباشر. اختر Real-Debrid أو TorBox والصق مفتاحك من الإعدادات ← الحسابات ← Debrid.",
                "This is a torrent (infoHash) stream and needs a Debrid service to become a direct link. Pick Real-Debrid or TorBox and paste your key in Settings → Accounts → Debrid.")
            return nil
        }
        guard !providers.isEmpty else {
            debridStatus = store.tr(
                "ما في مفتاح API محفوظ لأي خدمة Debrid. الصقه من الإعدادات ← الحسابات ← Debrid.",
                "No API key saved for any Debrid service. Paste one in Settings → Accounts → Debrid.")
            return nil
        }
        guard !debridResolving else { return nil }
        // Confirmation identity: provider + hash + file +
        // episode/profile context. Confirming one file can
        // never authorise adding a different one.
        let confirmKey = [
            providers.map(\.rawValue).joined(separator: "+"),
            infoHash.lowercased(),
            stream.fileIdx.map(String.init) ?? "-",
            contextID ?? activeVideoID,
            store.activeProfileID,
        ].joined(separator: "|")
        debridResolving = true
        debridStatus = store.tr(
            providers.count > 1
                ? "جارٍ تحويل رابط التورنت عبر \(providers[0].label) ثم \(providers[1].label) إذا احتاج… ممكن ياخذ ثواني إذا كان مخزّنًا عندهم."
                : "جارٍ تحويل رابط التورنت عبر \(providers[0].label)… ممكن ياخذ ثواني إذا كان مخزّنًا عندهم.",
            providers.count > 1
                ? "Converting the torrent stream via \(providers[0].label), then \(providers[1].label) if needed… a few seconds if it is cached with them."
                : "Converting the torrent stream via \(providers[0].label)… a few seconds if it is cached with them.")
        defer { debridResolving = false }
        do {
            let url = try await DebridService.resolve(
                settings: store.settings, infoHash: infoHash,
                fileIdx: stream.fileIdx,
                allowUncachedAdd: pendingUncachedKey == confirmKey)
            pendingUncachedKey = nil
            debridStatus = nil
            var resolved = stream
            resolved.url = url.absoluteString
            resolved.infoHash = nil
            return resolved
        } catch {
            if DebridService.isUncachedConfirmation(error) {
                pendingUncachedKey = confirmKey
                debridStatus = store.tr(
                    "هذا الملف مو مخزّن عند خدمة الديبرد، وإضافته لحسابك ممكن تاخذ وقت. اضغط تشغيل مرة ثانية للتأكيد والإضافة.",
                    "This file is not cached at your debrid service and adding it may take a while. Press play again to confirm and add it.")
            } else {
                // DebridError descriptions are Arabic already.
                debridStatus = (error as? LocalizedError)?
                    .errorDescription ?? error.localizedDescription
            }
            return nil
        }
    }

    private func playStream(_ stream: AddonStream,
                            addonName: String? = nil,
                            addonID: String? = nil,
                            rankedID: String? = nil,
                            resumeOverride: Double? = nil,
                            sourceChangedNotice: Bool = false) {
        // One attempt at a time: double presses used to spawn
        // two resolves/presentations and double-write memory.
        // The guard releases on failure (so the uncached-
        // debrid confirm press still works) and on player
        // dismissal; it is NOT a disabled button, so focus
        // is never lost.
        // Kids profile switched in under an open adult title:
        // known over-limit certification never plays.
        guard store.kidsAllows(meta) else {
            actionNote = store.tr(
                "هذا العنوان غير متاح في ملف الأطفال.",
                "This title is not available in the kids profile.")
            return
        }
        guard !playInFlight, playback == nil,
              stream.isPlayable || stream.isDebridResolvable
        else { return }
        playInFlight = true
        playGeneration += 1
        let generation = playGeneration
        let profileID = store.activeProfileID
        let info = StreamParser.parse(stream)
        // Snapshot everything episode-specific NOW. The async
        // path below (Debrid resolve, Trakt pull) used to read
        // activeVideoID/subtitles/effectiveSubtitle AFTER the
        // awaits, so switching episode mid-resolve played the
        // stream as the wrong episode with the wrong subtitle
        // file and resume position.
        // Re-read the subtitle choice from memory first:
        // the player/picker may have changed it since the
        // last restore, and a stale selection must never
        // be snapshotted into playback.
        restoreSubtitleChoice(force: true)
        let videoID = activeVideoID
        let episode = activeVideo
        // Build 62: snapshot the subtitle request identity
        // beside the list, BEFORE any await. These used to
        // be read after Debrid/Trakt awaits, so an episode
        // switch mid-resolve handed the player the new
        // episode's request ID/memory key with the old
        // episode's list (English re-query asked for the
        // wrong episode; picks wrote the wrong key).
        var subtitleRequestIDSnapshot =
            subtitleAnsweringID ?? streamRequestID
        let subtitleRequestTypeSnapshot =
            canonicalStreamType
        let subtitleMemoryKeySnapshot = subtitleMemoryKey
        let rememberedSubtitleURL = selectedSubtitleURL
        let rememberedSubtitleLanguage =
            selectedSubtitleLanguage
        // Build 62: explicit embedded/off choice is
        // snapshotted with the rest of the subtitle state
        // (before any await) and handed to the player, so
        // it cannot auto-pick an add-on file over it.
        // Only embedded/off travel: file/automatic/nil
        // keep the player's normal file handling, and the
        // embedded label only means anything for embedded.
        let subtitleMemorySnapshot = subtitleMemory
        let rememberedSubtitleMode =
            subtitleMemorySnapshot?.subtitleMode
        let preferredSubtitleModeSnapshot: String? =
            (rememberedSubtitleMode == "embedded"
                || rememberedSubtitleMode == "off")
            ? rememberedSubtitleMode : nil
        let preferredEmbeddedLabelSnapshot: String? =
            preferredSubtitleModeSnapshot == "embedded"
            ? subtitleMemorySnapshot?
                .subtitleEmbeddedLabel
            : nil
        let subtitleList = subtitles
        var preferredSubtitle = chosenSubtitle
        // Remembered file not (yet) in the fetched list:
        // still hand its URL to the player instead of
        // silently dropping the manual choice.
        if preferredSubtitle == nil,
           let rememberedSubtitleURL {
            preferredSubtitle = AddonSubtitle(
                url: rememberedSubtitleURL,
                lang: rememberedSubtitleLanguage ?? "")
        }
        // Only an actually-chosen/remembered language is
        // written back; folding in the Settings default here
        // froze it into server memory, so later Settings
        // changes were ignored for this title forever.
        let subtitleLanguage = preferredSubtitle?.lang
            .isEmpty == false
            ? preferredSubtitle?.lang : nil
        let title = meta.name
        let subtitleLine: String = {
            var parts: [String] = []
            if let episode, let season = episode.season,
               let number = episode.episodeNumber {
                parts.append("S\(season)E\(number)")
            }
            if let year = meta.displayYear, !year.isEmpty {
                parts.append(year)
            }
            if let runtimeMinutes = parsedRuntimeMinutes {
                parts.append("\(runtimeMinutes) min")
            }
            return parts.joined(separator: " • ")
        }()
        let poster = meta.poster
        // Loading-screen / pause-overlay artwork (items 4+5),
        // snapshotted with the rest of the episode state.
        let logo = meta.logo
        let backdrop = meta.background
        let genres = meta.genres ?? []
        let hasNext = nextVideo != nil
        let hasPrevious = previousVideo != nil
        // Server memory is written only AFTER the stream
        // actually starts (below): remembering before Debrid
        // resolution / Infuse handoff poisoned the memory with
        // servers that never played.
        @MainActor func rememberAfterSuccess() {
            // Key memory by add-on IDENTITY (manifest URL),
            // not display name: two same-named add-on configs
            // shared one memory and restored each other's
            // server. Legacy name-keyed memories still match
            // in computeBestStream.
            if let group = stream.behaviorHints?.bingeGroup,
               !group.isEmpty {
                store.lastBingeGroups[preview.id] = group
            } else {
                store.lastBingeGroups[preview.id] = nil
            }
            guard let identity = addonID ?? addonName
            else { return }
            store.rememberServer(
                metaID: preview.id, addonName: identity,
                info: info, subtitleLanguage: subtitleLanguage,
                stream: stream,
                seasonEpisode: episode.flatMap { ep in
                    ep.season.flatMap { season in
                        ep.episodeNumber.map {
                            "\(season):\($0)"
                        }
                    }
                },
                alternateMetaID: preview.resolvedIMDbID)
        }
        // Wait (bounded ~3 s) for the in-flight subtitle
        // fetch only when play would otherwise start with
        // an empty list or without the remembered file in
        // it; a finished fetch never delays play.
        let subtitleWaitNeeded = !subtitleLoadFinished
            && (subtitleList.isEmpty
                || (rememberedSubtitleURL != nil
                    && chosenSubtitle == nil))
        playTask?.cancel()
        playTask = Task { @MainActor in
            @MainActor func stillCurrent() -> Bool {
                // Hoisted out of the && autoclosure, which is
                // nonisolated and cannot touch the @MainActor
                // store (compile error in Swift 6 mode).
                let generationCurrent =
                    generation == playGeneration
                let profileCurrent =
                    profileID == store.activeProfileID
                return generationCurrent && profileCurrent
                    && !Task.isCancelled
            }
            var taskSubtitleList = subtitleList
            var taskPreferredSubtitle = preferredSubtitle
            if subtitleWaitNeeded {
                for _ in 0..<30
                where !subtitleLoadFinished
                    && stillCurrent()
                    && videoID == activeVideoID {
                    try? await Task.sleep(
                        for: .milliseconds(100))
                }
                // Adopt the arrived list only for the same
                // episode/profile; otherwise the guards
                // below abort this play attempt anyway.
                if stillCurrent(),
                   videoID == activeVideoID,
                   !subtitles.isEmpty {
                    taskSubtitleList = subtitles
                    if let chosen = chosenSubtitle {
                        taskPreferredSubtitle = chosen
                    }
                    // The fetch that just landed may have
                    // found Arabic under a later candidate
                    // ID than the pre-wait snapshot knew:
                    // hand the player THAT answering ID.
                    if let subtitleAnsweringID {
                        subtitleRequestIDSnapshot =
                            subtitleAnsweringID
                    }
                }
            }
            // Build 62: a remembered file synthesized above
            // (absent from the fetched list, or dropped when
            // the arrived list replaced the snapshot) must
            // also be IN the list handed over: the player
            // displays/picks from that list, so a preferred
            // URL pointing outside it could never show.
            // URL+language identity, as in chosenSubtitle;
            // an empty remembered language matches any
            // language offered for that URL.
            if let taskPreferredSubtitle,
               !taskSubtitleList.contains(where: {
                   $0.url == taskPreferredSubtitle.url
                       && (taskPreferredSubtitle.lang.isEmpty
                           || $0.lang.lowercased()
                               == taskPreferredSubtitle.lang
                                   .lowercased())
               }) {
                taskSubtitleList.append(taskPreferredSubtitle)
            }
            guard let ready = await debridResolved(
                stream, contextID: videoID) else {
                if stillCurrent() { playInFlight = false }
                return
            }
            // Episode/profile changed mid-resolve: do not
            // present the old episode under the new selection.
            guard stillCurrent(), videoID == activeVideoID
            else {
                if generation == playGeneration {
                    playInFlight = false
                }
                return
            }
            // Every play path funnels through here (Play,
            // «إعداداتي», episode press, stream row,
            // comparison), so this is the one routing decision:
            // the external-Infuse preference, plus — only when
            // the user turned it on — Dolby Vision Profile
            // 7/FEL streams, which Infuse presents natively.
            let routeToInfuse =
                store.settings.playerPreference == .externalInfuse
                || (store.settings.routeProfile7ToInfuse
                    && info.dvProfileLabel == "Profile 7 FEL")
            if routeToInfuse {
                let opened = await playInInfuse(
                    ready, videoID: videoID, episode: episode,
                    subtitleList: taskSubtitleList,
                    preferredSubtitle: taskPreferredSubtitle)
                if opened, stillCurrent() {
                    if sourceChangedNotice {
                        actionNote = store.tr(
                            "تم تغيير المصدر",
                            "Source changed")
                    }
                    rememberAfterSuccess()
                    closeSourcesPanelForPlayback()
                }
                // Infuse is external: release the guard either
                // way so returning to Wamda can play again.
                if generation == playGeneration {
                    playInFlight = false
                }
            } else {
                // A full Trakt sync took seconds before every
                // internal playback: give it 0.7 s, then start
                // while it finishes in the background.
                let sync = SyncFlag()
                Task { @MainActor in
                    await store.trakt.pullSync(force: true)
                    sync.done = true
                }
                for _ in 0..<7 where !sync.done {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard stillCurrent(),
                      videoID == activeVideoID else {
                    if generation == playGeneration {
                        playInFlight = false
                    }
                    return
                }
                // Build 44, item 3: resume by stored
                // absolute seconds (clamped to the stored
                // file duration); fraction x meta runtime
                // is only the legacy/Trakt fallback inside
                // AppStore.resumeSeconds. Read AFTER the
                // Trakt pull above so a newer Trakt
                // position still wins, and the pull itself
                // can no longer overwrite a newer local
                // write (AppStore.applyTraktPull).
                let resume = resumeOverride ?? (episode.map {
                    episodeResumeSeconds($0)
                } ?? movieResumeSeconds())
                closeSourcesPanelForPlayback()
                playback = PlaybackRequest(
                    stream: ready,
                    title: title,
                    subtitleLine: subtitleLine,
                    type: preview.type,
                    videoID: videoID,
                    metaID: preview.id,
                    poster: poster,
                    logo: logo, backdrop: backdrop,
                    resumeSeconds: resume,
                    subtitles: taskSubtitleList,
                    genres: genres,
                    hasNextEpisode: hasNext,
                    hasPreviousEpisode: hasPrevious,
                    // Never a remembered URL from another
                    // episode: only this episode's chosen file.
                    preferredSubtitleURL: taskPreferredSubtitle?.url,
                    subtitleMemoryKey: subtitleMemoryKeySnapshot,
                    preferredSubtitleTrackName:
                        taskPreferredSubtitle?.trackName,
                    // Build 45: the work's original
                    // language, for «صوت العمل الأصلي»
                    // auto-selection in the player.
                    originalLanguageCode:
                        originalLanguageCode,
                    sourceChangedNotice:
                        sourceChangedNotice,
                    // Build 62: the canonical ID/type
                    // this subtitle list was fetched
                    // with, for the player's English-
                    // reference re-query.
                    subtitleRequestID: subtitleRequestIDSnapshot,
                    subtitleRequestType:
                        subtitleRequestTypeSnapshot,
                    preferredSubtitleMode:
                        preferredSubtitleModeSnapshot,
                    preferredEmbeddedLabel:
                        preferredEmbeddedLabelSnapshot)
                currentRankedID = rankedID
                rememberAfterSuccess()
            }
        }
    }

    /// Stream card, laid out exactly like Rakan's reference
    /// photo: coloured badges top-left (resolution, source,
    /// audio, channels), the ⚡/⌛ + «سيرفر 4K» line under
    /// them, Arabic-labelled detail lines right-aligned
    /// (الدقة/الجودة/الترميز، الصورة، الصوت/القنوات، الحجم،
    /// لغة الحوار/الترجمة المدمجة، المنصة — technical values
    /// always English: 4K, REMUX,
    /// HEVC, Dolby Vision, DTS-HD MA, GB), and a bottom row
    /// with the add-on name left and ▶ right. Lines the
    /// add-on didn't state are omitted, as on the photo's
    /// second card. The focused card is the brighter
    /// blue-grey; the rest sit darker. Per-stream Infuse
    /// moved to a long-press context menu so the card can
    /// run full width like the photo.
    private func streamRow(_ ranked: RankedStream) -> some View {
        let stream = ranked.stream
        let info = ranked.info
        let lines = streamDetailLines(info)
        return Button {
            playStream(stream, addonName: ranked.addonName, addonID: ranked.addonID, rankedID: ranked.id)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                streamCardBadges(info)
                Text(streamServerLine(ranked))
                    .font(.readex(size: 30, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if lines.count <= 1 {
                    // Nothing parsed beyond the always-shown
                    // language line: fall back to what the
                    // add-on sent so the row is never blank,
                    // with that line under it.
                    Text(stream.displayName)
                        .font(.readex(size: 27))
                        .foregroundColor(.white.opacity(0.92))
                        .multilineTextAlignment(.trailing)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity,
                               alignment: .trailing)
                    if let description = stream.description,
                       !description.isEmpty {
                        Text(description)
                            .font(.readex(size: 25))
                            .foregroundColor(.white.opacity(0.85))
                            .multilineTextAlignment(.trailing)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity,
                                   alignment: .trailing)
                    }
                    if let languageLine = lines.first {
                        Text(languageLine)
                            .font(.readex(size: 27,
                                          weight: .medium))
                            .foregroundColor(
                                .white.opacity(0.95))
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity,
                                   alignment: .trailing)
                    }
                } else {
                    VStack(alignment: .trailing, spacing: 6) {
                        ForEach(Array(lines.enumerated()),
                                id: \.offset) { _, line in
                            Text(line)
                                .font(.readex(size: 27, weight: .medium))
                                .foregroundColor(
                                    .white.opacity(0.95))
                                .multilineTextAlignment(.trailing)
                                .lineLimit(2)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    .frame(maxWidth: .infinity,
                           alignment: .trailing)
                }
                if let note = streamCardNote(stream) {
                    Text(note)
                        .font(.readex(size: 24))
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity,
                               alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Image(systemName: "triangle")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(Color(
                            red: 0.45, green: 0.80, blue: 1.0))
                        .frame(width: 44, height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.black.opacity(0.45)))
                    Text(ranked.addonName)
                        .font(.readex(size: 27, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer()
                    Image(systemName: stream.isPlayable
                          || stream.isDebridResolvable
                          ? "play.fill" : "play.slash")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.white)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Bright only under REAL focus: keying this off
            // the FocusState value left a stale bright card
            // beside the actually-focused element (dual
            // cursor) when focus moved to a non-stream row.
            .modifier(StreamCardBackground())
            // Card geometry is fixed by the photo (badges and
            // add-on left, details and ▶ right) in both UI
            // languages; Arabic text still renders RTL inside.
            .environment(\.layoutDirection, .leftToRight)
        }
        .buttonStyle(SnowyGlassFocusButtonStyle(cornerRadius: 28,
                                                scale: 1.015))
        .focused($focusedStreamID, equals: ranked.id)
        // Debrid rows stay focusable even without a provider so a
        // tap explains how to enable it instead of dead-ending.
        .disabled(!stream.isPlayable && !stream.isDebridResolvable)
        .contextMenu {
            // Per-stream external player, long-press (the old
            // side button broke the full-width card).
            Button {
                guard !playInFlight, playback == nil else {
                    return
                }
                playInFlight = true
                playGeneration += 1
                let generation = playGeneration
                let profileID = store.activeProfileID
                let episodeID = activeVideoID
                let addonID = ranked.addonID
                let info = ranked.info
                let subtitleLanguage = chosenSubtitle?.lang
                    ?? store.serverMemory(metaID: preview.id)?
                        .subtitleLanguage
                playTask?.cancel()
                playTask = Task { @MainActor in
                    defer {
                        if generation == playGeneration {
                            playInFlight = false
                        }
                    }
                    guard let ready = await debridResolved(
                        stream, contextID: episodeID),
                          generation == playGeneration,
                          profileID == store.activeProfileID,
                          episodeID == activeVideoID
                    else { return }
                    if await playInInfuse(ready),
                       generation == playGeneration,
                       profileID == store.activeProfileID {
                        store.rememberServer(
                            metaID: preview.id,
                            addonName: addonID, info: info,
                            subtitleLanguage: subtitleLanguage)
                    }
                }
            } label: {
                Label(store.tr("تشغيل في Infuse", "Play in Infuse"),
                      systemImage: "arrow.up.forward.app.fill")
            }
            .disabled(!stream.isPlayable
                      && !stream.isDebridResolvable)
        }
        .accessibilityLabel(
            "\(stream.displayName) — \(ranked.addonName)")
    }

    /// «⚡ + سيرفر 4K» / «⌛ + سيرفر 4K»: ⚡ when the link is
    /// ready now (direct or stated cached), ⌛ when it still
    /// has to be fetched (torrent/Debrid or stated uncached).
    private func streamServerLine(_ ranked: RankedStream) -> String {
        let stream = ranked.stream
        let ready = (stream.isPlayable || ranked.info.isCachedHint)
            && !ranked.info.isUncachedHint
        let icon = ready ? "⚡" : "⌛"
        let quality = ranked.info.qualityLabel
        return store.tr(
            quality.isEmpty ? "\(icon) + سيرفر"
                            : "\(icon) + سيرفر \(quality)",
            quality.isEmpty ? "\(icon) + Server"
                            : "\(icon) + Server \(quality)")
    }

    /// Detail lines in the photo's exact order, Arabic labels
    /// with English technical values; unstated lines omitted,
    /// except the dialogue/subtitle line under «الحجم», which
    /// always shows («غير معروف» when unstated).
    private func streamDetailLines(_ info: StreamInfo) -> [String] {
        // Isolate English values so bidi ordering inside the
        // Arabic line can't scramble "71.2 GB" / "Movies Anywhere".
        func en(_ value: String) -> String {
            "\u{2066}\(value)\u{2069}"
        }
        var lines: [String] = []
        var first: [String] = []
        if !info.qualityLabel.isEmpty {
            first.append(store.tr("الدقة: \(en(info.qualityLabel))",
                                  "Resolution: \(info.qualityLabel)"))
        }
        if !info.sourceLabel.isEmpty {
            first.append(store.tr("الجودة: \(en(info.sourceLabel))",
                                  "Quality: \(info.sourceLabel)"))
        }
        if !info.codecLabel.isEmpty {
            first.append(store.tr("الترميز: \(en(info.codecLabel))",
                                  "Codec: \(info.codecLabel)"))
        }
        if !first.isEmpty {
            lines.append("📦 " + first.joined(separator: " | "))
        }
        if info.hdr != .unknown {
            lines.append("🎞️ " + store.tr(
                "الصورة: \(en(info.hdr.label))",
                "Picture: \(info.hdr.label)"))
        }
        if !info.audioLabels.isEmpty || !info.audioChannels.isEmpty {
            var audio: [String] = []
            if !info.audioLabels.isEmpty {
                let formats = info.audioLabels.joined(separator: ", ")
                audio.append(store.tr("الصوت: \(en(formats))",
                                      "Audio: \(formats)"))
            }
            if !info.audioChannels.isEmpty {
                audio.append(store.tr(
                    "القنوات: \(en(info.audioChannels))",
                    "Channels: \(info.audioChannels)"))
            }
            lines.append("🔊 " + audio.joined(separator: " | "))
        }
        // Season pack (build 45): a small 🎁 beside the
        // size on the SAME line, replacing 💾 — icon
        // only, never the words «حزمة موسم». A pack with
        // no stated size gets the 🎁 on its own line in
        // the size line's place, so the mark never
        // disappears just because the add-on omitted
        // the size.
        let isPack = info.isSeasonPack(
            episodeRuntimeMinutes: episodeRuntimeMinutes)
        if let sizeGB = info.sizeGB {
            let size = String(format: "%.1f GB", sizeGB)
            lines.append((isPack ? "🎁 " : "💾 ")
                + store.tr("الحجم: \(en(size))",
                           "Size: \(size)"))
        } else if isPack {
            lines.append("🎁")
        }
        // Dialogue language + embedded subtitles, always
        // shown under «الحجم»: «غير معروف» when the add-on
        // stated neither, never a guess.
        lines.append(streamLanguageLine(info))
        if !info.platformLabel.isEmpty {
            lines.append("🧩 " + store.tr(
                "المنصة: \(en(info.platformLabel))",
                "Platform: \(info.platformLabel)"))
        }
        return lines
    }

    /// «لغة الحوار: الإنجليزية | الترجمة المدمجة: العربية» —
    /// same line style as الدقة/الصوت/الحجم. Values come
    /// only from what the add-on stated in the stream
    /// name/title/description (StreamParser.parseLanguages);
    /// unstated dialogue or subtitles read «غير معروف»,
    /// a stated subtitle track with no stated language
    /// reads «موجودة (اللغة غير معروفة)», and an explicit
    /// "no subs" reads «لا توجد». Title-level external
    /// subtitle files are not claimed here: they are not
    /// per-stream and not embedded.
    private func streamLanguageLine(_ info: StreamInfo) -> String {
        let arabic = store.settings.language == .arabic
        func names(_ codes: [String], limit: Int) -> String {
            var result = codes.prefix(limit)
                .map { StreamLanguage.name(code: $0,
                                           arabic: arabic) }
                .joined(separator: arabic ? "، " : ", ")
            if codes.count > limit {
                result += " +\(codes.count - limit)"
            }
            return result
        }
        let dialogue: String
        if !info.audioLanguageCodes.isEmpty {
            var value = names(info.audioLanguageCodes, limit: 3)
            // «الأصلية» tag only when actually stated
            // (explicit original claim) or the stated
            // dialogue matches the work's known original
            // language — never inferred from absence.
            let statedMatchesOriginal =
                originalLanguageCode != nil
                && info.audioLanguageCodes.contains {
                    StreamLanguage.normalize($0)
                        == originalLanguageCode
                }
            if !info.isDubbed,
               statedMatchesOriginal
                || info.hasOriginalLanguageHint {
                value += store.tr(" (الأصلية)", " (Original)")
            }
            if info.isDubbed {
                value += store.tr(" (مدبلج)", " (Dubbed)")
            }
            if info.isMultiAudio {
                value += store.tr(" (متعددة)", " (Multiple)")
            } else if info.isDualAudio {
                value += store.tr(" (مزدوجة)", " (Dual)")
            }
            dialogue = value
        } else if info.isMultiAudio {
            dialogue = store.tr("متعددة", "Multiple")
        } else if info.isDualAudio {
            dialogue = store.tr("مزدوجة", "Dual")
        } else if info.isDubbed {
            dialogue = store.tr("مدبلج — اللغة غير معروفة",
                                "Dubbed — language unknown")
        } else if info.hasOriginalLanguageHint {
            dialogue = store.tr("الأصلية", "Original")
        } else {
            dialogue = store.tr("غير معروف", "Unknown")
        }
        let subtitles: String
        if !info.subtitleLanguageCodes.isEmpty {
            subtitles = names(info.subtitleLanguageCodes,
                              limit: 4)
        } else if info.isMultiSubtitles {
            subtitles = store.tr("متعددة", "Multiple")
        } else if info.hasSubtitleHint {
            subtitles = store.tr("موجودة (اللغة غير معروفة)",
                                 "Available (language unknown)")
        } else if info.subtitlesExplicitlyNone {
            subtitles = store.tr("لا توجد", "None")
        } else {
            subtitles = store.tr("غير معروف", "Unknown")
        }
        return "🗣️ " + store.tr(
            "لغة الحوار: \(dialogue) | الترجمة المدمجة: \(subtitles)",
            "Dialogue: \(dialogue) | Embedded Subtitles: \(subtitles)")
    }

    /// Only the states the photo can't express: a torrent with
    /// no Debrid provider, or a link that can't play at all.
    private func streamCardNote(_ stream: AddonStream) -> String? {
        if stream.isDebridResolvable,
           store.settings.debridProvider == .none {
            return store.tr(
                "رابط تورنت — فعّل Debrid من الإعدادات ← الحسابات عشان يشتغل",
                "Torrent stream — enable Debrid in Settings → Accounts to play it")
        }
        if !stream.isPlayable && !stream.isDebridResolvable {
            return store.tr(
                "رابط غير مباشر — غير قابل للتشغيل في Wamda",
                "No direct URL — not playable in Wamda")
        }
        return nil
    }

    /// Top-left pill badges in the photo's order and colours:
    /// resolution (red 4K), source (green REMUX), audio
    /// (cyan DTS-HD MA / blue Atmos), channels (dark 5.1).
    /// No HDR/codec/size badges — the photo keeps those in
    /// the detail lines only.
    private func streamCardBadges(_ info: StreamInfo) -> some View {
        HStack(spacing: 10) {
            if !info.qualityLabel.isEmpty {
                streamCardBadge(
                    info.qualityLabel,
                    fill: info.qualityRank == 4
                        ? Color(red: 0.85, green: 0.16, blue: 0.22)
                        : Color(red: 0.45, green: 0.30, blue: 0.75))
            }
            if !info.sourceLabel.isEmpty {
                streamCardBadge(
                    info.sourceLabel,
                    fill: info.sourceLabel == "REMUX"
                        ? Color(red: 0.13, green: 0.72, blue: 0.38)
                        : Color(red: 0.20, green: 0.45, blue: 0.50))
            }
            if !info.audioBadgeLabel.isEmpty {
                streamCardBadge(
                    info.audioBadgeLabel,
                    fill: info.audioBadgeLabel.hasPrefix("DTS")
                        ? Color(red: 0.10, green: 0.62, blue: 0.78)
                        : Color(red: 0.16, green: 0.36, blue: 0.92))
            }
            if !info.audioChannels.isEmpty {
                streamCardBadge(
                    info.audioChannels,
                    fill: Color(red: 0.10, green: 0.13, blue: 0.24),
                    bordered: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func streamCardBadge(_ title: String, fill: Color,
                                 bordered: Bool = false)
        -> some View {
        Text(title)
            .font(.readex(size: 23, weight: .bold))
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Capsule().fill(fill))
            .overlay(
                Capsule().stroke(
                    bordered ? Color.white.opacity(0.55)
                             : Color.clear,
                    lineWidth: 1.5))
    }

    /// Sends one stream to Infuse via its x-callback-url API. First
    /// pulls the latest Trakt playback (so a position saved by Infuse
    /// itself, or another device, wins), then derives the resume
    /// position from stored progress × runtime when both are known.
    /// Filename comes from the stream title; the first subtitle
    /// matching the preferred language (else the first) is passed.
    /// Proxy headers cannot be passed — warned about when present.
    /// On return (wamda://success) AppStore pulls Trakt again so
    /// Wamda reflects what Infuse scrobbled.
    /// Returns true only when Infuse actually opened, so
    /// callers can defer server memory until success.
    @MainActor
    @discardableResult
    private func playInInfuse(
        _ stream: AddonStream,
        videoID: String? = nil,
        episode: MetaVideo? = nil,
        subtitleList: [AddonSubtitle]? = nil,
        preferredSubtitle: AddonSubtitle? = nil
    ) async -> Bool {
        // Snapshot before any await (see playStream).
        let videoID = videoID ?? activeVideoID
        let episode = episode ?? activeVideo
        let subtitleList = subtitleList ?? subtitles
        let preferredSubtitle = preferredSubtitle
            ?? effectiveSubtitle
        guard stream.isPlayable, let streamURL = stream.url
        else { return false }
        guard ExternalPlayerService.isInfuseAvailable else {
            externalPlayerMessage = store.tr(
                "Infuse غير مثبّت على هذا الجهاز. ثبّته من App Store (إصدار 8.4.7 أو أحدث) أو شغّل الرابط بمشغّل Wamda الداخلي.",
                "Infuse is not installed on this device. Install it from the App Store (8.4.7 or later), or play this stream with Wamda's built-in player.")
            return false
        }

        await store.trakt.pullSync(force: true)

        // Most-recent progress under any identity alias;
        // a finished title (>=95%) restarts instead of
        // resuming at the credits in Infuse. Stored
        // absolute seconds first (build 44, item 3),
        // fraction x runtime only as legacy/Trakt
        // fallback — and no longer gated on the meta
        // runtime existing at all.
        let resume = episode.map {
            episodeResumeSeconds($0)
        } ?? movieResumeSeconds()
        let positionSeconds: Int? = resume > 0
            ? Int(resume) : nil

        let filename = [stream.title, stream.name]
            .compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            ?? meta.name

        let preferred = store.serverMemory(metaID: preview.id)?
            .subtitleLanguage
            ?? store.settings.preferredSubtitleLanguage
        let subtitle = preferredSubtitle ?? subtitleList.first {
            Self.subtitleLanguageMatches($0.lang, preferred)
        } ?? subtitleList.first

        let opened = await ExternalPlayerService.openInInfuse(
            streamURL: streamURL,
            positionSeconds: positionSeconds,
            filename: filename,
            subtitleURL: subtitle?.url)

        if !opened {
            externalPlayerMessage = store.tr(
                "ما قدرنا نفتح Infuse. تأكد إنه مثبّت ومحدّث، أو جرّب مشغّل Wamda الداخلي.",
                "Could not open Infuse. Make sure it is installed and up to date, or try Wamda's built-in player.")
            return false
        } else if !stream.requestHeaders.isEmpty {
            externalPlayerMessage = store.tr(
                "تنبيه: هذا الرابط يحتاج هيدرز خاصة ما تنتقل لـ Infuse، فممكن يفشل هناك. مشغّل Wamda الداخلي يدعمها.",
                "Note: this stream needs custom headers that cannot be passed to Infuse, so it may fail there. Wamda's built-in player supports them.")
        } else {
            externalPlayerMessage = nil
        }
        return true
    }

    /// Runtime in minutes parsed from meta text like "142 min" / "2h 22m".
    private var parsedRuntimeMinutes: Int? {
        guard let runtime = meta.runtime?.lowercased() else { return nil }
        let numbers = runtime
            .components(separatedBy: CharacterSet.decimalDigits.inverted)
            .compactMap { Int($0) }
        guard !numbers.isEmpty else { return nil }
        if runtime.contains("h"), numbers.count >= 2 {
            return numbers[0] * 60 + numbers[1]
        }
        if runtime.contains("h") {
            return numbers[0] * 60
        }
        return numbers[0]
    }

    // MARK: Loading

    /// First occurrence wins; duplicate ids from add-ons
    /// (videos/cast/similar/subtitles) broke ForEach identity
    /// and focus.
    private static func deduped<T, K: Hashable>(
        _ items: [T], by key: (T) -> K) -> [T] {
        var seen = Set<K>()
        return items.filter { seen.insert(key($0)).inserted }
    }

    @MainActor
    private func loadDetail() async {
        // No reload on return (round 10 perf): .task
        // re-runs when the page reappears (player cover
        // dismissed, pushed page popped). Within 10 min
        // for the same profile + retry token, with detail
        // and extras already on screen, keep them. A
        // retry press bumps the token and always refetches;
        // the add-on response cache bounds staleness for
        // the refetch itself.
        if detail != nil, castLoaded, similarLoaded,
           detailLoadedToken == detailRetryToken,
           detailLoadedProfileID == store.activeProfileID,
           let loadedAt = detailLoadedAt,
           Date().timeIntervalSince(loadedAt) < 600 {
            return
        }
        detailGeneration += 1
        let generation = detailGeneration
        let profileID = store.activeProfileID
        @MainActor func stillCurrent() -> Bool {
            generation == detailGeneration
                && profileID == store.activeProfileID
                && !Task.isCancelled
        }
        let client = store.addonClient
        // Arabic-preferring merged meta from ALL metadata
        // add-ons, delivered progressively: the page renders
        // the first good answer while slower add-ons merge in,
        // instead of blocking on the slowest one.
        let loaded = await client.bestMeta(
            addons: store.enabledAddons, type: preview.type,
            id: preview.id, preview: preview,
            onPartial: { partial in
                guard stillCurrent() else { return }
                var partial = partial
                partial.videos = Self.deduped(
                    AddonClient.sortedVideos(partial.videos)
                        ?? [], by: \.id)
                detail = preservingArabicSynopses(
                    from: detail, into: partial)
                if defaultVideoID == nil {
                    refreshDefaultEpisode()
                }
            })
        var resolved = loaded
        if resolved == nil, let imdb = preview.resolvedIMDbID {
            resolved = await client.cinemetaMeta(
                type: canonicalStreamType, id: imdb)
        }
        guard stillCurrent() else { return }
        guard var loaded = resolved else {
            // Failure is visible and retryable, not a silent
            // preview-only page.
            detailFailed = detail == nil
            castLoaded = true
            similarLoaded = true
            return
        }
        detailFailed = false
        detailLoadedAt = Date()
        detailLoadedToken = detailRetryToken
        detailLoadedProfileID = profileID
        loaded.videos = Self.deduped(
            AddonClient.sortedVideos(loaded.videos) ?? [],
            by: \.id)
        detail = preservingArabicSynopses(
            from: detail, into: loaded)
        // Episode identity is known now: restore that
        // episode's subtitle-file choice (onAppear ran before
        // the episode list existed).
        refreshDefaultEpisode()
        if subtitleChoiceLoaded { restoreSubtitleChoice() }
        // Ratings, cast and similar in parallel — ratings used
        // to be awaited before cast/similar even started.
        extrasTasks.forEach { $0.cancel() }
        extrasTasks = [
            Task { @MainActor in
                let fetched = await RatingsService.ratings(
                    for: loaded, store: store)
                guard stillCurrent() else { return }
                ratings = fetched
            },
            Task { @MainActor in
                let fetched = await DiscoveryService.cast(
                    for: loaded)
                guard stillCurrent() else { return }
                castMembers = Self.deduped(fetched, by: \.id)
                castLoaded = true
            },
            Task { @MainActor in
                let fetched = await DiscoveryService.similar(
                    for: loaded, store: store)
                guard stillCurrent() else { return }
                // Never recommend the title itself.
                similarTitles = Self.deduped(
                    fetched.filter { $0.id != preview.id },
                    by: \.id)
                similarLoaded = true
            },
        ]
    }

    @MainActor
    private func loadStreams() async {
        // Capture the requested ID up front. Every result is
        // discarded if the selection has moved on since —
        // `.task(id:)` cancellation alone is not enough because
        // the client's per-add-on error handling can still
        // return (partial/stale) groups, which used to
        // overwrite the new episode's streams.
        streamsGeneration += 1
        let generation = streamsGeneration
        let profileID = store.activeProfileID
        @MainActor func stillCurrent(_ requestedID: String) -> Bool {
            generation == streamsGeneration
                && profileID == store.activeProfileID
                && streamRequestID == requestedID
                && !Task.isCancelled
        }
        // No reload on return within 3 min (stream-source
        // cache TTL): same request key, groups already on
        // screen, no pending play/focus intent to honour.
        // A retry press changes the key and refetches; a
        // failed/empty load always refetches.
        if let requestedID = streamRequestID,
           !pendingAutoPlayNext, !pendingStreamFocus,
           !streamGroups.isEmpty, !streamsFailed,
           streamsLoadedKey
               == "\(canonicalStreamType)|\(requestedID)"
                   + "|\(streamsRetryToken)|\(profileID)",
           let loadedAt = streamsLoadedAt,
           Date().timeIntervalSince(loadedAt) < 180 {
            isLoadingStreams = false
            // Do NOT mark the subtitle load finished here:
            // its fetch may still be in flight (this cache
            // hit only proves the STREAMS are fresh), and
            // claiming finished let play start with the
            // empty/stale list instead of waiting for it.
            // The fetch itself sets the flag when it lands;
            // onDisappear already set it if it cancelled it.
            return
        }
        guard let requestedID = streamRequestID else {
            streamDiagnostics =
                "no-episode-id type=\(canonicalStreamType) candidates=[\(candidateStreamIDs.joined(separator: ","))]"
            // Series with no episode selected/known yet: issue
            // no series-level request (see streamRequestID).
            streamGroups = []
            streamAddonOutcomes = []
            cachedRanked = []
            cachedDisplayed = []
            cachedBest = nil
            cachedMySettings = nil
            subtitles = []
            subtitleAnsweringID = nil
            subtitleLoadFinished = true
            isLoadingStreams = false
            return
        }
        guard !store.enabledAddons.isEmpty else {
            streamDiagnostics =
                "no-enabled-addons type=\(canonicalStreamType) id=\(requestedID) candidates=[\(candidateStreamIDs.joined(separator: ","))]"
            pendingAutoPlayNext = false
            pendingStreamFocus = false
            streamGroups = []
            streamAddonOutcomes = []
            cachedRanked = []
            cachedDisplayed = []
            cachedBest = nil
            cachedMySettings = nil
            subtitles = []
            subtitleAnsweringID = nil
            subtitleLoadFinished = true
            isLoadingStreams = false
            return
        }
        isLoadingStreams = true
        streamsFailed = false
        streamDiagnostics = ""
        streamAddonOutcomes = []
        CrashBreadcrumb.mark(
            "streams:start id=\(requestedID) type=\(canonicalStreamType) candidates=[\(candidateStreamIDs.joined(separator: ","))] addons=\(store.enabledAddons.count)")
        // Previous episode's streams/subtitles must not stay
        // playable while this episode loads.
        streamGroups = []
        cachedRanked = []
        cachedDisplayed = []
        cachedBest = nil
        cachedMySettings = nil
        rankedSignature = 0
        subtitles = []
        arabicSubtitles = nil
        let client = store.addonClient
        // Subtitles load in the background: they used to be
        // awaited after streams (plus an Arabic-availability
        // re-query of every subtitle add-on), keeping
        // isLoadingStreams true and Play blocked long after
        // the streams themselves had arrived.
        subtitleTask?.cancel()
        subtitleLoadFinished = false
        subtitleAnsweringID = nil
        // Snapshot candidates/type/add-ons now: the task
        // must not read a later episode's identity.
        let subtitleCandidates = subtitleCandidateIDs
        let subtitleType = canonicalStreamType
        let subtitleAddons = store.enabledAddons
        subtitleTask = Task { @MainActor in
            // Try candidate IDs (tt vs tmdb vs raw episode
            // form, S:E suffix applied), MERGING answers
            // until one supplies Arabic or the candidates
            // run out. Stopping at the first non-empty
            // answer hid Arabic files only a later ID form
            // returns (the first form often answers with
            // English/other languages only); merging also
            // keeps those earlier files as the sync
            // reference. Remember which ID supplied the
            // Arabic for the player's English re-query,
            // else the first ID that answered at all.
            var fetched: [AddonSubtitle] = []
            var firstAnsweringID: String?
            var arabicAnsweringID: String?
            for candidateID in subtitleCandidates {
                if Task.isCancelled { break }
                let answer = await client.allSubtitles(
                    addons: subtitleAddons,
                    type: subtitleType,
                    videoID: candidateID)
                if Task.isCancelled { break }
                guard !answer.isEmpty else { continue }
                if firstAnsweringID == nil {
                    firstAnsweringID = candidateID
                }
                fetched += answer
                if answer.contains(where: {
                    DiscoveryService.isArabicLanguage($0.lang)
                }) {
                    arabicAnsweringID = candidateID
                    break
                }
            }
            let answeringID = arabicAnsweringID
                ?? firstAnsweringID ?? requestedID
            guard stillCurrent(requestedID) else { return }
            subtitleAnsweringID = answeringID
            // Dedupe by URL+language: the same URL in two
            // languages is two distinct choices.
            subtitles = Self.deduped(fetched) {
                $0.url + "|" + $0.lang.lowercased()
            }
            subtitleLoadFinished = true
            if fetched.contains(where: {
                DiscoveryService.isArabicLanguage($0.lang)
            }) {
                arabicSubtitles = true
            } else {
                // Title-level check (cached) as a background
                // extra; never blocks streams/Play.
                var ids = [preview.id]
                if requestedID != preview.id {
                    ids.append(requestedID)
                }
                let available = await DiscoveryService
                    .arabicSubtitlesAvailable(
                        store: store, type: canonicalStreamType,
                        videoIDs: ids)
                guard stillCurrent(requestedID) else {
                    return
                }
                arabicSubtitles = available ? true : nil
            }
        }
        // Streams arrive progressively per add-on; the list and
        // Play work on the first answers.
        let result = await client.allStreamsResult(
            addons: store.enabledAddons,
            type: canonicalStreamType,
            videoID: requestedID,
            alternateVideoID: alternateStreamRequestID,
            candidateVideoIDs: candidateStreamIDs,
            onPartial: { groups, outcomes in
                guard stillCurrent(requestedID) else { return }
                streamGroups = groups
                streamAddonOutcomes = outcomes
                refreshRankedCache(force: true)
                // Auto-play: give other add-ons 2 s after the
                // first answer, not the slowest one's timeout.
                if pendingAutoPlayNext, !groups.isEmpty,
                   autoPlayGraceGeneration != generation {
                    autoPlayGraceGeneration = generation
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        guard stillCurrent(requestedID),
                              pendingAutoPlayNext,
                              !showSourcesPanel,
                              let pick =
                                nextEpisodeAutoPlayPick(final: false)
                        else { return }
                        pendingAutoPlayNext = false
                        pendingNextEpisodeAutoPlay = false
                        playStream(pick.ranked.stream,
                                   addonName: pick.ranked.addonName,
                                   addonID: pick.ranked.addonID,
                                   rankedID: pick.ranked.id,
                                   sourceChangedNotice:
                                       pick.changed)
                    }
                }
            })
        guard stillCurrent(requestedID) else { return }
        streamGroups = result.groups
        streamAddonOutcomes = result.outcomes
        streamsLoadedAt = Date()
        streamsLoadedKey = "\(canonicalStreamType)"
            + "|\(requestedID)|\(streamsRetryToken)"
            + "|\(profileID)"
        refreshRankedCache(force: true)
        streamsFailed = result.groups.isEmpty
            && result.candidates > 0
            && result.failures >= result.candidates
        streamDiagnostics =
            "type=\(canonicalStreamType) id=\(requestedID) candidates=[\(candidateStreamIDs.joined(separator: ","))] addons=\(result.candidates) failures=\(result.failures) — "
            + result.diagnostics
        CrashBreadcrumb.mark(
            "streams:done id=\(requestedID) groups=\(result.groups.count) total=\(result.groups.reduce(0) { $0 + $1.streams.count }) failures=\(result.failures)/\(result.candidates)")
        isLoadingStreams = false
        refreshDisplayedCache()
        // Consume the pending intents exactly once: a flag left
        // set after this load would steal focus on the next
        // episode's load, long after the press that asked.
        let shouldAutoPlay = pendingAutoPlayNext
        let shouldFocusStreams = pendingStreamFocus
        pendingAutoPlayNext = false
        pendingStreamFocus = false
        if shouldAutoPlay {
            if let pick = nextEpisodeAutoPlayPick() {
                pendingNextEpisodeAutoPlay = false
                playStream(pick.ranked.stream,
                           addonName: pick.ranked.addonName,
                           addonID: pick.ranked.addonID,
                           rankedID: pick.ranked.id,
                           sourceChangedNotice: pick.changed)
            } else if playback == nil {
                // Nothing auto-qualifies (تخطي النهاية / next
                // episode): open the sources panel for manual
                // choice instead of a dead end on the page.
                openSourcesPanel(returnEpisodeID: activeVideoID)
            }
        } else if shouldFocusStreams, showSourcesPanel {
            // Panel may have been closed while loading; its
            // close already cleared the intent, this is the
            // belt-and-braces check.
            focusStreamList(allowPending: false)
        }
    }
}


/// Stream-card fill: one static blue-grey. Build 43:
/// no brighter wash under focus — the focused card is
/// told apart by scale + the poster-style outline from
/// SnowyGlassFocusButtonStyle alone.
private struct StreamCardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 28,
                             style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.33, green: 0.41,
                                   blue: 0.51),
                             Color(red: 0.23, green: 0.31,
                                   blue: 0.41)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)))
    }
}

/// THE single focus indicator for Detail and the player.
/// Build 43: scale stays; NO glass/wash layer behind the
/// focused button, NO coloured shadow, and the border is
/// drawn INSIDE the label bounds (strokeBorder), never
/// half outside. On the detail page (work tint present)
/// the focused outline is the poster-style outline: a
/// white outer line with a thin dark line just inside it,
/// so it stays visible on gold/white/red/black work
/// colours alike. Outside detail (player) it is the
/// unified warm-gold line, also inside the bounds.
/// `drawsFocusOutline == false` is for episode cards,
/// which draw their own work-colour border inside the
/// still plus the white cursor line under it.
struct SnowyGlassFocusButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 18
    var scale: CGFloat = 1.04
    var drawsFocusOutline: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        SnowyBody(configuration: configuration,
                  cornerRadius: cornerRadius, scale: scale,
                  drawsFocusOutline: drawsFocusOutline)
    }

    private struct SnowyBody: View {
        @Environment(\.isFocused) private var isFocused
        /// Dynamic work colour, set ONLY by DetailView
        /// (build 42). Nil everywhere else (player).
        @Environment(\.detailWorkTint) private var workTint
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let scale: CGFloat
        let drawsFocusOutline: Bool

        var body: some View {
            let shape = RoundedRectangle(
                cornerRadius: cornerRadius, style: .continuous)
            let gold = Color(red: 233 / 255, green: 196 / 255,
                             blue: 106 / 255)
            let labelScale: CGFloat = configuration.isPressed
                ? 0.98 : (isFocused ? min(scale, 1.06) : 1)
            configuration.label
                .focusEffectDisabled()
                .overlay {
                    if isFocused && drawsFocusOutline {
                        if workTint != nil {
                            // Poster-style outline, fully
                            // inside the bounds.
                            shape.strokeBorder(
                                Color.white, lineWidth: 3)
                            shape.inset(by: 3)
                                .strokeBorder(
                                    Color.black.opacity(0.60),
                                    lineWidth: 1.5)
                        } else {
                            shape.strokeBorder(
                                gold, lineWidth: 3)
                        }
                    }
                }
                .scaleEffect(labelScale)
                .animation(.easeOut(duration: 0.18),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Pass-through wrapper kept for existing call sites. It used
/// to draw its own accent ring + scale on top of the button
/// style — that was the second, competing focus indicator
/// (item 5). Now it draws nothing; the button style above is
/// the one and only cursor.
struct DetailFocusRing<Content: View>: View {
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    var maxScale: CGFloat = 1.05
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}

/// Circular icon-only action label. Build 43: EVERY
/// work button is the same diameter (96, similar
/// included — the wide pill is gone) and is ALWAYS
/// filled with the full work colour, focused or not;
/// the focused one is told apart by the poster-style
/// outline from the button style, never by a fill
/// change. State (in my list, watched, liked) is told
/// apart by the icon alone (plus vs bookmark.fill,
/// checkmark.circle vs .fill, thumbs outline vs fill).
/// `isPrimary`/`isActive` are kept for call-site
/// compatibility and no longer change the fill.
struct DetailIconLabel: View {
    @Environment(\.detailWorkTint) private var workTint
    @Environment(\.detailWorkOnTint) private var workOnTint
    let symbol: String
    let palette: ThemePalette
    let isPrimary: Bool
    let isActive: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 36, weight: .semibold))
            .foregroundColor(workOnTint ?? Color.black)
            .frame(width: 96, height: 96)
            .background(Circle().fill(workTint ?? Color.white))
    }
}

/// Pill label for secondary Detail buttons (compare/
/// subtitles/speed/retry): build 43, always the full
/// work-colour fill like every work button; focus is
/// the button style's poster-style outline only.
struct DetailPillLabel: View {
    @Environment(\.detailWorkTint) private var workTint
    @Environment(\.detailWorkOnTint) private var workOnTint
    let title: String
    let symbol: String
    let palette: ThemePalette

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.readex(size: 27, weight: .semibold))
            .foregroundColor(workOnTint ?? Color.black)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 28)
            .frame(minWidth: 360, minHeight: 76)
            .background(Capsule().fill(workTint ?? Color.white))
    }
}

/// Season/filter chip (build 43): ALL chips carry the
/// work colour — the open/selected one the full fill,
/// the others a lighter fill of the same colour. No
/// checkmark on any chip; focus is the button style's
/// poster-style outline, never a fill change.
struct SeasonChipLabel: View {
    @Environment(\.detailWorkTint) private var workTint
    @Environment(\.detailWorkOnTint) private var workOnTint
    let title: String
    let isSelected: Bool
    let palette: ThemePalette

    private var foreground: Color {
        isSelected ? (workOnTint ?? Color.black) : Color.white
    }

    private var fill: Color {
        if isSelected { return workTint ?? Color.white }
        return workTint?.opacity(0.40)
            ?? Color.white.opacity(0.40)
    }

    var body: some View {
        Text(title)
            .font(.readex(size: 28, weight: .semibold))
            .foregroundColor(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            // Season/filter chips are never under 56 tall.
            .frame(minHeight: WamdaMetrics.chipMinHeight)
            .background(Capsule().fill(fill))
    }
}

/// Muted inline trailer preview (AVPlayerLayer), looped, no controls.
/// Created only while the camera tile holds focus (after debounce).
struct TrailerPreviewView: UIViewRepresentable {
    let url: URL
    let headers: [String: String]

    func makeUIView(context: Context) -> TrailerPreviewUIView {
        let view = TrailerPreviewUIView()
        view.start(url: url, headers: headers)
        return view
    }

    func updateUIView(_ view: TrailerPreviewUIView,
                      context: Context) {
        // URL/headers changed under a live preview (new
        // trailer answer): restart instead of playing stale.
        view.start(url: url, headers: headers)
    }

    static func dismantleUIView(_ view: TrailerPreviewUIView,
                                coordinator: ()) {
        view.stop()
    }
}

final class TrailerPreviewUIView: UIView {
    private var player: AVPlayer?
    private var looper: AVPlayerLooper?
    private var currentURL: URL?
    private var currentHeaders: [String: String] = [:]

    override class var layerClass: AnyClass { AVPlayerLayer.self }

    func start(url: URL, headers: [String: String]) {
        guard currentURL != url
                || currentHeaders != headers else { return }
        stop()
        currentURL = url
        currentHeaders = headers
        let asset = AVURLAsset(
            url: url,
            options: headers.isEmpty ? nil : [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let queue = AVQueuePlayer(playerItem: item)
        queue.isMuted = true
        looper = AVPlayerLooper(player: queue, templateItem: item)
        player = queue
        (layer as? AVPlayerLayer)?.player = queue
        (layer as? AVPlayerLayer)?.videoGravity = .resizeAspectFill
        queue.play()
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        (layer as? AVPlayerLayer)?.player = nil
        player = nil
        looper = nil
        currentURL = nil
        currentHeaders = [:]
    }
}

@MainActor
private final class SyncFlag {
    var done = false
}

/// Transparent clearlogo title artwork (meta `logo`), sized
/// like Stremio's: wide but height-capped so a tall/square
/// logo cannot break the header, aligned to the text column's
/// leading edge (physical right in Arabic). The plain title
/// text shows while it loads and stays as the fallback when
/// there is no logo URL or the load fails — PosterImage could
/// not express that (its failure state is a placeholder box).
struct DetailClearLogoView: View {
    let logoURLString: String?
    let title: String
    let fontDesign: Font.Design

    var body: some View {
        // Build 44, item 2: shared logo cache/key with
        // Home + player (LogoArtwork w780/800px, sync
        // cache seed — no text flash on a warm logo).
        // Was a duplicated w1280/1600px resolution here.
        SharedClearLogoView(
            logoURLString: logoURLString, title: title,
            maxWidth: 820, maxHeight: 190,
            alignment: .leading,
            shadowRadius: 14, shadowY: 4) {
            Text(title)
                .font(.system(size: 64, weight: .bold,
                              design: fontDesign))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1320, alignment: .leading)
        }
    }
}

// MARK: Dynamic work colour (build 42, detail page only)

/// Environment carrier for the work colour. DetailView is
/// the ONLY place that sets these, so the colour cannot
/// leak to Home/top-nav; the player cover and comparison
/// sheet explicitly reset them to nil.
private struct DetailWorkTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}
private struct DetailWorkOnTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}
extension EnvironmentValues {
    var detailWorkTint: Color? {
        get { self[DetailWorkTintKey.self] }
        set { self[DetailWorkTintKey.self] = newValue }
    }
    var detailWorkOnTint: Color? {
        get { self[DetailWorkOnTintKey.self] }
        set { self[DetailWorkOnTintKey.self] = newValue }
    }
}

/// One extracted poster colour (sRGB components 0...1)
/// with the contrast adjustments the detail page needs.
struct WorkColorValue: Equatable {
    var red: Double
    var green: Double
    var blue: Double

    var color: Color {
        Color(red: red, green: green, blue: blue)
    }

    /// Saturation/brightness normalised so the colour
    /// reads as a fill on the dark page and carries text:
    /// muted-but-coloured posters get lifted saturation,
    /// near-black/near-white results are pulled into a
    /// usable brightness band. Genuinely grey posters stay
    /// grey (no invented hue).
    var adjusted: WorkColorValue {
        var (hue, saturation, brightness) = hsb
        if saturation > 0.12 {
            // Build 43: real saturation boost so the
            // colour reads as the poster's colour, not
            // a washed average of it.
            saturation = min(0.95,
                             max(saturation * 1.3, 0.58))
        }
        brightness = min(max(brightness, 0.45), 0.85)
        return WorkColorValue(hue: hue,
                              saturation: saturation,
                              brightness: brightness)
    }

    /// Black or white, whichever reads on this colour.
    var onColor: Color {
        let luminance = 0.2126 * red + 0.7152 * green
            + 0.0722 * blue
        return luminance > 0.58 ? .black : .white
    }

    /// Brightened variant for text on the dark backdrop
    /// (finished-episode titles).
    var textColor: Color {
        let (hue, saturation, brightness) = adjusted.hsb
        return WorkColorValue(
            hue: hue,
            saturation: min(saturation, 0.85),
            brightness: max(brightness, 0.74)).color
    }

    private var hsb: (hue: Double, saturation: Double,
                      brightness: Double) {
        let maxValue = max(red, green, blue)
        let minValue = min(red, green, blue)
        let delta = maxValue - minValue
        var hue = 0.0
        if delta > 0.0001 {
            if maxValue == red {
                hue = (green - blue) / delta
                if hue < 0 { hue += 6 }
            } else if maxValue == green {
                hue = (blue - red) / delta + 2
            } else {
                hue = (red - green) / delta + 4
            }
            hue /= 6
        }
        let saturation = maxValue == 0 ? 0 : delta / maxValue
        return (hue, saturation, maxValue)
    }

    init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    init(hue: Double, saturation: Double, brightness: Double) {
        let sector = (hue - floor(hue)) * 6
        let index = Int(floor(sector)) % 6
        let fraction = sector - floor(sector)
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * fraction)
        let t = brightness * (1 - saturation * (1 - fraction))
        switch index {
        case 0: self.init(red: brightness, green: t, blue: p)
        case 1: self.init(red: q, green: brightness, blue: p)
        case 2: self.init(red: p, green: brightness, blue: t)
        case 3: self.init(red: p, green: q, blue: brightness)
        case 4: self.init(red: t, green: p, blue: brightness)
        default: self.init(red: brightness, green: p, blue: q)
        }
    }
}

/// Vibrant/dominant colour sampling for poster artwork,
/// cached by poster URL for the app session.
enum WorkColorExtractor {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache:
        [String: WorkColorValue] = [:]

    static func cached(for url: String) -> WorkColorValue? {
        lock.withLock { cache[url] }
    }

    static func store(_ value: WorkColorValue, for url: String) {
        lock.withLock {
            if cache.count > 200 { cache.removeAll() }
            cache[url] = value
        }
    }

    /// Downsamples to 40x60 and picks a REPRESENTATIVE
    /// saturated colour (build 43), never a whole-image
    /// or whole-hue average: saturated pixels are
    /// bucketed by hue (24) x saturation band (4) x
    /// brightness band (4), and the answer is the
    /// weighted colour of the single strongest cell of
    /// the winning hue — a narrow slice of the poster,
    /// so it keeps the poster's actual colour instead
    /// of muddying toward grey/black/white neighbours.
    /// The win threshold is deliberately high: the
    /// winning hue must cover at least 12% of ALL poster
    /// pixels (a small side/accent colour around 8%
    /// cannot win) and at least 30% of the saturated
    /// weight (neighbouring hues half-counted, so a
    /// blue-to-cyan gradient still wins as one colour).
    /// Posters with no such colour fall back to the
    /// plain average (near-black/white excluded), which
    /// `adjusted` then clamps into a usable band.
    static func extract(from image: UIImage)
        -> WorkColorValue? {
        guard let cgImage = image.cgImage else { return nil }
        let width = 40
        let height = 60
        var pixels = [UInt8](repeating: 0,
                             count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo
                    .premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(
                x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        // 24 hues x 4 saturation x 4 brightness cells.
        var cellWeight = [Double](repeating: 0, count: 24 * 16)
        var cellRed = [Double](repeating: 0, count: 24 * 16)
        var cellGreen = [Double](repeating: 0, count: 24 * 16)
        var cellBlue = [Double](repeating: 0, count: 24 * 16)
        var binWeight = [Double](repeating: 0, count: 24)
        var binCount = [Double](repeating: 0, count: 24)
        var totalWeight = 0.0
        var totalPixels = 0.0
        var sumRed = 0.0, sumGreen = 0.0, sumBlue = 0.0
        var counted = 0.0

        var offset = 0
        while offset + 3 < pixels.count {
            let alpha = Double(pixels[offset + 3]) / 255
            if alpha > 0.8 {
                totalPixels += 1
                let r = Double(pixels[offset]) / 255
                let g = Double(pixels[offset + 1]) / 255
                let b = Double(pixels[offset + 2]) / 255
                let maxValue = max(r, g, b)
                let minValue = min(r, g, b)
                let delta = maxValue - minValue
                let saturation = maxValue == 0
                    ? 0 : delta / maxValue
                if maxValue > 0.06,
                   !(maxValue > 0.96 && saturation < 0.10) {
                    sumRed += r; sumGreen += g; sumBlue += b
                    counted += 1
                }
                if saturation >= 0.22, maxValue >= 0.15 {
                    var hue = 0.0
                    if delta > 0.0001 {
                        if maxValue == r {
                            hue = (g - b) / delta
                            if hue < 0 { hue += 6 }
                        } else if maxValue == g {
                            hue = (b - r) / delta + 2
                        } else {
                            hue = (r - g) / delta + 4
                        }
                        hue /= 6
                    }
                    let bin = min(23, Int(hue * 24))
                    let satBand = min(3, Int(saturation * 4))
                    let brightBand = min(3, Int(maxValue * 4))
                    let cell = bin * 16 + satBand * 4 + brightBand
                    let weight = saturation * saturation
                        * (1 - abs(maxValue - 0.62)) + 0.01
                    cellWeight[cell] += weight
                    cellRed[cell] += r * weight
                    cellGreen[cell] += g * weight
                    cellBlue[cell] += b * weight
                    binWeight[bin] += weight
                    binCount[bin] += 1
                    totalWeight += weight
                }
            }
            offset += 4
        }

        if totalWeight > 0, totalPixels > 0 {
            // Neighbouring hues half-counted: gradients
            // split across two adjacent bins still win.
            func smoothed(_ bin: Int) -> Double {
                binWeight[bin]
                    + 0.5 * (binWeight[(bin + 23) % 24]
                             + binWeight[(bin + 1) % 24])
            }
            if let best = binWeight.indices.max(by: {
                smoothed($0) < smoothed($1)
            }),
               binCount[best] >= totalPixels * 0.12,
               smoothed(best) >= totalWeight * 0.30 {
                // Representative cell of the winning hue:
                // strongest saturation/brightness slice,
                // not the average of the whole hue.
                let cells = (best * 16)..<(best * 16 + 16)
                if let cell = cells.max(by: {
                    cellWeight[$0] < cellWeight[$1]
                }), cellWeight[cell] > 0 {
                    let weight = cellWeight[cell]
                    return WorkColorValue(
                        red: cellRed[cell] / weight,
                        green: cellGreen[cell] / weight,
                        blue: cellBlue[cell] / weight)
                }
            }
        }
        guard counted > 0 else { return nil }
        return WorkColorValue(red: sumRed / counted,
                              green: sumGreen / counted,
                              blue: sumBlue / counted)
    }
}

/// Focused episode still border (build 43): work-colour
/// strokeBorder fully inside the still bounds, with a
/// thin dark line just inside it. Mounts only while the
/// card genuinely holds focus.
private struct EpisodeCardFocusBorder: View {
    @Environment(\.isFocused) private var isFocused
    let color: Color

    var body: some View {
        if isFocused {
            let shape = RoundedRectangle(
                cornerRadius: 18, style: .continuous)
            shape.strokeBorder(color, lineWidth: 4)
                .overlay(
                    shape.inset(by: 4)
                        .strokeBorder(
                            Color.black.opacity(0.55),
                            lineWidth: 1.5))
                .allowsHitTesting(false)
        }
    }
}

/// White cursor line under the episode still (build
/// 43): visible only while focused, height always
/// reserved so the card layout never jumps.
private struct EpisodeCardCursorLine: View {
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Capsule(style: .continuous)
            .fill(Color.white.opacity(isFocused ? 1 : 0))
            .frame(width: 480, height: 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Focused episode-card gloss: mounts the sweep only
/// while the card genuinely holds focus (and Reduce
/// Motion is off), exactly like focused posters.
private struct EpisodeCardShine: View {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    var body: some View {
        if isFocused && !reduceMotion {
            DetailShineSweep(width: 480, height: 270,
                             cornerRadius: 18)
        }
    }
}

/// Replica of Components' PosterShineSweep (private
/// there) at the SAME level: white 0.16/0.05 sheen,
/// 0.55-width band, 18-degree tilt, 0.9s sweep,
/// repeating every 4.2s while focused.
private struct DetailShineSweep: View {
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 20
    @State private var swept = false

    var body: some View {
        LinearGradient(
            colors: [.clear,
                     Color.white.opacity(0.16),
                     Color.white.opacity(0.05),
                     .clear],
            startPoint: .leading, endPoint: .trailing)
            .frame(width: width * 0.55, height: height * 1.5)
            .rotationEffect(.degrees(18))
            .offset(x: swept ? width * 0.95 : -width * 0.95)
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(
                cornerRadius: cornerRadius, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task { await sweepLoop() }
    }

    @MainActor
    private func sweepLoop() async {
        while !Task.isCancelled {
            swept = false
            withAnimation(.easeInOut(duration: 0.9)) {
                swept = true
            }
            try? await Task.sleep(nanoseconds: 4_200_000_000)
        }
    }
}
