#import "MacVNCInput.h"

#include <Carbon/Carbon.h>
#include <pthread.h>
#include <rfb/keysym.h>
#import <AppKit/AppKit.h>

#import "MacVNCCurtainInput.h"   /* MACVNC_CURTAIN_INPUT_EVENT_MAGIC */
#import "RFBKeySym.h"
#import "PointerState.h"
#import "KeyboardModifierState.h"
#import "MacVNCPowerMgmt.h"

/*
 * The server's private event source, TAGGED.
 *
 * Curtain mode installs an event tap that swallows local input, and
 * CGEventPost delivers to taps at the same location, so the remote viewer's
 * own keyboard and pointer arrive at that tap like anyone else's. The tag is
 * how the tap tells them apart and passes them through unmodified.
 *
 * Every injection path in this file, and how each one is identified:
 *   - CGEventCreateKeyboardEvent + CGEventPost (KbdAddEvent, the Fn
 *     auto-release, macVNCInputResetModifiers): built from THIS source, so
 *     they carry the tag.
 *   - CGEventCreateScrollWheelEvent + CGEventPost (PtrAddEvent): same source,
 *     same tag.
 *   - CGPostMouseEvent (PtrAddEvent's move/button path): the legacy API takes
 *     a button MASK plus a position, which is why it is here at all - drags
 *     and double clicks need no synthesis - and it has NO source to tag. It is
 *     identified by the posting process id instead
 *     (kCGEventSourceUnixProcessID == getpid(), measured to be stamped on
 *     these events); see macVNCCurtainInputEventIsSelfInjected.
 *   - No CGWarpMouseCursorPosition anywhere in this file: warping produces no
 *     event for a tap to swallow, and the cursor is moved by the line above.
 *
 * Setting user data on our own private source changes nothing for anyone but a
 * tap: no tap, no difference, which is what keeps a server with the curtain
 * never raised behaving exactly as before.
 */
static CGEventSourceRef eventSource;

/* Character->keycode maps for the current layout: base, Shift, Alt-Gr,
   Shift+Alt-Gr.

   The base map is consulted FIRST, on the unapplied form of the keysym
   (macVNCKeyStrokeFor), with Shift carried as an event flag - that is what
   makes a Shift+J press work whatever encoding the client used.

   The Shift map is the second chance, and it is not redundant: it is the only
   way to reach a character whose shifted level is NOT the base level of the
   same key. On French AZERTY the key that prints 'é' unshifted prints '2'
   shifted, so '2' is absent from the base map; without the Shift map a client
   sending keysym '2' with Shift held falls through to the modifier-blind
   unicode path and loses the modifier. */
static CFMutableDictionaryRef charKeyMap;
static CFMutableDictionaryRef charShiftKeyMap;
static CFMutableDictionaryRef charAltGrKeyMap;
static CFMutableDictionaryRef charShiftAltGrKeyMap;

static pthread_mutex_t pointerMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t keyboardMutex = PTHREAD_MUTEX_INITIALIZER;
static MacVNCPointerState pointerState;
static MacVNCKeyboardModifierState keyboardModifierState;
/* Which physical key Meta/Alt drive, adopted from the server config. The
   default is the mobile convention that has always shipped; a desktop viewer
   sets it to STANDARD. Read on every key event, never on the main thread. */
static MacVNCKeyMapping keyboardMapping = MACVNC_KEYMAP_MOBILE;

void macVNCInputSetKeyboardMapping(MacVNCKeyMapping mapping)
{
    keyboardMapping = mapping;
}

/* Injected screen geometry (owned by the server core). */
static rfbScreenInfoPtr inputScreen;
static const MacVNCDisplayLayout *inputLayout;

/* Fn virtual keycode; the keysym itself comes from KeyboardModifierState.h. */
#define MACVNC_KEYCODE_FN  63

/* A table mapping special keys to keycodes. Static as these are layout-independent.
 * A typed {sym, code} struct avoids the fragile pair-stride of a flat int[]. */
typedef struct { rfbKeySym sym; CGKeyCode code; } MacVNCSpecialKey;
static const MacVNCSpecialKey specialKeyMap[] = {
    /* "Special" keys */
    {XK_space, 49},                     /* Space */
    {XK_Return, 36},                    /* Return */
    {XK_Delete, 117},                   /* Delete */
    {XK_Tab, 48},                       /* Tab */
    {XK_Escape, 53},                    /* Esc */
    {XK_Caps_Lock, 57},                 /* Caps Lock */
    {XK_Num_Lock, 71},                  /* Num Lock */
    {XK_Scroll_Lock, 107},              /* Scroll Lock */
    {XK_Pause, 113},                    /* Pause */
    {XK_BackSpace, 51},                 /* Backspace */
    {XK_Insert, 114},                   /* Insert */

    /* Cursor movement */
    {XK_Up, 126},                       /* Cursor Up */
    {XK_Down, 125},                     /* Cursor Down */
    {XK_Left, 123},                     /* Cursor Left */
    {XK_Right, 124},                    /* Cursor Right */
    {XK_Page_Up, 116},                  /* Page Up */
    {XK_Page_Down, 121},                /* Page Down */
    {XK_Home, 115},                     /* Home */
    {XK_End, 119},                      /* End */

    /* Numeric keypad */
    {XK_KP_0, 82},                      /* KP 0 */
    {XK_KP_1, 83},                      /* KP 1 */
    {XK_KP_2, 84},                      /* KP 2 */
    {XK_KP_3, 85},                      /* KP 3 */
    {XK_KP_4, 86},                      /* KP 4 */
    {XK_KP_5, 87},                      /* KP 5 */
    {XK_KP_6, 88},                      /* KP 6 */
    {XK_KP_7, 89},                      /* KP 7 */
    {XK_KP_8, 91},                      /* KP 8 */
    {XK_KP_9, 92},                      /* KP 9 */
    {XK_KP_Enter, 76},                  /* KP Enter */
    {XK_KP_Decimal, 65},                /* KP . */
    {XK_KP_Add, 69},                    /* KP + */
    {XK_KP_Subtract, 78},               /* KP - */
    {XK_KP_Multiply, 67},               /* KP * */
    {XK_KP_Divide, 75},                 /* KP / */

    /* Function keys */
    {XK_F1, 122},                       /* F1 */
    {XK_F2, 120},                       /* F2 */
    {XK_F3, 99},                        /* F3 */
    {XK_F4, 118},                       /* F4 */
    {XK_F5, 96},                        /* F5 */
    {XK_F6, 97},                        /* F6 */
    {XK_F7, 98},                        /* F7 */
    {XK_F8, 100},                       /* F8 */
    {XK_F9, 101},                       /* F9 */
    {XK_F10, 109},                      /* F10 */
    {XK_F11, 103},                      /* F11 */
    {XK_F12, 111},                      /* F12 */

    /* Modifier keys */
    {XK_Shift_L, 56},                   /* Shift Left */
    {XK_Shift_R, 56},                   /* Shift Right */
    {XK_Control_L, 59},                 /* Ctrl Left */
    {XK_Control_R, 59},                 /* Ctrl Right */
    {XK_Meta_L, 58},                    /* Logo Left (-> Option) */
    {XK_Meta_R, 58},                    /* Logo Right (-> Option) */
    {XK_Alt_L, 55},                     /* Alt Left (-> Command) */
    {XK_Alt_R, 55},                     /* Alt Right (-> Command) */
    {XK_ISO_Level3_Shift, 61},          /* Alt-Gr (-> Option Right) */
    {MACVNC_KEYSYM_FN, MACVNC_KEYCODE_FN},      /* Fn */
};

/* Index of the first modifier entry in specialKeyMap above. Everything from
   here to the end of the table is a modifier, which is what lets
   macVNCInputResetModifiers derive the keycodes to release instead of
   restating them: a hand-written second list silently missed any modifier
   added later, leaving that key stuck down for the local user. */
#define MACVNC_FIRST_MODIFIER_KEYSYM XK_Shift_L
/* Six distinct modifier keycodes exist today (left/right pairs collapse to
   one each, plus Alt-Gr and Fn). The buffer is deliberately larger than the
   table, and the collector reports a true count so a table that outgrows it
   is detected rather than truncated. */
#define MACVNC_MAX_MODIFIER_KEYCODES 16

/*
 * The keycode specialKeyMap assigns to `sym`, or (CGKeyCode)-1.
 *
 * The lookup a key event uses. The modifier collector walks the same table
 * independently on purpose: it needs the position of the modifier block and
 * the set of distinct keycodes, which is a different question about the same
 * data.
 */
static CGKeyCode
specialKeyCodeFor(rfbKeySym sym)
{
    /* The Meta/Alt pair's meaning is the one thing the keyboard mapping
       changes, and macVNCModifierForKeySym is the one place that decides it -
       so the keycode and the modifier mask below are derived from the same
       answer and cannot disagree. ISO Level 3 Shift stays in the table: it is
       the right-Option key, not half of the Meta/Alt pair. */
    uint32_t modifier = macVNCModifierForKeySym(sym, keyboardMapping);
    if (modifier == MACVNC_MOD_OPTION)
        return 58; /* Option */
    if (modifier == MACVNC_MOD_COMMAND)
        return 55; /* Command */
    /* The two third-level keys (TigerVNC's macOS viewer sends Mode_switch for
       the left Option key and ISO Level 3 Shift for the right) carry the Option
       modifier without being Meta or Alt themselves, so they need their
       keycodes here: without one the event fell through to the character path
       and became a keyDown with keycode 0 that no application understands. */
    if (sym == MACVNC_KEYSYM_MODE_SWITCH)
        return 58; /* left Option */

    for (size_t i = 0; i < sizeof(specialKeyMap) / sizeof(specialKeyMap[0]); ++i)
        if (specialKeyMap[i].sym == sym)
            return specialKeyMap[i].code;
    return (CGKeyCode)-1;
}

/*
 * The distinct keycodes of every modifier in specialKeyMap.
 *
 * De-duplicated: the table maps left and right variants to the SAME keycode
 * (Shift_L and Shift_R are both 56), so releasing per table row would post the
 * same key-up twice.
 *
 * Returns the true count even when it exceeds `capacity`, so a caller that
 * sizes its buffer too small finds out instead of silently leaving a
 * modifier held down - which affects the LOCAL user's own keyboard, the
exact failure this collector exists to prevent.
 */
static size_t macVNCInputCollectModifierKeycodes(unsigned short *out, size_t capacity)
{
    size_t count = 0;
    bool inModifiers = false;
    for (size_t i = 0; i < sizeof(specialKeyMap) / sizeof(specialKeyMap[0]); ++i) {
        if (specialKeyMap[i].sym == MACVNC_FIRST_MODIFIER_KEYSYM)
            inModifiers = true;
        if (!inModifiers)
            continue;
        unsigned short code = (unsigned short)specialKeyMap[i].code;
        bool seen = false;
        for (size_t j = 0; j < count && j < capacity; ++j)
            if (out[j] == code) { seen = true; break; }
        if (!seen) {
            if (count < capacity)
                out[count] = code;
            count++;
        }
    }
    return count;
}

void macVNCInputSetContext(rfbScreenInfoPtr screen, const MacVNCDisplayLayout *layout)
{
    inputScreen = screen;
    inputLayout = layout;
}

static CGEventFlags
currentKeyboardFlags(void)
{
    uint32_t mask = macVNCModifierMask(&keyboardModifierState, keyboardMapping);
    CGEventFlags flags = 0;
    if (mask & MACVNC_MOD_SHIFT) flags |= kCGEventFlagMaskShift;
    if (mask & MACVNC_MOD_CONTROL) flags |= kCGEventFlagMaskControl;
    if (mask & MACVNC_MOD_OPTION) flags |= kCGEventFlagMaskAlternate;
    if (mask & MACVNC_MOD_COMMAND) flags |= kCGEventFlagMaskCommand;
    if (mask & MACVNC_MOD_FN) flags |= kCGEventFlagMaskSecondaryFn;
    return flags;
}

void macVNCInputResetModifiers(void)
{
    pthread_mutex_lock(&keyboardMutex);
    macVNCClearModifiers(&keyboardModifierState);
    /* Release every modifier the keymap knows about, taken FROM that keymap:
       a separate hand-written list of keycodes went stale the moment a modifier
       was added, and a modifier left down affects the local user's own
       keyboard. */
    unsigned short codes[MACVNC_MAX_MODIFIER_KEYCODES];
    size_t count = macVNCInputCollectModifierKeycodes(codes, sizeof(codes) / sizeof(codes[0]));
    if (count > sizeof(codes) / sizeof(codes[0])) {
        rfbErr("macVNC: %zu modifier keycodes exceed the buffer of %zu; "
               "some modifiers will stay held down\n",
               count, sizeof(codes) / sizeof(codes[0]));
        count = sizeof(codes) / sizeof(codes[0]);
    }
    for (size_t i = 0; i < count; ++i) {
        CGEventRef keyUp = CGEventCreateKeyboardEvent(eventSource, codes[i], false);
        if (keyUp) {
            CGEventSetFlags(keyUp, 0);
            CGEventPost(kCGSessionEventTap, keyUp);
            CFRelease(keyUp);
        }
    }
    pthread_mutex_unlock(&keyboardMutex);
}

/*
  Synthesize a keyboard event. This is not called on the main thread due to
  rfbRunEventLoop(..,..,TRUE), but it works.

  1. A keysym in the special-key table (arrows, Fn keys, keypad) posts that
     keycode directly, carrying the currently held modifiers.
  2. Otherwise the keysym becomes a character, is normalized to its unapplied
     form (see RFBKeySym.h), and is looked up in the character maps - first the
     base level, then the Shift level for characters that only exist there.
     The modifier that the client expressed through the keysym alone becomes a
     flag on the event, because macOS derives the character from the flags.
  3. As a last resort the character is posted as TEXT with no flags at all:
     modifiers on a unicode string read as a shortcut, not as a character.
*/
/* Rebuild the char keymaps if the user has switched input source since they
   were built. Called with keyboardMutex held; compare-then-rebuild keeps the
   common path at one TIS call. Stale maps used to mean: switch US->Russian
   mid-session, and every Cyrillic keysym silently degraded to the
   modifier-blind unicode fallback. */
static CFStringRef gMappedSourceID = NULL;
static rfbBool keyboardInit(void);
static void keyboardShutdownLocked(void);

/*
 * MAIN THREAD ONLY. Every Text Input Source call in this file now happens
 * here, and that is not tidiness - it is the fix for a crash.
 *
 * KbdAddEvent used to call this on a LibVNCServer client thread. On current
 * macOS, TISCopyCurrentKeyboardInputSource reaches
 * isCreateCurrentKeyboardInputSourceRef, which runs dispatch_assert_queue and
 * kills the process with SIGTRAP when it is not on the queue it expects. The
 * whole server died the moment somebody typed:
 *
 *   KbdAddEvent -> TSMCurrentKeyboardInputSourceRefCreate
 *               -> dispatch_assert_queue -> EXC_BREAKPOINT
 *
 * So the layout is now refreshed only from the main thread - once at launch and
 * again whenever macOS says the selected input source changed - and client
 * threads do nothing but read the maps this produced.
 */
static void
keyboardRefreshIfLayoutChangedLocked(void)
{
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    if (!current)
        return;
    CFStringRef currentID = (CFStringRef)TISGetInputSourceProperty(
        current, kTISPropertyInputSourceID);
    bool changed = true;
    if (currentID && gMappedSourceID)
        changed = !CFEqual(currentID, gMappedSourceID);
    CFRelease(current);
    if (!changed)
        return;
    keyboardShutdownLocked();
    if (!keyboardInit())
        fprintf(stderr, "macVNC: keyboard layout changed but the new layout "
                        "could not be mapped; keeping no char maps\n");
}

/*
 * The map a stroke should be looked up in FIRST, given whether Alt-Gr is held.
 *
 * `shiftApplied` is the stroke's shiftFlag - "Shift belongs on this event" -
 * NOT whether Shift is currently held: a client may express Shift through the
 * keysym alone. Naming it for the held state was wrong and invited exactly the
 * mix-up this function exists to prevent.
 *
 * The one place that knows the maps exist as a set.
 */
static CFMutableDictionaryRef
primaryCharKeyMap(bool level3, bool shiftApplied)
{
    if (!level3)
        return charKeyMap;
    return shiftApplied ? charShiftAltGrKeyMap : charAltGrKeyMap;
}

/*
 * The same question for the SECOND-chance lookup: a character that the primary
 * map cannot spell but the Shift level of some key does. Only meaningful when
 * Shift is part of the stroke.
 */
static CFMutableDictionaryRef
secondaryCharKeyMap(bool level3)
{
    return level3 ? charShiftAltGrKeyMap : charShiftKeyMap;
}

/*
 * The keycode a character map yields for the CURRENT modifier state, or
 * (CGKeyCode)-1 when the map cannot spell it.
 *
 * Three responsibilities met in one place before this existed: normalising the
 * client's keysym, picking which map to consult, and remembering that the
 * resulting stroke may need a Shift the held state does not have. Splitting the
 * question "which map" out of the event construction is what makes the input
 * path read as one decision at a time.
 */
/*
 * "Is this an uppercase letter", answered by CoreFoundation rather than by a
 * table here: the scripts this module has no case arithmetic for (Greek,
 * Armenian, Georgian, Coptic, Latin Extended) are exactly the ones a
 * hand-written list would get wrong, and CFCharacterSet already knows them all.
 */
static bool
coreFoundationSaysUppercase(uint16_t character)
{
    return CFCharacterSetIsLongCharacterMember(
               CFCharacterSetGetPredefined(kCFCharacterSetUppercaseLetter),
               character) != 0;
}

static CGKeyCode
lookupKeyCode(CFMutableDictionaryRef map, uint16_t character)
{
    if (!map)
        return (CGKeyCode)-1;
    CFStringRef key = CFStringCreateWithCharacters(kCFAllocatorDefault,
                                                  &character, 1);
    if (!key)
        return (CGKeyCode)-1;
    size_t found;
    bool present = CFDictionaryGetValueIfPresent(map, key,
                                                 (const void **)&found);
    CFRelease(key);
    return present ? (CGKeyCode)found : (CGKeyCode)-1;
}

static CGKeyCode
keyCodeForCharacter(uint16_t character, bool shiftHeld,
                    MacVNCKeyStroke *strokeOut, MacVNCKeyPlan *planOut)
{
    /* Both third-level keys ask for the Option map: ISO Level 3 Shift is what
       a desktop viewer uses for Option/AltGr, and Mode_switch is what TigerVNC
       on macOS sends for the LEFT Option key. On that level the client's keysym
       IS the composed character the level produces - a TigerVNC/macOS viewer
       sends Option+1 as '¡' (or '!', depending on its own layout), never as
       the base key '1'.

       So the character is looked up RAW here, and BEFORE the normalisation the
       base path does: that path turns '!' into "'1' with Shift", which is the
       right answer for a client sending a shifted character and the wrong one
       for a client sending an Option character - the Option map does not
       spell '1' as '!' and the lookup landed on whatever else did (keypad 1,
       keycode 83), or nowhere at all and fell through to a unicode text event
       with keycode 0: a character for a text field, and no keycode for an
       application's keymap to match. */
    bool level3 = keyboardModifierState.level3 || keyboardModifierState.modeSwitch;
    if (level3) {
        CGKeyCode found = lookupKeyCode(shiftHeld ? charShiftAltGrKeyMap
                                                  : charAltGrKeyMap,
                                        character);
        if (found != (CGKeyCode)-1) {
            MacVNCKeyStroke stroke;
            stroke.character = character;
            stroke.shiftFlag = shiftHeld;
            if (strokeOut) *strokeOut = stroke;
            if (planOut) *planOut = MACVNC_KEY_PLAN_BASE;
            return found;
        }
    }

    MacVNCKeyStroke stroke = macVNCKeyStrokeForWithCase(
        character, shiftHeld, coreFoundationSaysUppercase);
    CGKeyCode found =
        lookupKeyCode(primaryCharKeyMap(level3, stroke.shiftFlag),
                      stroke.character);

    /* The plan is decided from the PRIMARY outcome, so "which map answers" and
       "what flags the event carries" are one decision, made once, in a pure
       function a test can reach. */
    MacVNCKeyPlan plan = macVNCKeyPlanFor(stroke, level3, found != (CGKeyCode)-1);

    if (plan == MACVNC_KEY_PLAN_SHIFT)
        /* The shifted level of some key prints this character, but not on the
           base level of that key (AZERTY '2'). Ask the Shift map; the flag the
           stroke carries still puts Shift on the posted event. */
        found = lookupKeyCode(secondaryCharKeyMap(level3), stroke.character);

    if (found == (CGKeyCode)-1)
        plan = MACVNC_KEY_PLAN_FALLBACK;

    if (strokeOut) *strokeOut = stroke;
    if (planOut) *planOut = plan;
    return found;
}

void
KbdAddEvent(rfbBool down, rfbKeySym keySym, struct _rfbClientRec* cl)
{
    (void)cl;
    undim();
    pthread_mutex_lock(&keyboardMutex);
    /* NO Text Input Source call here. This is a client thread, and TIS asserts
       its queue and aborts the process; see keyboardRefreshIfLayoutChangedLocked.
       The maps are kept current by the main-thread refresher instead. */

    CGKeyCode keyCode = specialKeyCodeFor(keySym);

    bool isModifier = macVNCUpdateModifier(&keyboardModifierState, keySym, down);
    bool autoReleaseFn = macVNCShouldAutoReleaseFn(&keyboardModifierState, keySym, down);
    CGEventRef keyboardEvent = NULL;

    if (keyCode != (CGKeyCode)-1) {
        keyboardEvent = CGEventCreateKeyboardEvent(eventSource, keyCode, down);
    } else {
        UniChar unicodeChar = macVNCUnicodeForRFBKeySym(keySym);
        if (!unicodeChar) {
            pthread_mutex_unlock(&keyboardMutex);
            return;
        }
        bool shift = (macVNCModifierMask(&keyboardModifierState, keyboardMapping) & MACVNC_MOD_SHIFT) != 0;
        MacVNCKeyStroke stroke;
        MacVNCKeyPlan plan;
        CGKeyCode mapped = keyCodeForCharacter(unicodeChar, shift, &stroke, &plan);

        if (plan != MACVNC_KEY_PLAN_FALLBACK) {
            keyboardEvent = CGEventCreateKeyboardEvent(eventSource, mapped, down);
            /* macOS derives the character from the event's flags, not from
               the keycode, so a Shift the client expressed through the keysym
               alone has to be re-expressed here. */
            if (keyboardEvent)
                CGEventSetFlags(keyboardEvent,
                                (CGEventFlags)macVNCKeyPlanFlags(
                                    plan, stroke, shift,
                                    (uint32_t)currentKeyboardFlags()));
        } else {
            /* Unicode-string fallback: synthesizes TEXT, not a keystroke. A
               keystroke carries its modifiers; a unicode string with e.g.
               Command set is interpreted by many apps as a SHORTCUT, not as
               the character with a modifier. The fallback is modifier-blind
               by construction, so it must NOT inherit live modifier flags. */
            keyboardEvent = CGEventCreateKeyboardEvent(eventSource, 0, down);
            if (keyboardEvent) {
                CGEventKeyboardSetUnicodeString(keyboardEvent, 1, &unicodeChar);
                CGEventSetFlags(keyboardEvent, 0);
            }
        }
    }

    if (keyboardEvent) {
        /* Special keys carry the live modifier state; a mapped character and
           the unicode fallback already set their own flags above. */
        if (keyCode != (CGKeyCode)-1)
            CGEventSetFlags(keyboardEvent, currentKeyboardFlags());
        CGEventPost(kCGSessionEventTap, keyboardEvent);
        CFRelease(keyboardEvent);
    }

    /* Mobile viewers can leave Fn latched. Treat it as a one-key modifier. */
    if (!isModifier && autoReleaseFn) {
        macVNCUpdateModifier(&keyboardModifierState, MACVNC_KEYSYM_FN, false);
        CGEventRef fnUp = CGEventCreateKeyboardEvent(eventSource, MACVNC_KEYCODE_FN, false);
        if (fnUp) {
            CGEventSetFlags(fnUp, currentKeyboardFlags());
            CGEventPost(kCGSessionEventTap, fnUp);
            CFRelease(fnUp);
        }
        rfbLog("Auto-released latched Fn modifier after key event\n");
    }
    pthread_mutex_unlock(&keyboardMutex);
}

/* Synthesize a mouse event. This is not called on the main thread due to rfbRunEventLoop(..,..,TRUE), but it works. */
void
PtrAddEvent(int buttonMask, int x, int y, rfbClientPtr cl)
{
    (void)cl;
    CGEventRef mouseEvent = NULL;

    undim();

    /* The injected context is set in ScreenInit before client threads start and
       cleared in macVNCInputShutdown only after rfbShutdownServer(TRUE) has
       joined every client thread. A NULL here means a late/stray event outside
       that window: refuse it locally instead of relying on that invariant. */
    if (!inputScreen || !inputLayout)
        return;

    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= (int)inputScreen->width) x = (int)inputScreen->width - 1;
    if (y >= (int)inputScreen->height) y = (int)inputScreen->height - 1;

    double globalX = 0, globalY = 0;
    bool validPosition = macVNCMapFramebufferPoint(
        inputLayout, x, y, &globalX, &globalY, NULL);
    pthread_mutex_lock(&pointerMutex);
    bool shouldPost = macVNCResolvePointerEvent(
        &pointerState, validPosition, globalX, globalY, buttonMask, &globalX, &globalY);
    /* Tell LibVNCServer where the cursor is. Clients that advertise the
       PointerPos encoding receive a position update in the next
       FramebufferUpdate, so they can render the cursor locally at the
       exact position without waiting for framebuffer data. Written under
       pointerMutex so concurrent multi-client events cannot tear the fields.

       Published ONLY when the point mapped to real display space. On a
       mapping failure the OS cursor never moved (no event is posted), so
       telling PointerPos clients the clamped framebuffer coordinates would
       be a phantom position the user's cursor is not at. */
    if (validPosition) {
        inputScreen->cursorX = x;
        inputScreen->cursorY = y;
    }
    pthread_mutex_unlock(&pointerMutex);
    if (!shouldPost)
        return;
    CGPoint position = CGPointMake(globalX, globalY);

    /* map buttons 4 5 6 7 to scroll events as per https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#745pointerevent
       Scroll directions are mutually exclusive; use else-if so at most one
       event is created (avoids overwriting/leaking a prior CGEvent). */
    if(buttonMask & (1 << 3))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 1, 0);
    else if(buttonMask & (1 << 4))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, -1, 0);
    else if(buttonMask & (1 << 5))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 0, 1);
    else if(buttonMask & (1 << 6))
	mouseEvent = CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitLine, 2, 0, -1);

    if (mouseEvent) {
	CGEventPost(kCGSessionEventTap, mouseEvent);
	CFRelease(mouseEvent);
	/* A scroll event (mask bits 4-7) does NOT imply "no pointer movement":
	   trackpad-driven viewers routinely send the new x/y in the SAME
	   PointerEvent as the scroll bit. Swallowing the move here desynced the
	   OS cursor from what PointerPos clients had been told. Fall through to
	   the move/button injection as well. */
    }
    {
	/*
	  Use the deprecated CGPostMouseEvent API here as we get a buttonmask plus position which is pretty low-level
	  whereas CGEventCreateMouseEvent is expecting higher-level events. This allows for direct injection of
	  double clicks and drags whereas we would need to synthesize these events for the high-level API.
	 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	CGPostMouseEvent(position, TRUE, 3,
			 (buttonMask & (1 << 0)) ? TRUE : FALSE,
			 (buttonMask & (1 << 2)) ? TRUE : FALSE,
			 (buttonMask & (1 << 1)) ? TRUE : FALSE);
#pragma clang diagnostic pop
    }
}

/* Caller holds keyboardMutex (see macVNCInputShutdown). */
static void
keyboardShutdownLocked(void)
{
    CFMutableDictionaryRef *keyMaps[] = {
        &charKeyMap,
        &charShiftKeyMap,
        &charAltGrKeyMap,
        &charShiftAltGrKeyMap,
    };
    for (size_t i = 0; i < sizeof(keyMaps) / sizeof(keyMaps[0]); ++i) {
        if (*keyMaps[i]) {
            CFRelease(*keyMaps[i]);
            *keyMaps[i] = NULL;
        }
    }
}

/*
  Initialises keyboard handling:
  This creates four keymaps mapping UniChars to keycodes for the current keyboard layout with no shifting modifiers, Shift, Alt-Gr and Shift+Alt-Gr applied, respectively.
 */
static rfbBool keyboardInit(void)
{
    size_t i, keyCodeCount=128;
    TISInputSourceRef currentKeyboard = TISCopyCurrentKeyboardInputSource();
    const UCKeyboardLayout *keyboardLayout;

    if(!currentKeyboard) {
	fprintf(stderr, "Could not get current keyboard info\n");
	return FALSE;
    }

    /* kTISPropertyUnicodeKeyLayoutData is NULL for input sources with no uchr
       data (e.g. CJK/handwriting IMEs). CFDataGetBytePtr(NULL) is a contract
       violation and UCKeyTranslate(NULL,...) would crash - so instead of
       failing startup outright (which left such users with NO input at all),
       fall back to the ASCII-capable layout: ASCII keys keep working. */
    CFDataRef layoutData = (CFDataRef)TISGetInputSourceProperty(currentKeyboard, kTISPropertyUnicodeKeyLayoutData);
    keyboardLayout = layoutData ? (const UCKeyboardLayout *)CFDataGetBytePtr(layoutData) : NULL;
    if (!keyboardLayout) {
        fprintf(stderr, "Active keyboard input source has no Unicode layout data; "
                        "falling back to the ASCII-capable layout\n");
        CFRelease(currentKeyboard);
        currentKeyboard = TISCopyCurrentASCIICapableKeyboardInputSource();
        if (!currentKeyboard)
            return FALSE;
        layoutData = (CFDataRef)TISGetInputSourceProperty(currentKeyboard, kTISPropertyUnicodeKeyLayoutData);
        keyboardLayout = layoutData ? (const UCKeyboardLayout *)CFDataGetBytePtr(layoutData) : NULL;
        if (!keyboardLayout) {
            CFRelease(currentKeyboard);
            return FALSE;
        }
    }

    /* CFStringGetCStringPtr may return NULL when no direct buffer exists; copy
       into a local buffer for a safe printf. */
    CFStringRef sourceID = (CFStringRef)TISGetInputSourceProperty(
        currentKeyboard, kTISPropertyInputSourceID);
    char layoutName[256] = "unknown";
    if (sourceID)
        CFStringGetCString(sourceID, layoutName, sizeof(layoutName), kCFStringEncodingUTF8);
    printf("Found keyboard layout '%s'\n", layoutName);

    charKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charShiftKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charAltGrKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);
    charShiftAltGrKeyMap = CFDictionaryCreateMutable(kCFAllocatorDefault, keyCodeCount, &kCFCopyStringDictionaryKeyCallBacks, NULL);

    if(!charKeyMap || !charShiftKeyMap || !charAltGrKeyMap || !charShiftAltGrKeyMap) {
	fprintf(stderr, "Could not create keymaps\n");
        CFRelease(currentKeyboard);
	return FALSE;
    }

    /* Loop through every keycode to find the character it is mapping to. */
    for (i = 0; i < keyCodeCount; ++i) {
	UInt32 deadKeyState = 0;
	UniChar chars[4];
	UniCharCount realLength;
	UInt32 m, modifiers[] = {0, kCGEventFlagMaskShift, kCGEventFlagMaskAlternate, kCGEventFlagMaskShift|kCGEventFlagMaskAlternate};

	/* one pass per modifier level: base, Shift, Alt-Gr, Shift+Alt-Gr. */
	for(m = 0; m < sizeof(modifiers) / sizeof(modifiers[0]); ++m) {
	    UCKeyTranslate(keyboardLayout,
			   i,
			   kUCKeyActionDisplay,
			   (modifiers[m] >> 16) & 0xff,
			   LMGetKbdType(),
			   kUCKeyTranslateNoDeadKeysBit,
			   &deadKeyState,
			   sizeof(chars) / sizeof(chars[0]),
			   &realLength,
			   chars);

	    /* UCKeyTranslate sets realLength=0 (and leaves chars[0] unwritten) for
	       keycodes that produce no character; skip to avoid a bogus mapping
	       from an uninitialized UniChar. */
	    if (realLength < 1)
	        continue;
	    CFStringRef string = CFStringCreateWithCharacters(kCFAllocatorDefault, chars, 1);
	    if(string) {
		/* CFDictionaryAddValue is add-if-absent: a key already present is
		   left alone, which is what keeps the first keycode to claim a
		   character the one that keeps it. No explicit guard is needed. */
		switch(modifiers[m]) {
		case 0:
		    CFDictionaryAddValue(charKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskShift:
		    CFDictionaryAddValue(charShiftKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskAlternate:
		    CFDictionaryAddValue(charAltGrKeyMap, string, (const void *)i);
		    break;
		case kCGEventFlagMaskShift|kCGEventFlagMaskAlternate:
		    CFDictionaryAddValue(charShiftAltGrKeyMap, string, (const void *)i);
		    break;
		}

		CFRelease(string);
	    }
	}
    }

    /* Remember WHICH source these maps describe (may be the ASCII fallback,
       which is why the ID is read from currentKeyboard, not from the system). */
    if (gMappedSourceID)
        CFRelease(gMappedSourceID);
    gMappedSourceID = (CFStringRef)TISGetInputSourceProperty(
        currentKeyboard, kTISPropertyInputSourceID);
    if (gMappedSourceID)
        CFRetain(gMappedSourceID);

    CFRelease(currentKeyboard);

    return TRUE;
}

rfbBool macVNCInputStart(void)
{
    eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!eventSource) {
        rfbLog("Could not create CGEventSource\n");
        return FALSE;
    }
    /* See the note on eventSource: this is what makes remote input survive a
       raised curtain. */
    CGEventSourceSetUserData(eventSource, MACVNC_CURTAIN_INPUT_EVENT_MAGIC);
    memset(&pointerState, 0, sizeof(pointerState));
    macVNCClearModifiers(&keyboardModifierState);
    /* keyboardInit() is NOT called here any more: this runs on the server
       lifecycle queue, and its Text Input Source calls abort the process off
       the main thread. macVNCInputRefreshKeyboardLayout() does it from the main
       thread at launch, and again on every input-source change.

       Missing maps are survivable and were already handled - the unicode
       fallback path below covers ASCII - so a server that starts before the
       first refresh types rather than refuses. */
    return TRUE;
}

void macVNCInputRefreshKeyboardLayout(void)
{
    pthread_mutex_lock(&keyboardMutex);
    keyboardRefreshIfLayoutChangedLocked();
    pthread_mutex_unlock(&keyboardMutex);
}

void macVNCInputShutdown(void)
{
    /* Under keyboardMutex: KbdAddEvent reads eventSource and the keymaps under
       it, and the join-then-clear ordering that protects us is an INVARIANT OF
       THE CALLER, not of this function. A future caller that clears context
       while a client thread still runs must not turn that mistake into a
       use-after-free for free. */
    pthread_mutex_lock(&keyboardMutex);
    if (eventSource) {
        CFRelease(eventSource);
        eventSource = NULL;
    }
    keyboardShutdownLocked();
    if (gMappedSourceID) {
        CFRelease(gMappedSourceID);
        gMappedSourceID = NULL;
    }
    inputScreen = NULL;
    inputLayout = NULL;
    pthread_mutex_unlock(&keyboardMutex);
}

bool macVNCInputHasResources(void)
{
    /*
     * SERVER-owned resources only.
     *
     * The keymaps used to count here, and once the layout began being built at
     * app launch - on the main thread, which is the only place the Text Input
     * Source API tolerates - that made serverHasLifecycleResourcesLocked()
     * answer "a run is already live" in a brand new process. The very first
     * start request was then refused with "VNC server is already running" and
     * the app listened on nothing at all. Caught by a test instance that came
     * up with a dead port and a four-line log.
     *
     * The event source is created by macVNCInputStart and released by
     * macVNCInputShutdown, so it tracks a RUN. The keymaps outlive runs by
     * design: they describe the user's keyboard, not this server's lifetime.
     */
    return eventSource != NULL;
}

#if defined(MACVNC_ENABLE_TEST_HOOKS)
size_t macVNCInputCopyModifierKeycodesForTesting(unsigned short *out, size_t capacity)
{
    /* The production function itself, so the test cannot pass against a
       re-implementation that drifted from what actually runs. */
    return macVNCInputCollectModifierKeycodes(out, capacity);
}
#endif
