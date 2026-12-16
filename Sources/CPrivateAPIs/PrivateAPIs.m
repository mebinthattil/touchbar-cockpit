#import "PrivateAPIs.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#import <libproc.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <mach/mach_time.h>
#import <os/lock.h>

// ============================================================================
// MARK: - DFRFoundation (System-Modal Touch Bar)
// ============================================================================

typedef void (*DFRSystemModalShowsCloseBoxFn)(BOOL);

static void *DFRHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
    });
    return handle;
}

void TBConfigureSystemModal(BOOL showCloseBox) {
    void *h = DFRHandle();
    if (!h) return;
    DFRSystemModalShowsCloseBoxFn fn = (DFRSystemModalShowsCloseBoxFn)dlsym(h, "DFRSystemModalShowsCloseBoxWhenFrontMost");
    if (fn) {
        fn(showCloseBox);
    }
}

void TBPresentSystemModalTouchBar(NSTouchBar *touchBar, NSString *identifier) {
    // Ensure DFRFoundation is loaded
    DFRHandle();
    SEL selPlacement = NSSelectorFromString(@"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:");
    SEL selBasic = NSSelectorFromString(@"presentSystemModalTouchBar:systemTrayItemIdentifier:");
    if ([NSTouchBar respondsToSelector:selPlacement]) {
        ((void (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
            [NSTouchBar class], selPlacement, touchBar, 1, identifier
        );
    } else if ([NSTouchBar respondsToSelector:selBasic]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            [NSTouchBar class], selBasic, touchBar, identifier
        );
    }
}

void TBDismissSystemModalTouchBar(NSTouchBar *touchBar) {
    SEL sel = NSSelectorFromString(@"dismissSystemModalTouchBar:");
    if ([NSTouchBar respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)([NSTouchBar class], sel, touchBar);
    }
}

// ============================================================================
// MARK: - Display Brightness (DisplayServices)
// ============================================================================

typedef int (*DSGetBrightnessFn)(uint32_t display, float *brightness);
typedef int (*DSSetBrightnessFn)(uint32_t display, float brightness);

static DSGetBrightnessFn TBDisplayGetBrightnessFn(void) {
    static DSGetBrightnessFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        if (h) fn = (DSGetBrightnessFn)dlsym(h, "DisplayServicesGetBrightness");
    });
    return fn;
}

static DSSetBrightnessFn TBDisplaySetBrightnessFn(void) {
    static DSSetBrightnessFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        if (h) fn = (DSSetBrightnessFn)dlsym(h, "DisplayServicesSetBrightness");
    });
    return fn;
}

static CGDirectDisplayID TBFindBuiltinDisplay(void) {
    static CGDirectDisplayID cachedBuiltin = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGDirectDisplayID displays[16];
        uint32_t count = 0;
        if (CGGetOnlineDisplayList(16, displays, &count) == kCGErrorSuccess && count > 0) {
            for (uint32_t i = 0; i < count; i++) {
                if (CGDisplayIsBuiltin(displays[i])) {
                    cachedBuiltin = displays[i];
                    break;
                }
            }
        }
    });
    return cachedBuiltin != 0 ? cachedBuiltin : CGMainDisplayID();
}

BOOL TBGetDisplayBrightness(float *outBrightness) {
    if (!outBrightness) return NO;
    DSGetBrightnessFn fn = TBDisplayGetBrightnessFn();
    if (!fn) return NO;
    return fn(TBFindBuiltinDisplay(), outBrightness) == 0;
}

BOOL TBSetDisplayBrightness(float brightness) {
    DSSetBrightnessFn fn = TBDisplaySetBrightnessFn();
    if (!fn) return NO;
    float clamped = fmaxf(0.0f, fminf(1.0f, brightness));
    return fn(TBFindBuiltinDisplay(), clamped) == 0;
}

// ============================================================================
// MARK: - Keyboard Backlight (CoreBrightness)
// ============================================================================

static id TBKeyboardClient(void) {
    static id client = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
        Class cls = NSClassFromString(@"KeyboardBrightnessClient");
        if (cls) {
            client = [[cls alloc] init];
        }
    });
    return client;
}

float TBGetKeyboardBrightness(void) {
    id client = TBKeyboardClient();
    if (!client) return 0.0f;
    static SEL sel = NULL;
    static BOOL responds = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sel = NSSelectorFromString(@"brightnessForKeyboard:");
        responds = [client respondsToSelector:sel];
    });
    if (responds) {
        return ((float (*)(id, SEL, uint64_t))objc_msgSend)(client, sel, 1);
    }
    return 0.0f;
}

void TBSetKeyboardBrightness(float brightness) {
    id client = TBKeyboardClient();
    if (!client) return;
    float clamped = fmaxf(0.0f, fminf(1.0f, brightness));
    static SEL sel = NULL;
    static BOOL responds = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sel = NSSelectorFromString(@"setBrightness:forKeyboard:");
        responds = [client respondsToSelector:sel];
    });
    if (responds) {
        ((BOOL (*)(id, SEL, float, uint64_t))objc_msgSend)(client, sel, clamped, 1);
    }
}

void TBStepKeyboardBrightness(float delta) {
    float cur = TBGetKeyboardBrightness();
    TBSetKeyboardBrightness(cur + delta);
}

// ============================================================================
// MARK: - Media Keys & System Actions
// ============================================================================

void TBPostMediaKey(int32_t keyType) {
    TBPostAuxKey(keyType, NO);
}

void TBPostAuxKey(int32_t keyType, BOOL fineStep) {
    void (^post)(BOOL) = ^(BOOL down) {
        NSEventModifierFlags mods = (NSEventModifierFlags)(down ? 0xa00 : 0xb00);
        if (fineStep) {
            mods |= (NSEventModifierFlagOption | NSEventModifierFlagShift);
        }
        NSInteger data1 = ((NSInteger)keyType << 16) | ((down ? 0xa : 0xb) << 8);
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeSystemDefined
                                         location:NSZeroPoint
                                    modifierFlags:mods
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:8
                                            data1:data1
                                            data2:-1];
        CGEventRef cgEv = [ev CGEvent];
        if (cgEv) {
            if (fineStep) {
                CGEventSetFlags(cgEv, kCGEventFlagMaskAlternate | kCGEventFlagMaskShift);
            }
            CGEventPost(kCGHIDEventTap, cgEv);
        }
    };
    post(YES);
    post(NO);
}

BOOL TBMediaRemoteSkip(double deltaSeconds) {
    typedef BOOL (*MRSendCommandFn)(uint32_t command, CFDictionaryRef options);
    static MRSendCommandFn sendCmd = NULL;
    static CFStringRef skipIntervalKey = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (h) {
            sendCmd = (MRSendCommandFn)dlsym(h, "MRMediaRemoteSendCommand");
            CFStringRef *keyPtr = (CFStringRef *)dlsym(h, "kMRMediaRemoteOptionSkipInterval");
            if (keyPtr) {
                skipIntervalKey = *keyPtr;
            }
        }
    });
    if (!sendCmd) return NO;
    // kMRSkipForward = 17, kMRSkipBackward = 18
    uint32_t cmd = (deltaSeconds >= 0) ? 17 : 18;
    NSString *key = skipIntervalKey ? (__bridge NSString *)skipIntervalKey : @"kMRMediaRemoteOptionSkipInterval";
    NSDictionary *opts = @{ key: @(fabs(deltaSeconds)) };
    return sendCmd(cmd, (__bridge CFDictionaryRef)opts);
}

void TBPostKeyCode(uint16_t keyCode) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keyCode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keyCode, false);
    if (down) {
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);
    }
    if (up) {
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
    }
}

BOOL TBIsAccessibilityTrusted(BOOL prompt) {
    if (prompt) {
        NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    }
    return AXIsProcessTrusted();
}

void TBLockScreenImmediate(void) {
    static void (*lockFn)(void) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY);
        if (h) {
            lockFn = (void (*)(void))dlsym(h, "SACLockScreenImmediate");
        }
    });
    if (lockFn) {
        lockFn();
    }
}

void TBTriggerSiri(void) {
    NSURL *siriURL = [NSURL fileURLWithPath:@"/System/Applications/Siri.app"];
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:siriURL
                                          configuration:[NSWorkspaceOpenConfiguration configuration]
                                      completionHandler:nil];
}

void TBTriggerScreenshotUI(void) {
    NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Screenshot.app"];
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                          configuration:[NSWorkspaceOpenConfiguration configuration]
                                      completionHandler:nil];
}

// ============================================================================
// MARK: - Native macOS On-Screen Display (OSD.framework)
// ============================================================================

typedef void (*OSDShowImageFn)(id, SEL, int64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, BOOL);

static id TBOSDSharedManager(void) {
    static id manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_LAZY);
        Class cls = NSClassFromString(@"OSDManager");
        SEL sharedSel = NSSelectorFromString(@"sharedManager");
        if (cls && [cls respondsToSelector:sharedSel]) {
            manager = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
        }
    });
    return manager;
}

static void TBShowOSDInternal(int64_t imageID, float value01, BOOL forceShow) {
    id mgr = TBOSDSharedManager();
    if (!mgr) return;

    const uint32_t totalChiclets = 64;
    float clamped = fmaxf(0.0f, fminf(1.0f, value01));
    uint32_t filled = (uint32_t)lroundf(clamped * (float)totalChiclets);

    // Avoid flooding OSDUIHelper XPC when sliding across identical sub-steps
    static int64_t lastImage = -1;
    static uint32_t lastFilled = UINT32_MAX;
    static CFAbsoluteTime lastTime = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!forceShow && imageID == lastImage && filled == lastFilled && (now - lastTime) < 0.25) {
        return;
    }
    lastImage = imageID;
    lastFilled = filled;
    lastTime = now;

    static SEL sel = NULL;
    static BOOL responds = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sel = NSSelectorFromString(@"showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:");
        responds = [mgr respondsToSelector:sel];
    });
    if (responds) {
        uint32_t displayID = (uint32_t)CGMainDisplayID();
        ((OSDShowImageFn)objc_msgSend)(mgr, sel, imageID, displayID, 0x1f4, 1000, filled, totalChiclets, NO);
    }
}

void TBShowVolumeOSD(float volume, BOOL muted) {
    // 3 = Volume speaker, 4 = Mute speaker slash
    if (muted || volume <= 0.004f) {
        TBShowOSDInternal(4, 0.0f, YES);
    } else {
        TBShowOSDInternal(3, volume, NO);
    }
}

void TBShowBrightnessOSD(float brightness) {
    // 1 = Display Brightness sun
    TBShowOSDInternal(1, brightness, NO);
}

void TBShowKeyboardBrightnessOSD(float brightness) {
    // 11 = Keyboard Brightness, 12 = Keyboard Brightness Off
    if (brightness <= 0.004f) {
        TBShowOSDInternal(12, 0.0f, YES);
    } else {
        TBShowOSDInternal(11, brightness, NO);
    }
}

// ============================================================================
// MARK: - Apple Silicon Thermal Sensors (IOHIDEventSystemClient)
// ============================================================================

typedef CFTypeRef TBIOHIDEventRef;

extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
extern CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
extern CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef property);
extern TBIOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timestamp);
extern double IOHIDEventGetFloatValue(TBIOHIDEventRef event, int32_t field);

#define kIOHIDEventTypeTemperature 15
#define kIOHIDEventFieldTemperatureLevel (kIOHIDEventTypeTemperature << 16)

void TBAtomicStoreInt32(int32_t *ptr, int32_t value) {
    __atomic_store_n(ptr, value, __ATOMIC_RELEASE);
}

int32_t TBAtomicLoadInt32(const int32_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}

typedef enum {
    TBThermalClusterSoC = 0,
    TBThermalClusterPCore = 1,
    TBThermalClusterECore = 2
} TBThermalCluster;

static CFArrayRef TBSoCThermalServices(int **outClusters) {
    static IOHIDEventSystemClientRef client = NULL;
    static CFMutableArrayRef matchedServices = NULL;
    static int *clusters = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
        if (!client) return;
        NSDictionary *matching = @{
            @"PrimaryUsagePage": @(0xff00),
            @"PrimaryUsage": @(5)
        };
        IOHIDEventSystemClientSetMatching(client, (__bridge CFDictionaryRef)matching);
        CFArrayRef all = IOHIDEventSystemClientCopyServices(client);
        if (!all) return;

        matchedServices = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        CFIndex n = CFArrayGetCount(all);
        clusters = (int *)calloc((size_t)(n > 0 ? n : 1), sizeof(int));
        CFIndex matchedIdx = 0;
        for (CFIndex i = 0; i < n; i++) {
            IOHIDServiceClientRef svc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(all, i);
            CFStringRef name = (CFStringRef)IOHIDServiceClientCopyProperty(svc, CFSTR("Product"));
            if (!name) continue;
            NSString *nsName = (__bridge_transfer NSString *)name;
            if ([nsName hasPrefix:@"pACC MTR Temp"]) {
                CFArrayAppendValue(matchedServices, svc);
                clusters[matchedIdx++] = TBThermalClusterPCore;
            } else if ([nsName hasPrefix:@"eACC MTR Temp"]) {
                CFArrayAppendValue(matchedServices, svc);
                clusters[matchedIdx++] = TBThermalClusterECore;
            } else if ([nsName hasPrefix:@"PMU tdie"] || [nsName hasPrefix:@"SOC MTR Temp"]) {
                CFArrayAppendValue(matchedServices, svc);
                clusters[matchedIdx++] = TBThermalClusterSoC;
            }
        }
        CFRelease(all);
    });
    if (outClusters) *outClusters = clusters;
    return matchedServices;
}

TBThermalInfo TBReadThermalInfo(void) {
    TBThermalInfo info = { -1.0, -1.0, -1.0, -1.0, -1.0 };
    int *clusters = NULL;
    CFArrayRef services = TBSoCThermalServices(&clusters);
    if (!services) return info;

    double sum = 0.0;
    int count = 0;
    double peak = 0.0;
    double pSum = 0.0, eSum = 0.0, sSum = 0.0;
    int pCnt = 0, eCnt = 0, sCnt = 0;

    CFIndex n = CFArrayGetCount(services);
    for (CFIndex i = 0; i < n; i++) {
        IOHIDServiceClientRef svc = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, i);
        TBIOHIDEventRef ev = IOHIDServiceClientCopyEvent(svc, kIOHIDEventTypeTemperature, 0, 0);
        if (ev) {
            double temp = IOHIDEventGetFloatValue(ev, kIOHIDEventFieldTemperatureLevel);
            CFRelease(ev);
            if (temp > 10.0 && temp < 125.0) {
                sum += temp;
                count++;
                if (temp > peak) peak = temp;
                if (clusters) {
                    switch (clusters[i]) {
                        case TBThermalClusterPCore: pSum += temp; pCnt++; break;
                        case TBThermalClusterECore: eSum += temp; eCnt++; break;
                        default: sSum += temp; sCnt++; break;
                    }
                }
            }
        }
    }

    if (count > 0) {
        info.avgTempC = sum / (double)count;
        info.peakTempC = peak;
    }
    if (pCnt > 0) info.pCoreTempC = pSum / (double)pCnt;
    if (eCnt > 0) info.eCoreTempC = eSum / (double)eCnt;
    if (sCnt > 0) info.socClusterTempC = sSum / (double)sCnt;
    return info;
}

// ============================================================================
// MARK: - AppleSMC Fan Telemetry
// ============================================================================

#define KERNEL_INDEX_SMC 2
#define SMC_CMD_READ_BYTES 5
#define SMC_CMD_READ_KEYINFO 9

typedef struct {
    char major;
    char minor;
    char build;
    char reserved[1];
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    char dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
    uint32_t key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    char result;
    char status;
    char data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData_t;

static uint32_t FourCC(const char *str) {
    return ((uint32_t)(uint8_t)str[0] << 24) |
           ((uint32_t)(uint8_t)str[1] << 16) |
           ((uint32_t)(uint8_t)str[2] << 8)  |
           ((uint32_t)(uint8_t)str[3]);
}

static io_connect_t TBSMCConnection(void) {
    static io_connect_t conn = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (svc != 0) {
            if (IOServiceOpen(svc, mach_task_self_, 0, &conn) != KERN_SUCCESS) {
                conn = 0;
            }
            IOObjectRelease(svc);
        }
    });
    return conn;
}

typedef struct {
    uint32_t key;
    uint32_t dataSize;
    uint32_t dataType;
} TBSMCKeyCacheEntry;

static BOOL TBSMCReadKey(io_connect_t conn, const char *keyStr, SMCKeyData_t *outData) {
    static TBSMCKeyCacheEntry cache[24];
    static int cacheCount = 0;

    uint32_t key = FourCC(keyStr);
    uint32_t cachedSize = 0;
    uint32_t cachedType = 0;
    BOOL found = NO;

    for (int i = 0; i < cacheCount; i++) {
        if (cache[i].key == key) {
            cachedSize = cache[i].dataSize;
            cachedType = cache[i].dataType;
            found = YES;
            break;
        }
    }

    SMCKeyData_t input;
    memset(&input, 0, sizeof(input));
    memset(outData, 0, sizeof(*outData));
    input.key = key;

    if (!found) {
        input.data8 = SMC_CMD_READ_KEYINFO;
        size_t outSize = sizeof(SMCKeyData_t);
        kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, &input, sizeof(input), outData, &outSize);
        if (kr != KERN_SUCCESS || outData->keyInfo.dataSize == 0) {
            // Negative-cache missing keys (e.g. fanless MacBook Air F0Ac) so we don't repeat failed SMC traps!
            if (cacheCount < 24) {
                cache[cacheCount++] = (TBSMCKeyCacheEntry){ key, 0, 0 };
            }
            return NO;
        }
        cachedSize = outData->keyInfo.dataSize;
        cachedType = outData->keyInfo.dataType;
        if (cacheCount < 24) {
            cache[cacheCount++] = (TBSMCKeyCacheEntry){ key, cachedSize, cachedType };
        }
    } else if (cachedSize == 0) {
        return NO;
    }

    input.keyInfo.dataSize = cachedSize;
    input.data8 = SMC_CMD_READ_BYTES;

    memset(outData, 0, sizeof(*outData));
    size_t outSize = sizeof(SMCKeyData_t);
    kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, &input, sizeof(input), outData, &outSize);
    outData->keyInfo.dataSize = cachedSize;
    outData->keyInfo.dataType = cachedType;
    return kr == KERN_SUCCESS;
}

static double TBSMCDecodeNumber(const SMCKeyData_t *d) {
    uint32_t dt = d->keyInfo.dataType;
    // 'flt ' (Apple Silicon SMC fan values are IEEE 754 float32 little-endian!)
    if (dt == FourCC("flt ") && d->keyInfo.dataSize == 4) {
        float val = 0;
        memcpy(&val, d->bytes, 4);
        return (double)val;
    }
    // 'fpe2' (legacy big-endian fixed-point 14.2)
    if (dt == FourCC("fpe2") && d->keyInfo.dataSize == 2) {
        uint16_t raw = ((uint16_t)d->bytes[0] << 8) | d->bytes[1];
        return (double)raw / 4.0;
    }
    // 'ui8 '
    if (dt == FourCC("ui8 ") && d->keyInfo.dataSize == 1) {
        return (double)d->bytes[0];
    }
    return -1.0;
}

TBFanInfo TBReadFanInfo(void) {
    TBFanInfo info;
    memset(&info, 0, sizeof(info));
    io_connect_t conn = TBSMCConnection();
    if (conn == 0) return info;

    // Cache fixed hardware fan bounds once (cuts 8 SMC syscalls down to 1!)
    static int32_t cachedFanCount = 0;
    static double cachedMinRPM = 0.0;
    static double cachedMaxRPM = 7200.0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SMCKeyData_t d;
        if (TBSMCReadKey(conn, "FNum", &d)) cachedFanCount = (int32_t)TBSMCDecodeNumber(&d);
        if (TBSMCReadKey(conn, "F0Mn", &d)) cachedMinRPM = TBSMCDecodeNumber(&d);
        if (TBSMCReadKey(conn, "F0Mx", &d)) {
            double mx = TBSMCDecodeNumber(&d);
            if (mx > 0) cachedMaxRPM = mx;
        }
    });

    info.fanCount = cachedFanCount;
    info.minRPM = cachedMinRPM;
    info.maxRPM = cachedMaxRPM;

    SMCKeyData_t d;
    if (TBSMCReadKey(conn, "F0Ac", &d)) {
        double rpm = TBSMCDecodeNumber(&d);
        if (rpm >= 0.0) {
            info.available = YES;
            info.currentRPM = rpm;
        }
    }
    return info;
}

TBFanControlState TBReadFanControlState(void) {
    TBFanControlState st;
    memset(&st, 0, sizeof(st));
    TBFanInfo base = TBReadFanInfo();
    st.available = base.available;
    st.actualRPM = base.currentRPM;
    st.minRPM = base.minRPM;
    st.maxRPM = base.maxRPM;
    if (!base.available) return st;

    io_connect_t conn = TBSMCConnection();
    if (conn == 0) return st;

    SMCKeyData_t d;
    if (TBSMCReadKey(conn, "F0Md", &d)) {
        st.isManual = (TBSMCDecodeNumber(&d) >= 0.5);
    } else if (TBSMCReadKey(conn, "FS! ", &d) && d.keyInfo.dataSize == 2) {
        uint16_t mask = ((uint16_t)d.bytes[0] << 8) | d.bytes[1];
        st.isManual = (mask & 1u) != 0;
    }
    if (TBSMCReadKey(conn, "F0Tg", &d)) {
        double tg = TBSMCDecodeNumber(&d);
        if (tg >= 0.0) st.targetRPM = tg;
    }
    return st;
}

TBSMCPowerInfo TBReadSMCPowerInfo(void) {
    TBSMCPowerInfo info;
    memset(&info, 0, sizeof(info));
    io_connect_t conn = TBSMCConnection();
    if (conn == 0) return info;

    SMCKeyData_t d;
    if (TBSMCReadKey(conn, "PSTR", &d)) {
        double v = TBSMCDecodeNumber(&d);
        if (v >= 0.0 && v < 300.0) {
            info.hasSystemTotal = YES;
            info.systemTotalWatts = v;
        }
    }
    if (TBSMCReadKey(conn, "PDTR", &d)) {
        double v = TBSMCDecodeNumber(&d);
        if (v >= 0.0 && v < 300.0) {
            info.hasDCIn = YES;
            info.dcInWatts = v;
        }
    }
    if (TBSMCReadKey(conn, "PPBR", &d)) {
        double v = TBSMCDecodeNumber(&d);
        if (v > -200.0 && v < 200.0) {
            info.hasBatteryPower = YES;
            info.batteryPowerWatts = v;
        }
    }
    return info;
}

// ============================================================================
// MARK: - Zero-Fork Native Process Inspection (libproc + KERN_PROCARGS2)
// ============================================================================

static int TBMaxArgMax(void) {
    static int argmax = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int mib[2] = { CTL_KERN, KERN_ARGMAX };
        size_t sz = sizeof(argmax);
        if (sysctl(mib, 2, &argmax, &sz, NULL, 0) != 0 || argmax <= 0) {
            argmax = 65536;
        }
        if (argmax > 262144) argmax = 262144;
    });
    return argmax;
}

NSArray<NSString *> *TBListInteractiveTTYCommandLines(void) {
    NSMutableArray<NSString *> *results = [NSMutableArray array];

    // Single KERN_PROC_ALL sysctl replaces 600+ per-PID proc_pidinfo syscalls!
    int procMib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
    size_t bufLen = 0;
    if (sysctl(procMib, 3, NULL, &bufLen, NULL, 0) != 0 || bufLen == 0) {
        return results;
    }
    bufLen += sizeof(struct kinfo_proc) * 32;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(bufLen);
    if (!procs) return results;

    if (sysctl(procMib, 3, procs, &bufLen, NULL, 0) != 0) {
        free(procs);
        return results;
    }
    size_t procCount = bufLen / sizeof(struct kinfo_proc);

    // Reuse a single persistent arg buffer across polls (eliminates 256 KB malloc/free churn every 4s)
    static os_unfair_lock argLock = OS_UNFAIR_LOCK_INIT;
    static char *sharedArgBuf = NULL;
    static int sharedArgBufLen = 0;
    os_unfair_lock_lock(&argLock);
    if (!sharedArgBuf) {
        sharedArgBufLen = TBMaxArgMax();
        sharedArgBuf = (char *)malloc((size_t)sharedArgBufLen);
    }
    if (!sharedArgBuf) {
        os_unfair_lock_unlock(&argLock);
        free(procs);
        return results;
    }

    for (size_t i = 0; i < procCount; i++) {
        dev_t tdev = procs[i].kp_eproc.e_tdev;
        // Require an attached controlling TTY (excludes detached daemons whose e_tdev == -1 / 0)
        if (tdev == (dev_t)-1 || tdev == 0) continue;

        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 0) continue;

        int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
        size_t size = (size_t)sharedArgBufLen;
        if (sysctl(mib, 3, sharedArgBuf, &size, NULL, 0) != 0 || size < sizeof(int)) {
            continue;
        }

        int argc = 0;
        memcpy(&argc, sharedArgBuf, sizeof(int));
        if (argc <= 0 || argc > 64) argc = 16;

        char *p = sharedArgBuf + sizeof(int);
        char *end = sharedArgBuf + size;

        // Skip exec_path (NUL-terminated) and trailing NUL padding
        while (p < end && *p != '\0') p++;
        while (p < end && *p == '\0') p++;

        NSMutableString *cmdLine = [NSMutableString string];
        int parsedArgs = 0;
        while (p < end && parsedArgs < argc && parsedArgs < 12) {
            size_t len = strnlen(p, (size_t)(end - p));
            if (len > 0) {
                NSString *arg = [[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding];
                if (arg.length > 0) {
                    if (cmdLine.length > 0) [cmdLine appendString:@" "];
                    [cmdLine appendString:arg];
                }
                parsedArgs++;
            }
            p += len + 1;
            if (cmdLine.length > 512) break;
        }

        if (cmdLine.length > 0) {
            [results addObject:cmdLine];
        }
    }

    os_unfair_lock_unlock(&argLock);
    free(procs);
    return results;
}

int32_t TBReadProcessSnapshotsRaw(TBProcessSnapshot *outBuffer, int32_t maxCount) {
    if (!outBuffer || maxCount <= 0) return 0;

    static double machToNs = 1.0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info_data_t tb;
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.denom > 0) {
            machToNs = (double)tb.numer / (double)tb.denom;
        }
    });

    int estimated = proc_listallpids(NULL, 0);
    if (estimated <= 0) return 0;

    int capacity = estimated + 64;
    pid_t *pids = (pid_t *)malloc(sizeof(pid_t) * (size_t)capacity);
    if (!pids) return 0;

    int count = proc_listallpids(pids, (int)(sizeof(pid_t) * (size_t)capacity));
    if (count <= 0) {
        free(pids);
        return 0;
    }

    int32_t written = 0;
    for (int i = 0; i < count && written < maxCount; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;

        struct proc_taskallinfo info;
        int ret = proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, (int)sizeof(info));
        if (ret != (int)sizeof(info)) continue;

        const char *rawName = info.pbsd.pbi_name[0] ? info.pbsd.pbi_name : info.pbsd.pbi_comm;
        if (!rawName || rawName[0] == '\0') continue;

        TBProcessSnapshot *slot = &outBuffer[written++];
        slot->pid = pid;
        slot->rssBytes = info.ptinfo.pti_resident_size;
        uint64_t totalTicks = info.ptinfo.pti_total_user + info.ptinfo.pti_total_system;
        slot->cpuNs = (uint64_t)((double)totalTicks * machToNs);
        strlcpy(slot->name, rawName, sizeof(slot->name));
    }

    free(pids);
    return written;
}

BOOL TBStatFileMeta(const char *path, double *outMtime, uint64_t *outSize) {
    if (!path) return NO;
    struct stat st;
    if (stat(path, &st) != 0) return NO;
    if (outMtime) {
        *outMtime = (double)st.st_mtimespec.tv_sec + (double)st.st_mtimespec.tv_nsec * 1e-9;
    }
    if (outSize) {
        *outSize = st.st_size > 0 ? (uint64_t)st.st_size : 0;
    }
    return YES;
}
