#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Initialize once per process, before starting any recordings.
bool dictation_load(const char * _Nonnull model_directory);

// WAV and PCM data are borrowed for this call only. Free every non-null result.
char * _Nullable dictation_transcribe(const uint8_t * _Nonnull wav, size_t size,
                                     const char * _Nonnull language);
void dictation_free_text(char * _Nonnull text);

// One owner per stream. Serialize calls and release after the last operation.
typedef struct DictationPreview DictationPreview;
DictationPreview * _Nullable dictation_preview_new(const char * _Nonnull language);
char * _Nullable dictation_preview_push(DictationPreview * _Nonnull stream,
                                        const uint8_t * _Nonnull pcm, size_t size);
char * _Nullable dictation_preview_finish(DictationPreview * _Nonnull stream, size_t bytes);
void dictation_preview_free(DictationPreview * _Nonnull stream);
