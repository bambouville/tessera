import Foundation
import TesseraCore
import UIKit

/// Admission is synchronous on the SSH event loop: a peer cannot enqueue an
/// unbounded number of tasks before the main actor gets its next turn.
final class SSHAgentAdmission: @unchecked Sendable {
    static let shared = SSHAgentAdmission()
    private let lock = NSLock()
    private struct Entry {
        let ticket: SSHAgentTicket
        var working = false
        var replyFinished = false
        var hostID: UUID?
        var keyIDs: Set<UUID> = []
        var authorityUnchanged: (@MainActor @Sendable () -> Bool)?
    }
    private var tickets: [UUID: Entry] = [:]

    func reserve(owner: UUID) -> SSHAgentTicket? {
        lock.withLock {
            guard tickets.count < SSHAgentPolicy.maximumPendingSigns else { return nil }
            let ticket = SSHAgentTicket(owner: owner)
            tickets[ticket.id] = Entry(ticket: ticket)
            ticket.armDeadline()
            return ticket
        }
    }
    @discardableResult
    func release(_ ticket: SSHAgentTicket) -> Bool {
        let accepted = ticket.finish()
        lock.withLock {
            guard var entry = tickets[ticket.id] else { return }
            entry.replyFinished = true
            if entry.working { tickets[ticket.id] = entry }
            else { tickets.removeValue(forKey: ticket.id) }
        }
        return accepted
    }
    func workStarted(_ ticket: SSHAgentTicket) {
        lock.withLock { tickets[ticket.id]?.working = true }
    }
    func workFinished(_ ticket: SSHAgentTicket) {
        lock.withLock {
            guard var entry = tickets[ticket.id] else { return }
            entry.working = false
            if entry.replyFinished { tickets.removeValue(forKey: ticket.id) }
            else { tickets[ticket.id] = entry }
        }
    }
    func watch(_ ticket: SSHAgentTicket, hostID: UUID, keyIDs: Set<UUID>,
               authorityUnchanged: @escaping @MainActor @Sendable () -> Bool) {
        lock.withLock {
            tickets[ticket.id]?.hostID = hostID
            tickets[ticket.id]?.keyIDs = keyIDs
            tickets[ticket.id]?.authorityUnchanged = authorityUnchanged
        }
    }
    @MainActor func refreshAuthorities() {
        let entries = lock.withLock { Array(tickets.values) }
        for entry in entries where entry.authorityUnchanged?() == false { entry.ticket.cancel() }
    }
    func cancel(hostID: UUID) {
        let affected = lock.withLock { tickets.values.filter { $0.hostID == hostID }.map(\.ticket) }
        affected.forEach { $0.cancel() }
    }
    func cancel(keyID: UUID) {
        let affected = lock.withLock { tickets.values.filter { $0.keyIDs.contains(keyID) }.map(\.ticket) }
        affected.forEach { $0.cancel() }
    }
    func cancel(owner: UUID) {
        let pending = lock.withLock { tickets.values.map(\.ticket).filter { $0.owner == owner } }
        pending.forEach { $0.cancel() }
    }
    func cancelAll() {
        let pending = lock.withLock { tickets.values.map(\.ticket) }
        pending.forEach { $0.cancel() }
    }
}

final class SSHAgentTicket: @unchecked Sendable {
    let id = UUID()
    let owner: UUID
    private let lock = NSLock()
    private var valid = true
    private let expires = ContinuousClock.now.advanced(by: .seconds(SSHAgentPolicy.requestTimeoutSeconds))
    private var cancellations: [@Sendable () -> Void] = []
    private var deadline: Task<Void, Never>?
    var isValid: Bool { lock.withLock { valid && ContinuousClock.now < expires } }
    init(owner: UUID) { self.owner = owner }

    func armDeadline() {
        let task = Task.detached { [weak self] in
            do { try await Task.sleep(for: .seconds(SSHAgentPolicy.requestTimeoutSeconds)) }
            catch { return }
            self?.cancel()
        }
        lock.withLock { deadline = task }
    }
    func onCancel(_ action: @escaping @Sendable () -> Void) {
        let run = lock.withLock { () -> Bool in
            guard valid else { return true }
            cancellations.append(action)
            return false
        }
        if run { action() }
    }
    func cancel() {
        let actions = lock.withLock { () -> [@Sendable () -> Void] in
            guard valid else { return [] }
            valid = false
            let actions = cancellations
            cancellations.removeAll()
            return actions
        }
        actions.forEach { $0() }
    }
    @discardableResult
    func finish() -> Bool {
        let result = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            let accepted = valid && ContinuousClock.now < expires
            valid = false
            cancellations.removeAll()
            let timer = deadline
            deadline = nil
            return (accepted, timer)
        }
        result.1?.cancel()
        return result.0
    }
}

/// The Face ID sheet makes the app inactive, and its successful reply
/// arrives before the app is active again (1.3 s on the iOS 26 simulator).
/// The fresh policy check after approval refuses an inactive app, so every
/// approved signature failed. Wait for the return, bounded. An app that is
/// left during the wait stays inactive and is still refused.
@MainActor
enum SSHAgentForegroundReturn {
    static func wait(limit: Duration = .seconds(3),
                     isActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !isActive(), !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

@MainActor
final class SSHAgentApprovalGate {
    static let shared = SSHAgentApprovalGate()
    typealias Evaluator = @Sendable (String) async -> BiometricAuthorizationResult
    #if DEBUG
    // XCTest installs this only for the explicitly opted-in live lane. The
    // production gate still owns serialization, freshness and cancellation.
    static var liveTestEvaluator: Evaluator?
    #endif
    private let evaluator: Evaluator
    private var tail: Task<Void, Never>?

    init(evaluator: @escaping Evaluator = { reason in
        #if DEBUG
        if let evaluate = await SSHAgentApprovalGate.liveTestEvaluator {
            return await evaluate(reason)
        }
        #endif
        let result = await BiometricGate.evaluateForKeyUse(reason: reason)
        if case .authenticated = result { await SSHAgentForegroundReturn.wait() }
        return result
    }) {
        self.evaluator = evaluator
    }

    func approve(ticket: SSHAgentTicket, reason: String,
                 stillAllowed: @escaping @MainActor @Sendable () async -> Bool) async -> BiometricAuthorization? {
        let previous = tail
        let evaluator = self.evaluator
        let task = Task<BiometricAuthorization?, Never> {
            await previous?.value
            let allowedBefore = await stillAllowed()
            guard !Task.isCancelled, ticket.isValid, allowedBefore else { return nil }
            let result = await evaluator(reason)
            guard case .authenticated(let authorization) = result else { return nil }
            let allowedAfter = await stillAllowed()
            guard !Task.isCancelled, ticket.isValid, allowedAfter else {
                authorization.context.invalidate()
                return nil
            }
            return authorization
        }
        tail = Task { _ = await task.value }
        ticket.onCancel { task.cancel() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}
