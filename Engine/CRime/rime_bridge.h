#include "rime_api.h"
#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static inline void ai_rime_initialize(const char *resources, const char *user_data, const char *built, const char *staging) {
    static const char *modules_with_octagram[] = { "default", "deployer", "octagram", NULL };
    int loaded_octagram = 0;
    Dl_info info;
    if (dladdr((const void *)rime_get_api, &info) && info.dli_fname) {
        const char *slash = strrchr(info.dli_fname, '/');
        if (slash) {
            char path[PATH_MAX];
            size_t dir_len = (size_t)(slash - info.dli_fname);
            if (dir_len + 40 < sizeof(path)) {
                snprintf(path, sizeof(path), "%.*s/rime-plugins/librime-octagram.dylib", (int)dir_len, info.dli_fname);
                if (dlopen(path, RTLD_NOW | RTLD_GLOBAL) != NULL) {
                    loaded_octagram = 1;
                }
            }
        }
    }
    RIME_STRUCT(RimeTraits, traits);
    traits.shared_data_dir = resources;
    traits.user_data_dir = user_data;
    traits.prebuilt_data_dir = built;
    traits.staging_dir = staging;
    traits.app_name = "rime.ai-ime";
    traits.min_log_level = 2;
    traits.log_dir = "";
    if (loaded_octagram) {
        traits.modules = modules_with_octagram;
    }
    rime_get_api()->setup(&traits);
    rime_get_api()->initialize(&traits);
    rime_get_api()->deployer_initialize(&traits);
}

static inline RimeCandidatePreview ai_rime_preview(void) {
    RIME_STRUCT(RimeCandidatePreview, preview);
    return preview;
}

static inline RimeCommit ai_rime_commit(void) {
    RIME_STRUCT(RimeCommit, commit);
    return commit;
}

// Iterator strings expire on the next step, and previews belong to librime.
// Copy both into one caller-owned, reusable buffer. Offsets survive growth.
// A negative suffix length means "not inspected" or an unavailable preview.
typedef struct {
    size_t offset;
    size_t length;
    intptr_t suffix_length;
    int index;
} AIRimeRow;

typedef struct {
    uint8_t *bytes;
    size_t capacity;
} AIRimeBuffer;

static inline int ai_rime_append(AIRimeBuffer *storage, size_t start, const char *src, size_t n) {
    if (n > INTPTR_MAX - start) return 0;
    if (start + n > storage->capacity) {
        size_t capacity = storage->capacity ? storage->capacity : 1024;
        while (capacity < start + n) capacity *= 2;
        void *next = realloc(storage->bytes, capacity);
        if (!next) return 0;
        storage->bytes = (uint8_t *)next;
        storage->capacity = capacity;
    }
    if (n) memcpy(storage->bytes + start, src, n);
    return 1;
}

static inline intptr_t ai_rime_suffix(RimeApi *api, RimeSessionId session, int index,
                                      AIRimeBuffer *storage, size_t offset) {
    // Highlight also returns false when this is already the current row.
    api->highlight_candidate(session, (size_t)index);
    RIME_STRUCT(RimeCandidatePreview, preview);
    if (!api->get_candidate_preview(session, &preview)) return -1;
    intptr_t length = -1;
    if (preview.selected_text) {
        const char *rest = preview.text_after_selection ? preview.text_after_selection : "";
        while (*rest == '\'') ++rest;
        size_t n = strlen(rest);
        if (ai_rime_append(storage, offset, rest, n)) length = (intptr_t)n;
    }
    api->free_candidate_preview(&preview);
    return length;
}

// Display order can mix exact and fuzzy sessions and need not match Rime
// ordinals. Keep the original pair even when the caller asks for a later page.
typedef struct {
    RimeSessionId session;
    int index;
    size_t slot;
    size_t offset;
    intptr_t length;
} AIRimePreviewRow;

// Stop as soon as the reranker has enough whole-input matches. Long
// sentences may have many partial candidates between two such matches.
static inline size_t ai_rime_preview_rows(AIRimePreviewRow *rows, size_t count,
                                          size_t complete_limit, AIRimeBuffer *storage) {
    RimeApi *api = rime_get_api();
    size_t used = 0, inspected = 0;
    while (inspected < count && complete_limit > 0) {
        AIRimePreviewRow *row = &rows[inspected++];
        row->offset = used;
        row->length = ai_rime_suffix(api, row->session, row->index, storage, used);
        if (row->length > 0) used += (size_t)row->length;
        if (row->length == 0) --complete_limit;
    }
    return inspected;
}

static inline size_t ai_rime_next_rows(RimeSessionId session, RimeCandidateListIterator *it,
                                       Bool english, AIRimeRow *rows, size_t limit,
                                       AIRimeBuffer *storage) {
    RimeApi *api = rime_get_api();
    size_t used = 0, count = 0;
    while (count < limit && api->candidate_list_next(it)) {
        const char *text = it->candidate.text;
        if (english && !text) continue;
        if (!text || it->index < 0) break;
        size_t n = strlen(text);
        if (!ai_rime_append(storage, used, text, n)) break;
        AIRimeRow *row = &rows[count++];
        row->index = it->index;
        row->offset = used;
        row->length = n;
        row->suffix_length = -1;
        used += n;
        // English completions must cover the input to enter the menu.
        // All other sessions defer coverage checks until after filtering.
        if (english) {
            row->suffix_length = ai_rime_suffix(api, session, row->index, storage, used);
            if (row->suffix_length > 0) used += (size_t)row->suffix_length;
        }
    }
    return count;
}
