import CommaCore
import Foundation

/// The core's `session` topic, as much of it as the app reads (Android's `AuthRepository` reads the same).
struct SessionSnapshot: Sendable, Equatable {
    /// The lifecycle's phase: `initializing`, `signed_out`, `authenticating`, `signed_in`, `indeterminate`, …
    let phase: String
    let authority: String
    let generation: Int
    let user: CommaUser?
    let sessionID: String?
    let audience: String?
    let expiresAt: Double
    let problem: String?
    let attempt: SignInAttempt?
    /// Seconds the server asked to wait before another code for this address.
    let cooldown: Int?
    /// The other accounts signed in on this iPhone, set aside.
    let kept: [CommaUser]

    init(_ value: Any?) {
        let json = value as? NSDictionary ?? [:]
        let lifecycle = json.object("lifecycle")
        let principal = lifecycle?.object("principal")
        let descriptor = lifecycle?.object("session")
        phase = lifecycle?.string("phase") ?? "initializing"
        authority = lifecycle?.object("authority")?.text("authorityInstanceId") ?? ""
        generation = lifecycle?.int("generation") ?? 0
        user = principal.flatMap { principal in
            principal.string("userId").map { CommaUser(id: $0, email: principal.text("email") ?? "", name: principal.string("displayName")) }
        }
        sessionID = descriptor?.string("sessionId")
        audience = descriptor?.string("audience")
        expiresAt = descriptor?.double("expiresAtEpochSeconds") ?? 0
        problem = lifecycle?.object("problem")?.string("code")
        let attempt = json.object("attempt")
        let challenge = attempt?.object("challenge")
        self.attempt = attempt?.object("ref").flatMap { ref in
            guard let data = try? JSONSerialization.data(withJSONObject: ref) else { return nil }
            return SignInAttempt(ref: String(decoding: data, as: UTF8.self), challengeID: challenge?.string("challengeId"),
                                 linkingApple: challenge?.string("purpose") == "apple_link",
                                 linkingGoogle: challenge?.string("purpose") == "google_link", email: challenge?.string("email"),
                                 expired: challenge?.bool("expired") == true)
        }
        cooldown = json.object("emailCooldown")?.int("seconds")
        kept = (json["accounts"] as? [NSDictionary] ?? []).compactMap { account in
            account.string("userId").map { CommaUser(id: $0, email: account.text("email") ?? "") }
        }
    }
}

/// Why a sign-in step did not work, as the login screen says it.
enum SignInProblem: Equatable {
    case invalidCode, rateLimited, unavailable, network, accountDisabled, storage, appleLinked, googleLinked, server

    /// Provider linking conflicts identify an account already linked elsewhere. Other conflicts require a fresh attempt.
    init(code: String, apple: Bool = false, google: Bool = false) {
        switch code {
        case "invalid_challenge", "challenge_expired": self = .invalidCode
        case "rate_limited": self = .rateLimited
        case "provider_unavailable": self = .unavailable
        case "network_unavailable", "session_probe_unavailable": self = .network
        case "account_disabled": self = .accountDisabled
        case "credential_store_unavailable", "credential_store_unreadable", "credential_mutation_uncertain": self = .storage
        case "provider_already_linked": self = apple ? .appleLinked : google ? .googleLinked : .server
        case "conflict": self = .server
        default: self = .server
        }
    }

    var message: String {
        switch self {
        case .invalidCode: String(localized: "That code didn’t work. Check it and try again.")
        case .rateLimited: String(localized: "Too many attempts. Try again in a minute.")
        case .unavailable: String(localized: "Sign-in is unavailable right now. Try again later.")
        case .network: String(localized: "You’re offline. Check your connection and try again.")
        case .accountDisabled: String(localized: "This account is disabled.")
        case .storage: String(localized: "Comma could not keep your sign-in on this iPhone.")
        case .appleLinked: String(localized: "Couldn’t sign in with this Apple ID. Sign in with email instead.")
        case .googleLinked: String(localized: "Couldn’t sign in with this Google account. Sign in with email instead.")
        case .server: String(localized: "Something went wrong. Try again.")
        }
    }
}

/// Sign-in, sign-out and the session the core shows.
extension CommaStore {
    func observe(_ next: SessionSnapshot) {
        let previous = lifecycle
        lifecycle = next
        signIn = next.attempt.flatMap { $0.challengeID == nil || $0.expired ? nil : $0 }
        if otherAccounts != next.kept { otherAccounts = next.kept }
        sessionProblem = next.phase == "indeterminate" ? SignInProblem(code: next.problem ?? "") : nil
        if let cooldown = next.cooldown, cooldown > 0, cooldown != previous?.cooldown {
            resendAt = max(resendAt ?? .distantPast, Date().addingTimeInterval(TimeInterval(cooldown)))
        }
        let shown: CommaSession? = {
            if next.phase == "signed_in", let user = next.user, let id = next.sessionID {
                return CommaSession(id: id, expiresAt: next.expiresAt, user: user)
            }
            return nil
        }()
        if next.phase == "initializing" && shown == nil && !initialized { return }
        if next.phase == "signed_in" || next.phase == "signed_out" || next.phase == "authenticating", let videoCovers {
            var kept = Set(next.kept.map(\.id))
            if let active = shown?.user.id { kept.insert(active) }
            videoCoverRetainGeneration += 1
            let generation = videoCoverRetainGeneration
            Task(priority: .userInitiated) { await videoCovers.retainAccounts(kept, generation: generation) }
        }
        if shown?.id != session?.id || shown?.user.id != session?.user.id {
            let accountChanged = shown?.user.id != session?.user.id || shown == nil
            if session != nil && accountChanged {
                boundary += 1
                onAuthBoundaryChanged?()
                clearProduct()
            }
            session = shown
            onSessionChanged?(shown)
            if let shown { validateApple(shown) }
            if shown == nil { publishShareSnapshot() }
        } else if let shown, shown != session {
            session = shown
        }
        // Restore the Workspace from the account cache while the core refreshes it.
        if next.phase == "signed_in", let shown, connected != shown.user.id + "\n" + shown.id {
            connected = shown.user.id + "\n" + shown.id
            connect(shown)
        } else if shown == nil {
            connected = nil
        }
        let wasInitialized = initialized
        initialized = true
        if !wasInitialized {
            let shouldRecover = needsForegroundRecovery && foreground && next.phase == "indeterminate" && !foregroundRecoveryAttempted
            needsForegroundRecovery = false
            if shouldRecover {
                foregroundRecoveryAttempted = true
                foregroundRecoveryTask?.cancel()
                foregroundRecoveryTask = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.foreground, self.lifecycle?.phase == "indeterminate" else { return }
                    await self.retrySession()
                }
            }
        }
    }

    /// An Apple ID that signed this session in and was revoked since ends the session.
    private func validateApple(_ shown: CommaSession) {
        guard let validateSession else { return }
        let current = boundary
        Task { [weak self] in
            guard let valid = try? await validateSession(shown), !valid, let self, self.boundary == current else { return }
            await self.logout()
        }
    }

    // MARK: What the person does

    /// Emails a sign-in code: nil once it is sent, else why not.
    func requestEmailCode(email: String) async -> SignInProblem? {
        guard !loading else { return nil }
        if lifecycle?.phase == "indeterminate" || sessionProblem != nil { return nil }
        guard let expected = absence() else { return .server }
        if let resendAt, resendAt > Date() { return .rateLimited }
        loading = true
        defer { loading = false }
        let result = await SessionOperation.run(core, "session.email.request", ["email": email, "expected": expected])
        if let code = result.code {
            if sessionProblem != nil || lifecycle?.phase == "indeterminate" { return nil }
            let problem = SignInProblem(code: code)
            if problem == .storage { return nil }
            if code == "rate_limited" || code == "provider_unavailable" {
                resendAt = Date().addingTimeInterval(TimeInterval(result.retryAfterSeconds ?? 60))
            }
            return problem
        }
        let after = result.value?.object?.int("resendAfterSeconds") ?? 60
        resendAt = Date().addingTimeInterval(TimeInterval(after))
        return nil
    }

    /// Signs in with the emailed code (or links the Apple ID with it): nil once signed in, else why not.
    func verify(code: String) async -> SignInProblem? {
        guard !loading else { return nil }
        if lifecycle?.phase == "indeterminate" || sessionProblem != nil { return nil }
        guard let attempt = signIn, let challenge = attempt.challengeID,
              let ref = try? JSONSerialization.jsonObject(with: Data(attempt.ref.utf8)) else { return .invalidCode }
        loading = true
        defer { loading = false }
        let result = await SessionOperation.run(core, attempt.linkingApple ? "session.apple.linkVerify" : attempt.linkingGoogle ? "session.google.linkVerify" : "session.email.verify",
                                                ["attempt": ref, "challengeId": challenge, "code": code])
        if let failure = result.code {
            if sessionProblem != nil || lifecycle?.phase == "indeterminate" { return nil }
            let problem = SignInProblem(code: failure, apple: attempt.linkingApple, google: attempt.linkingGoogle)
            if problem == .storage { return nil }
            if failure == "rate_limited" { resendAt = Date().addingTimeInterval(TimeInterval(result.retryAfterSeconds ?? 60)) }
            return problem
        }
        return nil
    }

    /**
     * Signs in with Apple: the core starts a one-time attempt, asks the app's Sign in with Apple sheet for a token bound
     * to its nonce, and exchanges it. An existing account that has not linked its Apple ID yet gets an email code first
     * (`signIn.linkingApple`). Nil once signed in or a code is on its way; closing the sheet is no problem.
     */
    func signInWithApple() async -> SignInProblem? {
        guard !loading else { return nil }
        if lifecycle?.phase == "indeterminate" || sessionProblem != nil { return nil }
        guard let expected = absence() else { return .server }
        loading = true
        defer { loading = false }
        let result = await SessionOperation.run(core, "session.apple", ["expected": expected])
        guard let code = result.code else {
            if let subject = apple.subject {
                if result.value?.object?.string("status") == "signed_in",
                   let id = result.value?.object?.object("snapshot")?.object("session")?.string("sessionId") {
                    AppleCredentialMonitor.save(subject: subject, sessionID: id)
                } else {
                    AppleCredentialMonitor.pendingSubject = subject
                }
            }
            return nil
        }
        if sessionProblem != nil || lifecycle?.phase == "indeterminate" { return nil }
        switch code {
        case "cancelled": return nil
        case "unsupported": return .unavailable
        case "conflict":
            guard lifecycle?.phase == "signed_out" || lifecycle?.phase == "authenticating" else { return nil }
            return .server
        default:
            let problem = SignInProblem(code: code, apple: true)
            return problem == .storage ? nil : problem
        }
    }

    func signInWithGoogle() async -> SignInProblem? {
        guard !loading else { return nil }
        if lifecycle?.phase == "indeterminate" || sessionProblem != nil { return nil }
        guard let expected = absence() else { return .server }
        loading = true
        defer { loading = false }
        AppleCredentialMonitor.pendingSubject = nil
        let result = await SessionOperation.run(core, "session.google.desktop", ["expected": expected])
        guard let code = result.code else { return nil }
        if sessionProblem != nil || lifecycle?.phase == "indeterminate" { return nil }
        switch code {
        case "cancelled": return nil
        case "unsupported": return .unavailable
        case "conflict":
            guard lifecycle?.phase == "signed_out" || lifecycle?.phase == "authenticating" else { return nil }
            return .server
        default:
            let problem = SignInProblem(code: code, google: true)
            return problem == .storage ? nil : problem
        }
    }

    /// The core finds out again what the session is, as Try Again asks.
    func retrySession() async { _ = try? await core.call("session.recover") }

    /// Gives up the code under way: back to the email.
    func changeEmail() async {
        AppleCredentialMonitor.pendingSubject = nil
        guard let attempt = signIn, let ref = try? JSONSerialization.jsonObject(with: Data(attempt.ref.utf8)) else { return }
        _ = await SessionOperation.run(core, "session.cancelAuth", ["attempt": ref])
    }

    func logout() async {
        guard let current = lifecycle else { return }
        var expected: [String: Any] = ["authorityInstanceId": current.authority, "generation": current.generation]
        if current.phase == "signed_in" {
            expected["expectedAudience"] = current.audience ?? ""
            expected["expectedSessionId"] = current.sessionID ?? ""
        } else {
            expected["expectedSessionId"] = NSNull()
        }
        loading = true
        defer { loading = false }
        await beforeLogout?()
        // This device's push slot goes with the session that made it, while that session can still delete it.
        _ = try? await core.call("notifications.unregisterDevice")
        let result = await SessionOperation.run(core, "session.signOut", ["expected": expected])
        if let code = result.code { error = SignInProblem(code: code).message }
        else { AppleCredentialMonitor.clear() }
    }

    /**
     * Keeps `environment` as the backend for the next launch (the hidden switch of TestFlight and development
     * builds). This device's push slot on the current backend goes first, so that backend stops notifying this
     * iPhone. The session stays kept for the current backend, to use again on switching back.
     */
    func chooseBackend(_ environment: BackendEnvironment) async {
        loading = true
        defer { loading = false }
        await beforeBackendSwitch?()
        if lifecycle?.phase == "signed_in" { _ = try? await core.call("notifications.unregisterDevice") }
        BackendEnvironment.choose(environment)
    }

    // MARK: Other accounts signed in on this iPhone

    /**
     * Sets the account in use aside, still signed in, and opens the sign-in for another. Its notifications stop here
     * until it is switched back to. Nil once done, else why not.
     */
    func addAccount() async -> SignInProblem? {
        guard let current = lifecycle, current.phase == "signed_in" else { return .server }
        let expected: [String: Any] = ["authorityInstanceId": current.authority, "generation": current.generation,
                                       "expectedAudience": current.audience ?? "", "expectedSessionId": current.sessionID ?? ""]
        loading = true
        defer { loading = false }
        _ = try? await core.call("notifications.unregisterDevice")
        let result = await SessionOperation.run(core, "session.addAccount", ["expected": expected])
        return result.code.map { SignInProblem(code: $0) }
    }

    /// Makes a kept account the one in use, without signing in again. Nil once done, else why not.
    func switchAccount(to userID: String) async -> SignInProblem? {
        loading = true
        defer { loading = false }
        // Notifications follow the account in use: this one's stop here.
        if lifecycle?.phase == "signed_in" { _ = try? await core.call("notifications.unregisterDevice") }
        let result = await SessionOperation.run(core, "session.switchAccount", ["userId": userID])
        return result.code.map { SignInProblem(code: $0) }
    }

    /// Signs a kept account out of this iPhone. Nil once done, else why not.
    func signOutAccount(_ userID: String) async -> SignInProblem? {
        let result = await SessionOperation.run(core, "session.signOutAccount", ["userId": userID])
        return result.code.map { SignInProblem(code: $0) }
    }

    /// What a sign-in expects of the session: nobody signed in, at this authority's generation.
    private func absence() -> [String: Any]? {
        guard let current = lifecycle,
              (current.phase == "signed_out" || current.phase == "authenticating"),
              !current.authority.isEmpty else { return nil }
        return ["authorityInstanceId": current.authority, "generation": current.generation, "expectedSessionId": NSNull()]
    }

    /// Seconds until another code may be asked for; 0 when it may now.
    var resendSeconds: Int { max(0, Int(ceil((resendAt ?? .distantPast).timeIntervalSinceNow))) }
}
