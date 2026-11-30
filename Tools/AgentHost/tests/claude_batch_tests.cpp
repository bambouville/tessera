#include "ClaudeChainIndex.h"
#include "Json.h"
#include <algorithm>
#include <cassert>
#include <chrono>
#include <fstream>
#include <iostream>
#include <iomanip>
#include <sstream>
#include <random>
#include <unistd.h>

using Index = tessera::ClaudeChainIndex;
using Rows = std::vector<std::string>;
static std::string message(const std::string& id, const std::string& parent, const std::string& role,
        const std::string& content, const std::string& api = {}, bool side = false) {
    return "{\"type\":\"" + role + "\",\"uuid\":\"" + id + "\",\"parentUuid\":" +
        (parent.empty() ? "null" : tessera::json::quote(parent)) + ",\"isSidechain\":" + (side ? "true" : "false") +
        ",\"message\":{\"role\":\"" + role + "\",\"id\":" + tessera::json::quote(api) + ",\"content\":" + content + "}}\n";
}
static std::string call(const std::string& id, const std::string& parent, const std::string& api, const std::string& tool, bool side = false) {
    return message(id, parent, "assistant", "[{\"type\":\"tool_use\",\"id\":\"" + tool + "\",\"name\":\"Read\",\"input\":{}}]", api, side);
}
static std::string result(const std::string& id, const std::string& parent, const std::string& tool, bool side = false) {
    return message(id, parent, "user", "[{\"type\":\"tool_result\",\"tool_use_id\":\"" + tool + "\",\"content\":\"done\"}]", {}, side);
}
static void refresh(Index& index, tessera::JsonlReader& reader, size_t budget) {
    size_t checks = 0;
    for (;;) try { index.refresh(reader, [&] { assert(++checks < 100000); return false; }, budget); return; }
    catch (const std::runtime_error& error) { if (std::string(error.what()) != "readPending") throw; }
}
static std::vector<uint64_t> starts(Index& index, tessera::JsonlReader& reader) {
    std::vector<uint64_t> values;
    for (size_t i = 0; i < index.size(); ++i) values.push_back(index.entry(reader, i).start);
    return values;
}
static void replay(const char* filename, const Rows& rows, size_t budget) {
    { std::ofstream file(filename); }
    Index retained; std::string generation; std::vector<uint64_t> previous;
    for (size_t row = 0; row < rows.size(); ++row) {
        { std::ofstream file(filename, std::ios::app); file << rows[row]; }
        tessera::JsonlReader reader(filename, "claude"); refresh(retained, reader, budget);
        const auto actual = starts(retained, reader);
        if (row) assert(retained.generation() == generation);
        assert(actual.size() == row + 1);
        assert(std::equal(previous.begin(), previous.end(), actual.begin()));
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
        assert(actual == starts(fresh, cold));
        // Also compare the bounded strategy against the compact implementation.
        Index compact; tessera::JsonlReader full(filename, "claude"); refresh(compact, full, 128 * 1024 * 1024);
        assert(actual == starts(compact, full));
        std::vector<Index::Entry> graph;
        tessera::JsonlReader physical(filename, "claude");
        const auto page = physical.page(0, true, 100);
        for (size_t i = 0; i < page.records.size(); ++i) graph.push_back(compact.entry(full, i));
        const auto path = Index::chain(graph, {}, true);
        std::vector<uint64_t> authored;
        for (const auto i : path) authored.push_back(graph[i].start);
        std::vector<uint64_t> expectedNodes;
        for (const auto& value : graph) if (value.node) expectedNodes.push_back(value.start);
        assert(authored == expectedNodes);
        generation = retained.generation(); previous = actual;
    }
}
static void forks(const char* filename, size_t budget) {
    const Rows prefix{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), call("b", "a", "api", "B"),
        result("ra", "a", "A"), result("rb", "b", "B")};
    for (const auto& fork : {message("rewound", "u", "user", "\"edited\""), call("retry", "u", "different-api", "A"),
            result("unmatched", "a", "other-tool"),
            message("mixed", "a", "user", "[{\"type\":\"tool_result\",\"tool_use_id\":\"A\"},{\"type\":\"text\",\"text\":\"edit\"}]"),
            call("sibling", "a", "retry-api", "C")}) {
        { std::ofstream file(filename); for (const auto& row : prefix) file << row; }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << fork; }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
        if (index.generation() == generation) std::cerr << "fork kept generation budget=" << budget << " row=" << fork;
        assert(index.generation() != generation);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
        assert(starts(index, reader) == starts(fresh, cold));
    }
    { std::ofstream file(filename); for (const auto& row : prefix) file << row; }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
    const auto generation = index.generation();
    { std::ofstream file(filename, std::ios::app); file << call("side", "a", "api", "S", true) << result("side-result", "side", "S", true); }
    tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
    assert(index.generation() == generation && index.size() == prefix.size());
}
static std::string context(const std::string& id, const std::string& parent, const std::string& subtype) {
    return "{\"type\":\"system\",\"subtype\":\"" + subtype + "\",\"uuid\":\"" + id + "\",\"parentUuid\":\"" + parent + "\"}\n";
}
static std::string injected(const std::string& id, const std::string& parent) {
    auto row = message(id, parent, "user", "\"injected content\"");
    row.insert(1, "\"isMeta\":true,"); return row;
}
static Rows streamingBatch() {
    // Six calls from one API response. C finishes while it is streaming;
    // D parents to C's result, then E/F stream before the remaining results.
    return {message("u", "", "user", "\"prompt\""),
        message("thinking", "u", "assistant", "[{\"type\":\"thinking\",\"thinking\":\"consider\"}]", "api"),
        call("a", "thinking", "api", "A"), call("b", "a", "api", "B"), call("c", "b", "api", "C"), result("rc", "c", "C"),
        call("d", "rc", "api", "D"), call("e", "d", "api", "E"), call("f", "e", "api", "F"),
        "{\"type\":\"queue-operation\"}\n", result("re", "e", "E"), result("rd", "d", "D"),
        "{\"type\":\"last-prompt\"}\n", "{\"type\":\"ai-title\"}\n", "{\"type\":\"mode\"}\n",
        "{\"type\":\"permission-mode\"}\n", "{\"type\":\"session-owner\"}\n", "{\"type\":\"atis-latch\"}\n",
        result("rf", "f", "F"), result("ra", "a", "A"), "{\"type\":\"queue-operation\"}\n", result("rb", "b", "B"),
        message("next", "ra", "assistant", "\"continued\"", "next-api")};
}
static void closedStreamingBatch(const char* filename, size_t budget) {
    const Rows prefix{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), call("b", "a", "api", "B"),
        result("ra", "a", "A"), result("rb", "b", "B"), call("next", "ra", "different-api", "next-tool")};
    { std::ofstream file(filename); for (const auto& row : prefix) file << row; }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
    const auto generation = index.generation();
    { std::ofstream file(filename, std::ios::app); file << result("late", "a", "A"); }
    tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
    assert(index.generation() != generation);
    std::vector<std::string> ids;
    for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(reader, i).id);
    assert(ids == (std::vector<std::string>{"u", "a", "late"}));
    Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
    assert(starts(index, reader) == starts(fresh, cold));
    // Forward parents are ordinary graph edges, never evidence that a
    // fragment belonged to a batch before its result parent was written.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << call("a", "u", "api", "A") <<
        call("b", "future", "api", "B") << result("future", "a", "A"); }
    Index forward; tessera::JsonlReader input(filename, "claude"); refresh(forward, input, budget);
    ids.clear();
    for (size_t i = 0; i < forward.size(); ++i) ids.push_back(forward.entry(input, i).id);
    assert(ids == (std::vector<std::string>{"u", "a", "future", "b"}));
}
static void injectedShapes(const char* filename, size_t budget) {
    for (const auto& kind : {std::string("scheduled_task_fire"), std::string("local_command"), std::string("consecutive")}) {
        Rows rows{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), call("b", "a", "api", "B"),
            result("ra", "a", "A"), result("rb", "b", "B"), message("reply", "rb", "assistant", "\"reply\"", "reply-api"),
            context("stop", "reply", "stop_hook_summary"), context("duration", "stop", "turn_duration")};
        std::string parent = "duration";
        if (kind != "consecutive") { rows.push_back(context("event", parent, kind)); parent = "event"; }
        if (kind == "local_command") { rows.push_back(context("event2", parent, kind)); parent = "event2"; }
        rows.push_back(injected("meta", parent)); parent = "meta";
        if (kind == "consecutive") { rows.push_back(injected("meta2", parent)); parent = "meta2"; }
        rows.push_back("{\"type\":\"last-prompt\"}\n");
        if (kind == "local_command") {
            rows.push_back(message("user1", parent, "user", "\"local command\""));
            rows.push_back(message("user2", "user1", "user", "\"output\""));
        } else rows.push_back(message("assistant", parent, "assistant", "\"scheduled reply\"", "scheduled-api"));
        replay(filename, rows, budget);
        // Selection keeps the context node; its display JSON remains meta,
        // so app normalization still hides the injected user bubble.
        tessera::JsonlReader reader(filename, "claude");
        for (const auto& row : reader.page(0, true, 100).records) if (row.value.chainID == "meta") {
            assert(row.value.chainEntry && !row.value.chainMessage && !row.value.chainMain);
            simdjson::dom::parser parser;
            assert(tessera::json::boolean(parser.parse(row.value.json).value(), "isMeta"));
        }
    }
}
static std::string queued(const std::string& id, const std::string& parent) {
    return "{\"type\":\"attachment\",\"uuid\":\"" + id + "\",\"parentUuid\":\"" + parent +
        "\",\"attachment\":{\"type\":\"queued_command\",\"content\":\"queued prompt\"}}\n";
}
static void batchContexts(const char* filename, size_t budget) {
    for (const auto kind : {0, 1, 2, 3}) {
        Rows rows{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A")};
        if (kind == 0 || kind == 3) rows.push_back(queued("between", "a"));
        rows.push_back(call("b", kind == 3 ? "between" : "a", "api", "B"));
        if (kind == 1) rows.push_back(injected("meta", "b"));
        else rows.push_back(queued("q", "b"));
        if (kind == 2) {
            rows.push_back(context("progress", "a", "tool_progress"));
            rows.push_back(injected("meta", "progress"));
            rows.push_back(queued("nested", "q"));
        }
        rows.push_back(result("ra", "a", "A")); rows.push_back(result("rb", "b", "B"));
        rows.push_back(message("next", "ra", "assistant", "\"continue from another member\"", "next-api"));
        replay(filename, rows, budget);
        // Context arriving only after closure does not attach to the old
        // frozen batch, even when its parent is an old tool fragment.
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << queued("too-late", "a"); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
        assert(index.size() == rows.size() && index.generation() == generation);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
        assert(starts(index, reader) == starts(fresh, cold));
    }
    // Context forks outside a tool-bearing batch retain their old behavior.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
        message("text", "u", "assistant", "\"reply\"", "text-api") << queued("q1", "text"); }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
    const auto generation = index.generation();
    { std::ofstream file(filename, std::ios::app); file << queued("q2", "text"); }
    tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
    std::vector<std::string> ids;
    for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(reader, i).id);
    assert(ids == (std::vector<std::string>{"u", "text", "q2"}));
    assert(index.generation() != generation);
}
static void textContext(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)})
        for (const bool meta : {false, true}) for (const bool branched : {false, true}) {
            Rows rows{message("u", "", "user", "\"prompt\"")};
            if (branched) {
                rows.push_back(call("pa", "u", "previous-api", "A")); rows.push_back(call("pb", "pa", "previous-api", "B"));
                rows.push_back(result("pra", "pa", "A")); rows.push_back(result("prb", "pb", "B"));
            }
            rows.push_back(message("a", branched ? "prb" : "u", "assistant", "\"text\"", "api"));
            rows.push_back(meta ? injected("context", "a") : queued("context", "a"));
            rows.push_back(message("b", "context", "assistant", "\"tail\"", "api"));
            replay(filename, rows, budget);
        }
}
static void coldRevision(const char* filename) {
    size_t interruptedProofs = 0;
    for (size_t at = 1; at <= 180; ++at) {
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
            call("a", "u", "api", "A") << call("b", "a", "api", "B") << result("ra", "a", "A") << result("rb", "b", "B"); }
        Index index; size_t checks = 0; bool interrupted = false;
        try {
            tessera::JsonlReader reader(filename, "claude");
            index.refresh(reader, [&] { return ++checks == at; }, 128);
        } catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); interrupted = true; }
        if (!interrupted || index.size() || !index.batchWork().records) continue;
        ++interruptedProofs;
        { std::ofstream file(filename, std::ios::app); file << call("a", "u", "api", "A", true); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128);
        assert(starts(index, reader) == starts(fresh, cold));
    }
    std::cout << "cold interrupted proofs=" << interruptedProofs << std::endl;
    assert(interruptedProofs > 0);
}
static uint64_t testHash(const std::string& id) {
    uint64_t hash = 1469598103934665603ULL;
    for (unsigned char byte : id) { hash ^= byte; hash *= 1099511628211ULL; }
    return hash;
}
static bool testBits(std::vector<uint64_t>& bloom, const std::string& id, bool insert) {
    auto hash = testHash(id); bool present = true;
    for (unsigned i = 0; i < 7; ++i) {
        hash += 0x9e3779b97f4a7c15ULL;
        auto mixed = hash; mixed = (mixed ^ (mixed >> 30)) * 0xbf58476d1ce4e5b9ULL;
        mixed = (mixed ^ (mixed >> 27)) * 0x94d049bb133111ebULL; mixed ^= mixed >> 31;
        const auto bit = mixed & (bloom.size() * 64 - 1), value = uint64_t(1) << (bit & 63);
        present = present && (bloom[bit / 64] & value);
        if (insert) bloom[bit / 64] |= value;
    }
    return present;
}
static void saturatedAppends(const char* filename) {
    struct Cost { uint64_t decodes = 0, bytes = 0, size = 0; };
    std::vector<Cost> negatives, positives;
    for (const size_t count : {size_t(20000), size_t(40000)}) {
        std::vector<uint64_t> bloom(4096);
        auto note = [&](const std::string& id) { testBits(bloom, id, true); };
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\""); note("u");
            for (size_t i = 0; i < count; ++i) {
                const auto id = "noise" + std::to_string(i);
                file << message(id, "u", "assistant", "\"side\"", "side-api", true); note(id);
            }
            for (size_t i = 0; i < 80; ++i) {
                const auto id = "a" + std::to_string(i);
                file << call(id, i ? "a" + std::to_string(i - 1) : "u", "api", "T" + std::to_string(i)); note(id);
            }
        }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 512 * 1024); }
        assert(index.lazy() && !index.linear());
        std::string used;
        for (const unsigned append : {0u, 1u, 2u}) {
            const bool positive = append == 1;
            std::string id;
            for (size_t i = 0;; ++i) {
                id = "fresh" + std::to_string(i);
                if (id != used && testBits(bloom, id, false) == positive) break;
            }
            { std::ofstream file(filename, std::ios::app); file << result(id, "a79", "T79"); }
            note(id); used = id;
            const auto before = index.batchWork(); Cost cost;
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++cost.decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            if (positive) {
                bool cancelled = false;
                try { index.refresh(reader, [&] { return index.batchWork().revisionRecords - before.revisionRecords == 16; }, 512 * 1024); }
                catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); cancelled = true; }
                assert(cancelled);
            }
            refresh(index, reader, 512 * 1024); cost.bytes = reader.bytesRead(); cost.size = reader.size();
            const auto work = index.batchWork();
            assert(work.revisionRecords - before.revisionRecords == (positive ? 64 : 0));
            assert(index.size() == 82 + append);
            std::cout << "lazy total prefix=" << count << " positive=" << positive << " id=" << id <<
                " decodes=" << cost.decodes << " bytes=" << cost.bytes << " size=" << cost.size << " batchRecords=" << work.records - before.records << std::endl;
            if (!positive) {
                assert(cost.decodes <= count + 512);
                assert(cost.bytes <= 2 * cost.size + 8 * 65536);
                if (!append) negatives.push_back(cost);
                else {
                    assert(work.records - before.records <= 16);
                    assert(cost.decodes <= negatives.back().decodes + 64);
                }
            } else {
                // Includes selection, UUID lookup, proof work and resume. A
                // false positive adds at most one HEAD ancestry pass, not a
                // batch rebuild plus repeated source scans.
                assert(cost.decodes <= 2 * negatives.back().decodes + 512);
                assert(cost.bytes <= 2 * negatives.back().bytes + 8 * 65536);
                positives.push_back(cost);
            }
        }
    }
    assert(negatives[1].decodes - negatives[0].decodes <= 20000 + 64);
    assert(positives[1].decodes - positives[0].decodes <= 40000 + 128);
    const auto growth = negatives[1].size - negatives[0].size;
    assert(negatives[1].bytes - negatives[0].bytes <= 2 * growth + 8 * 65536);
    assert(positives[1].bytes - positives[0].bytes <= 4 * growth + 8 * 65536);
}
static void compareChain(Index& index, tessera::JsonlReader& reader) {
    // The oracle needs complete batch proof, not a bounded display preview.
    auto previous = reader.normalizer(); auto previousKind = reader.normalizerKind();
    reader.setNormalizer([](simdjson::dom::element value, bool truncated) {
        return tessera::normalizeChainMetadata("claude", value, truncated);
    }, "chainMetadata:claude");
    std::vector<Index::Entry> graph;
    for (uint64_t position = 0; position < reader.completeEnd();) {
        const auto page = reader.page(position, true, 100);
        assert(!page.records.empty());
        for (const auto& record : page.records) {
        const auto& value = record.value;
        Index::Entry entry{record.start, record.end, value.chainID, value.chainParentID,
            value.chainEntry, value.chainMessage, value.chainMain, value.chainLogicalParentID, value.chainCompactBoundary, value.chainSidechain};
        entry.messageID = value.chainMessageID; entry.toolUses = value.chainToolUses; entry.toolResults = value.chainToolResults;
        graph.push_back(std::move(entry));
        }
        position = page.records.back().end;
    }
    std::vector<uint64_t> expected;
    for (const auto ordinal : Index::chain(graph, {}, true)) if (!graph[ordinal].message || graph[ordinal].main) expected.push_back(graph[ordinal].start);
    reader.setNormalizer(std::move(previous), std::move(previousKind));
    assert(starts(index, reader) == expected);
}
static void revisedBatch(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)})
        for (const bool assistant : {false, true}) {
            Rows rows{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), call("b", "a", "api", "B")};
            if (!assistant) rows.push_back(result("r", "a", "A"));
            rows.push_back(queued(assistant ? "b" : "r", "a"));
            rows.push_back(queued("q", assistant ? "a" : "b"));
            { std::ofstream file(filename); }
            Index retained; std::string beforeQ;
            for (size_t i = 0; i < rows.size(); ++i) {
                { std::ofstream file(filename, std::ios::app); file << rows[i]; }
                tessera::JsonlReader reader(filename, "claude"); refresh(retained, reader, budget);
                Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
                assert(starts(retained, reader) == starts(fresh, cold)); compareChain(retained, reader);
                if (i + 2 == rows.size()) beforeQ = retained.generation();
            }
            assert(retained.generation() == beforeQ);
            tessera::JsonlReader reader(filename, "claude");
            std::vector<std::string> ids;
            for (size_t i = 0; i < retained.size(); ++i) ids.push_back(retained.entry(reader, i).id);
            assert(ids == (assistant ? std::vector<std::string>{"u", "a", "b", "q"} : std::vector<std::string>{"u", "a", "b", "r", "q"}));
        }
}
static void dependencyRevisions(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)})
        for (const unsigned shape : {0u, 1u, 2u, 3u}) {
            Rows rows{message("u", "", "user", "\"prompt\"")};
            std::string revision;
            if (!shape) {
                rows.push_back(call("a", "u", "api", "A"));
                rows.push_back(message("close", "a", "user", "\"prompt\""));
                rows.push_back(call("b", "a", "api", "B"));
                revision = queued("close", "u");
            } else if (shape == 2) {
                rows.push_back(call("a", "u", "api", "A"));
                for (size_t i = 0; i < 110; ++i) rows.push_back(queued("context" + std::to_string(i), "u"));
                rows.push_back(call("b", "a", "api", "B")); revision = queued("context50", "a");
            } else {
                std::string parent = shape == 3 ? "absent" : "u";
                if (shape != 3) {
                    rows.push_back(message("other", "u", "assistant", "\"text\"", "other-api")); parent = "other";
                    for (size_t i = 0; i < 1; ++i) {
                        const auto id = "context" + std::to_string(i); rows.push_back(queued(id, parent)); parent = id;
                    }
                }
                rows.push_back(call("a", parent, "api", "A")); rows.push_back(call("b", "a", "api", "B"));
                revision = queued(shape == 3 ? "absent" : "context0", "u");
            }
            rows.push_back(result("ra", "a", "A")); rows.push_back(result("rb", "b", "B"));
            { std::ofstream file(filename); for (const auto& row : rows) file << row; }
            Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
            for (const auto& row : {revision, result("later", "a", "A")}) {
                { std::ofstream file(filename, std::ios::app); file << row; }
                tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
                Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
                assert(starts(index, reader) == starts(fresh, cold)); compareChain(index, reader);
            }
            if (shape == 2) {
                tessera::JsonlReader smaller(filename, "claude"); refresh(index, smaller, 128);
                Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128);
                assert(starts(index, smaller) == starts(fresh, cold));
            }
        }
}
static void textToolPromotion(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)}) {
        const Rows rows{message("u", "", "user", "\"prompt\""), message("a", "u", "assistant", "\"text\"", "api"),
            queued("q1", "a"), queued("q2", "a"), message("b", "q2", "assistant", "\"text\"", "api")};
        { std::ofstream file(filename); for (const auto& row : rows) file << row; }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
            assert(index.size() == 4); assert(index.entry(reader, 2).id == "q2"); }
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << call("c", "b", "api", "C"); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
        std::vector<std::string> ids;
        for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(reader, i).id);
        assert(ids == (std::vector<std::string>{"u", "a", "q1", "q2", "b", "c"}));
        if (index.generation() == generation) std::cerr << "promotion retained generation budget=" << budget << std::endl;
        assert(index.generation() != generation);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
        assert(starts(index, reader) == starts(fresh, cold)); compareChain(index, reader);
        // Context admitted above the former tail extends its ordinal prefix.
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
            message("a", "u", "assistant", "\"text\"", "api") << message("b", "a", "assistant", "\"text\"", "api") << queued("q", "a"); }
        Index afterTail; { tessera::JsonlReader input(filename, "claude"); refresh(afterTail, input, budget); assert(afterTail.size() == 3); }
        const auto validGeneration = afterTail.generation();
        { std::ofstream file(filename, std::ios::app); file << call("c", "b", "api", "C"); }
        tessera::JsonlReader after(filename, "claude"); refresh(afterTail, after, budget); compareChain(afterTail, after);
        assert(afterTail.size() == 5 && afterTail.generation() == validGeneration);
    }
}
static void fastLeafFallbacks(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)}) {
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << queued("q", "future"); }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); assert(index.size() == 1); }
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << message("future", "u", "assistant", "\"text\"", "api"); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); compareChain(index, reader);
        assert(index.size() == 3);
        if (budget == 128 * 1024 * 1024) assert(index.generation() == generation);
        // A current child (including a cycle) must defeat the no-child probe.
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
            message("cycle", "cycle", "assistant", "\"text\"", "api") << queued("child", "cycle"); }
        Index cycle; bool refused = false;
        try { tessera::JsonlReader input(filename, "claude"); refresh(cycle, input, budget); }
        catch (const std::runtime_error& error) { refused = std::string(error.what()) == "claudeIndexUnproven"; }
        assert(refused);
        { std::ofstream file(filename, std::ios::app); file << message("next", "u", "assistant", "\"valid\"", "next-api"); }
        tessera::JsonlReader valid(filename, "claude"); refresh(cycle, valid, budget); compareChain(cycle, valid);
    }
    size_t interruptions = 0;
    for (const size_t budget : {size_t(4096), size_t(128)}) for (size_t at = 1; at <= 160; ++at) {
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
            message("tail", "u", "assistant", "\"text\"", "api") << message("tail", "u", "assistant", "\"side\"", "api", true); }
        Index index; size_t checks = 0;
        try { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, [&] { return ++checks == at; }, budget); }
        catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); ++interruptions; }
        // The upper bound is obsolete but has no child. The current-revision
        // proof must reject it, including when phase14/15 work was suspended.
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); compareChain(index, reader);
        assert(index.size() == 1 && index.entry(reader, 0).id == "u");
    }
    assert(interruptions); std::cout << "maximum-probe interruptions=" << interruptions << std::endl;
}
static void dependencySaturation(const char* filename) {
    std::array<uint64_t, 3> smallerDecodes{}, smallerBytes{};
    for (const size_t count : {size_t(5000), size_t(10000)}) {
        std::vector<uint64_t> dependencies(64), seen(4096), parents(4096);
        testBits(dependencies, "u", true); testBits(dependencies, "a", true);
        testBits(seen, "u", true); testBits(seen, "a", true); testBits(parents, "u", true);
        const auto padding = tessera::json::quote(std::string(10 * 1024, 'x'), 10 * 1024);
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << message("a", "u", "assistant",
            "[{\"type\":\"tool_use\",\"id\":\"T0\",\"name\":\"Read\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"T1\",\"name\":\"Read\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"T2\",\"name\":\"Read\",\"input\":{}}]", "api");
            for (size_t i = 0; i < count; ++i) {
                const auto id = "context" + std::to_string(i);
                auto row = queued(id, "u"); const auto text = row.find("\"queued prompt\""); assert(text != std::string::npos);
                row.replace(text, 15, padding); file << row;
                testBits(dependencies, id, true); testBits(seen, id, true);
            }
        }
        assert(std::all_of(dependencies.begin(), dependencies.end(), [](uint64_t word) { return word == UINT64_MAX; }));
        Index index; { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 512 * 1024); }
        assert(index.lazy() && !index.linear() && index.size() == 2);
        const auto generation = index.generation();
        for (size_t i = 0; i < 3; ++i) {
            const auto id = "fresh" + std::to_string(i);
            assert(!testBits(seen, id, false) && !testBits(parents, id, false));
            { std::ofstream file(filename, std::ios::app); file << result(id, "a", "T" + std::to_string(i)); }
            const auto before = index.batchWork(); size_t decodes = 0;
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            index.refresh(reader, {}, 512 * 1024);
            std::cout << "dependency saturation prefix=" << count << " append=" << i << " decodes=" << decodes <<
                " bytes=" << reader.bytesRead() << " batchRecords=" << index.batchWork().records - before.records << std::endl;
            // Includes two bounded 100-record EOF UUID lookups. The
            // allowance depends on their size, never on the context count.
            assert(decodes <= 256); assert(reader.bytesRead() <= 4 * 1024 * 1024);
            if (count == 5000) { smallerDecodes[i] = decodes; smallerBytes[i] = reader.bytesRead(); }
            else {
                assert(decodes <= smallerDecodes[i] + 4);
                assert(reader.bytesRead() <= smallerBytes[i] + 4 * 65536);
            }
            assert(index.size() == 3 + i && index.generation() == generation);
            testBits(seen, id, true); testBits(parents, "a", true);
        }
    }
}
static Rows replacementRows() {
    return {message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), queued("q1", "a"),
        result("ra", "a", "A"), message("x", "u", "user", "\"fork\""), queued("q2", "a"),
        call("b", "ra", "api", "B"), result("rb", "b", "B"), message("n", "rb", "assistant", "\"text\"", "next-api")};
}
static void prefixReplacement(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(65536), size_t(128)}) {
        { std::ofstream file(filename); for (const auto& row : replacementRows()) file << row; }
        Index index; tessera::JsonlReader before(filename, "claude"); refresh(index, before, budget);
        std::vector<std::string> ids;
        for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(before, i).id);
        assert(ids == (std::vector<std::string>{"u", "a", "q1", "ra", "b", "rb", "n"}));
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << message("q1", "a", "user", "\"hidden\"", {}, true)
            << message("x", "u", "user", "\"hidden\"", {}, true); }
        size_t decodes = 0;
        tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
            ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
        });
        refresh(index, reader, budget);
        std::cout << "replacement refresh budget=" << budget << " decodes=" << decodes << " bytes=" << reader.bytesRead() << std::endl;
        ids.clear();
        for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(reader, i).id);
        assert(ids == (std::vector<std::string>{"u", "a", "ra", "q2", "b", "rb", "n"}));
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
        assert(starts(index, reader) == starts(fresh, cold)); compareChain(index, reader);
        std::cout << "equal replacement budget=" << budget << " changed=" << (generation != index.generation()) << std::endl;
        assert(generation != index.generation());
    }
}
static void parentSaturation(const char* filename) {
    for (const size_t count : {size_t(8000), size_t(10000)}) {
        std::vector<uint64_t> seen(512), parents(512);
        testBits(seen, "u", true); testBits(seen, "a", true); testBits(parents, "u", true);
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << call("a", "u", "api", "T");
            for (size_t i = 0; i < count; ++i) {
                const auto id = "context" + std::to_string(i), parent = "missing" + std::to_string(i);
                auto row = queued(id, parent); const auto text = row.find("\"queued prompt\""); assert(text != std::string::npos);
                row.replace(text, 15, tessera::json::quote(std::string(10 * 1024, 'x'), 10 * 1024)); file << row; testBits(seen, id, true); testBits(parents, parent, true);
            }
        }
        Index index; { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536); }
        std::string id; size_t candidate = 22;
        for (size_t append = 0; append < 3; ++append) {
            for (size_t i = candidate;; ++i) {
                id = "fresh" + std::to_string(i);
                if (testBits(seen, id, false) && testBits(parents, id, false)) { candidate = i + 1; break; }
            }
            { std::ofstream file(filename, std::ios::app); file << result(id, "a", "T"); }
            size_t decodes = 0; const auto work = index.batchWork();
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            index.refresh(reader, {}, 65536);
            std::cout << "parent saturation prefix=" << count << " append=" << append << " id=" << id << " decodes=" << decodes << " bytes=" << reader.bytesRead()
                << " reads=" << index.batchWork().reads - work.reads << " proof=" << index.batchWork().records - work.records << std::endl;
            assert(index.size() == 3 + append);
            // Both old name filters are positive, but no old parent has this
            // UUID's length. Selection, proof reuse and bounded revision probing
            // together must cost a constant, independent of the padded prefix.
            assert(decodes <= 384); assert(index.batchWork().reads - work.reads <= 384);
            assert(decodes <= index.batchWork().reads - work.reads + 8); assert(reader.bytesRead() <= 4 * 1024 * 1024);
            testBits(seen, id, true); testBits(parents, "a", true);
        }
    }
    // An actual old forward child must still be discovered. The length
    // witness is negative evidence only, never permission to ignore a child.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << call("a", "u", "api", "T")
        << queued("q", "fresh22"); }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); }
    { std::ofstream file(filename, std::ios::app); file << result("fresh22", "a", "T"); }
    tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); compareChain(index, reader);
    Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128);
    assert(starts(index, reader) == starts(fresh, cold));
}
static std::string uuid(std::mt19937_64& random) {
    std::ostringstream text; text << std::hex << std::setfill('0');
    const auto first = random(), last = random();
    text << std::setw(8) << uint32_t(first >> 32) << '-' << std::setw(4) << uint16_t(first >> 16) << '-'
        << std::setw(4) << ((uint16_t(first) & 0x0fff) | 0x4000) << '-' << std::setw(4) << ((uint16_t(last >> 48) & 0x3fff) | 0x8000)
        << '-' << std::setw(12) << (last & 0xffffffffffffULL);
    return text.str();
}
static void uuidParentSaturation(const char* filename) {
    for (const size_t count : {size_t(20000), size_t(40000)}) {
        std::mt19937_64 random(0x504152454e545339ULL);
        const auto u = uuid(random), a = uuid(random);
        std::vector<uint64_t> seen(512), parents(512);
        testBits(seen, u, true); testBits(seen, a, true); testBits(parents, u, true);
        const auto padding = tessera::json::quote(std::string(2048, 'x'), 2048);
        { std::ofstream file(filename); file << message(u, "", "user", "\"prompt\"") << call(a, u, "api", "T");
            for (size_t i = 0; i < count; ++i) {
                const auto id = uuid(random), parent = uuid(random);
                auto row = queued(id, parent); const auto text = row.find("\"queued prompt\""); assert(text != std::string::npos);
                row.replace(text, 15, padding); file << row; testBits(seen, id, true); testBits(parents, parent, true);
            }
        }
        Index index; { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536); }
        assert(index.lazy() && !index.linear() && index.size() == 2);
        const auto generation = index.generation();
        for (size_t append = 0; append < 3; ++append) {
            auto id = uuid(random);
            while (!testBits(seen, id, false) || !testBits(parents, id, false)) id = uuid(random);
            assert(id.size() == u.size() && id.size() == a.size());
            { std::ofstream file(filename, std::ios::app); file << result(id, a, "T"); }
            size_t decodes = 0; const auto before = index.batchWork(); const auto auxiliary = index.parentNameWork();
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            index.refresh(reader, {}, 65536);
            std::cout << "UUID parents count=" << count << " append=" << append << " decodes=" << decodes <<
                " reads=" << index.batchWork().reads - before.reads << " bytes=" << reader.bytesRead() <<
                " parentReads=" << index.parentNameWork().reads - auxiliary.reads << " parentBytes=" << index.parentNameWork().bytesRead - auxiliary.bytesRead << std::endl;
            assert(index.generation() == generation && index.size() == 3 + append);
            assert(decodes <= 384 && index.batchWork().reads - before.reads <= 384);
            assert(reader.bytesRead() <= 4 * 1024 * 1024);
            assert(index.parentNameWork().reads - auxiliary.reads <= 4 * 258);
            assert(index.parentNameWork().bytesRead - auxiliary.bytesRead <= 4 * 258 * 40);
            assert(index.parentNameWork().writes - auxiliary.writes <= 8);
            assert(index.parentNameWork().bytesWritten - auxiliary.bytesWritten <= 8 * 40);
            assert(index.bytes() <= 65536);
            testBits(seen, id, true); testBits(parents, a, true);
        }
    }
}
static Rows publicationRows() {
    Rows rows{message("u", "", "user", "\"prompt\"")};
    for (size_t i = 0; i < 16; ++i) rows.push_back(message("side" + std::to_string(i), "", "assistant", "\"side\"", {}, true));
    return rows;
}
static void cancelledPublication(const char* filename, bool everyRead) {
    const auto rows = publicationRows(); const auto appended = message("a", "u", "assistant", "\"reply\"");
    auto seed = [&](Index& index) {
        { std::ofstream file(filename); for (const auto& row : rows) file << row; }
        { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128 * 1024 * 1024); }
        assert(index.size() == 1 && !index.lazy());
        { std::ofstream file(filename, std::ios::app); file << appended; }
    };
    uint64_t reads = 0;
    { Index index; seed(index); tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128 * 1024 * 1024);
        reads = reader.recordReads(); std::cout << "publication complete reads=" << reads << " bytes=" << reader.bytesRead() << std::endl; }
    size_t cancelled = 0;
    for (uint64_t nth = everyRead ? 1 : reads; nth <= reads; ++nth) {
        Index index; seed(index); const auto generation = index.generation();
        tessera::JsonlReader* active = nullptr;
        tessera::JsonlReader reader(filename, "claude", -1, [&] { return active && active->recordReads() == nth; }); active = &reader;
        bool interrupted = false;
        try { refresh(index, reader, 128 * 1024 * 1024); }
        catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); interrupted = true; }
        assert(interrupted); ++cancelled; const auto staged = index.size();
        tessera::JsonlReader retry(filename, "claude"); refresh(index, retry, 4096);
        std::cout << "publication cancel=" << nth << " staged=" << staged << " retryReads=" << retry.recordReads() << " retryBytes=" << retry.bytesRead()
            << " changed=" << (generation != index.generation()) << std::endl;
        assert(index.lazy() && index.size() == 2 && index.entry(retry, 0).id == "u" && index.entry(retry, 1).id == "a");
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 4096);
        assert(starts(index, retry) == starts(fresh, cold)); compareChain(index, retry);
        assert(index.generation() == generation);
    }
    std::cout << "publication cancellation attempts=" << cancelled << std::endl;
}
static void uuidRows(Rows& rows, uint64_t seed) {
    std::mt19937_64 random(seed); std::map<std::string, std::string> names;
    for (auto& row : rows) for (const auto field : {"\"uuid\":\"", "\"parentUuid\":\"", "\"logicalParentUuid\":\""}) {
        size_t position = 0;
        while ((position = row.find(field, position)) != std::string::npos) {
            const auto begin = position + std::string(field).size(), end = row.find('"', begin); assert(end != std::string::npos);
            const auto original = row.substr(begin, end - begin);
            auto found = names.find(original);
            if (found == names.end()) found = names.emplace(original, uuid(random)).first;
            row.replace(begin, end - begin, found->second); position = begin + found->second.size();
        }
    }
}
static void cancellationStress(const char* filename, unsigned seeds) {
    size_t attempts = 0, partialWarm = 0, stagedObserve = 0;
    for (unsigned seed = 0; seed < seeds; ++seed) {
        std::mt19937_64 random(0x43414e43454c0000ULL + seed);
        const auto u = uuid(random); auto a = uuid(random); Rows rows{message(u, "", "user", "\"prompt\"")};
        std::vector<uint64_t> seen(8); testBits(seen, u, true);
        for (size_t i = 0; i < (seed ? 2 + seed % 7 : 140); ++i) {
            const auto id = uuid(random), parent = uuid(random);
            rows.push_back(message(id, parent, "assistant", "\"side\"", {}, true)); testBits(seen, id, true);
        }
        // Two warm pages and a flagged fresh UUID exercise both partial
        // backfill and observe-before-phase-13 cancellation at a fixed seed.
        // A noncanonical ID deliberately retains the conservative probe path;
        // canonical fresh UUIDs are now settled by the exact current map.
        if (!seed) { a = "probe-" + a; while (!testBits(seen, a, false)) a = "probe-" + uuid(random); }
        const auto appended = seed % 2 ? call(a, u, "api", "T") : message(a, u, "assistant", "\"reply\"");
        const size_t budget = seed % 3 == 0 ? 65536 : seed % 3 == 1 ? 128 * 1024 * 1024 : 4096;
        uint64_t prefixEnd = 0;
        auto seedIndex = [&](Index& index) {
            { std::ofstream file(filename); for (const auto& row : rows) file << row; prefixEnd = uint64_t(file.tellp()); }
            { tessera::JsonlReader reader(filename, "claude");
                if (budget == 65536) refresh(index, reader, 128);
                refresh(index, reader, budget); }
            assert(index.size() == 1);
            { std::ofstream file(filename, std::ios::app); file << appended; }
        };
        uint64_t reads;
        { Index index; seedIndex(index); tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); reads = reader.recordReads(); }
        for (uint64_t nth = 1; nth <= reads; ++nth) {
            Index index; seedIndex(index); const auto generation = index.generation();
            tessera::JsonlReader* active = nullptr;
            tessera::JsonlReader reader(filename, "claude", -1, [&] { return active && active->recordReads() == nth; }); active = &reader;
            bool interrupted = false;
            try { refresh(index, reader, budget); }
            catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); interrupted = true; }
            assert(interrupted); ++attempts;
            if (!seed) {
                const auto end = index.parentNameEnd(), revision = index.batchWork().revisionRecords;
                if (end && end < prefixEnd) ++partialWarm;
                if (end > prefixEnd && revision && revision < 64) ++stagedObserve;
            }
            const size_t recovery = budget == 65536 ? 65536 : 128;
            tessera::JsonlReader retry(filename, "claude"); refresh(index, retry, recovery);
            if (index.generation() != generation) std::cerr << "cancel seed=" << seed << " nth=" << nth << " budget=" << budget << std::endl;
            assert(index.size() == 2 && index.generation() == generation);
            Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128);
            refresh(fresh, cold, recovery);
            assert(starts(index, retry) == starts(fresh, cold)); compareChain(index, retry);
        }
    }
    if (seeds) assert(partialWarm && stagedObserve);
    std::cout << "cancellation cache checkpoints: partialWarm=" << partialWarm << " stagedObserve=" << stagedObserve << std::endl;
    std::cout << "cancellation stress: " << seeds << " seeds, " << attempts << " interrupted read points, retained/fresh/chain agree" << std::endl;
}
static void canonicalParentSemantics(const char* filename) {
    for (unsigned shape = 0; shape < 3; ++shape) {
        std::mt19937_64 random(0x504152454e545300 + shape);
        const auto u = uuid(random), a = uuid(random), q = uuid(random), r = uuid(random);
        Rows rows{message(u, "", "user", "\"prompt\""), call(a, u, "api", "T")};
        if (shape == 1) { rows.push_back(queued(q, a)); rows.push_back(call(a, u, "api", "T")); }
        else {
            rows.push_back(queued(q, r));
            if (shape == 2) rows.push_back(queued(q, u));
            rows.push_back(result(r, a, "T"));
        }
        { std::ofstream file(filename); }
        Index retained;
        for (const auto& row : rows) {
            { std::ofstream file(filename, std::ios::app); file << row; }
            tessera::JsonlReader reader(filename, "claude");
            if (!retained.lazy()) refresh(retained, reader, 128);
            refresh(retained, reader, 65536);
            Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 65536);
            assert(starts(retained, reader) == starts(fresh, cold)); compareChain(retained, reader);
        }
        assert(retained.parentNameWork().reads > 0);
        tessera::JsonlReader reader(filename, "claude");
        assert(retained.size() == (shape == 0 ? 4 : 3));
        if (shape != 2) assert(retained.entry(reader, retained.size() - 1).id == q);
    }
}
static void canonicalRevisionCancellation(const char* filename) {
    std::mt19937_64 random(0x52455643414e4345ULL);
    const auto u = uuid(random), a = uuid(random), b = uuid(random), q = uuid(random), ra = uuid(random), rb = uuid(random);
    const Rows rows{message(u, "", "user", "\"prompt\""), call(a, u, "api", "A"), call(b, a, "api", "B"),
        queued(q, a), result(ra, a, "A"), result(rb, b, "B")};
    auto prepare = [&](Index& index) {
        { std::ofstream file(filename); for (const auto& row : rows) file << row; }
        { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); refresh(index, reader, 65536); }
        { std::ofstream file(filename, std::ios::app); file << queued(q, b); }
    };
    uint64_t reads;
    { Index index; prepare(index); tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 65536); reads = reader.recordReads(); }
    for (uint64_t nth = 1; nth <= reads; ++nth) {
        Index index; prepare(index);
        tessera::JsonlReader* active = nullptr;
        tessera::JsonlReader reader(filename, "claude", -1, [&] { return active && active->recordReads() == nth; }); active = &reader;
        bool interrupted = false;
        try { refresh(index, reader, 65536); }
        catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); interrupted = true; }
        assert(interrupted);
        tessera::JsonlReader retry(filename, "claude"); refresh(index, retry, 65536);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 65536);
        assert(starts(index, retry) == starts(fresh, cold)); compareChain(index, retry);
    }
    std::cout << "canonical revision cancellation=" << reads << " read points" << std::endl;
}
static void parentCacheResume(const char* filename) {
    std::mt19937_64 random(0x4341434845524553ULL);
    const auto u = uuid(random); std::vector<uint64_t> seen(8); testBits(seen, u, true);
    { std::ofstream file(filename); file << message(u, "", "user", "\"prompt\"");
        for (size_t i = 0; i < 140; ++i) {
            const auto id = uuid(random), parent = uuid(random);
            file << message(id, parent, "assistant", "\"side\"", {}, true); testBits(seen, id, true);
        }
    }
    auto q = "probe-" + uuid(random), a = uuid(random);
    while (!testBits(seen, q, false)) q = "probe-" + uuid(random);
    while (testBits(seen, a, false)) a = uuid(random);
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); refresh(index, reader, 65536); }
    const auto generation = index.generation();
    { std::ofstream file(filename, std::ios::app); file << queued(q, a) << call(a, u, "api", "T"); }
    // Unknown-format fresh IDs still exercise a staged revision probe.
    const auto previousEnd = index.parentNameEnd();
    bool cancelled = false;
    try { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, [&] { return index.batchWork().revisionRecords == 1; }, 65536); }
    catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); cancelled = true; }
    assert(cancelled && index.size() == 1 && index.parentNameEnd() > previousEnd);
    cancelled = false;
    try { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, [] { return true; }, 128); }
    catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); cancelled = true; }
    assert(cancelled && index.parentNameWork().writes == 0);
    tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 65536);
    Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 65536);
    std::cout << "cache resume retained=" << index.size() << " fresh=" << fresh.size() << std::endl;
    assert(starts(index, reader) == starts(fresh, cold)); compareChain(index, reader);
    assert(index.size() == 3 && index.entry(reader, 2).id == q && index.generation() == generation);
}
static void longSelectedAppend(const char* filename) {
    for (const size_t count : {size_t(800), size_t(1600)}) for (const bool obsolete : {false, true}) {
        std::mt19937_64 random(0x4c4f4e4750415448ULL + count);
        const auto side = uuid(random), future = uuid(random);
        std::vector<uint64_t> seen(8); testBits(seen, side, true);
        std::string parent;
        { std::ofstream file(filename);
            file << message(side, obsolete ? future : "", "assistant", "\"side\"", {}, true);
            if (obsolete) file << message(side, "", "assistant", "\"revised side\"", {}, true);
            for (size_t i = 0; i < count; ++i) {
                const auto id = uuid(random); file << message(id, parent, "user", "\"selected ancestry\"");
                testBits(seen, id, true); parent = id;
            }
        }
        assert(testBits(seen, future, false));
        Index index; { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 128); }
        // Warm the grown allowance before measuring an ordinary append.
        { std::ofstream file(filename, std::ios::app); file << "{\"type\":\"queue-operation\"}\n"; }
        { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536); }
        const auto generation = index.generation();
        { std::ofstream file(filename, std::ios::app); file << message(future, parent, "user", "\"fresh\""); }
        size_t decodes = 0; const auto before = index.batchWork(); const auto auxiliary = index.parentNameWork();
        tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
            ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
        });
        index.refresh(reader, {}, 65536);
        std::cout << "long ancestry=" << count << " obsolete=" << obsolete << " decodes=" << decodes << " reads=" << index.batchWork().reads - before.reads
            << " bytes=" << reader.bytesRead() << " auxiliary=" << index.parentNameWork().bytesRead - auxiliary.bytesRead << std::endl;
        assert(index.size() == count + 2 && index.generation() == generation);
        // Exact current lookup reads five rows here; a 100-row fallback page
        // decoded twice used to fit the old 384-row bound. Leave >6x margin.
        assert(decodes <= 32 && index.batchWork().reads - before.reads <= 32);
        assert(reader.bytesRead() <= 1024 * 1024);
        assert(index.parentNameWork().reads - auxiliary.reads <= 8192);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128 * 1024 * 1024);
        assert(starts(index, reader) == starts(fresh, cold));
    }
}
static void backingBudget(const char* filename) {
    std::mt19937_64 random(0x4241434b494e47ULL);
    const auto u = uuid(random), a = uuid(random);
    { std::ofstream file(filename); file << message(u, "", "user", "\"prompt\"") << call(a, u, "api", "T");
        for (size_t i = 0; i < 110000; ++i) file << queued(uuid(random), uuid(random));
    }
    Index index; { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536); }
    std::cout << "backing budget allowance=65536 backing=" << index.backingBytes() << std::endl;
    assert(index.backingBytes() <= 8 * 1024 * 1024);
    assert(index.size() == 2);
    const auto before = index.parentNameWork(); const auto generation = index.generation();
    for (size_t i = 0; i < 2; ++i) {
        { std::ofstream file(filename, std::ios::app); file << "{\"type\":\"queue-operation\"}\n"; }
        tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536);
        assert(index.generation() == generation && index.size() == 3 + i);
        assert(index.parentNameWork().writes == before.writes);
    }
}
static void batchRevisionStress(const char* filename, unsigned seeds) {
    size_t comparisons = 0;
    for (unsigned seed = 0; seed < seeds; ++seed) {
        std::mt19937 random(0x52455600 + seed);
        Rows rows{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), call("b", "a", "api", "B"),
            result("r", "a", "A"), queued("r", "a"), queued("q", "b")};
        if (seed % 4 == 0) rows = {message("u", "", "user", "\"prompt\""),
            message("a", "u", "assistant", "\"text\"", "api"), queued("q1", "a"), queued("q2", "a"),
            message("b", "q2", "assistant", "\"text\"", "api"), call("c", "b", "api", "C")};
        if (seed % 4 == 1) {
            rows = replacementRows();
            rows.push_back(message("q1", "a", "user", "\"hidden\"", {}, true) +
                message("x", "u", "user", "\"hidden\"", {}, true));
        }
        for (size_t i = 0; i < 12; ++i) {
            const auto parent = random() % 2 ? "a" : "b";
            switch (random() % 5) {
                case 0: rows.push_back(queued(random() % 2 ? "r" : "q", parent)); break;
                case 1: rows.push_back(call("b", "a", random() % 2 ? "api" : "retry-api", "B")); break;
                case 2: rows.push_back(queued("b", "a")); break;
                case 3: rows.push_back(result("answer" + std::to_string(i), "a", "A")); break;
                default: rows.push_back(injected("meta" + std::to_string(i), parent)); break;
            }
        }
        if (seed & 4) uuidRows(rows, 0x5555494400000000ULL + seed);
        for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(65536), size_t(4096), size_t(128)}) {
            { std::ofstream file(filename); }
            Index retained; size_t ordinal = 0; std::string previousGeneration;
            for (const auto& row : rows) {
                { std::ofstream file(filename, std::ios::app); file << row; }
                tessera::JsonlReader reader(filename, "claude");
                if (budget == 65536 && !retained.lazy()) refresh(retained, reader, 128);
                refresh(retained, reader, budget);
                Index fresh; tessera::JsonlReader cold(filename, "claude");
                if (budget == 65536) refresh(fresh, cold, 128);
                refresh(fresh, cold, budget);
                assert(starts(retained, reader) == starts(fresh, cold)); compareChain(retained, reader);
                if ((seed % 4 == 0 && ordinal == 5) || (seed % 4 == 1 && ordinal == 9))
                    assert(retained.generation() != previousGeneration);
                ++comparisons;
                previousGeneration = retained.generation(); ++ordinal;
            }
        }
    }
    std::cout << "batch revision stress: " << seeds << " seeds, " << comparisons << " retained/fresh/chain comparisons" << std::endl;
}
static void revisionCases(const char* filename) {
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
        call("a", "u", "api", "A") << call("b", "a", "api", "B") << result("ra", "a", "A") << result("rb", "b", "B"); }
    Index negative; { tessera::JsonlReader reader(filename, "claude"); refresh(negative, reader, 128); }
    const auto beforeNegative = negative.batchWork();
    { std::ofstream file(filename, std::ios::app); file << message("fresh-uuid", "rb", "user", "\"new\""); }
    tessera::JsonlReader input(filename, "claude"); refresh(negative, input, 128);
    assert(negative.batchWork().revisionRecords == beforeNegative.revisionRecords);

    for (const size_t padding : {size_t(0), size_t(80)}) {
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
            call("a", "u", "api", "A") << call("b", "a", "api", "B") << result("ra", "a", "A") << result("rb", "b", "B");
            for (size_t i = 0; i < padding; ++i) file << "{\"type\":\"queue-operation\"}\n"; }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); }
        const auto before = index.batchWork();
        { std::ofstream file(filename, std::ios::app); file << call("a", "u", "api", "A", true); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128);
        assert(index.batchWork().revisionRecords - before.revisionRecords == (padding ? 64 : 4));
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 128);
        assert(starts(index, reader) == starts(fresh, cold));
    }
    // A known exact copy settles a revision beyond the bounded backward
    // probe, without rereading the intervening metadata or the prefix.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") <<
        call("a", "u", "api", "A") << call("b", "a", "api", "B") << result("ra", "a", "A") << result("rb", "b", "B"); }
    Index copies; { tessera::JsonlReader reader(filename, "claude"); refresh(copies, reader, 128); }
    { std::ofstream file(filename, std::ios::app); file << queued("ra", "a"); }
    { tessera::JsonlReader reader(filename, "claude"); refresh(copies, reader, 256 * 1024); }
    { std::ofstream file(filename, std::ios::app);
        for (size_t i = 0; i < 80; ++i) file << "{\"type\":\"queue-operation\"}\n"; }
    { tessera::JsonlReader reader(filename, "claude"); refresh(copies, reader, 256 * 1024); }
    const auto beforeCopy = copies.batchWork();
    { std::ofstream file(filename, std::ios::app); file << queued("ra", "b"); }
    tessera::JsonlReader copyReader(filename, "claude"); refresh(copies, copyReader, 256 * 1024);
    assert(copies.batchWork().revisionRecords - beforeCopy.revisionRecords == 1);
    Index freshCopy; tessera::JsonlReader freshReader(filename, "claude"); refresh(freshCopy, freshReader, 256 * 1024);
    assert(starts(copies, copyReader) == starts(freshCopy, freshReader));
}
static void lazyBatchCost(const char* filename) {
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\""); }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); }
    { std::ofstream file(filename, std::ios::app);
      for (size_t i = 0; i < 40; ++i) file << call("a" + std::to_string(i), i ? "a" + std::to_string(i - 1) : "u", "api", "T" + std::to_string(i));
      for (size_t i = 0; i < 40; ++i) file << result("r" + std::to_string(i), "a" + std::to_string(i), "T" + std::to_string(i)); }
    size_t decodes = 0;
    tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
        ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
    });
    for (;;) try { index.refresh(reader, {}, 256 * 1024); break; }
    catch (const std::runtime_error& error) { if (std::string(error.what()) != "readPending") throw; }
    assert(index.lazy() && !index.linear() && index.size() == 81);
    for (size_t i = 0; i < index.size(); ++i) {
        const auto value = index.entry(reader, i);
        assert(value.id == (i == 0 ? "u" : i <= 40 ? "a" + std::to_string(i - 1) : "r" + std::to_string(i - 41)));
    }
    std::cout << "lazy batch decodes=" << decodes << " retainedBytes=" << index.bytes() << std::endl;
    // Includes cold proof and the entire predecessor traversal. A raw-block
    // cache can hide cubic decoding in bytesRead(), so count normalizations.
    assert(decodes <= 24 * index.size() + 128);
    assert(index.bytes() < 256 * 1024);
    const auto generation = index.generation();
    { std::ofstream file(filename, std::ios::app); file << queued("appended", "a0"); }
    tessera::JsonlReader appended(filename, "claude"); refresh(index, appended, 256 * 1024);
    assert(index.generation() == generation && index.size() == 82);
    Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 256 * 1024);
    assert(starts(index, appended) == starts(fresh, cold));
    // The same batch exceeds the reduced cache allowance. Its full lookup
    // still returns context correctly after dropping the cached proof.
    tessera::JsonlReader smaller(filename, "claude"); refresh(index, smaller, 4096);
    assert(index.entry(smaller, index.size() - 1).id == "r39");
    // A reset cannot reuse starts from the previous source revision.
    { std::ofstream file(filename); file << message("u", "", "user", "\"rewritten\""); }
    tessera::JsonlReader truncated(filename, "claude"); refresh(index, truncated, 4096);
    assert(index.size() == 1 && index.generation() != generation && index.entry(truncated, 0).id == "u");
}
static Rows laterFragments(size_t shape, bool contextParent, size_t unrelated) {
    Rows rows{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A")};
    for (size_t i = 0; i < unrelated; ++i) rows.push_back("{\"type\":\"queue-operation\"}\n");
    rows.push_back(contextParent ? queued("ra", "a") : result("ra", "a", "A"));
    if (shape != 1) rows.push_back(message("b", "ra", "assistant", "\"text tail\"", "api"));
    if (shape != 0) {
        rows.push_back(call("tool-b", shape == 1 ? "ra" : "b", "api", "B"));
        rows.push_back(result("rb", "tool-b", "B"));
    }
    rows.push_back(message("n", shape == 0 ? "b" : "rb", "user", "\"next\""));
    rows.push_back(message("z", "n", "assistant", "\"reply\"", "next-api"));
    return rows;
}
static void tailShapes(const char* filename) {
    for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)})
        for (size_t shape = 0; shape < 3; ++shape) for (const auto contextParent : {false, true})
            for (const size_t unrelated : {size_t(0), size_t(40)}) replay(filename, laterFragments(shape, contextParent, unrelated), budget);
}
static void batchWorkBounds(const char* filename) {
    // Force the lazy evaluator before giving its bounded proof a usable budget.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\""); }
    Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128); }
    const size_t count = 80;
    { std::ofstream file(filename, std::ios::app);
      for (size_t i = 0; i < count; ++i) file << call("a" + std::to_string(i), i ? "a" + std::to_string(i - 1) : "u", "api", "T" + std::to_string(i));
      file << result("r0", "a0", "T0"); }
    { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 512 * 1024); }
    assert(index.lazy() && index.size() == count + 2);
    const auto cold = index.batchWork();
    std::cout << "proof cold records=" << cold.records << " parents=" << cold.parents << std::endl;
    assert(cold.records <= 8 * count + 32 && cold.parents <= 4 * count + 32);
    uint64_t maxRecords = 0, maxParents = 0;
    for (size_t i = 1; i < count; ++i) {
        const auto before = index.batchWork();
        { std::ofstream file(filename, std::ios::app); file << result("r" + std::to_string(i), "a" + std::to_string(i), "T" + std::to_string(i)); }
        tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 512 * 1024);
        const auto after = index.batchWork();
        if (after.records - before.records > 32 || after.parents - before.parents > 8)
            std::cerr << "append " << i << " records=" << after.records - before.records << " parents=" << after.parents - before.parents << '\n';
        maxRecords = std::max(maxRecords, after.records - before.records); maxParents = std::max(maxParents, after.parents - before.parents);
        assert(after.records - before.records <= 32 && after.parents - before.parents <= 8);
    }
    assert(index.size() == 2 * count + 1);
    std::cout << "append maxima records=" << maxRecords << " parents=" << maxParents << std::endl;
    const auto beforeClose = index.batchWork();
    { std::ofstream file(filename, std::ios::app); file << message("next-api", "r0", "assistant", "\"closed\"", "next-api"); }
    { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 512 * 1024); }
    const auto afterClose = index.batchWork();
    std::cout << "close records=" << afterClose.records - beforeClose.records << " parents=" << afterClose.parents - beforeClose.parents << std::endl;
    assert(afterClose.records - beforeClose.records <= 32 && afterClose.parents - beforeClose.parents <= 8);
    // Remove the closing row for the oversized-source cases.
    { std::ofstream file(filename);
      file << message("u", "", "user", "\"prompt\"");
      for (size_t i = 0; i < count; ++i) file << call("a" + std::to_string(i), i ? "a" + std::to_string(i - 1) : "u", "api", "T" + std::to_string(i));
      for (size_t i = 0; i < count; ++i) file << result("r" + std::to_string(i), "a" + std::to_string(i), "T" + std::to_string(i)); }
    // More than the 32-member minimum bound: retain raw ancestry once rather
    // than repeatedly proving an oversized batch. Source main reads it too.
    Index bounded; tessera::JsonlReader input(filename, "claude"); refresh(bounded, input, 4096);
    assert(bounded.lazy() && bounded.size() == count + 2);
    const auto overflow = bounded.batchWork();
    std::cout << "overflow initial records=" << overflow.records << " parents=" << overflow.parents << std::endl;
    assert(overflow.records <= 8 * count + 32 && overflow.parents <= 4 * count + 32);
    for (size_t i = 0; i < bounded.size(); ++i) (void)bounded.entry(input, i);
    const auto walked = bounded.batchWork();
    std::cout << "overflow proof records=" << overflow.records << " parents=" << overflow.parents
        << " repeated records=" << walked.records - overflow.records << " parents=" << walked.parents - overflow.parents << std::endl;
    assert(walked.records - overflow.records <= 8 && walked.parents - overflow.parents <= 8);
    // Alternating paging across two oversized batches must retain both raw
    // intervals instead of evicting and re-proving one for each direction.
    { std::ofstream file(filename, std::ios::app);
      for (size_t i = 0; i < count; ++i) file << call("b" + std::to_string(i), i ? "b" + std::to_string(i - 1) : "r79", "api2", "S" + std::to_string(i));
      for (size_t i = 0; i < count; ++i) file << result("s" + std::to_string(i), "b" + std::to_string(i), "S" + std::to_string(i)); }
    tessera::JsonlReader two(filename, "claude"); refresh(bounded, two, 4096);
    const auto twoProofs = bounded.batchWork();
    assert(bounded.size() == 2 * (count + 1) + 1);
    for (size_t i = 0; i < bounded.size(); ++i) (void)bounded.entry(two, i);
    for (size_t i = bounded.size(); i-- > 0;) (void)bounded.entry(two, i);
    const auto twoWalks = bounded.batchWork();
    assert(twoWalks.records - twoProofs.records <= 8 && twoWalks.parents - twoProofs.parents <= 8);
    // Exhausting the bounded interval table chooses raw source ancestry
    // once. It must converge and agree with a fresh index, never retry proof.
    { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"");
      std::string prior = "u";
      for (size_t batch = 0; batch < 9; ++batch) {
          const auto tag = "batch" + std::to_string(batch);
          for (size_t i = 0; i < 20; ++i) file << call(tag + "a" + std::to_string(i), i ? tag + "a" + std::to_string(i - 1) : prior, tag, tag + "t" + std::to_string(i));
          for (size_t i = 0; i < 20; ++i) file << result(tag + "r" + std::to_string(i), tag + "a" + std::to_string(i), tag + "t" + std::to_string(i));
          prior = tag + "r19";
      } }
    Index many; tessera::JsonlReader manyInput(filename, "claude"); refresh(many, manyInput, 4096);
    assert(many.size() == 190);
    Index manyFresh; tessera::JsonlReader manyCold(filename, "claude"); refresh(manyFresh, manyCold, 4096);
    assert(starts(many, manyInput) == starts(manyFresh, manyCold));
    const Rows fork{message("fork", "u", "user", "\"rewound\""), call("fork-a", "fork", "new-api", "A"),
        call("fork-b", "fork-a", "new-api", "B"), result("fork-ra", "fork-a", "A"), result("fork-rb", "fork-b", "B")};
    for (const auto& row : fork) {
        { std::ofstream file(filename, std::ios::app); file << row; }
        tessera::JsonlReader input(filename, "claude"); refresh(many, input, 4096);
        Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, 4096);
        assert(starts(many, input) == starts(fresh, cold));
    }
    assert(many.size() == 6);
}
int main(int argc, char** argv) {
    const std::string mode = argc > 1 ? argv[1] : "all";
    char filename[] = "/tmp/tessera-claude-batch-XXXXXX";
    const int fd = ::mkstemp(filename); assert(fd >= 0); ::close(fd);
    if (mode == "all" || mode == "text-context") textContext(filename);
    if (mode == "all" || mode == "cold-revision") coldRevision(filename);
    if (mode == "all" || mode == "revised-batch") { revisedBatch(filename); dependencyRevisions(filename); }
    if (mode == "all" || mode == "cancellation-stress") cancellationStress(filename, argc > 2 ? unsigned(std::stoul(argv[2])) : 32);
    if (mode == "all" || mode == "long-append") longSelectedAppend(filename);
    if (mode == "all" || mode == "backing-budget") backingBudget(filename);
    if (mode == "all" || mode == "parent-cache-resume") parentCacheResume(filename);
    if (mode == "all" || mode == "canonical-parents") { canonicalParentSemantics(filename); canonicalRevisionCancellation(filename); }
    if (mode == "all" || mode == "uuid-parents") uuidParentSaturation(filename);
    if (mode == "all" || mode == "publication") cancelledPublication(filename, false);
    if (mode == "all" || mode == "publication-every-read") cancelledPublication(filename, true);
    if (mode == "all" || mode == "prefix-replacement") prefixReplacement(filename);
    if (mode == "all" || mode == "parent-saturation") parentSaturation(filename);
    if (mode == "all" || mode == "promotion") { textToolPromotion(filename); fastLeafFallbacks(filename); }
    if (mode == "all" || mode == "dependency-saturation") dependencySaturation(filename);
    if (mode == "all" || mode == "revision-stress") batchRevisionStress(filename, argc > 2 ? unsigned(std::stoul(argv[2])) : 64);
    if (mode == "all" || mode == "saturated") { saturatedAppends(filename); revisionCases(filename); }
    if (mode == "all" || mode == "tails") tailShapes(filename);
    if (mode == "all" || mode == "work") batchWorkBounds(filename);
    if (mode == "all" || mode == "replay") for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)}) {
        std::cerr << "batch replay budget=" << budget << "\n";
        for (size_t tools = 2; tools <= 4; ++tools) {
            std::vector<size_t> order; for (size_t i = 0; i < tools; ++i) order.push_back(i);
            do {
                if (budget != 128 * 1024 * 1024 && !std::is_sorted(order.begin(), order.end()) &&
                    !std::is_sorted(order.rbegin(), order.rend())) continue;
                Rows rows{message("u", "", "user", "\"prompt\"")};
                std::string parent = "u";
                for (size_t batch = 0; batch < 2; ++batch) {
                    const auto tag = std::to_string(batch), api = "api" + tag;
                    rows.push_back(message("thinking" + tag, parent, "assistant", "[{\"type\":\"thinking\",\"thinking\":\"consider\"}]", api));
                    parent = "thinking" + tag;
                    for (size_t i = 0; i < tools; ++i) {
                        const auto id = "a" + tag + std::to_string(i);
                        rows.push_back(call(id, parent, api, "t" + tag + std::to_string(i))); parent = id;
                    }
                    for (const auto i : order) {
                        rows.push_back("{\"type\":\"last-prompt\",\"lastPrompt\":\"metadata\"}\n");
                        parent = "r" + tag + std::to_string(i);
                        rows.push_back(result(parent, "a" + tag + std::to_string(i), "t" + tag + std::to_string(i)));
                    }
                    // Continue from the FIRST physically written result, even
                    // when that bypasses the last tool_use and later results.
                    parent = "r" + tag + std::to_string(order.front());
                }
                rows.push_back(message("next", parent, "assistant", "\"continued\"", "next-api"));
                replay(filename, rows, budget);
            } while (std::next_permutation(order.begin(), order.end()));
        }
        // The supplied recording: two batches, then thinking/text/context
        // and the next prompt, with uuid-less bookkeeping between answers.
        replay(filename, {
            message("root", "", "user", "\"prompt\""),
            call("893042", "root", "9dywi", "jS3C"), call("6af4d2", "893042", "9dywi", "Hhni"),
            result("b85c30", "893042", "jS3C"), result("10a049", "6af4d2", "Hhni"),
            "{\"type\":\"api-request\"}\n",
            message("8b7760", "10a049", "assistant", "[{\"type\":\"thinking\",\"thinking\":\"consider\"}]", "qxegR"),
            call("39e4fe", "8b7760", "qxegR", "TQJo"), call("fd076a", "39e4fe", "qxegR", "UKzR"),
            "{\"type\":\"last-prompt\"}\n", "{\"type\":\"ai-title\"}\n", "{\"type\":\"mode\"}\n",
            "{\"type\":\"permission-mode\"}\n", "{\"type\":\"session-owner\"}\n", "{\"type\":\"atis-latch\"}\n",
            result("4c7295", "39e4fe", "TQJo"), result("bf4bfd", "fd076a", "UKzR"), "{\"type\":\"api-request\"}\n",
            message("63bd63", "bf4bfd", "assistant", "[{\"type\":\"thinking\",\"thinking\":\"consider\"}]", "8w8hz"),
            message("7a2f61", "63bd63", "assistant", "\"reply\"", "8w8hz"),
            "{\"type\":\"system\",\"uuid\":\"e728d3\",\"parentUuid\":\"7a2f61\"}\n",
            "{\"type\":\"system\",\"uuid\":\"a83520\",\"parentUuid\":\"e728d3\"}\n",
            message("a72895", "a83520", "user", "\"next prompt\""), "{\"type\":\"file-history-snapshot\"}\n"
        }, budget);
        // Results can arrive between same-message assistant fragments too.
        replay(filename, {message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A"), result("ra", "a", "A"),
            call("b", "a", "api", "B"), result("rb", "b", "B"), message("next", "ra", "assistant", "\"next\"", "next-api")}, budget);
        replay(filename, {message("u", "", "user", "\"prompt\""), call("a0", "u", "api", "A0"),
            call("a1", "a0", "api", "A1"), call("a2", "a0", "api", "A2"), result("r1", "a1", "A1")}, budget);
        for (const auto& logical : {std::string("a"), std::string("ra")}) {
            { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << call("a", "u", "api", "A") <<
                call("b", "a", "api", "B") << result("ra", "a", "A") << result("rb", "b", "B"); }
            Index retained; { tessera::JsonlReader reader(filename, "claude"); refresh(retained, reader, budget); }
            const auto generation = retained.generation();
            { std::ofstream file(filename, std::ios::app); file <<
                "{\"type\":\"system\",\"subtype\":\"compact_boundary\",\"uuid\":\"boundary\",\"parentUuid\":null,\"logicalParentUuid\":\"" << logical << "\"}\n"; }
            { tessera::JsonlReader reader(filename, "claude"); refresh(retained, reader, budget); assert(retained.generation() == generation); }
            { std::ofstream file(filename, std::ios::app); file << message("summary", "boundary", "user", "\"summary\""); }
            tessera::JsonlReader reader(filename, "claude"); refresh(retained, reader, budget);
            std::vector<std::string> ids;
            for (size_t i = 0; i < retained.size(); ++i) ids.push_back(retained.entry(reader, i).id);
            const std::vector<std::string> expected = logical == "a" ? std::vector<std::string>{"u", "a", "boundary", "summary"} :
                std::vector<std::string>{"u", "a", "b", "ra", "rb", "boundary", "summary"};
            assert(ids == expected);
            assert((retained.generation() == generation) == (logical == "ra"));
            Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
            assert(starts(retained, reader) == starts(fresh, cold));
        }
        // Reusing an API ID across a prompt still starts a new batch after
        // the fork, including results preceding its later fragments.
        { std::ofstream file(filename); file << message("u", "", "user", "\"prompt\"") << call("a0", "u", "api", "old") <<
            message("p", "a0", "user", "\"edited\"") << call("a1", "a0", "api", "A") << result("r1", "a1", "A") <<
            call("a2", "a1", "api", "B") << result("r2", "a2", "B"); }
        { Index index; tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
          std::vector<std::string> ids;
          for (size_t i = 0; i < index.size(); ++i) ids.push_back(index.entry(reader, i).id);
          assert(ids == (std::vector<std::string>{"u", "a0", "a1", "r1", "a2", "r2"})); }
        forks(filename, budget);
    }
    if (mode == "all" || mode == "streaming" || mode == "injected") {
        for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)}) {
            if (mode != "injected") {
                replay(filename, streamingBatch(), budget);
                closedStreamingBatch(filename, budget);
            }
            if (mode != "streaming") injectedShapes(filename, budget);
        }
    }
    if (mode == "all" || mode == "contexts")
        for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(4096), size_t(128)}) batchContexts(filename, budget);
    if (mode == "all" || mode == "lazy-cost") lazyBatchCost(filename);
    if (mode == "all" || mode == "interrupt") {
        const Rows prefix{message("u", "", "user", "\"prompt\""), call("a", "u", "api", "A")};
        const Rows suffix{result("ra", "a", "A"), call("b", "ra", "api", "B")};
        for (const size_t budget : {size_t(128 * 1024 * 1024), size_t(128)}) for (size_t at = 1; at < 140; ++at) {
            { std::ofstream file(filename); for (const auto& row : prefix) file << row; }
            Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget); }
            const auto generation = index.generation();
            { std::ofstream file(filename, std::ios::app); for (const auto& row : suffix) file << row; }
            size_t calls = 0;
            try { tessera::JsonlReader reader(filename, "claude", -1, [&] { return ++calls == at; });
                index.refresh(reader, {}, budget);
            } catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled" || std::string(error.what()) == "readPending"); }
            // A second append arrives while the first rebuild may be suspended.
            { std::ofstream file(filename, std::ios::app); file << result("rb", "b", "B"); }
            tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, budget);
            assert(index.size() == 5 && index.generation() == generation);
            Index fresh; tessera::JsonlReader cold(filename, "claude"); refresh(fresh, cold, budget);
            assert(starts(index, reader) == starts(fresh, cold));
        }
    }
    if (mode == "all" || mode == "streaming") {
        { std::ofstream file(filename); for (const auto& row : streamingBatch()) file << row; }
        Index index; size_t yields = 0;
        for (;;) {
            tessera::JsonlReader reader(filename, "claude", -1, {},
                [remaining = size_t(12)](simdjson::dom::element value, bool truncated) mutable {
                    if (!remaining) throw std::runtime_error("readPending");
                    --remaining; return tessera::normalizeChainMetadata("claude", value, truncated);
                });
            try { index.refresh(reader, {}, 128); break; }
            catch (const std::runtime_error& error) { assert(std::string(error.what()) == "readPending"); assert(++yields < 2000); }
        }
        assert(yields && index.size() == streamingBatch().size());
        tessera::JsonlReader reader(filename, "claude");
        Index fresh; refresh(fresh, reader, 128 * 1024 * 1024);
        assert(starts(index, reader) == starts(fresh, reader));
    }
    if (mode == "all" || mode == "cost") {
        std::string parent;
        { std::ofstream file(filename);
          for (size_t i = 0; i < 1500; ++i) { const auto id = "p" + std::to_string(i);
            file << message(id, parent, "user", tessera::json::quote(std::string(64 * 1024, 'x'), 64 * 1024)); parent = id; }
        }
        Index index; { tessera::JsonlReader reader(filename, "claude"); refresh(index, reader, 128 * 1024 * 1024); }
        const auto generation = index.generation();
        const Rows batch{call("a", parent, "api", "A"), call("b", "a", "api", "B"), result("ra", "a", "A"),
            call("c", "ra", "api", "C"), result("rb", "b", "B"), result("rc", "c", "C"),
            context("event", "rc", "scheduled_task_fire"), injected("meta", "event"),
            message("next", "meta", "assistant", "\"continued\"", "next-api")};
        uint64_t total = 0; double seconds = 0;
        size_t decodedTotal = 0, maximumDecoded = 0;
        for (const auto& row : batch) {
            { std::ofstream file(filename, std::ios::app); file << row; }
            const auto before = std::chrono::steady_clock::now();
            size_t decoded = 0;
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++decoded; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            refresh(index, reader, 128 * 1024 * 1024);
            seconds += std::chrono::duration<double>(std::chrono::steady_clock::now() - before).count();
            total += reader.bytesRead();
            // Validation probes and new links are bounded. A cold rebuild
            // rereads the roughly 94 MiB prefix and exceeds this allowance.
            assert(reader.size() > 90 * 1024 * 1024);
            assert(reader.bytesRead() < 1024 * 1024);
            assert(index.generation() == generation);
            assert(decoded <= 32);
            decodedTotal += decoded; maximumDecoded = std::max(maximumDecoded, decoded);
        }
        std::cout << "batch append: file=" << std::ifstream(filename, std::ios::ate).tellg() << " bytes, append reads=" << total << " bytes, decodes=" << decodedTotal << " maxPerAppend=" << maximumDecoded << " seconds=" << seconds << '\n';
        assert(index.size() == 1500 + batch.size());

    }
    ::unlink(filename);
}
