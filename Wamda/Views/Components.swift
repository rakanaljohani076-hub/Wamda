import SwiftUI
import UIKit

extension MetaPreview {
    /// Identity that cannot collide across types: add-ons
    /// routinely reuse one id for a movie and a series, and
    /// bare-id ForEach/focus/restore keys made those cells
    /// disappear or steal each other's focus.
    var typeScopedID: String {
        type.lowercased() + "|" + id
    }
}

extension Array where Element == MetaPreview {
    /// First copy of each type-scoped title, capped.
    func deduplicatedByTypeScopedID(
        limit: Int = 60) -> [MetaPreview] {
        var seen = Set<String>()
        var result: [MetaPreview] = []
        result.reserveCapacity(Swift.min(count, limit))
        for item in self
        where seen.insert(item.typeScopedID).inserted {
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }
}

// MARK: - Screensaver pool filter (round 9, item 13)
//
// The screensaver rotates catalog items full-screen, so its
// pool must contain ONLY real movie/series titles with a
// proper landscape backdrop. Add-on/Debrid catalogs inject
// utility entries («Delete All Files» and kin) that used to
// reach the rotation because the only checks were "has
// background or poster". Two tiers:
//
// - `isEligible` (hard rules, never relaxed): canonical
//   type movie/series, a real metadata id (tt…/tmdb:… and
//   the anime/tvdb namespaces the app already recognises,
//   or a valid separate imdb_id), a non-utility name, and
//   a real backdrop — present, http(s), not the poster
//   reused, not a Metahub /poster/ (portrait) URL. Poster-
//   only titles are excluded: a portrait poster stretched
//   full-screen is exactly the low-quality look item 13
//   removes.
// - `isPreferred`: eligible AND at least one metadata
//   signal (year, non-trivial overview, or rating). Junk
//   entries carry none of the three; a sparse-but-real
//   catalog item may carry none either, so preference only
//   ORDERS the pool — `ScreensaverPostersView` falls back
//   to eligible-but-unpreferred items when fewer than four
//   preferred slides exist, instead of showing nothing.
//   The hard rules are never part of that fallback.
//
// Applied at publish time in
// `AppStore.publishHomeCatalogItems` (the one funnel Home
// and Discover both feed) and again at slide construction
// in `ScreensaverPostersView` (covers My List items, which
// never pass through publish). Home's banner keeps its own
// stricter `isBannerWorthy` (synopsis required, no anime);
// this filter deliberately does not exclude anime and does
// not require a synopsis, so real titles are not starved
// out of a large rotation pool.
enum ScreensaverPool {
    /// Preferred slides below this count trigger the
    /// eligible-only fallback in the screensaver view.
    static let minimumPreferredSlides = 4

    static func isEligible(_ item: MetaPreview) -> Bool {
        isEligible(id: item.id, type: item.type,
                   name: item.name, background: item.background,
                   poster: item.poster,
                   imdbID: item.resolvedIMDbID)
    }

    static func isPreferred(_ item: MetaPreview) -> Bool {
        guard isEligible(item) else { return false }
        return hasMetadataSignal(
            year: item.yearValue,
            overview: item.description,
            rating: item.imdbRating?.value)
    }

    static func isEligible(_ item: MediaCollection.Item) -> Bool {
        isEligible(id: item.metaID, type: item.type,
                   name: item.name, background: item.background,
                   poster: item.poster,
                   imdbID: normalizedIMDbID(item.imdbID))
    }

    static func isPreferred(_ item: MediaCollection.Item) -> Bool {
        guard isEligible(item) else { return false }
        return hasMetadataSignal(year: item.year,
                                 overview: item.overview,
                                 rating: item.rating)
    }

    /// Eligible catalog items, preferred first (stable
    /// within each tier), de-duplicated by type-scoped id,
    /// capped. This is what `publishHomeCatalogItems`
    /// stores, so the cap cannot fill with sparse entries
    /// while preferred titles sit beyond it.
    static func filtered(_ items: [MetaPreview],
                         limit: Int = 80) -> [MetaPreview] {
        var seen = Set<String>()
        var preferred: [MetaPreview] = []
        var eligible: [MetaPreview] = []
        for item in items
        where seen.insert(item.typeScopedID).inserted {
            if isPreferred(item) {
                preferred.append(item)
            } else if isEligible(item) {
                eligible.append(item)
            }
        }
        return Array((preferred + eligible).prefix(limit))
    }

    // MARK: Hard rules

    private static func isEligible(id: String, type: String,
                                   name: String,
                                   background: String?,
                                   poster: String?,
                                   imdbID: String?) -> Bool {
        let canonical = AddonResource.canonicalType(type)
        guard canonical == "movie" || canonical == "series"
        else { return false }
        // Strict tt form (7-10 digits, TraktIdentity's rule):
        // the loose normalizedIMDbID also accepts tt123.
        let validIMDbID = imdbID.flatMap {
            TraktIdentity.normalizedIMDb($0)
        }
        guard isRealTitleID(id) || validIMDbID != nil else {
            return false
        }
        let trimmedName = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              !isUtilityName(trimmedName) else { return false }
        guard let backdrop = background?.trimmingCharacters(
                in: .whitespacesAndNewlines),
              !backdrop.isEmpty,
              let url = URL(string: backdrop),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        // The poster reused as its own background is a
        // portrait image, not a backdrop.
        if let poster = poster?.trimmingCharacters(
            in: .whitespacesAndNewlines),
           !poster.isEmpty, poster == backdrop {
            return false
        }
        // Metahub serves portrait art under /poster/<size>/;
        // a background pointing there is portrait whatever
        // the add-on called it. (TMDB poster/backdrop URLs
        // are indistinguishable by path, so no rule there.)
        let loweredPath = url.path.lowercased()
        if loweredPath.contains("/poster/") { return false }
        return true
    }

    /// Real metadata namespaces only. Debrid/file catalogs
    /// key utility entries by invented ids («delete-all»,
    /// «rd:…», uuids); those never pass. Episode-form ids
    /// (tt…:S:E) reduce to their title id.
    private static func isRealTitleID(_ raw: String) -> Bool {
        let id = raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        if let imdb = normalizedIMDbID(id),
           TraktIdentity.normalizedIMDb(imdb) != nil {
            return true
        }
        for prefix in ["tmdb:", "tvdb:", "kitsu:", "mal:",
                       "anilist:"] where id.hasPrefix(prefix) {
            let rest = id.dropFirst(prefix.count)
            // Allow a trailing :season:episode on series ids.
            let head = rest.split(separator: ":").first
                .map(String.init) ?? ""
            if !head.isEmpty, head.allSatisfy(\.isNumber) {
                return true
            }
        }
        return false
    }

    /// Utility-entry names. Phrase/exact matching, not bare
    /// substrings: real titles called «Trash» or «Delete»
    /// must survive, while «Delete All Files» must not.
    private static func isUtilityName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        let exact: Set<String> = [
            "delete", "remove", "trash", "files", "settings",
            "configure", "configuration", "login", "logout",
            "حذف", "المهملات", "الملفات", "الإعدادات",
            "اعدادات",
        ]
        if exact.contains(lowered) { return true }
        let phrases = [
            "delete all", "delete file", "remove all",
            "remove file", "all files", "my files",
            "file manager", "clear cache", "clear all",
            "empty trash", "trash folder", "recycle bin",
            "configure", "configuration", "settings",
            "log in", "login", "sign in", "sign out",
            "logout", "install add", "uninstall",
            "refresh catalog", "reset all", "debrid",
            "حذف كل", "حذف جميع", "كل الملفات",
            "سلة المهملات", "مسح الكل", "إعدادات",
            "تسجيل الدخول", "تسجيل الخروج", "تحديث الإضافة",
        ]
        return phrases.contains { lowered.contains($0) }
    }

    private static func hasMetadataSignal(
        year: Int?, overview: String?,
        rating: Double?) -> Bool {
        if let year, (1880...2100).contains(year) {
            return true
        }
        if let rating, rating.isFinite, rating > 0 {
            return true
        }
        let text = overview?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
        return text.count >= 20
    }
}

// MARK: - Typography (text-size percent + chosen font, app-wide)
//
// Single helper every view in Root/Home/Browse/Components uses so
// the 30-200% text-size setting and the chosen tvOS font actually
// apply (previously only a few labels multiplied the legacy
// three-step `textSize.scale`, and `.system(design:)` never
// applied the named font at all). `display` caps the scale for
// huge hero/banner titles so 200% cannot push the synopsis and
// actions off screen; body text uses the full percent.
enum WamdaTypography {
    static func font(_ settings: CustomizationSettings,
                     size: CGFloat,
                     weight: Font.Weight = .regular) -> Font {
        settings.fontChoice.font(
            size: size * settings.textScale, weight: weight)
    }

    static func displayFont(_ settings: CustomizationSettings,
                            size: CGFloat,
                            weight: Font.Weight = .bold) -> Font {
        let scale = min(max(settings.textScale, 0.7), 1.35)
        return settings.fontChoice.font(
            size: size * scale, weight: weight)
    }
}

/// tvOS layout metrics (proportions overhaul): one source of
/// truth for Browse/Components so every screen shares the same
/// margins, poster geometry, spacing, and type floors instead
/// of per-view magic numbers drifting apart. Content sits
/// 90pt from each side (plus any overlay-sidebar clearance the
/// caller adds) and 60pt top/bottom; the standard portrait
/// poster is 320x480; a focused poster never morphs or
/// crops (item 3) — it only scales with a glass border.
/// Body text never goes below 27,
/// captions never below 23, chips/buttons are at least 56 tall.
enum WamdaMetrics {
    static let sideMargin: CGFloat = 90
    static let verticalMargin: CGFloat = 60
    static let itemSpacing: CGFloat = 32
    static let rowSpacing: CGFloat = 36
    static let chipMinHeight: CGFloat = 56
    static let rowTitleSize: CGFloat = 38
    static let bodySize: CGFloat = 27
    static let captionSize: CGFloat = 23

    /// Portrait poster width per size setting (standard 320,
    /// round 8 — was 220/260/300 and read small on a 1080p TV).
    /// Mirrors PosterSize.width so every surface agrees.
    /// Standard 320x480: five posters + spacing fit the 1920pt
    /// row inside the 90pt side margins; large 380 shows four.
    /// Height derives from posterShape.aspectRatio, so the
    /// 2:3 portrait (and 16:9 landscape) ratio is preserved.
    static func portraitWidth(
        _ settings: CustomizationSettings) -> CGFloat {
        settings.posterSize.width
    }

    /// Card width in rows AND grids (one geometry everywhere).
    /// Landscape shape keeps the old 1.5x width so a landscape
    /// row still shows several titles.
    static func posterWidth(
        _ settings: CustomizationSettings) -> CGFloat {
        let portrait = portraitWidth(settings)
        return settings.posterShape == .landscape
            ? portrait * 1.5 : portrait
    }

    static func posterHeight(
        _ settings: CustomizationSettings) -> CGFloat {
        posterWidth(settings) / settings.posterShape.aspectRatio
    }

    /// THE poster grid columns for every screen (Search,
    /// My List, person works, platform pages): adaptive at
    /// exactly the row card width, so titles sit side by
    /// side in rows at the same card size/spacing as Home
    /// rows. Round 10 root fix: this used to return ONE
    /// fixed column, so every LazyVGrid using it (the
    /// platform pages) stacked posters in a single vertical
    /// list instead of a grid.
    static func posterGridColumns(
        _ settings: CustomizationSettings) -> [GridItem] {
        // Round 11: explicit fixed column count for the
        // 1920pt screen minus page padding (90 x2). The
        // single adaptive item could collapse to one
        // column when the grid's proposed width was
        // ambiguous inside a leading-aligned VStack,
        // stacking platform-page posters vertically
        // instead of side by side.
        let width = posterWidth(settings)
        let usable: CGFloat = 1920 - 180
        let count = max(2, Int(
            (usable + itemSpacing)
                / (width + itemSpacing)))
        return Array(repeating: GridItem(
            .fixed(width), spacing: itemSpacing),
            count: count)
    }

    /// Cast/person card: one size everywhere (detail cast row,
    /// person header), portrait 2:3 like posters.
    static let castCardWidth: CGFloat = 260
    static var castCardHeight: CGFloat { castCardWidth * 1.5 }
}

// MARK: - App logo (ONE lockup everywhere)
//
// «ومضة» in Reem Kufi — the same wordmark as the black
// home-screen icon master (Assets/icon-wide.jpg.b64).
// Top bar / sidebar / minimal bar, About, and the screensaver
// fallback all render THIS view; the splash animates the same
// doorway. It used to be hand-drawn per screen (and missing in
// About), so a logo change never reached every screen.
struct WamdaLogoView: View {
    /// Wordmark font size.
    var size: CGFloat = 44
    var showWordmark: Bool = true

    var body: some View {
        // «ومضة» in Reem Kufi, soft off-white — the ONE brand
        // lockup (nav top-left, sidebar, minimal bar, About,
        // screensaver fallback, splash finale). Matches the
        // black app icon master.
        Text("ومضة")
            .font(.kufi(size: size))
            .foregroundColor(Color(red: 0.85, green: 0.86,
                                   blue: 0.89))
            .lineLimit(1)
            .fixedSize()
            .shadow(color: .black.opacity(0.45),
                    radius: size * 0.18, y: size * 0.04)
            .accessibilityLabel("ومضة")
    }
}

/// IMDb rating: yellow star (never a dot) + value, same
/// colour/size relationship on every screen.
struct IMDbStarRating: View {
    let text: String
    var size: CGFloat = 28
    static let imdbYellow = Color(red: 0.96, green: 0.78,
                                  blue: 0.07)
    var body: some View {
        HStack(spacing: size * 0.3) {
            Image(systemName: "star.fill")
                .font(.system(size: size * 0.85, weight: .bold))
                .foregroundColor(Self.imdbYellow)
            Text(text)
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityLabel("IMDb \(text)")
    }
}

// MARK: - Frosted glass (one transparent material app-wide)
//
// The top-bar pill recipe, shared by every card / popup / option
// surface so they all read as the same transparent frosted glass
// instead of opaque black/surface fills: ultraThinMaterial at
// 0.72, a white gradient edge (0.45 -> 0.14), soft drop shadow.
// `tint` layers a translucent colour wash (selected option);
// `strokeColor` replaces the gradient edge (selected ring).
struct FrostedGlassBackground: View {
    var cornerRadius: CGFloat = 24
    var opacity: Double = 0.72
    var tint: Color? = nil
    var strokeColor: Color? = nil
    var strokeWidth: CGFloat = 1.5
    /// Dense grids of glass (search keyboard/chips) opt out:
    /// a shadow per key is pure focus-move cost there.
    var showsShadow: Bool = true

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius,
                         style: .continuous)
            .fill(.ultraThinMaterial.opacity(opacity))
            .overlay {
                if let tint {
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .fill(tint)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .stroke(strokeStyle, lineWidth: strokeWidth))
            .shadow(color: showsShadow
                    ? .black.opacity(0.35) : .clear,
                    radius: 18, y: 6)
    }

    private var strokeStyle: AnyShapeStyle {
        if let strokeColor {
            return AnyShapeStyle(strokeColor)
        }
        return AnyShapeStyle(LinearGradient(
            colors: [Color.white.opacity(0.45),
                     Color.white.opacity(0.14)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing))
    }
}

extension View {
    /// Transparent frosted-glass card background (top-bar style).
    func frostedGlass(cornerRadius: CGFloat = 24,
                      opacity: Double = 0.72,
                      tint: Color? = nil,
                      strokeColor: Color? = nil,
                      strokeWidth: CGFloat = 1.5) -> some View {
        background(FrostedGlassBackground(
            cornerRadius: cornerRadius, opacity: opacity,
            tint: tint, strokeColor: strokeColor,
            strokeWidth: strokeWidth))
    }
}

/// Build 54 glass capsule (top bar + «شاهد الآن»):
/// one shared style so both read as the same glass.
/// Solid dark translucent fill + hairline gradient
/// stroke instead of ultraThinMaterial: no backdrop
/// blur is re-rendered over the moving banner/trailer
/// on every focus move (smoothness requirement).
struct WamdaGlassCapsule: ViewModifier {
    var focused: Bool = false

    func body(content: Content) -> some View {
        content
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(
                        focused ? 0.42 : 0.34)))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    focused ? 0.85 : 0.45),
                                Color.white.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: focused ? 2 : 1.5))
            .shadow(color: .black.opacity(0.35),
                    radius: 16, y: 5)
    }
}

extension View {
    func wamdaGlassCapsule(focused: Bool = false)
        -> some View {
        modifier(WamdaGlassCapsule(focused: focused))
    }
}

/// Width of the overlay sidebar when it floats over a full-bleed
/// banner section (Home/Discover): banner artwork ignores it,
/// row titles / poster rows / hero text inset by it so nothing
/// hides under the sidebar. Zero in every other layout/section
/// (RootView pads those sections itself).
private struct LeadingChromeInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var wamdaLeadingChromeInset: CGFloat {
        get { self[LeadingChromeInsetKey.self] }
        set { self[LeadingChromeInsetKey.self] = newValue }
    }
}

extension Notification.Name {
    /// Banner "move up" asks RootView to focus the chrome item
    /// for the current section (the banner intercepts all move
    /// commands for left/right title switching, so up/down are
    /// handed off explicitly instead of trapping the user).
    static let wamdaFocusChrome =
        Notification.Name("wamda.focusChrome")
}

/// Built-in profile avatar: an embedded instrument photo
/// (`ProfileAvatarInstruments`, checked first) or one of
/// Rakan's embedded images (`ProfileAvatarImages`),
/// fill-cropped SQUARE with soft corners (~22% radius)
/// everywhere it shows (accounts screen, picker, profile
/// header, top-bar corner) with a subtle border and glow.
/// Falls back to a gradient + SF Symbol if the embedded
/// image ever fails to decode.
struct ProfileAvatarView: View {
    let avatar: ProfileAvatar
    var size: CGFloat = 84

    /// Soft-corner radius shared by the clip and border.
    var cornerRadius: CGFloat { size * 0.22 }

    var body: some View {
        Group {
            if let image = ProfileAvatarInstruments.image(for: avatar.id)
                ?? ProfileAvatarImages.image(for: avatar.id) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(hex: avatar.gradientStartHex) ?? .gray,
                                 Color(hex: avatar.gradientEndHex) ?? .black],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: avatar.symbol)
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(
            cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(
                cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.white.opacity(0.28),
                        lineWidth: max(1.5, size * 0.022)))
        .shadow(color: (Color(hex: avatar.gradientEndHex) ?? .black)
                    .opacity(0.45),
                radius: size * 0.12, y: size * 0.04)
        .accessibilityLabel(avatar.nameArabic)
    }
}

// MARK: - Focus (frosted snowy glass, item 8)
//
// tvOS `.buttonStyle(.card)` scales the whole card AND adds its own
// shadow/highlight; combined with our poster shadow/border that read
// as a double cursor with a zoom jump. This style instead: subtle
// scale + translucent white glass border/glow. NEVER the orange
// accent (palette.focusRingColor) — that was item 8's complaint.

/// THE poster cursor, every screen (Home rows, Search/My
/// List/person/platform grids, Detail similar): one scale,
/// one ring exactly on the poster rect (not the title below
/// it), one animation. Three different styles + the card's
/// own focused border previously animated at different
/// rates, so the ring lagged/detached from the focused card.
struct WamdaPosterFocusButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PosterFocusBody(configuration: configuration)
    }
    private struct PosterFocusBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        var body: some View {
            configuration.label
                .focusEffectDisabled()
                // Build 45: NO fixed poster-size frame on
                // the ring. The old ring was pinned to
                // WamdaMetrics.posterWidth/Height, so when
                // the trailer preview expanded the card
                // wide the video grew but this border
                // stayed base-size in the middle of it —
                // three stuck-together rectangles. An
                // unframed overlay shape is proposed the
                // label's actual bounds, so the ring now
                // follows the card at rest AND expanded,
                // exactly like WamdaScaleFocusButtonStyle
                // (Home rows) already did. Every call
                // site's label is a bare PosterCard
                // (poster only, no title below), so label
                // bounds == poster rect.
                .overlay {
                    RoundedRectangle(
                        cornerRadius: store.palette.cardCornerRadius,
                        style: .continuous)
                        .strokeBorder(
                            // Dexter-poster edges: warm
                            // white → gold, cursor only.
                            // Build 43: inside the poster
                            // bounds, never half outside.
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(
                                        isFocused ? 0.95 : 0),
                                    Color(red: 233 / 255,
                                          green: 196 / 255,
                                          blue: 106 / 255)
                                        .opacity(
                                            isFocused ? 0.90 : 0)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: isFocused ? 3 : 0)
                }
                // Build 43: no coloured focus shadow.
                .scaleEffect(configuration.isPressed
                             ? 0.98 : (isFocused ? 1.06 : 1))
                .animation(.easeOut(duration: 0.16),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
                // Build 48: focused/expanded card above
                // neighbours (see RootView style note).
                .zIndex(isFocused ? 10 : 0)
        }
    }
}

struct WamdaFocusButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 22
    var scale: CGFloat = 1.05
    /// Ring drawn this far inside the label bounds. Full-bleed
    /// banners pass a few points so the ring is not clipped by
    /// the screen edge.
    var ringInset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        FocusButtonBody(configuration: configuration,
                        cornerRadius: cornerRadius, scale: scale,
                        ringInset: ringInset)
    }

    private struct FocusButtonBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        let scale: CGFloat
        let ringInset: CGFloat

        /// Focused element is visibly larger than its neighbours
        /// (item 21): at least the theme's focus scale, never the
        /// old big white highlight box. `scale == 1` opts out
        /// (full-screen banner, where scaling would crop art).
        private var focusedScale: CGFloat {
            guard scale > 1 else { return 1 }
            return min(max(scale, store.palette.focusScale, 1.04), 1.08)
        }

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                // Build 43: border inside the bounds only —
                // no glass/wash layer behind the button and
                // no coloured focus shadow; scale stays.
                .overlay(
                    RoundedRectangle(
                        cornerRadius: max(cornerRadius - ringInset, 0),
                        style: .continuous)
                        .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(
                                                isFocused
                                                    ? 0.95 : 0),
                                            Color.white.opacity(
                                                isFocused
                                                    ? 0.45 : 0)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing),
                            lineWidth: isFocused ? 3 : 0)
                        .padding(ringInset))
                .scaleEffect(configuration.isPressed
                             ? 0.98 : (isFocused ? focusedScale : 1))
                .animation(.easeOut(
                    duration: store.palette.focusAnimationDuration),
                    value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

/// Whole-app background (item 18): elegant black by
/// default on every screen, whatever theme/accent the
/// profile carries — a whisper of white light at the top
/// and a soft vignette, nothing coloured. (Theme choice
/// still drives surfaces/cards elsewhere; the backdrop
/// itself is always this black.)
struct ThemedBackgroundView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [Color.white.opacity(0.055), .clear],
                center: .top,
                startRadius: 40, endRadius: 1150)
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.55)],
                startPoint: .center, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
}

/// Poster/backdrop image with a branded placeholder while loading or
/// on failure. Artwork quality setting rewrites CDN size segments
/// (up to original/4K); decoding is downsampled to display size and
/// cached (see Artwork.swift) so 4K artwork stays memory-safe.
///
/// Perf notes (Discover freeze fix): NO GeometryReader per poster
/// (hundreds of them in rows made layout + task restarts churn on
/// every scroll/focus pass) — callers pass `maxPixelSize` for their
/// tile instead. A synchronous cache hit renders immediately, the
/// load task only re-runs when the URL/quality/size bucket changes,
/// and download + decode happen off the main actor.
///
/// Fallback chain: if the primary URL is missing or fails to load,
/// `fallbackURLString` is tried next (episode still -> backdrop ->
/// poster); if that also fails, a dark gradient + title placeholder
/// shows — never a blank/white tile.
/// Memoised ArtworkURL.upgraded (see PosterImage.candidates).
private enum ArtworkURLMemo {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]

    static func upgraded(_ urlString: String?,
                         quality: PosterQuality,
                         kind: ArtworkKind) -> String? {
        guard let urlString, !urlString.isEmpty else {
            return urlString
        }
        let key = urlString + "|" + quality.rawValue
            + "|" + (kind == .backdrop ? "b" : "p")
        lock.lock()
        let hit = cache[key]
        lock.unlock()
        if let hit { return hit.isEmpty ? nil : hit }
        let upgraded = ArtworkURL.upgraded(
            urlString, quality: quality, kind: kind)
        lock.lock()
        if cache.count > 3000 { cache.removeAll() }
        cache[key] = upgraded ?? ""
        lock.unlock()
        return upgraded
    }
}

/// Clearlogo title artwork on the SHARED logo cache
/// (build 44, item 2): LogoArtwork's one resolved URL
/// (TMDB w780 / Metahub medium) + one decode size, the
/// same key the detail warm and the player use, so a
/// logo warmed on any surface renders everywhere with
/// no second download. The body seeds synchronously
/// from the memory cache — a warm logo shows on the
/// first frame instead of flashing the fallback title
/// text while an async load notices the hit (the old
/// Home AsyncImage had its own unshared cache, and
/// every surface started from nil). Fallback shows
/// while loading, and permanently when there is no
/// logo URL or the load fails.
struct SharedClearLogoView<Fallback: View>: View {
    let logoURLString: String?
    let title: String
    var maxWidth: CGFloat = 820
    var maxHeight: CGFloat = 190
    var alignment: Alignment = .leading
    var shadowRadius: CGFloat = 14
    var shadowY: CGFloat = 4
    @ViewBuilder var fallback: () -> Fallback

    @State private var image: UIImage?
    @State private var loadedURL: String?
    @State private var failedURL: String?

    var body: some View {
        let resolved = LogoArtwork.resolvedURL(logoURLString)
        // Sync seed first, async result second: both are
        // fenced to the CURRENT url, so a recycled view
        // never shows the previous title's logo.
        let shown = resolved.flatMap { url -> UIImage? in
            if loadedURL == url, let image { return image }
            return LogoArtwork.cachedImage(
                logoURLString: url)
        }
        Group {
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: maxWidth,
                           maxHeight: maxHeight,
                           alignment: alignment)
                    .shadow(color: .black.opacity(0.55),
                            radius: shadowRadius,
                            y: shadowY)
                    .accessibilityLabel(title)
            } else {
                fallback()
            }
        }
        .task(id: resolved) {
            guard let resolved, failedURL != resolved
            else { return }
            if LogoArtwork.cachedImage(
                logoURLString: resolved) != nil {
                return
            }
            let loaded = await LogoArtwork.image(
                logoURLString: resolved,
                priority: .visible)
            guard !Task.isCancelled else { return }
            if let loaded {
                image = loaded
                loadedURL = resolved
            } else {
                // Keep the fallback; do not retry this
                // URL on every render (the cache
                // negative-caches it anyway). A later
                // player load bypasses that negative
                // cache at .playerLogo priority.
                failedURL = resolved
                if loadedURL == resolved { image = nil }
            }
        }
    }
}

struct PosterImage: View {
    @EnvironmentObject private var store: AppStore
    let urlString: String?
    var title: String = ""
    var kind: ArtworkKind = .poster
    /// Second-chance artwork when the primary is nil/broken.
    var fallbackURLString: String? = nil
    /// Further candidates after the fallback, in order
    /// (build 46 poster chain: add-on poster -> TMDB
    /// poster -> backdrop -> TMDB backdrop). Candidates
    /// may be inserted asynchronously (TMDB lookup);
    /// artwork already on screen stays up while the
    /// better candidate loads — no placeholder flash.
    var additionalFallbackURLStrings: [String] = []
    /// Detail page forces max quality regardless of poster setting.
    var qualityOverride: PosterQuality? = nil
    /// Decode cap (longest side, px). Callers pass ~2x tile size;
    /// full-screen backdrops pass 3840.
    var maxPixelSize: CGFloat = 900
    /// False for an overlay layer crossfading over artwork that is
    /// already on screen (focused-poster morph): the opaque
    /// placeholder must not cover the poster underneath while the
    /// backdrop loads, and total failure just leaves the poster.
    var showsPlaceholder: Bool = true
    /// False holds the load (morph backdrop layer stays mounted
    /// for a smooth width animation but must not download until
    /// its card is focused). Flipping back to false keeps any
    /// already-loaded image for the fade-out / next focus.
    var loadsArtwork: Bool = true
    /// .fill (default) covers the frame, cropping
    /// overflow — poster cards always fill (build 46:
    /// .fit letterboxed a landscape image in a portrait
    /// card with black bars). .fit remains only for
    /// whole-artwork surfaces (detail backdrop, logos).
    var contentMode: ContentMode = .fill
    /// Focal anchor for .fill overflow (round 10 banner):
    /// .top keeps heads/faces in frame and crops the
    /// bottom instead of centre-cropping both. Only
    /// matters when the artwork aspect differs from the
    /// frame; exact-aspect art is never cropped.
    var imageAlignment: Alignment = .center
    /// Primary candidate failed its first load attempt
    /// (build 46): PosterCard starts its TMDB artwork
    /// lookup from here when the add-on poster URL is
    /// present but broken. Fires once per candidate set.
    var onPrimaryFailed: (() -> Void)? = nil

    @State private var image: UIImage?
    /// Task key the current `image` belongs to, so a recycled cell
    /// never shows the previous title's artwork.
    @State private var loadedKey: String?
    /// Candidate URL the current `image` came from: when
    /// a better candidate is inserted ahead of it (TMDB
    /// poster arriving after the backdrop showed), the
    /// image stays on screen instead of flashing the
    /// placeholder while the new candidate loads.
    @State private var loadedURL: String?

    private var quality: PosterQuality {
        qualityOverride ?? store.settings.posterQuality
    }

    /// Upgraded candidate URLs, primary first, de-duplicated.
    /// The upgrade is regex work; memoised because every
    /// visible poster's body re-runs on each focus move and
    /// re-running six regex replacements per poster was
    /// left/right-arrow lag.
    private var candidates: [String] {
        var seen = Set<String>()
        let raw: [String?] = [urlString, fallbackURLString]
            + additionalFallbackURLStrings.map { Optional($0) }
        return raw
            .compactMap {
                ArtworkURLMemo.upgraded($0, quality: quality,
                                        kind: kind)
            }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var taskKey: String {
        // Same coarse bucket ArtworkImageCache uses (round UP
        // to 200px): truncating here split one cached bitmap
        // across two task keys and reloaded it for nothing.
        candidates.joined(separator: "|")
            + "#\(max(1, Int((maxPixelSize / 200).rounded(.up))))"
    }

    var body: some View {
        // Artwork on screen for the current candidate set,
        // or for a candidate still in the set after a
        // better one was inserted ahead of it (build 46).
        let shownImage: UIImage? =
            loadedKey == taskKey
            || loadedURL.map({ candidates.contains($0) })
                == true
            ? image : nil
        return ZStack(alignment: imageAlignment) {
            // Placeholder only until artwork lands; dropping
            // it once artwork shows saves overdraw.
            if showsPlaceholder, shownImage == nil {
                placeholder
            }
            if let shownImage {
                Image(uiImage: shownImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        // Artwork fades in over the placeholder (or, for the morph
        // overlay, over the poster) instead of popping.
        .animation(.easeInOut(duration: 0.25), value: loadedKey)
        // loadsArtwork is part of the task id so flipping it on
        // starts the held load; flipping it off re-runs load(),
        // which returns without touching the loaded image.
        .task(id: taskKey + (loadsArtwork ? "|load" : "|hold")) {
            await load()
        }
        .accessibilityLabel(title)
    }

    @MainActor
    private func load() async {
        guard loadsArtwork else { return }
        let key = taskKey
        let urls = candidates
        guard !urls.isEmpty else {
            if taskKey == key {
                image = nil
                loadedKey = nil
                loadedURL = nil
            }
            onPrimaryFailed?()
            return
        }
        let cap = min(max(maxPixelSize, 200), 3840)
        func publish(_ loaded: UIImage, url: String) -> Bool {
            guard !Task.isCancelled, taskKey == key
            else { return false }
            image = loaded
            loadedKey = key
            loadedURL = url
            return true
        }
        // Best cached candidate first: a cached FALLBACK
        // is only an interim picture — the old code
        // returned it as final and never fetched the
        // primary, so a poster that once fell back stayed
        // on the wrong/low artwork for the whole mount.
        // Only candidates AHEAD of the one showing are
        // still owed a fetch.
        var showingIndex: Int?
        for (index, url) in urls.enumerated() {
            if let cached = ArtworkImageCache.shared
                .cachedImage(urlString: url,
                             maxPixelSize: cap) {
                if publish(cached, url: url) {
                    if index == 0 { return }
                    showingIndex = index
                }
                break
            }
        }
        // Candidates in order; then bounded retries of
        // the ones ahead of whatever is showing (or of
        // all when nothing showed) so a transient
        // failure / negative-cache window does not pin
        // the placeholder or a fallback forever while
        // the cell stays on screen. Lazy cells cancel
        // this task when they scroll away.
        let retryDelays: [UInt64] = [
            0, 15_000_000_000, 45_000_000_000,
            120_000_000_000, 180_000_000_000,
        ]
        for (attempt, delay) in retryDelays.enumerated() {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, taskKey == key
                else { return }
            }
            let order = showingIndex.map {
                Array(0..<$0)
            } ?? Array(urls.indices)
            for index in order {
                let url = urls[index]
                let loaded = await ArtworkImageCache.shared
                    .image(urlString: url, maxPixelSize: cap)
                guard !Task.isCancelled, taskKey == key
                else { return }
                if let loaded {
                    if publish(loaded, url: url) {
                        if index == 0 { return }
                        showingIndex = index
                    }
                    // First success this attempt is the
                    // best available now; later (worse)
                    // candidates must not overwrite it.
                    break
                }
                if index == 0, attempt == 0 {
                    // Add-on poster present but broken:
                    // let the card start its TMDB lookup
                    // while the backdrop covers meanwhile.
                    onPrimaryFailed?()
                }
            }
        }
        if showingIndex == nil, taskKey == key,
           !Task.isCancelled {
            image = nil
            loadedKey = nil
            loadedURL = nil
        }
    }

    /// Dark gradient + title. Shown while loading and when every
    /// candidate failed — never blank white, no sparkle glyphs.
    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color.white.opacity(0.10),
                         Color.black,
                         Color.black],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 12) {
                Image(systemName: "film")
                    .font(.system(size: 40))
                    .foregroundColor(store.palette.secondaryText.opacity(0.8))
                if !title.isEmpty {
                    Text(title)
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.captionSize))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .foregroundColor(store.palette.secondaryText)
                        .padding(.horizontal, 10)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One poster card honoring poster shape/size and badge settings.
///
/// Poster only (round 10, item 2): NO title under the poster
/// anywhere — home rows, browse grids and platform pages all
/// show the poster alone. The round-9 forced titles under
/// Home posters (and the `showPosterTitle` setting path) are
/// removed at the card itself so no call site can bring them
/// back; `showsTitleBelow`/`titleBelowSubtitle` stay only for
/// call-site compatibility and are ignored. Year/duration
/// badges still follow their settings (default off).
///
/// Focused poster: focus only scales it (button style)
/// and lights the snowy-glass border/glow (item 8).
/// Artwork ALWAYS fills the card frame, cropped
/// (build 46, item 4: aspect-fit letterboxed a
/// landscape image in a portrait card with black
/// top/bottom bars). Build 42: while the
/// focus preview plays, the card EXPANDS WIDE (animated
/// width, height unchanged) and the trailer plays muted
/// inside the expanded rect, like the reference clip;
/// moving focus collapses it and stops playback.
/// `morphsOnFocus` is kept for call-site compatibility.
struct PosterCard: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let meta: MetaPreview
    /// True in poster rows: widen to landscape while focused.
    var morphsOnFocus: Bool = false
    /// Kept for call-site compatibility; ignored since
    /// round 10 (poster only, see the type doc above).
    var showsTitleBelow: Bool? = nil
    /// Kept for call-site compatibility; ignored since
    /// round 10 (poster only, see the type doc above).
    var titleBelowSubtitle: String? = nil
    /// Artwork shape override (item 8: home rows are
    /// portrait even when the global poster shape is
    /// landscape). Nil follows `settings.posterShape`.
    var shapeOverride: PosterShape? = nil
    /// Card width override (build 46, item 7): search
    /// results fit exactly three across beside the
    /// keyboard, slightly under the row card width.
    var widthOverride: CGFloat? = nil
    /// Build 48: fired when the trailer preview expands
    /// the card, so the owning row can scroll it fully
    /// into view when it opens near a screen edge
    /// instead of clipping (Rakan: no advancing two
    /// titles to see the whole preview).
    var onPreviewExpanded: (() -> Void)? = nil
    /// Build 64: أكمل المشاهدة cards (the CW «أعمال أكثر»
    /// grid) get a long-press menu of EXACTLY two items —
    /// «حذف العمل» and «صفحة العمل» — instead of the
    /// generic قائمتي menu every other poster keeps.
    var continueWatchingMenu: Bool = false
    /// «صفحة العمل» target for the CW menu above.
    var onOpenDetail: (() -> Void)? = nil
    /// Fired after «حذف العمل» hides this title, so the
    /// owning grid can drop the cell and move focus to a
    /// neighbour instead of stranding it on a dead card.
    var onContinueRemoved: ((MetaPreview) -> Void)? = nil

    /// Height of the title block under the poster, so
    /// callers overlaying the card's bottom edge (Home
    /// continue-watching progress bar) can offset by the
    /// real value instead of hardcoding 76 × textScale.
    /// Includes the 12pt VStack spacing above the title.
    /// Zero when no title shows.
    static func titleBlockHeight(
        settings: CustomizationSettings,
        showsTitle: Bool,
        hasSubtitle: Bool = false) -> CGFloat {
        guard showsTitle else { return 0 }
        var height = 12 + 76 * min(settings.textScale, 1.6)
        if hasSubtitle {
            height += 4 + 34 * min(settings.textScale, 1.6)
        }
        return height
    }
    /// Muted focus-preview state. Focus rests 0.6 s
    /// before any fetch, then for `trailerPreviewDelay`,
    /// then the trailer (add-on direct link, official
    /// full trailer first, else iTunes 30-second preview
    /// — see DiscoveryService.directTrailer; build 43
    /// deleted YouTube extraction) plays muted inside
    /// the expanded card. `focusPreviewMode` decides what
    /// plays: shortClips (default) loops a ~20 s segment
    /// from ~25% in, trailers plays it full from the
    /// start, off never previews. Moving focus cancels
    /// the timer, collapses the card and stops playback.
    @State private var previewTrailer: AddonStream?
    @State private var previewTask: Task<Void, Never>?
    /// TMDB artwork fallback (build 46, item 6), fenced
    /// to the title it was fetched for so a recycled
    /// card never shows the previous title's poster.
    /// `artworkFallbackKey` is set only when the lookup
    /// SETTLES (hit or miss) for that title.
    @State private var tmdbPosterURL: String?
    @State private var tmdbBackdropURL: String?
    @State private var artworkFallbackKey: String?
    @State private var artworkLookupKey: String?
    @State private var artworkTask: Task<Void, Never>?

    /// Round 10 (item 2): never a title under the poster,
    /// whatever the call site or the old setting says. The
    /// title block below therefore never renders; it is
    /// kept only so the card geometry code stays untouched.
    private var showPosterTitle: Bool { false }

    private var effectiveShape: PosterShape {
        shapeOverride ?? store.settings.posterShape
    }
    private var baseWidth: CGFloat {
        if let widthOverride { return widthOverride }
        let portrait = WamdaMetrics.portraitWidth(store.settings)
        return effectiveShape == .landscape
            ? portrait * 1.5 : portrait
    }
    private var height: CGFloat {
        baseWidth / effectiveShape.aspectRatio
    }
    /// Expanded while the preview plays: landscape width
    /// (16:9 of the unchanged height), capped at 2.4x the
    /// base width so a large portrait card cannot swallow
    /// the row; already-landscape cards don't grow.
    private var isExpanded: Bool {
        isFocused && previewTrailer != nil
            && store.settings.focusPreviewMode != .off
    }
    private var expandedWidth: CGFloat {
        max(baseWidth, min(height * 16 / 9, baseWidth * 2.4))
    }
    private var currentWidth: CGFloat {
        isExpanded ? expandedWidth : baseWidth
    }
    private var artworkMaxPixelSize: CGFloat {
        max(baseWidth, height) * 2
    }
    private var hasAddonPoster: Bool {
        !(meta.poster?.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty ?? true)
    }
    /// Artwork candidate chain (build 46, item 6):
    /// portrait — add-on poster -> TMDB poster ->
    /// backdrop -> TMDB backdrop -> placeholder last.
    /// Landscape/expanded — backdrop chain first for
    /// the wide rect, posters after (fill-cropped).
    /// TMDB entries count only once settled for THIS
    /// title, so a recycled card cannot leak artwork.
    private var artworkChain: [String?] {
        let settled = artworkFallbackKey
            == meta.typeScopedID
        let tmdbPoster = settled ? tmdbPosterURL : nil
        let tmdbBackdrop = settled ? tmdbBackdropURL : nil
        if effectiveShape == .landscape || isExpanded {
            return [meta.background, tmdbBackdrop,
                    meta.poster, tmdbPoster]
        }
        return [meta.poster, tmdbPoster,
                meta.background, tmdbBackdrop]
    }
    /// No icon+name placeholder flash while the TMDB
    /// fallback for a poster-less title is still
    /// loading (build 46): the plain dark card (or the
    /// backdrop, when there is one) shows instead, and
    /// the placeholder appears only once the whole
    /// chain has settled with nothing.
    private var artworkPlaceholderDeferred: Bool {
        !hasAddonPoster
            && artworkFallbackKey != meta.typeScopedID
    }
    /// Per-theme card treatment: Glass cards get a brighter
    /// glass edge and soft lift, OLED cards stay flat on true
    /// black, Cinematic cards sit in a deeper warm shadow.
    private var cardBorderOpacity: Double {
        switch store.palette.theme {
        case .glass: return 0.22
        case .oledBlack: return 0.06
        case .cinematic: return 0.12
        case .dark: return 0.10
        }
    }
    private var cardShadowOpacity: Double {
        switch store.palette.theme {
        case .glass: return 0.35
        case .oledBlack: return 0.25
        case .cinematic: return 0.60
        case .dark: return 0.45
        }
    }
    private var cardShadowRadius: CGFloat {
        switch store.palette.theme {
        case .glass: return 22
        case .oledBlack: return 8
        case .cinematic: return 18
        case .dark: return 16
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                // Poster layer: always mounted, so the morph has
                // artwork at every width and unfocusing never
                // flashes a placeholder.
                PosterImage(
                    urlString: artworkChain.first ?? nil,
                    title: meta.name,
                    fallbackURLString: artworkChain
                        .dropFirst().first ?? nil,
                    additionalFallbackURLStrings:
                        artworkChain.dropFirst(2)
                            .compactMap { $0 },
                    maxPixelSize: artworkMaxPixelSize,
                    showsPlaceholder:
                        !artworkPlaceholderDeferred,
                    // ALWAYS fill the frame, cropped —
                    // rest, expanded trailer state, rows
                    // and grids (build 46, item 4). The
                    // old rest-state .fit letterboxed a
                    // landscape image in the portrait
                    // card (black top/bottom bars).
                    contentMode: .fill,
                    onPrimaryFailed: {
                        scheduleArtworkFallback()
                    }
                )
                .frame(width: currentWidth, height: height)
                // Trailer preview fills the same poster rect
                // (geometry/focus ring unchanged); the outer
                // clipShape rounds its corners with the card.
                if isFocused, let trailer = previewTrailer,
                   store.settings.focusPreviewMode != .off,
                   let url = trailer.url
                    .flatMap(URL.init(string:)) {
                    FocusTrailerPreviewView(
                        url: url,
                        headers: trailer.requestHeaders,
                        mode: store.settings.focusPreviewMode,
                        onFailure: {
                            if previewTrailer?.url
                                == trailer.url {
                                stopTrailerPreview()
                            }
                        })
                        .frame(width: currentWidth,
                               height: height)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    VStack {
                        Spacer(minLength: 0)
                        HStack {
                            Label(
                                store.settings.focusPreviewMode
                                    == .shortClips
                                    ? store.tr("مقطع قصير",
                                               "Short Clip")
                                    : store.tr("إعلان", "Trailer"),
                                systemImage: "speaker.wave.2.fill")
                                .font(WamdaTypography.font(
                                    store.settings,
                                    size: WamdaMetrics.captionSize,
                                    weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.black
                                    .opacity(0.65))
                                .cornerRadius(10)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(12)
                    .frame(width: currentWidth,
                           height: height)
                    .allowsHitTesting(false)
                }
            }
            // Black behind the fill-cropped artwork while
            // it loads (and while the TMDB fallback for a
            // poster-less title is pending).
            .background(Color.black)
            .frame(width: currentWidth, height: height)
            .clipShape(RoundedRectangle(
                cornerRadius: store.palette.cardCornerRadius,
                style: .continuous))
            // Focus shine: a soft light sheen sweeps across
            // the focused poster (see PosterShineSweep).
            .overlay {
                if isFocused && !reduceMotion {
                    PosterShineSweep(width: currentWidth,
                                     height: height,
                                     cornerRadius: store.palette.cardCornerRadius)
                }
            }
            // Unfocused edge only, and it now also hides
            // while focused (build 45): the focused cursor
            // (ring + scale) is drawn by the ONE button
            // style on this card's actual bounds — poster
            // style and Home's scale style both ring the
            // label rect, which IS the expanded rect while
            // the preview plays. The card used to draw a
            // second expanded ring of its own on top of
            // the button ring (plus this edge underneath),
            // which read as stacked/stuck borders around
            // the widened video. One border, on the wide
            // rect, from the button style alone. Clip,
            // shine and badges above are all framed by
            // currentWidth, so they expand with it.
            .overlay(
                RoundedRectangle(
                    cornerRadius: store.palette.cardCornerRadius,
                    style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(
                            isFocused ? 0 : cardBorderOpacity),
                        lineWidth: 1))
            .overlay(alignment: .topLeading) {
                badges
                    .padding(10)
            }
            .shadow(color: .black.opacity(cardShadowOpacity),
                    radius: cardShadowRadius, y: 8)
            if showPosterTitle {
                // Complete titles: wrap to two lines, never clip a
                // word in half; fixed two-line height keeps rows even.
                // Height math lives in `titleBlockHeight` so
                // bottom-edge overlays stay aligned (item 8).
                VStack(alignment: .leading, spacing: 4) {
                    Text(meta.name)
                        .font(WamdaTypography.font(
                            store.settings, size: WamdaMetrics.bodySize, weight: .semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .foregroundColor(store.palette.primaryText)
                        .frame(width: baseWidth,
                               height: 76 * min(store.settings.textScale, 1.6),
                               alignment: .topLeading)
                    if let titleBelowSubtitle,
                       !titleBelowSubtitle.isEmpty {
                        Text(titleBelowSubtitle)
                            .font(WamdaTypography.font(
                                store.settings,
                                size: WamdaMetrics.captionSize))
                            .lineLimit(1)
                            .foregroundColor(
                                store.palette.secondaryText)
                            .frame(width: baseWidth,
                                   height: 34 * min(
                                       store.settings.textScale,
                                       1.6),
                                   alignment: .topLeading)
                    }
                }
            }
        }
        // Build 45: the card's LAYOUT size is explicitly
        // the current (possibly expanded) rect, so in a
        // horizontal row the widened card pushes its
        // neighbours aside with the row's own spacing
        // instead of painting over them, and the button
        // style's ring (label bounds) lands exactly on
        // the expanded border. In fixed-column grids the
        // column cannot grow, so there the expanded card
        // still overlaps its neighbours briefly — zIndex
        // keeps it (and its ring) on top, and collapsing
        // on focus-move restores the grid untouched.
        .frame(width: currentWidth, height: height,
               alignment: .topLeading)
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .accessibilityLabel(meta.name)
        // Expansion animates the frame width in place;
        // focus geometry follows the animated frame.
        // Build 45: ONE duration (0.4) for the card, the
        // preview appearing and the neighbours being
        // pushed — mismatched curves (0.45 card / 0.35
        // neighbours / 0.2 collapse) made borders and
        // neighbours drift apart mid-expansion.
        // Build 64: raised to match the cell-level zIndex
        // the rows/grids now apply to the focused
        // Button/NavigationLink itself — THIS zIndex is
        // inside the button label, so on its own it never
        // lifted the card above a neighbouring cell
        // (stack order is decided by direct children).
        .zIndex(isExpanded ? 10 : 0)
        .animation(reduceMotion ? nil
                   : .easeInOut(duration: 0.4),
                   value: isExpanded)
        // Report this poster's global frame so the قائمتي
        // add/remove animation can start from the actual card.
        // ONLY while focused: a GeometryReader on every poster
        // in every row churned layout on fast remote movement
        // and froze scrolling (item 17). The fly animation
        // always starts from the focused poster (long-press)
        // or the detail/hero artwork, which report separately.
        .background {
            if isFocused {
                PosterFrameReporter(metaID: meta.id)
            }
        }
        // Long-press / menu on any poster: قائمتي add/remove.
        // Build 64: أكمل المشاهدة cards instead show ONLY
        // «حذف العمل» / «صفحة العمل» (both native menu
        // items, remote-reachable); no قائمتي toggle there.
        .contextMenu {
            if continueWatchingMenu {
                Button(role: .destructive) {
                    store.hideFromContinueWatching(
                        type: meta.type, metaID: meta.id)
                    onContinueRemoved?(meta)
                } label: {
                    Label(store.tr("حذف العمل",
                                   "Remove Title"),
                          systemImage: "trash")
                }
                if let onOpenDetail {
                    Button {
                        onOpenDetail()
                    } label: {
                        Label(store.tr("صفحة العمل",
                                       "Title Page"),
                              systemImage: "info.circle")
                    }
                }
            } else {
            if store.isInContinueWatching(type: meta.type,
                                          metaID: meta.id) {
                Button(role: .destructive) {
                    store.hideFromContinueWatching(type: meta.type,
                                                   metaID: meta.id)
                } label: {
                    Label(store.tr("إزالة من أكمل المشاهدة",
                                   "Remove from Continue Watching"),
                          systemImage: "eye.slash")
                }
            }
            Button {
                // Carry background/overview/genres too: the
                // stored item is قائمتي's only metadata until
                // TMDB enrichment, and dropping them here
                // left list items story-less (round 8).
                store.toggleMyList(MediaCollection.Item(
                    metaID: meta.id, type: meta.type, name: meta.name,
                    poster: meta.poster, year: meta.year?.value,
                    rating: meta.imdbRating?.value,
                    background: meta.background,
                    overview: meta.description,
                    genres: meta.genres,
                    imdbID: meta.resolvedIMDbID))
            } label: {
                Label(
                    store.isInMyList(metaID: meta.id)
                        ? store.tr("إزالة من قائمتي",
                                   "Remove from My List")
                        : store.tr("أضف لقائمتي", "Add to My List"),
                    systemImage: store.isInMyList(metaID: meta.id)
                        ? "bookmark.slash" : "bookmark")
            }
            }
        }
        // Trailer preview dwell: focus landing starts the
        // timer, focus leaving (or the card disappearing /
        // being reused for another title) cancels it and
        // stops playback immediately.
        .onChange(of: isFocused) { _, focused in
            if focused {
                scheduleTrailerPreview()
            } else {
                stopTrailerPreview()
            }
        }
        .onChange(of: meta.typeScopedID) { _, _ in
            stopTrailerPreview()
            artworkTask?.cancel()
            artworkTask = nil
            artworkLookupKey = nil
            if isFocused { scheduleTrailerPreview() }
        }
        // Poster-less title: start the TMDB artwork
        // lookup on appear (build 46, item 6) instead of
        // settling on the placeholder. Present-but-broken
        // posters start it from onPrimaryFailed. The
        // service caches hits 24 h / misses 5 min, and
        // the settled key stops repeat lookups per card.
        .task(id: meta.typeScopedID) {
            if !hasAddonPoster {
                await lookupArtworkFallback()
            }
        }
        .onChange(of: store.settings.trailerPreviewDelay) {
            _, _ in
            stopTrailerPreview()
            if isFocused { scheduleTrailerPreview() }
        }
        .onChange(of: store.settings.focusPreviewMode) {
            _, _ in
            stopTrailerPreview()
            if isFocused { scheduleTrailerPreview() }
        }
        .onDisappear {
            stopTrailerPreview()
            artworkTask?.cancel()
            artworkTask = nil
        }
    }

    /// TMDB artwork lookup for this exact title, once
    /// per mount (service-side cache across mounts).
    @MainActor
    private func lookupArtworkFallback() async {
        let key = meta.typeScopedID
        guard artworkFallbackKey != key,
              artworkLookupKey != key else { return }
        artworkLookupKey = key
        let found = await DiscoveryService
            .tmdbArtworkFallback(for: meta)
        guard !Task.isCancelled,
              meta.typeScopedID == key else {
            if artworkLookupKey == key {
                artworkLookupKey = nil
            }
            return
        }
        tmdbPosterURL = found.poster
        tmdbBackdropURL = found.backdrop
        artworkFallbackKey = key
        artworkLookupKey = nil
    }

    private func scheduleArtworkFallback() {
        let key = meta.typeScopedID
        guard artworkFallbackKey != key,
              artworkLookupKey != key else { return }
        artworkTask?.cancel()
        artworkTask = Task { @MainActor in
            guard meta.typeScopedID == key else { return }
            await lookupArtworkFallback()
        }
    }

    /// Wait the configured delay with focus resting on this
    /// exact poster, then play its direct trailer muted.
    /// The lookup starts after a short rest (fast remote
    /// sweeps across a row must not fan out meta fetches
    /// for every poster passed) and runs during the
    /// remaining wait, so playback begins at the delay.
    private func scheduleTrailerPreview() {
        previewTask?.cancel()
        previewTrailer = nil
        // Build 48: preview starts after 3 seconds of
        // resting on the title (Rakan fixed it at 3),
        // whatever the legacy delay setting holds; the
        // mode setting still turns previews off.
        guard store.settings.focusPreviewMode != .off
        else { return }
        let delay: TimeInterval = 3
        let target = meta
        previewTask = Task { @MainActor in
            let rest = min(0.6, delay)
            try? await Task.sleep(
                nanoseconds: UInt64(rest * 1_000_000_000))
            guard !Task.isCancelled, isFocused,
                  meta.typeScopedID == target.typeScopedID
            else { return }
            async let fetched = DiscoveryService.directTrailer(
                for: target, store: store)
            if delay > rest {
                try? await Task.sleep(nanoseconds: UInt64(
                    (delay - rest) * 1_000_000_000))
            }
            guard !Task.isCancelled, isFocused,
                  meta.typeScopedID == target.typeScopedID,
                  let trailer = await fetched,
                  DiscoveryService.isDirectTrailer(trailer)
            else { return }
            guard !Task.isCancelled, isFocused,
                  meta.typeScopedID == target.typeScopedID
            else { return }
            withAnimation(.easeInOut(duration: 0.4)) {
                previewTrailer = trailer
            }
            // Row auto-scrolls the expanded card fully
            // into view (edge clipping fix).
            onPreviewExpanded?()
        }
    }

    private func stopTrailerPreview() {
        previewTask?.cancel()
        previewTask = nil
        if previewTrailer != nil {
            withAnimation(.easeInOut(duration: 0.4)) {
                previewTrailer = nil
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 8) {
            if store.settings.showYearBadge, let year = meta.displayYear {
                badge(year)
            }
            if store.settings.showDurationBadge, let runtime = meta.runtime {
                badge(runtime)
            }
            // Quality badge: catalog previews rarely carry quality; the
            // setting is honored on the detail page's stream list instead.
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(WamdaTypography.displayFont(
                store.settings, size: WamdaMetrics.captionSize, weight: .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 16)
            .frame(minHeight: WamdaMetrics.chipMinHeight)
            .background(Color.black.opacity(0.65))
            .cornerRadius(12)
    }
}

/// Subtle gloss sweep for the focused poster: a soft diagonal
/// sheen crosses the artwork once when focus lands, then repeats
/// every few seconds while focus rests. Purely decorative —
/// hit-testing off, clipped to the poster shape, and the caller
/// suppresses it entirely under Reduce Motion. Only the focused
/// card mounts it, so rows pay nothing for unfocused posters.
private struct PosterShineSweep: View {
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
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius,
                                        style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task { await sweepLoop() }
    }

    /// Sweep, rest, repeat while focused; the task is
    /// cancelled when focus leaves (view unmounts).
    @MainActor
    private func sweepLoop() async {
        while !Task.isCancelled {
            swept = false
            withAnimation(.easeInOut(duration: 0.9)) {
                swept = true
            }
            try? await Task.sleep(
                nanoseconds: 4_200_000_000)
        }
    }
}

/// A horizontal scrolling row of posters (one home/catalog row).
struct PosterRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset
    let title: String
    let items: [MetaPreview]
    /// Optional focus callback (Home poster-focus preview).
    var onFocusItem: ((MetaPreview?) -> Void)? = nil
    /// Optional external focus target on the FIRST poster, so a
    /// banner above the row can hand focus down explicitly
    /// (its move commands are intercepted for title switching).
    var firstItemFocus: FocusState<Bool>.Binding? = nil
    /// Item to refocus when the row reappears (returning from a
    /// detail page restores scroll/focus instead of jumping to
    /// the banner — Rakan 2026-12-22). Type-scoped
    /// (`MetaPreview.typeScopedID`); a bare id from older call
    /// sites still matches its first title.
    var restoreFocusID: String? = nil
    /// This row's identity + the row the restore target was
    /// focused in. The same title appears in several rows;
    /// without the row scope every matching row claimed
    /// restore focus on appear and the last one won.
    var rowID: String? = nil
    var restoreRowID: String? = nil
    @FocusState private var focusedID: String?

    init(title: String, items: [MetaPreview],
         onFocusItem: ((MetaPreview?) -> Void)? = nil,
         firstItemFocus: FocusState<Bool>.Binding? = nil,
         restoreFocusID: String? = nil,
         rowID: String? = nil,
         restoreRowID: String? = nil) {
        self.title = title
        // Stable, unique IDs: add-on catalogs sometimes repeat a
        // title; duplicate ForEach IDs cause disappearing cells and
        // focus jumps, so de-duplicate once here (not in body).
        // Type-scoped: a movie and series sharing an id are two
        // titles, not duplicates.
        self.items = items.deduplicatedByTypeScopedID()
        self.onFocusItem = onFocusItem
        self.firstItemFocus = firstItemFocus
        self.restoreFocusID = restoreFocusID
        self.rowID = rowID
        self.restoreRowID = restoreRowID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 8, height: 44)
                Text(title)
                    .font(WamdaTypography.font(
                        store.settings, size: WamdaMetrics.rowTitleSize, weight: .bold))
                    .foregroundColor(store.palette.primaryText)
                    // Full row titles: wrap to two lines / scale
                    // instead of clipping («TMDB Trending» was cut).
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(WamdaTypography.font(
                            store.settings, size: 24,
                            weight: .semibold))
                        .foregroundColor(store.palette.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 18)
                        .frame(minHeight: WamdaMetrics.chipMinHeight)
                        .frostedGlass(cornerRadius: 16)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, WamdaMetrics.sideMargin
                     + leadingChromeInset)
            .padding(.trailing, WamdaMetrics.sideMargin)

            if items.isEmpty {
                Text(store.tr("لا يوجد محتوى بعد", "Nothing here yet"))
                    .font(WamdaTypography.font(
                        store.settings, size: WamdaMetrics.bodySize))
                    .foregroundColor(store.palette.secondaryText)
                    .padding(.leading, WamdaMetrics.sideMargin
                             + leadingChromeInset)
                    .padding(.trailing, WamdaMetrics.sideMargin)
                    .padding(.bottom, 8)
            } else {
                // Build 64: whole-platform Arabic RTL — the
                // row follows the UI language direction, so
                // in Arabic the first poster sits at the
                // physical right and the rest run
                // right-to-left (Left = next, Right =
                // previous, matching the drawn order).
                // defaultScrollAnchor(.leading) pins the
                // initial scroll position to the leading
                // edge (physical right in RTL) — the old
                // forced-LTR row existed because the RTL
                // ScrollView anchored off-screen without it.
                // scrollClipDisabled keeps the focused /
                // trailer-expanded card (scale overflow)
                // from being clipped by the row bounds; the
                // cell-level zIndex below paints it fully
                // above its neighbours.
                ScrollViewReader { rowProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: WamdaMetrics.itemSpacing) {
                        ForEach(items,
                                id: \.typeScopedID) { meta in
                            if meta.typeScopedID
                                == items.first?.typeScopedID,
                               let firstItemFocus {
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta,
                                           showsTitleBelow: false,
                                           onPreviewExpanded: {
                                               withAnimation(.easeInOut(duration: 0.4)) {
                                                   rowProxy.scrollTo(meta.typeScopedID, anchor: .center)
                                               }
                                           })
                                }
                                .buttonStyle(
                                    WamdaPosterFocusButtonStyle())
                                .focused(firstItemFocus)
                                .id(meta.typeScopedID)
                                // Build 64: zIndex on the
                                // direct LazyHStack child —
                                // the expanded trailer card
                                // paints above neighbours.
                                .zIndex(firstItemFocus?
                                            .wrappedValue == true
                                        ? 10 : 0)
                            } else {
                                NavigationLink(value: meta) {
                                    PosterCard(meta: meta,
                                           showsTitleBelow: false,
                                           onPreviewExpanded: {
                                               withAnimation(.easeInOut(duration: 0.4)) {
                                                   rowProxy.scrollTo(meta.typeScopedID, anchor: .center)
                                               }
                                           })
                                }
                                .buttonStyle(
                                    WamdaPosterFocusButtonStyle())
                                .focused($focusedID,
                                         equals: meta.typeScopedID)
                                .id(meta.typeScopedID)
                                .zIndex(focusedID
                                            == meta.typeScopedID
                                        ? 10 : 0)
                            }
                        }
                    }
                    // Build 64: the row runs in the UI
                    // direction, so the overlay sidebar
                    // clearance is simply on the leading
                    // end (physical right in Arabic).
                    .padding(.leading, WamdaMetrics.sideMargin
                             + leadingChromeInset)
                    .padding(.trailing,
                             WamdaMetrics.sideMargin)
                    // Room for the glass glow + subtle scale so the
                    // focused poster is never clipped by the row.
                    .padding(.vertical, 16)
                }
                }
                .environment(\.layoutDirection,
                             store.settings.language
                                .layoutDirection)
                .defaultScrollAnchor(.leading)
                .scrollClipDisabled()
                .frame(maxWidth: .infinity)
                .focusSection()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focusedID) { _, newValue in
            onFocusItem?(items.first {
                $0.typeScopedID == newValue
            })
            prefetchArtwork(around: newValue)
        }
        .onChange(of: firstItemFocus?.wrappedValue) { _, focused in
            // The first poster binds the caller's Bool (banner
            // move-down / screen default focus), not focusedID,
            // so report it through the same callback + prefetch
            // path as every other poster; otherwise returning
            // from its detail page lost restoration.
            if focused == true, let first = items.first {
                onFocusItem?(first)
                prefetchArtwork(around: first.typeScopedID)
            }
        }
        .onAppear {
            // Restore: only the row the title was focused in
            // claims focus (row scope above), and tvOS scrolls
            // it into view.
            guard restoreRowID == nil
                    || restoreRowID == rowID,
                  let restoreFocusID,
                  let target = items.first(where: {
                      $0.typeScopedID == restoreFocusID
                          || $0.id == restoreFocusID
                  }) else { return }
            if target.typeScopedID
                == items.first?.typeScopedID,
               let firstItemFocus {
                firstItemFocus.wrappedValue = true
            } else {
                focusedID = target.typeScopedID
            }
        }
    }

    /// Warm the artwork cache for the next few posters so fast
    /// remote movement lands on decoded images instead of
    /// placeholders (item 17). The cache de-duplicates in-flight
    /// requests and caps its size, so this is fire-and-forget.
    private func prefetchArtwork(around focusedID: String?) {
        guard let focusedID,
              let index = items.firstIndex(where: {
                  $0.typeScopedID == focusedID
              }) else { return }
        let quality = store.settings.posterQuality
        let landscape = store.settings.posterShape == .landscape
        let cap = max(WamdaMetrics.posterWidth(store.settings),
                      WamdaMetrics.posterHeight(store.settings)) * 2
        for meta in items[index..<min(index + 4, items.count)] {
            let raw = landscape
                ? (meta.background ?? meta.poster) : meta.poster
            guard let url = ArtworkURL.upgraded(
                raw, quality: quality,
                kind: landscape ? .backdrop : .poster),
                  !url.isEmpty else { continue }
            Task.detached(priority: .utility) {
                _ = await ArtworkImageCache.shared.image(
                    urlString: url, maxPixelSize: cap)
            }
        }
    }
}

/// Full-screen empty state with a call to action (used before any add-on
/// is installed — the app ships empty by design).
struct EmptyStateView: View {
    @EnvironmentObject private var store: AppStore
    var symbol: String = "film"
    let title: String
    let message: String
    /// Optional call to action. An empty screen with nothing
    /// focusable strands the remote (focus falls to nil and
    /// arrows do nothing), so screens that can offer a way
    /// out pass one; it claims focus on appear like the
    /// first poster of a non-empty screen does.
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @FocusState private var actionFocused: Bool

    var body: some View {
        VStack(spacing: 28) {
            Image(systemName: symbol)
                .font(.system(size: 72))
                .foregroundColor(store.palette.secondaryText)
            Text(title)
                .font(WamdaTypography.displayFont(
                    store.settings, size: 44, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)
            Text(message)
                .font(WamdaTypography.font(store.settings,
                                           size: 27))
                .multilineTextAlignment(.center)
                .foregroundColor(store.palette.secondaryText)
                .frame(maxWidth: 900)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 38)
                        .padding(.vertical, 16)
                        .background(store.palette.surface)
                        .cornerRadius(16)
                }
                .buttonStyle(WamdaFocusButtonStyle(
                    cornerRadius: 16, scale: 1.06))
                .focused($actionFocused)
            }
        }
        .onAppear {
            if action != nil {
                Task { @MainActor in actionFocused = true }
            }
        }
        .padding(60)
        .background(
            RoundedRectangle(
                cornerRadius: store.palette.cardCornerRadius + 10,
                style: .continuous)
                .fill(store.palette.theme == .oledBlack
                      ? AnyShapeStyle(store.palette.surface)
                      : AnyShapeStyle(
                        .ultraThinMaterial.opacity(
                            store.palette.theme == .glass
                                ? 0.75 : 0.55)))
                .overlay(
                    RoundedRectangle(
                        cornerRadius: store.palette
                            .cardCornerRadius + 10,
                        style: .continuous)
                        .stroke(Color.white.opacity(
                            store.palette.theme == .glass
                                ? 0.20 : 0.08),
                                lineWidth: 1)))
        .padding(.horizontal, WamdaMetrics.sideMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }
}

// MARK: - Clock (glassy rounded capsule outline)
//
// Positioning/locale-side logic lives in RootView.

struct ClockCapsuleView: View {
    @EnvironmentObject private var store: AppStore
    /// Build 45: size multiplier for the small clock
    /// under the top-bar profile picture. Default 1 is
    /// byte-for-byte the old capsule (screensaver and
    /// the sidebar/minimal placements are unchanged);
    /// only font/padding/height scale — the glass fill
    /// and gold→white border are identical at any size.
    var sizeScale: CGFloat = 1

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(context.date, format: .dateTime.hour().minute())
                .font(WamdaTypography.displayFont(
                    store.settings, size: 30 * sizeScale,
                    weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 28 * sizeScale)
                .frame(minHeight: WamdaMetrics.chipMinHeight
                       * sizeScale)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial.opacity(0.72)))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(
                            // «شاهد الآن» border: warm
                            // gold → white gradient.
                            LinearGradient(
                                colors: [
                                    Color(red: 233 / 255,
                                          green: 196 / 255,
                                          blue: 106 / 255)
                                        .opacity(0.85),
                                    Color.white.opacity(0.75)],
                                startPoint: .leading,
                                endPoint: .trailing),
                            lineWidth: 1.5))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        }
        .environment(\.locale, Locale(
            identifier: store.settings.language == .arabic
                ? "ar" : "en"))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Ratings chips (Origin-style compact labeled boxes)
//
// Used by Home hero and DetailView.

struct RatingsChipsRow: View {
    @EnvironmentObject private var store: AppStore
    let ratings: [TitleRating]

    init(ratings: [TitleRating]) {
        // Duplicate sources collided in ForEach (id = source)
        // and drew the same chip twice.
        var seen = Set<TitleRating.Source>()
        self.ratings = ratings.filter {
            seen.insert($0.source).inserted
        }
    }

    /// TMDB + Trakt render as ONE split capsule (Rakan,
    /// 2026-12-26, option 10) in place of their coloured
    /// dots, at the exact spot the first of the two sat in
    /// the row — position unchanged. Single rating = single
    /// fully-rounded half; none = nothing.
    private var tmdbRating: TitleRating? {
        ratings.first { $0.source == .tmdb }
    }
    private var traktRating: TitleRating? {
        ratings.first { $0.source == .trakt }
    }
    private var firstSplitSource: TitleRating.Source? {
        ratings.first {
            $0.source == .tmdb || $0.source == .trakt
        }?.source
    }

    @ViewBuilder
    private var splitCapsule: some View {
        if tmdbRating != nil || traktRating != nil {
            HStack(spacing: 0) {
                if let tmdbRating {
                    Text("TMDB \(tmdbRating.display)")
                        .foregroundColor(Color(
                            red: 3 / 255, green: 37 / 255,
                            blue: 65 / 255))
                        .padding(.horizontal, 22)
                        .frame(minHeight: 72)
                        .background(LinearGradient(
                            colors: [
                                Color(red: 1 / 255,
                                      green: 180 / 255,
                                      blue: 228 / 255),
                                Color(red: 144 / 255,
                                      green: 206 / 255,
                                      blue: 161 / 255)],
                            startPoint: .leading,
                            endPoint: .trailing))
                }
                if let traktRating {
                    Text("Trakt \(traktRating.display)")
                        .foregroundColor(.white)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 72)
                        .background(Color(
                            red: 237 / 255, green: 28 / 255,
                            blue: 36 / 255))
                }
            }
            .font(WamdaTypography.displayFont(
                store.settings, size: 28, weight: .bold))
            .lineLimit(1)
            .fixedSize()
            .clipShape(Capsule(style: .continuous))
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityElement(children: .combine)
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            ForEach(ratings) { rating in
              if rating.source == .tmdb
                    || rating.source == .trakt {
                if rating.source == firstSplitSource {
                    splitCapsule
                }
              } else {
                HStack(spacing: 10) {
                    if rating.source == .imdb {
                        Image(systemName: "star.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(
                                IMDbStarRating.imdbYellow)
                    } else if rating.source == .rottenTomatoes {
                        // Tomato mark instead of the red dot:
                        // red fruit with a green leaf on top.
                        ZStack(alignment: .top) {
                            Circle()
                                .fill(Color(red: 0.98, green: 0.20,
                                            blue: 0.16))
                                .frame(width: 26, height: 26)
                                .offset(y: 5)
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 15,
                                              weight: .bold))
                                .foregroundColor(
                                    Color(red: 0.20, green: 0.75,
                                          blue: 0.30))
                                .rotationEffect(.degrees(-25))
                        }
                        .frame(width: 30, height: 32)
                        .accessibilityHidden(true)
                    } else {
                        Circle()
                            .fill(dotColor(rating.source))
                            .frame(width: 14, height: 14)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rating.display)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 28,
                                weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .fixedSize()
                        Text(rating.source.label)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: WamdaMetrics.captionSize,
                                weight: .semibold))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(minHeight: 72)
                .background(
                    RoundedRectangle(cornerRadius: 16,
                                     style: .continuous)
                        .fill(.ultraThinMaterial.opacity(0.85)))
                .overlay(
                    RoundedRectangle(cornerRadius: 14,
                                     style: .continuous)
                        .stroke(Color.white.opacity(0.16),
                                lineWidth: 1))
              }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// Brand colour per source; IMDb renders as a yellow star.
    private func dotColor(_ source: TitleRating.Source) -> Color {
        switch source {
        case .imdb: return Color(red: 0.96, green: 0.78, blue: 0.07)
        case .rottenTomatoes: return Color(red: 0.98, green: 0.20, blue: 0.16)
        case .metacritic: return Color(red: 0.20, green: 0.80, blue: 0.35)
        case .trakt: return Color(red: 0.93, green: 0.11, blue: 0.14)
        case .tmdb: return Color(red: 0.05, green: 0.71, blue: 0.85)
        }
    }
}

// MARK: - Screensaver (posters from the user's add-on catalogs)
//
// Presented by RootView's fullScreenCover. Artwork comes from
// catalog items already loaded on Home /
// Discover (`store.homeCatalogItems`), then My List; only when
// nothing eligible has loaded yet does it fall back to a plain
// gradient. Pool is filtered to real titles with proper
// backdrops at highest quality (item 13, see ScreensaverPool).

struct ScreensaverPostersView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    var onExit: () -> Void
    @State private var index = 0
    /// Slide underneath during a crossfade; removed once the
    /// incoming slide has fully faded in.
    @State private var previousIndex: Int?
    @FocusState private var focused: Bool
    /// Cached: rebuilding slides scanned the catalog pool +
    /// My List on every body pass and every advance tick.
    @State private var slides: [Slide] = []

    private struct Slide: Identifiable, Equatable {
        var id: String
        var name: String
        var year: String?
        var artwork: String?
    }

    private func refreshSlides() {
        // Item 13: real titles with proper backdrops only
        // (ScreensaverPool). Preferred slides (metadata
        // signal present) form the rotation; eligible-but-
        // sparse items only fill in when the preferred pool
        // is too small to rotate, so a sparse catalog shows
        // real sparse titles instead of nothing — utility
        // entries fail the hard rules in both tiers and can
        // never appear. Backdrop only, never the portrait
        // poster stretched full-screen.
        var seen = Set<String>()
        var preferred: [Slide] = []
        var fallback: [Slide] = []
        for item in store.homeCatalogItems {
            guard ScreensaverPool.isEligible(item),
                  seen.insert(item.typeScopedID).inserted
            else { continue }
            let slide = Slide(
                id: item.typeScopedID, name: item.name,
                year: item.displayYear,
                artwork: item.background)
            if ScreensaverPool.isPreferred(item) {
                preferred.append(slide)
            } else {
                fallback.append(slide)
            }
        }
        for item in store.myListItems {
            guard ScreensaverPool.isEligible(item) else {
                continue
            }
            let key = item.type.lowercased()
                + "|" + item.metaID
            guard seen.insert(key).inserted else { continue }
            let slide = Slide(
                id: key, name: item.name,
                year: item.year.map(String.init),
                artwork: item.background)
            if ScreensaverPool.isPreferred(item) {
                preferred.append(slide)
            } else {
                fallback.append(slide)
            }
        }
        let result = preferred.count
            >= ScreensaverPool.minimumPreferredSlides
            ? preferred : preferred + fallback
        let fresh = Array(result.prefix(30))
        // Full compare: a richer backdrop for a known id
        // (enrichment landing mid-screensaver) must replace
        // the stale slide, not just new ids.
        if fresh != slides {
            slides = fresh
            if index >= fresh.count { index = 0 }
            previousIndex = nil
        }
    }

    private func slideAt(_ position: Int) -> Slide? {
        guard !slides.isEmpty else { return nil }
        let count = slides.count
        return slides[((position % count) + count) % count]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if slides.isEmpty {
                // Nothing loaded yet: quiet gradient + name, no icon.
                LinearGradient(
                    colors: [Color.white.opacity(0.06),
                             Color.black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
                    .ignoresSafeArea()
                VStack(spacing: 20) {
                    WamdaLogoView(size: 72)
                    ClockCapsuleView()
                }
            } else if let slide = slideAt(index) {
                // True crossfade: the outgoing slide stays
                // mounted underneath while the incoming one
                // (preloaded before the switch, see advanceLoop)
                // fades in over it. The old single layer swapped
                // identity and showed its placeholder/blank
                // until the new backdrop downloaded — a hard
                // cut, not a fade.
                if let previousIndex,
                   let previous = slideAt(previousIndex),
                   previous.id != slide.id {
                    slideArtwork(previous)
                }
                slideArtwork(slide)
                    .id(slide.id)
                    .transition(.opacity)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.78)],
                    startPoint: .center, endPoint: .bottom)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                VStack {
                    Spacer()
                    HStack(alignment: .bottom, spacing: WamdaMetrics.itemSpacing) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(slide.name)
                                .font(WamdaTypography.displayFont(
                                    store.settings, size: 52,
                                    weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                            if let year = slide.year {
                                Text(year)
                                    .font(WamdaTypography.font(
                                        store.settings, size: 30))
                                    .foregroundColor(
                                        .white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        ClockCapsuleView()
                    }
                    .padding(.horizontal, WamdaMetrics.sideMargin)
                    .padding(.bottom, WamdaMetrics.verticalMargin)
                }
                .id(slide.id)
                .transition(.opacity)
                .allowsHitTesting(false)
            }
            // Invisible full-screen focus target: any press exits.
            Button("") { onExit() }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.0))
                .focusEffectDisabled()
                .opacity(0.01)
                .focused($focused)
        }
        .animation(reduceMotion
                   ? .easeInOut(duration: 0.3)
                   : .easeInOut(duration: 1.8),
                   value: index)
        .onAppear {
            refreshSlides()
            focused = true
        }
        // Full pool, not ids only: richer artwork/metadata
        // for a known id must refresh its slide too.
        .onChange(of: store.homeCatalogItems) { _, _ in
            refreshSlides()
        }
        .onChange(of: store.activeProfileID) { _, _ in
            refreshSlides()
        }
        .onExitCommand { onExit() }
        .onMoveCommand { _ in onExit() }
        .onPlayPauseCommand { onExit() }
        .task { await advanceLoop() }
    }

    private func slideArtwork(_ slide: Slide) -> some View {
        // Item 13 quality: highest backdrop variant
        // (TMDB original via ArtworkURL.highestBackdrop,
        // applied by PosterImage's .uhd4k upgrade) decoded
        // at 3840 like the detail backdrop — the old 2560
        // cap softened 4K backdrops full-screen. Preload in
        // advanceLoop uses the same URL + size bucket.
        PosterImage(urlString: ArtworkURL.highestBackdrop(
                        slide.artwork),
                    title: slide.name, kind: .backdrop,
                    qualityOverride: .uhd4k,
                    maxPixelSize: 3840,
                    // No opaque placeholder: during the
                    // crossfade the previous slide shows
                    // through until this one has loaded.
                    showsPlaceholder: false)
            .ignoresSafeArea()
    }

    @MainActor
    private func advanceLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, slides.count > 1,
                  let next = slideAt(index + 1) else {
                continue
            }
            // Preload the incoming backdrop BEFORE switching,
            // so the fade starts from a decoded image instead
            // of fading in a placeholder.
            if let url = ArtworkURL.highestBackdrop(
                next.artwork) {
                _ = await ArtworkImageCache.shared.image(
                    urlString: url, maxPixelSize: 3840)
            }
            guard !Task.isCancelled else { return }
            previousIndex = index
            withAnimation(reduceMotion
                          ? .easeInOut(duration: 0.3)
                          : .easeInOut(duration: 1.8)) {
                index += 1
            }
            // Drop the outgoing layer once the fade lands.
            let landedIndex = index
            try? await Task.sleep(
                nanoseconds: reduceMotion
                    ? 350_000_000 : 1_900_000_000)
            if index == landedIndex {
                previousIndex = nil
            }
        }
    }
}

// MARK: - قائمتي fly animation (add flies to nav, remove fades)
//
// Adding to قائمتي (detail button, poster long-press, home hero)
// sends a poster thumbnail flying from the source poster to the
// قائمتي nav item, which pulses on arrival. Removal is a subtle
// fade/shrink in place — no flight, no pulse. The overlay is
// mounted by RootView above the NavigationStack, so it plays
// over pushed detail pages too.
// Fully non-blocking: hit-testing off, no focusable content, and
// the underlying toggle has already applied before it starts.
//
// Frames: sources and the nav item report their global frames
// into AppStore from layout (plain storage, read at toggle
// time). This avoids anchorPreference plumbing through the
// NavigationStack, which does not reliably propagate anchors
// from pushed pages back to the root chrome.

/// Reports the global frame of the view it backgrounds as the
/// source poster for `metaID`. Attach via `.background(...)`.
struct PosterFrameReporter: View {
    @EnvironmentObject private var store: AppStore
    let metaID: String
    /// Last reported frame: the global frame changes on every
    /// scroll frame, and writing the store each time was
    /// per-frame work for a value only read at toggle time.
    @State private var lastReported: CGRect?

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    report(proxy.frame(in: .global),
                           force: true)
                }
                .onChange(of: proxy.frame(in: .global)) {
                    _, frame in
                    report(frame, force: false)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func report(_ frame: CGRect, force: Bool) {
        guard frame.width > 0, frame.height > 0 else { return }
        if !force, let lastReported,
           abs(frame.minX - lastReported.minX) < 6,
           abs(frame.minY - lastReported.minY) < 6,
           abs(frame.width - lastReported.width) < 2 {
            return
        }
        lastReported = frame
        store.notePosterFrame(metaID: metaID, frame: frame)
    }
}

/// Reports the global frame of the قائمتي nav item (the flight
/// target), whichever chrome style is active. Attach via
/// `.background(...)` on that one nav button in RootView.
struct MyListNavFrameReporter: View {
    @EnvironmentObject private var store: AppStore
    @State private var lastReported: CGRect?

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    report(proxy.frame(in: .global),
                           force: true)
                }
                .onChange(of: proxy.frame(in: .global)) {
                    _, frame in
                    report(frame, force: false)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func report(_ frame: CGRect, force: Bool) {
        guard frame.width > 0, frame.height > 0 else { return }
        if !force, let lastReported,
           abs(frame.minX - lastReported.minX) < 6,
           abs(frame.minY - lastReported.minY) < 6,
           abs(frame.width - lastReported.width) < 2 {
            return
        }
        lastReported = frame
        store.noteMyListNavFrame(frame)
    }
}

/// Full-screen, non-blocking overlay that plays the current
/// `store.myListFlight` event, if any.
struct MyListFlightOverlay: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        // GeometryReader only while a flight is playing: the
        // always-mounted full-screen reader re-laid-out with
        // every root update for an overlay that is almost
        // always empty.
        Group {
            if let event = store.myListFlight {
                GeometryReader { geo in
                    MyListFlightThumbnail(
                        event: event,
                        screenSize: geo.size,
                        target: targetPoint(in: geo.size))
                        .id(event.id)
                }
            } else {
                Color.clear
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Centre of the قائمتي nav item as last reported; before
    /// any report (or if chrome never laid out) fall back to the
    /// leading top corner, which is where the sidebar / minimal
    /// bar puts قائمتي — physical right in Arabic (RTL).
    private func targetPoint(in size: CGSize) -> CGPoint {
        if let frame = store.myListNavFrame {
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        return CGPoint(x: isRTL ? size.width - 120 : 120, y: 110)
    }
}

/// One flight/fade, keyed by event ID so a rapid second toggle
/// replaces (and cancels) the first instead of stacking.
private struct MyListFlightThumbnail: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let event: MyListFlightEvent
    let screenSize: CGSize
    let target: CGPoint

    @State private var center: CGPoint?
    @State private var scale: CGFloat = 1
    @State private var opacity: Double = 0

    private var startCenter: CGPoint {
        if let from = event.from {
            return CGPoint(x: from.midX, y: from.midY)
        }
        return CGPoint(x: screenSize.width / 2,
                       y: screenSize.height / 2)
    }

    /// Thumbnail size (item 6, lightened): deliberately
    /// small — a big decoded poster + shadow + rotation was
    /// the lag. Half the old clamp, no rotation, one cheap
    /// shadow, shorter flight.
    private var thumbSize: CGSize {
        let width = min(max((event.from?.width ?? 220) * 0.55,
                            90), 150)
        return CGSize(width: width, height: width * 1.5)
    }

    var body: some View {
        PosterImage(urlString: event.poster, title: event.title,
                    maxPixelSize: 300,
                    contentMode: .fill)
            .frame(width: thumbSize.width,
                   height: thumbSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 12,
                                        style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12,
                                 style: .continuous)
                    .stroke(Color.white.opacity(0.35),
                            lineWidth: 1))
            .shadow(color: .black.opacity(0.4),
                    radius: 6, y: 3)
            .scaleEffect(scale)
            .opacity(opacity)
            .position(center ?? startCenter)
        .task { await run() }
    }

    @MainActor
    private func run() async {
        if event.adding {
            if reduceMotion {
                // No flight: just the arrival pulse at قائمتي.
                await pulse()
            } else {
                center = startCenter
                opacity = 1
                // Straight into the flight (no pop phase):
                // 0.45 s total, fading at the end.
                withAnimation(.easeInOut(duration: 0.45)) {
                    center = target
                    scale = 0.22
                }
                withAnimation(.easeIn(duration: 0.18).delay(0.30)) {
                    opacity = 0
                }
                try? await Task.sleep(nanoseconds: 450_000_000)
                if !Task.isCancelled {
                    await pulse()
                }
            }
        } else {
            // Removal: subtle fade/shrink where the poster is.
            center = startCenter
            opacity = 0.95
            let duration = reduceMotion ? 0.15 : 0.30
            withAnimation(.easeOut(duration: duration)) {
                scale = 0.92
                opacity = 0
            }
            try? await Task.sleep(
                nanoseconds: UInt64(duration * 1_000_000_000))
        }
        finish()
    }

    /// Clear the event on EVERY exit, cancellation included:
    /// a cancelled flight used to leave the stale event in
    /// the store, mounted invisibly and replaying whenever
    /// the overlay remounted. A newer event (rapid second
    /// toggle) is never cleared by the older flight.
    @MainActor
    private func finish() {
        if store.myListFlight?.id == event.id {
            store.myListFlight = nil
        }
    }

    /// Arrival pulse: the قائمتي nav item itself pulses via
    /// `myListPulseCount` (RootView). The old expanding
    /// orange ring is gone (items 6 + 8).
    @MainActor
    private func pulse() async {
        store.myListPulseCount += 1
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}
