#include "Json.h"
#include "LocalTransport.h"
#include "ReadWorker.h"
#include <cassert>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <poll.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

using namespace tessera;
namespace fs = std::filesystem;

namespace tessera {
// Inspect worker-confined state only while a dispatch gate is held or after shutdown.
struct WarmWorkerTest {
    static const ClaudeChainIndex* index(const ClaudeChainCache& chains, const std::string& key) {
        const auto found = chains.indexes_.find(key);
        return found == chains.indexes_.end() ? nullptr : &found->second.index;
    }
    static const ClaudeChainIndex* index(const ReadWorker& worker, const ReadWorker::WarmTarget& target) {
        return index(worker.claudeChains_, target.cacheKey());
    }
    static uint64_t scanned(const ClaudeChainIndex& index) { return index.position_; }
    static bool pending(const ReadWorker& worker, const ReadWorker::WarmTarget& target) {
        return worker.claudeChains_.pendingPins_.count(target.cacheKey()) != 0;
    }
    static size_t fullBudget(size_t rows) {
        size_t mib = 1;
        while (ClaudeChainIndex::compactCapacity(mib * 1024 * 1024) < rows) ++mib;
        return mib;
    }
    static CodexServer& ownChild(ReadWorker& worker, pid_t child) {
        auto& server = worker.codex_; server.process_ = child; return server;
    }
    static void endGrace(CodexServer& server) { server.terminateAt_ = std::chrono::steady_clock::time_point::min(); }
    static bool reaped(const CodexServer& server) { return server.process_ < 0; }
};
}

namespace {
// The socket loop stays live while this test-only worker is held at dispatch.
int heldService(const char* runtime) {
    Catalog::freezeProviderEnvironment();
    ReadWorker::testSlice = [](JsonlContinuation&, const char* phase) {
        if (std::string_view(phase) != "read") return;
        std::cout.put('R').flush();
        if (std::cin.get() != 'G') std::abort();
    };
    return runService(runtime, 30000, 30000, nullptr, std::getenv("EXPIRE_TEST_WINDOW") ? 0 : 30000);
}

struct Gate {
    std::mutex mutex;
    std::condition_variable changed;
    std::string stop;
    bool held = false;
    std::vector<std::string> events;
    std::vector<uint64_t> warmBytes;
    std::vector<uint64_t> warmTokens, startingBytes;
    uint64_t quantum = 1024 * 1024;
    void observe(JsonlContinuation& io, const char* phase) {
        std::unique_lock<std::mutex> lock(mutex);
        if (std::string_view(phase) == "idle" && stop != phase) return;
        io.testSliceDeadline(false);
        if (std::string_view(phase) == "warm") {
            io.testWarmSliceBytes(quantum); warmTokens.push_back(io.observationToken()); startingBytes.push_back(io.bytesRead());
        }
        events.emplace_back(phase);
        if (events.back() == "yielded" || events.back() == "finished") warmBytes.push_back(io.bytesRead());
        if (stop == phase) {
            stop.clear(); held = true; changed.notify_all();
            assert(changed.wait_for(lock, std::chrono::seconds(10), [&] { return !held; }));
        }
    }
    void arm(const std::string& phase) { std::lock_guard<std::mutex> lock(mutex); stop = phase; }
    void wait() {
        std::unique_lock<std::mutex> lock(mutex);
        if (!changed.wait_for(lock, std::chrono::seconds(5), [&] { return held; })) {
            std::cerr << "Waiting for " << stop << ", dispatch events " << events.size();
            if (!events.empty()) std::cerr << ", last " << events.back();
            if (!warmBytes.empty()) std::cerr << ", warm bytes " << warmBytes.back();
            std::cerr << '\n'; std::abort();
        }
    }
    size_t release() {
        std::lock_guard<std::mutex> lock(mutex);
        held = false; changed.notify_all(); return events.size();
    }
};

using Target = ReadWorker::WarmTarget;

void writeRows(const Target& target, int first, int end, char text = 'a') {
    fs::create_directories(fs::path(target.path).parent_path());
    std::ofstream file(target.path, first ? std::ios::app : std::ios::trunc);
    if (!first && target.provider == "pi")
        file << R"({"type":"session","version":1,"id":)" << json::quote(target.sessionID) << R"(,"cwd":"/fixture"})" << '\n';
    const std::string padding(32768, 'x');
    for (int i = first; i < end; ++i) {
        const auto id = std::to_string(i);
        const auto parent = i ? json::quote(std::to_string(i - 1)) : "null";
        file << "{\"padding\":\"" << padding << "\",";
        if (target.provider == "pi") {
            file << R"("type":"message","id":")" << id << R"(","message":{"role":"user","content":")" << text << id << "\"}}";
        } else {
            // The last authored node forks before its immediate predecessor.
            file << R"("type":"user","uuid":")" << id << R"(","parentUuid":)" << (i == 79 ? "\"77\"" : parent)
                 << R"(,"message":{"role":"user","content":")" << text << id << "\"}}";
        }
        file << '\n';
    }
    assert(file.good());
}

ReadResult one(ReadWorker& worker, bool failure = false) {
    for (;;) {
        pollfd fd{worker.notificationFD(), POLLIN, 0};
        assert(::poll(&fd, 1, 10000) > 0);
        worker.drainNotifications();
        auto results = worker.take();
        if (results.empty()) continue;
        assert(results.size() == 1 && results.front().failed == failure);
        return std::move(results.front());
    }
}
std::string resolve(ReadWorker& worker, const Target& target) {
    json::Object job; job.string("kind", "resolve"); job.string("id", "resolve");
    job.string("provider", target.provider); job.string("transcriptRef", target.path);
    assert(worker.submit({1, job.finish()}));
    return one(worker).thread;
}
void submitPage(ReadWorker& worker, const std::string& thread) {
    json::Object page; page.string("kind", "window.read"); page.string("id", "page"); page.string("thread", thread);
    page.string("operation", "bootstrap"); page.number("windowVersion", 0);
    ReadJob job{1, page.finish()}; job.timing.emplace();
    assert(worker.submit(std::move(job)));
}
struct Page {
    std::vector<std::string> rows;
    int64_t bytes = 0;
};
Page readPage(ReadWorker& worker, bool older = false) {
    const auto result = one(worker);
    assert(result.requiresWindowAck);
    Page page; simdjson::dom::parser parser;
    for (const auto& raw : result.frames) {
        const auto frame = parser.parse(raw).value();
        const auto kind = json::text(frame, "kind");
        if (kind == "page.record") {
            json::Object row; row.number("order", json::integer(frame, "order")); row.number("revision", json::integer(frame, "revision"));
            row.number("offset", json::integer(frame, "sourceOffset")); row.string("disposition", json::text(frame, "disposition"));
            row.raw("record", simdjson::minify(json::get(frame, "record"))); page.rows.push_back(row.finish());
        } else if (kind == "page.end") {
            const auto window = json::get(frame, "window");
            assert(json::boolean(window, "hasOlder") == older && !json::boolean(window, "hasNewer"));
            page.bytes = json::integer(frame, "bytesRead");
            const auto timing = json::get(frame, "timing");
            assert(json::integer(timing, "slices") > 0 && json::integer(timing, "indexMs") <= json::integer(timing, "runMs"));
        }
    }
    assert(!page.rows.empty() && page.bytes > 0);
    return page;
}
Page cold(const Target& target) {
    ReadWorker worker("cold");
    submitPage(worker, resolve(worker, target));
    return readPage(worker);
}

void reuse(const Target& target, const std::string& mutation, const Target* different = nullptr) {
    writeRows(target, 0, 80);
    const bool compaction = mutation == "compaction";
    if (compaction) {
        std::ofstream file(target.path, std::ios::app);
        file << R"({"type":"system","subtype":"compact_boundary","uuid":"boundary","parentUuid":null,"logicalParentUuid":"79","content":"Conversation compacted"})" << '\n'
             << R"({"type":"user","uuid":"summary","parentUuid":"boundary","isCompactSummary":true,"message":{"role":"user","content":"summary"}})" << '\n'
             << R"({"type":"user","uuid":"latest","parentUuid":"summary","message":{"role":"user","content":"latest"}})" << '\n'
             << R"({"type":"user","uuid":"side","parentUuid":"0","isSidechain":true,"message":{"role":"user","content":"side"}})" << '\n';
    }
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("warm");
    const auto thread = resolve(worker, target);
    const auto other = different ? resolve(worker, *different) : std::string();
    // Interrupt at a committed prefix, with multiple slices still to run.
    gate.arm(compaction ? "finished" : "yielded");
    worker.warm(2, {target}, false); gate.wait();
    assert(gate.warmBytes.back() > 0 && (compaction || gate.warmBytes.back() <= 1024 * 1024));
    if (mutation == "append") writeRows(target, 80, 83, 'b');
    if (mutation == "rewrite") writeRows(target, 0, 80, 'b');
    if (mutation == "rotate") { fs::rename(target.path, target.path + ".old"); writeRows(target, 0, 80, 'c'); }
    if (mutation == "withdraw") worker.warm(2, {}, false);
    if (mutation == "disconnect") worker.cancel(2);
    if (mutation == "replace") worker.warm(2, {*different}, false);
    if (mutation == "shared") {
        auto same = target; same.sessionID.clear(); worker.warm(3, {same}, false);
        worker.cancel(2);
    }
    const bool unrelated = mutation == "different";
    submitPage(worker, unrelated ? other : thread);
    const auto next = gate.release();
    auto actual = readPage(worker);
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        assert(gate.events.at(next) == "read");
    }
    if (unrelated) {
        assert(actual.rows == cold(*different).rows);
        submitPage(worker, thread); actual = readPage(worker);
    }
    worker.shutdown();
    const auto expected = cold(target);
    assert(actual.rows == expected.rows);
    if (compaction) {
        assert(actual.rows.size() == 82);
        assert(actual.rows[78].find(R"("text":"a79")") != std::string::npos);
        assert(actual.rows[79].find("boundary") != std::string::npos);
        assert(actual.rows[80].find(R"("text":"summary")") != std::string::npos);
        assert(actual.rows.back().find(R"("text":"latest")") != std::string::npos);
    }
    if (mutation == "same" || mutation == "shared" || mutation == "different" || mutation == "append" || compaction) {
        if (actual.bytes + 64 * 1024 >= expected.bytes)
            std::cerr << "Read bytes after warm " << actual.bytes << ", cold " << expected.bytes << '\n';
        assert(actual.bytes + 64 * 1024 < expected.bytes);
    }
    if (mutation == "withdraw" || mutation == "disconnect" || mutation == "replace")
        assert(actual.bytes == expected.bytes);
    ReadWorker::testSlice = {};
}

void recentOnly(const Target& target) {
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    Catalog::testInventoryWalks = CodexServer::testStarts = CodexServer::testSupervisions = 0;
    ReadWorker worker("recent");
    worker.warm(1, {}, true);
    resolve(worker, target); // An explicit resolve never populates the inventory snapshot.
    worker.warm(1, {}, true);
    // A missing eligible hint probes only its own file. Unsupported hints never dispatch.
    auto missing = target; missing.path += ".missing.jsonl";
    gate.arm("finished"); worker.warm(2, {{"codex", target.path, ""}, missing}, false); gate.wait();
    assert(gate.warmTokens.size() == 1 && gate.warmBytes.back() == 0);
    assert(Catalog::testInventoryWalks == 0 && CodexServer::testStarts == 0 && CodexServer::testSupervisions == 0);
    gate.release();
    assert(worker.submit({1, R"({"kind":"inventory","id":"inventory","limit":1})"}));
    assert(one(worker).kind == "inventory");
    const auto starts = CodexServer::testStarts;
    assert(Catalog::testInventoryWalks == 1 && starts > 0);
    gate.arm("finished"); worker.warm(2, {}, true); gate.wait();
    assert(gate.warmBytes.back() > 0);
    assert(Catalog::testInventoryWalks == 1 && CodexServer::testStarts == starts && CodexServer::testSupervisions == 0);
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

void interrupt(const Target& target, const Target& selected, bool oversized) {
    writeRows(target, 0, 80);
    if (oversized) {
        std::ofstream file(target.path, std::ios::trunc);
        file << R"({"type":"user","uuid":"giant","parentUuid":null,"padding":")" << std::string(5 * 1024 * 1024, 'x')
             << R"(","message":{"role":"user","content":"value"}})" << '\n'
             << R"({"type":"user","uuid":"selected","parentUuid":null,"message":{"role":"user","content":"selected branch"}})" << '\n';
    }
    Gate gate; bool proveDecoderSlots = false;
    if (oversized) gate.quantum = 2 * 1024 * 1024;
    ReadWorker::testSlice = [&](auto& io, const char* phase) {
        if (oversized && std::string_view(phase) == "yielded" && gate.warmBytes.empty())
            assert(io.testPendingRecord());
        gate.observe(io, phase);
        if (proveDecoderSlots && std::string_view(phase) == "read") {
            std::vector<JsonlContinuation::Record*> held;
            for (int n = 0; n < 4; ++n) {
                JsonlContinuation::Record record(false); record.source.path = "held-" + std::to_string(n);
                held.push_back(&io.retain(std::move(record)));
            }
            for (auto* record : held) record->complete = true;
            proveDecoderSlots = false;
        }
    };
    ReadWorker worker("interrupt");
    const auto thread = resolve(worker, selected);
    gate.arm(oversized ? "yielded" : "prefix");
    worker.warm(1, {target}, false); gate.wait();
    proveDecoderSlots = oversized;
    if (oversized) gate.arm("finished");
    submitPage(worker, thread);
    const auto next = gate.release();
    const auto page = readPage(worker);
    if (oversized) {
        gate.wait();
        assert(gate.warmBytes.back() > fs::file_size(target.path));
        gate.release();
        submitPage(worker, resolve(worker, target));
        const auto large = readPage(worker);
        const auto expected = cold(target);
        assert(large.rows == expected.rows);
        if (large.bytes + 1024 * 1024 >= expected.bytes)
            std::cerr << "Streaming bytes warm " << gate.warmBytes.back() << ", read " << large.bytes << ", cold " << expected.bytes << '\n';
        assert(large.bytes + 1024 * 1024 < expected.bytes);
    }
    worker.shutdown();
    assert(gate.events.at(next) == (oversized ? "read" : "yielded"));
    if (!oversized) assert(gate.events.at(next + 1) == "read");
    assert(page.rows == cold(selected).rows);
    ReadWorker::testSlice = {};
}

void refinement(const Target& first, const Target& selected) {
    writeRows(first, 0, 80); writeRows(selected, 0, 80);
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("order");
    gate.arm("yielded");
    worker.warm(1, {first}, false); gate.wait();
    const auto token = gate.warmTokens.front();
    gate.arm("finished"); worker.warm(1, {selected, first}, false);
    gate.release(); gate.wait();
    assert(gate.warmTokens.back() != token);
    // The replacement warmed the selected file to its boundary.
    gate.release();
    submitPage(worker, resolve(worker, selected));
    const auto page = readPage(worker);
    worker.shutdown();
    const auto expected = cold(selected);
    assert(page.rows == expected.rows && page.bytes + 1024 * 1024 < expected.bytes);
    ReadWorker::testSlice = {};
}

void hardLinks(const Target& pi, const Target& second) {
    auto alias = pi; alias.path = fs::path(pi.path).parent_path() / "link.jsonl";
    fs::create_hard_link(pi.path, alias.path);
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("links");
    gate.arm("idle"); worker.warm(1, {}, true); gate.wait();
    auto wrong = pi; wrong.sessionID += "-wrong";
    worker.warm(1, {wrong, second}, false); worker.warm(2, {alias}, false);
    gate.arm("idle"); gate.release(); gate.wait();
    const auto* first = WarmWorkerTest::index(worker, pi);
    const auto* distinct = WarmWorkerTest::index(worker, second);
    assert(!first);
    assert(distinct && WarmWorkerTest::scanned(*distinct) == fs::file_size(second.path));
    assert(!WarmWorkerTest::index(worker, alias));
    assert(std::count(gate.warmBytes.begin(), gate.warmBytes.end(), 0) == 2);
    gate.release(); submitPage(worker, resolve(worker, alias)); const auto page = readPage(worker);
    worker.shutdown(); ReadWorker::testSlice = {};
    assert(page.rows == cold(pi).rows);
    fs::remove(alias.path);
}

void adoptionAccounting(const Target& target) {
    HistoryMetadataBudget budget;
    ClaudeChainCache chains(&budget);
    KimiHistoryCache kimi(&budget);
    const auto empty = budget.accountedBytes();
    auto* index = chains.warm("adopted", 1); assert(index);
    JsonlContinuation io; std::atomic_bool interrupt{false};
    {
        JsonlContinuation::Scope scope(io);
        io.beginWarm(1, interrupt, JsonlContinuation::Clock::time_point::max()); io.testSliceDeadline(false);
        JsonlReader reader(target.path, target.provider);
        index->refresh(reader, {}, HistoryMetadataBudget::warmIndexBudget);
    }
    const auto used = budget.accountedBytes();
    assert(used >= empty + index->bytes());
    chains.finishWarm("adopted", 1, true);
    assert(budget.accountedBytes() == used && !budget.discardWarm());
    size_t pressure = HistoryMetadataBudget::indexLimit;
    budget.registerFamily(&pressure, [&] { return pressure; });
    kimi.get("real"); (void)kimi.budgetFor("real");
    assert(WarmWorkerTest::index(chains, "adopted") == index);
    budget.unregisterFamily(&pressure);
    assert(chains.budgetFor("adopted") == HistoryMetadataBudget::indexLimit);
    for (int n = 0; n < 24; ++n) { chains.beginRead(); chains.get("other-" + std::to_string(n)); }
    assert(!WarmWorkerTest::index(chains, "adopted"));
}

void failedAdoption(Target pi) {
    writeRows(pi, 0, 80);
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("adoption");
    const auto thread = resolve(worker, pi);
    gate.arm("yielded"); worker.warm(1, {pi}, false); gate.wait();
    assert(WarmWorkerTest::index(worker, pi));
    fs::rename(pi.path, pi.path + ".adoption");
    pi.sessionID = "rotated"; writeRows(pi, 0, 80);
    submitPage(worker, thread); gate.arm("warm"); gate.release();
    assert(one(worker, true).code == "piIdentityConflict");
    gate.wait(); assert(!WarmWorkerTest::index(worker, pi));
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

void yieldedAdoption(const Target& target) {
    Gate gate; bool yieldNextRead = false;
    ReadWorker::testSlice = [&](auto& io, const char* phase) {
        gate.observe(io, phase);
        if (std::string_view(phase) == "read" && yieldNextRead) { yieldNextRead = false; io.testSliceDeadline(true); }
    };
    ReadWorker worker("yielded-adoption");
    const auto thread = resolve(worker, target);
    gate.arm("yielded"); worker.warm(1, {target}, false); gate.wait();
    const auto* prefix = WarmWorkerTest::index(worker, target); assert(prefix);
    yieldNextRead = true; gate.arm("read"); submitPage(worker, thread); gate.release(); gate.wait();
    gate.arm("read"); gate.release(); gate.wait();
    assert(WarmWorkerTest::pending(worker, target) && WarmWorkerTest::index(worker, target) == prefix);
    worker.warm(1, {}, false); gate.release(); const auto page = readPage(worker);
    worker.shutdown(); ReadWorker::testSlice = {};
    assert(page.rows == cold(target).rows);
}

void explicitBeforeRecent(const Target& cached, const Target& a, const Target& b) {
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("priority");
    assert(worker.submit({1, R"({"kind":"inventory","id":"inventory","limit":1})"}));
    assert(one(worker).kind == "inventory");
    writeRows(a, 0, 80); writeRows(b, 0, 80);
    gate.arm("idle"); gate.wait();
    worker.warm(1, {}, true); worker.warm(2, {a, b}, false);
    gate.arm("idle"); gate.release(); gate.wait();
    assert(!WarmWorkerTest::index(worker, cached) && WarmWorkerTest::index(worker, a) && WarmWorkerTest::index(worker, b));
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

volatile sig_atomic_t signalWriter = -1;
void noteTerm(int) { const char value = 'T'; (void)::write(signalWriter, &value, 1); }

void terminationWithDemand(const Target& claude, const Target& pi) {
    int signals[2], lifetime[2]; assert(!::pipe(signals) && !::pipe(lifetime));
    const auto child = ::fork(); assert(child >= 0);
    if (!child) {
        ::close(signals[0]); ::close(lifetime[1]); signalWriter = signals[1];
        if (::setpgid(0, 0) || ::signal(SIGTERM, noteTerm) == SIG_ERR || ::write(signals[1], "R", 1) != 1) _exit(1);
        char byte; while (::read(lifetime[0], &byte, 1) < 0 && errno == EINTR) {}
        _exit(0);
    }
    ::close(signals[1]); ::close(lifetime[0]);
    auto childEvent = [&](int expected) {
        pollfd ready{signals[0], POLLIN, 0}; assert(::poll(&ready, 1, 5000) > 0);
        char value = 0; const auto bytes = ::read(signals[0], &value, 1);
        assert(expected ? bytes == 1 && value == expected : bytes == 0);
    };
    childEvent('R');
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("termination");
    const auto a = resolve(worker, claude), b = resolve(worker, pi);
    gate.arm("idle"); gate.wait();
    auto& server = WarmWorkerTest::ownChild(worker, child);
    CodexServer::terminationGrace = std::chrono::hours(1);
    CodexServer::testIdleSample = [&] {
        // Demand arrives while the idle sample is detecting the violation.
        for (int n = 0; n < 4; ++n) {
            json::Object req; req.string("kind", "window.read"); req.string("id", "page");
            req.string("thread", n % 2 ? b : a); req.string("operation", "bootstrap"); req.number("windowVersion", 0);
            assert(worker.submit({uint64_t(10 + n), req.finish()}));
        }
        throw std::runtime_error("codexMemoryBudgetExceeded");
    };
    gate.arm("read"); gate.release(); gate.wait();
    childEvent('T'); // The signalled group is still alive during the first admitted read.
    assert(!WarmWorkerTest::reaped(server));
    WarmWorkerTest::endGrace(server);
    gate.arm("read"); gate.release(); gate.wait();
    childEvent(0); // KILL at the next dispatch, with two more reads queued.
    if (!WarmWorkerTest::reaped(server)) {
        siginfo_t exited{};
        assert(!::waitid(P_PID, child, &exited, WEXITED | WNOWAIT) && exited.si_pid == child);
    }
    assert(one(worker).requiresWindowAck);
    gate.arm("read"); gate.release(); gate.wait();
    assert(one(worker).requiresWindowAck);
    assert(WarmWorkerTest::reaped(server));
    gate.arm("read"); gate.release(); gate.wait();
    assert(one(worker).requiresWindowAck);
    gate.release(); assert(one(worker).requiresWindowAck);
    worker.shutdown(); CodexServer::testIdleSample = {}; CodexServer::terminationGrace = std::chrono::milliseconds(250);
    ReadWorker::testSlice = {}; ::close(signals[0]); ::close(lifetime[1]);
}

void protectedIndexes(const Target& target) {
    HistoryMetadataBudget budget;
    ClaudeChainCache chains(&budget); KimiHistoryCache kimi(&budget);
    auto& window = chains.get("window");
    JsonlReader reader(target.path, target.provider);
    window.refresh(reader, {});
    const auto generation = window.generation();
    chains.beginRead(); chains.pin({"window"}); chains.pending({"yielded"});
    assert(!chains.warm("window", 1) && !chains.warm("yielded", 1));

    auto* spare = chains.warm("spare", 2); assert(spare);
    JsonlContinuation io; std::atomic_bool interrupt{false};
    {
        JsonlContinuation::Scope scope(io);
        io.beginWarm(2, interrupt, JsonlContinuation::Clock::time_point::max()); io.testSliceDeadline(false);
        JsonlReader scan(target.path, target.provider);
        spare->refresh(scan, {}, HistoryMetadataBudget::warmIndexBudget);
        assert(!spare->generation().empty() && spare->size() == 0);
    }
    size_t pressure = HistoryMetadataBudget::indexLimit;
    budget.registerFamily(&pressure, [&] { return pressure; });
    kimi.get("real"); (void)kimi.budgetFor("real");
    pressure = 0;
    assert(chains.warm("spare", 2)->generation().empty());
    assert(chains.get("window").generation() == generation);
    for (int i = 0; i < 24; ++i) chains.get("idle-" + std::to_string(i));
    chains.beginRead();
    assert(!chains.warm("full-cache", 3));
}

void expiredOwner(const Target& target, bool complete, bool mismatch) {
    Gate gate;
    std::atomic_int seconds{0};
    const auto origin = JsonlContinuation::Clock::now() + std::chrono::hours(1);
    ReadWorker::testWarmNow = [&] { return origin + std::chrono::seconds(seconds.load()); };
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("expiry");
    const auto thread = resolve(worker, target);
    gate.arm(complete ? "finished" : "yielded"); worker.warm(2, {target}, false); gate.wait();
    const auto* index = WarmWorkerTest::index(worker, target);
    assert(index && WarmWorkerTest::scanned(*index) > 0);
    assert((WarmWorkerTest::scanned(*index) == fs::file_size(target.path)) == complete);
    if (mismatch) {
        seconds = 19; auto wrong = target; wrong.sessionID += "-other";
        worker.warm(2, {wrong}, false);
    }
    // A refinement can arrive before the deadline while the worker observes it after expiry.
    seconds = 60; gate.arm("read"); submitPage(worker, thread); gate.release(); gate.wait();
    assert((WarmWorkerTest::index(worker, target) != nullptr) == !mismatch);
    gate.release(); const auto page = readPage(worker); worker.shutdown();
    const auto expected = cold(target);
    assert(page.rows == expected.rows);
    if (mismatch) assert(page.bytes == expected.bytes);
    else assert(page.bytes + 64 * 1024 < expected.bytes);
    ReadWorker::testSlice = {}; ReadWorker::testWarmNow = {};
}

int syntheticExpiry(const fs::path& path) {
    const Target target{"claude", path, "synthetic"};
    Gate gate; gate.quantum = JsonlContinuation::warmSlice;
    std::atomic_int seconds{0};
    const auto origin = JsonlContinuation::Clock::now() + std::chrono::hours(1);
    ReadWorker::testWarmNow = [&] { return origin + std::chrono::seconds(seconds.load()); };
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("synthetic");
    gate.arm("finished"); worker.warm(1, {target}, false); gate.wait();
    const auto* index = WarmWorkerTest::index(worker, target);
    const auto fileBytes = fs::file_size(path);
    assert(index && WarmWorkerTest::scanned(*index) == fileBytes);
    const auto retained = index->bytes();
    gate.arm("idle"); gate.release(); gate.wait();
    seconds = 60; gate.release();
    submitPage(worker, resolve(worker, target)); const auto page = readPage(worker, true);
    assert(page.rows.back().find("synthetic 000059999") != std::string::npos);
    assert(page.bytes < static_cast<int64_t>(fileBytes / 16));
    worker.shutdown(); ReadWorker::testSlice = {}; ReadWorker::testWarmNow = {};
    const auto canonicalBytes = WarmWorkerTest::index(worker, target)->bytes();
    std::cout << "sourceBytes=" << fileBytes << " warmIndexBytes=" << retained
              << " canonicalIndexBytes=" << canonicalBytes << " minimumWholeMiB=" << WarmWorkerTest::fullBudget(60000)
              << " foregroundBytesAt60s=" << page.bytes << '\n';
    return 0;
}

void passLimits(const Target& first, const Target& second, const Target& third) {
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("pass");
    // The second nomination has not started and can still be replaced.
    gate.arm("yielded"); worker.warm(1, {first, third}, false); gate.wait();
    const auto token = gate.warmTokens.back(), debit = gate.warmBytes.back();
    assert(debit > 0);
    gate.arm("idle"); worker.warm(1, {}, false); gate.release(); gate.wait();
    gate.arm("warm"); worker.warm(1, {first, second}, false); gate.release(); gate.wait();
    assert(gate.warmTokens.back() == token && gate.startingBytes.back() == debit);
    gate.arm("finished"); gate.release(); gate.wait(); // First file.
    assert(gate.warmTokens.back() == token);
    gate.arm("finished"); gate.release(); gate.wait(); // Second file.
    assert(gate.warmTokens.back() != token);
    const auto dispatches = gate.warmTokens.size();
    gate.arm("idle"); worker.warm(1, {third}, false); gate.release(); gate.wait();
    assert(gate.warmTokens.size() == dispatches);
    gate.arm("idle"); worker.cancel(1); worker.warm(2, {third}, false); gate.release(); gate.wait();
    assert(gate.warmTokens.size() == dispatches);
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

void piRefinement(Target target, bool rotate) {
    writeRows(target, 0, 80);
    auto first = target;
    if (!rotate) first.sessionID = "mismatched";
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("pi-refinement");
    gate.arm("finished"); worker.warm(1, {first}, false); gate.wait();
    const auto token = gate.warmTokens.back(), debit = gate.warmBytes.back();
    if (rotate) {
        auto wildcard = target; wildcard.sessionID.clear();
        auto future = target; future.sessionID = "replacement";
        // The new ID is already nominated, and another peer keeps the old ID.
        gate.arm("idle"); worker.warm(2, {wildcard}, false);
        worker.warm(3, {target}, false); worker.warm(4, {future}, false); gate.release(); gate.wait();
        fs::rename(target.path, target.path + ".previous");
        target.sessionID = "replacement"; writeRows(target, 0, 80, 'b');
    } else assert(debit <= 65536);
    const auto slices = gate.warmTokens.size();
    const auto beforeRefinement = gate.warmBytes.back();
    gate.arm("finished"); worker.warm(1, {target}, false); gate.release(); gate.wait();
    assert(gate.warmTokens.size() > slices && gate.warmTokens.back() == token &&
        gate.startingBytes.at(slices) == beforeRefinement && beforeRefinement >= debit);
    gate.release();
    submitPage(worker, resolve(worker, target)); const auto actual = readPage(worker);
    worker.shutdown();
    const auto expected = cold(target);
    assert(actual.rows == expected.rows && actual.bytes + 1024 * 1024 < expected.bytes);
    ReadWorker::testSlice = {};
}

void largePiHeader(Target target) {
    target.path = fs::path(target.path).parent_path() / "large-header.jsonl";
    std::ofstream(target.path) << R"({"type":"session","version":1,"id":)" << json::quote(target.sessionID)
        << R"(,"padding":")" << std::string(5 * 1024 * 1024, 'p') << R"("})" << '\n';
    writeRows(target, 1, 81);
    Gate gate; gate.quantum = JsonlContinuation::warmSlice;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("pi-header");
    gate.arm("finished"); worker.warm(1, {target}, false); gate.wait();
    const auto* index = WarmWorkerTest::index(worker, target);
    assert(index && WarmWorkerTest::scanned(*index) == fs::file_size(target.path));
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

void budgetStop(Target target) {
    target.path = fs::path(target.path).parent_path() / "budget.jsonl"; target.sessionID = "budget";
    {
        std::ofstream file(target.path);
        for (size_t i = 0; i < 80000; ++i)
            file << R"({"type":"user","uuid":")" << i << R"(","message":{"role":"user","content":"counted"}})" << '\n';
    }
    Gate gate; gate.quantum = JsonlContinuation::warmSlice;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("budget-stop");
    gate.arm("finished"); worker.warm(1, {target}, false); gate.wait();
    const auto* index = WarmWorkerTest::index(worker, target);
    assert(index && WarmWorkerTest::scanned(*index) > fs::file_size(target.path) / 2 &&
        WarmWorkerTest::scanned(*index) < fs::file_size(target.path));
    gate.arm("idle"); worker.warm(1, {}, false); gate.release(); gate.wait();
    assert(WarmWorkerTest::index(worker, target) == index);
    gate.release(); worker.shutdown(); ReadWorker::testSlice = {};
}

// A file replaced between warm slices starts over; appends extend the same
// prefix (an active transcript must not rescan from byte zero each slice).
// In-place rewrites that keep the boundary bytes rely on the same append-only
// assumption every cached index makes.
void rewriteDuringWarm(Target target) {
    target.path = fs::path(target.path).parent_path() / "edited.jsonl"; target.sessionID = "edited";
    const auto write = [&](const fs::path& path, bool sidechain) {
        std::ofstream file(path);
        file << R"({"type":"user","uuid":"old","parentUuid":null,"message":{"role":"user","content":"old leaf"}})" << '\n';
        file << R"({"type":"user","uuid":"new","parentUuid":null,"isSidechain":)" << (sidechain ? "true " : "false")
             << R"(,"message":{"role":"user","content":"new leaf"}})" << '\n';
        const std::string padding(32768, 'x');
        for (int i = 0; i < 80; ++i) file << R"({"type":"queue-operation","padding":")" << padding << "\"}\n";
    };
    write(target.path, true);
    Gate gate;
    ReadWorker::testSlice = [&](auto& io, const char* phase) { gate.observe(io, phase); };
    ReadWorker worker("edited");
    gate.arm("yielded"); worker.warm(1, {target}, false); gate.wait();
    const auto* prefix = WarmWorkerTest::index(worker, target);
    assert(prefix && WarmWorkerTest::scanned(*prefix) > 65536);
    const auto scannedBefore = WarmWorkerTest::scanned(*prefix);
    // Growth between slices: the next slice continues from where it stopped.
    { std::ofstream file(target.path, std::ios::app); file << "{\"type\":\"queue-operation\"}\n"; }
    gate.arm("yielded"); gate.release(); gate.wait();
    const auto* grown = WarmWorkerTest::index(worker, target);
    assert(grown == prefix && WarmWorkerTest::scanned(*grown) > scannedBefore);
    const auto previous = grown->generation();
    // Replacement (a new file at the same path) between slices: start over.
    const auto replacement = fs::path(target.path).parent_path() / "edited.replacement";
    write(replacement, false); fs::rename(replacement, target.path);
    gate.arm("finished"); gate.release(); gate.wait();
    assert(WarmWorkerTest::index(worker, target)->generation() != previous);
    gate.release(); submitPage(worker, resolve(worker, target)); const auto page = readPage(worker);
    worker.shutdown(); ReadWorker::testSlice = {};
    assert(page.rows == cold(target).rows);
    assert(page.rows.front().find(R"("text":"new leaf")") != std::string::npos);
    for (const auto& row : page.rows) assert(row.find(R"("text":"old leaf")") == std::string::npos);
}

void budgets() {
    ReadTiming timing; timing.slices = 3; timing.queue = std::chrono::milliseconds(12);
    timing.run = std::chrono::milliseconds(184); timing.index = std::chrono::milliseconds(153);
    for (size_t frames : {1, 4}) {
        std::vector<std::string> values(frames, std::string(65536, 'x')); values.back().back() = '}';
        const auto before = values; timing.append(values); assert(values == before);
    }
    // Here the end frame itself has space, but the aggregate has only one byte.
    std::vector<std::string> full(5, std::string(65535, 'x')); full.back() = "{}";
    auto before = full; timing.append(full); assert(full == before);
    std::vector<std::string> room{R"({"kind":"page.end"})"}; timing.append(room);
    simdjson::dom::parser parser;
    const auto fields = json::get(parser.parse(room.back()).value(), "timing");
    assert(json::integer(fields, "slices") == 3 && json::integer(fields, "queueMs") == 12 &&
           json::integer(fields, "indexMs") == 153 && json::integer(fields, "runMs") == 184);
    JsonlContinuation io;
    std::atomic_bool interrupt{false};
    io.beginWarm(1, interrupt, JsonlContinuation::Clock::time_point::max(), JsonlContinuation::warmPassBytes - 65536);
    io.check(65536, true); io.charge(65536);
    try { io.check(1, true); assert(false); } catch (const std::runtime_error& e) { assert(std::string_view(e.what()) == "warmLimit"); }
    io.beginWarm(1, interrupt, JsonlContinuation::Clock::time_point::max());
    io.check(JsonlContinuation::warmSlice, false); io.charge(JsonlContinuation::warmSlice);
    try { io.check(1, true); assert(false); } catch (const std::runtime_error& e) { assert(std::string_view(e.what()) == "readPending"); }
    io.beginWarm(1, interrupt, JsonlContinuation::Clock::time_point{});
    try { io.check(0, false); assert(false); } catch (const std::runtime_error& e) { assert(std::string_view(e.what()) == "warmLimit"); }
    HistoryMetadataBudget budget;
    struct Cached { int index = 0; uint64_t warmToken = 0; };
    std::map<std::string, Cached> spare;
    auto* first = budget.warmIndex(spare, "first", 1); assert(first);
    assert(budget.warmIndex(spare, "first", 1) == first);
    assert(budget.warmIndex(spare, "second", 3));
    assert(!budget.warmIndex(spare, "third", 4));
    assert(budget.adopt(first)); assert(budget.discardWarm());
    assert(spare.count("first") && !spare.count("second"));
    size_t pressure = HistoryMetadataBudget::totalLimit;
    budget.registerFamily(&pressure, [&] { return pressure; });
    assert(!budget.warmRoom() && !budget.warmIndex(spare, "second", 3));
    KimiHistoryCache real(&budget); real.get("reader"); (void)real.budgetFor("reader");
    assert(spare.size() == 1 && spare.count("first"));
    struct Counted {
        struct Index { size_t bytes() const { assert(false); return 0; } } index;
    };
    std::map<std::string, Counted> ordinary{{"active", {}}};
    budget.reclaimFor(ordinary, "active"); // An empty speculative budget never queries the demand index.
}

void shortReadDebit(const fs::path& path) {
    std::ofstream(path) << std::string(8192, ' ') << '\n';
    JsonlContinuation io;
    std::atomic_bool interrupt{false};
    JsonlContinuation::Scope scope(io);
    io.beginWarm(1, interrupt, JsonlContinuation::Clock::time_point::max());
    JsonlReader reader(path, "claude", -1, [&] { assert(::truncate(path.c_str(), 7) == 0); return false; });
    try { reader.firstRecord(); assert(false); }
    catch (const std::runtime_error& error) { assert(std::string_view(error.what()) == "sourceChanged"); }
    assert(io.bytesRead() == 7);
}

} // namespace

int main(int argc, char** argv) {
    if (argc == 3 && std::string_view(argv[1]) == "expiry") return syntheticExpiry(argv[2]);
    if (argc >= 4 && std::string_view(argv[1]) == "serve") return heldService(argv[3]);
    char temp[] = "/tmp/tessera-warm-tests-XXXXXX";
    const auto* directory = ::mkdtemp(temp); assert(directory);
    const fs::path root = fs::canonical(directory);
    for (auto env : {"CLAUDE_CONFIG_DIR", "CODEX_HOME", "PI_CODING_AGENT_DIR", "KIMI_CODE_HOME", "XDG_DATA_HOME"})
        assert(::setenv(env, (root / env).c_str(), 1) == 0);
    assert(::setenv("PATH", root.c_str(), 1) == 0);
    const auto claudeID = "00000000-0000-4000-8000-000000000002";
    const Target claude{"claude", root / "CLAUDE_CONFIG_DIR/projects/p" / (std::string(claudeID) + ".jsonl"), claudeID};
    const Target other{"claude", root / "CLAUDE_CONFIG_DIR/projects/p/other.jsonl", "other"};
    const Target pi{"pi", root / "PI_CODING_AGENT_DIR/sessions/p/pi.jsonl", "session"};
    writeRows(claude, 0, 80);
    recentOnly(claude);
    explicitBeforeRecent(claude, other, pi);
    terminationWithDemand(claude, pi);
    writeRows(other, 0, 3);
    for (auto change : {"same", "different", "append", "rewrite", "rotate", "withdraw", "disconnect", "replace", "shared", "compaction"})
        reuse(claude, change, &other);
    for (auto change : {"same", "append", "rewrite", "rotate", "withdraw"}) reuse(pi, change);
    interrupt(claude, claude, false);
    interrupt(claude, other, false);
    interrupt(claude, other, true);
    refinement(claude, other);
    passLimits(claude, other, pi);
    piRefinement(pi, true);
    piRefinement(pi, false);
    largePiHeader(pi);
    hardLinks(pi, other);
    protectedIndexes(claude);
    adoptionAccounting(claude);
    budgetStop(claude);
    rewriteDuringWarm(claude);
    for (bool complete : {false, true})
        for (bool mismatch : {false, true}) expiredOwner(pi, complete, mismatch);
    failedAdoption(pi);
    yieldedAdoption(claude);
    budgets();
    shortReadDebit(root / "short.jsonl");
    fs::remove_all(root);
    std::cout << "Warm priority, canonical prefix adoption, mutations, cancellations and metadata budgets passed\n";
}
