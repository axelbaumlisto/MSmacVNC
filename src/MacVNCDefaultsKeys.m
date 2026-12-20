#import "MacVNCDefaultsKeys.h"

#include "CaptureRate.h"
#include "MacVNCEncryptionPolicy.h"
#include "MacVNCImageProfile.h"
#import "MacVNCListenMode.h"

NSString * const MacVNCKeyPort              = @"rfbPort";
NSString * const MacVNCKeyPassword          = @"rfbPassword";
NSString * const MacVNCKeyViewOnly          = @"viewOnly";
NSString * const MacVNCKeyDisplay           = @"displayNumber";
NSString * const MacVNCKeyListenMode        = @"listenMode";
NSString * const MacVNCKeyListenAddress     = @"listenAddress";
NSString * const MacVNCKeyAllowedClients    = @"allowedClients";
NSString * const MacVNCKeyAllowAllConfirmed = @"allowAllConfirmed";
NSString * const MacVNCKeyAutoAllowedClients = @"autoAllowedClients";
NSString * const MacVNCKeyCaptureFPS = @"captureFPS";
NSString * const MacVNCKeyImageProfile = @"imageProfile";
NSString * const MacVNCKeyEncryption = @"encryption";
NSString * const MacVNCKeyCurtain = @"curtainMode";
NSString * const MacVNCKeyClamshell = @"closedDisplayMode";
NSString * const MacVNCKeyKeepDisplayAwake = @"keepDisplayAwake";
/* 2x panels contribute four times the pixels when on; see DisplayLayout.h. */
NSString * const MacVNCKeyBackingPixels = @"captureBackingPixels";
NSString * const MacVNCKeyKeyboardMapping = @"keyboardMapping";

NSString * const MacVNCBundleID = @"net.christianbeier.macVNC";

const int MacVNCDefaultPort = 5900;

NSArray<NSString *> *macVNCAllDefaultsKeys(void)
{
    return @[MacVNCKeyPort, MacVNCKeyPassword, MacVNCKeyViewOnly,
             MacVNCKeyDisplay, MacVNCKeyListenMode, MacVNCKeyListenAddress,
             MacVNCKeyAllowedClients, MacVNCKeyAllowAllConfirmed,
             MacVNCKeyAutoAllowedClients,
             MacVNCKeyCaptureFPS,
             MacVNCKeyImageProfile,
             MacVNCKeyEncryption,
             MacVNCKeyCurtain,
             MacVNCKeyClamshell,
             MacVNCKeyKeepDisplayAwake,
             MacVNCKeyBackingPixels,
             MacVNCKeyKeyboardMapping];
}

void macVNCRegisterDefaults(void)
{
    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        MacVNCKeyPort:              @(MacVNCDefaultPort),
        MacVNCKeyViewOnly:          @NO,
        MacVNCKeyDisplay:           @(-1),
        MacVNCKeyPassword:          @"",
        MacVNCKeyListenMode:        MacVNCListenModeLocalhost,
        MacVNCKeyListenAddress:     @"",
        MacVNCKeyAllowedClients:    MacVNCLoopbackIPv4,
        MacVNCKeyAllowAllConfirmed: @NO,
        MacVNCKeyCaptureFPS:        @(MACVNC_CAPTURE_FPS_DEFAULT),
        MacVNCKeyImageProfile:      @(MACVNC_IMAGE_PROFILE_DEFAULT_NAME),
        MacVNCKeyEncryption:        @(MACVNC_ENCRYPTION_DEFAULT_NAME),
        /* OFF, and the one default in this file whose value protects the person
           who is NOT operating the app: the curtain is raised by the remote
           viewer, so a shipped-on default would hand every holder of the VNC
           password the ability to blind whoever is standing at the Mac. */
        MacVNCKeyCurtain:           @NO,
        /* OFF. The kernel bit behind this one is global, uncounted, and
           survives our death - so the cost of a user who never asked for it is
           a Mac that stops sleeping on lid close with nothing on screen to
           say why. */
        MacVNCKeyClamshell:         @NO,
        /* OFF. Holding the display awake stops the Mac reaching its own lock
           screen, so switching it on is a security choice and must be one the
           user made on purpose rather than one we made for them. */
        MacVNCKeyBackingPixels:     @NO,
        MacVNCKeyKeyboardMapping:   @"mobile",
        MacVNCKeyKeepDisplayAwake:  @NO,
        /* Registered so a fresh install is symmetric with a saved one: the
           loopback entry in allowedClients was put there by US, not typed by the
           user, and the "extra allowed clients" field must not present it as if
           it had been. Without this default, that field showed 127.0.0.1 on
           first run and MacVNCPreferences needed a special case to hide it. */
        MacVNCKeyAutoAllowedClients: MacVNCLoopbackIPv4,
    }];
}
