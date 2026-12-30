#include "BGE.h"
#include <fcntl.h>
#include <math.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#else
#include <immintrin.h>
#endif

// The same arithmetic as the quantized ONNX model this replaces (MatMulInteger with 8-bit inputs
// quantized per tensor at run time, everything else in float), so the embeddings are the same and
// the ones saved in sessions stay valid.

enum { WIDTH = 384, HIDDEN = 1536, HEADS = 12, HEAD = WIDTH / HEADS, LAYERS = 12, MAX_TOKENS = 128,
       PANEL = 16, VOCABULARY = 30522, BUCKETS = 8192 };
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "the file is little-endian");

/// One weight matrix, `in` × `out`: panels of 16 outputs, in each one the weights of 4 inputs
/// after the other ([in / 4][16][4]), as the integer dot product instructions read them.
typedef struct {
    const int8_t *weights;
    const float *scale, *bias;
    const int32_t *sum;   // of each output's weights
    int in, out;
} dense;

typedef struct { const float *weight, *bias; } norm;

typedef struct {
    dense query, key, value, context, up, down;
    norm attention, output;
} layer;

struct bge_model {
    const uint8_t *file;
    size_t size;
    const uint32_t *buckets;      // BUCKETS + 1 offsets into `words`
    const uint8_t *words;         // entries: length, id (2 bytes), text
    const uint32_t *rows;         // per token: offset in `embeddings` / 48, lowest value, bits
    const uint8_t *embeddings;
    const float *positions;       // MAX_TOKENS × WIDTH, the segment's embedding already added
    float wordScale;
    norm input;
    layer layers[LAYERS];
};

typedef struct {
    char magic[8];
    uint32_t size, buckets, words, rows, embeddings, positions, floats, weights;
    float wordScale;
} header;

static dense next_dense(const float **floats, const int8_t **weights, int in, int out) {
    dense d = { *weights, *floats, *floats + out, (const int32_t *)(*floats + 2 * out), in, out };
    *floats += 3 * out;
    *weights += in * out;
    return d;
}

static norm next_norm(const float **floats) {
    norm n = { *floats, *floats + WIDTH };
    *floats += 2 * WIDTH;
    return n;
}

bge_model *bge_open(const char *path) {
    int file = open(path, O_RDONLY | O_CLOEXEC);
    if (file < 0) return NULL;
    struct stat info;
    const uint8_t *bytes = MAP_FAILED;
    if (fstat(file, &info) == 0 && info.st_size > (off_t)sizeof(header)) {
        bytes = mmap(NULL, (size_t)info.st_size, PROT_READ, MAP_PRIVATE, file, 0);
    }
    close(file);
    if (bytes == MAP_FAILED) return NULL;
    const header *h = (const header *)bytes;
    bge_model *model = NULL;
    if (memcmp(h->magic, "KITEBGE1", 8) != 0 || h->size != (uint64_t)info.st_size || !(model = calloc(1, sizeof *model))) {
        munmap((void *)bytes, (size_t)info.st_size);
        return NULL;
    }
    model->file = bytes;
    model->size = (size_t)info.st_size;
    model->buckets = (const uint32_t *)(bytes + h->buckets);
    model->words = bytes + h->words;
    model->rows = (const uint32_t *)(bytes + h->rows);
    model->embeddings = bytes + h->embeddings;
    model->positions = (const float *)(bytes + h->positions);
    model->wordScale = h->wordScale;
    const float *floats = (const float *)(bytes + h->floats);
    const int8_t *weights = (const int8_t *)(bytes + h->weights);
    model->input = next_norm(&floats);
    for (int i = 0; i < LAYERS; i++) {
        layer *l = &model->layers[i];
        l->query = next_dense(&floats, &weights, WIDTH, WIDTH);
        l->key = next_dense(&floats, &weights, WIDTH, WIDTH);
        l->value = next_dense(&floats, &weights, WIDTH, WIDTH);
        l->context = next_dense(&floats, &weights, WIDTH, WIDTH);
        l->attention = next_norm(&floats);
        l->up = next_dense(&floats, &weights, WIDTH, HIDDEN);
        l->down = next_dense(&floats, &weights, HIDDEN, WIDTH);
        l->output = next_norm(&floats);
    }
    return model;
}

void bge_close(bge_model *model) {
    if (!model) return;
    munmap((void *)model->file, model->size);
    free(model);
}

void bge_prefetch(const bge_model *model) {
    if (!model) return;
    // Prefetch only the sequential transformer weights & positions (~21 MB), skipping
    // the sparse 8.07 MB word embeddings table (a session touches <3% of vocab).
    const uint8_t *start = (const uint8_t *)model->positions;
    const uint8_t *end = model->file + model->size;
    if (start < end) madvise((void *)start, (size_t)(end - start), MADV_WILLNEED);
}

int32_t bge_token(const bge_model *model, const char *piece, size_t length) {
    uint32_t hash = 2166136261u;
    for (size_t i = 0; i < length; i++) hash = (hash ^ (uint8_t)piece[i]) * 16777619u;
    hash = (hash ^ hash >> 15) % BUCKETS;
    const uint8_t *entry = model->words + model->buckets[hash], *end = model->words + model->buckets[hash + 1];
    for (; entry < end; entry += 3 + entry[0]) {
        if (entry[0] == length && memcmp(entry + 3, piece, length) == 0) return entry[1] | entry[2] << 8;
    }
    return -1;
}

// MARK: Vector math

#define INLINE static inline __attribute__((always_inline))
typedef float vf __attribute__((ext_vector_type(16)));
typedef int32_t vi __attribute__((ext_vector_type(16)));
typedef float uvf __attribute__((ext_vector_type(16), aligned(4)));
typedef int32_t uvi __attribute__((ext_vector_type(16), aligned(4)));
#pragma clang fp contract(fast)
#pragma clang diagnostic ignored "-Wpsabi"

INLINE vf load(const float *p) { return *(const uvf *)p; }
INLINE void store(float *p, vf v) { *(uvf *)p = v; }

INLINE float total(vf v) {
    typedef float quarter __attribute__((ext_vector_type(4)));
    quarter q = v.lo.lo + v.lo.hi + (v.hi.lo + v.hi.hi);
    return q.x + q.y + (q.z + q.w);
}

// The polynomials below are our own minimax fits, good to a few 1e-7.

INLINE vf exponential(vf x) {
    x = __builtin_elementwise_max(__builtin_elementwise_min(x, (vf)88.f), (vf)-87.f);
    vf n = __builtin_elementwise_rint(x * 1.44269504088896341f);
    vf r = (x - n * 0.693145751953125f) - n * 1.428606765330187e-6f;   // ln 2 in two parts
    vf p = r * 1.395060030e-3f + 8.368953709e-3f;
    p = p * r + 4.166620417e-2f;
    p = p * r + 1.666651830e-1f;
    p = p * r + 5.000000096e-1f;
    p = p * r * r + r + 1.f;
    vi bits = (__builtin_convertvector(n, vi) + 127) << 23;
    return p * (vf)bits;
}

/// erf: a + a × q(a²) up to 0.93, 1 - exp(-t × g(t)) past it.
INLINE vf error_function(vf a) {
    vf t = __builtin_elementwise_abs(a), s = a * a;
    vf g = t * 1.152246409e-5f - 3.256543750e-4f;
    g = g * t + 3.653770585e-3f;
    g = g * t - 2.378536025e-2f;
    g = g * t + 1.062631605e-1f;
    g = g * t + 6.351359038e-1f;
    g = g * t + 1.128652164f;
    vf large = __builtin_elementwise_copysign((vf)1.f - exponential(-t * g), a);
    vf q = s * -5.953425319e-4f + 4.985884378e-3f;
    q = q * s - 2.676168796e-2f;
    q = q * s + 1.128168198e-1f;
    q = q * s - 3.761248112e-1f;
    q = q * s + 1.283791477e-1f;
    vf small = q * a + a;
    vi pick = t > 0.93f;
    return (vf)(((vi)large & pick) | ((vi)small & ~pick));
}

// MARK: Integer matrix product

#if defined(__aarch64__)
// Inputs are stored signed (less 128): SDOT takes signed × signed.
enum { INPUT_OFFSET = 128 };
#define KERNEL(ROWS) \
INLINE void kernel##ROWS(const int8_t *w, const int8_t *x, int in, int32_t (*out)[PANEL]) { \
    int32x4_t sum[ROWS][4]; \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 4; i++) sum[r][i] = vdupq_n_s32(0); \
    for (int k = 0; k < in; k += 16, w += 256) { \
        int8x16_t input[ROWS]; \
        for (int r = 0; r < ROWS; r++) input[r] = vld1q_s8(x + r * in + k); \
        STEP(ROWS, 0) STEP(ROWS, 1) STEP(ROWS, 2) STEP(ROWS, 3) \
    } \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 4; i++) vst1q_s32(out[r] + 4 * i, sum[r][i]); \
}
#define STEP(ROWS, LANE) { \
    int8x16x4_t weight = vld1q_s8_x4(w + LANE * 64); \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 4; i++) \
        sum[r][i] = vdotq_laneq_s32(sum[r][i], weight.val[i], input[r], LANE); \
}
#else
// Unsigned inputs × signed weights, two products added in 16 bits: the weights are within ±64, so
// 2 × 255 × 64 always fits.
enum { INPUT_OFFSET = 0 };
#define KERNEL(ROWS) \
INLINE void kernel##ROWS(const int8_t *w, const int8_t *x, int in, int32_t (*out)[PANEL]) { \
    __m128i sum[ROWS][4], ones = _mm_set1_epi16(1); \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 4; i++) sum[r][i] = _mm_setzero_si128(); \
    for (int k = 0; k < in; k += 4, w += 64) { \
        for (int r = 0; r < ROWS; r++) { \
            int32_t four; \
            memcpy(&four, x + r * in + k, 4); \
            __m128i input = _mm_set1_epi32(four); \
            for (int i = 0; i < 4; i++) sum[r][i] = _mm_add_epi32(sum[r][i], \
                _mm_madd_epi16(_mm_maddubs_epi16(input, _mm_loadu_si128((const __m128i *)w + i)), ones)); \
        } \
    } \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 4; i++) _mm_storeu_si128((__m128i *)out[r] + i, sum[r][i]); \
}
#define KERNEL_AVX2(ROWS) \
static inline __attribute__((always_inline, target("avx2,fma"))) \
void wide##ROWS(const int8_t *w, const int8_t *x, int in, int32_t (*out)[PANEL]) { \
    __m256i sum[ROWS][2], ones = _mm256_set1_epi16(1); \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 2; i++) sum[r][i] = _mm256_setzero_si256(); \
    for (int k = 0; k < in; k += 4, w += 64) { \
        for (int r = 0; r < ROWS; r++) { \
            int32_t four; \
            memcpy(&four, x + r * in + k, 4); \
            __m256i input = _mm256_set1_epi32(four); \
            for (int i = 0; i < 2; i++) sum[r][i] = _mm256_add_epi32(sum[r][i], \
                _mm256_madd_epi16(_mm256_maddubs_epi16(input, _mm256_loadu_si256((const __m256i *)w + i)), ones)); \
        } \
    } \
    for (int r = 0; r < ROWS; r++) for (int i = 0; i < 2; i++) _mm256_storeu_si256((__m256i *)out[r] + i, sum[r][i]); \
}
KERNEL_AVX2(4)
KERNEL_AVX2(1)
#endif
KERNEL(4)
KERNEL(1)
typedef void (*kernel)(const int8_t *, const int8_t *, int, int32_t (*)[PANEL]);

typedef struct { float scale; int32_t zero; } quantization;

/// The whole tensor to 0...255 with one scale and zero point, as ONNX's DynamicQuantizeLinear.
INLINE quantization quantize(const float *x, int count, int8_t *out) {
    vf low = 0, high = 0;
    for (int i = 0; i < count; i += 16) {
        vf v = load(x + i);
        low = __builtin_elementwise_min(low, v);
        high = __builtin_elementwise_max(high, v);
    }
    float min = __builtin_reduce_min(low), max = __builtin_reduce_max(high);
    float scale = max == min ? 1 : (max - min) / 255;
    float zero = rintf(fminf(fmaxf(-min / scale, 0), 255));
    typedef int8_t bytes __attribute__((ext_vector_type(16)));
    for (int i = 0; i < count; i += 16) {
        vf v = __builtin_elementwise_rint(load(x + i) / scale);
        v = __builtin_elementwise_max(__builtin_elementwise_min(v, (vf)(255 - zero)), (vf)-zero) + (zero - INPUT_OFFSET);
        bytes b = __builtin_convertvector(__builtin_convertvector(v, vi), bytes);
        memcpy(out + i, &b, 16);
    }
    return (quantization){ scale, (int32_t)zero };
}

INLINE void multiply(const dense *d, const int8_t *x, quantization q, int rows, float *out, kernel four, kernel one) {
    for (int panel = 0; panel < d->out; panel += PANEL) {
        const int8_t *weights = d->weights + panel * d->in;
        vi offset = *(const uvi *)(d->sum + panel) * (INPUT_OFFSET - q.zero);
        vf scale = load(d->scale + panel) * q.scale, bias = load(d->bias + panel);
        int32_t products[4][PANEL] __attribute__((aligned(64)));
        for (int row = 0; row < rows;) {
            // Two or three rows left are as quick as four: `x` has room for the rows past the end.
            int n = rows - row < 4 ? rows - row : 4;
            (n == 1 ? one : four)(weights, x + row * d->in, d->in, products);
            for (int r = 0; r < n; r++, row++) {
                vi sum = *(const vi *)products[r] + offset;
                store(out + row * d->out + panel, __builtin_convertvector(sum, vf) * scale + bias);
            }
        }
    }
}

// MARK: Layers

/// Pages the system zeroes, touched only as far as the text is long.
typedef struct {
    float x[MAX_TOKENS * WIDTH];
    union {
        struct { float query[MAX_TOKENS * WIDTH], key[MAX_TOKENS * WIDTH], value[MAX_TOKENS * WIDTH]; };
        float hidden[MAX_TOKENS * HIDDEN];
    };
    float result[MAX_TOKENS * WIDTH];
    float keys[HEAD * MAX_TOKENS], scores[4 * MAX_TOKENS];
    int8_t bytes[MAX_TOKENS * HIDDEN];
} scratch;

/// `x` + `added`, normalized, into `x`.
INLINE void add_norm(float *x, const float *added, const norm *n, int rows) {
    for (int row = 0; row < rows; row++, x += WIDTH, added += WIDTH) {
        vf sum = 0, squares = 0;
        for (int i = 0; i < WIDTH; i += 16) {
            vf v = load(x + i) + load(added + i);
            sum += v;
            store(x + i, v);
        }
        float mean = total(sum) / WIDTH;
        for (int i = 0; i < WIDTH; i += 16) {
            vf v = load(x + i) - mean;
            squares += v * v;
        }
        float scale = 1 / sqrtf(total(squares) / WIDTH + 1e-12f);
        for (int i = 0; i < WIDTH; i += 16) {
            store(x + i, (load(x + i) - mean) * scale * load(n->weight + i) + load(n->bias + i));
        }
    }
}

/// The 12 heads' softmax(query · keyᵀ / √32) · value, into `result`. Works on whole groups of 4
/// rows and 16 columns: what lies past the text's tokens is never read again.
INLINE void attend(scratch *s, int rows) {
    for (int head = 0; head < WIDTH; head += HEAD) {
        for (int i = 0; i < HEAD; i++) for (int j = 0; j < rows; j++) {
            s->keys[i * MAX_TOKENS + j] = s->key[j * WIDTH + head + i];
        }
        for (int row = 0; row < rows; row += 4) {
            const float *query = s->query + row * WIDTH + head;
            for (int j = 0; j < rows; j += 16) {
                vf sum[4] = { 0, 0, 0, 0 };
                for (int i = 0; i < HEAD; i++) {
                    vf key = load(s->keys + i * MAX_TOKENS + j);
                    for (int r = 0; r < 4; r++) sum[r] += key * query[r * WIDTH + i];
                }
                for (int r = 0; r < 4; r++) store(s->scores + r * MAX_TOKENS + j, sum[r] * 0.17677669529663687f);
            }
            for (int r = 0; r < 4; r++) {
                float *scores = s->scores + r * MAX_TOKENS;
                for (int j = rows; j % 16; j++) scores[j] = -INFINITY;
                vf high = -INFINITY, sum = 0;
                for (int j = 0; j < rows; j += 16) high = __builtin_elementwise_max(high, load(scores + j));
                float max = __builtin_reduce_max(high);
                for (int j = 0; j < rows; j += 16) {
                    vf e = exponential(load(scores + j) - max);
                    sum += e;
                    store(scores + j, e);
                }
                float scale = 1 / total(sum);
                for (int j = 0; j < rows; j += 16) store(scores + j, load(scores + j) * scale);
            }
            for (int r = 0; r < 4; r += 2) {
                const float *a = s->scores + r * MAX_TOKENS, *b = a + MAX_TOKENS;
                vf sum[4] = { 0, 0, 0, 0 };
                for (int j = 0; j < rows; j++) {
                    const float *value = s->value + j * WIDTH + head;
                    vf low = load(value), high = load(value + 16);
                    sum[0] += low * a[j];
                    sum[1] += high * a[j];
                    sum[2] += low * b[j];
                    sum[3] += high * b[j];
                }
                float *out = s->result + (row + r) * WIDTH + head;
                store(out, sum[0]);
                store(out + 16, sum[1]);
                store(out + WIDTH, sum[2]);
                store(out + WIDTH + 16, sum[3]);
            }
        }
    }
}

/// `x` gets the token's embedding: 8-bit values, saved per token with as many bits as they need.
static void embed(const bge_model *m, int token, float *x) {
    uint32_t row = m->rows[token];
    const uint8_t *packed = m->embeddings + (size_t)(row >> 12) * 48;
    int low = (int)(row >> 4 & 255) - 128, bits = row & 15, available = 0;
    uint32_t buffer = 0, mask = (1u << bits) - 1;
    for (int i = 0; i < WIDTH; i++) {
        if (available < bits) {
            buffer |= (uint32_t)*packed++ << available;
            available += 8;
        }
        x[i] = (float)(low + (int)(buffer & mask)) * m->wordScale;
        buffer >>= bits;
        available -= bits;
    }
}

INLINE void encode(const bge_model *m, scratch *s, const uint16_t *ids, int count, float *cls384, kernel four, kernel one) {
    for (int i = 0; i < count; i++) embed(m, ids[i], s->x + i * WIDTH);
    add_norm(s->x, m->positions, &m->input, count);
    for (int i = 0; i < LAYERS; i++) {
        const layer *l = &m->layers[i];
        quantization q = quantize(s->x, count * WIDTH, s->bytes);
        multiply(&l->query, s->bytes, q, count, s->query, four, one);
        multiply(&l->key, s->bytes, q, count, s->key, four, one);
        multiply(&l->value, s->bytes, q, count, s->value, four, one);
        attend(s, count);
        q = quantize(s->result, count * WIDTH, s->bytes);
        multiply(&l->context, s->bytes, q, count, s->result, four, one);
        add_norm(s->x, s->result, &l->attention, count);
        q = quantize(s->x, count * WIDTH, s->bytes);
        multiply(&l->up, s->bytes, q, count, s->hidden, four, one);
        for (int j = 0; j < count * HIDDEN; j += 16) {
            vf v = load(s->hidden + j);
            store(s->hidden + j, v * (error_function(v * 0.70710678118654752f) + 1.f) * 0.5f);
        }
        q = quantize(s->hidden, count * HIDDEN, s->bytes);
        multiply(&l->down, s->bytes, q, count, s->result, four, one);
        add_norm(s->x, s->result, &l->output, count);
    }
    memcpy(cls384, s->x, WIDTH * sizeof(float));
}

#if !defined(__aarch64__)
static __attribute__((target("avx2,fma"), noinline))
void encode_avx2(const bge_model *m, scratch *s, const uint16_t *ids, int count, float *cls384) {
    encode(m, s, ids, count, cls384, wide4, wide1);
}
#endif

static __attribute__((noinline))
void encode_baseline(const bge_model *m, scratch *s, const uint16_t *ids, int count, float *cls384) {
    encode(m, s, ids, count, cls384, kernel4, kernel1);
}

struct bge_scratch {
    scratch buf;
};

bge_scratch *bge_scratch_new(void) {
    bge_scratch *s = mmap(NULL, sizeof *s, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return s == MAP_FAILED ? NULL : s;
}

void bge_scratch_free(bge_scratch *s) {
    if (s) munmap(s, sizeof *s);
}

bool bge_encode_with_scratch(const bge_model *model, bge_scratch *s, const uint16_t *ids, int count, float *cls384) {
    if (!model || !s || count < 2 || count > MAX_TOKENS) return false;
    for (int i = 0; i < count; i++) if (ids[i] >= VOCABULARY) return false;
#if !defined(__aarch64__)
    if (__builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma")) encode_avx2(model, &s->buf, ids, count, cls384);
    else
#endif
    encode_baseline(model, &s->buf, ids, count, cls384);
    return true;
}

bool bge_encode(const bge_model *model, const uint16_t *ids, int count, float *cls384) {
    if (!model || count < 2 || count > MAX_TOKENS) return false;
    bge_scratch *s = bge_scratch_new();
    if (!s) return false;
    bool ok = bge_encode_with_scratch(model, s, ids, count, cls384);
    bge_scratch_free(s);
    return ok;
}
