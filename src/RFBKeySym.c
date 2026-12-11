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
 * row. One table of pairs, so the two halves cannot drift apart the way a
 * switch per symbol would let them.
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

static bool
isLatinUpper(uint16_t c)
{
    return c >= 'A' && c <= 'Z';
}

/*
 * Cyrillic uppercase -> lowercase, for the two contiguous blocks whose
 * arithmetic actually holds: А-Я pair with а-я (+0x20), and Ѐ-Џ with ѐ-џ
 * (+0x50, which covers Ё->ё too).
 *
 * Extended Cyrillic (0x0460-0x04FF) is deliberately NOT guessed at. That
 * range interleaves upper and lower case with symbols and has no single
 * stride, so a range test there marks lowercase letters as needing Shift -
 * the bug this function's shape exists to avoid, not to reintroduce.
 */
static bool
cyrillicLowerFor(uint16_t c, uint16_t *lower)
{
    if (c >= 0x0410U && c <= 0x042fU) {  /* А-Я */
        *lower = (uint16_t)(c + 0x20U);
        return true;
    }
    if (c >= 0x0400U && c <= 0x040fU) {  /* Ѐ-Џ, and Ё */
        *lower = (uint16_t)(c + 0x50U);
        return true;
    }
    return false;
}

/*
 * The unapplied form of `c`, or false when this module does not know one.
 *
 * One implementation of "which key produces this character", consulted in a
 * stated order, so a character that is BOTH a US upper-row symbol and a
 * Cyrillic letter cannot be resolved by whichever test happened to run first.
 * (No such character exists in Unicode today; the order is written down so
 * that stays a fact about the data, not about the layout of this function.)
 *
 * bool + out-parameter rather than a U+0000 sentinel: NUL is a real code point,
 * and this file's siblings (macVNCParseIPv4, macVNCParseCIDR) answer the same
 * shape of question the same way.
 */
static bool
unappliedFormFor(uint16_t c, uint16_t *unapplied)
{
    for (size_t i = 0; i < sizeof(kUSUpperRow) / sizeof(kUSUpperRow[0]); ++i) {
        if (kUSUpperRow[i].shifted == c) {
            *unapplied = kUSUpperRow[i].unshifted;
            return true;
        }
    }

    if (isLatinUpper(c)) {
        *unapplied = (uint16_t)(c - 'A' + 'a');
        return true;
    }

    return cyrillicLowerFor(c, unapplied);
}

MacVNCKeyStroke
macVNCKeyStrokeForWithCase(uint16_t unicodeChar, bool shiftHeld,
                           MacVNCUppercasePredicate uppercase)
{
    MacVNCKeyStroke stroke;
    stroke.character = unicodeChar;
    stroke.shiftFlag = shiftHeld;

    uint16_t unapplied;
    if (unappliedFormFor(unicodeChar, &unapplied)) {
        /* The client sent a character Shift produces: normalise to the key,
           and the modifier becomes a flag whatever the held state happens to
           be - that is what collapses both client encodings of one press. */
        stroke.character = unapplied;
        stroke.shiftFlag = true;
        return stroke;
    }

    /* No case arithmetic here - Greek, Armenian, Georgian, Coptic, Latin
       Extended. The classifier cannot tell us which key produces the
       character, but it CAN tell us the character needs Shift, and that is
       enough for the plan to take the Shift map instead of falling through to
       message-less text. */
    if (uppercase && uppercase(unicodeChar))
        stroke.shiftFlag = true;

    return stroke;
}

MacVNCKeyStroke
macVNCKeyStrokeFor(uint16_t unicodeChar, bool shiftHeld)
{
    return macVNCKeyStrokeForWithCase(unicodeChar, shiftHeld, NULL);
}

MacVNCKeyPlan
macVNCKeyPlanFor(MacVNCKeyStroke stroke, bool level3, bool primaryFound)
{
    (void)level3; /* which map is "primary" is the caller's business */
    if (primaryFound)
        return MACVNC_KEY_PLAN_BASE;
    /* Only a character that needs Shift can live solely on a Shift level.
       Without that flag, a miss means the layout cannot spell it at all. */
    if (stroke.shiftFlag)
        return MACVNC_KEY_PLAN_SHIFT;
    return MACVNC_KEY_PLAN_FALLBACK;
}

uint32_t
macVNCKeyPlanFlags(MacVNCKeyPlan plan,
                   MacVNCKeyStroke stroke,
                   bool shiftHeld,
                   uint32_t heldFlags)
{
    if (plan == MACVNC_KEY_PLAN_FALLBACK)
        return 0; /* TEXT, not a keystroke: flags would make it a shortcut */
    if (stroke.shiftFlag && !shiftHeld)
        return heldFlags | MACVNC_KEY_FLAG_SHIFT;
    return heldFlags;
}
