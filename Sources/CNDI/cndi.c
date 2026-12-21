#include "cndi.h"
#include <dlfcn.h>
#include <string.h>
#include <stddef.h>

typedef bool (*fn_initialize)(void);
typedef const char* (*fn_version)(void);
typedef void* (*fn_find_create)(const NDIlib_find_create_t*);
typedef bool (*fn_find_wait)(void*, uint32_t);
typedef const NDIlib_source_t* (*fn_find_sources)(void*, uint32_t*);
typedef void (*fn_find_destroy)(void*);
typedef void* (*fn_recv_create)(const NDIlib_recv_create_v3_t*);
typedef void (*fn_recv_destroy)(void*);
typedef int (*fn_recv_capture)(void*, NDIlib_video_frame_v2_t*, NDIlib_audio_frame_v3_t*, NDIlib_metadata_frame_t*, uint32_t);
typedef void (*fn_free_video)(void*, const NDIlib_video_frame_v2_t*);
typedef void (*fn_free_audio)(void*, const NDIlib_audio_frame_v3_t*);
typedef void (*fn_free_meta)(void*, const NDIlib_metadata_frame_t*);
typedef int (*fn_connections)(void*);
typedef void (*fn_performance)(void*, NDIlib_recv_performance_t*, NDIlib_recv_performance_t*);

static void* g_lib = NULL;
static char g_err[512] = {0};

static fn_initialize p_initialize;
static fn_version p_version;
static fn_find_create p_find_create;
static fn_find_wait p_find_wait;
static fn_find_sources p_find_sources;
static fn_find_destroy p_find_destroy;
static fn_recv_create p_recv_create;
static fn_recv_destroy p_recv_destroy;
static fn_recv_capture p_recv_capture;
static fn_free_video p_free_video;
static fn_free_audio p_free_audio;
static fn_free_meta p_free_meta;
static fn_connections p_connections;
static fn_performance p_performance;

#define REQUIRE(var, name) do { var = (__typeof__(var))dlsym(h, name); if (!var) { strncpy(g_err, "símbolo ausente: " name, sizeof(g_err) - 1); ok = false; } } while (0)
#define OPTIONAL(var, name) do { var = (__typeof__(var))dlsym(h, name); } while (0)

bool cndi_load(const char* path) {
    if (g_lib) return true;
    void* h = dlopen(path, RTLD_LOCAL | RTLD_NOW);
    if (!h) {
        const char* e = dlerror();
        strncpy(g_err, e ? e : "dlopen falhou", sizeof(g_err) - 1);
        return false;
    }
    bool ok = true;
    REQUIRE(p_initialize, "NDIlib_initialize");
    REQUIRE(p_find_create, "NDIlib_find_create_v2");
    REQUIRE(p_find_wait, "NDIlib_find_wait_for_sources");
    REQUIRE(p_find_sources, "NDIlib_find_get_current_sources");
    REQUIRE(p_find_destroy, "NDIlib_find_destroy");
    REQUIRE(p_recv_create, "NDIlib_recv_create_v3");
    REQUIRE(p_recv_destroy, "NDIlib_recv_destroy");
    REQUIRE(p_recv_capture, "NDIlib_recv_capture_v3");
    REQUIRE(p_free_video, "NDIlib_recv_free_video_v2");
    REQUIRE(p_free_audio, "NDIlib_recv_free_audio_v3");
    REQUIRE(p_free_meta, "NDIlib_recv_free_metadata");
    OPTIONAL(p_version, "NDIlib_version");
    OPTIONAL(p_connections, "NDIlib_recv_get_no_connections");
    OPTIONAL(p_performance, "NDIlib_recv_get_performance");
    if (!ok) {
        dlclose(h);
        return false;
    }
    g_lib = h;
    return true;
}

const char* cndi_load_error(void) { return g_err; }

bool cndi_initialize(void) { return p_initialize ? p_initialize() : false; }

const char* cndi_version(void) {
    if (!p_version) return "";
    const char* v = p_version();
    return v ? v : "";
}

void* cndi_find_create(const NDIlib_find_create_t* s) { return p_find_create ? p_find_create(s) : NULL; }
bool cndi_find_wait(void* f, uint32_t t) { return (p_find_wait && f) ? p_find_wait(f, t) : false; }
const NDIlib_source_t* cndi_find_sources(void* f, uint32_t* c) {
    if (!p_find_sources || !f) { if (c) *c = 0; return NULL; }
    return p_find_sources(f, c);
}
void cndi_find_destroy(void* f) { if (p_find_destroy && f) p_find_destroy(f); }

void* cndi_recv_create(const NDIlib_recv_create_v3_t* s) { return p_recv_create ? p_recv_create(s) : NULL; }
void cndi_recv_destroy(void* r) { if (p_recv_destroy && r) p_recv_destroy(r); }
int cndi_recv_capture(void* r, NDIlib_video_frame_v2_t* v, NDIlib_audio_frame_v3_t* a, NDIlib_metadata_frame_t* m, uint32_t t) {
    if (!p_recv_capture || !r) return CNDI_FRAME_ERROR;
    return p_recv_capture(r, v, a, m, t);
}
void cndi_recv_free_video(void* r, NDIlib_video_frame_v2_t* v) { if (p_free_video && r) p_free_video(r, v); }
void cndi_recv_free_audio(void* r, NDIlib_audio_frame_v3_t* a) { if (p_free_audio && r) p_free_audio(r, a); }
void cndi_recv_free_metadata(void* r, NDIlib_metadata_frame_t* m) { if (p_free_meta && r) p_free_meta(r, m); }
int cndi_recv_connections(void* r) { return (p_connections && r) ? p_connections(r) : -1; }
void cndi_recv_performance(void* r, NDIlib_recv_performance_t* t, NDIlib_recv_performance_t* d) {
    if (p_performance && r) { p_performance(r, t, d); return; }
    if (t) memset(t, 0, sizeof(*t));
    if (d) memset(d, 0, sizeof(*d));
}
