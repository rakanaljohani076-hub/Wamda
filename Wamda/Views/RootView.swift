import SwiftUI
import UIKit
import AVFoundation

/// Navigation sections, in EXACT bar order (RTL: first item
/// at the physical right of the pill, reading right-to-left):
/// الرئيسية، مسلسلات، أفلام، بحث، قائمتي، تقويم، إعدادات.
/// Nothing else sits in the top bar — إحصائيات was removed
/// (2026-12-22) and الإضافات lives in Settings (a shortcut
/// remains only in the sidebar/minimal styles). Discover
/// (اكتشف), Library (مكتبتي) and the old stats section are
/// gone; legacy requests for them land on Home. مسلسلات /
/// أفلام are real sections (CatalogTypeView below): every
/// bare-loadable series/movie catalog from the enabled
/// add-ons, as poster rows opening the normal detail page.
enum AppSection: String, CaseIterable, Identifiable {
    case home, series, movies, search, myList, calendar, settings
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .series: return "tv"
        case .movies: return "film"
        case .search: return "magnifyingglass"
        case .myList: return "bookmark"
        case .calendar: return "calendar"
        case .settings: return "gearshape"
        }
    }

    @MainActor
    func title(_ store: AppStore) -> String {
        switch self {
        case .home: return store.tr("الرئيسية", "Home")
        case .series: return store.tr("مسلسلات", "Series")
        case .movies: return store.tr("أفلام", "Movies")
        case .search: return store.tr("بحث", "Search")
        case .myList: return store.tr("قائمتي", "My List")
        case .calendar: return store.tr("تقويم", "Calendar")
        case .settings: return store.tr("إعدادات", "Settings")
        }
    }
}

extension Notification.Name {
    /// RootView asks Home to take focus on its banner (splash
    /// finished on Home). Home claims it immediately when a
    /// banner is loaded, otherwise as soon as one appears.
    static let wamdaFocusHomeBanner =
        Notification.Name("wamda.focusHomeBanner")
    /// Home took focus (banner/poster/…): RootView resigns
    /// chrome focus so exactly ONE FocusState is non-nil.
    static let wamdaHomeClaimedFocus =
        Notification.Name("wamda.homeClaimedFocus")
    /// Chrome (or the launch profile picker) took focus:
    /// Home resigns its focus state. Two simultaneously
    /// non-nil FocusStates were the stuck-indicator bug:
    /// the engine moved, then the stale state snapped
    /// focus back to الرئيسية / the banner.
    static let wamdaResignHomeFocus =
        Notification.Name("wamda.resignHomeFocus")
    /// A title/detail page appeared / disappeared. DetailView
    /// posts these ITSELF, so the clock hides no matter which
    /// navigationDestination pushed it (Root, Home's platform
    /// page, Browse's pick page, similar titles, person
    /// works…) — a wrapper on Root's destination alone missed
    /// every destination registered inside a child view.
    static let wamdaDetailPageAppeared =
        Notification.Name("wamda.detailPageAppeared")
    static let wamdaDetailPageDisappeared =
        Notification.Name("wamda.detailPageDisappeared")
    /// Build 50: vertical hold step. Posted synchronously
    /// by the hold observer; a screen with SwiftUI focus
    /// state (Home rows, grids) steps its own focus to
    /// the next/previous row and marks the box handled,
    /// which forces lazy rows to instantiate. Unhandled
    /// falls back to the geometric step.
    static let wamdaHoldVerticalStep =
        Notification.Name("wamda.holdVerticalStep")
}


/// Synchronous payload for wamdaHoldVerticalStep.
final class HoldVerticalStepBox {
    let direction: Int  // +1 down, -1 up
    var handled = false
    init(direction: Int) { self.direction = direction }
}

/// In-app crash breadcrumbs (2026-12-23, Rakan's request):
/// the last steps before an abnormal exit are persisted
/// synchronously (tiny UserDefaults keys, flushed with
/// synchronize() so they survive a crash) and shown in an
/// alert on the next launch. A clean background/exit clears
/// the running flag, so the alert only appears after a real
/// crash/kill while active. This replaces guessing at the
/// Settings/Add-ons exit: the final step names where it died.
enum CrashBreadcrumb {
    private static let runningKey = "wamda.crash.running"
    private static let stepsKey = "wamda.crash.steps"
    private static let versionKey = "wamda.crash.version"

    /// Call once at launch. Returns the previous run's steps
    /// if it ended abnormally, then starts a fresh trail.
    static func beginLaunch() -> String? {
        let defaults = UserDefaults.standard
        var report: String?
        if defaults.bool(forKey: runningKey),
           let steps = defaults.stringArray(forKey: stepsKey),
           !steps.isEmpty {
            let version = defaults.string(forKey: versionKey)
                ?? "?"
            report = "النسخة: " + version + "\n"
                + // Newest first, short list: the alert truncates
                // long text and hid the last step before the exit.
                steps.suffix(6).reversed().joined(separator: "\n")
        }
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        defaults.set(short + " (" + build + ")",
                     forKey: versionKey)
        defaults.set(true, forKey: runningKey)
        defaults.set([stamp() + " launch"], forKey: stepsKey)
        defaults.synchronize()
        NSSetUncaughtExceptionHandler { exception in
            CrashBreadcrumb.mark(
                "EXCEPTION " + exception.name.rawValue
                + " " + (exception.reason ?? ""))
        }
        return report
    }

    /// `sync: false` for high-frequency stage marks during
    /// mount: the set still lands in UserDefaults' in-memory
    /// cache and flushes periodically / on the next synced
    /// (press/section) mark, without a synchronize() disk
    /// flush inside every mount-stage update. Tradeoff: a
    /// hard crash in the narrow window before any flush may
    /// lose the last stage mark(s); press/section marks --
    /// the ones that name where the user was -- still sync.
    static func mark(_ step: String, sync: Bool = true) {
        // Diagnostic build: always flush so no stage is lost.
        let sync = true
        let defaults = UserDefaults.standard
        var steps = defaults.stringArray(forKey: stepsKey)
            ?? []
        steps.append(stamp() + " " + step)
        if steps.count > 14 {
            steps.removeFirst(steps.count - 14)
        }
        defaults.set(steps, forKey: stepsKey)
        if sync { defaults.synchronize() }
    }

    /// Normal background/exit: not a crash, don't report.
    static func markCleanExit() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: runningKey)
        defaults.synchronize()
    }

    /// Foreground again after a clean background.
    static func markActive() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: runningKey)
        defaults.synchronize()
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }
}

/// The ONE focus treatment in the chrome and on Home:
/// frosted snowy glass blended with the theme accent — a
/// glass border whose lower edge carries the accent, a
/// theme-strength glow, and the theme's focus scale/motion.
/// (It used to hard-code white/3pt/0.18s, so theme and
/// accent changes were invisible on the cursor.) Never the
/// system white pill.
/// `scale == 1` opts out of scaling (full-screen banner,
/// whose info block scales instead of the artwork);
/// `glassBorder == false` opts out of the border where the
/// label already draws its own glass shape (nav capsules,
/// poster cards), so borders never double up.
struct WamdaScaleFocusButtonStyle: ButtonStyle {
    var scale: CGFloat = 1.06
    var cornerRadius: CGFloat = 18
    var glassBorder: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        ScaleFocusBody(configuration: configuration,
                       scale: scale,
                       cornerRadius: cornerRadius,
                       glassBorder: glassBorder)
    }

    private struct ScaleFocusBody: View {
        @EnvironmentObject private var store: AppStore
        @Environment(\.isFocused) private var isFocused
        let configuration: ButtonStyleConfiguration
        let scale: CGFloat
        let cornerRadius: CGFloat
        let glassBorder: Bool

        /// Call-site scale is a floor; the theme's own focus
        /// scale (Glass breathes, OLED barely moves) wins
        /// when larger. scale == 1 still opts out (banner).
        private var focusedScale: CGFloat {
            guard scale > 1 else { return 1 }
            return min(max(scale, store.palette.focusScale),
                       1.10)
        }

        var body: some View {
            configuration.label
                .focusEffectDisabled()
                // Ring has NO fixed frame (build 45 note):
                // an unframed overlay shape takes the
                // label's actual bounds, so on Home rows
                // it expands with the trailer-preview
                // card instead of staying poster-size.
                // WamdaPosterFocusButtonStyle now matches.
                .overlay {
                    if glassBorder {
                        RoundedRectangle(
                            cornerRadius: cornerRadius,
                            style: .continuous)
                            // Build 43: inside the bounds,
                            // no coloured focus shadow.
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(
                                            isFocused ? 0.95 : 0),
                                        store.palette.focusRingColor
                                            .opacity(
                                                isFocused ? 0.85 : 0)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing),
                                lineWidth: isFocused
                                    ? store.palette.focusBorderWidth
                                    : 0)
                    }
                }
                .scaleEffect(configuration.isPressed && scale > 1
                             ? 0.98
                             : (isFocused ? focusedScale : 1))
                .animation(.easeOut(
                    duration: store.palette
                        .focusAnimationDuration),
                           value: isFocused)
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
                // Build 48: the focused (expanding trailer
                // preview) card paints ABOVE its neighbours
                // in every row/grid — قائمتي neighbours used
                // to cover the preview.
                .zIndex(isFocused ? 10 : 0)
        }
    }
}

/// Root shell: navigation chrome follows the user's customization
/// (top bar / sidebar / none), language drives RTL, theme drives
/// colors. Chrome OVERLAYS the content instead of sitting beside
/// it, so the Home hero banner is truly full-screen edge-to-edge
/// under a translucent sidebar or the glass top-bar pill.
/// Non-Home sections are inset clear of the chrome; Home insets
/// only its rows/text via `wamdaLeadingChromeInset`.
/// Screensaver idle clock. A reference box, NOT @State:
/// writing @State lastInteraction on every focus move
/// invalidated the whole RootView body (every section)
/// on each remote press — heavy with use and a direct
/// cause of cursor lag. Writes here publish nothing.
/// (Main-thread only by construction: RootView body/task.)
final class IdleTracker {
    private(set) var lastInteraction = Date()
    func note() { lastInteraction = Date() }
    var idleSeconds: TimeInterval {
        Date().timeIntervalSince(lastInteraction)
    }
}

// MARK: - Continuous hold-to-scroll (build 42)
//
// Holding a clickpad direction keeps moving focus (and so
// keeps scrolling poster rows/grids/pages) until release,
// instead of one step per press. tvOS has no public
// "repeat this move" API and no way to synthesise a press,
// so this observes the press at window level — the same
// non-consuming recognizer pattern the player already uses
// (RemotePressGestureRecognizer) — and, once the press has
// clearly become a hold (0.45 s, past the system's own
// single step), steps focus geometrically: nearest
// focusable leaf view in the held direction, handed to
// UIFocusSystem.requestFocusUpdate. SwiftUI's @FocusState
// follows the engine, and ScrollViews scroll the newly
// focused item into view, which is what reads as
// continuous scrolling.
//
// Conservative by design, so normal navigation can never
// be trapped or fought:
// - The recognizer never cancels or delays the real press;
//   the first step is always the system's own.
// - Repeating stops on release/cancel, on any other press
//   (select/menu/play-pause), when disabled (splash,
//   playback, PIN, screensaver), after 20 s (missed
//   release watchdog), or after steps that fail to move
//   focus (2 horizontal, 5 vertical — build 45, row
//   scrolls need settle time; edge of a row/page —
//   no wrap, no trap).
// - No repeating inside the player or text fields, and
//   no horizontal repeating from a full-width banner
//   (left/right there switch titles via onMoveCommand;
//   holding must not focus-jump out of it). Vertical
//   holds from the banner still step into the rows.
// - If the focused item is a full-screen hosting view
//   (no geometric item to step from), repeating is a
//   no-op rather than a random jump.
// Limitation: clickpad directional PRESS-and-hold only;
// a touch swipe-and-hold is a pan, not a press, and keeps
// the system's one-step behaviour.

/// Window-level press observer for hold-to-scroll. Stays
/// in `.possible` while an arrow is held so the matching
/// `pressesEnded`/`pressesCancelled` still reaches it,
/// then fails itself (terminal state) on release.
private final class HoldDirectionGestureRecognizer:
    UIGestureRecognizer {
    var onBegan: ((UIPress.PressType) -> Void)?
    var onEnded: ((UIPress.PressType) -> Void)?
    /// Presses currently down, so releasing one of two
    /// simultaneous directions does not fail the recognizer
    /// (and lose the second release) early.
    private var activePressCount = 0

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedPressTypes = [
            UIPress.PressType.upArrow,
            .downArrow, .leftArrow, .rightArrow,
            .select, .menu, .playPause
        ].map { NSNumber(value: $0.rawValue) }
    }

    override func pressesBegan(
        _ presses: Set<UIPress>, with event: UIPressesEvent?
    ) {
        activePressCount += presses.count
        for press in presses { onBegan?(press.type) }
    }

    override func pressesEnded(
        _ presses: Set<UIPress>, with event: UIPressesEvent?
    ) {
        for press in presses { onEnded?(press.type) }
        activePressCount -= presses.count
        if activePressCount <= 0 {
            activePressCount = 0
            state = .failed
        }
    }

    override func pressesCancelled(
        _ presses: Set<UIPress>, with event: UIPressesEvent?
    ) {
        for press in presses { onEnded?(press.type) }
        activePressCount -= presses.count
        if activePressCount <= 0 {
            activePressCount = 0
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        activePressCount = 0
    }
}

/// Build 50: optional Siri Remote touch blocker. A
/// window-level pan recognizer for indirect touches
/// only; when enabled it wins over scroll/focus swipe
/// handling and cancels the touch, so swipes do
/// nothing anywhere in the app or player. Arrow
/// presses and clickpad clicks are presses, not pans,
/// and keep working untouched.
private struct RemoteTouchBlocker: UIViewRepresentable {
    var enabled: Bool

    final class Coordinator: NSObject,
        UIGestureRecognizerDelegate {
        private var recognizer: UIPanGestureRecognizer?
        private var detached = false

        func attach(to view: UIView, enabled: Bool) {
            guard !detached, let window = view.window
            else { return }
            if recognizer == nil {
                // Build 57: a real target/action so the
                // guard actually recognises (a nil-target
                // pan never began, so touch worked whether
                // the setting was on or off).
                let pan = UIPanGestureRecognizer(
                    target: self,
                    action: #selector(guardPan(_:)))
                pan.allowedTouchTypes = [
                    NSNumber(
                        value: UITouch.TouchType
                            .indirect.rawValue)
                ]
                pan.cancelsTouchesInView = true
                pan.delegate = self
                window.addGestureRecognizer(pan)
                recognizer = pan
            }
            recognizer?.isEnabled = enabled
        }

        func detach() {
            detached = true
            if let recognizer {
                recognizer.view?
                    .removeGestureRecognizer(recognizer)
            }
            recognizer = nil
        }

        @objc func guardPan(
            _ recognizer: UIPanGestureRecognizer) {}

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith
                other: UIGestureRecognizer
        ) -> Bool { false }

        // Build 58 root cause: build 57 wired the
        // failure requirement BACKWARDS — the guard
        // required failure of the system pan, so the
        // system swipe always won and touch worked in
        // both states. The guard must win instead:
        // other pan recognizers (swipes/scrolls) are
        // required to fail by the guard, while press
        // recognizers (arrows/OK/Menu) are never made
        // to wait, so arrows stay light.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf
                other: UIGestureRecognizer
        ) -> Bool { false }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy
                other: UIGestureRecognizer
        ) -> Bool {
            other is UIPanGestureRecognizer
                && other !== gestureRecognizer
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async {
            context.coordinator.attach(
                to: view, enabled: enabled)
        }
        return view
    }

    func updateUIView(
        _ view: UIView, context: Context
    ) {
        DispatchQueue.main.async {
            context.coordinator.attach(
                to: view, enabled: enabled)
        }
    }

    static func dismantleUIView(
        _ view: UIView, coordinator: Coordinator
    ) {
        coordinator.detach()
    }
}

/// Invisible mount point that wires the hold observer to
/// the key window for as long as RootView is alive.
private struct HoldToScrollObserver: UIViewRepresentable {
    var enabled: Bool
    /// Build 43: while tonight's full-screen cover is up,
    /// hold-to-scroll steps ONLY inside the presented
    /// (tonight) tree — never into Home behind the cover.
    var confinedToPresented: Bool = false
    /// Every remote press (arrows/select/menu/play-pause),
    /// observed non-consumingly. RootView uses it to disarm
    /// the double-press-to-exit window on any press that is
    /// not Menu itself; nil for other mounts.
    var onUserPress: ((UIPress.PressType) -> Void)?

    final class Coordinator: NSObject,
        UIGestureRecognizerDelegate {
        private var enabled: Bool
        var confinedToPresented = false
        var onUserPress: ((UIPress.PressType) -> Void)?
        private var recognizer: HoldDirectionGestureRecognizer?
        private var detached = false
        private var heldDirection: UIPress.PressType?
        private var holdStartedAt: Date?
        private var repeatWork: DispatchWorkItem?
        private var unchangedSteps = 0
        /// Build 49: last view known to hold focus, so a
        /// vertical step still has a geometric origin
        /// while the focus system briefly reports nil
        /// mid-scroll (diag S1) instead of dying.
        private weak var lastFocusedView: UIView?

        init(enabled: Bool) { self.enabled = enabled }

        func setEnabled(_ enabled: Bool) {
            self.enabled = enabled
            if !enabled { stopRepeating() }
        }

        func attach(to view: UIView) {
            guard !detached, recognizer == nil,
                  let window = view.window else { return }
            let recognizer = HoldDirectionGestureRecognizer(
                target: nil, action: nil)
            recognizer.onBegan = { [weak self] type in
                self?.pressBegan(type)
            }
            recognizer.onEnded = { [weak self] type in
                self?.pressEnded(type)
            }
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            detached = true
            onUserPress = nil
            stopRepeating()
            if let recognizer {
                recognizer.view?
                    .removeGestureRecognizer(recognizer)
            }
            recognizer = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith
                other: UIGestureRecognizer
        ) -> Bool { true }

        private func pressBegan(_ type: UIPress.PressType) {
            // Reported even while repeating is disabled
            // (playback/PIN/screensaver): the exit-arm
            // disarm must not depend on hold-to-scroll.
            onUserPress?(type)
            switch type {
            case .upArrow, .downArrow, .leftArrow, .rightArrow:
                guard enabled else { return }
                heldDirection = type
                holdStartedAt = Date()
                unchangedSteps = 0
                if let focused = currentFocusedView() {
                    lastFocusedView = focused
                }
                // Past the system's own first step: only a
                // genuine hold reaches the first repeat.
                scheduleStep(after: 0.45)
            default:
                // Select/menu/play-pause end any repeat.
                stopRepeating()
            }
        }

        private func pressEnded(_ type: UIPress.PressType) {
            if type == heldDirection { stopRepeating() }
        }

        private func stopRepeating() {
            repeatWork?.cancel()
            repeatWork = nil
            heldDirection = nil
            holdStartedAt = nil
        }

        private func scheduleStep(after delay: TimeInterval) {
            repeatWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.step()
            }
            repeatWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay, execute: work)
        }

        private func step() {
            guard enabled, let direction = heldDirection,
                  let started = holdStartedAt else {
                stopRepeating()
                return
            }
            // Watchdog: a missed release must never scroll
            // forever.
            let elapsed = Date().timeIntervalSince(started)
            guard elapsed < 20 else {
                stopRepeating()
                return
            }
            // Build 50: vertical steps go through the
            // screen's own SwiftUI focus first (Home
            // rows / grids assign the next row's focus,
            // instantiating lazy rows). The build-49
            // contentOffset assist was reverted by
            // SwiftUI and the hold died after ~2 rows.
            var stepped = false
            if direction == .upArrow
                || direction == .downArrow {
                let box = HoldVerticalStepBox(
                    direction: direction == .downArrow
                        ? 1 : -1)
                NotificationCenter.default.post(
                    name: .wamdaHoldVerticalStep,
                    object: box)
                stepped = box.handled
                if stepped {
                    Self.noteDiagScroll("S0 swiftuiStep")
                }
            }
            if stepped || moveFocus(
                direction,
                confinedToPresented: confinedToPresented) {
                unchangedSteps = 0
            } else {
                unchangedSteps += 1
                // Build 45: vertical holds tolerate more
                // dead steps before giving up. A row is
                // ~480pt tall, so each vertical step
                // starts a long scroll animation; mid-
                // settle the focused item can briefly
                // read as nil (diag S1) or reject the
                // update (S10), and the old limit of 2
                // killed the hold after ~2 rows.
                // Horizontal keeps the old limit exactly.
                let isVertical = direction == .upArrow
                    || direction == .downArrow
                // Build 50: no vertical death limit —
                // keep stepping until release (watchdog
                // above bounds a missed release).
                if !isVertical && unchangedSteps >= 2 {
                    stopRepeating()
                    return
                }
            }
            // Gentle acceleration the longer it is held.
            // Vertical steps a touch slower (build 45)
            // so each row's scroll can settle before
            // the next geometric step is measured.
            let isVertical = direction == .upArrow
                || direction == .downArrow
            scheduleStep(after: isVertical
                         ? (elapsed > 1.6 ? 0.16 : 0.22)
                         : (elapsed > 1.6 ? 0.11 : 0.17))
        }

        /// Diagnostic exit code (build 44): records the
        /// last moveFocus exit reason for the «تشخيص على
        /// الشاشة» overlay, only while that toggle is on
        /// and only when the code changes (no behaviour
        /// change; the guards below are untouched).
        private static var lastDiagScrollCode = ""
        private static func noteDiagScroll(_ code: String) {
            let defaults = UserDefaults.standard
            guard defaults.bool(
                forKey: "wamdaDiagnosticsOverlay"),
                  code != lastDiagScrollCode else { return }
            lastDiagScrollCode = code
            defaults.set(code, forKey: "wamdaDiagScroll")
        }

        private func currentFocusedView() -> UIView? {
            guard let window = recognizer?.view else {
                return nil
            }
            return UIFocusSystem.focusSystem(for: window)?
                .focusedItem as? UIView
        }

        /// One geometric focus step in the held direction.
        /// Returns false when there is nowhere safe to go.
        private func moveFocus(
            _ direction: UIPress.PressType,
            confinedToPresented: Bool = false
        ) -> Bool {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            guard let window,
                  let focusSystem = UIFocusSystem
                    .focusSystem(for: window) else {
                Self.noteDiagScroll("S1 nofocus")
                return false
            }
            // Build 49: mid-scroll the focus system can
            // briefly report nil (S1); step from the last
            // known focused view instead of dying, as
            // long as it is still in this window.
            let focused: UIView
            if let current = focusSystem.focusedItem
                as? UIView {
                focused = current
                lastFocusedView = current
            } else if let last = lastFocusedView,
                      last.window === window {
                focused = last
            } else {
                Self.noteDiagScroll("S1 nofocus")
                return false
            }
            let focusedFrame = focused.convert(
                focused.bounds, to: window)
            // A full-screen focused item is a hosting/
            // container view, not a geometric item: there
            // is no reliable "from" rect, so do not guess.
            guard focusedFrame.width
                    < window.bounds.width * 0.95
                    || focusedFrame.height
                    < window.bounds.height * 0.95 else {
                Self.noteDiagScroll("S2 fullscreen")
                return false
            }
            // Banner left/right switches titles; holding
            // must not focus-jump sideways out of it.
            if direction == .leftArrow
                || direction == .rightArrow,
               focusedFrame.width > window.bounds.width * 0.7 {
                Self.noteDiagScroll("S3 bannerH")
                return false
            }
            // Never repeat inside the player or a text
            // field (arrows seek / edit there).
            var ancestor: UIView? = focused
            while let view = ancestor {
                if view is UITextField || view is UITextView
                    || String(describing: type(of: view))
                        .contains("Player") {
                    Self.noteDiagScroll("S4 playerOrText")
                    return false
                }
                ancestor = view.superview
            }
            if let presented = window.rootViewController?
                .presentedViewController,
               String(describing: type(of: presented))
                .contains("Player") {
                Self.noteDiagScroll("S5 presentedPlayer")
                return false
            }
            // Tonight confinement: the step's whole world is
            // the presented cover's view tree. Focus outside
            // it (Home behind the cover) never repeats, and
            // no candidate outside it is ever a target.
            // Build 43 hardening: ANY presented controller
            // (tonight cover, player, sheet) confines the
            // step to its own tree. Focus behind a modal
            // never repeats and is never a target, so a
            // hold can never move a screen the user cannot
            // see. (The two playback conditions and the
            // double-back disarm source are unchanged.)
            let searchRoot: UIView
            if let presented = window.rootViewController?
                    .presentedViewController?.view {
                guard focused.isDescendant(of: presented)
                else {
                    Self.noteDiagScroll("S6 focusOutsideModal")
                    return false
                }
                searchRoot = presented
            } else if confinedToPresented {
                Self.noteDiagScroll("S7 confinedNoModal")
                return false
            } else {
                searchRoot = window
            }
            var candidates: [UIView] = []
            Self.collectFocusable(in: searchRoot, into: &candidates)
            // Leaf focusables only: containers, scroll
            // views and relatives of the focused view are
            // never step targets.
            let leaves = candidates.filter { candidate in
                // Build 43: a step target inside the player
                // or a text field is never valid either
                // (arrows seek/edit there), even when the
                // focused item itself is outside them.
                var targetAncestor: UIView? = candidate
                while let view = targetAncestor {
                    if view is UITextField
                        || view is UITextView
                        || String(describing: type(of: view))
                            .contains("Player") {
                        return false
                    }
                    targetAncestor = view.superview
                }
                return candidate !== focused
                    && !(candidate is UIScrollView)
                    && !candidate.isDescendant(of: focused)
                    && !focused.isDescendant(of: candidate)
                    && !candidates.contains { other in
                        other !== candidate
                            && other.isDescendant(of: candidate)
                    }
            }
            let centre = CGPoint(x: focusedFrame.midX,
                                 y: focusedFrame.midY)
            let isVertical = direction == .upArrow
                || direction == .downArrow
            // Next items may sit just off-screen in a
            // scrolling row; far-off lazy items may not.
            // Build 45: vertical reach is much larger —
            // one row pitch is ~550-600pt (480 poster +
            // title/spacing), so the old 700 inset could
            // exclude the next row's posters entirely
            // when the focused row sat high on screen,
            // ending the hold after ~2 rows. Horizontal
            // reach is unchanged.
            let reachable = window.bounds.insetBy(
                dx: -700, dy: isVertical ? -1400 : -700)
            var scored: [(score: CGFloat, view: UIView)] = []
            for candidate in leaves {
                let frame = candidate.convert(
                    candidate.bounds, to: window)
                guard frame.intersects(reachable) else {
                    continue
                }
                let dx = frame.midX - centre.x
                let dy = frame.midY - centre.y
                let primary: CGFloat
                let cross: CGFloat
                switch direction {
                case .leftArrow:
                    primary = -dx
                    cross = Self.rangeGap(
                        focusedFrame.minY, focusedFrame.maxY,
                        frame.minY, frame.maxY)
                case .rightArrow:
                    primary = dx
                    cross = Self.rangeGap(
                        focusedFrame.minY, focusedFrame.maxY,
                        frame.minY, frame.maxY)
                case .upArrow:
                    primary = -dy
                    cross = Self.rangeGap(
                        focusedFrame.minX, focusedFrame.maxX,
                        frame.minX, frame.maxX)
                case .downArrow:
                    primary = dy
                    cross = Self.rangeGap(
                        focusedFrame.minX, focusedFrame.maxX,
                        frame.minX, frame.maxX)
                default:
                    Self.noteDiagScroll("S8 baddir")
                    return false
                }
                guard primary > 4 else { continue }
                // Build 45: never leap more than about
                // two row pitches vertically — with the
                // larger reach, an edge-of-page hold
                // must stop, not jump to a far section.
                if isVertical, primary > 1300 { continue }
                // Prefer straight-ahead neighbours; a
                // diagonal item only wins when nothing
                // aligned exists in that direction.
                // Build 45 vertical scoring also weighs
                // centre-column offset (ranges overlap
                // for any poster within one column, so
                // the gap alone could not tell aligned
                // from half-a-column off) and punishes
                // cross-axis gaps harder. Horizontal
                // scoring is byte-for-byte the old one.
                let score: CGFloat
                if isVertical {
                    let columnOffset = abs(
                        frame.midX - centre.x)
                    score = primary + cross * 3.5
                        + columnOffset * 0.35
                } else {
                    score = primary + cross * 2.5
                }
                scored.append((score: score, view: candidate))
            }
            guard !scored.isEmpty else {
                Self.noteDiagScroll("S9 nocandidate")
                return false
            }
            scored.sort { $0.score < $1.score }
            // Build 45: one rejected candidate no longer
            // ends the step vertically. Mid-scroll the
            // best geometric target is often inside a
            // focus section / lazy row that refuses the
            // update until it settles; trying the next
            // few aligned candidates keeps the hold
            // moving. Horizontal tries exactly one, as
            // before. Guards above (banner/player/text/
            // modal) already filtered every candidate.
            let attempts = isVertical
                ? Array(scored.prefix(8))
                : Array(scored.prefix(1))
            for (index, attempt) in attempts.enumerated() {
                focusSystem.requestFocusUpdate(
                    to: attempt.view)
                focusSystem.updateFocusIfNeeded()
                if let moved = focusSystem.focusedItem
                    as? UIView, moved !== focused {
                    lastFocusedView = moved
                    Self.noteDiagScroll(index == 0
                                   ? "S0 moved"
                                   : "S0 movedRetry\(index + 1)")
                    return true
                }
            }
            Self.noteDiagScroll("S10 focusRejected")
            return false
        }

        /// Gap between two ranges on the cross axis
        /// (0 when they overlap — perfectly aligned).
        private static func rangeGap(
            _ aMin: CGFloat, _ aMax: CGFloat,
            _ bMin: CGFloat, _ bMax: CGFloat
        ) -> CGFloat {
            max(0, max(aMin - bMax, bMin - aMax))
        }

        private static func collectFocusable(
            in view: UIView, into result: inout [UIView]
        ) {
            for subview in view.subviews {
                guard !subview.isHidden,
                      subview.alpha > 0.05 else { continue }
                // UIView has no `isFocusable`; focusability
                // is `canBecomeFocused` (UIFocusEnvironment).
                if subview.canBecomeFocused,
                   subview.bounds.width >= 8,
                   subview.bounds.height >= 8 {
                    result.append(subview)
                }
                collectFocusable(in: subview, into: &result)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(enabled: enabled)
        coordinator.onUserPress = onUserPress
        return coordinator
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            coordinator.attach(to: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.setEnabled(enabled)
        context.coordinator.confinedToPresented =
            confinedToPresented
        // Refresh every render: the closure captures the
        // current exitArmed value, so it can guard against
        // state writes (root invalidations) on presses
        // while nothing is armed.
        context.coordinator.onUserPress = onUserPress
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            coordinator.attach(to: uiView)
        }
    }

    static func dismantleUIView(
        _ uiView: UIView, coordinator: Coordinator
    ) {
        coordinator.detach()
    }
}

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var section: AppSection = .home
    /// Top-nav history for Menu/back (2026-12-26): back
    /// returns to the last top-nav page he was on, never
    /// dumps him on الرئيسية when he came from another
    /// section. Settings is never a back target.
    @State private var sectionHistory: [AppSection] = []
    @State private var suppressSectionHistory = false
    /// Double-press-to-exit (2026-12-26): at the true root
    /// (Home, nowhere back to go) the first Menu press only
    /// arms this and shows the hint toast; while armed the
    /// root onExitCommand handler is REMOVED (nil), so a
    /// second Menu press inside the window falls through
    /// to tvOS and exits, exactly as a single press did
    /// before. Expiry, any other press, any focus move or
    /// any section/surface change disarms (see disarmExit
    /// call sites), so the next press starts over.
    @State private var exitArmed = false
    /// Bumped on every arm; keys the expiry/focus-watch
    /// task so a stale timer can never disarm a later arm.
    @State private var exitArmNonce = 0
    /// Window-frame of the focused item when armed. The
    /// watch task polls it: a swipe moves focus without a
    /// press the observer can see, but it always moves
    /// this frame.
    @State private var exitArmedFocusFrame: CGRect = .zero
    /// مسلسلات/أفلام stay mounted once visited so back
    /// (and bar switches) restore scroll/focus state
    /// instead of rebuilding the section from scratch.
    @State private var visitedCatalogSections: Set<AppSection> = []
    @State private var showProfileSwitcher = false
    /// Explicit navigation path: pushed detail/person pages live
    /// here so the tvOS Menu button pops exactly one level instead
    /// of exiting the app.
    @State private var navPath = NavigationPath()
    // Screensaver idle tracking + auto-theme minute tick
    @State private var idle = IdleTracker()
    @State private var screensaverActive = false
    @State private var minuteTick = 0
    /// قائمتي nav highlight pulse, fired when a flown poster
    /// lands (store.myListPulseCount) — scale only, no ring.
    @State private var myListNavPulsing = false
    /// Chrome focus by item id (section raw value / "profile" /
    /// "addons"), so banner move-up and screensaver dismissal can
    /// restore focus to the CURRENT section's chrome item instead
    /// of the system default (which read as "focus jumps Home").
    @FocusState private var chromeFocus: String?
    /// Build 54: pending focus-driven section switch,
    /// debounced so sweeping the bar does not mount
    /// every page passed (same pattern as Settings
    /// sidebar preview). Resting on an item opens it.
    @State private var chromePreviewWork: DispatchWorkItem?
    /// Build 56: section opened by RESTING on the top
    /// bar (not OK). Its page must not claim focus —
    /// the cursor stays on the bar until the user
    /// presses down himself (بحث keyboard / قائمتي
    /// first title / الإعدادات first option were
    /// stealing it). Cleared on any OK press entry.
    @State private var restOpenedSection: AppSection?
    /// Home claims initial focus (hero banner) exactly once per
    /// launch; returning to Home from another section keeps
    /// focus in the chrome the user is navigating.
    @State private var homeInitialFocusClaimed = false
    /// Launch splash, shown once per launch when enabled in
    /// Appearance settings; any remote press skips it.
    @State private var splashDone = false
    /// Intro/login gate finished, but the splash layer
    /// (Tommy background + fireplace audio) stays mounted
    /// behind «من يشاهد؟» until a profile is chosen, then
    /// fades out. Home is never visible behind profiles.
    @State private var introGateDone = false
    @State private var splashOpacity: Double = 1
    /// Set when a profile is chosen and Home reveals:
    /// SplashView fades its fireplace audio out with
    /// the Tommy layer instead of cutting on removal.
    /// Dedicated state (not splashOpacity == 0) so the
    /// signal fires once, at dismissal, not whenever
    /// the animated opacity happens to land.
    @State private var splashAudioFadeOut = false
    /// Fireplace player for the profiles screen when the
    /// splash is off (splash-on keeps its own player).
    @State private var pickerFirePlayer: AVAudioPlayer?
    /// «من يشاهد؟» launch profile picker (item 20): shown
    /// once per launch, right after the splash (or at launch
    /// when the splash is off), as a centred overlay with
    /// Home visible behind it.
    @State private var showLaunchProfilePicker = false
    @State private var launchProfilePickerShown = false
    @FocusState private var launchProfileFocus: String?
    /// Build 57: default-focus scope so the engine
    /// itself lands on the far-right (first) account
    /// the moment the picker mounts — it used to park
    /// on the leftmost item, then jump right when the
    /// settle claim ran (visible flash, both intros).
    @Namespace private var launchPickerFocusScope
    /// Accounts slide in from the right and settle
    /// (approved sample C), never pop in suddenly.
    @State private var pickerSlideOffset: CGFloat = 1200
    @State private var pickerOpacity: Double = 1
    /// Accounts slide finished: only then may Home's
    /// heavy load start, so catalog fetching/layout
    /// never competes with the entrance motion
    /// (the slight lag Rakan filmed, 2026-12-26).
    @State private var pickerSlideSettled = true
    /// Home is pre-rendered but invisible (opacity 0)
    /// under the intro/picker: banner/posters lay out
    /// during the intro so revealing Home has no
    /// layout pop, yet nothing competes visually with
    /// the accounts slide. Revealed by the same long
    /// crossfade that dismisses the picker.
    @State private var homeRevealOpacity: Double = 0
    /// Picker selection needed a PIN: land on Home once the
    /// PIN sheet resolves instead of stranding focus.
    @State private var pendingHomeFocusAfterPIN = false
    /// Build 59: Home's launch landing (banner, or the
    /// settled no-banner fallback) is ready. Selecting a
    /// profile during the accounts slide used to start
    /// Home's deferred load and reveal it 1.3 s later,
    /// before the banner existed; the focus engine then
    /// parked on the first local row (Continue Watching)
    /// and scrolled there, with the banner arriving
    /// above it afterwards. Reveal waits for readiness
    /// (bounded by a watchdog) instead.
    @State private var homeLaunchReady = false
    @State private var pendingPickerDismissFocusHome: Bool?
    @State private var pickerDismissWatchdog = 0
    @State private var pendingFocusHomeAfterReveal = false
    /// Home scrolled past the banner: the top bar, logo and
    /// clock fade OUT instead of covering posters mid-scroll
    /// (they return at the top of Home, and instantly when
    /// chrome focus is claimed). Reported by HomeView from
    /// its scroll offset / focused row; the sidebar style
    /// reserves its own inset and never fades.
    @State private var homeChromeFaded = false
    @State private var crashReport: String?
    @State private var crashChecked = false
    /// «تشخيص على الشاشة» (build 44, Settings toggle,
    /// off by default): small overlay with the last
    /// continuous-scroll exit code and last trailer
    /// attempt code, for Rakan to photograph. The player
    /// reads the same toggle key for its own codes.
    @AppStorage("wamdaDiagnosticsOverlay")
    private var diagnosticsOverlay = false
    @AppStorage("wamdaDiagScroll")
    private var diagScrollCode = ""
    @AppStorage("wamdaDiagTrailer")
    private var diagTrailerCode = ""
    @AppStorage("wamdaDiagContinue")
    private var diagContinueCode = ""
    @AppStorage("wamdaDiagAwards")
    private var diagAwardsCode = ""
    /// Title/detail page on screen: the clock hides there and
    /// ONLY there. A COUNT, not a Bool: similar titles stack
    /// a second DetailView over the first, and appear/
    /// disappear order across the push/pop is not guaranteed
    /// — a Bool set false by the covered page's disappear
    /// would resurrect the clock over the page still showing.
    @State private var detailPageCount = 0
    private var detailPageVisible: Bool { detailPageCount > 0 }

    private var chromeOpacity: Double {
        section == .home && homeChromeFaded
            && chromeFocus == nil
            && store.settings.navigationStyle != .sidebar
            ? 0 : 1
    }

    /// Home is the only full-bleed banner section.
    private var isBannerSection: Bool {
        section == .home
    }

    /// Identity of everything that paints the backdrop, so a
    /// theme/accent/background change cross-fades instead of
    /// snapping (and so the change is unmistakable).
    private var themeKey: String {
        let settings = store.settings
        return "\(settings.effectiveTheme().rawValue)"
            + "|\(settings.accentHexOrDefault)"
            + "|\(settings.backgroundHex ?? "")"
            + "|\(settings.oledExtraBlack)"
            + "|\(settings.oledBlackIntensity)"
    }

    private var themeBackground: some View {
        ZStack {
            LinearGradient(
                colors: store.palette.backgroundGradient,
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
            RadialGradient(
                colors: [store.palette.accentWash, .clear],
                center: .top, startRadius: 40, endRadius: 1150)
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.35)],
                startPoint: .center, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: themeKey)
    }

    /// Sidebar width, shared by the overlay and content insets.
    /// 360 = 90 leading safe margin + nav column + 36 trailing.
    private var sidebarWidth: CGFloat { 360 }

    // Split into layered computed views: one 500-line modifier
    // chain made Swift's type-checker time out (line ~846).
    // Each layer type-checks as its own expression; behaviour
    // and modifier order are unchanged.
    private var navigationRoot: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                // Theme background, actually applied: the
                // palette gradient + accent wash. This used
                // to be hard-coded black over a black
                // ThemedBackgroundView, so every theme looked
                // identical. Dark/OLED stay near-black
                // (item 18); Glass/Cinematic/custom/OLED-
                // extra-black now visibly differ.
                themeBackground
                content
                    .padding(.leading, contentLeadingInset)
                    .padding(.top, contentTopInset)
                    .environment(\.wamdaLeadingChromeInset,
                                 bannerLeadingInset)
                // NO .focusSection() on the whole content:
                // its full-screen frame overlapped the chrome
                // section, so arrows from the nav pill were
                // captured by the content section (whose
                // remembered item was the banner under the
                // pill) and the nav indicator never moved.
                // Native geometry + the explicit banner
                // handoffs are the single focus model now.
                // Mid-scroll on Home the bar/logo fade away
                // (chromeOpacity) rather than covering the
                // posters passing underneath them.
                // Settings owns focus alone: chrome is removed
                // from the tree entirely there, not merely
                // disabled, so its focusSection cannot compete
                // during entry (entry crash). Menu exits.
                // Build 57: rest-opened Settings keeps
                // the top bar mounted and focusable, so
                // the cursor stays on «الإعدادات» until
                // he presses down into the page himself
                // (build 56 removed chrome here, which
                // dropped focus into Settings). OK entry
                // clears restOpenedSection, unmounting
                // chrome as before.
                if section != .settings
                    || restOpenedSection == .settings {
                    chrome
                        .opacity(chromeOpacity)
                        .allowsHitTesting(chromeOpacity > 0)
                        // Invisible chrome must not be a focus
                        // stop: opacity/hit-testing alone left
                        // the faded pill focusable, so arrows
                        // landed on an unseen item. Opacity is
                        // 0 only while chromeFocus is nil, so
                        // disabling never drops live focus.
                        .disabled(chromeOpacity == 0)
                        .accessibilityHidden(chromeOpacity == 0)
                        .animation(.easeInOut(duration: 0.35),
                                   value: chromeOpacity)
                }
            }
            .overlay(alignment: .top) {
                if let message = store.externalPlaybackMessage {
                    HStack(spacing: 20) {
                        Text(message)
                            .font(WamdaTypography.font(
                                store.settings, size: 27))
                            .foregroundColor(.white)
                            .lineLimit(3)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: 1200, alignment: .leading)
                    }
                    .task(id: message) {
                        // Informational only: hides itself.
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled {
                            store.externalPlaybackMessage = nil
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 18)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(16)
                    .padding(.horizontal, 90)
                    .padding(.top, 160)
                }
            }
            .navigationDestination(for: MetaPreview.self) { meta in
                // No clock wrapper here: DetailView posts
                // wamdaDetailPageAppeared/Disappeared itself,
                // covering this destination AND the ones
                // Home/Browse register internally.
                DetailView(preview: meta)
            }
            .navigationDestination(for: PersonRef.self) { person in
                PersonWorksView(person: person)
            }
            .onChange(of: store.requestedAppSection) { _, requested in
                guard let requested else { return }
                // Deferred one runloop: clearing the @Published
                // request, switching the section and assigning
                // focus synchronously inside onChange publishes
                // during the view/focus update that the press
                // started (the Settings/Add-ons entry crash).
                // The guard drops requests superseded meanwhile.
                DispatchQueue.main.async {
                    guard store.requestedAppSection == requested
                    else { return }
                    // Always clear, even for unknown values, so a
                    // stale request can never wedge future jumps.
                    // Removed sections (discover/library/
                    // stats) land Home.
                    store.requestedAppSection = nil
                    let target: AppSection
                    switch requested {
                    case "discover", "library", "stats":
                        target = .home
                    default:
                        guard let parsed =
                            AppSection(rawValue: requested)
                        else { return }
                        target = parsed
                    }
                    restOpenedSection = nil
                    section = target
                    // Single focus owner on Settings/Add-ons
                    // entry: SettingsView's sidebar claims focus
                    // (deferred, in its onAppear). The chrome
                    // must NOT also claim it here -- re-aiming
                    // chromeFocus at the settings/addons pill in
                    // the same update fought that claim. Focus
                    // stays wherever the press left it until the
                    // sidebar takes it one runloop later.
                    // Other programmatic jumps remove the pressed
                    // button, so land focus on the matching
                    // chrome item instead of dropping it.
                    if target == .settings {
                        // Resign chrome focus so Settings'
                        // sidebar is the single focus owner.
                        chromeFocus = nil
                        CrashBreadcrumb.mark(
                            "root:enter-settings")
                    } else {
                        claimChromeFocus(target.rawValue)
                    }
                }
            }
            .onChange(of: store.pendingDetail) { _, pending in
                if let pending {
                    navPath.append(pending)
                    store.pendingDetail = nil
                }
            }
            // Menu/back at section level (settings/search/etc. are
            // sections, not pushed pages): return to the last
            // top-nav page instead of exiting. At the true
            // root (Home, empty back history) the first press
            // only arms double-press-to-exit and the handler
            // then disappears, so the second press keeps its
            // system behaviour (exit) — see rootExitCommand.
            // CRITICAL: while a detail/person page is pushed
            // this handler must NOT exist — the root content
            // stays in the hierarchy under the pushed page, so
            // the same Menu press reached BOTH DetailView's
            // pop and this handler, which flipped the section
            // to الرئيسية underneath (back from a title
            // opened in مسلسلات landed on Home, filmed
            // 2026-12-26). With no root handler, the pushed
            // page pops alone and the section/scroll/focus
            // underneath are untouched. Sheets/covers (PIN,
            // profile switcher, player, «وش أشوف الليلة»)
            // are presented outside this branch, so Menu
            // there never reaches this handler either.
            .onExitCommand(perform: rootExitCommand)
            .sheet(isPresented: $showProfileSwitcher) {
                ProfileSwitcherView()
                    .environmentObject(store)
            }
            .sheet(item: Binding(
                get: { store.pinChallenge },
                set: { store.pinChallenge = $0 })) { challenge in
                AttemptLimitedPINView(challenge: challenge)
                    .environmentObject(store)
            }
        }
    }

    private var rootWithOverlays: some View {
        navigationRoot
        .opacity(homeRevealOpacity)
        // While the launch picker is up it is the ONLY focus
        // owner: the whole stack behind it is disabled (still
        // fully visible), so arrows can never wander into
        // Home/nav behind the overlay.
        .disabled(showLaunchProfilePicker)
        .onAppear {
            if !crashChecked {
                crashChecked = true
                crashReport = CrashBreadcrumb.beginLaunch()
            }
            // Trailer gate unification (build 44): a legacy
            // save can hold mode=مقاطع قصيرة (shown ON) with
            // delay=إيقاف, which silently killed every
            // preview. The mode is the on/off switch now
            // (default short clips ON; إيقاف respected), the
            // delay only the dwell — restore the default
            // dwell so shown state and behaviour agree.
            // Idempotent; the delay popup no longer offers
            // إيقاف, so this state cannot be recreated.
            if store.settings.focusPreviewMode != .off,
               store.settings.trailerPreviewDelay == .off {
                store.settings.trailerPreviewDelay
                    = .threeSeconds
                store.settings.trailerAutoplayOnFocus = true
                store.settings.posterFocusPreviewEnabled = true
            }
        }
        .onChange(of: section) { oldSection, newSection in
            // Any section change cancels a pending exit:
            // the armed window belongs to the exact root
            // state it was armed in.
            disarmExit()
            CrashBreadcrumb.mark("section:" + newSection.rawValue)
            if newSection == .series || newSection == .movies {
                visitedCatalogSections.insert(newSection)
            }
            // Remember where he came from for Menu/back.
            // Back-driven switches set the suppress flag so
            // history unwinds instead of ping-ponging.
            if suppressSectionHistory {
                suppressSectionHistory = false
                // Build 48: back is ONE step to the last
                // actual page, never a retrace of every
                // top-nav stop in reverse (Rakan filmed
                // walking the whole bar, then Menu replayed
                // his path backwards). A back-driven switch
                // consumes the single remembered page.
                sectionHistory.removeAll()
            } else if oldSection != newSection,
                      oldSection != .settings {
                // Remember ONLY the page he just left.
                sectionHistory = [oldSection]
            }
        }
        .alert(store.tr("خرج التطبيق فجأة آخر مرة",
                        "The app exited suddenly last time"),
               isPresented: Binding(
                get: {
                    // Never over the launch profile picker:
                    // alert + picker both claimed focus and
                    // the stack behind is disabled while the
                    // picker is up. The report waits until the
                    // picker has been shown and dismissed.
                    crashReport != nil
                        && (!store.settings.splashEnabled
                            || introGateDone)
                        && launchProfilePickerShown
                        && !showLaunchProfilePicker
                },
                set: { if !$0 { crashReport = nil } })) {
            Button(store.tr("حسنًا", "OK"), role: .cancel) {
                crashReport = nil
                // Alert dismissal drops focus; hand it back
                // to Home/chrome once the alert is gone.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) {
                    if section == .home {
                        focusHomeAfterLaunchPicker()
                    } else {
                        claimChromeFocus(section.rawValue)
                    }
                }
            }
        } message: {
            Text(crashReport ?? "")
        }
        .overlay(alignment: clockAlignment) {
            if store.settings.showClock, !detailPageVisible,
               !(store.cinemaModeActive && store.isPlaybackActive) {
                // minuteTick read: recompute effective theme hourly
                let _ = minuteTick
                // Build 45: top-bar style = smaller clock
                // centred UNDER the profile picture. The
                // 48pt frame matches the profile's width
                // and the capsule centres in it (over-
                // flowing both sides unclipped, whatever
                // the locale's time width), with the
                // frame's leading edge at the bar's 60pt
                // padding — exact centring, no width
                // guessing. Other styles keep the fixed
                // physical top-right corner. LTR is forced
                // inside so the digits never mirror; see
                // clockAlignment/clockHorizontalPadding/
                // clockTopPadding for the per-style math.
                clockView
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.horizontal, clockHorizontalPadding)
                    .padding(.top, clockTopPadding)
                    // Fixed overlay, never scrolls, never
                    // intercepts focus or presses (item 4).
                    // Fades with the top bar/logo mid-scroll
                    // on Home so it never covers a poster.
                    .opacity(chromeOpacity)
                    .animation(.easeInOut(duration: 0.35),
                               value: chromeOpacity)
                    .allowsHitTesting(false)
            }
        }
        // «تشخيص على الشاشة» overlay (build 44): last
        // continuous-scroll exit code + last trailer
        // attempt code, bottom-leading, tiny and
        // non-interactive so it can never steal focus.
        .overlay(alignment: .bottomLeading) {
            if diagnosticsOverlay {
                VStack(alignment: .leading, spacing: 2) {
                    Text("scroll: "
                        + (diagScrollCode.isEmpty
                            ? "-" : diagScrollCode))
                    Text("trailer: "
                        + (diagTrailerCode.isEmpty
                            ? "-" : diagTrailerCode))
                    Text("continue: "
                        + (diagContinueCode.isEmpty
                            ? "-" : diagContinueCode))
                    Text("awards: "
                        + (diagAwardsCode.isEmpty
                            ? "-" : diagAwardsCode))
                }
                .font(.system(size: 20, design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.75))
                .cornerRadius(8)
                .padding(.leading, 40)
                .padding(.bottom, 40)
                .allowsHitTesting(false)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        // Double-press-to-exit hint: small glassy capsule,
        // bottom-centre, only while armed. Hit-testing off
        // and nothing focusable inside, so it can never
        // steal focus or swallow the second Menu press.
        .overlay(alignment: .bottom) {
            if exitArmed {
                exitHintToast
                    .padding(.bottom, 64)
                    .transition(.opacity.combined(
                        with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.25), value: exitArmed)
        // DetailView announces itself from ANY entry route;
        // the count keeps the clock hidden while any stacked
        // title page remains on screen.
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaDetailPageAppeared)) { _ in
            detailPageCount += 1
            disarmExit()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaDetailPageDisappeared)) { _ in
            detailPageCount = max(0, detailPageCount - 1)
        }
        // قائمتي fly animation: above the NavigationStack so it
        // plays over pushed detail pages too; non-blocking.
        .overlay {
            MyListFlightOverlay()
        }
        .overlay {
            // Mandatory login: the intro/login gate shows
            // on every launch until signed in, even when
            // the splash animation is off in settings.
            if !splashDone,
               store.settings.splashEnabled
                   || !WamdaAuthGate.isSignedIn
                   || introGateDone {
                SplashView(
                    soundEnabled: store.settings.splashSoundEnabled,
                    audioFadeOut: splashAudioFadeOut
                ) {
                    introGateDone = true
                    idle.note()
                    // After the splash: «من يشاهد؟» over Home
                    // (item 20), once per launch. Dismissing
                    // it lands focus on the Home banner.
                    presentLaunchProfilePicker()
                }
                .ignoresSafeArea()
                .opacity(splashOpacity)
                .allowsHitTesting(!introGateDone)
            }
        }
        .overlay {
            if showLaunchProfilePicker {
                // No insertion transition: it competed
                // with the slide animation (lag).
                launchProfilePicker
            } else if !launchProfilePickerShown,
                      store.settings.splashEnabled,
                      WamdaAuthGate.isSignedIn {
                // Pre-warm (2026-12-26 lag fix): render
                // the accounts row invisibly during the
                // intro's black hold so avatar base64
                // decode, text layout and shadow setup
                // are already done long before the slide
                // at 2.8 s, instead of ~0.08 s before it.
                // Disabled + hit-testing off: it can never
                // take focus from «تخطي» or be pressed.
                launchProfileRow
                    .opacity(0)
                    .disabled(true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .offset(x: 2600)
                    .environment(\.layoutDirection,
                                 .leftToRight)
            }
        }
    }

    private var rootWithLifecycle: some View {
        rootWithOverlays
        .onAppear {
            // Splash off: the picker still shows once, at
            // launch, over Home. Guarded so a later re-appear
            // (cover dismissal) never re-presents or yanks
            // focus.
            if launchProfilePickerShown,
               !showLaunchProfilePicker {
                homeRevealOpacity = 1
            }
            // Reveal watchdog (2026-12-26): Home starts at
            // opacity 0 under the intro; if any launch path
            // ever finishes the intro without the picker
            // dismissing, Home must never stay invisible.
            if splashDone, !showLaunchProfilePicker {
                homeRevealOpacity = 1
            }
            if !store.settings.splashEnabled,
               WamdaAuthGate.isSignedIn {
                // Splash off must still complete the splash
                // gate: splashDone stayed false forever, so
                // screensaverAllowed never became true and
                // the screensaver never fired (splash-off bug).
                splashDone = true
                introGateDone = true
                if !launchProfilePickerShown {
                    presentLaunchProfilePicker()
                }
            }
        }
        .onChange(of: splashDone) { _, done in
            if done, !showLaunchProfilePicker {
                homeRevealOpacity = 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("wamda.homeLaunchReady"))) { _ in
            homeLaunchReady = true
            if let focusHome = pendingPickerDismissFocusHome {
                pendingPickerDismissFocusHome = nil
                performDismissLaunchProfilePicker(
                    focusHome: focusHome)
            }
        }
        .onChange(of: store.myListPulseCount) { _, _ in
            withAnimation(.easeOut(duration: 0.18)) {
                myListNavPulsing = true
            }
            withAnimation(.easeInOut(duration: 0.4).delay(0.18)) {
                myListNavPulsing = false
            }
        }
        .fullScreenCover(isPresented: $screensaverActive) {
            // Add-on catalog posters, not the old black+name
            // screen (items 9/10).
            ScreensaverPostersView {
                screensaverActive = false
                idle.note()
                // Focus restore: on Home, claiming the chrome
                // here stole focus from the poster/banner the
                // user left; Home's focus-loss watchdog now
                // restores that exact stop. Other sections
                // have no such owner, so land on their chrome
                // item (never the default first item).
                if section != .home {
                    claimChromeFocus(section.rawValue)
                }
            }
            .environmentObject(store)
        }
        .task {
            // Idle tick: auto-theme boundary + screensaver. Any
            // focus movement counts as activity — poll the focus
            // system's focused item; if it changed, the user is
            // navigating, so reset the idle timer.
            var lastFocusedID: ObjectIdentifier?
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                ticks += 1
                // Auto-theme boundary only needs a minute tick
                // (was every 10 s, recomputing the whole root).
                if ticks % 60 == 0 { minuteTick += 1 }
                if let focused = Self.currentFocusedItem() {
                    let id = ObjectIdentifier(focused)
                    if id != lastFocusedID {
                        lastFocusedID = id
                        idle.note()
                    }
                }
                let minutes = store.settings.screensaverMinutes
                if minutes <= 0 || screensaverActive
                    || !screensaverAllowed {
                    // Time in Settings/Search/playback/sheets
                    // must NOT count toward idle: it used to
                    // keep aging while the screensaver was
                    // blocked, then fire seconds after leaving
                    // Settings — ignoring the 2-minute setting.
                    idle.note()
                } else if idle.idleSeconds
                            >= Double(minutes) * 60 {
                    screensaverActive = true
                }
            }
        }
        // Double-press-to-exit window: 2.5 s from the arm,
        // matching the hint toast. Polls the focused
        // item's frame so a swipe (focus move with no
        // press for the observer to see) also disarms.
        // Keyed by the arm nonce: re-arming cancels the
        // previous window outright.
        .task(id: exitArmNonce) {
            guard exitArmed else { return }
            let armedFrame = exitArmedFocusFrame
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline {
                try? await Task.sleep(
                    nanoseconds: 120_000_000)
                if Task.isCancelled { return }
                let frame = Self.currentFocusedFrame()
                if abs(frame.minX - armedFrame.minX) > 3
                    || abs(frame.minY - armedFrame.minY) > 3
                    || abs(frame.width - armedFrame.width) > 3
                    || abs(frame.height
                           - armedFrame.height) > 3 {
                    disarmExit()
                    return
                }
            }
            disarmExit()
        }
        // Every interaction surface resets the idle timer:
        // section switches, push/pop, playback start/stop,
        // sheets, guest mode, returning to the app.
        .onChange(of: section) { _, newSection in
            idle.note()
            // The user took control of navigation: Home must
            // not claim its launch focus later and yank focus
            // out of the chrome when they return.
            if newSection != .home {
                homeInitialFocusClaimed = true
                homeChromeFaded = false
            }
        }
        .onChange(of: navPath.count) { _, _ in
            idle.note()
            disarmExit()
        }
        .onChange(of: store.isPlaybackActive) { _, active in
            if active {
                screensaverActive = false
            }
            idle.note()
            disarmExit()
        }
        .onChange(of: screensaverActive) { _, _ in
            disarmExit()
        }
        .onChange(of: showLaunchProfilePicker) { _, _ in
            disarmExit()
        }
        .onChange(of: store.isTonightOpen) { _, _ in
            // Opening or closing tonight disarms any pending
            // double-back exit: the armed window belonged to
            // the surface underneath, never to tonight.
            idle.note()
            disarmExit()
        }
        .onChange(of: showProfileSwitcher) { _, shown in
            idle.note()
            disarmExit()
            if !shown, navPath.isEmpty, section != .settings {
                // Sheet dismissal returns focus to the profile
                // button that opened it (guest-mode exit focus,
                // set on its own delay, still wins after this).
                // The top bar has no profile button (approved
                // reference shape; profile opens by long-press
                // on الرئيسية there), so it lands on the
                // current section's pill item instead of
                // dropping focus.
                claimChromeFocus(profileFocusTarget)
            }
        }
        .onChange(of: store.pinChallenge?.id) { _, challengeID in
            idle.note()
            disarmExit()
            if challengeID == nil, pendingHomeFocusAfterPIN {
                pendingHomeFocusAfterPIN = false
                focusHomeAfterLaunchPicker()
            } else if challengeID == nil,
                      navPath.isEmpty,
                      section != .settings,
                      !showLaunchProfilePicker {
                // PIN sheet resolved (success or cancel) from
                // the profile switcher: dismissal dropped
                // focus; restore it to the current section's
                // chrome item. Settings keeps its own focus
                // owner, so it is excluded.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.2) {
                    // Re-check everything that may have
                    // changed during dismissal: a stale claim
                    // into Settings/the picker/a new PIN
                    // sheet steals its focus.
                    guard store.pinChallenge == nil,
                          section != .settings,
                          !showLaunchProfilePicker,
                          navPath.isEmpty else { return }
                    claimChromeFocus(section.rawValue)
                }
            }
        }
    }

    var body: some View {
        rootWithLifecycle
        // Continuous hold-to-scroll (build 42): window-level
        // press observer, mounted for the app's lifetime.
        // Disabled during the splash/intro (focus starts on
        // the skip button there), playback (arrows seek),
        // PIN entry and the screensaver.
        .background(
            ZStack {
            RemoteTouchBlocker(
                enabled: !store.settings
                    .enableRemoteTouch)
            HoldToScrollObserver(
                enabled: (!store.settings.splashEnabled
                            || introGateDone)
                    && !store.isPlaybackActive
                    && store.pinChallenge == nil
                    && !screensaverActive,
                confinedToPresented: store.isTonightOpen,
                // Any press that is not Menu itself cancels
                // a pending exit (arrows move focus, select
                // opens something, play/pause acts). The
                // captured exitArmed guard keeps this from
                // writing state — and invalidating the whole
                // root — on every press while unarmed; the
                // closure is refreshed on each render.
                onUserPress: { type in
                    guard type != .menu, exitArmed else {
                        return
                    }
                    disarmExit()
                })
            })
        .onChange(of: chromeFocus) { _, newValue in
            idle.note()
            // Focus entered/left/moved within the chrome:
            // not the state the exit was armed in.
            disarmExit()
            // Stale-claim guard: chrome focus must never be
            // non-nil while Settings (sidebar owns focus) or
            // the launch picker is up, however it got set.
            if newValue != nil,
               (section == .settings
                && restOpenedSection != .settings)
                || showLaunchProfilePicker {
                chromeFocus = nil
                return
            }
            // Single focus owner: chrome took focus, Home
            // must resign its state (and vice versa below),
            // or the stale state snaps focus back.
            if newValue != nil {
                // Chrome is being navigated: it must be
                // visible, whatever Home last reported.
                homeChromeFaded = false
                NotificationCenter.default.post(
                    name: .wamdaResignHomeFocus, object: nil)
            }
            // Build 54: the top bar is interactive like
            // Settings — resting the cursor on a section
            // opens it, no OK press. Debounced 0.22 s so
            // sweeping across items mounts nothing; only
            // the item rested on opens. Guards: never
            // while a detail page is pushed, the launch
            // picker is up, or for profile/addons (not
            // sections). Programmatic claims land on the
            // already-open section, so they no-op here.
            chromePreviewWork?.cancel()
            if let newValue,
               let target = AppSection(rawValue: newValue),
               target != section,
               navPath.isEmpty, !detailPageVisible,
               !showLaunchProfilePicker {
                let work = DispatchWorkItem {
                    guard chromeFocus == newValue,
                          section != target,
                          navPath.isEmpty,
                          !detailPageVisible,
                          !showLaunchProfilePicker
                    else { return }
                    // Build 56: resting opens the page
                    // WITHOUT surrendering chrome focus.
                    restOpenedSection = target
                    section = target
                }
                chromePreviewWork = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.22, execute: work)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaHomeClaimedFocus)) { _ in
            // Every Home focus move posts this; it is the
            // reliable activity signal for the screensaver
            // timer (the focused UIView identity is usually
            // the same hosting view across SwiftUI moves, so
            // polling it let the screensaver fire mid-use).
            idle.note()
            disarmExit()
            if chromeFocus != nil {
                chromeFocus = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                idle.note()
            } else {
                // Backgrounded mid-window: returning must
                // never find a live armed exit waiting.
                disarmExit()
            }
        }
        .onChange(of: store.settings.screensaverMinutes) {
            _, _ in idle.note()
        }
        .onChange(of: store.settings.splashEnabled) { _, enabled in
            if !enabled { splashDone = true }
        }
        .onChange(of: store.activeProfileID) { _, _ in
            idle.note()
            // Profile switch refilter: the screensaver pool
            // was published under the previous profile (an
            // adult pool must never play over a kids
            // profile). Clear it; Home/Browse republish
            // kids-filtered items for the new profile.
            store.publishHomeCatalogItems([])
            store.publishTonightCatalogItems([])
            if screensaverActive { screensaverActive = false }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .wamdaFocusChrome)) { _ in
            // Banner move-up lands on the current section's
            // chrome item (الرئيسية on Home, in every style).
            idle.note()
            // Un-fade first, then claim focus next runloop,
            // after Home resigns its focus, so the two
            // FocusStates never fight and focus never lands
            // on an invisible pill item.
            guard section != .settings else { return }
            homeChromeFaded = false
            let targetSection = section
            DispatchQueue.main.async {
                // claimChromeFocus re-checks Settings entry
                // between the notification and this runloop.
                claimChromeFocus(targetSection.rawValue)
            }
        }
        .environment(\.layoutDirection, store.settings.language.layoutDirection)
        .preferredColorScheme(.dark)
    }

    /// Never mid-use: no screensaver during playback, over a
    /// sheet/PIN entry, or while the user is in Settings/Search
    /// (idle-on-a-setting must not yank them out — item 15).
    private var screensaverAllowed: Bool {
        // Build 43: tonight open is a screensaver exception
        // (its pool/state are untouched — the idle clock
        // simply does not fire over the cover; the tick
        // notes activity while blocked, as for sheets).
        !store.isTonightOpen
            && (!store.settings.splashEnabled || introGateDone)
            && navPath.isEmpty
            && !store.isPlaybackActive
            && !showLaunchProfilePicker
            && !showProfileSwitcher
            && store.pinChallenge == nil
            && store.externalPlaybackMessage == nil
            && section != .settings
            && section != .search
    }

    /// A back target exists in the section history: some
    /// earlier top-nav page that is neither the current
    /// section nor Settings (never a back target). At
    /// Home this is what separates "back goes to the last
    /// page" from the true root, where Menu means exit.
    private var hasSectionBackTarget: Bool {
        sectionHistory.contains {
            $0 != section && $0 != .settings
        }
    }

    /// Nothing modal/intro/playback owns the screen, so a
    /// Menu press at Home is really aimed at Home itself.
    /// splashDone is the strict gate: it only turns true
    /// after intro + login + accounts picker have fully
    /// finished (or immediately, splash-off signed-in),
    /// so the arm handler can never sit under the login
    /// gate or the picker.
    private var rootSurfaceClear: Bool {
        !store.isTonightOpen
            && splashDone
            && !showLaunchProfilePicker
            && !showProfileSwitcher
            && store.pinChallenge == nil
            && !store.isPlaybackActive
            && !screensaverActive
            && crashReport == nil
    }

    /// The root Menu/back handler, or nil to let tvOS
    /// handle the press (pop is owned by the pushed page;
    /// exit is owned by the system). Order matters:
    /// 1. Pushed detail/person page: NO handler (the
    ///    filmed double-handling bug; see the modifier).
    /// 2. Another section: back to the last top-nav page,
    ///    exactly as before — modal/playback states keep
    ///    their previous behaviour untouched here.
    /// 3. Home with a back target (he reached Home via
    ///    the pill from another section): back unwinds
    ///    to that page first; exit is only for when
    ///    there is nowhere back to go.
    /// 4. True root, not yet armed: consume the press
    ///    and arm. While armed this returns nil, so the
    ///    second press exits through the system — the
    ///    same nil-handler path a single Home press took
    ///    before this feature, now reached one press
    ///    later. The toast appearing proves the re-render
    ///    (and handler removal) already happened before
    ///    a human second press can land.
    private var rootExitCommand: (() -> Void)? {
        // Build 43: tonight owns Back entirely (two-stage:
        // pop its stack, then close the cover). The root
        // handler does not exist while it is open, so a
        // Menu press can never also flip sections or arm
        // exit underneath; sectionHistory is untouched.
        if store.isTonightOpen {
            return nil
        }
        if !navPath.isEmpty || detailPageVisible {
            return nil
        }
        if section != .home {
            return { handleSectionExit() }
        }
        guard rootSurfaceClear else { return nil }
        if hasSectionBackTarget {
            return { handleSectionExit() }
        }
        if exitArmed {
            return nil
        }
        return { armExit() }
    }

    /// First Menu press at the true root: show the hint
    /// and open the 2.5 s window (the nonce-keyed task
    /// in rootWithLifecycle expires it and watches for
    /// swipe focus moves).
    private func armExit() {
        exitArmedFocusFrame = Self.currentFocusedFrame()
        exitArmNonce += 1
        withAnimation(.easeOut(duration: 0.25)) {
            exitArmed = true
        }
        idle.note()
    }

    /// Cancel a pending exit. Guarded so the many call
    /// sites (every focus/section/surface change) never
    /// write state — and invalidate the root — while
    /// nothing is armed.
    private func disarmExit() {
        guard exitArmed else { return }
        withAnimation(.easeIn(duration: 0.2)) {
            exitArmed = false
        }
    }

    /// «اضغط رجوع مرة ثانية للخروج» — glassy capsule in
    /// the clock's style (ultra-thin material, gold→white
    /// «شاهد الآن» border). Never focusable, never
    /// hit-tested: it must not steal focus or the press.
    private var exitHintToast: some View {
        Text(store.tr("اضغط رجوع مرة ثانية للخروج",
                      "Press Back again to exit"))
            .font(WamdaTypography.font(
                store.settings, size: 28))
            .foregroundColor(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            .background(
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial.opacity(0.72)))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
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
            .shadow(color: .black.opacity(0.35),
                    radius: 14, y: 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Menu/back at section level: return to the LAST
    /// top-nav page he was on (مسلسلات، أفلام، بحث…),
    /// not الرئيسية. Home is only the fallback when
    /// there is no earlier page. Repeated backs unwind
    /// the history one page at a time.
    private func handleSectionExit() {
        guard navPath.isEmpty, !detailPageVisible else {
            return
        }
        var target = AppSection.home
        while let last = sectionHistory.popLast() {
            if last != section, last != .settings {
                target = last
                break
            }
        }
        suppressSectionHistory = true
        section = target
        claimChromeFocus(target.rawValue)
    }

    /// The only way chrome focus is claimed: refuses while
    /// Settings' sidebar or the launch picker owns focus, or
    /// while the splash is still up, so a deferred/stale
    /// claim can never fight the real owner.
    private func claimChromeFocus(_ target: String) {
        guard section != .settings
                || restOpenedSection == .settings,
              !showLaunchProfilePicker,
              navPath.isEmpty,
              !store.settings.splashEnabled || introGateDone
        else { return }
        chromeFocus = target
    }

    /// Where focus lands after profile/guest surfaces close:
    /// the profile button where one exists (sidebar/minimal),
    /// otherwise the current section's top-bar pill item.
    private var profileFocusTarget: String {
        "profile"
    }

    /// The view currently holding tvOS focus, if any. Used only
    /// to detect remote navigation activity for the screensaver
    /// idle timer; identity comparison, never retained strongly
    /// beyond the poll.
    @MainActor
    private static func currentFocusedItem() -> UIView? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let window else { return nil }
        return UIFocusSystem.focusSystem(for: window)?
            .focusedItem as? UIView
    }

    /// Window-frame of the focused item (.zero when focus
    /// is dropped). Frame, not identity: SwiftUI focus
    /// moves usually keep the same hosting UIView, but
    /// the focused item's frame always moves with them.
    /// Used by the double-press-to-exit watch.
    @MainActor
    private static func currentFocusedFrame() -> CGRect {
        guard let focused = currentFocusedItem(),
              let window = focused.window else {
            return .zero
        }
        return focused.convert(focused.bounds, to: window)
    }

    // MARK: Clock placement (clear of profile/sidebar, item 7)

    /// Build 45: in the top-bar style the (smaller) clock
    /// sits UNDER the profile picture, so it anchors to
    /// the profile's corner — leading in both languages
    /// (physical right in RTL, physical left in LTR,
    /// matching where topBar puts the profile). Other
    /// styles keep the fixed physical top-right corner
    /// (item 4). An overlay on the root either way, so
    /// it never scrolls with Home.
    private var clockAlignment: Alignment {
        // Build 57 (Rakan): clock at the physical top
        // far right in every style — leading in RTL,
        // trailing in LTR both name that corner.
        store.settings.language.layoutDirection
            == .rightToLeft ? .topLeading : .topTrailing
    }

    private var clockHorizontalPadding: CGFloat {
        // Top bar: 60 = the bar's own horizontal padding,
        // so the clock's 48pt centring frame (see the
        // overlay) starts exactly where the 48pt profile
        // picture starts and their centres line up.
        // Sidebar RTL: inset past the sidebar instead of
        // covering its profile chip. Elsewhere: 60 from
        // the physical right corner.
        let isRTL = store.settings.language.layoutDirection
            == .rightToLeft
        if store.settings.navigationStyle == .sidebar, isRTL {
            return sidebarWidth + 40
        }
        return 60
    }

    private var clockTopPadding: CGFloat {
        switch store.settings.navigationStyle {
        case .topBar:
            // Build 57: top far right, aligned with
            // the centred capsule's top edge (30).
            return 30
        case .sidebar: return 40
        case .none:
            // The minimal bar runs its icons/profile/
            // brand across the whole top edge, so there
            // the capsule drops below it (60 + 76 + 20)
            // instead of overlapping them.
            return 156
        }
    }

    /// Glassy capsule clock (Components.swift). It floats over
    /// hero/banner artwork and never intercepts focus or presses
    /// (allowsHitTesting off in the capsule). Smaller in
    /// the top-bar style, where it lives under the
    /// profile picture; full size elsewhere.
    private var clockView: some View {
        ClockCapsuleView(
            sizeScale: store.settings.navigationStyle
                == .topBar ? 0.72 : 1)
    }

    // MARK: Layout insets

    /// Non-banner sections clear the overlay sidebar entirely.
    private var contentLeadingInset: CGFloat {
        store.settings.navigationStyle == .sidebar
            && !isBannerSection ? sidebarWidth : 0
    }

    /// Banner sections run full-bleed under the sidebar; their
    /// rows/text inset by this instead.
    private var bannerLeadingInset: CGFloat {
        store.settings.navigationStyle == .sidebar
            && isBannerSection ? sidebarWidth : 0
    }

    /// Non-banner sections clear the overlay top/minimal bar.
    private var contentTopInset: CGFloat {
        guard !isBannerSection else { return 0 }
        switch store.settings.navigationStyle {
        case .sidebar: return 0
        // 28 top margin + 56 slim bar + 32 gap (topBar);
        // minimal keeps its taller inset.
        case .topBar: return 116
        case .none: return 168
        }
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            // مسلسلات/أفلام keep-alive: once visited they
            // stay mounted (invisible + disabled while
            // inactive, so they never take focus), which
            // preserves their scroll position and focused
            // poster when back returns to them.
            if visitedCatalogSections.contains(.series)
                || section == .series {
                CatalogTypeView(catalogType: "series")
                    .opacity(section == .series ? 1 : 0)
                    .disabled(section != .series)
                    .accessibilityHidden(section != .series)
            }
            if visitedCatalogSections.contains(.movies)
                || section == .movies {
                CatalogTypeView(catalogType: "movie")
                    .opacity(section == .movies ? 1 : 0)
                    .disabled(section != .movies)
                    .accessibilityHidden(section != .movies)
            }
            switch section {
            case .home:
                HomeView(initialFocusClaimed:
                            $homeInitialFocusClaimed,
                         chromeFaded: $homeChromeFaded,
                         focusBlocked: showLaunchProfilePicker
                            || (store.settings.splashEnabled
                                && !introGateDone),
                         // Heavy load waits for the accounts
                         // slide to settle, not just for the
                         // intro gate: starting catalog work
                         // at 2.8 s hitched the slide.
                         deferHeavyLoad:
                            (store.settings.splashEnabled
                                && !introGateDone)
                            || (showLaunchProfilePicker
                                && !pickerSlideSettled))
            case .series, .movies:
                EmptyView()
            case .search:
                SearchView(suppressInitialFocus:
                    restOpenedSection == .search)
            case .myList:
                MyListView(suppressInitialFocus:
                    restOpenedSection == .myList)
            case .calendar: CalendarView()
            case .settings:
                SettingsView(initialSection:
                    (store.requestedSettingsSection == "addons"
                     || store.addons.isEmpty) ? .addons : .profiles,
                    suppressInitialFocus:
                        restOpenedSection == .settings)
            }
        }
    }

    @ViewBuilder
    private var chrome: some View {
        switch store.settings.navigationStyle {
        case .sidebar:
            HStack(spacing: 0) {
                sidebar
                Spacer(minLength: 0)
            }
        case .topBar:
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
            }
        case .none:
            VStack(spacing: 0) {
                minimalBar
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Sidebar (option in appearance settings)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Profile at the top, app logo at the bottom.
            profileChip
                .padding(.bottom, 24)
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: true)
            }
            Spacer()
            // Origin-style quick route to add-on management.
            addonsButton(showTitle: true)
            brand
                .padding(.top, 24)
        }
        // 90 leading safe margin, 60 top/bottom; the trailing
        // edge is the panel edge, so it keeps a tighter 36.
        .padding(.leading, 90)
        .padding(.trailing, 36)
        .padding(.vertical, 60)
        .frame(width: sidebarWidth)
        .frame(maxHeight: .infinity)
        // Translucent over the full-bleed banner: artwork shows
        // through, text stays readable on the material + scrim.
        .background(
            ZStack {
                Rectangle().fill(.ultraThinMaterial.opacity(0.62))
                Rectangle().fill(store.palette.accentWash)
                LinearGradient(
                    colors: [store.palette.background
                                .opacity(0.55),
                             store.palette.background
                                .opacity(0.15)],
                    startPoint: .leading, endPoint: .trailing)
            })
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
        }
        .focusSection()
    }

    // MARK: Top bar (integrated into the banner)
    //
    // One close group at the leading corner: profile
    // picture (square, soft corners), ومضة logo
    // (decorative, not a focus stop), then the seven
    // sections — الرئيسية، مسلسلات، أفلام، بحث، قائمتي،
    // تقويم، إعدادات (no إحصائيات, no Add-ons item —
    // that lives in Settings) as complete words with a
    // gold underline cursor. The smaller clock capsule
    // sits under the profile picture (root overlay, no
    // reserve in this row). The row follows the UI
    // language direction (RTL: profile at the physical
    // right, الرئيسية next to the logo; LTR mirrored).

    private var topBar: some View {
        // Integrated into the banner (2026-12-26): no
        // separate pill/bar background — text sits on the
        // artwork with only a subtle top gradient for
        // legibility. Order (RTL, physical right→left):
        // profile picture at the top corner (square, soft
        // corners, build 42), ومضة logo (same size/font,
        // unchanged artwork, decorative non-focus, still
        // between the profile and الرئيسية), then
        // الرئيسية … إعدادات. In LTR the profile takes
        // the left corner and the same order reads
        // left→right. Build 45: NO clock reserve in the
        // row in either language — the smaller clock now
        // sits under the profile picture (root overlay),
        // so nothing pushes the logo/words away from
        // the profile. The cursor is a light, smooth,
        // thin gold underline that follows focus ONLY
        // (selected section is just bold white, so there
        // is never a second stuck indicator). Focus order
        // is الرئيسية <-> profile directly: the logo
        // between them is not a focus stop.
        // One close group (build 45): outer spacing 14
        // (was 26) and inner word spacing 1 with the
        // labels' side padding trimmed to 4 (see
        // NavPillLabel), so profile + logo + seven words
        // read as a single grouped menu instead of
        // scattering across the bar.
        // Build 46 root cause of the words STILL
        // scattering full-width in build 45: the gold
        // underline was a bare Capsule in the label's
        // VStack. A Shape with only a height frame is
        // horizontally FLEXIBLE, so every pill button
        // claimed an equal share of the row's spare
        // width (the Spacer shrank to zero) and the
        // words sat centred in seven equal cells —
        // spacing/padding changes could never fix that.
        // The underline is now an overlay on the text
        // (NavPillLabel), so it cannot size the label,
        // and the word cluster is fixed-size here so
        // nothing in it can claim spare width either:
        // the Spacer alone takes the rest of the row,
        // pinning profile + logo + words to the
        // leading corner (physical right in RTL).
        HStack(spacing: 0) {
            // Build 54: the same elements/logo/order,
            // now inside one glass capsule (visual only).
            // Build 55: the capsule sits at the top of
            // the banner, horizontally centred; the
            // cluster inside is fixed-size so nothing
            // can stretch (build 46 rule).
            HStack(spacing: 14) {
                profileCircle
                logoButton
                // Build 47 design 14: icon + word inline,
                // comfortable 14pt between items (clustered
                // corner, not scattered, not cramped).
                HStack(spacing: 14) {
                    ForEach(AppSection.allCases) { item in
                        pillButton(item)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 10)
            .wamdaGlassCapsule()
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .frame(minHeight: 64)
        .padding(.horizontal, 60)
        .padding(.top, 30)
        .padding(.bottom, 46)
        .background(
            // Top shadow: fades downward AND at both side
            // edges (2026-12-26) — the plain vertical
            // gradient ended abruptly left/right with a
            // visible vertical edge inside the safe area.
            // Full-bleed horizontally, masked so the shadow
            // dissolves at the sides exactly like it does
            // at the bottom.
            LinearGradient(
                colors: [Color.black.opacity(0.55),
                         Color.black.opacity(0.25),
                         .clear],
                startPoint: .top,
                endPoint: .bottom)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear,
                                  location: 0),
                            .init(color: .black,
                                  location: 0.07),
                            .init(color: .black,
                                  location: 0.93),
                            .init(color: .clear,
                                  location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing))
                .ignoresSafeArea(
                    edges: [.top, .leading, .trailing]))
        .environment(\.layoutDirection,
                     store.settings.language.layoutDirection)
        .focusSection()
    }

    /// ومضة logo in the nav row, between the profile
    /// picture and الرئيسية. Same size and font as
    /// before, logo itself unchanged. DECORATIVE ONLY
    /// (2026-12-26): not focusable, so moving from
    /// الرئيسية to the profile picture jumps directly
    /// instead of landing on the logo in between.
    private var logoButton: some View {
        LogoNavLabel()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func pillButton(_ item: AppSection) -> some View {
        if item == .home {
            // The reference bar has no avatar; long-press on
            // الرئيسية is the profile-switcher route here.
            pillButtonBase(item)
                .contextMenu {
                    Button {
                        showProfileSwitcher = true
                    } label: {
                        Label(
                            store.activeProfile.name,
                            systemImage: "person.crop.circle")
                    }
                }
        } else {
            pillButtonBase(item)
        }
    }

    private func pillButtonBase(_ item: AppSection) -> some View {
        Button {
            // Settings claims its own sidebar focus on
            // appear; a still-set chromeFocus fought that
            // claim (two non-nil FocusStates, focus snaps
            // back). Resign chrome focus first.
            CrashBreadcrumb.mark("press:" + item.rawValue)
            // Defer section swap out of the press/focus
            // transaction: synchronous Home teardown +
            // heavy Settings mount + chrome disable in one
            // update exited before Settings appeared
            // (breadcrumb press:settings, no section mark).
            DispatchQueue.main.async {
                restOpenedSection = nil
                if item == .settings { chromeFocus = nil }
                section = item
            }
        } label: {
            NavPillLabel(
                symbol: item.symbol,
                title: item.title(store),
                isSelected: section == item,
                fontSize: pillFontSize,
                design: store.settings.fontChoice)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        // Build 46: a pill is exactly its word's width,
        // never a share of the bar (see topBar note).
        .fixedSize(horizontal: true, vertical: false)
        .focused($chromeFocus, equals: item.rawValue)
        // Native focus only: left/right walk the pill,
        // down enters Home content by geometry. The old
        // onMoveCommand + chromeFocus assignment fought
        // Home's FocusState and the indicator never moved
        // (Rakan's video, 2026-12-22).
        .zIndex(chromeFocus == item.rawValue ? 1 : 0)
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        // قائمتي arrival pulse: scale only, no ring.
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
    }

    /// Pill labels are 27pt, text scale capped at 1.02 so all
    /// seven complete words always fit beside the profile
    /// and logo in either language (no clock reserve since
    /// build 45); the rest of the UI uses the full percent.
    /// Labels are fixed-size (never truncated).
    private var pillFontSize: CGFloat {
        27 * min(max(store.settings.textScale, 0.9), 1.02)
    }

    private var minimalBar: some View {
        HStack(spacing: 20) {
            ForEach(AppSection.allCases) { item in
                navButton(item, showTitle: false)
            }
            addonsButton(showTitle: false)
            Spacer()
            profileChip
            brand
        }
        .frame(height: 76)
        .padding(.horizontal, 90)
        .background(
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial.opacity(0.45))
                Rectangle().fill(store.palette.accentWash)
            })
        .padding(.top, 60)
        .focusSection()
    }

    /// App logo: the ONE shared lockup (Components.swift),
    /// same doorway mark as the home-screen icon.
    private var brand: some View {
        WamdaLogoView(size: 44)
    }

    private var profileChip: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileChipLabel(
                avatar: store.activeProfile.avatar,
                name: store.activeProfile.name,
                palette: store.palette,
                fontChoice: store.settings.fontChoice,
                textScale: store.settings.textScale)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        .focused($chromeFocus, equals: "profile")
    }

    /// Profile picture at the top corner of the top bar
    /// (build 42): square with soft corners, small (48pt,
    /// reference size), focusable with the gold selection
    /// ring; the decorative logo sits next to it.
    private var profileCircle: some View {
        Button {
            showProfileSwitcher = true
        } label: {
            ProfileCircleLabel(
                avatar: store.activeProfile.avatar)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.08, glassBorder: false))
        .focused($chromeFocus, equals: "profile")
        .accessibilityLabel(store.activeProfile.name)
    }

    private func addonsButton(showTitle: Bool) -> some View {
        Button {
            CrashBreadcrumb.mark("press:addons")
            store.requestedSettingsSection = "addons"
            DispatchQueue.main.async {
                chromeFocus = nil
                section = .settings
            }
        } label: {
            NavButtonLabel(
                symbol: "puzzlepiece.extension.fill",
                title: showTitle
                    ? store.tr("الإضافات", "Add-ons") : nil,
                isSelected: false,
                palette: store.palette,
                fontSize: 28 * min(max(store.settings.textScale,
                                       0.9), 1.3),
                design: store.settings.fontChoice)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        .focused($chromeFocus, equals: "addons")
    }

    private func navButton(_ item: AppSection, showTitle: Bool,
                           compact: Bool = false) -> some View {
        Button {
            CrashBreadcrumb.mark("press:" + item.rawValue)
            // Defer section swap out of the press/focus
            // transaction: synchronous Home teardown +
            // heavy Settings mount + chrome disable in one
            // update exited before Settings appeared
            // (breadcrumb press:settings, no section mark).
            DispatchQueue.main.async {
                restOpenedSection = nil
                if item == .settings { chromeFocus = nil }
                section = item
            }
        } label: {
            NavButtonLabel(
                symbol: item.symbol,
                title: showTitle ? item.title(store) : nil,
                isSelected: section == item,
                palette: store.palette,
                fontSize: (compact ? 23 : 28)
                    * min(max(store.settings.textScale, 0.9), 1.3),
                design: store.settings.fontChoice,
                compact: compact)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1.06, glassBorder: false))
        .focused($chromeFocus, equals: item.rawValue)
        // قائمتي only: report its frame as the fly-animation
        // target, and pulse (scale only, no ring) when a flown
        // poster lands on it.
        .background {
            if item == .myList {
                MyListNavFrameReporter()
            }
        }
        .scaleEffect(item == .myList && myListNavPulsing
                     ? 1.07 : 1.0)
    }

    // MARK: Launch profile picker «من يشاهد؟» (item 20)

    /// Present once per launch. Resigns every other focus
    /// owner first, then claims picker focus on the FIRST
    /// account once the entrance slide settles, so
    /// there is never a second non-nil FocusState fighting.
    private func presentLaunchProfilePicker() {
        guard !launchProfilePickerShown else { return }
        launchProfilePickerShown = true
        chromeFocus = nil
        NotificationCenter.default.post(
            name: .wamdaResignHomeFocus, object: nil)
        // Full natural size, off-screen right, slides
        // in and settles centre — no fade, no pop/scale.
        pickerSlideOffset = 1200
        pickerOpacity = 1
        pickerSlideSettled = false
        showLaunchProfilePicker = true
        // Let the picker render once off-screen right
        // (avatar decode/layout) BEFORE the slide, so
        // first-frame cost never hitches the motion.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.08) {
            withAnimation(.timingCurve(
                0.22, 0.61, 0.21, 1.0, duration: 1.2)) {
                pickerSlideOffset = 0
            }
        }
        // Splash-off: fireplace audio still plays (and
        // loops) while idle on «من يشاهد؟».
        if splashDone, store.settings.splashSoundEnabled,
           pickerFirePlayer == nil,
           let url = Bundle.main.url(
               forResource: "fireplace-crackle-real",
               withExtension: "mp3"),
           let player = try? AVAudioPlayer(
               contentsOf: url) {
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            // Same 2.4 s fade-in as SplashView's
            // fireplace, same final volume/recording.
            player.setVolume(0.22, fadeDuration: 2.4)
            pickerFirePlayer = player
        }
        // Build 57: claim the far-right account from
        // the first frame (retry loop covers the mount)
        // so no leftmost focus ever paints; Home's
        // heavy load still waits for the slide settle.
        claimLaunchProfileFocus(attempt: 0)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.45) {
            pickerSlideSettled = true
        }
    }

    /// Assign picker focus, retrying while it has not stuck.
    /// The overlay mounts with an animation while the stack
    /// behind it flips to disabled; a single next-runloop
    /// assignment intermittently landed before the picker
    /// was focusable and was dropped, leaving NO focus owner
    /// (dead arrows over «من يشاهد؟»).
    ///
    /// Initial focus is ALWAYS the first account (rightmost
    /// in RTL — Rakan's account, 2026-12-26), never
    /// «إضافة ملف»: left alone the focus engine parked on
    /// add-profile (leftmost) before this claim ran, and the
    /// old nil-only retry then saw a non-nil focus and never
    /// corrected it. So the settle claim assigns the first
    /// account unconditionally and re-asserts it through a
    /// short correction window (attempts 0–2, ~0.36 s);
    /// after that only a nil focus is retried, so a real
    /// user move is never yanked back. Add-profile is the
    /// target only when no account exists.
    private func claimLaunchProfileFocus(attempt: Int) {
        guard showLaunchProfilePicker, attempt < 14 else {
            return
        }
        let target = uniqueLaunchProfiles.first?.id
            ?? "add-profile"
        // Re-assert through the whole slide (~1.2 s):
        // the engine may park leftmost as the row
        // mounts/scrolls; the user cannot meaningfully
        // move focus mid-entrance, and after the window
        // only a nil focus is corrected.
        if attempt <= 10 || launchProfileFocus == nil {
            launchProfileFocus = target
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.12) {
            guard showLaunchProfilePicker else { return }
            if attempt < 10 || launchProfileFocus == nil {
                claimLaunchProfileFocus(attempt: attempt + 1)
            }
        }
    }

    /// Centred overlay over Home (visible behind the dim):
    /// square soft-corner avatars + add-profile, frosted card,
    /// snowy-glass focus. Select dismisses to Home; Menu
    /// dismisses keeping the current profile.
    private var launchProfilePicker: some View {
        ZStack {
            // Profiles over the moving Tommy background,
            // Home hidden behind it. When the splash layer
            // is still mounted it already paints the video
            // + fireplace audio (continuing while idle);
            // splash-off launches paint it here instead.
            if splashDone {
                IntroBackgroundView()
            } else {
                Color.black.opacity(0.10)
                    .ignoresSafeArea()
            }
            VStack(spacing: 40) {
                Text(store.tr("من يشاهد؟", "Who's Watching?"))
                    .font(WamdaTypography.displayFont(
                        store.settings, size: 64, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize()
                // Centred row when it fits; scrolls only
                // when there are too many profiles.
                Group {
                    if uniqueLaunchProfiles.count <= 5 {
                        launchProfileRow
                    } else {
                        ScrollView(.horizontal,
                                   showsIndicators: false) {
                            launchProfileRow
                        }
                    }
                }
                .focusSection()
                Button {
                    dismissLaunchProfilePicker()
                } label: {
                    Text(store.tr("إلغاء", "Cancel"))
                        .font(WamdaTypography.font(
                            store.settings, size: 28,
                            weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 38)
                        .padding(.vertical, 16)
                        // Translucent fill, NOT material:
                        // backdrop blur over the moving
                        // video made the slide stutter.
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.white
                                    .opacity(0.14)))
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(Color.white
                                    .opacity(0.35),
                                        lineWidth: 1.5))
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06, cornerRadius: 999))
                .focused($launchProfileFocus, equals: "cancel")
            }
            .padding(.horizontal, 72)
            .padding(.vertical, 56)
            .padding(.horizontal, 90)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Content keeps the app language direction,
            // but the slide offset must be PHYSICAL:
            // in the RTL environment +1200 rendered to
            // the LEFT on device (accounts entered from
            // the left). Forcing LTR around the offset
            // makes +x always the physical right edge.
            .environment(\.layoutDirection,
                         store.settings.language
                             .layoutDirection)
            .compositingGroup()
            .offset(x: pickerSlideOffset)
            .opacity(pickerOpacity)
            .environment(\.layoutDirection, .leftToRight)
        }
        .focusScope(launchPickerFocusScope)
        .ignoresSafeArea()
        .onExitCommand { dismissLaunchProfilePicker() }
    }

    private var launchProfileRow: some View {
        HStack(alignment: .top, spacing: 36) {
                // Unique ids only: duplicate saved profiles
                // would duplicate focus ids in the picker.
                ForEach(uniqueLaunchProfiles) { profile in
                    Button {
                        selectLaunchProfile(profile)
                    } label: {
                        LaunchProfileChoiceLabel(
                            avatar: profile.avatar,
                            name: profile.name,
                            isActive: profile.id
                                == store.activeProfileID,
                            isKids: profile.isKidsProfile,
                            hasPIN: ProfileSecurity.hasPIN(
                                profileID: profile.id),
                            settings: store.settings)
                    }
                    .buttonStyle(
                        WamdaScaleFocusButtonStyle(
                            scale: 1.13,
                            glassBorder: false))
                    .focused($launchProfileFocus,
                             equals: profile.id)
                    .prefersDefaultFocus(
                        profile.id
                            == uniqueLaunchProfiles.first?.id,
                        in: launchPickerFocusScope)
                }
                Button {
                    addLaunchProfile()
                } label: {
                    LaunchProfileChoiceLabel(
                        avatar: nil,
                        name: store.tr("إضافة ملف",
                                       "Add Profile"),
                        isActive: false,
                        isKids: false,
                        hasPIN: false,
                        settings: store.settings)
                }
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.13, glassBorder: false))
                .focused($launchProfileFocus,
                         equals: "add-profile")
            }
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }

    private var uniqueLaunchProfiles: [Profile] {
        var seen = Set<String>()
        return store.profiles.filter {
            seen.insert($0.id).inserted
        }
    }

    private func selectLaunchProfile(_ profile: Profile) {
        let targetID = profile.id
        dismissLaunchProfilePicker(focusHome: false)
        // Deferred: picker teardown (and a possible PIN
        // sheet) must not fight in one update.
        DispatchQueue.main.async {
            if targetID != store.activeProfileID {
                store.requestSwitchProfile(to: targetID)
            }
            if store.pinChallenge != nil {
                pendingHomeFocusAfterPIN = true
            } else {
                focusHomeAfterLaunchPicker()
            }
        }
    }

    private func addLaunchProfile() {
        let base = store.tr("ملف جديد", "New Profile")
        var name = base
        var suffix = 2
        while store.profiles.contains(
            where: { $0.name == name }) {
            name = "\(base) \(suffix)"
            suffix += 1
        }
        store.addProfile(name: name)
        // Never switch directly: from a kids profile (or to
        // a PIN profile) creating a profile was a PIN bypass
        // straight into a fresh adult profile. Route through
        // the same challenge as every other switch; cancelling
        // leaves the new profile unused, still locked out.
        dismissLaunchProfilePicker(focusHome: false)
        if let created = store.profiles.last {
            DispatchQueue.main.async {
                store.requestSwitchProfile(to: created.id)
                if store.pinChallenge != nil {
                    pendingHomeFocusAfterPIN = true
                } else {
                    focusHomeAfterLaunchPicker()
                }
            }
        } else {
            focusHomeAfterLaunchPicker()
        }
    }

    private func dismissLaunchProfilePicker(
        focusHome: Bool = true) {
        // Start Home's deferred load now, but do not
        // reveal it until its launch landing exists.
        // Waiting on the picker normally covers this;
        // skip + immediate selection did not.
        pickerSlideSettled = true
        if section == .home, !homeLaunchReady,
           pendingPickerDismissFocusHome == nil {
            pendingPickerDismissFocusHome = focusHome
            pickerDismissWatchdog += 1
            let watchdog = pickerDismissWatchdog
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 4) {
                guard watchdog == pickerDismissWatchdog,
                      let pending =
                        pendingPickerDismissFocusHome
                else { return }
                pendingPickerDismissFocusHome = nil
                performDismissLaunchProfilePicker(
                    focusHome: pending)
            }
            return
        }
        performDismissLaunchProfilePicker(
            focusHome: focusHome)
    }

    private func performDismissLaunchProfilePicker(
        focusHome: Bool) {
        pickerSlideSettled = true
        launchProfileFocus = nil
        pickerFirePlayer?.setVolume(0, fadeDuration: 1.1)
        let fadingPlayer = pickerFirePlayer
        pickerFirePlayer = nil
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.15) {
            fadingPlayer?.stop()
        }
        // Long gentle crossfade only — no slide offset,
        // no hard cut. Picker/Tommy fade out as the
        // pre-rendered Home fades in underneath, all
        // on one shared timing curve.
        let reveal = Animation.timingCurve(
            0.25, 0.1, 0.25, 1.0, duration: 1.25)
        withAnimation(reveal) {
            pickerOpacity = 0
            homeRevealOpacity = 1
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.3) {
            showLaunchProfilePicker = false
        }
        // Cinematic fade-out of the Tommy layer,
        // revealing Home only after a profile was
        // chosen. The fireplace audio fades out over
        // the same reveal (audioFadeOut signal) instead
        // of cutting when SplashView is removed.
        if !splashDone {
            splashAudioFadeOut = true
            withAnimation(reveal) {
                splashOpacity = 0
            }
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1.3) {
                splashDone = true
            }
        }
        idle.note()
        if focusHome || pendingFocusHomeAfterReveal {
            pendingFocusHomeAfterReveal = false
            focusHomeAfterLaunchPicker()
        }
    }

    /// Dismissal lands on the Home banner (Home claims it
    /// now or as soon as one loads), never in the nav pill.
    private func focusHomeAfterLaunchPicker() {
        if pendingPickerDismissFocusHome != nil {
            pendingFocusHomeAfterReveal = true
            return
        }
        guard !showLaunchProfilePicker || pickerOpacity == 0 else { return }
        if section == .home {
            // After the picker fade + disabled-flip settle;
            // claiming during the transition was dropped
            // intermittently and focus was stranded.
            // After the 1.25 s Home crossfade settles;
            // claiming focus mid-fade read as a jump.
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1.35) {
                NotificationCenter.default.post(
                    name: .wamdaFocusHomeBanner, object: nil)
            }
        } else {
            claimChromeFocus(section.rawValue)
        }
    }
}

/// One «من يشاهد؟» choice: big square soft-corner avatar
/// (or a glass plus square for add-profile) + name, ring
/// and glow on focus, quiet white ring on the active one.
private struct LaunchProfileChoiceLabel: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar?
    let name: String
    let isActive: Bool
    let isKids: Bool
    let hasPIN: Bool
    let settings: CustomizationSettings

    /// Approved account focus (prototype, exact): avatar
    /// grows (button style scale 1.13), gold #e9c46a
    /// border with double glow, name whitens and drops
    /// 3px. No sliding ring or rectangle. Add-profile
    /// keeps its dashed border, gold when focused.
    private static let gold = Color(
        red: 233 / 255, green: 196 / 255, blue: 106 / 255)
    private static let cream = Color(
        red: 243 / 255, green: 234 / 255, blue: 216 / 255)

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                if let avatar {
                    ProfileAvatarView(avatar: avatar, size: 170)
                } else {
                    RoundedRectangle(
                        cornerRadius: 170 * 0.22,
                        style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .frame(width: 170, height: 170)
                        .overlay(
                            RoundedRectangle(
                                cornerRadius: 170 * 0.22,
                                style: .continuous)
                                .stroke(
                                    isFocused
                                        ? Self.gold
                                        : Self.cream.opacity(0.35),
                                    style: StrokeStyle(
                                        lineWidth: 3,
                                        dash: [10, 8])))
                    Image(systemName: "plus")
                        .font(.system(size: 64, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
            .overlay(
                Group {
                    if avatar != nil {
                        RoundedRectangle(
                            cornerRadius: 170 * 0.22,
                            style: .continuous)
                            .stroke(
                                isFocused
                                    ? Self.gold
                                    : Color.white.opacity(
                                        isActive ? 0.55 : 0.14),
                                lineWidth: 3)
                    }
                })
            // Double glow: tight ring halo + wide soft glow.
            .shadow(color: isFocused
                    ? Self.gold.opacity(0.35) : .clear,
                    radius: 6)
            .shadow(color: isFocused
                    ? Self.gold.opacity(0.35) : .clear,
                    radius: 44, y: 10)
            Text(name)
                .font(WamdaTypography.font(
                    settings, size: 32, weight: .semibold))
                .foregroundColor(isFocused
                                 ? .white
                                 : Self.cream.opacity(0.78))
                .lineLimit(1)
                .fixedSize()
                .offset(y: isFocused ? 3 : 0)
            HStack(spacing: 10) {
                if isKids {
                    Image(systemName: "figure.child")
                }
                if hasPIN {
                    Image(systemName: "lock.fill")
                }
            }
            .font(.system(size: 23))
            .foregroundColor(Color.white.opacity(0.75))
            .frame(height: 28)
        }
        .padding(20)
        .animation(
            .timingCurve(0.22, 0.61, 0.21, 1.0,
                         duration: 0.32),
            value: isFocused)
    }
}


// MARK: - Chrome labels
//
// ONE focus treatment everywhere (item 8): frosted snowy
// glass — translucent white fill, white border, soft white
// glow, scale. Never orange; text never recolours.
// Selected (current section) reads as bold white text on a
// lighter neutral pill/fill, exactly like the reference bar.
// Nav words are fixed-size: complete, never truncated.

struct NavPillLabel: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String
    let isSelected: Bool
    let fontSize: CGFloat
    let design: FontChoice

    /// Gold of the profile-picture ring / account focus.
    private static let gold = Color(
        red: 233 / 255, green: 196 / 255, blue: 106 / 255)

    var body: some View {
        // Build 47 design 14 (approved): SF Symbol icon
        // + word inline on one line, no background.
        // Build 49: gold + gold underline follow the
        // CURSOR only — the open section is bold white,
        // never a second gold mark beside the focused
        // item. The underline
        // stays an OVERLAY (build 46 root cause: as a
        // VStack sibling the flexible Capsule stretched
        // every pill to an equal share of the bar and
        // scattered the words). 10pt bottom padding
        // reserves the underline geometry.
        let active = isSelected || isFocused
        let gold = isFocused
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: fontSize * 0.82,
                              weight: active
                                  ? .semibold : .regular))
            Text(title)
                .font(design.font(size: fontSize,
                                  weight: active
                                      ? .bold : .semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .overlay(alignment: .bottom) {
            Capsule(style: .continuous)
                .fill(Self.gold.opacity(gold ? 0.95 : 0))
                .frame(height: 3)
                .shadow(color: gold
                        ? Self.gold.opacity(0.45)
                        : .clear,
                        radius: 8, y: 2)
                .scaleEffect(x: gold ? 1 : 0.55)
                .offset(y: 10)
        }
        .padding(.bottom, 10)
        .foregroundColor(gold
                         ? Self.gold
                         : .white.opacity(active ? 1 : 0.85))
        .shadow(color: .black.opacity(0.55),
                radius: 8, y: 2)
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .animation(.timingCurve(0.22, 0.61, 0.21, 1.0,
                                duration: 0.32),
                   value: isFocused)
    }
}

/// Logo in the top nav: unchanged ومضة wordmark (same
/// size/font), poster-style warm glow on focus.
struct LogoNavLabel: View {
    @Environment(\.isFocused) private var isFocused
    private static let gold = Color(
        red: 233 / 255, green: 196 / 255, blue: 106 / 255)

    var body: some View {
        WamdaLogoView(size: 40)
            .shadow(color: .black.opacity(0.45), radius: 10, y: 2)
            .animation(.easeOut(duration: 0.25),
                       value: isFocused)
    }
}

/// Profile picture in the top-bar corner: square with
/// soft corners (build 42), same gold focus colour as
/// every other cursor.
struct ProfileCircleLabel: View {
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar
    private static let gold = Color(
        red: 233 / 255, green: 196 / 255, blue: 106 / 255)

    var body: some View {
        ProfileAvatarView(avatar: avatar, size: 48)
            .overlay(
                RoundedRectangle(
                    cornerRadius: 48 * 0.22,
                    style: .continuous)
                    .stroke(
                        isFocused ? Self.gold
                                  : Color.white.opacity(0.55),
                        lineWidth: isFocused ? 3 : 1.5))
            .shadow(color: isFocused
                    ? Self.gold.opacity(0.45)
                    : .black.opacity(0.35),
                    radius: isFocused ? 18 : 12, y: 4)
            .animation(.easeOut(duration: 0.25),
                       value: isFocused)
    }
}

/// Sidebar/minimal-bar item.
struct NavButtonLabel: View {
    @Environment(\.isFocused) private var isFocused
    let symbol: String
    let title: String?
    let isSelected: Bool
    let palette: ThemePalette
    let fontSize: CGFloat
    let design: FontChoice
    var compact: Bool = false

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            // Selected indicator: a small white bar (no
            // orange anywhere in the chrome, item 8).
            Capsule()
                .fill(isSelected
                      ? Color.white.opacity(0.9) : Color.clear)
                .frame(width: 5, height: fontSize * 1.15)
            Image(systemName: symbol)
                .frame(width: compact ? 30 : 40)
            if let title {
                Text(title)
                    .lineLimit(1)
                    .fixedSize()
                if !compact {
                    Spacer(minLength: 0)
                }
            }
        }
        .font(design.font(size: fontSize,
                          weight: isSelected
                              ? .bold : .regular))
        .foregroundColor(palette.primaryText)
        .padding(.horizontal, compact ? 16 : 22)
        .padding(.vertical, compact ? 10 : 14)
        .frame(maxWidth: title == nil || compact ? nil : .infinity,
               alignment: .leading)
        // Build 43: no wash behind the focused item, no
        // coloured shadow; border inside the bounds.
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(
                                isFocused ? 0.95 : 0),
                            palette.focusRingColor.opacity(
                                isFocused ? 0.85 : 0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: isFocused
                        ? palette.focusBorderWidth * 0.7 : 0))
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
                   value: isFocused)
    }
}

/// Profile chip label (sidebar/minimal): scale-only focus.
struct ProfileChipLabel: View {
    @Environment(\.isFocused) private var isFocused
    let avatar: ProfileAvatar
    let name: String
    let palette: ThemePalette
    var fontChoice: FontChoice = .geezaPro
    var textScale: CGFloat = 1

    var body: some View {
        HStack(spacing: 12) {
            ProfileAvatarView(avatar: avatar, size: 48)
            Text(name)
                .lineLimit(1)
                .fixedSize()
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 23))
        }
        .foregroundColor(palette.primaryText)
        .font(fontChoice.font(
            size: 27 * min(max(textScale, 0.9), 1.3),
            weight: .semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(palette.focusRingColor.opacity(
                            isFocused ? 0.9 : 0),
                        lineWidth: isFocused
                            ? palette.focusBorderWidth * 0.7 : 0))
        .animation(.easeOut(
            duration: palette.focusAnimationDuration),
                   value: isFocused)
    }
}

/// Shared focus treatment for plain-style buttons/cards in
/// Detail and Browse: frosted glass border carrying the
/// theme accent + theme glow/scale/motion.
struct AccentFocusRing<Content: View>: View {
    @Environment(\.isFocused) private var isFocused
    let palette: ThemePalette
    var cornerRadius: CGFloat = 18
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius,
                                 style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    isFocused ? 0.95 : 0),
                                palette.focusRingColor.opacity(
                                    isFocused ? 0.85 : 0)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing),
                        lineWidth: isFocused
                            ? palette.focusBorderWidth : 0))
            .scaleEffect(isFocused
                         ? max(1.06, palette.focusScale) : 1.0)
            .animation(.easeOut(
                duration: palette.focusAnimationDuration),
                       value: isFocused)
    }
}

// MARK: - مسلسلات / أفلام sections
//
// Real sections behind the top-bar مسلسلات and أفلام items:
// every bare-loadable catalog of that type from every enabled
// add-on, one poster row per catalog (catalog name, else the
// add-on's name), posters opening the normal detail page via
// the shared PosterRow. Catalogs that require an extra
// (genre/search/…) cannot load bare and are skipped — unless
// NO bare catalog of the type exists, in which case a
// genre-required catalog is loaded with its first declared
// genre option and labelled with it, rather than showing an
// empty section. Honest states throughout: no add-ons, still
// loading, loaded-but-empty (with retry + add-ons jump), and
// a fetch error only when nothing at all arrived.
struct CatalogTypeView: View {
    /// "series" or "movie" (the Stremio catalog type).
    let catalogType: String
    @EnvironmentObject private var store: AppStore
    @Environment(\.wamdaLeadingChromeInset)
    private var leadingChromeInset

    private struct Row: Identifiable {
        var id: String          // manifestURL|type|catalogID|extra
        var title: String
        var items: [MetaPreview]
    }

    @State private var rows: [Row] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var reloadToken = 0
    /// Last focused poster, restored on return from detail.
    @State private var lastFocusedItemID: String?
    @FocusState private var retryFocused: Bool

    private var isSeries: Bool { catalogType == "series" }
    private var heading: String {
        isSeries ? store.tr("مسلسلات", "Series")
                 : store.tr("أفلام", "Movies")
    }

    /// Catalog `type` spellings that mean this section. The
    /// fetch always uses the catalog's own declared type.
    private var acceptedTypes: Set<String> {
        isSeries ? ["series", "tv", "show"]
                 : ["movie", "film"]
    }

    /// Everything that can change the rows: add-on identity,
    /// enabled state, manifest name/version, and each
    /// catalog's type/id/name/extra (name/required/options).
    /// The old signature counted catalogs only, so a manifest
    /// refresh that renamed/retyped a catalog (or changed
    /// genre options) never reloaded. Kids filter state is
    /// included because rows are kids-filtered at load.
    private var loadSignature: String {
        var parts: [String] = [
            catalogType, String(reloadToken),
            store.activeProfileID,
            store.settings.language.rawValue,
            store.activeProfile.isKidsProfile ? "kids" : "adult",
            String(store.settings.kidsMaxCertification.rank)
        ]
        for addon in store.addons {
            parts.append(addon.manifestURL)
            parts.append(addon.isEnabled ? "1" : "0")
            parts.append(addon.manifest.id)
            parts.append(addon.manifest.name)
            parts.append(addon.manifest.version ?? "")
            for catalog in addon.manifest.catalogs ?? [] {
                parts.append(catalog.type)
                parts.append(catalog.id)
                parts.append(catalog.name ?? "")
                for extra in catalog.extra ?? [] {
                    parts.append(extra.name)
                    parts.append(
                        extra.isRequired == true ? "1" : "0")
                    parts.append(
                        (extra.options ?? [])
                            .joined(separator: "\u{1e}"))
                }
            }
        }
        return parts.joined(separator: "\u{1f}")
    }

    /// Arabic-script letter count, incl. Supplement /
    /// Extended-A / presentation forms (the old 0600-06FF
    /// only check missed those). Used to prefer the Arabic
    /// copy when a catalog repeats a title id.
    private static func arabicScore(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            let v = Int(scalar.value)
            if (0x0620...0x064A).contains(v)
                || (0x066E...0x06D3).contains(v)
                || (0x0750...0x077F).contains(v)
                || (0x08A0...0x08FF).contains(v)
                || (0xFB50...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v) {
                count += 1
            }
        }
        return count
    }

    /// Dedupe by id (duplicate poster/focus ids in a row),
    /// preferring the copy with more Arabic name/description.
    private static func dedupedItems(
        _ items: [MetaPreview]) -> [MetaPreview] {
        var order: [String] = []
        var byID: [String: MetaPreview] = [:]
        for item in items {
            if let existing = byID[item.id] {
                let oldScore = arabicScore(existing.name)
                    + arabicScore(existing.description ?? "")
                let newScore = arabicScore(item.name)
                    + arabicScore(item.description ?? "")
                if newScore > oldScore {
                    byID[item.id] = item
                }
            } else {
                order.append(item.id)
                byID[item.id] = item
            }
        }
        return order.compactMap { byID[$0] }
    }

    var body: some View {
        Group {
            if store.enabledAddons.isEmpty {
                VStack(spacing: 36) {
                    EmptyStateView(
                        symbol: isSeries ? "tv" : "film",
                        title: heading,
                        message: store.tr(
                            "لا توجد إضافات مفعّلة بعد — المحتوى يجي من إضافاتك. أضف إضافة وبتظهر كتالوجاتها هنا.",
                            "No enabled add-ons yet — content comes from your add-ons. Add one and its catalogs appear here."))
                    addonsButton
                }
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .padding(.leading, leadingChromeInset)
            } else if isLoading && rows.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .padding(.leading, leadingChromeInset)
            } else if rows.isEmpty {
                VStack(alignment: .leading, spacing: 32) {
                    Text(heading)
                        .font(WamdaTypography.displayFont(
                            store.settings, size: 56,
                            weight: .bold))
                        .foregroundColor(
                            store.palette.primaryText)
                        .lineLimit(1)
                    Text(loadError ?? store.tr(
                        isSeries
                            ? "ما وصلت مسلسلات من إضافاتك بعد. تأكد أن الإضافة مفعّلة وفيها كتالوج مسلسلات، أو جرّب تحديثها من قسم الإضافات."
                            : "ما وصلت أفلام من إضافاتك بعد. تأكد أن الإضافة مفعّلة وفيها كتالوج أفلام، أو جرّب تحديثها من قسم الإضافات.",
                        isSeries
                            ? "No series arrived from your add-ons yet. Check the add-on is enabled and declares a series catalog, or refresh it in the Add-ons section."
                            : "No movies arrived from your add-ons yet. Check the add-on is enabled and declares a movie catalog, or refresh it in the Add-ons section."))
                        .font(WamdaTypography.font(
                            store.settings, size: 28))
                        .foregroundColor(
                            store.palette.secondaryText)
                        .lineLimit(4)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                    HStack(spacing: 24) {
                        Button {
                            reloadToken += 1
                        } label: {
                            Label(store.tr("إعادة المحاولة",
                                           "Retry"),
                                  systemImage:
                                    "arrow.clockwise")
                                .font(WamdaTypography.font(
                                    store.settings, size: 28,
                                    weight: .bold))
                                .foregroundColor(
                                    store.palette.primaryText)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 34)
                                .padding(.vertical, 16)
                                .background(
                                    store.palette.surface)
                                .cornerRadius(16)
                        }
                        .buttonStyle(
                            WamdaScaleFocusButtonStyle(
                                scale: 1.06))
                        .focused($retryFocused)
                        addonsButton
                        Spacer(minLength: 0)
                    }
                }
                .padding(.leading,
                         90 + leadingChromeInset)
                .padding(.trailing, 90)
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity,
                       alignment: .topLeading)
                .focusSection()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading,
                               spacing: 36) {
                        Text(heading)
                            .font(WamdaTypography.displayFont(
                                store.settings, size: 56,
                                weight: .bold))
                            .foregroundColor(
                                store.palette.primaryText)
                            .lineLimit(1)
                            .padding(.leading,
                                     90 + leadingChromeInset)
                            .padding(.trailing, 90)
                        ForEach(rows) { row in
                            PosterRow(
                                title: row.title,
                                items: row.items,
                                onFocusItem: { item in
                                    if let item {
                                        lastFocusedItemID =
                                            item.id
                                    }
                                },
                                restoreFocusID:
                                    lastFocusedItemID)
                        }
                        if isLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                    }
                    .padding(.bottom, 60)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                }
                .focusSection()
            }
        }
        .task(id: loadSignature) {
            await load()
        }
        .onChange(of: store.activeProfileID) { _, _ in
            // Refilter immediately: rows loaded under the
            // previous profile (adult titles) must not sit
            // on screen in a kids profile while refetching.
            rows = []
            lastFocusedItemID = nil
        }
    }

    private var addonsButton: some View {
        Button {
            CrashBreadcrumb.mark("press:addons-home")
            store.requestedSettingsSection = "addons"
            store.requestedAppSection = "settings"
        } label: {
            Label(store.tr("قسم الإضافات", "Add-ons"),
                  systemImage: "puzzlepiece.extension.fill")
                .font(WamdaTypography.font(
                    store.settings, size: 28, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 34)
                .padding(.vertical, 16)
                .background(store.palette.surface)
                .cornerRadius(16)
        }
        .buttonStyle(WamdaScaleFocusButtonStyle(scale: 1.06))
    }

    private struct Job {
        var rowID: String
        var title: String
        var addon: InstalledAddon
        var type: String
        var catalogID: String
        var extra: [String: String]
        var order: Int
    }

    private func jobs() -> [Job] {
        var bare: [Job] = []
        var genreFallback: [Job] = []
        var order = 0
        for addon in store.enabledAddons {
            for catalog in addon.manifest.catalogs ?? []
            where acceptedTypes.contains(
                catalog.type.lowercased()) {
                order += 1
                let baseTitle = catalog.name
                    ?? addon.manifest.name
                let required = (catalog.extra ?? []).filter {
                    $0.isRequired == true
                }
                if required.isEmpty {
                    bare.append(Job(
                        rowID: "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)",
                        title: baseTitle, addon: addon,
                        type: catalog.type,
                        catalogID: catalog.id,
                        extra: [:], order: order))
                } else if required.count == 1,
                          let extra = required.first,
                          extra.name.lowercased() == "genre",
                          let option = extra.options?.first {
                    // Only used when no bare catalog of
                    // this type exists at all (see load).
                    genreFallback.append(Job(
                        rowID: "\(addon.manifestURL)"
                            + "|\(catalog.type)|\(catalog.id)"
                            + "|genre=\(option)",
                        title: "\(baseTitle) — \(option)",
                        addon: addon, type: catalog.type,
                        catalogID: catalog.id,
                        extra: [extra.name: option],
                        order: order))
                }
            }
        }
        // Duplicate row ids (same add-on installed twice, or
        // a manifest repeating a catalog) collapsed in the
        // collected dict and duplicated ForEach ids; first
        // declaration wins.
        var seen = Set<String>()
        let chosen = bare.isEmpty ? genreFallback : bare
        return chosen.filter { seen.insert($0.rowID).inserted }
    }

    /// Concurrent fetches (4 at a time), each row publishes
    /// as it lands in manifest order; a failed catalog keeps
    /// whatever it had and only surfaces an error when the
    /// whole section is empty.
    private func load() async {
        let jobs = jobs()
        guard !jobs.isEmpty else {
            rows = []
            isLoading = false
            return
        }
        isLoading = true
        loadError = nil
        // A superseded load must not clear the new load's
        // spinner or publish stale rows (task-id restart).
        defer { if !Task.isCancelled { isLoading = false } }
        let client = AddonClient(
            preferredLanguage:
                store.settings.language == .arabic
                    ? "ar" : "en")
        var collected: [String: Row] = [:]
        var firstError: String?
        await withTaskGroup(
            of: (Job, [MetaPreview]?, String?).self) { group in
            var iterator = jobs.makeIterator()
            func enqueueNext() {
                guard let job = iterator.next() else { return }
                group.addTask {
                    do {
                        let items = try await client.catalog(
                            addon: job.addon, type: job.type,
                            catalogID: job.catalogID,
                            extra: job.extra)
                        return (job, Array(items.prefix(60)),
                                nil)
                    } catch {
                        return (job, nil,
                                error.localizedDescription)
                    }
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueueNext() }
            for await (job, items, error) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let items {
                    // Keep this section to its own type
                    // when the catalog labels items; a
                    // catalog that labels everything else
                    // is trusted as-is rather than blanked.
                    let typed = items.filter {
                        acceptedTypes.contains(
                            $0.type.lowercased())
                    }
                    let kept = Self.dedupedItems(
                        store.kidsFiltered(
                            typed.isEmpty ? items : typed))
                    if !kept.isEmpty {
                        collected[job.rowID] = Row(
                            id: job.rowID, title: job.title,
                            items: kept)
                    }
                } else if firstError == nil {
                    firstError = error
                }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                // Manifest order, stable row identity.
                rows = jobs.compactMap {
                    collected[$0.rowID]
                }
                enqueueNext()
            }
        }
        if !Task.isCancelled, rows.isEmpty, let firstError {
            loadError = firstError
        }
    }
}

// MARK: - PIN entry with attempt limiting
//
// PINLockView's pad allowed unlimited guesses at a 4-digit
// PIN (10,000 combinations, no delay). This pad is the one
// RootView presents: 5 wrong attempts lock entry for 60 s,
// persisted in UserDefaults so dismissing/reopening the
// sheet (or relaunching) does not reset the count. Success
// clears the record. Verification itself is unchanged
// (store.verifyPINChallenge against the Keychain hashes).
private struct AttemptLimitedPINView: View {
    @EnvironmentObject private var store: AppStore
    let challenge: AppStore.PINChallenge
    @Environment(\.dismiss) private var dismiss

    @State private var pin = ""
    @State private var showError = false
    @State private var lockSecondsRemaining = 0
    /// Bumped on each failure to restart the ONE countdown
    /// task (task(id:) cancels the previous run). Spawning a
    /// fresh Task per failure stacked concurrent countdown
    /// loops all writing lockSecondsRemaining.
    @State private var countdownToken = 0
    @FocusState private var focusedDigit: String?

    private static let attemptsKey = "wamda.pinFailedAttempts"
    private static let lockUntilKey = "wamda.pinLockUntil"
    private static let maxAttempts = 5
    private static let lockDuration: TimeInterval = 60

    private var isLocked: Bool { lockSecondsRemaining > 0 }

    /// Attempts are per profile: failures record against
    /// every profile whose PIN this challenge accepts, and
    /// the lock reads the latest of theirs. One profile's
    /// failures never lock another profile's PIN (the old
    /// single global counter did). Keys match SettingsView's
    /// current-PIN gate ("<base>.<profileID>").
    private var profileIDs: [String] {
        var seen = Set<String>()
        return challenge.acceptedProfileIDs.filter {
            seen.insert($0).inserted
        }
    }

    private func cancel() {
        focusedDigit = nil
        // Only clear our own challenge: a stale sheet must
        // not cancel a newer challenge presented meanwhile.
        // RootView's pinChallenge onChange restores focus to
        // the chrome/Home after dismissal.
        if store.pinChallenge?.id == challenge.id {
            store.pinChallenge = nil
        }
        dismiss()
    }

    var body: some View {
        VStack(spacing: 36) {
            Image(systemName: isLocked
                  ? "lock.slash.fill" : "lock.fill")
                .font(.system(size: 64))
                .foregroundColor(Color.white)
            Text(store.tr(challenge.titleArabic,
                          challenge.titleEnglish))
                .font(.readex(size: 52, weight: .bold))
                .foregroundColor(store.palette.primaryText)
                .multilineTextAlignment(.center)
            HStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(index < pin.count
                              ? Color.white
                              : Color.white.opacity(0.2))
                        .frame(width: 30, height: 30)
                }
            }
            if isLocked {
                Text(store.tr(
                    "محاولات كثيرة خاطئة — جرّب بعد \(lockSecondsRemaining) ثانية",
                    "Too many wrong attempts — try again in \(lockSecondsRemaining)s"))
                    .foregroundColor(.red)
                    .font(.readex(size: 27, weight: .semibold))
            } else if showError {
                Text(store.tr(
                    "الرقم السري غير صحيح، جرّب مرة ثانية",
                    "Incorrect PIN, try again"))
                    .foregroundColor(.red)
                    .font(.readex(size: 27))
            }
            VStack(spacing: 18) {
                ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]],
                        id: \.self) { row in
                    HStack(spacing: 18) {
                        ForEach(row, id: \.self) { digit in
                            digitButton("\(digit)")
                        }
                    }
                }
                HStack(spacing: 18) {
                    Button {
                        pin = ""
                        showError = false
                    } label: {
                        Text(store.tr("مسح", "Clear"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                    .disabled(isLocked)
                    .opacity(isLocked ? 0.45 : 1)
                    digitButton("0")
                    // Cancel stays enabled while locked: the
                    // whole pad used to disable, trapping the
                    // user on a locked sheet for 60 s.
                    Button {
                        cancel()
                    } label: {
                        Text(store.tr("إلغاء", "Cancel"))
                            .frame(width: 150, height: 96)
                            .frostedGlass(cornerRadius: 18,
                                          opacity: 0.55)
                    }
                    .focused($focusedDigit, equals: "cancel")
                }
            }
            .font(.readex(size: 34, weight: .semibold))
            .foregroundColor(store.palette.primaryText)
            .buttonStyle(WamdaScaleFocusButtonStyle(
                scale: 1.06, cornerRadius: 18))
        }
        .padding(.horizontal, 72)
        .padding(.vertical, 56)
        .frostedGlass(cornerRadius: 32, opacity: 0.72)
        .padding(.horizontal, 90)
        .padding(.vertical, 60)
        .defaultFocus($focusedDigit, "5")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationBackground(.clear)
        .onExitCommand { cancel() }
        .onChange(of: isLocked) { _, locked in
            // Locking disables the focused digit, which would
            // drop focus entirely; park it on Cancel, and
            // return to the pad centre when the lock expires.
            focusedDigit = locked ? "cancel" : "5"
        }
        .task(id: countdownToken) {
            await refreshLockCountdown()
        }
    }

    private func digitButton(_ digit: String) -> some View {
        Button {
            guard !isLocked, pin.count < 4 else { return }
            pin += digit
            showError = false
            guard pin.count == 4 else { return }
            if store.verifyPINChallenge(pin) {
                Self.clearAttempts(profileIDs: profileIDs)
                focusedDigit = nil
                dismiss()
            } else {
                pin = ""
                showError = true
                Self.recordFailure(profileIDs: profileIDs)
                // Restart the single countdown task.
                countdownToken += 1
            }
        } label: {
            Text(digit)
                .frame(width: 150, height: 96)
                .frostedGlass(cornerRadius: 18, opacity: 0.55)
        }
        .focused($focusedDigit, equals: digit)
        .disabled(isLocked)
        .opacity(isLocked ? 0.45 : 1)
    }

    private static func recordFailure(profileIDs: [String]) {
        let defaults = UserDefaults.standard
        for profileID in profileIDs {
            let suffix = "." + profileID
            let attempts = defaults.integer(
                forKey: attemptsKey + suffix) + 1
            if attempts >= maxAttempts {
                defaults.set(
                    Date().addingTimeInterval(lockDuration)
                        .timeIntervalSince1970,
                    forKey: lockUntilKey + suffix)
                defaults.set(0, forKey: attemptsKey + suffix)
            } else {
                defaults.set(attempts,
                             forKey: attemptsKey + suffix)
            }
        }
    }

    private static func clearAttempts(profileIDs: [String]) {
        for profileID in profileIDs {
            UserDefaults.standard.removeObject(
                forKey: attemptsKey + "." + profileID)
            UserDefaults.standard.removeObject(
                forKey: lockUntilKey + "." + profileID)
        }
    }

    @MainActor
    private func refreshLockCountdown() async {
        while !Task.isCancelled {
            let until = profileIDs.map {
                UserDefaults.standard.double(
                    forKey: Self.lockUntilKey + "." + $0)
            }.max() ?? 0
            let remaining = Int(
                (until - Date().timeIntervalSince1970)
                    .rounded(.up))
            lockSecondsRemaining = max(remaining, 0)
            if remaining <= 0 { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
