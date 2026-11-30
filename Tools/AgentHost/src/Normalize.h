#pragma once
#include <simdjson.h>
#include <string>
#include <vector>

namespace tessera {
struct NormalizedRecord {
    std::string json;
    std::string sourceType;
    std::string disposition;
    std::string providerID;
    std::string parentID;
    // Codex only: the turn an item belongs to. A Codex item is named by its
    // turn and providerID together.
    std::string turnID;
    bool visible = false;
    // Metadata-only Claude branch index; never serialized as message content.
    bool chainEntry = false, chainMessage = false, chainMain = false, parentField = false;
    std::string chainID, chainParentID;
    bool chainUnproven = false;
    // Claude only. A root compact_boundary (parentUuid null/absent) resumes
    // display ancestry at an effective parent chosen by the index; its
    // advisory logicalParentUuid is empty when absent, ill-typed or ambiguous.
    // chainSidechain marks isSidechain/teamName records of any node type.
    bool chainCompactBoundary = false, chainSidechain = false;
    // Validation needs these presence bits after display drops the proof IDs.
    bool chainHasMessageID = false, chainHasToolUses = false, chainHasToolResults = false;
    std::string chainLogicalParentID;
    // Claude batch proof only; never part of the wire payload. IDs are exact,
    // bounded structural values, not display text or hash-only identities.
    std::string chainMessageID;
    std::vector<std::string> chainToolUses, chainToolResults;
    // Used only by the legacy-index readRecord callback, never by a page
    // normalizer or wire payload. Exact bodies are bounded by the input DOM
    // and released when the opposite copy arrives or the turn boundary ends.
    std::string legacyMatchText, legacyMatchRole;
    bool legacyEvent = false, legacyBoundary = false;
};
#ifdef TESSERA_NORMALIZE_TESTING
struct ChainProofWork { size_t materializedIDs = 0, keyAllocations = 0; };
ChainProofWork chainProofWork();
void resetChainProofWork();
#endif
NormalizedRecord normalize(const std::string& provider, simdjson::dom::element source, bool truncated,
                           const std::string& fallbackID = {});
NormalizedRecord normalizeKimi(simdjson::dom::element source, bool truncated, const std::string& fallbackID = {});
// Only the chain fields, source type and Pi identity ClaudeChainIndex decodes
// ("claude" or "pi"); no display JSON except a Pi session header's.
NormalizedRecord normalizeChainMetadata(const std::string& provider, simdjson::dom::element source, bool truncated,
                                        const std::string& fallbackID = {});
NormalizedRecord normalizeCodexItem(simdjson::dom::element item, const std::string& turnID, bool truncated = false);
// Core TurnItem (rollout item_completed) uses a different tagged vocabulary
// from public ThreadItem. Selection/ownership/revision merging is the caller's
// responsibility; this function only converts a single item's display fields.
NormalizedRecord normalizeCodexCoreItem(simdjson::dom::element item, const std::string& turnID, bool truncated = false);
// Copies a rollout envelope's `timestamp` onto a normalized Codex record.
NormalizedRecord withCodexEventTime(NormalizedRecord record, simdjson::dom::element source);
}
