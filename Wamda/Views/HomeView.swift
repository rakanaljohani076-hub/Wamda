import SwiftUI
import AVFoundation
import UIKit

/// Home screen: full-screen banner + أكمل المشاهدة (Continue
/// Watching, under the banner, only when progress exists) +
/// مسلسلات ترند في المنصات + ترند الأفلام (TMDB trending this
/// week, only with the user's TMDB token; omitted when empty)
/// + the curated poster rows in fixed order (2026-12-22):
/// 1 أفضل اختياراتنا،
/// 2 أفضل ١٠ مسلسلات، 3 أفضل ١٠ أفلام، 4 مسلسلات رائجة،
/// 5 أفلام رائجة، 6 مسلسلات جديدة، 7 أفلام جديدة،
/// 8 مجموعات المنصات (poster-wall tiles for the 13
/// approved platforms in fixed order — the wall moves
/// only while its tile is focused; pressing one pushes
/// that platform's full-screen page). Rows 1-7 are
/// derived from the enabled add-ons' catalogs/metadata —
/// catalog names/ids classify popular/new/top-rated,
/// ratings and years break ties — never from invented
/// data. Platform tiles and the widened banner pool come
/// from TMDB with the user's own token when saved
/// (discover by watch provider / trending, Arabic
/// metadata); without it, add-on platform detection and
/// honest fallback tiles apply instead of fabricated
/// series. أكمل المشاهدة is a wide-card row (backdrop,
/// S1 E1 badge, progress, time remaining) directly under
/// the banner; other rows are portrait posters only
/// (standard 320x480, NO title beneath — round 10).
///
/// Layout (round 10 banner rebuild): the banner is one
/// full screen (1080 tall) in the stack, artwork clipped
/// exactly to those bounds — no 1320-tall overflow behind
/// the first row, no negative padding. The 1320 frame
/// aspect-filled 16:9 art into a taller box, zoom-cropping
/// the sides and floating/cropping heads; at exactly
/// 1920x1080 the same art fills with no crop at all
/// (top-anchored fill covers non-16:9 fallbacks). Rows
/// start under the banner at their natural layout
/// position; banner-down assigns focus with the verified
/// scroll-and-retry in moveDownFromBanner, so a lazy row
/// below the fold still materializes. Mid-scroll, Home
/// reports its scroll offset so RootView fades the top
/// bar/logo/clock out instead of covering posters.
///
/// Banner zones (round 10): fixed reserved zones inside
/// the 1080 screen — nav/clock zone on top (info never
/// enters it), then a fixed-height clearlogo/title slot,
/// meta line, synopsis (max 2 lines) and the watch pill,
/// all bottom-anchored with fixed slot heights so long
/// titles/logos/synopses shrink inside their zone and
/// nothing ever collides with the chrome or jumps
/// between titles.
///
/// Remote model — one focus state for the whole screen, no
/// focus traps:
///   * Launch/splash lands on the banner (default focus).
///   * Banner: left/right switches title (mirrored in RTL),
///     Select opens it, up goes to the nav pill, down goes
///     to the first poster of the first row. All four moves
///     are handled explicitly because the banner intercepts
///     move commands for title switching.
///   * Poster rows use the native tvOS focus engine
///     (left/right within a row, up/down between rows, up
///     from the first row back to the banner, up again to
///     the nav). Nothing intercepts their moves.
///   * Returning from a detail page restores focus (and
///     therefore scroll position) to the exact poster/banner
///     that was opened; rows never claim focus on appear.
/// Focus is frosted snowy glass + scale (item 8), never
/// orange. Exactly one FocusState in the app is non-nil at
/// a time (Home <-> chrome handoffs resign the other side);
/// two live states snapping focus back was the stuck nav
/// indicator. The banner's FOCUSABLE frame starts below
/// the nav bar — it used to overlap the pill, so the focus
/// engine preferred the huge banner over the pill item to
/// the right and arrows appeared dead.
struct HomeView: View {
    /// Launch-only initial-focus claim, owned by RootView so
    /// returning to Home from another section does not yank
    /// focus out of the chrome.
    @Binding var initialFocusClaimed: Bool
    /// True while Home is scrolled past the banner: RootView
    /// fades the top bar, logo and clock out so they never
    /// cover posters mid-scroll.
    @Binding var chromeFaded: Bool
    /// True while the splash or the «من يشاهد؟» picker owns
    /// focus: Home must not claim focus behind them. When it
    /// clears, the pending launch claim runs.
    var focusBlocked: Bool = false
    /// True only while the launch splash is on screen:
    /// catalog fetching, poster decoding and hero rotation
    /// behind the splash made its animation lag. Heavy work
    /// starts when the splash finishes (the profile picker
    /// then covers the load). Local rows still render.
    var deferHeavyLoad: Bool = false
    @EnvironmentObject private var store: AppStore
    /// Foreground return re-checks trending age (build 43).
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    @State private var rowItems: [String: [MetaPreview]] = [:]
    /// TMDB-localized previews for My List / collection rows,
    /// keyed type|metaID. Stored list items are frozen in the
    /// language they were added in (Trakt arrives English), so
    /// Home rows enrich them like the My List screen does.
    @State private var localizedListPreviews: [String: MetaPreview] = [:]
    @State private var isLoadingCatalogs = false
    @State private var catalogsLoadedOnce = false
    @State private var loadError: String?
    @State private var recommendations: [MetaPreview] = []
    @State private var recommendationsLoaded = false
    // Banner trailer preview (resting on the banner).
    // Build 42: the banner SYNCS to the focused poster
    // (reference-clip behavior) — focusing a poster pins
    // its title on the banner, moving up to the banner
    // keeps it, left/right there clears the pin and
    // resumes the rotation, and focus leaving Home
    // (chrome) clears it so rotation resumes.
    @State private var bannerPinnedHero: MetaPreview?
    @State private var previewItem: MetaPreview?
    @State private var previewTrailer: AddonStream?
    @State private var previewTask: Task<Void, Never>?
    @State private var showTonight = false
    // Hero rotation
    @State private var heroIndex = 0
    /// Bumped on manual left/right banner moves so the rotation
    /// timer restarts from zero afterwards.
    @State private var heroManualToken = 0
    /// Catalog rows rebuilt directly from enabled add-ons when
    /// the configured/synthesized rows yield nothing (item 18:
    /// Home showed «ما وصل محتوى» despite installed add-ons).
    @State private var fallbackCatalogRows: [HomeRowConfig] = []
    @State private var reloadToken = 0
    @State private var lastCatalogAttempt = Date.distantPast
    /// Monotonic catalog-load generation. A superseded load
    /// (add-on/profile/row change cancels the .task) must
    /// never publish rows, errors, or "loaded once" over the
    /// newer load — that race intermittently blanked posters
    /// and claimed focus on the empty/retry state.
    @State private var catalogLoadGeneration = 0
    /// Focus-claim retries left (see claimInitialFocusIfNeeded).
    @State private var focusClaimAttempts = 0
    /// The single Home focus state. `nil` means focus is in
    /// the chrome (nav pill) or another screen.
    @FocusState private var focus: HomeFocus?
    /// Last non-nil Home focus, for detail-return restore.
    @State private var lastHomeFocus: HomeFocus?
    /// Set when Home disappears under a pushed page; the next
    /// appear restores `lastHomeFocus` exactly once. Section
    /// switches destroy HomeView, so they never restore —
    /// focus stays in the chrome the user is navigating.
    @State private var awaitingReturn = false
    /// Splash finished before a banner/rows had loaded: claim
    /// focus as soon as a target exists.
    @State private var pendingForcedFocus = false
    /// Cached banner candidates: the strict filter scans every
    /// catalog item, so it runs when catalogs/recommendations/
    /// language change — never per focus move or body pass.
    @State private var cachedHeroCandidates: [MetaPreview] = []
    /// Curated rows 1-7 + platform collections (row 8),
    /// rebuilt when catalogs/recommendations/platform
    /// fetches/language/profile change — never per body pass.
    @State private var cachedDisplayRows: [DisplayRow] = []
    /// Build 56: repeat-sinking sets, rebuilt once per
    /// curated refresh (pickScore runs inside sorts).
    @State private var pickInListIDs: Set<String> = []
    @State private var pickWatchedIDs: Set<String> = []
    @State private var cachedPlatforms: [PlatformCollection] = []
    /// Cached row configuration + Continue Watching row +
    /// progress. visibleRows scans settings/add-ons and
    /// synthesizes catalog rows; continueRow/progress scanned
    /// the profile — all three ran on every body pass, i.e.
    /// on every arrow press (left-arrow lag). They refresh
    /// when their inputs change, never per focus move.
    @State private var cachedVisibleRows: [HomeRowConfig] = []
    @State private var visibleRowsCacheReady = false
    @State private var cachedContinueRow: DisplayRow?
    @State private var cachedContinueProgress:
        [String: Double] = [:]
    /// أكمل المشاهدة wide-card details (episode badge,
    /// time remaining) per continue item, built with the
    /// continue cache — never scanned per body pass.
    @State private var cachedContinueDetails:
        [String: ContinueDetail] = [:]
    /// Debounce for catalog-driven recompute: each catalog
    /// arrival used to rebuild the whole pool/hero/curated
    /// rows immediately (O(catalogs x items) per load).
    @State private var curatedRefreshTask: Task<Void, Never>?
    /// Recommendations generation (profile/language switch
    /// supersedes an in-flight Trakt load).
    @State private var recommendationsGeneration = 0
    /// Platform items fetched via manifest-declared extras
    /// (e.g. a catalog whose genre/provider options include
    /// "Netflix"), keyed by platform id. Catalogs NAMED for a
    /// platform arrive through the normal catalog pool.
    @State private var platformExtraItems:
        [String: [MetaPreview]] = [:]
    /// Round 9 (item 11): platform collections fetched
    /// directly from TMDB with the user's own token
    /// (discover by watch provider), keyed by platform id.
    /// Empty without a token / on failure — the add-on
    /// detection and honest fallback tiles then apply.
    /// Round 11: platform page pushed via item binding
    /// registered on homeRootContent (outside the lazy
    /// rows). Value links + a destination inside the
    /// lazy platform row did not reliably register on
    /// device, so tiles looked unpressable.
    @State private var selectedPlatform:
        PlatformCollection?
    @State private var tmdbPlatforms:
        [String: PlatformCollection] = [:]
    /// Round 9 (item 12): TMDB trending/popular titles
    /// (Arabic metadata) widening the banner pool far past
    /// the ~3 titles the catalogs alone rotated.
    @State private var tmdbHeroItems: [MetaPreview] = []
    /// TMDB trending this week (2026-12-26): the two rows
    /// directly under أكمل المشاهدة — مسلسلات ترند في
    /// المنصات, then ترند الأفلام — in TMDB's own trending
    /// order. Empty without a TMDB token / on kids profiles
    /// / on fetch failure, and the rows are then omitted
    /// entirely (no gap, no focus stop).
    @State private var tmdbTrendingSeries: [MetaPreview] = []
    @State private var tmdbTrendingMovies: [MetaPreview] = []
    /// Build 54: «السلاسل» franchise collections and
    /// «أعمال بريطانية» (GB origin) rows, TMDB-only like
    /// trending: hidden without token / on kids profiles.
    @State private var tmdbFranchises: [FranchiseCollection] = []
    @State private var tmdbBritish: [MetaPreview] = []
    @State private var selectedFranchise: FranchiseCollection?
    /// Build 63: Oscar Best Picture / Emmy top-category
    /// winner rows. Static winner title/year lists (TMDB
    /// award keywords also tag nominees and other
    /// categories, so they cannot prove a win) resolved
    /// strictly by exact title + year through TMDB search
    /// with the user's token; posters/metadata are TMDB's.
    /// Re-resolved monthly (see loadTMDBHomeContent); a
    /// brand-new winner joins only when the static list
    /// gains it in an app update — never invented.
    @State private var tmdbOscarWinners: [MetaPreview] = []
    @State private var tmdbEmmyWinners: [MetaPreview] = []
    /// Build 63: «أعمال أكثر» page pushed from a row end.
    @State private var selectedMoreRow: MoreRowSelection?

    /// One «أعمال أكثر» grid page: the row's full list
    /// (the shown posters plus the additional works
    /// beyond the Home row). `kind` decides what a grid
    /// press does, mirroring the row it came from.
    struct MoreRowSelection: Identifiable, Hashable {
        enum Kind: Hashable {
            case detail
            case continuePlay
            case collection
        }
        var id: String
        var title: String
        var items: [MetaPreview]
        var kind: Kind = .detail
    }
    /// Build 57: أكمل المشاهدة card press plays the
    /// episode directly (DetailView auto-play behind a
    /// cover), never opens the work page.
    @State private var continuePlayMeta: MetaPreview?
    /// Build 64: «صفحة العمل» from an أكمل المشاهدة
    /// long-press — opens the work page WITHOUT autoplay
    /// (a plain press on the card still plays directly).
    @State private var continueDetailMeta: MetaPreview?

    /// One TMDB movie collection («السلاسل» row): real
    /// collection data only — resolved by exact-name
    /// search, parts from /collection/{id}, release order.
    struct FranchiseCollection: Identifiable, Hashable {
        var id: String
        var name: String
        var poster: String?
        var background: String?
        var parts: [MetaPreview]
    }
    /// Build 43 trending refresh: identity (profile + kids
    /// + language + token fingerprint) the showing rows
    /// were fetched under. A publish whose identity no
    /// longer matches is dropped, so adult trending can
    /// never land on a kids profile (or another profile /
    /// token / language) after a mid-flight switch.
    @State private var trendingIdentityKey: String?
    /// Fresh trending sides waiting for focus to leave the
    /// trending rows: publishing under the cursor would
    /// swap posters mid-navigation. Nil side = no update
    /// for that side; the old side stays until a non-empty
    /// new one is actually published.
    @State private var pendingTrendingSeries: [MetaPreview]?
    @State private var pendingTrendingMovies: [MetaPreview]?
    @State private var pendingTrendingIdentity: String?
    /// Set when tonight opens; consumed by the next Home
    /// appear after it closes to restore focus to the
    /// tonight button (scroll position is Home's own and
    /// survives the cover untouched).
    @State private var returningFromTonight = false
    /// Clearlogos fetched from TMDB images for banner
    /// titles whose add-on meta carries no `logo`, keyed by
    /// typeScopedID. Attempted ids are remembered so a
    /// title with no logo is not refetched every rotation.
    @State private var heroLogoURLs: [String: String] = [:]
    @State private var heroLogoAttempted: Set<String> = []
    /// Per-session banner shuffle seed: the candidate order
    /// is a stable hash shuffle (never reshuffled by a
    /// catalog refresh mid-session), different each launch.
    @State private var heroOrderSeed = UInt64.random(
        in: UInt64.min...UInt64.max)
    /// Banner titles shown in previous launches, snapshotted
    /// once per session: they sort behind unseen titles, so
    /// the rotation does not repeat last launch's titles
    /// first. (Snapshot, not live — marking the current
    /// title seen must not reorder the pool under it.)
    @State private var heroSeenSnapshot: Set<String>?
    /// Focus-loss watchdog bookkeeping: chrome (nav pill /
    /// launch picker) legitimately owns focus after a resign
    /// notification or a banner move-up; any other focus-nil
    /// while Home is visible is a dropped assignment (hero
    /// identity change, lazy row churn) and gets restored.
    @State private var chromeOwnsFocus = false
    @State private var homeVisible = false
    @State private var focusWatchdogToken = 0
    /// Retry scroll target for a banner-down whose first
    /// poster was not yet materialized.
    /// Build 54 ambient background: muted dominant
    /// colour of the focused poster, washed behind the
    /// rows. Colour comes from WorkColorExtractor's
    /// session cache (shared with DetailView); a miss
    /// loads a 200px decode debounced, off the focus
    /// path, so arrows never wait on colour work.
    @State private var ambientColor: Color?
    @State private var ambientWork: DispatchWorkItem?
    @State private var ambientURL: String?
    @State private var scrollToRowID: String?
    @State private var scrollToRowToken = 0

    /// Every focusable stop on Home.
    enum HomeFocus: Hashable {
        case banner
        case tonight
        case onboarding
        case retry
        /// Empty-state «قسم الإضافات» button. It had no focus
        /// binding, so focusing it read as focus == nil and
        /// the watchdog yanked focus back to Retry.
        case emptyAddons
        case poster(rowID: String, itemID: String)
        /// Build 63: the vertical text-only «أعمال أكثر»
        /// stop at the end of a poster row.
        case more(rowID: String)
        case platform(id: String)
    }

    /// Build 64: award logo drawn beside a row title —
    /// gold trophy cup for «أفلام أوسكارية», gold crown
    /// for «مسلسلات إيمي».
    enum AwardBadge: Hashable {
        case oscar
        case emmy
        case netflix

        /// Build 65: the three approved row logos only
        /// (Oscar crown cutout, Emmy award cutout,
        /// gold Netflix N), bundled as PNG files.
        var logoResource: String {
            switch self {
            case .oscar: return "oscar-crown"
            case .emmy: return "emmy-award"
            case .netflix: return "netflix-n"
            }
        }
    }

    /// Netflix rows (addon/catalog rows named for the
    /// platform) carry the gold N at the title's end.
    static func awardBadge(forRowTitle title: String)
        -> AwardBadge? {
        let lowered = title.lowercased()
        if lowered.contains("netflix")
            || title.contains("نتفليكس") {
            return .netflix
        }
        return nil
    }

    /// One rendered poster row (non-empty rows only).
    private struct DisplayRow: Identifiable {
        let id: String
        let title: String
        /// Posters shown on Home (first ~15; Top-10 rows
        /// show their 10).
        let items: [MetaPreview]
        /// Build 63: the row's full list for its
        /// «أعمال أكثر» page — `items` plus the additional
        /// works beyond the Home row, whenever the source
        /// has more. Empty means "same as items" (a short
        /// row whose source genuinely has nothing beyond
        /// what Home already shows; nothing is invented
        /// to pad it).
        var moreItems: [MetaPreview] = []
        /// Top-10 rows draw a rank number on each poster.
        var ranked: Bool = false
        /// Build 64: gold award logo beside the title.
        var award: AwardBadge? = nil

        var gridItems: [MetaPreview] {
            moreItems.isEmpty ? items : moreItems
        }
    }

    /// Rows 1-7 in their fixed order (cached; see
    /// refreshCuratedRows). Row 8, the platform collections,
    /// renders after them from `platformCollections`.
    private var displayRows: [DisplayRow] {
        cachedDisplayRows
    }

    /// أكمل المشاهدة: rendered ABOVE rows 1-8 (it used to be
    /// loaded into rowItems by loadLocalRows but never drawn,
    /// so progress never showed on Home). Data is the local
    /// row loadLocalRows already builds — Wamda + Trakt/Infuse
    /// progress, newest first, de-duplicated. Omitted when
    /// empty or when the user hid the row in settings.
    private var continueRow: DisplayRow? {
        cachedContinueRow
    }

    /// Saved progress per continue item (type-scoped key),
    /// for the bar under each poster.
    private var continueProgress: [String: Double] {
        cachedContinueProgress
    }

    /// Wide continue-card extras. `remainingLabel` is a
    /// real time only when a runtime is actually known
    /// (library runtimeMinutes / catalog runtime);
    /// ContinueItem itself stores progress only, so the
    /// honest fallback is the remaining percent.
    struct ContinueDetail: Hashable {
        var episodeLabel: String?
        var remainingLabel: String?
        /// Poster of the season reached (بوستر كل موسم):
        /// card artwork when known, else backdrop/poster.
        var seasonPosterURL: String? = nil
        /// Season reached + IMDb id, kept so the async
        /// season-poster refresh can fill the URL in.
        var season: Int? = nil
        var imdbID: String? = nil
    }

    private var continueDetails: [String: ContinueDetail] {
        cachedContinueDetails
    }

    /// Rebuild the Continue Watching cache DIRECTLY from
    /// the active profile, gated only by the row's settings
    /// config. It used to require the config to survive
    /// `visibleRows` AND `rowItems[config.id]` to already be
    /// populated by loadLocalRows: any cache-ordering slip
    /// (curated refresh before the local load, a prune in
    /// loadCatalogRows, a settings toggle while Home stayed
    /// alive) left cachedContinueRow nil with nothing left
    /// to re-trigger it, so an enabled row with real
    /// progress simply never appeared under the banner.
    /// The FIRST continue config in settings decides
    /// hidden/visible — the same copy Settings shows and
    /// toggles (uniqueHomeRows + firstIndex), so duplicate
    /// saved configs cannot resurrect a hidden row. No
    /// config at all (old install) means the built-in
    /// default: visible.
    private func refreshContinueCache() {
        // Prefer the built-in config by id — the exact
        // copy Settings shows/toggles. A duplicate saved
        // config of the same kind under another id could
        // otherwise hide the row here while Settings
        // showed it visible (build 54 audit).
        let config = store.settings.homeRows.first {
            $0.id == "row.continue"
        } ?? store.settings.homeRows.first {
            $0.kind == .continueWatching
        }
        guard config?.isHidden != true else {
            // Build 56 diagnostic: why the row is zero.
            UserDefaults.standard.set(
                "CFG-HIDDEN", forKey: "wamdaDiagContinue")
            cachedContinueRow = nil
            cachedContinueProgress = [:]
            cachedContinueDetails = [:]
            return
        }
        let profile = store.activeProfile
        // Enrichment for the wide cards: continue items
        // store only name/poster/progress, so backdrop and
        // runtime come from whatever Home already loaded
        // for the same title (catalogs, recommendations,
        // TMDB banner pool, localized list previews) and
        // from the library entry. Nothing is invented: a
        // title with no known backdrop keeps its poster,
        // and no known runtime means a percent label.
        var enrichment: [String: MetaPreview] = [:]
        func offer(_ item: MetaPreview) {
            guard item.background != nil
                    || item.runtime != nil
                    || item.poster != nil else { return }
            let key = item.typeScopedID
            if let existing = enrichment[key] {
                if existing.background == nil,
                   item.background != nil {
                    enrichment[key] = item
                }
            } else {
                enrichment[key] = item
            }
        }
        for items in rowItems.values {
            for item in items { offer(item) }
        }
        for item in recommendations { offer(item) }
        for item in tmdbHeroItems { offer(item) }
        for item in localizedListPreviews.values {
            offer(item)
        }
        var libraryByKey: [String: MediaCollection.Item] = [:]
        for item in profile.library {
            libraryByKey[item.type.lowercased() + "|"
                         + item.metaID] = item
        }
        var seen = Set<String>()
        var items: [MetaPreview] = []
        var progress: [String: Double] = [:]
        var details: [String: ContinueDetail] = [:]
        func appendItem(id: String, type: String,
                        name: String, poster: String?,
                        value: Double,
                        episodeSourceID: String?) {
            let key = type.lowercased() + "|" + id
            let rich = enrichment[key]
            let libraryItem = libraryByKey[key]
            items.append(MetaPreview(
                id: id, type: type, name: name,
                poster: poster ?? rich?.poster
                    ?? libraryItem?.poster,
                background: rich?.background
                    ?? libraryItem?.background,
                runtime: rich?.runtime))
            progress[key] = value
            let runtimeMinutes = libraryItem?.runtimeMinutes
                ?? Self.runtimeMinutes(from: rich?.runtime)
            // Season reached comes from the in-progress
            // episode id (tt…:S:E / tmdb:…:S:E); existing
            // entries carry it in videoID / progress keys,
            // so no migration is needed. Cached season
            // poster renders immediately; the async
            // refresh below fills uncached ones.
            let season = episodeSourceID.flatMap {
                Self.seasonNumber(fromVideoID: $0)
            }
            let imdbID = rich?.resolvedIMDbID
                ?? libraryItem?.imdbID
                ?? normalizedIMDbID(id)
            details[key] = ContinueDetail(
                episodeLabel: episodeSourceID.flatMap {
                    Self.episodeLabel(fromVideoID: $0)
                },
                remainingLabel: remainingLabel(
                    progress: value,
                    runtimeMinutes: runtimeMinutes),
                seasonPosterURL: season.flatMap {
                    DiscoveryService.cachedSeasonPosters(
                        metaID: id, type: type,
                        imdbID: imdbID)[$0]
                },
                season: season,
                imdbID: imdbID)
        }
        // Wamda + Trakt/Infuse progress, newest first.
        for item in profile.continueItems
            .sorted(by: { $0.updatedAt > $1.updatedAt })
        where item.progress > 0 && item.progress < 0.95 {
            let key = item.type.lowercased()
                + "|" + item.metaID
            guard seen.insert(key).inserted else { continue }
            appendItem(id: item.metaID, type: item.type,
                       name: item.name, poster: item.poster,
                       value: item.progress,
                       episodeSourceID: item.videoID)
        }
        // Legacy library progress merges in. Episode
        // progress is keyed "metaID:season:episode" in
        // profile.progress, so a series in قائمتي whose
        // only progress is episode-keyed was missed by the
        // old exact-key lookup. Build 44, item 3: the
        // MOST RECENT in-progress entry wins (percent
        // display unchanged), not the largest fraction —
        // an older 90% on E5 must not shadow the episode
        // actually left mid-way yesterday. Unstamped
        // legacy entries tie-break by furthest fraction.
        // >= 0.95 is finished and never shows (the old
        // library branch had no upper bound, so a finished
        // library title could pin the row forever).
        for item in profile.library {
            let key = item.type.lowercased()
                + "|" + item.metaID
            guard !seen.contains(key) else { continue }
            let episodePrefix = item.metaID + ":"
            let best = profile.progress
                .filter {
                    ($0.key == item.metaID
                        || $0.key.hasPrefix(episodePrefix))
                        && $0.value > 0
                        && $0.value < 0.95
                }
                .max { a, b in
                    let atA = profile.progressUpdatedAt[
                        a.key] ?? 0
                    let atB = profile.progressUpdatedAt[
                        b.key] ?? 0
                    if atA != atB { return atA < atB }
                    return a.value < b.value
                }
            let value = best?.value ?? 0
            let episodeSourceID = best?.key
            guard value > 0, value < 0.95,
                  seen.insert(key).inserted else { continue }
            appendItem(id: item.metaID, type: item.type,
                       name: item.name, poster: item.poster,
                       value: value,
                       episodeSourceID: episodeSourceID)
        }
        // Next-episode continuation (build 52): finishing
        // an episode removes its in-progress entry
        // (setWatched / progress >= 0.95), and nothing
        // replaced it with the NEXT episode — a followed
        // series watched through E2 and now on E3 had no
        // continue entry at all, so the whole row vanished
        // when it was the only title. Synthesize the row
        // entry from state that already exists: watched
        // episodes + the latest local viewing session,
        // with name/poster from library/watchlist/history.
        // Per-profile only (active profile's own watched /
        // history / lists), so separate lists and the
        // Trakt-owner rule are untouched; a manual hide
        // newer than the last session still wins.
        let seriesTypes: Set<String> = [
            "series", "tv", "show", "tvshow"]
        var followedMeta: [String: (name: String,
                                    poster: String?)] = [:]
        for item in profile.library + profile.watchlist
        where seriesTypes.contains(item.type.lowercased()) {
            if followedMeta[item.metaID] == nil {
                followedMeta[item.metaID] =
                    (item.name, item.poster)
            }
        }
        var latestSession: [String: WatchEvent] = [:]
        for event in profile.watchHistory
        where seriesTypes.contains(event.type.lowercased()) {
            if let current = latestSession[event.metaID],
               current.date >= event.date { continue }
            latestSession[event.metaID] = event
        }
        let watchedSet = Set(profile.watchedVideoIDs)
        func episodeParts(_ videoID: String)
            -> (metaID: String, season: Int,
                episode: Int)? {
            let parts = videoID.split(
                separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 3,
                  let season = Int(parts[parts.count - 2]),
                  let episode = Int(parts[parts.count - 1]),
                  (0...99).contains(season),
                  (0...999).contains(episode),
                  parts.count >= 4
                    || parts[0].lowercased().hasPrefix("tt")
            else { return nil }
            return (parts.dropLast(2).joined(separator: ":"),
                    season, episode)
        }
        var furthestWatched: [String: (season: Int,
                                       episode: Int)] = [:]
        for videoID in profile.watchedVideoIDs {
            guard let parsed = episodeParts(videoID)
            else { continue }
            let current = furthestWatched[parsed.metaID]
            if current == nil
                || (parsed.season, parsed.episode)
                    > (current!.season, current!.episode) {
                furthestWatched[parsed.metaID] =
                    (parsed.season, parsed.episode)
            }
        }
        // Build 54: candidates come from EVIDENCE only
        // (session / watched), never every followed
        // title — followed-but-unstarted series used to
        // crowd the old prefix(20) cut and could push the
        // title actually being watched out of the row.
        // The cap applies after filtering, below.
        let candidateIDs = Set(latestSession.keys)
            .union(furthestWatched.keys)
        let orderedCandidates = candidateIDs.sorted {
            let a = latestSession[$0]?.date ?? 0
            let b = latestSession[$1]?.date ?? 0
            if a != b { return a > b }
            return $0 < $1
        }
        for metaID in orderedCandidates {
            if items.count >= 30 { break }
            let key = "series|" + metaID
            guard !seen.contains(key) else { continue }
            let session = latestSession[metaID]
            let furthest = furthestWatched[metaID]
            // A followed title never started stays out;
            // only watched/session evidence puts it here.
            guard session != nil || furthest != nil
            else { continue }
            if let hiddenAt = profile.hiddenContinue[key],
               hiddenAt >= (session?.date ?? 0) {
                continue
            }
            let nextSourceID: String
            if let session,
               !watchedSet.contains(session.videoID),
               episodeParts(session.videoID) != nil {
                // Latest session is an unfinished episode
                // whose progress entry is gone: that
                // episode itself is the continuation.
                nextSourceID = session.videoID
            } else if let furthest {
                nextSourceID = "\(metaID):\(furthest.season)"
                    + ":\(furthest.episode + 1)"
            } else if let session,
                      let parsed = episodeParts(
                        session.videoID) {
                nextSourceID = "\(metaID):\(parsed.season)"
                    + ":\(parsed.episode + 1)"
            } else {
                continue
            }
            guard seen.insert(key).inserted else { continue }
            appendItem(
                id: metaID, type: "series",
                name: followedMeta[metaID]?.name
                    ?? session?.name ?? metaID,
                poster: followedMeta[metaID]?.poster,
                value: 0, episodeSourceID: nextSourceID)
        }
        // Build 58: the same work can arrive under two
        // identities (tt… vs tmdb:…, series vs tv, Arabic
        // vs English name) and rendered as two cards for
        // one episode — one with percent, one with time
        // remaining. Merge by canonical identity (IMDb
        // id, else shared artwork) and keep ONLY the
        // card that shows time remaining.
        var mergedItems: [MetaPreview] = []
        var mergedKeys: [Set<String>] = []
        func identityKeys(_ item: MetaPreview) -> Set<String> {
            var keys: Set<String> = []
            if let imdb = details[item.typeScopedID]?.imdbID
                ?? item.resolvedIMDbID {
                keys.insert("imdb|" + imdb)
            }
            if let poster = item.poster, !poster.isEmpty {
                keys.insert("poster|" + poster)
            }
            if let background = item.background,
               !background.isEmpty {
                keys.insert("bg|" + background)
            }
            return keys
        }
        func showsTime(_ item: MetaPreview) -> Bool {
            guard let label = details[item.typeScopedID]?
                .remainingLabel else { return false }
            return !label.contains("%")
                && !label.contains("\u{066A}")
        }
        for item in items {
            let keys = identityKeys(item)
            if let index = mergedKeys.firstIndex(where: {
                !$0.isDisjoint(with: keys)
            }) {
                if showsTime(item),
                   !showsTime(mergedItems[index]) {
                    mergedItems[index] = item
                }
                mergedKeys[index].formUnion(keys)
            } else {
                mergedItems.append(item)
                mergedKeys.append(keys)
            }
        }
        items = store.kidsFiltered(mergedItems.filter {
            !profile.isHiddenFromContinue(
                type: $0.type, metaID: $0.id)
        }).deduplicatedByTypeScopedID()
        guard !items.isEmpty else {
            // Build 56 diagnostic (photographable):
            // counts + reason the row is zero.
            let reason = profile.isKidsProfile
                ? "KIDS"
                : (profile.continueItems.isEmpty
                    && profile.watchHistory.isEmpty
                    && profile.watchedVideoIDs.isEmpty
                    ? "EMPTY" : "ALL-HIDDEN")
            UserDefaults.standard.set(
                "\(reason) ci=\(profile.continueItems.count)"
                + " hist=\(profile.watchHistory.count)"
                + " watched=\(profile.watchedVideoIDs.count)"
                + " hidden=\(profile.hiddenContinue.count)",
                forKey: "wamdaDiagContinue")
            cachedContinueRow = nil
            cachedContinueProgress = [:]
            cachedContinueDetails = [:]
            return
        }
        UserDefaults.standard.set(
            "OK n=\(items.count)",
            forKey: "wamdaDiagContinue")
        let keptKeys = Set(items.map(\.typeScopedID))
        cachedContinueRow = DisplayRow(
            id: config?.id ?? "row.continue",
            title: store.tr("أكمل المشاهدة",
                            "Continue Watching"),
            items: Array(items.prefix(15)),
            moreItems: items)
        cachedContinueProgress = progress.filter {
            keptKeys.contains($0.key)
        }
        cachedContinueDetails = details.filter {
            keptKeys.contains($0.key)
        }
        refreshContinueSeasonPosters()
    }

    /// Fill in season posters for continue cards that
    /// have a known season but no cached poster yet
    /// (first launch / new season reached). Fire-and-
    /// forget per title; results land in the persisted
    /// DiscoveryService cache and in the card detail.
    private func refreshContinueSeasonPosters() {
        guard let row = cachedContinueRow else { return }
        for item in row.items {
            let key = item.typeScopedID
            guard let detail = cachedContinueDetails[key],
                  detail.seasonPosterURL == nil,
                  let season = detail.season
            else { continue }
            let metaID = item.id
            let type = item.type
            let imdbID = detail.imdbID
            Task { @MainActor in
                let posters = await DiscoveryService
                    .seasonPosters(metaID: metaID,
                                   type: type,
                                   imdbID: imdbID)
                guard let url = posters[season],
                      var current =
                        cachedContinueDetails[key],
                      current.season == season,
                      current.seasonPosterURL == nil
                else { return }
                current.seasonPosterURL = url
                cachedContinueDetails[key] = current
            }
        }
    }

    /// "S1 E1" from an episode video id: `tt…:1:2`,
    /// `tmdb:1399:1:2` and kin. A bare movie id (or a
    /// single trailing absolute episode number) yields
    /// nil — no badge is invented.
    /// Season number from an episode video id, same
    /// shapes episodeLabel accepts; nil when unknown.
    private static func seasonNumber(
        fromVideoID videoID: String) -> Int? {
        let parts = videoID.split(
            separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let season = Int(parts[parts.count - 2]),
              Int(parts[parts.count - 1]) != nil,
              (0...99).contains(season),
              parts.count >= 4
                || parts[0].lowercased().hasPrefix("tt")
        else { return nil }
        return season
    }

    private static func episodeLabel(
        fromVideoID videoID: String) -> String? {
        let parts = videoID.split(
            separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let season = Int(parts[parts.count - 2]),
              let episode = Int(parts[parts.count - 1]),
              (0...99).contains(season),
              (0...999).contains(episode),
              // 3-part ids are episodes only in IMDb form;
              // tmdb:1399:2 is id + one number, not S:E.
              parts.count >= 4
                || parts[0].lowercased().hasPrefix("tt")
        else { return nil }
        return "S\(season) E\(episode)"
    }

    /// Minutes from a catalog runtime string ("49 min",
    /// "1h 5m", "95"). Anything unparseable is nil.
    private static func runtimeMinutes(
        from runtime: String?) -> Int? {
        guard let runtime else { return nil }
        let lowered = runtime.lowercased()
        let numbers = lowered.split(
            whereSeparator: { !$0.isNumber })
            .compactMap { Int($0) }
        guard let first = numbers.first else { return nil }
        if lowered.contains("h") {
            let minutes = first * 60
                + (numbers.count > 1 ? numbers[1] : 0)
            return (1...1440).contains(minutes)
                ? minutes : nil
        }
        return (1...1440).contains(first) ? first : nil
    }

    /// «تبقى ٢٣ دقيقة» when a runtime is known; otherwise
    /// the honest remaining percent (ContinueItem stores
    /// no duration/position — see ContinueDetail).
    private func remainingLabel(progress: Double,
                                runtimeMinutes: Int?)
        -> String {
        if let runtimeMinutes, runtimeMinutes > 0 {
            let remaining = max(1, Int(
                (Double(runtimeMinutes)
                    * (1 - progress)).rounded(.up)))
            if remaining >= 60 {
                let hours = remaining / 60
                let minutes = remaining % 60
                return store.tr(
                    "تبقى \(hours) س \(minutes) د",
                    "\(hours)h \(minutes)m left")
            }
            return store.tr("تبقى \(remaining) دقيقة",
                            "\(remaining) min left")
        }
        let percent = max(1, Int(
            ((1 - progress) * 100).rounded()))
        return store.tr("تبقى \(percent)٪",
                        "\(percent)% left")
    }

    private func refreshVisibleRows() {
        cachedVisibleRows = computeVisibleRows()
        visibleRowsCacheReady = true
    }

    /// Immediate hero + curated rebuild (profile/language/
    /// kids changes must refilter now, not after a debounce).
    private func refreshRowsNow() {
        curatedRefreshTask?.cancel()
        curatedRefreshTask = nil
        refreshVisibleRows()
        refreshHeroCandidates()
        refreshCuratedRows()
    }

    /// Coalesced rebuild for catalog arrivals: progressive
    /// publishing stays, but the pool/hero/curated recompute
    /// runs once the arrivals settle (~120ms), not per row.
    private func scheduleCuratedRefresh() {
        curatedRefreshTask?.cancel()
        curatedRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            refreshHeroCandidates()
            refreshCuratedRows()
        }
    }

    /// The two TMDB trending rows under أكمل المشاهدة
    /// (2026-12-26), series then movies. A side with fewer
    /// than a row's worth of titles (same minimum as the
    /// curated rows) is omitted, never padded. Kids
    /// profiles never see them: TMDB is skipped for kids
    /// in loadTMDBHomeContent, and this gate also covers
    /// the instant after a profile switch, before that
    /// loader clears the arrays.
    private var trendingRows: [DisplayRow] {
        guard !store.activeProfile.isKidsProfile
        else { return [] }
        var rows: [DisplayRow] = []
        if tmdbTrendingSeries.count >= 3 {
            rows.append(DisplayRow(
                id: "tmdb.trendingSeries",
                title: store.tr("مسلسلات ترند في المنصات",
                                "Trending Series"),
                items: Array(
                    tmdbTrendingSeries.prefix(15)),
                moreItems: tmdbTrendingSeries))
        }
        if tmdbTrendingMovies.count >= 3 {
            rows.append(DisplayRow(
                id: "tmdb.trendingMovies",
                title: store.tr("ترند الأفلام",
                                "Trending Movies"),
                items: Array(
                    tmdbTrendingMovies.prefix(15)),
                moreItems: tmdbTrendingMovies))
        }
        return rows
    }

    /// Every poster row in render order: Continue Watching
    /// first, then the TMDB trending rows, then curated
    /// rows 1-7 (row 8 is platform tiles). Focus targets,
    /// restore validation, banner sync (posterItem) and
    /// the chrome fade all speak this order.
    /// «السلاسل» as a poster row; items are collection
    /// cards (type "collection") that open the collection
    /// page, never DetailView.
    private var franchiseRow: DisplayRow? {
        guard !store.activeProfile.isKidsProfile,
              tmdbFranchises.count >= 3 else { return nil }
        let cards = tmdbFranchises.map {
            MetaPreview(
                id: "collection:\($0.id)",
                type: "collection", name: $0.name,
                poster: $0.poster,
                background: $0.background)
        }
        return DisplayRow(
            id: "tmdb.franchises",
            title: store.tr("السلاسل", "Franchises"),
            items: Array(cards.prefix(15)),
            moreItems: cards)
    }

    /// «أعمال بريطانية»: GB-origin series+movies by TMDB
    /// popularity. Chosen over a US row because trending/
    /// popular rows are already US-dominated; GB adds
    /// real variety from the same TMDB data.
    private var britishRow: DisplayRow? {
        guard !store.activeProfile.isKidsProfile,
              tmdbBritish.count >= 3 else { return nil }
        return DisplayRow(
            id: "tmdb.british",
            title: store.tr("أعمال بريطانية",
                            "British Titles"),
            items: Array(tmdbBritish.prefix(15)),
            moreItems: tmdbBritish)
    }

    /// Build 63: «أفلام أوسكارية» — Academy Award Best
    /// Picture winners ONLY (no nominees, no other
    /// categories), newest first. Hidden without a TMDB
    /// token / on kids profiles, like the other TMDB
    /// rows; a winner TMDB cannot prove by exact
    /// title+year is omitted, never guessed.
    private var oscarRow: DisplayRow? {
        guard !store.activeProfile.isKidsProfile,
              tmdbOscarWinners.count >= 3 else { return nil }
        return DisplayRow(
            id: "tmdb.oscarBestPicture",
            title: store.tr("أفلام أوسكارية",
                            "Oscar Best Picture Winners"),
            items: Array(tmdbOscarWinners.prefix(15)),
            moreItems: tmdbOscarWinners,
            award: .oscar)
    }

    /// Build 63: «مسلسلات إيمي» — Primetime Emmy
    /// Outstanding Drama / Comedy / Limited-or-Anthology
    /// Series winners ONLY, most recent win first, a
    /// repeat winner once. Same gates as the Oscar row.
    private var emmyRow: DisplayRow? {
        guard !store.activeProfile.isKidsProfile,
              tmdbEmmyWinners.count >= 3 else { return nil }
        return DisplayRow(
            id: "tmdb.emmyWinners",
            title: store.tr("مسلسلات إيمي",
                            "Emmy Winners"),
            items: Array(tmdbEmmyWinners.prefix(15)),
            moreItems: tmdbEmmyWinners,
            award: .emmy)
    }

    private var posterRows: [DisplayRow] {
        (continueRow.map { [$0] } ?? [])
            + trendingRows
            + (franchiseRow.map { [$0] } ?? [])
            + (britishRow.map { [$0] } ?? [])
            + (oscarRow.map { [$0] } ?? [])
            + (emmyRow.map { [$0] } ?? [])
            + displayRows
    }

    private var platformCollections: [PlatformCollection] {
        cachedPlatforms
    }

    // MARK: Curated rows from catalogs/metadata
    //
    // The pool is every item the enabled add-ons' catalogs
    // actually returned (configured/synthesized/fallback
    // catalog rows; hidden rows stay excluded), plus Trakt
    // recommendations. Catalog name/id classify each item
    // as popular / new / top-rated / platform; item rating,
    // year and catalog rank break ties. Nothing is invented:
    // a row whose classification and fallback both come up
    // short is omitted rather than padded.

    private struct PoolItem {
        var item: MetaPreview
        var order: Int
        var bestRank: Int
        var popularRank: Int?
        var newRank: Int?
        var topRank: Int?
        var platformIDs: Set<String> = []
        var isRecommendation = false

        var isSeries: Bool {
            ["series", "tv", "show"].contains(
                item.type.lowercased())
        }
        var isMovie: Bool {
            ["movie", "film"].contains(
                item.type.lowercased())
        }
        var rating: Double { item.imdbRating?.value ?? 0 }
    }

    private func refreshCuratedRows() {
        let profile = store.activeProfile
        pickInListIDs = Set(
            (profile.watchlist + profile.library)
                .map(\.metaID))
        pickWatchedIDs = Set(
            profile.watchHistory.map(\.metaID))
        let pool = catalogPool()
        cachedDisplayRows = curatedRows(from: pool)
        cachedPlatforms = platformCollections(from: pool)
        refreshContinueCache()
    }

    private func catalogPool() -> [PoolItem] {
        var byKey: [String: PoolItem] = [:]
        var order = 0
        func ingest(_ item: MetaPreview, rank: Int,
                    catalogHaystack: String,
                    isRecommendation: Bool = false) {
            guard item.poster != nil
                    || item.background != nil,
                  !Self.isUtilityEntry(item) else { return }
            let type = item.type.lowercased()
            guard ["movie", "film", "series", "tv", "show"]
                .contains(type) else { return }
            let key = "\(type)|\(item.id)"
            let popular = Self.catalogIsPopular(catalogHaystack)
            let isNew = Self.catalogIsNew(catalogHaystack)
            let top = Self.catalogIsTop(catalogHaystack)
            let platforms = Self.platformIDs(
                inCatalogText: catalogHaystack)
            if var existing = byKey[key] {
                // Keep the richest metadata copy; union the
                // classifications from every catalog the
                // title appeared in.
                if Self.metadataScore(item)
                    > Self.metadataScore(existing.item) {
                    existing.item = item
                }
                existing.bestRank = min(existing.bestRank, rank)
                if popular {
                    existing.popularRank = min(
                        existing.popularRank ?? rank, rank)
                }
                if isNew {
                    existing.newRank = min(
                        existing.newRank ?? rank, rank)
                }
                if top {
                    existing.topRank = min(
                        existing.topRank ?? rank, rank)
                }
                existing.platformIDs.formUnion(platforms)
                existing.isRecommendation =
                    existing.isRecommendation
                    || isRecommendation
                byKey[key] = existing
            } else {
                order += 1
                byKey[key] = PoolItem(
                    item: item, order: order,
                    bestRank: rank,
                    popularRank: popular ? rank : nil,
                    newRank: isNew ? rank : nil,
                    topRank: top ? rank : nil,
                    platformIDs: platforms,
                    isRecommendation: isRecommendation)
            }
        }
        var seenRowIDs = Set<String>()
        for row in visibleRows where row.kind == .catalog {
            guard seenRowIDs.insert(row.id).inserted,
                  let items = rowItems[row.id] else { continue }
            let haystack = (row.title + " "
                + (row.catalogID ?? "") + " "
                + (row.catalogType ?? "")).lowercased()
            for (rank, item) in items.enumerated() {
                ingest(item, rank: rank,
                       catalogHaystack: haystack)
            }
        }
        for (rank, item) in recommendations.enumerated() {
            ingest(item, rank: rank, catalogHaystack: "",
                   isRecommendation: true)
        }
        return store.kidsFiltered(
            byKey.values.sorted { $0.order < $1.order }
                .map(\.item))
            .compactMap { kept in
                byKey["\(kept.type.lowercased())|\(kept.id)"]
            }
    }

    private static func metadataScore(
        _ item: MetaPreview) -> Int {
        var score = 0
        if item.poster != nil { score += 2 }
        if item.background != nil { score += 2 }
        if item.description?.isEmpty == false { score += 1 }
        if item.imdbRating != nil { score += 1 }
        if item.yearValue != nil { score += 1 }
        if item.genres?.isEmpty == false { score += 1 }
        return score
    }

    private static func catalogIsPopular(
        _ haystack: String) -> Bool {
        ["popular", "trending", "رائج", "شائع",
         "الأكثر مشاهدة", "الأكثر رواج", "شعبية"]
            .contains { haystack.contains($0) }
    }

    private static func catalogIsNew(
        _ haystack: String) -> Bool {
        ["latest", "recent", "new ", "new_", "new-",
         "now playing", "in theaters", "this week",
         "جديد", "أحدث", "حديث"]
            .contains { haystack.contains($0) }
            || haystack.hasSuffix("new")
    }

    private static func catalogIsTop(
        _ haystack: String) -> Bool {
        if ["top rated", "top-rated", "top_rated", "best",
            "imdbrating", "imdb rating", "highest rated",
            "top 10", "top10", "أعلى تقييم", "الأفضل"]
            .contains(where: { haystack.contains($0) }) {
            return true
        }
        // A bare "top" token (Cinemeta's catalog id is
        // literally "top"); substring alone would match
        // unrelated words.
        let tokens = haystack.split(
            whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.contains("top")
    }

    /// Editorial score for أفضل اختياراتنا: rating first,
    /// then real artwork/synopsis, recency, and how the
    /// add-ons themselves ranked the title.
    /// Build 56 daily rotation: a deterministic
    /// per-day jitter so the same pool does not present
    /// the identical head every day (Rakan had started
    /// memorising Home). Same day = same order, so
    /// focus/scroll never churn within a session.
    private func dailyJitter(_ entry: PoolItem) -> Double {
        let day = Calendar.current.ordinality(
            of: .day, in: .era, for: Date()) ?? 0
        var hash: UInt64 = 1469598103934665603
        for byte in "\(day)|\(entry.item.type)|\(entry.item.id)"
            .utf8 {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return Double(hash % 1400) / 100.0
    }

    private func pickScore(_ entry: PoolItem) -> Double {
        var score = entry.rating * 10 + dailyJitter(entry)
        // Build 56: titles already in قائمتي or watched
        // sink in discovery rows (never hidden outright,
        // and Continue Watching is untouched).
        if pickInListIDs.contains(entry.item.id) {
            score -= 25
        }
        if pickWatchedIDs.contains(entry.item.id) {
            score -= 18
        }
        if Self.isBannerWorthy(entry.item) { score += 15 }
        if entry.item.poster != nil { score += 5 }
        if entry.item.background != nil { score += 5 }
        if let year = entry.item.yearValue {
            score += Double(min(max(year - 2015, 0), 10))
        }
        if entry.popularRank != nil { score += 8 }
        if entry.topRank != nil { score += 8 }
        if entry.newRank != nil { score += 4 }
        if entry.isRecommendation { score += 12 }
        score += Double(max(0, 10 - entry.bestRank)) * 0.5
        return score
    }

    private func curatedRows(
        from pool: [PoolItem]) -> [DisplayRow] {
        guard !pool.isEmpty else { return [] }
        let series = pool.filter(\.isSeries)
        let movies = pool.filter(\.isMovie)

        func top10(_ entries: [PoolItem]) -> [PoolItem] {
            // A top-rated catalog's own order is the ranking
            // when one exists; otherwise rating decides.
            let ranked = entries.sorted { a, b in
                let aTop = a.topRank ?? Int.max
                let bTop = b.topRank ?? Int.max
                if aTop != bTop { return aTop < bTop }
                if a.rating != b.rating {
                    return a.rating > b.rating
                }
                return pickScore(a) > pickScore(b)
            }
            // Build 63: keep ranks 11-40 too — the row
            // shows the 10, «أعمال أكثر» shows the rest.
            return Array(ranked.prefix(40))
        }
        let topSeries = top10(series)
        let topMovies = top10(movies)
        // Exclusion is still only the shown Top-10s, so
        // rows 1/4/5 keep their build-58 composition.
        let topIDs = Set((Array(topSeries.prefix(10))
            + Array(topMovies.prefix(10)))
            .map { "\($0.item.type.lowercased())|\($0.item.id)" })

        // 1 — أفضل اختياراتنا: best-scored mix of series and
        // movies, skipping the Top-10 titles when enough
        // other strong titles exist so rows 1-3 do not just
        // repeat each other.
        func picks() -> [MetaPreview] {
            var candidates = pool.sorted {
                pickScore($0) > pickScore($1)
            }
            let withoutTop = candidates.filter {
                !topIDs.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutTop.count >= 12 {
                candidates = withoutTop
            }
            var pickedSeries = candidates.filter(\.isSeries)
            var pickedMovies = candidates.filter(\.isMovie)
            var result: [PoolItem] = []
            // Alternate series/movie, stronger head first,
            // so the row is a mix whenever both exist.
            while result.count < 60,
                  !pickedSeries.isEmpty
                    || !pickedMovies.isEmpty {
                let takeSeries: Bool
                if pickedMovies.isEmpty {
                    takeSeries = true
                } else if pickedSeries.isEmpty {
                    takeSeries = false
                } else {
                    takeSeries = pickScore(pickedSeries[0])
                        >= pickScore(pickedMovies[0])
                }
                result.append(takeSeries
                    ? pickedSeries.removeFirst()
                    : pickedMovies.removeFirst())
            }
            return result.map(\.item)
        }

        func popular(_ entries: [PoolItem],
                     excluding: Set<String>)
            -> [MetaPreview] {
            // Popular/trending catalog order when the add-ons
            // declare one; otherwise catalog order itself
            // (catalogs are popularity-sorted by convention).
            var ranked = entries.sorted { a, b in
                let aRank = a.popularRank ?? Int.max
                let bRank = b.popularRank ?? Int.max
                if aRank != bRank { return aRank < bRank }
                if a.bestRank != b.bestRank {
                    return a.bestRank < b.bestRank
                }
                return a.order < b.order
            }
            let withoutExcluded = ranked.filter {
                !excluding.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutExcluded.count >= 8 {
                ranked = withoutExcluded
            }
            return Array(ranked.prefix(60)).map(\.item)
        }

        func new(_ entries: [PoolItem],
                 excluding: Set<String>) -> [MetaPreview] {
            // "New" means recent: a known-old title never
            // belongs here, even when an add-on's "new"
            // catalog lists it (newly ADDED old movies were
            // filling مسلسلات/أفلام جديدة). Unknown year is
            // kept only from a declared new catalog.
            let currentYear = Calendar.current.component(
                .year, from: Date())
            func isRecent(_ entry: PoolItem) -> Bool {
                guard let year = entry.item.yearValue
                else { return false }
                return year >= currentYear - 2
            }
            let fromNewCatalogs = entries
                .filter { $0.newRank != nil }
                .filter {
                    $0.item.yearValue == nil || isRecent($0)
                }
                .sorted {
                    ($0.newRank ?? Int.max)
                        < ($1.newRank ?? Int.max)
                }
            var ranked: [PoolItem]
            if fromNewCatalogs.count >= 4 {
                ranked = fromNewCatalogs
            } else {
                // Fallback: recent years only. When fewer
                // than a row's worth exist the row is omitted
                // (minimum in `add`) — never pad it with old
                // titles labelled "جديد".
                ranked = entries.filter(isRecent)
                    .sorted { a, b in
                        let aYear = a.item.yearValue ?? 0
                        let bYear = b.item.yearValue ?? 0
                        if aYear != bYear {
                            return aYear > bYear
                        }
                        return pickScore(a) > pickScore(b)
                    }
            }
            let withoutExcluded = ranked.filter {
                !excluding.contains(
                    "\($0.item.type.lowercased())|\($0.item.id)")
            }
            if withoutExcluded.count >= 8 {
                ranked = withoutExcluded
            }
            return Array(ranked.prefix(60)).map(\.item)
        }

        let popularSeries = popular(series, excluding: topIDs)
        let popularMovies = popular(movies, excluding: topIDs)
        let popularIDs = Set((Array(popularSeries.prefix(30))
            + Array(popularMovies.prefix(30)))
            .map { "\($0.type.lowercased())|\($0.id)" })

        var rows: [DisplayRow] = []
        func add(_ id: String, _ arabic: String,
                 _ english: String, _ items: [MetaPreview],
                 minimum: Int, ranked: Bool = false) {
            let unique = items.deduplicatedByTypeScopedID()
            guard unique.count >= minimum else { return }
            // Build 63: Home shows ~15 (Top-10 rows their
            // 10); the full list feeds «أعمال أكثر», so the
            // grid always carries works beyond the row
            // whenever the pool has them.
            rows.append(DisplayRow(
                id: id, title: store.tr(arabic, english),
                items: Array(unique.prefix(
                    ranked ? 10 : 15)),
                moreItems: unique, ranked: ranked))
        }
        // The fixed order. Empty/short rows are omitted;
        // the relative order never changes.
        add("curated.picks", "أفضل اختياراتنا",
            "Our Top Picks", picks(), minimum: 3)
        add("curated.topSeries", "أفضل ١٠ مسلسلات",
            "Top 10 Series", topSeries.map(\.item),
            minimum: 4, ranked: true)
        add("curated.topMovies", "أفضل ١٠ أفلام",
            "Top 10 Movies", topMovies.map(\.item),
            minimum: 4, ranked: true)
        add("curated.popularSeries", "مسلسلات رائجة",
            "Popular Series", popularSeries, minimum: 3)
        add("curated.popularMovies", "أفلام رائجة",
            "Popular Movies", popularMovies, minimum: 3)
        add("curated.newSeries", "مسلسلات جديدة",
            "New Series",
            new(series, excluding: popularIDs), minimum: 3)
        add("curated.newMovies", "أفلام جديدة",
            "New Movies",
            new(movies, excluding: popularIDs), minimum: 3)

        // Build 56 Home diversification (all five):
        // taste row, platform rows, year rows. Daily
        // rotation + repeat-sinking live in pickScore.
        let profile = store.activeProfile
        let inListIDs = Set(
            (profile.watchlist + profile.library)
                .map(\.metaID))
        let watchedIDs = Set(
            profile.watchHistory.map(\.metaID))
        // Taste: genres of قائمتي/library/history,
        // matched against pool genres; in-list and
        // watched titles excluded so it discovers.
        var genreWeight: [String: Int] = [:]
        for item in profile.watchlist + profile.library {
            for genre in item.genres ?? [] {
                genreWeight[genre.lowercased(),
                            default: 0] += 2
            }
        }
        for event in profile.watchHistory {
            for genre in event.genres {
                genreWeight[genre.lowercased(),
                            default: 0] += 1
            }
        }
        if !genreWeight.isEmpty {
            let taste = pool.filter { entry in
                !inListIDs.contains(entry.item.id)
                    && !watchedIDs.contains(entry.item.id)
                    && (entry.item.genres ?? []).contains {
                        genreWeight[$0.lowercased()] != nil
                    }
            }.sorted { a, b in
                func weight(_ entry: PoolItem) -> Int {
                    (entry.item.genres ?? []).reduce(0) {
                        $0 + (genreWeight[
                            $1.lowercased()] ?? 0)
                    }
                }
                let wa = weight(a), wb = weight(b)
                if wa != wb { return wa > wb }
                return pickScore(a) > pickScore(b)
            }
            add("curated.taste", "حسب ذوقك",
                "Because of Your Taste",
                Array(taste.prefix(60)).map(\.item),
                minimum: 4)
        }
        // Platforms: real collections only (TMDB with
        // the user's token and/or add-on evidence).
        for collection in platformCollections(from: pool)
        where ["netflix", "hbo", "apple"]
            .contains(collection.id)
            && collection.detected {
            let mixed = (collection.series
                + collection.movies)
                .deduplicatedByTypeScopedID()
            add("curated.platform.\(collection.id)",
                collection.name, collection.name,
                Array(mixed.prefix(60)), minimum: 4)
        }
        // Years: this year, last year, classics.
        let currentYear = Calendar.current.component(
            .year, from: Date())
        func yearRow(_ year: Int) -> [MetaPreview] {
            Array(pool.filter {
                $0.item.yearValue == year
            }.sorted { pickScore($0) > pickScore($1) }
                .prefix(60)).map(\.item)
        }
        add("curated.year.current",
            "أعمال \(currentYear)",
            "\(currentYear) Titles",
            yearRow(currentYear), minimum: 4)
        add("curated.year.previous",
            "أعمال \(currentYear - 1)",
            "\(currentYear - 1) Titles",
            yearRow(currentYear - 1), minimum: 4)
        let classics = Array(pool.filter {
            ($0.item.yearValue ?? 9999) <= 2000
        }.sorted { pickScore($0) > pickScore($1) }
            .prefix(60)).map(\.item)
        add("curated.classics", "كلاسيكيات", "Classics",
            classics, minimum: 4)
        return rows
    }

    // MARK: Streaming-platform collections (row 8)
    //
    // Round 9 (item 11): primary source is TMDB with the
    // user's own token (discover by watch provider, Arabic
    // metadata — see loadTMDBHomeContent below), so the
    // tiles open real series/movies with no catalog
    // add-on. Add-on evidence still merges in: a platform
    // is also real when the add-ons say so:
    // a catalog named/id'd for it, or a catalog extra
    // (genre/provider/network/…) whose declared options
    // include it — those are fetched with that extra in
    // loadCatalogRows and land in platformExtraItems.
    // Item metadata carries no network field, so nothing is
    // guessed from genres or titles. With no platform data
    // at all, the row shows the well-known platforms as
    // honest fallback tiles (detected == false): pressing
    // one explains that the add-ons expose no platform
    // catalog/metadata, instead of showing invented series.

    struct PlatformCollection: Identifiable, Hashable {
        var id: String
        var name: String
        var series: [MetaPreview]
        var movies: [MetaPreview]
        /// False only for the honest-fallback tiles.
        var detected: Bool
        /// True when TMDB (user token) supplied titles.
        var fromTMDB: Bool = false
    }

    private struct PlatformDef {
        var id: String
        var name: String
        var aliases: [String]
        /// Confident TMDB watch-provider ids. OSN+ and
        /// شاهد deliberately have none hardcoded: their
        /// ids are resolved by exact name from TMDB's
        /// provider list instead of guessed.
        var tmdbProviderIDs: [Int] = []
        /// Exact TMDB provider names (normalized compare)
        /// for the name-lookup fallback/supplement.
        var tmdbProviderNames: [String] = []
        /// TMDB network ids (discover/tv with_networks):
        /// fallback when the watch-provider catalog is
        /// empty — Showtime merged into Paramount+, so
        /// its provider catalog returns nothing while
        /// its network catalog is full of originals.
        var tmdbNetworkIDs: [Int] = []
    }

    /// Exactly the 13 platforms Rakan approved, in his
    /// order (round 9, item 11). HBO, never "Max" as the
    /// label; no Crunchyroll. This order is the row order
    /// in every state (TMDB, add-on-detected, fallback).
    private static let platformDefs: [PlatformDef] = [
        .init(id: "netflix", name: "Netflix",
              aliases: ["netflix", "نتفليكس"],
              tmdbProviderIDs: [8],
              tmdbProviderNames: ["Netflix"]),
        .init(id: "hbo", name: "HBO",
              aliases: ["hbo max", "hbo", "max"],
              tmdbProviderIDs: [1899, 384],
              tmdbProviderNames: ["Max", "HBO Max", "HBO"]),
        .init(id: "apple", name: "Apple TV+",
              aliases: ["apple tv", "appletv",
                        "apple originals", "آبل"],
              tmdbProviderIDs: [350],
              tmdbProviderNames: ["Apple TV+",
                                  "Apple TV Plus"]),
        .init(id: "osn", name: "OSN+",
              aliases: ["osn", "أو إس إن"],
              tmdbProviderIDs: [629],
              tmdbProviderNames: ["OSN+", "OSN Plus", "OSN"]),
        .init(id: "prime", name: "Prime Video",
              aliases: ["prime video", "amazon prime",
                        "amazon", "برايم"],
              tmdbProviderIDs: [9, 119],
              tmdbProviderNames: ["Amazon Prime Video",
                                  "Prime Video"]),
        .init(id: "disney", name: "Disney+",
              aliases: ["disney", "ديزني"],
              tmdbProviderIDs: [337],
              tmdbProviderNames: ["Disney Plus", "Disney+"]),
        .init(id: "paramount", name: "Paramount+",
              aliases: ["paramount"],
              tmdbProviderIDs: [531],
              tmdbProviderNames: ["Paramount Plus",
                                  "Paramount+"]),
        .init(id: "shahid", name: "شاهد",
              aliases: ["shahid", "شاهد"],
              tmdbProviderIDs: [1715],
              tmdbProviderNames: ["Shahid VIP", "Shahid",
                                  "شاهد VIP", "شاهد"]),
        .init(id: "hulu", name: "Hulu",
              aliases: ["hulu"],
              tmdbProviderIDs: [15],
              tmdbProviderNames: ["Hulu"]),
        .init(id: "peacock", name: "Peacock",
              aliases: ["peacock"],
              tmdbProviderIDs: [386, 387],
              tmdbProviderNames: ["Peacock Premium",
                                  "Peacock Premium Plus",
                                  "Peacock"]),
        .init(id: "starz", name: "STARZ",
              aliases: ["starz"],
              tmdbProviderIDs: [43],
              tmdbProviderNames: ["Starz", "STARZ"]),
        .init(id: "amc", name: "AMC+",
              aliases: ["amc"],
              tmdbProviderIDs: [526],
              tmdbProviderNames: ["AMC+", "AMC Plus"]),
        .init(id: "showtime", name: "Showtime",
              aliases: ["showtime"],
              tmdbProviderIDs: [37],
              tmdbProviderNames: ["Showtime", "SHOWTIME"],
              tmdbNetworkIDs: [67]),
    ]

    /// Platforms named in a catalog title/id or an extra
    /// option. Short aliases (max/osn/amc/hbo) must match a
    /// whole token so "imax"/"maximum" never read as Max.
    private static func platformIDs(
        inCatalogText text: String) -> Set<String> {
        let haystack = text.lowercased()
        let tokens = Set(haystack.split(
            whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init))
        var result = Set<String>()
        for def in platformDefs {
            for alias in def.aliases {
                let matched = alias.count <= 3
                    ? tokens.contains(alias)
                    : haystack.contains(alias)
                if matched {
                    result.insert(def.id)
                    break
                }
            }
        }
        return result
    }

    private func platformCollections(
        from pool: [PoolItem]) -> [PlatformCollection] {
        var seriesByPlatform: [String: [MetaPreview]] = [:]
        var moviesByPlatform: [String: [MetaPreview]] = [:]
        func ingest(_ item: MetaPreview,
                    platformID: String) {
            guard !Self.isUtilityEntry(item) else { return }
            switch item.type.lowercased() {
            case "series", "tv", "show":
                seriesByPlatform[platformID, default: []]
                    .append(item)
            case "movie", "film":
                moviesByPlatform[platformID, default: []]
                    .append(item)
            default:
                break
            }
        }
        for entry in pool {
            for platformID in entry.platformIDs {
                ingest(entry.item, platformID: platformID)
            }
        }
        for (platformID, items) in platformExtraItems {
            for item in items {
                ingest(item, platformID: platformID)
            }
        }
        func cleaned(_ items: [MetaPreview])
            -> [MetaPreview] {
            var seen = Set<String>()
            return Array(store.kidsFiltered(items).filter {
                seen.insert(
                    "\($0.type.lowercased())|\($0.id)")
                    .inserted
            }.prefix(60))
        }
        // Round 9 (item 11): TMDB collections (user
        // token) are the primary source; add-on-detected
        // titles merge in behind them (de-duplicated), so
        // a platform keeps its real top titles for the
        // poster wall and any extra add-on titles in the
        // sheet. All 13 approved platforms always render
        // in the approved order once Home has any content
        // (catalog pool or TMDB); a platform with no data
        // from either source stays an honest fallback
        // tile instead of vanishing or inventing titles.
        guard !pool.isEmpty || !tmdbPlatforms.isEmpty
        else { return [] }
        return Self.platformDefs.map { def in
            let tmdb = tmdbPlatforms[def.id]
            let series = cleaned(
                (tmdb?.series ?? [])
                    + (seriesByPlatform[def.id] ?? []))
            let movies = cleaned(
                (tmdb?.movies ?? [])
                    + (moviesByPlatform[def.id] ?? []))
            return PlatformCollection(
                id: def.id, name: def.name,
                series: series, movies: movies,
                detected: !series.isEmpty
                    || !movies.isEmpty,
                fromTMDB: tmdb != nil
                    && (!(tmdb?.series.isEmpty ?? true)
                        || !(tmdb?.movies.isEmpty ?? true)))
        }
    }

    private var visibleRows: [HomeRowConfig] {
        // Cached (see cachedVisibleRows); compute directly
        // only before the first refresh so early callers
        // (first body/task) still see real rows.
        visibleRowsCacheReady
            ? cachedVisibleRows : computeVisibleRows()
    }

    private func computeVisibleRows() -> [HomeRowConfig] {
        var rows = store.settings.homeRows.filter { !$0.isHidden }
        // Existing installs may lack the smart rows; append missing
        // ones when their toggles are on. `existing` must be
        // read from ALL configured rows, hidden included:
        // reading it from the visible subset re-appended a
        // hidden Continue Watching / smart row as a fresh
        // visible built-in, so hiding it never stuck.
        let existing = Set(store.settings.homeRows.map(\.id))
        for builtIn in HomeRowConfig.builtIns()
        where (builtIn.id.hasPrefix("row.smart.")
               || builtIn.kind == .continueWatching)
            && !existing.contains(builtIn.id) {
            // Continue Watching included: an old install whose
            // saved rows predate it still gets the row (a
            // hidden row keeps its config, so hiding sticks).
            rows.append(builtIn)
        }
        // Catalog rows for add-ons that never got a row config
        // (account sync / old settings) — additive, never replacing
        // the user's configured order; hidden rows stay hidden
        // because they still have a config (see AppStore).
        let synthesized = store.synthesizedCatalogRows()
        if !synthesized.isEmpty {
            if let continueIndex = rows.firstIndex(
                where: { $0.kind == .continueWatching }) {
                rows.insert(contentsOf: synthesized,
                            at: continueIndex + 1)
            } else {
                rows.insert(contentsOf: synthesized, at: 0)
            }
        }
        // Fallback catalog rows (rebuilt from add-ons when the
        // configured rows produced nothing) join after the
        // configured/synthesized ones, de-duplicated by id.
        // Hidden configured rows stay hidden here too: a
        // fallback row with a hidden row's id (custom catalog
        // row the user hid) must not resurrect it.
        let knownIDs = Set(rows.map(\.id))
            .union(store.settings.homeRows
                .filter { $0.isHidden }.map(\.id))
        rows.append(contentsOf: fallbackCatalogRows.filter {
            !knownIDs.contains($0.id)
        })
        let filtered = rows.filter { row in
            switch row.kind {
            case .smartTopRated:
                return store.settings.showSmartTopRatedRow
            case .smartUnwatched:
                return store.settings.showSmartUnwatchedRow
            case .smartNewThisWeek:
                return store.settings.showSmartNewThisWeekRow
            default:
                return true
            }
        }
        // Continue Watching stays first, like Origin's board.
        return filtered.sorted {
            ($0.kind == .continueWatching ? 0 : 1)
                < ($1.kind == .continueWatching ? 0 : 1)
        }
    }

    /// Banner candidates: round-robin across the loaded
    /// catalog rows (+ Trakt recommendations), STRICTLY
    /// filtered — a banner title must be a real movie/series
    /// with a real backdrop (not the poster reused) and a
    /// real synopsis. Utility/junk catalog entries from
    /// add-ons («Delete all files», clear-cache, configure…)
    /// never reach the banner. Synopsis in the UI language
    /// is preferred: Arabic descriptions first in Arabic UI
    /// (English first otherwise), stable within each group.
    private var heroCandidates: [MetaPreview] {
        cachedHeroCandidates
    }

    private func refreshHeroCandidates() {
        let fresh = computeHeroCandidates()
        // Full compare, not ids only: same ids with richer
        // artwork/synopsis (or a type change under one id)
        // must reach the banner instead of staying stale.
        guard fresh != cachedHeroCandidates else { return }
        // Keep showing the same title across a catalog
        // refresh: swapping the banner (and its focusable
        // link identity) under the cursor dropped focus to
        // nil intermittently while rows were still loading.
        let currentID = displayedHero?.typeScopedID
        cachedHeroCandidates = fresh
        if let currentID,
           let index = fresh.firstIndex(where: {
               $0.typeScopedID == currentID
           }) {
            heroIndex = index
        } else if heroIndex >= fresh.count {
            heroIndex = 0
        }
    }

    private func computeHeroCandidates() -> [MetaPreview] {
        // Round 9 (item 12): the pool used to cap at 16
        // catalog picks then prefix(8), and the same ~3
        // head titles rotated forever. Now: deep
        // round-robin across every catalog row (48),
        // Trakt recommendations, and TMDB trending/
        // popular (Arabic metadata, original backdrops),
        // merged by identity (richest fields win), then a
        // per-session stable shuffle with last launches'
        // titles sorted behind unseen ones. Cap 24 — a
        // real rotation, no repeats inside it.
        var byKey: [String: MetaPreview] = [:]
        var nameYearKeys: [String: String] = [:]
        var order: [String] = []
        func ingest(_ item: MetaPreview) {
            guard Self.isBannerWorthy(item) else { return }
            let key = item.typeScopedID
            // Same title under tt… and tmdb:… ids must not
            // rotate twice: fold on normalized name + year
            // when both are known.
            let nameYear = item.yearValue.map {
                item.name.lowercased()
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    + "|\($0)"
            }
            if let existing = byKey[key] {
                byKey[key] = Self.mergedHero(existing, item)
                return
            }
            if let nameYear,
               let foldedKey = nameYearKeys[nameYear],
               let existing = byKey[foldedKey] {
                byKey[foldedKey] = Self.mergedHero(
                    existing, item)
                return
            }
            byKey[key] = item
            order.append(key)
            if let nameYear {
                nameYearKeys[nameYear] = key
            }
        }
        let catalogRows = visibleRows.filter {
            $0.kind == .catalog
        }
        let maxDepth = catalogRows
            .map { rowItems[$0.id]?.count ?? 0 }.max() ?? 0
        var catalogPicked = 0
        for depth in 0..<maxDepth {
            for row in catalogRows {
                guard let items = rowItems[row.id],
                      depth < items.count else { continue }
                let before = order.count
                ingest(items[depth])
                if order.count > before {
                    catalogPicked += 1
                }
                if catalogPicked >= 48 { break }
            }
            if catalogPicked >= 48 { break }
        }
        for item in recommendations { ingest(item) }
        for item in tmdbHeroItems { ingest(item) }
        let picked = order.compactMap { byKey[$0] }
        let wantsArabic =
            store.settings.language == .arabic
        if heroSeenSnapshot == nil {
            heroSeenSnapshot = Set(
                UserDefaults.standard.stringArray(
                    forKey: Self.bannerSeenDefaultsKey)
                    ?? [])
        }
        let seenBefore = heroSeenSnapshot ?? []
        // Stable hash shuffle: same seed all session, so
        // catalog arrivals insert titles without
        // reshuffling the rotation under the cursor;
        // unseen + UI-language synopsis first.
        func rank(_ item: MetaPreview)
            -> (Int, Int, UInt64) {
            let seenRank = seenBefore.contains(
                item.typeScopedID) ? 1 : 0
            let languageRank = Self.hasArabic(
                item.description) == wantsArabic ? 0 : 1
            var hash: UInt64 = 1469598103934665603
                ^ heroOrderSeed
            for byte in item.typeScopedID.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            return (seenRank, languageRank, hash)
        }
        let ordered = picked.sorted {
            rank($0) < rank($1)
        }
        return Array(store.kidsFiltered(ordered).prefix(24))
    }

    private static let bannerSeenDefaultsKey =
        "wamda.home.bannerSeen.v1"

    /// Remember a shown banner title (newest last, capped)
    /// so the next launch rotates unseen titles first.
    private func recordBannerSeen(_ item: MetaPreview) {
        var seen = UserDefaults.standard.stringArray(
            forKey: Self.bannerSeenDefaultsKey) ?? []
        seen.removeAll { $0 == item.typeScopedID }
        seen.append(item.typeScopedID)
        if seen.count > 30 {
            seen = Array(seen.suffix(30))
        }
        UserDefaults.standard.set(
            seen, forKey: Self.bannerSeenDefaultsKey)
    }

    /// Field-wise merge of two copies of one banner title
    /// (add-on tt… copy + TMDB copy): Arabic synopsis,
    /// clearlogo and the highest-quality backdrop win;
    /// identity stays with the first (add-on) copy so
    /// detail/stream add-ons keep matching it.
    private static func mergedHero(
        _ base: MetaPreview,
        _ other: MetaPreview) -> MetaPreview {
        var merged = base
        if merged.logo == nil { merged.logo = other.logo }
        if let otherBackground = other.background,
           otherBackground.contains("image.tmdb.org"),
           !(merged.background?
                .contains("image.tmdb.org") ?? false) {
            // TMDB original backdrop beats a generic CDN
            // backdrop of unknown resolution.
            merged.background = otherBackground
        } else if merged.background == nil {
            merged.background = other.background
        }
        if merged.poster == nil {
            merged.poster = other.poster
        }
        let baseArabic = hasArabic(merged.description)
        if !baseArabic, hasArabic(other.description) {
            merged.description = other.description
        } else if merged.description == nil {
            merged.description = other.description
        }
        if merged.imdbRating == nil {
            merged.imdbRating = other.imdbRating
        }
        if merged.runtime == nil {
            merged.runtime = other.runtime
        }
        if merged.genres?.isEmpty ?? true {
            merged.genres = other.genres
        }
        if merged.year == nil { merged.year = other.year }
        if merged.releaseInfo == nil {
            merged.releaseInfo = other.releaseInfo
        }
        if merged.imdbID == nil {
            merged.imdbID = other.imdbID
        }
        return merged
    }

    /// Real title, real backdrop, real synopsis — and not a
    /// utility entry an add-on injected into its catalog.
    private static func isBannerWorthy(_ item: MetaPreview) -> Bool {
        // Every movie/series spelling the pool accepts;
        // requiring exactly "movie"/"series" silently
        // excluded film/tv/show catalogs from the banner.
        let type = item.type.lowercased()
        guard ["movie", "film", "series", "tv", "show"]
            .contains(type) else {
            return false
        }
        guard !item.isAnimeLike else { return false }
        // Real backdrop: present, web URL, and not simply the
        // poster art reused as a background.
        guard let background = item.background?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              background.hasPrefix("http"),
              background != item.poster
        else { return false }
        // Real synopsis, not a stub or the title repeated.
        guard let description = item.description?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              description.count >= 30,
              description.lowercased() != item.name.lowercased()
        else { return false }
        return !isUtilityEntry(item)
    }

    /// Utility/junk entries («Delete all files» and kin)
    /// injected into catalogs: matched against name + id,
    /// English and Arabic. Never banner, row, or platform
    /// material.
    private static func isUtilityEntry(
        _ item: MetaPreview) -> Bool {
        let haystack = (item.name + " " + item.id).lowercased()
        let utilityMarkers = [
            "delete", "remove all", "clear cache", "clear all",
            "all files", "configure", "configuration",
            "settings", "login", "log in", "sign in", "logout",
            "install", "uninstall", "refresh", "reset",
            "حذف", "مسح", "إعدادات", "اعدادات", "تسجيل الدخول",
            "تحديث الإضافة", "كل الملفات",
        ]
        return utilityMarkers.contains { haystack.contains($0) }
    }

    private static func hasArabic(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.unicodeScalars.contains {
            $0.value >= 0x0600 && $0.value <= 0x06FF
        }
    }

    private var displayedHero: MetaPreview? {
        guard store.settings.showHeroBanner else { return nil }
        // Synced to the focused poster (build 42).
        if let bannerPinnedHero { return bannerPinnedHero }
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return nil }
        return candidates[heroIndex % candidates.count]
    }

    /// The poster a HomeFocus points at, if it still exists.
    private func posterItem(for target: HomeFocus)
        -> MetaPreview? {
        guard case .poster(let rowID, let itemID) = target,
              let row = posterRows.first(where: {
                  $0.id == rowID
              }) else { return nil }
        return row.items.first {
            $0.typeScopedID == itemID || $0.id == itemID
        }
    }

    /// Rotation runs only while focus is OUTSIDE Home content
    /// (nav pill / just launched): the banner never changes
    /// under the cursor, and resting on it previews its
    /// trailer instead. Manual left/right always works.
    private var rotationPaused: Bool {
        // Build 43: banner rotation pauses while tonight
        // covers Home (it must not churn behind the cover).
        showTonight || focusBlocked || deferHeavyLoad
            || focus != nil || previewTrailer != nil
            || heroCandidates.count < 2
            || !store.settings.showHeroBanner
    }

    /// Changes whenever My List / continue-watching / profile
    /// change, so local rows refresh without refetching
    /// catalogs. Identity + progress, not just counts: the
    /// old count-only signature missed a swapped title, a
    /// progress update at the same count (Trakt/Infuse pull),
    /// and collection contents changing in place.
    private var localRowsSignature: String {
        let profile = store.activeProfile
        var hasher = Hasher()
        hasher.combine(store.activeProfileID)
        hasher.combine(profile.isKidsProfile)
        hasher.combine(profile.hiddenContinue)
        for item in profile.continueItems {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
            hasher.combine(Int(item.progress * 1000))
            hasher.combine(Int(item.updatedAt))
        }
        for item in profile.library {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
            hasher.combine(Int(
                (profile.progress[item.metaID] ?? 0) * 1000))
        }
        for item in profile.watchlist {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
        }
        // Watched/history drive next-episode continuation:
        // finishing E2 must rebuild the row even though
        // continueItems only lost an entry.
        hasher.combine(profile.watchedVideoIDs.count)
        hasher.combine(profile.watchedVideoIDs.last)
        hasher.combine(profile.watchHistory.count)
        hasher.combine(profile.watchHistory.last?.videoID)
        hasher.combine(Int(
            profile.watchHistory.last?.date ?? 0))
        for collection in profile.collections {
            hasher.combine(collection.id)
            hasher.combine(collection.name)
            for item in collection.items {
                hasher.combine(item.type)
                hasher.combine(item.metaID)
            }
        }
        return String(hasher.finalize())
    }

    /// Reload catalogs when add-ons are added/removed/ENABLED
    /// or DISABLED (the old signature only watched manifest
    /// URLs, so toggling an add-on never regenerated Home
    /// rows), when the row configuration changes, on profile
    /// switch, and on explicit retry. Catalog descriptors and
    /// row targets are included: a manifest refresh changing
    /// catalog ids/extras at the same count, or a row retargeted
    /// to another catalog under the same row id, used to leave
    /// stale rows loaded.
    private var catalogLoadSignature: String {
        var hasher = Hasher()
        for addon in store.addons {
            hasher.combine(addon.manifestURL)
            hasher.combine(addon.isEnabled)
            hasher.combine(addon.manifest.id)
            hasher.combine(addon.manifest.name)
            for catalog in addon.manifest.catalogs ?? [] {
                hasher.combine(catalog.type)
                hasher.combine(catalog.id)
                hasher.combine(catalog.name ?? "")
                for extra in catalog.extra ?? [] {
                    hasher.combine(extra.name)
                    hasher.combine(extra.isRequired ?? false)
                    for option in extra.options ?? [] {
                        hasher.combine(option)
                    }
                }
            }
        }
        hasher.combine(store.activeProfileID)
        hasher.combine(reloadToken)
        // Language: catalogs are fetched in the UI language,
        // so switching it must refetch. Kids flag/limit:
        // toggling kids on the same profile must refilter.
        hasher.combine(store.settings.language.rawValue)
        hasher.combine(store.activeProfile.isKidsProfile)
        hasher.combine(store.settings.kidsMaxCertification.rawValue)
        hasher.combine(deferHeavyLoad)
        hasher.combine(store.settings.showSmartTopRatedRow)
        hasher.combine(store.settings.showSmartUnwatchedRow)
        hasher.combine(store.settings.showSmartNewThisWeekRow)
        for row in store.settings.homeRows {
            hasher.combine(row.id)
            hasher.combine(row.isHidden)
            hasher.combine(row.kind.rawValue)
            hasher.combine(row.title)
            hasher.combine(row.addonManifestURL ?? "")
            hasher.combine(row.catalogType ?? "")
            hasher.combine(row.catalogID ?? "")
            hasher.combine(row.collectionID ?? "")
        }
        return String(hasher.finalize())
    }

    /// Build 64: «حذف العمل» from an أكمل المشاهدة
    /// long-press already hid the title in the store;
    /// land focus on the neighbouring card (next, else
    /// previous, else the banner) once the context menu
    /// has dismissed and the row has reloaded, instead of
    /// stranding focus on the removed card. Only moves
    /// focus if it is still on the removed card / lost.
    private func continueRemoved(_ meta: MetaPreview) {
        let row = continueRow
        let items = row?.items ?? []
        let index = items.firstIndex {
            $0.typeScopedID == meta.typeScopedID
        } ?? 0
        let remaining = items.filter {
            $0.typeScopedID != meta.typeScopedID
        }
        let removedFocus = row.map {
            HomeFocus.poster(rowID: $0.id,
                             itemID: meta.typeScopedID)
        }
        let target: HomeFocus?
        if let row, !remaining.isEmpty {
            let neighbour = remaining[
                min(index, remaining.count - 1)]
            target = .poster(rowID: row.id,
                             itemID: neighbour.typeScopedID)
        } else if displayedHero != nil {
            target = .banner
        } else {
            target = .tonight
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4) {
            guard focus == removedFocus || focus == nil
            else { return }
            focus = target
        }
    }

    /// Build 63: open a row's «أعمال أكثر» grid with its
    /// full list (shown posters + additional works).
    private func openMore(
        _ row: DisplayRow,
        kind: MoreRowSelection.Kind = .detail) {
        selectedMoreRow = MoreRowSelection(
            id: row.id, title: row.title,
            items: row.gridItems, kind: kind)
    }

    private func moreGridSelect(
        _ kind: MoreRowSelection.Kind)
        -> ((MetaPreview) -> Void)? {
        switch kind {
        case .detail:
            return nil
        case .continuePlay:
            return { meta in continuePlayMeta = meta }
        case .collection:
            return { meta in
                selectedFranchise = tmdbFranchises.first {
                    "collection:\($0.id)" == meta.id
                }
            }
        }
    }

    /// Build 64: the row holding focus paints above its
    /// neighbouring rows (banner zIndex 0, rows 1), so a
    /// trailer-expanded / focus-scaled card is never
    /// covered by the row above or below it.
    private func homeRowZIndex(_ rowID: String) -> Double {
        switch focus {
        case .poster(let focusedRowID, _),
             .more(let focusedRowID):
            return focusedRowID == rowID ? 2 : 1
        default:
            return 1
        }
    }

    private var platformRowZIndex: Double {
        if case .platform = focus { return 2 }
        return 1
    }

    private var homeRootContent: some View {
        // on every focus move, so nothing here may scan.
        let continueRow = self.continueRow
        let trendingRows = self.trendingRows
        let franchiseRow = self.franchiseRow
        let britishRow = self.britishRow
        let oscarRow = self.oscarRow
        let emmyRow = self.emmyRow
        let displayRows = self.displayRows
        let platformCollections = self.platformCollections
        let hero = displayedHero
        return Group {
            if store.enabledAddons.isEmpty {
                onboardingCard
                    .padding(.leading, leadingChromeInset)
                    .padding(.top, 60)
                    .padding(.bottom, 60)
            } else {
                ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 36) {
                        if let hero {
                            heroBanner(hero)
                                .id("wamdaHero")
                                .zIndex(0)
                        }
                        if displayRows.isEmpty
                            && trendingRows.isEmpty
                            && continueRow == nil
                            && franchiseRow == nil
                            && britishRow == nil
                            && oscarRow == nil
                            && emmyRow == nil
                            && platformCollections.isEmpty {
                            // No rows yet (loading) or none at
                            // all: Tonight stays reachable at
                            // the top instead of vanishing.
                            tonightButton
                        }
                        // أكمل المشاهدة, above rows 1-8,
                        // directly under the full-screen
                        // banner; rows 1-7 follow below it.
                        // Omitted entirely when nothing is
                        // in progress.
                        if let continueRow {
                            HomePosterRow(
                                rowID: continueRow.id,
                                title: continueRow.title,
                                items: continueRow.items,
                                progressByItemID:
                                    continueProgress,
                                continueDetails:
                                    continueDetails,
                                wideCards: true,
                                focus: $focus,
                                onSelect: { meta in
                                    continuePlayMeta = meta
                                },
                                onMore: {
                                    openMore(continueRow,
                                             kind: .continuePlay)
                                },
                                onOpenDetail: { meta in
                                    continueDetailMeta = meta
                                },
                                onContinueRemoved: { meta in
                                    continueRemoved(meta)
                                })
                            .id(continueRow.id)
                            .zIndex(homeRowZIndex(
                                        continueRow.id))
                        }
                        // مسلسلات ترند في المنصات then ترند
                        // الأفلام (TMDB trending), directly
                        // under أكمل المشاهدة — or directly
                        // under the banner when nothing is in
                        // progress. Same HomePosterRow/focus
                        // as every row, so banner sync and
                        // up/down navigation just work; an
                        // empty side renders nothing at all.
                        ForEach(trendingRows) { row in
                            HomePosterRow(
                                rowID: row.id,
                                title: row.title,
                                items: row.items,
                                award: HomeView
                                    .awardBadge(
                                        forRowTitle: row.title),
                                focus: $focus,
                                onMore: {
                                    openMore(row)
                                })
                            .id(row.id)
                            .zIndex(homeRowZIndex(row.id))
                        }
                        // «السلاسل» then «أعمال بريطانية»
                        // (build 54), under trending.
                        if let franchiseRow {
                            HomePosterRow(
                                rowID: franchiseRow.id,
                                title: franchiseRow.title,
                                items: franchiseRow.items,
                                focus: $focus,
                                onSelect: { meta in
                                    selectedFranchise =
                                        tmdbFranchises.first {
                                            "collection:\($0.id)"
                                                == meta.id
                                        }
                                },
                                onMore: {
                                    openMore(franchiseRow,
                                             kind: .collection)
                                })
                            .id(franchiseRow.id)
                            .zIndex(homeRowZIndex(
                                        franchiseRow.id))
                        }
                        if let britishRow {
                            HomePosterRow(
                                rowID: britishRow.id,
                                title: britishRow.title,
                                items: britishRow.items,
                                focus: $focus,
                                onMore: {
                                    openMore(britishRow)
                                })
                            .id(britishRow.id)
                            .zIndex(homeRowZIndex(
                                        britishRow.id))
                        }
                        // Build 63: «أفلام أوسكارية» then
                        // «مسلسلات إيمي» (actual top-category
                        // winners only), under the other TMDB
                        // rows, before curated rows 1-7.
                        if let oscarRow {
                            HomePosterRow(
                                rowID: oscarRow.id,
                                title: oscarRow.title,
                                items: oscarRow.items,
                                award: oscarRow.award,
                                focus: $focus,
                                onMore: {
                                    openMore(oscarRow)
                                })
                            .id(oscarRow.id)
                            .zIndex(homeRowZIndex(
                                        oscarRow.id))
                        }
                        if let emmyRow {
                            HomePosterRow(
                                rowID: emmyRow.id,
                                title: emmyRow.title,
                                items: emmyRow.items,
                                award: emmyRow.award,
                                focus: $focus,
                                onMore: {
                                    openMore(emmyRow)
                                })
                            .id(emmyRow.id)
                            .zIndex(homeRowZIndex(
                                        emmyRow.id))
                        }
                        // Rows 1-7, fixed order, below أكمل
                        // المشاهدة and the trending rows, at their
                        // natural layout positions under the
                        // banner — no negative padding and no
                        // artwork overflow (round 10).
                        // Banner-down materializes the first
                        // row via its scroll-and-retry.
                        ForEach(displayRows) { row in
                            HomePosterRow(
                                rowID: row.id,
                                title: row.title,
                                items: row.items,
                                ranked: row.ranked,
                                award: row.award ?? HomeView
                                    .awardBadge(
                                        forRowTitle: row.title),
                                focus: $focus,
                                onMore: {
                                    openMore(row)
                                })
                            .id(row.id)
                            .zIndex(homeRowZIndex(row.id))
                        }
                        // Row 8: streaming-platform
                        // collections.
                        if !platformCollections.isEmpty {
                            platformRow
                                .zIndex(platformRowZIndex)
                        }
                        if !displayRows.isEmpty
                            || !trendingRows.isEmpty
                            || continueRow != nil
                            || franchiseRow != nil
                            || britishRow != nil
                            || oscarRow != nil
                            || emmyRow != nil
                            || !platformCollections.isEmpty {
                            // Below row 8, never between the
                            // banner and the first posters:
                            // banner-down goes straight to
                            // the first poster, and the 1-8
                            // order stays uninterrupted.
                            tonightButton
                        }
                        if let loadError, displayRows.isEmpty,
                           trendingRows.isEmpty,
                           continueRow == nil,
                           platformCollections.isEmpty {
                            Text(loadError)
                                .font(WamdaTypography.font(
                                    store.settings, size: 27))
                                .foregroundColor(.red)
                                .lineLimit(3)
                                .padding(.leading,
                                         90 + leadingChromeInset)
                                .padding(.trailing, 90)
                        }
                        if isLoadingCatalogs && rowItems.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 60)
                        } else if catalogsLoadedOnce
                            && displayRows.isEmpty
                            && trendingRows.isEmpty
                            && continueRow == nil
                            && franchiseRow == nil
                            && britishRow == nil
                            && oscarRow == nil
                            && emmyRow == nil
                            && platformCollections.isEmpty
                            && recommendations.isEmpty {
                            emptyCatalogState
                        }
                    }
                    // No banner (loading / banner off / no
                    // worthy candidate): keep Tonight and the
                    // rows clear of the top chrome (60 margin
                    // + 76 bar + 32 gap; beside the sidebar
                    // only the 60 top margin applies).
                    .padding(.top, hero == nil
                             ? noHeroTopPadding : 0)
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Scroll offset for the chrome fade:
                    // content minY goes negative as Home
                    // scrolls past the banner.
                    .background(GeometryReader { geo in
                        // Quantized to the fade thresholds:
                        // the raw offset changed the
                        // preference (and re-ran the chrome
                        // update) on every scroll frame.
                        let minY = geo.frame(
                            in: .named("wamdaHomeScroll")).minY
                        Color.clear.preference(
                            key: HomeScrollOffsetKey.self,
                            value: minY < -520 ? -521
                                : (minY > -300 ? 0 : -400))
                    })
                }
                .coordinateSpace(name: "wamdaHomeScroll")
                .onPreferenceChange(HomeScrollOffsetKey.self) {
                    updateChromeFaded(scrollOffset: $0)
                }
                // Banner artwork runs edge-to-edge under the
                // chrome; rows/text carry their own insets.
                .ignoresSafeArea()
                // tvOS only scrolls far enough to show the focused
                // frame, which left the title above the screen.
                .onChange(of: focus) { _, value in
                    guard value == .banner else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.25)) {
                            scrollProxy.scrollTo("wamdaHero",
                                                 anchor: .top)
                        }
                    }
                }
                .onChange(of: scrollToRowToken) { _, _ in
                    // Banner-down retry: materialize the
                    // first row before re-assigning focus.
                    if let scrollToRowID {
                        withAnimation(.easeOut(duration: 0.25)) {
                            scrollProxy.scrollTo(
                                scrollToRowID, anchor: .top)
                        }
                    }
                }
                }
            }
        }
        // Round 11: registered HERE, outside every lazy
        // container, so the push always resolves. Titles
        // inside push DetailView via RootView's
        // MetaPreview destination; Menu pops back and
        // Home focus state still points at the tile.
        .navigationDestination(
            item: $selectedPlatform) { platform in
            PlatformPageView(platform: platform)
        }
        .navigationDestination(
            item: $continuePlayMeta) { meta in
            DetailView(preview: meta,
                       autoPlayFromContinue: true)
        }
        // Build 64: «صفحة العمل» from the أكمل المشاهدة
        // long-press — the work page, no autoplay.
        .navigationDestination(
            item: $continueDetailMeta) { meta in
            DetailView(preview: meta)
        }
        .navigationDestination(
            item: $selectedFranchise) { franchise in
            PlatformPageView(platform: PlatformCollection(
                id: "collection:" + franchise.id,
                name: franchise.name,
                series: [], movies: franchise.parts,
                detected: true, fromTMDB: true))
        }
        // Build 63: «أعمال أكثر» grid, registered here
        // outside the lazy rows like the platform and
        // franchise pushes. Grid presses mirror the row:
        // Continue plays, collections open their page,
        // everything else opens the work page (handled
        // inside HomeMorePageView when onSelect is nil).
        .navigationDestination(
            item: $selectedMoreRow) { selection in
            HomeMorePageView(
                title: selection.title,
                items: selection.items,
                onSelect: moreGridSelect(selection.kind),
                isContinueWatching:
                    selection.kind == .continuePlay)
        }
        .background(ambientBackground)
    }

    var body: some View {
        // Resolve once per body pass from caches; body runs
        return AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(AnyView(homeRootContent
        .task(id: catalogLoadSignature) {
            await homeBodyHandler1()
        }
        .task(id: localRowsSignature) {
            loadLocalRows()
        }
        // TMDB platforms + banner pool (items 11/12);
        // signature covers language/profile/kids and the
        // splash deferral. Cached 6 h in memory.
        .task(id: tmdbLoadSignature) {
            await loadTMDBHomeContent()
        }
        // Weekly trending on its own 75-minute cadence
        // (build 43), independent of the load above; the
        // age gate inside makes restarts harmless.
        .task(id: tmdbLoadSignature) {
            await trendingRefreshLoop()
        }
        // Clearlogo for the title now on the banner
        // (and record it as seen for the next launch —
        // the task also runs for the first title, which
        // onChange alone would miss).
        )
        .task(id: displayedHero?.typeScopedID) {
            await homeBodyHandler2()
        }
        .task(id: listLocalizationSignature) {
            await localizeListRows()
        }
        .task(id: "\(rotationPaused)|\(heroManualToken)") {
            await homeBodyHandler3()
        }
        .task(id: deferHeavyLoad) {
            await homeBodyHandler4()
        }
        )
        .onAppear {
            homeBodyHandler5()
        }
        )
        .onChange(of: rowItems) { oldItems, newItems in
            homeRowItemsChanged(oldItems: oldItems, newItems: newItems)
        }
        .onChange(of: recommendations) { _, _ in
            scheduleCuratedRefresh()
        }
        .onChange(of: platformExtraItems) { _, _ in
            scheduleCuratedRefresh()
        }
        // Row hide/show (incl. أكمل المشاهدة) while Home
        // stays alive under Settings: refresh now instead
        // of waiting for a catalog reload that may be
        // throttled/superseded.
        .onChange(of: store.settings.homeRows) { _, _ in
            refreshVisibleRows()
            loadLocalRows()
        }
        )
        .onChange(of: store.settings.language) { _, _ in
            homeBodyHandler6()
        }
        .onChange(of: store.enabledAddons.isEmpty) { _, empty in
            homeEnabledAddonsChanged(empty: empty)
        }
        )
        .onChange(of: store.activeProfileID) { _, _ in
            homeBodyHandler7()
        }
        )
        .onChange(of: store.activeProfile.isKidsProfile) { _, _ in
            homeBodyHandler8()
        }
        .onChange(of: store.settings.kidsMaxCertification) { _, _ in
            refreshRowsNow()
        }
        .onDisappear {
            homeDisappeared()
        }
        )
        .onChange(of: focus) { _, newFocus in
            homeFocusChanged(newFocus: newFocus)
        }
        .onChange(of: displayedHero?.typeScopedID) { _, _ in
            homeBodyHandler10()
        }
        )
        .onChange(of: catalogsLoadedOnce) { _, _ in
            postHomeLaunchReadyIfNeeded()
            claimInitialFocusIfNeeded()
        }
        .onChange(of: displayedHero?.typeScopedID) { _, _ in
            postHomeLaunchReadyIfNeeded()
        }
        .onChange(of: displayRows.count) { _, _ in
            claimInitialFocusIfNeeded()
        }
        )
        .onReceive(resignHomeFocusPublisher) { _ in
            homeResignFocus()
        }
        )
        .onChange(of: focusBlocked) { _, blocked in
            homeFocusBlockedChanged(blocked: blocked)
        }
        )
        .onReceive(focusHomeBannerPublisher) { _ in
            homeFocusBanner()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaHoldVerticalStep)) { note in
            guard let box = note.object
                    as? HoldVerticalStepBox else { return }
            homeHoldVerticalStep(box)
        }
        )
        // Build 43: tonight is a full-screen cover (not a
        // sheet), with its own NavigationStack inside; the
        // work page pushes within tonight, never onto Home.
        .fullScreenCover(isPresented: $showTonight) {
            TonightView(onClose: { showTonight = false })
                .environmentObject(store)
        }
        )
        .onChange(of: showTonight) { _, shown in
            homeShowTonightChanged(shown: shown)
        }
        .onChange(of: scenePhase) { _, phase in
            // Foreground return: age-gated trending check
            // (no fetch unless a side is 75+ min old).
            if phase == .active {
                Task { await refreshTrendingIfStale() }
            }
        }
        )
        )
    }

    // Opaque wrappers splitting body's modifier chain so the
    // type-checker can finish (round 9 chain outgrew it).


    private var resignHomeFocusPublisher:
        NotificationCenter.Publisher {
        NotificationCenter.default.publisher(
            for: .wamdaResignHomeFocus)
    }
    private var focusHomeBannerPublisher:
        NotificationCenter.Publisher {
        NotificationCenter.default.publisher(
            for: .wamdaFocusHomeBanner)
    }
    /// Build 50: vertical hold stepping via Home's own
    /// focus state. Assigning the next row's poster
    /// focus forces SwiftUI to instantiate that lazy
    /// row and scroll to it — the geometric step could
    /// never see rows below the fold.
    private func homeHoldVerticalStep(
        _ box: HoldVerticalStepBox) {
        guard homeVisible, !showTonight else { return }
        let rows = posterRows
        switch focus {
        case .banner:
            guard box.direction > 0,
                  let first = rows.first,
                  let item = first.items.first
            else { return }
            scrollToRowID = first.id
            scrollToRowToken += 1
            focus = .poster(rowID: first.id,
                            itemID: item.typeScopedID)
            box.handled = true
        case .poster(let rowID, let itemID):
            guard let rowIndex = rows.firstIndex(
                    where: { $0.id == rowID })
            else { return }
            let targetIndex = rowIndex + box.direction
            if targetIndex < 0 {
                // Above first row: back to banner.
                focus = .banner
                box.handled = true
                return
            }
            guard targetIndex < rows.count else {
                // Last row: handled (no wrap); geometric
                // fallback may still reach platform/
                // tonight below.
                return
            }
            let column = rows[rowIndex].items
                .firstIndex {
                    $0.typeScopedID == itemID
                } ?? 0
            let target = rows[targetIndex]
            guard !target.items.isEmpty else { return }
            let item = target.items[
                min(column, target.items.count - 1)]
            scrollToRowID = target.id
            scrollToRowToken += 1
            focus = .poster(rowID: target.id,
                            itemID: item.typeScopedID)
            box.handled = true
        case .more(let rowID):
            // Build 63: vertical hold from «أعمال أكثر»
            // steps to the same stop on the next row, so
            // the column the user is in never changes
            // under a hold.
            guard let rowIndex = rows.firstIndex(
                    where: { $0.id == rowID })
            else { return }
            let targetIndex = rowIndex + box.direction
            if targetIndex < 0 {
                focus = .banner
                box.handled = true
                return
            }
            guard targetIndex < rows.count else { return }
            let target = rows[targetIndex]
            scrollToRowID = target.id
            scrollToRowToken += 1
            focus = .more(rowID: target.id)
            box.handled = true
        default:
            return
        }
    }
    private func homeResignFocus() {
        chromeOwnsFocus = true
        if focus != nil { focus = nil }
    }
    private func homeFocusBanner() {
        pendingForcedFocus = true
        claimInitialFocusIfNeeded()
    }
    private func homeRowItemsChanged(oldItems: [String: [MetaPreview]], newItems: [String: [MetaPreview]]) {            // Local-row writes (Continue/My List) do not
            // change the catalog pool; only catalog arrivals
            // schedule the (debounced) recompute.
            let catalogIDs = Set(visibleRows
                .filter { $0.kind == .catalog }.map(\.id))
            let catalogChanged = catalogIDs.contains {
                oldItems[$0] != newItems[$0]
            }
            if catalogChanged {
                scheduleCuratedRefresh()
            } else {
                refreshContinueCache()
            }
            }

    private func homeEnabledAddonsChanged(empty: Bool) {            refreshVisibleRows()
            if empty {
                // Last add-on disabled/removed: onboarding is
                // the only focusable stop; claim it instead
                // of leaving focus on a vanished poster.
                curatedRefreshTask?.cancel()
                cachedDisplayRows = []
                cachedPlatforms = []
                cachedHeroCandidates = []
                tmdbHeroItems = []
                refreshContinueCache()
                if homeVisible, !focusBlocked,
                   !chromeOwnsFocus {
                    focus = .onboarding
                }
            }
            }

    private func homeDisappeared() {
            homeBodyHandler9()
            }

    private func homeFocusChanged(newFocus: HomeFocus?) {            if let newFocus {
                // Banner sync: pin the focused poster's
                // title; banner focus keeps the pin.
                if let item = posterItem(for: newFocus) {
                    // Collection cards never pin the banner
                    // (watch pill would open a non-title).
                    if item.type != "collection" {
                        bannerPinnedHero = item
                    }
                    updateAmbient(for: item)
                } else if newFocus == .banner,
                          let hero = displayedHero {
                    updateAmbient(for: hero)
                }
                let wasChromeOwned = chromeOwnsFocus
                chromeOwnsFocus = false
                lastHomeFocus = newFocus
                // Only resign chrome on the handoff, not every
                // arrow: repeated posts could eat a left press.
                if wasChromeOwned {
                    NotificationCenter.default.post(
                        name: .wamdaHomeClaimedFocus, object: nil)
                }
                updateChromeFaded(for: newFocus)
            } else {
                // Focus left Home (chrome): unpin so the
                // banner rotation resumes.
                bannerPinnedHero = nil
                scheduleFocusWatchdog()
            }
            // Deferred trending publish lands once focus is
            // out of the trending rows.
            flushPendingTrending()
            if newFocus == .banner {
                // Resting on the banner previews its trailer.
                if let hero = displayedHero {
                    schedulePreview(for: hero)
                }
            } else {
                stopPreview()
            }
            }

    /// Ambient wash follows the focused poster (build
    /// 54). Cached colour applies immediately; a miss
    /// debounces 0.18 s (sweeping a row extracts only
    /// where the cursor rests) and loads through the
    /// shared artwork cache at 200px. The wash itself
    /// is a plain gradient — no blur over moving rows.
    private func updateAmbient(for item: MetaPreview) {
        guard let url = item.poster, !url.isEmpty,
              url != ambientURL else { return }
        ambientURL = url
        ambientWork?.cancel()
        if let cached = WorkColorExtractor.cached(for: url) {
            withAnimation(.easeInOut(duration: 0.45)) {
                ambientColor = cached.color
            }
            return
        }
        let work = DispatchWorkItem {
            Task.detached(priority: .utility) {
                let image = await ArtworkImageCache.shared
                    .image(urlString: url, maxPixelSize: 200)
                let value = image.flatMap {
                    WorkColorExtractor.extract(from: $0)
                }
                if let value {
                    WorkColorExtractor.store(value, for: url)
                }
                await MainActor.run {
                    guard ambientURL == url,
                          let value else { return }
                    withAnimation(.easeInOut(duration: 0.45)) {
                        ambientColor = value.color
                    }
                }
            }
        }
        ambientWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.18, execute: work)
    }

    /// Muted ambient wash behind the rows: the focused
    /// poster's colour, dimmed into the theme background
    /// (reference photo). Solid gradient only.
    private var ambientBackground: some View {
        ZStack {
            store.palette.background
            if let ambientColor {
                LinearGradient(
                    colors: [
                        ambientColor.opacity(0.38),
                        ambientColor.opacity(0.16),
                        .clear],
                    startPoint: .top,
                    endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }

    private func homeFocusBlockedChanged(blocked: Bool) {            if !blocked {
                claimInitialFocusIfNeeded()
                if focus == .banner, let hero = displayedHero {
                    schedulePreview(for: hero)
                }
            } else {
                stopPreview()
            }
            }

    private func homeShowTonightChanged(shown: Bool) {
            // Raise tonight-open to the root (AppStore) so
            // RootView stays silent on Back/exit, holds the
            // screensaver, disarms double-back and confines
            // hold-to-scroll while the cover is up.
            store.isTonightOpen = shown
            if shown {
                returningFromTonight = true
                stopPreview()
            } else {
                // Focus restoration: back on the tonight
                // button. Home (and its scroll position) was
                // never destroyed under the cover; only focus
                // needs landing. Deferred past the dismissal
                // transition, and never yanked from chrome.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.35) {
                    if !showTonight, !chromeOwnsFocus,
                       !focusBlocked {
                        focus = .tonight
                    }
                }
            }
            }

    private func homeBodyHandler1() async {
            refreshVisibleRows()
            loadLocalRows()
            guard !deferHeavyLoad else { return }
            await loadCatalogRows()
            }

    private func homeBodyHandler2() async {
            // A poster-synced banner title is not a rotation
            // showing: don't mark it seen or prefetch the
            // rotation's next artwork on every poster move.
            // Its clearlogo still loads for the synced banner.
            if bannerPinnedHero == nil {
                if let hero = displayedHero {
                    recordBannerSeen(hero)
                }
                prefetchNextBannerArtwork()
            }
            await loadHeroLogoIfNeeded()
            }

    private func homeBodyHandler3() async {
            // Rotate the hero every ~6 seconds while focus is
            // outside Home content; the task restarts whenever
            // focus enters/leaves or a manual move resets it.
            guard !rotationPaused else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.8)) {
                    heroIndex += 1
                }
            }
            }

    private func homeBodyHandler4() async {
            guard !deferHeavyLoad else { return }
            // Refresh Trakt progress (incl. Infuse) when entering Home;
            // throttled inside TraktService.
            await store.trakt.pullSync()
            loadLocalRows()
            await loadRecommendations()
            }

    private func homeBodyHandler5() {
            homeVisible = true
            // Local rows first: refreshRowsNow's curated
            // pass reads them, and Continue Watching must
            // be under the banner on the first frame back.
            loadLocalRows()
            refreshRowsNow()
            // Detail-return restore: land back on the exact
            // poster/banner that was opened (focus scrolls
            // the page and the row back to it). Once only —
            // ordinary appears never move focus.
            if awaitingReturn {
                awaitingReturn = false
                if let target = validatedRestoreTarget() {
                    focus = target
                    // Same dropped-assignment hazard as the
                    // launch claim (pop transition settling):
                    // re-assert once if focus fell to nil,
                    // never if the user already moved it.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.3) {
                        // Never yank focus back from chrome
                        // or the launch picker if they claimed
                        // it during the pop transition.
                        if focus == nil, homeVisible,
                           !chromeOwnsFocus, !focusBlocked {
                            focus = validatedRestoreTarget()
                                ?? target
                        }
                    }
                }
            }
            // Returning to Home with add-ons installed but no
            // catalog content (item 18): regenerate the rows
            // instead of sitting on the empty message forever.
            // Throttled so detail-page returns don't refetch.
            if catalogsLoadedOnce, !store.enabledAddons.isEmpty,
               !isLoadingCatalogs,
               visibleRows.contains(where: {
                   $0.kind == .catalog
                       && (rowItems[$0.id] ?? []).isEmpty
               }),
               Date().timeIntervalSince(lastCatalogAttempt) > 30 {
                reloadToken += 1
            }
            if returningFromTonight, !showTonight {
                returningFromTonight = false
                if !chromeOwnsFocus, !focusBlocked {
                    focus = .tonight
                }
            }
            claimInitialFocusIfNeeded()
            }

    private func homeBodyHandler6() {            refreshRowsNow()
            // Recommendations are language-resolved too.
            recommendations = []
            recommendationsLoaded = false
            recommendationsGeneration += 1
            Task { await loadRecommendations() }
            }

    private func homeBodyHandler7() {            // Refilter NOW, not when refetches land: banner,
            // curated/platform rows, continue row and
            // recommendations were built for the previous
            // profile (adult banner/rows sat over a kids
            // profile until catalogs returned).
            heroIndex = 0
            recommendations = []
            recommendationsLoaded = false
            recommendationsGeneration += 1
            platformExtraItems = [:]
            // TMDB content is profile-scoped too (kids
            // profiles must never inherit the adult
            // platform/banner pool); the TMDB task
            // reloads from cache for the new profile.
            tmdbPlatforms = [:]
            tmdbHeroItems = []
            // Trending belongs to the old profile identity;
            // the refresher reloads it for the new one
            // (kids: never).
            tmdbTrendingSeries = []
            tmdbTrendingMovies = []
            pendingTrendingSeries = nil
            pendingTrendingMovies = nil
            pendingTrendingIdentity = nil
            trendingIdentityKey = nil
            returningFromTonight = false
            showTonight = false
            store.isTonightOpen = false
            loadLocalRows()
            refreshRowsNow()
            if let lastHomeFocus,
               validatedRestoreTarget() == nil {
                self.lastHomeFocus = nil
            }
            // New profile gets its own recommendations; the
            // old in-flight load is generation-superseded.
            Task { await loadRecommendations() }
            }

    private func homeBodyHandler8() {            tmdbPlatforms = [:]
            tmdbHeroItems = []
            tmdbTrendingSeries = []
            tmdbTrendingMovies = []
            pendingTrendingSeries = nil
            pendingTrendingMovies = nil
            pendingTrendingIdentity = nil
            trendingIdentityKey = nil
            loadLocalRows()
            refreshRowsNow()
            }

    private func homeBodyHandler9() {
            // Pushed page (or section switch, which destroys
            // this view anyway): remember where focus was.
            homeVisible = false
            awaitingReturn = lastHomeFocus != nil
            // The detail page / next section gets its chrome
            // back; returning to a deep Home row re-fades it
            // via the focus/scroll reports.
            chromeFaded = false
            stopPreview()
            }

    private func homeBodyHandler10() {            // Next launch rotates unseen titles first.
            // Poster-synced titles don't count as shown.
            if bannerPinnedHero == nil,
               let hero = displayedHero {
                recordBannerSeen(hero)
            }
            claimInitialFocusIfNeeded()
            // Hero swapped under a resting banner focus
            // (catalog/recommendation arrival replacing the
            // candidate): the pending preview's guard
            // (displayedHero == scheduled item) then failed
            // and NOTHING rescheduled for the new title, so
            // the trailer preview stayed dead until focus
            // left and returned. Restart the dwell for the
            // title now on the banner.
            if focus == .banner, let hero = displayedHero {
                schedulePreview(for: hero)
            }
            }

    private func homeModifiersA<V: View>(_ content: V)
        -> some View { content }
    private func homeModifiersB<V: View>(_ content: V)
        -> some View { content }

    /// Add-ons exist but no catalog content arrived (item 18):
    /// say so AND offer a focusable retry that rebuilds the
    /// rows from the enabled add-ons, plus a jump to add-on
    /// management. Snowy-glass focus, like everywhere on Home.
    private var emptyCatalogState: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text(store.tr(
                "ما وصل محتوى من إضافاتك بعد. تأكد أن الإضافة مفعّلة، أو جرّب تحديثها من قسم الإضافات.",
                "No content arrived from your add-ons yet. Check the add-on is enabled, or refresh it in the Add-ons section."))
                .font(WamdaTypography.font(
                    store.settings, size: 28))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 24) {
                Button {
                    reloadToken += 1
                } label: {
                    Label(store.tr("إعادة المحاولة", "Retry"),
                          systemImage: "arrow.clockwise")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 34)
                        .padding(.vertical, 16)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06))
                .focused($focus, equals: .retry)
                Button {
                    store.requestedSettingsSection = "addons"
                    store.requestedAppSection = "settings"
                } label: {
                    Label(store.tr("قسم الإضافات", "Add-ons"),
                          systemImage:
                            "puzzlepiece.extension.fill")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 34)
                        .padding(.vertical, 16)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06))
                .focused($focus, equals: .emptyAddons)
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 90 + leadingChromeInset)
        .padding(.trailing, 90)
    }

    /// Row 8: streaming-platform collections. Tiles show
    /// a poster wall behind the centered glowing platform
    /// name; the wall moves ONLY while its tile is focused
    /// (round 10 — every other tile is static, which is
    /// also the perf fix). The row focus-scrolls natively
    /// like every Home row. Pressing a tile PUSHES that
    /// platform's full-screen page on the same navigation
    /// stack as the poster rows (round 10: it used to be a
    /// clipped sheet whose grid stacked vertically), or
    /// the honest no-data explanation for fallback tiles.
    private var platformRow: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(store.tr("مجموعات المنصات",
                          "Streaming Collections"))
                .font(WamdaTypography.font(
                    store.settings,
                    size: WamdaMetrics.rowTitleSize,
                    weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .shadow(color: .black.opacity(0.45),
                        radius: 8, y: 2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                .frame(maxWidth: .infinity,
                       alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(platformCollections) { platform in
                        Button {
                            selectedPlatform = platform
                        } label: {
                            PlatformTile(
                                platform: platform,
                                isTileFocused:
                                    focus == .platform(
                                        id: platform.id))
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.05,
                                glassBorder: false))
                        .focused($focus, equals: .platform(
                            id: platform.id))
                        .accessibilityLabel(platform.name)
                        // Build 64: focused tile above
                        // neighbours (cell-level zIndex).
                        .zIndex(focus == .platform(
                                    id: platform.id)
                                ? 10 : 0)
                    }
                }
                // Build 64: row runs in the UI direction
                // (Arabic: first tile at the physical
                // right); sidebar clearance on the leading
                // end.
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                .padding(.vertical, 18)
            }
            .environment(\.layoutDirection,
                         store.settings.language
                            .layoutDirection)
            .defaultScrollAnchor(.leading)
            .scrollClipDisabled()
            .frame(maxWidth: .infinity)
            .focusSection()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// «وش أشوف الليلة؟» — centered frosted-glass pill, same
    /// glass material as the nav pill/clock. Focus adds
    /// the snowy-glass border/glow + scale (item 8).
    private var tonightButton: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button {
                showTonight = true
            } label: {
                Label(store.tr("وش أشوف الليلة؟", "What Tonight?"),
                      systemImage: "moon.stars.fill")
                    .font(WamdaTypography.font(
                        store.settings, size: 30, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 38)
                    .padding(.vertical, 18)
                    // Solid glass (build 54): no backdrop
                    // blur re-rendered while rows scroll.
                    .wamdaGlassCapsule(
                        focused: focus == .tonight)
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.07, cornerRadius: 999))
            .focused($focus, equals: .tonight)
            Spacer(minLength: 0)
        }
        .padding(.leading, leadingChromeInset)
        .padding(.horizontal, 90)
    }

    /// Fixed banner zones (round 10 rebuild). The banner
    /// is exactly one screen; every zone has a fixed
    /// height, so no title/logo/synopsis can push info
    /// into the nav/clock zone or shift the zones below.
    private enum HeroZone {
        /// Whole banner = one 1080pt screen.
        static let height: CGFloat = 1080
        /// Reserved top zone: nav pill / clock / profile.
        /// Info never enters it; the focusable link frame
        /// starts below it.
        static let chrome: CGFloat = 240
        /// Clearlogo / title-text slot.
        static let logo: CGFloat = 150
        /// One meta line.
        static let meta: CGFloat = 42
        /// Synopsis, max 2 lines (reserved even when a
        /// title has none, so the pill never jumps).
        static let synopsis: CGFloat = 88
        /// Watch pill + indicator row.
        static let actions: CGFloat = 64
        /// Gap under the actions to the screen bottom.
        static let bottom: CGFloat = 84
    }

    /// Full-screen banner (round 10). Two layers:
    ///   * Artwork layer (non-focusable): backdrop +
    ///     trailer + gradients, clipped EXACTLY to the
    ///     1080pt screen bounds. No overflow behind the
    ///     first row (the old 1320 frame zoom-cropped
    ///     16:9 art and cropped/floated heads); at
    ///     1920x1080 the art fills with no crop, and
    ///     top-anchored fill keeps heads in frame for
    ///     non-16:9 fallbacks.
    ///   * Link layer: the fixed-zone info block in the
    ///     lower screen, ONE focusable link starting
    ///     below the chrome zone. Select opens the title,
    ///     left/right switches banner title, up hands
    ///     focus to the nav pill, down to the first
    ///     poster (أكمل المشاهدة when present, else
    ///     row 1). Long-press toggles قائمتي.
    /// Focus scales the info block only — artwork stays
    /// put, no outline anywhere.
    private func heroBanner(_ meta: MetaPreview) -> some View {
        ZStack(alignment: .topLeading) {
            heroArtwork(meta)
            NavigationLink(value: meta) {
                heroInfo(meta)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .bottomLeading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.0, glassBorder: false))
            // Focusable frame BELOW the chrome zone and
            // clear of the overlay sidebar: a frame
            // overlapping the nav pill made the focus
            // engine prefer the huge banner over the pill
            // item to the right (arrows appeared dead).
            .frame(height: HeroZone.height - HeroZone.chrome)
            .padding(.top, HeroZone.chrome)
            .padding(.leading, leadingChromeInset)
            .focused($focus, equals: .banner)
            .onMoveCommand { direction in
                handleHeroMove(direction)
            }
            .contextMenu {
                Button {
                    store.toggleMyList(MediaCollection.Item(
                        metaID: meta.id, type: meta.type,
                        name: meta.name, poster: meta.poster,
                        year: meta.year?.value,
                        rating: meta.imdbRating?.value,
                        imdbID: meta.resolvedIMDbID))
                    loadLocalRows()
                } label: {
                    Label(
                        store.isInMyList(metaID: meta.id)
                            ? store.tr("إزالة من قائمتي",
                                       "Remove from My List")
                            : store.tr("أضف لقائمتي",
                                       "Add to My List"),
                        systemImage: store.isInMyList(metaID: meta.id)
                            ? "bookmark.slash" : "bookmark")
                }
            }
            .accessibilityLabel(meta.name)
        }
        .frame(maxWidth: .infinity)
        // Top-aligned so the taller artwork overflows
        // only downward, into the first row.
        .frame(height: HeroZone.height, alignment: .top)
        // NO .clipped() here (2026-12-26): the artwork
        // extends below the banner frame and fades out
        // into the first poster row, so there is no black
        // gap between banner and posters. Layout height
        // and the focusable frame are unchanged; rows
        // paint above the fade (zIndex 1 vs banner 0).
    }

    /// Banner artwork + readability gradients, clipped to
    /// the screen bounds. Build 47 quality/zoom fix: the
    /// image itself renders in a true 16:9 frame
    /// (1920x1080) at the highest backdrop variant
    /// (TMDB original, decode 3840 like detail/screensaver).
    /// Before, it filled the 1420pt-tall artwork frame
    /// (aspect 1.35 vs backdrop 1.78) so fill-crop zoomed
    /// ~32% into a w1280 source — soft and over-zoomed.
    /// Gradients still extend to artworkHeight so the fade
    /// into the first row is unchanged; below 1080 the
    /// gradient ends in the theme background.
    private func heroArtwork(_ meta: MetaPreview) -> some View {
        let textSideIsRight = store.settings
            .language.layoutDirection == .rightToLeft
        // Artwork runs past the banner's layout height and
        // dissolves into the first poster row (2026-12-26):
        // banner image -> gradual fade -> posters, with no
        // black band in between.
        let artworkHeight = HeroZone.height + 340
        return ZStack(alignment: .top) {
            PosterImage(urlString: ArtworkURL
                            .highestBackdrop(meta.background),
                        title: meta.name, kind: .backdrop,
                        fallbackURLString: meta.poster,
                        qualityOverride: .uhd4k,
                        maxPixelSize: 3840,
                        imageAlignment: .top)
                .frame(maxWidth: .infinity)
                // True 16:9 at 1920 wide: no fill-crop zoom.
                .frame(height: HeroZone.height,
                       alignment: .top)
                // Build 48: the artwork itself dissolves
                // at its bottom edge (the 16:9 frame ended
                // in a hard line over the gradient).
                .mask(LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.72),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom))
                .id(meta.typeScopedID)
                .transition(.opacity)
            if previewItem?.typeScopedID
                == meta.typeScopedID,
               let trailer = previewTrailer,
               let url = trailer.url.flatMap(URL.init(string:)) {
                FocusTrailerPreviewView(
                    url: url,
                    headers: trailer.requestHeaders,
                    mode: store.settings.focusPreviewMode,
                    onFailure: {
                        if previewTrailer?.url == trailer.url {
                            stopPreview()
                        }
                    })
                    .frame(maxWidth: .infinity)
                    .frame(height: HeroZone.height,
                           alignment: .top)
                    .mask(LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.72),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom))
                    .transition(.opacity)
            }
            // Vertical readability gradient: light top dim
            // so the glass nav pill/clock stay legible over
            // bright art, deepening over the info zones.
            // Build 64 (smooth banner -> أكمل المشاهدة, no
            // black line): both gradients now FADE OUT
            // over the overflow below the 1080 banner
            // (mask black to 0.76 = 1080/1420, clear at
            // the bottom) instead of ending in a solid
            // rectangle. The solid theme-background bottom
            // edge covered the ambient wash behind the
            // rows and stopped dead at artworkHeight,
            // which read as a hard dark line across the
            // first row; the text-side black gradient had
            // the same hard bottom edge at full strength.
            // Above 1080 the mask is opaque, so banner
            // readability is unchanged.
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.38),
                          location: 0),
                    .init(color: Color.black.opacity(0.08),
                          location: 0.14),
                    .init(color: Color.black.opacity(0.20),
                          location: 0.36),
                    .init(color: store.palette.background
                            .opacity(0.42), location: 0.58),
                    .init(color: store.palette.background
                            .opacity(0.88), location: 0.76),
                    .init(color: store.palette.background
                            .opacity(0.97), location: 0.90),
                    .init(color: store.palette.background,
                          location: 1),
                ],
                startPoint: .top, endPoint: .bottom)
                .frame(height: artworkHeight)
                .mask(LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.76),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom))
            // Text-side dimming: strongest behind the info
            // block (physical right in Arabic RTL, left in
            // LTR — computed physically, gradient points do
            // not flip reliably with layout direction),
            // fading out before the far side so the artwork
            // still shows.
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.72),
                          location: 0),
                    .init(color: Color.black.opacity(0.45),
                          location: 0.42),
                    .init(color: .clear, location: 0.78),
                ],
                startPoint: UnitPoint(
                    x: textSideIsRight ? 1 : 0, y: 0.5),
                endPoint: UnitPoint(
                    x: textSideIsRight ? 0 : 1, y: 0.5))
                .frame(height: artworkHeight)
                // Build 64: same bottom fade as the
                // vertical gradient — no hard black edge
                // under the banner (see above).
                .mask(LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.76),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom))
        }
        .frame(maxWidth: .infinity)
        .frame(height: artworkHeight)
        .clipped()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.8),
                   value: meta.typeScopedID)
    }

    /// Warm the artwork cache for the NEXT banner title
    /// (rotation/manual move), at the same capped size the
    /// banner renders, so the crossfade never waits on a
    /// download/decode. Fire-and-forget; the cache
    /// de-duplicates in-flight requests.
    private func prefetchNextBannerArtwork() {
        let candidates = heroCandidates
        guard candidates.count > 1 else { return }
        let next = candidates[
            (currentHeroIndex + 1) % candidates.count]
        guard let url = ArtworkURL.highestBackdrop(
            next.background ?? next.poster),
              !url.isEmpty else { return }
        Task.detached(priority: .utility) {
            _ = await ArtworkImageCache.shared.image(
                urlString: url, maxPixelSize: 3840)
        }
    }

    /// Hero text sizes, capped at an effective 130% text
    /// scale: at the 200% setting the uncapped meta/
    /// synopsis/action stack outgrew the height-capped
    /// block and overflowed upward into the nav/clock.
    private func heroTextSize(_ base: CGFloat) -> CGFloat {
        base * min(1, 1.3 / max(store.settings.textScale,
                                0.01))
    }

    /// Banner info in fixed reserved zones (round 10):
    /// clearlogo/title slot, meta line, synopsis (max 2
    /// lines), watch pill — each a fixed height, the
    /// whole block bottom-anchored inside the link frame
    /// (which itself starts below the chrome zone), so
    /// the block top sits ~y=610 at every text scale:
    /// far below the nav pill/clock, and identical for
    /// every title (no jumping between rotations). Long
    /// titles/logos/synopses shrink inside their zone.
    private func heroInfo(_ meta: MetaPreview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heroTitle(meta)
            heroMetaLine(meta)
                .font(WamdaTypography.font(
                    store.settings, size: heroTextSize(27),
                    weight: .semibold))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .multilineTextAlignment(.leading)
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
                .frame(width: 980,
                       height: HeroZone.meta,
                       alignment: .leading)
            heroSynopsis(meta)
            heroActions(meta)
            // Build 54: position dots centred UNDER the
            // banner actions; left/right while resting on
            // «شاهد الآن» (the banner link) moves them.
            bannerIndicator
                .frame(maxWidth: .infinity,
                       alignment: .center)
        }
        // Leading chrome inset is already on the link
        // frame itself; adding it here too would
        // double-shift the title past the sidebar.
        .padding(.leading, 90)
        .padding(.trailing, 90)
        .padding(.bottom, HeroZone.bottom)
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .id(meta.typeScopedID)
        .transition(.opacity)
        .scaleEffect(focus == .banner ? 1.02 : 1.0,
                     anchor: .bottomLeading)
        .animation(.easeOut(duration: 0.2), value: focus)
        .animation(.easeInOut(duration: 0.8),
                   value: meta.typeScopedID)
    }

    /// Synopsis zone: fixed height, max 2 lines, reserved
    /// even when the title has no synopsis so the watch
    /// pill below never moves between titles.
    @ViewBuilder
    private func heroSynopsis(_ meta: MetaPreview) -> some View {
        let description = meta.description?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if let description, !description.isEmpty {
                Text(description)
                    .font(WamdaTypography.font(
                        store.settings,
                        size: heroTextSize(27)))
                    .lineSpacing(4)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .foregroundColor(
                        Color.white.opacity(0.88))
                    .multilineTextAlignment(.leading)
            } else {
                Color.clear
            }
        }
        .frame(width: 880, height: HeroZone.synopsis,
               alignment: .topLeading)
        .clipped()
    }

    /// Watch pill + قائمتي state + position indicator,
    /// in its fixed-height zone.
    private func heroActions(_ meta: MetaPreview) -> some View {
        HStack(spacing: 24) {
            Label(heroActionLabel(meta),
                  systemImage: "play.fill")
                .font(WamdaTypography.font(
                    store.settings,
                    size: heroTextSize(26),
                    weight: .bold))
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
                // Build 54: same glass capsule as the top
                // bar (shared style, no backdrop blur).
                .wamdaGlassCapsule(focused: focus == .banner)
            if store.isInMyList(metaID: meta.id) {
                Label(store.tr("في قائمتي", "In My List"),
                      systemImage: "bookmark.fill")
                    .font(WamdaTypography.font(
                        store.settings,
                        size: heroTextSize(27),
                        weight: .semibold))
                    .foregroundColor(
                        Color.white.opacity(0.9))
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .frame(height: HeroZone.actions, alignment: .leading)
    }

    /// Clearlogo when the add-on provides one (`logo` on
    /// MetaPreview — catalog items from TMDB/AIOMetadata
    /// carry it; it was simply never rendered), big title
    /// text otherwise and while/if the logo fails to load.
    /// Fixed-height slot either way, so the meta line below
    /// never jumps when the logo lands. SharedClearLogoView
    /// falls back to the text title on a broken logo URL
    /// instead of leaving a blank slot.
    @ViewBuilder
    private func heroTitle(_ meta: MetaPreview) -> some View {
        // Add-on logo first, then the TMDB clearlogo
        // fetched for this title (loadHeroLogoIfNeeded).
        // Build 44, item 2: SharedClearLogoView on the
        // shared LogoArtwork key (w780/800px) — the old
        // AsyncImage w500 load lived in URLSession's
        // cache alone, so a banner logo never warmed
        // the detail page or the player (and vice
        // versa). Sync cache seed: no text flash when
        // the logo is already warm.
        let logoString = (meta.logo
            ?? heroLogoURLs[meta.typeScopedID])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        ZStack(alignment: .bottomLeading) {
            SharedClearLogoView(
                logoURLString: logoString, title: meta.name,
                maxWidth: 680, maxHeight: HeroZone.logo,
                alignment: .bottomLeading,
                shadowRadius: 10, shadowY: 3) {
                heroTitleText(meta)
            }
        }
        .frame(width: 980, height: HeroZone.logo,
               alignment: .bottomLeading)
        .clipped()
        .accessibilityLabel(meta.name)
    }

    private func heroTitleText(_ meta: MetaPreview) -> some View {
        // Auto-shrinking fallback: long titles step down
        // in size, then scale further inside the fixed
        // slot (2 lines max, height-constrained) instead
        // of clipping against the nav/clock above.
        let size: CGFloat = meta.name.count > 30 ? 46
            : (meta.name.count > 18 ? 56 : 68)
        return Text(meta.name)
            .font(WamdaTypography.displayFont(
                store.settings, size: size, weight: .bold))
            .foregroundColor(.white)
            .lineLimit(2)
            .minimumScaleFactor(0.45)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 980, maxHeight: HeroZone.logo,
                   alignment: .bottomLeading)
    }

    /// One ordered meta line, fixed order in both
    /// languages (round 9, item 8):
    /// ★ rating • years • duration • type • genres.
    /// Every part is wrapped in a Unicode bidi isolate
    /// (FSI…PDI) so mixed Arabic/English/number chunks
    /// can never scramble each other's order — the old
    /// plain join read right-to-left in pieces. Rating
    /// source is honest: TMDB for tmdb:-keyed titles
    /// (their vote is TMDB's), IMDb otherwise.
    private func heroMetaLine(_ meta: MetaPreview) -> Text {
        var parts: [String] = []
        var ratingPart: Text?
        if let rating = meta.imdbRating {
            let source = meta.id.hasPrefix("tmdb:")
                ? "TMDB" : "IMDb"
            // Build 42: gold star like the detail page's
            // IMDb mark (IMDbStarRating.imdbYellow), same
            // place in the banner meta line.
            ratingPart = Text("\u{2068}")
                + Text("★ ")
                    .foregroundColor(
                        IMDbStarRating.imdbYellow)
                + Text(String(format: "%.1f",
                              rating.value)
                    + " " + source + "\u{2069}")
        }
        // Years: a range ("2011–2019") when the meta
        // carries one, else the single year.
        if let releaseInfo = meta.releaseInfo?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines),
           releaseInfo.count > 4,
           releaseInfo.first?.isNumber == true {
            parts.append(releaseInfo)
        } else if let year = meta.displayYear,
                  !year.isEmpty {
            parts.append(year)
        }
        if let runtime = meta.runtime?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines),
           !runtime.isEmpty {
            // Bare minutes ("49") get their unit; shaped
            // strings ("49 min", "1h 5m") pass through.
            parts.append(runtime.allSatisfy({ $0.isNumber })
                ? runtime + " " + store.tr("دقيقة", "min")
                : runtime)
        }
        parts.append(
            ["series", "tv", "show"]
                .contains(meta.type.lowercased())
                ? store.tr("مسلسل", "Series")
                : store.tr("فيلم", "Movie"))
        if let genres = meta.genres, !genres.isEmpty {
            parts.append(genres.prefix(3).joined(
                separator: store.settings.language == .arabic
                    ? "، " : ", "))
        }
        let rest = parts
            .map { "\u{2068}\($0)\u{2069}" }
            .joined(separator: "  •  ")
        if let ratingPart {
            return rest.isEmpty
                ? ratingPart
                : ratingPart + Text("  •  " + rest)
        }
        return Text(rest)
    }

    /// «متابعة المشاهدة» with the saved percent when this
    /// banner title is already in progress (the Stremio
    /// continue card's job, folded into the banner pill);
    /// plain «شاهد الآن» otherwise.
    private func heroActionLabel(_ meta: MetaPreview) -> String {
        if let progress = continueProgress[meta.typeScopedID],
           progress > 0, progress < 0.95 {
            let percent = Int((progress * 100).rounded())
            return store.tr("متابعة المشاهدة",
                            "Continue Watching")
                + "  •  \(percent)٪"
        }
        return store.tr("شاهد الآن", "Watch Now")
    }

    /// Banner position dots (build 54): always dots in
    /// one glass capsule centred under the banner, the
    /// active dot elongated — never the numeric capsule
    /// (the pool cap keeps the strip compact). Same
    /// solid glass as the top bar / watch pill.
    @ViewBuilder
    private var bannerIndicator: some View {
        let candidates = heroCandidates
        if candidates.count > 1 {
            HStack(spacing: 7) {
                ForEach(candidates.indices, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(index == currentHeroIndex
                              ? Color.white
                              : Color.white.opacity(0.35))
                        .frame(width: index == currentHeroIndex
                               ? 24 : 8,
                               height: 8)
                }
            }
            // Build 57 (approved mock): dots only,
            // no capsule/outline around them.
            .padding(.vertical, 12)
            .animation(.easeInOut(duration: 0.35),
                       value: currentHeroIndex)
            .accessibilityHidden(true)
        }
    }

    private var currentHeroIndex: Int {
        let candidates = heroCandidates
        guard !candidates.isEmpty else { return 0 }
        return heroIndex % candidates.count
    }

    /// Top inset when no banner is on screen: clear of the
    /// 76-tall top/minimal bar at the 60 top margin (+32 gap),
    /// or just the 60 margin beside the sidebar.
    private var noHeroTopPadding: CGFloat {
        store.settings.navigationStyle == .sidebar ? 60 : 132
    }

    /// Chrome fade from scroll position, with hysteresis so
    /// the bar never flickers at the threshold: fade out
    /// once Home has scrolled well past the banner, back in
    /// near the top. RootView owns the actual opacity (and
    /// never fades while chrome holds focus).
    private func updateChromeFaded(scrollOffset: CGFloat) {
        if scrollOffset < -520 {
            if !chromeFaded { chromeFaded = true }
        } else if scrollOffset > -300 {
            if chromeFaded { chromeFaded = false }
        }
    }

    /// Focus-based backup for the same fade (detail-return
    /// to a deep row, programmatic focus): banner and the
    /// first row keep the chrome, anything deeper fades it.
    private func updateChromeFaded(for target: HomeFocus) {
        switch target {
        case .banner, .onboarding, .retry, .emptyAddons:
            chromeFaded = false
        case .tonight, .platform:
            chromeFaded = true
        case .poster(let rowID, _), .more(let rowID):
            // Continue Watching / row 1 keep the chrome;
            // anything deeper (row 1 under Continue, rows
            // 2-7) fades it.
            let index = posterRows.firstIndex {
                $0.id == rowID
            } ?? 0
            chromeFaded = index >= 1
        }
    }

    /// Focus fell to nil while Home is on screen. If chrome
    /// legitimately took it, the resign notification marks
    /// chromeOwnsFocus within the same runloop and this
    /// does nothing. Otherwise the assignment was dropped
    /// (hero identity change mid-load, lazy-row churn —
    /// the intermittent dead-arrows state): restore the
    /// last Home focus, validated against what is on
    /// screen now. Sheets, the launch picker/splash, and
    /// pushed pages all suppress it.
    private func scheduleFocusWatchdog() {
        focusWatchdogToken += 1
        let token = focusWatchdogToken
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4) {
            guard token == focusWatchdogToken,
                  focus == nil, homeVisible,
                  !chromeOwnsFocus, !focusBlocked,
                  !showTonight, !awaitingReturn
            else { return }
            // Empty-addons onboarding included: excluding it
            // left a dropped onboarding claim stranded.
            if store.enabledAddons.isEmpty {
                focus = .onboarding
                return
            }
            focus = validatedRestoreTarget()
                ?? (displayedHero != nil
                    ? .banner
                    : (firstPosterFocus() ?? .tonight))
        }
    }

    /// RootView holds the picker/Tommy crossfade until
    /// this fires, so an early profile selection cannot
    /// reveal Home before its banner (or settled
    /// fallback) exists and let focus park/scroll to
    /// Continue Watching.
    private func postHomeLaunchReadyIfNeeded() {
        guard displayedHero != nil || catalogsLoadedOnce
                || store.enabledAddons.isEmpty else { return }
        NotificationCenter.default.post(
            name: Notification.Name("wamda.homeLaunchReady"),
            object: nil)
    }

    /// Default focus: launch (or splash finish) lands on the
    /// banner; with no banner, on the first poster; with no
    /// content, on Tonight/retry/onboarding. Claimed once
    /// per launch (RootView's flag) or once per splash, and
    /// never over a restored detail-return position.
    private func claimInitialFocusIfNeeded() {
        guard !focusBlocked, !chromeOwnsFocus,
              pendingForcedFocus || !initialFocusClaimed,
              !awaitingReturn else { return }
        // The system may park focus on Tonight/a local-row
        // poster before catalogs arrive; the launch landing
        // still wins over that placeholder. But once catalogs
        // have settled and focus is somewhere, the user put
        // it there — never yank it to a late banner.
        if focus != nil, catalogsLoadedOnce,
           !pendingForcedFocus {
            initialFocusClaimed = true
            return
        }
        let target: HomeFocus?
        if store.enabledAddons.isEmpty {
            target = .onboarding
        } else if displayedHero != nil {
            target = .banner
        } else if let firstPoster = firstPosterFocus() {
            // Only once catalogs settled, so a late banner
            // still wins the launch landing. (Continue
            // Watching is local and ready earlier, but the
            // banner still owns the launch landing.)
            target = catalogsLoadedOnce ? firstPoster : nil
        } else if catalogsLoadedOnce,
                  let platform = platformCollections.first {
            target = .platform(id: platform.id)
        } else if catalogsLoadedOnce {
            // Retry exists only in the empty state; with
            // recommendations but no rows, Tonight is the
            // stop actually on screen.
            target = emptyCatalogStateVisible
                ? .retry : .tonight
        } else {
            target = nil
        }
        guard let target else {
            // Forced launch landing with no banner yet:
            // keep retrying instead of abandoning the
            // claim to wherever the engine parked.
            if pendingForcedFocus {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) {
                    claimInitialFocusIfNeeded()
                }
            }
            return
        }
        focus = target
        // Verify the claim actually stuck before clearing
        // the pending flags. Assigning FocusState while the
        // splash/picker overlay or RootView's .disabled flip
        // was still settling intermittently dropped the
        // assignment; clearing pendingForcedFocus anyway
        // stranded focus (dead arrows / system-parked spot)
        // with no retry. Retry a bounded number of times
        // while focus is nil or still not on target and the
        // user has not taken over (focus elsewhere after
        // catalogs settled ends the claim, handled above).
        focusClaimAttempts += 1
        let attempt = focusClaimAttempts
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.15) {
            guard attempt == focusClaimAttempts else { return }
            if focus == target {
                initialFocusClaimed = true
                pendingForcedFocus = false
                focusClaimAttempts = 0
            } else if attempt < 10, !focusBlocked,
                      !chromeOwnsFocus {
                claimInitialFocusIfNeeded()
            } else {
                // Give up cleanly: system focus stands, and a
                // later forced claim can still run.
                initialFocusClaimed = true
                pendingForcedFocus = false
                focusClaimAttempts = 0
            }
        }
    }

    /// The empty-catalog state (Retry/Add-ons) is on screen.
    private var emptyCatalogStateVisible: Bool {
        catalogsLoadedOnce
            && !store.enabledAddons.isEmpty
            && displayRows.isEmpty
            && trendingRows.isEmpty
            && continueRow == nil
            && franchiseRow == nil
            && britishRow == nil
            && oscarRow == nil
            && emmyRow == nil
            && platformCollections.isEmpty
            && recommendations.isEmpty
    }

    /// The restore target, validated against what is actually
    /// on screen now (a title removed from قائمتي on its
    /// detail page must not strand focus on a missing poster).
    private func validatedRestoreTarget() -> HomeFocus? {
        // Fallback chain shared by vanished targets.
        func fallback() -> HomeFocus? {
            if store.enabledAddons.isEmpty {
                return .onboarding
            }
            if displayedHero != nil { return .banner }
            if let first = firstPosterFocus() { return first }
            if let platform = platformCollections.first {
                return .platform(id: platform.id)
            }
            return emptyCatalogStateVisible ? .retry : .tonight
        }
        switch lastHomeFocus {
        case .banner:
            return displayedHero != nil
                ? .banner : fallback()
        case .poster(let rowID, let itemID):
            // itemID is type-scoped; a bare id still matches
            // its first title (older restore state).
            let exists = posterRows.contains { row in
                row.id == rowID
                    && row.items.contains {
                        $0.typeScopedID == itemID
                            || $0.id == itemID
                    }
            }
            return exists
                ? .poster(rowID: rowID, itemID: itemID)
                : fallback()
        case .more(let rowID):
            // «أعمال أكثر» restores only while its row is
            // still on screen (returning from its grid).
            return posterRows.contains { $0.id == rowID }
                ? lastHomeFocus : fallback()
        case .platform(let platformID):
            return platformCollections.contains {
                $0.id == platformID
            } ? lastHomeFocus : fallback()
        case .tonight:
            // Tonight renders only in the add-ons branch.
            return store.enabledAddons.isEmpty
                ? .onboarding : .tonight
        case .onboarding:
            return store.enabledAddons.isEmpty
                ? .onboarding : fallback()
        case .retry, .emptyAddons:
            return emptyCatalogStateVisible
                ? lastHomeFocus : fallback()
        case nil:
            return nil
        }
    }

    private func firstPosterFocus() -> HomeFocus? {
        // Continue Watching first when present (banner-down
        // lands there), else row 1.
        guard let firstRow = posterRows.first,
              let firstItem = firstRow.items.first
        else { return nil }
        return .poster(rowID: firstRow.id,
                       itemID: firstItem.typeScopedID)
    }

    /// Remote control of the banner while it holds focus —
    /// every direction is handled, nothing traps:
    /// left/right = previous/next title (mirrored in RTL,
    /// where "next" is leftwards), up = nav pill, down =
    /// first poster (Tonight only when there are no rows).
    /// A manual move resets the rotation timer and restarts
    /// the trailer dwell for the new title.
    private func handleHeroMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .left, .right:
            let candidates = heroCandidates
            guard candidates.count > 1 else { return }
            let isRTL = store.settings.language.layoutDirection
                == .rightToLeft
            let forward = (direction == .left) == isRTL
            let next = (currentHeroIndex
                + (forward ? 1 : candidates.count - 1))
                % candidates.count
            stopPreview()
            bannerPinnedHero = nil
            withAnimation(.easeInOut(duration: 0.5)) {
                heroIndex = next
            }
            heroManualToken += 1
            schedulePreview(for: candidates[next])
        case .up:
            // Resign Home focus before the chrome claims
            // it; two non-nil FocusStates fought and focus
            // snapped back (indicator stuck on الرئيسية).
            chromeOwnsFocus = true
            focus = nil
            NotificationCenter.default.post(
                name: .wamdaFocusChrome, object: nil)
        case .down:
            moveDownFromBanner(attempt: 0)
        @unknown default:
            break
        }
    }

    /// Banner-down, verified: the move command is consumed
    /// by the banner, so a dropped focus assignment (first
    /// row not yet materialized during catalog load) used
    /// to strand the user on the banner with dead Down.
    /// Assign, check it stuck, and on failure scroll the
    /// first row into existence and retry — bounded, and
    /// only while focus is still on the banner or nil, so
    /// a user move in between is never yanked back.
    private func moveDownFromBanner(attempt: Int) {
        let target = firstPosterFocus()
            ?? platformCollections.first.map {
                HomeFocus.platform(id: $0.id)
            }
            ?? .tonight
        if attempt >= 1, let firstRow = posterRows.first {
            scrollToRowID = firstRow.id
            scrollToRowToken += 1
        }
        focus = target
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.18) {
            guard focus == .banner || focus == nil,
                  homeVisible, !chromeOwnsFocus
            else { return }
            if attempt < 4 {
                moveDownFromBanner(attempt: attempt + 1)
            } else if focus != .tonight {
                // Last resort: Tonight is always in the
                // hierarchy, so Down always lands somewhere.
                focus = .tonight
            }
        }
    }

    /// First-run welcome: Wamda ships empty (Origin-style), so the
    /// one thing a new user must do is add an add-on. Big glass card,
    /// numbered steps, and a button that jumps straight to
    /// Settings -> Add-ons with the manifest field ready.
    private var onboardingCard: some View {
        VStack(spacing: 32) {
            ZStack {
                Circle()
                    .fill(store.palette.surface)
                    .frame(width: 150, height: 150)
                Image(systemName: "film")
                    .font(.system(size: 72, weight: .semibold))
                    .foregroundColor(store.palette.secondaryText)
            }
            VStack(spacing: 14) {
                Text(store.tr("أهلًا بك في Wamda",
                              "Welcome to Wamda"))
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 56, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(store.tr(
                    "Wamda يجي فارغ بدون أي محتوى أو مصادر — مثل Stremio Origin. المحتوى يجي من إضافاتك أنت، وبمجرد ما تضيف إضافة بتظهر كتالوجاتها وأفلامها ومسلسلاتها هنا.",
                    "Wamda ships empty with no content or sources — like Stremio Origin. Content comes from your own add-ons; once you add one, its catalogs, movies and shows appear here."))
                    .font(WamdaTypography.font(store.settings,
                                               size: 30))
                    .foregroundColor(store.palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 1080)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 18) {
                onboardingStep(1, store.tr(
                    "انسخ رابط manifest الإضافة من حسابك (ينتهي بـ manifest.json)",
                    "Copy your add-on manifest URL (ends in manifest.json)"))
                onboardingStep(2, store.tr(
                    "الصقه في قسم الإضافات واضغط استيراد",
                    "Paste it in the Add-ons section and tap Import"))
                onboardingStep(3, store.tr(
                    "ارجع للرئيسية وبتشوف المحتوى جاهز",
                    "Come back Home and your content is ready"))
            }
            Button {
                store.requestedSettingsSection = "addons"
                store.requestedAppSection = "settings"
            } label: {
                Label(store.tr("إضافة إضافة", "Add an Add-on"),
                      systemImage: "puzzlepiece.extension.fill")
                    .font(WamdaTypography.font(
                        store.settings, size: 34, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 48)
                    .padding(.vertical, 22)
                    .background(store.palette.surface)
                    .cornerRadius(18)
            }
            .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.06))
            .focused($focus, equals: .onboarding)
            // Native focus: up reaches the nav pill by
            // geometry. The old onMoveCommand swallowed
            // left/right and its chrome claim fought this
            // view's FocusState.
            Text("https://…/manifest.json")
                .font(.system(size: 24, design: .monospaced))
                .foregroundColor(store.palette.secondaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 48)
        .frame(maxWidth: 1380)
        .background(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 36,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.14),
                                lineWidth: 2)))
        .shadow(color: Color.black.opacity(0.4),
                radius: 40, y: 16)
        .padding(.horizontal, 120)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    private func onboardingStep(_ number: Int,
                                _ text: String) -> some View {
        HStack(spacing: 20) {
            Text("\(number)")
                .font(WamdaTypography.font(
                    store.settings, size: 28, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .frame(width: 52, height: 52)
                .background(Circle().fill(store.palette.surface))
            Text(text)
                .font(WamdaTypography.font(store.settings,
                                           size: 30))
                .foregroundColor(store.palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 980, alignment: .leading)
        }
    }

    /// Banner trailer dwell: resting on the banner for the
    /// configured delay (off/1/3/5 s, default 3) plays its
    /// trailer muted over the artwork (add-on direct link,
    /// else iTunes 30-second preview; ytId-only never
    /// previews). No history/Trakt pollution. The lookup
    /// starts only after a 0.6 s focus rest (continuous
    /// scroll protection) and runs during the remaining
    /// wait so playback starts right at the delay; moving
    /// focus cancels both.
    private func schedulePreview(for item: MetaPreview) {
        previewTask?.cancel()
        // Never dwell/play behind the splash or profile
        // picker: the dwell elapsed there and the trailer
        // either played unseen or was stopped on appear
        // with no reschedule. focusBlocked clearing (and
        // the launch focus claim) restarts it.
        guard !focusBlocked, !deferHeavyLoad else { return }
        // Build 48: banner preview also fixed at 3 s.
        guard store.settings.focusPreviewMode != .off
        else {
            // Diagnostic code (build 44): the gate itself
            // blocked the attempt — mode/delay values show
            // why, for the on-screen overlay photograph.
            TrailerService.noteDiag(
                mode: store.settings.focusPreviewMode,
                delay: store.settings.trailerPreviewDelay,
                source: "none", result: "fail=gate")
            stopPreview()
            return
        }
        if previewItem?.typeScopedID == item.typeScopedID,
           previewTrailer != nil {
            return
        }
        stopPreview()
        let delay: TimeInterval = 3
        previewTask = Task { @MainActor in
            // 0.6 s focus-rest gate before fetching.
            let rest = min(0.6, delay)
            try? await Task.sleep(
                nanoseconds: UInt64(rest * 1_000_000_000))
            guard !Task.isCancelled, focus == .banner,
                  displayedHero?.typeScopedID
                    == item.typeScopedID else { return }
            // Banner surface (build 46): official/
            // high-quality add-on trailer only — the
            // iTunes preview plays only inside the
            // contained expanded poster card.
            async let fetchedTrailer = DiscoveryService.directTrailer(
                for: item, store: store, surface: .banner)
            if delay > rest {
                try? await Task.sleep(nanoseconds: UInt64(
                    (delay - rest) * 1_000_000_000))
            }
            guard !Task.isCancelled,
                  let trailer = await fetchedTrailer else { return }
            // Still resting on this exact banner title?
            // A focus/hero/profile change during the dwell
            // must not start a trailer over another title.
            guard !Task.isCancelled, focus == .banner,
                  displayedHero?.typeScopedID
                    == item.typeScopedID else { return }
            // Direct media only: a watch page or .html
            // link fails silently in AVPlayer (black layer
            // over the artwork), and a preview whose URL
            // does not parse pinned rotationPaused.
            guard Self.isDirectPreviewTrailer(trailer)
            else { return }
            // Build 45, item 13: quality floor — a
            // low-res / iTunes preview clip is never
            // upscaled across the full banner; the
            // static backdrop stays instead.
            guard DiscoveryService
                .isBannerQualityPreview(trailer)
            else { return }
            withAnimation {
                previewItem = item
                previewTrailer = trailer
            }
        }
    }

    /// A trailer URL AVPlayer can actually play: direct
    /// http(s) media, not a watch page, an extracted-file
    /// host (build 43: YouTube extraction deleted), an
    /// HTML document, a container AVPlayer cannot play,
    /// or a link already marked failed (build 44). One
    /// shared rule in DiscoveryService so poster, banner
    /// and detail can never drift apart.
    private static func isDirectPreviewTrailer(
        _ stream: AddonStream) -> Bool {
        DiscoveryService.isDirectTrailer(stream)
    }

    private func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        if previewTrailer != nil {
            withAnimation {
                previewTrailer = nil
                previewItem = nil
            }
        }
    }

    /// Trakt recommendations; posters resolved via add-on meta by
    /// IMDb/TMDB id (bounded), opening detail through the same meta.
    private func loadRecommendations() async {
        guard store.trakt.isConnected, !recommendationsLoaded else {
            return
        }
        recommendationsLoaded = true
        recommendationsGeneration += 1
        let generation = recommendationsGeneration
        let profileID = store.activeProfileID
        let language = store.settings.language
        func isCurrent() -> Bool {
            generation == recommendationsGeneration
                && profileID == store.activeProfileID
                && language == store.settings.language
                && !Task.isCancelled
        }
        let recs = await store.trakt.fetchRecommendations(limit: 14)
        guard isCurrent() else {
            // Superseded (profile/language switch): the new
            // load owns recommendationsLoaded; do not publish
            // the previous profile's picks.
            return
        }
        guard !recs.isEmpty else { return }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var resolved: [MetaPreview] = []
        var seen = Set<String>()
        for rec in recs.prefix(14) {
            var preview = MetaPreview(
                id: rec.metaID, type: rec.type, name: rec.name,
                description: rec.overview,
                genres: rec.genres.isEmpty ? nil : rec.genres)
            for addon in store.enabledAddons {
                guard let resource = addon.manifest
                        .resource(named: "meta"),
                      resource.matches(type: rec.type,
                                       id: rec.metaID) else {
                    continue
                }
                if let detail = try? await client.meta(
                    addon: addon, type: rec.type, id: rec.metaID) {
                    preview = detail.asPreview
                    preview.sourceManifestURL = addon.manifestURL
                    break
                }
            }
            guard isCurrent() else { return }
            if seen.insert(preview.typeScopedID).inserted {
                resolved.append(preview)
            }
        }
        guard isCurrent() else { return }
        recommendations = store.kidsFiltered(resolved)
    }

    private var listLocalizationSignature: String {
        var hasher = Hasher()
        hasher.combine(store.activeProfileID)
        hasher.combine(store.settings.language.rawValue)
        for item in store.myListItems {
            hasher.combine(item.type)
            hasher.combine(item.metaID)
        }
        for collection in store.activeProfile.collections {
            for item in collection.items {
                hasher.combine(item.type)
                hasher.combine(item.metaID)
            }
        }
        return String(hasher.finalize())
    }

    private func localizeListRows() async {
        var seen = Set<String>()
        var items: [MediaCollection.Item] = []
        for item in store.myListItems
            + store.activeProfile.collections.flatMap(\.items)
        where seen.insert(
            item.type.lowercased() + "|" + item.metaID).inserted {
            items.append(item)
        }
        guard !items.isEmpty else {
            localizedListPreviews = [:]
            return
        }
        let language = store.settings.language
        let profileID = store.activeProfileID
        let enriched = await DiscoveryService
            .localizedPreviews(for: items, language: language)
        guard !Task.isCancelled,
              profileID == store.activeProfileID,
              language == store.settings.language else { return }
        var byKey: [String: MetaPreview] = [:]
        for preview in enriched {
            byKey[preview.type.lowercased() + "|" + preview.id] = preview
        }
        localizedListPreviews = byKey
        store.backfillListMetadata(from: enriched)
        loadLocalRows()
    }

    private func listPreview(
        for item: MediaCollection.Item) -> MetaPreview {
        localizedListPreviews[
            item.type.lowercased() + "|" + item.metaID]
            ?? MetaPreview(id: item.metaID, type: item.type,
                           name: item.name, poster: item.poster,
                           background: item.background,
                           imdbID: item.imdbID)
    }

    /// Local rows (Continue / My List / smart / collections) from
    /// profile data only — synchronous and cheap, safe to re-run on
    /// every My List change. Catalog rows are untouched here, so
    /// adding a movie can never blank them (bug 33).
    private func loadLocalRows() {
        // Build into a copy and publish once: assigning each
        // row separately fired onChange(rowItems) (and the
        // curated recompute) once per local row.
        var updated = rowItems
        for row in visibleRows {
            switch row.kind {
            case .continueWatching:
                // Continue items carry progress from Wamda playback
                // and from Trakt pulls (incl. Infuse), newest first.
                // Library items with legacy progress merge in too.
                var seen = Set<String>()
                var items: [MetaPreview] = []
                let sortedContinue = store.activeProfile.continueItems
                    .sorted { $0.updatedAt > $1.updatedAt }
                for item in sortedContinue
                where item.progress > 0 && item.progress < 0.95 {
                    guard seen.insert(item.type.lowercased() + "|" + item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                for item in store.activeProfile.library
                where (store.activeProfile.progress[item.metaID] ?? 0) > 0 {
                    guard seen.insert(item.type.lowercased() + "|" + item.metaID).inserted else { continue }
                    items.append(MetaPreview(
                        id: item.metaID, type: item.type,
                        name: item.name, poster: item.poster))
                }
                updated[row.id] = store.kidsFiltered(items.filter {
                    !store.activeProfile.isHiddenFromContinue(
                        type: $0.type, metaID: $0.id)
                })
            case .library:
                updated[row.id] = store.myListItems.map(listPreview)
            case .smartTopRated:
                updated[row.id] = store.myListItems
                    .filter { ($0.rating ?? 0) > 0 }
                    .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
                    .prefix(20)
                    .map(listPreview)
            case .smartUnwatched:
                updated[row.id] = store.myListItems.filter { item in
                    !store.isWatched(videoID: item.metaID)
                        && (store.activeProfile
                            .progress[item.metaID] ?? 0) < 0.05
                        && !store.activeProfile.continueItems
                            .contains { $0.metaID == item.metaID }
                }.map(listPreview)
            case .smartNewThisWeek:
                let cutoff = Date().addingTimeInterval(-7 * 86400)
                    .timeIntervalSince1970
                updated[row.id] = store.myListItems
                    .filter { ($0.addedAt ?? 0) >= cutoff }
                    .sorted { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
                    .map(listPreview)
            case .collection:
                let collection = store.activeProfile.collections
                    .first { $0.id == row.collectionID }
                updated[row.id] = (collection?.items ?? []).map(listPreview)
            case .catalog:
                break // fetched in loadCatalogRows
            }
        }
        if updated != rowItems {
            rowItems = updated
        }
        refreshContinueCache()
    }

    /// One catalog fetch: a configured/synthesized/fallback row
    /// resolved against an enabled add-on.
    private struct CatalogJob {
        var row: HomeRowConfig
        var addon: InstalledAddon
        var type: String
        var catalogID: String
    }

    /// Catalog rows from add-ons. Fetches run concurrently (one
    /// slow add-on no longer blocks every row), each row
    /// publishes as it arrives, a failed fetch keeps previously
    /// loaded items, and loaded items are shared with the
    /// screensaver.
    ///
    /// Item 18 («ما وصل محتوى من إضافاتك بعد» despite add-ons):
    /// if the configured/synthesized rows resolve to nothing or
    /// all come back empty while enabled add-ons DO declare
    /// catalogs, rows are rebuilt directly from those add-ons
    /// (`fallbackCatalogRows`) and fetched — Home regenerates
    /// from the enabled add-ons on appear/refresh/retry, not
    /// only at manual import time.
    private func loadCatalogRows() async {
        // No in-flight guard: the .task(id:) caller cancels the
        // previous load when add-ons change, and the fetch loop
        // checks cancellation per row — a guard here would
        // swallow the reload for a newly added add-on. A
        // generation token guards publishing instead: only
        // the newest load may write rows/state.
        guard !store.enabledAddons.isEmpty else { return }
        catalogLoadGeneration += 1
        let generation = catalogLoadGeneration
        isLoadingCatalogs = true
        lastCatalogAttempt = Date()
        defer {
            // A cancelled/superseded load must NOT mark
            // catalogs loaded: that claimed focus on the
            // empty/retry state and suppressed the real
            // load's landing (intermittent no-posters).
            if generation == catalogLoadGeneration,
               !Task.isCancelled {
                isLoadingCatalogs = false
                catalogsLoadedOnce = true
            }
        }
        loadError = nil

        // Prune stale state from removed/disabled add-ons and
        // deleted/hidden rows: their old items stayed in the
        // pool (and on the banner) because nothing ever
        // removed rowItems for rows that no longer exist.
        refreshVisibleRows()
        let enabledURLs = Set(
            store.enabledAddons.map(\.manifestURL))
        let configuredIDs = Set(
            store.settings.homeRows.map(\.id))
        fallbackCatalogRows = fallbackCatalogRows.filter {
            guard let url = $0.addonManifestURL else {
                return false
            }
            return enabledURLs.contains(url)
                && !configuredIDs.contains($0.id)
        }
        refreshVisibleRows()
        let visibleIDs = Set(visibleRows.map(\.id))
        rowItems = rowItems.filter {
            visibleIDs.contains($0.key)
        }

        // Fallback rows are not configured rows: excluding
        // them here is what lets an empty configured load be
        // detected (and a recovered one clear the fallback).
        let fallbackIDs = Set(fallbackCatalogRows.map(\.id))
        let configuredJobs = catalogJobs(
            for: visibleRows.filter {
                $0.kind == .catalog
                    && !fallbackIDs.contains($0.id)
            })
        await fetchCatalogJobs(configuredJobs,
                               generation: generation)
        guard !Task.isCancelled,
              generation == catalogLoadGeneration else {
            return
        }

        // Only configured/synthesized rows count here: old
        // fallback items must not mask an empty configured
        // load (or keep stale fallback rows alive forever).
        let configuredRowIDs = Set(configuredJobs.map(\.row.id))
        let catalogItemsEmpty = configuredRowIDs
            .allSatisfy { (rowItems[$0] ?? []).isEmpty }
        if !catalogItemsEmpty, !fallbackCatalogRows.isEmpty {
            fallbackCatalogRows = []
            refreshVisibleRows()
            scheduleCuratedRefresh()
        }
        if catalogItemsEmpty {
            let directRows = directCatalogRows()
            let directJobs = catalogJobs(for: directRows)
            if !directJobs.isEmpty {
                fallbackCatalogRows = directRows
                refreshVisibleRows()
                await fetchCatalogJobs(directJobs,
                                       generation: generation)
                guard !Task.isCancelled,
                      generation == catalogLoadGeneration else {
                    return
                }
            }
        }
        await fetchPlatformCatalogs(generation: generation)
        guard !Task.isCancelled,
              generation == catalogLoadGeneration else {
            return
        }
        // Final rows now (not after the debounce), so the
        // loaded-once focus claim targets what is on screen.
        curatedRefreshTask?.cancel()
        curatedRefreshTask = nil
        refreshHeroCandidates()
        refreshCuratedRows()
        publishCatalogItems()
    }

    /// Platform collections from manifest-declared extras:
    /// a catalog whose extra options include a platform
    /// (genre/provider/network = "Netflix" and kin) is
    /// fetched with exactly that declared extra — the
    /// protocol-correct way to ask an add-on for a
    /// platform's titles. Catalogs NAMED for a platform
    /// already arrive through the normal pool; a named
    /// catalog that requires an extra (so the pool skipped
    /// it) gets one bare attempt here. Series catalogs
    /// first, bounded jobs, published only by the newest
    /// load generation. No matches = no fetch, and the
    /// platform row shows its honest fallback tiles.
    private func fetchPlatformCatalogs(
        generation: Int) async {
        struct Job {
            var platformID: String
            var addon: InstalledAddon
            var type: String
            var catalogID: String
            var extra: [String: String]
            var isSeries: Bool
        }
        var jobs: [Job] = []
        var seen = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let type = catalog.type.lowercased()
                guard ["series", "tv", "show",
                       "movie", "film"].contains(type)
                else { continue }
                let isSeries = type != "movie"
                    && type != "film"
                for extra in catalog.extra ?? [] {
                    for option in extra.options ?? [] {
                        for platformID in Self.platformIDs(
                            inCatalogText: option) {
                            let key = "\(addon.manifestURL)"
                                + "|\(catalog.type)"
                                + "|\(catalog.id)"
                                + "|\(extra.name)=\(option)"
                            guard seen.insert(key).inserted
                            else { continue }
                            jobs.append(Job(
                                platformID: platformID,
                                addon: addon,
                                type: catalog.type,
                                catalogID: catalog.id,
                                extra: [extra.name: option],
                                isSeries: isSeries))
                        }
                    }
                }
                // Named for a platform but not bare-loadable
                // (required extra): one bare attempt.
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra {
                    let haystack = ((catalog.name ?? "")
                        + " " + catalog.id).lowercased()
                    for platformID in Self.platformIDs(
                        inCatalogText: haystack) {
                        let key = "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)"
                            + "|bare"
                        guard seen.insert(key).inserted
                        else { continue }
                        jobs.append(Job(
                            platformID: platformID,
                            addon: addon, type: catalog.type,
                            catalogID: catalog.id, extra: [:],
                            isSeries: isSeries))
                    }
                }
            }
        }
        jobs.sort { $0.isSeries && !$1.isSeries }
        jobs = Array(jobs.prefix(24))
        guard !jobs.isEmpty else {
            if generation == catalogLoadGeneration {
                platformExtraItems = [:]
            }
            return
        }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var collected: [String: [MetaPreview]] = [:]
        await withTaskGroup(
            of: (String, [MetaPreview]).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    let items = (try? await client.catalog(
                        addon: job.addon, type: job.type,
                        catalogID: job.catalogID,
                        extra: job.extra)) ?? []
                    return (job.platformID,
                            Array(items.prefix(60)))
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (platformID, items) in group {
                if Task.isCancelled
                    || generation != catalogLoadGeneration {
                    group.cancelAll()
                    break
                }
                collected[platformID, default: []]
                    .append(contentsOf: items)
                enqueueNext()
            }
        }
        guard !Task.isCancelled,
              generation == catalogLoadGeneration
        else { return }
        platformExtraItems = collected
    }

    /// Rows for every bare-loadable catalog of every enabled
    /// add-on, keyed exactly like `synthesizedCatalogRows` so
    /// they de-duplicate against configured rows.
    private func directCatalogRows() -> [HomeRowConfig] {
        var rows: [HomeRowConfig] = []
        // Configured rows (hidden included) are never
        // rebuilt as fallback: hiding a custom/catalog row
        // then emptying the rest resurrected it here.
        let configuredIDs = Set(
            store.settings.homeRows.map(\.id))
        var seenRowIDs = Set<String>()
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                let rowID = "catalog|\(addon.manifestURL)"
                    + "|\(catalog.type)|\(catalog.id)"
                if configuredIDs.contains(rowID) { continue }
                guard seenRowIDs.insert(rowID).inserted
                else { continue }
                rows.append(HomeRowConfig(
                    id: rowID,
                    kind: .catalog,
                    title: catalog.name ?? addon.manifest.name,
                    addonManifestURL: addon.manifestURL,
                    catalogType: catalog.type,
                    catalogID: catalog.id))
            }
        }
        return rows
    }

    private func catalogJobs(
        for rows: [HomeRowConfig]) -> [CatalogJob] {
        var seenRowIDs = Set<String>()
        return rows.compactMap { row in
            guard seenRowIDs.insert(row.id).inserted
            else { return nil }
            guard let manifestURL = row.addonManifestURL,
                  let type = row.catalogType,
                  let catalogID = row.catalogID,
                  let addon = store.enabledAddons.first(
                    where: { $0.manifestURL == manifestURL })
            else { return nil }
            return CatalogJob(row: row, addon: addon,
                              type: type, catalogID: catalogID)
        }
    }

    /// Fetch up to 4 catalogs at a time; publish each row as it
    /// lands. Errors keep whatever the row already had and only
    /// surface when nothing at all loaded.
    private func fetchCatalogJobs(
        _ jobs: [CatalogJob], generation: Int) async {
        guard !jobs.isEmpty else { return }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var firstError: String?
        await withTaskGroup(
            of: (String, [MetaPreview]?, String?).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    do {
                        let items = try await client.catalog(
                            addon: job.addon, type: job.type,
                            catalogID: job.catalogID)
                        // Cap per-row items: huge catalogs cost
                        // memory and focus time.
                        return (job.row.id,
                                items
                                    .deduplicatedByTypeScopedID(
                                        limit: 60), nil)
                    } catch {
                        return (job.row.id, nil,
                                error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (rowID, items, error) in group {
                if Task.isCancelled
                    || generation != catalogLoadGeneration {
                    group.cancelAll()
                    break
                }
                if let items {
                    if (!items.isEmpty
                        || (rowItems[rowID] ?? []).isEmpty),
                       rowItems[rowID] != items {
                        rowItems[rowID] = items
                    }
                } else {
                    if rowItems[rowID] == nil {
                        rowItems[rowID] = []
                    }
                    if firstError == nil { firstError = error }
                }
                // Screensaver pool publishes once at the end
                // of the load; per-arrival publishing rescanned
                // every row/item for each catalog that landed.
                enqueueNext()
            }
        }
        if let firstError,
           generation == catalogLoadGeneration,
           rowItems.values.allSatisfy({ $0.isEmpty }) {
            loadError = firstError
        }
    }

    private func publishCatalogItems() {
        var items: [MetaPreview] = []
        for row in visibleRows where row.kind == .catalog {
            items.append(contentsOf: rowItems[row.id] ?? [])
        }
        // Screensaver pool: kids-filtered at publish time,
        // so adult posters never play over a kids profile.
        store.publishHomeCatalogItems(
            store.kidsFiltered(items)
                .deduplicatedByTypeScopedID(limit: 80))
        // Tonight pool (build 43): its own wider pool —
        // same kids filter, but no screensaver backdrop
        // rule and no 80 cap (see AppStore). Publishing
        // here never touches the screensaver pool.
        store.publishTonightCatalogItems(
            store.kidsFiltered(items))
    }

    // MARK: TMDB home content (items 11 + 12)
    //
    // The user's own TMDB token (Keychain, via
    // DiscoveryService.tmdbToken/tmdbGET — Bearer v4 or
    // v3 api_key, bounded/no-cache HTTP) powers two
    // things no add-on catalog could: platform
    // collections by watch provider, and a wide banner
    // pool from trending/popular. Arabic metadata
    // (language=ar-SA) in Arabic UI. Kids profiles skip
    // TMDB entirely (discover has no reliable TV
    // certification filter, and unknown-certification
    // titles pass kidsFiltered). Results cache in memory
    // for 6 h (HomeTMDBCache), so section switches do
    // not refetch; no token / failure keeps the add-on
    // detection and honest fallback tiles.

    private var tmdbLoadSignature: String {
        "\(store.settings.language.rawValue)"
            + "|\(store.activeProfileID)"
            + "|\(store.activeProfile.isKidsProfile)"
            + "|\(deferHeavyLoad)"
            + "|\(store.enabledAddons.isEmpty)"
    }

    @MainActor
    private func loadTMDBHomeContent() async {
        guard !deferHeavyLoad else { return }
        guard !store.activeProfile.isKidsProfile,
              let token = DiscoveryService.tmdbToken()
        else {
            // Trending rows are NOT cleared here: their own
            // refresher owns them (build 43) and clears them
            // under the same kids/no-token gate.
            if !tmdbPlatforms.isEmpty
                || !tmdbHeroItems.isEmpty
                || !tmdbFranchises.isEmpty
                || !tmdbBritish.isEmpty
                || !tmdbOscarWinners.isEmpty
                || !tmdbEmmyWinners.isEmpty {
                tmdbPlatforms = [:]
                tmdbHeroItems = []
                tmdbFranchises = []
                tmdbBritish = []
                tmdbOscarWinners = []
                tmdbEmmyWinners = []
                refreshCuratedRows()
                refreshHeroCandidates()
            }
            return
        }
        let arabic = store.settings.language == .arabic
        let language = arabic ? "ar-SA" : "en-US"
        // In-memory only; the fingerprint never persists
        // and the token itself is never stored here.
        let cacheKey = language + "|"
            + String(token.hashValue)
        let cachedPlatforms =
            HomeTMDBCache.platforms[cacheKey]
        let cachedHero = HomeTMDBCache.hero[cacheKey]
        let cachedFranchises =
            HomeTMDBCache.franchises[cacheKey]
        let cachedBritish =
            HomeTMDBCache.british[cacheKey]
        let cachedAwards =
            HomeTMDBCache.awards[cacheKey]
        // Stale-while-revalidate, per part: each part's age
        // comes from ITS OWN cache stamp. (Build 43 fix:
        // one shared age read from the platforms stamp
        // decided freshness for everything, trending
        // included — fresh platforms kept stale trending
        // alive and vice versa.)
        var publishedCached = false
        if let cachedPlatforms,
           tmdbPlatforms != cachedPlatforms.value {
            tmdbPlatforms = cachedPlatforms.value
            publishedCached = true
        }
        if let cachedHero,
           tmdbHeroItems != cachedHero.value {
            tmdbHeroItems = cachedHero.value
            publishedCached = true
        }
        if let cachedFranchises,
           tmdbFranchises != cachedFranchises.value {
            tmdbFranchises = cachedFranchises.value
        }
        if let cachedBritish,
           tmdbBritish != cachedBritish.value {
            tmdbBritish = cachedBritish.value
        }
        if let cachedAwards {
            if tmdbOscarWinners != cachedAwards.oscar {
                tmdbOscarWinners = cachedAwards.oscar
            }
            if tmdbEmmyWinners != cachedAwards.emmy {
                tmdbEmmyWinners = cachedAwards.emmy
            }
        }
        if publishedCached {
            refreshCuratedRows()
            refreshHeroCandidates()
        }
        let platformsStale = cachedPlatforms.map {
            Date().timeIntervalSince($0.at) >= 6 * 3600
        } ?? true
        let heroStale = cachedHero.map {
            Date().timeIntervalSince($0.at) >= 6 * 3600
        } ?? true
        let franchisesStale = cachedFranchises.map {
            Date().timeIntervalSince($0.at) >= 24 * 3600
        } ?? true
        let britishStale = cachedBritish.map {
            Date().timeIntervalSince($0.at) >= 6 * 3600
        } ?? true
        // Build 63: winners change once a year; monthly
        // re-resolution refreshes posters/metadata and
        // picks up any winner the static list gained.
        let awardsStale = cachedAwards.map {
            Date().timeIntervalSince($0.at)
                >= 30 * 24 * 3600
        } ?? true
        guard platformsStale || heroStale
                || franchisesStale || britishStale
                || awardsStale
        else { return }
        // Fetch only the stale part(s); a fresh part is
        // never dragged along by the other's refresh.
        async let platformsFetch =
            Self.fetchTMDBPlatformsIfStale(
                platformsStale, token: token,
                language: language, arabic: arabic)
        async let heroFetch =
            Self.fetchTMDBHeroItemsIfStale(
                heroStale, token: token,
                language: language, arabic: arabic)
        async let franchisesFetch =
            Self.fetchTMDBFranchisesIfStale(
                franchisesStale, token: token,
                language: language, arabic: arabic)
        async let britishFetch =
            Self.fetchTMDBBritishIfStale(
                britishStale, token: token,
                language: language, arabic: arabic)
        async let awardsFetch =
            Self.fetchTMDBAwardsIfStale(
                awardsStale, token: token,
                language: language, arabic: arabic)
        let platforms = await platformsFetch
        let heroItems = await heroFetch
        let franchises = await franchisesFetch
        let british = await britishFetch
        guard !Task.isCancelled else { return }
        if let franchises, !franchises.isEmpty {
            tmdbFranchises = franchises
            HomeTMDBCache.franchises[cacheKey] =
                (at: Date(), value: franchises)
        }
        if let british, !british.isEmpty {
            tmdbBritish = british
            HomeTMDBCache.british[cacheKey] =
                (at: Date(), value: british)
        }
        var changed = false
        if let platforms, !platforms.isEmpty {
            tmdbPlatforms = platforms
            HomeTMDBCache.platforms[cacheKey] =
                (at: Date(), value: platforms)
            changed = true
        }
        if let heroItems, !heroItems.isEmpty {
            tmdbHeroItems = heroItems
            HomeTMDBCache.hero[cacheKey] =
                (at: Date(), value: heroItems)
            changed = true
        }
        if changed {
            refreshCuratedRows()
            refreshHeroCandidates()
        }
        await prefetchHeroLogos(token: token)
        // Build 63: award winners resolve last (the long
        // static lists must never delay platforms/hero/
        // franchises/british publishing above).
        let awards = await awardsFetch
        guard !Task.isCancelled else { return }
        if let awards,
           !awards.oscar.isEmpty || !awards.emmy.isEmpty {
            // Per-side: an empty side keeps its old row
            // instead of vanishing on a partial failure.
            if !awards.oscar.isEmpty {
                tmdbOscarWinners = awards.oscar
            }
            if !awards.emmy.isEmpty {
                tmdbEmmyWinners = awards.emmy
            }
            HomeTMDBCache.awards[cacheKey] = (
                at: Date(),
                oscar: tmdbOscarWinners,
                emmy: tmdbEmmyWinners)
        }
    }

    /// Curated franchise names («السلاسل», build 54).
    /// Names only — collection IDs are resolved at
    /// runtime by exact-name TMDB search, never guessed
    /// or hardcoded from memory. A name that does not
    /// resolve exactly, or resolves to fewer than 3
    /// parts, is simply omitted.
    private static let franchiseNames: [String] = [
        "Harry Potter", "The Lord of the Rings",
        "The Hobbit", "Star Wars", "The Avengers",
        "Iron Man", "Captain America", "Thor",
        "Guardians of the Galaxy", "John Wick",
        "Fast & Furious", "Jurassic Park",
        "Pirates of the Caribbean", "The Dark Knight",
        "Mission: Impossible", "James Bond", "Alien",
        "Back to the Future", "Indiana Jones",
        "The Matrix", "Toy Story", "The Hunger Games",
        // Build 63: enough collections that the row's
        // «أعمال أكثر» grid carries more than the row.
        "Shrek", "Kung Fu Panda", "Despicable Me",
        "Madagascar", "Ice Age", "Men in Black",
        "Ghostbusters", "The Terminator", "Rocky",
        "Planet of the Apes", "The Chronicles of Narnia",
        "How to Train Your Dragon",
    ]

    private static func fetchTMDBFranchisesIfStale(
        _ stale: Bool, token: String,
        language: String, arabic: Bool)
        async -> [FranchiseCollection]? {
        guard stale else { return nil }
        var collected: [FranchiseCollection] = []
        await withTaskGroup(
            of: FranchiseCollection?.self) { group in
            var iterator = franchiseNames.makeIterator()
            func enqueueNext() {
                guard let name = iterator.next()
                else { return }
                group.addTask {
                    await fetchTMDBFranchise(
                        name: name, token: token,
                        language: language, arabic: arabic)
                }
            }
            for _ in 0..<4 { enqueueNext() }
            for await collection in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let collection {
                    collected.append(collection)
                }
                enqueueNext()
            }
        }
        // Curated order, not completion order.
        let order = Dictionary(
            uniqueKeysWithValues: franchiseNames
                .enumerated().map { ($1, $0) })
        collected.sort {
            (order[$0.name] ?? 99) < (order[$1.name] ?? 99)
        }
        return collected
    }

    private static func fetchTMDBFranchise(
        name: String, token: String,
        language: String, arabic: Bool)
        async -> FranchiseCollection? {
        let query = name
            .replacingOccurrences(of: "&", with: "%26")
            .replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: ":", with: "%3A")
        guard let search = await DiscoveryService.tmdbGET(
                path: "/search/collection?query=" + query,
                token: token, language: "en-US"),
              let results = search["results"]
                as? [[String: Any]] else { return nil }
        func normalized(_ value: String) -> String {
            var text = value.lowercased()
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
            if text.hasSuffix(" collection") {
                text = String(text.dropLast(11))
            }
            return text
        }
        guard let match = results.first(where: {
                ($0["name"] as? String).map(normalized)
                    == normalized(name)
              }),
              let collectionID = (match["id"] as? NSNumber)?
                .intValue else { return nil }
        guard let json = await DiscoveryService.tmdbGET(
                path: "/collection/\(collectionID)",
                token: token, language: language),
              let parts = json["parts"]
                as? [[String: Any]] else { return nil }
        let dated: [(date: String, preview: MetaPreview)] =
            parts.compactMap { part in
                guard let preview = tmdbPreview(
                        part, type: "movie",
                        arabic: arabic),
                      preview.poster != nil
                else { return nil }
                return ((part["release_date"] as? String)
                            ?? "9999", preview)
            }
        let ordered = dated
            .sorted { $0.date < $1.date }
            .map { $0.preview }
            .deduplicatedByTypeScopedID()
        guard ordered.count >= 3 else { return nil }
        return FranchiseCollection(
            id: String(collectionID),
            name: name,
            poster: tmdbImageURL(
                json["poster_path"] as? String,
                size: "w500") ?? ordered.first?.poster,
            background: tmdbImageURL(
                json["backdrop_path"] as? String,
                size: "original"),
            parts: ordered)
    }

    /// «أعمال بريطانية» (build 54): GB-origin series and
    /// movies by TMDB popularity, interleaved. Real
    /// origin-country data only (with_origin_country).
    private static func fetchTMDBBritishIfStale(
        _ stale: Bool, token: String,
        language: String, arabic: Bool)
        async -> [MetaPreview]? {
        guard stale else { return nil }
        async let seriesFetch = fetchTMDBBritishSide(
            kind: "tv", type: "series", voteFloor: 200,
            token: token, language: language,
            arabic: arabic)
        async let moviesFetch = fetchTMDBBritishSide(
            kind: "movie", type: "movie", voteFloor: 300,
            token: token, language: language,
            arabic: arabic)
        let series = await seriesFetch
        let movies = await moviesFetch
        var merged: [MetaPreview] = []
        for index in 0..<max(series.count, movies.count) {
            if index < series.count {
                merged.append(series[index])
            }
            if index < movies.count {
                merged.append(movies[index])
            }
        }
        return Array(merged
            .deduplicatedByTypeScopedID().prefix(60))
    }

    private static func fetchTMDBBritishSide(
        kind: String, type: String, voteFloor: Int,
        token: String, language: String, arabic: Bool)
        async -> [MetaPreview] {
        // Build 63: pages 1-2, so «أعمال أكثر» has works
        // beyond the 15 the Home row shows.
        var collected: [MetaPreview] = []
        for page in 1...2 {
            let path = "/discover/\(kind)"
                + "?sort_by=popularity.desc"
                + "&with_origin_country=GB"
                + "&vote_count.gte=\(voteFloor)"
                + "&include_adult=false&page=\(page)"
            guard let json = await DiscoveryService.tmdbGET(
                    path: path, token: token,
                    language: language),
                  let results = json["results"]
                    as? [[String: Any]] else { break }
            collected += results.compactMap {
                object -> MetaPreview? in
                guard let preview = tmdbPreview(
                        object, type: type, arabic: arabic),
                      preview.poster != nil else { return nil }
                return preview
            }
        }
        return collected.deduplicatedByTypeScopedID()
    }

    // MARK: Oscar / Emmy winner rows (build 63)
    //
    // Actual top-category winners ONLY: Academy Award
    // Best Picture, and Primetime Emmy Outstanding
    // Drama / Comedy / Limited-or-Anthology Series.
    // TMDB keywords cannot prove this (they tag nominees
    // and winners of ANY category), so the winners are
    // a static title/year list resolved through TMDB
    // search with a strict identity check: exact
    // normalized title (localized or original) AND year
    // within one (festival-vs-release dating, e.g.
    // Crash), a tie rejected outright. Posters and
    // metadata are TMDB's, in the UI language. The list
    // is re-resolved monthly; a new winner appears only
    // after it is added here in an app update.

    private struct AwardWinner {
        let title: String
        /// Film release year (Oscar) / first-air year
        /// (Emmy) — the year TMDB dates the work by.
        let year: Int
    }

    /// Best Picture winners, newest first (2025-1970).
    private static let oscarBestPictureWinners:
        [AwardWinner] = [
        .init(title: "One Battle After Another", year: 2025),
        .init(title: "Anora", year: 2024),
        .init(title: "Oppenheimer", year: 2023),
        .init(title: "Everything Everywhere All at Once",
              year: 2022),
        .init(title: "CODA", year: 2021),
        .init(title: "Nomadland", year: 2020),
        .init(title: "Parasite", year: 2019),
        .init(title: "Green Book", year: 2018),
        .init(title: "The Shape of Water", year: 2017),
        .init(title: "Moonlight", year: 2016),
        .init(title: "Spotlight", year: 2015),
        .init(title: "Birdman or (The Unexpected Virtue "
              + "of Ignorance)", year: 2014),
        .init(title: "12 Years a Slave", year: 2013),
        .init(title: "Argo", year: 2012),
        .init(title: "The Artist", year: 2011),
        .init(title: "The King's Speech", year: 2010),
        .init(title: "The Hurt Locker", year: 2009),
        .init(title: "Slumdog Millionaire", year: 2008),
        .init(title: "No Country for Old Men", year: 2007),
        .init(title: "The Departed", year: 2006),
        .init(title: "Crash", year: 2005),
        .init(title: "Million Dollar Baby", year: 2004),
        .init(title: "The Lord of the Rings: "
              + "The Return of the King", year: 2003),
        .init(title: "Chicago", year: 2002),
        .init(title: "A Beautiful Mind", year: 2001),
        .init(title: "Gladiator", year: 2000),
        .init(title: "American Beauty", year: 1999),
        .init(title: "Shakespeare in Love", year: 1998),
        .init(title: "Titanic", year: 1997),
        .init(title: "The English Patient", year: 1996),
        .init(title: "Braveheart", year: 1995),
        .init(title: "Forrest Gump", year: 1994),
        .init(title: "Schindler's List", year: 1993),
        .init(title: "Unforgiven", year: 1992),
        .init(title: "The Silence of the Lambs", year: 1991),
        .init(title: "Dances with Wolves", year: 1990),
        .init(title: "Driving Miss Daisy", year: 1989),
        .init(title: "Rain Man", year: 1988),
        .init(title: "The Last Emperor", year: 1987),
        .init(title: "Platoon", year: 1986),
        .init(title: "Out of Africa", year: 1985),
        .init(title: "Amadeus", year: 1984),
        .init(title: "Terms of Endearment", year: 1983),
        .init(title: "Gandhi", year: 1982),
        .init(title: "Chariots of Fire", year: 1981),
        .init(title: "Ordinary People", year: 1980),
        .init(title: "Kramer vs. Kramer", year: 1979),
        .init(title: "The Deer Hunter", year: 1978),
        .init(title: "Annie Hall", year: 1977),
        .init(title: "Rocky", year: 1976),
        .init(title: "One Flew Over the Cuckoo's Nest",
              year: 1975),
        .init(title: "The Godfather Part II", year: 1974),
        .init(title: "The Sting", year: 1973),
        .init(title: "The Godfather", year: 1972),
        .init(title: "The French Connection", year: 1971),
        .init(title: "Patton", year: 1970),
    ]

    /// Emmy Drama/Comedy/Limited winners, most recent
    /// win first, a repeat winner once (its latest win
    /// sets the position). TV-movie winners of the old
    /// combined miniseries/movie category are excluded:
    /// this row is series only.
    private static let emmyWinners: [AwardWinner] = [
        .init(title: "The Pitt", year: 2025),
        .init(title: "Widow's Bay", year: 2026),
        .init(title: "DTF St. Louis", year: 2026),
        .init(title: "The Studio", year: 2025),
        .init(title: "Adolescence", year: 2025),
        .init(title: "Shōgun", year: 2024),
        .init(title: "Hacks", year: 2021),
        .init(title: "Baby Reindeer", year: 2024),
        .init(title: "Succession", year: 2018),
        .init(title: "The Bear", year: 2022),
        .init(title: "Beef", year: 2023),
        .init(title: "The White Lotus", year: 2021),
        .init(title: "Ted Lasso", year: 2020),
        .init(title: "The Crown", year: 2016),
        .init(title: "The Queen's Gambit", year: 2020),
        .init(title: "Schitt's Creek", year: 2015),
        .init(title: "Watchmen", year: 2019),
        .init(title: "Game of Thrones", year: 2011),
        .init(title: "Fleabag", year: 2016),
        .init(title: "Chernobyl", year: 2019),
        .init(title: "The Marvelous Mrs. Maisel",
              year: 2017),
        .init(title: "American Crime Story", year: 2016),
        .init(title: "The Handmaid's Tale", year: 2017),
        .init(title: "Veep", year: 2012),
        .init(title: "Big Little Lies", year: 2017),
        .init(title: "Olive Kitteridge", year: 2014),
        .init(title: "Breaking Bad", year: 2008),
        .init(title: "Modern Family", year: 2009),
        .init(title: "Fargo", year: 2014),
        .init(title: "Downton Abbey", year: 2010),
        .init(title: "Mad Men", year: 2007),
        .init(title: "Little Dorrit", year: 2008),
        .init(title: "John Adams", year: 2008),
        .init(title: "The Sopranos", year: 1999),
        .init(title: "Broken Trail", year: 2006),
        .init(title: "24", year: 2001),
        .init(title: "The Office", year: 2005),
        .init(title: "Elizabeth I", year: 2005),
        .init(title: "Lost", year: 2004),
        .init(title: "Everybody Loves Raymond", year: 1996),
        .init(title: "Arrested Development", year: 2003),
        .init(title: "Angels in America", year: 2003),
        .init(title: "The West Wing", year: 1999),
        .init(title: "Taken", year: 2002),
        .init(title: "Friends", year: 1994),
        .init(title: "Band of Brothers", year: 2001),
        .init(title: "Will & Grace", year: 1998),
        .init(title: "Anne Frank: The Whole Story",
              year: 2001),
        .init(title: "The Corner", year: 2000),
        .init(title: "The Practice", year: 1997),
        .init(title: "Ally McBeal", year: 1997),
        .init(title: "From the Earth to the Moon",
              year: 1998),
        .init(title: "Law & Order", year: 1990),
        .init(title: "ER", year: 1994),
        .init(title: "Gulliver's Travels", year: 1996),
        .init(title: "NYPD Blue", year: 1993),
        .init(title: "Picket Fences", year: 1992),
        .init(title: "Frasier", year: 1993),
        .init(title: "Seinfeld", year: 1989),
        .init(title: "Northern Exposure", year: 1990),
        .init(title: "Murphy Brown", year: 1988),
        .init(title: "L.A. Law", year: 1986),
        .init(title: "Cheers", year: 1982),
        .init(title: "thirtysomething", year: 1987),
        .init(title: "The Wonder Years", year: 1988),
        .init(title: "War and Remembrance", year: 1988),
        .init(title: "The Golden Girls", year: 1985),
        .init(title: "Cagney & Lacey", year: 1982),
        .init(title: "Peter the Great", year: 1986),
        .init(title: "The Cosby Show", year: 1984),
        .init(title: "The Jewel in the Crown", year: 1984),
        .init(title: "Hill Street Blues", year: 1981),
        .init(title: "Barney Miller", year: 1975),
        .init(title: "Marco Polo", year: 1982),
        .init(title: "Shōgun", year: 1980),
        .init(title: "Lou Grant", year: 1977),
        .init(title: "Taxi", year: 1978),
        .init(title: "Roots: The Next Generations",
              year: 1979),
        .init(title: "Holocaust", year: 1978),
        .init(title: "Edward & Mrs. Simpson", year: 1978),
        .init(title: "Roots", year: 1977),
    ]

    private static func fetchTMDBAwardsIfStale(
        _ stale: Bool, token: String,
        language: String, arabic: Bool)
        async -> (oscar: [MetaPreview],
                  emmy: [MetaPreview])? {
        guard stale else { return nil }
        async let oscarFetch = resolveAwardWinners(
            oscarBestPictureWinners, kind: "movie",
            type: "movie", token: token,
            language: language, arabic: arabic)
        async let emmyFetch = resolveAwardWinners(
            emmyWinners, kind: "tv", type: "series",
            token: token, language: language,
            arabic: arabic)
        let oscar = await oscarFetch
        let emmy = await emmyFetch
        return (oscar: oscar, emmy: emmy)
    }

    /// Resolve a winner list through TMDB search, 4 at a
    /// time (the bound Home already uses), list order
    /// preserved. Unprovable winners are dropped.
    private static func resolveAwardWinners(
        _ winners: [AwardWinner], kind: String,
        type: String, token: String,
        language: String, arabic: Bool)
        async -> [MetaPreview] {
        var byIndex: [Int: MetaPreview] = [:]
        await withTaskGroup(
            of: (Int, MetaPreview?).self) { group in
            var iterator = winners.enumerated()
                .makeIterator()
            func enqueueNext() {
                guard let (index, winner) = iterator.next()
                else { return }
                group.addTask {
                    (index, await resolveAwardWinner(
                        winner, kind: kind, type: type,
                        token: token, language: language,
                        arabic: arabic))
                }
            }
            for _ in 0..<4 { enqueueNext() }
            for await (index, preview) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let preview {
                    byIndex[index] = preview
                }
                enqueueNext()
            }
        }
        return winners.indices
            .compactMap { byIndex[$0] }
            .deduplicatedByTypeScopedID()
    }

    /// One winner, strictly: a TMDB result whose
    /// localized or original title normalizes exactly to
    /// the winner's title and whose year is the winner's
    /// year (±1 for festival-vs-release dating). No
    /// exact match, or two equally near matches, means
    /// no poster — never a guessed work.
    private static func resolveAwardWinner(
        _ winner: AwardWinner, kind: String,
        type: String, token: String,
        language: String, arabic: Bool)
        async -> MetaPreview? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let query = winner.title
                .addingPercentEncoding(
                    withAllowedCharacters: allowed)
        else { return nil }
        let path = "/search/\(kind)?query=" + query
            + "&include_adult=false&page=1"
        guard let json = await DiscoveryService.tmdbGET(
                path: path, token: token,
                language: language),
              let results = json["results"]
                as? [[String: Any]] else { return nil }
        let wanted = normalizedAwardTitle(winner.title)
        var candidates: [(distance: Int,
                          preview: MetaPreview)] = []
        for object in results {
            let titles = [
                object["title"] as? String,
                object["name"] as? String,
                object["original_title"] as? String,
                object["original_name"] as? String,
            ].compactMap { $0 }
            guard titles.contains(where: {
                normalizedAwardTitle($0) == wanted
            }) else { continue }
            let date = (object["release_date"] as? String)
                ?? (object["first_air_date"] as? String)
            guard let date,
                  let year = Int(date.prefix(4)),
                  abs(year - winner.year) <= 1,
                  let preview = tmdbPreview(
                    object, type: type, arabic: arabic),
                  preview.poster != nil else { continue }
            candidates.append(
                (distance: abs(year - winner.year),
                 preview: preview))
        }
        candidates.sort { $0.distance < $1.distance }
        guard let best = candidates.first else {
            return nil
        }
        if candidates.count > 1,
           candidates[1].distance == best.distance {
            return nil
        }
        return best.preview
    }

    /// Case/diacritic/punctuation-insensitive title
    /// identity ("Shōgun" == "Shogun", "DTF St. Louis"
    /// == "DTF St Louis"); words must still match
    /// exactly and in order.
    private static func normalizedAwardTitle(
        _ value: String) -> String {
        let folded = value.folding(
            options: [.diacriticInsensitive,
                      .caseInsensitive],
            locale: Locale(identifier: "en_US"))
        var kept = ""
        for scalar in folded.unicodeScalars
        where CharacterSet.alphanumerics.contains(scalar)
            || scalar == " " {
            kept.unicodeScalars.append(scalar)
        }
        return kept.split(separator: " ")
            .joined(separator: " ")
    }

    private static func fetchTMDBPlatformsIfStale(
        _ stale: Bool, token: String,
        language: String, arabic: Bool)
        async -> [String: PlatformCollection]? {
        guard stale else { return nil }
        return await fetchTMDBPlatforms(
            token: token, language: language,
            arabic: arabic)
    }

    private static func fetchTMDBHeroItemsIfStale(
        _ stale: Bool, token: String,
        language: String, arabic: Bool)
        async -> [MetaPreview]? {
        guard stale else { return nil }
        return await fetchTMDBHeroItems(
            token: token, language: language,
            arabic: arabic)
    }

    // MARK: Weekly trending refresh (build 43, item 4)
    //
    // The two trending rows refresh on their OWN cadence,
    // independent of platforms/hero/catalogs: every
    // 75 minutes while Home is alive, plus an age-gated
    // check on foreground return and on Home re-entry.
    // Publishing is per side (series/movies independent —
    // an empty/failed side keeps its old row), deferred
    // while focus is inside the trending rows, and gated
    // on the profile/kids/language/token identity still
    // matching at publish time. A trending publish touches
    // ONLY the trending arrays: banner and curated rows
    // are never republished by it.

    /// Identity the trending rows must still match at
    /// publish time; nil when trending must not show at
    /// all (kids profile or no TMDB token).
    private func currentTrendingIdentity() -> String? {
        guard !store.activeProfile.isKidsProfile,
              let token = DiscoveryService.tmdbToken()
        else { return nil }
        return store.activeProfileID
            + "|" + store.settings.language.rawValue
            + "|" + String(token.hashValue)
    }

    private var focusInsideTrendingRows: Bool {
        let rowID: String
        switch focus {
        case .poster(let id, _), .more(let id):
            rowID = id
        default:
            return false
        }
        return rowID == "tmdb.trendingSeries"
            || rowID == "tmdb.trendingMovies"
    }

    /// 60–90 minute cadence (75 chosen): sleep, then the
    /// age gate decides — so cover/detail interruptions
    /// that restart this task can never cause a refetch
    /// storm, and a missed tick is caught by age, not by
    /// the timer alone.
    @MainActor
    private func trendingRefreshLoop() async {
        while !Task.isCancelled {
            await refreshTrendingIfStale()
            try? await Task.sleep(
                nanoseconds: 75 * 60 * 1_000_000_000)
        }
    }

    @MainActor
    private func refreshTrendingIfStale() async {
        guard !deferHeavyLoad else { return }
        guard let identity = currentTrendingIdentity(),
              let token = DiscoveryService.tmdbToken()
        else {
            // Kids / no token: rows come down now, pending
            // publishes die with them.
            if !tmdbTrendingSeries.isEmpty
                || !tmdbTrendingMovies.isEmpty {
                tmdbTrendingSeries = []
                tmdbTrendingMovies = []
            }
            pendingTrendingSeries = nil
            pendingTrendingMovies = nil
            pendingTrendingIdentity = nil
            trendingIdentityKey = nil
            return
        }
        if trendingIdentityKey != identity {
            // Profile/token/language changed under the
            // showing rows: they belong to the old identity
            // and come down before anything new publishes.
            tmdbTrendingSeries = []
            tmdbTrendingMovies = []
            pendingTrendingSeries = nil
            pendingTrendingMovies = nil
            pendingTrendingIdentity = nil
            trendingIdentityKey = identity
        }
        let arabic = store.settings.language == .arabic
        let language = arabic ? "ar-SA" : "en-US"
        let cacheKey = language + "|"
            + String(token.hashValue)
        var entry = HomeTMDBCache.trending[cacheKey]
            ?? HomeTMDBCache.TrendingEntry()
        // Show the cache first (stale-while-revalidate),
        // per side, through the same deferred publish.
        publishTrending(
            series: entry.series.isEmpty
                ? nil : entry.series,
            movies: entry.movies.isEmpty
                ? nil : entry.movies,
            identity: identity)
        let staleAfter: TimeInterval = 75 * 60
        let seriesStale = entry.seriesAt.map {
            Date().timeIntervalSince($0) >= staleAfter
        } ?? true
        let moviesStale = entry.moviesAt.map {
            Date().timeIntervalSince($0) >= staleAfter
        } ?? true
        guard seriesStale || moviesStale else { return }
        async let seriesFetch =
            Self.fetchTMDBTrendingSideIfStale(
                seriesStale, path: "/trending/tv/week?page=1",
                type: "series", token: token,
                language: language, arabic: arabic)
        async let moviesFetch =
            Self.fetchTMDBTrendingSideIfStale(
                moviesStale,
                path: "/trending/movie/week?page=1",
                type: "movie", token: token,
                language: language, arabic: arabic)
        let freshSeries = await seriesFetch
        let freshMovies = await moviesFetch
        guard !Task.isCancelled else { return }
        // Identity re-check BEFORE publish: a profile/kids/
        // token/language switch mid-flight drops the whole
        // result (no adult trending on a kids profile).
        guard currentTrendingIdentity() == identity else {
            return
        }
        // Per-side cache + publish: only a non-empty side
        // replaces its row and its stamp; an empty/failed
        // side keeps the old row and stays stale for the
        // next check instead of hiding behind a fresh stamp.
        if let freshSeries, !freshSeries.isEmpty {
            entry.series = freshSeries
            entry.seriesAt = Date()
        }
        if let freshMovies, !freshMovies.isEmpty {
            entry.movies = freshMovies
            entry.moviesAt = Date()
        }
        HomeTMDBCache.trending[cacheKey] = entry
        publishTrending(
            series: freshSeries?.isEmpty == false
                ? freshSeries : nil,
            movies: freshMovies?.isEmpty == false
                ? freshMovies : nil,
            identity: identity)
    }

    private static func fetchTMDBTrendingSideIfStale(
        _ stale: Bool, path: String, type: String,
        token: String, language: String, arabic: Bool)
        async -> [MetaPreview]? {
        guard stale else { return nil }
        return await fetchTMDBTrendingSide(
            path: path, type: type, token: token,
            language: language, arabic: arabic)
    }

    /// Publish fresh trending sides — or park them while
    /// focus is inside the trending rows, so posters never
    /// swap under the cursor. Identity is re-verified
    /// here too; a mismatch drops the publish outright.
    private func publishTrending(
        series: [MetaPreview]?,
        movies: [MetaPreview]?,
        identity: String) {
        guard series != nil || movies != nil else { return }
        guard currentTrendingIdentity() == identity else {
            return
        }
        if focusInsideTrendingRows {
            if let series { pendingTrendingSeries = series }
            if let movies { pendingTrendingMovies = movies }
            pendingTrendingIdentity = identity
            return
        }
        applyTrending(series: series, movies: movies)
    }

    private func applyTrending(
        series: [MetaPreview]?,
        movies: [MetaPreview]?) {
        if let series, !series.isEmpty,
           series != tmdbTrendingSeries {
            tmdbTrendingSeries = series
        }
        if let movies, !movies.isEmpty,
           movies != tmdbTrendingMovies {
            tmdbTrendingMovies = movies
        }
    }

    /// Focus left the trending rows: land any deferred
    /// publish (identity re-checked; stale identity drops).
    private func flushPendingTrending() {
        guard pendingTrendingSeries != nil
                || pendingTrendingMovies != nil,
              !focusInsideTrendingRows else { return }
        let series = pendingTrendingSeries
        let movies = pendingTrendingMovies
        let identity = pendingTrendingIdentity
        pendingTrendingSeries = nil
        pendingTrendingMovies = nil
        pendingTrendingIdentity = nil
        guard let identity,
              currentTrendingIdentity() == identity
        else { return }
        applyTrending(series: series, movies: movies)
    }

    /// All 13 platforms concurrently (4 at a time, the
    /// catalog-fetch bound Home already uses).
    private static func fetchTMDBPlatforms(
        token: String, language: String, arabic: Bool)
        async -> [String: PlatformCollection] {
        let providerIDs = await resolveProviderIDs(
            token: token)
        var collected: [String: PlatformCollection] = [:]
        await withTaskGroup(
            of: PlatformCollection?.self) { group in
            var iterator = platformDefs.makeIterator()
            func enqueueNext() {
                guard let def = iterator.next() else {
                    return
                }
                let ids = providerIDs[def.id] ?? []
                group.addTask {
                    await fetchTMDBPlatform(
                        def: def, providerIDs: ids,
                        token: token, language: language,
                        arabic: arabic)
                }
            }
            for _ in 0..<min(4, platformDefs.count) {
                enqueueNext()
            }
            for await collection in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let collection {
                    collected[collection.id] = collection
                }
                enqueueNext()
            }
        }
        return collected
    }

    /// Provider ids per platform: confident hardcoded ids
    /// union exact-name matches from TMDB's provider
    /// lists (SA + US, tv + movie). Exact-name only, so
    /// "Netflix basic with Ads" / "… Amazon Channel"
    /// variants never sneak in; OSN+/شاهد resolve purely
    /// by name here instead of a guessed id.
    private static func resolveProviderIDs(token: String)
        async -> [String: [Int]] {
        var byName: [String: Set<Int>] = [:]
        let paths = [
            "/watch/providers/tv?watch_region=SA",
            "/watch/providers/movie?watch_region=SA",
            "/watch/providers/tv?watch_region=US",
            "/watch/providers/movie?watch_region=US",
        ]
        await withTaskGroup(
            of: [[String: Any]].self) { group in
            for path in paths {
                group.addTask {
                    let json = await DiscoveryService
                        .tmdbGET(path: path, token: token)
                    return json?["results"]
                        as? [[String: Any]] ?? []
                }
            }
            for await results in group {
                for entry in results {
                    guard let id = (entry["provider_id"]
                        as? NSNumber)?.intValue,
                          let name = entry["provider_name"]
                        as? String else { continue }
                    let normalized = name.lowercased()
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    byName[normalized, default: []]
                        .insert(id)
                }
            }
        }
        var resolved: [String: [Int]] = [:]
        for def in platformDefs {
            var ids = Set(def.tmdbProviderIDs)
            for name in def.tmdbProviderNames {
                ids.formUnion(byName[name.lowercased()]
                              ?? [])
            }
            resolved[def.id] = ids.sorted()
        }
        return resolved
    }

    /// One platform's real top series + movies. Saudi
    /// region first; a type that comes back empty in SA
    /// (Hulu/Peacock/HBO… are not sold there) falls back
    /// to the US catalog for that type, so the tile still
    /// opens the platform's real titles.
    private static func fetchTMDBPlatform(
        def: PlatformDef, providerIDs: [Int],
        token: String, language: String, arabic: Bool)
        async -> PlatformCollection? {
        async let saSeries = discoverItems(
            kind: "tv", providerIDs: providerIDs,
            region: "SA", token: token,
            language: language, arabic: arabic)
        async let saMovies = discoverItems(
            kind: "movie", providerIDs: providerIDs,
            region: "SA", token: token,
            language: language, arabic: arabic)
        var series = await saSeries
        var movies = await saMovies
        if series.isEmpty {
            series = await discoverItems(
                kind: "tv", providerIDs: providerIDs,
                region: "US", token: token,
                language: language, arabic: arabic)
        }
        if movies.isEmpty {
            movies = await discoverItems(
                kind: "movie", providerIDs: providerIDs,
                region: "US", token: token,
                language: language, arabic: arabic)
        }
        // Round 11 fallbacks (Showtime empty on device):
        // 1) network catalog for series (Showtime merged
        //    into Paramount+; provider 37 returns nothing
        //    while network 67 holds its originals).
        // 2) provider retry WITHOUT the monetization
        //    filter, in case the catalog is rent/buy-only
        //    in both regions.
        if series.isEmpty, !def.tmdbNetworkIDs.isEmpty {
            series = await discoverNetworkItems(
                networkIDs: def.tmdbNetworkIDs,
                token: token, language: language,
                arabic: arabic)
        }
        if series.isEmpty, !providerIDs.isEmpty {
            series = await discoverItems(
                kind: "tv", providerIDs: providerIDs,
                region: "US", token: token,
                language: language, arabic: arabic,
                monetizationFilter: false)
        }
        if movies.isEmpty, !providerIDs.isEmpty {
            movies = await discoverItems(
                kind: "movie", providerIDs: providerIDs,
                region: "US", token: token,
                language: language, arabic: arabic,
                monetizationFilter: false)
        }
        guard !series.isEmpty || !movies.isEmpty
        else { return nil }
        return PlatformCollection(
            id: def.id, name: def.name,
            series: Array(series
                .deduplicatedByTypeScopedID().prefix(40)),
            movies: Array(movies
                .deduplicatedByTypeScopedID().prefix(40)),
            detected: true, fromTMDB: true)
    }

    /// Series by TMDB network (round 11 Showtime fix):
    /// region-independent, so no watch_region needed.
    private static func discoverNetworkItems(
        networkIDs: [Int], token: String,
        language: String, arabic: Bool)
        async -> [MetaPreview] {
        let networks = networkIDs
            .map(String.init).joined(separator: "%7C")
        let path = "/discover/tv"
            + "?sort_by=popularity.desc"
            + "&with_networks=\(networks)"
            + "&include_adult=false&page=1"
        guard let json = await DiscoveryService.tmdbGET(
                path: path, token: token,
                language: language),
              let results = json["results"]
                as? [[String: Any]] else { return [] }
        return results.compactMap {
            tmdbPreview($0, type: "series",
                        arabic: arabic)
        }
    }

    private static func discoverItems(
        kind: String, providerIDs: [Int], region: String,
        token: String, language: String, arabic: Bool,
        monetizationFilter: Bool = true)
        async -> [MetaPreview] {
        guard !providerIDs.isEmpty else { return [] }
        // Pipe = OR on TMDB; percent-encoded for the URL.
        let providers = providerIDs
            .map(String.init).joined(separator: "%7C")
        let path = "/discover/\(kind)"
            + "?sort_by=popularity.desc"
            + "&watch_region=\(region)"
            + "&with_watch_providers=\(providers)"
            + (monetizationFilter
               ? "&with_watch_monetization_types="
                   + "flatrate%7Cads%7Cfree"
               : "")
            + "&include_adult=false&page=1"
        guard let json = await DiscoveryService.tmdbGET(
                path: path, token: token,
                language: language),
              let results = json["results"]
                as? [[String: Any]] else { return [] }
        let type = kind == "tv" ? "series" : "movie"
        return results.compactMap {
            tmdbPreview($0, type: type, arabic: arabic)
        }
    }

    /// One trending side: TMDB trending this week, pages
    /// 1-2 (build 63: page 2 feeds «أعمال أكثر» beyond
    /// the 15 shown), kept in TMDB's own trending order.
    /// Poster required
    /// — these are poster rows; no vote/animation filter,
    /// the row is the real trending list. People entries
    /// are dropped. (Build 43: sides fetch/publish
    /// independently; there is no both-sides fetch.)
    private static func fetchTMDBTrendingSide(
        path: String, type: String, token: String,
        language: String, arabic: Bool)
        async -> [MetaPreview] {
        var collected: [MetaPreview] = []
        for pagePath in [path, path.replacingOccurrences(
                of: "page=1", with: "page=2")] {
            guard let json = await DiscoveryService.tmdbGET(
                    path: pagePath, token: token,
                    language: language),
                  let results = json["results"]
                    as? [[String: Any]] else { break }
            collected += results.compactMap {
                object -> MetaPreview? in
                if let mediaType = object["media_type"]
                    as? String,
                   mediaType != "tv", mediaType != "movie" {
                    return nil
                }
                guard let preview = tmdbPreview(
                        object, type: type, arabic: arabic),
                      preview.poster != nil else { return nil }
                return preview
            }
        }
        return Array(collected
            .deduplicatedByTypeScopedID().prefix(40))
    }

    /// Banner pool wideners: trending this week (2 pages
    /// each) + all-time popular with a vote floor, series
    /// and movies. Only banner-worthy titles survive
    /// (backdrop + real synopsis, no animation).
    private static func fetchTMDBHeroItems(
        token: String, language: String, arabic: Bool)
        async -> [MetaPreview] {
        let jobs: [(path: String, type: String)] = [
            ("/trending/tv/week?page=1", "series"),
            ("/trending/tv/week?page=2", "series"),
            ("/trending/movie/week?page=1", "movie"),
            ("/trending/movie/week?page=2", "movie"),
            ("/discover/tv?sort_by=popularity.desc"
                + "&vote_count.gte=300"
                + "&include_adult=false&page=1", "series"),
            ("/discover/movie?sort_by=popularity.desc"
                + "&vote_count.gte=500"
                + "&include_adult=false&page=1", "movie"),
        ]
        var collected: [MetaPreview] = []
        await withTaskGroup(
            of: [MetaPreview].self) { group in
            for job in jobs {
                group.addTask {
                    guard let json = await DiscoveryService
                            .tmdbGET(path: job.path,
                                     token: token,
                                     language: language),
                          let results = json["results"]
                            as? [[String: Any]]
                    else { return [] }
                    return results.compactMap { object in
                        // Trending can mix people in.
                        if let mediaType = object[
                                "media_type"] as? String,
                           mediaType != "tv",
                           mediaType != "movie" {
                            return nil
                        }
                        let genreIDs = (object["genre_ids"]
                            as? [NSNumber])?
                            .map(\.intValue) ?? []
                        guard !genreIDs.contains(16)
                        else { return nil }
                        let vote = (object["vote_average"]
                            as? NSNumber)?.doubleValue ?? 0
                        guard vote >= 6.0 else { return nil }
                        return tmdbPreview(
                            object, type: job.type,
                            arabic: arabic)
                    }
                }
            }
            for await items in group {
                collected.append(contentsOf: items)
            }
        }
        return Array(collected
            .filter { isBannerWorthy($0) }
            .deduplicatedByTypeScopedID().prefix(60))
    }

    /// TMDB list object -> MetaPreview. Backdrop at
    /// `original` (highest TMDB size; PosterImage
    /// downsamples on decode), poster w500. The vote is
    /// TMDB's — heroMetaLine labels it TMDB for tmdb: ids,
    /// never IMDb.
    private static func tmdbPreview(
        _ object: [String: Any], type: String,
        arabic: Bool) -> MetaPreview? {
        guard let tmdbID = (object["id"] as? NSNumber)?
                .intValue,
              (1...999_999_999).contains(tmdbID),
              let rawName = (object["title"] as? String)
                ?? (object["name"] as? String),
              !rawName.trimmingCharacters(
                    in: .whitespaces).isEmpty
        else { return nil }
        let date = (object["release_date"] as? String)
            ?? (object["first_air_date"] as? String)
        let vote = (object["vote_average"] as? NSNumber)?
            .doubleValue
        let genreIDs = (object["genre_ids"] as? [NSNumber])?
            .map(\.intValue) ?? []
        return MetaPreview(
            id: "tmdb:\(tmdbID)", type: type,
            name: String(rawName.prefix(300)),
            poster: tmdbImageURL(
                object["poster_path"] as? String,
                size: "w500"),
            background: tmdbImageURL(
                object["backdrop_path"] as? String,
                size: "original"),
            description: (object["overview"] as? String)
                .map { String($0.prefix(2_000)) },
            releaseInfo: date.flatMap {
                let year = String($0.prefix(4))
                return year.count == 4
                    && year.allSatisfy({ $0.isNumber })
                    ? year : nil
            },
            imdbRating: vote.flatMap {
                $0 > 0 && $0 <= 10
                    ? FlexibleDouble(value: $0) : nil
            },
            genres: genreNames(genreIDs, arabic: arabic))
    }

    private static func tmdbImageURL(
        _ path: String?, size: String) -> String? {
        // TMDB image paths are "/abc.jpg"; anything else
        // is not interpolated (same guard as
        // DiscoveryService.imageURL).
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

    private static func genreNames(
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

    // MARK: Banner clearlogo from TMDB images

    /// Fetch (once per title per session) the clearlogo
    /// for the title now on the banner when its meta has
    /// none. Arabic logo first, then English, then
    /// language-neutral — the official artwork, with the
    /// auto-shrinking text title as fallback meanwhile.
    @MainActor
    private func loadHeroLogoIfNeeded() async {
        guard let hero = displayedHero,
              hero.logo == nil,
              heroLogoURLs[hero.typeScopedID] == nil,
              !heroLogoAttempted.contains(
                hero.typeScopedID),
              let token = DiscoveryService.tmdbToken()
        else { return }
        heroLogoAttempted.insert(hero.typeScopedID)
        if let cached = HomeTMDBCache.logos[
                hero.typeScopedID] {
            heroLogoURLs[hero.typeScopedID] = cached
            LogoArtwork.warm(
                logoURLString: cached, priority: .visible)
            return
        }
        guard let url = await Self.fetchHeroLogoURL(
                item: hero, token: token),
              !Task.isCancelled else { return }
        HomeTMDBCache.logos[hero.typeScopedID] = url
        heroLogoURLs[hero.typeScopedID] = url
        // Warm the shared image cache too (build 44):
        // the URL alone left the bitmap cold for the
        // banner, detail page and player alike.
        LogoArtwork.warm(
            logoURLString: url, priority: .visible)
    }

    /// Warm the logo cache for the first TMDB banner
    /// titles so rotation does not pop text -> logo.
    @MainActor
    private func prefetchHeroLogos(token: String) async {
        let targets = tmdbHeroItems.prefix(12).filter {
            $0.logo == nil
                && HomeTMDBCache.logos[$0.typeScopedID]
                    == nil
        }
        guard !targets.isEmpty else { return }
        await withTaskGroup(
            of: (String, String?).self) { group in
            var iterator = targets.makeIterator()
            func enqueueNext() {
                guard let item = iterator.next() else {
                    return
                }
                group.addTask {
                    (item.typeScopedID,
                     await Self.fetchHeroLogoURL(
                        item: item, token: token))
                }
            }
            for _ in 0..<min(4, targets.count) {
                enqueueNext()
            }
            for await (key, url) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let url {
                    HomeTMDBCache.logos[key] = url
                    heroLogoURLs[key] = url
                    LogoArtwork.warm(
                        logoURLString: url,
                        priority: .prefetch)
                }
                heroLogoAttempted.insert(key)
                enqueueNext()
            }
        }
    }

    private static func fetchHeroLogoURL(
        item: MetaPreview, token: String) async
        -> String? {
        // Build 44, item 2: one TMDB logo fetch/ranking/
        // size (LogoArtwork, w780) shared with the detail
        // warm and the player, instead of Home's private
        // w500 copy that never shared a cache key.
        // `token` stays in the signature for the callers'
        // has-token gate; LogoArtwork re-reads the saved
        // token itself.
        _ = token
        return await LogoArtwork.fetchTMDBLogoURL(
            metaID: item.id, type: item.type,
            imdbID: item.resolvedIMDbID)
    }
}

/// One Home poster row. Deliberately simpler than the shared
/// PosterRow (Components.swift): focus is Home's single
/// FocusState (so banner-down, detail-return restore and
/// scroll position all speak the same language), focus only
/// scales the poster with a snowy-glass border, and
/// the row NEVER claims
/// focus on appear — the old restore-on-appear yanked focus
/// whenever a lazy row scrolled into existence.
///
/// Build 64: the horizontal ScrollView follows the UI
/// language direction — whole-platform Arabic RTL, so in
/// Arabic the first poster is at the physical right and
/// the row runs right-to-left (Left = next, Right =
/// previous, «أعمال أكثر» at the far left end).
/// defaultScrollAnchor(.leading) pins the initial scroll
/// position to the leading edge, fixing the old RTL
/// off-screen anchoring that forced LTR rows;
/// scrollClipDisabled + cell-level zIndex keep the
/// focused/trailer-expanded card unclipped and fully
/// above its neighbours.
private struct HomePosterRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    let rowID: String
    let title: String
    let items: [MetaPreview]
    /// Top-10 rows: rank number over each poster's corner.
    var ranked: Bool = false
    /// أكمل المشاهدة: saved progress (0...1) per item id.
    var progressByItemID: [String: Double] = [:]
    /// أكمل المشاهدة wide-card details per item id.
    var continueDetails:
        [String: HomeView.ContinueDetail] = [:]
    /// أكمل المشاهدة renders wide 16:9 cards (backdrop +
    /// episode badge + progress + time remaining) instead
    /// of portrait posters (round 9, item 8). Every other
    /// row keeps portrait posters only (standard 320x480
    /// via WamdaMetrics, no title beneath — round 10).
    var wideCards: Bool = false
    /// Build 54 «السلاسل»: collection cards open the
    /// collection page via this instead of pushing
    /// DetailView through NavigationLink(value:).
    var onSelect: ((MetaPreview) -> Void)? = nil
    /// Build 63: opens this row's «أعمال أكثر» grid.
    /// Every poster row ends with that stop.
    var onMore: (() -> Void)? = nil
    /// Build 64: gold award logo beside the row title
    /// (Oscar trophy cup / Emmy crown).
    var award: HomeView.AwardBadge? = nil
    /// Build 64: أكمل المشاهدة long-press «صفحة العمل».
    var onOpenDetail: ((MetaPreview) -> Void)? = nil
    /// Build 64: أكمل المشاهدة long-press «حذف العمل»
    /// already hid the title; Home moves focus.
    var onContinueRemoved: ((MetaPreview) -> Void)? = nil
    @FocusState.Binding var focus: HomeView.HomeFocus?
    /// Build 65: item whose trailer preview actually
    /// expanded (reported by PosterCard), so its cell
    /// paints above neighbours even if focus-state
    /// equality lags the expansion animation.
    @State private var expandedItemID: String?
    /// Build 65: أكمل المشاهدة long-press menu target
    /// + plain-press suppression window.
    @State private var cwMenuMeta: MetaPreview?
    @State private var cwSuppressUntil = Date.distantPast
    @FocusState private var cwMenuFocus: String?

    init(rowID: String, title: String, items: [MetaPreview],
         ranked: Bool = false,
         progressByItemID: [String: Double] = [:],
         continueDetails:
             [String: HomeView.ContinueDetail] = [:],
         wideCards: Bool = false,
         award: HomeView.AwardBadge? = nil,
         focus: FocusState<HomeView.HomeFocus?>.Binding,
         onSelect: ((MetaPreview) -> Void)? = nil,
         onMore: (() -> Void)? = nil,
         onOpenDetail: ((MetaPreview) -> Void)? = nil,
         onContinueRemoved:
             ((MetaPreview) -> Void)? = nil) {
        self.rowID = rowID
        self.title = title
        self.ranked = ranked
        self.progressByItemID = progressByItemID
        self.continueDetails = continueDetails
        self.wideCards = wideCards
        self.award = award
        self.onSelect = onSelect
        self.onMore = onMore
        self.onOpenDetail = onOpenDetail
        self.onContinueRemoved = onContinueRemoved
        // Items arrive de-duplicated (type-scoped) from the
        // cached row builders; re-deduping here ran a Set
        // pass per row on every focus move.
        self.items = Array(items.prefix(60))
        self._focus = focus
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 16) {
                Text(title)
                    .font(WamdaTypography.font(
                        store.settings,
                        size: WamdaMetrics.rowTitleSize,
                        weight: .bold))
                    .foregroundColor(
                        store.palette.primaryText)
                    .shadow(color: .black.opacity(0.45),
                            radius: 8, y: 2)
                    // Complete row titles: wrap, never clip.
                    .lineLimit(2)
                    .fixedSize(horizontal: false,
                               vertical: true)
                // Build 65: logo at the END of the title
                // word (physical left in Arabic RTL),
                // same height for all three logos.
                if let award,
                   let url = Bundle.main.url(
                       forResource: award.logoResource,
                       withExtension: "png"),
                   let image = UIImage(
                       contentsOfFile: url.path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(height:
                            WamdaMetrics.rowTitleSize * 1.2)
                        .shadow(color: Color(
                                    red: 0.83, green: 0.60,
                                    blue: 0.16)
                                    .opacity(0.45),
                                radius: 8, y: 2)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 90 + leadingChromeInset)
            .padding(.trailing, 90)
            .frame(maxWidth: .infinity, alignment: .leading)

            // Build 63: NO ScrollViewReader / programmatic
            // scrollTo in rows. The outer vertical
            // ScrollView is Home's one programmatic scroll
            // owner (banner / banner-down only); inside a
            // row the tvOS focus engine alone scrolls, so
            // a preview expansion or a focus move can
            // never fight a scrollTo and jump.
            ScrollView(.horizontal, showsIndicators: false) {
                // Spacing/padding sized for the round-8
                // larger posters (standard 320x480 via
                // WamdaMetrics): the focus scale needs
                // ~16pt each side, so 36 spacing and 28
                // vertical padding keep the focused poster
                // unclipped and clear of its neighbours.
                // Wide continue cards (520 wide, scale
                // 1.05) need ~13pt — same spacing covers.
                LazyHStack(alignment: .top, spacing: 36) {
                    ForEach(Array(items.enumerated()),
                            id: \.element.typeScopedID) {
                        index, meta in
                        Group {
                            if let onSelect {
                                Button {
                                    // Build 65: a long press
                                    // that opened the CW menu
                                    // must not also play.
                                    guard Date()
                                        > cwSuppressUntil
                                    else { return }
                                    onSelect(meta)
                                } label: {
                                    rowCard(index: index,
                                            meta: meta)
                                }
                                .simultaneousGesture(
                                    LongPressGesture(
                                        minimumDuration: 0.45)
                                        .onEnded { _ in
                                            guard wideCards
                                            else { return }
                                            cwSuppressUntil =
                                                Date()
                                                .addingTimeInterval(1.5)
                                            cwMenuMeta = meta
                                        })
                            } else {
                                NavigationLink(value: meta) {
                                    rowCard(index: index,
                                            meta: meta)
                                }
                            }
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.05,
                                cornerRadius: wideCards
                                    ? 20
                                    : store.palette
                                        .cardCornerRadius))
                        .focused($focus, equals: .poster(
                            rowID: rowID,
                            itemID: meta.typeScopedID))
                        .id(meta.typeScopedID)
                        // Build 64: zIndex on the direct
                        // LazyHStack child (the button
                        // style's / PosterCard's zIndex is
                        // inside the label and never lifted
                        // the card over a neighbour cell) —
                        // the trailer-expanded poster paints
                        // fully above its neighbours.
                        .zIndex(expandedItemID
                                    == meta.typeScopedID
                                ? 20
                                : focus == .poster(
                                    rowID: rowID,
                                    itemID: meta.typeScopedID)
                                ? 10 : 0)
                    }
                    // Build 63: every poster row ends with
                    // «أعمال أكثر» — the word alone, written
                    // vertically, NO box, border or
                    // background in any state. Focus shows
                    // as brighter/larger text only.
                    if let onMore {
                        Button {
                            onMore()
                        } label: {
                            MoreWorksLabel(
                                text: store.tr(
                                    "أعمال أكثر",
                                    "More Works"),
                                height: wideCards
                                    ? 292
                                    : WamdaMetrics
                                        .portraitWidth(
                                            store.settings)
                                        * 1.5)
                        }
                        .buttonStyle(MoreWorksButtonStyle())
                        .focused($focus, equals: .more(
                            rowID: rowID))
                        .id("more|\(rowID)")
                        .accessibilityLabel(store.tr(
                            "أعمال أكثر", "More Works"))
                    }
                }
                // Build 64: row runs in the UI direction
                // (Arabic right-to-left, first poster at
                // the physical right); the overlay sidebar
                // clearance is on the leading end.
                .padding(.leading, 90 + leadingChromeInset)
                .padding(.trailing, 90)
                // Room for the focus scale so the focused
                // poster is never clipped by the row.
                .padding(.vertical, 28)
            }
            .environment(\.layoutDirection,
                         store.settings.language
                            .layoutDirection)
            .defaultScrollAnchor(.leading)
            .scrollClipDisabled()
            .frame(maxWidth: .infinity)
            // One focus section per row: up/down between rows
            // lands on the nearest poster first, then remembers
            // the column you left each row at.
            .focusSection()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focus) { _, newValue in
            if case .poster(_, let itemID) = newValue,
               itemID == expandedItemID {
                return
            }
            expandedItemID = nil
        }
        .overlay {
            if let cwMenuMeta {
                cwMenuOverlay(cwMenuMeta)
            }
        }
    }

    /// Build 65: أكمل المشاهدة long-press options —
    /// exactly «حذف العمل» / «صفحة العمل», focusable
    /// and remote-controllable; Back returns focus to
    /// the card; plain press still plays the episode.
    private func cwMenuOverlay(_ meta: MetaPreview)
        -> some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(spacing: 18) {
                Text(meta.name)
                    .font(WamdaTypography.font(
                        store.settings, size: 30,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Button {
                    cwMenuMeta = nil
                    store.hideFromContinueWatching(
                        type: meta.type, metaID: meta.id)
                    onContinueRemoved?(meta)
                } label: {
                    Label(store.tr("حذف العمل",
                                   "Remove Title"),
                          systemImage: "trash")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 16))
                .focused($cwMenuFocus, equals: "delete")
                Button {
                    cwMenuMeta = nil
                    onOpenDetail?(meta)
                } label: {
                    Label(store.tr("صفحة العمل",
                                   "Title Page"),
                          systemImage: "info.circle")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 16))
                .focused($cwMenuFocus, equals: "detail")
            }
            .padding(36)
            .background(
                Color.black.opacity(0.72),
                in: RoundedRectangle(cornerRadius: 24,
                                     style: .continuous))
        }
        .onAppear { cwMenuFocus = "delete" }
        .onExitCommand {
            cwMenuMeta = nil
            focus = .poster(rowID: rowID,
                            itemID: meta.typeScopedID)
        }
        .onMoveCommand { direction in
            // Trap left/right inside the menu; up/down
            // move between the two options natively.
            if direction == .left
                || direction == .right {
                return
            }
        }
    }

    /// Card body shared by NavigationLink rows and the
    /// «السلاسل» Button row (build 54).
    @ViewBuilder
    private func rowCard(index: Int, meta: MetaPreview)
        -> some View {
        if wideCards {
            ContinueWideCard(
                meta: meta,
                progress: progressByItemID[
                    meta.typeScopedID] ?? 0,
                detail: continueDetails[
                    meta.typeScopedID],
                onOpenDetail: onOpenDetail,
                onContinueRemoved: onContinueRemoved)
        } else {
            // Build 63: no onPreviewExpanded scrollTo —
            // the focus engine owns row scrolling (see
            // the ScrollView comment above).
            portraitCard(meta,
                         rank: ranked ? index + 1 : nil,
                         onPreviewExpanded: {
                             expandedItemID =
                                 meta.typeScopedID
                         })
        }
    }

    /// Portrait poster only (correct 2:3 aspect, whole
    /// poster uncropped inside PosterCard, standard
    /// 320x480, NO title beneath — round 10 item 2),
    /// forced portrait on Home regardless of the global
    /// poster-shape setting.
    @ViewBuilder
    private func portraitCard(_ meta: MetaPreview,
                              rank: Int?,
                              onPreviewExpanded: (() -> Void)? = nil) -> some View {
        PosterCard(meta: meta, showsTitleBelow: false,
                   shapeOverride: .portrait,
                   onPreviewExpanded: onPreviewExpanded)
            .overlay(alignment: .bottomLeading) {
                if let rank {
                    Text(rankLabel(rank))
                        .font(WamdaTypography
                            .displayFont(
                                store.settings,
                                size: 92,
                                weight: .bold))
                        .foregroundColor(.white)
                        .shadow(
                            color: .black.opacity(0.85),
                            radius: 6, y: 3)
                        .padding(.leading, 10)
                        .padding(.bottom, 20)
                        .allowsHitTesting(false)
                }
            }
    }
    /// Rank in Arabic-Indic digits (١…١٠) in Arabic UI,
    /// matching the أفضل ١٠ row titles.
    private func rankLabel(_ rank: Int) -> String {
        guard store.settings.language == .arabic
        else { return "\(rank)" }
        let digits = ["٠", "١", "٢", "٣", "٤",
                      "٥", "٦", "٧", "٨", "٩"]
        return String(rank).compactMap {
            $0.wholeNumberValue.map { digits[$0] }
        }.joined()
    }
}

/// أكمل المشاهدة wide card (round 9, item 8): 16:9
/// backdrop (poster fallback), episode badge (S1 E1)
/// top-leading, title + time remaining over a bottom
/// gradient, progress bar along the bottom edge. Focus
/// ring/scale come from WamdaScaleFocusButtonStyle at
/// the call site, sized to this card.
private struct ContinueWideCard: View {
    @EnvironmentObject private var store: AppStore
    let meta: MetaPreview
    let progress: Double
    let detail: HomeView.ContinueDetail?
    /// Build 64: long-press «صفحة العمل» / «حذف العمل»
    /// follow-up (Home moves focus after a delete).
    var onOpenDetail: ((MetaPreview) -> Void)? = nil
    var onContinueRemoved: ((MetaPreview) -> Void)? = nil

    private var width: CGFloat { 520 }
    private var height: CGFloat { 292 }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            PosterImage(
                urlString: meta.background ?? meta.poster,
                title: meta.name, kind: .backdrop,
                fallbackURLString: meta.poster,
                maxPixelSize: 1100)
                .frame(width: width, height: height)
            // Season reached poster (بوستر كل موسم)
            // crossfades over the backdrop when known.
            if let seasonPoster = detail?.seasonPosterURL {
                PosterImage(
                    urlString: seasonPoster,
                    title: meta.name, kind: .backdrop,
                    maxPixelSize: 1100,
                    showsPlaceholder: false,
                    contentMode: .fill,
                    imageAlignment: .top)
                    .frame(width: width, height: height)
                    .id(seasonPoster)
                    .transition(.opacity)
            }
            LinearGradient(
                colors: [.clear,
                         Color.black.opacity(0.55),
                         Color.black.opacity(0.88)],
                startPoint: .center, endPoint: .bottom)
                .frame(width: width, height: height)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    if let episode = detail?.episodeLabel {
                        Text(episode)
                            .font(WamdaTypography.font(
                                store.settings, size: 24,
                                weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.black
                                        .opacity(0.62)))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(
                                        Color.white
                                            .opacity(0.35),
                                        lineWidth: 1))
                            .environment(\.layoutDirection,
                                         .leftToRight)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 40))
                        .foregroundColor(
                            Color.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.5),
                                radius: 6, y: 2)
                }
                Spacer(minLength: 0)
                Text(meta.name)
                    .font(WamdaTypography.font(
                        store.settings, size: 30,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: width - 48,
                           alignment: .leading)
                if let remaining = detail?.remainingLabel {
                    Text(remaining)
                        .font(WamdaTypography.font(
                            store.settings, size: 24,
                            weight: .semibold))
                        .foregroundColor(
                            Color.white.opacity(0.88))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 26)
            .frame(width: width, height: height,
                   alignment: .topLeading)
            // Progress bar on the bottom edge, inset so the
            // rounded corners never clip it.
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.28))
                Capsule()
                    .fill(Color.white)
                    .frame(width: (width - 48)
                        * min(max(progress, 0), 1))
            }
            .frame(width: width - 48, height: 9)
            .padding(.leading, 24)
            .padding(.bottom, 13)
            .shadow(color: .black.opacity(0.6),
                    radius: 4, y: 1)
            .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.7),
                   value: detail?.seasonPosterURL)
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(
            cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20,
                             style: .continuous)
                .stroke(Color.white.opacity(0.14),
                        lineWidth: 1))
        .shadow(color: .black.opacity(0.45),
                radius: 16, y: 7)
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .accessibilityLabel(meta.name)

    }
}

/// Home scroll offset (content minY) for the chrome fade.
private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// One streaming-platform tile (Home row 8), round 9
/// design (item 11, Rakan's chosen model): a poster
/// wall — two rows of the platform's real top-title
/// posters behind the platform name, centered with a
/// brand-color glow separating it from the wall, and
/// bottom dimming. Round 10 (item 7): the wall MOVES
/// only while this tile is focused; every unfocused
/// tile is completely static (no timer/animation, and
/// a single poster set instead of the duplicated loop
/// set — half the image views for 12 of 13 tiles).
/// The focused wall is a duplicated-content offset
/// loop (linear repeat-forever transform, no per-frame
/// body work), clearly visible (~30pt/s) but smooth,
/// and never runs under Reduce Motion. Fallback tiles
/// (no TMDB token / no data) keep the same centered
/// name + glow over a brand gradient. Snowy-glass
/// focus border/glow like everywhere on Home; the tile
/// itself never moves, so focus geometry is untouched.
private struct PlatformTile: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    let platform: HomeView.PlatformCollection
    /// Explicit focus from Home's FocusState (round 11).
    /// The wall used to run a repeatForever animation
    /// gated on the isFocused environment; losing focus
    /// set the phase back but never cancelled the
    /// repeating animation, so every tile the cursor had
    /// passed kept sliding on device. Now the offset is
    /// computed from a TimelineView that exists ONLY
    /// while this tile is focused — unfocused tiles have
    /// no timer, no animation, one static poster set.
    let isTileFocused: Bool
    private var isFocused: Bool { isTileFocused }
    /// Wall posters, computed once per platform data
    /// change — the filter/dedup used to re-run on every
    /// body pass of every tile (every focus move).
    @State private var cachedWallPosters: [MetaPreview] = []

    private var tileWidth: CGFloat { 480 }
    private var tileHeight: CGFloat { 270 }
    /// Wall poster: 2:3 portrait, two rows fill the tile.
    private var wallPosterWidth: CGFloat { 88 }
    private var wallPosterHeight: CGFloat { 132 }
    private var wallSpacing: CGFloat { 6 }
    /// Posters per wall row; one set is wider than the
    /// tile, duplicated once for the seamless loop.
    private var wallCount: Int { 7 }
    private var wallRowWidth: CGFloat {
        CGFloat(wallCount)
            * (wallPosterWidth + wallSpacing)
    }

    private var wallPosters: [MetaPreview] {
        cachedWallPosters
    }

    /// Identity of the wall data, for cache refresh.
    private var wallSignature: String {
        platform.id + "|\(platform.series.count)"
            + "|\(platform.movies.count)"
            + "|" + (platform.series.first?.poster ?? "")
            + "|" + (platform.movies.first?.poster ?? "")
    }

    /// Real top-title posters for the wall, series first
    /// then movies, de-duplicated by artwork.
    private func refreshWallPosters() {
        var seen = Set<String>()
        cachedWallPosters =
            (platform.series + platform.movies).filter {
                guard let poster = $0.poster,
                      !poster.isEmpty else { return false }
                return seen.insert(poster).inserted
            }
    }

    /// The wall animates only for the focused tile.
    private var wallActive: Bool {
        isTileFocused && !reduceMotion
    }

    private var tint: Color {
        switch platform.id {
        case "netflix": return Color(red: 0.85, green: 0.04,
                                     blue: 0.10)
        case "hbo": return Color(red: 0.35, green: 0.13,
                                 blue: 0.71)
        case "apple": return Color(red: 0.55, green: 0.58,
                                   blue: 0.65)
        case "osn": return Color(red: 0.62, green: 0.10,
                                 blue: 0.72)
        case "prime": return Color(red: 0.00, green: 0.66,
                                   blue: 0.88)
        case "disney": return Color(red: 0.08, green: 0.30,
                                    blue: 0.85)
        case "paramount": return Color(red: 0.02, green: 0.38,
                                       blue: 0.95)
        case "shahid": return Color(red: 0.00, green: 0.72,
                                    blue: 0.58)
        case "hulu": return Color(red: 0.11, green: 0.85,
                                  blue: 0.52)
        case "peacock": return Color(red: 0.00, green: 0.55,
                                     blue: 0.62)
        case "starz": return Color(red: 0.85, green: 0.62,
                                   blue: 0.15)
        case "amc": return Color(red: 0.10, green: 0.62,
                                 blue: 0.45)
        case "showtime": return Color(red: 0.78, green: 0.05,
                                      blue: 0.12)
        default: return Color(red: 0.35, green: 0.35,
                              blue: 0.45)
        }
    }

    var body: some View {
        ZStack {
            // Brand base (also the fallback tile's body).
            LinearGradient(
                colors: [tint.opacity(0.85),
                         tint.opacity(0.35),
                         Color.black.opacity(0.92)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
                .frame(width: tileWidth, height: tileHeight)
            posterWall
            // Overall dim so the wall reads as background,
            // then bottom dimming under the subtitle.
            Color.black.opacity(0.30)
                .frame(width: tileWidth, height: tileHeight)
                .allowsHitTesting(false)
            LinearGradient(
                colors: [.clear,
                         Color.black.opacity(0.85)],
                startPoint: .center, endPoint: .bottom)
                .frame(width: tileWidth, height: tileHeight)
                .allowsHitTesting(false)
            // Brand-color glow behind the centered name,
            // separating it from the moving posters.
            RadialGradient(
                colors: [tint.opacity(0.80),
                         tint.opacity(0.35),
                         .clear],
                center: .center,
                startRadius: 8, endRadius: 250)
                .frame(width: tileWidth, height: tileHeight)
                .allowsHitTesting(false)
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                Text(platform.name)
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 52,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: tileWidth - 64)
                    .shadow(color: tint.opacity(0.95),
                            radius: 18, y: 0)
                    .shadow(color: .black.opacity(0.65),
                            radius: 8, y: 3)
                Spacer(minLength: 0)
                Text(subtitle)
                    .font(WamdaTypography.font(
                        store.settings, size: 23,
                        weight: .semibold))
                    .foregroundColor(
                        Color.white.opacity(0.90))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: tileWidth - 56)
                    .shadow(color: .black.opacity(0.7),
                            radius: 5, y: 2)
                    .padding(.bottom, 20)
            }
            .frame(width: tileWidth, height: tileHeight)
        }
        .frame(width: tileWidth, height: tileHeight)
        .clipShape(RoundedRectangle(
            cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24,
                             style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.95 : 0.22),
                            store.palette.focusRingColor
                                .opacity(isFocused
                                         ? 0.85 : 0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused
                        ? store.palette.focusBorderWidth
                        : 1.5))
        .shadow(color: Color.black.opacity(0.35),
                radius: 12, y: 5)
        .animation(.easeOut(duration: 0.2), value: isFocused)
        .onAppear { refreshWallPosters() }
        .onChange(of: wallSignature) { _, _ in
            refreshWallPosters()
        }
    }

    private var subtitle: String {
        if platform.detected {
            return store.tr("مسلسلات وأفلام المنصة",
                            "Series & movies")
        }
        return store.tr("لا بيانات منصة بعد",
                        "No platform data yet")
    }

    /// Two poster rows sliding opposite ways. Each row
    /// is its poster set duplicated once; the offset
    /// loops over exactly one set width, so the jump
    /// back is invisible (seamless).
    @ViewBuilder
    private var posterWall: some View {
        let posters = wallPosters
        if posters.count >= 4 {
            // Leading-anchored: each row is wider than the
            // tile and must overflow only to the trailing
            // side, or the loop end would uncover an edge.
            VStack(alignment: .leading,
                   spacing: wallSpacing) {
                wallRow(posters: rowPosters(posters,
                                            offset: 0),
                        reversed: false)
                wallRow(posters: rowPosters(
                            posters,
                            offset: wallCount / 2),
                        reversed: true)
            }
            .frame(width: tileWidth, height: tileHeight,
                   alignment: .leading)
            .clipped()
            .allowsHitTesting(false)
        }
    }

    /// One row's poster set, wrapping around the pool so
    /// both rows are always full when >= 4 posters exist.
    private func rowPosters(
        _ posters: [MetaPreview],
        offset: Int) -> [MetaPreview] {
        (0..<wallCount).map {
            posters[(offset + $0) % posters.count]
        }
    }

    @ViewBuilder
    private func wallRow(posters: [MetaPreview],
                         reversed: Bool) -> some View {
        if wallActive {
            // Exists only while focused: removing it on
            // focus loss stops all motion immediately.
            // ~30pt/s, offset loops over one set width.
            TimelineView(.animation(
                minimumInterval: 1.0 / 30.0)) { context in
                let duration = Double(wallRowWidth) / 30.0
                let progress = context.date
                    .timeIntervalSinceReferenceDate
                    .truncatingRemainder(
                        dividingBy: duration) / duration
                wallRowContent(
                    posters: posters, copies: 2,
                    offset: reversed
                        ? CGFloat(progress - 1)
                            * wallRowWidth
                        : -CGFloat(progress)
                            * wallRowWidth)
            }
        } else {
            wallRowContent(posters: posters, copies: 1,
                           offset: 0)
        }
    }

    private func wallRowContent(
        posters: [MetaPreview], copies: Int,
        offset: CGFloat) -> some View {
        HStack(spacing: wallSpacing) {
            ForEach(0..<copies, id: \.self) { copy in
                ForEach(Array(posters.enumerated()),
                        id: \.offset) { offset, meta in
                    PosterImage(
                        urlString: meta.poster,
                        title: meta.name,
                        kind: .poster,
                        fallbackURLString: meta.background,
                        qualityOverride: .normal,
                        maxPixelSize: 200,
                        contentMode: .fill)
                        .frame(width: wallPosterWidth,
                               height: wallPosterHeight)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 8,
                            style: .continuous))
                        .id("\(copy)|\(offset)|"
                            + meta.typeScopedID)
                }
            }
        }
        .frame(width: wallRowWidth * CGFloat(copies),
               height: wallPosterHeight,
               alignment: .leading)
        .offset(x: offset)
    }
}

/// Build 63: the «أعمال أكثر» word alone, written
/// vertically (rotated to read bottom-to-top along the
/// row's end). No box, border, background or shadow in
/// any state — focus is brighter, larger text only.
private struct MoreWorksLabel: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    let text: String
    /// Row card height, so the stop aligns with the
    /// posters it follows.
    let height: CGFloat

    var body: some View {
        Text(text)
            .font(WamdaTypography.font(
                store.settings, size: 36, weight: .bold))
            .foregroundColor(isFocused
                ? Color(red: 233 / 255, green: 196 / 255,
                        blue: 106 / 255)
                : store.palette.secondaryText)
            .lineLimit(1)
            .fixedSize()
            .rotationEffect(.degrees(-90))
            .frame(width: 72, height: height)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.16),
                       value: isFocused)
    }
}

/// Text-only button style for «أعمال أكثر»: scale on
/// focus/press, focus effect disabled, and deliberately
/// NO ring, glass or background layer (the word stands
/// alone, per Rakan's approved mock).
private struct MoreWorksButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration)
        -> some View {
        MoreWorksButtonBody(configuration: configuration)
    }

    private struct MoreWorksButtonBody: View {
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                .scaleEffect(configuration.isPressed
                    ? 0.96 : (isFocused ? 1.12 : 1))
                .animation(.easeOut(duration: 0.16),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Build 63: one row's «أعمال أكثر» page — a full-screen
/// poster grid of the row's complete list (the shown
/// posters plus the additional works beyond the Home
/// row). Same grid geometry and focus model as the
/// platform pages; Menu pops back to the row, focus
/// restored to its «أعمال أكثر» stop by Home. A grid
/// press mirrors the row: `onSelect` when the row had
/// one (Continue plays, collections open), otherwise
/// the work page.
private struct HomeMorePageView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let title: String
    let items: [MetaPreview]
    var onSelect: ((MetaPreview) -> Void)? = nil
    /// Build 64: أكمل المشاهدة «أعمال أكثر» grid — cards
    /// get the two-item long-press menu («حذف العمل» /
    /// «صفحة العمل») and a delete drops the cell here.
    var isContinueWatching: Bool = false
    @FocusState private var focusedItemID: String?
    @FocusState private var closeFocused: Bool
    @State private var selectedTitle: MetaPreview?
    @State private var lastFocusedItemID: String?
    @State private var removedItemIDs: Set<String> = []
    /// Build 65: CW grid long-press menu + suppression.
    @State private var cwMenuMeta: MetaPreview?
    @State private var cwSuppressUntil = Date.distantPast
    @FocusState private var cwMenuFocus: String?

    private var visibleItems: [MetaPreview] {
        items.filter {
            !removedItemIDs.contains($0.typeScopedID)
        }
    }

    private var columns: [GridItem] {
        WamdaMetrics.posterGridColumns(store.settings)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                header
                grid
            }
            .padding(.horizontal, 90)
            .padding(.top, 110)
            .padding(.bottom, 60)
            .frame(maxWidth: .infinity,
                   alignment: .leading)
        }
        .background(store.palette.background
            .ignoresSafeArea())
        .navigationDestination(
            item: $selectedTitle) { meta in
            DetailView(preview: meta)
        }
        .overlay {
            if let cwMenuMeta {
                cwGridMenuOverlay(cwMenuMeta)
            }
        }
        .onChange(of: focusedItemID) { _, newValue in
            if let newValue {
                lastFocusedItemID = newValue
            }
        }
        .onAppear {
            Task { @MainActor in
                if let lastFocusedItemID,
                   visibleItems.contains(where: {
                       $0.typeScopedID == lastFocusedItemID
                   }) {
                    focusedItemID = lastFocusedItemID
                } else if let first = visibleItems.first {
                    focusedItemID = first.typeScopedID
                } else {
                    closeFocused = true
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 28) {
            Text(title)
                .font(WamdaTypography.displayFont(
                    store.settings, size: 60,
                    weight: .bold))
                .foregroundColor(
                    store.palette.primaryText)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            Spacer()
            Button {
                dismiss()
            } label: {
                Text(store.tr("إغلاق", "Close"))
                    .font(WamdaTypography.font(
                        store.settings, size: 27,
                        weight: .semibold))
                    .foregroundColor(
                        store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 32)
                    .frame(minHeight:
                        WamdaMetrics.chipMinHeight)
                    .frostedGlass(cornerRadius: 14)
            }
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 14, scale: 1.06))
            .focused($closeFocused)
        }
    }

    private var grid: some View {
        LazyVGrid(columns: columns, alignment: .leading,
                  spacing: 36) {
            ForEach(visibleItems,
                    id: \.typeScopedID) { meta in
                Button {
                    guard Date() > cwSuppressUntil
                    else { return }
                    if let onSelect {
                        onSelect(meta)
                    } else {
                        selectedTitle = meta
                    }
                } label: {
                    PosterCard(
                        meta: meta,
                        showsTitleBelow: false,
                        shapeOverride: .portrait,
                        continueWatchingMenu:
                            isContinueWatching,
                        onOpenDetail: isContinueWatching
                            ? { selectedTitle = meta }
                            : nil,
                        onContinueRemoved:
                            isContinueWatching
                            ? { removed in
                                continueRemoved(removed)
                              }
                            : nil)
                }
                .buttonStyle(WamdaPosterFocusButtonStyle())
                .simultaneousGesture(
                    LongPressGesture(
                        minimumDuration: 0.45)
                        .onEnded { _ in
                            guard isContinueWatching
                            else { return }
                            cwSuppressUntil = Date()
                                .addingTimeInterval(1.5)
                            cwMenuMeta = meta
                        })
                .focused($focusedItemID,
                         equals: meta.typeScopedID)
                // Build 64: expanded trailer card fully
                // above its grid neighbours (cell-level
                // zIndex; the in-label one never counted).
                .zIndex(focusedItemID == meta.typeScopedID
                        ? 10 : 0)
            }
        }
        // Build 64: grid runs in the UI direction
        // (Arabic: first poster top-right, then
        // right-to-left).
        .environment(\.layoutDirection,
                     store.settings.language
                        .layoutDirection)
        .focusSection()
    }

    /// Build 65: CW grid long-press options, same
    /// two focusable choices as the Home row.
    private func cwGridMenuOverlay(_ meta: MetaPreview)
        -> some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Text(meta.name)
                    .font(WamdaTypography.font(
                        store.settings, size: 30,
                        weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Button {
                    cwMenuMeta = nil
                    store.hideFromContinueWatching(
                        type: meta.type, metaID: meta.id)
                    continueRemoved(meta)
                } label: {
                    Label(store.tr("حذف العمل",
                                   "Remove Title"),
                          systemImage: "trash")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 16))
                .focused($cwMenuFocus, equals: "delete")
                Button {
                    cwMenuMeta = nil
                    selectedTitle = meta
                } label: {
                    Label(store.tr("صفحة العمل",
                                   "Title Page"),
                          systemImage: "info.circle")
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 16)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 16))
                .focused($cwMenuFocus, equals: "detail")
            }
            .padding(36)
            .background(
                Color.black.opacity(0.72),
                in: RoundedRectangle(cornerRadius: 24,
                                     style: .continuous))
        }
        .onAppear { cwMenuFocus = "delete" }
        .onExitCommand {
            cwMenuMeta = nil
            focusedItemID = meta.typeScopedID
        }
        .onMoveCommand { direction in
            if direction == .left
                || direction == .right {
                return
            }
        }
    }

    /// Build 64: «حذف العمل» in the CW grid — drop the
    /// cell and land focus on its neighbour (next, else
    /// previous, else إغلاق) after the menu dismisses.
    private func continueRemoved(_ meta: MetaPreview) {
        let visible = visibleItems
        let index = visible.firstIndex {
            $0.typeScopedID == meta.typeScopedID
        } ?? 0
        removedItemIDs.insert(meta.typeScopedID)
        let remaining = visible.filter {
            $0.typeScopedID != meta.typeScopedID
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4) {
            guard focusedItemID == meta.typeScopedID
                    || focusedItemID == nil
            else { return }
            if remaining.isEmpty {
                closeFocused = true
            } else {
                focusedItemID = remaining[
                    min(index, remaining.count - 1)]
                    .typeScopedID
            }
        }
    }
}

/// One platform's full-screen page (round 10, item 6):
/// pushed on RootView's navigation stack from the tile,
/// exactly like a poster-row detail page — it used to be
/// a sheet (clipped popup card) whose LazyVGrid stacked
/// posters in ONE vertical column because
/// posterGridColumns returned a single fixed column.
/// Now: series and movies as side-by-side poster grids
/// (poster only, no titles beneath), and tapping a title
/// pushes the FULL DetailView full-screen via the same
/// MetaPreview destination the home rows use. Menu pops
/// back to Home; the Close button does the same for
/// fallback tiles with no posters to focus.
private struct PlatformPageView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let platform: HomeView.PlatformCollection
    @FocusState private var focusedItemID: String?
    @FocusState private var closeFocused: Bool
    /// Round 11: title tap pushes the full DetailView
    /// via an item binding registered on this page's
    /// root (outside the lazy grid) — same full-screen
    /// detail as opening from Home rows.
    @State private var selectedTitle: MetaPreview?
    @State private var lastFocusedItemID: String?

    private var columns: [GridItem] {
        WamdaMetrics.posterGridColumns(store.settings)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                header
                if !platform.series.isEmpty {
                    if !platform.movies.isEmpty {
                        sectionTitle(store.tr(
                            "مسلسلات المنصة",
                            "Series on this platform"))
                    }
                    grid(platform.series)
                }
                if !platform.movies.isEmpty {
                    sectionTitle(store.tr(
                        "أفلام المنصة",
                        "Movies on this platform"))
                    grid(platform.movies)
                }
            }
            .padding(.horizontal, 90)
            // Clear the clock capsule in the top corner
            // (it stays visible on pushed non-detail
            // pages) and give the last row scroll room.
            .padding(.top, 110)
            .padding(.bottom, 60)
            .frame(maxWidth: .infinity,
                   alignment: .leading)
        }
        .background(store.palette.background
            .ignoresSafeArea())
        .navigationDestination(
            item: $selectedTitle) { meta in
            DetailView(preview: meta)
        }
        .onChange(of: focusedItemID) { _, newValue in
            if let newValue {
                lastFocusedItemID = newValue
            }
        }
        .onAppear {
            // Default focus: last poster (detail return),
            // else first poster, else Close.
            Task { @MainActor in
                let all = platform.series + platform.movies
                if let lastFocusedItemID,
                   all.contains(where: {
                       $0.typeScopedID == lastFocusedItemID
                   }) {
                    focusedItemID = lastFocusedItemID
                } else if let first = all.first {
                    focusedItemID = first.typeScopedID
                } else {
                    closeFocused = true
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                Text(platform.name)
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 60,
                        weight: .bold))
                    .foregroundColor(
                        store.palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(subtitle)
                    .font(WamdaTypography.font(
                        store.settings, size: 28))
                    .foregroundColor(
                        store.palette.secondaryText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false,
                               vertical: true)
            }
            Spacer()
            // Focusable way out, incl. fallback tiles
            // with no posters at all. (Menu also pops.)
            Button {
                dismiss()
            } label: {
                Text(store.tr("إغلاق", "Close"))
                    .font(WamdaTypography.font(
                        store.settings, size: 27,
                        weight: .semibold))
                    .foregroundColor(
                        store.palette.primaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 32)
                    .frame(minHeight:
                        WamdaMetrics.chipMinHeight)
                    .frostedGlass(cornerRadius: 14)
            }
            .buttonStyle(WamdaFocusButtonStyle(
                cornerRadius: 14, scale: 1.06))
            .focused($closeFocused)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(WamdaTypography.font(
                store.settings,
                size: WamdaMetrics.rowTitleSize,
                weight: .bold))
            .foregroundColor(store.palette.primaryText)
            .lineLimit(1)
    }

    private var subtitle: String {
        if !platform.detected {
            return store.tr(
                "لا توجد بيانات مؤكدة لهذه المنصة بعد. احفظ رمز TMDB في الإعدادات (قسم المزامنة/خدمات التقييم) وستظهر مسلسلات وأفلام المنصة الحقيقية هنا تلقائيًا، أو أضف إضافة بيانات تعرض كتالوجات المنصات.",
                "No confirmed data for this platform yet. Save a TMDB token in Settings (Sync / Rating Services) and the platform's real series and movies will appear here automatically, or add a metadata add-on that declares platform catalogs.")
        }
        if platform.series.isEmpty {
            return store.tr(
                "أفلام هذه المنصة فقط، بدون مسلسلات مؤكدة.",
                "Movies on this platform only, no confirmed series.")
        }
        if platform.fromTMDB {
            return store.tr(
                "مسلسلات وأفلام المنصة من TMDB",
                "Series & movies on this platform, via TMDB")
        }
        return store.tr("مسلسلات المنصة من كتالوجات إضافاتك",
                        "Series from your add-ons' catalogs")
    }

    /// Side-by-side poster grid (round 10): adaptive
    /// columns at the standard 320x480 card width, poster
    /// only. Build 64: grid geometry follows the UI
    /// direction (Arabic right-to-left).
    private func grid(_ items: [MetaPreview]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading,
                  spacing: 36) {
            ForEach(items, id: \.typeScopedID) { meta in
                Button {
                    selectedTitle = meta
                } label: {
                    PosterCard(meta: meta,
                               showsTitleBelow: false)
                }
                .buttonStyle(WamdaPosterFocusButtonStyle())
                .focused($focusedItemID,
                         equals: meta.typeScopedID)
                // Build 64: expanded trailer card fully
                // above its grid neighbours.
                .zIndex(focusedItemID == meta.typeScopedID
                        ? 10 : 0)
            }
        }
        // Build 64: grid runs in the UI direction
        // (Arabic right-to-left).
        .environment(\.layoutDirection,
                     store.settings.language
                        .layoutDirection)
        .focusSection()
    }
}


// MARK: - TMDB home cache (items 11 + 12)

/// In-memory TMDB home results (6 h TTL checked by the
/// loader): HomeView is recreated on section switches,
/// and refetching 13 platforms + the banner pool on
/// every return would hammer the user's token. Keyed by
/// language + token fingerprint; nothing persists to
/// disk and no token value is stored.
private enum HomeTMDBCache {
    @MainActor static var platforms:
        [String: (at: Date,
                  value: [String:
                      HomeView.PlatformCollection])] = [:]
    @MainActor static var hero:
        [String: (at: Date, value: [MetaPreview])] = [:]
    /// Build 43: per-side stamps — series and movies age
    /// and refresh independently, and neither side's age
    /// is ever read from the platforms/hero stamps.
    struct TrendingEntry {
        var series: [MetaPreview] = []
        var movies: [MetaPreview] = []
        var seriesAt: Date?
        var moviesAt: Date?
    }
    @MainActor static var trending:
        [String: TrendingEntry] = [:]
    @MainActor static var logos: [String: String] = [:]
    /// Build 54: franchises (24 h — collections barely
    /// change) and British row (6 h, like platforms).
    @MainActor static var franchises:
        [String: (at: Date,
                  value: [HomeView.FranchiseCollection])] = [:]
    @MainActor static var british:
        [String: (at: Date, value: [MetaPreview])] = [:]
    /// Build 63: Oscar/Emmy winner rows (30-day TTL —
    /// winners change yearly, posters rarely).
    @MainActor static var awards:
        [String: (at: Date, oscar: [MetaPreview],
                  emmy: [MetaPreview])] = [:]
}

// MARK: - Focus preview player (build 42, item 5c)

/// Muted inline focus preview with segment looping.
/// Lives here (not DetailView's TrailerPreviewView, which
/// loops the whole file) so PosterCard/Home/Discover share
/// one player honoring `focusPreviewMode`:
///   .shortClips — an exciting ~20 s segment starting at
///     ~25% into the trailer, looped by seeking back at
///     the segment end. A file of 30 s or shorter (the
///     iTunes preview) loops whole from the start — the
///     segment logic must not seek into its middle;
///   .trailers — the full trailer from the start, looped;
///   .off — never mounted by callers (guarded anyway).
/// No controls, no audio, never preroll (preroll before
/// readyToPlay crashed launch in round 4).
struct FocusTrailerPreviewView: UIViewRepresentable {
    let url: URL
    let headers: [String: String]
    let mode: FocusPreviewMode
    /// Playback failure (dead direct link / bad iTunes
    /// clip): the caller collapses back to the poster
    /// quietly — never a black expanded card.
    var onFailure: (() -> Void)? = nil

    func makeUIView(context: Context)
        -> FocusTrailerPreviewUIView {
        let view = FocusTrailerPreviewUIView()
        view.start(url: url, headers: headers, mode: mode,
                   onFailure: onFailure)
        return view
    }

    func updateUIView(_ view: FocusTrailerPreviewUIView,
                      context: Context) {
        view.start(url: url, headers: headers, mode: mode,
                   onFailure: onFailure)
    }

    static func dismantleUIView(
        _ view: FocusTrailerPreviewUIView, coordinator: ()) {
        view.stop()
    }
}

final class FocusTrailerPreviewUIView: UIView {
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var currentURL: URL?
    private var currentHeaders: [String: String] = [:]
    private var currentMode: FocusPreviewMode = .off
    /// Segment bounds once duration is known (shortClips).
    private var segmentStart: Double?
    private var segmentEnd: Double?
    private var seeking = false
    private var onFailure: (() -> Void)?
    private var statusObservation: NSKeyValueObservation?
    private var failureReported = false

    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    func start(url: URL, headers: [String: String],
               mode: FocusPreviewMode,
               onFailure: (() -> Void)? = nil) {
        self.onFailure = onFailure
        guard mode != .off else { stop(); return }
        guard currentURL != url
                || currentHeaders != headers
                || currentMode != mode else { return }
        let callback = onFailure
        stop()
        self.onFailure = callback
        currentURL = url
        currentHeaders = headers
        currentMode = mode
        let asset = AVURLAsset(
            url: url,
            options: headers.isEmpty ? nil : [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        // Build 48: previews play WITH sound (Rakan),
        // fading in from silence so resting on a poster
        // never blasts; stop() on focus-move/leave cuts
        // it, and the player/intro never share the screen
        // with a preview.
        player.isMuted = false
        player.volume = 0
        // A preview must never stall the focus engine or
        // fight the real player for bandwidth priority.
        player.automaticallyWaitsToMinimizeStalling = true
        self.player = player
        (layer as? AVPlayerLayer)?.player = player
        (layer as? AVPlayerLayer)?.videoGravity
            = .resizeAspectFill
        // 4x/s is plenty to catch the segment end and the
        // moment duration becomes known.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25,
                                preferredTimescale: 600),
            queue: .main) { [weak self] time in
            self?.tick(currentSeconds: time.seconds)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(itemDidFinish),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(itemFailed),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item)
        statusObservation = item.observe(
            \.status, options: [.new]
        ) { [weak self] item, _ in
            if item.status == .failed {
                self?.reportFailure()
            }
        }
        player.play()
    }

    private func tick(currentSeconds: Double) {
        guard let player, let item = player.currentItem,
              !seeking else { return }
        // Audio fade-in (~1 s at 4 ticks/s) to a
        // comfortable preview level.
        if player.volume < 0.85 {
            player.volume = min(0.85, player.volume + 0.22)
        }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0 else { return }
        if currentMode == .shortClips, segmentStart == nil {
            // ~25% in, ~20 s long; short trailers just loop
            // whole (segment = full file).
            if duration > 30 {
                let start = duration * 0.25
                segmentStart = start
                segmentEnd = min(start + 20, duration - 0.5)
                seek(to: start)
                return
            }
            segmentStart = 0
            segmentEnd = duration
        }
        if let segmentEnd, let segmentStart,
           currentSeconds >= segmentEnd {
            seek(to: segmentStart)
        }
    }

    private func seek(to seconds: Double) {
        guard let player else { return }
        seeking = true
        player.seek(
            to: CMTime(seconds: seconds,
                       preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: CMTime(seconds: 0.5,
                                   preferredTimescale: 600)
        ) { [weak self] _ in
            self?.seeking = false
            self?.player?.play()
        }
    }

    @objc private func itemDidFinish() {
        // Full-trailer mode (and short files): loop whole.
        seek(to: segmentStart ?? 0)
    }

    @objc private func itemFailed() { reportFailure() }

    /// Once per start: log the reason (no URL) and let
    /// the caller fall back to the poster quietly.
    private func reportFailure() {
        guard !failureReported else { return }
        failureReported = true
        // Mark the dead link (build 44) so the next focus
        // does not retry it; caches holding it evict and
        // the diagnostic code records fail=playback.
        if let currentURL {
            DiscoveryService.markTrailerPlaybackFailed(
                url: currentURL)
        }
        let callback = onFailure
        Task { @MainActor in
            TrailerService.logDiagnostic(
                "preview-playback: stream failed, poster fallback")
            callback?()
        }
    }

    func stop() {
        statusObservation?.invalidate()
        statusObservation = nil
        failureReported = false
        onFailure = nil
        NotificationCenter.default.removeObserver(self)
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        (layer as? AVPlayerLayer)?.player = nil
        player = nil
        currentURL = nil
        currentHeaders = [:]
        currentMode = .off
        segmentStart = nil
        segmentEnd = nil
        seeking = false
    }
}
