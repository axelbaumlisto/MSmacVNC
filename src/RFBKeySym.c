#include "RFBKeySym.h"

#include <stddef.h>

uint16_t
macVNCUnicodeForRFBKeySym(uint32_t keySym)
{
    if ((keySym & 0xff000000U) == 0x01000000U) {
        uint32_t codePoint = keySym & 0x00ffffffU;
        return codePoint <= 0xffffU ? (uint16_t)codePoint : 0;
    }

    static const uint16_t lower[32] = {
        0x044e, 0x0430, 0x0431, 0x0446, 0x0434, 0x0435, 0x0444, 0x0433,
        0x0445, 0x0438, 0x0439, 0x043a, 0x043b, 0x043c, 0x043d, 0x043e,
        0x043f, 0x044f, 0x0440, 0x0441, 0x0442, 0x0443, 0x0436, 0x0432,
        0x044c, 0x044b, 0x0437, 0x0448, 0x044d, 0x0449, 0x0447, 0x044a
    };
    static const uint16_t upper[32] = {
        0x042e, 0x0410, 0x0411, 0x0426, 0x0414, 0x0415, 0x0424, 0x0413,
        0x0425, 0x0418, 0x0419, 0x041a, 0x041b, 0x041c, 0x041d, 0x041e,
        0x041f, 0x042f, 0x0420, 0x0421, 0x0422, 0x0423, 0x0416, 0x0412,
        0x042c, 0x042b, 0x0417, 0x0428, 0x042d, 0x0429, 0x0427, 0x042a
    };

    if (keySym == 0x06a3U) return 0x0451; /* ё */
    if (keySym == 0x06b3U) return 0x0401; /* Ё */
    if (keySym >= 0x06c0U && keySym <= 0x06dfU) return lower[keySym - 0x06c0U];
    if (keySym >= 0x06e0U && keySym <= 0x06ffU) return upper[keySym - 0x06e0U];
    return keySym <= 0xffffU ? (uint16_t)keySym : 0;
}

/*
 * The unshifted form of every key whose shifted form lives on the US upper
 * row. One table, index-aligned with the digits: the alternative is a switch
 * per symbol, and a second copy of the same pairing is exactly the kind of
 * duplication that drifts.
 *
 * Kept to the US layout on purpose. This is not "what does Shift+<char>
 * produce on the user's layout" - that question belongs to UCKeyTranslate and
 * to the maps built in MacVNCInput. It is only "did the client already apply
 * Shift for me, and if so which key did it press", which RFB keysyms answer
 * identically on every layout.
 */
static const struct {
    uint16_t shifted;
    uint16_t unshifted;
} kUSUpperRow[] = {
    {'!', '1'}, {'@', '2'}, {'#', '3'}, {'$', '4'}, {'%', '5'}, {'^', '6'},
    {'&', '7'}, {'*', '8'}, {'(', '9'}, {')', '0'}, {'_', '-'}, {'+', '='},
    {'{', '['}, {'}', ']'}, {'|', '\\'}, {':', ';'}, {'"', '\''}, {'<', ','},
    {'>', '.'}, {'?', '/'}, {'~', '`'},
};

#define MACVNC_US_UPPER_ROW_COUNT \
    (sizeof(kUSUpperRow) / sizeof(kUSUpperRow[0]))

static bool
isLatinUpper(uint16_t c)
{
    return c >= 'A' && c <= 'Z';
}

static bool
isLatinLower(uint16_t c)
{
    return c >= 'a' && c <= 'z';
}

/*
 * Cyrillic uppercase, spelled as ranges rather than as a lookup: Ѐ..ӿ is one
 * contiguous block in Unicode, and the layouts this project cares about keep
 * the case pairing intact across it (the legacy X11 keysyms the mobile clients
 * send are already mapped by macVNCUnicodeForRFBKeySym above).
 */
static bool
isCyrillicUpper(uint16_t c)
{
    return (c >= 0x0410U && c <= 0x042fU)  /* А-Я */
        || (c >= 0x0400U && c <= 0x040fU)  /* Ѐ-Џ */
        || c == 0x0401U                    /* Ё */
        || (c >= 0x0460U && c <= 0x04ffU); /* historic/extended */
}

MacVNCKeyStroke
macVNCKeyStrokeFor(uint16_t unicodeChar, bool shiftHeld)
{
    MacVNCKeyStroke stroke;
    stroke.character = unicodeChar;
    stroke.shiftFlag = shiftHeld;

    for (size_t i = 0; i < MACVNC_US_UPPER_ROW_COUNT; ++i) {
        if (kUSUpperRow[i].shifted == unicodeChar) {
            /* The client sent the already-shifted symbol: normalise to the
               key, and Shift is needed whatever the current held state. */
            stroke.character = kUSUpperRow[i].unshifted;
            stroke.shiftFlag = true;
            return stroke;
        }
    }

    if (isLatinUpper(unicodeChar)) {
        stroke.character = (uint16_t)(unicodeChar - 'A' + 'a');
        stroke.shiftFlag = true;
        return stroke;
    }

    if (isCyrillicUpper(unicodeChar)) {
        /* А-Я pair with а-я; Ё with ё; Ѐ-Џ with ѐ-џ. */
        if (unicodeChar == 0x0401U)
            stroke.character = 0x0451U;
        else if (unicodeChar >= 0x0410U && unicodeChar <= 0x042fU)
            stroke.character = (uint16_t)(unicodeChar + 0x20U);
        else if (unicodeChar >= 0x0400U && unicodeChar <= 0x040fU)
            stroke.character = (uint16_t)(unicodeChar + 0x50U);
        else
            stroke.character = unicodeChar; /* no case pairing we can trust */
        stroke.shiftFlag = true;
        return stroke;
    }

    if (isLatinLower(unicodeChar))
        return stroke;

    return stroke;
}
