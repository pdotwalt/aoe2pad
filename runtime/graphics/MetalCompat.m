// Hardware-first Metal shim for Apple Silicon iPads (M1/M2/M4).
// Zero Simulator workarounds: M4 natively supports BC1-BC7, cube arrays,
// unified memory, and CAMetalDrawable presentation handlers.
//
// Only 4 minimal hardware gaps exist between macOS Metal and iPadOS Metal:
//   1. MTLCopyAllDevicesWithObserver / MTLRemoveDeviceObserver (wraps iOS 18 MTLCopyAllDevices)
//   2. macOS-only MTLDevice topology selectors (location, maxTransferRate, isLowPower, etc.)
//   3. MTLStorageModeManaged (1) -> MTLStorageModeShared (0) in newTextureWithDescriptor:
//   4. MTLPixelFormatA8Unorm render targets (fog/visibility) -> RGBA8Unorm + (0,0,0,a) swizzle view
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <stdatomic.h>
#include "AoeCompat.h"

// --- 1. A8Unorm Render Target Proxy (Fog / Visibility Mask) ---

static _Atomic int AoeAlphaLiveTargets;
static Class AoeAlphaProxyClass;

__attribute__((visibility("default")))
int AoeGameMatchActive(void) {
    return atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) > 0;
}

@interface AoeAlphaTextureProxy : NSProxy {
@public
    id<MTLTexture> _backing;
    id<MTLTexture> _sampled;
}
@property(nonatomic, strong) id<MTLTexture> backing;
@property(nonatomic, strong) id<MTLTexture> sampled;
@end

@implementation AoeAlphaTextureProxy
+ (instancetype)alloc {
    int prev = atomic_fetch_add_explicit(&AoeAlphaLiveTargets, 1, memory_order_relaxed);
    if (prev == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"AoeMatchActiveDidChange" object:nil];
        });
    }
    return [super alloc];
}
- (void)dealloc {
    int prev = atomic_fetch_sub_explicit(&AoeAlphaLiveTargets, 1, memory_order_relaxed);
    if (prev == 1) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"AoeMatchActiveDidChange" object:nil];
        });
    }
}
- (MTLPixelFormat)pixelFormat {
    return MTLPixelFormatA8Unorm;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    return [(NSObject *)_backing methodSignatureForSelector:s];
}
- (BOOL)respondsToSelector:(SEL)s {
    return s == @selector(pixelFormat) || [_backing respondsToSelector:s];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    [inv invokeWithTarget:_backing];
}
@end

// Zero-objc_msgSend, zero-ARC-refcount hot-path proxy checks (3 ARM64 instructions when non-proxy).
static inline BOOL AoeIsAlphaProxyPtr(void *raw) {
    return raw != NULL && object_getClass((__bridge id)raw) == AoeAlphaProxyClass;
}

static inline void *AoeUnwrapForSamplingPtr(void *raw) {
    if (__builtin_expect(AoeIsAlphaProxyPtr(raw), 0)) {
        return (__bridge void *)((AoeAlphaTextureProxy *)(__bridge id)raw)->_sampled;
    }
    return raw;
}

static inline void *AoeUnwrapForBackingPtr(void *raw) {
    if (__builtin_expect(AoeIsAlphaProxyPtr(raw), 0)) {
        return (__bridge void *)((AoeAlphaTextureProxy *)(__bridge id)raw)->_backing;
    }
    return raw;
}

// Fast bundle-caller guard — only invoked when an adapted format/mode actually triggers!
static BOOL AoeCallerInAppBundle(const void *caller) {
    Dl_info info = {0};
    if (!caller || !dladdr(caller, &info) || !info.dli_fname) return YES;
    static const char *bundlePath;
    static size_t bundleLen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundlePath = strdup(NSBundle.mainBundle.bundlePath.fileSystemRepresentation);
        bundleLen = strlen(bundlePath);
    });
    const char *name = info.dli_fname;
    if (strncmp(name, "/private", 8) == 0 && strncmp(bundlePath, "/private", 8) != 0) name += 8;
    return strncmp(name, bundlePath, bundleLen) == 0;
}

// --- 2. Encoder & CommandBuffer Unwrapping for A8Unorm Proxy ---

static IMP AoeOrigRenderEncoder;
static IMP AoeOrigSetFragmentTex;
static IMP AoeOrigSetFragmentTexs;
static IMP AoeOrigSetVertexTex;
static IMP AoeOrigSetVertexTexs;
static IMP AoeOrigSetComputeTex;
static IMP AoeOrigSetComputeTexs;

static id AoeRenderEncoderWithDesc(__unsafe_unretained id cmdBuf, SEL sel, __unsafe_unretained MTLRenderPassDescriptor *desc) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) == 0, 0)) {
        return ((id (*)(id, SEL, id))AoeOrigRenderEncoder)(cmdBuf, sel, desc);
    }
    MTLRenderPassDescriptor *actual = desc;
    MTLRenderPassColorAttachmentDescriptorArray *atts = desc.colorAttachments;
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *att = atts[i];
        if (!att) continue;
        void *tex = (__bridge void *)att.texture;
        if (!tex) continue;
        BOOL texProxy = __builtin_expect(AoeIsAlphaProxyPtr(tex), 0);
        void *resolve = (__bridge void *)att.resolveTexture;
        BOOL resProxy = __builtin_expect(AoeIsAlphaProxyPtr(resolve), 0);
        if (__builtin_expect(texProxy || resProxy, 0)) {
            if (actual == desc) actual = [desc copy];
            MTLRenderPassColorAttachmentDescriptor *dst = actual.colorAttachments[i];
            if (texProxy) dst.texture = (__bridge id<MTLTexture>)AoeUnwrapForBackingPtr(tex);
            if (resProxy) dst.resolveTexture = (__bridge id<MTLTexture>)AoeUnwrapForBackingPtr(resolve);
        }
    }
    return ((id (*)(id, SEL, id))AoeOrigRenderEncoder)(cmdBuf, sel, actual);
}

static void AoeSetFragTex(void *enc, SEL sel, void *tex, NSUInteger idx) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) > 0, 1)) {
        tex = AoeUnwrapForSamplingPtr(tex);
    }
    ((void (*)(void *, SEL, void *, NSUInteger))AoeOrigSetFragmentTex)(enc, sel, tex, idx);
}
static void AoeSetFragTexs(void *enc, SEL sel, void *const *texs, NSRange range) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) == 0 ||
                         !texs || range.length == 0 || range.length > 128, 0)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetFragmentTexs)(enc, sel, texs, range);
        return;
    }
    NSUInteger firstProxy = NSNotFound;
    for (NSUInteger i = 0; i < range.length; i++) {
        if (__builtin_expect(AoeIsAlphaProxyPtr(texs[i]), 0)) { firstProxy = i; break; }
    }
    if (__builtin_expect(firstProxy == NSNotFound, 1)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetFragmentTexs)(enc, sel, texs, range);
        return;
    }
    void *buf[128];
    memcpy(buf, texs, firstProxy * sizeof(void *));
    for (NSUInteger i = firstProxy; i < range.length; i++) {
        buf[i] = AoeUnwrapForSamplingPtr(texs[i]);
    }
    ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetFragmentTexs)(enc, sel, buf, range);
}
static void AoeSetVertTex(void *enc, SEL sel, void *tex, NSUInteger idx) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) > 0, 1)) {
        tex = AoeUnwrapForSamplingPtr(tex);
    }
    ((void (*)(void *, SEL, void *, NSUInteger))AoeOrigSetVertexTex)(enc, sel, tex, idx);
}
static void AoeSetVertTexs(void *enc, SEL sel, void *const *texs, NSRange range) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) == 0 ||
                         !texs || range.length == 0 || range.length > 128, 0)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetVertexTexs)(enc, sel, texs, range);
        return;
    }
    NSUInteger firstProxy = NSNotFound;
    for (NSUInteger i = 0; i < range.length; i++) {
        if (__builtin_expect(AoeIsAlphaProxyPtr(texs[i]), 0)) { firstProxy = i; break; }
    }
    if (__builtin_expect(firstProxy == NSNotFound, 1)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetVertexTexs)(enc, sel, texs, range);
        return;
    }
    void *buf[128];
    memcpy(buf, texs, firstProxy * sizeof(void *));
    for (NSUInteger i = firstProxy; i < range.length; i++) {
        buf[i] = AoeUnwrapForSamplingPtr(texs[i]);
    }
    ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetVertexTexs)(enc, sel, buf, range);
}
static void AoeSetCompTex(void *enc, SEL sel, void *tex, NSUInteger idx) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) > 0, 1)) {
        tex = AoeUnwrapForSamplingPtr(tex);
    }
    ((void (*)(void *, SEL, void *, NSUInteger))AoeOrigSetComputeTex)(enc, sel, tex, idx);
}
static void AoeSetCompTexs(void *enc, SEL sel, void *const *texs, NSRange range) {
    if (__builtin_expect(atomic_load_explicit(&AoeAlphaLiveTargets, memory_order_relaxed) == 0 ||
                         !texs || range.length == 0 || range.length > 128, 0)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetComputeTexs)(enc, sel, texs, range);
        return;
    }
    NSUInteger firstProxy = NSNotFound;
    for (NSUInteger i = 0; i < range.length; i++) {
        if (__builtin_expect(AoeIsAlphaProxyPtr(texs[i]), 0)) { firstProxy = i; break; }
    }
    if (__builtin_expect(firstProxy == NSNotFound, 1)) {
        ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetComputeTexs)(enc, sel, texs, range);
        return;
    }
    void *buf[128];
    memcpy(buf, texs, firstProxy * sizeof(void *));
    for (NSUInteger i = firstProxy; i < range.length; i++) {
        buf[i] = AoeUnwrapForSamplingPtr(texs[i]);
    }
    ((void (*)(void *, SEL, void *const *, NSRange))AoeOrigSetComputeTexs)(enc, sel, buf, range);
}

static void AoePatchEncoderClasses(id<MTLDevice> device) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id<MTLCommandQueue> q = [device newCommandQueue];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            if (!cb) return;

            Class cbCls = object_getClass(cb);
            Method m = class_getInstanceMethod(cbCls, @selector(renderCommandEncoderWithDescriptor:));
            if (m) {
                AoeOrigRenderEncoder = method_getImplementation(m);
                class_replaceMethod(cbCls, @selector(renderCommandEncoderWithDescriptor:),
                                    (IMP)AoeRenderEncoderWithDesc, method_getTypeEncoding(m));
            }

            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:4 height:4 mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> dummy = [device newTextureWithDescriptor:td];
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = dummy;
            rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rpd.colorAttachments[0].storeAction = MTLStoreActionDontCare;
            id<MTLRenderCommandEncoder> rce = ((id (*)(id, SEL, id))AoeOrigRenderEncoder)(cb, @selector(renderCommandEncoderWithDescriptor:), rpd);
            if (rce) {
                Class rceCls = object_getClass(rce);
                struct { SEL sel; IMP imp; IMP *orig; } hooks[] = {
                    {@selector(setFragmentTexture:atIndex:), (IMP)AoeSetFragTex, &AoeOrigSetFragmentTex},
                    {@selector(setFragmentTextures:withRange:), (IMP)AoeSetFragTexs, &AoeOrigSetFragmentTexs},
                    {@selector(setVertexTexture:atIndex:), (IMP)AoeSetVertTex, &AoeOrigSetVertexTex},
                    {@selector(setVertexTextures:withRange:), (IMP)AoeSetVertTexs, &AoeOrigSetVertexTexs},
                };
                for (unsigned i = 0; i < 4; i++) {
                    Method rm = class_getInstanceMethod(rceCls, hooks[i].sel);
                    if (rm) {
                        *hooks[i].orig = method_getImplementation(rm);
                        class_replaceMethod(rceCls, hooks[i].sel, hooks[i].imp, method_getTypeEncoding(rm));
                    }
                }
                [rce endEncoding];
            }

            id<MTLComputeCommandEncoder> cce = [cb computeCommandEncoder];
            if (cce) {
                Class cceCls = object_getClass(cce);
                Method cm1 = class_getInstanceMethod(cceCls, @selector(setTexture:atIndex:));
                if (cm1) {
                    AoeOrigSetComputeTex = method_getImplementation(cm1);
                    class_replaceMethod(cceCls, @selector(setTexture:atIndex:), (IMP)AoeSetCompTex, method_getTypeEncoding(cm1));
                }
                Method cm2 = class_getInstanceMethod(cceCls, @selector(setTextures:withRange:));
                if (cm2) {
                    AoeOrigSetComputeTexs = method_getImplementation(cm2);
                    class_replaceMethod(cceCls, @selector(setTextures:withRange:), (IMP)AoeSetCompTexs, method_getTypeEncoding(cm2));
                }
                [cce endEncoding];
            }
        }
    });
}

// --- 3. Texture & Pipeline Adaptation ---

static IMP AoeOrigNewTexture;
static IMP AoeOrigNewPipeline;
static IMP AoeOrigNewPipelineOpts;

typedef id (*AoeTexAllocFn)(id, SEL, id) NS_RETURNS_RETAINED;
typedef id (*AoePipeFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
typedef id (*AoePipeOptsFn)(id, SEL, id, MTLPipelineOption, MTLRenderPipelineReflection **, NSError **) NS_RETURNS_RETAINED;

static id AoeNewTextureWithDescriptor(id<MTLDevice> device, SEL sel, MTLTextureDescriptor *desc) NS_RETURNS_RETAINED;
static id AoeNewTextureWithDescriptor(id<MTLDevice> device, SEL sel, MTLTextureDescriptor *desc) {
    // Ultra-fast path: 99.9% of allocations are standard formats & shared/private storage.
    BOOL isManaged = (desc.storageMode == (MTLStorageMode)1);
    BOOL isAlphaRT = (desc.pixelFormat == MTLPixelFormatA8Unorm && (desc.usage & MTLTextureUsageRenderTarget));
    if (!isManaged && !isAlphaRT) {
        return ((AoeTexAllocFn)AoeOrigNewTexture)(device, sel, desc);
    }
    if (!AoeCallerInAppBundle(__builtin_return_address(0))) {
        return ((AoeTexAllocFn)AoeOrigNewTexture)(device, sel, desc);
    }
    if (isAlphaRT) {
        MTLTextureDescriptor *actual = [desc copy];
        actual.pixelFormat = MTLPixelFormatRGBA8Unorm;
        actual.usage |= MTLTextureUsagePixelFormatView;
        if (actual.storageMode == (MTLStorageMode)1) actual.storageMode = MTLStorageModeShared;
        id<MTLTexture> backing = ((AoeTexAllocFn)AoeOrigNewTexture)(device, sel, actual);
        if (!backing) return nil;
        id<MTLTexture> sampled = [backing newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                            textureType:desc.textureType
                                                                 levels:NSMakeRange(0, desc.mipmapLevelCount)
                                                                 slices:NSMakeRange(0, desc.arrayLength)
                                                                swizzle:MTLTextureSwizzleChannelsMake(
                                                                    MTLTextureSwizzleZero,
                                                                    MTLTextureSwizzleZero,
                                                                    MTLTextureSwizzleZero,
                                                                    MTLTextureSwizzleAlpha)];
        if (!sampled) return nil;
        AoeAlphaTextureProxy *proxy = [AoeAlphaTextureProxy alloc];
        proxy.backing = backing;
        proxy.sampled = sampled;
        return (id)proxy;
    }
    // Managed -> Shared on Apple Silicon unified memory.
    MTLTextureDescriptor *shared = [desc copy];
    shared.storageMode = MTLStorageModeShared;
    return ((AoeTexAllocFn)AoeOrigNewTexture)(device, sel, shared);
}

static MTLRenderPipelineDescriptor *AoeAdaptPipeline(MTLRenderPipelineDescriptor *input) {
    MTLRenderPipelineDescriptor *out = input;
    for (NSUInteger i = 0; i < 8; i++) {
        if (input.colorAttachments[i].pixelFormat == MTLPixelFormatA8Unorm) {
            if (out == input) out = [input copy];
            out.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA8Unorm;
        }
    }
    return out;
}

static id AoeNewPipeline(id device, SEL sel, MTLRenderPipelineDescriptor *desc, NSError **err) NS_RETURNS_RETAINED;
static id AoeNewPipeline(id device, SEL sel, MTLRenderPipelineDescriptor *desc, NSError **err) {
    MTLRenderPipelineDescriptor *adapted = AoeAdaptPipeline(desc);
    if (adapted != desc && !AoeCallerInAppBundle(__builtin_return_address(0))) adapted = desc;
    return ((AoePipeFn)AoeOrigNewPipeline)(device, sel, adapted, err);
}

static id AoeNewPipelineOpts(id device, SEL sel, MTLRenderPipelineDescriptor *desc, MTLPipelineOption opts,
                             MTLRenderPipelineReflection **refl, NSError **err) NS_RETURNS_RETAINED;
static id AoeNewPipelineOpts(id device, SEL sel, MTLRenderPipelineDescriptor *desc, MTLPipelineOption opts,
                             MTLRenderPipelineReflection **refl, NSError **err) {
    MTLRenderPipelineDescriptor *adapted = AoeAdaptPipeline(desc);
    if (adapted != desc && !AoeCallerInAppBundle(__builtin_return_address(0))) adapted = desc;
    return ((AoePipeOptsFn)AoeOrigNewPipelineOpts)(device, sel, adapted, opts, refl, err);
}

// --- 4. macOS-Only MTLDevice Topology Selectors ---

static NSUInteger AoeDeviceLocation(id d, SEL s) { (void)d; (void)s; return NSUIntegerMax; }
static NSUInteger AoeDeviceLocationNum(id d, SEL s) { (void)d; (void)s; return NSUIntegerMax; }
static uint64_t AoeDeviceTransferRate(id d, SEL s) { (void)d; (void)s; return 0; }
static void AoeSetMaxComp(id d, SEL s, BOOL v) { (void)d; (void)s; (void)v; }
static BOOL AoeGetMaxComp(id d, SEL s) { (void)d; (void)s; return NO; }
static BOOL AoeBuiltInNo(id d, SEL s) { (void)d; (void)s; return NO; }
static uint64_t AoePeerGroupID(id d, SEL s) { (void)d; (void)s; return 0; }
static uint32_t AoePeerVal(id d, SEL s) { (void)d; (void)s; return 0; }

static void AoeInstallMetalAdapters(id<MTLDevice> device) {
    if (!device) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AoeAlphaProxyClass = AoeAlphaTextureProxy.class;
        Class cls = object_getClass(device);

        Method mTex = class_getInstanceMethod(cls, @selector(newTextureWithDescriptor:));
        if (mTex) {
            AoeOrigNewTexture = method_getImplementation(mTex);
            class_replaceMethod(cls, @selector(newTextureWithDescriptor:),
                                (IMP)AoeNewTextureWithDescriptor, method_getTypeEncoding(mTex));
        }
        Method mPipe = class_getInstanceMethod(cls, @selector(newRenderPipelineStateWithDescriptor:error:));
        if (mPipe) {
            AoeOrigNewPipeline = method_getImplementation(mPipe);
            class_replaceMethod(cls, @selector(newRenderPipelineStateWithDescriptor:error:),
                                (IMP)AoeNewPipeline, method_getTypeEncoding(mPipe));
        }
        Method mPipeOpts = class_getInstanceMethod(cls, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:));
        if (mPipeOpts) {
            AoeOrigNewPipelineOpts = method_getImplementation(mPipeOpts);
            class_replaceMethod(cls, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:),
                                (IMP)AoeNewPipelineOpts, method_getTypeEncoding(mPipeOpts));
        }

        struct { const char *name; IMP imp; const char *types; } extras[] = {
            {"location", (IMP)AoeDeviceLocation, "Q@:"},
            {"locationNumber", (IMP)AoeDeviceLocationNum, "Q@:"},
            {"maxTransferRate", (IMP)AoeDeviceTransferRate, "Q@:"},
            {"setShouldMaximizeConcurrentCompilation:", (IMP)AoeSetMaxComp, "v@:B"},
            {"shouldMaximizeConcurrentCompilation", (IMP)AoeGetMaxComp, "B@:"},
            {"isRemovable", (IMP)AoeBuiltInNo, "B@:"},
            {"isLowPower", (IMP)AoeBuiltInNo, "B@:"},
            {"isHeadless", (IMP)AoeBuiltInNo, "B@:"},
            {"isDepth24Stencil8PixelFormatSupported", (IMP)AoeBuiltInNo, "B@:"},
            {"peerGroupID", (IMP)AoePeerGroupID, "Q@:"},
            {"peerIndex", (IMP)AoePeerVal, "I@:"},
            {"peerCount", (IMP)AoePeerVal, "I@:"},
        };
        for (unsigned i = 0; i < sizeof(extras) / sizeof(extras[0]); i++) {
            SEL sel = sel_registerName(extras[i].name);
            if (!class_getInstanceMethod(cls, sel)) {
                class_addMethod(cls, sel, extras[i].imp, extras[i].types);
            }
        }
        AoePatchEncoderClasses(device);
        BOOL bcSupported = NO;
        if (@available(iOS 16.4, *)) { bcSupported = device.supportsBCTextureCompression; }
        AOE_LOG("Metal hardware adapter installed on %s (unified=%d, bc=%d)",
                device.name.UTF8String, device.hasUnifiedMemory, bcSupported);
    });
}

__attribute__((constructor))
static void AoeEarlyMetalInit(void) {
    @autoreleasepool {
        AoeInstallMetalAdapters(MTLCreateSystemDefaultDevice());
    }
}

typedef void (^AoeMetalDeviceHandler)(id<MTLDevice>, NSString *);
@interface AoeMetalObserverToken : NSObject
@property(nonatomic, copy) AoeMetalDeviceHandler handler;
@end
@implementation AoeMetalObserverToken @end

NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id<NSObject> __strong *observer,
                                                      AoeMetalDeviceHandler handler) NS_RETURNS_RETAINED;
NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id<NSObject> __strong *observer,
                                                      AoeMetalDeviceHandler handler) {
    NSArray<id<MTLDevice>> *devices = nil;
    if (@available(iOS 18.0, *)) {
        devices = MTLCopyAllDevices();
    } else {
        id<MTLDevice> def = MTLCreateSystemDefaultDevice();
        devices = def ? @[def] : @[];
    }
    for (id<MTLDevice> d in devices) AoeInstallMetalAdapters(d);
    if (observer) {
        AoeMetalObserverToken *tok = [AoeMetalObserverToken new];
        tok.handler = handler;
        *observer = tok;
    }
    return devices;
}

void MTLRemoveDeviceObserver(id<NSObject> observer) {
    if ([observer isKindOfClass:AoeMetalObserverToken.class]) {
        ((AoeMetalObserverToken *)observer).handler = nil;
    }
}
