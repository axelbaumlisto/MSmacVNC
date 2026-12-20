#pragma once

#include <stdbool.h>
#include <stdint.h>

/*
 * The one definition of the Fn keysym.
 *
 * It is not in rfb/keysym.h (XK_Fn does not exist there), so it has to live
 * somewhere of its own - and it had ended up in two files under two names with
 * two spellings of the same number. This header is where the modifier state
 * machine that consumes it already lives, so both readers take it from here.
 */
#define MACVNC_KEYSYM_FN 0x1008ff2bU
/* Mode_switch is what a macOS TigerVNC viewer sends for the LEFT Option key
   (its right Option is ISO_Level3_Shift). Same meaning as Level3 on a Mac - a
   third-level key - but its own state bit, because the two are separate
   physical keys a viewer may hold at once and one released first must not
   clear the other. */
#define MACVNC_KEYSYM_MODE_SWITCH 0xff7eU

enum {
    MACVNC_MOD_SHIFT   = 1u << 0,
    MACVNC_MOD_CONTROL = 1u << 1,
    MACVNC_MOD_OPTION  = 1u << 2,
    MACVNC_MOD_COMMAND = 1u << 3,
    MACVNC_MOD_FN      = 1u << 4,
};

typedef struct {
    bool shiftLeft, shiftRight;
    bool controlLeft, controlRight;
    bool metaLeft, metaRight;
    bool altLeft, altRight;
    bool superLeft, superRight;
    bool level3;
    bool modeSwitch;
    bool fn;
} MacVNCKeyboardModifierState;

/*
 * Which physical key the client's Meta and Alt keysyms drive.
 *
 * VNC viewers disagree about what Option and Command are called. A desktop
 * viewer follows the X11 convention - Option is Alt, Command is Meta - while
 * the mobile viewers macVNC was first used with send the pair the other way
 * round. The two spellings below are the two conventions; the mask and the
 * keycode table are both derived from the ONE function below so the choice
 * cannot be made one way in one place and another way in the other.
 */
typedef enum {
    MACVNC_KEYMAP_MOBILE,   /* Meta→Option, Alt→Command (mobile viewers) */
    MACVNC_KEYMAP_STANDARD, /* Alt→Option, Meta→Command (desktop/Mac viewers) */
} MacVNCKeyMapping;

/*
 * The modifier (MACVNC_MOD_OPTION or MACVNC_MOD_COMMAND) that `keySym` drives
 * under `mapping`, or 0 when it is neither Meta, Alt nor Super. ISO Level 3
 * Shift and Mode_switch are always Option on a Mac and are deliberately NOT
 * routed through this: they are the third-level keys, not half of the
 * Option/Command pair. This is the single source of truth for which keysym
 * means Option; both macVNCModifierMask and MacVNCInput's keycode lookup
 * derive from it.
 *
 * The two conventions this arbitrates between, per the VNC/X11 world rather
 * than per guesswork:
 *   STANDARD - Command = Super, Option = Alt. What every desktop viewer sends,
 *              and what TigerVNC's own macOS viewer targets.
 *   MOBILE   - what Apple's Screen Sharing server expects instead:
 *              Command = Alt, Option = Meta.
 *   Super means Command under BOTH - Apple's scheme never uses it, and
 *   TigerVNC's macOS viewer sends the right Command key as Super_L.
 */
uint32_t macVNCModifierForKeySym(uint32_t keySym, MacVNCKeyMapping mapping);

/* "standard" selects the desktop/X11 convention, anything else the mobile
   default. Fail-closed to the default so a typo in the setting cannot leave
   the keyboard silently inverted. */
MacVNCKeyMapping macVNCKeyMappingFromName(const char *name);

bool macVNCUpdateModifier(MacVNCKeyboardModifierState *state,
                          uint32_t keySym,
                          bool down);
uint32_t macVNCModifierMask(const MacVNCKeyboardModifierState *state,
                           MacVNCKeyMapping mapping);
bool macVNCShouldAutoReleaseFn(const MacVNCKeyboardModifierState *state,
                               uint32_t keySym,
                               bool down);
void macVNCClearModifiers(MacVNCKeyboardModifierState *state);
