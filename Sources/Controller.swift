import Foundation

final class UsageController {
    enum Trigger { case startup, timer, wake, menuOpen, manual }

    static let pollInterval: TimeInterval = 300
    static let staleAfter: TimeInterval = 300
    static let wakeMinGap: TimeInterval = 60

    static var backoffUnit: TimeInterval {
        ProcessInfo.processInfo.environment["AI_USAGE_BAR_BACKOFF_UNIT"].flatMap(TimeInterval.init) ?? 60
    }

    var provider: UsageProvider { didSet { loadBackoff() } }
    var snapshot: UsageSnapshot?
    var error: FetchError?
    var backoffUntil: Date?
    var failures = 0
    var lastAttempt: Date?
    var generation = 0
    var inFlight = false
    var onChange: () -> Void = {}

    init(provider: UsageProvider) {
        self.provider = provider
        loadBackoff()
    }

    var backoffRemaining: TimeInterval? {
        guard let u = backoffUntil, u.timeIntervalSinceNow > 0 else { return nil }
        return u.timeIntervalSinceNow
    }

    func reset(to p: UsageProvider, snapshot s: UsageSnapshot? = nil) {
        generation += 1
        inFlight = false
        provider = p
        snapshot = s
        error = nil
        lastAttempt = nil
    }

    func shouldFetch(_ t: Trigger, now: Date = Date()) -> Bool {
        if inFlight || backoffRemaining != nil { return false }
        let age = lastAttempt.map { now.timeIntervalSince($0) } ?? .infinity
        switch t {
        case .startup, .timer, .manual: return true
        case .wake: return age > Self.wakeMinGap
        case .menuOpen: return (error?.needsSignIn ?? false) || age > Self.staleAfter
        }
    }

    @discardableResult
    func refresh(_ t: Trigger) async -> Bool {
        guard shouldFetch(t) else { return false }
        let p = provider, gen = generation
        inFlight = true
        lastAttempt = Date()
        let result: Result<UsageSnapshot, Error>
        do { result = .success(try await p.fetch()) } catch { result = .failure(error) }
        guard gen == generation else { return true }
        inFlight = false
        switch result {
        case .success(let s):
            snapshot = s
            error = nil
            failures = 0
            backoffUntil = nil
            saveBackoff()
        case .failure(let e):
            let fe = (e as? FetchError) ?? .network(e.localizedDescription)
            error = fe
            if case .rateLimited(let ra) = fe { applyBackoff(retryAfter: ra) }
        }
        onChange()
        return true
    }

    func applyBackoff(retryAfter ra: TimeInterval?, now: Date = Date()) {
        failures += 1
        let unit = Self.backoffUnit
        let wait: TimeInterval
        if let ra = ra { wait = min(max(ra, 1), 60 * unit) }
        else { wait = unit * min(pow(2, Double(failures)), 30) }
        backoffUntil = now.addingTimeInterval(wait)
        saveBackoff()
    }

    var statusLine: String? {
        if let r = backoffRemaining { return "Rate limited — retrying in \(Self.wait(r))" }
        return error.map { "⚠︎ \($0)" }
    }

    static func wait(_ s: TimeInterval) -> String {
        s < 60 ? "\(Int(s.rounded(.up)))s" : "\(Int((s / 60).rounded(.up)))m"
    }

    private var untilKey: String { "backoffUntil.\(provider.id)" }
    private var failKey: String { "backoffFailures.\(provider.id)" }

    private func loadBackoff() {
        let d = Settings.defaults
        let t = d.double(forKey: untilKey)
        backoffUntil = t > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: t) : nil
        failures = backoffUntil == nil ? 0 : d.integer(forKey: failKey)
    }

    private func saveBackoff() {
        let d = Settings.defaults
        d.set(backoffUntil?.timeIntervalSince1970 ?? 0, forKey: untilKey)
        d.set(failures, forKey: failKey)
    }

    var signInTitle: String? {
        guard let e = error, e.needsSignIn, backoffRemaining == nil else { return nil }
        if case .loginExpired = e { return "Open Claude Code to refresh login…" }
        return "Sign in again…"
    }

    var signInCommand: String? {
        if case .runInTerminal(let c)? = provider.reconnectAction?.kind { return c }
        return nil
    }
}
