#include "KeyboardModifierState.h"

#include <assert.h>
#include <stddef.h>

int main(void)
{
    MacVNCKeyboardModifierState state = {0};
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) == 0);

    assert(macVNCUpdateModifier(&state, 0xffe1, true));
    assert(macVNCUpdateModifier(&state, 0xffe2, true));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_SHIFT);
    assert(macVNCUpdateModifier(&state, 0xffe1, false));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_SHIFT); /* right still held */
    assert(macVNCUpdateModifier(&state, 0xffe2, false));
    assert(!(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_SHIFT));

    assert(macVNCUpdateModifier(&state, 0xffe3, true));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_CONTROL);

    /* MOBILE: Meta (0xffe7) is Option, Alt (0xffe9) is Command. */
    assert(macVNCUpdateModifier(&state, 0xffe7, true));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_OPTION);
    assert(!(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_COMMAND));
    assert(macVNCUpdateModifier(&state, 0xffe9, true));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_COMMAND);

    /* STANDARD: the same held Meta/Alt keysyms drive the other keys. */
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_STANDARD) & MACVNC_MOD_COMMAND);
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_STANDARD) & MACVNC_MOD_OPTION);
    macVNCClearModifiers(&state);

    /* The per-keysym resolution agrees with the mask and is the single source. */
    assert(macVNCModifierForKeySym(0xffe7, MACVNC_KEYMAP_MOBILE) == MACVNC_MOD_OPTION);
    assert(macVNCModifierForKeySym(0xffe9, MACVNC_KEYMAP_MOBILE) == MACVNC_MOD_COMMAND);
    assert(macVNCModifierForKeySym(0xffe7, MACVNC_KEYMAP_STANDARD) == MACVNC_MOD_COMMAND);
    assert(macVNCModifierForKeySym(0xffe9, MACVNC_KEYMAP_STANDARD) == MACVNC_MOD_OPTION);
    assert(macVNCModifierForKeySym(0xffe1, MACVNC_KEYMAP_STANDARD) == 0); /* Shift is not Meta/Alt */

    /* Name parse fails closed to mobile. */
    assert(macVNCKeyMappingFromName("standard") == MACVNC_KEYMAP_STANDARD);
    assert(macVNCKeyMappingFromName("mobile") == MACVNC_KEYMAP_MOBILE);
    assert(macVNCKeyMappingFromName("bogus") == MACVNC_KEYMAP_MOBILE);
    assert(macVNCKeyMappingFromName(NULL) == MACVNC_KEYMAP_MOBILE);

    assert(macVNCUpdateModifier(&state, MACVNC_KEYSYM_FN, true));
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) & MACVNC_MOD_FN);
    assert(!macVNCShouldAutoReleaseFn(&state, 'f', true));
    assert(macVNCShouldAutoReleaseFn(&state, 'f', false));
    assert(!macVNCShouldAutoReleaseFn(&state, MACVNC_KEYSYM_FN, false));

    macVNCClearModifiers(&state);
    assert(macVNCModifierMask(&state, MACVNC_KEYMAP_MOBILE) == 0);
    return 0;
}
