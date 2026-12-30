// What WebKit pays per request for a compiled content rule list: a port of
// WebCore::ContentExtensions::DFABytecodeInterpreter::interpret (WebKit, BSD license) that runs
// the list's URL-filter bytecode over a file of URLs and counts the work.
//
//   clang -O2 dfabench.c -o dfabench
//   dfabench <ContentRuleList-… file> <urls.txt> [repeat=20] [flagsHex]
//
// The compiled file is what WKContentRuleListStore writes (header version 21/22: 64 bytes, then
// source, actions, URL filters, top-URL filters, frame-URL filters). urls.txt: one URL per line.
#include <fcntl.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

enum { CheckValueCI = 0, CheckValueCS = 1, JumpTableCI = 2, JumpTableCS = 3, RangeCI = 4, RangeCS = 5, AppendAction = 6, TestFlagsAndAppendAction = 8, Terminate = 0xA, Jump = 0xB };
static const uint8_t *bc; static uint32_t bcSize;
static inline uint32_t u32(uint32_t i) { uint32_t v; memcpy(&v, bc + i, 4); return v; }
static inline uint16_t u16(uint32_t i) { uint16_t v; memcpy(&v, bc + i, 2); return v; }
static inline int jumpBytes(uint8_t op) { return ((op & 0x30) >> 4) + 1; }
static inline int32_t jumpDistance(uint32_t at, uint8_t op) {
    switch (op & 0x30) {
    case 0x00: return (int8_t)bc[at];
    case 0x10: return (int16_t)u16(at);
    case 0x20: return u16(at) | ((int32_t)(int8_t)bc[at + 2] << 16);
    default: return (int32_t)u32(at);
    }
}
static inline uint32_t sized(uint32_t *pc, int bytes) {
    uint32_t at = *pc; *pc += bytes;
    switch (bytes) { case 1: return bc[at]; case 2: return u16(at); case 3: return u16(at) | ((uint32_t)bc[at + 2] << 16); default: return u32(at); }
}
static inline char lower(char c) { return c >= 'A' && c <= 'Z' ? c + 32 : c; }

static uint64_t steps, rootTests, dfasRun, dfasToEnd, matches;
static uint64_t *perDFA; static uint32_t dfaCount;

static void interpret(const char *url, uint32_t len, uint32_t flags) {
    uint32_t pc = 0, index = 0;
    while (pc < bcSize) {
        uint32_t start = pc, length = u32(pc);
        pc += 4;
        uint32_t i = 0;
        uint64_t before = steps;
        if (!start) {   // universal rules: plain ones are skipped (read once per list), conditional ones are tested per request
            while (pc < length) {
                uint8_t op = bc[pc], kind = op & 0x0F;
                if (kind == AppendAction) { pc += 1 + ((op & 0xC0) >> 6) + 1; }
                else if (kind == TestFlagsAndAppendAction) {
                    uint32_t at = pc + 1; uint32_t test = sized(&at, ((op & 0x30) >> 4) + 1); sized(&at, ((op & 0xC0) >> 6) + 1); pc = at;
                    uint32_t lt = test & 0xC000, lc = test & 0x30000, rt = test & 0x3FFF;
                    if ((!lt || (lt & flags)) && (!lc || (lc & flags)) && (!rt || (rt & flags))) matches++;
                    rootTests++;
                } else break;
            }
            if (pc >= bcSize) break;
        }
        dfasRun++;
        for (;;) {
            uint8_t op = bc[pc];
            steps++;
            switch (op & 0x0F) {
            case Terminate: goto next;
            case CheckValueCS: case CheckValueCI: {
                if (i > len) goto next;
                char c = i < len ? url[i] : 0; if ((op & 0x0F) == CheckValueCI) c = lower(c);
                if ((uint8_t)c == bc[pc + 1]) { pc += jumpDistance(pc + 2, op); i++; } else pc += 2 + jumpBytes(op);
                break; }
            case JumpTableCS: case JumpTableCI: {
                if (i > len) goto next;
                char c = i < len ? url[i] : 0; if ((op & 0x0F) == JumpTableCI) c = lower(c);
                uint8_t first = bc[pc + 1], last = bc[pc + 2];
                if ((uint8_t)c >= first && (uint8_t)c <= last) { pc += jumpDistance(pc + 3 + ((uint8_t)c - first) * jumpBytes(op), op); i++; }
                else pc += 3 + jumpBytes(op) * (last - first + 1);
                break; }
            case RangeCS: case RangeCI: {
                if (i > len) goto next;
                char c = i < len ? url[i] : 0; if ((op & 0x0F) == RangeCI) c = lower(c);
                if ((uint8_t)c >= bc[pc + 1] && (uint8_t)c <= bc[pc + 2]) { pc += jumpDistance(pc + 3, op); i++; } else pc += 3 + jumpBytes(op);
                break; }
            case Jump:
                if (i >= len) goto next;
                pc += jumpDistance(pc + 1, op); i++;
                break;
            case AppendAction: pc += 1 + ((op & 0xC0) >> 6) + 1; matches++; break;
            case TestFlagsAndAppendAction: { uint32_t at = pc + 1; sized(&at, ((op & 0x30) >> 4) + 1); sized(&at, ((op & 0xC0) >> 6) + 1); pc = at; matches++; break; }
            default: fprintf(stderr, "bad bytecode %#x at %u\n", op, pc); exit(1);
            }
        }
    next:
        if (i >= len) dfasToEnd++;
        if (perDFA && index < dfaCount) perDFA[index] += steps - before;
        index++;
        pc = start + length;
    }
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: dfabench <compiled list> <urls.txt> [repeat] [flagsHex]\n"); return 2; }
    int fd = open(argv[1], O_RDONLY); struct stat st; fstat(fd, &st);
    const uint8_t *file = mmap(0, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    uint32_t version; uint64_t source, actions, urlFilters, topFilters, frameFilters;
    memcpy(&version, file, 4); memcpy(&source, file + 4, 8); memcpy(&actions, file + 12, 8); memcpy(&urlFilters, file + 20, 8); memcpy(&topFilters, file + 28, 8); memcpy(&frameFilters, file + 36, 8);
    bc = file + 64 + source + actions; bcSize = (uint32_t)urlFilters;
    for (uint32_t pc = 0; pc < bcSize; pc += u32(pc)) dfaCount++;
    perDFA = calloc(dfaCount, sizeof(uint64_t));
    int repeat = argc > 3 ? atoi(argv[3]) : 20;
    uint32_t flags = argc > 4 ? (uint32_t)strtoul(argv[4], 0, 16) : (0x0010 | 0x8000 | 0x10000 | 0x200000 | 0x1C0000);   // script, third party, top frame, GET
    FILE *f = fopen(argv[2], "r"); char line[8192]; char **urls = 0; uint32_t *lens = 0; size_t n = 0, cap = 0; uint64_t chars = 0;
    while (fgets(line, sizeof line, f)) {
        size_t l = strlen(line); while (l && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = 0;
        if (!l) continue;
        if (n == cap) { cap = cap ? cap * 2 : 1024; urls = realloc(urls, cap * sizeof *urls); lens = realloc(lens, cap * sizeof *lens); }
        urls[n] = strdup(line); lens[n] = (uint32_t)l; chars += l; n++;
    }
    for (size_t k = 0; k < n; k++) interpret(urls[k], lens[k], flags);   // page the bytecode in
    steps = rootTests = dfasRun = dfasToEnd = matches = 0; memset(perDFA, 0, dfaCount * sizeof(uint64_t));
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    uint64_t t0 = mach_absolute_time();
    for (int r = 0; r < repeat; r++) for (size_t k = 0; k < n; k++) interpret(urls[k], lens[k], flags);
    double ns = (double)(mach_absolute_time() - t0) * tb.numer / tb.denom;
    double per = (double)repeat * n;
    printf("%s\n  version %u, URL-filter bytecode %.1f MB in %u DFAs; top-URL bytecode %.1f MB\n", strrchr(argv[1], '/') ? strrchr(argv[1], '/') + 1 : argv[1], version, bcSize / 1048576.0, dfaCount, topFilters / 1048576.0);
    printf("  %zu URLs (mean %.0f chars): %.1f us per URL; %.0f DFA steps, %.0f universal-rule tests, %.0f of %u DFAs scanned to the URL's end, %.2f actions per URL\n",
           n, (double)chars / n, ns / per / 1000, steps / per, rootTests / per, dfasToEnd / per, dfaCount, matches / per);
    // Which DFAs the steps go to: the biggest shares.
    uint64_t total = 0; for (uint32_t i = 0; i < dfaCount; i++) total += perDFA[i];
    uint64_t top1 = 0, big = 0; uint32_t bigCount = 0; uint32_t pc = 0, idx = 0;
    for (; pc < bcSize; pc += u32(pc), idx++) { if (perDFA[idx] > top1) top1 = perDFA[idx]; if (u32(pc) > 100000) { big += perDFA[idx]; bigCount++; } }
    printf("  steps: %.1f%% in the %u DFAs over 100 KB, %.1f%% in the %u small ones; busiest single DFA %.1f%%\n", 100.0 * big / total, bigCount, 100.0 * (total - big) / total, dfaCount - bigCount, 100.0 * top1 / total);
    return 0;
}
