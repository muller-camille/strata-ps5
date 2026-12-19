// ps5-dmafence-test: prove the pages ps5_dmafence= fenced by device DMA, mark the bad ones, and
// (with --release) give the rest back to the kernel (mm/ps5_dmafence.c).
//
// Each fenced range is mapped from /dev/ps5_dmafence and filled with a per-page poison (again before
// each stage). Then devices write into the fenced pages by DMA, and read from them:
//   nvme       writes, every fenced page: O_DIRECT reads of a read-only region of the M.2 (its start:
//              the PS5 OS's own area and the partition tables), compared with the same bytes read
//              into an ordinary buffer. A refused write is dropped silently: the poison stays.
//   nvme-read  reads (--nvme-scratch): O_DIRECT writes into a scratch file on the M.2, read back into
//              an ordinary buffer and compared. A refused read fails the write (EIO): retried page by
//              page, the failing pages are bad.
//   gpu        the window registered with HIP (hipHostRegister): a kernel reads the poison and flags
//              the pages that differ, then writes an address-derived pattern, checked on the CPU.
//   usb        writes: O_DIRECT reads from a read-only region of a USB disk (--usb), last.
// Each stage after the first touches only the pages no stage has found bad yet: it asks whether that
// device refuses a page the others took, and keeps the GPU and the USB controller off pages known to
// refuse (a refused write hangs an xHCI controller). Each runs only if all before it ran to the end.
// A page that differs anywhere is bad. Machine checks logged during the run mark their pages bad too.
// Fail-safe: a stage that cannot run, or any error, releases nothing.
//
// First run, 2026-12-15 (validation boot 2): the nvme stage found 19840 of the 258044 pages bad, in
// four runs between 183 and 312 MiB; the nvme-read stage's first write there failed with EIO. Machine
// checks named 14 of those pages: counting machine checks alone would miss nearly all of them.
//
//   ps5-dmafence-test --nvme /dev/nvme0n1 --nvme-length BYTES [--nvme-scratch FILE]
//                     [--usb DEV --usb-offset BYTES --usb-length BYTES] [--release]
// The root disk's controller must never carry --usb: a refused write hangs it, and the system with
// it (2026-12-15). The kernel bounces the xHCI controllers' DMA (xhci_pci.force_dma_bounce); --usb
// needs a disk on a controller left out of it (xhci_pci.dma_bounce_skip). The USB disk is only read.
//
// Build (on the console): hipcc --offload-arch=gfx1013 -O2 -o ps5-dmafence-test ps5-dmafence-test.hip
#include <hip/hip_runtime.h>

#include <algorithm>
#include <cerrno>
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <set>
#include <string>
#include <sys/mman.h>
#include <unistd.h>
#include <utility>
#include <vector>

static const char *SYS = "/sys/kernel/ps5_dmafence";
static const size_t PAGE = 4096, CHUNK = 1 << 20;
// A drive refusing more reads than this in the nvme-read stage: stopped, not hammered.
static const size_t MAX_REFUSED = 256;

struct Range {
    uint64_t base, end;
    uint8_t *map = nullptr;
};
using Set = std::set<uint64_t>;
using Runs = std::vector<std::pair<size_t, size_t>>; // (offset, length) in bytes

static bool read_file(const std::string &path, std::string &out) {
    FILE *f = fopen(path.c_str(), "r");
    if (!f) return false;
    char buf[4096];
    size_t n;
    out.clear();
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) out.append(buf, n);
    fclose(f);
    return true;
}

// A sysfs attribute takes at most a page per write: `text` (lines) in pieces cut at line ends.
static bool write_file(const std::string &path, const std::string &text) {
    int fd = open(path.c_str(), O_WRONLY);
    if (fd < 0) return false;
    bool ok = true;
    for (size_t at = 0; ok && at < text.size();) {
        size_t n = std::min<size_t>(text.size() - at, 4000);
        if (at + n < text.size()) n = text.rfind('\n', at + n - 1) + 1 - at;
        ok = n > 0 && write(fd, text.data() + at, n) == (ssize_t)n;
        at += n;
    }
    close(fd);
    return ok;
}

// The physical addresses of this boot's machine checks, in the order logged (MCA ADDR fields).
static bool machine_checks(std::vector<uint64_t> &addrs) {
    FILE *p = popen("journalctl -k -b --no-pager -o cat 2>/dev/null | grep 'Hardware Error' | grep -o 'ADDR [0-9a-f]*'", "r");
    if (!p) return false;
    char line[64];
    addrs.clear();
    while (fgets(line, sizeof line, p)) addrs.push_back(strtoull(line + 5, nullptr, 16));
    return pclose(p) != -1;
}

// A page set as runs: "b7a0000-c45ffff (3264) ...".
static std::string summary(const Set &pages) {
    std::string out;
    char word[64];
    for (auto it = pages.begin(); it != pages.end();) {
        uint64_t first = *it, last = *it;
        while (++it != pages.end() && *it == last + PAGE) last = *it;
        snprintf(word, sizeof word, " %" PRIx64 "-%" PRIx64 " (%" PRIu64 ")", first, last + PAGE - 1, (last - first) / PAGE + 1);
        out += word;
    }
    return out;
}

// The runs of pages of [pa, pa + len) not in `skip`.
static Runs good_runs(uint64_t pa, size_t len, const Set &skip) {
    Runs runs;
    for (size_t p = 0; p < len; p += PAGE) {
        if (skip.count(pa + p)) continue;
        if (!runs.empty() && runs.back().first + runs.back().second == p) runs.back().second += PAGE;
        else runs.emplace_back(p, PAGE);
    }
    return runs;
}

static __host__ __device__ uint64_t poison(uint64_t pa) { return 0x5a5a000000000000ull ^ pa; }
static __host__ __device__ uint64_t gpu_word(uint64_t pa) { return 0xc3c3000000000000ull ^ (pa * 0x9e3779b97f4a7c15ull); }

static void fill_poison(std::vector<Range> &ranges) {
    for (auto &r : ranges)
        for (uint64_t off = 0; off < r.end - r.base; off += 8)
            *(uint64_t *)(r.map + off) = poison(r.base + off);
}

// Every fenced page not in `skip` written by O_DIRECT reads of [src_off, src_off + src_len) of `dev`,
// cycling, then compared with the same bytes read into an ordinary buffer. Pages that differ: `bad`.
static bool disk_test(const char *name, const char *dev, uint64_t src_off, uint64_t src_len,
                      std::vector<Range> &ranges, const Set &skip, Set &bad, size_t &tested) {
    int fd = open(dev, O_RDONLY | O_DIRECT), plain = open(dev, O_RDONLY | O_DIRECT);
    void *ref = nullptr;
    if (fd < 0 || plain < 0 || posix_memalign(&ref, PAGE, CHUNK)) {
        fprintf(stderr, "%s: open %s: %s\n", name, dev, strerror(errno));
        if (fd >= 0) close(fd);
        if (plain >= 0) close(plain);
        return false;
    }
    bool ok = true;
    uint64_t at = 0;
    size_t found = 0;
    tested = 0;
    for (auto &r : ranges) {
        for (uint64_t off = 0; ok && off < r.end - r.base; off += CHUNK) {
            size_t len = std::min<uint64_t>(CHUNK, r.end - r.base - off);
            if (at + len > src_len) at = 0;
            uint64_t src = src_off + at;
            at += len;
            Runs runs = good_runs(r.base + off, len, skip);
            if (runs.empty()) continue;
            if (pread(plain, ref, len, src) != (ssize_t)len) {
                fprintf(stderr, "%s: read at %" PRIu64 ": %s\n", name, src, strerror(errno));
                ok = false;
                break;
            }
            for (auto &[o, n] : runs) {
                if (pread(fd, r.map + off + o, n, src + o) != (ssize_t)n) {
                    fprintf(stderr, "%s: read at %" PRIu64 " into 0x%" PRIx64 ": %s\n", name, src + o, r.base + off + o,
                            strerror(errno));
                    ok = false;
                    break;
                }
                for (size_t p = o; p < o + n; p += PAGE) {
                    tested++;
                    if (memcmp(r.map + off + p, (uint8_t *)ref + p, PAGE)) {
                        bad.insert(r.base + off + p);
                        found++;
                    }
                }
            }
        }
    }
    free(ref);
    close(fd);
    close(plain);
    printf("%s: %zu pages written by DMA from %s, %zu bad%s\n", name, tested, dev, found, ok ? "" : " (stopped)");
    return ok;
}

// Every fenced page not in `skip` read by DMA: O_DIRECT writes into `file` (a scratch file on the M.2,
// cycling over its size), read back into an ordinary buffer and compared. A write the drive fails
// with EIO (it could not read the page) is retried page by page: a page that fails or differs is bad.
static bool scratch_test(const char *name, const char *file, std::vector<Range> &ranges, const Set &skip, Set &bad,
                         size_t &tested) {
    int fd = open(file, O_RDWR | O_DIRECT);
    if (fd < 0) {
        fprintf(stderr, "%s: open %s: %s\n", name, file, strerror(errno));
        return false;
    }
    off_t size = lseek(fd, 0, SEEK_END);
    size -= size % CHUNK;
    void *ref = nullptr;
    if (size <= 0 || posix_memalign(&ref, PAGE, CHUNK)) {
        fprintf(stderr, "%s: %s is smaller than %zu bytes\n", name, file, CHUNK);
        close(fd);
        return false;
    }
    uint8_t *back = (uint8_t *)ref;
    bool ok = true;
    uint64_t at = 0;
    size_t found = 0, refused = 0;
    tested = 0;
    auto compare = [&](Range &r, uint64_t off, size_t p) {
        tested++;
        if (memcmp(r.map + off + p, back + p, PAGE)) {
            bad.insert(r.base + off + p);
            found++;
        }
    };
    for (auto &r : ranges) {
        for (uint64_t off = 0; ok && off < r.end - r.base; off += CHUNK) {
            size_t len = std::min<uint64_t>(CHUNK, r.end - r.base - off);
            if (at + len > (uint64_t)size) at = 0;
            uint64_t dst = at;
            at += len;
            for (auto &[o, n] : good_runs(r.base + off, len, skip)) {
                ssize_t w = pwrite(fd, r.map + off + o, n, dst + o);
                if (w == (ssize_t)n) {
                    if (pread(fd, back + o, n, dst + o) != (ssize_t)n) {
                        fprintf(stderr, "%s: read back at %" PRIu64 ": %s\n", name, dst + o, strerror(errno));
                        ok = false;
                        break;
                    }
                    for (size_t p = o; p < o + n; p += PAGE) compare(r, off, p);
                    continue;
                }
                if (w < 0 && errno != EIO) {
                    fprintf(stderr, "%s: write at %" PRIu64 ": %s\n", name, dst + o, strerror(errno));
                    ok = false;
                    break;
                }
                for (size_t p = o; ok && p < o + n; p += PAGE) {
                    if (pwrite(fd, r.map + off + p, PAGE, dst + p) != (ssize_t)PAGE) {
                        if (errno != EIO) {
                            fprintf(stderr, "%s: write at %" PRIu64 ": %s\n", name, dst + p, strerror(errno));
                            ok = false;
                            break;
                        }
                        tested++;
                        bad.insert(r.base + off + p);
                        found++;
                        if (++refused > MAX_REFUSED) {
                            fprintf(stderr, "%s: more than %zu refused reads: stopped\n", name, MAX_REFUSED);
                            ok = false;
                        }
                        continue;
                    }
                    if (pread(fd, back + p, PAGE, dst + p) != (ssize_t)PAGE) {
                        fprintf(stderr, "%s: read back at %" PRIu64 ": %s\n", name, dst + p, strerror(errno));
                        ok = false;
                        break;
                    }
                    compare(r, off, p);
                }
                if (!ok) break;
            }
        }
    }
    free(ref);
    close(fd);
    printf("%s: %zu pages read by DMA into %s, %zu bad (%zu refused: EIO)%s\n", name, tested, file, found, refused,
           ok ? "" : " (stopped)");
    return ok;
}

// The GPU reads every word of the pages not skipped: a page whose poison it does not see is flagged.
__global__ void check_words(const uint64_t *words, uint64_t base, uint64_t n, const uint8_t *skip, unsigned *flags) {
    for (uint64_t i = blockIdx.x * (uint64_t)blockDim.x + threadIdx.x; i < n; i += (uint64_t)gridDim.x * blockDim.x)
        if (!skip[i / 512] && words[i] != poison(base + i * 8)) flags[i / 512] = 1;
}

__global__ void write_words(uint64_t *words, uint64_t base, uint64_t n, const uint8_t *skip) {
    for (uint64_t i = blockIdx.x * (uint64_t)blockDim.x + threadIdx.x; i < n; i += (uint64_t)gridDim.x * blockDim.x)
        if (!skip[i / 512]) words[i] = gpu_word(base + i * 8);
}

// Expects the window filled with poison: the GPU reads the pages not in `skip` (flags), then writes
// its own pattern into them.
static bool gpu_test(std::vector<Range> &ranges, const Set &skip, Set &bad, size_t &tested) {
    size_t read_bad = 0, write_bad = 0;
    tested = 0;
    for (auto &r : ranges) {
        size_t len = r.end - r.base, pages = len / PAGE;
        void *dev = nullptr;
        unsigned *flags = nullptr;
        uint8_t *dskip = nullptr;
        std::vector<unsigned> seen(pages);
        std::vector<uint8_t> hskip(pages);
        for (size_t i = 0; i < pages; i++) hskip[i] = skip.count(r.base + i * PAGE) ? 1 : 0;
        hipError_t e = hipMalloc(&flags, pages * sizeof(unsigned));
        if (e == hipSuccess) e = hipMalloc(&dskip, pages);
        if (e == hipSuccess) e = hipMemset(flags, 0, pages * sizeof(unsigned));
        if (e == hipSuccess) e = hipMemcpy(dskip, hskip.data(), pages, hipMemcpyHostToDevice);
        if (e == hipSuccess && (e = hipHostRegister(r.map, len, hipHostRegisterMapped)) == hipSuccess) {
            if ((e = hipHostGetDevicePointer(&dev, r.map, 0)) == hipSuccess) {
                check_words<<<1024, 256>>>((const uint64_t *)dev, r.base, len / 8, dskip, flags);
                if ((e = hipDeviceSynchronize()) == hipSuccess) {
                    write_words<<<1024, 256>>>((uint64_t *)dev, r.base, len / 8, dskip);
                    e = hipDeviceSynchronize();
                }
            }
            (void)hipHostUnregister(r.map);
        }
        if (e == hipSuccess) e = hipMemcpy(seen.data(), flags, pages * sizeof(unsigned), hipMemcpyDeviceToHost);
        if (flags) (void)hipFree(flags);
        if (dskip) (void)hipFree(dskip);
        if (e != hipSuccess) {
            fprintf(stderr, "gpu: 0x%" PRIx64 ": %s\n", r.base, hipGetErrorString(e));
            return false;
        }
        for (size_t i = 0; i < pages; i++) {
            if (hskip[i]) continue;
            uint64_t off = i * PAGE;
            tested++;
            if (seen[i]) {
                bad.insert(r.base + off);
                read_bad++;
            }
            for (uint64_t w = 0; w < PAGE; w += 8)
                if (*(uint64_t *)(r.map + off + w) != gpu_word(r.base + off + w)) {
                    bad.insert(r.base + off);
                    write_bad++;
                    break;
                }
        }
    }
    printf("gpu: %zu pages read and written by the GPU, %zu bad on read, %zu bad on write\n", tested, read_bad,
           write_bad);
    return true;
}

int main(int argc, char **argv) {
    const char *nvme = nullptr, *scratch = nullptr, *usb = nullptr;
    uint64_t nvme_len = 1ull << 30, usb_off = 0, usb_len = 0;
    bool release = false;
    setvbuf(stdout, nullptr, _IOLBF, 0); // a pipe to the journal: each stage's line out before the next
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        auto next = [&] { return i + 1 < argc ? argv[++i] : (char *)""; };
        if (a == "--nvme") nvme = next();
        else if (a == "--nvme-length") nvme_len = strtoull(next(), nullptr, 0);
        else if (a == "--nvme-scratch") scratch = next();
        else if (a == "--usb") usb = next();
        else if (a == "--usb-offset") usb_off = strtoull(next(), nullptr, 0);
        else if (a == "--usb-length") usb_len = strtoull(next(), nullptr, 0);
        else if (a == "--release") release = true;
        else { fprintf(stderr, "unknown argument %s\n", argv[i]); return 2; }
    }
    if (!nvme || (usb && !usb_len)) {
        fprintf(stderr, "needs --nvme (and --usb-length with --usb)\n");
        return 2;
    }
    std::string text;
    std::vector<Range> ranges;
    if (!read_file(std::string(SYS) + "/window", text)) {
        fprintf(stderr, "no %s: kernel without ps5_dmafence, or no ps5_dmafence= on its command line\n", SYS);
        return 1;
    }
    uint64_t start = 0, size = 0;
    sscanf(text.c_str(), "%" SCNx64 " %" SCNx64, &start, &size);
    if (!read_file(std::string(SYS) + "/ranges", text)) return 1;
    for (const char *p = text.c_str(); *p;) {
        Range r;
        int used = 0;
        if (sscanf(p, "%" SCNx64 " %" SCNx64 "%n", &r.base, &r.end, &used) != 2) break;
        ranges.push_back(r);
        p += used;
        while (*p == '\n') p++;
    }
    int fd = open("/dev/ps5_dmafence", O_RDWR);
    if (fd < 0) {
        perror("/dev/ps5_dmafence");
        return 1;
    }
    size_t total = 0;
    for (auto &r : ranges) {
        r.map = (uint8_t *)mmap(nullptr, r.end - r.base, PROT_READ | PROT_WRITE, MAP_SHARED, fd, r.base - start);
        if (r.map == MAP_FAILED) {
            fprintf(stderr, "mmap 0x%" PRIx64 "-0x%" PRIx64 ": %s\n", r.base, r.end, strerror(errno));
            return 1;
        }
        total += (r.end - r.base) / PAGE;
    }
    printf("window 0x%" PRIx64 "+0x%" PRIx64 ": %zu ranges, %zu pages (%zu MiB) fenced\n", start, size, ranges.size(),
           total, total * PAGE >> 20);
    std::vector<uint64_t> before, after;
    if (!machine_checks(before)) {
        fprintf(stderr, "cannot read the kernel log's machine checks: nothing released\n");
        return 1;
    }
    Set bad;
    size_t tested = 0;
    fill_poison(ranges);
    bool ok = disk_test("nvme", nvme, 0, nvme_len, ranges, Set(), bad, tested) && tested == total;
    if (!ok) {
        fprintf(stderr, "the nvme stage did not run to the end: the other stages are skipped\n");
    } else {
        // Each later stage: the pages no stage has found bad yet.
        Set skip = bad;
        if (scratch) {
            fill_poison(ranges);
            ok = scratch_test("nvme-read", scratch, ranges, skip, bad, tested) && tested == total - skip.size();
            skip = bad;
        }
        if (ok) {
            fill_poison(ranges);
            ok = gpu_test(ranges, skip, bad, tested) && tested == total - skip.size();
            skip = bad;
        } else {
            fprintf(stderr, "gpu: skipped (an earlier stage failed)\n");
        }
        // The controller of the root disk is never tested: a refused write hangs it. Only a USB disk
        // on its own controller, unbounced, whose hang the system survives, may be given with --usb.
        // Last, with the pages found so far logged first: a hung controller never lets it finish.
        if (usb && ok) {
            printf("bad pages before the usb stage: %zu:%s\n", skip.size(), summary(skip).c_str());
            fill_poison(ranges);
            ok = disk_test("usb", usb, usb_off, usb_len, ranges, skip, bad, tested) && tested == total - skip.size();
        } else if (usb) {
            fprintf(stderr, "usb: skipped (an earlier stage failed)\n");
        }
    }
    // Machine checks logged during the tests: their pages are bad too; one outside the window
    // means something else refused DMA, and nothing is released.
    bool foreign = !machine_checks(after) || after.size() < before.size();
    size_t logged = foreign ? 0 : after.size() - before.size();
    Set checked;
    for (size_t i = before.size(); !foreign && i < after.size(); i++) {
        uint64_t page = after[i] & ~(uint64_t)(PAGE - 1);
        if (page >= start && page < start + size) checked.insert(page);
        else foreign = true;
    }
    size_t unseen = 0;
    for (uint64_t page : checked) unseen += bad.insert(page).second;
    printf("machine checks during the tests: %zu, on %zu pages (%zu not found by the stages)%s\n", logged,
           checked.size(), unseen, foreign ? " (some outside the window)" : "");
    for (auto &r : ranges) munmap(r.map, r.end - r.base);
    close(fd);

    std::string list;
    for (uint64_t pa : bad) {
        char word[24];
        snprintf(word, sizeof word, "%" PRIx64 "\n", pa);
        list += word;
    }
    printf("bad pages: %zu:%s\n", bad.size(), summary(bad).c_str());
    if (!list.empty() && !write_file(std::string(SYS) + "/bad", list)) {
        fprintf(stderr, "could not mark the bad pages: nothing released\n");
        return 1;
    }
    if (read_file(std::string(SYS) + "/status", text)) printf("status: %s", text.c_str());
    if (!ok) {
        fprintf(stderr, "a test did not run to the end: nothing released\n");
        return 1;
    }
    if (foreign) {
        fprintf(stderr, "a machine check outside the window, or none readable: nothing released\n");
        return 1;
    }
    if (!release) {
        printf("--release not given: everything stays fenced\n");
        return 0;
    }
    if (!write_file(std::string(SYS) + "/release", "1\n")) {
        perror("release");
        return 1;
    }
    if (read_file(std::string(SYS) + "/status", text)) printf("after release: %s", text.c_str());
    return 0;
}
