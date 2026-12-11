#pragma once

#include <stdbool.h>
#include <stdint.h>

/* The Shift bit of a platform modifier-flags word. Spelled here rather than
   taken from a UI framework so this module stays usable without one; the value
   matches kCGEventFlagMaskShift, which is what the caller ORs it into. */
#define MACVNC_KEY_FLAG_SHIFT 0x00020000u

/** Convert an RFB/X11 keysym to a UTF-16 BMP code unit, or 0 if unsupported. */
uint16_t macVNCUnicodeForRFBKeySym(uint32_t keySym);

/**
 * One keyboard stroke, in the form the character map can be asked for.
 *
 * RFB clients disagree about what a keysym means. A real press of Shift+J
 * reaches the server as "Shift down, keysym 0x6A ('j'), Shift up" from
 * TigerVNC and RealVNC - the keysym names the KEY. Other clients send the
 * already-shifted keysym 0x4A ('J') instead, sometimes without ever raising
 * the Shift flag.
 *
 * `character` is therefore always the UNAPPLIED form - the character the key
 * produces with no modifiers held - so one map lookup serves every client.
 * `shiftFlag` says whether Shift must be set on the synthesised event, which
 * is true for BOTH encodings of a shifted key: it is what makes them collapse
 * onto the same stroke.
 */
typedef struct {
    uint16_t character;
    bool shiftFlag;
} MacVNCKeyStroke;

/**
 * Normalise `unicodeChar` against the Shift key's held state.
 *
 * Pure: no AppKit, no CGEventSource, no layout - the caller still owns the
 * decision of WHICH map to consult and how to post the result.
 */
MacVNCKeyStroke macVNCKeyStrokeFor(uint16_t unicodeChar, bool shiftHeld);

/**
 * Which character map a stroke should be looked up in, and in what order.
 *
 * The map choice and the event flags are two halves of one decision, and they
 * have to agree or the character typed is not the character asked for. Keeping
 * that decision here - pure, table-free - is what lets a test cover the seam;
 * the caller only supplies the outcome of two lookups.
 */
typedef enum {
    MACVNC_KEY_PLAN_BASE = 0,   /* the base map answers */
    MACVNC_KEY_PLAN_SHIFT,      /* the base map missed; the Shift map answers */
    MACVNC_KEY_PLAN_FALLBACK,   /* neither map has it: synthesize TEXT */
} MacVNCKeyPlan;

/**
 * Plan a lookup for `stroke` given whether Alt-Gr is held, and after the caller
 * has established that the primary map did or did not contain the character.
 *
 * `primaryFound` false + `stroke.shiftFlag` false means there is no second
 * chance: only a shifted character can live solely on the Shift level.
 *
 * The three outcomes map onto exactly three behaviours in the input path:
 *   BASE/SHIFT -> synthesize a keystroke, flags = held state (+Shift when the
 *                 stroke demands one the held state lacks);
 *   FALLBACK   -> synthesize TEXT, flags zeroed (a unicode string carrying
 *                 Command reads as a shortcut, not as a character).
 */
MacVNCKeyPlan macVNCKeyPlanFor(MacVNCKeyStroke stroke,
                               bool level3,
                               bool primaryFound);

/**
 * The event flags a planned keystroke carries.
 *
 * `heldFlags` is the platform's flags for the currently held modifiers; this
 * adds Shift when the stroke demands it and the held state lacks it, which is
 * how a client that expressed Shift through the keysym alone still gets one.
 * Returns 0 for MACVNC_KEY_PLAN_FALLBACK - the fallback is modifier-blind by
 * construction, and giving it a flag turns text into a shortcut.
 */
uint32_t macVNCKeyPlanFlags(MacVNCKeyPlan plan,
                            MacVNCKeyStroke stroke,
                            bool shiftHeld,
                            uint32_t heldFlags);
