#pragma once
#include "JsonlReader.h"
#include "HistoryMetadataBudget.h"
#include "SourceValidation.h"
#include "ParentNameIndex.h"
#include <array>
#include <map>
#include <set>
#include <optional>
#include <memory>

namespace tessera {
// Worker-confined, metadata only. Content is decoded only for an admitted page.
// The official SDK sessions.py is the differential reference for leaf choice.
class ClaudeChainIndex {
#ifdef TESSERA_CONTINUATION_TESTING
    friend struct WarmWorkerTest;
#endif
public:
    struct Entry {
        uint64_t start = 0, end = 0;
        std::string id, parent;
        bool node = false, message = false, main = false;
        // Claude compaction: a root compact_boundary node continues display
        // ancestry at its effective parent (see effectiveParent). Leaf and
        // terminal selection still use only parentUuid, as in the SDK.
        std::string logicalParent;
        bool boundary = false, sidechain = false;
        // Follow ordered batch predecessors. A raw assistant edge enters
        // here at its own fragment cutoff, without jumping to the tail.
        bool batchExpanded = false;
        std::string messageID;
        std::vector<std::string> toolUses, toolResults;
        Entry() = default;
        Entry(uint64_t start, uint64_t end, std::string id, std::string parent, bool node, bool message, bool main,
              std::string logicalParent = {}, bool boundary = false, bool sidechain = false)
            : start(start), end(end), id(std::move(id)), parent(std::move(parent)), node(node), message(message), main(main),
              logicalParent(std::move(logicalParent)), boundary(boundary), sidechain(sidechain) {}
    };
    // Pi uses the same bounded metadata/cache machinery but selects the last
    // persisted entry, not Claude's newest authored main-thread leaf.
    void refresh(JsonlReader& reader, const std::function<bool()>& cancelled, size_t budget = 128 * 1024 * 1024,
                 bool pi = false, const std::string& expectedSessionID = {},
                 const std::function<void(const std::string&)>& confirmPi = {});
    size_t size() const { return static_cast<size_t>(selectedCount_); }
    // Supplying display shares the validation decode with the admitted page.
    // Returned Entry then omits batch proof IDs; presence flags still validate.
    Entry entry(JsonlReader& reader, size_t ordinal, const std::function<bool()>& cancelled = {}, PositionedRecord* display = nullptr);
    const std::string& generation() const { return generation_; }
    bool branched() const { return parentFields_; }
    bool lazy() const { return lazy_; }
    bool linear() const { return linear_; }
    size_t bytes() const;
    uint64_t backingBytes() const { return parentNames_ ? parentNames_->backingBytes() : 0; }
    // reads counts every reader record attempt during refresh/entry, including
    // latest(), validation, cache hits and interrupted pages. records counts
    // proof operations and parent resolutions, separate from total
    // decoder/physical-I/O counters (parent lookup can read several records).
    // records includes every phase-13 UUID proof read/decode; revisionRecords
    // is that subset, bounded to 64 per flagged UUID.
    struct BatchWork { uint64_t records = 0, parents = 0, revisionRecords = 0, reads = 0; };
    BatchWork batchWork() const { return batchWork_; }
    ParentNameIndex::Work parentNameWork() const { return parentNames_ ? parentNames_->work() : ParentNameIndex::Work{}; }
    uint64_t parentNameEnd() const { return parentNames_ && parentNames_->available() ? parentNames_->end() : 0; }
    // Entries must be in physical order. A root compaction boundary's
    // effective parent is its logical parent when that UUID's current
    // revision starts before the boundary, else the nearest earlier current
    // non-sidechain node, else none; it always starts before the boundary.
    // Once ancestry crosses a boundary, every later step (the crossing
    // included) must reach a node earlier than all nodes already on the
    // path; otherwise the path stops at the node taking that step. A forward
    // parentUuid link therefore cannot turn a boundary into a cycle. Before
    // the first crossing, parentUuid ancestry and its cycle proof are as
    // before.
    // Claude display closure: consecutive main authored records belong to
    // one API batch when assistant fragments share a nonempty message.id and
    // parent to any proven member (including a result), or pure tool_result records answer tool_use
    // IDs on their exact assistant parent. Metadata/context/sidechains do not
    // close it; another prompt/API or compact boundary does. A selected batch
    // terminal/result/context may select its tail; every assistant entry
    // joins the same ordered walk at its own fragment cutoff. No raw step
    // inside a batch can re-enter its tail and revisit an emitted member.
    // In a tool-bearing batch, non-sidechain context whose exact earlier
    // parent is a member (or retained context) joins that same ordered list.
    // Only context admitted while it is open is retained after closure;
    // context forks under ordinary text responses keep raw ancestry.
    // Pi never uses this closure.
    static std::vector<size_t> chain(const std::vector<Entry>& entries, const std::function<bool()>& cancelled = {},
        bool includeTrailingContext = false);
private:
    BatchWork batchWork_;
    struct RawBatchRange {
        uint64_t begin = 0, end = 0;
        std::vector<uint64_t> dependencies;
    };
    static constexpr size_t rawBatchLimit = 8;
    std::unique_ptr<std::array<RawBatchRange, rawBatchLimit>> rawBatches_;
    size_t rawBatchCount_ = 0;
    bool rawBatchSource_ = false, rawForkRetried_ = false;
    void rememberRawBatch(uint64_t begin, uint64_t end, const std::vector<uint64_t>& dependencies);
    void invalidateBatches(const std::string& id);
    bool appendStable_ = false, appendPathStable_ = false;
    // Two resumable queries keep a source member's predecessor proof while
    // resolving the preceding batch's tail; neither retains message bodies.
    struct BatchMember { uint64_t start = 0, end = 0; bool context = false; };
    struct BatchIdentity { std::string id; size_t index = 0; };
    // Completed proofs and exact UUID locators are bounded. Overflow keeps
    // a raw-ancestry interval, not a partial member list to prove again.
    struct BatchParentPosition { uint64_t start = 0, end = 0; };
    struct BatchDependencies {
        std::vector<uint64_t> bloom;
        std::vector<std::string> ids;
        bool complete = true;
        // Root discovery proves this raw parent, including absence.
        std::optional<BatchParentPosition> parent;
    };
    struct BatchProof {
        uint64_t end = 0, floor = 0, root = UINT64_MAX, stop = 0;
        bool tools = false, closed = false, overflow = false;
        std::string messageID;
        std::vector<BatchMember> members;
        std::vector<BatchIdentity> identities;
        std::unique_ptr<BatchDependencies> dependencies;
    } batchProof_, previousBatchProof_, overflowProof_;
    size_t batchMemberLimit() const;
    struct BatchLookup {
        uint64_t target = UINT64_MAX, scan = 0, floor = 0, rootFloor = 0;
        unsigned phase = 0, returnPhase = 0;
        uint64_t stop = 0;
        bool closed = false;
        std::optional<Entry> current, root, candidate, last, before, linkParent, authored, beforeAuthored;
        std::vector<BatchMember> members;
        std::vector<BatchIdentity> identities;
        std::unique_ptr<BatchDependencies> dependencies;
        bool tools = false, overflow = false;
    } batchLookup_, batchTailLookup_;
    struct BatchParentLookup {
        uint64_t target = UINT64_MAX;
        unsigned phase = 0;
        bool expanded = false;
        std::optional<Entry> parent;
    } batchParentLookup_;
    struct BatchPosition { std::optional<Entry> last, before; };
    BatchPosition batchPosition(JsonlReader& reader, const Entry& node, const std::function<bool()>& cancelled, bool tail = false);
    std::optional<Entry> batchParent(JsonlReader& reader, const Entry& node, const std::function<bool()>& cancelled, bool* revised = nullptr);
    std::optional<Entry> batchTail(JsonlReader& reader, const std::optional<Entry>& node, const std::function<bool()>& cancelled, bool force = false);
    SourceValidation validation_;
    uint64_t validatedRevision_ = 0;
    // A record read back contradicted the index: rebuild on the next refresh.
    bool contradicted_ = false;
    struct Compact {
        uint64_t start = 0, end = 0, parent = UINT64_MAX, hash = 0;
        uint16_t flags = 0;
        // Scan-time hint for a node's parentUuid (a boundary's logical
        // parent): an earlier node with that exact UUID, UINT64_MAX when
        // the name is empty, or unresolvedLink (phase 2 rereads the record).
        uint64_t link = UINT64_MAX;
        // Physical member list; the root owns its current tail. Ordinary
        // parent links remain intact for leaf selection and real forks.
        uint64_t batch = UINT64_MAX, batchPrevious = UINT64_MAX, batchTail = UINT64_MAX;
    };
    struct Identity { uint64_t hash = 0, index = 0; };
    struct CachedEntry { uint64_t ordinal = 0, start = 0, end = 0; };
    struct LazyCursor {
        uint64_t remaining = 0, metadataEnd = 0;
        std::optional<Entry> node;
        bool emitNode = false;
        // ancestryMaximum(node), kept across metadata emissions and yields.
        bool thresholdKnown = false;
        uint64_t threshold = 0;
        // Late nodes (no earlier in the file than their child) reached,
        // counting node.
        uint64_t late = 0;
    };
    // Sorted node identities of entries_; kept after a compact build so an
    // append resolves new links without rereading the published prefix.
    std::vector<Identity> identities_;
    unsigned compactPhase_ = 0;
    size_t compactCursor_ = 0;
    // Nearest current non-sidechain node before compactCursor_ (phase 2).
    uint64_t compactMainNode_ = UINT64_MAX, compactBatch_ = UINT64_MAX;
    // Entries before builtCount_ hold a complete compact build's flags and
    // links. compactFrom_ is where the running build started (0 = full).
    // dangling_ holds hashes of current parentUuid names that resolved to no
    // node: an append supplying one changes an old link, so it rebuilds.
    uint64_t builtCount_ = 0, builtMainNode_ = UINT64_MAX, compactFrom_ = 0;
    size_t builtDangling_ = 0;
    std::vector<uint64_t> dangling_;
    // Exact UUIDs of the latest scanned nodes, which supply link hints and
    // spare exact checks a reread. Parents are usually a few records back,
    // often behind uuid-less metadata; entries_ never changes a scanned
    // index's record within a validated revision.
    // Only UUIDs up to recentIdLimit bytes are kept (Claude's are 36), so the
    // ring's strings stay within the fixed cost compactCapacity() reserves.
    static constexpr size_t recentSlots = 64, recentIdLimit = 64;
    struct Recent { uint64_t index = UINT64_MAX, hash = 0; std::string id; };
    std::array<Recent, recentSlots> recent_{};
    size_t recentNext_ = 0;
    // Entries a compact index may hold within budget, after fixed costs.
    static size_t compactCapacity(size_t budget);
    std::vector<Compact> entries_;
    std::vector<uint64_t> selected_;
    std::vector<CachedEntry> window_;
    std::string identity_, generation_;
        uint64_t position_ = 0, witness_ = 0, headerWitness_ = 0;
    uint64_t physicalCount_ = 0, metadataCount_ = 0, selectedCount_ = 0, publishedEnd_ = 0, publishedMetadataCount_ = 0;
    size_t budget_ = 128 * 1024 * 1024;
    bool parentFields_ = false, dirty_ = false, lazy_ = false, pi_ = false;
    bool monotonePath_ = true;
    // When it fit (lateKnown_): by the count of late nodes reached, the
    // greatest start among the late nodes beyond them. A node's ancestry
    // maximum is then its own start or this, without a walk.
    std::vector<uint64_t> lateMax_;
    bool lateKnown_ = false;
    unsigned piVersion_ = 0;
    std::optional<Entry> tail_;
    uint64_t pathMaximum_ = 0;
    LazyCursor cursor_;
    // Where the walk stood at page boundaries it passed, by `remaining`: a
    // page newer than the walk resumes at the nearest one above it instead
    // of the tail. Spread evenly along the path; a rebuild clears it.
    static constexpr size_t lazyCheckpointLimit = 256;
    std::map<uint64_t, LazyCursor> lazyCheckpoints_;
    static size_t checkpointLimit(size_t budget);
    void thinCheckpoints(size_t keep);
    // Ordered source positions identify immutable records within this source
    // revision. Two lanes witness the emitted node sequence; metadata has its
    // own append/deferred-row proof. Concatenation keeps stable appends O(1).
    struct PathDigest {
        uint64_t first = 0, second = 0;
        void append(uint64_t start);
        void prepend(uint64_t start, uint64_t& power);
        void append(const PathDigest& suffix, uint64_t length);
        bool operator==(const PathDigest& other) const {
            return first == other.first && second == other.second;
        }
    } publishedPath_;
    struct LinearBuild {
        PathDigest digest;
        uint64_t digestPower = 1;
        unsigned phase = 0;
        uint64_t position = 0, physical = 0, selected = 0, stride = 1;
        bool authored = false;
        // Compaction: linked = the boundary at position already proved its
        // effective parent is the previous node. segmentMain = the latest
        // message since the last boundary is main. inserted/reordered detect
        // a previously published selection that deferred a boundary tail.
        // root = the first node, where the linear path ends.
        bool boundaries = false, segmentMain = false, linked = false, inserted = false, reordered = false;
        uint64_t root = UINT64_MAX;
        std::optional<Entry> previous, candidate;
        std::vector<uint64_t> bloom;
    } linearBuild_;
    std::vector<CachedEntry> checkpoints_;
    bool linear_ = false, linearAuthored_ = false;
    uint64_t linearPagePosition_ = 0, linearPageOrdinal_ = 0;
    bool proveLinear(JsonlReader& reader, const std::function<bool()>& cancelled);
    bool selectedLinear(const Entry& entry) const;
    Entry linearEntry(JsonlReader& reader, size_t ordinal, const std::function<bool()>& cancelled, PositionedRecord* display);
    void demote();
    // Searches backward from position to floor, then, if rest is set, from
    // position_ down to rest (the part of the file the first leg skipped).
    // span: records per page read, doubling from a hint's first one.
    // copies: first reads the UUID's later copies the fill met, newest
    // first; copy counts those read.
    struct Lookup {
        std::string id;
        uint64_t position = 0;
        bool active = false;
        uint64_t floor = 0, rest = UINT64_MAX;
        size_t span = 100;
        bool copies = false;
        size_t copy = 0;
    } lookup_;
    // Lazy only: Bloom filters over the node UUIDs in [0, idsEnd_), seen and
    // seen again. A UUID never seen again has one copy at most, which is
    // current wherever a lookup finds it, so the lookup starts near it.
    std::vector<uint64_t> seenIds_, repeatedIds_, parentIds_;
    uint64_t idsEnd_ = 0, mainMaximum_ = 0, parentLengths_ = 0;
    std::unique_ptr<ParentNameIndex> parentNames_;
    void observeIdentity(JsonlReader& reader, const Entry& value, const std::function<bool()>& cancelled);
    bool hasParentName(const std::string& id);
    // Lazy only: (UUID hash, start) of each node the fill found the seen
    // filter already holding. Every copy of a UUID after its first is here,
    // so a lookup the repeated filter flags (often a false positive of a
    // filter small for the file) reads these instead of searching back from
    // the end. Over its share of the budget, dropped until the next fill.
    std::vector<std::pair<uint64_t, uint64_t>> copies_;
    bool copiesDropped_ = false, copiesSorted_ = true;
    bool unrepeated(const std::string& id);
    bool copiesKnown() const;
    void keepCopy(const std::string& id, uint64_t start);
    static size_t copyLimit(size_t budget);
    // Bytes the copies and late nodes share.
    static size_t spareBytes(size_t budget);
    void dropIds();
    // Resumable lazy effective-parent resolution for one boundary: phase 1
    // resolves the logical parent, 4 looks for its revision before the
    // boundary (publication check only), 2 scans backward from position, 3
    // proves the positional candidate is its UUID's current revision.
    struct BoundaryLookup {
        uint64_t boundary = UINT64_MAX, position = 0;
        unsigned phase = 0;
        std::optional<Entry> candidate;
    } boundaryLookup_;
    struct LazyBuild {
        PathDigest digest, oldPrefix;
        unsigned phase = 0;
        uint64_t scan = 0, childScan = 0, steps = 0, count = 0, maximum = 0;
        bool authored = false, monotone = true, prefix = true, oldTailFound = false, maximumTried = false, maximumChildScan = false;
        uint64_t revisionPosition = 0;
        size_t revisionRecords = 0, revisionCopy = 0;
        std::optional<Entry> candidate, leaf, child, bestLeaf, bestTerminal, current, oldTail;
        uint64_t oldCount = 0, oldTailBeforeCount = UINT64_MAX;
        // Compaction walk (Claude): lowest start on the path; whether a
        // boundary was crossed; the stop node (chain()'s rule) and the last
        // node reached; the earliest newly selected node that precedes
        // publishedEnd_ (a deferred boundary tail) and the scan proving no
        // published metadata follows it; revised = an append may have
        // changed a published boundary's effective parent.
        uint64_t minimum = UINT64_MAX, cut = UINT64_MAX, deferred = UINT64_MAX, metadataScan = 0, last = UINT64_MAX;
        bool crossed = false, revised = false;
        // Starts of the late nodes passed, in walk order, while they fit.
        std::vector<uint64_t> late;
        bool lateDropped = false;
    } build_;
    // Start of the published path's stop node (see chain()), UINT64_MAX if the
    // path ends at a root; and of its first node (root or stop node).
    uint64_t cutStart_ = UINT64_MAX, pathEnd_ = UINT64_MAX;
    bool buildingWindow_ = false;
    uint64_t windowBegin_ = 0, windowEnd_ = 0;
    std::optional<Entry> maximumCurrent_;
    bool maximumActive_ = false;
    uint64_t maximumValue_ = 0, maximumSteps_ = 0;
    Entry decode(const PositionedRecord& record, uint64_t previousStart = UINT64_MAX) const;
    Entry readEntry(JsonlReader& reader, uint64_t start, uint64_t end, PositionedRecord* display = nullptr) const;
    // hint: where the copy probably ends (a node's own end, or a child's start
    // for its parent). Without a hint, or for a UUID that may repeat, the
    // search starts at position_.
    std::optional<Entry> latest(JsonlReader& reader, const std::string& id, const std::function<bool()>& cancelled,
        uint64_t hint = UINT64_MAX);
    std::optional<Entry> parent(JsonlReader& reader, const Entry& node, const std::function<bool()>& cancelled);
    // Display ancestry: parent() except across a Claude compaction boundary.
    // revised: set when an append since publishedEnd_ may have changed a
    // published boundary's resolution without adding a node to the path.
    std::optional<Entry> effectiveParent(JsonlReader& reader, const Entry& node, const std::function<bool()>& cancelled,
        bool* revised = nullptr);
    // effectiveParent() on the published path, which stops at cutStart_.
    std::optional<Entry> displayParent(JsonlReader& reader, const Entry& node, const std::function<bool()>& cancelled);
    void rebuildCompact(JsonlReader& reader, const std::function<bool()>& cancelled);
    void rebuildLazy(JsonlReader& reader, const std::function<bool()>& cancelled);
    uint64_t ancestryMaximum(JsonlReader& reader, const std::optional<Entry>& node, const std::function<bool()>& cancelled);
    void resetCursor();
    void resumeCursor(uint64_t end);
    void keepCheckpoint();
    std::optional<CachedEntry> nextLazy(JsonlReader& reader, const std::function<bool()>& cancelled);

};
class ClaudeChainCache {
#ifdef TESSERA_CONTINUATION_TESTING
    friend struct WarmWorkerTest;
#endif
public:
    explicit ClaudeChainCache(HistoryMetadataBudget* budget = nullptr);
    ~ClaudeChainCache();
    ClaudeChainCache(const ClaudeChainCache&) = delete;
    ClaudeChainCache& operator=(const ClaudeChainCache&) = delete;
    size_t usedBytes() const;
    ClaudeChainIndex& get(const std::string& key, bool* wasWarm = nullptr);
    ClaudeChainIndex* warm(const std::string& key, uint64_t token) {
        return budget_ && !retained(key) ? budget_->warmIndex(indexes_, key, token) : nullptr;
    }
    void finishWarm(const std::string& key, uint64_t token, bool keep);
    void discardFailedAdoption(const std::string& key) { indexes_.erase(key); }
    void pin(std::set<std::string> paths) { pinned_ = std::move(paths); }
    void beginRead() { transientPins_.clear(); }
    const std::set<std::string>& readPaths() const { return transientPins_; }
    void pending(std::set<std::string> paths) { pendingPins_ = std::move(paths); }
    void enforce(const std::string& key);
    size_t budgetFor(const std::string& key);
private:
    // The token permits a hint correction until a real read takes ownership.
    struct Cached { ClaudeChainIndex index; uint64_t touched = 0, warmToken = 0; };
    HistoryMetadataBudget* budget_ = nullptr;
    std::map<std::string, Cached> indexes_;
    uint64_t clock_ = 0;
    std::set<std::string> pinned_;
    std::set<std::string> transientPins_, pendingPins_;
    bool retained(const std::string& key) const {
        return pinned_.count(key) || transientPins_.count(key) || pendingPins_.count(key);
    }
};
}
