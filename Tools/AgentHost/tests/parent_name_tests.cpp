#include "ParentNameIndex.h"
#include "HistoryMetadataBudget.h"
#include <cassert>
#include <csignal>
#include <sys/resource.h>
#include <filesystem>
#include <iomanip>
#include <iostream>
#include <random>
#include <set>
#include <sstream>
#include <unistd.h>

static std::string name(const std::string& hex) {
    return hex.substr(0, 8) + '-' + hex.substr(8, 4) + '-' + hex.substr(12, 4) + '-' + hex.substr(16, 4) + '-' + hex.substr(20);
}
int main() {
    char directory[] = "/tmp/tessera-parent-names-XXXXXX"; assert(::mkdtemp(directory));
    {
        tessera::ParentNameIndex index(directory); assert(index.available());
        assert(std::filesystem::is_empty(directory));
        std::set<std::string> expected;
        auto add = [&](const std::string& value) {
            const auto before = index.work(); const auto disk = index.diskBytes();
            const bool fresh = expected.insert(value).second;
            index.observe(value, expected.size()); assert(index.available());
            assert(index.work().reads - before.reads <= 258);
            assert(index.work().bytesRead - before.bytesRead <= 258 * 40);
            assert(index.work().writes - before.writes <= 3);
            assert(index.work().bytesWritten - before.bytesWritten <= 3 * 40);
            assert(index.diskBytes() == (fresh ? (disk ? disk + 80 : 40) : disk));
        };
        const auto zero = name(std::string(32, '0')); add(zero);
        for (unsigned bit = 0; bit < 128; ++bit) {
            auto hex = std::string(32, '0'); hex[bit / 4] = "8421"[bit % 4]; add(name(hex));
        }
        const auto before = index.work(); assert(index.contains(zero) == true);
        assert(index.work().reads - before.reads == 129);
        std::mt19937_64 random(0x504152454e54);
        for (size_t i = 0; i < 10000; ++i) {
            std::ostringstream text; text << std::hex << std::setfill('0') << std::setw(16) << random() << std::setw(16) << random();
            add(name(text.str()));
        }
        for (const auto& value : expected) {
            const auto work = index.work(); assert(index.contains(value) == true);
            assert(index.work().reads - work.reads <= 129); add(value);
        }
        for (size_t i = 0; i < 10000; ++i) {
            std::ostringstream text; text << std::hex << std::setfill('0') << std::setw(16) << random() << std::setw(16) << random();
            const auto value = name(text.str()); const auto work = index.work();
            assert(index.contains(value) == (expected.count(value) != 0));
            assert(index.work().reads - work.reads <= 129);
        }
        for (const std::string invalid : {"", "u", "00000000-0000-0000-0000-00000000000G", "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"})
            assert(!index.contains(invalid).has_value());
        assert(index.bytes() == sizeof(index));
        std::cout << "parent names exact=" << expected.size() << " RAM=" << index.bytes() << " disk=" << index.diskBytes()
            << " deepest lookup=129 nodes/5160 bytes" << std::endl;
    }
    const auto u = name(std::string(32, '1')), a = name(std::string(32, '2')), b = name(std::string(32, '3'));
    {
        tessera::ParentNameIndex index(directory);
        assert(index.position(u) == UINT64_MAX);
        index.record(a, u, "", 10, 20);
        assert(index.contains(u) == true && index.position(a) == 10);
        assert(index.position(u) == UINT64_MAX);
        index.record(a, b, u, 20, 30);
        assert(index.contains(u) == false && index.contains(b) == true && index.position(a) == 20);
        index.record(a, b, "", 20, 30); // Resuming the same row is idempotent.
        index.record(a, a, b, 30, 40);
        assert(index.contains(b) == false && index.contains(a) == true);
        index.record(a, "", a, 40, 50);
        assert(index.contains(a) == false && index.position(a) == 40);
        assert(tessera::HistoryMetadataBudget::backingBytes() == index.backingBytes());
    }
    assert(!tessera::HistoryMetadataBudget::backingBytes());
    tessera::ParentNameIndex::testBackingCap(2 * 65536);
    {
        tessera::ParentNameIndex first(directory, 512), second(directory, 512), refused(directory, 512);
        first.observe(u, 1); second.observe(u, 1); refused.observe(u, 1);
        assert(first.available() && second.available() && !refused.available());
        assert(tessera::HistoryMetadataBudget::backingBytes() == 2 * 65536);
        first.setAllowance(0);
        assert(!first.available() && tessera::HistoryMetadataBudget::backingBytes() == 65536);
        tessera::ParentNameIndex next(directory, 512); next.observe(a, 1); assert(next.available());
    }
    assert(!tessera::HistoryMetadataBudget::backingBytes());
    tessera::ParentNameIndex::testBackingCap(tessera::HistoryMetadataBudget::backingTotalLimit);
    {
        tessera::ParentNameIndex index(directory, 512);
        for (unsigned i = 0; index.available(); ++i) {
            assert(i < 1000);
            std::ostringstream hex; hex << std::hex << std::setfill('0') << std::setw(32) << i;
            index.observe(name(hex.str()), i);
            assert(index.backingBytes() <= 65536);
        }
        assert(!index.contains(u).has_value() && !index.backingBytes());
        index.observe(u, 2000); assert(!index.available());
    }
    assert(!tessera::HistoryMetadataBudget::backingBytes());
    const std::string previousTemporary = std::getenv("TMPDIR") ? std::getenv("TMPDIR") : "";
    const bool hadTemporary = std::getenv("TMPDIR");
    tessera::ParentNameIndex::testFallbackDirectory(std::string(directory) + "/missing");
    assert(!::setenv("TMPDIR", directory, 1));
    { tessera::ParentNameIndex preferred; assert(preferred.available()); }
    assert(!::setenv("TMPDIR", (std::string(directory) + "/missing").c_str(), 1));
    { tessera::ParentNameIndex absent; assert(!absent.available() && !absent.position(u)); }
    tessera::ParentNameIndex::testFallbackDirectory(directory);
    { tessera::ParentNameIndex fallback; assert(fallback.available()); }
    tessera::ParentNameIndex::testFallbackDirectory("/tmp");
    if (hadTemporary) assert(!::setenv("TMPDIR", previousTemporary.c_str(), 1)); else assert(!::unsetenv("TMPDIR"));
    assert(std::filesystem::is_empty(directory)); assert(!::rmdir(directory));
    tessera::ParentNameIndex unavailable(std::string(directory) + "/missing");
    assert(!unavailable.available()); unavailable.observe(name(std::string(32, '0')), 100);
    assert(!unavailable.contains(name(std::string(32, '0'))).has_value());
    // A read must survive an optional cache exceeding the host's file cap.
    struct rlimit prior{}; assert(!::getrlimit(RLIMIT_FSIZE, &prior));
    auto limited = prior; limited.rlim_cur = 0;
    const auto oldSignal = std::signal(SIGXFSZ, SIG_DFL); assert(oldSignal != SIG_ERR);
    assert(!::setrlimit(RLIMIT_FSIZE, &limited));
    bool unknown = false;
    {
        tessera::ParentNameIndex capped; capped.observe(name(std::string(32, '0')), 100);
        unknown = !capped.available() && !capped.contains(name(std::string(32, '0'))).has_value();
    }
    assert(!::setrlimit(RLIMIT_FSIZE, &prior)); std::signal(SIGXFSZ, oldSignal);
    assert(unknown);

}
