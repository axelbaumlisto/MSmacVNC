#include "KeyboardModifierState.h"

#include <string.h>

/*
 * The X11 keysyms this machine consumes, restated as literals on purpose.
 *
 * <rfb/keysym.h> is where they are canonically spelled, but this module is
 * pure: it is compiled and unit-tested with no libvncserver on the include
 * path (tests/test_keyboard_modifiers.c links only this file). Depending on
 * the server header here would drag the whole protocol library into a state
 * machine that is otherwise describable in one table.
 *
 * The cost is duplication, so it is bounded: these nine values are fixed by
 * X11 and have not changed since 1994. The Fn keysym is the one entry with no
 * header spelling at all, which is why it lives in the public header instead
 * (MACVNC_KEYSYM_FN in KeyboardModifierState.h).
 */
#define XK_SHIFT_L 0xffe1U
#define XK_SHIFT_R 0xffe2U
#define XK_CONTROL_L 0xffe3U
#define XK_CONTROL_R 0xffe4U
#define XK_META_L 0xffe7U
#define XK_META_R 0xffe8U
#define XK_ALT_L 0xffe9U
#define XK_ALT_R 0xffeaU
#define XK_SUPER_L 0xffebU
#define XK_SUPER_R 0xffecU
#define XK_ISO_LEVEL3_SHIFT 0xfe03U
/* Mode_switch is what a macOS TigerVNC viewer sends for the LEFT Option key
   (its right Option is ISO_Level3_Shift). Same meaning as Level3 on a Mac - a
   third-level key - but its own state bit, because the two are separate
   physical keys a viewer may hold at once and one released first must not
   clear the other. */
#define XK_MODE_SWITCH 0xff7eU

bool
macVNCUpdateModifier(MacVNCKeyboardModifierState *state,
                     uint32_t keySym,
                     bool down)
{
    if (!state) return false;
    switch (keySym) {
        case XK_SHIFT_L: state->shiftLeft = down; return true;
        case XK_SHIFT_R: state->shiftRight = down; return true;
        case XK_CONTROL_L: state->controlLeft = down; return true;
        case XK_CONTROL_R: state->controlRight = down; return true;
        case XK_META_L: state->metaLeft = down; return true;
        case XK_META_R: state->metaRight = down; return true;
        case XK_ALT_L: state->altLeft = down; return true;
        case XK_ALT_R: state->altRight = down; return true;
        case XK_ISO_LEVEL3_SHIFT: state->level3 = down; return true;
        case XK_MODE_SWITCH: state->modeSwitch = down; return true;
        case XK_SUPER_L: state->superLeft = down; return true;
        case XK_SUPER_R: state->superRight = down; return true;
        case MACVNC_KEYSYM_FN: state->fn = down; return true;
        default: return false;
    }
}

MacVNCKeyMapping
macVNCKeyMappingFromName(const char *name)
{
    if (name && !strcmp(name, "standard"))
        return MACVNC_KEYMAP_STANDARD;
    return MACVNC_KEYMAP_MOBILE;
}

uint32_t
macVNCModifierForKeySym(uint32_t keySym, MacVNCKeyMapping mapping)
{
    switch (keySym) {
        case XK_META_L:
        case XK_META_R:
            return mapping == MACVNC_KEYMAP_STANDARD
                ? MACVNC_MOD_COMMAND : MACVNC_MOD_OPTION;
        case XK_ALT_L:
        case XK_ALT_R:
            return mapping == MACVNC_KEYMAP_STANDARD
                ? MACVNC_MOD_OPTION : MACVNC_MOD_COMMAND;
        /* Super is the "Windows/Super" key in the X11 conventions every
           desktop viewer uses for Command, and TigerVNC on macOS sends the
           right Command key as Super_L. It means Command under BOTH mapping
           conventions - Apple's own scheme does not use it at all. */
        case XK_SUPER_L:
        case XK_SUPER_R:
            return MACVNC_MOD_COMMAND;
        default:
            return 0;
    }
}

uint32_t
macVNCModifierMask(const MacVNCKeyboardModifierState *state,
                   MacVNCKeyMapping mapping)
{
    if (!state) return 0;
    uint32_t mask = 0;
    if (state->shiftLeft || state->shiftRight) mask |= MACVNC_MOD_SHIFT;
    if (state->controlLeft || state->controlRight) mask |= MACVNC_MOD_CONTROL;
    /* Meta and Alt are routed through the one function that decides which of
       them is Option, so the mask can never disagree with the keycode. */
    if (state->metaLeft || state->metaRight)
        mask |= macVNCModifierForKeySym(XK_META_L, mapping);
    if (state->altLeft || state->altRight)
        mask |= macVNCModifierForKeySym(XK_ALT_L, mapping);
    if (state->level3 || state->modeSwitch) mask |= MACVNC_MOD_OPTION;
    if (state->fn) mask |= MACVNC_MOD_FN;
    return mask;
}

bool
macVNCShouldAutoReleaseFn(const MacVNCKeyboardModifierState *state,
                          uint32_t keySym,
                          bool down)
{
    if (!state || !state->fn || down) return false;
    MacVNCKeyboardModifierState copy = *state;
    return !macVNCUpdateModifier(&copy, keySym, false);
}

void
macVNCClearModifiers(MacVNCKeyboardModifierState *state)
{
    if (state) memset(state, 0, sizeof(*state));
}
