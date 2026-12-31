#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VimeModel VimeModel;
typedef struct VimeState VimeState;
VimeModel *vime_load(const char *path);
void vime_close(VimeModel *model);
VimeState *vime_state_create(void);
void vime_state_free(VimeState *state);
void vime_clear_cache(void);

// Each token's parent is an earlier node in this request, or -1 for the root.
// A null state scores a complete tree without retaining its attention cache.
// Writes the last rows * 12288 log probabilities on success. Discard state on failure.
bool vime_forward(const VimeModel *model, VimeState *state, const int32_t *tokens,
                  const int32_t *parents, int count, int rows, float *output, size_t capacity);

#ifdef __cplusplus
}
#endif
