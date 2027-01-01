#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Copy the leading ASCII units; both buffers span count elements. */
size_t plainsong_copy_ascii(const uint16_t *source, uint8_t *destination, size_t count);

/* Encode UTF-16 units into UTF-8 using SIMD for ASCII runs and inline encoding
   for non-ASCII scalars. destination must have room for count * 3 bytes.
   Returns bytes written on success, or -1 if an unpaired surrogate occurs. */
intptr_t plainsong_utf16_to_utf8(const uint16_t *source, size_t count, uint8_t *destination);

bool plainsong_is_ascii(const uint8_t *source, size_t count);

/* starts has room for count entries. offset + count fits in intptr_t. */
size_t plainsong_line_starts(const uint16_t *source, size_t count, intptr_t offset, intptr_t *starts);

/* Scan contiguous ASCII UTF-8 bytes for '\n' using memchr. */
size_t plainsong_utf8_line_starts(const uint8_t *source, size_t count, intptr_t offset, intptr_t *starts);

typedef struct {
    intptr_t characters;
    intptr_t words;
    intptr_t lines;
} plainsong_ascii_stats_t;

/* Single-pass UAX #29 word, character (CRLF-aware), and newline counts on pure ASCII. */
plainsong_ascii_stats_t plainsong_ascii_stats(const uint8_t *source, size_t count);

/* pattern is ASCII and already case-folded when insensitive. prefix is its KMP
   prefix table. Both arrays span pattern_length elements. */
intptr_t plainsong_next_ascii_match(const uint8_t *source, intptr_t length, const uint16_t *pattern,
                                    intptr_t pattern_length, const intptr_t *prefix, bool case_sensitive,
                                    intptr_t *position, intptr_t *matched);

/* Linear-time KMP search over UTF-16 units with optional ASCII case-folding.
   If reject_trailing_combining is true, skips matches immediately followed by
   U+0300..U+036F. */
intptr_t plainsong_next_utf16_kmp(const uint16_t *source, intptr_t length, const uint16_t *pattern,
                                  intptr_t pattern_length, const intptr_t *prefix, bool ascii_fold,
                                  bool reject_trailing_combining, intptr_t *position, intptr_t *matched);

/* Bitmask returned by plainsong_classify_utf16 describing Unicode hazards in a UTF-16 buffer. */
enum {
    PLAINSONG_UTF16_NON_ASCII = 1 << 0,
    PLAINSONG_UTF16_COMBINING_0300 = 1 << 1,   /* U+0300..U+036F */
    PLAINSONG_UTF16_ADJACENT_COMBINING = 1 << 2,
    PLAINSONG_UTF16_DECOMPOSABLE_OR_SPECIAL = 1 << 3, /* precomposed / ignorable / surrogate / non-safe BMP */
    PLAINSONG_UTF16_SAFE_NFC_SENSITIVE = 1 << 4, /* bit set if NOT safe for Form A (NFC-only) */
    PLAINSONG_UTF16_SAFE_CJK_INSENSITIVE = 1 << 5 /* bit set if NOT safe for ASCII+CJK insensitive */
};

uint32_t plainsong_classify_utf16(const uint16_t *source, size_t count);
