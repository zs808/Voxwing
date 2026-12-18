#pragma once
#include <stdint.h>

typedef struct VWExtractor VWExtractor;
VWExtractor *vw_open(const char *model);
int vw_extract(VWExtractor *engine, const float *pcm, int32_t count, float *out192);
void vw_close(VWExtractor *engine);
