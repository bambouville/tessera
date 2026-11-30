#pragma once
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstddef>
#include <functional>
#include <map>
#include <string>
#include <stdexcept>

namespace tessera {
// One worker owns all callbacks and performs one reconstruction at a time.
// The allowance includes that reconstruction's temporary state, not just the
// metadata retained after it. Content/window buffers have separate budgets.
class HistoryMetadataBudget {
public:
    static constexpr size_t indexLimit = 128 * 1024 * 1024;
    static constexpr size_t totalLimit = 256 * 1024 * 1024;
    // Backing files may live on tmpfs: reserve whole 64 KiB extents before
    // growth. This separate process pool leaves compact resident allowances
    // unchanged: 256 MiB resident per worker plus 64 MiB process backing.
    static constexpr uint64_t backingIndexLimit = indexLimit / 4;
    static constexpr uint64_t backingTotalLimit = totalLimit / 4;
    static uint64_t backingBytes() { return backingUsed_.load(); }
    static bool reserveBacking(uint64_t amount, uint64_t cap = backingTotalLimit) {
        cap = std::min(cap, backingTotalLimit);
        auto used = backingUsed_.load();
        do { if (used > cap || amount > cap - used) return false; }
        while (!backingUsed_.compare_exchange_weak(used, used + amount));
        return true;
    }
    static void releaseBacking(uint64_t amount) { backingUsed_.fetch_sub(amount); }
    size_t accountedBytes() const { return bytes() + backingBytes(); }
    void registerFamily(const void* owner, std::function<size_t()> usage) {
        if (!usage_.emplace(owner, std::move(usage)).second)
            throw std::logic_error("duplicateHistoryBudgetOwner");
    }
    void unregisterFamily(const void* owner) { usage_.erase(owner); }
    size_t allowance(const void* owner, size_t requested = indexLimit) const {
        size_t other = 0;
        for (const auto& family : usage_) if (family.first != owner) {
            const auto bytes = family.second();
            if (bytes >= totalLimit - std::min(other, totalLimit)) return 0;
            other += bytes;
        }
        return std::min(requested, totalLimit - other);
    }
    size_t bytes() const {
        size_t result = 0;
        for (const auto& family : usage_) result += family.second();
        return result;
    }
    // One worker builds at most one index at a time. Leave room for its
    // decoder, metadata page and vector growth before opening the source.
    static constexpr size_t warmLimit = 32 * 1024 * 1024;
    // Compact capacity reserves 192 bytes per row plus fixed index storage.
    // 12 MiB admits the 60,000-row Claude fixture and leaves slack for scratch.
    static constexpr size_t warmIndexBudget = 12 * 1024 * 1024;
    static_assert(warmIndexBudget < warmLimit);
    bool warmRoom() const { return bytes() <= totalLimit - warmLimit; }

    template<class Map>
    auto warmIndex(Map& indexes, const std::string& key, uint64_t token) -> decltype(&indexes.begin()->second.index) {
        auto it = indexes.find(key);
        if (it == indexes.end()) {
            if (warm_.size() >= 2 || indexes.size() >= 24 || !warmRoom()) return nullptr;
            it = indexes.try_emplace(key).first;
            try { warm_.emplace(&it->second.index, [&indexes, it] { indexes.erase(it); }); }
            catch (...) { indexes.erase(it); throw; }
            it->second.warmToken = token;
            return &it->second.index;
        }
        return it->second.warmToken == token && warm_.count(&it->second.index) ? &it->second.index : nullptr;
    }
    bool adopt(const void* index) { return warm_.erase(index) != 0; }
    bool discardWarm() {
        if (warm_.empty()) return false;
        for (auto& entry : warm_) entry.second();
        warm_.clear();
        return true;
    }
    template<class Map>
    void reclaimFor(const Map& indexes, const std::string& key) {
        if (warm_.empty()) return;
        const auto current = indexes.find(key);
        const auto currentBytes = current == indexes.end() ? 0 : current->second.index.bytes();
        if (bytes() - currentBytes > totalLimit - indexLimit) discardWarm();
    }
private:
    std::map<const void*, std::function<void()>> warm_;
    inline static std::atomic<uint64_t> backingUsed_{0};
    std::map<const void*, std::function<size_t()>> usage_;
};
}
