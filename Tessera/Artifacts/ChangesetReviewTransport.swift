import Foundation
@preconcurrency import Citadel
import NIOCore
import TesseraArtifactsCore

struct ChangesetExecOutput: Sendable {
    var stdout = Data()
    var stderr = Data()
    var exitCode: Int = 0
}

typealias DocumentReviewExecute = @Sendable (String, Data, Int) async throws -> ChangesetExecOutput

typealias ChangesetExecute = @Sendable (String, Int) async throws -> ChangesetExecOutput

/// How a review command may open a Mosh session's auxiliary SSH route when it
/// is not open. `interactive`: a user action (opening or selecting the tab,
/// Retry, opening a file, Send, commenting), which may raise Face ID or a
/// passcode. `quiet`: everything else (entry lookups, chrome checks, polls,
/// document loads), which may dial only when no prompt can appear.
enum ReviewDial: Sendable, Equatable { case interactive, quiet }

/// One dial decision for a review command on a Mosh session's auxiliary
/// route. Raw values are diagnostics labels (no `@`).
enum ReviewDialDecision: String, Sendable, Equatable {
    /// The route is open: no dial.
    case reuse
    case dialInteractive = "dialled-interactive"
    case dialQuiet = "dialled-quiet"
    case needsPrompt = "skipped-needs-prompt"
    case backingOff = "skipped-backoff"

    /// After a failed dial (quiet or interactive), quiet reads wait this long.
    static let backoff: TimeInterval = 60
    var dials: Bool { self == .dialInteractive || self == .dialQuiet }
    var runs: Bool { self == .reuse || dials }

    /// No prompt can appear while dialling: no biometric, owner-presence or
    /// Secure Enclave key, and no jump hosts (each hop resolves its own key).
    static func promptFree(requireBiometric: Bool, isSecureEnclave: Bool, ownerPresence: Bool = false, jumpHosts: Int) -> Bool {
        !requireBiometric && !isSecureEnclave && !ownerPresence && jumpHosts == 0
    }
    /// An interactive action ignores (and the caller clears) the backoff.
    static func decide(_ dial: ReviewDial, routeOpen: Bool, promptFree: Bool, lastFailure: Date?, now: Date = Date()) -> Self {
        if routeOpen { return .reuse }
        if dial == .interactive { return .dialInteractive }
        if !promptFree { return .needsPrompt }
        if let lastFailure, now.timeIntervalSince(lastFailure) < backoff { return .backingOff }
        return .dialQuiet
    }
}

/// A quiet dial found that the live credential policy would prompt.
struct ReviewDialNeedsPrompt: Error {}

/// A bounded, cancellable child channel. Never opens or tears down the parent
/// connection and never decodes stdout (Git paths are byte strings).
@MainActor
enum ChangesetRawExec {
    nonisolated static func scriptWire(_ script: String) throws -> (command: String, stdin: Data) {
        guard script.utf8.count <= ChangesetCommands.maximumCommandBytes else { throw ChangesetError.invalidArgument }
        return ("/bin/sh -s", Data((script + "\n").utf8))
    }

    static func run(client: SSHClient, command: String, maximumBytes: Int, stdin: Data? = nil) async throws -> ChangesetExecOutput {
        let script = try (stdin == nil ? scriptWire(command) : nil)
        let operation = Operation(maximumBytes: maximumBytes, entryEvidence: stdin == nil)
        let statusToken = UUID().uuidString
        let wireCommand: String
        if stdin != nil {
            // Citadel does not expose a missing SSH ExitStatus. Observe the
            // actual core command's shell status, independently of EOF/receipt.
            wireCommand = try DocumentReviewExecReceipt.wireCommand(command, token: statusToken)
        } else { wireCommand = script!.command }
        guard stdin == nil || wireCommand.utf8.count <= 65_536 else { throw DocumentReviewError.limit }
        var result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value = try await operation.run {
                try await client.withExec(wireCommand) { inbound, writer in
                    guard await operation.accept(close: { try? await writer.close() }) else { return }
                    var input = ByteBuffer()
                    if let stdin { input.writeBytes(stdin) }
                    else { input.writeBytes(script!.stdin) }
                    do {
                        if input.readableBytes > 0 { try await writer.write(input) }
                        try await writer.closeInput()
                    } catch let error as ChannelError where stdin != nil && Self.closedBeforeInput(error) {
                        // A command that reads no input (a document load sends
                        // none) can finish and the host close the channel before
                        // this write lands: "I/O on closed channel" failed the
                        // first open of a page (peer H-05, r5 and r6). Its output
                        // is already on inbound, and the status receipt below
                        // still proves the command ran to the end. A script sent
                        // on stdin is read before it runs, so no such race.
                    }
                    do {
                        for try await chunk in inbound {
                            switch chunk {
                            case .stdout(let bytes): try await operation.append(Data(bytes.readableBytesView), error: false)
                            case .stderr(let bytes): try await operation.append(Data(bytes.readableBytesView), error: true)
                            }
                        }
                    } catch is SSHClient.CommandFailed where stdin != nil {
                        // Citadel ends the stream with CommandFailed for any
                        // non-zero exit, after the last output. A document
                        // command's status is its receipt's to report: exit 3
                        // is "another review was saved", which never reached
                        // the model on a real host. A missing receipt still fails.
                    }
                }
            }
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { @MainActor in operation.finish(.failure(CancellationError())) }
        }
        if stdin != nil { result = try DocumentReviewExecReceipt.status(result, token: statusToken) }
        return result
    }

    nonisolated static func closedBeforeInput(_ error: ChannelError) -> Bool {
        switch error {
        case .ioOnClosedChannel, .alreadyClosed, .outputClosed: return true
        default: return false
        }
    }

    @MainActor
    final class Operation {
        let maximumBytes: Int
        private let entryEvidence: Bool
        private var overflowFailure: Error {
            if entryEvidence { return ChangesetEntryFailure(reason: "capped", stderr: output.stderr) }
            return ChangesetReadError.incomplete
        }
        var output = ChangesetExecOutput()
        var continuation: CheckedContinuation<ChangesetExecOutput, Error>?
        var worker: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var close: (@Sendable () async -> Void)?
        var finished = false
        private var cleanup: Task<Void, Never>?
        private var cleanupDeadline: Task<Void, Never>?
        private let cleanupTimeout: Duration
        private let timeout: Duration
        /// 30 s per command, as on Android: a large tree's status or a cold
        /// disk can take well over 15 s on a slow host.
        static let commandTimeout: Duration = .seconds(30)
        init(maximumBytes: Int, cleanupTimeout: Duration = .seconds(2), entryEvidence: Bool = false, timeout: Duration = Operation.commandTimeout) {
            self.maximumBytes = maximumBytes; self.cleanupTimeout = cleanupTimeout; self.entryEvidence = entryEvidence
            self.timeout = timeout
        }
        /// Change-set reads name the host problem (classified by the core);
        /// document reads keep their own wording.
        private var timeoutFailure: Error {
            if entryEvidence { return ChangesetReadError.host(.timedOut, version: nil) }
            return FileBridgeError.remoteOperationFailed(String(localized: "Reading changes timed out"))
        }

        func run(_ execute: @escaping @MainActor () async throws -> Void) async throws -> ChangesetExecOutput {
            try await withCheckedThrowingContinuation { continuation in
                guard !finished else { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                deadline = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    finish(.failure(timeoutFailure))
                }
                worker = Task {
                    do { try await execute(); finish(.success(output)) }
                    catch { finish(.failure(error)) }
                }
            }
        }
        func accept(close: @escaping @Sendable () async -> Void) async -> Bool {
            guard !finished else { await close(); return false }
            self.close = close
            return true
        }
        func append(_ bytes: Data, error: Bool) throws {
            guard !finished else { throw CancellationError() }
            if error {
                guard output.stderr.count + bytes.count <= 16_384 else {
                    if entryEvidence { output.stderr.append(bytes.prefix(max(0, 16_384 - output.stderr.count))) }
                    throw overflowFailure
                }
                output.stderr.append(bytes)
            } else {
                guard output.stdout.count + bytes.count <= maximumBytes else { throw overflowFailure }
                output.stdout.append(bytes)
            }
        }
        func finish(_ result: Result<ChangesetExecOutput, Error>) {
            guard !finished else { return }
            finished = true
            deadline?.cancel(); deadline = nil
            let activeWorker = worker, closeChannel = close
            activeWorker?.cancel()
            // Admission stays occupied through child-channel cleanup and the
            // withExec worker's exit. A broken close has a bounded grace period.
            cleanup = Task {
                if let closeChannel { await closeChannel() }
                await activeWorker?.value
                complete(result)
            }
            cleanupDeadline = Task {
                do { try await Task.sleep(for: cleanupTimeout) } catch { return }
                complete(result)
            }
        }
        private func complete(_ result: Result<ChangesetExecOutput, Error>) {
            guard let completion = continuation else { return }
            continuation = nil
            cleanup?.cancel(); cleanup = nil
            cleanupDeadline?.cancel(); cleanupDeadline = nil
            worker = nil; close = nil
            completion.resume(with: result)
        }
    }
}

/// Only document delivery uses this private native nonce trailer. Stdout remains
/// the core's byte-exact NUL receipt; unrelated stderr stays separate.
enum DocumentReviewExecReceipt {
    static func wireCommand(_ command: String, token: String) throws -> String {
        // The status trailer belongs to the POSIX script; the shared core then
        // turns the whole script into one physical line that bash, zsh, fish and
        // tcsh login shells all hand to /bin/sh unchanged. Stdin stays the payload.
        let script = command + "\nreview_status=$?; printf '\\000TESSERA_STATUS_" + token + ":%s\\000' \"$review_status\" >&2; exit \"$review_status\""
        do { return try DocumentReviewDelivery.portableCommand(script) } catch { throw DocumentReviewError.limit }
    }

    static func status(_ output: ChangesetExecOutput, token: String) throws -> ChangesetExecOutput {
        let prefix = Data(("\0TESSERA_STATUS_" + token + ":").utf8)
        guard let range = output.stderr.range(of: prefix),
              output.stderr.range(of: prefix, in: range.upperBound..<output.stderr.endIndex) == nil,
              output.stderr.last == 0,
              let digits = String(data: output.stderr[range.upperBound..<output.stderr.index(before: output.stderr.endIndex)], encoding: .utf8),
              !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let status = Int(digits), (0...255).contains(status) else {
            throw DocumentReviewError.unavailable
        }
        var result = output
        result.stderr = output.stderr.prefix(range.lowerBound)
        result.exitCode = status
        return result
    }
}
