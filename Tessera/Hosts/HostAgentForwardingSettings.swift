import Foundation
import SwiftData
import TesseraCore
import UIKit

/// Device-local permission, without altering shipped models or their arrays.
@Model
final class HostAgentForwardingSettings {
    @Attribute(.unique) var hostID: UUID
    var enabled: Bool = false

    init(hostID: UUID, enabled: Bool = false) {
        self.hostID = hostID
        self.enabled = enabled
    }

    static func enabled(for hostID: UUID, in context: ModelContext) -> Bool {
        let descriptor = FetchDescriptor<HostAgentForwardingSettings>(predicate: #Predicate { $0.hostID == hostID })
        return (try? context.fetch(descriptor).first?.enabled) ?? false
    }

    static func remove(for hostID: UUID, in context: ModelContext) throws {
        let descriptor = FetchDescriptor<HostAgentForwardingSettings>(predicate: #Predicate { $0.hostID == hostID })
        for row in try context.fetch(descriptor) { context.delete(row) }
        SSHAgentAdmission.shared.cancel(hostID: hostID)
    }

    static func setEnabled(_ enabled: Bool, for hostID: UUID, in context: ModelContext, persist: () throws -> Void = {}) throws {
        let descriptor = FetchDescriptor<HostAgentForwardingSettings>(predicate: #Predicate { $0.hostID == hostID })
        let existing = try context.fetch(descriptor).first
        let row = existing ?? HostAgentForwardingSettings(hostID: hostID)
        let previous = row.enabled
        if existing == nil { context.insert(row) }
        row.enabled = enabled
        if previous != enabled { SSHAgentAdmission.shared.cancel(hostID: hostID) }
        do {
            try persist()
        } catch {
            // A later autosave must not commit a permission the editor reported as failed.
            if existing == nil { context.delete(row) } else { row.enabled = previous }
            throw error
        }
    }
}

/// An unrelated editor save must not write back a stale permission snapshot.
struct HostAgentForwardingDraft {
    private(set) var enabled: Bool
    private(set) var editedValue: Bool?
    init(enabled: Bool = false) { self.enabled = enabled }
    mutating func edit(_ enabled: Bool) { self.enabled = enabled; editedValue = enabled }
    mutating func save(host: PersistedHost, in context: ModelContext, persist: (ModelContext) throws -> Void = { try $0.save() },
                       prepare: () throws -> Void = {}) throws {
        // Restore only fields staged by this editor if a credential or storage operation fails.
        let original = (host.name, host.address, host.user, host.port, host.transportRaw, host.portForwardRulesData, host.identity)
        do {
            try prepare()
            guard let editedValue else { return try persist(context) }
            try HostAgentForwardingSettings.setEnabled(editedValue, for: host.id, in: context) { try persist(context) }
            self.editedValue = nil
        } catch {
            (host.name, host.address, host.user, host.port, host.transportRaw, host.portForwardRulesData, host.identity) = original
            throw error
        }
    }
}

struct SSHAgentKeyDescriptor: Sendable, Equatable {
    let identity: SSHAgentIdentity
    let algorithm: KeyAlgorithm
    let secureEnclave: Bool
    var createdAt: Date? = nil

    static func from(_ key: StoredKey) -> SSHAgentKeyDescriptor? {
        let parts = key.authorizedKeysLine.split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2, parts[0] == Substring(key.algorithm.rawValue),
              let blob = Data(base64Encoded: String(parts[1])),
              SSHAgentKeyAlgorithm.parse(publicKey: blob)?.rawValue == key.algorithm.rawValue else { return nil }
        return SSHAgentKeyDescriptor(identity: SSHAgentIdentity(id: key.id.uuidString, publicKey: blob,
            name: key.name, allowed: key.agentForwarding), algorithm: key.algorithm,
            secureEnclave: key.isSecureEnclave, createdAt: key.createdAt)
    }
}

struct SSHAgentSnapshot: Sendable {
    var hostID: UUID? = nil
    var authorityBinding: [String]? = nil
    var policy: SSHAgentPolicy
    let hostName: String
    let address: String
    let keys: [SSHAgentKeyDescriptor]
}

/// Non-secret binding, read from the same context as the snapshot's key rows.
private func sshAgentHostBinding(_ host: PersistedHost, in context: ModelContext) -> [String]? {
    let route = HostJumpChainResolver.resolve(for: host, in: context)
    guard !route.isBroken else { return nil }
    var binding: [String] = []
    for row in route.hops + [host] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let credential = try? encoder.encode(row.identity?.credentialMode ?? .none) else { return nil }
        binding += [row.id.uuidString, row.address, String(row.port), row.effectiveUser, row.transport.rawValue,
                    row.identity?.id.uuidString ?? "", credential.base64EncodedString()]
    }
    return binding
}

@MainActor
final class SSHAgentDeviceStore {
    static let shared = SSHAgentDeviceStore()
    private var context: ModelContext?
    private var reader: SSHAgentModelReader?
    private var observers: [NSObjectProtocol] = []

    func configure(_ context: ModelContext) {
        self.context = context
        reader = SSHAgentModelReader(container: context.container)
        guard observers.isEmpty else { return }
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                SSHAgentAdmission.shared.cancelAll()
            })
        }
    }

    private struct Authority: Equatable, Sendable {
        let binding: [String]
        let keys: [Key]
        struct Key: Equatable, Sendable {
            let id: String
            let publicKey: Data
            let algorithm: String
            let createdAt: Date?
            let enclave: Bool
            init(_ descriptor: SSHAgentKeyDescriptor) {
                id = descriptor.identity.id
                publicKey = descriptor.identity.publicKey
                algorithm = descriptor.algorithm.rawValue
                createdAt = descriptor.createdAt
                enclave = descriptor.secureEnclave
            }
        }
    }

    /// Compare only signing authority. OS hints, notes, tags and other hosts
    /// cannot affect a pending signature or a response waiting for window credit.
    private func authority(hostID: UUID, keyID: UUID?) -> Authority? {
        guard let container = context?.container else { return nil }
        // Other windows may save through different contexts. Never baseline a
        // retained model object whose values predate that save.
        let context = ModelContext(container)
        guard let host = try? context.fetch(FetchDescriptor<PersistedHost>(predicate: #Predicate { $0.id == hostID })).first,
              host.transport == .ssh, HostAgentForwardingSettings.enabled(for: hostID, in: context) else { return nil }
        guard let binding = sshAgentHostBinding(host, in: context),
              let rows = try? context.fetch(FetchDescriptor<StoredKey>()) else { return nil }
        let keys = rows.filter { $0.agentForwarding && (keyID == nil || $0.id == keyID) }
            .compactMap(SSHAgentKeyDescriptor.from).map(Authority.Key.init)
            .sorted { $0.id < $1.id }
        if keyID != nil && keys.isEmpty { return nil }
        return Authority(binding: binding, keys: keys)
    }

    func track(_ ticket: SSHAgentTicket, hostID: UUID?, keyID: UUID?, admission: SSHAgentAdmission = .shared) -> Bool {
        guard let hostID, let baseline = authority(hostID: hostID, keyID: keyID) else { return false }
        admission.watch(ticket, hostID: hostID, keyIDs: Set(baseline.keys.compactMap { UUID(uuidString: $0.id) })) { [weak self] in
            self?.authority(hostID: hostID, keyID: keyID) == baseline
        }
        return ticket.isValid
    }

    func binding(for hostID: UUID) -> [String]? { authority(hostID: hostID, keyID: nil)?.binding }

    /// The watched baseline must describe the exact snapshot being encoded or
    /// signed, including a same-ID key replacement before watcher registration.
    func track(_ ticket: SSHAgentTicket, snapshot: SSHAgentSnapshot, keyID: UUID?, admission: SSHAgentAdmission = .shared) -> Bool {
        guard let hostID = snapshot.hostID, let expectedBinding = snapshot.authorityBinding,
              let baseline = authority(hostID: hostID, keyID: keyID), baseline.binding == expectedBinding,
              snapshot.policy.refusal == nil else { return false }
        let expectedKeys = snapshot.keys.filter { $0.identity.allowed && (keyID == nil || $0.identity.id == keyID?.uuidString) }
            .map(Authority.Key.init).sorted { $0.id < $1.id }
        guard expectedKeys == baseline.keys else { return false }
        admission.watch(ticket, hostID: hostID, keyIDs: Set(baseline.keys.compactMap { UUID(uuidString: $0.id) })) { [weak self] in
            self?.authority(hostID: hostID, keyID: keyID) == baseline
        }
        return ticket.isValid
    }

    func shouldRequest(host: Host) -> Bool {
        host.transport == .ssh && authority(hostID: host.id, keyID: nil) != nil
    }

    func snapshot(host: Host, visible: Bool, live: Bool) async -> SSHAgentSnapshot? {
        guard let reader, let metadata = await reader.metadata(host: host) else { return nil }
        return SSHAgentSnapshot(hostID: host.id, authorityBinding: metadata.binding, policy: SSHAgentPolicy(
            hostEnabled: metadata.enabled, supportsTransport: host.transport == .ssh, serverAccepted: live,
            appActive: UIApplication.shared.applicationState == .active && !SSHAuthenticationPolicyStore.shared.isAppLocked,
            deviceUnlocked: UIApplication.shared.isProtectedDataAvailable, sessionVisible: visible),
            hostName: metadata.name, address: "\(host.address):\(host.port)", keys: metadata.keys)
    }
}

private struct SSHAgentMetadata: Sendable {
    let enabled: Bool
    let name: String
    let binding: [String]
    let keys: [SSHAgentKeyDescriptor]
}

/// Fresh contexts avoid retaining stale opt-ins across another context's save.
private actor SSHAgentModelReader {
    let container: ModelContainer
    init(container: ModelContainer) { self.container = container }
    func metadata(host: Host) -> SSHAgentMetadata? {
        let context = ModelContext(container)
        let hostID = host.id
        let descriptor = FetchDescriptor<PersistedHost>(predicate: #Predicate { $0.id == hostID })
        guard let current = try? context.fetch(descriptor).first,
              current.address == host.address, current.port == host.port,
              current.effectiveUser == host.user, current.transport == host.transport else { return nil }
        let route = HostJumpChainResolver.resolve(for: current, in: context)
        guard !route.isBroken, route.hops.count == host.jumpChain.count,
              zip(route.hops, host.jumpChain).allSatisfy({ saved, frozen in
                  saved.id == frozen.id && saved.address == frozen.address &&
                  saved.port == frozen.port && saved.effectiveUser == frozen.user
              }), let keys = try? context.fetch(FetchDescriptor<StoredKey>()) else { return nil }
        guard let binding = sshAgentHostBinding(current, in: context) else { return nil }
        let descriptors = keys.compactMap(SSHAgentKeyDescriptor.from).sorted { $0.identity.id < $1.identity.id }
        return SSHAgentMetadata(enabled: HostAgentForwardingSettings.enabled(for: host.id, in: context),
                                name: current.name, binding: binding, keys: descriptors)
    }
}
