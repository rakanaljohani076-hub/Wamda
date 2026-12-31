import SwiftUI
import AVFoundation
import UIKit

// MARK: - Mandatory sign-in gate (persistence)

/// Which way the user signed in. Persisted so the mandatory
/// login page never repeats on later launches: a returning
/// user goes straight from the intro to «من يشاهد؟».
enum WamdaAuthMethod: String {
    case stremio
    case nuvio
    case local
}

/// Sign-in / sync persistence for the launch gate. The
/// Stremio session key itself stays in the Keychain (see
/// StremioAccountService); this only records the chosen
/// method, its display label, and the last add-on sync, so
/// login + settings + add-ons + sync state all survive
/// relaunches and no step is repeated.
enum WamdaAuthGate {
    private static let methodKey = "wamda.auth.method"
    private static let labelKey = "wamda.auth.label"
    private static let signedInAtKey = "wamda.auth.signedInAt"
    private static let lastSyncAtKey = "wamda.auth.lastSyncAt"
    private static let lastSyncCountKey = "wamda.auth.lastSyncCount"

    static var method: WamdaAuthMethod? {
        UserDefaults.standard.string(forKey: methodKey)
            .flatMap(WamdaAuthMethod.init(rawValue:))
    }

    static var label: String? {
        UserDefaults.standard.string(forKey: labelKey)
    }

    static var lastSyncAt: Date? {
        let stamp = UserDefaults.standard
            .double(forKey: lastSyncAtKey)
        return stamp > 0
            ? Date(timeIntervalSince1970: stamp) : nil
    }

    static var lastSyncCount: Int {
        UserDefaults.standard.integer(forKey: lastSyncCountKey)
    }

    /// Signed in = a persisted method that is still valid.
    /// A Stremio method only counts while its Keychain
    /// session exists; a pre-existing Stremio connection
    /// (from Settings, before this gate existed) counts
    /// too, so existing users are never locked out.
    static var isSignedIn: Bool {
        if case .connected = StremioAccountService().state {
            return true
        }
        switch method {
        case .local, .nuvio:
            return !(label ?? "").isEmpty
        case .stremio, nil:
            return false
        }
    }

    static func record(method: WamdaAuthMethod, label: String,
                       syncedAddonCount: Int? = nil) {
        let defaults = UserDefaults.standard
        defaults.set(method.rawValue, forKey: methodKey)
        defaults.set(label, forKey: labelKey)
        defaults.set(Date().timeIntervalSince1970,
                     forKey: signedInAtKey)
        if let syncedAddonCount {
            defaults.set(Date().timeIntervalSince1970,
                         forKey: lastSyncAtKey)
            defaults.set(syncedAddonCount,
                         forKey: lastSyncCountKey)
        }
    }

    /// Logout confirmation "don't show again" (persisted).
    private static let hideSignOutWarningKey =
        "wamda.auth.hideSignOutWarning"
    static var hideSignOutWarning: Bool {
        get { UserDefaults.standard.bool(
            forKey: hideSignOutWarningKey) }
        set { UserDefaults.standard.set(
            newValue, forKey: hideSignOutWarningKey) }
    }

    static func signOut() {
        let defaults = UserDefaults.standard
        for key in [methodKey, labelKey, signedInAtKey,
                    lastSyncAtKey, lastSyncCountKey] {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Intro + mandatory login

/// Approved launch intro (2026-12-26): the animated
/// background alone for ~2 s (Shelby-like figure, face
/// covered by his flat cap, sharp jaw rim-lit, smoking;
/// the character is static, only the candle-like
/// background lights move), then a STRONG cinematic
/// camera focus/push-in on Tommy's face, then the
/// accounts/login over the darkened, blurred background.
/// The same focus movement plays when a login option is
/// pressed. NO app logo at any stage. Audio is the real
/// fireplace recording only, light but audible.
///
/// Login is mandatory (no guest, no skip) with three
/// options: Stremio, Nuvio, or a new in-app account
/// (external add-on links are added later from Settings).
/// Once signed in, later launches skip straight through.
/// Build 57 intro alternation, decided ONCE per
/// process: a @State initializer closure would flip
/// the flag on every SplashView struct recreation.
/// First launch of this build shows the throne.
enum IntroAlternation {
    static let throneThisLaunch: Bool = {
        let defaults = UserDefaults.standard
        let key = "wamda.intro.throneNext"
        let throne = defaults.object(forKey: key) == nil
            ? true : defaults.bool(forKey: key)
        defaults.set(!throne, forKey: key)
        return throne
    }()
}

struct SplashView: View {
    let soundEnabled: Bool
    /// Build 42: RootView sets this when the account is
    /// chosen and Home reveals, so the fireplace fades
    /// OUT with the Tommy layer instead of cutting off
    /// when this view is removed.
    var audioFadeOut: Bool = false
    let onFinished: () -> Void

    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    private enum Phase {
        case background
        case faceFocus
        case login
        case exiting
    }

    private enum LoginOption: String, CaseIterable {
        case stremio, nuvio, createAccount
    }

    @State private var phase: Phase = .background
    @State private var pushIn: CGFloat = 0
    @State private var slideProgress: CGFloat = 0
    @State private var loginOffset: CGFloat = 1100
    @State private var loginOpacity: CGFloat = 1
    @State private var backgroundOpacity: CGFloat = 0
    @State private var exitOpacity: CGFloat = 1
    @State private var selectedOption: LoginOption?
    @State private var formRevealed = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var emailInput = ""
    @State private var passwordInput = ""
    @State private var nameInput = ""
    @State private var manifestInput = ""
    @State private var finished = false
    @State private var started = false
    @State private var firePlayer: AVAudioPlayer?
    @FocusState private var focus: String?
    /// Build 57: two intros alternate per launch,
    /// never random — Tommy one launch, the throne
    /// the next. First launch of this build shows
    /// the throne; the flag flips as soon as the
    /// intro starts, so even a kill mid-intro keeps
    /// the alternation.
    @State private var throneIntro: Bool =
        IntroAlternation.throneThisLaunch
    /// Throne clip reached its end (or was skipped):
    /// freeze on the last frame behind the accounts.
    @State private var throneFrozen = false

    private static let gold = Color(
        red: 233 / 255, green: 196 / 255, blue: 106 / 255)

    private func film(_ duration: Double) -> Animation {
        .timingCurve(0.22, 0.61, 0.21, 1.0, duration: duration)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                background(size: geo.size)
                    .opacity(backgroundOpacity)
                    // Physical slide direction (RTL
                    // environment flipped offsets on
                    // device; sample C slides one way).
                    .environment(\.layoutDirection,
                                 .leftToRight)
                Color.black.opacity(0.18 * pushIn)
                RadialGradient(
                    colors: [.clear, .black.opacity(0.45)],
                    center: .center,
                    startRadius: geo.size.width * 0.25,
                    endRadius: geo.size.width * 0.75)
                    .opacity(pushIn)
                if phase == .login {
                    loginCard
                        .environment(
                            \.layoutDirection,
                            store.settings.language
                                .layoutDirection)
                        .compositingGroup()
                        .offset(x: loginOffset)
                        .opacity(loginOpacity)
                        .environment(\.layoutDirection,
                                     .leftToRight)
                }
                if phase == .background
                    || phase == .faceFocus {
                    skipButton
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .bottomTrailing)
                        .padding(.trailing, 72)
                        .padding(.bottom, 56)
                        // Physical bottom-RIGHT even in
                        // RTL (trailing is left there).
                        .environment(\.layoutDirection,
                                     .leftToRight)
                        .transition(.opacity)
                }
            }
            .frame(width: geo.size.width,
                   height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .opacity(exitOpacity)
        .focusEffectDisabled()
        // Any press skips the intro motion only — never
        // the mandatory login itself.
        .onPlayPauseCommand { skipIntroMotion() }
        .onExitCommand {
            if phase != .login { skipIntroMotion() }
        }
        .onAppear {
            guard !started else { return }
            started = true
            if soundEnabled {
                if throneIntro { startThroneSting() }
                else { startFireplace() }
            }
        }
        .task { await runTimeline() }
        .onChange(of: audioFadeOut) { _, fading in
            guard fading, let player = firePlayer else {
                return
            }
            // Fade OUT over the Home reveal crossfade;
            // stop only after silence.
            player.setVolume(0, fadeDuration: 1.25)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1.3) {
                player.stop()
            }
        }
        .onDisappear {
            // Safety net if removed without the fade
            // signal: still gradual, never a hard cut.
            let player = firePlayer
            firePlayer = nil
            player?.setVolume(0, fadeDuration: 1.25)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1.3) {
                player?.stop()
            }
        }
        .accessibilityLabel(store.tr("تسجيل الدخول",
                                     "Sign In"))
    }

    // MARK: Background + cinematic face focus

    @ViewBuilder
    private func background(size: CGSize) -> some View {
        // Approved sample C (انزلاق جانبي): the whole
        // background slides slowly sideways across the
        // 4.5 s intro; accounts/login then slide in
        // from the right over it. Slight overscale so
        // the slide never exposes an edge; no blur, so
        // quality stays full.
        // Throne: no sideways slide; a slight zoom
        // over the clip's end (pushIn), same light
        // dimming, no blur — accounts then slide in
        // from the right over the frozen last frame,
        // exactly like the Tommy background.
        let scale = throneIntro
            ? 1.02 + pushIn * 0.05
            : 1.24 + pushIn * 0.04
        let shiftX = throneIntro ? 0
            : size.width * 0.075
                - size.width * 0.15 * slideProgress
                - size.width * 0.02 * pushIn
        let shiftY: CGFloat = 0
        Group {
            if throneIntro,
               let url = Bundle.main.url(
                forResource: "throne-intro",
                withExtension: "mp4") {
                IntroVideoView(url: url, loops: false,
                               frozenAtEnd: throneFrozen)
            } else if let url = Bundle.main.url(
                forResource: "tv-background-candle-smoke",
                withExtension: "mp4") {
                IntroVideoView(url: url)
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.03, green: 0.10,
                              blue: 0.10),
                        Color(red: 0.10, green: 0.08,
                              blue: 0.04),
                        .black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
            }
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(scale)
        .offset(x: shiftX, y: shiftY)
        // No blur: Rakan asked the background keep its
        // full quality under focus/accounts; only the
        // light darkening above separates the UI.
    }

    private func runTimeline() async {
        // Focus starts directly on «تخطي» so one press
        // skips; it moves to login/accounts on its own
        // when that page opens. Same frozen skip
        // button on both intros.
        focus = "skip"
        if throneIntro {
            await runThroneTimeline()
            return
        }
        // Cinematic lead-in from black (Tommy must not
        // appear abruptly like a photo) + slow sideways
        // slide across the whole 4.5 s intro.
        // Hold pure black briefly so the first frame is
        // never Tommy at full brightness, then fade in.
        // Longer black hold + slower fade: Tommy
        // emerges cinematically, never pops. Fade
        // completes before accounts arrive at 2.8 s,
        // inside the same 4.5 s intro total.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (reduceMotion ? 0.1 : 0.55)) {
            withAnimation(self.film(
                self.reduceMotion ? 0.4 : 1.9)) {
                self.backgroundOpacity = 1
            }
        }
        // Slide starts under the black hold with a
        // gentle ease-in, so from the first visible
        // frame the sideways motion is already
        // continuous — no start hitch, no velocity
        // jump when the fade begins.
        withAnimation(.timingCurve(0.30, 0.0, 0.20, 1.0,
                                   duration: reduceMotion
                                       ? 0.4 : 4.5)) {
            slideProgress = 1
        }
        // Accounts/login start sliding in at 2.8 s and
        // settle by 4.0 s, inside the 4.5 s total.
        // The background push-in starts 0.25 s EARLIER
        // (same curve/duration/end state, skip button
        // still up) so its heaviest frames no longer
        // coincide with the accounts' first slide
        // frames — that coincidence read as a slight
        // lag on entrance (filmed 2026-12-26).
        try? await Task.sleep(
            for: .milliseconds(reduceMotion ? 400 : 2550))
        guard phase == .background else { return }
        withAnimation(film(reduceMotion ? 0.3 : 1.2)) {
            pushIn = 1
        }
        if !reduceMotion {
            try? await Task.sleep(for: .milliseconds(250))
            guard phase == .background else { return }
        }
        phase = .faceFocus
        if WamdaAuthGate.isSignedIn {
            // Picker slides in over this same moving
            // background (RootView), focus after settle.
            finish()
        } else {
            phase = .login
            withAnimation(film(reduceMotion ? 0.3 : 1.2)) {
                loginOffset = 0
                loginOpacity = 1
            }
            try? await Task.sleep(
                for: .milliseconds(reduceMotion ? 300 : 1200))
            guard phase == .login else { return }
            focus = LoginOption.stremio.rawValue
        }
    }

    /// Throne intro (build 57, approved clip + sting):
    /// fade from black like Tommy, clip plays once
    /// (8.2 s), slight zoom over its end, and only
    /// AFTER it ends do the accounts/login slide in
    /// from the right over the frozen last frame.
    private func runThroneTimeline() async {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (reduceMotion ? 0.1 : 0.3)) {
            withAnimation(self.film(
                self.reduceMotion ? 0.4 : 1.1)) {
                self.backgroundOpacity = 1
            }
        }
        // Slight zoom across the last ~2.4 s.
        try? await Task.sleep(
            for: .milliseconds(reduceMotion ? 400 : 5600))
        guard phase == .background else { return }
        withAnimation(film(reduceMotion ? 0.3 : 2.4)) {
            pushIn = 1
        }
        try? await Task.sleep(
            for: .milliseconds(reduceMotion ? 300 : 2400))
        guard phase == .background else { return }
        throneFrozen = true
        phase = .faceFocus
        if WamdaAuthGate.isSignedIn {
            finish()
        } else {
            phase = .login
            withAnimation(film(reduceMotion ? 0.3 : 1.2)) {
                loginOffset = 0
                loginOpacity = 1
            }
            try? await Task.sleep(
                for: .milliseconds(reduceMotion ? 300 : 1200))
            guard phase == .login else { return }
            focus = LoginOption.stremio.rawValue
        }
    }

    /// Approved dark strings sting, extracted from
    /// the approved clip so it stays in sync and can
    /// fade out with the Home crossfade. One shot,
    /// never loops; silence while idle on accounts.
    private func startThroneSting() {
        guard let url = Bundle.main.url(
            forResource: "throne-sting",
            withExtension: "mp3"),
              let player = try? AVAudioPlayer(
                contentsOf: url) else { return }
        player.numberOfLoops = 0
        player.volume = 0
        player.prepareToPlay()
        player.play()
        player.setVolume(0.9, fadeDuration: 0.35)
        firePlayer = player
    }

    private func skipIntroMotion() {
        guard phase == .background || phase == .faceFocus
        else { return }
        withAnimation(film(0.35)) {
            backgroundOpacity = 1
            pushIn = 1
            slideProgress = 1
        }
        if throneIntro {
            throneFrozen = true
            firePlayer?.setVolume(0, fadeDuration: 0.4)
        }
        phase = .faceFocus
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            guard phase == .faceFocus else { return }
            if WamdaAuthGate.isSignedIn {
                finish()
            } else {
                phase = .login
                withAnimation(film(0.6)) {
                    loginOffset = 0
                    loginOpacity = 1
                }
                focus = LoginOption.stremio.rawValue
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        phase = .exiting
        // The Tommy background + fireplace audio STAY
        // alive behind «من يشاهد؟» (moving while idle);
        // RootView fades this layer out and removes it
        // only after a profile is chosen. onDisappear
        // stops the audio then.
        onFinished()
    }

    /// Glass «تخطي» with skip icon, bottom-right,
    /// borders like the «شاهد الآن» button (warm gold
    /// to white gradient edge + soft glow).
    private var skipButton: some View {
        Button {
            skipIntroMotion()
        } label: {
            SkipIntroLabel(
                title: store.tr("تخطي", "Skip"),
                font: WamdaTypography.font(
                    store.settings, size: 26,
                    weight: .semibold))
        }
        // NOT .plain: on tvOS it draws the white focus
        // pill itself. Scale 1 + no glass border = no
        // focus treatment at all, per approved mock.
        .buttonStyle(WamdaScaleFocusButtonStyle(
            scale: 1, glassBorder: false))
        // Kill the system white focus blob he filmed;
        // the label's own subtle gold border is the
        // only focus treatment, like other buttons.
        .focusEffectDisabled()
        .focused($focus, equals: "skip")
        .accessibilityLabel(store.tr("تخطي المقدمة",
                                     "Skip intro"))
    }

    /// Fireplace recording only — light but audible.
    private func startFireplace() {
        guard let url = Bundle.main.url(
            forResource: "fireplace-crackle-real",
            withExtension: "mp3"),
              let player = try? AVAudioPlayer(
                contentsOf: url) else { return }
        player.numberOfLoops = -1
        player.volume = 0
        player.prepareToPlay()
        player.play()
        // Fade IN with the cinematic background reveal
        // (same final level, gradual entrance).
        player.setVolume(0.22, fadeDuration: 2.4)
        firePlayer = player
    }

    // MARK: Login card

    private var loginCard: some View {
        HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 22) {
                Text(store.tr("تسجيل الدخول", "Sign In"))
                    .font(.system(size: 52, weight: .bold))
                    .foregroundColor(.white)
                Text(store.tr(
                    "اختر طريقة الدخول — إضافاتك وإعداداتك تنحفظ وما تتكرر الخطوة كل مرة.",
                    "Choose how to sign in — your add-ons and settings are saved, so this step never repeats."))
                    .font(.system(size: 26))
                    .foregroundColor(.white.opacity(0.75))
                    .fixedSize(horizontal: false,
                               vertical: true)
                if let selectedOption, formRevealed {
                    optionForm(selectedOption)
                } else {
                    ForEach(LoginOption.allCases,
                            id: \.rawValue) { option in
                        optionButton(option)
                    }
                }
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 25))
                        .foregroundColor(
                            Color(red: 1, green: 0.55,
                                  blue: 0.45))
                        .fixedSize(horizontal: false,
                                   vertical: true)
                }
            }
            .padding(44)
            .frame(width: 760)
            .background(
                Color.black.opacity(0.55),
                in: RoundedRectangle(cornerRadius: 32,
                                     style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 32,
                                 style: .continuous)
                    .stroke(Color.white.opacity(0.14),
                            lineWidth: 2))
            .padding(.trailing, 110)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func optionTitle(_ option: LoginOption) -> String {
        switch option {
        case .stremio:
            return store.tr("تسجيل الدخول بحساب Stremio",
                            "Sign in with Stremio")
        case .nuvio:
            return store.tr("تسجيل الدخول بحساب Nuvio",
                            "Sign in with Nuvio")
        case .createAccount:
            return store.tr("إنشاء حساب جديد",
                            "Create a New Account")
        }
    }

    private func optionSubtitle(
        _ option: LoginOption) -> String {
        switch option {
        case .stremio:
            return store.tr(
                "تتزامن إضافات حسابك مباشرة",
                "Your account add-ons sync directly")
        case .nuvio:
            return store.tr(
                "اربط إضافاتك من Nuvio برابطها",
                "Link your Nuvio add-ons by their URL")
        case .createAccount:
            return store.tr(
                "وبعدها تضيف رابط إضافات خارجي من الإعدادات، مثل AIOStreams",
                "Then add an external add-ons link from Settings, e.g. AIOStreams")
        }
    }

    private func optionButton(
        _ option: LoginOption) -> some View {
        Button {
            choose(option)
        } label: {
            IntroOptionLabel(title: optionTitle(option),
                             subtitle: optionSubtitle(option),
                             gold: Self.gold)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: option.rawValue)
        .disabled(busy)
    }

    /// Pressing a login option replays the same strong
    /// focus movement on Tommy's face before its form
    /// appears (approved movement, both places).
    private func choose(_ option: LoginOption) {
        guard !busy else { return }
        errorText = nil
        selectedOption = option
        formRevealed = false
        withAnimation(film(0.25)) { pushIn = 0.85 }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            withAnimation(film(reduceMotion ? 0.3 : 0.95)) {
                pushIn = 1.15
            }
            try? await Task.sleep(
                for: .milliseconds(reduceMotion ? 320 : 980))
            withAnimation(film(0.45)) {
                pushIn = 1
                formRevealed = true
            }
            focus = "field-\(option.rawValue)"
        }
    }

    private func backToOptions() {
        guard !busy else { return }
        errorText = nil
        passwordInput = ""
        withAnimation(film(0.4)) {
            formRevealed = false
            selectedOption = nil
        }
        focus = LoginOption.stremio.rawValue
    }

    @ViewBuilder
    private func optionForm(
        _ option: LoginOption) -> some View {
        switch option {
        case .stremio:
            field(store.tr("البريد الإلكتروني", "Email"),
                  text: $emailInput, secure: false,
                  focusID: "field-stremio")
            field(store.tr("كلمة المرور", "Password"),
                  text: $passwordInput, secure: true,
                  focusID: "field-stremio-password")
            Text(store.tr(
                "كلمة المرور تُستخدم للدخول فقط ولا تُحفظ — الجلسة تنحفظ في Keychain.",
                "The password is used only to sign in and is never stored — the session lives in the Keychain."))
                .font(.system(size: 23))
                .foregroundColor(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
            primaryButton(
                busy ? store.tr("جارٍ تسجيل الدخول…",
                                "Signing in…")
                     : store.tr("تسجيل الدخول", "Sign In"),
                focusID: "submit-stremio",
                enabled: !emailInput.trimmingCharacters(
                    in: .whitespaces).isEmpty
                    && !passwordInput.isEmpty
            ) { Task { await signInStremio() } }
        case .nuvio:
            Text(store.tr(
                "Nuvio ما يوفر واجهة حسابات عامة موثقة نقدر نربطها بأمان، فما نخترع طريقة دخول غير رسمية. الصق رابط manifest أي إضافة من إضافاتك في Nuvio وبتتزامن هنا وتنحفظ.",
                "Nuvio offers no verifiable public account API, so we don't invent an unofficial sign-in. Paste the manifest link of any of your Nuvio add-ons and it syncs here and is saved."))
                .font(.system(size: 25))
                .foregroundColor(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            field(store.tr("رابط manifest الإضافة",
                           "Add-on manifest link"),
                  text: $manifestInput, secure: false,
                  focusID: "field-nuvio")
            primaryButton(
                busy ? store.tr("جارٍ الربط…", "Linking…")
                     : store.tr("ربط ومزامنة الإضافة",
                                "Link & Sync Add-on"),
                focusID: "submit-nuvio",
                enabled: !manifestInput.trimmingCharacters(
                    in: .whitespaces).isEmpty
            ) { Task { await linkNuvioAddon() } }
        case .createAccount:
            field(store.tr("اسم الحساب", "Account name"),
                  text: $nameInput, secure: false,
                  focusID: "field-createAccount")
            Text(store.tr(
                "حسابك ينحفظ على هذا الجهاز. بعد الدخول تقدر تضيف رابط إضافات خارجي مثل AIOStreams من الإعدادات ← الإضافات.",
                "Your account is saved on this device. After signing in, add an external add-ons link such as AIOStreams from Settings → Add-ons."))
                .font(.system(size: 23))
                .foregroundColor(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
            primaryButton(
                store.tr("إنشاء الحساب والدخول",
                         "Create Account & Enter"),
                focusID: "submit-createAccount",
                enabled: !nameInput.trimmingCharacters(
                    in: .whitespaces).isEmpty
            ) { createLocalAccount() }
        }
        Button {
            backToOptions()
        } label: {
            Text(store.tr("رجوع", "Back"))
                .font(.system(size: 27, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 30)
                .padding(.vertical, 14)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: "back")
        .disabled(busy)
    }

    private func field(_ title: String,
                       text: Binding<String>,
                       secure: Bool,
                       focusID: String) -> some View {
        Group {
            if secure {
                SecureField(title, text: text)
            } else {
                TextField(title, text: text)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 30))
        .foregroundColor(.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .background(
            Color.white.opacity(
                focus == focusID ? 0.10 : 0.06),
            in: RoundedRectangle(cornerRadius: 18,
                                 style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18,
                             style: .continuous)
                .stroke(focus == focusID
                        ? Self.gold.opacity(0.9)
                        : Color.white.opacity(0.18),
                        lineWidth: focus == focusID ? 3 : 2))
        .shadow(color: focus == focusID
                ? Self.gold.opacity(0.35) : .clear,
                radius: 18)
        .focused($focus, equals: focusID)
        .disabled(busy)
        .animation(.easeOut(duration: 0.25), value: focus)
    }

    private func primaryButton(_ title: String,
                               focusID: String,
                               enabled: Bool,
                               action: @escaping () -> Void)
        -> some View {
        Button(action: action) {
            IntroPrimaryLabel(title: title, gold: Self.gold)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: focusID)
        .disabled(busy || !enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    // MARK: Sign-in actions (existing services reused)

    @MainActor
    private func signInStremio() async {
        guard !busy else { return }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            let label = try await StremioAccountService()
                .login(email: emailInput,
                       password: passwordInput)
            passwordInput = ""
            var imported = 0
            let urls = try await StremioAccountService()
                .fetchAddonManifestURLs()
            for url in urls {
                if (try? await store.importAddon(
                    manifestURL: url)) != nil {
                    imported += 1
                }
            }
            WamdaAuthGate.record(method: .stremio,
                                 label: label,
                                 syncedAddonCount: imported)
            store.flushPersistence()
            finish()
        } catch {
            passwordInput = ""
            errorText = (error as? LocalizedError)?
                .errorDescription
                ?? error.localizedDescription
        }
    }

    @MainActor
    private func linkNuvioAddon() async {
        guard !busy else { return }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            try await store.importAddon(
                manifestURL: manifestInput)
            WamdaAuthGate.record(method: .nuvio,
                                 label: "Nuvio",
                                 syncedAddonCount: 1)
            store.flushPersistence()
            finish()
        } catch {
            errorText = (error as? LocalizedError)?
                .errorDescription
                ?? error.localizedDescription
        }
    }

    private func createLocalAccount() {
        let name = String(nameInput
            .trimmingCharacters(in: .whitespaces)
            .prefix(40))
        guard !name.isEmpty else { return }
        if !store.profiles.contains(where: {
            $0.name == name
        }) {
            store.addProfile(name: name)
        }
        WamdaAuthGate.record(method: .local, label: name)
        store.flushPersistence()
        finish()
    }
}

/// Login option row: gold border + glow on focus, exactly
/// the approved focus treatment.
private struct IntroOptionLabel: View {
    @Environment(\.isFocused) private var isFocused
    let title: String
    let subtitle: String
    let gold: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.white)
            Text(subtitle)
                .font(.system(size: 25))
                .foregroundColor(
                    Color(red: 243 / 255, green: 234 / 255,
                          blue: 216 / 255)
                        .opacity(isFocused ? 1 : 0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(
            Color.white.opacity(isFocused ? 0.10 : 0.05),
            in: RoundedRectangle(cornerRadius: 20,
                                 style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20,
                             style: .continuous)
                .stroke(isFocused
                        ? gold
                        : Color.white.opacity(0.16),
                        lineWidth: isFocused ? 3 : 2))
        .shadow(color: isFocused
                ? gold.opacity(0.35) : .clear, radius: 22)
        .scaleEffect(isFocused ? 1.03 : 1)
        .animation(
            .timingCurve(0.22, 0.61, 0.21, 1.0,
                         duration: 0.32),
            value: isFocused)
    }
}

private struct IntroPrimaryLabel: View {
    @Environment(\.isFocused) private var isFocused
    let title: String
    let gold: Color

    var body: some View {
        Text(title)
            .font(.system(size: 32, weight: .bold))
            .foregroundColor(
                Color(red: 0.10, green: 0.08, blue: 0.03))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .background(
                gold,
                in: RoundedRectangle(cornerRadius: 18,
                                     style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18,
                                 style: .continuous)
                    .stroke(isFocused
                            ? Color.white : gold,
                            lineWidth: isFocused ? 3 : 2))
            .shadow(color: isFocused
                    ? gold.opacity(0.45) : .clear,
                    radius: 24)
            .scaleEffect(isFocused ? 1.03 : 1)
            .animation(
                .timingCurve(0.22, 0.61, 0.21, 1.0,
                             duration: 0.32),
                value: isFocused)
    }
}

/// Tommy intro background alone (moving), reused
/// behind «من يشاهد؟» when the splash itself is off,
/// so profiles never sit over Home.
struct IntroBackgroundView: View {
    @State private var slide: CGFloat = 0
    @State private var fadeIn: CGFloat = 0
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let url = Bundle.main.url(
                    forResource: "tv-background-candle-smoke",
                    withExtension: "mp4") {
                    IntroVideoView(url: url)
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .scaleEffect(1.24)
                        .offset(x: geo.size.width * 0.075
                                - geo.size.width * 0.15 * slide)
                        .opacity(fadeIn)
                        .onAppear {
                            // Same cinematic lead-in as
                            // the splash: black hold,
                            // slow fade, slide already
                            // moving underneath.
                            withAnimation(.timingCurve(
                                0.30, 0.0, 0.20, 1.0,
                                duration: 4.5)) {
                                slide = 1
                            }
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 0.55) {
                                withAnimation(.timingCurve(
                                    0.22, 0.61, 0.21, 1.0,
                                    duration: 1.9)) {
                                    fadeIn = 1
                                }
                            }
                        }
                }
                // Very light darkening only — no blur,
                // background quality stays full.
                Color.black.opacity(0.18)
            }
            .frame(width: geo.size.width,
                   height: geo.size.height)
            .clipped()
            .environment(\.layoutDirection, .leftToRight)
        }
        .ignoresSafeArea()
    }
}

/// Glass skip label: ultra-thin material, «شاهد الآن»
/// style gradient border (gold → white), gold glow
/// while focused.
private struct SkipIntroLabel: View {
    // Approved mock exactly: small light-glass pill,
    // white 11% fill, thin white 43% border, white
    // text/icon, NO focus highlight/glow/scale ever.
    let title: String
    let font: Font

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(font)
                .foregroundColor(.white.opacity(0.94))
                .lineLimit(1)
                .fixedSize()
            Image(systemName: "forward.end.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white.opacity(0.92))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 11)
        .background(
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.11)))
        .overlay(
            Capsule(style: .continuous)
                .stroke(Color.white.opacity(0.43),
                        lineWidth: 1))
    }
}

/// Looping, muted background video (the character stays
/// static; only the candle-like lights move).
private struct IntroVideoView: UIViewRepresentable {
    let url: URL
    var loops: Bool = true
    var frozenAtEnd: Bool = false

    func makeUIView(context: Context) -> IntroVideoUIView {
        IntroVideoUIView(url: url, loops: loops)
    }

    func updateUIView(_ uiView: IntroVideoUIView,
                      context: Context) {
        if frozenAtEnd { uiView.freezeAtEnd() }
    }
}

private final class IntroVideoUIView: UIView {
    private let queuePlayer: AVQueuePlayer
    private var looper: AVPlayerLooper?

    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    private let loops: Bool
    private var froze = false

    init(url: URL, loops: Bool = true) {
        self.loops = loops
        let item = AVPlayerItem(url: url)
        // Pre-warm: buffer ahead so the first visible
        // frame is already moving, never a hitch or
        // a frozen poster while the decoder spins up.
        // The view/layer stay pure black until then.
        item.preferredForwardBufferDuration = 2
        queuePlayer = AVQueuePlayer(playerItem: item)
        super.init(frame: .zero)
        if loops {
            looper = AVPlayerLooper(player: queuePlayer,
                                    templateItem: item)
        } else {
            // One shot: hold the last frame behind
            // the accounts instead of restarting.
            queuePlayer.actionAtItemEnd = .pause
        }
        queuePlayer.isMuted = true
        // Local file: don't stall-wait; a late first
        // frame read as intro lag on device.
        queuePlayer.automaticallyWaitsToMinimizeStalling
            = false
        backgroundColor = .black
        isOpaque = true
        if let layer = layer as? AVPlayerLayer {
            layer.player = queuePlayer
            layer.videoGravity = .resizeAspectFill
            layer.isOpaque = true
            layer.backgroundColor =
                UIColor.black.cgColor
        }
        // Do NOT preroll here: preroll(atRate:) throws
        // an NSException when the player is not yet
        // readyToPlay (Apple docs), and in init the
        // status is always .unknown — that crashed the
        // app instantly at launch in rounds 4/5
        // (2026-12-26). play() alone starts playback
        // as soon as the local file is ready.
        queuePlayer.play()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Skip/end: land on the last frame and hold it.
    func freezeAtEnd() {
        guard !loops, !froze else { return }
        froze = true
        guard let item = queuePlayer.currentItem else {
            queuePlayer.pause()
            return
        }
        let duration = item.duration
        if duration.isNumeric, duration.seconds > 0.2 {
            let target = CMTime(
                seconds: duration.seconds - 0.1,
                preferredTimescale: 600)
            queuePlayer.seek(
                to: target,
                toleranceBefore: .zero,
                toleranceAfter: .zero) { [weak self] _ in
                self?.queuePlayer.pause()
            }
        } else {
            queuePlayer.pause()
        }
    }

    deinit {
        queuePlayer.pause()
    }
}
