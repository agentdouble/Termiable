#import <AppKit/AppKit.h>
#include "NativeChromium.h"

#if MIMPLI_CHROMIUM
#include "include/cef_application_mac.h"
#else
@protocol CefAppProtocol
- (BOOL)isHandlingSendEvent;
- (void)setHandlingSendEvent:(BOOL)value;
@end
#endif

// The application protocol is available before Chromium is loaded.
@interface MimpliChromiumApplication : NSApplication <CefAppProtocol>
@property BOOL handlingSendEvent;
@end
@implementation MimpliChromiumApplication
- (BOOL)isHandlingSendEvent { return self.handlingSendEvent; }
- (void)sendEvent:(NSEvent *)event {
    BOOL previous = self.handlingSendEvent;
    self.handlingSendEvent = YES;
    @try { [super sendEvent:event]; }
    @finally { self.handlingSendEvent = previous; }
}
@end

void *mc_application(void) { return (__bridge void *)[MimpliChromiumApplication sharedApplication]; }
