#include "SourceTextBuffers.h"
#include <string.h>

#ifndef __has_builtin
#define __has_builtin(name) 0
#endif

size_t plainsong_copy_ascii(const uint16_t *source, uint8_t *destination, size_t count) {
    size_t index = 0;
#if defined(__clang__) && __has_builtin(__builtin_reduce_max) && __has_builtin(__builtin_convertvector)
    typedef uint16_t Words __attribute__((ext_vector_type(8)));
    typedef uint8_t Bytes __attribute__((ext_vector_type(8)));
    for (; count - index >= 8; index += 8) {
        Words words;
        memcpy(&words, source + index, sizeof(words));
        if (__builtin_reduce_max(words) > 127) break;
        Bytes bytes = __builtin_convertvector(words, Bytes);
        memcpy(destination + index, &bytes, sizeof(bytes));
    }
#endif
    for (; index < count; ++index) {
        if (source[index] > 127) break;
        destination[index] = (uint8_t)source[index];
    }
    return index;
}

bool plainsong_is_ascii(const uint8_t *source, size_t count) {
    size_t index = 0;
    for (; count - index >= sizeof(uint64_t); index += sizeof(uint64_t)) {
        uint64_t word;
        memcpy(&word, source + index, sizeof(word));
        if (word & UINT64_C(0x8080808080808080)) return false;
    }
    for (; index < count; ++index) {
        if (source[index] > 127) return false;
    }
    return true;
}

size_t plainsong_line_starts(const uint16_t *source, size_t count, intptr_t offset, intptr_t *starts) {
    size_t found = 0;
    for (size_t index = 0; index < count; ++index) {
        if (source[index] == 10) starts[found++] = offset + (intptr_t)index + 1;
    }
    return found;
}

intptr_t plainsong_next_ascii_match(const uint8_t *source, intptr_t length, const uint16_t *pattern,
                                    intptr_t pattern_length, const intptr_t *prefix, bool case_sensitive,
                                    intptr_t *position, intptr_t *matched) {
    if (!source || !pattern || !prefix || !position || !matched || pattern_length <= 0 ||
        *position < 0 || *position > length || *matched < 0 || *matched >= pattern_length ||
        *matched > *position) return -1;
    intptr_t prefix_length = *matched;
    for (intptr_t index = *position; index < length; ++index) {
        uint8_t byte = source[index];
        if (!case_sensitive && byte >= 'A' && byte <= 'Z') byte += 'a' - 'A';
        while (prefix_length && byte != pattern[prefix_length]) prefix_length = prefix[prefix_length - 1];
        if (byte == pattern[prefix_length]) ++prefix_length;
        if (prefix_length == pattern_length) {
            *position = index + 1;
            *matched = prefix[prefix_length - 1];
            return *position - pattern_length;
        }
    }
    *position = length;
    *matched = prefix_length;
    return -1;
}
