#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

// One owner per replica. Serialize all access and do not reenter from callbacks.
// Input buffers are borrowed for the call. A null result indicates failure.
// Release each non-null LDBytes result exactly once with ld_free.
typedef struct LDReplica LDReplica;
typedef struct { const uint8_t *ptr; size_t len; } LDBytes;
void ld_free(LDBytes bytes);
LDReplica *ld_new(void);
void ld_drop(LDReplica *);
uint64_t ld_client(const LDReplica *);
LDBytes ld_text(const LDReplica *);
LDBytes ld_vector(const LDReplica *);
LDBytes ld_snapshot(const LDReplica *);
LDBytes ld_diff(const LDReplica *, const uint8_t *, size_t);
LDBytes ld_edit(LDReplica *, uint32_t start, uint32_t length, const uint8_t *, size_t);
// JSON [start, length, text] triples in sequential coordinates. One update.
LDBytes ld_edit_many(LDReplica *, const uint8_t *, size_t);
// UTF-16 ranges apply in order. Callback bytes are borrowed until return.
typedef void (*LDEmit)(void *, uint32_t, uint32_t, const uint8_t *, size_t);
bool ld_can_navigate(const LDReplica *, bool redo);
void ld_stop_capture(LDReplica *);
// After a failed edit or navigation: 0 generic, 1 size, 2 history size, 3 conversation.
uint8_t ld_refusal(const LDReplica *);
// Empty bytes mean a peer already removed the captured edit.
LDBytes ld_navigate(LDReplica *, bool redo, bool plain, bool both, void *context, LDEmit emit);
bool ld_apply(LDReplica *, const uint8_t *, size_t, void *context, LDEmit emit);
LDBytes ld_position(const LDReplica *, uint32_t offset, bool before);
int64_t ld_resolve(const LDReplica *, const uint8_t *, size_t);
// JSON hidden and records arrays of UTF-16 [start, end] pairs and a simple-prose flag.
LDBytes ld_records(const uint8_t *, size_t, bool plain);
// JSON array of [start, end, kind, value] in displayed Markdown.
LDBytes ld_preview(const uint8_t *, size_t);
// Markdown headings in displayed text, with UTF-16 line offsets.
LDBytes ld_headings(const uint8_t *, size_t);
// UTF-8 reading text, with document markup and comments removed before segmentation.
LDBytes ld_reading(const uint8_t *, size_t, const char *extension);
