#include "WindowPageReader.h"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <unistd.h>

int main(int argc, char** argv) {
    const bool measure = argc > 1 && std::string(argv[1]) == "measure";
    char temporary[] = "/tmp/tessera-page-decodes-XXXXXX";
    assert(::mkdtemp(temporary));
    const std::filesystem::path root(temporary);
    struct Cleanup { std::filesystem::path root; ~Cleanup() { std::filesystem::remove_all(root); } } cleanup{root};
    ::setenv("CLAUDE_CONFIG_DIR", (root / "claude").c_str(), 1);
    ::setenv("PI_CODING_AGENT_DIR", (root / "pi").c_str(), 1);
    for (const std::string mode : {"compact", "large", "linear", "lazy", "pi", "pi1"}) {
        const bool pi1 = mode == "pi1", pi = mode == "pi" || pi1, linear = mode == "linear", lazy = mode == "lazy";
        const std::string provider = pi ? "pi" : "claude";
        const auto path = root / provider / (pi ? "sessions/project/session.jsonl" : "projects/project/session.jsonl");
        std::filesystem::create_directories(path.parent_path());
        const std::string padding(mode == "large" ? 512 * 1024 : 0, 'x');
        { std::ofstream file(path);
            if (pi) file << "{\"type\":\"session\",\"version\":" << (pi1 ? 1 : 3) << ",\"id\":\"session\",\"cwd\":\"/synthetic\"}\n";
            // A disconnected sidechain prevents the linear fast path.
            if (!linear) file << (pi ? R"({"type":"message","id":"side","parentId":null,"message":{"role":"user","content":"side"}})" :
                R"({"type":"assistant","uuid":"side","parentUuid":null,"isSidechain":true,"message":{"content":"side"}})") << '\n';
            for (size_t i = 0; i < 100; ++i) {
                if (pi1) { file << R"({"type":"message","message":{"role":"user","content":"small preview"}})" << '\n'; continue; }
                file << "{\"type\":\"" << (pi ? "message" : "user") << "\",\"" << (pi ? "id" : "uuid") << "\":\"r" << i
                    << "\",\"" << (pi ? "parentId" : "parentUuid") << "\":" << (i ? "\"r" + std::to_string(i - 1) + "\"" : "null")
                    << ",\"message\":{\"role\":\"user\",\"content\":\"small preview\"},\"padding\":\"" << padding << "\"}\n";
            }
        }
        tessera::Catalog catalog; tessera::CodexServer codex;
        const auto source = catalog.resolve(provider, path.string());
        tessera::ClaudeChainCache chains;
        auto& index = chains.get(pi ? "pi:" + source.path : source.path);
        { tessera::JsonlReader reader(source.path, provider); index.refresh(reader, {}, (linear || lazy) ? 128 : 128 * 1024 * 1024, pi, pi ? "session" : ""); }
        assert(index.linear() == linear);
        tessera::WindowPageReader reader(catalog, codex, {}, &chains);
        uint64_t revision = 0;
        tessera::JsonlContinuation continuation;
        tessera::JsonlContinuation::Scope scope(continuation);
        tessera::WindowRead page;
        size_t slices = 0;
        for (;;) {
            continuation.beginSlice(); continuation.testSliceDeadline(false); ++slices;
            try { page = reader.read(source, "", std::nullopt, false, 100, revision); break; }
            catch (const std::runtime_error& error) {
                if (std::string(error.what()) != "readPending" || slices >= 4) throw;
            }
        }
        std::cout << mode << " records=" << page.segment.records.size() << " decodes=" << continuation.recordsDecoded() << " bytes=" << continuation.bytesRead() << " slices=" << slices << std::endl;
        assert(page.segment.records.size() == 100);
        if (!measure) {
            // HEAD's linear locator scans once before decoding its page; Pi
            // also reads its identity header. Neither needs a third decode.
            assert(continuation.recordsDecoded() <= (linear || lazy ? 200u : pi1 ? 103u : pi ? 102u : 100u));
            assert(continuation.bytesRead() <= (mode == "large" ? 60u * 1024 * 1024 : 65536u));
            assert(slices == 1);
        }
        for (const auto& record : page.segment.records) {
#ifndef HOST_HEAD
            assert(record.value.chainToolUses.capacity() == 0 && record.value.chainToolResults.capacity() == 0);
            assert(record.value.chainMessageID.capacity() <= std::string().capacity());
#endif
            assert(record.value.providerID == (pi1 ? "v1:" + std::to_string(record.sourceByteOffset) :
                "r" + std::to_string(record.end - 1 - (pi ? 1 : 0))));
        }
    }
}
