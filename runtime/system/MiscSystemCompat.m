// Small macOS-only system API answers for Carbon / CoreServices / Security.
#import <Foundation/Foundation.h>
#import <Security/SecBase.h>
#include <stdint.h>

// CoreServices Gestalt -> gestaltUndefSelectorErr (-5551)
int16_t Gestalt(uint32_t selector, int32_t *response) {
    (void)selector;
    if (!response) return -50;
    *response = 0;
    return -5551;
}

// Carbon Text Input Sources (unavailable on UIKit; Feral handles NULL cleanly).
const void *TISCopyCurrentKeyboardLayoutInputSource(void) { return NULL; }
const void *TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void) { return NULL; }
void *TISGetInputSourceProperty(const void *source, CFStringRef key) {
    (void)source; (void)key; return NULL;
}

// Security macOS anchor list (unavailable on iOS).
OSStatus AoeSecTrustCopyAnchorCertificates(CFArrayRef *anchors) __asm__("_SecTrustCopyAnchorCertificates");
OSStatus AoeSecTrustCopyAnchorCertificates(CFArrayRef *anchors) {
    if (anchors) *anchors = NULL;
    return errSecUnimplemented;
}
