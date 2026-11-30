#include "ClaudeChainIndex.h"
#include "PageWindow.h"
#include "Catalog.h"
#include "Json.h"
#include <optional>
#include <algorithm>
#include <set>
#include <stdexcept>

namespace tessera {
namespace {
bool batchContext(const ClaudeChainIndex::Entry& value) {
    return value.node && !value.message && !value.sidechain && !value.boundary;
}
bool batchContext(const ClaudeChainIndex::Entry& child, const ClaudeChainIndex::Entry& parent) {
    return batchContext(child) && parent.node && !parent.sidechain && !parent.boundary &&
        child.parent == parent.id && parent.start < child.start;
}
bool batchAssistant(const ClaudeChainIndex::Entry& child, const ClaudeChainIndex::Entry& parent, const std::string& messageID) {
    return child.main && (parent.main || batchContext(parent)) && !child.messageID.empty() && child.messageID == messageID &&
        child.parent == parent.id && parent.start < child.start;
}
bool batchResult(const ClaudeChainIndex::Entry& child, const ClaudeChainIndex::Entry& parent) {
    if (!child.main || !parent.main || parent.messageID.empty() || child.toolResults.empty() ||
        child.parent != parent.id || parent.start >= child.start) return false;
    for (const auto& id : child.toolResults)
        if (std::find(parent.toolUses.begin(), parent.toolUses.end(), id) == parent.toolUses.end()) return false;
    return true;
}
size_t entryBytes(const ClaudeChainIndex::Entry& value) {
    size_t result = value.id.capacity() + value.parent.capacity() + value.logicalParent.capacity() + value.messageID.capacity() +
        (value.toolUses.capacity() + value.toolResults.capacity()) * sizeof(std::string);
    for (const auto* ids : {&value.toolUses, &value.toolResults}) for (const auto& id : *ids) result += id.capacity();
    return result;
}
}
std::vector<size_t> ClaudeChainIndex::chain(const std::vector<Entry>& entries, const std::function<bool()>& cancelled,
        bool includeTrailingContext) {
    std::map<std::string, size_t> latest;
    std::set<std::string> parents;
    for (size_t i = 0; i < entries.size(); ++i) if (entries[i].node) latest[entries[i].id] = i;
    // Revisions replace both body and parent. Retaining an obsolete parent
    // edge can falsely hide the newest authored leaf as a nonterminal node.
    for (const auto& entry : latest) {
        const auto& parent = entries[entry.second].parent;
        if (!parent.empty()) parents.insert(parent);
    }
    std::optional<size_t> mainLeaf, anyLeaf;
    std::optional<size_t> mainTerminal, anyTerminal;
    std::vector<bool> resolved(entries.size(), false);
    std::vector<std::optional<size_t>> nearest(entries.size());
    size_t work = 0;
    for (size_t terminal = 0; terminal < entries.size(); ++terminal) {
        const auto& entry = entries[terminal];
        // Intentional correction to SDK's first-terminal tie: a rewritten
        // terminal UUID must expose its newest body, not stale live output.
        if (!entry.node || parents.count(entry.id) || latest.at(entry.id) != terminal) continue;
        std::optional<size_t> current = terminal;
        std::set<size_t> visited;
        std::vector<size_t> trail;
        std::optional<size_t> leaf;
        while (current && visited.insert(*current).second) {
            if ((++work % 64) == 0 && cancelled && cancelled()) throw std::runtime_error("cancelled");
            const auto index = *current; const auto& node = entries[index];
            if (resolved[index]) { leaf = nearest[index]; break; }
            trail.push_back(index);
            if (node.message) { leaf = index; break; }
            const auto parent = latest.find(node.parent);
            current = node.parent.empty() || parent == latest.end() ? std::nullopt : std::optional<size_t>(parent->second);
        }
        for (const auto index : trail) { resolved[index] = true; nearest[index] = leaf; }
        if (!leaf) continue;
        auto newer = [&](const std::optional<size_t>& selected, const std::optional<size_t>& tail) {
            return !selected || latest.at(entries[*leaf].id) > latest.at(entries[*selected].id) ||
                (*leaf == *selected && (!tail || terminal > *tail));
        };
        if (newer(anyLeaf, anyTerminal)) { anyLeaf = leaf; anyTerminal = terminal; }
        if (entries[*leaf].main && newer(mainLeaf, mainTerminal)) { mainLeaf = leaf; mainTerminal = terminal; }
    }
    // Message selection remains SDK-equivalent. For stable window ordinals,
    // also admit its current trailing context chain now, not only when a
    // later user message parents to it. Otherwise an ordinary new turn inserts
    // old attachments before already-admitted bookkeeping and resets history.
    // Competing context-only branches choose the latest terminal, without
    // selecting a different authored-message leaf.
    const auto leaf = includeTrailingContext ? (mainLeaf ? mainTerminal : anyTerminal) : (mainLeaf ? mainLeaf : anyLeaf);
    std::vector<size_t> result;
    if (!leaf) {
        // Authored nodes with no reachable terminal form a cycle. Publishing
        // an empty transcript would conceal a structural failure as EOF.
        for (const auto& entry : latest) if (entries[entry.second].message)
            throw std::runtime_error("claudeIndexUnproven");
        return result;
    }
    // Only the selected ancestry continues through a compaction boundary; it
    // never chooses another leaf. The effective parent starts before the
    // boundary, but a forward parentUuid below it could lead back onto the
    // path, so once a boundary is crossed each step must reach a node earlier
    // than the whole path so far, or the path stops there (see header).
    auto effectiveParent = [&](size_t index) -> std::optional<size_t> {
        const auto& node = entries[index];
        if (!node.boundary || !node.parent.empty()) {
            const auto parent = latest.find(node.parent);
            return node.parent.empty() || parent == latest.end() ? std::nullopt : std::optional<size_t>(parent->second);
        }
        const auto logical = node.logicalParent.empty() ? latest.end() : latest.find(node.logicalParent);
        if (logical != latest.end() && entries[logical->second].start < node.start) return logical->second;
        for (size_t candidate = index; candidate-- > 0;) {
            if ((++work % 64) == 0 && cancelled && cancelled()) throw std::runtime_error("cancelled");
            const auto& value = entries[candidate];
            if (value.node && !value.sidechain && value.start < node.start && latest.at(value.id) == candidate) return candidate;
        }
        return std::nullopt;
    };
    // Leaf choice is unchanged; display ancestry closes a proven API batch.
    // Only exact parent-linked fragments and answers to their own tool IDs
    // join it. Prompt siblings, retries and sidechains cannot supply proof.
    const auto none = entries.size();
    std::vector<size_t> group(entries.size(), none), previous(entries.size(), none), last(entries.size(), none);
    std::vector<bool> tools(entries.size(), false);
    size_t active = none;
    for (size_t i = 0; i < entries.size(); ++i) {
        const auto& value = entries[i];
        if (!value.node || latest.at(value.id) != i) continue;
        const auto parent = latest.find(value.parent);
        size_t root = none;
        if (parent != latest.end() && parent->second < i && group[parent->second] != none && group[parent->second] == active) {
            const auto p = parent->second, g = group[p];
            if (batchAssistant(value, entries[p], entries[g].messageID) || batchResult(value, entries[p]) || batchContext(value, entries[p])) root = g;
        }
        if (root == none && value.main && !value.messageID.empty()) root = i;
        if (root != none) {
            group[i] = root; previous[i] = root == i ? none : last[root]; last[root] = i;
            tools[root] = tools[root] || !value.toolUses.empty();
        }
        if (value.main || value.boundary) active = value.boundary ? none : root;
    }
    auto batchEnd = [&](size_t root) {
        auto at = last[root];
        while (!tools[root] && at != none && batchContext(entries[at])) at = previous[at];
        return at;
    };
    bool inBatch = false;
    std::optional<size_t> current = leaf;
    std::set<std::string> visited;
    uint64_t minimum = UINT64_MAX;
    bool crossed = false;
    while (current) {
        if (!inBatch && group[*current] != none && tools[group[*current]]) {
            // A raw assistant edge keeps its cutoff, but enters the ordered
            // batch now. Raw-walking b -> result -> tail(b) would revisit b.
            // A later parent on a fragment forks before its results and
            // follows raw ancestry at that fragment cutoff.
            if (!entries[*current].messageID.empty()) {
                if (*current == *leaf) current = batchEnd(group[*current]);
                inBatch = true;
            } else if (!entries[*current].toolResults.empty() || (batchContext(entries[*current]) && tools[group[*current]])) {
                current = batchEnd(group[*current]); inBatch = true;
            }
        }
        if ((++work % 64) == 0 && cancelled && cancelled()) throw std::runtime_error("cancelled");
        if (!visited.insert(entries[*current].id).second) throw std::runtime_error("claudeIndexUnproven");
        result.push_back(*current);
        const auto& node = entries[*current];
        minimum = std::min(minimum, node.start);
        crossed = crossed || (node.boundary && node.parent.empty());
        auto next = effectiveParent(*current);
        if (inBatch) {
            auto before = previous[*current];
            while (!tools[group[*current]] && before != none && batchContext(entries[before])) before = previous[before];
            if (before != none) next = before;
            else inBatch = false;
        }
        if (crossed && next && entries[*next].start >= minimum) break;
        current = next;
    }
    std::reverse(result.begin(), result.end());
    return result;
}

namespace {
constexpr uint16_t nodeFlag = 1, messageFlag = 2, mainFlag = 4, latestFlag = 8,
    parentedFlag = 16, resolvedFlag = 32, visitingFlag = 64,
    // Persistent record facts for Claude compaction. logicalFlag is derived:
    // the boundary's stored parent came from its logicalParentUuid.
    sidechainFlag = 128, boundaryFlag = 256, logicalFlag = 512, batchFlag = 1024, assistantFlag = 2048, contextFlag = 4096, toolFlag = 8192, toolBatchFlag = 16384,
    persistentFlags = nodeFlag | messageFlag | mainFlag | sidechainFlag | boundaryFlag | batchFlag | assistantFlag | contextFlag | toolFlag;
constexpr uint64_t absent = UINT64_MAX, unresolvedLink = UINT64_MAX - 1;
uint16_t recordFlags(const ClaudeChainIndex::Entry& entry) {
    return static_cast<uint16_t>((entry.node ? nodeFlag : 0) | (entry.message ? messageFlag : 0) | (entry.main ? mainFlag : 0) |
        (entry.sidechain ? sidechainFlag : 0) | (entry.boundary ? boundaryFlag : 0) |
        (!entry.messageID.empty() || !entry.toolResults.empty() ? batchFlag : 0) | (!entry.messageID.empty() ? assistantFlag : 0) |
        (batchContext(entry) ? contextFlag : 0) | (!entry.toolUses.empty() ? toolFlag : 0));
}
// Includes retained metadata and link hints, both old/new selections, the
// retained identity and dangling-parent tables, ancestry/nearest scratch, and
// vector-capacity rounding. Payloads stay in the reader's separately bounded
// 100-record page, never in this index.
constexpr size_t recordCost = 192;
class RecordWork {
public:
    RecordWork(JsonlReader& reader, uint64_t& total) : reader_(reader), total_(total), before_(reader.recordReads()) {}
    ~RecordWork() { total_ += reader_.recordReads() - before_; }
private:
    JsonlReader& reader_;
    uint64_t& total_;
    uint64_t before_;
};
// The index decodes only chain fields: display normalization of every record
// dominated a cold index and each ancestry walk of a long transcript. The
// kind lets a continuation remember these results as it does the default's,
// so a page larger than one slice still finishes. A reader's own normalizer
// is kept.
class MetadataReads {
public:
    MetadataReads(JsonlReader& reader, bool pi) : reader_(reader), previous_(reader.normalizer()),
            previousKind_(reader.normalizerKind()) {
        if (previous_) return;
        const std::string provider = pi ? "pi" : "claude";
        reader.setNormalizer([provider](simdjson::dom::element value, bool truncated) {
            return normalizeChainMetadata(provider, value, truncated);
        }, "chainMetadata:" + provider);
    }
    ~MetadataReads() { reader_.setNormalizer(std::move(previous_), std::move(previousKind_)); }
    MetadataReads(const MetadataReads&) = delete;
    MetadataReads& operator=(const MetadataReads&) = delete;
private:
    JsonlReader& reader_;
    JsonlReader::Normalizer previous_;
    std::string previousKind_;
};
uint64_t identityHash(const std::string& value) {
    uint64_t result = 1469598103934665603ULL;
    for (const unsigned char byte : value) { result ^= byte; result *= 1099511628211ULL; }
    return result;
}
// Whether a power-of-two-word Bloom filter may hold the UUID (an empty one
// holds nothing); insert adds it.
bool bloomBits(std::vector<uint64_t>& bloom, const std::string& id, bool insert) {
    if (bloom.empty()) return false;
    const auto mask = bloom.size() * 64 - 1;
    uint64_t hash = identityHash(id); bool present = true;
    for (unsigned i = 0; i < 7; ++i) {
        // Independent mixed positions keep sequential synthetic IDs from
        // concentrating in adjacent bits. Collisions never imply equality.
        hash += 0x9e3779b97f4a7c15ULL;
        auto mixed = hash; mixed = (mixed ^ (mixed >> 30)) * 0xbf58476d1ce4e5b9ULL;
        mixed = (mixed ^ (mixed >> 27)) * 0x94d049bb133111ebULL; mixed ^= mixed >> 31;
        const auto bit = mixed & mask, value = uint64_t(1) << (bit & 63);
        present = present && (bloom[bit / 64] & value);
        if (insert) bloom[bit / 64] |= value;
    }
    return present;
}
// Each UUID/parent filter uses at most a sixteenth, with an 8-word floor.
size_t idWords(size_t budget) {
    const auto wordLimit = std::max<size_t>(8, budget / (16 * sizeof(uint64_t)));
    size_t words = 8; while (words <= wordLimit / 2) words *= 2;
    return words;
}
// Halves a filter to at most `words`. A bit's position is the hash under a
// mask, so the fold is the filter a fill at that size would have built.
void foldBloom(std::vector<uint64_t>& bloom, size_t words) {
    auto size = bloom.size();
    if (size <= words) return;
    while (size > words) { size /= 2; for (size_t i = 0; i < size; ++i) bloom[i] |= bloom[i + size]; }
    std::vector<uint64_t>(bloom.begin(), bloom.begin() + size).swap(bloom);
}
void checkCancelled(const std::function<bool()>& cancelled) {
    if (cancelled && cancelled()) throw std::runtime_error("cancelled");
}
}

size_t ClaudeChainIndex::compactCapacity(size_t budget) {
    // The object and its recent-UUID ring (each string at most recentIdLimit
    // bytes plus allocator rounding) are fixed costs outside recordCost.
    const size_t fixed = sizeof(ClaudeChainIndex) + recentSlots * (recentIdLimit + 32);
    return budget > fixed ? (budget - fixed) / recordCost : 0;
}

size_t ClaudeChainIndex::bytes() const {
    size_t result = entries_.capacity() * sizeof(Compact) + selected_.capacity() * sizeof(uint64_t) +
        window_.capacity() * sizeof(CachedEntry) + identities_.capacity() * sizeof(Identity) + identity_.capacity() +
        generation_.capacity() + lookup_.id.capacity() + sizeof(*this) + dangling_.capacity() * sizeof(uint64_t) +
        linearBuild_.bloom.capacity() * sizeof(uint64_t) + checkpoints_.capacity() * sizeof(CachedEntry) +
        (seenIds_.capacity() + repeatedIds_.capacity() + parentIds_.capacity()) * sizeof(uint64_t) + copies_.capacity() * sizeof(copies_[0]) +
        (lateMax_.capacity() + build_.late.capacity()) * sizeof(uint64_t);
    for (const auto& value : recent_) result += value.id.capacity();
    for (const auto& [_, value] : lazyCheckpoints_)
        result += sizeof(value) + 64 + (value.node ? entryBytes(*value.node) : 0);
    for (const auto* value : {&tail_, &cursor_.node, &build_.candidate, &build_.leaf, &build_.child,
            &build_.bestLeaf, &build_.bestTerminal, &build_.current, &build_.oldTail, &maximumCurrent_, &linearBuild_.previous,
            &linearBuild_.candidate, &boundaryLookup_.candidate})
        if (*value) result += entryBytes(**value);
    for (const auto* state : {&batchLookup_, &batchTailLookup_})
        for (const auto* value : {&state->current, &state->root, &state->candidate, &state->last, &state->before, &state->linkParent, &state->authored, &state->beforeAuthored})
            if (*value) result += entryBytes(**value);
    for (const auto* members : {&batchProof_.members, &previousBatchProof_.members, &overflowProof_.members, &batchLookup_.members, &batchTailLookup_.members})
        result += members->capacity() * sizeof(BatchMember);
    for (const auto* identities : {&batchProof_.identities, &previousBatchProof_.identities, &overflowProof_.identities, &batchLookup_.identities, &batchTailLookup_.identities}) {
        result += identities->capacity() * sizeof(BatchIdentity);
        for (const auto& value : *identities) result += value.id.capacity();
    }
    for (const auto* proof : {&batchProof_, &previousBatchProof_, &overflowProof_}) result += proof->messageID.capacity();
    for (const auto* dependencies : {&batchProof_.dependencies, &previousBatchProof_.dependencies, &overflowProof_.dependencies,
            &batchLookup_.dependencies, &batchTailLookup_.dependencies}) if (*dependencies) {
        result += sizeof(BatchDependencies) + (*dependencies)->bloom.capacity() * sizeof(uint64_t) +
            (*dependencies)->ids.capacity() * sizeof(std::string);
        for (const auto& id : (*dependencies)->ids) result += id.capacity();
    }
    if (rawBatches_) {
        result += sizeof(*rawBatches_);
        for (const auto& range : *rawBatches_) result += range.dependencies.capacity() * sizeof(uint64_t);
    }
    if (batchParentLookup_.parent) result += entryBytes(*batchParentLookup_.parent);
    if (parentNames_) result += parentNames_->bytes();
    return result;
}

ClaudeChainIndex::Entry ClaudeChainIndex::decode(const PositionedRecord& record, uint64_t previousStart) const {
    const auto& value = record.value;
    if (value.disposition == "malformed" || value.disposition == "unsupported" || value.chainUnproven)
        throw std::runtime_error("claudeIndexUnproven");
    // Compaction fields are Claude-only; Pi records never carry them.
    const bool boundary = !pi_ && value.chainCompactBoundary && value.chainParentID.empty();
    Entry result{record.start, record.end, value.chainID, value.chainParentID,
        value.chainEntry, value.chainMessage, value.chainMain,
        boundary ? value.chainLogicalParentID : std::string(), boundary, !pi_ && value.chainSidechain};
    if (!pi_) { result.messageID = value.chainMessageID; result.toolUses = value.chainToolUses; result.toolResults = value.chainToolResults; }
    if (pi_ && value.sourceType != "session") {
        if (piVersion_ == 1) {
            result.id = "v1:" + std::to_string(record.start);
            result.parent = previousStart == absent ? "" : "v1:" + std::to_string(previousStart);
        } else if (!value.parentField || result.id.empty()) throw std::runtime_error("piChainUnproven");
        result.node = true;
    }
    return result;
}

ClaudeChainIndex::Entry ClaudeChainIndex::readEntry(JsonlReader& reader, uint64_t start, uint64_t end, PositionedRecord* display) const {
    auto read = [&] {
        uint64_t previous = absent;
        if (pi_ && piVersion_ == 1 && start) {
            const auto before = reader.page(start, false, 1);
            if (!before.records.empty() && before.records.front().value.sourceType != "session") previous = before.records.front().start;
        }
        if (!display) return decode(reader.readRecord(start, end), previous);
        *display = reader.readRecord(start, end);
        return decode(*display, previous);
    };
    if (!display) return read();
    // Pi v1's predecessor also feeds the page cache; metadata there would
    // decode it again for display. Restore the projection on every exit.
    auto normalizer = reader.normalizer(); auto kind = reader.normalizerKind();
    reader.setNormalizer({});
    try {
        auto result = read();
        reader.setNormalizer(std::move(normalizer), std::move(kind));
        return result;
    } catch (...) { reader.setNormalizer(std::move(normalizer), std::move(kind)); throw; }
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::latest(JsonlReader& reader, const std::string& id,
        const std::function<bool()>& cancelled, uint64_t hint) {
    if (id.empty()) return std::nullopt;
    if (pi_ && piVersion_ == 1 && id.compare(0, 3, "v1:") == 0) {
        const auto start = std::stoull(id.substr(3));
        const auto page = reader.page(start, true, 1);
        if (page.records.empty() || page.records.front().start != start) throw std::runtime_error("piChainUnproven");
        return readEntry(reader, page.records.front().start, page.records.front().end);
    }
    // Explicit hints ask for the current global revision. Unhinted calls
    // also prove prefix-local absence and must keep their scoped lookup.
    if (!pi_ && hint != absent && idsEnd_ >= position_ && parentNames_ && parentNames_->end() == position_) {
        if (const auto at = parentNames_->position(id)) {
            lookup_.active = false;
            if (*at == absent) return std::nullopt;
            checkCancelled(cancelled);
            const auto page = reader.page(*at, true, 1);
            if (page.records.empty() || page.records.front().start != *at) throw std::runtime_error("claudeIndexUnproven");
            const auto value = decode(page.records.front());
            if (!value.node || value.id != id) throw std::runtime_error("claudeIndexUnproven");
            return value;
        }
    }
    if (!lookup_.active || lookup_.id != id) {
        // A lone copy is current wherever it lies: search back from the
        // hint, where it usually is, then the part after the hint. From the
        // end of the file, a walk down a long path rereads it at every step.
        const bool hinted = hint < position_;
        if (hinted && unrepeated(id)) lookup_ = {id, hint, true, 0, hint, 1};
        else if (copiesKnown()) lookup_ = hinted ? Lookup{id, hint, true, 0, hint, 1, true} : Lookup{id, position_, true, 0, absent, 100, true};
        else lookup_ = {id, position_, true};
    }
    if (lookup_.copies) {
        // The newest later copy is current. With none, the one copy is the
        // first, which the search below finds as a lone one.
        if (!copiesSorted_) { std::sort(copies_.begin(), copies_.end()); copiesSorted_ = true; }
        const auto hash = identityHash(id);
        const auto first = std::lower_bound(copies_.begin(), copies_.end(), std::make_pair(hash, uint64_t(0)));
        const auto last = std::upper_bound(first, copies_.end(), std::make_pair(hash, UINT64_MAX));
        while (lookup_.copy < size_t(last - first)) {
            checkCancelled(cancelled);
            const auto start = (last - 1 - lookup_.copy)->second;
            const auto page = reader.page(start, true, 1);
            if (!page.records.empty() && page.records.front().start == start) {
                const auto candidate = decode(page.records.front());
                if (candidate.node && candidate.id == id) { lookup_.active = false; return candidate; }
            }
            ++lookup_.copy;
        }
        lookup_.copies = false;
    }
    for (;;) {
        while (lookup_.position > lookup_.floor) {
            checkCancelled(cancelled);
            const auto page = reader.page(lookup_.position, false, lookup_.span);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            lookup_.span = std::min<size_t>(100, lookup_.span * 2);
            for (auto it = page.records.rbegin(); it != page.records.rend() && it->start >= lookup_.floor; ++it) {
                const auto candidate = decode(*it);
                if (candidate.node && candidate.id == id) { lookup_.active = false; return candidate; }
            }
            lookup_.position = std::max(page.records.front().start, lookup_.floor);
        }
        if (lookup_.rest == absent) break;
        lookup_.position = position_; lookup_.floor = lookup_.rest; lookup_.rest = absent; lookup_.span = 100;
    }
    lookup_.active = false; return std::nullopt;
}

bool ClaudeChainIndex::unrepeated(const std::string& id) {
    return idsEnd_ >= position_ && !repeatedIds_.empty() && !bloomBits(repeatedIds_, id, false);
}

void ClaudeChainIndex::observeIdentity(JsonlReader& reader, const Entry& value, const std::function<bool()>& cancelled) {
    if (!parentNames_ || !parentNames_->available()) return;
    std::string previousParent;
    if (value.node) if (const auto previous = parentNames_->position(value.id)) if (*previous != absent && *previous < value.start) {
        // Read the one actual revision before mutating the tree. Cancellation
        // leaves coverage and current child counts at the preceding row.
        checkCancelled(cancelled);
        const auto page = reader.page(*previous, true, 1);
        if (page.records.empty() || page.records.front().start != *previous) throw std::runtime_error("claudeIndexUnproven");
        const auto old = decode(page.records.front());
        if (!old.node || old.id != value.id) throw std::runtime_error("claudeIndexUnproven");
        previousParent = old.parent;
    }
    parentNames_->record(value.node ? value.id : "", value.node ? value.parent : "", previousParent, value.start, value.end);
}

bool ClaudeChainIndex::hasParentName(const std::string& id) {
    // Exact negative evidence costs eight bytes: absent lengths cannot name
    // an old forward child. Bucket long names together; positives still need
    // the existing exact scan. This stays useful when name hashes saturate.
    if (!(parentLengths_ & (uint64_t(1) << std::min<size_t>(63, id.size()))) || !bloomBits(parentIds_, id, false)) return false;
    // Current UUID child counts survive saturation and remove obsolete
    // revision edges, without assuming children follow their parents.
    if (parentNames_ && parentNames_->end() == idsEnd_) if (const auto present = parentNames_->contains(id)) return *present;
    return true;
}

bool ClaudeChainIndex::copiesKnown() const {
    return idsEnd_ >= position_ && !seenIds_.empty() && !copiesDropped_;
}

size_t ClaudeChainIndex::spareBytes(size_t budget) {
    // An eighth of the budget, and in a small budget half of
    // what the window (half the rest), filters and checkpoints leave.
    const auto self = sizeof(ClaudeChainIndex), spare = 5 * budget / 16 > self / 2 ? 5 * budget / 16 - self / 2 : 0;
    return std::min(budget / 8, spare / 2);
}

size_t ClaudeChainIndex::copyLimit(size_t budget) {
    // Three quarters of the spare bytes: late nodes, rarer, keep the rest.
    return spareBytes(budget) * 3 / 4 / sizeof(std::pair<uint64_t, uint64_t>);
}

void ClaudeChainIndex::keepCopy(const std::string& id, uint64_t start) {
    if (copiesDropped_) return;
    const auto limit = copyLimit(budget_);
    if (copies_.size() >= limit) { copiesDropped_ = true; std::vector<std::pair<uint64_t, uint64_t>>().swap(copies_); return; }
    if (copies_.size() == copies_.capacity()) copies_.reserve(std::min(limit, std::max<size_t>(16, copies_.size() * 2)));
    copies_.emplace_back(identityHash(id), start); copiesSorted_ = false;
}

void ClaudeChainIndex::dropIds() {
    parentNames_.reset();
    std::vector<uint64_t>().swap(seenIds_); std::vector<uint64_t>().swap(repeatedIds_); std::vector<uint64_t>().swap(parentIds_); idsEnd_ = 0; parentLengths_ = 0;
    std::vector<std::pair<uint64_t, uint64_t>>().swap(copies_); copiesDropped_ = false; copiesSorted_ = true;
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::parent(JsonlReader& reader, const Entry& node,
        const std::function<bool()>& cancelled) {
    auto result = latest(reader, node.parent, cancelled, node.start);
    if (pi_ && !node.parent.empty() && (!result || result->start >= node.start)) throw std::runtime_error("piChainUnproven");
    return result;
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::effectiveParent(JsonlReader& reader, const Entry& node,
        const std::function<bool()>& cancelled, bool* revised) {
    if (pi_ || !node.boundary || !node.parent.empty()) return parent(reader, node, cancelled);
    // Same rule as chain(): the logical parent's current revision if it
    // starts before the boundary, else the nearest earlier current
    // non-sidechain node. Every stage keeps its cursor in boundaryLookup_
    // (and lookup_), so a yielded worker slice resumes instead of restarting.
    auto& state = boundaryLookup_;
    if (!state.phase || state.boundary != node.start) state = {node.start, node.start, 1, std::nullopt};
    // Only a revision appended since publication can change a published
    // boundary's choice, and unlike a parentUuid revision it adds no node to
    // the path. A rejected current revision appended since then reports it.
    auto appended = [&](const std::optional<Entry>& current) {
        return revised && current && node.start < publishedEnd_ && current->start >= publishedEnd_;
    };
    if (state.phase == 1) {
        std::optional<Entry> logical;
        if (!node.logicalParent.empty()) logical = latest(reader, node.logicalParent, cancelled, node.start);
        if (logical && logical->start < node.start) { state = {}; return logical; }
        state.phase = appended(logical) ? 4 : 2;
    }
    if (state.phase == 4) {
        // It can have changed the choice only if a revision before the
        // boundary exists, which the published choice could have accepted.
        if (!lookup_.active || lookup_.id != node.logicalParent) lookup_ = {node.logicalParent, node.start, true};
        if (latest(reader, node.logicalParent, cancelled)) *revised = true;
        state.phase = 2;
    }
    for (;;) {
        checkCancelled(cancelled);
        if (state.phase == 3) {
            const auto current = latest(reader, state.candidate->id, cancelled, state.candidate->end);
            if (current && current->start == state.candidate->start) { auto result = std::move(state.candidate); state = {}; return result; }
            if (appended(current)) *revised = true;
            state.position = state.candidate->start; state.candidate.reset(); state.phase = 2;
        }
        if (!state.position) { state = {}; return std::nullopt; }
        const auto page = reader.page(state.position, false, 100);
        if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
        for (auto it = page.records.rbegin(); it != page.records.rend(); ++it) {
            auto candidate = decode(*it);
            state.position = it->start;
            if (candidate.node && !candidate.sidechain) { state.candidate = std::move(candidate); state.phase = 3; break; }
        }
    }
}

void ClaudeChainIndex::invalidateBatches(const std::string& id) {
    // Root ancestry, absent parent names, floor/closing records and member
    // identities all protect a proof. Exact dependencies avoid a second
    // Bloom false positive rebuilding an ordinary batch. On overflow the
    // complete 512-byte filter still supplies safe negative evidence.
    auto affected = [&](auto& proof) {
        if (!proof.dependencies) return true;
        auto& dependencies = *proof.dependencies;
        return dependencies.complete ? std::binary_search(dependencies.ids.begin(), dependencies.ids.end(), id) :
            dependencies.bloom.empty() || bloomBits(dependencies.bloom, id, false);
    };
    for (auto* proof : {&batchProof_, &previousBatchProof_, &overflowProof_})
        if (proof->root != absent && affected(*proof)) *proof = {};
    for (size_t i = 0; i < rawBatchCount_;) {
        if ((*rawBatches_)[i].dependencies.empty() || bloomBits((*rawBatches_)[i].dependencies, id, false)) {
            (*rawBatches_)[i] = std::move((*rawBatches_)[--rawBatchCount_]); (*rawBatches_)[rawBatchCount_] = {};
        } else ++i;
    }
}

void ClaudeChainIndex::rememberRawBatch(uint64_t begin, uint64_t end, const std::vector<uint64_t>& dependencies) {
    if (!rawBatches_) rawBatches_ = std::make_unique<std::array<RawBatchRange, rawBatchLimit>>();
    for (size_t i = 0; i < rawBatchCount_; ++i) if ((*rawBatches_)[i].begin == begin) {
        (*rawBatches_)[i].end = end; (*rawBatches_)[i].dependencies = dependencies; return;
    }
    if (rawBatchCount_ == rawBatchLimit) {
        // Keep bounded exact intervals, then use the source's proven raw
        // ancestry for this exceptional snapshot rather than evict/re-prove.
        rawBatchSource_ = true; appendPathStable_ = false; throw std::runtime_error("claudeBatchFallback");
    }
    (*rawBatches_)[rawBatchCount_++] = {begin, end, dependencies};
}

size_t ClaudeChainIndex::batchMemberLimit() const {
    // Tiny budgets already pay the fixed index cost; retain a 32-member
    // floor for normal batches (4096 members at the default 128 MiB). Account every allocated byte in bytes().
    return std::min<size_t>(4096, std::max<size_t>(32, budget_ / 8 / (sizeof(BatchMember) + sizeof(BatchIdentity) + 288)));
}

ClaudeChainIndex::BatchPosition ClaudeChainIndex::batchPosition(JsonlReader& reader, const Entry& node,
        const std::function<bool()>& cancelled, bool tail) {
    if (rawBatchSource_) return {};
    if (pi_ || (!batchContext(node) && (!node.main || (node.messageID.empty() && node.toolResults.empty())))) return {};
    auto read = [&](uint64_t start, uint64_t end) { ++batchWork_.records; return readEntry(reader, start, end); };
    auto cached = [&](const BatchProof& proof) -> BatchPosition {
        // Without tools, only raw ancestry proves which context belongs.
        if (!proof.tools) return {};
        const auto& members = proof.members;
        const auto found = std::lower_bound(members.begin(), members.end(), node.start,
            [](const BatchMember& value, uint64_t start) { return value.start < start; });
        if (found == members.end() || found->start != node.start || (!proof.tools && found->context)) return {};
        auto last = members.end(); do { --last; } while (!proof.tools && last->context);
        std::optional<Entry> before;
        auto previous = found;
        while (previous != members.begin()) {
            --previous;
            if (proof.tools || !previous->context) { before = read(previous->start, previous->end); break; }
        }
        return {read(last->start, last->end), before};
    };
    // An oversized batch uses raw ancestry until its closing record. Scan
    // only newly appended rows; repeated lookups inside it do no proof work.
    if (overflowProof_.root != absent && overflowProof_.end < position_) {
        while (!overflowProof_.closed && overflowProof_.end < position_) {
            ++batchWork_.records;
            const auto page = reader.page(overflowProof_.end, true, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            const auto value = decode(page.records.front());
            const bool closes = value.boundary || (value.main && ((value.messageID.empty() && value.toolResults.empty()) ||
                (!value.messageID.empty() && value.messageID != overflowProof_.messageID)));
            if (closes) {
                if (!overflowProof_.dependencies) overflowProof_.dependencies = std::make_unique<BatchDependencies>();
                if (overflowProof_.dependencies->bloom.empty()) overflowProof_.dependencies->bloom.assign(64, 0);
                bloomBits(overflowProof_.dependencies->bloom, value.id, true);
                overflowProof_.dependencies->complete = false; std::vector<std::string>().swap(overflowProof_.dependencies->ids);
                const auto current = latest(reader, value.id, cancelled, value.end);
                if (!current || current->start != value.start) { overflowProof_.end = value.end; continue; }
            }
            if (value.boundary || (value.main && ((value.messageID.empty() && value.toolResults.empty()) ||
                (!value.messageID.empty() && value.messageID != overflowProof_.messageID)))) {
                overflowProof_.stop = value.start; overflowProof_.closed = true;
            }
            overflowProof_.end = value.end;
        }
        if (!overflowProof_.closed) overflowProof_.stop = position_;
        overflowProof_.end = position_;
        rememberRawBatch(overflowProof_.root, overflowProof_.stop, overflowProof_.dependencies->bloom);
    }
    for (size_t i = 0; i < rawBatchCount_; ++i) if (node.start >= (*rawBatches_)[i].begin && node.start < (*rawBatches_)[i].end) return {};
    for (const auto* proof : {&batchProof_, &previousBatchProof_}) if (proof->end == position_) {
        const auto found = std::lower_bound(proof->members.begin(), proof->members.end(), node.start,
            [](const BatchMember& value, uint64_t start) { return value.start < start; });
        if (found != proof->members.end() && found->start == node.start) return cached(*proof);
    }
    auto& state = tail ? batchTailLookup_ : batchLookup_;
    auto depend = [&](const std::string& id) {
        if (id.empty()) return;
        if (!state.dependencies) state.dependencies = std::make_unique<BatchDependencies>();
        auto& dependencies = *state.dependencies;
        if (dependencies.bloom.empty()) dependencies.bloom.assign(64, 0);
        bloomBits(dependencies.bloom, id, true);
        if (!dependencies.complete) return;
        const auto at = std::lower_bound(dependencies.ids.begin(), dependencies.ids.end(), id);
        if (at != dependencies.ids.end() && *at == id) return;
        // Bound exact names to the members plus a 64-node ancestry/floor
        // allowance. Longer chains retain the complete fixed-size filter.
        const auto limit = batchMemberLimit() + 64;
        if (id.size() > 256 || dependencies.ids.size() >= limit) {
            std::vector<std::string>().swap(dependencies.ids); dependencies.complete = false; return;
        }
        if (dependencies.ids.size() == dependencies.ids.capacity())
            dependencies.ids.reserve(std::min(limit, std::max<size_t>(8, dependencies.ids.size() * 2)));
        // reserve may invalidate the insertion iterator.
        const auto next = std::lower_bound(dependencies.ids.begin(), dependencies.ids.end(), id);
        dependencies.ids.insert(next, id);
    };
    if (state.target != node.start) {
        state = {}; state.target = node.start; state.current = node; state.phase = 1;
        for (auto* proof : {&batchProof_, &previousBatchProof_}) if (proof->root != absent && !proof->members.empty() && !proof->closed && proof->end < position_ && node.start >= proof->root) {
            state.rootFloor = proof->floor; state.tools = proof->tools; state.scan = proof->end;
            state.members = std::move(proof->members); state.identities = std::move(proof->identities); state.dependencies = std::move(proof->dependencies);
            proof->root = absent; state.phase = 8; break;
        }
    }
    auto keep = [&](const Entry& value) {
        if (state.overflow) return;
        const auto limit = batchMemberLimit();
        if (state.members.size() >= limit) {
            state.overflow = true; std::vector<BatchMember>().swap(state.members); std::vector<BatchIdentity>().swap(state.identities); return;
        }
        if (state.members.size() == state.members.capacity()) state.members.reserve(std::min(limit, std::max<size_t>(8, state.members.size() * 2)));
        const auto index = state.members.size();
        if (state.identities.size() == state.identities.capacity()) state.identities.reserve(std::min(limit, std::max<size_t>(8, state.identities.size() * 2)));
        const auto at = std::lower_bound(state.identities.begin(), state.identities.end(), value.id,
            [](const BatchIdentity& identity, const std::string& id) { return identity.id < id; });
        state.identities.insert(at, {value.id, index});
        state.members.push_back({value.start, value.end, batchContext(value)});
    };
    while (state.phase != 4) {
        checkCancelled(cancelled);
        if (state.phase == 8) {
            // Own the transferred buffers before any cancellable read.
            state.root = read(state.members.front().start, state.members.front().end);
            state.last = read(state.members.back().start, state.members.back().end);
            for (auto it = state.members.rbegin(); it != state.members.rend(); ++it) if (!it->context) { state.authored = read(it->start, it->end); break; }
            state.phase = 2;
        } else if (state.phase == 1 || state.phase == 5) {
            const auto value = *state.current;
            depend(value.id); depend(value.parent);
            ++batchWork_.parents;
            auto p = parent(reader, value, cancelled);
            if (p) state.dependencies->parent = BatchParentPosition{p->start, p->end};
            else state.dependencies->parent.reset();
            if (p && p->start >= state.floor) {
                if (batchAssistant(value, *p, p->messageID) || batchResult(value, *p) || batchContext(value, *p)) { state.current = std::move(p); continue; }
                if (!value.messageID.empty() && (!p->toolResults.empty() || batchContext(*p)) && p->start < value.start) {
                    // A streaming fragment can parent to an early result.
                    // Keep that edge while its exact tool parent/API proof
                    // yields; accepting any result would merge API retries.
                    state.linkParent = std::move(p); state.returnPhase = state.phase; state.phase = 6; continue;
                }
            }
            state.returnPhase = state.phase; state.phase = 7;
        } else if (state.phase == 6) {
            depend(state.linkParent->id); depend(state.linkParent->parent);
            ++batchWork_.parents;
            const auto p = parent(reader, *state.linkParent, cancelled);
            const bool result = p && batchResult(*state.linkParent, *p);
            const bool context = p && batchContext(*state.linkParent, *p);
            if (p && p->start >= state.floor && (result || context)) {
                if (!p->messageID.empty() && state.current->messageID == p->messageID) {
                    state.current = p; state.phase = state.returnPhase;
                } else if (context && (batchContext(*p) || !p->toolResults.empty())) {
                    state.linkParent = p; continue;
                } else state.phase = 7;
            } else state.phase = 7;
            state.linkParent.reset();
        } else if (state.phase == 7) {
            const auto& value = *state.current;
            const bool member = !value.messageID.empty();
            if (state.returnPhase == 1 || state.returnPhase == 5) {
                if (!member) { state.phase = 4; break; }
                state.root = value; state.rootFloor = state.floor; state.last = value; state.authored = value; state.tools = !value.toolUses.empty();
                state.members.clear(); state.identities.clear(); state.overflow = false; state.closed = false; keep(value);
                state.scan = value.end; state.phase = 2;
            }
        } else if (state.phase == 3) {
            // After one root walk, each candidate resolves its exact UUID
            // parent in the proven set: O(N) parent/record resolutions and
            // O(N log M) identity comparisons, M <= batchMemberLimit().
            // Stable appends transfer this set and scan only their new rows.
            const auto& value = *state.candidate;
            depend(value.parent);
            const auto found = std::lower_bound(state.identities.begin(), state.identities.end(), value.parent,
                [](const BatchIdentity& identity, const std::string& id) { return identity.id < id; });
            bool member = false;
            if (found != state.identities.end() && found->id == value.parent) {
                const auto& location = state.members[found->index];
                ++batchWork_.parents;
                const auto p = read(location.start, location.end);
                member = p.id == value.parent && (batchAssistant(value, p, state.root->messageID) || batchResult(value, p) || batchContext(value, p));
            }
            if (!member) {
                if (batchContext(value)) { state.scan = value.end; state.phase = 2; continue; }
                state.floor = value.start; state.stop = value.start; state.closed = true; state.phase = 4; continue;
            }
            if (value.start == node.start) { state.before = state.last; state.beforeAuthored = state.authored; }
            if (!state.tools && !value.toolUses.empty() && state.root->start < publishedEnd_) appendPathStable_ = false;
            state.last = value; if (value.message) state.authored = value;
            state.tools = state.tools || !value.toolUses.empty(); keep(value);
            state.scan = value.end; state.phase = 2;
        } else if (state.phase == 2) {
            if (state.scan >= position_) { state.stop = position_; state.phase = 4; break; }
            ++batchWork_.records;
            const auto page = reader.page(state.scan, true, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            auto candidate = decode(page.records.front());
            // An excluded context cannot close this batch. Prove exclusion
            // before latest(): its exact parent is not a member, and a future
            // parent/revision is physically later than this child, so cannot
            // admit this old row. Its revision is considered at its new row.
            // Tracking these unrelated names would saturate dependencies and
            // resolving their revisions would cause one EOF search per row.
            if (batchContext(candidate)) {
                const auto found = std::lower_bound(state.identities.begin(), state.identities.end(), candidate.parent,
                    [](const BatchIdentity& identity, const std::string& id) { return identity.id < id; });
                if (state.overflow || found == state.identities.end() || found->id != candidate.parent) {
                    state.scan = candidate.end; continue;
                }
            }
            if (candidate.main || batchContext(candidate) || candidate.boundary) { depend(candidate.id); depend(candidate.parent); }
            const bool closes = candidate.boundary || (candidate.main && ((candidate.messageID.empty() && candidate.toolResults.empty()) ||
                (!candidate.messageID.empty() && candidate.messageID != state.root->messageID)));
            if (closes || (!state.overflow && (candidate.main || batchContext(candidate)))) {
                depend(candidate.id);
                const auto newest = latest(reader, candidate.id, cancelled, candidate.end);
                if (!newest || newest->start != candidate.start) { state.scan = candidate.end; continue; }
            }
            if (candidate.boundary) { state.floor = candidate.end; state.stop = candidate.start; state.closed = true; state.phase = 4; break; }
            if (!candidate.main && !batchContext(candidate)) { state.scan = candidate.end; continue; }
            // Batches finish before the next authored prompt/API message.
            // Metadata and sidechains never become members or end a batch.
            if (candidate.main && ((candidate.messageID.empty() && candidate.toolResults.empty()) ||
                (!candidate.messageID.empty() && candidate.messageID != state.root->messageID))) { state.floor = candidate.start; state.stop = candidate.start; state.closed = true; state.phase = 4; break; }
            if (state.overflow) { state.scan = candidate.end; continue; }
            state.candidate = candidate; state.current = std::move(candidate); state.phase = 3;
        }
    }
    if (state.root && state.overflow) {
        rememberRawBatch(state.root->start, state.stop, state.dependencies->bloom);
        if (!state.closed || overflowProof_.root == state.root->start) {
            overflowProof_ = {}; overflowProof_.root = state.root->start; overflowProof_.end = position_;
            overflowProof_.stop = state.stop; overflowProof_.closed = state.closed; overflowProof_.messageID = state.root->messageID;
            overflowProof_.dependencies = std::make_unique<BatchDependencies>(*state.dependencies);
            overflowProof_.dependencies->complete = false; std::vector<std::string>().swap(overflowProof_.dependencies->ids);
        }
        if (node.start < state.stop) { state = {}; return {}; }
    }
    if (state.last && state.last->start < node.start) {
        if (state.root && !state.overflow && !state.members.empty()) {
            previousBatchProof_.end = position_; previousBatchProof_.root = state.root->start; previousBatchProof_.floor = state.rootFloor;
            previousBatchProof_.stop = state.stop; previousBatchProof_.closed = state.closed; previousBatchProof_.tools = state.tools;
            previousBatchProof_.messageID = state.root->messageID;
            previousBatchProof_.members = std::move(state.members); previousBatchProof_.identities = std::move(state.identities);
            previousBatchProof_.dependencies = std::make_unique<BatchDependencies>(*state.dependencies);
        }
        // A closing row split the same-ID ancestry. Re-prove the first
        // fragment AFTER it, not just the queried member: that new batch
        // may already contain sibling results of its own.
        state.current = node; state.root.reset(); state.last.reset(); state.before.reset(); state.authored.reset(); state.beforeAuthored.reset(); state.members.clear(); state.identities.clear(); state.overflow = false; state.closed = false; state.phase = 5;
        return batchPosition(reader, node, cancelled, tail);
    }
    if (state.root && !state.overflow && !state.members.empty()) {
        if (batchProof_.root != absent && batchProof_.root != state.root->start) previousBatchProof_ = std::move(batchProof_);
        batchProof_.end = position_; batchProof_.floor = state.rootFloor; batchProof_.tools = state.tools;
        batchProof_.root = state.root->start; batchProof_.stop = state.stop; batchProof_.closed = state.closed; batchProof_.messageID = state.root->messageID;
        batchProof_.members = std::move(state.members); batchProof_.identities = std::move(state.identities);
        batchProof_.dependencies = std::move(state.dependencies);
        state = {};
        return cached(batchProof_);
    }
    if (!state.tools) return {};
    return {state.last, state.before};
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::batchTail(JsonlReader& reader, const std::optional<Entry>& node,
        const std::function<bool()>& cancelled, bool force) {
    if (!node) return node;
    if (!force && !node->messageID.empty()) {
        // A later record parented on a fragment forks before its results.
        auto result = node; result->batchExpanded = true; return result;
    }
    if (!force && node->toolResults.empty() && !batchContext(*node)) return node;
    const auto batch = batchPosition(reader, *node, cancelled, true);
    auto result = batch.last ? batch.last : node;
    if (batch.last) result->batchExpanded = true;
    return result;
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::displayParent(JsonlReader& reader, const Entry& node,
        const std::function<bool()>& cancelled) {
    if (!pi_ && node.start == cutStart_) return std::nullopt;
    return batchParent(reader, node, cancelled);
}

std::optional<ClaudeChainIndex::Entry> ClaudeChainIndex::batchParent(JsonlReader& reader, const Entry& node,
        const std::function<bool()>& cancelled, bool* revised) {
    auto& state = batchParentLookup_;
    if (state.target != node.start || state.expanded != node.batchExpanded)
        state = {node.start, 1, node.batchExpanded, std::nullopt};
    if (state.phase == 1) {
        if (node.batchExpanded) {
            auto batch = batchPosition(reader, node, cancelled);
            if (batch.before) { batch.before->batchExpanded = true; state.parent = std::move(batch.before); state.phase = 4; }
        }
        if (state.phase == 1) state.phase = 2;
    }
    if (state.phase == 2) {
        // Resolving the raw parent again after batchTail yields would replace
        // its shared UUID lookup cursor, preventing a distant parent proof
        // from ever completing in a small read slice.
        bool proven = false;
        if (!node.boundary) for (const auto* proof : {&batchProof_, &previousBatchProof_}) if (proof->end == position_) {
            // Root discovery already proved this exact raw parent (or its
            // absence). Its UUID is a dependency, so an unrelated append must
            // not trigger a transcript-wide search for that same ancestor.
            if (node.start == proof->root && proof->dependencies) {
                const auto& known = proof->dependencies->parent;
                ++batchWork_.parents;
                if (known) {
                    ++batchWork_.records; state.parent = readEntry(reader, known->start, known->end);
                    if (state.parent->id != node.parent) { contradicted_ = true; throw std::runtime_error("claudeIndexUnproven"); }
                } else state.parent.reset();
                proven = true; break;
            }
            const auto found = std::lower_bound(proof->identities.begin(), proof->identities.end(), node.parent,
                [](const BatchIdentity& identity, const std::string& id) { return identity.id < id; });
            if (found == proof->identities.end() || found->id != node.parent) continue;
            const auto& location = proof->members[found->index];
            ++batchWork_.parents; ++batchWork_.records;
            state.parent = readEntry(reader, location.start, location.end); proven = true; break;
        }
        if (!proven) state.parent = effectiveParent(reader, node, cancelled, revised);
        state.phase = 3;
    }
    if (state.phase == 3) { state.parent = batchTail(reader, state.parent, cancelled); state.phase = 4; }
    return state.parent;
}

void ClaudeChainIndex::refresh(JsonlReader& reader, const std::function<bool()>& cancelled, size_t budget, bool pi,
        const std::string& expectedSessionID, const std::function<void(const std::string&)>& confirmPi) {
    JsonlContinuation::IndexTimer timer;
    const bool warm = JsonlContinuation::warmContext();
    if (warm && (lazy_ || entries_.capacity() > compactCapacity(budget))) return;
    RecordWork work(reader, batchWork_.reads);
    MetadataReads metadata(reader, pi);
    if (pi || budget < 65536) parentNames_.reset();
    else if (parentNames_) parentNames_->setAllowance(budget);
    if (budget < budget_) {
        if (!lazy_ && entries_.capacity() > compactCapacity(budget)) { demote(); dirty_ = true; }
        if (linearBuild_.bloom.capacity() * sizeof(uint64_t) > std::max<size_t>(64, budget / 2) ||
            checkpoints_.capacity() * sizeof(CachedEntry) > budget / 4) {
            linearBuild_ = {}; lookup_ = {}; boundaryLookup_ = {}; std::vector<CachedEntry>().swap(checkpoints_);
            linear_ = false; dirty_ = true;
        }
        // The build, its UUID filters and walk checkpoints stay, shrunk to fit.
        foldBloom(seenIds_, idWords(budget)); foldBloom(repeatedIds_, idWords(budget)); foldBloom(parentIds_, idWords(budget));
        if (copies_.capacity() > copyLimit(budget)) {
            if (copies_.size() > copyLimit(budget)) { copiesDropped_ = true; std::vector<std::pair<uint64_t, uint64_t>>().swap(copies_); }
            else copies_.shrink_to_fit();
        }
        if (lookup_.copies && copiesDropped_) lookup_ = {};
        const auto copyBytes = copies_.capacity() * sizeof(copies_[0]);
        if (copyBytes + lateMax_.capacity() * sizeof(uint64_t) > spareBytes(budget)) { std::vector<uint64_t>().swap(lateMax_); lateKnown_ = false; }
        if (copyBytes + build_.late.capacity() * sizeof(uint64_t) > spareBytes(budget)) { std::vector<uint64_t>().swap(build_.late); build_.lateDropped = true; }
        thinCheckpoints(checkpointLimit(budget));
        std::vector<CachedEntry>().swap(window_); buildingWindow_ = false;
    }
    const auto newMemberLimit = std::min<size_t>(4096, std::max<size_t>(32,
        budget / 8 / (sizeof(BatchMember) + sizeof(BatchIdentity) + 288)));
    bool dependenciesTooLarge = false;
    for (const auto* dependencies : {&batchProof_.dependencies, &previousBatchProof_.dependencies, &overflowProof_.dependencies,
            &batchLookup_.dependencies, &batchTailLookup_.dependencies})
        dependenciesTooLarge = dependenciesTooLarge || (*dependencies && (*dependencies)->ids.capacity() > newMemberLimit + 64);
    if (budget < budget_ && (dependenciesTooLarge || batchProof_.members.capacity() > newMemberLimit || previousBatchProof_.members.capacity() > newMemberLimit ||
        batchLookup_.members.capacity() > newMemberLimit || batchTailLookup_.members.capacity() > newMemberLimit)) {
        batchProof_ = {}; previousBatchProof_ = {}; overflowProof_ = {}; rawBatchCount_ = 0; rawBatchSource_ = false;
        batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {};
        build_ = {}; lookup_ = {}; dirty_ = true;
    }
    if (budget != budget_ && rawBatchCount_) {
        batchProof_ = {}; previousBatchProof_ = {}; overflowProof_ = {}; rawBatchCount_ = 0; rawBatchSource_ = false;
        batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {}; build_ = {}; lookup_ = {}; dirty_ = true;
    }
    budget_ = budget;
    auto validation = reader.validatePrefix(validation_, position_);
    uint64_t headerWitness = 0;
    unsigned headerVersion = 0;
    if (pi) {
        const auto header = reader.firstRecord();
        if (!header || header->value.sourceType != "session" || header->value.chainUnproven) throw std::runtime_error("piHeaderMissing");
        if (!expectedSessionID.empty() && header->value.providerID != expectedSessionID) throw std::runtime_error("piIdentityConflict");
        simdjson::dom::parser parser;
        const auto version = json::integer(parser.parse(header->value.json).value(), "sessionVersion");
        if (version < 1 || version > 3) throw std::runtime_error("piFormatUnsupported");
        if (confirmPi) confirmPi(header->value.providerID);
        headerVersion = static_cast<unsigned>(version); headerWitness = reader.anchor(header->end);
    }
    if (validatedRevision_ != validation.revision || identity_ != reader.identity() || position_ > reader.size() ||
        (pi && headerWitness_ != headerWitness) || (pi && piVersion_ && piVersion_ != headerVersion) ||
        (position_ && reader.anchor(position_) != witness_) || contradicted_) {
        // A change the stat did not show retires what continuations hold for
        // the old revision.
        if (validatedRevision_ == validation.revision) { validation_.invalidate(); validation = reader.validatePrefix(validation_); }
        auto savedValidation = std::move(validation_);
        *this = ClaudeChainIndex(); validation_ = std::move(savedValidation);
        validatedRevision_ = validation.revision; identity_ = reader.identity();
        generation_ = std::string(pi ? "pi-chain:" : "claude-chain:") + randomID();
    }
    pi_ = pi; piVersion_ = headerVersion; budget_ = budget;
    headerWitness_ = headerWitness;
    const auto boundary = reader.completeEnd();
    if (!lazy_ && entries_.capacity() > compactCapacity(budget)) {
        demote(); dirty_ = true;
    }
    if (position_ == boundary && !dirty_) return;
    dirty_ = true;
    if (position_ < boundary) {
        batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {};
        // A failed/interrupted build may have indexed an unpublished revision.
        // Its UUID fill does not prove the old published ancestry unchanged.
        appendStable_ = position_ == publishedEnd_ && idsEnd_ >= publishedEnd_ && publishedEnd_ != 0; appendPathStable_ = appendStable_; rawForkRetried_ = false;
        // An unpublished proof has no revision-checked published interval.
        if (!appendStable_) {
            batchProof_ = {}; previousBatchProof_ = {}; overflowProof_ = {};
            rawBatchCount_ = 0; rawBatchSource_ = false;
        }
        // A running build restarts to include the append. A complete compact
        // build keeps its prefix: rebuildCompact resumes after builtCount_.
        compactPhase_ = 0; compactCursor_ = 0;
        build_ = {}; lookup_ = {}; boundaryLookup_ = {}; linearBuild_ = {};
    }
    while (position_ < boundary) {
        checkCancelled(cancelled);
        const auto page = reader.page(position_, true, warm ? 8 : 100);
        if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
        const auto count = entries_.size();
        if (warm && count + page.records.size() > compactCapacity(budget)) return;
        const auto committedPosition = position_, committedPhysical = physicalCount_, committedMetadata = metadataCount_;
        const auto committedParentFields = parentFields_;
        try {
            uint64_t previous = absent;
            if (pi && piVersion_ == 1 && position_) {
                const auto before = reader.page(position_, false, 1);
                if (!before.records.empty() && before.records.front().value.sourceType != "session") previous = before.records.front().start;
            }
            for (const auto& record : page.records) {
                const auto entry = decode(record, previous);
                if (pi && record.value.sourceType == "session" && physicalCount_) throw std::runtime_error("piHeaderChanged");
                if (!lazy_ && entries_.size() >= compactCapacity(budget)) {
                    demote();
                }
                if (!lazy_) {
                    if (entries_.size() == entries_.capacity()) entries_.reserve(std::min(compactCapacity(budget), std::max<size_t>(256, entries_.capacity() + entries_.capacity() / 2)));
                    const auto hash = identityHash(entry.id);
                    const auto& name = entry.boundary ? entry.logicalParent : entry.parent;
                    uint64_t link = name.empty() ? absent : unresolvedLink;
                    if (entry.node && !name.empty()) {
                        const auto wanted = identityHash(name);
                        for (const auto& value : recent_)
                            if (value.index != absent && value.hash == wanted && value.id == name && (link == unresolvedLink || value.index > link)) link = value.index;
                    }
                    entries_.push_back({entry.start, entry.end, absent, hash, recordFlags(entry), link});
                    if (entry.node && entry.id.size() <= recentIdLimit) { recent_[recentNext_] = {entries_.size() - 1, hash, entry.id}; recentNext_ = (recentNext_ + 1) % recent_.size(); }
                }
                if (!entry.node && !entry.message) ++metadataCount_;
                parentFields_ = parentFields_ || record.value.parentField;
                ++physicalCount_; position_ = record.end;
                if (record.value.sourceType != "session") previous = record.start;
            }
            witness_ = reader.anchor(position_);
        } catch (...) {
            if (!lazy_) entries_.resize(count);
            for (auto& value : recent_) if (value.index != absent && value.index >= count) value = {};
            position_ = committedPosition; physicalCount_ = committedPhysical; metadataCount_ = committedMetadata;
            parentFields_ = committedParentFields; throw;
        }
    }
    if (warm) return; // A demand read validates the prefix and publishes the canonical chain.
    if (lazy_) {
        if (!build_.phase && (!appendStable_ || linear_ || !selectedCount_) && proveLinear(reader, cancelled)) { dirty_ = false; publishedEnd_ = position_; publishedMetadataCount_ = metadataCount_; return; }
        for (;;) {
            try { rebuildLazy(reader, cancelled); break; }
            catch (const std::runtime_error& error) {
                if (std::string(error.what()) != "claudeBatchFallback" && std::string(error.what()) != "claudeBatchSelectionRetry") throw;
                build_ = {}; lookup_ = {}; batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {};
                batchProof_ = {}; previousBatchProof_ = {}; overflowProof_ = {};
            }
        }
    } else rebuildCompact(reader, cancelled);
    dirty_ = false; publishedEnd_ = position_; publishedMetadataCount_ = metadataCount_;
}

void ClaudeChainIndex::rebuildCompact(JsonlReader& reader, const std::function<bool()>& cancelled) {
    auto& identities = identities_;
    // Phases 1-2 cover entries from compactFrom_. After a complete build an
    // append changes no earlier flag or link, unless it revises an existing
    // UUID or supplies a dangling parent (checked in phase 1): only the
    // appended entries need them. Phase 3 always selects over all entries.
    auto begin = [&](uint64_t from) {
        if (!from) { identities.clear(); dangling_.clear(); builtCount_ = 0; }
        else {
            identities.erase(std::remove_if(identities.begin(), identities.end(), [&](const Identity& value) { return value.index >= from; }), identities.end());
            dangling_.resize(builtDangling_);
        }
        const auto previous = identities.size();
        identities.reserve(entries_.size());
        for (auto i = from; i < entries_.size(); ++i) {
            entries_[i].flags &= persistentFlags;
            entries_[i].parent = absent;
            entries_[i].batch = entries_[i].batchPrevious = entries_[i].batchTail = absent;
            if (entries_[i].flags & nodeFlag) identities.push_back({entries_[i].hash, i});
        }
        auto order = [](const auto& a, const auto& b) { return a.hash < b.hash || (a.hash == b.hash && a.index < b.index); };
        std::sort(identities.begin() + static_cast<std::ptrdiff_t>(previous), identities.end(), order);
        std::inplace_merge(identities.begin(), identities.begin() + static_cast<std::ptrdiff_t>(previous), identities.end(), order);
        // A yielded phase 2 may have extended roots in the committed prefix.
        // Another append restarts its suffix, so restore their published tails
        // before rebuilding it. This touches metadata only, never source I/O.
        compactBatch_ = absent;
        for (uint64_t i = 0; i < from; ++i) entries_[i].flags &= ~toolBatchFlag;
        for (uint64_t i = 0; i < from; ++i) {
            // Keep this eligibility identical to phase 2: obsolete revisions
            // cannot restore a tail, tool flag or open-batch frontier.
            if (!(entries_[i].flags & latestFlag)) continue;
            if (entries_[i].batch != absent) {
                auto& root = entries_[entries_[i].batch]; root.batchTail = i;
                if (entries_[i].flags & toolFlag) root.flags |= toolBatchFlag;
            }
            if (entries_[i].flags & (mainFlag | boundaryFlag)) compactBatch_ = (entries_[i].flags & boundaryFlag) ? absent : entries_[i].batch;
        }
        compactFrom_ = from; compactPhase_ = 1; compactCursor_ = from;
    };
    if (!compactPhase_) begin(builtCount_ <= entries_.size() ? builtCount_ : 0);
    auto range = [&](uint64_t hash) {
        const auto first = std::lower_bound(identities.begin(), identities.end(), hash, [](const auto& a, uint64_t b) { return a.hash < b; });
        const auto last = std::upper_bound(first, identities.end(), hash, [](uint64_t a, const auto& b) { return a < b.hash; });
        return std::make_pair(first, last);
    };
    auto exact = [&](uint64_t index, const std::string& id) {
        // Hashes only locate candidates. Exact identities always decide.
        for (const auto& value : recent_) if (value.index == index) return value.id == id;
        return readEntry(reader, entries_[index].start, entries_[index].end).id == id;
    };
    auto lookup = [&](const std::string& id) -> uint64_t {
        if (id.empty()) return absent;
        const auto found = range(identityHash(id));
        for (auto it = found.second; it != found.first;) {
            --it;
            if (exact(it->index, id)) return it->index;
        }
        return absent;
    };
    if (compactPhase_ == 1) {
    while (compactCursor_ < entries_.size()) {
        const auto i = compactCursor_;
        if (!(entries_[i].flags & nodeFlag)) { ++compactCursor_; continue; }
        if ((i % 64) == 0) checkCancelled(cancelled);
        const auto found = range(entries_[i].hash);
        if (compactFrom_) {
            // Hash matches only widen this check; any doubt rebuilds fully.
            bool revises = std::binary_search(dangling_.begin(), dangling_.end(), entries_[i].hash);
            if (!revises && std::distance(found.first, found.second) > 1) {
                const auto id = readEntry(reader, entries_[i].start, entries_[i].end).id;
                for (auto it = found.first; !revises && it != found.second; ++it) revises = it->index != i && exact(it->index, id);
            }
            if (revises) { begin(0); continue; }
            entries_[i].flags |= latestFlag; ++compactCursor_; continue;
        }
        uint64_t newest = i;
        if (std::distance(found.first, found.second) > 1) {
            const auto value = readEntry(reader, entries_[i].start, entries_[i].end);
            newest = lookup(value.id);
            if (pi_ && newest != i) throw std::runtime_error("piDuplicateEntryID");
        }
        if (newest == i) entries_[i].flags |= latestFlag;
        ++compactCursor_;
    }
    compactPhase_ = 2; compactCursor_ = compactFrom_; compactMainNode_ = compactFrom_ ? builtMainNode_ : absent;
    }
    if (compactPhase_ == 2) {
        // A scan-time link is exact when no other node shares its hash: it
        // is then the only, hence newest, revision of that UUID. Any other
        // current node rereads its record for the exact lookup.
        auto unique = [&](uint64_t index) {
            const auto found = range(entries_[index].hash);
            return std::distance(found.first, found.second) == 1;
        };
        while (compactCursor_ < entries_.size()) {
            const auto i = compactCursor_;
            if ((i % 64) == 0) checkCancelled(cancelled);
            auto& current = entries_[i];
            if (!(current.flags & latestFlag)) { ++compactCursor_; continue; }
            const bool boundary = current.flags & boundaryFlag;
            if (current.link == absent || (current.link != unresolvedLink && current.link < i && unique(current.link))) {
                if (boundary) {
                    if (current.link != absent) { current.parent = current.link; current.flags |= logicalFlag; }
                    else current.parent = compactMainNode_;
                } else {
                    current.parent = current.link;
                    if (current.link != absent) entries_[current.link].flags |= parentedFlag;
                }
            } else {
                const auto value = readEntry(reader, current.start, current.end);
                if (boundary) {
                    // Effective display parent (chain()'s rule). It starts
                    // before i, and is not a parentUuid edge: it never makes
                    // the prior tail nonterminal or changes leaf selection.
                    // An append cannot change it: a later logical parent
                    // is never chosen, and a revision rebuilds.
                    const auto logical = lookup(value.logicalParent);
                    if (logical != absent && logical < i) { current.parent = logical; current.flags |= logicalFlag; }
                    else current.parent = compactMainNode_;
                } else {
                    const auto parentIndex = lookup(value.parent);
                    if (pi_ && !value.parent.empty() && (parentIndex == absent || parentIndex >= i)) throw std::runtime_error("piChainUnproven");
                    current.parent = parentIndex;
                    if (parentIndex != absent) entries_[parentIndex].flags |= parentedFlag;
                    else if (!value.parent.empty()) dangling_.push_back(identityHash(value.parent));
                }
            }
            if (!pi_ && (current.flags & (batchFlag | contextFlag))) {
                const auto value = readEntry(reader, current.start, current.end);
                uint64_t root = absent;
                if (current.parent != absent && current.parent < i && entries_[current.parent].batch != absent && entries_[current.parent].batch == compactBatch_) {
                    const auto& parentEntry = entries_[current.parent];
                    const auto parentValue = readEntry(reader, parentEntry.start, parentEntry.end);
                    const auto group = parentEntry.batch;
                    if (batchAssistant(value, parentValue, parentValue.messageID.empty() ?
                        readEntry(reader, entries_[group].start, entries_[group].end).messageID : parentValue.messageID) || batchResult(value, parentValue) || batchContext(value, parentValue)) root = group;
                }
                if (root == absent && !value.messageID.empty()) root = i;
                // Mutate only after all dependent reads succeeded: a yielded
                // phase resumes without linking a member to itself.
                if (root != absent) {
                    current.batch = root;
                    current.batchPrevious = root == i ? absent : entries_[root].batchTail;
                    entries_[root].batchTail = i;
                    if (current.flags & toolFlag) entries_[root].flags |= toolBatchFlag;
                }
            }
            if (current.flags & (mainFlag | boundaryFlag)) compactBatch_ = boundary ? absent : current.batch;
            if ((current.flags & (nodeFlag | sidechainFlag)) == nodeFlag) compactMainNode_ = i;
            ++compactCursor_;
        }
        compactPhase_ = 3;
    }
    for (auto& value : entries_) value.flags &= ~(resolvedFlag | visitingFlag);
    uint64_t terminal = absent;
    if (pi_) terminal = entries_.size() > 1 ? entries_.size() - 1 : absent;
    else {
        std::vector<uint64_t> nearest(entries_.size(), absent), trail;
        trail.reserve(entries_.size());
        uint64_t mainLeaf = absent, anyLeaf = absent, mainTerminal = absent, anyTerminal = absent;
        bool authored = false;
        for (size_t i = 0; i < entries_.size(); ++i) {
            const auto flags = entries_[i].flags;
            if ((flags & latestFlag) && (flags & messageFlag)) authored = true;
            if (!(flags & latestFlag) || (flags & parentedFlag)) continue;
            trail.clear(); uint64_t current = i, leaf = absent;
            while (current != absent) {
                if ((trail.size() % 64) == 0) checkCancelled(cancelled);
                auto& value = entries_[current];
                if (value.flags & resolvedFlag) { leaf = nearest[current]; break; }
                if (value.flags & visitingFlag) break;
                value.flags |= visitingFlag; trail.push_back(current);
                if (value.flags & messageFlag) { leaf = current; break; }
                // SDK-equivalent selection follows parentUuid only.
                current = (value.flags & boundaryFlag) ? absent : value.parent;
            }
            for (const auto index : trail) { entries_[index].flags = (entries_[index].flags & ~visitingFlag) | resolvedFlag; nearest[index] = leaf; }
            if (leaf == absent) continue;
            if (anyLeaf == absent || leaf > anyLeaf || (leaf == anyLeaf && i > anyTerminal)) { anyLeaf = leaf; anyTerminal = i; }
            if ((entries_[leaf].flags & mainFlag) && (mainLeaf == absent || leaf > mainLeaf || (leaf == mainLeaf && i > mainTerminal))) { mainLeaf = leaf; mainTerminal = i; }
        }
        terminal = mainLeaf != absent ? mainTerminal : anyTerminal;
        if (terminal == absent && authored) throw std::runtime_error("claudeIndexUnproven");
    }
    auto batchEnd = [&](uint64_t root) {
        auto at = entries_[root].batchTail;
        while (!(entries_[root].flags & toolBatchFlag) && at != absent && (entries_[at].flags & contextFlag)) at = entries_[at].batchPrevious;
        return at;
    };
    if (!pi_ && terminal != absent && entries_[terminal].batch != absent &&
        (entries_[entries_[terminal].batch].flags & toolBatchFlag)) terminal = batchEnd(entries_[terminal].batch);
    std::vector<uint64_t> path;
    path.reserve(entries_.size());
    // chain()'s stop rule; indices are in physical order.
    uint64_t minimum = absent, cut = absent;
    bool crossed = false;
    bool inBatch = false;
    for (auto current = terminal; current != absent;) {
        // Text-only groups keep actual parent ancestry, including its context.
        if (!pi_ && !inBatch && entries_[current].batch != absent &&
            (entries_[entries_[current].batch].flags & toolBatchFlag)) {
            if (entries_[current].flags & assistantFlag) inBatch = true;
            else if (!(entries_[current].flags & contextFlag) || (entries_[entries_[current].batch].flags & toolBatchFlag)) {
                current = batchEnd(entries_[current].batch); inBatch = true;
            }
        }
        if ((path.size() % 64) == 0) checkCancelled(cancelled);
        if (entries_[current].flags & visitingFlag) throw std::runtime_error("claudeIndexUnproven");
        entries_[current].flags |= visitingFlag; path.push_back(current);
        minimum = std::min<uint64_t>(minimum, current);
        crossed = crossed || (entries_[current].flags & boundaryFlag);
        auto next = entries_[current].parent;
        if (inBatch) {
            auto before = entries_[current].batchPrevious;
            while (!(entries_[entries_[current].batch].flags & toolBatchFlag) && before != absent && (entries_[before].flags & contextFlag)) before = entries_[before].batchPrevious;
            if (before != absent) next = before;
            else inBatch = false;
        }
        if (crossed && next != absent && next >= minimum) { cut = current; break; }
        current = next;
    }
    const auto cutStart = cut == absent ? absent : entries_[cut].start;
    const auto pathEnd = path.empty() ? absent : entries_[path.back()].start;
    std::reverse(path.begin(), path.end());
    std::vector<uint64_t> selected; selected.reserve(entries_.size());
    if (pi_) { if (!entries_.empty()) selected.push_back(0); selected.insert(selected.end(), path.begin(), path.end()); }
    else {
        size_t metadata = 0;
        auto addMetadata = [&](size_t end) {
            while (metadata < end) { if (!(entries_[metadata].flags & (nodeFlag | messageFlag))) selected.push_back(metadata); ++metadata; }
        };
        for (const auto index : path) { addMetadata(index); if (!(entries_[index].flags & messageFlag) || (entries_[index].flags & mainFlag)) selected.push_back(index); }
        addMetadata(entries_.size());
    }
    bool prefix = selected.size() >= selected_.size();
    for (size_t i = 0; prefix && i < selected_.size(); ++i) prefix = selected[i] == selected_[i];
    // Finish every cancellable read before publishing a snapshot. Demotion
    // must never pair a staged selection/digest with the previous tail.
    auto tail = terminal == absent ? std::optional<Entry>() : readEntry(reader, entries_[terminal].start, entries_[terminal].end);
    auto generation = prefix ? std::string() : std::string(pi_ ? "pi-chain:" : "claude-chain:") + randomID();
    std::sort(dangling_.begin(), dangling_.end()); dangling_.erase(std::unique(dangling_.begin(), dangling_.end()), dangling_.end());
    if (!prefix) generation_ = std::move(generation);
    selected_ = std::move(selected); selectedCount_ = selected_.size();
    tail_ = std::move(tail); cutStart_ = cutStart; pathEnd_ = pathEnd;
    builtCount_ = entries_.size(); builtMainNode_ = compactMainNode_; builtDangling_ = dangling_.size();
    compactPhase_ = 0; compactCursor_ = 0;
}

void ClaudeChainIndex::PathDigest::append(uint64_t start) {
    constexpr uint64_t base = 0x9e3779b185ebca87ULL;
    auto mixed = start + 0x9e3779b97f4a7c15ULL;
    mixed = (mixed ^ (mixed >> 30)) * 0xbf58476d1ce4e5b9ULL;
    mixed = (mixed ^ (mixed >> 27)) * 0x94d049bb133111ebULL;
    first = first * base + start + 1; second = second * base + (mixed ^ (mixed >> 31));
}

void ClaudeChainIndex::PathDigest::prepend(uint64_t start, uint64_t& power) {
    PathDigest head; head.append(start);
    first += head.first * power; second += head.second * power; power *= 0x9e3779b185ebca87ULL;
}

void ClaudeChainIndex::PathDigest::append(const PathDigest& suffix, uint64_t length) {
    // At most 64 steps, independent of source length, without another
    // retained power in every saved prefix and resumable walk.
    uint64_t power = 1, base = 0x9e3779b185ebca87ULL;
    for (; length; length >>= 1, base *= base) if (length & 1) power *= base;
    first = first * power + suffix.first; second = second * power + suffix.second;
}

void ClaudeChainIndex::demote() {
    if (!pi_) {
        publishedPath_ = {};
        for (auto it = selected_.rbegin(); it != selected_.rend(); ++it)
            if (entries_[*it].flags & nodeFlag) publishedPath_.append(entries_[*it].start);
    }
    lazy_ = true; compactPhase_ = 0; compactCursor_ = 0;
    std::vector<Compact>().swap(entries_); std::vector<uint64_t>().swap(selected_);
    std::vector<Identity>().swap(identities_); std::vector<uint64_t>().swap(dangling_);
    builtCount_ = 0; builtMainNode_ = absent; builtDangling_ = 0; compactFrom_ = 0; recent_ = {}; recentNext_ = 0;
    linearBuild_ = {}; build_ = {}; lookup_ = {}; boundaryLookup_ = {}; batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {}; batchProof_ = {}; previousBatchProof_ = {}; overflowProof_ = {}; rawBatchCount_ = 0; rawBatchSource_ = false; dropIds();
}

bool ClaudeChainIndex::selectedLinear(const Entry& entry) const {
    return pi_ || (!entry.node && !entry.message) || (linearAuthored_ && (!entry.message || entry.main));
}

bool ClaudeChainIndex::proveLinear(JsonlReader& reader, const std::function<bool()>& cancelled) {
    auto& state = linearBuild_;
    if (!state.phase) {
        state = {}; state.phase = 1;
        // A Bloom filter supplies only exact negative evidence. A positive
        // result always searches the already-observed prefix for equality.
        // Saturation can increase work but cannot hide a UUID revision.
        const auto wordLimit = std::max<size_t>(8, budget_ / (2 * sizeof(uint64_t)));
        size_t words = 8; while (words <= wordLimit / 2) words *= 2;
        if (!pi_ || piVersion_ != 1) state.bloom.assign(words, 0);
        std::vector<CachedEntry>().swap(checkpoints_);
    }
    auto bits = [&](const std::string& id, bool insert) { return bloomBits(state.bloom, id, insert); };
    auto accept = [&] {
        const auto& value = *state.candidate;
        bits(value.id, true);
        state.authored = state.authored || value.message;
        if (value.boundary) { state.boundaries = true; state.segmentMain = false; }
        if (value.message) state.segmentMain = value.main;
        // A publication that stopped before a compaction tail excluded this
        // older node; including it now is an append only if no previously
        // published metadata follows it (checked by the metadata branch).
        if (!pi_ && tail_ && value.start > tail_->start && value.start < publishedEnd_ && (!value.message || value.main)) state.inserted = true;
        if (!state.previous) state.root = value.start;
        state.previous = state.candidate; state.position = value.end; state.linked = false;
    };
    // Phases: 1 order/link proof, 2 duplicate UUID, 6 earlier logical
    // parent, 3 ordinal checkpoints; 4 proven, 5 not linear.
    while (state.phase != 4 && state.phase != 5) {
        checkCancelled(cancelled);
        if (state.phase == 1) {
            if (state.position >= position_) {
                // Parent-only leaf selection ends each compaction segment at
                // its own terminal. The last node is the selected terminal
                // only if the final segment's latest message is main;
                // otherwise the exact lazy evaluator must choose.
                if (state.boundaries && state.authored && !state.segmentMain) { state.phase = 5; break; }
                state.phase = 3; state.position = 0; state.physical = 0; state.selected = 0;
                const auto capacity = std::max<size_t>(1, std::min<size_t>(4096, budget_ / (4 * sizeof(CachedEntry))));
                state.stride = std::max<uint64_t>(1, (physicalCount_ + capacity - 1) / capacity);
                std::vector<uint64_t>().swap(state.bloom); checkpoints_.reserve(capacity); continue;
            }
            const auto page = reader.page(state.position, true, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            const auto& record = page.records.front();
            state.candidate = decode(record, pi_ && piVersion_ == 1 && state.previous ? state.previous->start : absent);
            if (!state.candidate->node) {
                if (!state.candidate->message && state.inserted && record.start < publishedEnd_) state.reordered = true;
                state.position = record.end; continue;
            }
            if (state.candidate->boundary && !state.linked) {
                // Still linear only if the effective parent is the previous
                // node: named by logicalParentUuid, or the positional
                // fallback because the logical parent is not earlier.
                const auto& logical = state.candidate->logicalParent;
                const bool named = state.previous && logical == state.previous->id;
                if (!named && !logical.empty() && state.previous && bits(logical, false)) {
                    lookup_ = {logical, state.candidate->start, true}; state.phase = 6; continue;
                }
                if (!named && state.previous && state.previous->sidechain) { state.phase = 5; break; }
                state.linked = true;
            } else if (!state.candidate->boundary && state.candidate->parent != (state.previous ? state.previous->id : "")) {
                state.phase = 5; break;
            }
            if (bits(state.candidate->id, false)) {
                lookup_ = {state.candidate->id, state.candidate->start, true}; state.phase = 2; continue;
            }
            accept();
        } else if (state.phase == 2) {
            if (latest(reader, state.candidate->id, cancelled)) { state.phase = 5; break; }
            accept(); state.phase = 1;
        } else if (state.phase == 6) {
            // An earlier logical parent other than the previous node is the
            // effective parent: this compaction is not a linear append.
            if (latest(reader, state.candidate->logicalParent, cancelled) || state.previous->sidechain) { state.phase = 5; break; }
            state.linked = true; state.phase = 1;
        } else if (state.phase == 3) {
            if (state.position >= position_) { state.phase = 4; break; }
            const auto page = reader.page(state.position, true, 100);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            for (const auto& record : page.records) {
                if (state.physical % state.stride == 0) checkpoints_.push_back({state.selected, record.start, record.end});
                const auto value = decode(record);
                if (pi_ || (!value.node && !value.message) || (state.authored && (!value.message || value.main))) {
                    ++state.selected; if (!pi_ && value.node) state.digest.prepend(record.start, state.digestPower);
                }
                ++state.physical; state.position = record.end;
            }
        }
    }
    if (state.phase == 5) { std::vector<uint64_t>().swap(state.bloom); std::vector<CachedEntry>().swap(checkpoints_); return false; }
    // A linear path never stops early. Defensive: a stopped path needs a
    // forward link or revision, which also makes the file non-linear.
    if (selectedCount_ && ((!tail_ && state.authored) || state.reordered || cutStart_ != absent))
        generation_ = std::string(pi_ ? "pi-chain:" : "claude-chain:") + randomID();
    linearAuthored_ = state.authored;
    selectedCount_ = state.selected; tail_ = (pi_ || state.authored) ? state.previous : std::nullopt;
    cutStart_ = absent; pathEnd_ = tail_ ? state.root : absent;
    if (!pi_) publishedPath_ = state.digest;
    linear_ = true; state = {}; lookup_ = {}; boundaryLookup_ = {}; buildingWindow_ = false;
    std::vector<CachedEntry>().swap(window_);
    return true;
}

ClaudeChainIndex::Entry ClaudeChainIndex::linearEntry(JsonlReader& reader, size_t ordinal,
        const std::function<bool()>& cancelled, PositionedRecord* display) {
    for (const auto& value : window_) if (value.ordinal == ordinal) return readEntry(reader, value.start, value.end, display);
    const auto capacity = std::max<size_t>(1, std::min<size_t>(300, budget_ / (4 * sizeof(CachedEntry))));
    const auto begin = ordinal / capacity * capacity, end = std::min<size_t>(selectedCount_, begin + capacity);
    if (!buildingWindow_ || windowBegin_ != begin || windowEnd_ != end) {
        const auto checkpoint = std::upper_bound(checkpoints_.begin(), checkpoints_.end(), begin,
            [](uint64_t value, const CachedEntry& candidate) { return value < candidate.ordinal; });
        const auto value = checkpoint == checkpoints_.begin() ? CachedEntry{} : *std::prev(checkpoint);
        linearPagePosition_ = value.start; linearPageOrdinal_ = value.ordinal;
        window_.clear(); window_.reserve(capacity); windowBegin_ = begin; windowEnd_ = end; buildingWindow_ = true;
    }
    {
        // Only the walk needs complete proof IDs; display reads release them.
        JsonlContinuation::IndexTimer timer;
        while (linearPageOrdinal_ < end && linearPagePosition_ < position_) {
            checkCancelled(cancelled);
            const auto page = reader.page(linearPagePosition_, true, 100);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            for (const auto& record : page.records) {
                if (selectedLinear(decode(record))) {
                    if (linearPageOrdinal_ >= begin && linearPageOrdinal_ < end) window_.push_back({linearPageOrdinal_, record.start, record.end});
                    ++linearPageOrdinal_;
                }
                linearPagePosition_ = record.end;
                if (linearPageOrdinal_ >= end) break;
            }
        }
    }
    buildingWindow_ = false;
    for (const auto& value : window_) if (value.ordinal == ordinal) return readEntry(reader, value.start, value.end, display);
    throw std::runtime_error("claudeIndexUnproven");
}

void ClaudeChainIndex::rebuildLazy(JsonlReader& reader, const std::function<bool()>& cancelled) {
    // Each state owns its loop cursor before any cancellable source lookup.
    // A worker read slice therefore resumes graph proof rather than replaying
    // an ever-growing prefix until its deadline expires.
    // Tiny forced-lazy budgets retain the existing conservative fallback.
    // Growing an allowance backfills the exact set before it may answer;
    // cancellation resumes at its own end, never certifies an empty prefix.
    if (!pi_ && budget_ >= 65536 && !parentNames_) parentNames_ = std::make_unique<ParentNameIndex>("", budget_);
    while (parentNames_ && parentNames_->available() && parentNames_->end() < idsEnd_) {
        checkCancelled(cancelled);
        const auto page = reader.page(parentNames_->end(), true, 100);
        if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
        for (const auto& record : page.records) {
            if (record.start >= idsEnd_) break;
            checkCancelled(cancelled);
            const auto value = decode(record);
            observeIdentity(reader, value, cancelled);
        }
    }
    auto& state = build_;
    if (!state.phase) {
        state = {}; state.phase = idsEnd_ < position_ ? 12 : 1; state.scan = position_; state.oldTail = tail_;
        state.oldCount = selectedCount_; state.oldTailFound = !tail_;
    }
    while (state.phase != 10) {
        checkCancelled(cancelled);
        if (state.phase == 12) {
            // Current UUID proof precedes cache reuse. A Bloom positive is
            // only a lookup hint: exact prefix identity decides revision.
            if (idsEnd_ >= position_) {
                for (auto* proof : {&batchProof_, &previousBatchProof_, &overflowProof_})
                    if (proof->closed) proof->end = position_;
                state.phase = 1; continue;
            }
            if (!idsEnd_) { seenIds_.assign(idWords(budget_), 0); repeatedIds_.assign(idWords(budget_), 0); parentIds_.assign(idWords(budget_), 0); mainMaximum_ = 0; parentLengths_ = 0; }
            const auto page = reader.page(idsEnd_, true, 100);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            for (const auto& record : page.records) {
                if (record.start >= position_) break;
                checkCancelled(cancelled);
                const auto value = decode(record);
                if (value.main) mainMaximum_ = std::max(mainMaximum_, value.start);
                // A newly supplied dangling/forward parent can change old
                // ancestry without revising a UUID. Negative evidence alone
                // permits prefix reuse; positives keep the exact old walk.
                const auto exact = value.node && parentNames_ && parentNames_->end() == idsEnd_ ? parentNames_->position(value.id) : std::optional<uint64_t>{};
                const bool seen = value.node && (exact ? *exact != absent : bloomBits(seenIds_, value.id, false));
                const bool parentName = value.node && hasParentName(value.id);
                if (parentName) appendPathStable_ = false;
                // Query both OLD filters before inserting this parent. A fresh,
                // unreferenced UUID cannot affect any completed proof, even
                // when its bounded dependency filter is saturated.
                if (parentName || (seen && !appendStable_)) invalidateBatches(value.id);
                if (value.node && !value.parent.empty()) {
                    bloomBits(parentIds_, value.parent, true);
                    parentLengths_ |= uint64_t(1) << std::min<size_t>(63, value.parent.size());
                }
                if (parentNames_) observeIdentity(reader, value, cancelled);
                if (value.node && appendStable_ && seen && exact) {
                    appendStable_ = false; appendPathStable_ = false; rawBatchSource_ = false;
                    invalidateBatches(value.id);
                    batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {};
                }
                if (value.node && appendStable_ && seen) {
                    state.child = value; state.revisionPosition = value.start; state.revisionRecords = 0; state.revisionCopy = 0; state.phase = 13; break;
                }
                if (value.node && bloomBits(seenIds_, value.id, true)) { bloomBits(repeatedIds_, value.id, true); keepCopy(value.id, record.start); }
                idsEnd_ = record.end;
            }
        } else if (state.phase == 13) {
            // Check at most 64 preceding records: recent revisions stay cheap,
            // and a saturated filter adds constant work to the raw HEAD walk.
            // An exhausted proof means possibly revised, never proven absent.
            bool revised = false;
            if (!copiesDropped_ && bloomBits(repeatedIds_, state.child->id, false)) {
                if (!copiesSorted_) { std::sort(copies_.begin(), copies_.end()); copiesSorted_ = true; }
                const auto hash = identityHash(state.child->id);
                const auto first = std::lower_bound(copies_.begin(), copies_.end(), std::make_pair(hash, uint64_t(0)));
                const auto last = std::upper_bound(first, copies_.end(), std::make_pair(hash, UINT64_MAX));
                while (state.revisionCopy < size_t(last - first) && state.revisionRecords < 64) {
                    checkCancelled(cancelled);
                    const auto page = reader.page((last - 1 - state.revisionCopy)->second, true, 1);
                    if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
                    ++batchWork_.records; ++batchWork_.revisionRecords; ++state.revisionRecords; ++state.revisionCopy;
                    const auto candidate = decode(page.records.front());
                    if (candidate.node && candidate.id == state.child->id) { revised = true; break; }
                }
            }
            while (!revised && state.revisionPosition && state.revisionRecords < 64) {
                checkCancelled(cancelled);
                const auto page = reader.page(state.revisionPosition, false, 1);
                if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
                ++batchWork_.records; ++batchWork_.revisionRecords; ++state.revisionRecords;
                const auto candidate = decode(page.records.front());
                state.revisionPosition = candidate.start;
                if (candidate.node && candidate.id == state.child->id) { revised = true; break; }
            }
            if (revised || state.revisionPosition) {
                appendStable_ = false; appendPathStable_ = false; rawBatchSource_ = false;
                // Only a confirmed/possible revision needs dependency checks;
                // an exact absence proof leaves every completed batch intact.
                invalidateBatches(state.child->id);
                batchLookup_ = {}; batchTailLookup_ = {}; batchParentLookup_ = {};
            }
            const auto& value = *state.child;
            if (bloomBits(seenIds_, value.id, true)) { bloomBits(repeatedIds_, value.id, true); keepCopy(value.id, value.start); }
            // A shrink can discard the set while this probe is suspended.
            // Re-observe its row after backfill before certifying coverage;
            // otherwise the next row could advance end past a missing name.
            if (parentNames_ && parentNames_->end() < value.end) observeIdentity(reader, value, cancelled);
            idsEnd_ = value.end; state.child.reset(); state.phase = 12;
        } else if (state.phase == 14) {
            // Start at the physical main upper bound when it has no children.
            // This also avoids walking every unrelated trailing context to
            // rediscover a root's terminal during a cold lazy build.
            const auto page = reader.page(mainMaximum_, true, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            state.candidate = decode(page.records.front()); state.maximumTried = true;
            state.phase = state.candidate->main ? 15 : 1;
        } else if (state.phase == 15) {
            const auto current = latest(reader, state.candidate->id, cancelled, state.candidate->end);
            if (current && current->start == state.candidate->start) {
                if (!parentIds_.empty() && idsEnd_ >= position_ && !hasParentName(state.candidate->id)) {
                    state.bestLeaf = state.candidate; state.bestTerminal = state.candidate; state.authored = true; state.scan = 0;
                } else {
                    // A filter positive needs one exact child scan, not a
                    // dangling-parent ancestry walk for every unrelated row.
                    // A current child rejects this shortcut in phase 5.
                    state.leaf = state.candidate; state.authored = true; state.childScan = 0; state.maximumChildScan = true; state.phase = 4; continue;
                }
            }
            state.candidate.reset(); state.phase = 1;
        } else if (state.phase == 1) {
            if (!pi_ && !state.maximumTried && position_) { state.phase = 14; continue; }
            // No current main leaf can be newer than the newest physical main
            // record (even obsolete revisions only raise that upper bound).
            // Older terminals cannot win its tie, so stop leaf selection here
            // without assuming the already-published ancestry is unchanged.
            if (!pi_ && state.bestLeaf && state.bestLeaf->main && state.bestLeaf->start == mainMaximum_) state.scan = 0;
            if (appendPathStable_ && state.scan <= publishedEnd_ && state.bestLeaf && state.bestLeaf->main && state.bestLeaf->start >= publishedEnd_)
                state.scan = 0;
            if (!state.scan) {
                if (!pi_ && !state.bestTerminal && state.authored) throw std::runtime_error("claudeIndexUnproven");
                state.phase = 7; continue;
            }
            const auto page = reader.page(state.scan, false, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            const auto& record = page.records.front();
            state.candidate = readEntry(reader, record.start, record.end);
            if (!state.candidate->node) { state.scan = record.start; continue; }
            state.leaf = state.candidate; state.steps = 0;
            state.phase = pi_ ? 3 : 2;
        } else if (state.phase == 7) {
            state.bestTerminal = batchTail(reader, state.bestTerminal, cancelled, true);
            state.current = state.bestTerminal; state.count = pi_ ? (physicalCount_ ? 1 : 0) : metadataCount_;
            state.steps = 0; state.phase = 8;
        } else if (state.phase == 2) {
            if (state.leaf && !state.leaf->message) {
                if (state.steps >= physicalCount_) { state.leaf.reset(); continue; }
                auto next = parent(reader, *state.leaf, cancelled);
                ++state.steps; state.leaf = std::move(next); continue;
            }
            const auto& leaf = state.leaf;
            const bool better = leaf && (!state.bestLeaf || (leaf->main && !state.bestLeaf->main) ||
                (leaf->main == state.bestLeaf->main && (leaf->start > state.bestLeaf->start ||
                (leaf->start == state.bestLeaf->start && state.candidate->start > state.bestTerminal->start))));
            // With no selected leaf, current authored UUIDs still require
            // proof: an all-cycle graph must not become an empty transcript.
            if (!better && state.bestLeaf) { state.scan = state.candidate->start; state.phase = 1; continue; }
            state.phase = 3;
        } else if (state.phase == 3) {
            const auto current = latest(reader, state.candidate->id, cancelled, state.candidate->end);
            const bool newest = current && current->start == state.candidate->start;
            if (pi_) {
                if (!newest) throw std::runtime_error("piDuplicateEntryID");
                if (!state.bestTerminal) state.bestTerminal = state.candidate;
                state.phase = 6; continue;
            }
            if (newest && state.candidate->message) state.authored = true;
            if (!newest || !state.leaf) { state.scan = state.candidate->start; state.phase = 1; continue; }
            // A negative after the complete UUID fill proves no physical child;
            // obsolete edges only cause positives and retain the exact scan.
            if (idsEnd_ >= position_ && !parentIds_.empty() && !hasParentName(state.candidate->id)) {
                state.bestLeaf = state.leaf; state.bestTerminal = state.candidate;
                state.scan = state.candidate->start; state.phase = 1; continue;
            }
            state.childScan = 0; state.phase = 4;
        } else if (state.phase == 4) {
            if (state.childScan >= position_) {
                state.maximumChildScan = false;
                state.bestLeaf = state.leaf; state.bestTerminal = state.candidate;
                state.scan = state.candidate->start; state.phase = 1; continue;
            }
            const auto page = reader.page(state.childScan, true, 100);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            bool possibleChild = false;
            for (const auto& record : page.records) {
                const auto child = decode(record);
                if (child.node && child.parent == state.candidate->id) {
                    state.child = child; state.phase = 5; possibleChild = true; break;
                }
                state.childScan = record.end;
            }
            if (!possibleChild) continue;
        } else if (state.phase == 5) {
            const auto child = latest(reader, state.child->id, cancelled, state.child->end);
            if (child && child->start == state.child->start) {
                // The upper-bound probe did not visit later terminals. A real
                // child must restart their ordinary SDK selection, not skip it.
                state.scan = state.maximumChildScan ? position_ : state.candidate->start;
                state.maximumChildScan = false; state.phase = 1;
            } else { state.childScan = state.child->end; state.phase = 4; }
        } else if (state.phase == 6) {
            // Pi's immutable-entry schema requires every persisted parent to
            // exist earlier, even on a branch other than the selected tail.
            parent(reader, *state.candidate, cancelled);
            state.scan = state.candidate->start; state.phase = 1;
        } else if (state.phase == 8) {
            if (!state.current) {
                // A monotone selection that newly admits nodes before
                // publishedEnd_ (a compaction tail deferred until its summary
                // arrived) extends the published one only if no published
                // metadata follows the earliest such node.
                if (state.deferred != absent && state.oldCount && state.prefix && state.oldTailFound) {
                    if (state.monotone) { state.metadataScan = state.deferred; state.phase = 11; continue; }
                    state.prefix = false;
                }
                state.phase = 10; continue;
            }
            if (state.steps >= physicalCount_) throw std::runtime_error(pi_ ? "piChainUnproven" : "claudeIndexUnproven");
            const auto& current = *state.current;
            if (!pi_ && appendPathStable_ && monotonePath_ && state.monotone && state.oldTail &&
                current.start == state.oldTail->start && current.batchExpanded == state.oldTail->batchExpanded) {
                // Exact append UUID proof leaves this already-published prefix
                // unchanged. Count it once instead of walking its ancestry.
                state.oldTailFound = true; state.count += state.oldCount - publishedMetadataCount_;
                state.digest.append(publishedPath_, state.oldCount - publishedMetadataCount_);
                state.maximum = std::max(state.maximum, pathMaximum_); state.last = pathEnd_; state.cut = cutStart_;
                state.current.reset(); continue;
            }
            if (state.oldTail && current.start == state.oldTail->start) {
                state.oldTailFound = true;
                if (state.oldTailBeforeCount == absent) state.oldTailBeforeCount = state.count;
            } else if (!state.oldTailFound && state.oldTail && current.start < publishedEnd_) {
                if (!pi_ && current.start > state.oldTail->start) state.deferred = std::min(state.deferred, current.start);
                else state.prefix = false;
            } else if (!pi_ && !state.oldTail && current.start < publishedEnd_) state.deferred = std::min(state.deferred, current.start);
            if (pi_ || !current.message || current.main) {
                ++state.count;
                if (!pi_) {
                    state.digest.append(current.start);
                    if (state.oldTailBeforeCount != absent) state.oldPrefix.append(current.start);
                }
            }
            state.maximum = std::max(state.maximum, current.start);
            state.minimum = std::min(state.minimum, current.start); state.last = current.start;
            if (state.oldTailFound && state.oldTail && current.start >= publishedEnd_) state.prefix = false;
            ++state.steps; state.phase = 9;
        } else if (state.phase == 9) {
            // Selected ancestry continues through compaction boundaries,
            // under chain()'s stop rule.
            const auto& current = *state.current;
            // Only a boundary on the published path can change it unseen.
            auto next = batchParent(reader, current, cancelled, state.oldTail && state.oldTailFound ? &state.revised : nullptr);
            state.crossed = state.crossed || (!pi_ && current.boundary && current.parent.empty());
            if (state.crossed && next && next->start >= state.minimum) { next.reset(); state.cut = current.start; }
            if (next && next->start >= current.start) {
                state.monotone = false;
                // Kept in what the copies leave of the spare bytes.
                const auto limit = spareBytes(budget_) - std::min(spareBytes(budget_), copies_.capacity() * sizeof(copies_[0]));
                if (!state.lateDropped && (state.late.size() + 1) * sizeof(uint64_t) > limit) {
                    state.lateDropped = true; std::vector<uint64_t>().swap(state.late);
                } else if (!state.lateDropped) {
                    if (state.late.size() == state.late.capacity())
                        state.late.reserve(std::min(limit / sizeof(uint64_t), std::max<size_t>(16, state.late.size() * 2)));
                    state.late.push_back(next->start);
                }
            }
            state.current = std::move(next); state.phase = 8;
        } else if (state.phase == 11) {
            if (state.metadataScan >= publishedEnd_) { state.phase = 10; continue; }
            const auto page = reader.page(state.metadataScan, true, 100);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            for (const auto& record : page.records) {
                const auto value = record.start < publishedEnd_ ? decode(record) : Entry();
                if (record.start >= publishedEnd_ || (!value.node && !value.message)) {
                    if (record.start < publishedEnd_) state.prefix = false;
                    state.metadataScan = publishedEnd_; break;
                }
                state.metadataScan = record.end;
            }
        }
    }
    if (rawBatchSource_ && state.oldCount && !state.oldTailFound && !rawForkRetried_) {
        // The selected branch may have abandoned every oversized batch. A
        // fresh index would not inherit this source fallback; re-prove the
        // new branch once, allowing it to choose bounded closure again.
        rawForkRetried_ = true; rawBatchSource_ = false; rawBatchCount_ = 0;
        throw std::runtime_error("claudeBatchSelectionRetry");
    }
    // Closure can insert old context below an unchanged tail/root. Compare
    // that whole old prefix, not just its endpoints. Metadata cancels in the
    // subtraction; deferred rows above the tail keep their existing proof.
    if (!pi_ && state.oldCount && state.oldTailBeforeCount != absent &&
        (state.count - state.oldTailBeforeCount + publishedMetadataCount_ != state.oldCount ||
         !(state.oldPrefix == publishedPath_))) state.prefix = false;
    if (!pi_ && state.oldTail && (state.revised || state.last != pathEnd_)) state.prefix = false;
    if (state.oldCount && (!state.prefix || !state.oldTailFound || state.count < state.oldCount))
        generation_ = std::string(pi_ ? "pi-chain:" : "claude-chain:") + randomID();
    if (!pi_) publishedPath_ = state.digest;
    tail_ = state.bestTerminal; selectedCount_ = state.count; monotonePath_ = state.monotone; linear_ = false;
    lateKnown_ = !state.monotone && !state.lateDropped; lateMax_ = lateKnown_ ? std::move(state.late) : std::vector<uint64_t>();
    for (size_t i = lateMax_.size(); i > 1; --i) lateMax_[i - 2] = std::max(lateMax_[i - 2], lateMax_[i - 1]);
    pathMaximum_ = state.maximum; cutStart_ = state.cut; pathEnd_ = state.last; state = {}; lookup_ = {}; boundaryLookup_ = {};
    std::vector<CachedEntry>().swap(window_); buildingWindow_ = false; maximumActive_ = false; lazyCheckpoints_.clear(); resetCursor();
}

uint64_t ClaudeChainIndex::ancestryMaximum(JsonlReader& reader, const std::optional<Entry>& node,
        const std::function<bool()>& cancelled) {
    if (!node) return absent;
    if (monotonePath_) return node->start;
    if (!maximumActive_) { maximumActive_ = true; maximumCurrent_ = node; maximumValue_ = 0; maximumSteps_ = 0; }
    while (maximumCurrent_) {
        if (maximumSteps_ >= physicalCount_) throw std::runtime_error("claudeIndexUnproven");
        const auto next = displayParent(reader, *maximumCurrent_, cancelled);
        maximumValue_ = std::max(maximumValue_, maximumCurrent_->start); ++maximumSteps_;
        maximumCurrent_ = next;
    }
    maximumActive_ = false; return maximumValue_;
}

void ClaudeChainIndex::resetCursor() {
    cursor_ = {}; cursor_.remaining = selectedCount_; cursor_.metadataEnd = position_; cursor_.node = tail_;
    maximumActive_ = false; maximumCurrent_.reset(); lookup_.active = false; boundaryLookup_ = {};
}

void ClaudeChainIndex::resumeCursor(uint64_t end) {
    const auto found = lazyCheckpoints_.lower_bound(end);
    if (found == lazyCheckpoints_.end()) { resetCursor(); return; }
    // Lookups and the ancestry maximum resume by their own keys; restarted,
    // they find the same values.
    cursor_ = found->second;
    maximumActive_ = false; maximumCurrent_.reset(); lookup_.active = false; boundaryLookup_ = {};
}

size_t ClaudeChainIndex::checkpointLimit(size_t budget) {
    // A sixteenth of the budget at most, a few hundred bytes each.
    return std::clamp<size_t>(budget / 16 / 512, 2, lazyCheckpointLimit);
}

void ClaudeChainIndex::thinCheckpoints(size_t keep) {
    if (!keep || lazyCheckpoints_.size() <= keep) return;
    // Evenly spread survivors, as many as fit.
    const auto stride = (lazyCheckpoints_.size() + keep - 1) / keep;
    size_t index = 0;
    for (auto value = lazyCheckpoints_.begin(); value != lazyCheckpoints_.end(); ++index)
        value = index % stride ? lazyCheckpoints_.erase(value) : std::next(value);
}

void ClaudeChainIndex::keepCheckpoint() {
    // Kept no closer than a full set spaced evenly: halving them as they
    // arrived would leave the oldest part of a walk the sparsest.
    const uint64_t limit = checkpointLimit(budget_), spacing = (selectedCount_ + limit - 2) / (limit - 1);
    const auto next = lazyCheckpoints_.lower_bound(cursor_.remaining);
    if ((next != lazyCheckpoints_.end() && next->first - cursor_.remaining < spacing) ||
        (next != lazyCheckpoints_.begin() && cursor_.remaining - std::prev(next)->first < spacing)) return;
    thinCheckpoints(limit - 1);
    lazyCheckpoints_[cursor_.remaining] = cursor_;
}

std::optional<ClaudeChainIndex::CachedEntry> ClaudeChainIndex::nextLazy(JsonlReader& reader,
        const std::function<bool()>& cancelled) {
    while (cursor_.remaining) {
        checkCancelled(cancelled);
        if (pi_) {
            if (cursor_.node) {
                const auto value = *cursor_.node; cursor_.node = parent(reader, value, cancelled);
                return CachedEntry{--cursor_.remaining, value.start, value.end};
            }
            const auto header = reader.firstRecord();
            return CachedEntry{--cursor_.remaining, header->start, header->end};
        }
        if (cursor_.emitNode) {
            const auto value = *cursor_.node; cursor_.node = displayParent(reader, value, cancelled);
            if (cursor_.node && cursor_.node->start >= value.start) ++cursor_.late;
            cursor_.emitNode = false; cursor_.thresholdKnown = false;
            if (!value.message || value.main) return CachedEntry{--cursor_.remaining, value.start, value.end};
            continue;
        }
        // Without the late nodes, a full ancestry walk on a non-monotone
        // path: recomputing it for each metadata record, or after a yielded
        // page read, could consume every worker slice without progress.
        if (!cursor_.thresholdKnown) {
            cursor_.threshold = lateKnown_ && cursor_.node ?
                std::max(cursor_.node->start, cursor_.late < lateMax_.size() ? lateMax_[cursor_.late] : 0) :
                ancestryMaximum(reader, cursor_.node, cancelled);
            cursor_.thresholdKnown = true;
        }
        const auto threshold = cursor_.threshold;
        while (cursor_.metadataEnd && (threshold == absent || cursor_.metadataEnd > threshold)) {
            const auto page = reader.page(cursor_.metadataEnd, false, 1);
            if (page.records.empty()) throw std::runtime_error("claudeIndexNoProgress");
            const auto& record = page.records.front();
            if (threshold != absent && record.start <= threshold) break;
            cursor_.metadataEnd = record.start;
            const auto value = decode(record);
            if (!value.node && !value.message) return CachedEntry{--cursor_.remaining, value.start, value.end};
        }
        if (cursor_.node) cursor_.emitNode = true;
        else if (cursor_.remaining) throw std::runtime_error("claudeIndexUnproven");
    }
    return std::nullopt;
}

ClaudeChainIndex::Entry ClaudeChainIndex::entry(JsonlReader& reader, size_t ordinal,
        const std::function<bool()>& cancelled, PositionedRecord* display) {
    RecordWork work(reader, batchWork_.reads);
    // Traversal needs complete proof fields; the final page read instead
    // shares display normalization with fixed-size validation facts.
    MetadataReads metadata(reader, pi_);
    if (ordinal >= selectedCount_ || dirty_) throw std::out_of_range("claudeIndexOrdinal");
    if (linear_) return linearEntry(reader, ordinal, cancelled, display);
    if (!lazy_) {
        const auto& value = entries_.at(selected_.at(ordinal));
        auto result = readEntry(reader, value.start, value.end, display);
        auto flags = recordFlags(result);
        if (display) {
            const auto& facts = display->value;
            if (facts.chainHasMessageID || facts.chainHasToolResults) flags |= batchFlag;
            if (facts.chainHasMessageID) flags |= assistantFlag;
            if (facts.chainHasToolUses) flags |= toolFlag;
        }
        // A boundary stores its effective parent. Validate the logical link
        // when that chose it; a positional fallback has no stored identity to
        // compare, but identity and all record flags are still checked.
        const bool boundary = value.flags & boundaryFlag;
        const auto& storedParent = boundary ? result.logicalParent : result.parent;
        if (identityHash(result.id) != value.hash || flags != (value.flags & persistentFlags) ||
            (value.parent != absent && (!boundary || (value.flags & logicalFlag)) &&
             identityHash(storedParent) != entries_[value.parent].hash)) {
            contradicted_ = true; throw std::runtime_error("sourceChanged");
        }
        return result;
    }
    for (const auto& value : window_) if (value.ordinal == ordinal) return readEntry(reader, value.start, value.end, display);
    // A page of offsets is cached, never its message bodies or identity strings.
    // Neighbouring older pages continue the same ancestry walk.
    const auto capacity = std::max<size_t>(1, std::min<size_t>(300, budget_ > sizeof(*this) ? (budget_ - sizeof(*this)) / (2 * sizeof(CachedEntry)) : 1));
    const auto begin = ordinal / capacity * capacity, end = std::min<size_t>(selectedCount_, begin + capacity);
    if (!buildingWindow_ || windowBegin_ != begin || windowEnd_ != end) {
        if (cursor_.remaining < end) resumeCursor(end);
        window_.clear(); window_.reserve(capacity);
        windowBegin_ = begin; windowEnd_ = end; buildingWindow_ = true;
    }
    {
        // Only the walk needs complete proof IDs; display reads release them.
        JsonlContinuation::IndexTimer timer;
        MetadataReads metadata(reader, pi_);
        while (cursor_.remaining > begin) {
            const auto value = nextLazy(reader, cancelled);
            if (!value) break;
            if (value->ordinal < end) window_.push_back(*value);
            // At 0 the walk is done: nothing resumes there.
            if (cursor_.remaining && cursor_.remaining % capacity == 0) keepCheckpoint();
        }
    }
    buildingWindow_ = false;
    for (const auto& value : window_) if (value.ordinal == ordinal) return readEntry(reader, value.start, value.end, display);
    throw std::runtime_error("claudeIndexUnproven");
}

ClaudeChainCache::ClaudeChainCache(HistoryMetadataBudget* budget) : budget_(budget) {
    if (budget_) budget_->registerFamily(this, [this] { return usedBytes(); });
}
ClaudeChainCache::~ClaudeChainCache() { if (budget_) budget_->unregisterFamily(this); }
size_t ClaudeChainCache::usedBytes() const {
    size_t result = sizeof(*this);
    for (const auto& item : indexes_) result += item.first.capacity() + item.second.index.bytes() + sizeof(Cached) + 64;
    for (const auto* pins : {&pinned_, &transientPins_, &pendingPins_})
        for (const auto& pin : *pins) result += pin.capacity() + sizeof(std::string) + 48;
    return result;
}

void ClaudeChainCache::finishWarm(const std::string& key, uint64_t token, bool keep) {
    const auto found = indexes_.find(key);
    if (!token || found == indexes_.end() || found->second.warmToken != token) return;
    if (budget_->adopt(&found->second.index)) found->second.touched = ++clock_;
    if (!keep) indexes_.erase(found);
}

ClaudeChainIndex& ClaudeChainCache::get(const std::string& key, bool* wasWarm) {
    auto found = indexes_.find(key);
    if (found == indexes_.end()) {
        if (indexes_.size() >= 24 && budget_) budget_->discardWarm();
        if (indexes_.size() >= 24) {
            auto victim = indexes_.end();
            for (auto candidate = indexes_.begin(); candidate != indexes_.end(); ++candidate)
                if (!retained(candidate->first) && (victim == indexes_.end() || candidate->second.touched < victim->second.touched)) victim = candidate;
            if (victim != indexes_.end()) indexes_.erase(victim);
        }
        found = indexes_.try_emplace(key).first;
    }
    if (wasWarm) *wasWarm = found->second.warmToken != 0;
    if (found->second.warmToken) {
        budget_->adopt(&found->second.index);
        found->second.warmToken = 0;
    }
    // A yielded cold scan owns its admitted prefix until the worker records
    // its pending pins. Other clients must not silently evict that progress.
    transientPins_.insert(key);
    found->second.touched = ++clock_;
    return found->second.index;
}

void ClaudeChainCache::enforce(const std::string& key) {
    while (true) {
        const auto allowance = budget_ ? budget_->allowance(this, HistoryMetadataBudget::totalLimit) : HistoryMetadataBudget::totalLimit;
        if (usedBytes() <= allowance) return;
        if (budget_ && budget_->discardWarm()) continue;
        auto victim = indexes_.end();
        for (auto candidate = indexes_.begin(); candidate != indexes_.end(); ++candidate)
            if (candidate->first != key && !retained(candidate->first) &&
                (victim == indexes_.end() || candidate->second.touched < victim->second.touched)) victim = candidate;
        if (victim == indexes_.end()) {
            throw std::runtime_error("claudeIndexCapacity");
        }
        indexes_.erase(victim);
    }
}

size_t ClaudeChainCache::budgetFor(const std::string& key) {
    if (budget_) budget_->reclaimFor(indexes_, key);
    while (true) {
        const auto found = indexes_.find(key);
        const auto otherBytes = usedBytes() - (found == indexes_.end() ? 0 : found->second.index.bytes());
        const auto available = otherBytes >= 256 * 1024 * 1024 ? 0 : 256 * 1024 * 1024 - otherBytes;
        const auto familyAllowance = budget_ ? budget_->allowance(this, HistoryMetadataBudget::totalLimit) : HistoryMetadataBudget::totalLimit;
        const auto sharedAvailable = std::min(available, otherBytes >= familyAllowance ? 0 : familyAllowance - otherBytes);
        if (sharedAvailable >= HistoryMetadataBudget::indexLimit) return HistoryMetadataBudget::indexLimit;
        auto victim = indexes_.end();
        for (auto candidate = indexes_.begin(); candidate != indexes_.end(); ++candidate)
            if (candidate->first != key && !retained(candidate->first) &&
                (victim == indexes_.end() || candidate->second.touched < victim->second.touched)) victim = candidate;
        if (victim == indexes_.end()) return sharedAvailable;
        indexes_.erase(victim);
    }
}
}
