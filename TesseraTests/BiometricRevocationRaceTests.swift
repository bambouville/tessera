import Foundation
import LocalAuthentication
import SwiftUI
import Testing
@testable import Tessera

extension SharedSSHAuthenticationPolicyStoreSuites {
    @Suite("Biometric revocation races", .serialized)
    struct BiometricRevocationRaceTests {
        @Test("background lock is off when its required app-lock policy is off")
        func backgroundLockReportsEffectiveState() {
            #expect(!AppLockSettingsPolicy.isBackgroundLockEnabled(
                requiresOwnerAuthentication: false,
                locksWhenBackgrounded: true
            ))
            #expect(AppLockSettingsPolicy.isBackgroundLockEnabled(
                requiresOwnerAuthentication: true,
                locksWhenBackgrounded: true
            ))
        }

        @Test("enabling background lock also enables its required app-lock policy")
        func enablingBackgroundLockEnablesAppLock() {
            let selection = AppLockSettingsPolicy.applyingBackgroundLockSelection(
                true,
                requiresOwnerAuthentication: false
            )

            #expect(selection.requiresOwnerAuthentication)
            #expect(selection.locksWhenBackgrounded)
        }

        @Test("disabling background lock preserves the master app-lock preference")
        func disablingBackgroundLockPreservesAppLock() {
            let selection = AppLockSettingsPolicy.applyingBackgroundLockSelection(
                false,
                requiresOwnerAuthentication: true
            )

            #expect(selection.requiresOwnerAuthentication)
            #expect(!selection.locksWhenBackgrounded)
        }

        @Test("app-switcher cover follows its opt-in and is forced on by app lock")
        func appSwitcherCoverPolicy() {
            #expect(!AppSwitcherPrivacyPolicy.hidesContent(preference: false, requiresOwnerAuthentication: false))
            #expect(AppSwitcherPrivacyPolicy.hidesContent(preference: true, requiresOwnerAuthentication: false))
            #expect(AppSwitcherPrivacyPolicy.hidesContent(preference: false, requiresOwnerAuthentication: true))
            #expect(AppSwitcherPrivacyPolicy.hidesContent(preference: true, requiresOwnerAuthentication: true))
        }

        /// Runs `body` with the app-switcher and app-lock keys absent, then puts
        /// the host app's stored values back.
        @MainActor
        private func withUntouchedAppSwitcherDefaults(_ body: () async throws -> Void) async rethrows {
            let defaults = UserDefaults.standard
            let keys = ["tessera.pref.hideContentInAppSwitcher", "tessera.pref.requireFaceIDToUnlock"]
            let saved = keys.map { defaults.object(forKey: $0) }
            defer {
                for (key, value) in zip(keys, saved) {
                    if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
                }
            }
            keys.forEach(defaults.removeObject(forKey:))
            try await body()
        }

        @Test("untouched installs leave app-switcher content visible")
        @MainActor
        func appSwitcherCoverDefaultsOff() async {
            await withUntouchedAppSwitcherDefaults {
                let fresh = AppearancePreferences()
                #expect(!fresh.hideContentInAppSwitcher)
                #expect(!fresh.effectiveHideContentInAppSwitcher)

                fresh.hideContentInAppSwitcher = true
                #expect(AppearancePreferences().hideContentInAppSwitcher, "the opt-in persists")

                fresh.hideContentInAppSwitcher = false
                fresh.requireFaceIDToUnlock = true
                #expect(fresh.effectiveHideContentInAppSwitcher)
                #expect(!AppearancePreferences().hideContentInAppSwitcher, "app lock must not rewrite the stored opt-in")
            }
        }

        @Test("app-switcher cover anchor follows the preference and app lock live")
        @MainActor
        func appSwitcherCoverAppliesLive() async throws {
            let scene = try #require(
                UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            )
            try await withUntouchedAppSwitcherDefaults {
                let appearance = AppearancePreferences()
                let host = UIHostingController(rootView: AppSwitcherPrivacyGate(appearance: appearance))
                let window = UIWindow(windowScene: scene)
                window.rootViewController = host
                window.isHidden = false
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }

                @MainActor
                func installedAnchors() async throws -> Int {
                    try await Task.sleep(nanoseconds: 150_000_000)
                    host.view.layoutIfNeeded()
                    @MainActor
                    func count(_ view: UIView) -> Int {
                        (view is AppSwitcherPrivacyCover.Anchor ? 1 : 0)
                            + view.subviews.reduce(0) { $0 + count($1) }
                    }
                    return count(host.view)
                }

                let untouched = try await installedAnchors()
                #expect(untouched == 0, "default off installs no cover")
                appearance.hideContentInAppSwitcher = true
                let optedIn = try await installedAnchors()
                #expect(optedIn == 1, "opting in installs the cover without relaunch")
                appearance.hideContentInAppSwitcher = false
                let optedOut = try await installedAnchors()
                #expect(optedOut == 0, "opting out removes it without relaunch")
                appearance.requireFaceIDToUnlock = true
                let locked = try await installedAnchors()
                #expect(locked == 1, "app lock forces the cover on")
                appearance.requireFaceIDToUnlock = false
                let unlocked = try await installedAnchors()
                #expect(unlocked == 0)
            }
        }

        @Test("app-lock off never locks when backgrounded")
        @MainActor
        func appLockOffRespectsPreferenceOnBackground() {
            let store = SSHAuthenticationPolicyStore.shared
            store.resetForTesting()
            defer { store.resetForTesting() }

            let controller = AppLockController(
                requiresOwnerAuthentication: { false },
                locksWhenBackgrounded: { true },
                autoLockMinutes: { 5 }
            )

            controller.notifyUserActivity()
            controller.handleScenePhaseChange(.background)

            #expect(!controller.isLocked)
            #expect(!store.isAppLocked)
        }

        @Test("foreground activation preserves an in-flight policy when app lock is already off")
        @MainActor
        func foregroundActivationPreservesPolicyWhenAlreadyUnlocked() throws {
            let store = SSHAuthenticationPolicyStore.shared
            store.resetForTesting()
            defer { store.resetForTesting() }

            let controller = AppLockController(
                requiresOwnerAuthentication: { false },
                locksWhenBackgrounded: { true },
                autoLockMinutes: { 5 }
            )
            let draft = SSHConnectionPolicyDraft(
                host: Host(address: "startup-restore.example", user: "alice"),
                requireBiometric: false,
                isSecureEnclave: false
            )
            let resolvedPolicy = try store.resolve(draft)

            controller.handleScenePhaseChange(.active)

            try store.revalidate(resolvedPolicy)
        }

        @Test("backgrounding still invalidates an in-flight policy when app lock is off")
        @MainActor
        func backgroundInvalidatesPolicyWhenAlreadyUnlocked() throws {
            let store = SSHAuthenticationPolicyStore.shared
            store.resetForTesting()
            defer { store.resetForTesting() }

            let controller = AppLockController(
                requiresOwnerAuthentication: { false },
                locksWhenBackgrounded: { true },
                autoLockMinutes: { 5 }
            )
            let draft = SSHConnectionPolicyDraft(
                host: Host(address: "startup-restore.example", user: "alice"),
                requireBiometric: false,
                isSecureEnclave: false
            )
            let resolvedPolicy = try store.resolve(draft)

            controller.handleScenePhaseChange(.background)

            #expect(!controller.isLocked)
            #expect(!store.isAppLocked)
            do {
                try store.revalidate(resolvedPolicy)
                Issue.record("backgrounding preserved an in-flight policy")
            } catch AuthResolutionError.policyChanged {
                // Expected: background revocation advances the policy generation.
            } catch {
                Issue.record("unexpected background revalidation error: \(error)")
            }
        }

        @Test("app-lock off backgrounding cancels a pending connection attempt")
        func appLockOffBackgroundCancelsPendingAttempt() async {
            let controller = await MainActor.run {
                SSHAuthenticationPolicyStore.shared.resetForTesting()
                return AppLockController(
                    requiresOwnerAuthentication: { false },
                    locksWhenBackgrounded: { true },
                    autoLockMinutes: { 5 }
                )
            }
            let started = BackgroundAttemptLatch()
            let attempt = Task {
                do {
                    try await withPendingSSHConnectionAttempt {
                        await started.signal()
                        try await Task.sleep(for: .seconds(60))
                    }
                } catch {
                    // A rejected registration never runs the operation. Fail
                    // on the error below instead of waiting here forever.
                    await started.signal()
                    throw error
                }
            }
            await started.wait()

            await MainActor.run {
                controller.handleScenePhaseChange(.background)
            }

            await #expect(throws: CancellationError.self) {
                try await attempt.value
            }
            await MainActor.run {
                SSHAuthenticationPolicyStore.shared.resetForTesting()
            }
        }

        @Test("turning app-lock off reconciles an existing lock without authentication")
        @MainActor
        func disablingAppLockDismissesExistingLock() throws {
            let store = SSHAuthenticationPolicyStore.shared
            store.resetForTesting()
            defer { store.resetForTesting() }

            var required = true
            let controller = AppLockController(
                requiresOwnerAuthentication: { required },
                locksWhenBackgrounded: { true },
                autoLockMinutes: { 5 }
            )
            #expect(controller.isLocked)

            required = false
            controller.reconcileRequirement()

            #expect(!controller.isLocked)
            #expect(!store.isAppLocked)
            _ = try store.resolve(SSHConnectionPolicyDraft(
                host: Host(address: "unlocked.example", user: "alice"),
                requireBiometric: false,
                isSecureEnclave: false
            ))
        }

        @Test("app-lock off reconciliation still clears stale local lock state")
        @MainActor
        func appLockOffReconciliationClearsStaleLocalState() {
            let store = SSHAuthenticationPolicyStore.shared
            store.resetForTesting()
            defer { store.resetForTesting() }

            var required = true
            let controller = AppLockController(
                requiresOwnerAuthentication: { required },
                locksWhenBackgrounded: { false },
                autoLockMinutes: { 5 }
            )
            controller.isLocked = false
            store.unlock()
            controller.notifyUserActivity()
            controller.lastAuthError = .failed(reason: "stale")
            #expect(controller.isIdleTimerArmedForTesting)

            required = false
            controller.reconcileRequirement()

            #expect(!controller.isIdleTimerArmedForTesting)
            #expect(controller.lastAuthError == nil)
            #expect(!store.isAppLocked)
        }

        @Test("turning app-lock on applies the requirement immediately")
        @MainActor
        func enablingAppLockLocksImmediately() {
            SSHAuthenticationPolicyStore.shared.resetForTesting()
            var required = false
            let controller = AppLockController(
                requiresOwnerAuthentication: { required },
                locksWhenBackgrounded: { false },
                autoLockMinutes: { 0 }
            )
            #expect(!controller.isLocked)

            required = true
            controller.reconcileRequirement(enforceNewlyEnabled: true)

            #expect(controller.isLocked)
            #expect(SSHAuthenticationPolicyStore.shared.isAppLocked)
            SSHAuthenticationPolicyStore.shared.resetForTesting()
        }

        @Test("foreground activation arms idle lock outside terminal views")
        @MainActor
        func foregroundArmsIdleLock() {
            SSHAuthenticationPolicyStore.shared.resetForTesting()
            let controller = AppLockController(
                requiresOwnerAuthentication: { true },
                locksWhenBackgrounded: { false },
                autoLockMinutes: { 5 }
            )
            controller.isLocked = false
            SSHAuthenticationPolicyStore.shared.unlock()

            controller.handleScenePhaseChange(.active)

            #expect(controller.isIdleTimerArmedForTesting)
            SSHAuthenticationPolicyStore.shared.resetForTesting()
        }

        @Test("lock-time revocation rejects a late successful evaluation")
        @MainActor
        func lateSuccessCannotRepopulateGrant() async {
            let evaluator = PausedBiometricEvaluator()
            let cache = BiometricSessionCache(
                evaluator: { reason in await evaluator.evaluate(reason: reason) }
            )
            let key = BiometricGrantKey(
                hostID: UUID(),
                endpoint: "first.example:22",
                keyID: UUID(),
                policyGeneration: 7
            )

            let first = Task { @MainActor in
                await cache.evaluate(key: key, reason: "test")
            }
            await evaluator.waitUntilEvaluationStarted(count: 1)

            cache.revokeAll()
            await evaluator.completeNextSuccessfully()

            guard case .userCancelled = await first.value else {
                Issue.record("a completion from before revocation was accepted")
                return
            }

            let second = Task { @MainActor in
                await cache.evaluate(key: key, reason: "test again")
            }
            await evaluator.waitUntilEvaluationStarted(count: 2)
            await evaluator.completeNextSuccessfully()
            guard case .authenticated = await second.value else {
                Issue.record("the post-revocation evaluation did not run afresh")
                return
            }
            let evaluationCount = await evaluator.evaluationCount
            #expect(evaluationCount == 2)
        }

        @Test("caller cancellation invalidates a sole evaluator and rejects late success")
        @MainActor
        func callerCancellationCannotPopulateGrant() async {
            let evaluator = PausedBiometricEvaluator()
            let cache = BiometricSessionCache(
                evaluator: { reason in await evaluator.evaluate(reason: reason) }
            )
            let key = makeGrantKey()

            let cancelled = Task { @MainActor in
                await cache.evaluate(key: key, reason: "cancel me")
            }
            await evaluator.waitUntilEvaluationStarted(count: 1)
            cancelled.cancel()
            await evaluator.completeNextSuccessfully()

            guard case .userCancelled = await cancelled.value else {
                Issue.record("a cancelled waiter accepted a late successful evaluation")
                return
            }

            let next = Task { @MainActor in
                await cache.evaluate(key: key, reason: "must evaluate again")
            }
            await evaluator.waitUntilEvaluationStarted(count: 2)
            await evaluator.completeNextSuccessfully()
            guard case .authenticated = await next.value else {
                Issue.record("the post-cancellation request did not evaluate afresh")
                return
            }
            #expect(await evaluator.evaluationCount == 2)
        }

        @Test("cancelling one shared waiter preserves the other waiter")
        @MainActor
        func sharedEvaluationKeepsLiveWaiter() async {
            let evaluator = PausedBiometricEvaluator()
            let cache = BiometricSessionCache(
                evaluator: { reason in await evaluator.evaluate(reason: reason) }
            )
            let key = makeGrantKey()

            let first = Task { @MainActor in
                await cache.evaluate(key: key, reason: "shared")
            }
            await evaluator.waitUntilEvaluationStarted(count: 1)
            let second = Task { @MainActor in
                await cache.evaluate(key: key, reason: "shared")
            }
            await Task.yield()

            first.cancel()
            await evaluator.completeNextSuccessfully()

            guard case .userCancelled = await first.value else {
                Issue.record("the cancelled shared waiter accepted success")
                return
            }
            guard case .authenticated = await second.value else {
                Issue.record("cancelling a sibling incorrectly revoked the live waiter")
                return
            }

            guard case .authenticated = await cache.evaluate(key: key, reason: "cached") else {
                Issue.record("the live waiter did not establish the shared grant")
                return
            }
            #expect(await evaluator.evaluationCount == 1)
        }

        private func makeGrantKey() -> BiometricGrantKey {
            BiometricGrantKey(
                hostID: UUID(),
                endpoint: "example.test:22",
                keyID: UUID(),
                policyGeneration: 1
            )
        }
    }
}

private actor BackgroundAttemptLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let current = waiters
        waiters.removeAll()
        for waiter in current { waiter.resume() }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor PausedBiometricEvaluator {
    private var evaluations = 0
    private var completions: [CheckedContinuation<BiometricAuthorizationResult, Never>] = []
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    var evaluationCount: Int { evaluations }

    func evaluate(reason: String) async -> BiometricAuthorizationResult {
        _ = reason
        evaluations += 1
        let ready = startWaiters.filter { evaluations >= $0.0 }
        startWaiters.removeAll { evaluations >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }

        // Deliberately ignore Task cancellation. This models the adversarial
        // late LAContext completion the generation check must reject.
        return await withCheckedContinuation { completion in
            completions.append(completion)
        }
    }

    func waitUntilEvaluationStarted(count: Int) async {
        guard evaluations < count else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func completeNextSuccessfully() {
        let completion = completions.removeFirst()
        completion.resume(returning: .authenticated(
            BiometricAuthorization(context: LAContext())
        ))
    }
}
