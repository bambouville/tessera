#pragma once
#include <array>
#include <cstdint>
#include <optional>
#include <string>

namespace tessera {
// Exact current UUID positions and child counts for canonical UUID names.
// A private unlinked radix tree keeps RAM constant when Bloom filters fill.
class ParentNameIndex {
public:
    struct Work { uint64_t reads = 0, bytesRead = 0, writes = 0, bytesWritten = 0; };
    explicit ParentNameIndex(const std::string& directory = "", size_t allowance = 128 * 1024 * 1024);
    ~ParentNameIndex();
    ParentNameIndex(const ParentNameIndex&) = delete;
    ParentNameIndex& operator=(const ParentNameIndex&) = delete;
    void observe(const std::string& parent, uint64_t end);
    // UINT64_MAX means proven absent; disengaged means unavailable/unknown.
    std::optional<uint64_t> position(const std::string& name);
    void record(const std::string& id, const std::string& parent, const std::string& previousParent, uint64_t start, uint64_t end);
    void setAllowance(size_t allowance);
    uint64_t backingBytes() const { return reserved_; }
#ifdef TESSERA_PARENT_INDEX_TESTING
    static void testBackingCap(uint64_t cap);
    static void testFallbackDirectory(const std::string& directory);
#endif
    std::optional<bool> contains(const std::string& name);
    bool available() const { return descriptor_ >= 0; }
    uint64_t end() const { return end_; }
    size_t bytes() const { return sizeof(*this); }
    uint64_t diskBytes() const { return nodes_ * sizeof(Node); }
    Work work() const { return work_; }
private:
    using Key = std::array<uint64_t, 2>;
    // Branches: children, exact key, split bit. Leaves (bit 128): current
    // source start + 1 (zero means absent), current child count, exact key.
    // The count's high bit conservatively retains noncanonical child edges.
    // No message data or padding is written; storage is private and unlinked.
    using Node = std::array<uint64_t, 5>;
    int descriptor_ = -1;
    uint64_t root_ = UINT64_MAX, nodes_ = 0, end_ = 0;
    Work work_;
    uint64_t limit_ = 0, reserved_ = 0;
    static std::optional<Key> key(const std::string& name);
    static unsigned direction(const Key& key, unsigned bit);
    bool read(uint64_t index, Node& node);
    bool write(uint64_t index, const Node& node);
    uint64_t insert(const Key& key, uint64_t position = 0, uint64_t children = 0);
    uint64_t find(const Key& key, Node& node);
    void edge(const std::string& parent, bool add, bool legacy = false);
    void disable();
};
}
