#pragma once
#include "Catalog.h"
#include "CodexReader.h"
#include "FileWakeups.h"
#include "SearchFold.h"
#include "WindowSession.h"
#include <condition_variable>
#include <deque>
#include <map>
#include <set>
#include <optional>
#include <mutex>
#include <thread>
#include <vector>
#include <atomic>

namespace tessera {
struct ReadTiming {
    using Clock = std::chrono::steady_clock;
    Clock::time_point queued{}, dispatched{};
    Clock::duration queue{}, run{}, index{};
    uint64_t slices = 0;
    void append(std::vector<std::string>& frames) const;
};
struct ReadJob {
    uint64_t client = 0; std::string request; bool automatic = false, control = false, urgent = false;
    std::chrono::steady_clock::time_point continuationDeadline{};
    uint64_t resumedBytes = 0;
    std::set<std::string> historyPins{};
    uint64_t progressSequence = 0;
    std::chrono::steady_clock::time_point lastProgress{};
    uint64_t observationToken = 0;
    std::optional<ReadTiming> timing{};
};
struct ReadResult {
    uint64_t client = 0;
    std::string id, thread, kind, liveCursor;
    std::string provider, sessionID;
    std::vector<std::string> frames;
    bool failed = false;
    bool pending = false, progressRequested = false;
    bool empty = false;
    bool requiresWindowAck = false, hasNewer = false;
    uint64_t windowVersion = 0;
    std::string code;
    std::string acknowledgedTransaction;
};
// One bounded persistent I/O lane. The socket/lease loop never waits on disk
// reads. Queued jobs and results count against the same outstanding budget.
class ReadWorker {
public:
    explicit ReadWorker(std::string epoch);
    ~ReadWorker();
    bool submit(ReadJob job);
    struct WarmTarget {
        std::string provider, path, sessionID;
        bool refined = false;
        std::string cacheKey() const { return provider == "pi" ? "pi:" + path : path; }
        bool sameFile(const WarmTarget& other) const { return provider == other.provider && path == other.path; }
    };
    void warm(uint64_t client, std::vector<WarmTarget> targets, bool recent);
#ifdef TESSERA_CONTINUATION_TESTING
    // Runs only in the separately compiled worker test driver.
    inline static std::function<void(JsonlContinuation&, const char*)> testSlice;
    inline static std::function<std::chrono::steady_clock::time_point()> testWarmNow;
    friend struct WarmWorkerTest;
#endif
    std::vector<ReadResult> take();
    std::vector<std::string> takeChanges();
    int notificationFD() const { return notifications_[0]; }
    void drainNotifications();
    void cancel(uint64_t client);
    void shutdown();
private:
    struct Cursor {
        uint64_t client = 0, position = 0, anchor = 0;
        std::string thread, identity, direction, providerCursor;
    };
    void run();
    uint64_t nextObservation();
    using Clock = std::chrono::steady_clock;
    static Clock::time_point warmNow();
    struct WarmInterest {
        std::set<std::string> sessions;
        size_t priority = 3;
        bool accepts(const std::string& session) const { return sessions.count("") || sessions.count(session); }
    };
    struct WarmCandidate {
        WarmTarget file;
        Clock::time_point expires;
        WarmInterest interest{};
        std::string confirmedSession{}, identity{};
        uint64_t token = 0, bytesRead = 0;
        bool done = false;
    };
    void reconcileWarm();
    void collectRecent();
    WarmCandidate* nextWarm();
    enum class WarmResult { yielded, finished, ineligible };
    WarmResult warmSlice(WarmCandidate& candidate, JsonlContinuation& io);
    std::vector<WarmCandidate> warm_; // Worker-owned. Started slots survive withdrawal until pass expiry.
    struct PeerHints {
        Clock::time_point expires{}, recentAt{};
        std::vector<WarmTarget> targets;
        std::optional<WarmTarget> recent;
    };
    std::map<uint64_t, PeerHints> peerHints_;
    Clock::time_point warmUntil_{};
    Clock::time_point recentInventory_{};
    std::vector<WarmTarget> recentFiles_;
    std::atomic_bool interruptWarm_{false};
    bool warmChanged_ = false, warmDispatched_ = false, needRecent_ = false;
    void notify();
    int notifications_[2] = {-1, -1};
    ReadResult execute(const ReadJob& job);
    std::string cursor(uint64_t client, const std::string& thread, const std::string& identity,
                       uint64_t position, uint64_t anchor, const std::string& direction,
                       const std::string& providerCursor = {});
    std::string epoch_;
    Catalog catalog_;
    FileWakeups wakeups_;
    std::vector<std::string> changes_;
    std::map<std::string, Cursor> cursors_;
    std::deque<std::string> cursorOrder_;
    // What one walk found, kept with each client's pages: a later refresh
    // for another client must not relabel a snapshot being paged.
    struct InventoryWalk {
        std::vector<Source> sources; std::string fallback, skipReason;
        size_t skipped = 0; bool incomplete = false;
    };
    struct Inventory { InventoryWalk walk; std::string generation; };
    std::map<uint64_t, Inventory> inventories_;
    // A transcript search in progress: the threads left to read, in the
    // client's order, and the read position in the current one. Each request
    // returns within one bounded read slice; the next continues here. A thread
    // is read to its oldest record unless the client caps its candidates or
    // reports it satisfied (the client matches exactly; the host cannot).
    struct Search {
        uint64_t client = 0;
        std::string request;
        search::Query query;
        std::vector<std::string> threads;
        std::set<std::string> satisfied;
        size_t next = 0, limit = SIZE_MAX, found = 0;
        // A prompt scan (`prompts.v1`): one thread's user records and Claude
        // slash commands, newest first, which the app classifies itself.
        bool prompts = false;
        // The thread being read: where its next page ends, and the Codex
        // file whose canonical header its first page checked.
        std::string identity, codexPath;
        std::optional<WindowAnchor> anchor;
        std::chrono::steady_clock::time_point expires{};
    };
    std::map<std::string, Search> searches_;
    InventoryWalk sharedInventory_;
    Clock::time_point inventoryCompleted_{};
    InventoryWalk inventory();
    std::mutex mutex_;
    std::condition_variable changed_;
    std::deque<ReadJob> jobs_;
    std::vector<ReadResult> results_;
    std::deque<uint64_t> cancellations_;
    size_t outstanding_ = 0;
    bool stopped_ = false;
    uint64_t activeClient_ = 0;
    uint64_t nextObservationToken_ = 0;
    std::atomic_bool cancelled_{false};
    CodexServer codex_;
    struct NativeState { CodexReader reader; std::string identity; };
    std::map<std::pair<uint64_t, std::string>, NativeState> native_;
    std::map<std::pair<uint64_t, std::string>, WindowSession> windows_;
    HistoryMetadataBudget historyBudget_;
    ClaudeChainCache claudeChains_{&historyBudget_};
    KimiHistoryCache kimiHistories_{&historyBudget_};
    CodexHistoryCache codexHistories_{&historyBudget_};
    struct NativeReplay { uint64_t client; CodexPage page; size_t bytes; };
    std::map<std::string, NativeReplay> nativeReplay_;
    std::deque<std::string> nativeReplayOrder_;
    size_t nativeReplayBytes_ = 0;
    struct Summary { std::string witness, revision, records; uint64_t modified = 0;
        std::chrono::steady_clock::time_point expires{}; };
    std::map<std::string, Summary> summaries_;
    std::deque<std::string> summaryOrder_;
    struct CodexPageMetadata {
        OpenCodeStore::CodexMetadata value;
        std::string issue, reason;
        std::chrono::steady_clock::time_point refreshed{};
    };
    std::map<std::string, CodexPageMetadata> codexPageMetadata_;
    std::deque<std::string> codexPageMetadataOrder_;
    std::thread thread_;
};
}
