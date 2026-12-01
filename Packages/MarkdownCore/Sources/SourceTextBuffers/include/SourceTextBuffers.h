#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool plainsong_copy_ascii(const uint16_t *source, uint8_t *destination, size_t count);
size_t plainsong_line_starts(const uint16_t *source, size_t count, intptr_t offset, intptr_t *starts);
intptr_t plainsong_next_ascii_match(const uint8_t *source, intptr_t length, const uint16_t *pattern,
                                    intptr_t pattern_length, const intptr_t *prefix, bool case_sensitive,
                                    intptr_t *position, intptr_t *matched);
