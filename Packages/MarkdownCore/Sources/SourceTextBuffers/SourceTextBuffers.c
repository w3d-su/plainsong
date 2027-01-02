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

intptr_t plainsong_utf16_to_utf8(const uint16_t *source, size_t count, uint8_t *destination) {
    size_t src = 0;
    size_t dst = 0;
    while (src < count) {
        size_t ascii = plainsong_copy_ascii(source + src, destination + dst, count - src);
        src += ascii;
        dst += ascii;
        if (src >= count) break;

        uint16_t unit = source[src++];
        if (unit < 0x800) {
            destination[dst++] = (uint8_t)(0xC0 | (unit >> 6));
            destination[dst++] = (uint8_t)(0x80 | (unit & 0x3F));
        } else if (unit >= 0xD800 && unit <= 0xDBFF) {
            if (src >= count) return -1;
            uint16_t trail = source[src++];
            if (trail < 0xDC00 || trail > 0xDFFF) return -1;
            uint32_t scalar = 0x10000u + (((uint32_t)(unit - 0xD800u)) << 10) + (uint32_t)(trail - 0xDC00u);
            destination[dst++] = (uint8_t)(0xF0 | (scalar >> 18));
            destination[dst++] = (uint8_t)(0x80 | ((scalar >> 12) & 0x3F));
            destination[dst++] = (uint8_t)(0x80 | ((scalar >> 6) & 0x3F));
            destination[dst++] = (uint8_t)(0x80 | (scalar & 0x3F));
        } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
            return -1;
        } else {
            destination[dst++] = (uint8_t)(0xE0 | (unit >> 12));
            destination[dst++] = (uint8_t)(0x80 | ((unit >> 6) & 0x3F));
            destination[dst++] = (uint8_t)(0x80 | (unit & 0x3F));
        }
    }
    return (intptr_t)dst;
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

size_t plainsong_utf8_line_starts(const uint8_t *source, size_t count, intptr_t offset, intptr_t *starts) {
    size_t found = 0;
    const uint8_t *cursor = source;
    const uint8_t *end = source + count;
    while (cursor < end) {
        const uint8_t *nl = (const uint8_t *)memchr(cursor, '\n', (size_t)(end - cursor));
        if (!nl) break;
        starts[found++] = offset + (intptr_t)(nl - source) + 1;
        cursor = nl + 1;
    }
    return found;
}

static inline uint8_t ascii_word_class(uint8_t b) {
    if ((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z')) return 1; /* ALetter */
    if (b >= '0' && b <= '9') return 2;                              /* Numeric */
    if (b == '_') return 3;                                          /* ExtendNumLet */
    if (b == '\'' || b == '.') return 4;                             /* MidNumLetQ */
    if (b == ',' || b == ';') return 5;                              /* MidNum */
    return 0;
}

plainsong_ascii_stats_t plainsong_ascii_stats(const uint8_t *source, size_t count) {
    intptr_t chars = (intptr_t)count;
    intptr_t lines = 1;
    intptr_t words = 0;
    for (size_t i = 0; i < count; ++i) {
        uint8_t b = source[i];
        if (b == '\n' || b == '\v' || b == '\f') {
            ++lines;
        } else if (b == '\r') {
            ++lines;
            if (i + 1 < count && source[i + 1] == '\n') {
                --chars;
                ++i;
            }
        }
    }
    size_t i = 0;
    while (i < count) {
        uint8_t c = ascii_word_class(source[i]);
        if (c == 1 || c == 2 || c == 3) {
            size_t start = i;
            bool has_alnum = (c == 1 || c == 2);
            uint8_t prev = c;
            ++i;
            while (i < count) {
                uint8_t cur = ascii_word_class(source[i]);
                if (cur == 1 || cur == 2) {
                    has_alnum = true;
                    prev = cur;
                    ++i;
                } else if (cur == 3) {
                    prev = 3;
                    ++i;
                } else if (cur == 4 && i + 1 < count) {
                    uint8_t next = ascii_word_class(source[i + 1]);
                    if ((prev == 1 && next == 1) || (prev == 2 && next == 2)) {
                        has_alnum = true;
                        prev = next;
                        i += 2;
                        continue;
                    }
                    break;
                } else if (cur == 5 && prev == 2 && i + 1 < count && ascii_word_class(source[i + 1]) == 2) {
                    has_alnum = true;
                    prev = 2;
                    i += 2;
                    continue;
                } else {
                    break;
                }
            }
            if (has_alnum || (i - start) >= 2) ++words;
        } else {
            ++i;
        }
    }
    plainsong_ascii_stats_t result = {chars, words, lines};
    return result;
}

static inline bool ascii_slice_equals(const uint8_t *a, const uint16_t *b, intptr_t len, bool case_sensitive) {
    if (case_sensitive) {
        for (intptr_t i = 0; i < len; ++i) {
            if (a[i] != (uint8_t)b[i]) return false;
        }
    } else {
        for (intptr_t i = 0; i < len; ++i) {
            uint8_t ch = a[i];
            if (ch >= 'A' && ch <= 'Z') ch += 'a' - 'A';
            if (ch != (uint8_t)b[i]) return false;
        }
    }
    return true;
}

intptr_t plainsong_next_ascii_match(const uint8_t *source, intptr_t length, const uint16_t *pattern,
                                    intptr_t pattern_length, const intptr_t *prefix, bool case_sensitive,
                                    intptr_t *position, intptr_t *matched) {
    if (!source || !pattern || !prefix || !position || !matched || pattern_length <= 0 ||
        *position < 0 || *position > length || *matched < 0 || *matched >= pattern_length ||
        *matched > *position) return -1;

    /* Fast path: when starting fresh (*matched == 0) and pattern is non-periodic (first != last or len == 1),
       use memchr (case-sensitive) or SIMD 16-byte first+last probe before KMP. */
    uint8_t first = (uint8_t)pattern[0];
    uint8_t last = (uint8_t)pattern[pattern_length - 1];
    if (*matched == 0 && pattern_length == 1 && case_sensitive) {
        if (*position >= length) return -1;
        const uint8_t *hit = (const uint8_t *)memchr(source + *position, first, (size_t)(length - *position));
        if (!hit) {
            *position = length;
            return -1;
        }
        intptr_t idx = (intptr_t)(hit - source);
        *position = idx + 1;
        return idx;
    }
    if (*matched == 0 && pattern_length >= 2 && first != last) {
        intptr_t limit = length - pattern_length;
        intptr_t pos = *position;
        if (case_sensitive) {
            while (pos <= limit) {
                const uint8_t *hit = (const uint8_t *)memchr(source + pos, first, (size_t)(limit - pos + 1));
                if (!hit) {
                    *position = length;
                    return -1;
                }
                pos = (intptr_t)(hit - source);
                if (source[pos + pattern_length - 1] == last &&
                    ascii_slice_equals(source + pos + 1, pattern + 1, pattern_length - 2, true)) {
                    *position = pos + pattern_length;
                    *matched = prefix[pattern_length - 1];
                    return pos;
                }
                ++pos;
            }
            *position = length;
            return -1;
        }
#if defined(__clang__) && __has_builtin(__builtin_reduce_or)
        typedef uint8_t Vec16 __attribute__((ext_vector_type(16)));
        Vec16 vfirst = (Vec16)(first);
        Vec16 vlast = (Vec16)(last);
        Vec16 vmask_a = (Vec16)('A');
        Vec16 vmask_z = (Vec16)('Z');
        Vec16 vfold = (Vec16)(32);
        while (pos + 16 <= limit + 1) {
            Vec16 blk_f, blk_l;
            memcpy(&blk_f, source + pos, 16);
            memcpy(&blk_l, source + pos + pattern_length - 1, 16);
            Vec16 mask_f = __builtin_convertvector((blk_f >= vmask_a) & (blk_f <= vmask_z), Vec16);
            Vec16 mask_l = __builtin_convertvector((blk_l >= vmask_a) & (blk_l <= vmask_z), Vec16);
            Vec16 folded_f = blk_f + (mask_f & vfold);
            Vec16 folded_l = blk_l + (mask_l & vfold);
            __typeof__(folded_f == vfirst) eq = (folded_f == vfirst) & (folded_l == vlast);
            if (__builtin_reduce_or(eq) != 0) {
                for (int lane = 0; lane < 16; ++lane) {
                    if (eq[lane]) {
                        intptr_t cand = pos + lane;
                        if (ascii_slice_equals(source + cand + 1, pattern + 1, pattern_length - 2, false)) {
                            *position = cand + pattern_length;
                            *matched = prefix[pattern_length - 1];
                            return cand;
                        }
                    }
                }
            }
            pos += 16;
        }
#endif
        for (; pos <= limit; ++pos) {
            uint8_t f = source[pos];
            if (f >= 'A' && f <= 'Z') f += 32;
            if (f != first) continue;
            uint8_t l = source[pos + pattern_length - 1];
            if (l >= 'A' && l <= 'Z') l += 32;
            if (l != last) continue;
            if (ascii_slice_equals(source + pos + 1, pattern + 1, pattern_length - 2, false)) {
                *position = pos + pattern_length;
                *matched = prefix[pattern_length - 1];
                return pos;
            }
        }
        *position = length;
        return -1;
    }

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

intptr_t plainsong_next_utf16_kmp(const uint16_t *source, intptr_t length, const uint16_t *pattern,
                                  intptr_t pattern_length, const intptr_t *prefix, bool ascii_fold,
                                  bool reject_trailing_combining, intptr_t *position, intptr_t *matched) {
    if (!source || !pattern || !prefix || !position || !matched || pattern_length <= 0 ||
        *position < 0 || *position > length || *matched < 0 || *matched >= pattern_length ||
        *matched > *position) return -1;
    intptr_t prefix_length = *matched;
    for (intptr_t index = *position; index < length; ++index) {
        uint16_t unit = source[index];
        if (ascii_fold && unit >= 'A' && unit <= 'Z') unit += 'a' - 'A';
        while (prefix_length && unit != pattern[prefix_length]) prefix_length = prefix[prefix_length - 1];
        if (unit == pattern[prefix_length]) ++prefix_length;
        if (prefix_length == pattern_length) {
            intptr_t end = index + 1;
            intptr_t start = end - pattern_length;
            prefix_length = prefix[prefix_length - 1];
            if (reject_trailing_combining && end < length &&
                source[end] >= 0x0300 && source[end] <= 0x036F) {
                continue;
            }
            *position = end;
            *matched = prefix_length;
            return start;
        }
    }
    *position = length;
    *matched = prefix_length;
    return -1;
}

uint32_t plainsong_classify_utf16(const uint16_t *source, size_t count) {
    uint32_t flags = 0;
    bool prev_combining = false;
    for (size_t i = 0; i < count; ++i) {
        uint16_t u = source[i];
        if (u < 0x80) {
            prev_combining = false;
            continue;
        }
        flags |= PLAINSONG_UTF16_NON_ASCII;
        if (u >= 0x0300 && u <= 0x036F) {
            flags |= PLAINSONG_UTF16_COMBINING_0300 | PLAINSONG_UTF16_SAFE_NFC_SENSITIVE |
                     PLAINSONG_UTF16_SAFE_CJK_INSENSITIVE;
            if (prev_combining) flags |= PLAINSONG_UTF16_ADJACENT_COMBINING;
            /* Marks that equal other marks, and the invisible grapheme joiner. */
            if (u == 0x0340 || u == 0x0341 || u == 0x0343 || u == 0x0344 || u == 0x034F)
                flags |= PLAINSONG_UTF16_DECOMPOSABLE_OR_SPECIAL;
            prev_combining = true;
            continue;
        }
        prev_combining = false;
        /* Pure CJK Unified Ideographs + 、。 (zero case fold, zero decomposition, zero ignorable) */
        if ((u >= 0x4E00 && u <= 0x9FFF) || u == 0x3001 || u == 0x3002) {
            continue;
        }
        flags |= PLAINSONG_UTF16_SAFE_CJK_INSENSITIVE;
        /* Precomposed Latin/Greek/Cyrillic (safe for Form A NFC-only exact sensitive match if no combining marks) */
        bool safe_nfc_bmp =
            (u >= 0x00C0 && u <= 0x024F) || (u >= 0x0370 && u <= 0x04FF && u != 0x037E && u != 0x0387 && !(u >= 0x0483 && u <= 0x0489)) ||
            (u >= 0xAC00 && u <= 0xD7A3);
        flags |= PLAINSONG_UTF16_DECOMPOSABLE_OR_SPECIAL;
        if (!safe_nfc_bmp) {
            flags |= PLAINSONG_UTF16_SAFE_NFC_SENSITIVE;
        }
    }
    return flags;
}
