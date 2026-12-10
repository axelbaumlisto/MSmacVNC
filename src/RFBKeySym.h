#pragma once

#include <stdbool.h>
#include <stdint.h>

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
