#include "ParentNameIndex.h"
#include "Catalog.h"
#include "HistoryMetadataBudget.h"
#include <cstdlib>
#include <algorithm>
#include <cerrno>
#include <fcntl.h>
#include <limits>
#include <sys/resource.h>
#include <unistd.h>

namespace tessera {
namespace {
constexpr uint64_t extent = 65536, legacyParent = uint64_t(1) << 63;
#ifdef TESSERA_PARENT_INDEX_TESTING
uint64_t processCap = HistoryMetadataBudget::backingTotalLimit;
std::string fallbackDirectory = "/tmp";
#else
constexpr uint64_t processCap = HistoryMetadataBudget::backingTotalLimit;
const std::string fallbackDirectory = "/tmp";
#endif
}
#ifdef TESSERA_PARENT_INDEX_TESTING
void ParentNameIndex::testBackingCap(uint64_t cap) { processCap = std::min(cap, HistoryMetadataBudget::backingTotalLimit); }
void ParentNameIndex::testFallbackDirectory(const std::string& directory) { fallbackDirectory = directory; }
#endif
ParentNameIndex::ParentNameIndex(const std::string& directory, size_t allowance) {
    setAllowance(allowance);
    auto openIn = [&](const std::string& candidate) {
        if (candidate.empty() || candidate.front() != '/' || candidate.size() > 4096 || candidate.find('\0') != std::string::npos) return false;
        for (unsigned attempt = 0; attempt < 8; ++attempt) {
            const auto path = candidate + "/tessera-claude-parents-" + randomID();
            descriptor_ = ::open(path.c_str(), O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
            if (descriptor_ < 0) { if (errno == EEXIST) continue; return false; }
            // No identities may reach disk until the private name is gone.
            if (::unlink(path.c_str())) disable();
            return available();
        }
        return false;
    };
    try {
        if (!directory.empty()) { openIn(directory); return; }
        if (const auto temporary = std::getenv("TMPDIR")) if (openIn(temporary)) return;
        openIn(fallbackDirectory);
    } catch (...) { disable(); }
}

void ParentNameIndex::setAllowance(size_t allowance) {
    // 128 backing bytes per resident byte, capped at 32 MiB per index:
    // 8 MiB at the smallest supported 64 KiB allowance. Round down so
    // reserved extents never exceed either this cap or the 64 MiB pool.
    limit_ = (std::min<uint64_t>(allowance, HistoryMetadataBudget::backingIndexLimit / 128) * 128 / extent) * extent;
    if (reserved_ > limit_) disable();
}

ParentNameIndex::~ParentNameIndex() { disable(); }

void ParentNameIndex::disable() {
    if (descriptor_ >= 0) ::close(descriptor_);
    HistoryMetadataBudget::releaseBacking(reserved_); reserved_ = 0;
    descriptor_ = -1; root_ = UINT64_MAX; nodes_ = 0;
}

std::optional<ParentNameIndex::Key> ParentNameIndex::key(const std::string& name) {
    if (name.size() != 36) return std::nullopt;
    Key result{}; unsigned digit = 0;
    for (size_t i = 0; i < name.size(); ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) { if (name[i] != '-') return std::nullopt; continue; }
        const auto c = name[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return std::nullopt;
        result[digit / 16] = (result[digit / 16] << 4) | (c <= '9' ? c - '0' : c - 'a' + 10); ++digit;
    }
    return result;
}

unsigned ParentNameIndex::direction(const Key& key, unsigned bit) { return (key[bit / 64] >> (63 - bit % 64)) & 1; }

bool ParentNameIndex::read(uint64_t index, Node& node) {
    ++work_.reads;
    if (!available() || index >= nodes_ || index > uint64_t(std::numeric_limits<off_t>::max()) / sizeof(Node)) { disable(); return false; }
    for (size_t done = 0; done < sizeof(Node);) {
        const auto count = ::pread(descriptor_, reinterpret_cast<char*>(node.data()) + done, sizeof(Node) - done, off_t(index * sizeof(Node) + done));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { disable(); return false; }
        done += size_t(count); work_.bytesRead += uint64_t(count);
    }
    if (node[4] > 128 || (node[4] < 128 && (node[0] >= nodes_ || node[1] >= nodes_))) { disable(); return false; }
    return true;
}

bool ParentNameIndex::write(uint64_t index, const Node& node) {
    ++work_.writes;
    if (!available() || index > uint64_t(std::numeric_limits<off_t>::max()) / sizeof(Node) - 1) { disable(); return false; }
    // This optional cache must not terminate a read with SIGXFSZ when the
    // host caps file size. Decline the write before reaching that cap.
    struct rlimit limit{};
    if (::getrlimit(RLIMIT_FSIZE, &limit) || (limit.rlim_cur != RLIM_INFINITY && (index + 1) * sizeof(Node) > limit.rlim_cur)) {
        disable(); return false;
    }
    const auto needed = ((index + 1) * sizeof(Node) + extent - 1) / extent * extent;
    if (needed > reserved_) {
        if (needed > limit_ || !HistoryMetadataBudget::reserveBacking(needed - reserved_, processCap)) { disable(); return false; }
        reserved_ = needed;
    }
    for (size_t done = 0; done < sizeof(Node);) {
        const auto count = ::pwrite(descriptor_, reinterpret_cast<const char*>(node.data()) + done, sizeof(Node) - done, off_t(index * sizeof(Node) + done));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { disable(); return false; }
        done += size_t(count); work_.bytesWritten += uint64_t(count);
    }
    return true;
}

uint64_t ParentNameIndex::find(const Key& wanted, Node& node) {
    auto at = root_; int previous = -1;
    // Split bits strictly increase: <=129 reads, independent of source size.
    for (unsigned steps = 0; available() && at != UINT64_MAX && steps < 129; ++steps) {
        if (!read(at, node)) return UINT64_MAX;
        if (node[4] == 128) return node[2] == wanted[0] && node[3] == wanted[1] ? at : UINT64_MAX;
        if (int(node[4]) <= previous) { disable(); return UINT64_MAX; }
        previous = int(node[4]); at = node[direction(wanted, unsigned(node[4]))];
    }
    if (at != UINT64_MAX) disable();
    return UINT64_MAX;
}

std::optional<bool> ParentNameIndex::contains(const std::string& name) {
    const auto wanted = key(name);
    if (!available() || !wanted) return std::nullopt;
    Node node{}; const auto at = find(*wanted, node);
    if (!available()) return std::nullopt;
    return at != UINT64_MAX && node[1] != 0;
}

std::optional<uint64_t> ParentNameIndex::position(const std::string& name) {
    const auto wanted = key(name);
    if (!available() || !wanted) return std::nullopt;
    Node node{}; const auto at = find(*wanted, node);
    if (!available()) return std::nullopt;
    return at == UINT64_MAX || !node[0] ? UINT64_MAX : node[0] - 1;
}

uint64_t ParentNameIndex::insert(const Key& wanted, uint64_t position, uint64_t children) {
    const Node leaf{position, children, wanted[0], wanted[1], 128};
    if (root_ == UINT64_MAX) { if (write(0, leaf)) { nodes_ = 1; root_ = 0; } return available() ? 0 : UINT64_MAX; }
    auto at = root_; Node node{}; int previous = -1;
    for (unsigned steps = 0; steps < 129; ++steps) {
        if (!read(at, node)) return UINT64_MAX;
        if (node[4] == 128) break;
        if (int(node[4]) <= previous) { disable(); return UINT64_MAX; }
        previous = int(node[4]); at = node[direction(wanted, unsigned(node[4]))];
    }
    if (node[4] != 128) { disable(); return UINT64_MAX; }
    const Key found{node[2], node[3]};
    if (found == wanted) {
        if ((children & legacyParent) && !(node[1] & legacyParent)) { node[1] |= legacyParent; if (!write(at, node)) return UINT64_MAX; }
        return at;
    }
    unsigned split = 0; while (split < 128 && direction(found, split) == direction(wanted, split)) ++split;
    auto parent = UINT64_MAX; Node link{}; at = root_; previous = -1;
    for (unsigned steps = 0; steps < 129; ++steps) {
        if (!read(at, node)) return UINT64_MAX;
        if (node[4] >= split) break;
        if (int(node[4]) <= previous) { disable(); return UINT64_MAX; }
        previous = int(node[4]); parent = at; link = node; at = node[direction(wanted, unsigned(node[4]))];
    }
    if (node[4] < split) { disable(); return UINT64_MAX; }
    Node branch{}; branch[4] = split;
    const auto side = direction(wanted, split);
    const auto added = nodes_, joined = nodes_ + 1;
    branch[side] = added; branch[1 - side] = at;
    if (!write(added, leaf) || !write(joined, branch)) return UINT64_MAX;
    nodes_ += 2;
    if (parent == UINT64_MAX) root_ = joined;
    else { link[direction(wanted, unsigned(link[4]))] = joined; write(parent, link); }
    return available() ? added : UINT64_MAX;
}

void ParentNameIndex::edge(const std::string& parent, bool add, bool legacy) {
    const auto wanted = key(parent); if (!available() || !wanted) return;
    Node node{}; auto at = find(*wanted, node);
    if (!available()) return;
    if (at == UINT64_MAX) {
        if (add) insert(*wanted, 0, legacy ? legacyParent : 1);
        else disable();
        return;
    }
    if (legacy) node[1] |= legacyParent;
    else if (add) {
        if ((node[1] & ~legacyParent) == legacyParent - 1) { disable(); return; }
        ++node[1];
    } else {
        if (!(node[1] & ~legacyParent)) { disable(); return; }
        --node[1];
    }
    write(at, node);
}

void ParentNameIndex::record(const std::string& id, const std::string& parent, const std::string& previousParent, uint64_t start, uint64_t end) {
    if (available()) {
        if (const auto wanted = key(id)) {
            Node node{}; const auto at = find(*wanted, node);
            if (available() && (at == UINT64_MAX || !node[0] || node[0] - 1 < start)) {
                const bool revised = at != UINT64_MAX && node[0];
                if (!revised || previousParent != parent) {
                    if (revised) edge(previousParent, false);
                    edge(parent, true);
                }
                // Updating the parent can touch the same leaf for self edges.
                if (available()) {
                    const auto current = find(*wanted, node);
                    if (current == UINT64_MAX) insert(*wanted, start + 1);
                    else { node[0] = start + 1; write(current, node); }
                }
            }
        } else edge(parent, true, true);
    }
    end_ = std::max(end_, end);
}

void ParentNameIndex::observe(const std::string& parent, uint64_t end) {
    if (available()) if (const auto wanted = key(parent)) {
        insert(*wanted, 0, legacyParent);
    }
    end_ = std::max(end_, end);
}
}
