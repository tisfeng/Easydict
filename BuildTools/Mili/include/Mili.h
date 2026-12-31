#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct EDModel EDModel;
typedef struct EDReading EDReading;

// All calls are serialized by the Swift actor. Each create has one matching destroy.
EDModel *ed_model_create(const char *directory);
void ed_model_destroy(EDModel *model);
EDReading *ed_read(EDModel *model, const char *text);
void ed_reading_destroy(EDReading *reading);
// Positive sample count, zero for end, negative for failure.
// The 24 kHz mono buffer is valid until the next call or reading destruction.
intptr_t ed_next_at_rate(EDModel *model, EDReading *reading, const char *voice, float rate, const float **samples);
