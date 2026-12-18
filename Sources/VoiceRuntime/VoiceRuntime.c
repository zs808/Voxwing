// Minimal adapter for the pinned sherpa-onnx 2.0.4 speaker embedding C ABI.
// Keep the optional native runtime out of the bridge and the Swift package tests.
#include "VoiceRuntime.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

typedef struct { const char *model; int32_t threads, debug; const char *provider; } Config;
struct VWExtractor {
    const void *model;
    void (*destroy)(const void *);
    const void *(*stream)(const void *);
    void (*accept)(const void *, int32_t, const float *, int32_t);
    void (*finish)(const void *);
    int32_t (*ready)(const void *, const void *);
    const float *(*embedding)(const void *, const void *);
    void (*release)(const float *);
    void (*end)(const void *);
};

void vw_close(VWExtractor *e) {
    if (!e) return;
    if (e->model) e->destroy(e->model);
    free(e);
}

VWExtractor *vw_open(const char *path) {
    VWExtractor *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    // Resolve static symbols in the signed app. SwiftPM links its tests into a
    // separate XCTest bundle, so debug builds look in the calling image instead.
#ifdef DEBUG
    void *image = RTLD_SELF;
#else
    void *image = RTLD_MAIN_ONLY;
#endif
    const void *(*create)(const Config *);
    int32_t (*dim)(const void *);
#define RESOLVE(slot, name) if (!(slot = dlsym(image, "SherpaOnnx" #name))) goto error
    RESOLVE(create, CreateSpeakerEmbeddingExtractor);
    RESOLVE(dim, SpeakerEmbeddingExtractorDim);
    RESOLVE(e->destroy, DestroySpeakerEmbeddingExtractor);
    RESOLVE(e->stream, SpeakerEmbeddingExtractorCreateStream);
    RESOLVE(e->accept, OnlineStreamAcceptWaveform);
    RESOLVE(e->finish, OnlineStreamInputFinished);
    RESOLVE(e->ready, SpeakerEmbeddingExtractorIsReady);
    RESOLVE(e->embedding, SpeakerEmbeddingExtractorComputeEmbedding);
    RESOLVE(e->release, SpeakerEmbeddingExtractorDestroyEmbedding);
    RESOLVE(e->end, DestroyOnlineStream);
#undef RESOLVE
    Config params = {path, 4, 0, "cpu"};
    e->model = create(&params);
    if (e->model && dim(e->model) == 192) return e;
error:
    vw_close(e);
    return NULL;
}

int vw_extract(VWExtractor *e, const float *pcm, int32_t count, float *out192) {
    if (!e || !pcm || count < 6400 || !out192) return 0;
    const void *s = e->stream(e->model);
    if (!s) return 0;
    e->accept(s, 16000, pcm, count);
    e->finish(s);
    const float *v = e->ready(e->model, s) ? e->embedding(e->model, s) : NULL;
    int ok = v != NULL;
    if (v) {
        memcpy(out192, v, 192 * sizeof(float));
        e->release(v);
    }
    e->end(s);
    return ok;
}
