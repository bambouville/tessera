#include "LocalTransport.h"
#include <cassert>
#include <cstdint>
#include <iostream>
#include <sys/mman.h>
#include <cstdlib>
#include <filesystem>
#include <unistd.h>
#ifndef __APPLE__
#include <sys/syscall.h>
#include <limits.h>
#endif

namespace {
uint64_t* closeCount = nullptr;
}
extern "C" int tesseraRelayClose(int fd) {
    if (closeCount) __atomic_add_fetch(closeCount, uint64_t(1), __ATOMIC_RELAXED);
    return ::close(fd);
}
int main() {
    closeCount = static_cast<uint64_t*>(::mmap(nullptr, sizeof(uint64_t), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0));
    assert(closeCount != MAP_FAILED); *closeCount = 0;
    char path[] = "/tmp/tessera-relay-exec-XXXXXX";
    const auto root = ::mkdtemp(path);
    assert(root);
    const auto runtime = std::filesystem::canonical(root).string();
    assert(tessera::runRelay(runtime, "/nonexistent/tessera-test-helper", "", 100, true) == 69);
    assert(tessera::runRelay(runtime + "/absent", "/nonexistent/tessera-test-helper", "", 100, true) == 77);
    assert(!std::filesystem::exists(runtime + "/absent"));
    // Failed exec is acknowledged by the still-waitable child, not mistaken
    // for successful daemonization followed by a socket readiness timeout.
    const auto result = tessera::runRelay(runtime, "/nonexistent/tessera-test-helper", "", 100);
    std::filesystem::remove_all(runtime);
    assert(result == 70);
    // Startup must not make one close syscall per possible descriptor;
    // inherited million-descriptor limits used to race the exec watchdog.
    std::cout << "relay close calls=" << *closeCount << std::endl;
    bool bulkAvailable = true;
#ifndef __APPLE__
#ifdef SYS_close_range
    bulkAvailable = !::syscall(SYS_close_range, UINT_MAX, UINT_MAX, 0U);
#else
    bulkAvailable = false;
#endif
#endif
    // Old kernels/seccomp policies keep the conservative close-loop fallback.
    if (bulkAvailable) assert(*closeCount < 128);
    ::munmap(closeCount, sizeof(uint64_t)); closeCount = nullptr;
    assert(!std::filesystem::exists(runtime + "/client.sock"));
}
