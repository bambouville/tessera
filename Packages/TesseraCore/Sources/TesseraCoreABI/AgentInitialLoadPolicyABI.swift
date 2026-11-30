import Foundation
import TesseraAgentCore

@_cdecl("tessera_agent_process_proof_timeout_milliseconds")
public func tesseraAgentProcessProofTimeoutMilliseconds() -> UInt64 {
    AgentReadRecoveryPolicy.processProofTimeoutMilliseconds
}

@_cdecl("tessera_agent_initial_load_page_count")
public func tesseraAgentInitialLoadPageCount() -> Int32 { Int32(AgentInitialLoadPolicy.initialPageCount) }

@_cdecl("tessera_agent_read_retry_delay_milliseconds")
public func tesseraAgentReadRetryDelayMilliseconds(consecutiveFailures: Int32) -> UInt64 {
    AgentIngestionReadRetryPolicy.delayMilliseconds(consecutiveFailures: Int(consecutiveFailures))
}

/// Flags: 1 older history exists, 2 current foreground selection, 4 priority
/// work pending. Unknown bits fail closed, as does an uncommitted first page.
@_cdecl("tessera_agent_initial_load_should_prefetch")
public func tesseraAgentInitialLoadShouldPrefetch(completedPages: Int32, flags: UInt32) -> Int32 {
    guard flags & ~7 == 0 else { return 0 }
    return AgentInitialLoadPolicy.shouldPrefetch(completedPages: Int(completedPages),
        hasOlder: flags & 1 != 0, isCurrent: flags & 2 != 0, hasPriorityDemand: flags & 4 != 0) ? 1 : 0
}


/// Pure JSON projection. Two-pass copy-out, negative on malformed input.
@_cdecl("tessera_pane_thread_chip_project")
public func tesseraPaneThreadChipProject(inputBytes: UnsafePointer<UInt8>?, inputCount: Int,
    outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int) -> Int32 {
    guard let inputBytes, inputCount > 0, inputCount <= 4096,
          let input = try? JSONDecoder().decode(PaneThreadChip.Input.self, from: Data(bytes: inputBytes, count: inputCount)),
          let data = try? JSONEncoder().encode(PaneThreadChip.project(input)) else { return -1 }
    guard let outputBytes, outputCapacity > 0 else { return Int32(data.count) }
    guard outputCapacity >= data.count else { return -1 }
    data.copyBytes(to: outputBytes, count: data.count)
    return Int32(data.count)
}
