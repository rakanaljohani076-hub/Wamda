import Foundation
import Security

// MARK: - Keychain

/// Minimal Keychain wrapper for secrets (account tokens, Trakt/TMDB tokens).
/// Secrets are never stored in code, UserDefaults, or exported settings.
///
/// Signing note (item 16): no explicit access group is set, so items
/// live in the default group `<TeamID>.<bundleID>`. If Signulous
/// re-signs with a different team or bundle ID, previously saved
/// keys become inaccessible and accounts look disconnected — that
/// is an identity change, not data the app can recover. Keeping
/// the same bundle ID + certificate across updates avoids it.
enum KeychainStore {
    private static let service = "com.rakan.wamda"

    /// In-memory mirror of values this process has already
    /// read or verified-written (round 10 perf): token/key
    /// loads sat on hot paths (ratings signature, TMDB
    /// identify, Trakt credential checks, the add-on refs
    /// save on every persistence flush) and each one was a
    /// SecItem round-trip. Only this process writes these
    /// items, and save/delete below update the mirror only
    /// after an uncached read-back verifies the Keychain
    /// state, so the mirror can never claim a write the
    /// Keychain rejected. A re-save of the identical value
    /// is a no-op (it was verified when it entered the
    /// mirror).
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache:
        [String: String] = [:]

    private static func cachedValue(_ key: String) -> String? {
        cacheLock.withLock { cache[key] }
    }

    private static func storeInCache(_ value: String?,
                                     for key: String) {
        cacheLock.withLock {
            if let value {
                if cache.count >= 64, cache[key] == nil {
                    cache.removeAll()
                }
                cache[key] = value
            } else {
                cache.removeValue(forKey: key)
            }
        }
    }

    /// Returns false when the Keychain rejected the write (e.g.
    /// stripped entitlements) instead of failing silently.
    /// Updates in place first: the old delete-then-add order
    /// destroyed the previous secret whenever the add failed.
    /// Success is verified by reading the value back, so a
    /// "saved" key that is not actually readable (access-group
    /// mismatch after re-signing) is reported as failure.
    /// Secrets are short; a huge value is a bug or hostile
    /// input, and oversized Keychain items fail unpredictably.
    static let maxValueBytes = 65_536

    @discardableResult
    static func save(_ value: String, for key: String) -> Bool {
        guard !key.isEmpty, key.count <= 200 else { return false }
        guard !value.isEmpty else { return delete(key) }
        guard value.utf8.count <= maxValueBytes else {
            return false
        }
        // Identical re-save (persistence flushes rewrite the
        // add-on refs every time): the mirrored value was
        // verified against the Keychain when it was stored.
        if cachedValue(key) == value { return true }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        // Update carries only the value: changing accessibility
        // via SecItemUpdate is rejected on some OS versions,
        // which would fail every overwrite of an existing key.
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        var status = SecItemUpdate(query as CFDictionary,
                                   attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (name, attribute) in attributes {
                add[name] = attribute
            }
            add[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecDuplicateItem {
                // Raced with another writer: update what is there.
                status = SecItemUpdate(query as CFDictionary,
                                       attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess else { return false }
        // Verify with an UNCACHED read: the mirror must not
        // be able to vouch for its own write.
        let verified = loadUncached(key) == value
        if verified { storeInCache(value, for: key) }
        return verified
    }

    static func load(_ key: String) -> String? {
        if let cached = cachedValue(key) { return cached }
        let value = loadUncached(key)
        if let value { storeInCache(value, for: key) }
        return value
    }

    private static func loadUncached(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data,
              data.count <= maxValueBytes,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    /// True only when the item is gone afterwards (already-absent
    /// counts). Callers that report "disconnected / key removed"
    /// must check this instead of assuming the delete worked.
    @discardableResult
    static func delete(_ key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess
                || status == errSecItemNotFound else { return false }
        let gone = loadUncached(key) == nil
        if gone { storeInCache(nil, for: key) }
        return gone
    }

    enum Keys {
        static func accountToken(_ provider: AccountProvider) -> String {
            "account.\(provider.rawValue).token"
        }
        /// Stremio authKey (Keychain only; the password is never stored).
        static let stremioAuthKey = "account.stremio.token"
        /// Display label (email) for the connected Stremio account.
        static let stremioAccountLabel = "account.stremio.label"
        static let realDebridAPIKey = "debrid.realDebrid.apiKey"
        static let torBoxAPIKey = "debrid.torBox.apiKey"
        static let traktToken = "sync.trakt.token"
        // Trakt OAuth (user's own API app; see TraktService). All of
        // these live in the Keychain only — never code or UserDefaults.
        static let traktClientID = "sync.trakt.clientID"
        static let traktClientSecret = "sync.trakt.clientSecret"
        static let traktAccessToken = "sync.trakt.accessToken"
        static let traktRefreshToken = "sync.trakt.refreshToken"
        static let traktTokenExpiry = "sync.trakt.tokenExpiry"
        static let tmdbToken = "sync.tmdb.token"
        static let omdbAPIKey = "ratings.omdb.apiKey"
    }
}


// MARK: - Secret redaction & bounded HTTP (shared by services)
//
// Server error bodies and URLError descriptions can echo back
// request URLs (manifest URLs carry baked API keys in path AND
// query), tokens, or credentials. Anything shown to the user or
// stored in a status string goes through `scrub` first.

enum SecretRedactor {
    static func scrub(_ text: String,
                      secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where secret.count >= 4 {
            result = result.replacingOccurrences(
                of: secret, with: "•••")
        }
        let patterns: [(String, String)] = [
            // Any URL (path segments carry config keys too).
            ("(?i)\\b[a-z][a-z0-9+.-]*://\\S+", "[رابط]"),
            ("(?i)\\bmagnet:\\?\\S+", "[رابط]"),
            // key=value / key: value credential pairs.
            ("(?i)\\b(api[_-]?key|apikey|token|authkey|access[_-]?token|refresh[_-]?token|client[_-]?secret|password|secret|authorization)\\b\\s*[:=]\\s*\\S+",
             "$1=•••"),
            ("(?i)\\bBearer\\s+\\S+", "Bearer •••"),
            // Long opaque tokens (keys/hashes) standing alone.
            ("\\b[A-Za-z0-9_\\-]{32,}\\b", "•••"),
            ("\\b[0-9a-fA-F]{40}\\b", "•••")
        ]
        for (pattern, replacement) in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: pattern) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex...,
                               in: result),
                withTemplate: replacement)
        }
        result = result.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if result.count > 240 {
            result = String(result.prefix(240)) + "…"
        }
        return result.isEmpty ? "خطأ غير معروف" : result
    }

    /// Strict URL shape for user/account-supplied endpoints:
    /// http(s) only, a real host, no embedded credentials,
    /// bounded length, no whitespace/control characters.
    static func isAcceptableWebURL(_ raw: String,
                                   requireHTTPS: Bool = false)
        -> Bool {
        let value = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard value.count >= 12, value.count <= 4_096,
              !value.contains(where: {
                  $0.isWhitespace || $0.isNewline
              }),
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "https"
                || (scheme == "http" && !requireHTTPS),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil
        else { return false }
        return true
    }
}

/// Priority for the shared network/artwork gates. Visible,
/// user-waiting work (streams, meta, on-screen posters)
/// jumps ahead of background work (subtitles, prefetch).
enum GatePriority: Int, Sendable {
    case low = 0
    case normal = 1
    case high = 2
    /// Build 44: the CURRENT title's player clearlogo
    /// only. Above every visible poster/backdrop/episode/
    /// cast fetch, so joining a queued detail-page warm
    /// (see Token.promote) puts the logo at the head of
    /// the queue instead of behind the whole detail page.
    case critical = 3
}

enum ConcurrencyGateError: Error {
    /// Queue was full and this request was not important
    /// enough to evict a lower-priority waiter.
    case dropped
}

/// Bounded-concurrency gate with priorities and real
/// cancellation (round 10 perf): a waiter whose task is
/// cancelled (page left, focus moved on) leaves the queue
/// instead of holding a slot later for work nobody wants.
/// Optionally bounds the queue: when full, a higher-
/// priority arrival evicts the newest lowest-priority
/// waiter (artwork prefetch), and a low-priority arrival
/// is dropped outright instead of piling up unbounded.
final class ConcurrencyGate: @unchecked Sendable {
    fileprivate final class Waiter: @unchecked Sendable {
        var priority: GatePriority
        var continuation:
            CheckedContinuation<Void, Error>?
        var granted = false
        var cancelled = false
        var dropped = false
        init(priority: GatePriority) {
            self.priority = priority
        }
    }

    private let limit: Int
    private let lock = NSLock()
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// True when the queue already holds `count` waiters
    /// (artwork uses this to skip starting prefetch work
    /// that would only be dropped).
    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    /// Handle for one gate acquisition, created BEFORE
    /// the acquiring task starts so a later, more urgent
    /// joiner of the same work can promote the queued
    /// waiter in place (build 44 logo: the player joins
    /// the detail page's in-flight logo warm and raises
    /// it to .critical instead of inheriting its FIFO
    /// place behind backdrop/poster/episodes/cast).
    final class Token: @unchecked Sendable {
        fileprivate let waiter: Waiter
        fileprivate weak var gate: ConcurrencyGate?
        fileprivate init(waiter: Waiter,
                         gate: ConcurrencyGate) {
            self.waiter = waiter
            self.gate = gate
        }

        /// Raise the queued waiter's priority (never
        /// lowers it; no-op once granted/cancelled/
        /// dropped, or before it has queued — in that
        /// case the higher priority is simply what it
        /// queues with).
        func promote(to priority: GatePriority) {
            gate?.promote(waiter, to: priority)
        }
    }

    func makeToken(priority: GatePriority) -> Token {
        Token(waiter: Waiter(priority: priority), gate: self)
    }

    private func promote(_ waiter: Waiter,
                         to priority: GatePriority) {
        lock.withLock {
            guard priority.rawValue > waiter.priority.rawValue,
                  !waiter.granted, !waiter.cancelled,
                  !waiter.dropped else { return }
            waiter.priority = priority
            // Re-place in the queue at the new tier
            // (FIFO within it: behind existing waiters
            // of the same priority).
            if waiters.contains(where: { $0 === waiter }) {
                waiters.removeAll { $0 === waiter }
                insert(waiter)
            }
        }
    }

    func acquire(priority: GatePriority = .normal,
                 maxWaiters: Int? = nil,
                 evictLowerPriority: Bool = false)
        async throws {
        try await acquire(
            token: makeToken(priority: priority),
            maxWaiters: maxWaiters,
            evictLowerPriority: evictLowerPriority)
    }

    func acquire(token: Token,
                 maxWaiters: Int? = nil,
                 evictLowerPriority: Bool = false)
        async throws {
        if Task.isCancelled { throw CancellationError() }
        let waiter = token.waiter
        // Read under the lock: a promotion may have
        // landed between token creation and here.
        let priority = lock.withLock { waiter.priority }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation:
                    CheckedContinuation<Void, Error>) in
                var resume: Result<Void, Error>?
                var evicted: Waiter?
                self.lock.withLock {
                    if waiter.cancelled {
                        resume = .failure(CancellationError())
                    } else if self.active < self.limit {
                        self.active += 1
                        waiter.granted = true
                        resume = .success(())
                    } else if let maxWaiters,
                              self.waiters.count >= maxWaiters {
                        if evictLowerPriority,
                           let index = self.waiters
                               .lastIndex(where: {
                                   $0.priority.rawValue
                                       < priority.rawValue
                               }) {
                            evicted = self.waiters
                                .remove(at: index)
                            evicted?.dropped = true
                            waiter.continuation = continuation
                            self.insert(waiter)
                        } else {
                            waiter.dropped = true
                            resume = .failure(
                                ConcurrencyGateError.dropped)
                        }
                    } else {
                        waiter.continuation = continuation
                        self.insert(waiter)
                    }
                }
                if let evicted {
                    evicted.continuation?.resume(
                        throwing:
                            ConcurrencyGateError.dropped)
                    evicted.continuation = nil
                }
                if let resume {
                    continuation.resume(with: resume)
                }
            }
        } onCancel: {
            var pending:
                CheckedContinuation<Void, Error>?
            self.lock.withLock {
                waiter.cancelled = true
                if !waiter.granted, !waiter.dropped {
                    self.waiters.removeAll { $0 === waiter }
                    pending = waiter.continuation
                    waiter.continuation = nil
                }
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    /// Insert keeping higher priority first, FIFO within
    /// one priority. Caller holds the lock.
    private func insert(_ waiter: Waiter) {
        let index = waiters.firstIndex {
            $0.priority.rawValue < waiter.priority.rawValue
        } ?? waiters.count
        waiters.insert(waiter, at: index)
    }

    func release() {
        var next: Waiter?
        lock.withLock {
            // Skip waiters cancelled/dropped while queued
            // (their continuations were already resumed).
            while let first = waiters.first {
                waiters.removeFirst()
                if first.cancelled || first.dropped {
                    continue
                }
                next = first
                break
            }
            if let next {
                // Slot transfers; active is unchanged.
                next.granted = true
            } else {
                active = max(0, active - 1)
            }
        }
        if let next {
            next.continuation?.resume()
            next.continuation = nil
        }
    }
}

/// One gate for ordinary service HTTP (add-on JSON via
/// AddonClient, BoundedHTTP callers): ~12 concurrent
/// requests app-wide instead of every subsystem fanning
/// out independently and starving the visible page.
/// Artwork keeps its own smaller gate (6) so poster
/// floods cannot crowd out streams/meta either.
enum SharedNetworkGate {
    static let gate = ConcurrencyGate(limit: 12)
}

/// Bounded response download: URLSession.data(for:) buffers
/// the whole body with no cap, so a hostile/broken endpoint
/// can exhaust memory with a multi-GB "JSON" response. This
/// cancels as soon as `limit` is exceeded, rejects non-HTTPS
/// redirects, and strips credential headers when a redirect
/// crosses hosts.
enum BoundedHTTP {
    enum Failure: Error {
        case tooLarge
        case insecureRedirect
    }

    /// ONE shared ephemeral session (round 10 perf): the
    /// old code built a fresh URLSession per request, so
    /// every call paid a new connection + TLS handshake
    /// and invalidateAndCancel threw the pool away.
    /// Ephemeral + no URLCache keeps api_key/token URLs
    /// out of any on-disk cache exactly as before; the
    /// per-request delegate (task.delegate) keeps the
    /// byte cap and redirect rules per call. Connection
    /// reuse is the win, not response caching.
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy =
            .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = 30
        // Total-resource ceiling; the per-call deadline
        // below is the real bound (it also covers gate
        // queue time).
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    static func data(for request: URLRequest,
                     limit: Int,
                     priority: GatePriority = .normal)
        async throws -> (Data, URLResponse) {
        // Idle timeout the caller asked for; the TOTAL
        // deadline is twice that (min 30 s), matching the
        // old timeoutIntervalForResource — a slow-drip
        // body can no longer hold the call past it, and
        // time spent queued at the shared gate counts.
        let idle = request.timeoutInterval > 0
            ? request.timeoutInterval : 30
        let total = max(idle * 2, 30)
        return try await withDeadline(total) {
            try await SharedNetworkGate.gate.acquire(
                priority: priority)
            do {
                let delegate = Delegate(limit: limit)
                let result = try await delegate.run(
                    session: sharedSession,
                    request: request)
                SharedNetworkGate.gate.release()
                return result
            } catch {
                SharedNetworkGate.gate.release()
                throw error
            }
        }
    }

    /// Overall-deadline race: cancels the loser, so a
    /// queued/slow-drip request actually stops instead
    /// of merely being abandoned by its caller.
    private static func withDeadline<T>(
        _ seconds: Double,
        _ operation: @escaping () async throws -> T)
        async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds:
                        UInt64(seconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            guard let first = try await group.next() else {
                throw URLError(.badServerResponse)
            }
            group.cancelAll()
            return first
        }
    }

    private final class Delegate: NSObject,
        URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private var buffer = Data()
        private var response: URLResponse?
        private var continuation:
            CheckedContinuation<(Data, URLResponse), Error>?
        private var finished = false
        private let lock = NSLock()

        init(limit: Int) { self.limit = limit }

        private var task: URLSessionDataTask?

        func run(session: URLSession,
                 request: URLRequest) async throws
            -> (Data, URLResponse) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    continuation in
                    lock.lock()
                    self.continuation = continuation
                    let dataTask = session.dataTask(
                        with: request)
                    // Per-task delegate on the shared
                    // session (tvOS 15+): byte cap and
                    // redirect rules stay per call.
                    dataTask.delegate = self
                    task = dataTask
                    lock.unlock()
                    dataTask.resume()
                }
            } onCancel: {
                lock.lock()
                let dataTask = task
                lock.unlock()
                dataTask?.cancel()
            }
        }

        private func finish(
            _ result: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url,
                  url.scheme?.lowercased() == "https" else {
                finish(.failure(Failure.insecureRedirect))
                completionHandler(nil)
                return
            }
            var next = request
            if url.host?.lowercased()
                != task.originalRequest?.url?.host?
                    .lowercased() {
                // Credentials never cross hosts on redirect.
                next.setValue(nil,
                              forHTTPHeaderField: "Authorization")
                next.setValue(nil,
                              forHTTPHeaderField: "trakt-api-key")
            }
            completionHandler(next)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping
                (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            self.response = response
            lock.unlock()
            if response.expectedContentLength > Int64(limit) {
                finish(.failure(Failure.tooLarge))
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock()
            buffer.append(data)
            let over = buffer.count > limit
            lock.unlock()
            if over {
                finish(.failure(Failure.tooLarge))
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            let data = buffer
            let finalResponse = response ?? task.response
            lock.unlock()
            if let error {
                finish(.failure(error))
            } else if let finalResponse {
                finish(.success((data, finalResponse)))
            } else {
                finish(.failure(URLError(.badServerResponse)))
            }
        }
    }
}

// MARK: - Account services (Stremio / Nuvio)

enum AccountConnectionState: Equatable, Sendable {
    case disconnected
    case connected(accountLabel: String)
    /// Kept for compatibility; no provider uses it any more.
    case pendingVerification
}

enum AccountError: LocalizedError, Sendable {
    case needsCredentials(AccountProvider)
    case invalidCredentials
    case notConnected(AccountProvider)
    case server(String)
    case network(String)
    /// The credential could not be written to (or removed from)
    /// the Keychain, so claiming "connected" would be a lie.
    case keychainWriteFailed
    /// Nuvio has no verifiable public account API; the UI explains
    /// the working alternatives instead of inventing endpoints.
    case nuvioNoPublicAPI

    var errorDescription: String? {
        switch self {
        case .needsCredentials(let provider):
            return "أدخل بريد وكلمة مرور حساب \(provider.label) ثم اضغط ربط الحساب."
        case .invalidCredentials:
            return "البريد أو كلمة المرور غير صحيحة. تأكد منها وحاول مرة ثانية."
        case .notConnected(let provider):
            return "حساب \(provider.label) غير مرتبط بعد."
        case .server(let message):
            return "رد الخادم بخطأ: \(message)"
        case .keychainWriteFailed:
            return "تعذر حفظ بيانات الحساب في Keychain على هذا الجهاز، فما اعتبرنا الحساب مرتبطًا. جرّب مرة ثانية."
        case .network(let message):
            return "تعذر الاتصال بالخادم. تأكد من الإنترنت وحاول مرة ثانية. (\(message))"
        case .nuvioNoPublicAPI:
            return "Nuvio ما يوفر واجهة حسابات عامة موثقة نقدر نربطها بأمان، فما اخترعنا طريقة دخول غير رسمية. البديل اللي يشتغل الآن: أضف إضافاتك برابط manifest من قسم الإضافات، أو اربط حساب Stremio — نفس مجموعة الإضافات تتزامن منه مباشرة."
        }
    }
}

/// One fetched add-on collection. `skippedEntries`
/// counts account entries whose transport URL was
/// missing/invalid: sync deletion must defer while any
/// exist, because a skipped entry may be the current
/// form of a managed add-on that would otherwise read
/// as "removed in Stremio" and delete.
struct AddonCollectionFetch {
    var manifestURLs: [String]
    var skippedEntries: Int
}

/// A provider account that can supply the user's add-on collection.
/// Only officially documented / verified flows are implemented.
protocol AccountService {
    var provider: AccountProvider { get }
    var state: AccountConnectionState { get }
    /// False when a stored credential could not be removed.
    @discardableResult
    func disconnect() -> Bool
    /// The account's add-on collection.
    func fetchAddonCollection() async throws
        -> AddonCollectionFetch
}

// MARK: Stremio (official account API, api.strem.io)

/// Stremio account via the official API:
/// POST /api/login {email, password} -> result.authKey + user
/// POST /api/addonCollectionGet {authKey, update:true}
///      -> result.addons[].transportUrl
/// POST /api/logout {authKey}
/// The password is used for the login call only and never stored;
/// the authKey lives in the Keychain only.
struct StremioAccountService: AccountService {
    let provider: AccountProvider = .stremio
    private static let baseURL = "https://api.strem.io"
    /// One login at a time across all instances: two racing
    /// logins could interleave authKey/label writes from
    /// different accounts.
    private static let loginLock = NSLock()
    private static var loginInFlight = false

    var state: AccountConnectionState {
        guard KeychainStore.load(KeychainStore.Keys.stremioAuthKey) != nil
        else { return .disconnected }
        let label = KeychainStore.load(KeychainStore.Keys.stremioAccountLabel)
            ?? "Stremio"
        return .connected(accountLabel: label)
    }

    /// Log in and store only the authKey (+ email label) in Keychain.
    /// Returns the account label on success.
    @discardableResult
    func login(email: String, password: String) async throws -> String {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, trimmedEmail.count <= 320,
              !password.isEmpty, password.count <= 1_024 else {
            throw AccountError.needsCredentials(.stremio)
        }
        Self.loginLock.lock()
        if Self.loginInFlight {
            Self.loginLock.unlock()
            throw AccountError.server(
                "جارٍ ربط حساب Stremio بالفعل — انتظر لحظة.")
        }
        Self.loginInFlight = true
        Self.loginLock.unlock()
        defer {
            Self.loginLock.lock()
            Self.loginInFlight = false
            Self.loginLock.unlock()
        }
        let json = try await Self.post(
            path: "/api/login",
            body: ["email": trimmedEmail, "password": password])
        guard let result = json["result"] as? [String: Any],
              let authKey = result["authKey"] as? String,
              !authKey.isEmpty, authKey.count <= 4_096
        else {
            throw AccountError.invalidCredentials
        }
        var label = trimmedEmail
        if let user = result["user"] as? [String: Any],
           let userEmail = user["email"] as? String,
           !userEmail.isEmpty, userEmail.count <= 320 {
            label = userEmail
        }
        // Atomic-ish swap: label first (state keys off the
        // authKey, so a label alone never reads as connected),
        // then the authKey. On failure the previous account's
        // pair is restored instead of leaving a new label on
        // an old key (or vice versa).
        let previousKey = KeychainStore.load(
            KeychainStore.Keys.stremioAuthKey)
        let previousLabel = KeychainStore.load(
            KeychainStore.Keys.stremioAccountLabel)
        func rollback() {
            if let previousLabel {
                KeychainStore.save(
                    previousLabel,
                    for: KeychainStore.Keys.stremioAccountLabel)
            } else {
                KeychainStore.delete(
                    KeychainStore.Keys.stremioAccountLabel)
            }
            if let previousKey {
                KeychainStore.save(
                    previousKey,
                    for: KeychainStore.Keys.stremioAuthKey)
            } else {
                KeychainStore.delete(
                    KeychainStore.Keys.stremioAuthKey)
            }
        }
        guard KeychainStore.save(
                label,
                for: KeychainStore.Keys.stremioAccountLabel)
        else { throw AccountError.keychainWriteFailed }
        guard KeychainStore.save(
                authKey, for: KeychainStore.Keys.stremioAuthKey)
        else {
            rollback()
            throw AccountError.keychainWriteFailed
        }
        return label
    }

    func fetchAddonCollection() async throws
        -> AddonCollectionFetch {
        guard let authKey = KeychainStore.load(
            KeychainStore.Keys.stremioAuthKey) else {
            throw AccountError.notConnected(.stremio)
        }
        let json = try await Self.post(
            path: "/api/addonCollectionGet",
            body: ["authKey": authKey, "update": true])
        guard let result = json["result"] as? [String: Any],
              let addons = result["addons"] as? [[String: Any]] else {
            throw AccountError.server("استجابة مجموعة الإضافات غير مفهومة")
        }
        // A corrupt/hostile collection must not turn
        // into an unbounded import loop — but silently
        // truncating at the app's 100-add-on cap would
        // make sync deletion remove managed add-ons
        // past the cut. Over-large collections throw
        // (no sync, no deletion) instead.
        guard addons.count <= 500 else {
            throw AccountError.server(
                "مجموعة إضافات Stremio أكبر من الحد المدعوم — ما زامنّا ولا حذفنا شيء")
        }
        var urls: [String] = []
        var seen = Set<String>()
        var skipped = 0
        for addon in addons {
            guard let raw = addon["transportUrl"] as? String else {
                skipped += 1
                continue
            }
            let url = raw.trimmingCharacters(
                in: .whitespacesAndNewlines)
            // Account-supplied URLs are untrusted input:
            // http(s) with a real host, no embedded
            // credentials, bounded length.
            guard SecretRedactor.isAcceptableWebURL(url)
            else {
                skipped += 1
                continue
            }
            if seen.insert(url).inserted {
                urls.append(url)
            }
        }
        return AddonCollectionFetch(
            manifestURLs: urls, skippedEntries: skipped)
    }

    /// Server logout (revokes the authKey), then clear the
    /// Keychain. True only when the server confirmed AND the
    /// local key is gone; local clearing happens either way
    /// because the user asked to disconnect.
    @discardableResult
    func logout() async -> Bool {
        var revoked = true
        if let authKey = KeychainStore.load(KeychainStore.Keys.stremioAuthKey) {
            do {
                _ = try await Self.post(
                    path: "/api/logout", body: ["authKey": authKey])
            } catch {
                revoked = false
            }
        }
        return disconnect() && revoked
    }

    @discardableResult
    func disconnect() -> Bool {
        let removedKey = KeychainStore.delete(
            KeychainStore.Keys.stremioAuthKey)
        let removedLabel = KeychainStore.delete(
            KeychainStore.Keys.stremioAccountLabel)
        return removedKey && removedLabel
    }

    private static func post(path: String,
                             body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: baseURL + path) else {
            throw AccountError.server("رابط الخادم غير صالح")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(
                withJSONObject: body)
        } catch {
            throw AccountError.server("تعذر تجهيز طلب الحساب")
        }
        request.timeoutInterval = 30
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BoundedHTTP.data(
                for: request, limit: 2_000_000)
        } catch BoundedHTTP.Failure.tooLarge {
            throw AccountError.server("استجابة الخادم كبيرة بشكل غير معتاد")
        } catch {
            throw AccountError.network(SecretRedactor.scrub(
                error.localizedDescription))
        }
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] ?? [:]
        if let error = json["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? "خطأ غير معروف"
            if path == "/api/login" {
                throw AccountError.invalidCredentials
            }
            throw AccountError.server(
                SecretRedactor.scrub(message))
        }
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            if path == "/api/login" {
                throw AccountError.invalidCredentials
            }
            throw AccountError.server("HTTP \(http.statusCode)")
        }
        return json
    }
}

// MARK: Nuvio (no verifiable public account API)

/// Nuvio exposes no verifiable public account API, so Wamda does not
/// invent endpoints or ask for Nuvio credentials. The connect button
/// opens a clear explanation plus the working alternatives
/// (manifest-link import, or Stremio account sync of the same
/// collection). See AccountError.nuvioNoPublicAPI.
struct NuvioAccountService: AccountService {
    let provider: AccountProvider = .nuvio

    var state: AccountConnectionState { .disconnected }

    @discardableResult
    func disconnect() -> Bool {
        KeychainStore.delete(KeychainStore.Keys.accountToken(.nuvio))
    }

    func fetchAddonCollection() async throws
        -> AddonCollectionFetch {
        throw AccountError.nuvioNoPublicAPI
    }
}

enum AccountServices {
    static func service(for provider: AccountProvider) -> any AccountService {
        switch provider {
        case .stremio: return StremioAccountService()
        case .nuvio: return NuvioAccountService()
        }
    }
}

// MARK: - TMDB sync (settings + token storage only, engine pending)

enum SyncService {
    /// Whether Trakt is connected (OAuth tokens in Keychain). The Trakt
    /// engine itself lives in TraktService.swift.
    static func hasTraktToken() -> Bool {
        KeychainStore.load(KeychainStore.Keys.traktAccessToken) != nil
    }

    static func hasTMDBToken() -> Bool {
        KeychainStore.load(KeychainStore.Keys.tmdbToken) != nil
    }
}
