#include "rime_api.h"
#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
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
