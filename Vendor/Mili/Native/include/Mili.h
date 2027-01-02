#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct EDModel EDModel;
typedef struct EDReading EDReading;

// Serialize all calls. Strings must be NUL-terminated UTF-8. Creation and read
// return NULL on failure (including NULL inputs). Destroy each owned handle
// exactly once, readings before their model. Both destroy functions accept NULL.
EDModel *ed_model_create(const char *directory);
void ed_model_destroy(EDModel *model);
EDReading *ed_read(EDModel *model, const char *text);
void ed_reading_destroy(EDReading *reading);
// Use the original model and a writable output pointer. Positive sample count,
// zero for end, negative for failure (including any NULL argument).
// On end or failure, *samples is cleared if supplied.
// The 24 kHz mono buffer is valid until the next call or reading destruction.
intptr_t ed_next_at_rate(const EDModel *model, EDReading *reading, const char *voice, float rate, const float **samples);
