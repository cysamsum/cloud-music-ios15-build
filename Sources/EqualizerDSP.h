#ifndef CLOUD_MUSIC_EQUALIZER_DSP_H
#define CLOUD_MUSIC_EQUALIZER_DSP_H
#include <stddef.h>
#include <stdbool.h>
typedef struct CMEQState CMEQState;
CMEQState *CMEQCreate(double rate, unsigned channels);
void CMEQDestroy(CMEQState *state);
void CMEQConfigure(CMEQState *state, bool enabled, const float bands[10], float gainDB);
float CMEQSample(CMEQState *state, unsigned channel, float sample);
bool CMEQIsBypassed(const CMEQState *state);
// Also used by native regression tests; the same sample path is used by the live tap.
void CMEQProcessInterleaved(CMEQState *state, float *samples, size_t frames, unsigned channels);
#endif
