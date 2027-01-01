import Combine
import Compression
import Foundation

/// قائمتي add/remove animation payload: the poster thumbnail,
/// where it starts (global frame of the source poster, if known),
/// and whether this was an add (fly to the nav item) or a
/// removal (subtle fade in place).
struct MyListFlightEvent: Identifiable {
    let id = UUID()
    let poster: String?
    let title: String
    let from: CGRect?
    let adding: Bool
}

/// Central app state: profiles (each with own settings/library/collections),
/// installed add-ons, and persistence. Settings mirror the active profile so
/// views can bind directly to `store.settings`.
@MainActor
final class AppStore: ObservableObject {
    @Published var profiles: [Profile] {
        didSet { persist() }
    }
    @Published var activeProfileID: String {
        didSet {
            if oldValue != activeProfileID { persist() }
        }
    }
    /// Build 50: sole Trakt-sync owner profile id.
    private(set) var traktOwnerProfileID: String = ""
    /// (Re)connecting Trakt makes that profile the owner.
    func claimTraktOwner(_ profileID: String) {
        guard profiles.contains(where: {
            $0.id == profileID && !$0.isKidsProfile
        }) else { return }
        traktOwnerProfileID = profileID
        defaults.set(profileID,
                     forKey: Keys.traktOwnerProfileID)
    }
    func isTraktOwner(_ profileID: String) -> Bool {
        !traktOwnerProfileID.isEmpty
            && profileID == traktOwnerProfileID
    }
    /// Mirror of the active profile's settings; writes flow back into it.
    @Published var settings: CustomizationSettings {
        didSet {
            // Same-value writes (bindings re-setting the
            // current choice) must not republish profiles
            // and schedule a save for nothing.
            guard oldValue != settings else { return }
            // Rating-source toggles invalidate the ratings cache
            // immediately (item 33): a row cached while a source was
            // off must not hide it for days after switching it on.
            if oldValue.showIMDbRating != settings.showIMDbRating
                || oldValue.showTraktRating != settings.showTraktRating
                || oldValue.showTMDBRating != settings.showTMDBRating
                || oldValue.showRottenTomatoesRating
                    != settings.showRottenTomatoesRating
                || oldValue.showMetacriticRating
                    != settings.showMetacriticRating {
                RatingsService.clearCache()
            }
            if oldValue.language != settings.language {
                // Cached answers fetched in the old language
                // must not outlive the switch (Arabic-missing
                // titles were often just stale English cache).
                UserDefaults.standard.removeObject(
                    forKey: "wamda.arabicSubtitleCache")
                RatingsService.clearCache()
                TrailerService.clearCache()
                DiscoveryService.clearTrailerCache()
                DiscoveryService.clearListMetaCache()
                AddonResponseCache.shared.clear()
                homeCatalogItems = []
                tonightCatalogItems = []
            }
            // Cinema-mode setting seeds the session flag
            // immediately (it used to stay dead until playback
            // started, and a profile switch/import never
            // re-seeded it at all).
            if oldValue.cinemaModeEnabled
                != settings.cinemaModeEnabled {
                cinemaModeActive = settings.cinemaModeEnabled
            }
            guard !isSwitchingProfile else { return }
            // Trakt toggles act now, not at next launch/pull
            // trigger: enabling sync pulls immediately.
            if (!oldValue.traktSyncEnabled
                    && settings.traktSyncEnabled)
                || (!oldValue.traktPullEnabled
                    && settings.traktPullEnabled
                    && settings.traktSyncEnabled) {
                Task { [weak self] in
                    await self?.trakt.pullSync(force: true)
                }
            }
            // Settings are UNIFIED across all accounts/
            // profiles (2026-12-26): any change applies
            // to every profile, so switching accounts
            // never changes the setup.
            var updated = profiles
            for index in updated.indices {
                // Build 50: Trakt toggles are NOT unified —
                // copying them activated sync on every
                // account. Each profile keeps its own.
                let trakt = updated[index].settings
                updated[index].settings = settings
                updated[index].settings.traktSyncEnabled =
                    trakt.traktSyncEnabled
                updated[index].settings.traktPullEnabled =
                    trakt.traktPullEnabled
                updated[index].settings.traktWatchlistEnabled =
                    trakt.traktWatchlistEnabled
                updated[index].settings.traktScrobbleEnabled =
                    trakt.traktScrobbleEnabled
                updated[index].settings.traktPushWatchedEnabled =
                    trakt.traktPushWatchedEnabled
            }
            if updated != profiles {
                profiles = updated
            }
            // Appearance changes flush NOW, not after the 0.4 s
            // coalesce: changing the theme and immediately
            // installing an update / killing the app used to
            // lose the change, which read as "themes never
            // change / settings reset after update".
            if oldValue.theme != settings.theme
                || oldValue.accentHex != settings.accentHex
                || oldValue.backgroundHex != settings.backgroundHex
                || oldValue.autoThemeEnabled
                    != settings.autoThemeEnabled
                || oldValue.dayTheme != settings.dayTheme
                || oldValue.eveningTheme != settings.eveningTheme
                || oldValue.oledExtraBlack != settings.oledExtraBlack
                || oldValue.language != settings.language
                || oldValue.navigationStyle
                    != settings.navigationStyle {
                flushPersistence(forceRotation: true)
            }
        }
    }
    @Published var addons: [InstalledAddon] {
        didSet {
            if oldValue != addons { persist() }
        }
    }
    /// Transient banner for external-player (Infuse) return callbacks.
    @Published var externalPlaybackMessage: String?
    /// Pending PIN challenge (profile switch / kids settings unlock).
    @Published var pinChallenge: PINChallenge?
    /// Deep-link target from Top Shelf (wamda://title/<type>/<id>).
    @Published var pendingDetail: MetaPreview?
    /// Session flag: settings unlocked from a kids profile via PIN.
    @Published var kidsSettingsUnlocked = false
    /// True while internal playback is on screen (screensaver gate).
    @Published var isPlaybackActive = false {
        didSet {
            // Playback ended: land the coalesced progress
            // tick now so Detail/Home show the real resume
            // point immediately (see setProgress).
            if oldValue, !isPlaybackActive {
                applyPendingProgress()
            }
        }
    }
    /// Guest mode removed (2026-12-22); flag kept permanently
    /// false for RootView compatibility. Nothing sets it.
    @Published var isGuestMode = false
    /// Cinema mode session state (settings toggle seeds it).
    @Published var cinemaModeActive = false
    /// Last user activity (focus move / tap / playback start) for
    /// the screensaver idle timer. Views call `noteUserActivity()`;
    /// RootView compares `idleSeconds` against
    /// `settings.screensaverMinutes`. Updates are throttled so
    /// focus churn does not republish constantly.
    private(set) var lastActivityAt = Date()
    /// One-shot navigation requests (onboarding "add add-on" button):
    /// RootView/SettingsView consume and clear these.
    @Published var requestedAppSection: String?
    @Published var requestedSettingsSection: String?
    /// Catalog items already loaded by Home/Discover (deduped,
    /// capped). The screensaver draws its posters from here so it
    /// shows the user's add-on catalogs, not just My List.
    @Published private(set) var homeCatalogItems: [MetaPreview] = []
    /// Build 43 «وش أشوف الليلة»: true while its full-screen
    /// cover is up. Raised here (not Home @State) so RootView
    /// can stay silent on Back/exit, hold the screensaver,
    /// disarm double-back and confine hold-to-scroll while
    /// tonight owns the screen. Home sets it with showTonight.
    @Published var isTonightOpen = false
    /// Build 43: tonight's OWN candidate pool, independent
    /// of the screensaver pool above. The screensaver filter
    /// (backdrop required, cap 80) starved tonight; this
    /// pool keeps poster-only titles too and caps at 240.
    /// Kids filtering stays with the callers, exactly like
    /// `publishHomeCatalogItems`. Never read by the
    /// screensaver, and tonight never reads the pool above.
    @Published private(set) var tonightCatalogItems:
        [MetaPreview] = []
    /// One-shot قائمتي add/remove animation event, consumed by
    /// `MyListFlightOverlay` (Components.swift) which RootView
    /// mounts above everything, including pushed detail pages.
    @Published var myListFlight: MyListFlightEvent?
    /// Bumped when a flown poster lands, so the قائمتي nav item
    /// can pulse its highlight (visible when chrome is on screen;
    /// the overlay also draws its own arrival ring, which shows
    /// even over a pushed detail page where chrome is covered).
    @Published var myListPulseCount = 0
    /// Last persistence failure, surfaced instead of silently
    /// pretending a write landed (nil when the last flush
    /// verified at least one durable copy of each payload).
    @Published private(set) var persistenceError: String?
    /// Last known global frame of the قائمتي nav item (sidebar /
    /// top bar / minimal bar). Plain storage, not @Published:
    /// it is written from layout and only read at toggle time,
    /// so publishing it would churn views for nothing. Persists
    /// while a detail page covers the chrome, so the flight
    /// still targets where قائمتي lives.
    private(set) var myListNavFrame: CGRect?
    /// Last known global frames of on-screen posters, keyed by
    /// meta ID, reported by PosterCard / the detail header.
    /// Same non-published rationale as above.
    private var posterFrames: [String: CGRect] = [:]
    /// Manual watched-off records (round 9, item 7):
    /// profileID -> videoID alias -> epoch seconds of the
    /// manual unmark. Nil until first use (lazy load from
    /// UserDefaults). Lives outside `Profile` because that
    /// model is not part of this change; keyed by profile
    /// id so profiles never suppress each other's auto-
    /// marks, and removed with the profile in
    /// `deleteProfile`. Not part of profile export/import.
    private var manualWatchedOffByProfile:
        [String: [String: Double]]?

    func noteMyListNavFrame(_ frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        myListNavFrame = frame
    }

    func notePosterFrame(metaID: String, frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        if posterFrames.count > 400 {
            // Drop half instead of all: clearing everything
            // lost the flight source for the visible poster.
            for key in Array(posterFrames.keys.prefix(200)) {
                posterFrames.removeValue(forKey: key)
            }
        }
        posterFrames[metaID] = frame
    }

    /// Publish loaded catalog items for the screensaver. No-op when
    /// unchanged, so Home reloads don't churn observers.
    /// Item 13: this is the ONE funnel both Home
    /// (`publishCatalogItems`) and Discover feed, so the
    /// screensaver pool filter lives here — utility/junk
    /// catalog entries («Delete All Files»), non-movie/series
    /// types, invented ids, and poster-only items never enter
    /// the pool, and preferred titles (year/overview/rating
    /// present) sort ahead of sparse ones before the cap.
    /// Kids filtering stays with the callers (Home/Discover
    /// already apply it); this filter is orthogonal.
    func publishHomeCatalogItems(_ items: [MetaPreview]) {
        let capped = ScreensaverPool.filtered(items, limit: 80)
        // Full compare, not ids only: the same id arriving
        // later with a real backdrop/metadata must replace
        // the sparse copy (id-only compare kept it stale).
        guard capped != homeCatalogItems else { return }
        homeCatalogItems = capped
    }

    /// Publish loaded catalog items for «وش أشوف الليلة»
    /// only. Deliberately NOT `ScreensaverPool.filtered`:
    /// no backdrop requirement (a poster-only title is a
    /// perfectly good suggestion), no preferred-tier
    /// reordering, and a higher cap (240 vs 80) so the
    /// picker is not limited to the screensaver's slides.
    /// Only hard sanity applies: canonical movie/series
    /// type and a non-empty name/id; junk/utility entries
    /// are dropped later by the tonight engine's own
    /// type/watched/kids gates. No-op when unchanged.
    func publishTonightCatalogItems(_ items: [MetaPreview]) {
        // An empty publish is an explicit clear (profile
        // switch / no catalog content): the merge below
        // must not resurrect the previous pool.
        guard !items.isEmpty else {
            if !tonightCatalogItems.isEmpty {
                tonightCatalogItems = []
            }
            return
        }
        // Merge, not replace: Home and Discover both feed
        // this pool, and either one publishing alone must
        // not shrink what the other already contributed.
        // Incoming items rank first; survivors from the
        // previous pool follow, except items whose add-on
        // has since been disabled/removed.
        let enabledURLs = Set(
            enabledAddons.map(\.manifestURL))
        let survivors = tonightCatalogItems.filter {
            $0.sourceManifestURL.map(enabledURLs.contains)
                ?? true
        }
        var seen = Set<String>()
        var kept: [MetaPreview] = []
        for item in items + survivors {
            let canonical = AddonResource.canonicalType(
                item.type)
            guard canonical == "movie"
                    || canonical == "series",
                  !item.id.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty,
                  !item.name.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(item.typeScopedID).inserted
            else { continue }
            kept.append(item)
            if kept.count >= 240 { break }
        }
        guard kept != tonightCatalogItems else { return }
        tonightCatalogItems = kept
    }

    /// Home rows for enabled add-on catalogs that have NO row config
    /// yet (e.g. add-ons that arrived via account sync, which never
    /// ran `ensureCatalogRows`, or rows lost from an old settings
    /// export). Without these, Home showed only Continue/My List —
    /// adding one movie to My List made it look like the whole Home
    /// was that single movie (bug 33). A row the user hid keeps its
    /// config, so hidden rows are never resurrected here.
    func synthesizedCatalogRows() -> [HomeRowConfig] {
        // Mutable: a manifest listing the same catalog twice
        // used to synthesize duplicate row IDs, and duplicate
        // ForEach IDs make rows/posters vanish intermittently.
        var configured = Set(settings.homeRows.map(\.id))
        var rows: [HomeRowConfig] = []
        for addon in enabledAddons {
            for catalog in addon.manifest.catalogs ?? [] {
                // Catalogs that require an extra (search/genre…)
                // cannot load bare; they belong to Discover/Search.
                let requiresExtra = catalog.extra?.contains {
                    $0.isRequired == true
                } ?? false
                if requiresExtra { continue }
                let rowID = "catalog|\(addon.manifestURL)"
                    + "|\(catalog.type)|\(catalog.id)"
                guard configured.insert(rowID).inserted else {
                    continue
                }
                rows.append(HomeRowConfig(
                    id: rowID, kind: .catalog,
                    title: catalog.name ?? addon.manifest.name,
                    addonManifestURL: addon.manifestURL,
                    catalogType: catalog.type,
                    catalogID: catalog.id))
            }
        }
        return rows
    }

    /// Trakt engine bridging Wamda <-> Trakt <-> Infuse progress.
    let trakt = TraktService.shared

    private var isSwitchingProfile = false
    private let defaults = UserDefaults.standard

    private enum Keys {
        // Stable keys — never rename: renaming orphans saved data.
        static let profiles = "wamda.profiles"
        static let profilesBackup = "wamda.profiles.backup"
        static let activeProfileID = "wamda.activeProfileID"
        static let activeProfileIDBackup =
            "wamda.activeProfileID.backup"
        static let addons = "wamda.addons"
        static let addonsBackup = "wamda.addons.backup"
        /// Tiny durable add-on identity list (URL + enabled).
        /// Full manifests are large and re-fetchable; this list
        /// is what must survive, so it lives in its own small
        /// key that can never blow the tvOS defaults budget.
        static let addonRefs = "wamda.addonRefs"
        /// Manual watched-off records (item 7), JSON
        /// [profileID: [videoID: epoch]]. Stable key.
        static let manualWatchedOff = "wamda.manualWatchedOff.v1"
        /// Build 50: the ONE profile that owns Trakt sync.
        static let traktOwnerProfileID =
            "wamda.traktOwnerProfileID"
        static let schemaVersion = "wamda.persistenceSchemaVersion"
        // File copies. tvOS has NO writable Documents directory
        // and every local file is purgeable, so files are a
        // second copy only — never the sole backup (the old
        // Documents "backup" silently never existed on tvOS,
        // which is why a failed defaults write reset the app).
        static let profilesFile = "wamda-profiles.json"
        static let profilesBackupFile = "wamda-profiles.bak.json"
        static let addonsFile = "wamda-addons.json"
        static let addonsBackupFile = "wamda-addons.bak.json"
        // Legacy Documents backups (read-only migration source).
        static let legacyProfilesBackup = "wamda-backup-profiles.json"
        static let legacyAddonsBackup = "wamda-backup-addons.json"
        static let appGroupID = "group.com.rakan.wamda"
    }
    /// Current persistence schema; stamped on every flush.
    /// v3: compressed envelope + generation backup + add-on refs.
    static let persistenceSchemaVersion = 3
    /// tvOS UserDefaults is capped (~512 KB recommended for
    /// the whole domain): an oversized domain is purged / the
    /// write dropped, which presented as settings+add-ons
    /// resetting after an update. Per-payload and aggregate
    /// budgets live with `save(...)` below; larger payloads
    /// live in the file copies only.
    /// False until init finishes loading; persist() is a no-op
    /// before that, so defaults can never overwrite stored data.
    private var isPersistenceArmed = false
    private var persistTask: Task<Void, Never>?
    /// Keys whose stored bytes existed but decoded nowhere.
    /// Writes to a blocked key are refused while the in-memory
    /// value is still the fresh default, so an automatic
    /// launch-time persist can never overwrite recoverable
    /// data; the first real user change unblocks it (the raw
    /// bytes stay quarantined in Caches either way).
    private var blockedPersistenceKeys: Set<String> = []
    private var lastRotationAt: [String: Date] = [:]
    private var lastWrittenPayloads: [String: Data] = [:]
    /// Add-ons snapshot as of the last verified flush:
    /// progress/settings flushes skip re-saving the whole
    /// add-on graph (and its Keychain refs) when it has
    /// not changed (round 10 perf).
    private var lastFlushedAddons: [InstalledAddon]?
    /// In-flight stored-manifest refresh + the URLs it
    /// excludes, so launch/sync refreshes coalesce
    /// instead of double-fetching every manifest.
    private var manifestRefreshTask: Task<Void, Never>?
    private var manifestRefreshExcluded: Set<String> = []
    private var manifestRefreshGeneration = 0
    private var lastFlushedRefsData: Data?

    private static let addonRefsKeychainKey = "addons.refs"

    /// Durable add-on identity (see Keys.addonRefs).
    /// `origin` is optional so pre-build-62 refs decode
    /// as unknown (preserved by Stremio sync deletion).
    private struct AddonRef: Codable {
        var manifestURL: String
        var isEnabled: Bool
        var origin: AddonOrigin? = nil
    }

    /// Refs are written as a timestamped envelope to ONE
    /// authoritative store (Keychain, or defaults when
    /// oversized). The old bare-array copies in both
    /// stores were merged on load, which could resurrect
    /// a deleted add-on from the stale copy — fatal to
    /// sync deletion. Legacy bare arrays still merge
    /// once (nothing was deletable by sync then); the
    /// first envelope flush removes the other copy.
    private struct AddonRefsEnvelope: Codable {
        var savedAt: Double
        var refs: [AddonRef]
    }

    init() {
        // Load order (v3): every candidate copy (defaults
        // primary + generation backup, Caches/App-Group file +
        // its backup, legacy Documents file) is decoded and
        // the NEWEST decodable one wins. Bytes that decode
        // nowhere are quarantined and the key is write-blocked
        // (see blockedPersistenceKeys) instead of being
        // overwritten by fresh defaults on the first persist.
        let profilesLoad = Self.loadPersisted(
            [Profile].self, key: Keys.profiles,
            backupKey: Keys.profilesBackup,
            fileName: Keys.profilesFile,
            backupFileName: Keys.profilesBackupFile,
            legacyFileName: Keys.legacyProfilesBackup)
        if profilesLoad.blocked {
            blockedPersistenceKeys.insert(Keys.profiles)
        }
        let storedProfiles = profilesLoad.value ?? []
        var seenProfileIDs: Set<String> = []
        let uniqueProfiles = storedProfiles.filter {
            seenProfileIDs.insert($0.id).inserted
        }
        var loadedProfiles = uniqueProfiles.isEmpty
            ? [Profile(name: "راكان")]
            : uniqueProfiles
        // Migration: profiles saved before built-in avatars all decode to
        // the same default avatar. Re-assign duplicates automatically so
        // every profile gets its own picture (first one keeps its avatar).
        var seenAvatarIDs: Set<String> = []
        for index in loadedProfiles.indices {
            let avatarID = loadedProfiles[index].avatarID
            if seenAvatarIDs.contains(avatarID) {
                let replacement = ProfileAvatars.nextUnused(usedIDs: seenAvatarIDs)
                loadedProfiles[index].avatarID = replacement.id
                loadedProfiles[index].avatarSymbol = replacement.symbol
            }
            seenAvatarIDs.insert(loadedProfiles[index].avatarID)
        }
        let loadedActive = defaults.string(
            forKey: Keys.activeProfileID)
            ?? defaults.string(forKey: Keys.activeProfileIDBackup)
        let active = loadedProfiles.first { $0.id == loadedActive } ?? loadedProfiles[0]

        // Assign backing values directly to avoid didSet during init.
        self.profiles = loadedProfiles
        self.activeProfileID = active.id
        self.settings = active.settings
        let addonsLoad = Self.loadPersisted(
            [InstalledAddon].self, key: Keys.addons,
            backupKey: Keys.addonsBackup,
            fileName: Keys.addonsFile,
            backupFileName: Keys.addonsBackupFile,
            legacyFileName: Keys.legacyAddonsBackup)
        if addonsLoad.blocked {
            blockedPersistenceKeys.insert(Keys.addons)
        }
        var seenAddonURLs: Set<String> = []
        var loadedAddons = (addonsLoad.value ?? []).filter {
            !$0.manifestURL.isEmpty
                && seenAddonURLs.insert($0.manifestURL).inserted
        }
        // Merge the durable refs list: any add-on whose full
        // manifest blob was lost (defaults purge / file purge)
        // comes back as a placeholder and its manifest is
        // re-fetched below — the add-on itself never vanishes.
        let refs = Self.loadAddonRefs()
        for ref in refs
        where !ref.manifestURL.isEmpty
            && seenAddonURLs.insert(ref.manifestURL).inserted {
            loadedAddons.append(InstalledAddon(
                manifestURL: ref.manifestURL,
                manifest: AddonManifest(id: "", name: "Add-on"),
                isEnabled: ref.isEnabled,
                origin: ref.origin ?? .legacyUnknown))
        }
        // A ref also carries the newest enabled flag.
        // Origin: manual wins permanently — if EITHER
        // copy records a manual import, the add-on is
        // manual, so a stale blob/ref pair can never
        // demote it to sync-deletable. Otherwise a known
        // origin in the full blob wins over a possibly
        // stale merged legacy ref; the ref only fills
        // in a legacy-unknown blob.
        for index in loadedAddons.indices {
            if let ref = refs.first(where: {
                $0.manifestURL == loadedAddons[index].manifestURL
            }) {
                loadedAddons[index].isEnabled = ref.isEnabled
                if loadedAddons[index].origin == .manual
                    || ref.origin == .manual {
                    loadedAddons[index].origin = .manual
                } else if loadedAddons[index].origin
                    == .legacyUnknown,
                   let refOrigin = ref.origin {
                    loadedAddons[index].origin = refOrigin
                }
            }
        }
        self.addons = Array(loadedAddons.prefix(100))
        // Prune/dedupe whatever history accumulated (Trakt
        // watched pulls, progress dicts, collections) before
        // it is re-encoded on the first flush.
        self.profiles = loadedProfiles.map {
            Self.prunedProfile($0)
        }
        // Build 56 (Rakan, one time only): wipe the
        // main account's WATCH HISTORY as if nothing
        // was ever watched — progress, watched marks,
        // sessions, continue items and hides. List,
        // settings, add-ons and other accounts are
        // untouched. The flag makes it run exactly
        // once; a fresh install has nothing to wipe.
        var build56WipedHistory = false
        if let index = self.profiles.firstIndex(
            where: {
                $0.name == "راكان" && !$0.isKidsProfile
            }) ?? self.profiles.indices.first {
            if self.profiles[index]
                .historyWipeBuild56Done {
                // Marker in the profile data itself:
                // never wipe again, whatever happened
                // to UserDefaults.
                defaults.set(true,
                    forKey: "wamda.build56HistoryWipeDone")
            } else if defaults.bool(
                forKey: "wamda.build56HistoryWipeDone") {
                // Build 56 already wiped; stamp the
                // durable in-profile marker (persisted
                // by the flush below) without touching
                // any history recorded since.
                self.profiles[index]
                    .historyWipeBuild56Done = true
                build56WipedHistory = true
            } else {
                build56WipedHistory = true
                defaults.set(true,
                    forKey: "wamda.build56HistoryWipeDone")
                self.profiles[index]
                    .historyWipeBuild56Done = true
                self.profiles[index].watchedVideoIDs = []
                self.profiles[index].progress = [:]
                self.profiles[index].progressUpdatedAt = [:]
                self.profiles[index].progressSeconds = [:]
                self.profiles[index].progressDurations = [:]
                self.profiles[index].continueItems = []
                self.profiles[index].hiddenContinue = [:]
                self.profiles[index].watchHistory = []
                var manualOff = loadManualWatchedOff()
                manualOff.removeValue(
                    forKey: self.profiles[index].id)
                saveManualWatchedOff(manualOff)
            }
        }
        // Build 50: Trakt has ONE owner profile — the
        // main account named «راكان» (Rakan's decision),
        // sticky once stored, fallback first profile.
        // Only the owner pulls/pushes Trakt; every
        // other account's قائمتي is local-only.
        // Merged copies from earlier builds are NOT
        // cleaned up (Rakan: separation from now only).
        let storedOwner = defaults.string(
            forKey: Keys.traktOwnerProfileID)
        let owner = self.profiles.first {
            $0.id == storedOwner
        } ?? self.profiles.first {
            $0.name == "راكان" && !$0.isKidsProfile
        } ?? self.profiles[0]
        traktOwnerProfileID = owner.id
        defaults.set(owner.id,
                     forKey: Keys.traktOwnerProfileID)
        if let active = self.profiles.first(where: {
            $0.id == active.id
        }) {
            self.settings = active.settings
        }
        self.cinemaModeActive = self.settings.cinemaModeEnabled
        trakt.store = self
        // Persistence arms only after a successful load; didSet
        // during init/migration can never write defaults over the
        // stored data (item 16).
        isPersistenceArmed = true
        if build56WipedHistory {
            // Land the wipe durably now: the flag is
            // already set, so a kill before the first
            // coalesced flush must not lose the wipe.
            flushPersistence(forceRotation: true)
        }
        // Home rows for every enabled add-on, every profile
        // (item 18): rows used to be created only for the profile
        // active at import time, so switching profile (or an
        // add-on arriving via account sync) left Home rowless.
        refreshCatalogRows()
        lastActivityAt = Date()
        // Protect the tvOS defaults budget: the ratings /
        // subtitle caches also live in UserDefaults and can
        // grow to hundreds of KB, pushing the whole domain
        // over the cap so profiles/add-ons stop persisting.
        // They are pure caches — evict when oversized.
        for cacheKey in ["wamda.ratingsCache",
                         "wamda.arabicSubtitleCache"] {
            if let data = defaults.data(forKey: cacheKey),
               data.count > 120_000 {
                defaults.removeObject(forKey: cacheKey)
            }
        }
        // Re-fetch manifests: placeholders restored from refs
        // AND every installed add-on (a cached manifest never
        // refreshed, so catalog/resource/language changes on
        // the add-on side never reached the app).
        Task { @MainActor [weak self] in
            await self?.refreshStoredAddonManifests()
        }
        // The shelf may still show a previous session/profile's
        // items; republish the active profile's list now.
        publishTopShelf(force: true)
    }

    /// Add-on client speaking the active profile's language.
    /// Call sites used to build `AddonClient()` bare, whose
    /// default is Arabic regardless of the UI language.
    var addonClient: AddonClient {
        AddonClient(preferredLanguage:
            settings.language == .arabic ? "ar" : "en")
    }

    /// Re-fetch the stored manifest of every installed
    /// add-on and replace it wholesale — types,
    /// idPrefixes, resources, catalogs, config (build
    /// 47). Runs at launch and after account sync
    /// (`excluding` the add-ons that sync just imported
    /// fresh): a stale stored manifest must not hide an
    /// add-on whose live manifest changed, and add-ons
    /// the sync did not return (or whose import fetch
    /// failed) get retried here instead of keeping the
    /// stale copy until next launch. Placeholders
    /// restored from refs get their manifest back too.
    /// Failures keep the cached manifest — an add-on
    /// being down never drops or disables it. Enabled
    /// flags and manifest URLs (identity, incl. baked
    /// config) are preserved; only the manifest body
    /// updates. Concurrent calls coalesce: a call whose
    /// exclusions cover the in-flight run's joins it,
    /// otherwise it runs again after.
    func refreshStoredAddonManifests(
        excluding excludedURLs: Set<String> = []
    ) async {
        while let inFlight = manifestRefreshTask {
            if excludedURLs.isSuperset(
                of: manifestRefreshExcluded) {
                await inFlight.value
                return
            }
            await inFlight.value
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performManifestRefresh(
                excluding: excludedURLs)
        }
        manifestRefreshGeneration += 1
        let generation = manifestRefreshGeneration
        manifestRefreshTask = task
        manifestRefreshExcluded = excludedURLs
        await task.value
        if manifestRefreshGeneration == generation {
            manifestRefreshTask = nil
            manifestRefreshExcluded = []
        }
    }

    private func performManifestRefresh(
        excluding excludedURLs: Set<String>
    ) async {
        let targets = addons.filter {
            !excludedURLs.contains($0.manifestURL)
        }
        guard !targets.isEmpty else { return }
        let client = addonClient
        // Bounded concurrency: 100 installed add-ons must not
        // become 100 simultaneous manifest fetches at launch.
        let fetched = await withTaskGroup(
            of: (String, AddonManifest?).self
        ) { group in
            var collected: [(String, AddonManifest?)] = []
            var nextIndex = 0
            while nextIndex < min(6, targets.count) {
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    (target.manifestURL,
                     try? await client.fetchManifest(
                        manifestURL: target.manifestURL))
                }
            }
            for await result in group {
                collected.append(result)
                if nextIndex < targets.count {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        (target.manifestURL,
                         try? await client.fetchManifest(
                            manifestURL: target.manifestURL))
                    }
                }
            }
            return collected
        }
        var changed = false
        for (url, manifest) in fetched {
            guard let manifest,
                  let index = addons.firstIndex(where: {
                      $0.manifestURL == url
                  }),
                  addons[index].manifest != manifest
            else { continue }
            addons[index].manifest = manifest
            changed = true
        }
        if changed {
            // Fresh resources/catalogs may answer where
            // the cached (pre-refresh) answers did not.
            AddonResponseCache.shared.clear()
            refreshCatalogRows()
            flushPersistence(forceRotation: true)
        }
    }

    var activeProfile: Profile {
        // Never subscript: an empty/corrupt profiles array must
        // degrade to a fresh profile, not trap (Settings entry
        // reads activeProfile first thing).
        profiles.first { $0.id == activeProfileID }
            ?? profiles.first
            ?? Profile(name: "راكان")
    }

    var palette: ThemePalette { ThemePalette(settings: settings) }

    var enabledAddons: [InstalledAddon] { addons.filter { $0.isEnabled } }

    // MARK: Profiles

    func switchProfile(to id: String) {
        guard id != activeProfileID,
              let profile = profiles.first(where: { $0.id == id })
        else { return }
        // Land the outgoing profile's pending writes first.
        flushPersistence(forceRotation: true)
        isSwitchingProfile = true
        kidsSettingsUnlocked = false
        activeProfileID = id
        // Unified settings: keep the current settings
        // across the switch (never load a per-profile
        // copy); write them onto the target profile.
        var updated = profiles
        for index in updated.indices {
            let trakt = updated[index].settings
            updated[index].settings = settings
            updated[index].settings.traktSyncEnabled =
                trakt.traktSyncEnabled
            updated[index].settings.traktPullEnabled =
                trakt.traktPullEnabled
            updated[index].settings.traktWatchlistEnabled =
                trakt.traktWatchlistEnabled
            updated[index].settings.traktScrobbleEnabled =
                trakt.traktScrobbleEnabled
            updated[index].settings.traktPushWatchedEnabled =
                trakt.traktPushWatchedEnabled
        }
        profiles = updated
        _ = profile
        isSwitchingProfile = false
        cinemaModeActive = settings.cinemaModeEnabled
        // Per-profile transient state must not leak across:
        // catalog cache (kids/language filtering), poster
        // frames, flight animation, Top Shelf contents.
        homeCatalogItems = []
        tonightCatalogItems = []
        isTonightOpen = false
        posterFrames.removeAll()
        myListFlight = nil
        trakt.profileDidSwitch()
        refreshCatalogRows()
        noteUserActivity()
        flushPersistence(forceRotation: true)
        publishTopShelf(force: true)
        if settings.traktSyncEnabled,
           isTraktOwner(id) {
            Task { [weak self] in
                await self?.trakt.pullSync(force: true)
            }
        }
    }

    /// Settings of a specific profile (Trakt gates/merges are
    /// attributed to the originating profile, not the active
    /// one at completion time).
    func profileSettings(id: String) -> CustomizationSettings? {
        profiles.first { $0.id == id }?.settings
    }

    func setTraktSyncEnabled(_ enabled: Bool, profileID: String) {
        updateProfile(id: profileID) { profile in
            profile.settings.traktSyncEnabled = enabled
        }
        if profileID == activeProfileID,
           settings.traktSyncEnabled != enabled {
            settings.traktSyncEnabled = enabled
        }
    }

    func addProfile(name: String) {
        let trimmed = String(name.trimmingCharacters(
            in: .whitespaces).prefix(40))
        guard !trimmed.isEmpty, profiles.count < 12 else { return }
        // Auto-assign the next unused built-in avatar (صور تلقائية).
        let used = Set(profiles.map { $0.avatarID })
        let avatar = ProfileAvatars.nextUnused(usedIDs: used)
        // Build 49: a new account starts with its OWN
        // empty قائمتي (per-account lists).
        let fresh = Profile(name: trimmed, avatarID: avatar.id)
        profiles.append(fresh)
        flushPersistence(forceRotation: true)
    }

    func setAvatar(profileID: String, avatarID: String) {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        var updated = profiles
        updated[index].avatarID = avatarID
        updated[index].avatarSymbol = ProfileAvatars.avatar(id: avatarID).symbol
        profiles = updated
    }

    /// Handle wamda://success / wamda://error returns from Infuse
    /// (x-callback-url). Infuse scrobbles to Trakt itself, so on return
    /// we pull Trakt playback/watched and Wamda reflects what was
    /// watched in Infuse (same Trakt account required in both apps;
    /// two-way sync inside Infuse needs Infuse Pro).
    func handleExternalCallback(_ url: URL) {
        guard url.scheme == "wamda" else { return }
        // Top Shelf deep link: wamda://title/<type>/<metaID>
        if url.host == "title" {
            // Kids isolation: a Top Shelf / external deep link
            // must not open an arbitrary title inside a kids
            // profile (the shelf is cleared for kids anyway).
            guard !activeProfile.isKidsProfile else { return }
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2,
               parts[0] == "movie" || parts[0] == "series" {
                let metaID = parts.dropFirst().joined(separator: "/")
                    .removingPercentEncoding ?? parts[1]
                guard !metaID.isEmpty, metaID.count <= 200,
                      !metaID.contains(where: {
                          $0.isWhitespace || $0.isNewline
                      }) else { return }
                // Reuse library/watchlist/continue metadata when known.
                let known = (activeProfile.library
                    + activeProfile.watchlist)
                    .first { $0.metaID == metaID }
                let continueItem = activeProfile.continueItems
                    .first { $0.metaID == metaID }
                pendingDetail = MetaPreview(
                    id: metaID, type: parts[0],
                    name: known?.name ?? continueItem?.name ?? metaID,
                    poster: known?.poster ?? continueItem?.poster)
            }
            return
        }
        switch url.host {
        case "success":
            externalPlaybackMessage = trakt.isConnected
                ? tr("رجعت من Infuse — جارٍ تحديث تقدّم المشاهدة من Trakt…",
                     "Back from Infuse — refreshing progress from Trakt…")
                : tr("رجعت من Infuse. اربط Trakt في قسم المزامنة عشان تقدّم Infuse ينعكس على Wamda.",
                     "Back from Infuse. Connect Trakt in the Sync section so Infuse progress reflects in Wamda.")
            Task { await trakt.pullSync(force: true) }
        case "error":
            externalPlaybackMessage = tr(
                "Infuse ما قدر يشغّل هذا الرابط. جرّب مشغّل Wamda الداخلي.",
                "Infuse could not play this stream. Try Wamda's built-in player.")
        default:
            break
        }
    }

    // MARK: Profile PIN lock & kids mode

    struct PINChallenge: Identifiable {
        enum Purpose {
            case switchProfile(String)
            case unlockSettings
        }
        var id = UUID().uuidString
        var purpose: Purpose
        /// Profiles whose PIN is accepted for this challenge.
        var acceptedProfileIDs: [String]
        var titleArabic: String
        var titleEnglish: String
    }

    /// Profiles that can unlock leaving a kids profile / its
    /// settings: NON-kids profiles with a PIN only. The kids
    /// profile's own PIN is not a parent credential — a child
    /// who knows it could otherwise leave kids mode freely.
    private func parentPINProfileIDs() -> [String] {
        profiles.filter {
            ProfileSecurity.hasPIN(profileID: $0.id)
                && !$0.isKidsProfile
        }.map { $0.id }
    }

    var anyPINSet: Bool {
        profiles.contains { ProfileSecurity.hasPIN(profileID: $0.id) }
    }

    /// Switch profiles respecting PIN locks and kids mode. Presents a
    /// PIN challenge when needed instead of switching immediately.
    func requestSwitchProfile(to id: String) {
        guard id != activeProfileID,
              let target = profiles.first(where: { $0.id == id })
        else { return }
        if activeProfile.isKidsProfile {
            let accepted = parentPINProfileIDs()
            if !accepted.isEmpty {
                pinChallenge = PINChallenge(
                    purpose: .switchProfile(id),
                    acceptedProfileIDs: accepted,
                    titleArabic: "أدخل الرقم السري للخروج من ملف الأطفال",
                    titleEnglish: "Enter PIN to leave the kids profile")
                return
            }
        }
        if ProfileSecurity.hasPIN(profileID: target.id) {
            pinChallenge = PINChallenge(
                purpose: .switchProfile(id),
                acceptedProfileIDs: [target.id],
                titleArabic: "أدخل الرقم السري لملف \(target.name)",
                titleEnglish: "Enter PIN for \(target.name)")
            return
        }
        switchProfile(to: id)
    }

    /// Gate Settings from a kids profile behind a parent PIN.
    func requestUnlockSettings() {
        let accepted = parentPINProfileIDs()
        guard !accepted.isEmpty else {
            // No PIN anywhere: do not lock the user out.
            kidsSettingsUnlocked = true
            return
        }
        pinChallenge = PINChallenge(
            purpose: .unlockSettings,
            acceptedProfileIDs: accepted,
            titleArabic: "أدخل الرقم السري لفتح الإعدادات",
            titleEnglish: "Enter PIN to open Settings")
    }

    /// Verify a PIN against the pending challenge; performs the
    /// gated action on success.
    private var pinChallengeFailures = 0

    @discardableResult
    func verifyPINChallenge(_ pin: String) -> Bool {
        guard let challenge = pinChallenge else { return false }
        guard let matched = ProfileSecurity.matchingProfile(
            pin: pin, anyOf: challenge.acceptedProfileIDs)
        else {
            pinChallengeFailures += 1
            if pinChallengeFailures >= 5 {
                // Dismiss the challenge; ProfileSecurity's
                // persisted lockout governs the next attempt.
                pinChallenge = nil
                pinChallengeFailures = 0
            }
            return false
        }
        pinChallengeFailures = 0
        switch challenge.purpose {
        case .switchProfile(let id):
            // Leaving kids with a parent PIN does not waive
            // the TARGET profile's own PIN: if the entered
            // PIN was not the target's, challenge for it next.
            if matched != id,
               ProfileSecurity.hasPIN(profileID: id),
               let target = profiles.first(
                   where: { $0.id == id }) {
                pinChallenge = PINChallenge(
                    purpose: .switchProfile(id),
                    acceptedProfileIDs: [id],
                    titleArabic: "أدخل الرقم السري لملف \(target.name)",
                    titleEnglish: "Enter PIN for \(target.name)")
                return true
            }
            pinChallenge = nil
            switchProfile(to: id)
        case .unlockSettings:
            pinChallenge = nil
            kidsSettingsUnlocked = true
        }
        return true
    }

    /// Kids certification filter. Unknown certification stays visible
    /// (most add-on metas omit it); known over-limit titles hide.
    func kidsAllows(_ meta: MetaPreview) -> Bool {
        guard activeProfile.isKidsProfile else { return true }
        guard let rank = CertificationRank.rank(
            of: meta.certification) else { return true }
        return rank <= settings.kidsMaxCertification.rank
    }

    func kidsFiltered(_ items: [MetaPreview]) -> [MetaPreview] {
        items.filter { kidsAllows($0) }
    }

    func setKidsProfile(profileID: String, isKids: Bool) {
        // Turning kids mode OFF for the active kids profile
        // requires the settings unlock, whoever calls this.
        if !isKids, profileID == activeProfileID,
           activeProfile.isKidsProfile, !kidsSettingsUnlocked {
            return
        }
        guard let index = profiles.firstIndex(
            where: { $0.id == profileID }) else { return }
        var updated = profiles
        updated[index].isKidsProfile = isKids
        profiles = updated
    }

    func deleteProfile(id: String) {
        guard profiles.count > 1,
              profiles.contains(where: { $0.id == id }) else {
            return
        }
        let wasActive = activeProfileID == id
        profiles.removeAll { $0.id == id }
        if wasActive, let first = profiles.first {
            // switchProfile's same-id guard needs a stale
            // active id to differ from; it does (deleted id).
            switchProfile(to: first.id)
        }
        // Verify the deletion persisted BEFORE destroying the
        // profile's PIN: if the write failed the profile can
        // resurrect on next launch, and it must not come back
        // with its PIN silently gone.
        if flushPersistence(forceRotation: true) {
            ProfileSecurity.removePIN(profileID: id)
            UserDefaults.standard.removeObject(
                forKey: "wamda.trakt.lastSync." + id)
            // Manual watched-off records die with the
            // profile (item 7); a recycled profile id must
            // not inherit another profile's suppressions.
            var manualOff = loadManualWatchedOff()
            if manualOff.removeValue(forKey: id) != nil {
                saveManualWatchedOff(manualOff)
            }
        }
        publishTopShelf(force: true)
    }

    // MARK: Library & watched state (active profile)

    func isInLibrary(metaID: String) -> Bool {
        // Build 49: active account only.
        activeProfile.library.contains { $0.metaID == metaID }
    }

    func toggleLibrary(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        // Build 49: toggle applies to the active account
        // only; other accounts' lists are untouched.
        let removing = activeProfile.library.contains {
            $0.metaID == item.metaID && $0.type == item.type
        }
        updateActiveProfile { profile in
            if removing {
                profile.library.removeAll {
                    $0.metaID == item.metaID
                        && $0.type == item.type
                }
            } else if !profile.library.contains(where: {
                $0.metaID == item.metaID
                    && $0.type == item.type
            }) {
                profile.library.append(item)
            }
        }
    }

    /// Who is changing watched state (item 7). Manual eye
    /// toggles are the user's explicit word: a manual
    /// unmark is recorded and automatic marking (player
    /// threshold / next-episode advance) must never undo
    /// it; a manual mark clears that record. Automatic
    /// changes only ever mark, and only when not
    /// suppressed.
    enum WatchedMarkSource {
        case manual, automatic
    }

    func isWatched(videoID: String) -> Bool {
        activeProfile.watchedVideoIDs.contains(videoID)
    }

    /// Alias-aware watched check (item 7): true when ANY
    /// tt/tmdb spelling of this title/episode is marked.
    /// Episode cards should use this (with the title's
    /// metaID + type) instead of the exact-id check, which
    /// missed marks stored under the other namespace.
    /// DetailView's episodeKeys loop keeps working; this
    /// is the one-call form of the same folding.
    func isWatched(videoID: String, metaID: String?,
                   type: String) -> Bool {
        let aliases = Self.watchedAliases(
            videoID: videoID, metaID: metaID, type: type)
        return aliases.contains {
            activeProfile.watchedVideoIDs.contains($0)
        }
    }

    /// True when the user manually unmarked this
    /// title/episode and automatic marking must stay off
    /// for it (item 7). The player (threshold + next-
    /// episode auto-mark) checks this — or simply calls
    /// `autoMarkWatched`, which checks it internally.
    /// Alias-aware: a manual unmark under either the tt or
    /// tmdb spelling suppresses both.
    func isAutoWatchedSuppressed(videoID: String,
                                 metaID: String? = nil,
                                 type: String = "movie") -> Bool {
        manualWatchedOffAt(
            aliases: Self.watchedAliases(
                videoID: videoID, metaID: metaID, type: type),
            profileID: activeProfileID) != nil
    }

    /// Automatic watched mark (item 7): player threshold /
    /// advancing to the next episode. No-op (returns
    /// false) when the user manually unmarked this
    /// title/episode — that manual off is respected until
    /// the user marks it again by hand. Otherwise marks
    /// exactly like `setWatched(..., source: .automatic)`:
    /// alias folding, continue-watching/progress cleared,
    /// Trakt pushed once on change. Callers should pick a
    /// threshold where losing the resume point is correct
    /// (credits/next-episode), not mid-title.
    @discardableResult
    func autoMarkWatched(videoID: String,
                         metaID: String? = nil,
                         type: String = "movie") -> Bool {
        guard !isAutoWatchedSuppressed(
            videoID: videoID, metaID: metaID, type: type)
        else { return false }
        setWatched(videoID: videoID, watched: true,
                   metaID: metaID, type: type,
                   source: .automatic)
        return isWatched(videoID: videoID, metaID: metaID,
                         type: type)
    }

    /// Every local spelling of one title/episode: the id
    /// as passed plus the tt/tmdb aliases TraktIdentity
    /// derives when metaID supplies the other namespace.
    private static func watchedAliases(
        videoID: String, metaID: String?,
        type: String) -> [String] {
        var aliases = TraktIdentity.parse(
            videoID: videoID, metaID: metaID, type: type)?
            .allLocalVideoIDs ?? []
        if !aliases.contains(videoID) {
            aliases.append(videoID)
        }
        return aliases
    }

    func setWatched(videoID: String, watched: Bool,
                    metaID: String? = nil, type: String = "movie",
                    source: WatchedMarkSource = .manual) {
        guard !isGuestMode else { return }
        // Automatic changes only mark, and never override
        // a manual unmark (item 7). An automatic unmark
        // would also wrongly record a manual-off, so it is
        // dropped entirely.
        if source == .automatic {
            guard watched,
                  !isAutoWatchedSuppressed(
                    videoID: videoID, metaID: metaID,
                    type: type)
            else { return }
        }
        let identity = TraktIdentity.parse(
            videoID: videoID, metaID: metaID, type: type)
        // Fold tt/tmdb alias spellings of the same episode/
        // movie into one watched entry.
        let aliases = Self.watchedAliases(
            videoID: videoID, metaID: metaID, type: type)
        let wasWatched = aliases.contains {
            activeProfile.watchedVideoIDs.contains($0)
        }
        // Store ONE canonical spelling (IMDb-preferred,
        // matching Trakt pull's localVideoID) instead of
        // whichever alias the caller happened to pass, so
        // exact-id readers (Home/Discovery isWatched) and
        // alias-aware readers agree. Unmappable ids keep
        // the caller's spelling.
        let storedID = identity?.localVideoID ?? videoID
        updateActiveProfile { profile in
            if watched {
                profile.watchedVideoIDs.removeAll {
                    aliases.contains($0) && $0 != storedID
                }
                if !profile.watchedVideoIDs.contains(storedID) {
                    profile.watchedVideoIDs.append(storedID)
                }
                // Finished titles leave continue-watching.
                profile.continueItems.removeAll {
                    aliases.contains($0.videoID)
                }
                for alias in aliases {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                    profile.progressSeconds.removeValue(
                        forKey: alias)
                    profile.progressDurations.removeValue(
                        forKey: alias)
                }
            } else {
                profile.watchedVideoIDs.removeAll {
                    aliases.contains($0)
                }
            }
        }
        // Manual-off bookkeeping (item 7), after the state
        // change so a failed profile write cannot leave a
        // suppression for a mark that never landed:
        // manual unmark records every alias; manual mark
        // clears the record. Automatic marks were already
        // gated above and leave records untouched.
        if source == .manual {
            if watched {
                clearManualWatchedOff(aliases: aliases,
                                      profileID: activeProfileID)
            } else {
                recordManualWatchedOff(aliases: aliases,
                                       profileID: activeProfileID)
            }
        }
        // Push mark AND unmark once (not on every progress
        // tick). Unmarks previously never reached Trakt, so
        // the next pull resurrected them.
        if watched != wasWatched {
            trakt.pushWatched(identity: identity, watched: watched)
        }
        publishTopShelf()
    }

    // MARK: Manual watched-off persistence (item 7)

    private func loadManualWatchedOff()
        -> [String: [String: Double]] {
        if let manualWatchedOffByProfile {
            return manualWatchedOffByProfile
        }
        var loaded: [String: [String: Double]] = [:]
        if let data = defaults.data(
            forKey: Keys.manualWatchedOff),
           let decoded = try? JSONDecoder().decode(
            [String: [String: Double]].self, from: data) {
            loaded = decoded
        }
        manualWatchedOffByProfile = loaded
        return loaded
    }

    private func saveManualWatchedOff(
        _ value: [String: [String: Double]]) {
        manualWatchedOffByProfile = value
        if value.isEmpty {
            defaults.removeObject(forKey: Keys.manualWatchedOff)
        } else if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: Keys.manualWatchedOff)
        }
    }

    /// Newest manual-unmark time across these aliases for
    /// one profile, or nil when not suppressed.
    private func manualWatchedOffAt(
        aliases: [String], profileID: String) -> Double? {
        let records = loadManualWatchedOff()[profileID] ?? [:]
        return aliases.compactMap { records[$0] }.max()
    }

    private func recordManualWatchedOff(
        aliases: [String], profileID: String) {
        var all = loadManualWatchedOff()
        var records = all[profileID] ?? [:]
        let now = Date().timeIntervalSince1970
        for alias in aliases { records[alias] = now }
        // Bounded: a suppression list is small by nature;
        // drop the oldest beyond the cap rather than grow
        // UserDefaults without limit.
        if records.count > 2_000 {
            let kept = records.sorted { $0.value > $1.value }
                .prefix(2_000)
            records = Dictionary(
                uniqueKeysWithValues: kept.map {
                    ($0.key, $0.value)
                })
        }
        all[profileID] = records
        saveManualWatchedOff(all)
    }

    private func clearManualWatchedOff(
        aliases: [String], profileID: String) {
        var all = loadManualWatchedOff()
        guard var records = all[profileID],
              aliases.contains(where: { records[$0] != nil })
        else { return }
        for alias in aliases {
            records.removeValue(forKey: alias)
        }
        if records.isEmpty {
            all.removeValue(forKey: profileID)
        } else {
            all[profileID] = records
        }
        saveManualWatchedOff(all)
    }

    /// Coalesced playback progress (round 10 perf): the
    /// player ticks every ~10 s, and each tick used to
    /// mutate `profiles` — republishing the whole app —
    /// then schedule a full persistence flush (encode,
    /// file/defaults writes, Keychain refs, synchronize)
    /// behind the playing video. Ticks during playback
    /// now land in this non-published slot and are
    /// applied to the profile at most every 30 s, and
    /// immediately when playback ends, the app
    /// backgrounds (flushPersistence), or a finished/
    /// reset write arrives. Nothing is lost: the slot
    /// holds the LATEST fraction, and applying it writes
    /// progress + continue item exactly as before.
    private struct PendingProgress {
        var profileID: String
        var videoID: String
        var fraction: Double
        var seconds: Double
        var duration: Double
        var metaID: String?
        var type: String
        var name: String?
        var poster: String?
        var at: Double
    }
    private var pendingProgress: PendingProgress?
    private var pendingProgressTask: Task<Void, Never>?

    /// Build 44 (item 3): `seconds`/`duration` are the
    /// absolute position and length of the file actually
    /// played, stored alongside the fraction so resume
    /// no longer depends on the meta runtime matching
    /// the file. Default 0 = unknown (legacy callers,
    /// Trakt-shaped writes): resume then falls back to
    /// fraction x runtime, and any stale stored seconds
    /// for the title are dropped rather than paired
    /// with the new fraction.
    func setProgress(videoID: String, fraction: Double,
                     seconds: Double = 0,
                     duration: Double = 0,
                     metaID: String? = nil, type: String = "movie",
                     name: String? = nil, poster: String? = nil) {
        guard !isGuestMode, fraction.isFinite else { return }
        let clamped = min(max(fraction, 0), 1)
        let cleanDuration = duration.isFinite
            && duration > 0
            ? min(duration, 86_400) : 0
        var cleanSeconds = seconds.isFinite && seconds > 0
            ? min(seconds, 86_400) : 0
        if cleanSeconds == 0, cleanDuration > 0,
           clamped > 0, clamped < 0.95 {
            // Duration known, position not passed: the
            // fraction of THIS file is still exact.
            cleanSeconds = clamped * cleanDuration
        }
        if cleanDuration > 0 {
            cleanSeconds = min(cleanSeconds, cleanDuration)
        }
        let now = Date().timeIntervalSince1970
        // Ordinary tick while playing: coalesce. Finished/
        // reset and writes outside playback (exit flush,
        // manual) apply immediately.
        if clamped > 0, clamped < 0.95, isPlaybackActive {
            if let pending = pendingProgress,
               pending.videoID != videoID
                   || pending.profileID != activeProfileID {
                applyPendingProgress()
            }
            let firstTick = pendingProgress == nil
            pendingProgress = PendingProgress(
                profileID: activeProfileID,
                videoID: videoID, fraction: clamped,
                seconds: cleanSeconds,
                duration: cleanDuration,
                metaID: metaID, type: type, name: name,
                poster: poster, at: now)
            if firstTick {
                // Fixed 30 s deadline from the first tick:
                // later ticks refresh the value, they do
                // not postpone the write forever.
                pendingProgressTask?.cancel()
                pendingProgressTask = Task { @MainActor
                    [weak self] in
                    try? await Task.sleep(
                        nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.applyPendingProgress()
                }
            }
            return
        }
        // Immediate write supersedes any coalesced tick
        // for the same title; a tick for another title
        // lands first so it cannot be lost.
        if let pending = pendingProgress {
            if pending.videoID == videoID {
                pendingProgress = nil
                pendingProgressTask?.cancel()
                pendingProgressTask = nil
            } else {
                applyPendingProgress()
            }
        }
        applyProgress(
            profileID: activeProfileID, videoID: videoID,
            fraction: clamped, seconds: cleanSeconds,
            duration: cleanDuration,
            metaID: metaID, type: type,
            name: name, poster: poster, at: now)
    }

    /// Land the coalesced tick (30 s timer, playback end,
    /// background flush). Safe to call when empty.
    func applyPendingProgress() {
        pendingProgressTask?.cancel()
        pendingProgressTask = nil
        guard let pending = pendingProgress else { return }
        pendingProgress = nil
        applyProgress(
            profileID: pending.profileID,
            videoID: pending.videoID,
            fraction: pending.fraction,
            seconds: pending.seconds,
            duration: pending.duration,
            metaID: pending.metaID, type: pending.type,
            name: pending.name, poster: pending.poster,
            at: pending.at)
    }

    private func applyProgress(
        profileID: String, videoID: String,
        fraction clamped: Double,
        seconds: Double = 0, duration: Double = 0,
        metaID: String?,
        type: String, name: String?, poster: String?,
        at now: Double) {
        let identity = TraktIdentity.parse(
            videoID: videoID, metaID: metaID, type: type)
        let aliases = identity?.allLocalVideoIDs ?? [videoID]
        // A newer writer (Trakt pull, exit flush) already
        // landed past this tick: never regress progress.
        if clamped > 0, clamped < 0.95,
           let profile = profiles.first(
               where: { $0.id == profileID }),
           let existingAt = aliases.compactMap({
               profile.progressUpdatedAt[$0]
           }).max(),
           existingAt > now {
            return
        }
        updateProfile(id: profileID) { profile in
            // Build 56: new playback cancels any old
            // manual hide for this title. A stale/future
            // hiddenContinue stamp made the row vanish
            // forever however much was watched after.
            let hideSuffix = "|" + (metaID
                ?? identity?.localMetaID ?? videoID)
            profile.hiddenContinue = profile.hiddenContinue
                .filter { !$0.key.hasSuffix(hideSuffix) }
            if clamped <= 0 || clamped >= 0.95 {
                // Finished/reset: progress and the continue row
                // go together. The old code stored >=0.95
                // progress but left the stale continue item (and
                // its Top Shelf entry) behind forever.
                for alias in aliases {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                    profile.progressSeconds.removeValue(
                        forKey: alias)
                    profile.progressDurations.removeValue(
                        forKey: alias)
                }
                profile.continueItems.removeAll {
                    aliases.contains($0.videoID)
                }
                return
            }
            for alias in aliases where alias != videoID {
                profile.progress.removeValue(forKey: alias)
                profile.progressUpdatedAt.removeValue(forKey: alias)
                profile.progressSeconds.removeValue(
                    forKey: alias)
                profile.progressDurations.removeValue(
                    forKey: alias)
            }
            profile.progress[videoID] = clamped
            profile.progressUpdatedAt[videoID] = now
            // Seconds/duration land with the fraction or
            // not at all: a seconds-less write must not
            // leave an older position paired with this
            // newer fraction.
            if seconds > 0 {
                profile.progressSeconds[videoID] = seconds
            } else {
                profile.progressSeconds.removeValue(
                    forKey: videoID)
            }
            if duration > 0 {
                profile.progressDurations[videoID] = duration
            } else {
                profile.progressDurations.removeValue(
                    forKey: videoID)
            }
            let existing = profile.continueItems.first {
                aliases.contains($0.videoID)
            }
            let item = ContinueItem(
                videoID: videoID,
                metaID: metaID ?? existing?.metaID ?? videoID,
                type: type,
                name: name ?? existing?.name ?? videoID,
                poster: poster ?? existing?.poster,
                progress: clamped,
                updatedAt: now)
            profile.continueItems.removeAll {
                aliases.contains($0.videoID)
            }
            profile.continueItems.append(item)
            profile.continueItems.sort {
                $0.updatedAt > $1.updatedAt
            }
            if profile.continueItems.count > 100 {
                profile.continueItems = Array(
                    profile.continueItems.prefix(100))
            }
        }
        publishTopShelf()
    }

    // MARK: Stored progress / resume (build 44, item 3)

    /// One title's stored position across its identity
    /// aliases. `seconds`/`duration` are 0 when unknown
    /// (legacy saves, Trakt-sourced entries).
    struct StoredProgress {
        var fraction: Double
        var seconds: Double
        var duration: Double
        var updatedAt: Double
    }

    /// Most-recent write wins across aliases — NOT the
    /// largest fraction: rewinding and stopping at 20%
    /// after an older 90% under another alias spelling
    /// must resume at 20%. Unstamped legacy entries
    /// (updatedAt 0) keep the old furthest-wins
    /// behaviour among themselves, and any stamped
    /// entry outranks them.
    func storedProgress(keys: [String]) -> StoredProgress? {
        let profile = activeProfile
        var best: StoredProgress?
        for key in keys {
            guard let fraction = profile.progress[key],
                  fraction.isFinite else { continue }
            let entry = StoredProgress(
                fraction: min(max(fraction, 0), 1),
                seconds: profile.progressSeconds[key] ?? 0,
                duration: profile.progressDurations[key] ?? 0,
                updatedAt: profile.progressUpdatedAt[key] ?? 0)
            guard let current = best else {
                best = entry
                continue
            }
            if entry.updatedAt > current.updatedAt
                || (entry.updatedAt == current.updatedAt
                    && entry.fraction > current.fraction) {
                best = entry
            }
        }
        return best
    }

    /// Resume position in seconds for a title: stored
    /// absolute seconds first (clamped to the stored
    /// file duration when known, and never into the
    /// finished zone), fraction x duration next, and
    /// fraction x meta runtime only as the legacy/Trakt
    /// fallback. 0 = start from the beginning (no
    /// progress, or finished >= 95%).
    func resumeSeconds(keys: [String],
                       metaRuntimeMinutes: Int?) -> Double {
        guard let stored = storedProgress(keys: keys),
              stored.fraction > 0,
              stored.fraction < 0.95 else { return 0 }
        let duration = stored.duration.isFinite
            && stored.duration > 0
            ? min(stored.duration, 86_400) : 0
        if stored.seconds.isFinite, stored.seconds > 0 {
            var resume = min(stored.seconds, 86_400)
            if duration > 0 {
                resume = min(resume, duration * 0.95)
            }
            return resume
        }
        if duration > 0 {
            return stored.fraction * duration
        }
        if let metaRuntimeMinutes, metaRuntimeMinutes > 0 {
            return stored.fraction
                * Double(metaRuntimeMinutes) * 60
        }
        return 0
    }

    // MARK: Watchlist (أبغى أشوفه, Trakt-synced)

    func isInWatchlist(metaID: String) -> Bool {
        // Build 49: active account only.
        activeProfile.watchlist.contains { $0.metaID == metaID }
    }

    /// قائمتي is unified: local library + Trakt watchlist are one list.
    func isInMyList(metaID: String) -> Bool {
        isInLibrary(metaID: metaID) || isInWatchlist(metaID: metaID)
    }

    func toggleMyList(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        // Build 49: decision from the active account only.
        let adding = !activeProfile.library.contains {
            $0.metaID == item.metaID && $0.type == item.type
        } && !activeProfile.watchlist.contains {
            $0.metaID == item.metaID && $0.type == item.type
        }
        var stamped = item
        if stamped.addedAt == nil {
            stamped.addedAt = Date().timeIntervalSince1970
        }
        updateActiveProfile { profile in
            if adding {
                if !profile.library.contains(where: {
                    $0.metaID == item.metaID && $0.type == item.type
                }) {
                    profile.library.append(stamped)
                }
                if !profile.watchlist.contains(where: {
                    $0.metaID == item.metaID && $0.type == item.type
                }) {
                    profile.watchlist.append(stamped)
                }
            } else {
                profile.library.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlist.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlistSyncedIDs.removeAll {
                    $0 == item.metaID
                }
            }
        }
        trakt.pushWatchlistChange(
            metaID: item.metaID, type: item.type, added: adding)
        // Poster flies to قائمتي on add; subtle fade on remove.
        // Source frame is whatever poster last reported for this
        // title (card long-press, detail header, home hero row
        // card); nil falls back to screen centre in the overlay.
        myListFlight = MyListFlightEvent(
            poster: item.poster, title: item.name,
            from: posterFrames[item.metaID], adding: adding)
    }

    /// Union of library + watchlist, deduped (قائمتي grid
    /// source). Round 8: duplicates are MERGED, not
    /// first-wins — the watchlist copy (Trakt: English title,
    /// no poster/overview) used to shadow the richer Arabic
    /// library copy of the same title, which is why قائمتي
    /// read English while the rest of the app was Arabic.
    var myListItems: [MediaCollection.Item] {
        var order: [String] = []
        var byKey: [String: MediaCollection.Item] = [:]
        // Build 49: active account's list only.
        for item in activeProfile.library + activeProfile.watchlist {
            let key = item.type + "|" + item.metaID
            if let existing = byKey[key] {
                byKey[key] = Self.mergedListItem(
                    existing, item,
                    preferArabic: settings.language == .arabic)
            } else {
                order.append(key)
                byKey[key] = item
            }
        }
        return order.compactMap { byKey[$0] }
    }

    /// Merge two stored copies of one list title: Arabic
    /// title/overview win in Arabic UI (and vice versa the
    /// first copy wins in English UI), missing artwork/
    /// ids/year/rating/genres fill from either side, the
    /// earliest addedAt (sort position) is kept. Nothing is
    /// dropped that either copy carried.
    static func mergedListItem(
        _ first: MediaCollection.Item,
        _ second: MediaCollection.Item,
        preferArabic: Bool) -> MediaCollection.Item {
        var merged = first
        if preferArabic,
           !L10n.containsArabic(merged.name),
           L10n.containsArabic(second.name) {
            merged.name = second.name
        }
        if merged.poster == nil { merged.poster = second.poster }
        if merged.background == nil {
            merged.background = second.background
        }
        let overviewMissing = merged.overview?
            .trimmingCharacters(in: .whitespaces).isEmpty ?? true
        let arabicOverviewWins = preferArabic
            && !(merged.overview.map(L10n.containsArabic)
                ?? false)
            && (second.overview.map(L10n.containsArabic)
                ?? false)
        if overviewMissing || arabicOverviewWins {
            merged.overview = second.overview ?? merged.overview
        }
        if merged.genres == nil { merged.genres = second.genres }
        if merged.year == nil { merged.year = second.year }
        if merged.rating == nil { merged.rating = second.rating }
        if merged.runtimeMinutes == nil {
            merged.runtimeMinutes = second.runtimeMinutes
        }
        if merged.imdbID == nil { merged.imdbID = second.imdbID }
        merged.addedAt = [first.addedAt, second.addedAt]
            .compactMap { $0 }.min()
        return merged
    }

    /// Backfill ONLY missing fields of stored list items
    /// from TMDB-localized previews (poster/background/
    /// imdbID/year/overview/genres when absent, name only
    /// when it is still the bare metaID placeholder).
    /// Existing user data is never overwritten or removed;
    /// this just gives poster-less Trakt items artwork on
    /// every surface (Home row, Top Shelf, tonight picker),
    /// not only the قائمتي grid that enriched them.
    func backfillListMetadata(from previews: [MetaPreview]) {
        guard !previews.isEmpty, !isGuestMode else { return }
        let byKey = Dictionary(
            previews.map {
                ($0.type + "|" + $0.id, $0)
            }, uniquingKeysWith: { first, _ in first })
        updateActiveProfile { profile in
            func fill(_ item: inout MediaCollection.Item) {
                guard let preview = byKey[
                    item.type + "|" + item.metaID] else { return }
                if item.poster == nil {
                    item.poster = preview.poster
                }
                if item.background == nil {
                    item.background = preview.background
                }
                if item.imdbID == nil {
                    item.imdbID = preview.imdbID
                }
                if item.year == nil {
                    item.year = preview.year?.value
                }
                if item.genres == nil {
                    item.genres = preview.genres
                }
                if item.overview?
                    .trimmingCharacters(in: .whitespaces)
                    .isEmpty ?? true {
                    item.overview = preview.description
                }
                if item.name == item.metaID,
                   !preview.name.isEmpty {
                    item.name = preview.name
                }
            }
            for index in profile.library.indices {
                fill(&profile.library[index])
            }
            for index in profile.watchlist.indices {
                fill(&profile.watchlist[index])
            }
            for collection in profile.collections.indices {
                for index in profile.collections[collection]
                    .items.indices {
                    fill(&profile.collections[collection]
                        .items[index])
                }
            }
        }
    }

    func toggleWatchlist(_ item: MediaCollection.Item) {
        guard !isGuestMode else { return }
        // Build 49: active account only.
        let adding = !isInWatchlist(metaID: item.metaID)
        updateActiveProfile { profile in
            if adding {
                if !profile.watchlist.contains(where: {
                    $0.metaID == item.metaID
                        && $0.type == item.type
                }) {
                    profile.watchlist.append(item)
                }
            } else {
                profile.watchlist.removeAll {
                    $0.metaID == item.metaID && $0.type == item.type
                }
                profile.watchlistSyncedIDs.removeAll {
                    $0 == item.metaID
                }
            }
        }
        trakt.pushWatchlistChange(
            metaID: item.metaID, type: item.type, added: adding)
    }

    /// Merge the Trakt watchlist into a SPECIFIC profile:
    /// remote removals (previously synced, now gone) drop
    /// locally; remote additions appear locally; returns local
    /// items Trakt has not seen (caller pushes them).
    /// `aliases` maps a remote metaID to its other spellings
    /// (tt… <-> tmdb:…) so a title already listed under the
    /// other spelling is folded, not duplicated.
    func applyTraktWatchlist(
        remote: [MediaCollection.Item],
        aliases: [String: [String]] = [:],
        profileID: String? = nil)
        -> [MediaCollection.Item] {
        var unsynced: [MediaCollection.Item] = []
        let targetID = profileID ?? activeProfileID
        updateProfile(id: targetID) { profile in
            // Remote identity set including alias spellings.
            var remoteKeys = Set<String>()
            for item in remote {
                remoteKeys.insert(item.type + "|" + item.metaID)
                for alias in aliases[item.metaID] ?? [] {
                    remoteKeys.insert(item.type + "|" + alias)
                }
            }
            let previouslySynced = Set(profile.watchlistSyncedIDs)
            profile.watchlist.removeAll { item in
                previouslySynced.contains(item.metaID)
                    && !remoteKeys.contains(
                        item.type + "|" + item.metaID)
            }
            for item in remote {
                let spellings = [item.metaID]
                    + (aliases[item.metaID] ?? [])
                if let index = profile.watchlist.firstIndex(
                    where: {
                        $0.type == item.type
                            && spellings.contains($0.metaID)
                    }) {
                    // Fold alias spelling to the remote one,
                    // keeping local poster/name richness.
                    // Round 8: also fill (never overwrite)
                    // missing fields from the remote copy, so
                    // a sparse local entry gains what Trakt
                    // carried instead of staying bare.
                    let local = profile.watchlist[index]
                    var merged = Self.mergedListItem(
                        local, item,
                        preferArabic: profile.settings.language
                            == .arabic)
                    merged.metaID = item.metaID
                    profile.watchlist[index] = merged
                } else {
                    profile.watchlist.append(item)
                }
                // The library half of قائمتي folds too.
                for index in profile.library.indices
                where profile.library[index].type == item.type
                    && spellings.contains(
                        profile.library[index].metaID)
                    && profile.library[index].metaID != item.metaID {
                    profile.library[index].metaID = item.metaID
                }
            }
            profile.watchlistSyncedIDs = Array(
                Set(remote.map { $0.metaID }))
            unsynced = profile.watchlist.filter {
                !remoteKeys.contains($0.type + "|" + $0.metaID)
            }
            profile.watchlist = Self.cappedItems(
                profile.watchlist, limit: 1000)
        }
        // Build 49: Trakt merge lands in its own profile
        // only — never copied to other accounts.
        return unsynced
    }

    func markWatchlistSynced(metaID: String, synced: Bool,
                             profileID: String? = nil) {
        updateProfile(id: profileID ?? activeProfileID) { profile in
            if synced {
                if !profile.watchlistSyncedIDs.contains(metaID) {
                    profile.watchlistSyncedIDs.append(metaID)
                }
            } else {
                profile.watchlistSyncedIDs.removeAll {
                    $0 == metaID
                }
            }
        }
    }

    // MARK: Personal star rating (تقييمي, Trakt-synced)

    func personalRating(metaID: String) -> Int? {
        activeProfile.personalRatings[metaID]
    }

    /// Type-qualified rating key. tmdb:123 the movie and
    /// tmdb:123 the series are different titles; the legacy
    /// bare-metaID key is kept in sync for existing readers.
    private static func ratingKey(metaID: String,
                                  type: String) -> String {
        type + "|" + metaID
    }

    /// Set/clear the personal 1...5 star rating; pushes to Trakt
    /// immediately (rating = stars x 2 on Trakt's 1...10 scale).
    func setPersonalRating(metaID: String, type: String, stars: Int?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            let key = Self.ratingKey(metaID: metaID, type: type)
            if let stars {
                let value = min(max(stars, 1), 5)
                profile.personalRatings[key] = value
                profile.personalRatings[metaID] = value
            } else {
                profile.personalRatings.removeValue(forKey: key)
                // Legacy key survives only if the other type
                // with the same tmdb id still has a rating.
                let otherType = type == "series" ? "movie" : "series"
                if let other = profile.personalRatings[
                    Self.ratingKey(metaID: metaID, type: otherType)] {
                    profile.personalRatings[metaID] = other
                } else {
                    profile.personalRatings.removeValue(
                        forKey: metaID)
                }
            }
        }
        trakt.pushPersonalRating(metaID: metaID, type: type,
                                 stars: stars,
                                 profileID: activeProfileID)
    }

    /// Set/clear the like/dislike verdict. Persists to
    /// `Profile.verdicts` (and mirrors the legacy star value so
    /// older builds/pulls stay consistent), then pushes to Trakt
    /// through the existing rating path: like = 5 stars = Trakt
    /// 10, dislike = 1 star = Trakt 2, clear deletes the rating.
    func setVerdict(metaID: String, type: String,
                    verdict: PersonalVerdict?) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            let key = Self.ratingKey(metaID: metaID, type: type)
            if let verdict {
                profile.verdicts[key] = verdict
                profile.verdicts[metaID] = verdict
                profile.personalRatings[key] =
                    verdict.starsEquivalent
                profile.personalRatings[metaID] =
                    verdict.starsEquivalent
            } else {
                profile.verdicts.removeValue(forKey: key)
                profile.personalRatings.removeValue(forKey: key)
                let otherType = type == "series" ? "movie" : "series"
                let otherKey = Self.ratingKey(
                    metaID: metaID, type: otherType)
                if let other = profile.verdicts[otherKey] {
                    profile.verdicts[metaID] = other
                    profile.personalRatings[metaID] =
                        other.starsEquivalent
                } else {
                    profile.verdicts.removeValue(forKey: metaID)
                    profile.personalRatings.removeValue(
                        forKey: metaID)
                }
            }
        }
        trakt.pushPersonalRating(
            metaID: metaID, type: type,
            stars: verdict?.starsEquivalent,
            profileID: activeProfileID)
    }

    /// Merge ratings pulled from Trakt into a specific
    /// profile (remote wins for titles it knows; local-only
    /// ratings are returned for the caller to push up).
    /// Entries carry their type and alias spellings so a
    /// tmdb-rated movie never overwrites the same-numbered
    /// series, and a tt… remote rating folds a local tmdb:…
    /// one instead of duplicating it.
    func applyTraktRatings(
        remote: [(metaID: String, type: String, stars: Int,
                  aliases: [String])],
        profileID: String? = nil) -> [String: Int] {
        var localOnly: [String: Int] = [:]
        updateProfile(id: profileID ?? activeProfileID) { profile in
            var remoteKeys = Set<String>()
            for entry in remote {
                let spellings = [entry.metaID] + entry.aliases
                for spelling in spellings {
                    remoteKeys.insert(Self.ratingKey(
                        metaID: spelling, type: entry.type))
                    remoteKeys.insert(spelling)
                }
                // Clear alias spellings, then write canonical.
                for spelling in entry.aliases {
                    profile.personalRatings.removeValue(
                        forKey: Self.ratingKey(
                            metaID: spelling, type: entry.type))
                    profile.verdicts.removeValue(
                        forKey: Self.ratingKey(
                            metaID: spelling, type: entry.type))
                }
                let key = Self.ratingKey(
                    metaID: entry.metaID, type: entry.type)
                profile.personalRatings[key] = entry.stars
                profile.personalRatings[entry.metaID] = entry.stars
                if let verdict = PersonalVerdict(
                    stars: entry.stars) {
                    profile.verdicts[key] = verdict
                    profile.verdicts[entry.metaID] = verdict
                } else {
                    profile.verdicts.removeValue(forKey: key)
                    profile.verdicts.removeValue(
                        forKey: entry.metaID)
                }
            }
            // Local-only: typed keys Trakt does not know.
            // (Legacy bare keys duplicate typed ones and are
            // not pushed separately.)
            for (key, stars) in profile.personalRatings
            where key.contains("|")
                && !remoteKeys.contains(key) {
                let metaID = String(key.drop(
                    while: { $0 != "|" }).dropFirst())
                if localOnly[metaID] == nil {
                    localOnly[metaID] = stars
                }
            }
            // Legacy-only ratings (pre-typed-key saves) still
            // count as local-only so they get pushed once.
            for (key, stars) in profile.personalRatings
            where !key.contains("|")
                && !remoteKeys.contains(key)
                && profile.personalRatings[
                    Self.ratingKey(metaID: key, type: "movie")]
                    == nil
                && profile.personalRatings[
                    Self.ratingKey(metaID: key, type: "series")]
                    == nil {
                if localOnly[key] == nil {
                    localOnly[key] = stars
                }
            }
        }
        return localOnly
    }

    // MARK: Per-title offsets & viewing history

    /// Legacy per-video reader, neutralized: ONLY a
    /// value stored for this exact video counts. The
    /// dead global `settings.subtitleOffsetMs` is never
    /// a fallback — inheriting one offset into every
    /// source was the inherited-delay bug.
    func subtitleOffsetMs(videoID: String) -> Int {
        activeProfile.subtitleOffsetsMs[videoID] ?? 0
    }

    func audioOffsetMs(videoID: String) -> Int {
        activeProfile.audioOffsetsMs[videoID] ?? settings.audioOffsetMs
    }

    func setOffsets(videoID: String, subtitleMs: Int, audioMs: Int) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            profile.subtitleOffsetsMs[videoID] =
                min(max(subtitleMs, -60_000), 60_000)
            profile.audioOffsetsMs[videoID] =
                min(max(audioMs, -60_000), 60_000)
        }
    }

    /// Record a finished internal-playback session for statistics.
    func recordWatchSession(videoID: String, metaID: String?,
                            type: String, name: String,
                            genres: [String], seconds: Double,
                            completed: Bool) {
        guard !isGuestMode, seconds.isFinite,
              seconds >= 20 || completed else { return }
        updateActiveProfile { profile in
            // Build 56: a real session also cancels an
            // old manual hide (see applyProgress).
            let hideSuffix = "|" + (metaID ?? videoID)
            profile.hiddenContinue = profile.hiddenContinue
                .filter { !$0.key.hasSuffix(hideSuffix) }
            profile.watchHistory.append(WatchEvent(
                videoID: videoID, metaID: metaID ?? videoID,
                type: type,
                name: String(name.prefix(200)),
                genres: Array(genres.prefix(8)),
                seconds: min(max(seconds, 0), 86_400),
                completed: completed))
            // Cap history so persistence stays light.
            if profile.watchHistory.count > 500 {
                profile.watchHistory.removeFirst(
                    profile.watchHistory.count - 500)
            }
        }
    }

    // MARK: Trakt pull merge (newest wins)

    /// Merges Trakt /sync/playback + /sync/watched/* payloads
    /// into a SPECIFIC profile (the one that started the
    /// pull). Playback progress applies only when Trakt's
    /// paused_at is newer than the local write; watched marks
    /// clear stale progress; tt/tmdb alias spellings fold into
    /// one entry. Set/dictionary based throughout: the old
    /// per-entry `contains` scans over watched/continue arrays
    /// were O(n^2) on a large Trakt history and froze the UI
    /// on the main actor.
    func applyTraktPull(playback: [[String: Any]],
                        watchedMovies: [[String: Any]],
                        watchedShows: [[String: Any]],
                        profileID: String? = nil) {
        let targetProfileID = profileID ?? activeProfileID
        // Manual watched-off snapshot for this pull (item
        // 7): a Trakt watched mark older than the user's
        // manual unmark must not resurrect the eye.
        let manualOffRecords =
            loadManualWatchedOff()[targetProfileID] ?? [:]
        var aliasesToClearManualOff: [[String]] = []
        updateProfile(id: targetProfileID) { profile in
            var watchedSet = Set(profile.watchedVideoIDs)
            var continueByVideoID: [String: ContinueItem] = [:]
            for item in profile.continueItems {
                continueByVideoID[item.videoID] = item
            }

            for entry in playback.prefix(500) {
                guard let parsed = Self.parseTraktPlayback(entry)
                else { continue }
                let identity = parsed.identity
                let videoID = identity.localVideoID
                let aliases = identity.allLocalVideoIDs
                let localAt = aliases.compactMap {
                    profile.progressUpdatedAt[$0]
                }.max() ?? 0
                // Build 44 (item 3): STRICTLY newer wins.
                // `>=` let a late pull stamped in the same
                // second as a local write overwrite it,
                // and a coalesced playback tick still
                // sitting in pendingProgress (not yet in
                // the profile, so invisible to localAt)
                // lost to any pull that landed inside its
                // 30 s window. Either way the newer local
                // position — seconds included — stands.
                let pendingAt: Double
                if let pending = pendingProgress,
                   pending.profileID == targetProfileID,
                   aliases.contains(pending.videoID) {
                    pendingAt = pending.at
                } else {
                    pendingAt = 0
                }
                guard parsed.pausedAt > localAt,
                      parsed.pausedAt > pendingAt,
                      parsed.fraction > 0,
                      parsed.fraction < 0.95 else { continue }
                for alias in aliases where alias != videoID {
                    profile.progress.removeValue(forKey: alias)
                    profile.progressUpdatedAt.removeValue(
                        forKey: alias)
                    continueByVideoID.removeValue(forKey: alias)
                }
                profile.progress[videoID] = parsed.fraction
                profile.progressUpdatedAt[videoID] = parsed.pausedAt
                // Trakt carries a percent only: drop any
                // local seconds/duration so resume uses
                // fraction x runtime for THIS entry
                // instead of a stale absolute position
                // from an older local session.
                for alias in aliases {
                    profile.progressSeconds.removeValue(
                        forKey: alias)
                    profile.progressDurations.removeValue(
                        forKey: alias)
                }
                let poster = aliases.compactMap {
                    continueByVideoID[$0]?.poster
                }.first
                continueByVideoID[videoID] = ContinueItem(
                    videoID: videoID,
                    metaID: identity.localMetaID,
                    type: identity.kind == .episode
                        ? "series" : "movie",
                    name: parsed.name,
                    poster: poster,
                    progress: parsed.fraction,
                    updatedAt: parsed.pausedAt)
            }

            func applyWatched(_ identity: TraktIdentity,
                              at: Double?) {
                let videoID = identity.localVideoID
                let aliases = identity.allLocalVideoIDs
                // Item 7: respect a manual unmark. Only a
                // watch NEWER than the unmark (rewatched on
                // Trakt/Infuse afterwards) re-marks, and it
                // clears the suppression; an older/undated
                // mark is the pre-unmark history resurfacing.
                if let manualOffAt = aliases.compactMap({
                    manualOffRecords[$0]
                }).max() {
                    guard let at, at > manualOffAt else {
                        return
                    }
                    aliasesToClearManualOff.append(aliases)
                }
                for alias in aliases where alias != videoID {
                    watchedSet.remove(alias)
                }
                watchedSet.insert(videoID)
                // Clear progress only when the watch is at
                // least as new as the saved position (a rewatch
                // in progress stays in the row).
                let progressAt = aliases.compactMap {
                    profile.progressUpdatedAt[$0]
                }.max() ?? 0
                if (at ?? .infinity) >= progressAt {
                    for alias in aliases {
                        profile.progress.removeValue(forKey: alias)
                        profile.progressUpdatedAt.removeValue(
                            forKey: alias)
                        profile.progressSeconds.removeValue(
                            forKey: alias)
                        profile.progressDurations.removeValue(
                            forKey: alias)
                        continueByVideoID.removeValue(forKey: alias)
                    }
                }
            }

            for entry in watchedMovies.prefix(10_000) {
                guard let movie = entry["movie"] as? [String: Any],
                      let identity = Self.identity(from: movie)
                else { continue }
                applyWatched(
                    identity,
                    at: Self.epoch(entry["last_watched_at"]))
            }
            for entry in watchedShows.prefix(5_000) {
                guard let show = entry["show"] as? [String: Any],
                      let showIdentity = Self.identity(from: show)
                else { continue }
                var episodeBudget = 2_000
                for season in (entry["seasons"]
                    as? [[String: Any]] ?? []).prefix(200) {
                    guard let seasonNumber =
                        (season["number"] as? NSNumber)?.intValue,
                          (0...100).contains(seasonNumber)
                    else { continue }
                    for episode in (season["episodes"]
                        as? [[String: Any]] ?? []).prefix(500) {
                        episodeBudget -= 1
                        guard episodeBudget >= 0 else { break }
                        guard let episodeNumber =
                            (episode["number"] as? NSNumber)?
                                .intValue,
                              let identity = TraktIdentity
                                .fromTraktIDs(
                                    imdb: showIdentity.imdb,
                                    tmdb: showIdentity.tmdb,
                                    season: seasonNumber,
                                    episode: episodeNumber)
                        else { continue }
                        applyWatched(
                            identity,
                            at: Self.epoch(
                                episode["last_watched_at"])
                                ?? Self.epoch(
                                    entry["last_watched_at"]))
                    }
                }
            }

            // Preserve local append order for existing entries,
            // then append newly learned ones; cap the tail
            // (newest) so a huge Trakt history cannot blow the
            // persistence budget.
            var orderedWatched = profile.watchedVideoIDs.filter {
                watchedSet.contains($0)
            }
            let existing = Set(orderedWatched)
            orderedWatched += watchedSet.subtracting(existing)
                .sorted()
            profile.watchedVideoIDs = Array(
                orderedWatched.suffix(20_000))
            profile.continueItems = Array(
                continueByVideoID.values
                    .sorted { $0.updatedAt > $1.updatedAt }
                    .prefix(100))
            Self.pruneProgress(of: &profile)
        }
        for aliases in aliasesToClearManualOff {
            clearManualWatchedOff(
                aliases: aliases, profileID: targetProfileID)
        }
        if (profileID ?? activeProfileID) == activeProfileID {
            publishTopShelf()
        }
    }

    private static func identity(from object: [String: Any],
                                 season: Int? = nil,
                                 episode: Int? = nil) -> TraktIdentity? {
        let ids = object["ids"] as? [String: Any] ?? [:]
        return TraktIdentity.fromTraktIDs(
            imdb: ids["imdb"] as? String,
            tmdb: (ids["tmdb"] as? NSNumber)?.intValue,
            season: season, episode: episode)
    }

    private static func parseTraktPlayback(_ entry: [String: Any])
        -> (identity: TraktIdentity, fraction: Double,
            pausedAt: Double, name: String)? {
        let rawPercent = (entry["progress"] as? NSNumber)?
            .doubleValue ?? 0
        guard rawPercent.isFinite else { return nil }
        let percent = rawPercent
        // Future-dated paused_at would outrank every local
        // write forever; reject absurd timestamps.
        let pausedAt = epoch(entry["paused_at"]) ?? 0
        guard pausedAt > 0,
              pausedAt <= Date().timeIntervalSince1970 + 86_400
        else { return nil }
        if let movie = entry["movie"] as? [String: Any],
           let identity = identity(from: movie) {
            return (identity, min(max(percent / 100, 0), 1), pausedAt,
                    String((movie["title"] as? String
                        ?? identity.localVideoID).prefix(300)))
        }
        if let show = entry["show"] as? [String: Any],
           let episode = entry["episode"] as? [String: Any],
           let season = (episode["season"] as? NSNumber)?.intValue,
           let number = (episode["number"] as? NSNumber)?.intValue,
           let identity = identity(from: show, season: season,
                                   episode: number) {
            let showTitle = String(
                (show["title"] as? String
                    ?? identity.localMetaID).prefix(260))
            return (identity, min(max(percent / 100, 0), 1), pausedAt,
                    "\(showTitle) S\(season) E\(number)")
        }
        return nil
    }

    // Shared formatters: allocating an ISO8601DateFormatter
    // per history entry was a measurable part of the pull
    // freeze. Main-actor use only (AppStore is @MainActor).
    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func epoch(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        if let date = isoFractional.date(from: text) {
            return date.timeIntervalSince1970
        }
        return isoPlain.date(from: text)?.timeIntervalSince1970
    }

    private func updateActiveProfile(
        _ mutate: (inout Profile) -> Void) {
        updateProfile(id: activeProfileID, mutate)
    }

    /// Mutate a specific profile by id. No-op when the profile
    /// was deleted mid-operation (async Trakt merges).
    @discardableResult
    private func updateProfile(
        id: String, _ mutate: (inout Profile) -> Void) -> Bool {
        guard let index = profiles.firstIndex(
            where: { $0.id == id }) else { return false }
        var updated = profiles
        mutate(&updated[index])
        guard updated != profiles else { return true }
        profiles = updated
        if id == activeProfileID {
            // Keep the settings mirror in sync when a targeted
            // mutation touched the active profile's settings.
            let mirrored = updated[index].settings
            if mirrored != settings {
                isSwitchingProfile = true
                settings = mirrored
                isSwitchingProfile = false
            }
        }
        return true
    }

    // MARK: Add-ons

    /// Import an add-on by manifest URL. `origin` records
    /// who owns its lifecycle: Stremio sync passes
    /// `.stremio`; every in-Wamda paste/link path keeps
    /// the `.manual` default and is sync-deletion-proof.
    func importAddon(manifestURL rawURL: String,
                     origin: AddonOrigin = .manual)
        async throws {
        let url = Self.normalizedManifestURL(rawURL)
        // Scheme/host validation: only http(s) manifest URLs
        // with a real host and no embedded credentials are
        // ever fetched or stored.
        guard SecretRedactor.isAcceptableWebURL(url) else {
            throw AccountError.server(
                "رابط manifest غير صالح — لازم يكون رابط https كامل لإضافة.")
        }
        let manifest: AddonManifest
        do {
            manifest = try await addonClient.fetchManifest(
                manifestURL: url)
        } catch {
            // Add-on client errors can echo the manifest URL,
            // whose path/query carry the user's config keys.
            throw AccountError.server(SecretRedactor.scrub(
                (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription,
                secrets: [url, rawURL]))
        }
        // AppStore is @MainActor, so this async method already
        // resumes on the main actor after the await above.
        if let index = addons.firstIndex(where: {
            $0.manifestURL == url
        }) {
            // Re-import refreshes the manifest but keeps the
            // user's enabled flag (it used to silently
            // re-enable a disabled add-on). Origin is
            // manual-wins and permanent: a manual add-on
            // stays manual even when Stremio sync returns
            // its exact URL (sync adoption must not flip
            // it to sync-deletable), and a manual re-import
            // protects a managed/legacy add-on forever.
            // Only a never-manual legacy/managed entry is
            // adopted as `.stremio` by sync.
            addons[index].manifest = manifest
            if addons[index].origin == .manual
                || origin == .manual {
                addons[index].origin = .manual
            } else {
                addons[index].origin = origin
            }
            ensureCatalogRows(for: addons[index])
        } else {
            guard addons.count < 100 else {
                throw AccountError.server(
                    "وصلت حد الإضافات (100) — احذف إضافة قبل إضافة جديدة.")
            }
            let addon = InstalledAddon(
                manifestURL: url, manifest: manifest,
                origin: origin)
            addons.append(addon)
            ensureCatalogRows(for: addon)
        }
        // Fresh manifest may point at changed catalogs:
        // drop cached add-on responses for this session.
        AddonResponseCache.shared.clear()
        // Structural: write through immediately. The coalesced
        // persist left a window where installing an update
        // right after adding an add-on lost the add-on.
        flushPersistence(forceRotation: true)
    }

    struct StremioSyncResult {
        var imported = 0
        var failed = 0
        var removed = 0
        /// Stale managed add-ons kept because a current
        /// import failed: the failed URL may be the
        /// changed-config replacement for one of them,
        /// and deleting the working old config before
        /// its replacement installs would strand the
        /// viewer. They delete on the next clean sync.
        var deletionDeferred = 0
        var importedURLs: Set<String> = []
    }

    /// Pure reconciliation decision (simulated): which
    /// installed add-ons a successful Stremio collection
    /// fetch deletes. Only `.stremio`-managed entries
    /// whose exact normalized URL Stremio no longer
    /// returns; manual and legacy-unknown entries are
    /// always preserved. Any failed current import
    /// defers the post-import deletion (see
    /// StremioSyncResult); the one exception is the
    /// bounded cap-freeing deletion in
    /// `syncStremioAddons`, which runs before importing
    /// precisely so the cap cannot deadlock sync.
    static func staleStremioAddonURLs(
        addons: [InstalledAddon],
        currentURLs: Set<String>,
        failedImports: Int
    ) -> [String] {
        guard failedImports == 0 else { return [] }
        return addons.filter {
            $0.origin == .stremio
                && !currentURLs.contains($0.manifestURL)
        }.map(\.manifestURL)
    }

    /// Full Stremio add-on sync: import/adopt everything
    /// the account currently returns, then delete
    /// Stremio-managed add-ons it no longer returns
    /// (removed there, or superseded by a changed
    /// config URL). Call ONLY with a successfully
    /// fetched collection — a fetch failure must never
    /// reach here, or an outage would read as "user
    /// removed everything". An empty successful
    /// collection legitimately deletes every managed
    /// add-on; manual/legacy add-ons survive either way.
    /// Disconnecting Stremio does not call this and
    /// deletes nothing.
    func syncStremioAddons(
        manifestURLs rawURLs: [String],
        skippedCollectionEntries: Int = 0,
        refreshStoredManifests: Bool = false
    ) async -> StremioSyncResult {
        var result = StremioSyncResult()
        var seen = Set<String>()
        let currentURLs = rawURLs
            .map { Self.normalizedManifestURL($0) }
            .filter { seen.insert($0).inserted }
        let currentURLSet = Set(currentURLs)
        // 100-cap deadlock: at the cap, importing a
        // changed-config replacement failed (cap), the
        // failure deferred deletion of the stale managed
        // add-on it replaces, and every later sync hit
        // the same wall forever. Break it BEFORE
        // importing: this method is only called with a
        // successfully fetched collection, so a
        // `.stremio`-managed add-on absent from it is
        // already known-stale — deleting just enough of
        // those to free the needed slots does not depend
        // on the replacement import succeeding. Safety
        // bounds: only when no collection entry was
        // skipped (a skipped entry might be a managed
        // add-on's current form, so the stale set would
        // be unproven), only `.stremio` origin (manual
        // and legacy-unknown are never deleted here),
        // and only as many as the cap actually blocks.
        if skippedCollectionEntries <= 0 {
            let installedURLs = Set(
                addons.map { $0.manifestURL })
            let newCount = currentURLs.filter {
                !installedURLs.contains($0)
            }.count
            let freeSlots = max(0, 100 - addons.count)
            if newCount > freeSlots {
                let stale = Self.staleStremioAddonURLs(
                    addons: addons,
                    currentURLs: currentURLSet,
                    failedImports: 0)
                let freeing = Array(stale.prefix(
                    newCount - freeSlots))
                if !freeing.isEmpty {
                    removeAddons(manifestURLs: freeing)
                    result.removed += freeing.count
                }
            }
        }
        for url in currentURLs {
            do {
                try await importAddon(manifestURL: url,
                                      origin: .stremio)
                result.imported += 1
                result.importedURLs.insert(url)
            } catch {
                result.failed += 1
            }
        }
        // Skipped collection entries defer deletion
        // exactly like failed imports: either may be
        // the current form of a managed add-on.
        let deletionBlockers = result.failed
            + max(0, skippedCollectionEntries)
        let stale = Self.staleStremioAddonURLs(
            addons: addons,
            currentURLs: currentURLSet,
            failedImports: deletionBlockers)
        if deletionBlockers > 0 {
            result.deletionDeferred = addons.filter {
                $0.origin == .stremio
                    && !currentURLSet
                        .contains($0.manifestURL)
            }.count
        } else if !stale.isEmpty {
            removeAddons(manifestURLs: stale)
            // Accumulate: cap-freeing deletions above
            // already counted into `removed`.
            result.removed += stale.count
        }
        if refreshStoredManifests {
            // Add-ons the account did not return (manual/
            // legacy survivors) and failed imports retry
            // their manifest now instead of keeping a
            // stale stored copy until next launch.
            await refreshStoredAddonManifests(
                excluding: result.importedURLs)
        }
        return result
    }

    /// Accept the shapes users actually paste: `stremio://…`
    /// install links, a bare host/path with no scheme, a
    /// trailing slash, or the add-on's configure page URL
    /// (`…/configure` -> `…/manifest.json`). Query strings
    /// (baked config) are preserved.
    static func normalizedManifestURL(_ raw: String) -> String {
        var url = String(raw.trimmingCharacters(
            in: .whitespacesAndNewlines).prefix(4_096))
        // Fragments are never sent to a server and only
        // confuse identity/dedupe.
        if let fragment = url.firstIndex(of: "#") {
            url = String(url[..<fragment])
        }
        if url.lowercased().hasPrefix("stremio://") {
            url = "https://" + String(url.dropFirst(
                "stremio://".count))
        }
        if !url.contains("://") {
            url = "https://" + url
        }
        // Split query so path surgery never eats the config.
        var query = ""
        if let queryStart = url.firstIndex(of: "?") {
            query = String(url[queryStart...])
            url = String(url[..<queryStart])
        }
        while url.hasSuffix("/") { url.removeLast() }
        if url.hasSuffix("/configure") {
            url = String(url.dropLast("/configure".count))
                + "/manifest.json"
        } else if !url.hasSuffix("/manifest.json") {
            url += "/manifest.json"
        }
        return url + query
    }

    func removeAddon(manifestURL: String) {
        removeAddons(manifestURLs: [manifestURL])
    }

    /// Batch removal (manual delete and Stremio sync
    /// deletion share it): add-ons, their catalog items
    /// and Home rows in EVERY profile go together, and
    /// one structural flush lands the deletion —
    /// including the refs envelope that stops a stale
    /// refs copy resurrecting them next launch.
    private func removeAddons(manifestURLs: [String]) {
        let removed = Set(manifestURLs)
        guard !removed.isEmpty,
              addons.contains(where: {
                  removed.contains($0.manifestURL)
              }) else { return }
        addons.removeAll {
            removed.contains($0.manifestURL)
        }
        homeCatalogItems.removeAll {
            $0.sourceManifestURL.map(removed.contains)
                ?? false
        }
        tonightCatalogItems.removeAll {
            $0.sourceManifestURL.map(removed.contains)
                ?? false
        }
        mutateAllProfiles { profile in
            profile.settings.homeRows.removeAll {
                $0.addonManifestURL.map(removed.contains)
                    ?? false
            }
        }
        AddonResponseCache.shared.clear()
        flushPersistence(forceRotation: true)
    }

    func setAddonEnabled(manifestURL: String, enabled: Bool) {
        guard let index = addons.firstIndex(where: { $0.manifestURL == manifestURL }) else { return }
        addons[index].isEnabled = enabled
        if enabled { refreshCatalogRows() }
        flushPersistence(forceRotation: true)
    }

    /// Home rows for every enabled add-on catalog, in EVERY
    /// profile (item 18). Called on launch, add-on import/enable,
    /// and profile switch. Existing rows (order, hidden state) are
    /// preserved; only missing rows are appended. Catalogs that
    /// require an extra cannot load bare and are skipped.
    func refreshCatalogRows() {
        mutateAllProfiles { profile in
            // Mutable + de-duplicated: duplicate catalog entries
            // in one manifest used to append duplicate row IDs
            // (duplicate ForEach IDs = vanishing Home rows).
            var configured = Set<String>()
            let installedURLs = Set(
                addons.map { $0.manifestURL })
            profile.settings.homeRows =
                profile.settings.homeRows.filter { row in
                    // Dead rows for removed add-ons
                    // rendered as permanently empty Home
                    // sections; only built-in/collection rows
                    // and installed add-on rows survive.
                    if let url = row.addonManifestURL,
                       !installedURLs.contains(url) {
                        return false
                    }
                    return configured.insert(row.id).inserted
                }
            // Built-in Continue/My List rows must always have
            // a config: an old/imported save whose homeRows
            // predate them (or lost them to tolerant decoding)
            // left أكمل المشاهدة with data but no row anywhere
            // that reads configs. A hidden row keeps its
            // config, so re-adding only ABSENT rows never
            // un-hides a row the user hid.
            for builtIn in HomeRowConfig.builtIns().reversed()
            where builtIn.kind == .continueWatching
                || builtIn.kind == .library {
                if configured.insert(builtIn.id).inserted {
                    profile.settings.homeRows.insert(
                        builtIn, at: 0)
                }
            }
            for addon in enabledAddons {
                for catalog in addon.manifest.catalogs ?? [] {
                    let requiresExtra = catalog.extra?.contains {
                        $0.isRequired == true
                    } ?? false
                    if requiresExtra { continue }
                    let rowID = "catalog|\(addon.manifestURL)"
                        + "|\(catalog.type)|\(catalog.id)"
                    guard configured.insert(rowID).inserted else {
                        continue
                    }
                    profile.settings.homeRows.append(HomeRowConfig(
                        id: rowID,
                        kind: .catalog,
                        title: catalog.name ?? addon.manifest.name,
                        addonManifestURL: addon.manifestURL,
                        catalogType: catalog.type,
                        catalogID: catalog.id))
                }
            }
        }
    }

    /// Apply a mutation to all profiles and re-mirror the active
    /// profile's settings. No-op publish when nothing changed.
    private func mutateAllProfiles(
        _ mutate: (inout Profile) -> Void) {
        var updated = profiles
        for index in updated.indices { mutate(&updated[index]) }
        guard updated != profiles else { return }
        profiles = updated
        isSwitchingProfile = true
        settings = activeProfile.settings
        isSwitchingProfile = false
    }

    /// New add-ons get home rows for their catalogs (user can reorder/hide).
    private func ensureCatalogRows(for addon: InstalledAddon) {
        // Re-import with a changed manifest: drop this add-on's
        // rows for catalogs that no longer exist (they rendered as
        // permanently empty rows), then add any new ones.
        let liveRowIDs = Set((addon.manifest.catalogs ?? []).map {
            "catalog|\(addon.manifestURL)|\($0.type)|\($0.id)"
        })
        mutateAllProfiles { profile in
            profile.settings.homeRows.removeAll {
                $0.addonManifestURL == addon.manifestURL
                    && !liveRowIDs.contains($0.id)
            }
        }
        refreshCatalogRows()
    }

    // MARK: Data pruning & sanitizing

    /// Dedupe (type+metaID, first wins) and cap a media list.
    static func cappedItems(_ items: [MediaCollection.Item],
                            limit: Int)
        -> [MediaCollection.Item] {
        var seen = Set<String>()
        var result: [MediaCollection.Item] = []
        for var item in items {
            item.metaID = item.metaID.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !item.metaID.isEmpty,
                  seen.insert(item.type + "|" + item.metaID)
                      .inserted else { continue }
            item.name = String(item.name.prefix(300))
            if let overview = item.overview {
                item.overview = String(overview.prefix(2_000))
            }
            if let genres = item.genres {
                item.genres = Array(genres.prefix(12))
            }
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }

    /// Progress dicts keep only plausible entries:
    /// finished/zero fractions are dropped; the rest are
    /// capped newest-first. Unbounded progress was a main
    /// driver of persistence-budget blowouts.
    ///
    /// Round 8 (أكمل المشاهدة vanishing): entries with no
    /// timestamp (legacy saves, some Trakt pulls) and
    /// anything untouched for 180 days used to be DELETED
    /// here — and prunedProfile runs on load and on every
    /// persistence snapshot, so the deletion was permanent
    /// and the Continue row emptied itself. Age/missing
    /// timestamps now only affect cap ordering (oldest and
    /// unstamped fall off first when over the cap); they
    /// never erase a title the user is mid-way through.
    static func pruneProgress(of profile: inout Profile) {
        let now = Date().timeIntervalSince1970
        var kept: [(String, Double, Double)] = []
        for (videoID, fraction) in profile.progress {
            let at = profile.progressUpdatedAt[videoID] ?? 0
            guard fraction.isFinite, fraction > 0,
                  fraction < 0.95,
                  at <= now + 24 * 60 * 60 else { continue }
            kept.append((videoID, fraction, at))
        }
        kept.sort { $0.2 > $1.2 }
        let capped = kept.prefix(500)
        profile.progress = Dictionary(
            uniqueKeysWithValues: capped.map { ($0.0, $0.1) })
        profile.progressUpdatedAt = Dictionary(
            uniqueKeysWithValues: capped.map { ($0.0, $0.2) })
        // Seconds/durations follow the same cap and
        // plausibility rules; orphans (no surviving
        // fraction) and absurd values are dropped so
        // they can never pair with a future entry.
        let keptIDs = Set(capped.map { $0.0 })
        profile.progressSeconds = profile.progressSeconds
            .filter {
                keptIDs.contains($0.key)
                    && $0.value.isFinite
                    && $0.value > 0 && $0.value <= 86_400
            }
        profile.progressDurations = profile
            .progressDurations.filter {
                keptIDs.contains($0.key)
                    && $0.value.isFinite
                    && $0.value > 0 && $0.value <= 86_400
            }
    }

    /// Full per-profile prune/dedupe, applied on load and to
    /// the persistence snapshot. Caps are generous for real
    /// use and only bite on runaway/corrupt accumulation.
    static func prunedProfile(_ input: Profile) -> Profile {
        // Fast path: flushPersistence prunes a snapshot on
        // every coalesced progress write, so a profile already
        // within caps must not pay full dedupe/sort costs on
        // the main actor each time (load/merge paths dedupe).
        if input.library.count <= 1000,
           input.watchlist.count <= 1000,
           input.collections.count <= 50,
           input.watchedVideoIDs.count <= 20_000,
           input.continueItems.count <= 100,
           input.watchHistory.count <= 500,
           input.progress.count <= 500,
           input.personalRatings.count <= 5000,
           input.verdicts.count <= 5000,
           input.serverMemory.count <= 500,
           input.subtitleOffsetsMs.count <= 500,
           input.audioOffsetsMs.count <= 500,
           input.skipMarks.count <= 500 {
            var profile = input
            profile.settings = sanitizedSettings(input.settings)
            pruneProgress(of: &profile)
            let now = Date().timeIntervalSince1970
            // Same round-8 rule as pruneProgress: a continue
            // item is dropped only for implausible progress/
            // timestamps, never for being old or unstamped
            // (legacy updatedAt == 0) — that erased أكمل
            // المشاهدة on load. Order/cap handle staleness.
            profile.continueItems = profile.continueItems
                .filter {
                    $0.progress.isFinite
                        && $0.progress > 0 && $0.progress < 0.95
                        && $0.updatedAt.isFinite
                        && $0.updatedAt <= now + 86_400
                        && !$0.metaID.isEmpty
                }
            profile.personalRatings = profile.personalRatings
                .filter { (1...5).contains($0.value) }
            profile.watchHistory = profile.watchHistory.filter {
                $0.date.isFinite && $0.date > 0
                    && $0.date <= now + 86_400
                    && $0.seconds.isFinite
            }
            return profile
        }
        var profile = input
        profile.name = String(profile.name.prefix(40))
        profile.settings = sanitizedSettings(profile.settings)
        profile.library = cappedItems(profile.library,
                                      limit: 1000)
        profile.watchlist = cappedItems(profile.watchlist,
                                        limit: 1000)
        profile.watchlistSyncedIDs = Array(
            Set(profile.watchlistSyncedIDs).prefix(1000))
        profile.collections = Array(profile.collections
            .prefix(50)).map { collection in
                var collection = collection
                collection.name = String(
                    collection.name.prefix(80))
                collection.items = cappedItems(
                    collection.items, limit: 500)
                return collection
            }
        var seenWatched = Set<String>()
        profile.watchedVideoIDs = Array(profile.watchedVideoIDs
            .filter { seenWatched.insert($0).inserted }
            .suffix(20_000))
        pruneProgress(of: &profile)
        var seenContinue = Set<String>()
        profile.continueItems = Array(profile.continueItems
            .filter {
                $0.progress > 0 && $0.progress < 0.95
                    && seenContinue.insert($0.videoID).inserted
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(100))
        if profile.watchHistory.count > 500 {
            profile.watchHistory = Array(
                profile.watchHistory.suffix(500))
        }
        profile.personalRatings = Dictionary(
            uniqueKeysWithValues: profile.personalRatings
                .filter { (1...5).contains($0.value) }
                .prefix(5000).map { ($0.key, $0.value) })
        if profile.verdicts.count > 5000 {
            profile.verdicts = Dictionary(
                uniqueKeysWithValues: profile.verdicts
                    .prefix(5000).map { ($0.key, $0.value) })
        }
        if profile.serverMemory.count > 500 {
            let newest = profile.serverMemory
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(500)
            profile.serverMemory = Dictionary(
                uniqueKeysWithValues: newest.map {
                    ($0.key, $0.value)
                })
        }
        if profile.subtitleOffsetsMs.count > 500 {
            profile.subtitleOffsetsMs = Dictionary(
                uniqueKeysWithValues: profile.subtitleOffsetsMs
                    .prefix(500).map { ($0.key, $0.value) })
        }
        if profile.audioOffsetsMs.count > 500 {
            profile.audioOffsetsMs = Dictionary(
                uniqueKeysWithValues: profile.audioOffsetsMs
                    .prefix(500).map { ($0.key, $0.value) })
        }
        if profile.skipMarks.count > 500 {
            profile.skipMarks = Dictionary(
                uniqueKeysWithValues: profile.skipMarks
                    .prefix(500).map { ($0.key, $0.value) })
        }
        return profile
    }

    /// Clamp numeric settings into their valid ranges. Import
    /// (and a corrupt save) could otherwise persist values the
    /// UI never produces — 100000% text, negative buffers,
    /// hour 99 — and every consumer had to defend itself.
    static func sanitizedSettings(
        _ input: CustomizationSettings) -> CustomizationSettings {
        var settings = input
        settings.textSizePercent = min(
            max(settings.textSizePercent, 50), 200)
        settings.subtitleSizePercent = min(
            max(settings.subtitleSizePercent, 50), 250)
        settings.oledBlackIntensity = settings
            .oledBlackIntensity.isFinite
            ? min(max(settings.oledBlackIntensity, 0), 1) : 1
        settings.maxStreamSizeGB = settings.maxStreamSizeGB
            .isFinite
            ? min(max(settings.maxStreamSizeGB, 0), 500) : 0
        // Dead legacy fields, neutralized on every
        // sanitize (load/import/export): the global
        // subtitle offset must never resurrect into a
        // reader, and the legacy active provider
        // controls nothing. Fields stay in the model
        // only so old saves/exports still decode.
        settings.subtitleOffsetMs = 0
        settings.activeProvider = .stremio
        settings.audioOffsetMs = min(
            max(settings.audioOffsetMs, -60_000), 60_000)
        settings.defaultPlaybackSpeed = settings
            .defaultPlaybackSpeed.isFinite
            ? min(max(settings.defaultPlaybackSpeed, 0.25), 3)
            : 1
        settings.screensaverMinutes = min(
            max(settings.screensaverMinutes, 0), 240)
        settings.dayThemeStartHour = min(
            max(settings.dayThemeStartHour, 0), 23)
        settings.eveningThemeStartHour = min(
            max(settings.eveningThemeStartHour, 0), 23)
        settings.autoMinQualityRank = min(
            max(settings.autoMinQualityRank, 0), 4)
        settings.autoMaxQualityRank = min(
            max(settings.autoMaxQualityRank,
                settings.autoMinQualityRank), 4)
        settings.contentQualityRank = min(
            max(settings.contentQualityRank, 0), 4)
        settings.contentHDRFilter = String(
            settings.contentHDRFilter.prefix(40))
        // Hex colours: anything else is corrupt/imported junk
        // that renderers would have to defend against.
        func validHex(_ value: String?) -> String? {
            guard let value else { return nil }
            let hex = value.hasPrefix("#")
                ? String(value.dropFirst()) : value
            guard hex.count == 6,
                  hex.allSatisfy({ $0.isHexDigit })
            else { return nil }
            return "#" + hex.uppercased()
        }
        settings.accentHex = validHex(settings.accentHex)
        settings.backgroundHex = validHex(settings.backgroundHex)
        settings.subtitleColorHex =
            validHex(settings.subtitleColorHex) ?? "#FFFFFF"
        settings.preferredAudioLanguage = String(
            settings.preferredAudioLanguage.prefix(16))
        settings.preferredSubtitleLanguage = String(
            settings.preferredSubtitleLanguage.prefix(16))
        // Home rows: dedupe ids, cap, bound string fields.
        var seenRows = Set<String>()
        settings.homeRows = Array(settings.homeRows.compactMap {
            row -> HomeRowConfig? in
            guard seenRows.insert(row.id).inserted,
                  row.id.count <= 4_200 else { return nil }
            var row = row
            row.title = String(row.title.prefix(120))
            if let url = row.addonManifestURL,
               !SecretRedactor.isAcceptableWebURL(url) {
                return nil
            }
            return row
        }.prefix(200))
        return settings
    }

    // MARK: Settings import / export

    /// Strip credentials from a URL for export: add-on manifest
    /// URLs carry baked config in the query (API keys, debrid
    /// tokens), and homeRows embed those URLs verbatim — the
    /// old export leaked them into a shareable JSON file.
    /// Redact a manifest URL for export. Config keys live in
    /// the PATH as often as the query (…/<config>/manifest.json
    /// is the standard AIOStreams/Torrentio shape), so every
    /// path segment except a trailing manifest.json/configure
    /// is replaced. Scheme+host+shape survive, which is what
    /// import matching needs; the secret does not.
    private static func redactedURL(_ raw: String?) -> String? {
        guard let raw,
              var components = URLComponents(string: raw),
              let scheme = components.scheme,
              let host = components.host else {
            return nil
        }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        let segments = components.path.split(
            separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let redactedSegments = segments.map { segment -> String in
            if segment == "manifest.json"
                || segment == "configure" {
                return segment
            }
            // Short, plainly non-secret segments (a version or
            // a word) may stay; anything long or token-shaped
            // is treated as config.
            let tokenShaped = segment.count > 24
                || segment.contains(where: {
                    $0 == "=" || $0 == "%" || $0 == "+"
                })
            return tokenShaped ? "redacted" : segment
        }
        components.path = "/" + redactedSegments
            .joined(separator: "/")
        _ = scheme
        _ = host
        return components.string
    }

    /// Export active profile settings as pretty JSON. No
    /// secrets: Keychain values are never in settings, and
    /// home-row add-on URLs are redacted (query/fragment and
    /// embedded credentials removed) because manifest URLs
    /// carry baked API keys. Catalog rows therefore re-resolve
    /// against installed add-ons on import.
    func exportSettingsJSON() -> String {
        var exported = Self.sanitizedSettings(settings)
        exported.homeRows = exported.homeRows.map { row in
            var row = row
            row.addonManifestURL = Self.redactedURL(
                row.addonManifestURL)
            // Row ids embed the full manifest URL too —
            // always rebuild from the redacted form (path
            // config included), not only when ?/# appear.
            if let url = row.addonManifestURL {
                let parts = row.id.split(
                    separator: "|", omittingEmptySubsequences: false)
                if parts.count >= 4 {
                    row.id = ([String(parts[0]), url]
                        + parts.dropFirst(2).map(String.init))
                        .joined(separator: "|")
                }
            }
            return row
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(exported),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    enum SettingsImportError: LocalizedError {
        case empty
        case notSettings
        case tooLarge
        var errorDescription: String? {
            switch self {
            case .empty:
                return "الملف فارغ — ما تم استيراد شيء وإعداداتك مثل ما هي."
            case .notSettings:
                return "هذا الملف ما يحتوي إعدادات Wamda صالحة — ما تم تغيير شيء."
            case .tooLarge:
                return "ملف الاستيراد كبير بشكل غير معتاد — ما تم تغيير شيء."
            }
        }
    }

    /// Import settings JSON as a PARTIAL overlay on the
    /// current settings: only keys present in the payload
    /// change. The old code decoded the payload standalone, so
    /// importing a file with three keys reset every other
    /// setting to factory defaults. Empty/invalid/non-settings
    /// payloads are rejected WITHOUT touching current settings;
    /// wrong-typed values are skipped key-by-key instead of
    /// falling back to defaults; numeric values are clamped;
    /// catalog rows for add-ons that are not installed (or
    /// whose exported URL was redacted) are dropped and
    /// re-synthesized for installed add-ons.
    func importSettingsJSON(_ text: String) throws {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}", trimmed != "[]"
        else { throw SettingsImportError.empty }
        guard trimmed.utf8.count <= 1_000_000 else {
            throw SettingsImportError.tooLarge
        }
        guard var object = try? JSONSerialization.jsonObject(
                with: Data(trimmed.utf8)) as? [String: Any],
              !object.isEmpty else {
            throw SettingsImportError.notSettings
        }
        // Tolerate a wrapped export ({"settings": {...}}).
        if let wrapped = object["settings"] as? [String: Any],
           object.count <= 3 {
            object = wrapped
        }
        // Must look like Wamda settings, not any JSON object:
        // at least two recognised keys, or one plus homeRows.
        let knownKeys: Set<String> = [
            "language", "theme", "accentHex", "navigationStyle",
            "homeRows", "fontChoice", "textSizePercent",
            "settingsSchemaVersion", "posterShape",
            "playerPreference", "debridProvider",
            "traktSyncEnabled", "subtitleSizePercent",
            "preferredQuality", "bufferSize", "screensaverMinutes",
            // Optionals absent from the current encoding when nil.
            "backgroundHex"
        ]
        let recognised = knownKeys.intersection(object.keys)
        guard recognised.count >= 2
                || recognised.contains("homeRows") else {
            throw SettingsImportError.notSettings
        }
        // Overlay onto the CURRENT settings encoding, so absent
        // keys keep their current values. A value whose JSON
        // type disagrees with the current value's type is
        // skipped (the tolerant decoder would otherwise reset
        // that field to its factory default). Null is allowed
        // only where the current encoding has no key or an
        // explicit null (optionals).
        guard let currentData = try? JSONEncoder().encode(settings),
              var merged = (try? JSONSerialization.jsonObject(
                with: currentData)) as? [String: Any] else {
            throw SettingsImportError.notSettings
        }
        func jsonKind(_ value: Any) -> String {
            switch value {
            case is NSNull: return "null"
            case is NSNumber:
                // Bool bridges to NSNumber; distinguish via
                // the Objective-C type encoding.
                let number = value as! NSNumber
                return String(cString: number.objCType) == "c"
                    ? "bool" : "number"
            case is String: return "string"
            case is [Any]: return "array"
            case is [String: Any]: return "object"
            default: return "other"
            }
        }
        // Account-affecting keys never import: a settings
        // file must not silently enable Trakt sync, switch
        // the debrid provider, or change the active account
        // provider on this device. The dead legacy keys
        // (`activeProvider`, global `subtitleOffsetMs`)
        // likewise never import, so an old export cannot
        // resurrect them.
        let accountKeys: Set<String> = [
            "traktSyncEnabled", "traktScrobbleEnabled",
            "traktPullEnabled", "traktPushWatchedEnabled",
            "traktWatchlistEnabled", "tmdbSyncEnabled",
            "debridProvider", "debridAutoResolve",
            "activeProvider", "subtitleOffsetMs",
            "episodeNotificationsEnabled"
        ]
        // Enum-typed string fields: an unknown raw value
        // would decode through the tolerant decoder as the
        // factory default, silently resetting the field.
        // Skip values that are not real cases.
        let enumValues: [String: Set<String>] = [
            "language": Set(AppLanguage.allCases.map(\.rawValue)),
            "theme": Set(AppTheme.allCases.map(\.rawValue)),
            "navigationStyle": Set(
                NavigationStyle.allCases.map(\.rawValue)),
            "posterShape": Set(
                PosterShape.allCases.map(\.rawValue)),
            "posterSize": Set(
                PosterSize.allCases.map(\.rawValue)),
            "posterQuality": Set(
                PosterQuality.allCases.map(\.rawValue)),
            "fontChoice": Set(
                FontChoice.allCases.map(\.rawValue)),
            "subtitleFontChoice": Set(
                FontChoice.allCases.map(\.rawValue)),
            "detailLayout": Set(
                DetailLayout.allCases.map(\.rawValue)),
            "playerPreference": Set(
                PlayerPreference.allCases.map(\.rawValue)),
            "preferredQuality": Set(
                QualityPreference.allCases.map(\.rawValue)),
            "bufferSize": Set(
                BufferSizeChoice.allCases.map(\.rawValue)),
            "kidsMaxCertification": Set(
                KidsMaxCertification.allCases.map(\.rawValue)),
            "streamSortOrder": Set(
                StreamSortOrder.allCases.map(\.rawValue)),
            "clockPosition": Set(
                ClockPosition.allCases.map(\.rawValue))
        ]
        var appliedKeys = 0
        for (key, value) in object {
            guard !accountKeys.contains(key) else { continue }
            guard merged[key] != nil
                    || knownKeys.contains(key) else { continue }
            if let allowed = enumValues[key],
               let text = value as? String,
               !allowed.contains(text) {
                continue
            }
            if let number = value as? NSNumber,
               jsonKind(value) == "number" {
                // Overflow/absurd magnitudes reset Int fields
                // through the tolerant decoder; skip them.
                let magnitude = number.doubleValue
                guard magnitude.isFinite,
                      abs(magnitude) <= 10_000_000 else {
                    continue
                }
            }
            if let text = value as? String, text.count > 4_096 {
                continue
            }
            if let current = merged[key] {
                let currentKind = jsonKind(current)
                let newKind = jsonKind(value)
                if newKind == "null" {
                    // Clearing an optional is legitimate only
                    // for hex colour fields; elsewhere keep
                    // the current value.
                    guard key == "accentHex"
                            || key == "backgroundHex" else {
                        continue
                    }
                } else if currentKind != newKind {
                    continue
                }
            }
            merged[key] = value
            appliedKeys += 1
        }
        guard appliedKeys > 0,
              let mergedData = try? JSONSerialization.data(
                withJSONObject: merged) else {
            throw SettingsImportError.notSettings
        }
        var decoded = try JSONDecoder().decode(
            CustomizationSettings.self, from: mergedData)
        decoded = Self.sanitizedSettings(decoded)
        // Catalog rows: keep only rows matching an installed
        // add-on (exact URL, or the redacted form of one);
        // refreshCatalogRows re-adds missing installed rows.
        let installedURLs = Set(addons.map { $0.manifestURL })
        let redactedInstalled = Set(addons.compactMap {
            Self.redactedURL($0.manifestURL)
        })
        decoded.homeRows = decoded.homeRows.filter { row in
            guard let url = row.addonManifestURL else {
                return true
            }
            return installedURLs.contains(url)
                || redactedInstalled.contains(url)
        }
        // Rewrite redacted row URLs/ids back to the installed
        // add-on's real manifest URL so the row can load.
        decoded.homeRows = decoded.homeRows.map { row in
            var row = row
            guard let url = row.addonManifestURL,
                  !installedURLs.contains(url),
                  let match = addons.first(where: {
                      Self.redactedURL($0.manifestURL) == url
                  }) else { return row }
            row.addonManifestURL = match.manifestURL
            if let catalogType = row.catalogType,
               let catalogID = row.catalogID {
                row.id = "catalog|\(match.manifestURL)"
                    + "|\(catalogType)|\(catalogID)"
            }
            return row
        }
        // Backup the current settings before overwriting:
        // an import the user regrets (or a file that was not
        // what they thought) must be recoverable. Written to
        // the settings-backup file and verified; if no store
        // accepts it, the import does not proceed.
        let backupJSON = exportSettingsJSON()
        var backupVerified = false
        for url in Self.fileURLs("wamda-settings-backup.json") {
            do {
                try backupJSON.write(to: url, atomically: true,
                                     encoding: .utf8)
                if (try? String(contentsOf: url,
                                encoding: .utf8)) == backupJSON {
                    backupVerified = true
                }
            } catch {
                continue
            }
        }
        guard backupVerified else {
            throw SettingsImportError.notSettings
        }
        settings = decoded
        cinemaModeActive = settings.cinemaModeEnabled
        refreshCatalogRows()
        flushPersistence(forceRotation: true)
        publishTopShelf(force: true)
    }

    /// Export file locations, in preference order. tvOS has no
    /// user-visible Documents and it may not even be writable
    /// (the old Documents-only export silently failed there);
    /// Caches + the App Group container are the writable
    /// stores, with Documents kept as a best-effort mirror for
    /// builds where it exists.
    private static func settingsFileURLs() -> [URL] {
        var urls = fileURLs("wamda-settings.json")
        if let documents = legacyDocumentsURL(
            "wamda-settings.json") {
            urls.append(documents)
        }
        return urls
    }

    @discardableResult
    func exportSettingsToFile() -> URL? {
        let json = exportSettingsJSON()
        guard json.count > 2 else { return nil }
        var written: URL? = nil
        for url in Self.settingsFileURLs() {
            do {
                try json.write(to: url, atomically: true,
                               encoding: .utf8)
                // Verify the bytes landed before claiming
                // success.
                let readBack = try String(
                    contentsOf: url, encoding: .utf8)
                if readBack == json, written == nil {
                    written = url
                }
            } catch {
                continue
            }
        }
        return written
    }

    func importSettingsFromFile() throws {
        // Candidates newest-first; a corrupt newest copy
        // falls through to an older valid one instead of
        // failing the whole import. importSettingsJSON
        // throws before touching settings, so retrying with
        // the next candidate is safe.
        var candidates: [(modified: Date, text: String)] = []
        for url in Self.settingsFileURLs() {
            guard let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate]
                    as? Date,
                  let size = (attributes[.size] as? NSNumber)?
                    .intValue,
                  size > 2, size <= 1_000_000,
                  let text = try? String(
                    contentsOf: url, encoding: .utf8)
            else { continue }
            candidates.append((modified, text))
        }
        guard !candidates.isEmpty else {
            throw CocoaError(.fileNoSuchFile)
        }
        var lastError: Error = SettingsImportError.notSettings
        for candidate in candidates.sorted(
            by: { $0.modified > $1.modified }) {
            do {
                try importSettingsJSON(candidate.text)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: Persistence

    private var lastTopShelfPublish: Date = .distantPast

    /// Coalesced persistence (items 16/17): progress ticks mutate
    /// profiles many times a minute; encoding the whole profile
    /// graph + writing backups on every tick janked the main
    /// thread. Writes coalesce over 0.4 s; `flushPersistence()`
    /// forces an immediate write (app backgrounding, structural
    /// changes). No-op until init armed persistence.
    /// Pre-encoded payload+envelope from the off-main path.
    struct PreEncodedPayload {
        var payload: Data
        var envelope: Data
    }

    private func persist() {
        guard isPersistenceArmed else { return }
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            // Land any coalesced progress tick BEFORE the
            // snapshot, so the pre-encoded payload includes
            // it. If that changed profiles, didSet already
            // scheduled a fresh persist and cancelled this
            // task; the guard after encoding then aborts
            // and the fresh task re-snapshots.
            self.applyPendingProgress()
            // Encode + compress OFF the main actor: progress
            // ticks coalesce here, and encoding the whole
            // profile graph on main janked playback UI.
            // Explicit flushPersistence() stays synchronous
            // for structural changes/backgrounding.
            let snapshotProfiles = self.profiles
            let snapshotAddons = self.addons
            let pruned = snapshotProfiles.map {
                Self.prunedProfile($0)
            }
            let addonsSnapshot = Array(
                snapshotAddons.prefix(100))
            // Unchanged add-ons are not re-encoded; the
            // flush skips saving them too.
            let encodeAddons =
                self.lastFlushedAddons != addonsSnapshot
            let encoded = await Task.detached(
                priority: .utility) {
                () -> (PreEncodedPayload?,
                       PreEncodedPayload?) in
                func encode<T: Encodable>(
                    _ value: T) -> PreEncodedPayload? {
                    guard let payload = try? JSONEncoder()
                            .encode(value),
                          let envelope = Self.encodeEnvelope(
                            payload: payload)
                    else { return nil }
                    return PreEncodedPayload(
                        payload: payload, envelope: envelope)
                }
                return (encode(pruned),
                        encodeAddons
                            ? encode(addonsSnapshot) : nil)
            }.value
            guard !Task.isCancelled else { return }
            if self.profiles == snapshotProfiles,
               self.addons == snapshotAddons {
                self.flushPersistence(
                    preEncodedProfiles: encoded.0,
                    preEncodedAddons: encoded.1)
            } else {
                // Changed while encoding: reschedule rather
                // than writing a stale snapshot over newer data.
                self.persist()
            }
        }
    }

    /// Write profiles/addons/active profile now, to defaults
    /// (compressed, aggregate-budgeted) AND the file copies,
    /// with the previous generation rotated into the backup
    /// slots. Returns false (and sets `persistenceError`) when
    /// a payload could not be verified in ANY store — the old
    /// code marked payloads written unconditionally, so a
    /// failed write was never retried and the loss only showed
    /// after the next launch. Safe to call any time.
    @discardableResult
    func flushPersistence(
        forceRotation: Bool = false,
        preEncodedProfiles: PreEncodedPayload? = nil,
        preEncodedAddons: PreEncodedPayload? = nil) -> Bool {
        guard isPersistenceArmed else { return false }
        // Coalesced progress lands before any flush, so
        // backgrounding/structural saves never lose the
        // latest tick. (Its profiles write schedules a
        // persist, cancelled just below; this flush then
        // writes the up-to-date profiles itself.)
        let hadPendingProgress = pendingProgress != nil
        applyPendingProgress()
        persistTask?.cancel()
        persistTask = nil
        // A tick that landed during off-main encoding is
        // in memory now but not in the pre-encoded
        // payload: encode current profiles instead of
        // writing the stale snapshot.
        let effectivePreEncodedProfiles =
            hadPendingProgress ? nil : preEncodedProfiles
        // Evict oversized pure caches first: they share the
        // tvOS defaults budget with the data that matters.
        for cacheKey in ["wamda.ratingsCache",
                         "wamda.arabicSubtitleCache"] {
            if let data = defaults.data(forKey: cacheKey),
               data.count > 60_000 {
                defaults.removeObject(forKey: cacheKey)
            }
        }
        // Persist a pruned snapshot: runaway history/collections
        // are trimmed in the stored copy even before the next
        // in-memory prune.
        let profilesOK = save(
            profiles.map { Self.prunedProfile($0) },
            key: Keys.profiles,
            backupKey: Keys.profilesBackup,
            fileName: Keys.profilesFile,
            backupFileName: Keys.profilesBackupFile,
            forceRotation: forceRotation,
            allowOverwriteBlocked: profilesAreMeaningful,
            defaultsBudget: 260_000,
            preEncoded: effectivePreEncodedProfiles)
        if let previous = defaults.string(
            forKey: Keys.activeProfileID),
           previous != activeProfileID {
            defaults.set(previous,
                         forKey: Keys.activeProfileIDBackup)
        }
        let activeChanged = defaults.string(
            forKey: Keys.activeProfileID) != activeProfileID
        defaults.set(activeProfileID, forKey: Keys.activeProfileID)
        // Skip the add-on graph entirely when unchanged
        // since the last verified flush and this is not a
        // structural (forceRotation) save: progress and
        // settings flushes were re-encoding, re-writing
        // and re-verifying every manifest each time.
        let addonsSnapshot = Array(addons.prefix(100))
        let addonsUnchanged = !forceRotation
            && lastFlushedAddons == addonsSnapshot
        let addonsOK: Bool
        if addonsUnchanged {
            addonsOK = true
        } else {
            addonsOK = save(
                addonsSnapshot, key: Keys.addons,
                backupKey: Keys.addonsBackup,
                fileName: Keys.addonsFile,
                backupFileName: Keys.addonsBackupFile,
                forceRotation: forceRotation,
                allowOverwriteBlocked: !addons.isEmpty,
                defaultsBudget: 140_000,
                preEncoded: preEncodedAddons)
            if addonsOK {
                lastFlushedAddons = addonsSnapshot
            }
        }
        // The refs list alone can rebuild the add-ons, and
        // manifest URLs carry config keys — so refs live in
        // the Keychain when they fit, and the plaintext
        // defaults copy is removed only after the Keychain
        // write verifies. Oversized refs (many long config
        // URLs) fall back to defaults rather than failing.
        var refsOK = true
        var refsChanged = false
        // Content signature (bare refs) decides "changed";
        // the stored payload is a timestamped envelope in
        // ONE authoritative store. Writing defaults must
        // also drop the Keychain copy (and vice versa):
        // merging two stores on load resurrected deleted
        // add-ons from whichever copy was stale.
        let refsContent = addons.prefix(100).map {
            AddonRef(manifestURL: $0.manifestURL,
                     isEnabled: $0.isEnabled,
                     origin: $0.origin)
        }
        if let signature = try? JSONEncoder()
            .encode(refsContent),
           let refsData = try? JSONEncoder().encode(
            AddonRefsEnvelope(
                savedAt: Date().timeIntervalSince1970,
                refs: refsContent)),
           let refsText = String(data: refsData,
                                 encoding: .utf8) {
            if signature == lastFlushedRefsData,
               !forceRotation {
                // Refs already verified in the Keychain /
                // defaults by an earlier flush; rewriting
                // them (Keychain included) on every
                // progress flush was pure hot-path cost.
                refsOK = true
            } else if refsData.count <= 48_000,
               KeychainStore.save(refsText,
                                  for: Self.addonRefsKeychainKey) {
                defaults.removeObject(forKey: Keys.addonRefs)
                refsOK = true
                refsChanged = true
                lastFlushedRefsData = signature
            } else {
                defaults.set(refsData, forKey: Keys.addonRefs)
                refsOK = defaults.data(forKey: Keys.addonRefs)
                    == refsData
                if refsOK {
                    // Defaults is authoritative now; the
                    // stale Keychain copy must not merge
                    // back. (Load also prefers the newest
                    // envelope if this delete fails.)
                    _ = KeychainStore.delete(
                        Self.addonRefsKeychainKey)
                    refsChanged = true
                    lastFlushedRefsData = signature
                }
            }
        } else {
            refsOK = false
        }
        defaults.set(Self.persistenceSchemaVersion,
                     forKey: Keys.schemaVersion)
        // synchronize() only on structural saves / identity
        // changes, not every coalesced progress flush: it
        // forces a defaults-domain write on the main
        // thread, and ordinary set() is already persisted
        // by the system (backgrounding flushes through
        // here with whatever changed).
        if forceRotation || activeChanged || refsChanged {
            _ = defaults.synchronize()
        }
        let activeOK = defaults.string(
            forKey: Keys.activeProfileID) == activeProfileID
        let ok = profilesOK && addonsOK && refsOK && activeOK
        persistenceError = ok ? nil
            : "تعذر حفظ بعض البيانات على الجهاز — بنعيد المحاولة مع التغيير الجاي."
        publishTopShelf()
        return ok
    }

    /// True once profiles carry anything beyond a fresh
    /// default — the point where overwriting a write-blocked
    /// (undecodable) stored blob becomes safe.
    private var profilesAreMeaningful: Bool {
        if profiles.count != 1 { return true }
        guard let only = profiles.first else { return false }
        // Ignore homeRows: refreshCatalogRows() adds catalog
        // rows automatically at launch, which must not count
        // as a user change that unblocks overwriting.
        var settings = only.settings
        settings.homeRows = []
        var defaultsSettings = CustomizationSettings()
        defaultsSettings.homeRows = []
        return only.name != "راكان"
            || settings != defaultsSettings
            || !only.library.isEmpty
            || !only.watchlist.isEmpty
            || !only.continueItems.isEmpty
            || !only.collections.isEmpty
            || !only.watchedVideoIDs.isEmpty
            || !only.personalRatings.isEmpty
            || !only.verdicts.isEmpty
            || !only.progress.isEmpty
            || !only.watchHistory.isEmpty
            || only.isKidsProfile
    }

    private var topShelfPublishTask: Task<Void, Never>?

    /// Publish continue-watching to the App Group for the Top
    /// Shelf extension. Throttled to one publish per 10 s with
    /// a TRAILING edge: the old leading-edge-only throttle
    /// dropped the final state (finished last item, profile
    /// switch) and the shelf stayed stale indefinitely.
    /// Forced publishes (switch/delete/import/launch) are
    /// immediate. Items are de-duplicated per title — several
    /// episodes of one show collapse to the newest.
    /// True when the title is currently shown in Continue Watching.
    func isInContinueWatching(type: String, metaID: String) -> Bool {
        let profile = activeProfile
        // Build 56: synthesized next-episode entries
        // have no continueItem/progress of their own —
        // watched/session evidence counts too, so the
        // long-press «إزالة من أكمل المشاهدة» appears
        // on every card the row actually shows.
        let started = profile.continueItems.contains {
            $0.metaID == metaID && $0.type.lowercased() == type.lowercased()
                && $0.progress > 0 && $0.progress < 0.95
        } || ((profile.progress[metaID] ?? 0) > 0
            && profile.library.contains { $0.metaID == metaID })
            || profile.watchHistory.contains {
                $0.metaID == metaID }
            || profile.watchedVideoIDs.contains {
                $0 == metaID
                    || $0.hasPrefix(metaID + ":") }
        return started
            && !profile.isHiddenFromContinue(type: type, metaID: metaID)
    }

    /// Hides a title from Continue Watching without touching Trakt.
    func hideFromContinueWatching(type: String, metaID: String) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            profile.hiddenContinue[type.lowercased() + "|" + metaID]
                = Date().timeIntervalSince1970
        }
        publishTopShelf(force: true)
    }

    func hideFromContinueWatching(aliases: [String]) {
        guard !isGuestMode, !aliases.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        updateActiveProfile { profile in
            for key in aliases {
                profile.hiddenContinue[key] = now
            }
        }
        publishTopShelf(force: true)
    }

    func publishTopShelf(force: Bool = false) {
        let elapsed = Date().timeIntervalSince(
            lastTopShelfPublish)
        if !force, elapsed <= 10 {
            guard topShelfPublishTask == nil else { return }
            let delay = max(10 - elapsed, 0.1)
            topShelfPublishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.topShelfPublishTask = nil
                self?.publishTopShelf(force: true)
            }
            return
        }
        topShelfPublishTask?.cancel()
        topShelfPublishTask = nil
        lastTopShelfPublish = Date()
        // Kids isolation: the Top Shelf is visible outside
        // the app without any PIN, so a kids profile
        // publishes an empty shelf (clearing any adult
        // profile's items left from before the switch).
        if activeProfile.isKidsProfile {
            TopShelfShared.publish(items: [])
            return
        }
        var seenTitles = Set<String>()
        let items = activeProfile.continueItems
            .filter { $0.progress > 0 && $0.progress < 0.95 }
            .filter {
                !activeProfile.isHiddenFromContinue(
                    type: $0.type, metaID: $0.metaID)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter {
                seenTitles.insert(
                    $0.type + "|" + $0.metaID).inserted
            }
            .prefix(12)
            .map { item in
                TopShelfShared.Item(
                    metaID: item.metaID, type: item.type,
                    name: item.name,
                    poster: ArtworkURL.upgraded(
                        item.poster,
                        quality: settings.posterQuality,
                        kind: .backdrop),
                    progress: item.progress,
                    updatedAt: item.updatedAt)
            }
        TopShelfShared.publish(items: Array(items))
    }

    // MARK: Envelope (compressed, timestamped)

    /// On-disk/defaults wrapper. Legacy saves are bare JSON
    /// arrays (savedAt 0); v3 wraps the JSON payload,
    /// zlib-compressed when that is smaller, with the write
    /// time so the newest copy wins across stores.
    private struct PersistEnvelope: Codable {
        var v: Int
        var savedAt: Double
        var rawCount: Int
        var compressed: Bool
        var payload: String  // base64
    }

    nonisolated private static func encodeEnvelope(
        payload: Data, minSavedAt: Double = 0) -> Data? {
        let squeezed = compress(payload)
        let useCompressed = squeezed != nil
            && squeezed!.count < payload.count
        let body = useCompressed ? squeezed! : payload
        // Monotonic savedAt: if the clock moved backwards,
        // a fresh save must still outrank the previous
        // generation in newest-copy selection.
        let savedAt = max(Date().timeIntervalSince1970,
                          minSavedAt)
        let envelope = PersistEnvelope(
            v: 3, savedAt: savedAt,
            rawCount: payload.count, compressed: useCompressed,
            payload: body.base64EncodedString())
        return try? JSONEncoder().encode(envelope)
    }

    /// (savedAt, payload) for envelope or legacy bare JSON.
    nonisolated private static func decodeEnvelope(
        _ data: Data) -> (savedAt: Double, payload: Data)? {
        guard data.count <= 20_000_000 else { return nil }
        if let envelope = try? JSONDecoder().decode(
            PersistEnvelope.self, from: data),
           envelope.v >= 3,
           envelope.rawCount > 0,
           envelope.rawCount < 16_000_000,
           envelope.payload.count <= 22_000_000,
           let body = Data(base64Encoded: envelope.payload) {
            // Clamp savedAt: a far-future stamp (clock skew /
            // corrupt copy) would win newest-copy selection
            // forever over every later real save.
            let ceiling = Date().timeIntervalSince1970 + 60
            let savedAt = envelope.savedAt.isFinite
                ? min(max(envelope.savedAt, 0), ceiling) : 0
            if envelope.compressed {
                guard let raw = decompress(
                    body, rawCount: envelope.rawCount) else {
                    return nil
                }
                return (savedAt, raw)
            }
            guard body.count == envelope.rawCount else {
                return nil
            }
            return (savedAt, body)
        }
        // Legacy bare payload (pre-v3): oldest possible.
        return (0, data)
    }

    nonisolated private static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var destination = Data(count: data.count + 64)
        let written = destination.withUnsafeMutableBytes {
            (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes {
                (src: UnsafeRawBufferPointer) -> Int in
                guard let dstBase = dst.baseAddress?
                        .assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?
                        .assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_encode_buffer(
                    dstBase, dst.count, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        destination.count = written
        return destination
    }

    nonisolated private static func decompress(
        _ data: Data, rawCount: Int) -> Data? {
        guard rawCount > 0, rawCount < 16_000_000 else {
            return nil
        }
        var destination = Data(count: rawCount)
        let written = destination.withUnsafeMutableBytes {
            (dst: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes {
                (src: UnsafeRawBufferPointer) -> Int in
                guard let dstBase = dst.baseAddress?
                        .assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?
                        .assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, rawCount, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == rawCount else { return nil }
        return destination
    }

    // MARK: Save with generation backup

    /// Total bytes our keys may occupy in the tvOS defaults
    /// domain (~512 KB recommended for the WHOLE domain). The
    /// old per-blob 340 KB budget let profiles + backup +
    /// addons + backup reach ~1.4 MB, so the domain was purged
    /// and everything reset — backups are now written only
    /// when the aggregate still fits.
    private static let defaultsAggregateBudget = 470_000

    private func defaultsBytesUsed(excluding excluded: String)
        -> Int {
        let keys = [Keys.profiles, Keys.profilesBackup,
                    Keys.addons, Keys.addonsBackup,
                    Keys.addonRefs,
                    "wamda.ratingsCache",
                    "wamda.arabicSubtitleCache"]
        return keys.filter { $0 != excluded }.reduce(0) {
            $0 + (defaults.data(forKey: $1)?.count ?? 0)
        }
    }

    /// Save one payload; true only when at least one store
    /// (defaults read-back or a file read-back) verified the
    /// exact envelope bytes. Failures leave the payload
    /// unmarked so the next flush retries, and leave a
    /// write-blocked key blocked.
    @discardableResult
    private func save<T: Encodable>(
        _ value: T, key: String, backupKey: String,
        fileName: String, backupFileName: String,
        forceRotation: Bool, allowOverwriteBlocked: Bool,
        defaultsBudget: Int,
        preEncoded: PreEncodedPayload? = nil) -> Bool {
        let wasBlocked = blockedPersistenceKeys.contains(key)
        if wasBlocked, !allowOverwriteBlocked {
            // Stored bytes exist but decoded nowhere and the
            // in-memory value is still a fresh default: refuse
            // to overwrite recoverable data. Not a failure.
            return true
        }
        let payload: Data
        var envelope: Data
        if let preEncoded {
            payload = preEncoded.payload
            envelope = preEncoded.envelope
        } else {
            guard let encoded = try? JSONEncoder().encode(value),
                  let wrapped = Self.encodeEnvelope(
                    payload: encoded)
            else { return false }
            payload = encoded
            envelope = wrapped
        }
        // Monotonic savedAt against the stored generations.
        let existingSavedAt = [key, backupKey].compactMap {
            defaults.data(forKey: $0)
                .flatMap { Self.decodeEnvelope($0)?.savedAt }
        }.max() ?? 0
        if let current = Self.decodeEnvelope(envelope),
           current.savedAt <= existingSavedAt,
           let rewrapped = Self.encodeEnvelope(
               payload: payload,
               minSavedAt: existingSavedAt + 0.001) {
            envelope = rewrapped
        }
        // Identical payload: skip only when a store STILL
        // holds a decodable copy of it. The old shortcut
        // trusted lastWrittenPayloads alone, so an externally
        // purged store was never rewritten.
        if lastWrittenPayloads[key] == payload {
            var stillStored = false
            for candidateKey in [key, backupKey] {
                if let data = defaults.data(forKey: candidateKey),
                   Self.decodeEnvelope(data)?.payload == payload {
                    stillStored = true
                }
            }
            if !stillStored {
                for url in Self.fileURLs(fileName) {
                    if let data = try? Data(contentsOf: url),
                       data.count <= 20_000_000,
                       Self.decodeEnvelope(data)?.payload
                           == payload {
                        stillStored = true
                    }
                }
            }
            if stillStored {
                if wasBlocked {
                    blockedPersistenceKeys.remove(key)
                }
                return true
            }
        }

        // Rotate the previous generation into the backup slots
        // BEFORE overwriting — at most every 2 minutes during
        // progress churn, always on structural flushes. Only a
        // decodable previous envelope is worth keeping.
        // Verify-before-delete: a backup slot is never removed
        // or overwritten until its replacement is verified,
        // and a file whose backup rotation failed is not
        // overwritten at all (its previous generation stays).
        let rotating = forceRotation
            || Date().timeIntervalSince(
                lastRotationAt[key] ?? .distantPast) > 120
        var unrotatedFiles: Set<String> = []
        if rotating {
            if let previous = defaults.data(forKey: key),
               previous != envelope,
               Self.decodeEnvelope(previous) != nil {
                let projected = defaultsBytesUsed(
                    excluding: backupKey) + previous.count
                    + min(envelope.count, defaultsBudget)
                if projected <= Self.defaultsAggregateBudget {
                    defaults.set(previous, forKey: backupKey)
                    if defaults.data(forKey: backupKey)
                        != previous {
                        // Restore is impossible (the old backup
                        // is already replaced in defaults), but
                        // do not compound it by deleting: leave
                        // whatever landed; load falls through
                        // generations by timestamp.
                    }
                }
                // Over budget: keep the existing backup until
                // the new primary verifies (trimmed below).
                lastRotationAt[key] = Date()
            }
            for url in Self.fileURLs(fileName) {
                let backupURL = url.deletingLastPathComponent()
                    .appendingPathComponent(backupFileName)
                guard let previous = try? Data(contentsOf: url),
                      previous.count <= 20_000_000,
                      previous != envelope,
                      Self.decodeEnvelope(previous) != nil
                else { continue }
                do {
                    try previous.write(to: backupURL,
                                       options: [.atomic])
                    if (try? Data(contentsOf: backupURL))
                        != previous {
                        unrotatedFiles.insert(url.path)
                    }
                } catch {
                    unrotatedFiles.insert(url.path)
                }
            }
        }

        // Files first: defaults primary is removed (oversized
        // case) only after a file copy verifies, so the sole
        // durable copy is never deleted before its replacement
        // exists. File copies are purgeable on tvOS and are
        // never the only copy when defaults can hold the blob.
        var verified = false
        for url in Self.fileURLs(fileName)
        where !unrotatedFiles.contains(url.path) {
            do {
                try envelope.write(to: url, options: [.atomic])
                if (try? Data(contentsOf: url)) == envelope {
                    verified = true
                }
            } catch {
                continue
            }
        }
        if envelope.count <= defaultsBudget,
           defaultsBytesUsed(excluding: key) + envelope.count
               <= Self.defaultsAggregateBudget {
            defaults.set(envelope, forKey: key)
            if defaults.data(forKey: key) == envelope {
                verified = true
            } else if verified {
                // File copy verified; a defaults copy that
                // does not read back is worse than none (it
                // could shadow by timestamp), so remove it.
                defaults.removeObject(forKey: key)
            }
            // If nothing verified, keep whatever defaults
            // holds: it may be the previous generation.
        } else if verified {
            // Oversized for defaults but verified in a file:
            // now it is safe to drop the defaults blob so the
            // domain stays inside the tvOS budget.
            defaults.removeObject(forKey: key)
        }
        if verified {
            // Trim an over-budget defaults backup only now
            // that the new primary is verified somewhere.
            if defaultsBytesUsed(excluding: backupKey)
                + (defaults.data(forKey: backupKey)?.count ?? 0)
                > Self.defaultsAggregateBudget {
                defaults.removeObject(forKey: backupKey)
            }
            lastWrittenPayloads[key] = payload
            if wasBlocked {
                blockedPersistenceKeys.remove(key)
            }
        }
        return verified
    }

    /// Writable file locations for the second copy: Caches
    /// (always) + the App Group container (when the
    /// entitlement survived re-signing). Both are purgeable
    /// on tvOS; neither is ever the only copy.
    private static func fileURLs(_ name: String) -> [URL] {
        var urls: [URL] = []
        if let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first {
            urls.append(caches.appendingPathComponent(name))
        }
        if let group = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier:
                            Keys.appGroupID) {
            urls.append(group.appendingPathComponent(name))
        }
        return urls
    }

    private static func legacyDocumentsURL(
        _ name: String) -> URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first?.appendingPathComponent(name)
    }

    private static func loadAddonRefs() -> [AddonRef] {
        // Envelope copies (build 62+): the NEWEST one is
        // authoritative and the other store is ignored —
        // merging resurrected sync-deleted add-ons from
        // the stale copy. Legacy bare arrays (pre-62,
        // when sync never deleted) still merge once so
        // no add-on is lost in migration; the first
        // envelope flush then removes the other copy.
        // Each source decodes per-entry: one malformed
        // ref must not lose the rest.
        func decodeRefs(_ data: Data?)
            -> (savedAt: Double?, refs: [AddonRef]) {
            guard let data, data.count <= 512_000 else {
                return (nil, [])
            }
            if let envelope = try? JSONDecoder().decode(
                AddonRefsEnvelope.self, from: data) {
                return (envelope.savedAt, envelope.refs)
            }
            if let refs = try? JSONDecoder().decode(
                [AddonRef].self, from: data) {
                return (nil, refs)
            }
            guard let array = try? JSONSerialization.jsonObject(
                    with: data) as? [Any] else {
                return (nil, [])
            }
            var result: [AddonRef] = []
            for entry in array.prefix(200) {
                guard let object = entry as? [String: Any],
                      let url = object["manifestURL"] as? String
                else { continue }
                result.append(AddonRef(
                    manifestURL: url,
                    isEnabled: object["isEnabled"] as? Bool
                        ?? true,
                    origin: (object["origin"] as? String)
                        .flatMap(AddonOrigin.init(rawValue:))))
            }
            return (nil, result)
        }
        let keychain = decodeRefs(KeychainStore.load(
            addonRefsKeychainKey).map { Data($0.utf8) })
        let defaultsCopy = decodeRefs(
            UserDefaults.standard.data(
                forKey: Keys.addonRefs))
        let chosen: [AddonRef]
        switch (keychain.savedAt, defaultsCopy.savedAt) {
        case let (.some(k), .some(d)):
            chosen = k >= d ? keychain.refs
                : defaultsCopy.refs
        case (.some, .none):
            chosen = keychain.refs
        case (.none, .some):
            chosen = defaultsCopy.refs
        case (.none, .none):
            chosen = keychain.refs + defaultsCopy.refs
        }
        var seen = Set<String>()
        return Array(chosen.filter {
            SecretRedactor.isAcceptableWebURL($0.manifestURL)
                && seen.insert($0.manifestURL).inserted
        }.prefix(100))
    }

    /// Load the newest decodable copy from any store.
    /// `blocked` is true when bytes existed but none decoded:
    /// they are quarantined to Caches and the caller
    /// write-blocks the key (see blockedPersistenceKeys).
    private static func loadPersisted<T: Decodable>(
        _ type: T.Type, key: String, backupKey: String,
        fileName: String, backupFileName: String,
        legacyFileName: String
    ) -> (value: T?, blocked: Bool) {
        var candidates: [(savedAt: Double, payload: Data)] = []
        var sawBytes = false
        var rawCandidates: [Data] = []
        func consider(_ data: Data?) {
            guard let data, !data.isEmpty,
                  data.count <= 20_000_000 else {
                if let data, !data.isEmpty { sawBytes = true }
                return
            }
            sawBytes = true
            rawCandidates.append(data)
            if let decoded = decodeEnvelope(data) {
                candidates.append(decoded)
            }
        }
        func considerFile(_ url: URL) {
            // Size-check before reading a file into memory.
            let size = (try? FileManager.default
                .attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            guard let size else { return }
            if size.intValue > 20_000_000 {
                sawBytes = true
                return
            }
            consider(try? Data(contentsOf: url))
        }
        let defaults = UserDefaults.standard
        consider(defaults.data(forKey: key))
        consider(defaults.data(forKey: backupKey))
        for url in fileURLs(fileName) { considerFile(url) }
        for url in fileURLs(backupFileName) { considerFile(url) }
        if let legacy = legacyDocumentsURL(legacyFileName) {
            considerFile(legacy)
        }
        // Newest first; a corrupt newest falls through to the
        // previous generation instead of resetting.
        for candidate in candidates.sorted(
            by: { $0.savedAt > $1.savedAt }) {
            if let decoded = decodeLossy(
                type, from: candidate.payload),
               !isSuspiciouslyEmpty(
                decoded, storedData: candidate.payload) {
                return (decoded, false)
            }
        }
        if sawBytes {
            // Quarantine the newest raw bytes for recovery;
            // never silently replaced by defaults. (The old
            // code quarantined whichever candidate came first
            // in store order, not the newest generation.)
            let newest = rawCandidates.max {
                (decodeEnvelope($0)?.savedAt ?? 0)
                    < (decodeEnvelope($1)?.savedAt ?? 0)
            }
            if let newest,
               let url = fileURLs(
                "wamda-quarantine-\(key).json").first {
                try? newest.write(to: url, options: [.atomic])
            }
            return (nil, true)
        }
        return (nil, false)
    }

    /// An empty array decoded from a non-trivial blob means every
    /// element failed lossy decoding — treat as corruption and
    /// fall through to the backup, not as "user has nothing".
    private static func isSuspiciouslyEmpty<T>(
        _ decoded: T, storedData: Data) -> Bool {
        guard storedData.count > 2 else { return false }
        if let profiles = decoded as? [Profile] {
            return profiles.isEmpty
        }
        if let addons = decoded as? [InstalledAddon] {
            return addons.isEmpty
        }
        return false
    }

    /// Partial-decode preprocessing: dictionary-typed profile
    /// fields decode tolerantly as a WHOLE in the models, so
    /// one bad entry (a string where a number belongs) wipes
    /// the entire progress/ratings/offsets dictionary. Filter
    /// dictionary entries to plausible value types first, and
    /// drop non-object array elements, so the rest survives.
    private static func sanitizedPersistedJSON(
        _ data: Data) -> Data {
        guard data.count <= 16_000_000,
              var array = try? JSONSerialization.jsonObject(
                with: data) as? [Any] else { return data }
        let numberDicts: Set<String> = [
            "progress", "progressUpdatedAt", "personalRatings",
            "subtitleOffsetsMs", "audioOffsetsMs",
            "progressSeconds", "progressDurations"
        ]
        let objectDicts: Set<String> = [
            "serverMemory", "skipMarks"
        ]
        let stringArrays: Set<String> = [
            "watchedVideoIDs", "watchlistSyncedIDs"
        ]
        for index in array.indices {
            guard var object = array[index] as? [String: Any]
            else { continue }
            for (field, value) in object {
                if numberDicts.contains(field),
                   let dict = value as? [String: Any] {
                    object[field] = dict.filter { entry in
                        // NSNumber bridging makes `is Bool`
                        // true for 0/1; check the ObjC type.
                        guard let number = entry.value
                                as? NSNumber else { return false }
                        return String(
                            cString: number.objCType) != "c"
                    }
                } else if objectDicts.contains(field),
                          let dict = value as? [String: Any] {
                    object[field] = dict.filter {
                        $0.value is [String: Any]
                    }
                } else if field == "verdicts",
                          let dict = value as? [String: Any] {
                    object[field] = dict.filter {
                        $0.value is String
                    }
                } else if stringArrays.contains(field),
                          let list = value as? [Any] {
                    object[field] = list.filter { $0 is String }
                }
            }
            // Add-on entries: manifest catalogs/resources must
            // be arrays of objects.
            if var manifest = object["manifest"]
                as? [String: Any] {
                for field in ["catalogs", "resources", "config"] {
                    if let list = manifest[field] as? [Any] {
                        manifest[field] = list.filter {
                            $0 is [String: Any]
                                || $0 is String
                        }
                    }
                }
                object["manifest"] = manifest
            }
            array[index] = object
        }
        return (try? JSONSerialization.data(
            withJSONObject: array)) ?? data
    }

    /// Decode, dropping undecodable array elements instead of
    /// failing the whole collection.
    private static func decodeLossy<T: Decodable>(
        _ type: T.Type, from rawData: Data) -> T? {
        let data = sanitizedPersistedJSON(rawData)
        if let direct = try? JSONDecoder().decode(type, from: data) {
            return direct
        }
        // [Profile] / [InstalledAddon] element-lossy fallback.
        if type == [Profile].self,
           let lossy = try? JSONDecoder().decode(
            LossyArray<Profile>.self, from: data) {
            return lossy.elements as? T
        }
        if type == [InstalledAddon].self,
           let lossy = try? JSONDecoder().decode(
            LossyArray<InstalledAddon>.self, from: data) {
            return lossy.elements as? T
        }
        return nil
    }

    // MARK: Server memory / smart skip learning
    // (Guest mode was removed: the profile switcher now lists
    // the other profiles instead. `isGuestMode`/`exitGuestMode`
    // remain only so RootView's guest bar compiles and stays
    // permanently hidden -- nothing sets the flag any more, so
    // the write guards keyed on it are inert.)

    func exitGuestMode() {
        isGuestMode = false
        noteUserActivity()
    }

    // MARK: Screensaver idle activity

    /// Record user activity (focus move, tap, playback start).
    /// Throttled to one publish per 5 s.
    func noteUserActivity() {
        let now = Date()
        guard now.timeIntervalSince(lastActivityAt) > 5 else {
            return
        }
        lastActivityAt = now
    }
    /// Alias with screensaver naming for RootView.
    func resetIdleTimer() { noteUserActivity() }
    var idleSeconds: TimeInterval {
        Date().timeIntervalSince(lastActivityAt)
    }
    /// True when the screensaver should show: enabled, idle long
    /// enough, and nothing playing.
    var screensaverDue: Bool {
        let minutes = settings.screensaverMinutes
        return minutes > 0 && !isPlaybackActive
            && idleSeconds >= Double(minutes) * 60
    }

    func rememberServer(metaID: String, addonName: String,
                        info: StreamInfo, subtitleLanguage: String?,
                        stream: AddonStream? = nil,
                        seasonEpisode: String? = nil,
                        alternateMetaID: String? = nil) {
        guard !isGuestMode else { return }
        updateActiveProfile { profile in
            if profile.serverMemory[metaID] == nil,
               profile.serverMemory.count >= 500,
               let oldest = profile.serverMemory.min(by: {
                   $0.value.updatedAt < $1.value.updatedAt
               })?.key {
                profile.serverMemory.removeValue(forKey: oldest)
            }
            // Alias key may hold the subtitle choice when
            // the primary key does not (preview id vs IMDb
            // id forms) — never overwrite it with empty.
            let previous = profile.serverMemory[metaID]
                ?? alternateMetaID.flatMap {
                    profile.serverMemory[$0]
                }
            let memory = ServerMemory(
                signature: StreamRanker.signature(
                    addonName: addonName, info: info),
                addonName: addonName,
                audioLabel: info.audioLabel.isEmpty
                    ? nil : info.audioLabel,
                subtitleLanguage: subtitleLanguage
                    ?? previous?.subtitleLanguage,
                subtitleURL: previous?.subtitleURL,
                subtitleLabel: previous?.subtitleLabel,
                lastBingeGroup: stream?.behaviorHints?
                    .bingeGroup,
                lastInfoHash: stream?.infoHash?.lowercased(),
                lastFileIdx: stream?.fileIdx,
                lastStreamName: stream.map {
                    [$0.name, $0.title, $0.description]
                        .compactMap { $0 }
                        .joined(separator: "|")
                        .lowercased()
                },
                lastSizeGB: info.sizeGB,
                lastSeasonEpisode: seasonEpisode,
                subtitleMode: previous?.subtitleMode,
                subtitleEmbeddedLabel:
                    previous?.subtitleEmbeddedLabel)
            profile.serverMemory[metaID] = memory
            if let alternateMetaID,
               alternateMetaID != metaID {
                profile.serverMemory[alternateMetaID] = memory
            }
        }
    }

    /// Best-known type for a metaID from a profile's local
    /// collections (ratings push needs it; a tmdb id alone
    /// does not say movie vs series).
    func knownType(metaID: String,
                   profileID: String? = nil) -> String? {
        guard let profile = profiles.first(where: {
            $0.id == (profileID ?? activeProfileID)
        }) else { return nil }
        if let item = (profile.watchlist + profile.library)
            .first(where: { $0.metaID == metaID }) {
            return item.type
        }
        if let item = profile.continueItems
            .first(where: { $0.metaID == metaID }) {
            return item.type
        }
        for collection in profile.collections {
            if let item = collection.items.first(
                where: { $0.metaID == metaID }) {
                return item.type
            }
        }
        if let event = profile.watchHistory.last(
            where: { $0.metaID == metaID }) {
            return event.type
        }
        // Typed rating keys remember the type even when the
        // title is in no collection.
        if profile.personalRatings[
            Self.ratingKey(metaID: metaID, type: "series")] != nil {
            return "series"
        }
        if profile.personalRatings[
            Self.ratingKey(metaID: metaID, type: "movie")] != nil {
            return "movie"
        }
        return nil
    }

    /// Source family (add-on bingeGroup) last played per title, so
    /// the next episode stays on the same release. Session only.
    var lastBingeGroups: [String: String] = [:]

    func serverMemory(metaID: String) -> ServerMemory? {
        activeProfile.serverMemory[metaID]
    }

    /// Remember the chosen subtitle file for a title (server memory),
    /// preserving any remembered server signature.
    ///
    /// Build 62 state rules:
    /// - A file choice writes URL/label/language/mode to
    ///   the exact (per-episode) key AND every alias form
    ///   of it (preview-id vs IMDb-id), and the LANGUAGE
    ///   to the show key too, so the next episode and the
    ///   other ID form restore the same choice.
    /// - `mode` "embedded"/"off" (subtitle nil) persists
    ///   the explicit state instead of looking automatic.
    /// - Automatic (subtitle nil, no mode) clears the
    ///   manual file from show + per-episode + alias keys
    ///   and marks existing entries "automatic"; it never
    ///   creates an empty ServerMemory just to clear.
    func rememberSubtitleChoice(
        metaID: String,
        subtitle: AddonSubtitle?,
        mode: String? = nil,
        embeddedLabel: String? = nil,
        language: String? = nil,
        alternateMetaIDs: [String] = []
    ) {
        guard !isGuestMode else { return }
        // Exact keys: primary + alias forms, deduped.
        var exactKeys: [String] = []
        for key in [metaID] + alternateMetaIDs
        where !key.isEmpty && !exactKeys.contains(key) {
            exactKeys.append(key)
        }
        // Show keys: the part before "|" of each exact key.
        var showKeys: [String] = []
        for key in exactKeys {
            let base = key.split(separator: "|")
                .first.map(String.init) ?? key
            if !showKeys.contains(base) {
                showKeys.append(base)
            }
        }
        let now = Date().timeIntervalSince1970
        // Keys that may need a fresh entry, per branch;
        // automatic creates none.
        let showOnlyKeys = showKeys.filter {
            !exactKeys.contains($0)
        }
        let keysToEnsure: [String]
        if subtitle != nil {
            keysToEnsure = exactKeys + showOnlyKeys
        } else if mode == "embedded" || mode == "off" {
            keysToEnsure = exactKeys
                + ((language?.isEmpty == false)
                    ? showOnlyKeys : [])
        } else {
            keysToEnsure = []
        }
        updateActiveProfile { profile in
            for key in keysToEnsure
            where profile.serverMemory[key] == nil {
                if profile.serverMemory.count >= 500,
                   let oldest = profile.serverMemory
                       .filter({ !exactKeys.contains($0.key) })
                       .min(by: {
                           $0.value.updatedAt
                               < $1.value.updatedAt
                       })?.key {
                    profile.serverMemory.removeValue(
                        forKey: oldest)
                }
                profile.serverMemory[key] = ServerMemory(
                    signature: "", addonName: "")
            }
            if let subtitle {
                for key in exactKeys {
                    profile.serverMemory[key]?.subtitleURL =
                        subtitle.url
                    profile.serverMemory[key]?.subtitleLabel =
                        subtitle.pickerLabel
                    profile.serverMemory[key]?
                        .subtitleLanguage = subtitle.lang
                    profile.serverMemory[key]?.subtitleMode =
                        "file"
                    profile.serverMemory[key]?
                        .subtitleEmbeddedLabel = nil
                    profile.serverMemory[key]?.updatedAt = now
                }
                // Language also on the show key: the next
                // episode's automatic pick reads it there.
                for key in showOnlyKeys {
                    profile.serverMemory[key]?
                        .subtitleLanguage = subtitle.lang
                    profile.serverMemory[key]?.updatedAt = now
                }
                return
            }
            if mode == "embedded" || mode == "off" {
                for key in exactKeys {
                    profile.serverMemory[key]?.subtitleURL = nil
                    profile.serverMemory[key]?
                        .subtitleLabel = nil
                    profile.serverMemory[key]?.subtitleMode =
                        mode
                    profile.serverMemory[key]?
                        .subtitleEmbeddedLabel =
                        mode == "embedded"
                            ? embeddedLabel : nil
                    if let language, !language.isEmpty {
                        profile.serverMemory[key]?
                            .subtitleLanguage = language
                    }
                    profile.serverMemory[key]?.updatedAt = now
                }
                if let language, !language.isEmpty {
                    for key in showOnlyKeys {
                        profile.serverMemory[key]?
                            .subtitleLanguage = language
                        profile.serverMemory[key]?
                            .updatedAt = now
                    }
                }
                return
            }
            // Automatic: clear existing entries only —
            // show key, every per-episode key under it,
            // and the same for each alias base. No entry
            // is created for a title that had none.
            for key in Array(profile.serverMemory.keys)
            where showKeys.contains(key)
                || showKeys.contains(where: {
                    key.hasPrefix($0 + "|")
                }) {
                profile.serverMemory[key]?.subtitleURL = nil
                profile.serverMemory[key]?.subtitleLabel = nil
                profile.serverMemory[key]?
                    .subtitleLanguage = nil
                profile.serverMemory[key]?.subtitleMode =
                    "automatic"
                profile.serverMemory[key]?
                    .subtitleEmbeddedLabel = nil
                profile.serverMemory[key]?.updatedAt = now
            }
        }
    }

    /// Persist an explicit embedded/off subtitle state
    /// (player wiring): same memory rules as a file
    /// choice, without a file URL to resurrect.
    func rememberSubtitleMode(
        metaID: String,
        mode: String,
        embeddedLabel: String? = nil,
        language: String? = nil,
        alternateMetaIDs: [String] = []
    ) {
        rememberSubtitleChoice(
            metaID: metaID, subtitle: nil, mode: mode,
            embeddedLabel: embeddedLabel,
            language: language,
            alternateMetaIDs: alternateMetaIDs)
    }

    /// Averaged mark update: first sample sets the mark, later
    /// samples pull it toward the new landing point.
    private static func averaged(_ existing: Double?, samples: Int,
                                 _ value: Double) -> Double {
        guard let existing, samples > 0 else { return value }
        return (existing * Double(samples) + value) / Double(samples + 1)
    }

    /// Learn recap (الملخص / previously-on) end: user skipped/seeked
    /// forward from the very start and landed at `landedSeconds`.
    func learnRecapEnd(showID: String, landedSeconds: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipRecapEnabled,
              landedSeconds > 5, landedSeconds < 300 else { return }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.recapEndSeconds = Self.averaged(
                marks.recapEndSeconds, samples: marks.recapSamples,
                landedSeconds)
            marks.recapSamples += 1
            profile.skipMarks[showID] = marks
        }
    }

    /// Learn intro (المقدمة) end: user skipped/seeked forward early
    /// in an episode and landed at `landedSeconds`.
    func learnIntroEnd(showID: String, landedSeconds: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipIntroEnabled,
              landedSeconds > 5, landedSeconds < 600 else { return }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.introEndSeconds = Self.averaged(
                marks.introEndSeconds, samples: marks.introSamples,
                landedSeconds)
            marks.introSamples += 1
            marks.samples = marks.introSamples
            profile.skipMarks[showID] = marks
        }
    }

    /// Learn outro (النهاية) start: user seeked/skipped near the end.
    func learnOutroStart(showID: String, secondsBeforeEnd: Double) {
        guard !isGuestMode, settings.smartSkipEnabled,
              settings.skipOutroEnabled,
              secondsBeforeEnd > 5, secondsBeforeEnd < 900 else {
            return
        }
        updateActiveProfile { profile in
            var marks = profile.skipMarks[showID] ?? SkipMarks()
            marks.outroStartBeforeEndSeconds = Self.averaged(
                marks.outroStartBeforeEndSeconds,
                samples: marks.outroSamples, secondsBeforeEnd)
            marks.outroSamples += 1
            profile.skipMarks[showID] = marks
        }
    }

    func skipMarks(showID: String) -> SkipMarks? {
        activeProfile.skipMarks[showID]
    }
}
