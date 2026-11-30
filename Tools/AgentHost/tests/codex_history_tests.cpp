#include "CodexHistoryIndex.h"
#include "Json.h"
#include <cassert>
#include <fstream>
#include <iterator>
#include <unistd.h>

int main() {
    using Index = tessera::CodexHistoryIndex;
    char filename[] = "/tmp/tessera-codex-index-XXXXXX";
    const auto descriptor = ::mkstemp(filename); assert(descriptor >= 0); ::close(descriptor);
    const std::string meta = R"({"ordinal":0,"type":"session_meta","payload":{"id":"child","history_mode":"paginated","subagent_history_start_ordinal":2}})" "\n";
    auto item = [](size_t ordinal, const char* owner, const char* id, const char* body) {
        return std::string("{\"ordinal\":") + std::to_string(ordinal) +
            ",\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"thread_id\":" + tessera::json::quote(owner) +
            ",\"turn_id\":\"turn\",\"item\":{\"type\":\"AgentMessage\",\"id\":" + tessera::json::quote(id) +
            ",\"content\":[{\"type\":\"Text\",\"text\":" + tessera::json::quote(body) + "}]}}}\n";
    };
    auto refreshBudget = [&](Index& index, size_t budget) {
        for (;;) {
            try { tessera::JsonlReader reader(filename, "codex", -1, {}, Index::metadata); index.refresh(reader, {}, budget); return; }
            catch (const std::runtime_error& error) { if (std::string(error.what()) != "readPending") throw; }
        }
    };
    auto refresh = [&](Index& index) { refreshBudget(index, tessera::HistoryMetadataBudget::indexLimit); };
    auto selected = [&](Index& index, size_t position) {
        for (;;) {
            try { tessera::JsonlReader reader(filename, "codex", -1, {}, Index::metadata); return index.entry(reader, position); }
            catch (const std::runtime_error& error) { if (std::string(error.what()) != "readPending") throw; }
        }
    };
    // Total history is not a record-count admission budget. Content remains
    // paged even when metadata spans more than the former 20,000 entries.
    {
        std::ofstream file(filename);
        file << R"({"ordinal":0,"type":"session_meta","payload":{"id":"long","history_mode":"paginated"}})" "\n";
        for (size_t i = 1; i <= 20001; ++i)
            file << item(i, "long", ("large-" + std::to_string(i)).c_str(), "fixture");
    }
    Index overOldLimit; refresh(overOldLimit);
    assert(overOldLimit.size() == 20001 && selected(overOldLimit, 20000).id == "large-20001");
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "parent body") << item(2, "child", "a", "first"); }
    Index index; refresh(index);
    assert(index.paginated() && index.size() == 1 && selected(index, 0).id == "a");
    const auto generation = index.generation(); const auto firstOffset = selected(index, 0).start;
    { std::ofstream file(filename, std::ios::app); file << item(3, "child", "b", "second") << item(4, "child", "a", "revised"); }
    refresh(index);
    assert(index.generation() == generation && index.size() == 2);
    assert(selected(index, 0).ordinal == 2 && selected(index, 0).updatedOrdinal == 4 && selected(index, 0).start > firstOffset);
    assert(selected(index, 1).id == "b" && selected(index, 1).ordinal == 3);
    {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto& entry = selected(index, 0);
        assert(reader.readRecord(entry.start, entry.end).value.json.find("revised") != std::string::npos);
    }
    const auto bytes = index.bytes(); refresh(index); assert(index.bytes() == bytes && index.generation() == generation);
    // Paged history keeps the envelope's event time, as the full read does.
    {
        { std::ofstream file(filename); file << R"({"ordinal":0,"type":"session_meta","payload":{"id":"dated","history_mode":"paginated"}})" "\n"
            << R"({"timestamp":"2026-11-12T10:00:00.000Z","ordinal":1,"type":"event_msg","payload":{"type":"item_completed","thread_id":"dated","turn_id":"turn","item":{"type":"FileChange","id":"change","changes":{"/w/a.md":{"type":"update","unified_diff":"diff"}}}}})" "\n"; }
        Index dated; refresh(dated);
        assert(dated.size() == 1);
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto& entry = selected(dated, 0);
        assert(reader.readRecord(entry.start, entry.end).value.json.find(R"("timestamp":"2026-11-12T10:00:00.000Z")") != std::string::npos);
    }
    // Upstream skips rejected/blank complete lines without consuming an
    // ordinal. Keep explicit diagnostic rows, then accept its retried ordinal.
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context")
        << item(2, "child", "before", "before") << "not json\n\n"
        << item(3, "child", "after", "after"); }
    Index repaired; refresh(repaired);
    assert(repaired.size() == 4 && selected(repaired, 0).id == "before" && selected(repaired, 3).id == "after");
    for (size_t i = 1; i <= 2; ++i) {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto& entry = selected(repaired, i);
        const auto diagnostic = reader.readRecord(entry.start, entry.end);
        assert(diagnostic.value.disposition == "malformed" && diagnostic.value.visible);
    }
    const auto repairedGeneration = repaired.generation();
    refresh(repaired); assert(repaired.size() == 4 && repaired.generation() == repairedGeneration);
    // A corrupt line must not invent the ordinal of a lost valid event.
    { std::ofstream file(filename, std::ios::app); file << "broken\n" << item(5, "child", "gap", "gap"); }
    bool missingOrdinal = false;
    try { refresh(repaired); } catch (const std::runtime_error& error) {
        missingOrdinal = std::string(error.what()) == "codexOrdinalDiscontinuity";
    }
    assert(missingOrdinal && repaired.size() == 4 && repaired.generation() == repairedGeneration);
    for (const auto rejected : {
        "{}\n",
        R"({"ordinal":2,"type":"event_msg","payload":null})" "\n",
        R"({"ordinal":2,"type":"event_msg","payload":{"type":7}})" "\n",
        R"({"ordinal":2,"type":"response_item","payload":null})" "\n",
        R"({"ordinal":2,"type":"event_msg","payload":{"type":"item_completed","thread_id":"child","turn_id":"turn","item":{"type":"AgentMessage","content":[]}}})" "\n",
        R"({"ordinal":"bad","type":"event_msg","payload":{"type":"task_started"}})" "\n"
    }) {
        { std::ofstream file(filename); file << meta << item(1, "parent", "context", "context")
            << rejected << item(2, "child", "retried", "valid retry"); }
        Index recovered; refresh(recovered);
        assert(recovered.size() == 2 && selected(recovered, 1).ordinal == 2);
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        assert(reader.readRecord(selected(recovered, 0).start, selected(recovered, 0).end).value.disposition == "malformed");
    }
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context")
        << R"({"ordinal":2,"type":"event_msg","payload":{"type":"future_visible_event","message":"not understood"}})" "\n"
        << item(3, "child", "after-unknown", "after"); }
    Index unknown; refresh(unknown);
    assert(unknown.size() == 2 && selected(unknown, 0).id.empty() && selected(unknown, 1).id == "after-unknown");
    {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto diagnostic = reader.readRecord(selected(unknown, 0).start, selected(unknown, 0).end);
        assert(diagnostic.value.disposition == "unclassified" && diagnostic.value.visible);
    }
    // Codex writes no item and runs no hook when a person interrupts a turn.
    // Its root abort row (codex-cli 0.167+ shape) is selected and read as the
    // dated "Turn interrupted" status a legacy rollout shows; a turn start in
    // that shape stays unselected, neither a child's abort nor one copied from
    // the parent below historyStart is the thread's, and an abort in a shape this
    // reader doesn't know is a diagnostic that keeps its time and reason.
    { std::ofstream file(filename); file << meta
        << R"({"ordinal":1,"timestamp":"2026-11-24T00:20:00.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"parent-turn","reason":"interrupted","root_turn_id":"parent-turn"}})" "\n"
        << R"({"ordinal":2,"timestamp":"2026-11-24T00:30:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn","root_turn_id":"turn","started_at":1795480200,"model_context_window":258400,"collaboration_mode_kind":"default","turn_attribution":{"turn_id":"turn","root_turn_id":"turn"}}})" "\n"
        << item(3, "child", "before-abort", "working")
        << R"({"ordinal":4,"timestamp":"2026-11-24T00:31:08.334Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"turn","reason":"interrupted","root_turn_id":"turn","started_at":1795480200,"completed_at":1795480268,"duration_ms":68334}})" "\n"
        << R"({"ordinal":5,"timestamp":"2026-11-24T00:31:09.000Z","isSidechain":true,"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"child-turn","reason":"interrupted"}})" "\n"
        << R"({"ordinal":6,"timestamp":"2026-11-24T00:31:10.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"turn","reason":"replaced","future_field":true}})" "\n"
        << item(7, "child", "after-abort", "next"); }
    Index aborted; refresh(aborted);
    assert(aborted.size() == 4 && selected(aborted, 0).id == "before-abort" && selected(aborted, 1).id.empty() &&
        selected(aborted, 2).id.empty() && selected(aborted, 3).id == "after-abort");
    {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto abortEntry = selected(aborted, 1), futureEntry = selected(aborted, 2);
        const auto abort = reader.readRecord(abortEntry.start, abortEntry.end);
        const auto future = reader.readRecord(futureEntry.start, futureEntry.end);
        simdjson::dom::parser parser;
        const auto status = parser.parse(abort.value.json).value();
        assert(tessera::json::text(status, "type") == "system" && tessera::json::text(status, "text") == "Turn interrupted: interrupted");
        assert(tessera::json::text(status, "turnID") == "turn" && tessera::json::text(status, "timestamp") == "2026-11-24T00:31:08.334Z");
        assert(abort.value.disposition != "unclassified" && abort.value.providerID.empty());
        simdjson::dom::parser warningParser;
        const auto warning = warningParser.parse(future.value.json).value();
        assert(future.value.disposition == "unclassified" && tessera::json::text(warning, "type") == "unknown");
        assert(tessera::json::text(warning, "timestamp") == "2026-11-24T00:31:10.000Z" && tessera::json::text(warning, "reason") == "replaced");
        assert(tessera::json::text(warning, "sourceType").find("turn_aborted") != std::string::npos);
    }
    // Codex's TUI writes a request_user_input dialog as a function call and its
    // output, with no item and no hook: they are the only record of the person's
    // answers. Both rows are selected and read as the call and its result; another
    // tool's call or output, an output that isn't exactly the answers shape, and
    // the parent's dialog copied below historyStart stay unselected.
    { std::ofstream file(filename); file << meta
        << R"({"ordinal":1,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","arguments":"{\"questions\":[]}","call_id":"parent-call"}})" "\n"
        << item(2, "child", "before-question", "asking")
        << R"({"ordinal":3,"timestamp":"2026-11-24T03:57:05.764Z","type":"response_item","payload":{"type":"function_call","id":"fc_1","name":"request_user_input","arguments":"{\"questions\":[{\"header\":\"Accent\",\"id\":\"accent\",\"question\":\"Which accent?\",\"options\":[{\"label\":\"Indigo (Recommended)\",\"description\":\"Use indigo.\"},{\"label\":\"Amber\",\"description\":\"Use amber.\"}]}]}","call_id":"call_question"}})" "\n"
        << R"({"ordinal":4,"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"ls\"}","call_id":"call_exec"}})" "\n"
        << R"({"ordinal":5,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_exec","output":"{\"answers\":{\"accent\":{\"answers\":[\"Amber\"],\"extra\":1}}}"}})" "\n"
        << R"({"ordinal":6,"timestamp":"2026-11-24T03:58:54.341Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call_question","output":"{\"answers\":{\"accent\":{\"answers\":[\"Indigo (Recommended)\",\"user_note: keep it\"]}}}"}})" "\n"
        << R"({"ordinal":7,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_exec","output":"total 0"}})" "\n"
        << item(8, "child", "after-question", "answered"); }
    Index questioned; refresh(questioned);
    assert(questioned.size() == 4 && selected(questioned, 0).id == "before-question" && selected(questioned, 1).id.empty() &&
        selected(questioned, 2).id.empty() && selected(questioned, 3).id == "after-question");
    assert(selected(questioned, 1).ordinal == 3 && selected(questioned, 2).ordinal == 6);
    {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::completed);
        const auto callEntry = selected(questioned, 1), outputEntry = selected(questioned, 2);
        const auto call = reader.readRecord(callEntry.start, callEntry.end);
        const auto output = reader.readRecord(outputEntry.start, outputEntry.end);
        assert(call.value.disposition != "unclassified" && output.value.disposition != "unclassified");
        simdjson::dom::parser callParser, outputParser;
        const auto callJSON = callParser.parse(call.value.json).value();
        const auto outputJSON = outputParser.parse(output.value.json).value();
        const auto callBlock = simdjson::dom::array(tessera::json::get(callJSON, "blocks").get_array().value()).at(0).value();
        const auto resultBlock = simdjson::dom::array(tessera::json::get(outputJSON, "blocks").get_array().value()).at(0).value();
        assert(tessera::json::text(callBlock, "type") == "tool_call" && tessera::json::text(callBlock, "name") == "request_user_input");
        assert(tessera::json::text(callBlock, "toolCallID") == "call_question");
        assert(tessera::json::text(callBlock, "preview").find("\"id\":\"accent\"") != std::string::npos);
        assert(tessera::json::text(resultBlock, "type") == "tool_result" && tessera::json::text(resultBlock, "toolCallID") == "call_question");
        assert(tessera::json::text(resultBlock, "preview").find("user_note: keep it") != std::string::npos);
    }
    // The lazy window reads them the same way, through a revision scan.
    { std::ofstream file(filename); file << meta
        << R"({"ordinal":1,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","arguments":"{}","call_id":"parent-call"}})" "\n"
        << item(2, "child", "lazy-before", "asking"); }
    Index lazyQuestioned; refresh(lazyQuestioned); assert(lazyQuestioned.size() == 1);
    { std::ofstream file(filename, std::ios::app); file
        << R"({"ordinal":3,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","arguments":"{}","call_id":"call_lazy"}})" "\n"
        << R"({"ordinal":4,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_exec","output":" {\"answers\":{\"q\":{\"answers\":[\"A\"]}},\"more\":1}"}})" "\n"
        << R"({"ordinal":5,"type":"response_item","isSidechain":true,"payload":{"type":"function_call_output","call_id":"call_side","output":"{\"answers\":{}}"}})" "\n"
        << R"({"ordinal":6,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_lazy","output":" {\"answers\":{\"q\":{\"answers\":[\"A\"]}}}"}})" "\n"
        << item(7, "child", "lazy-after", "answered") << item(8, "child", "lazy-before", "revised"); }
    refreshBudget(lazyQuestioned, 4096);
    assert(lazyQuestioned.lazy() && lazyQuestioned.size() == 4);
    assert(selected(lazyQuestioned, 0).id == "lazy-before" && selected(lazyQuestioned, 0).updatedOrdinal == 8);
    assert(selected(lazyQuestioned, 1).ordinal == 3 && selected(lazyQuestioned, 2).ordinal == 6 && selected(lazyQuestioned, 3).id == "lazy-after");
    // A live append selects them the same way.
    { std::ofstream file(filename); file << meta
        << R"({"ordinal":1,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","arguments":"{}","call_id":"parent-call"}})" "\n"
        << item(2, "child", "live-before", "asking"); }
    Index live; refresh(live); assert(live.size() == 1);
    { std::ofstream file(filename, std::ios::app); file
        << R"({"ordinal":3,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","arguments":"{}","call_id":"call_live"}})" "\n"
        << R"({"ordinal":4,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_live","output":"{\"answers\":{}}"}})" "\n"
        << R"({"ordinal":5,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_live","output":"[]"}})" "\n"; }
    refresh(live);
    assert(live.size() == 3 && selected(live, 1).ordinal == 3 && selected(live, 2).ordinal == 4);
    { std::ofstream file(filename); file << meta << R"({"ordinal":1,"type":"session_meta","payload":{"id":"parent","history_mode":"paginated"}})" "\n" << item(2, "child", "own", "own body"); }
    Index inherited; refresh(inherited);
    assert(inherited.sessionID() == "child" && inherited.size() == 1 && selected(inherited, 0).id == "own");
    const auto pinnedGeneration = inherited.generation(); const auto pinnedEntry = selected(inherited, 0);
    { std::ofstream file(filename, std::ios::app); file << item(3, "child", "own", "revised") << item(4, "child", "new", "new body"); }
    refreshBudget(inherited, 4096);
    assert(inherited.lazy() && inherited.generation() == pinnedGeneration && inherited.size() == 2);
    assert(selected(inherited, 0).updatedOrdinal == 3 && selected(inherited, 0).start > pinnedEntry.start);
    refresh(inherited); assert(inherited.generation() == pinnedGeneration && inherited.size() == 2 && selected(inherited, 0).updatedOrdinal == 3);
    for (const auto raw : {
        R"({"ordinal":5,"type":"session_meta","payload":{"id":"fixture","history_mode":"paginated"}})" "\n",
        R"({"ordinal":0,"type":"session_meta","payload":{"id":"fixture","history_mode":"future"}})" "\n",
        R"({"ordinal":0,"type":"session_meta","payload":{"id":"fixture","history_mode":"paginated","history_base":{}}})" "\n",
        R"({"ordinal":0,"type":"event_msg","payload":{"type":"task_started"}})" "\n",
        R"({"type":"session_meta","payload":{"id":"fixture","history_mode":"paginated"}})" "\n"
    }) {
        { std::ofstream file(filename); file << raw; }
        Index bad; bool rejected = false;
        try { refresh(bad); } catch (const std::runtime_error&) { rejected = true; }
        assert(rejected);
    }
    { std::ofstream file(filename); file << R"({"type":"session_meta","payload":{"id":"old","history_mode":"legacy"}})" "\n"; }
    Index old; refresh(old); assert(!old.paginated() && old.sessionID() == "old");
    // Codex rollouts can carry a thread_settings_applied row that repeats the
    // preceding ordinal, with the counter continuing from that value. A repeat
    // is tolerated only on rows without transcript content: settings and
    // diagnostic rows, inside or above the inherited prefix, and under a lazy
    // refresh; a repeated session_meta or item row still fails closed.
    auto settings = [](size_t ordinal, const char* owner) {
        return std::string("{\"ordinal\":") + std::to_string(ordinal) +
            ",\"type\":\"event_msg\",\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":" + tessera::json::quote(owner) +
            ",\"thread_settings\":{\"model\":\"m\",\"cwd\":\"/x\",\"model_provider_id\":\"openai\",\"approval_policy\":\"on-request\","
            "\"approvals_reviewer\":\"user\",\"permission_profile\":{},\"collaboration_mode\":{},\"runtime_workspace_roots\":[],\"disabled_plugin_ids\":[]}}}\n";
    };
    auto rejectedWith = [&](const char* code) {
        Index bad; std::string caught;
        try { refresh(bad); } catch (const std::runtime_error& error) { caught = error.what(); }
        return caught == code;
    };
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context") << settings(1, "parent") << item(2, "child", "own", "own body"); }
    Index inheritedRepeat; refresh(inheritedRepeat);
    assert(inheritedRepeat.size() == 1 && selected(inheritedRepeat, 0).id == "own");
    { std::ofstream file(filename); file << meta << R"({"ordinal":1,"type":"session_meta","payload":{"id":"parent","history_mode":"paginated"}})" "\n"
        << R"({"ordinal":1,"type":"session_meta","payload":{"id":"grandparent","history_mode":"paginated"}})" "\n" << item(2, "child", "own", "own body"); }
    assert(rejectedWith("codexOrdinalDiscontinuity"));
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context") << item(2, "child", "before", "before")
        << R"({"ordinal":2,"type":"event_msg","payload":{"type":"future_visible_event","message":"not understood"}})" "\n" << item(3, "child", "after", "after"); }
    Index diagnosticRepeat; refresh(diagnosticRepeat);
    assert(diagnosticRepeat.size() == 3 && selected(diagnosticRepeat, 0).id == "before" && selected(diagnosticRepeat, 1).id.empty() && selected(diagnosticRepeat, 2).id == "after");
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context") << item(2, "child", "a", "first"); }
    Index lazyRepeat; refresh(lazyRepeat); assert(lazyRepeat.size() == 1);
    { std::ofstream file(filename, std::ios::app); file << settings(2, "child") << item(3, "child", "b", "second") << item(4, "child", "a", "revised"); }
    refreshBudget(lazyRepeat, 4096);
    assert(lazyRepeat.lazy() && lazyRepeat.size() == 2 && selected(lazyRepeat, 0).updatedOrdinal == 4 && selected(lazyRepeat, 1).id == "b");
    { std::ofstream file(filename); file << meta << item(1, "parent", "inherited", "context") << item(2, "child", "a", "first") << item(2, "child", "b", "second"); }
    assert(rejectedWith("codexOrdinalDiscontinuity"));
    const std::string legacyMeta = R"({"type":"session_meta","payload":{"id":"old","history_mode":"legacy"}})" "\n";
    const std::string begin = R"({"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}})" "\n";
    auto legacy = [](bool event, const char* role, const std::string& body) {
        const auto text = tessera::json::quote(body, body.size());
        if (event) return std::string(R"({"type":"event_msg","payload":{"type":)") + tessera::json::quote(std::string(role) == "user" ? "user_message" : "agent_message") + ",\"message\":" + text + "}}\n";
        return std::string(R"({"type":"response_item","payload":{"type":"message","role":)") + tessera::json::quote(role) + ",\"content\":[{\"type\":\"input_text\",\"text\":" + text + "}]}}\n";
    };
    { std::ofstream file(filename); file << legacyMeta << begin << legacy(false, "user", "same") << legacy(true, "user", "same")
        << legacy(true, "assistant", "reply"); }
    Index mirrored; refresh(mirrored);
    assert(mirrored.indexed() && !mirrored.paginated() && mirrored.size() == 4 && mirrored.mirroredRecords() == 1);
    const auto legacyGeneration = mirrored.generation(); const auto legacyTail = selected(mirrored, 3).start;
    { std::ofstream file(filename, std::ios::app); file << legacy(false, "assistant", "reply") << begin
        << legacy(true, "user", "same") << legacy(true, "user", "same")
        << legacy(false, "user", "same") << legacy(false, "user", "same"); }
    refresh(mirrored);
    assert(mirrored.generation() == legacyGeneration && selected(mirrored, 3).start == legacyTail);
    assert(mirrored.size() == 7 && mirrored.mirroredRecords() == 4);
    // Same preview is insufficient proof: differing suffixes remain visible.
    const std::string shared(20000, 'x');
    { std::ofstream file(filename, std::ios::app); file << begin << legacy(false, "assistant", shared + "a") << legacy(true, "assistant", shared + "b"); }
    refresh(mirrored); assert(mirrored.size() == 10 && mirrored.mirroredRecords() == 4);
    const auto legacyCount = mirrored.size(), legacyBytes = mirrored.bytes();
    { std::ofstream file(filename, std::ios::app); file << legacy(true, "assistant", "capacity"); }
    (void)legacyBytes;
    refreshBudget(mirrored, 4096);
    assert(mirrored.lazy() && mirrored.size() == legacyCount + 1 && mirrored.generation() == legacyGeneration);
    refresh(mirrored); assert(mirrored.size() == legacyCount + 1);
    { std::ofstream file(filename, std::ios::app); file << legacy(false, "assistant", "capacity"); }
    refresh(mirrored); assert(mirrored.size() == legacyCount + 1 && mirrored.mirroredRecords() == 5);
    // Malformed physical records remain a visible diagnostic, not EOF.
    { std::ofstream file(filename, std::ios::app); file << "not json\n" << legacy(true, "assistant", "after malformed"); }
    refresh(mirrored); assert(mirrored.size() == legacyCount + 3);
    { std::ofstream file(filename); file << legacyMeta << begin; for (int i = 0; i < 150; ++i)
        file << legacy(false, "assistant", std::to_string(i)) << legacy(true, "assistant", std::to_string(i)); }
    Index legacyResumed; size_t legacyChecks = 0;
    try { tessera::JsonlReader reader(filename, "codex", -1, {}, Index::metadata); legacyResumed.refresh(reader, [&] { return ++legacyChecks == 23; }); }
    catch (const std::runtime_error& error) { assert(std::string(error.what()) == "cancelled"); }
    assert(legacyResumed.size() > 2 && legacyResumed.size() < 152);
    refresh(legacyResumed); assert(legacyResumed.size() == 152 && legacyResumed.mirroredRecords() == 150);
    // The service hands the reader and refresh one cancellation flag. The
    // boundary witness still completes, so the next refresh resumes the
    // committed prefix instead of rebuilding from the first byte.
    Index sharedResumed; size_t sharedChecks = 0; bool sharedCancelled = false;
    try {
        tessera::JsonlReader reader(filename, "codex", -1, [&] { return sharedChecks >= 23; }, Index::metadata);
        sharedResumed.refresh(reader, [&] { return ++sharedChecks >= 23; });
    } catch (const std::runtime_error& error) { sharedCancelled = std::string(error.what()) == "cancelled"; }
    assert(sharedCancelled && sharedResumed.size() > 2 && sharedResumed.size() < 152);
    const auto sharedGeneration = sharedResumed.generation();
    refresh(sharedResumed); assert(sharedResumed.generation() == sharedGeneration && sharedResumed.size() == 152);
    // Positional annotations can exclude injected fragments from the visible
    // response. Raw concatenation is then not proof of authored equality.
    { std::ofstream file(filename); file << legacyMeta
        << R"({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"A"},{"type":"input_text","text":"B"}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["context.environment","user.text"]}}})" "\n"
        << legacy(true, "user", "AB"); }
    Index annotated; refresh(annotated); assert(annotated.size() == 3 && annotated.mirroredRecords() == 0);
    // Cancellation leaves committed batches resumable, including revisions.
    { std::ofstream file(filename); file << meta; for (size_t i = 1; i < 401; ++i) file << item(i, "child", ("id" + std::to_string(i)).c_str(), "fixture"); }
    Index resumed; size_t checks = 0; bool cancelled = false;
    try {
        tessera::JsonlReader reader(filename, "codex", -1, {}, Index::metadata);
        resumed.refresh(reader, [&] { return ++checks == 3; });
    } catch (const std::runtime_error& error) { cancelled = std::string(error.what()) == "cancelled"; }
    assert(cancelled); const auto resumableGeneration = resumed.generation(); refresh(resumed);
    assert(resumed.generation() == resumableGeneration && resumed.size() == 399);
    // A same-width interior rewrite that also appends keeps the stat's growth
    // and the boundary witness. The record contradicting its proof fails once
    // and the next refresh rebuilds, rather than every read failing.
    {
        std::string content;
        { std::ifstream file(filename, std::ios::binary); content.assign(std::istreambuf_iterator<char>(file), {}); }
        const auto at = content.find("\"id10\""); assert(at != std::string::npos);
        content.replace(at + 1, 4, "idXX");
        content += item(401, "child", "id401", "fixture");
        { std::fstream file(filename, std::ios::in | std::ios::out | std::ios::binary); file << content; }
        refresh(resumed); assert(resumed.generation() == resumableGeneration && resumed.size() == 400);
        size_t contradictions = 0;
        for (size_t i = 0; i < resumed.size() && !contradictions; ++i)
            try { (void)selected(resumed, i); }
            catch (const std::runtime_error& error) { assert(std::string(error.what()) == "sourceChanged"); ++contradictions; }
        assert(contradictions == 1);
        refresh(resumed); assert(resumed.generation() != resumableGeneration && resumed.size() == 400);
        for (size_t i = 0; i < resumed.size(); ++i) (void)selected(resumed, i);
    }
    refreshBudget(resumed, 4096);
    assert(resumed.lazy());
    {
        tessera::JsonlContinuation io;
        tessera::JsonlContinuation::Scope scope(io);
        tessera::JsonlContinuation::Clock::duration indexTime{};
        io.beginSlice(1, &indexTime);
        const auto older = selected(resumed, 0);
        const auto rebuilt = indexTime;
        assert(rebuilt.count() > 0 && selected(resumed, 0).ordinal == older.ordinal && indexTime == rebuilt);
    }
    // A 64 MiB read slice ends inside the next record, evicting the last
    // admitted boundary. Canonical indexing must still witness and commit
    // that prefix, then resume without missing or duplicating ordinals.
    {
        std::ofstream file(filename);
        file << R"({"ordinal":0,"type":"session_meta","payload":{"id":"large","history_mode":"paginated"}})" "\n";
        const std::string opaque(4 * 1024 * 1024, 'x');
        for (size_t i = 1; i <= 20; ++i) {
            file << "{\"ordinal\":" << i << ",\"type\":\"world_state\",\"payload\":{\"full\":false,\"state\":\"" << opaque << "\"}}\n";
        }
        file << item(21, "large", "after-slice", "admitted after continuation");
    }
    Index sliced; refresh(sliced);
    assert(sliced.paginated() && sliced.size() == 1 && selected(sliced, 0).ordinal == 21);
    // Yielded summary indexes remain owned even after another read clears
    // transient pins. Explicit pressure must not reset their generations.
    tessera::CodexHistoryCache pendingCache;
    refresh(pendingCache.get("pending-summary"));
    const auto pendingGeneration = pendingCache.get("pending-summary").generation();
    pendingCache.hold("pending-summary");
    pendingCache.pending(pendingCache.readPaths()); pendingCache.beginRead();
    for (size_t i = 0; i < 30; ++i) pendingCache.get("summary-churn-" + std::to_string(i));
    assert(pendingCache.get("pending-summary").generation() == pendingGeneration);
    std::set<std::string> allPending;
    for (size_t i = 0; i < 24; ++i) {
        const auto key = "admitted-" + std::to_string(i);
        pendingCache.get(key); allPending.insert(key); pendingCache.pending(allPending);
    }
    // More pinned sources choose bounded reconstruction rather than permanent
    // refusal at an unrelated fixed cache-entry count.
    pendingCache.get("not-admitted");
    pendingCache.pending({}); pendingCache.get("released-admission");
    ::unlink(filename);
}
