#include "ClaudeChainIndex.h"
#include "Json.h"
#include <cassert>
#include <csignal>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <random>
#include <sstream>
#include <unistd.h>

static std::string uuid(std::mt19937_64& random) {
    std::ostringstream hex; hex << std::hex << std::setfill('0') << std::setw(16) << random() << std::setw(16) << random();
    const auto value = hex.str();
    return value.substr(0, 8) + '-' + value.substr(8, 4) + '-' + value.substr(12, 4) + '-' + value.substr(16, 4) + '-' + value.substr(20);
}
static std::string row(const std::string& id, const std::string& parent, bool authored) {
    return "{\"type\":\"" + std::string(authored ? "user" : "assistant") + "\",\"uuid\":\"" + id +
        "\",\"parentUuid\":" + (parent.empty() ? "null" : tessera::json::quote(parent)) +
        (authored ? ",\"message\":{\"content\":\"selected\"}}\n" : ",\"isSidechain\":true,\"message\":{\"content\":\"off-path\"}}\n");
}
static char filename[] = "/tmp/tessera-exhausted-XXXXXX";
// A failed assert aborts without unwinding; remove the 10-19 MB transcript first.
static void removeOnAbort(int signal) { ::unlink(filename); std::signal(signal, SIG_DFL); std::raise(signal); }
int main(int argc, char** argv) {
    const bool measure = argc > 1 && std::string(argv[1]) == "measure";
    const auto descriptor = ::mkstemp(filename); assert(descriptor >= 0); ::close(descriptor);
    std::signal(SIGABRT, removeOnAbort);
    for (const size_t noise : {size_t(60000), size_t(110000)}) {
        std::mt19937_64 random(0x4558484155535400ULL + noise);
        const size_t depth = noise == 60000 ? 400 : 800;
        std::string parent;
        { std::ofstream file(filename);
            for (size_t i = 0; i < noise; ++i) file << row(uuid(random), uuid(random), false);
            for (size_t i = 0; i < depth; ++i) { const auto id = uuid(random); file << row(id, parent, true); parent = id; }
        }
        tessera::ClaudeChainIndex index;
        { tessera::JsonlReader reader(filename, "claude"); index.refresh(reader, {}, 65536); }
#ifndef HOST_HEAD
        assert(index.lazy() && !index.parentNameEnd() && !index.backingBytes());
#endif
        const auto generation = index.generation();
        for (size_t append = 0; append < 2; ++append) {
            const auto id = uuid(random);
            { std::ofstream file(filename, std::ios::app); file << row(id, parent, true); }
            size_t decodes = 0;
            tessera::JsonlReader reader(filename, "claude", -1, {}, [&](simdjson::dom::element value, bool truncated) {
                ++decodes; return tessera::normalizeChainMetadata("claude", value, truncated);
            });
            index.refresh(reader, {}, 65536);
            std::cout << "exhausted noise=" << noise << " depth=" << depth << " append=" << append
                << " decodes=" << decodes << " bytes=" << reader.bytesRead() << std::endl;
            assert(index.generation() == generation && index.size() == depth + append + 1);
            // Without exact backing, an append scans the source (a refusal would
            // freeze large transcripts), and each ancestor lookup searches back
            // from the end: about rows + depth^2/2 + 50*depth decodes, quadratic
            // in the selected path. That cost is accepted and still open; this
            // guards only against regressing toward HEAD's (281,706 decodes and
            // 40.1 MB here at 60,000/400, where the branch needs 160,968 and 15.0 MB).
            const size_t rows = noise + depth + append + 1;
            std::ifstream sized(filename, std::ios::binary | std::ios::ate);
            const auto fileBytes = static_cast<size_t>(sized.tellg());
            if (!measure) {
                assert(decodes <= rows + depth * depth / 2 + 64 * depth);
                assert(reader.bytesRead() <= 2 * fileBytes);
            }
            assert(index.entry(reader, index.size() - 1).id == id);
            parent = id;
        }
        tessera::ClaudeChainIndex fresh; tessera::JsonlReader cold(filename, "claude"); fresh.refresh(cold, {}, 65536);
        assert(fresh.size() == index.size());
        tessera::JsonlReader reader(filename, "claude");
        for (size_t ordinal = index.size(); ordinal-- > 0;) assert(index.entry(reader, ordinal).start == fresh.entry(cold, ordinal).start);
    }
    assert(!::unlink(filename));
}
