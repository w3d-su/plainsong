#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Copy the leading ASCII units; both buffers span count elements. */
size_t plainsong_copy_ascii(const uint16_t *source, uint8_t *destination, size_t count);
bool plainsong_is_ascii(const uint8_t *source, size_t count);
/* starts has room for count entries. offset + count fits in intptr_t. */
size_t plainsong_line_starts(const uint16_t *source, size_t count, intptr_t offset, intptr_t *starts);
/* pattern is ASCII and already case-folded when insensitive. prefix is its KMP
   prefix table. Both arrays span pattern_length elements. */
intptr_t plainsong_next_ascii_match(const uint8_t *source, intptr_t length, const uint16_t *pattern,
                                    intptr_t pattern_length, const intptr_t *prefix, bool case_sensitive,
                                    intptr_t *position, intptr_t *matched);
