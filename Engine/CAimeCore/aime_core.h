#ifndef AIME_CORE_H
#define AIME_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AimeTypoHit {
    uint8_t code[22];   /* Read exactly length bytes. No NUL terminator required. */
    uint8_t length;
    uint8_t multiplier;
} AimeTypoHit;

/* ABI 1 uses a 24-byte AimeTypoHit with alignment 1. */
uint32_t aime_core_abi_version(void);

/* One mutable composition per input client. Spelling offsets count ASCII
 * keys. The active spelling starts at head. caret and query_len are relative
 * to head. Copy any needed bytes before another apply or free. */
typedef struct AimePreedit {
    const uint8_t *keys;
    size_t len, head, caret, query_len;
    const uint8_t *converted;
    size_t converted_len;
} AimePreedit;
enum {
    AIME_RESET = 0, AIME_INSERT, AIME_RECONVERT, AIME_BACKSPACE, AIME_DELETE,
    AIME_LEFT, AIME_RIGHT, AIME_SYLLABLE_LEFT, AIME_SYLLABLE_RIGHT, AIME_CHOOSE,
    AIME_COMMAND_SPACE
};
void *aime_composition_create(void);
void aime_composition_free(void *handle);
/* Borrow UTF-8 text (one key, reconversion keys or a chosen word) and live
 * Rime suffix. position supplies a dictionary boundary for syllable moves.
 * Nonnegative status fills out: 0 unchanged, 1 edit, 2 move, 3 commit.
 * A negative status indicates invalid arguments or internal failure. */
int32_t aime_composition_apply(void *handle, int32_t operation, size_t position,
                               const uint8_t *text, size_t len, const uint8_t *suffix,
                               size_t remaining, AimePreedit *out);
/* Non-mutating punctuation preview. Returns consumed key count or -1. */
ptrdiff_t aime_composition_consumed(const void *handle, const uint8_t *suffix, size_t len);

typedef struct AimeTerminalItem {
    uint32_t value, detail; /* Byte offsets in the signed catalog, never pointers. */
} AimeTerminalItem;

typedef struct AimeTerminalMatch {
    uint32_t prefix_start; /* Byte offset in before. */
    uint32_t source;       /* None, branches, scripts, directories, paths. */
    uint32_t flags;        /* Bits 0/1: allow dash, file argument.
                             Bits 2..3: no paths, fallback, files, directories. */
} AimeTerminalMatch;

/* Borrow the packed catalog and both cursor fragments for one synchronous query.
 * Return candidate count, -5 for no match, or another negative error.
 * Discard both outputs on any negative result. */
int32_t aime_terminal_match(const uint8_t *data, size_t len,
                            const uint8_t *before, size_t before_len,
                            const uint8_t *after, size_t after_len,
                            AimeTerminalMatch *result, AimeTerminalItem *out, size_t capacity);

/* Keep catalog rows as offsets. Only local values (already filtered) and
 * original ZLE arguments are provided as UTF-8 with cumulative end offsets.
 * Each group has at most 64 values. options_only is 0 or 1. */
typedef struct AimeCompletionValues {
    const uint8_t *bytes;
    size_t len;
    const uint32_t *ends;
    size_t local_count, argument_count;
    uint32_t options_only;
} AimeCompletionValues;

/* Local rows stay at the front. Return the remaining rows as increasing
 * one-based positions in [items, original ARGS]. Borrow every input for one
 * call. Output storage must be disjoint. Discard it on a negative result. */
int32_t aime_completion_menu(const uint8_t *data, size_t len,
                             const AimeTerminalItem *items, size_t count,
                             const uint8_t *prefix, size_t prefix_len,
                             const uint8_t *tail, size_t tail_len,
                             const AimeCompletionValues *values,
                             uint32_t *out, size_t capacity);

/* M12. Inputs are borrowed for one call. Outputs are increasing one-based
 * positions; discard all outputs if the return value is negative.
 * ends has count cumulative UTF-8 byte lengths. Values before base are
 * catalog entries; positions refer to the original remaining ZLE arguments.
 * Mode 0: normal, 1: options only, 2: deduplicate local and catalog items. */
int32_t aime_completion_merge(const uint8_t *bytes, size_t len,
                              const uint32_t *ends, size_t count, size_t base,
                              uint32_t mode, uint32_t *out, size_t capacity);
/* Cumulative UTF-8 offsets for target value/detail then original value/detail
 * pairs. Returns a one-based original argument position, or -5 for no match. */
int32_t aime_completion_argument(const uint8_t *bytes, size_t len,
                                 const uint32_t *ends, size_t count);
/* Local names use the same end offsets. Bits 0/1 allow a dash / append slash. */
int32_t aime_completion_local(const uint8_t *bytes, size_t len,
                              const uint32_t *ends, size_t count,
                              const uint8_t *prefix, size_t prefix_len,
                              const uint8_t *tail, size_t tail_len,
                              uint32_t flags, uint32_t *out, size_t capacity);
/* First original match, -5 for absent. */
int32_t aime_completion_find(const uint8_t *data, size_t len,
                             const AimeTerminalItem *items, size_t count,
                             const uint8_t *value, size_t value_len);
/* Positions refer to items from the same immutable terminal catalog. */
int32_t aime_completion_filter(const uint8_t *data, size_t len,
                               const AimeTerminalItem *items, size_t count,
                               const uint8_t *prefix, size_t prefix_len,
                               const uint8_t *tail, size_t tail_len,
                               uint32_t *out, size_t capacity);
/* Return the continuation byte count including the existing tail, or -5
 * for no match. */
int32_t aime_completion_suffix(const uint8_t *value, size_t len,
                               const uint8_t *prefix, size_t prefix_len,
                               const uint8_t *tail, size_t tail_len);

/* Validate a reply suffix before passing it to the shell. */
int32_t aime_completion_valid_suffix(const uint8_t *value, size_t len);
/* Validate the surrounding text immediately before insertion. */
int32_t aime_completion_can_insert(const uint8_t *before, size_t before_len,
                                   const uint8_t *after, size_t after_len);

/* Immutable AIMEPRD1 payload without its trailing SHA-256. The query rows
 * are UTF-8 with cumulative byte ends. Borrowed inputs and disjoint output.
 * Returns count, or a negative error (discard the whole result). Zero weight
 * denotes a term absent from the dictionary. */
int32_t aime_prediction_weights(const uint8_t *data, size_t len,
                                const uint8_t *bytes, size_t bytes_len,
                                const uint32_t *ends, size_t count, uint32_t *out);

/* One synchronous VimeML step. Each row borrows 12288 aligned binary16
 * scores and count token IDs in 0..12287 (duplicates allowed). */
typedef struct AimeBeamRow {
    const void *scores;
    const intptr_t *ids;
    size_t count;
    float score;
} AimeBeamRow;

typedef struct AimeBeamPick {
    int32_t token;
    int32_t parent;
    float score;
} AimeBeamPick;

/* 1..16 rows, keep 8/16/24, first 0/1. Disjoint out has count * keep slots.
 * Return EOS picks in encounter order, then at most keep active picks by
 * descending cumulative score. A negative result leaves out untouched. */
int32_t aime_beam(const AimeBeamRow *rows, size_t count, size_t keep, int32_t eos,
                  uint32_t first, AimeBeamPick *out, size_t capacity);

/* Borrow Swift's immutable PQ16 table. idmap holds vocab_size entries, codes
 * holds rows * 16 bytes and codebooks holds 16 * 256 * 4 binary16 values. */
typedef struct AimeNGramTable {
    const int32_t *idmap;
    const uint8_t *codes;
    const uint16_t *codebooks;
    size_t vocab_size;
    size_t rows;
    size_t codes_len;
} AimeNGramTable;

/* Mode 0: 2..256 token IDs, prefix 2..len, up to 12 marker positions.
 * Fill the entire padded tensor (len..256 rows of 128 binary16 elements).
 * Mode 1: same IDs and prefix, no markers, four decoder rows of 64.
 * Mode 2: 1..4096 row indices, no prefix or markers, 64 elements per row.
 * Disjoint output. Return the element count, or a negative error without writes. */
int32_t aime_ngram(const AimeNGramTable *table, uint32_t mode, const int32_t *ids,
                   size_t len, size_t prefix, const int32_t *markers, size_t count,
                   uint16_t *out, size_t capacity);

/* Borrow the immutable flat Unigram trie only during aime_tokenize. Lengths
 * are nodes, nodes, nodes+1, edge_count, edge_count and 256 respectively. */
typedef struct AimeTokenizerTable {
    const int32_t *ids;
    const float *scores;
    const int32_t *starts;
    const uint8_t *edges;
    const int32_t *targets;
    const int32_t *byte_tokens;
    size_t nodes;
    size_t edge_count;
} AimeTokenizerTable;

/* 1..256 UTF-8 rows, <=INT32_MAX/3 - 256 bytes total. ends and out_ends are cumulative
 * offsets in bytes and token IDs respectively. Modes: 0 candidates, 1 prefixed contexts, 2 VimeML.
 * Use disjoint output buffers. Returns
 * total IDs or an error without writes. */
int32_t aime_tokenize(const AimeTokenizerTable *table, const uint8_t *input,
                      size_t length, const uint32_t *ends, size_t count, uint32_t mode,
                      int32_t *out, size_t capacity, uint32_t *out_ends);

/* Up to 256 eligible Rime scores. has_context is 0 or 1. A positive result
 * writes the entire permutation of eligible indices to disjoint caller storage.
 * Zero leaves the current order intact. Negative values indicate errors. */
int32_t aime_rerank(const float *logits, size_t count, uint32_t has_context,
                    uint8_t *out, size_t capacity);

/* One page of 1..256 hints. Borrow an 8-byte-aligned pinyin-readings.bin
 * and rows [word_bytes, input_bytes, force, UTF-8 word, lowercase input].
 * Header fields are u8. Each word has 1..8 scalars, input 1..192 bytes,
 * force 0 (mismatches only) or 1 (standard reading, e.g. swapped keys).
 * Output is a sequence of u8 byte lengths and UTF-8 hints, 0 for absent.
 * Supply 128 writable bytes per row. Returns bytes written or a negative
 * error with no writes. No pointers survive the call. */
int32_t aime_hints_batch(const uint8_t *table, size_t table_len,
                         const uint8_t *rows, size_t len, size_t count,
                         uint32_t mask, uint8_t *out, size_t capacity);

/* Tone hints: mode 0 matches, 1 selects a reading, 2 aligns individual
 * characters, 3 selects a combination of segment readings. Input consists of
 * lowercase keys. en_mask marks positions of 嗯. Each segment starts with
 * (reading_count << 8) | syllable_count. For each reading supply its signed
 * weight followed by one word per syllable (bytes in low 48 bits, first
 * letter in low byte, length in bits 48..55). Modes 0, 1, 3 accept 1..192
 * keys, up to 2048 words and 8 syllables. Mode 2 accepts up to INT32_MAX
 * keys and words, one syllable per segment, up to 65536 readings each.
 * Mode 0 returns 0/1 without writing. Other modes write one zero-based
 * reading index per segment in disjoint output and return the count.
 * Zero means no alignment. Negative status indicates an error. */
int32_t aime_hints(uint32_t mode, const uint8_t *input, size_t len,
                   uint32_t mask, uint32_t en_mask, const uint64_t *data,
                   size_t words, uint16_t *out, size_t capacity);

/* Each two keys can produce six bytes. Keep the joined result in int32_t. */
enum { AIME_SHUANGPIN_MAX_KEYS = (INT32_MAX / 6) * 2 };

/* A layout has 27 rows of 28 slots. a-z=0..25, semicolon=26, column
 * 27 holds a lone key. Each uint64_t stores up to six reading bytes
 * (first byte in the low bits), length in bits 48..55 and kind in 56..63.
 * Kind 0=absent, 1=standard, 2=swap, 3=partial. Partial readings may be empty.
 * Borrow exactly 756 slots for each call. Input: 1..AIME_SHUANGPIN_MAX_KEYS
 * ASCII keys including apostrophes. Outputs must be disjoint from the inputs.
 * -4 means a real miss. -1/-2/-3 signal an error. Failures leave output intact. */
typedef struct AimeShuangpinUnit {
    uint32_t start;
    uint16_t slot;
    uint8_t kind;
} AimeShuangpinUnit;

/* Returns the unit count, or the number of bytes for the joined reading. */
int32_t aime_shuangpin_decode_units(const uint64_t *table, const uint8_t *input, size_t len,
                                    AimeShuangpinUnit *out, size_t capacity);
int32_t aime_shuangpin_pinyin(const uint64_t *table, const uint8_t *input, size_t len,
                              uint8_t complete_only, uint8_t *out, size_t capacity);
/* Return the original key offset of a whole-syllable suffix, len for empty rest. */
int32_t aime_shuangpin_suffix(const uint64_t *table, const uint8_t *input, size_t len,
                              const uint8_t *rest, size_t rest_len);

/* Copy newline-separated lowercase ASCII syllables (1..6 letters each).
 * NULL on error. Free exactly once after all concurrent readers finish. */
void *aime_edges_create(const uint8_t *bytes, size_t len);
void aime_edges_free(void *handle);

/* 1..INT32_MAX-1 lowercase ASCII input bytes. Two disjoint writable arrays, each
 * of capacity >= len+1. Returns len+1 Boolean bytes per array. When the
 * whole spelling is valid, only suffix[len] is set in the suffix array.
 * Both probes below leave outputs unchanged on error (-1/-2/-3). */
int32_t aime_syllable_edges(const void *handle, const uint8_t *input, size_t len,
                             uint8_t *prefix, uint8_t *suffix, size_t capacity);

/* Split count..6*count lowercase keys. For 2..32 syllables supply count
 * disjoint output bytes. Returns count exclusive end offsets, 0 for no split. */
int32_t aime_syllable_split(const void *handle, const uint8_t *input, size_t len,
                            uint8_t *ends, size_t count);

/* UTF-8 input (1..INT32_MAX bytes), mask 1..2047. Supply capacity >= len
 * writable bytes. Input and output may overlap. Returns UTF-8 length, without NUL. */
int32_t aime_fuzzy_canonical(const uint8_t *input, size_t len, uint32_t mask,
                             uint8_t *out, size_t capacity);

/* One or more lowercase ASCII codes (1..22 letters), separated by LF.
 * A single trailing LF is optional. The returned immutable index owns its
 * data and may be queried concurrently. Returns NULL on failure. */
void *aime_typo_create(const uint8_t *bytes, size_t len);

/* Release exactly once, after the last query finishes. NULL is a no-op. */
void aime_typo_free(void *handle);

/* Probe one 4..21-letter lowercase ASCII segment. valid (0 or 1) describes
 * the complete spelling. Keep handle and input alive for the entire call.
 * out must have room for capacity records and must not alias other inputs.
 * It can be NULL for zero capacity. Hits retain enumeration order and duplicates.
 * Returns a count, -1 for invalid arguments, -2 for insufficient capacity,
 * or -3 for an internal failure. On error, out is unchanged. */
int32_t aime_typo_probe(const void *handle, const uint8_t *input, size_t len,
                        uint8_t valid, AimeTypoHit *out, size_t capacity);

/* Copy a read-only snapshot of concatenated nonempty UTF-8 codes. Offsets
 * start at zero, increase strictly, and end at len. For the empty index pass
 * {0} and len=0 (bytes may be NULL). At most INT32_MAX codes. NULL on error. */
void *aime_personal_create(const uint8_t *bytes, size_t len,
                           const uint32_t *offsets, size_t offsets_len);

/* Release exactly once, after all concurrent lookups finish. NULL is a no-op. */
void aime_personal_free(void *handle);

/* Nonempty UTF-8 query. IDs are zero-based input ordinals.
 * mode 0: exact. mode 1: codes starting with the query, including exact,
 * in ascending code order. mode 2: strict prefixes of the query of at least
 * four bytes, longest first. Ties always use ascending ID, without dedup.
 * Returns the total number of matches. If it exceeds capacity, out remains
 * unchanged. Invalid arguments return -1 and internal failure returns -3.
 * Supply capacity writable IDs disjoint from inputs, or NULL for capacity 0. */
int32_t aime_personal_lookup(const void *handle, const uint8_t *code, size_t len,
                            uint8_t mode, uint32_t *out, size_t capacity);

/* Match names in 3..192 lowercase ASCII keys, digits and apostrophes.
 * Each nullable dictionary is an aime_personal_create snapshot of names.
 * Results have exclusive byte ends and IDs in the originating snapshot.
 * In digit mode, input ends in a digit. Return 1 to compose that key or 0
 * for ordinary selection, without touching out. Handles stay live and
 * output storage is disjoint. Errors: -1 invalid, -2 capacity, -3 internal. */
typedef struct {
    uint8_t start, end, domain;
    uint32_t id;
} AimeLatinHit;
int32_t aime_latin_matches(const void *syllables, const void *personal,
                          const void *domains, const uint8_t *input, size_t len,
                          uint8_t digit, AimeLatinHit *out, size_t capacity);

/* Copy an immutable abbreviation snapshot. offsets contains n+1 nondecreasing
 * offsets from 0 to len, counts has n bytes (2..12 units, 0 skips the row).
 * Invalid readings are skipped without renumbering IDs. The syllables and
 * keys arrays are parallel, each code packed most-significant letter first
 * in 5-bit digits a=1..z=26, ';'=27. A zero key marks an unsupported syllable.
 * Arrays of zero elements may be NULL. Returns NULL on malformed tables. */
void *aime_abbr_create(const uint8_t *bytes, size_t len,
                       const uint32_t *offsets, size_t offsets_len, const uint8_t *counts,
                       const uint32_t *syllables, const uint32_t *keys, size_t syllable_count);

/* Release exactly once after the last concurrent lookup. NULL is a no-op. */
void aime_abbr_free(void *handle);

/* input contains lowercase ASCII letters or semicolons. starts contains
 * strictly increasing byte offsets below len; the caller controls eligible
 * boundaries. Only the first matching start is reported, in original ID order.
 * all=0 returns up to capacity IDs. all=1 returns the total and leaves out
 * untouched when too small. A positive return sets matched_start, even when
 * sizing the output. Zero means no IDs returned; errors are -1 or -3.
 * The two writable outputs must not overlap one another or the inputs. */
int32_t aime_abbr_lookup(const void *handle, const uint8_t *input, size_t len,
                         const uint32_t *starts, size_t starts_len, uint32_t *matched_start,
                         uint32_t *out, size_t capacity, uint8_t all);

/* Create a separate fuzzy snapshot from a live raw index, retaining the
 * original IDs. mask is 1..2047. NULL on error. Free with aime_personal_free. */
void *aime_personal_derive(const void *handle, uint32_t mask);

/* One full-pinyin string plus eligible suffix offsets. Pass NULL and 0 for
 * every offset leaving at least three keys. Shuangpin supplies strictly
 * increasing decoded syllable offsets starting at zero. complete is 0 or 1.
 * fuzzy is NULL or derived from raw. Hits are ordered by start ordinal, then
 * group (0 raw exact, 1 fuzzy exact, 2+ completion code in traversal order),
 * then original ID. missing counts characters after the matched spelling.
 * Start at first=0, then pass next until zero. Each page stops at a whole
 * suffix boundary. On success (0), use scratch[0..count] when rows is NULL.
 * Larger results transfer ownership of rows to the caller; release those
 * pages exactly once with aime_personal_tail_free. Outputs are disjoint from
 * all inputs and from each other. No output on a negative status. */
typedef struct AimePersonalTail {
    uint32_t start, id, group, missing;
} AimePersonalTail;
typedef struct AimePersonalPage {
    AimePersonalTail *rows;
    uint32_t count, next;
} AimePersonalPage;
int32_t aime_personal_tail_page(const void *raw, const void *fuzzy,
                               const uint8_t *input, size_t len, const uint32_t *starts,
                               size_t starts_len, uint8_t complete, size_t first, AimePersonalTail *scratch,
                               size_t capacity, AimePersonalPage *out);
void aime_personal_tail_free(AimePersonalPage *page);

/* One exclusive filter per Rime iterator. Seed with previously displayed UTF-8
 * words (cumulative byte ends). No buffers are retained. Release once. */
void *aime_rows_create(const uint8_t *bytes, size_t len, const size_t *ends,
                       size_t words, size_t batch);
void aime_rows_free(void *filter);
/* rows points to count CRime AIRimeRow records (size_t offset, length,
 * intptr_t suffix_length, int index). Return up to limit zero-based positions
 * in encounter order, excluding canonical duplicates across calls. Invalid
 * UTF-8 is repaired as in Swift String(decoding:as:). Output must be disjoint
 * and writable for limit entries. Discard the filter on negative status. */
int32_t aime_rows_select(void *filter, const uint8_t *bytes, size_t len,
                         const void *rows, size_t count, uint32_t *out, size_t limit);

/* Flat UTF-8 rows: base (imported_prefix protects imports and leading full matches), explicit
 * imports, mixed phrases, domain terms, then one raw spelling. The source
 * boundaries are exclusive row offsets. flags: 1 imported English present,
 * 2 row immediately after the prefix covers input, 4 original maximum was zero.
 * ends[count] stores cumulative byte lengths. Returns zero-based source
 * indices in menu order and the longest non-raw row in grapheme clusters.
 * Disjoint outputs stay untouched on error (-1 invalid, -2 short, -3 panic). */
typedef struct AimeMenuLayout {
    size_t imported_prefix, base_end, explicit_end, mixed_end;
    uint32_t flags;
} AimeMenuLayout;
int32_t aime_menu_merge(const uint8_t *bytes, size_t len, const uint32_t *ends,
                        size_t count, AimeMenuLayout layout, size_t limit,
                        uint32_t *out, size_t capacity, size_t *max_length);

/* Rows: base, extras, one raw spelling. Mode 0 inserts date/time first,
 * 1 after the first row. Mode 2 inserts emoji after their owners; provide
 * count-base-1 sorted owner indices and a synchronous coverage callback.
 * No pointers are retained. The callback returns 1 for a complete row.
 * Output entries are source indices. A negative entry ~i retains base row
 * i's action and label with the raw spelling as display text. Errors as above. */
typedef uint8_t (*AimeMenuCoverage)(void *context, size_t index);
int32_t aime_menu_expand(const uint8_t *bytes, size_t len, const uint32_t *ends,
                         size_t count, size_t base, size_t limit, uint32_t mode,
                         const uint32_t *owners, AimeMenuCoverage coverage, void *context,
                         int32_t *out, size_t capacity);

#ifdef __cplusplus
}
#endif

#endif
