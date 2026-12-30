#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

// BGE small English v1.5 (a 12-layer BERT) on 8-bit integers, from the one file
// scripts/tab-search-model.py writes. The file is mapped read-only, so its pages are clean: the
// system can drop them at any time and they don't count as Kite's memory.
typedef struct bge_model bge_model;

/// NULL when the file is missing or not the expected one.
bge_model *bge_open(const char *path);
/// No other call may be running.
void bge_close(bge_model *model);
/// Asks the system to read the file ahead; returns at once.
void bge_prefetch(const bge_model *model);
/// The id of a WordPiece (`##` first inside a word), or -1. Non-ASCII pieces are NFC.
int32_t bge_token(const bge_model *model, const char *piece, size_t length);
/// The first token's output for `count` ids (2...128), not normalized. Any number of threads may
/// call it at once; each call needs about 1 MB, which is returned to the system before it ends.
bool bge_encode(const bge_model *model, const uint16_t *ids, int count, float *cls384);

/// Reusable per-worker scratch buffer for batch encoding (avoids per-text mmap/munmap + TLB shootdowns).
typedef struct bge_scratch bge_scratch;
bge_scratch *bge_scratch_new(void);
void bge_scratch_free(bge_scratch *scratch);
bool bge_encode_with_scratch(const bge_model *model, bge_scratch *scratch, const uint16_t *ids, int count, float *cls384);
