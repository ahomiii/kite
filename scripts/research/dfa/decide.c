// Do two compiled WebKit content rule lists decide the same? A port of what WebKit does with a list for
// one load: ContentExtensionsBackend::actionsFromContentRuleList over DFABytecodeInterpreter::interpret
// (WebKit, BSD license), with flags, top-URL / frame-URL conditions and ignore-previous-rules.
//
//   clang -O2 decide.c -o decide
//   decide <old list> <new list> <cases.tsv>
//
// cases.tsv: resource URL, main frame's URL, frame's URL, flags in hex (ResourceLoadInfo.h), one per line.
// The lists are the files WKContentRuleListStore writes (version 21/22). Hiding selectors are compared as a
// set, split at their top-level commas; every other action in order. Prints the cases that differ.
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

enum { FirstOfConditions = 0x1C0000, IfTop = 0x40000, UnlessTop = 0x80000, IfFrame = 0x140000, UnlessFrame = 0x180000 };
typedef struct { const uint8_t *p; uint64_t n; } Span;
typedef struct { uint64_t *v; size_t n, cap; } Set;
typedef struct { Span actions, url, top, frame; Set everyURL, topSet, frameSet; char topURL[8192], frameURL[8192]; } List;

static uint32_t number(const uint8_t *p, int bytes) { uint32_t v = 0; memcpy(&v, p, bytes); return v; }
static int32_t jump(const uint8_t *p, int bytes) { uint32_t v = number(p, bytes); int s = 32 - 8 * bytes; return (int32_t)(v << s) >> s; }
static void add(Set *s, uint64_t v) { if (s->n == s->cap) { s->cap = s->cap ? 2 * s->cap : 256; s->v = realloc(s->v, 8 * s->cap); } s->v[s->n++] = v; }
static int order(const void *a, const void *b) { uint64_t x = *(uint64_t *)a, y = *(uint64_t *)b; return x < y ? -1 : x > y; }
static void unique(Set *s) { qsort(s->v, s->n, 8, order); size_t k = 0; for (size_t i = 0; i < s->n; i++) if (!i || s->v[i] != s->v[i - 1]) s->v[k++] = s->v[i]; s->n = k; }
static int has(const Set *s, uint64_t v) { return bsearch(&v, s->v, s->n, 8, order) != 0; }
static int group(uint32_t want, uint32_t flags, uint32_t mask) { return !(want & mask) || (want & mask & flags); }

static void action(Span b, uint32_t *pc, uint32_t flags, Set *out) {
    uint8_t op = b.p[(*pc)++]; int fs = (op & 0xF) == 8 ? ((op & 0x30) >> 4) + 1 : 0, as = ((op & 0xC0) >> 6) + 1;
    uint32_t want = fs ? number(b.p + *pc, fs) : 0, where = number(b.p + *pc + fs, as), method = want & 0x1E00000, have = flags & 0x1E00000;
    *pc += fs + as;
    if (group(want, flags, 0xC000) && group(want, flags, 0x30000) && group(want, flags, 0x3FFF) && (!method || method == have || have == 0x1E00000)) add(out, (uint64_t)want << 32 | where);
}

// `universal`: only the unconditional rules at the first machine's root; else everything a URL matches.
static void interpret(Span b, const char *url, uint32_t flags, Set *out, int universal) {
    uint32_t len = (uint32_t)strlen(url);
    for (uint32_t pc = 0, start = 0; pc < b.n; pc = start) {
        uint32_t end = pc + number(b.p + pc, 4), i = 0; int root = pc == 0;
        pc += 4; start = end;
        if (root) while (pc < end) {
            uint8_t op = b.p[pc] & 0xF;
            if (op != 6 && op != 8) break;
            Set skip = {0}; action(b, &pc, flags, (op == 6) == universal ? out : &skip); free(skip.v);
        }
        if (universal) return;
        while (pc < end) {
            uint8_t op = b.p[pc], kind = op & 0xF; int w = ((op & 0x30) >> 4) + 1; char c = i < len ? url[i] : 0;
            if ((kind == 0 || kind == 2 || kind == 4) && c >= 'A' && c <= 'Z') c += 32;
            if (kind == 10) break;
            if (kind == 6 || kind == 8) { action(b, &pc, flags, out); continue; }
            if (kind == 11) { if (i >= len) break; pc += jump(b.p + pc + 1, w); i++; continue; }
            if (i > len) break;
            uint8_t lo = b.p[pc + 1], hi = kind < 2 ? lo : b.p[pc + 2]; int in = (uint8_t)c >= lo && (uint8_t)c <= hi;
            if (kind < 2) pc += in ? jump(b.p + pc + 2, w) : 2 + w;
            else if (kind < 4) pc += in ? jump(b.p + pc + 3 + ((uint8_t)c - lo) * w, w) : 3 + w * (hi - lo + 1);
            else if (kind < 6) pc += in ? jump(b.p + pc + 3, w) : 3 + w;
            else { fprintf(stderr, "bad bytecode %#x\n", op); exit(1); }
            if (in) i++;
        }
    }
}

static List open_list(const char *path) {
    List l = {0}; struct stat st; int fd = open(path, O_RDONLY); if (fd < 0 || fstat(fd, &st)) { perror(path); exit(1); }
    const uint8_t *f = mmap(0, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0); uint64_t n[5]; memcpy(n, f + 4, 40);
    const uint8_t *p = f + 64 + n[0]; l.actions = (Span){p, n[1]}; p += n[1]; l.url = (Span){p, n[2]}; p += n[2]; l.top = (Span){p, n[3]}; p += n[3]; l.frame = (Span){p, n[4]};
    interpret(l.url, "", 0, &l.everyURL, 1);
    return l;
}

static void conditions(Span b, const char *url, char *known, Set *s) {
    if (s->cap && !strcmp(known, url)) return;
    strlcpy(known, url, 8192); s->n = 0; if (!s->cap) { s->cap = 256; s->v = malloc(8 * 256); }
    if (b.n) { interpret(b, url, 0xFFFFFFFF, s, 0); interpret(b, url, 0xFFFFFFFF, s, 1); }
    unique(s);
}

typedef struct { char **v; size_t n, cap; } Texts;
static void text(Texts *t, const char *s, size_t n) { while (n && *s == ' ') s++, n--; while (n && s[n - 1] == ' ') n--; if (t->n == t->cap) { t->cap = t->cap ? 2 * t->cap : 64; t->v = realloc(t->v, 8 * t->cap); } t->v[t->n++] = strndup(s, n); }
static int texts(const void *a, const void *b) { return strcmp(*(char **)a, *(char **)b); }

// "kind|text" of every action left, hiding selectors sorted after the others.
static void decide(List *l, char *url, char *top, char *frame, uint32_t flags, Texts *out) {
    conditions(l->top, top, l->topURL, &l->topSet); conditions(l->frame, frame, l->frameURL, &l->frameSet);
    Set hit = {0}, left = {0}; interpret(l->url, url, flags | FirstOfConditions, &hit, 0); unique(&hit);
    for (size_t i = 0; i < hit.n; i++) {
        uint32_t c = (hit.v[i] >> 32) & FirstOfConditions;
        int keep = c == 0 || (c == IfTop && has(&l->topSet, hit.v[i])) || (c == UnlessTop && !has(&l->topSet, hit.v[i]))
            || (c == IfFrame && has(&l->frameSet, hit.v[i])) || (c == UnlessFrame && !has(&l->frameSet, hit.v[i]));
        if (keep) add(&left, (uint32_t)hit.v[i]);
    }
    for (size_t i = 0; i < l->everyURL.n; i++) add(&left, (uint32_t)l->everyURL.v[i]);
    qsort(left.v, left.n, 8, order);
    size_t first = 0; for (size_t i = 0; i < left.n; i++) if (l->actions.p[left.v[i]] == 4) first = i + 1;
    Texts css = {0}; char kind[32]; int blocks = 0;
    for (size_t i = first; i < left.n; i++) {
        const uint8_t *a = l->actions.p + left.v[i];
        if (*a == 0) { if (!blocks++) text(out, "0|", 2); continue; }   // blocked once or twice is the same
        if (*a != 2) { uint32_t n = *a == 7 || *a == 8 || *a == 3 ? number(a + 1, 4) : 0; int k = snprintf(kind, sizeof kind, "%d|", *a); char *s = malloc(n + 32); memcpy(s, kind, k); for (uint32_t j = 0; j < n; j++) s[k + j] = a[1 + j] ? a[1 + j] : '.'; text(out, s, k + n); free(s); continue; }
        const char *s = (const char *)a + 5; size_t n = number(a + 1, 4) - 4, from = 0; int depth = 0; char quote = 0;
        for (size_t j = 0; j <= n; j++) {
            if (j < n && s[j] == '\\') { j++; continue; }
            if (j < n && quote) { if (s[j] == quote) quote = 0; continue; }
            if (j < n && (s[j] == '"' || s[j] == '\'')) { quote = s[j]; continue; }
            if (j < n && (s[j] == '(' || s[j] == '[')) depth++;
            if (j < n && (s[j] == ')' || s[j] == ']')) depth--;
            if (j == n || (s[j] == ',' && !depth)) { text(&css, s + from, j - from); from = j + 1; }
        }
    }
    qsort(css.v, css.n, 8, texts);
    for (size_t i = 0; i < css.n; i++) if (!i || strcmp(css.v[i], css.v[i - 1])) text(out, css.v[i], strlen(css.v[i]));
    for (size_t i = 0; i < css.n; i++) free(css.v[i]);
    free(css.v); free(hit.v); free(left.v);
}

int main(int argc, char **argv) {
    if (argc != 4) { fprintf(stderr, "usage: decide <old list> <new list> <cases.tsv>\n"); return 2; }
    List a = open_list(argv[1]), b = open_list(argv[2]); FILE *f = fopen(argv[3], "r"); static char line[32768];
    size_t cases = 0, acted = 0, hiding = 0, selectors = 0, blocked = 0, different = 0;
    while (fgets(line, sizeof line, f)) {
        char *rest = line, *url = strsep(&rest, "\t"), *top = strsep(&rest, "\t"), *frame = strsep(&rest, "\t"); uint32_t flags = (uint32_t)strtoul(rest, 0, 16);
        Texts x = {0}, y = {0}; decide(&a, url, top, frame, flags, &x); decide(&b, url, top, frame, flags, &y);
        int same = x.n == y.n; for (size_t i = 0; same && i < x.n; i++) same = !strcmp(x.v[i], y.v[i]);
        size_t css = 0; for (size_t i = 0; i < x.n; i++) { if (!strcmp(x.v[i], "0|")) blocked++; if (x.v[i][1] != '|') css++; }
        cases++; acted += x.n > 0; hiding += css > 0; selectors += css;
        if (!same && different++ < 10) { printf("DIFFERENT %s\t%s\t%s\t%x: %zu / %zu actions\n", url, top, frame, flags, x.n, y.n); for (size_t i = 0; i < 3; i++) printf("   %.100s  ///  %.100s\n", i < x.n ? x.v[i] : "", i < y.n ? y.v[i] : ""); }
        for (size_t i = 0; i < x.n; i++) free(x.v[i]);
        for (size_t i = 0; i < y.n; i++) free(y.v[i]);
        free(x.v); free(y.v);
    }
    printf("%zu cases, %zu with actions (%zu blocked), %zu with hiding rules (%zu selectors): %zu decided differently\n", cases, acted, blocked, hiding, selectors, different);
    return different != 0;
}
