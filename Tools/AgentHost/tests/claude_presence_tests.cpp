#include "Normalize.h"
#include "Json.h"
#include "BoundedJson.h"
#include "JsonlReader.h"
#include <unistd.h>
#include <array>
#include <cassert>
#include <fstream>
#include <iostream>
#include <set>

namespace {
using Element = simdjson::dom::element;
size_t checked = 0, generated = 0, oversized = 0, invalidDOM = 0;
bool unique(Element value) {
    if (!value.is_object()) return false;
    std::set<std::string_view> keys;
    for (const auto field : value.get_object().value()) if (!keys.insert(field.key).second) return false;
    return true;
}
void check(Element value, bool cut = false) {
    tessera::resetChainProofWork();
    const auto display = tessera::normalize("claude", value, cut);
    const auto work = tessera::chainProofWork();
    if (work.materializedIDs) std::cerr << "display materialized IDs=" << work.materializedIDs << std::endl;
    assert(work.materializedIDs == 0);
    assert(display.chainToolUses.capacity() == 0 && display.chainToolResults.capacity() == 0);
    assert(display.chainMessageID.capacity() == std::string().capacity());
    const auto metadata = tessera::normalizeChainMetadata("claude", value, cut);
    assert(display.chainHasMessageID == !metadata.chainMessageID.empty());
    assert(display.chainHasToolUses == !metadata.chainToolUses.empty());
    assert(display.chainHasToolResults == !metadata.chainToolResults.empty());
    // An independent allocating oracle pins duplicate-key semantics when
    // both production paths share the optimized uniqueness checker.
    std::array<bool, 3> expected{};
    const auto message = tessera::json::get(value, "message");
    size_t messages = 0;
    for (const auto field : value.get_object().value()) messages += field.key == "message";
    if (metadata.chainMain && messages == 1 && unique(message)) {
        const bool assistant = tessera::json::text(value, "type") == "assistant";
        const auto id = tessera::json::text(message, "id");
        expected[0] = assistant && !id.empty() && id.size() <= 256;
        const auto content = tessera::json::get(message, "content");
        bool pure = !assistant && content.is_array(), any = false;
        if (content.is_array()) for (const auto block : content.get_array().value()) {
            const auto kind = tessera::json::text(block, "type");
            const auto tool = tessera::json::text(block, assistant ? "id" : "tool_use_id");
            const bool valid = unique(block) && !tool.empty() && tool.size() <= 256;
            expected[1] = expected[1] || (assistant && kind == "tool_use" && valid);
            if (kind == "tool_result" && valid) any = true;
            else pure = false;
        }
        expected[2] = pure && any;
    }
    assert(display.chainHasMessageID == expected[0] && display.chainHasToolUses == expected[1] && display.chainHasToolResults == expected[2]);
    ++checked;
}
void walk(Element value) {
    if (value.is_object()) {
        const auto type = tessera::json::text(value, "type");
        if (type == "user" || type == "assistant" || type == "system" || type == "progress" || type == "attachment") check(value);
        for (const auto field : value.get_object().value()) walk(field.value);
    } else if (value.is_array()) for (const auto item : value.get_array().value()) walk(item);
}
void sample(const std::string& raw) {
    simdjson::dom::parser parser;
    if (raw.size() <= tessera::BoundedJson::maximumDocument) check(parser.parse(raw).value());
    else {
        tessera::BoundedJson bounded; bounded.feed(raw);
        assert(!bounded.malformed() && !bounded.unsupported());
        check(parser.parse(bounded.json()).value(), bounded.truncated()); ++oversized;
    }
    ++generated;
}
std::string record(bool assistant, const std::string& content, const std::string& extra = {}, const std::string& messageExtra = {}) {
    return "{\"type\":\"" + std::string(assistant ? "assistant" : "user") + "\",\"uuid\":\"u\",\"message\":{\"id\":\"api\",\"content\":" + content + messageExtra + "}" + extra + "}";
}
}
int main(int argc, char** argv) {
    for (const bool assistant : {false, true}) {
        std::string content = "[";
        for (size_t i = 0; i < 10000; ++i) {
            if (i) content += ',';
            content += assistant ? "{\"type\":\"tool_use\",\"id\":\"t" + std::to_string(i) + "\",\"name\":\"Read\",\"input\":{}}" :
                "{\"type\":\"tool_result\",\"tool_use_id\":\"t" + std::to_string(i) + "\",\"content\":\"done\"}";
        }
        content += ']';
        const auto raw = record(assistant, content);
        simdjson::dom::parser parser; const auto value = parser.parse(raw).value();
        check(value);
        tessera::resetChainProofWork(); tessera::normalize("claude", value, false);
        assert(tessera::chainProofWork().keyAllocations == 0);
    }
    std::vector<std::string> ids{"null", "false", "42", "[]", "{}", "\"\"", "\"valid\""};
    for (size_t size : {size_t(255), size_t(256), size_t(257)}) ids.push_back(tessera::json::quote(std::string(size, 'x'), size));
    ids.push_back(R"("escaped\u0000id")");
    for (const bool assistant : {false, true}) for (const auto& id : ids) {
        const std::string type = assistant ? "tool_use" : "tool_result", key = assistant ? "id" : "tool_use_id";
        auto api = record(assistant, "[{\"type\":\"" + type + "\",\"" + key + "\":\"ok\"}]");
        const std::string apiField = "\"id\":\"api\"";
        api.replace(api.find(apiField), apiField.size(), "\"id\":" + id);
        sample(api);
        for (const auto& duplicate : {std::string(), ",\"" + key + "\":\"second\"", std::string(",\"type\":\"text\"")}) {
            const auto block = "{\"type\":\"" + type + "\",\"" + key + "\":" + id + duplicate + "}";
            const auto valid = "{\"type\":\"" + type + "\",\"" + key + "\":\"ok\"}";
            for (const auto& content : {"[" + block + "]", "[" + valid + "," + block + "]", "[" + block + "," + valid + "]",
                    "[" + valid + ",{\"type\":\"text\",\"text\":\"mixed\"}," + valid + "]"}) {
                for (const auto& extra : {std::string(), std::string(",\"isMeta\":true"), std::string(",\"isSidechain\":true"), std::string(",\"teamName\":\"team\"")})
                    sample(record(assistant, content, extra));
                sample(record(assistant, content, {}, ",\"id\":" + id));
                sample(record(assistant, content, {}, ",\"content\":[]"));
            }
        }
    }
    for (const bool assistant : {false, true}) {
        const auto valid = assistant ? R"({"type":"tool_use","id":"ok"})" : R"({"type":"tool_result","tool_use_id":"ok"})";
        std::string wide;
        for (size_t i = 0; i < 40; ++i) wide += ",\"key" + std::to_string(i) + "\":null";
        for (const auto& suffix : {std::string(), std::string(",\"key0\":0"), std::string(",\"k\\u0065y0\":0")}) {
            sample(record(assistant, "[" + std::string(valid) + "]", {}, wide + suffix));
            sample(record(assistant, "[" + std::string(valid).substr(0, std::string(valid).size() - 1) + wide + suffix + "}]"));
        }
        for (const auto& content : {std::string("[]"), std::string("null"), std::string("{}"), std::string("\"text\"")}) sample(record(assistant, content));
        sample(record(assistant, "[" + std::string(valid) + "]", ",\"message\":{}"));
        sample(record(assistant, "[" + std::string(valid) + "]", {}, ",\"padding\":\"" + std::string(2 * 1024 * 1024, 'x') + "\""));
        sample(record(assistant, "[" + std::string(valid) + "]", {}, ",\"id\":\"" + std::string(2 * 1024 * 1024, 'x') + "\""));
    }
    size_t inputs = 0;
    if (argc == 2) {
        std::ifstream input(argv[1]); size_t length;
        while (input >> length) {
            assert(input.get() == '\n'); std::string raw(length, '\0'); assert(input.read(raw.data(), length));
            simdjson::dom::parser parser; Element value;
            if (parser.parse(raw).get(value)) {
                // Harvested provider tests also contain numbers outside the
                // DOM's range. Both reader projections must reject them alike.
                char path[] = "/tmp/tessera-presence-invalid-XXXXXX";
                const auto fd = ::mkstemp(path); assert(fd >= 0); ::close(fd);
                { std::ofstream output(path); output << raw << '\n'; }
                tessera::JsonlReader displayReader(path, "claude");
                tessera::JsonlReader metadataReader(path, "claude", -1, {}, [](Element source, bool cut) {
                    return tessera::normalizeChainMetadata("claude", source, cut);
                });
                const auto display = displayReader.readRecord(0, raw.size() + 1).value;
                const auto metadata = metadataReader.readRecord(0, raw.size() + 1).value;
                assert(display.json == metadata.json && display.disposition == "malformed");
                assert(!display.chainHasMessageID && !display.chainHasToolUses && !display.chainHasToolResults);
                assert(metadata.chainMessageID.empty() && metadata.chainToolUses.empty() && metadata.chainToolResults.empty());
                assert(!::unlink(path)); ++invalidDOM;
            } else walk(value);
            ++inputs;
        }
        assert(input.eof());
    }
    std::cout << "presence checked=" << checked << " generated=" << generated << " oversized=" << oversized << " corpusInputs=" << inputs << " invalidDOM=" << invalidDOM << std::endl;
}
