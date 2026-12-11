#include "RFBKeySym.h"

#include <assert.h>
#include <stddef.h>
#include <stdint.h>

/* Стабы для проверки инжекции: набор прописных задан явно, чтобы тест не
   зависел от CoreFoundation и от версии Unicode. */
static bool
stubIsUppercase(uint16_t character)
{
    return character == 0x0391 || character == 0x03A9 ||
           character == 0x0531 || character == 0x10A0;
}

static bool
stubSaysNothingIsUppercase(uint16_t character)
{
    (void)character;
    return false;
}

int main(void)
{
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

    for (size_t i = 0; i < 32; ++i) {
        assert(macVNCUnicodeForRFBKeySym(0x06c0U + (uint32_t)i) == lower[i]);
        assert(macVNCUnicodeForRFBKeySym(0x06e0U + (uint32_t)i) == upper[i]);
    }
    assert(macVNCUnicodeForRFBKeySym(0x06a3U) == 0x0451U);
    assert(macVNCUnicodeForRFBKeySym(0x06b3U) == 0x0401U);
    assert(macVNCUnicodeForRFBKeySym(0x0100044fU) == 0x044fU);
    assert(macVNCUnicodeForRFBKeySym('A') == 'A');
    assert(macVNCUnicodeForRFBKeySym(0x0101f600U) == 0U); /* non-BMP unsupported */

    /*
     * Shift + lowercase keysym.
     *
     * RFB clients send the keysym of the KEY, not of the result: a real
     * press of Shift+J arrives as "Shift down, keysym 0x6A ('j'), Shift up".
     * The server must turn that into a keystroke for the 'j' KEYCODE carrying
     * the Shift flag - not into text.
     *
     * The fix rests on one normalisation: whatever a client sends, the
     * character handed to the keyboard map is always in its UNAPPLIED form,
     * and the modifier becomes a flag on the event. Both encodings of
     * "Shift held + the J key" therefore collapse onto the same lookup.
     */
    MacVNCKeyStroke k;

    /* Shift held, lowercase keysym - what TigerVNC and RealVNC send. */
    k = macVNCKeyStrokeFor('j', true);
    assert(k.character == 'j');
    assert(k.shiftFlag);

    /* Shift held, UPPERCASE keysym - the client applied the modifier itself.
       Must land on exactly the same stroke. */
    k = macVNCKeyStrokeFor('J', true);
    assert(k.character == 'j');
    assert(k.shiftFlag);

    /* No Shift held, uppercase keysym: still the shifted key. */
    k = macVNCKeyStrokeFor('J', false);
    assert(k.character == 'j');
    assert(k.shiftFlag);

    /* No Shift held, lowercase keysym: plain. */
    k = macVNCKeyStrokeFor('j', false);
    assert(k.character == 'j');
    assert(!k.shiftFlag);

    /* Upper-row symbols normalise to the digit key, Shift still applied. */
    k = macVNCKeyStrokeFor('!', true);
    assert(k.character == '1');
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor('@', false);
    assert(k.character == '2');
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor('_', true);
    assert(k.character == '-');
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor('?', true);
    assert(k.character == '/');
    assert(k.shiftFlag);

    /* Unshifted digits and punctuation pass through untouched. */
    k = macVNCKeyStrokeFor('1', true);
    assert(k.character == '1');
    assert(k.shiftFlag);          /* Shift is held, so it is still applied */
    k = macVNCKeyStrokeFor('1', false);
    assert(k.character == '1');
    assert(!k.shiftFlag);
    k = macVNCKeyStrokeFor('-', false);
    assert(k.character == '-');
    assert(!k.shiftFlag);

    /* Cyrillic: the Russian layout produces uppercase with Shift too. */
    k = macVNCKeyStrokeFor(0x0419, true);       /* Й */
    assert(k.character == 0x0439);              /* й */
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor(0x0439, true);       /* й */
    assert(k.character == 0x0439);
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor(0x0401, true);       /* Ё */
    assert(k.character == 0x0451);              /* ё */
    assert(k.shiftFlag);


    /*
     * Extended Cyrillic must NOT be guessed at.
     *
     * A range test over 0x0460-0x04FF ("looks Cyrillic, call it uppercase")
     * marks LOWERCASE letters as needing Shift, because that block
     * interleaves case with symbols and has no single stride. Found by
     * asserting on both members of a pair rather than only the one the fix
     * was written for.
     */
    k = macVNCKeyStrokeFor(0x0460, false);      /* Ѡ upper */
    assert(k.shiftFlag == false);               /* not handled: no stride */
    k = macVNCKeyStrokeFor(0x0461, false);      /* ѡ lower */
    assert(k.shiftFlag == false);               /* was wrongly true */
    assert(k.character == 0x0461);
    k = macVNCKeyStrokeFor(0x047E, false);      /* Ѿ upper */
    assert(k.shiftFlag == false);
    k = macVNCKeyStrokeFor(0x047F, false);      /* ѿ lower */
    assert(k.shiftFlag == false);               /* was wrongly true */
    assert(k.character == 0x047F);

    /* The two blocks with real arithmetic DO normalise. */
    k = macVNCKeyStrokeFor(0x0401, true);       /* Ё */
    assert(k.character == 0x0451);              /* ё */
    k = macVNCKeyStrokeFor(0x0410, true);       /* А */
    assert(k.character == 0x0430);              /* а */
    k = macVNCKeyStrokeFor(0x0400, true);       /* Ѐ */
    assert(k.character == 0x0450);              /* ѐ */


    /* U+0000 is a real code point, not "no answer": a NUL character must not
       be mistaken for "this module knows nothing", which is why the lookup
       answers with a bool and an out-parameter. */
    k = macVNCKeyStrokeFor(0x0000, false);
    assert(k.character == 0x0000);
    assert(!k.shiftFlag);
    k = macVNCKeyStrokeFor(0x0000, true);
    assert(k.character == 0x0000);
    assert(k.shiftFlag);


    /*
     * The map/flags seam.
     *
     * This is the half of the fix that lives in the input path, which cannot
     * be unit-tested directly: it needs a CGEventSource and a window. The
     * DECISION it makes is pure, though, so it is tested here - which is the
     * only thing that keeps "which map answered" and "what flags the event
     * carries" from drifting apart again.
     */
    MacVNCKeyPlan plan;

    /* A character the base map could spell: base plan, flags untouched. */
    plan = macVNCKeyPlanFor(macVNCKeyStrokeFor('j', true), false, true);
    assert(plan == MACVNC_KEY_PLAN_BASE);
    /* Shift is held, so the held flags already carry it - nothing added. */
    assert(macVNCKeyPlanFlags(plan, macVNCKeyStrokeFor('j', true),
                              true, MACVNC_KEY_FLAG_SHIFT)
           == MACVNC_KEY_FLAG_SHIFT);
    /* A client that expressed Shift through the keysym alone: the flag is
       added for it even though Shift is not held. */
    assert(macVNCKeyPlanFlags(plan, macVNCKeyStrokeFor('J', false),
                              false, 0) == MACVNC_KEY_FLAG_SHIFT);
    /* Unshifted character with no Shift held: no flag invented. */
    assert(macVNCKeyPlanFlags(plan, macVNCKeyStrokeFor('j', false),
                              false, 0) == 0);

    /* Base map missed, but the character needs Shift: the Shift map is the
       second chance, and the flag still goes on the event. AZERTY's '2'. */
    plan = macVNCKeyPlanFor(macVNCKeyStrokeFor('2', true), false, false);
    assert(plan == MACVNC_KEY_PLAN_SHIFT);
    assert(macVNCKeyPlanFlags(plan, macVNCKeyStrokeFor('2', true),
                              true, MACVNC_KEY_FLAG_SHIFT)
           == MACVNC_KEY_FLAG_SHIFT);

    /* Base map missed and the character does NOT need Shift: no second chance
       exists, so the layout simply cannot spell it. */
    plan = macVNCKeyPlanFor(macVNCKeyStrokeFor('j', false), false, false);
    assert(plan == MACVNC_KEY_PLAN_FALLBACK);
    /* Fallback synthesizes TEXT: any flag would turn it into a shortcut. */
    assert(macVNCKeyPlanFlags(plan, macVNCKeyStrokeFor('j', false),
                              true, 0xFFFFFFFFu) == 0);

    /* Alt-Gr changes WHICH map is primary; it must not change the plan. */
    assert(macVNCKeyPlanFor(macVNCKeyStrokeFor('j', true), true, true)
           == MACVNC_KEY_PLAN_BASE);
    assert(macVNCKeyPlanFor(macVNCKeyStrokeFor('2', true), true, false)
           == MACVNC_KEY_PLAN_SHIFT);

    /* The Shift bit must be the platform's, or every event carries the wrong
       flag: 0x00020000 is kCGEventFlagMaskShift (asserted against the real
       header in a compile-time check where CoreGraphics is available). */
    assert(MACVNC_KEY_FLAG_SHIFT == 0x00020000u);


    /*
     * Scripts with no case arithmetic here: Greek, Armenian, Georgian.
     *
     * The module cannot map these to a key, but it CAN learn that they need
     * Shift - through an injected classifier, so this file stays free of
     * platform frameworks. Without one the old behaviour stands (documented,
     * not accidental); with one the plan takes the Shift map instead of
     * falling through to message-less text.
     */
    /* Без классификатора: Ω не нормализуется, Shift не выставлен. */
    k = macVNCKeyStrokeFor(0x03A9, false);
    assert(k.character == 0x03A9);
    assert(!k.shiftFlag);

    /* С классификатором: Shift выставлен, план уйдёт в Shift-карту. */
    k = macVNCKeyStrokeForWithCase(0x03A9, false, stubIsUppercase);
    assert(k.character == 0x03A9);   /* обратной пары у нас нет */
    assert(k.shiftFlag);              /* но Shift теперь известен */
    plan = macVNCKeyPlanFor(k, false, false);
    assert(plan == MACVNC_KEY_PLAN_SHIFT);  /* второй шанс, а не fallback */

    /* Строчная ω классификатором не признана -> обычный путь. */
    k = macVNCKeyStrokeForWithCase(0x03C9, false, stubIsUppercase);
    assert(!k.shiftFlag);
    plan = macVNCKeyPlanFor(k, false, false);
    assert(plan == MACVNC_KEY_PLAN_FALLBACK);

    /* Армянская А тоже. */
    k = macVNCKeyStrokeForWithCase(0x0531, false, stubIsUppercase);
    assert(k.shiftFlag);

    /* Классификатор не может изменить то, что модуль знает сам: латиница и
       кириллица нормализуются по своим правилам, даже если стаб говорит "нет". */
    k = macVNCKeyStrokeForWithCase('J', false, stubSaysNothingIsUppercase);
    assert(k.character == 'j');
    assert(k.shiftFlag);

    /* Space and control characters are never shifted. */
    k = macVNCKeyStrokeFor(' ', true);
    assert(k.character == ' ');
    assert(k.shiftFlag);
    k = macVNCKeyStrokeFor(' ', false);
    assert(k.character == ' ');
    assert(!k.shiftFlag);

    return 0;
}
