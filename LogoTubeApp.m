/*
 * LogoTubeApp.m
 * 老灯管 Logo (LogoTube.app) — Native macOS Cocoa App
 * - Real-time hardware PWM control of MacBook Pro (PROLED XDR) glowing Apple Logo
 * - Synchronized CoreAudio 50Hz ballast hum & starter arc-strike DSP synthesis
 * - Built-in Apple Silicon SPU 100Hz lid 3-axis accelerometer physical slap detection!
 */

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDDevice.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <signal.h>
#import <stdatomic.h>

/* Audio DSP engine from fluorescent_audio.c */
extern int  audio_start(float volume);
extern void audio_set_volume(float volume);
extern void audio_set_lamp(float brightness, float buzz);
extern void audio_trigger_event(int event_type, float intensity);
extern void audio_stop(void);

enum {
    EVT_STARTER_CLICK = 1,
    EVT_ARC_STRIKE    = 2,
    EVT_COLD_SPARK    = 3,
    EVT_TREMOR_CRACK  = 4,
    EVT_SHUTOFF_POP   = 5,
    EVT_FIXTURE_SLAP  = 6,
};

typedef NS_ENUM(NSInteger, LampStyle) {
    LampStyleClassic = 0,
    LampStyleHorror  = 1,
    LampStyleSubtle  = 2,
    LampStyleShort   = 3,
};

typedef int (*DSGetBrightnessFn)(CGDirectDisplayID, float *);
typedef int (*DSSetBrightnessFn)(CGDirectDisplayID, float);

static const double kFltMax = 3.402823e38;

static double rand_unit(void) {
    return (double)arc4random() / (double)UINT32_MAX;
}

static double rand_range(double lo, double hi) {
    return lo + (hi - lo) * rand_unit();
}

static int rand_int(int lo, int hi) {
    if (hi <= lo) return lo;
    return lo + (int)arc4random_uniform((uint32_t)(hi - lo + 1));
}

/* =========================================================================
 * Built-in Apple Silicon SPU 100Hz Lid Accelerometer Physical Slap Sensor
 * ========================================================================= */
typedef void (^SlapCallback)(float strengthG);
typedef void (^TelemetryCallback)(float shockG, float lidTiltDeg);

@interface LidShockSensor : NSObject
@property (nonatomic, readonly) BOOL available;
@property (nonatomic, copy) SlapCallback onSlap;
@property (nonatomic, copy) TelemetryCallback onTelemetry;
- (void)setThresholdG:(float)thresholdG;
- (BOOL)start;
- (void)stop;
@end

@implementation LidShockSensor {
    _Atomic int _active;
    _Atomic float _thresholdG;
    pthread_t _thread;
    BOOL _hasThread;
    CFRunLoopRef _runLoop;
    pthread_mutex_t _rlLock;

    /* DSP shock filter state (accessed only on sensor thread) */
    BOOL _emaInit;
    int _warmup;
    double _emaX, _emaY, _emaZ;
    double _lastSlapTime;
    double _lastUiTime;
    double _peakShockWindow;
    uint8_t _reportBuf[64];
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    pthread_mutex_init(&_rlLock, NULL);
    atomic_store(&_active, 0);
    atomic_store(&_thresholdG, 0.18f);
    _available = [self probeSPUAccelAvailable];
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_mutex_destroy(&_rlLock);
}

- (void)setThresholdG:(float)thresholdG {
    atomic_store(&_thresholdG, thresholdG);
}

- (BOOL)probeSPUAccelAvailable {
    io_iterator_t it = 0;
    BOOL found = NO;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &it) == KERN_SUCCESS) {
        io_service_t svc;
        while ((svc = IOIteratorNext(it)) != 0) {
            CFTypeRef up = IORegistryEntryCreateCFProperty(svc, CFSTR("PrimaryUsagePage"), kCFAllocatorDefault, 0);
            CFTypeRef u  = IORegistryEntryCreateCFProperty(svc, CFSTR("PrimaryUsage"), kCFAllocatorDefault, 0);
            int upv = up ? [(__bridge NSNumber *)up intValue] : 0;
            int uv  = u  ? [(__bridge NSNumber *)u  intValue] : 0;
            if (up) CFRelease(up);
            if (u)  CFRelease(u);
            IOObjectRelease(svc);
            if (upv == 0xFF00 && uv == 3) {
                found = YES;
                break;
            }
        }
        IOObjectRelease(it);
    }
    return found;
}

static void wakeSPUAccelDriver(void) {
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it) != KERN_SUCCESS) {
        return;
    }
    io_service_t drv;
    while ((drv = IOIteratorNext(it)) != 0) {
        CFTypeRef prod = IORegistryEntrySearchCFProperty(
            drv, kIOServicePlane, CFSTR("Product"), kCFAllocatorDefault,
            kIORegistryIterateRecursively | kIORegistryIterateParents);
        if (prod) {
            if ([[(__bridge id)prod description] isEqualToString:@"accel"]) {
                int32_t one = 1, intervalUs = 10000; /* 100 Hz */
                CFNumberRef n1 = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &one);
                CFNumberRef ni = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &intervalUs);
                IORegistryEntrySetCFProperty(drv, CFSTR("SensorPropertyReportingState"), n1);
                IORegistryEntrySetCFProperty(drv, CFSTR("SensorPropertyPowerState"), n1);
                IORegistryEntrySetCFProperty(drv, CFSTR("ReportInterval"), ni);
                CFRelease(n1);
                CFRelease(ni);
            }
            CFRelease(prod);
        }
        IOObjectRelease(drv);
    }
    IOObjectRelease(it);
}

static io_service_t findSPUAccelService(void) {
    io_iterator_t it = 0;
    io_service_t match = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &it) == KERN_SUCCESS) {
        io_service_t svc;
        while ((svc = IOIteratorNext(it)) != 0) {
            CFTypeRef up = IORegistryEntryCreateCFProperty(svc, CFSTR("PrimaryUsagePage"), kCFAllocatorDefault, 0);
            CFTypeRef u  = IORegistryEntryCreateCFProperty(svc, CFSTR("PrimaryUsage"), kCFAllocatorDefault, 0);
            int upv = up ? [(__bridge NSNumber *)up intValue] : 0;
            int uv  = u  ? [(__bridge NSNumber *)u  intValue] : 0;
            if (up) CFRelease(up);
            if (u)  CFRelease(u);
            if (upv == 0xFF00 && uv == 3) {
                match = svc;
                break;
            }
            IOObjectRelease(svc);
        }
        IOObjectRelease(it);
    }
    return match;
}

static void accelReportCallback(
    void *ctx, IOReturn res, void *sender,
    IOHIDReportType type, uint32_t reportID, uint8_t *report, CFIndex len
) {
    (void)res; (void)sender; (void)type; (void)reportID;
    if (len < 18) return;
    LidShockSensor *self = (__bridge LidShockSensor *)ctx;
    if (!atomic_load(&self->_active)) return;

    int32_t rx = 0, ry = 0, rz = 0;
    memcpy(&rx, report + 6, 4);
    memcpy(&ry, report + 10, 4);
    memcpy(&rz, report + 14, 4);

    double gx = (double)rx / 65536.0;
    double gy = (double)ry / 65536.0;
    double gz = (double)rz / 65536.0;

    if (!self->_emaInit) {
        self->_emaX = gx;
        self->_emaY = gy;
        self->_emaZ = gz;
        self->_emaInit = YES;
        self->_warmup = 0;
        return;
    }

    /* High-pass shock magnitude against ~65ms exponential baseline */
    double dx = gx - self->_emaX;
    double dy = gy - self->_emaY;
    double dz = gz - self->_emaZ;
    double shock = sqrt(dx * dx + dy * dy + dz * dz);

    const double alpha = 0.14;
    self->_emaX += alpha * dx;
    self->_emaY += alpha * dy;
    self->_emaZ += alpha * dz;

    if (self->_warmup < 15) {
        self->_warmup++;
        return;
    }

    if (shock > self->_peakShockWindow) {
        self->_peakShockWindow = shock;
    }

    double now = CFAbsoluteTimeGetCurrent();
    float thresh = atomic_load(&self->_thresholdG);

    if (shock >= (double)thresh && (now - self->_lastSlapTime) >= 0.45) {
        self->_lastSlapTime = now;
        SlapCallback cb = self.onSlap;
        if (cb) {
            float strength = (float)shock;
            cb(strength);
        }
    }

    /* Throttled ~20 Hz UI telemetry update (shock bar + estimated lid opening angle) */
    if ((now - self->_lastUiTime) >= 0.05) {
        self->_lastUiTime = now;
        float uiShock = (float)self->_peakShockWindow;
        self->_peakShockWindow = 0.0;

        /* Lid sits vertically at ~90 deg when ay=-1, az=0; tilting back gives negative az */
        double tiltFromVert = atan2(-self->_emaZ, -self->_emaY) * (180.0 / M_PI);
        float lidDeg = (float)fmax(0.0, fmin(180.0, 90.0 + tiltFromVert));

        TelemetryCallback tcb = self.onTelemetry;
        if (tcb) {
            tcb(uiShock, lidDeg);
        }
    }
}

static void *SensorThreadMain(void *ctx) {
    @autoreleasepool {
        LidShockSensor *self = (__bridge LidShockSensor *)ctx;
        wakeSPUAccelDriver();
        io_service_t svc = findSPUAccelService();
        if (!svc) {
            atomic_store(&self->_active, 0);
            return NULL;
        }

        IOHIDDeviceRef dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc);
        IOObjectRelease(svc);
        if (!dev) {
            atomic_store(&self->_active, 0);
            return NULL;
        }

        if (IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
            CFRelease(dev);
            atomic_store(&self->_active, 0);
            return NULL;
        }

        self->_emaInit = NO;
        self->_warmup = 0;
        self->_peakShockWindow = 0.0;
        self->_lastSlapTime = 0.0;
        self->_lastUiTime = 0.0;

        CFRunLoopRef rl = CFRunLoopGetCurrent();
        pthread_mutex_lock(&self->_rlLock);
        self->_runLoop = (CFRunLoopRef)CFRetain(rl);
        pthread_mutex_unlock(&self->_rlLock);

        IOHIDDeviceRegisterInputReportCallback(
            dev, self->_reportBuf, sizeof(self->_reportBuf),
            accelReportCallback, (__bridge void *)self);
        IOHIDDeviceScheduleWithRunLoop(dev, rl, kCFRunLoopDefaultMode);

        while (atomic_load(&self->_active)) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
        }

        IOHIDDeviceUnscheduleFromRunLoop(dev, rl, kCFRunLoopDefaultMode);
        IOHIDDeviceClose(dev, kIOHIDOptionsTypeNone);
        CFRelease(dev);

        pthread_mutex_lock(&self->_rlLock);
        if (self->_runLoop) {
            CFRelease(self->_runLoop);
            self->_runLoop = NULL;
        }
        pthread_mutex_unlock(&self->_rlLock);
    }
    return NULL;
}

- (BOOL)start {
    if (!_available) return NO;
    if (atomic_exchange(&_active, 1) == 1) return YES;
    if (pthread_create(&_thread, NULL, SensorThreadMain, (__bridge void *)self) == 0) {
        _hasThread = YES;
        return YES;
    }
    atomic_store(&_active, 0);
    return NO;
}

- (void)stop {
    atomic_store(&_active, 0);
    pthread_mutex_lock(&_rlLock);
    if (_runLoop) {
        CFRunLoopStop(_runLoop);
    }
    pthread_mutex_unlock(&_rlLock);
    if (_hasThread) {
        pthread_join(_thread, NULL);
        _hasThread = NO;
    }
}
@end

/* =========================================================================
 * Hardware Controller: CoreBrightness + DisplayServices
 * ========================================================================= */
@interface ProLEDController : NSObject
@property (nonatomic, readonly) BOOL available;
@property (nonatomic, readonly) NSInteger originalMode;
- (void)unlockFullRange;
- (void)setOffWithFade:(float)fade;
- (void)setNits:(double)nits fade:(float)fade snap:(BOOL)snap;
- (void)restoreFactory;
@end

@implementation ProLEDController {
    id _bsc;
    DSGetBrightnessFn _dsGet;
    DSSetBrightnessFn _dsSet;
    CGDirectDisplayID _mainDisplay;
    NSArray *_zeroMap;
    BOOL _isOn;
    NSLock *_hwLock;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    _hwLock = [[NSLock alloc] init];
    _mainDisplay = CGMainDisplayID();
    _originalMode = 2;
    _isOn = YES;

    dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
    void *dsHandle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    if (dsHandle) {
        _dsGet = (DSGetBrightnessFn)dlsym(dsHandle, "DisplayServicesGetBrightness");
        _dsSet = (DSSetBrightnessFn)dlsym(dsHandle, "DisplayServicesSetBrightness");
    }

    Class bscCls = NSClassFromString(@"BrightnessSystemClient");
    if (bscCls) {
        _bsc = [[bscCls alloc] init];
    }

    _zeroMap = @[@[@(0.0), @(0.0)], @[@(kFltMax), @(0.0)]];

    id modeVal = [self copyPropertyForKey:@"LEBacklightMode"];
    if (modeVal && [modeVal respondsToSelector:@selector(integerValue)]) {
        _available = YES;
        NSInteger m = [modeVal integerValue];
        _originalMode = (m >= 0 && m <= 2) ? m : 2;
    } else {
        _available = NO;
    }
    return self;
}

- (id)copyPropertyForKey:(NSString *)key {
    if (!_bsc) return nil;
    SEL sel = NSSelectorFromString(@"copyPropertyForKey:");
    if (![_bsc respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(_bsc, sel, key);
}

- (BOOL)setProperty:(id)val forKey:(NSString *)key {
    if (!_bsc) return NO;
    SEL sel = NSSelectorFromString(@"setProperty:forKey:");
    if (![_bsc respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(_bsc, sel, val, key);
}

- (void)echoDisplayBrightness {
    if (!_dsGet || !_dsSet) return;
    float cur = 0.0f;
    if (_dsGet(_mainDisplay, &cur) == 0) {
        _dsSet(_mainDisplay, cur);
    }
}

- (void)unlockFullRange {
    if (!_available) return;
    [_hwLock lock];
    [self setProperty:@(0.005f) forKey:@"LEPWMRestrictionRiseDuration"];
    [self setProperty:@(0.005f) forKey:@"LEPWMRestrictionFallDuration"];
    [self setProperty:@[@[@(0.0), @(1000.0)], @[@(kFltMax), @(1000.0)]]
               forKey:@"LEPWMLuxToMaxNitsRestrictionMapping"];
    [self setProperty:@[@[@(0.0), @(12.5)], @[@(kFltMax), @(12.5)]]
               forKey:@"LEPWMLuxToMinNitsRestrictionMapping"];
    [self setProperty:@(2) forKey:@"LEBacklightMode"];
    [_hwLock unlock];
}

- (void)setOffWithFade:(float)fade {
    if (!_available) return;
    [_hwLock lock];
    [self setProperty:@(fade) forKey:@"LEPWMFactorFadeDuration"];
    [self setProperty:_zeroMap forKey:@"LEPWMBrightnessNitsMapping"];
    [self echoDisplayBrightness];
    _isOn = NO;
    [_hwLock unlock];
}

- (void)setNits:(double)nits fade:(float)fade snap:(BOOL)snap {
    if (!_available) return;
    if (nits <= 0.0) {
        [self setOffWithFade:fade];
        return;
    }

    [_hwLock lock];
    if (snap && _isOn) {
        [self setProperty:@(0.002f) forKey:@"LEPWMFactorFadeDuration"];
        [self setProperty:_zeroMap forKey:@"LEPWMBrightnessNitsMapping"];
        [self echoDisplayBrightness];
        [_hwLock unlock];
        usleep(10000);
        [_hwLock lock];
    }

    NSArray *flatMap = @[@[@(0.0), @(0.0)], @[@(0.01), @(nits)], @[@(kFltMax), @(nits)]];
    [self setProperty:@(fade) forKey:@"LEPWMFactorFadeDuration"];
    [self setProperty:flatMap forKey:@"LEPWMBrightnessNitsMapping"];
    [self echoDisplayBrightness];
    _isOn = YES;
    [_hwLock unlock];
}

- (void)restoreFactory {
    if (!_available) return;
    [_hwLock lock];
    NSArray *defaultMap = @[
        @[@(0.0), @(0.0)],
        @[@(0.1), @(12.5)],
        @[@(16.84), @(12.5)],
        @[@(34.12), @(28.62)],
        @[@(50.0), @(45.37)],
        @[@(69.11), @(65.52)],
        @[@(140.0), @(150.0)],
        @[@(300.0), @(300.0)],
        @[@(600.0), @(1000.0)],
        @[@(kFltMax), @(1000.0)],
    ];
    NSArray *defaultMax = @[
        @[@(0.0), @(180.0)],
        @[@(190.0), @(1000.0)],
        @[@(kFltMax), @(1000.0)],
    ];
    NSArray *defaultMin = @[
        @[@(0.0), @(12.5)],
        @[@(190.0), @(150.0)],
        @[@(560.0), @(300.0)],
        @[@(1350.0), @(1000.0)],
        @[@(kFltMax), @(1000.0)],
    ];

    [self setProperty:@(0.0f) forKey:@"LEPWMFactorFadeDuration"];
    [self setProperty:@(0.0f) forKey:@"LEPWMRestrictionRiseDuration"];
    [self setProperty:@(0.0f) forKey:@"LEPWMRestrictionFallDuration"];
    [self setProperty:defaultMax forKey:@"LEPWMLuxToMaxNitsRestrictionMapping"];
    [self setProperty:defaultMin forKey:@"LEPWMLuxToMinNitsRestrictionMapping"];
    [self setProperty:defaultMap forKey:@"LEPWMBrightnessNitsMapping"];
    [self setProperty:@(_originalMode) forKey:@"LEBacklightMode"];
    [self echoDisplayBrightness];
    _isOn = (_originalMode != 0);
    [_hwLock unlock];
}
@end

/* =========================================================================
 * Live Shock Meter Bar (Shows real-time lid vibration & slap threshold)
 * ========================================================================= */
@interface ShockMeterView : NSView
@property (nonatomic) CGFloat shockG;      /* live vibration in g */
@property (nonatomic) CGFloat thresholdG;  /* trigger threshold in g */
@property (nonatomic) BOOL sensorEnabled;
@end

@implementation ShockMeterView
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    NSRect b = self.bounds;
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4];
    [[NSColor colorWithWhite:1.0 alpha:0.08] setFill];
    [track fill];

    CGFloat maxScale = 0.45;
    CGFloat norm = fmin(1.0, fmax(0.0, self.shockG / maxScale));
    CGFloat thNorm = fmin(0.95, fmax(0.05, self.thresholdG / maxScale));

    if (self.sensorEnabled && norm > 0.01) {
        NSRect fillRect = NSMakeRect(b.origin.x, b.origin.y, b.size.width * norm, b.size.height);
        NSColor *barColor = (self.shockG >= self.thresholdG)
            ? [NSColor colorWithRed:1.0 green:0.78 blue:0.24 alpha:0.95]
            : [NSColor colorWithRed:0.32 green:0.80 blue:0.98 alpha:0.85];
        [barColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:4 yRadius:4] fill];
    }

    /* Threshold marker line */
    CGFloat tx = b.origin.x + b.size.width * thNorm;
    [[NSColor colorWithRed:1.0 green:0.45 blue:0.35 alpha:(self.sensorEnabled ? 0.90 : 0.30)] setFill];
    NSRectFill(NSMakeRect(tx - 1.0, b.origin.y, 2.0, b.size.height));
}
@end

/* =========================================================================
 * Live Retro Fluorescent Tube Visualizer View (Synced to Rear Logo!)
 * ========================================================================= */
@interface TubePreviewView : NSView
@property (nonatomic) CGFloat level;        /* 0.0 .. 1.0 */
@property (nonatomic) CGFloat warmEndGlow;  /* 0.0 .. 1.0 */
@property (nonatomic) CGFloat shakeOffset;  /* horizontal shake on slap */
@end

@implementation TubePreviewView

- (BOOL)isFlipped { return NO; }

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    if (!ctx) return;

    NSRect b = self.bounds;
    CGFloat lvl = fmax(0.0, fmin(1.0, self.level));
    CGFloat warm = fmax(0.0, fmin(1.0, self.warmEndGlow));

    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:14 yRadius:14];
    [[NSColor colorWithRed:0.06 green:0.07 blue:0.085 alpha:0.92] setFill];
    [bg fill];

    if (lvl > 0.01) {
        CGContextSaveGState(ctx);
        [bg addClip];
        CGFloat cx = NSMidX(b) + self.shakeOffset;
        CGFloat cy = NSMidY(b) + 4.0;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[] = {
            0.78, 0.94, 1.0, 0.24 * lvl + 0.34 * lvl * lvl,
            0.45, 0.78, 0.96, 0.12 * lvl,
            0.06, 0.07, 0.085, 0.0
        };
        CGFloat locs[] = {0.0, 0.45, 1.0};
        CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
        CGContextDrawRadialGradient(ctx, grad, CGPointMake(cx, cy), 8.0, CGPointMake(cx, cy), b.size.width * 0.62, 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);
        CGContextRestoreGState(ctx);
    }

    [[NSColor colorWithWhite:1.0 alpha:0.08 + 0.14 * lvl] setStroke];
    [bg setLineWidth:1.0];
    [bg stroke];

    CGFloat tubeMargin = 34.0;
    CGFloat tubeH = 16.0;
    CGFloat tubeY = NSMidY(b) - tubeH * 0.5 + 4.0;
    NSRect tubeRect = NSMakeRect(tubeMargin + self.shakeOffset, tubeY, b.size.width - tubeMargin * 2.0, tubeH);

    NSRect leftCap  = NSMakeRect(tubeRect.origin.x - 10, tubeY - 2, 12, tubeH + 4);
    NSRect rightCap = NSMakeRect(NSMaxX(tubeRect) - 2, tubeY - 2, 12, tubeH + 4);
    [[NSColor colorWithWhite:0.30 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:leftCap xRadius:3 yRadius:3] fill];
    [[NSBezierPath bezierPathWithRoundedRect:rightCap xRadius:3 yRadius:3] fill];

    if (lvl > 0.01) {
        CGContextSaveGState(ctx);
        NSShadow *glow = [[NSShadow alloc] init];
        glow.shadowOffset = NSMakeSize(0, 0);
        glow.shadowBlurRadius = 14.0 + 26.0 * lvl;
        glow.shadowColor = [NSColor colorWithRed:0.78 green:0.95 blue:1.0 alpha:fmin(1.0, 0.55 + 0.45 * lvl)];
        [glow set];
        NSBezierPath *glowPath = [NSBezierPath bezierPathWithRoundedRect:tubeRect xRadius:8 yRadius:8];
        [[NSColor colorWithRed:0.86 green:0.97 blue:1.0 alpha:fmin(1.0, 0.20 + 0.80 * lvl)] setFill];
        [glowPath fill];
        CGContextRestoreGState(ctx);
    }

    NSBezierPath *tubePath = [NSBezierPath bezierPathWithRoundedRect:tubeRect xRadius:8 yRadius:8];
    CGFloat r = 0.22 + 0.78 * pow(lvl, 0.55);
    CGFloat g = 0.24 + 0.76 * pow(lvl, 0.55);
    CGFloat bl = 0.27 + 0.73 * pow(lvl, 0.50);
    [[NSColor colorWithRed:r green:g blue:bl alpha:1.0] setFill];
    [tubePath fill];

    CGContextSaveGState(ctx);
    [tubePath addClip];
    NSRect leftBurn = NSMakeRect(tubeRect.origin.x, tubeRect.origin.y, 18, tubeH);
    NSRect rightBurn = NSMakeRect(NSMaxX(tubeRect) - 18, tubeRect.origin.y, 18, tubeH);
    [[NSColor colorWithRed:0.08 green:0.08 blue:0.09 alpha:0.42 * (1.0 - 0.5 * lvl)] setFill];
    NSRectFillUsingOperation(leftBurn, NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(rightBurn, NSCompositingOperationSourceOver);

    if (warm > 0.02) {
        [[NSColor colorWithRed:1.0 green:0.58 blue:0.20 alpha:0.65 * warm] setFill];
        NSRectFillUsingOperation(NSMakeRect(tubeRect.origin.x, tubeRect.origin.y, 22, tubeH), NSCompositingOperationSourceOver);
        NSRectFillUsingOperation(NSMakeRect(NSMaxX(tubeRect) - 22, tubeRect.origin.y, 22, tubeH), NSCompositingOperationSourceOver);
    }

    if (lvl > 0.12) {
        NSRect core = NSInsetRect(tubeRect, 6, 5);
        [[NSColor colorWithWhite:1.0 alpha:fmin(1.0, lvl * 1.1)] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:core xRadius:3 yRadius:3] fill];
    }
    CGContextRestoreGState(ctx);

    NSRect hiLine = NSMakeRect(tubeRect.origin.x + 8, NSMaxY(tubeRect) - 4, tubeRect.size.width - 16, 1.5);
    [[NSColor colorWithWhite:1.0 alpha:0.22 + 0.35 * lvl] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:hiLine xRadius:1 yRadius:1] fill];

    NSRect starter = NSMakeRect(NSMaxX(tubeRect) - 34, tubeY - 14, 14, 10);
    [[NSColor colorWithWhite:0.42 alpha:0.9] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:starter xRadius:3 yRadius:3] fill];
}
@end

/* =========================================================================
 * Main App Delegate & Physics Loop
 * ========================================================================= */
@interface LogoTubeAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end

static LogoTubeAppDelegate *g_appDelegate = nil;

@implementation LogoTubeAppDelegate {
    ProLEDController *_hw;
    LidShockSensor *_sensor;
    NSStatusItem *_statusItem;
    NSWindow *_window;

    TubePreviewView *_tubeView;
    NSTextField *_statusLabel;
    NSTextField *_nitsLabel;
    NSSegmentedControl *_styleControl;
    NSSwitch *_soundSwitch;
    NSSlider *_volumeSlider;
    NSTextField *_volumeValueLabel;

    NSSwitch *_slapSensorSwitch;
    NSSegmentedControl *_sensControl;
    ShockMeterView *_shockMeter;
    NSTextField *_angleLabel;

    NSButton *_toggleButton;
    NSButton *_slapButton;

    _Atomic int _running;
    _Atomic int _style;
    _Atomic int _soundEnabled;
    _Atomic int _slapSensorEnabled;
    _Atomic int _slapRequested;
    _Atomic float _slapForce;
    _Atomic float _volume;

    BOOL _audioStarted;
    pthread_t _workerThread;
    BOOL _hasWorkerThread;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    g_appDelegate = self;
    _hw = [[ProLEDController alloc] init];
    _sensor = [[LidShockSensor alloc] init];

    atomic_store(&_running, 0);
    atomic_store(&_style, (int)LampStyleClassic);
    atomic_store(&_soundEnabled, 1);
    atomic_store(&_slapSensorEnabled, _sensor.available ? 1 : 0);
    atomic_store(&_slapRequested, 0);
    atomic_store(&_slapForce, 1.0f);
    atomic_store(&_volume, 0.70f);

    [self setupStatusItem];
    [self setupMainWindow];
    [self setupPhysicalSlapSensor];
    [self showWindowAndActivate];

    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:self
           selector:@selector(handleSystemWillSleep:)
               name:NSWorkspaceWillSleepNotification
             object:nil];

    signal(SIGINT,  LogoTubeSignalHandler);
    signal(SIGTERM, LogoTubeSignalHandler);
}

static void LogoTubeSignalHandler(int sig) {
    (void)sig;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}

- (void)handleSystemWillSleep:(NSNotification *)note {
    [self stopSimulationAndRestore];
    [_sensor stop];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [_sensor stop];
    [self stopSimulationAndRestore];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    [self showWindowAndActivate];
    return YES;
}

/* --- Physical Slap Sensor Wiring --- */
- (void)setupPhysicalSlapSensor {
    __weak typeof(self) weakSelf = self;
    _sensor.onTelemetry = ^(float shockG, float lidTiltDeg) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LogoTubeAppDelegate *strong = weakSelf;
            if (!strong) return;
            strong->_shockMeter.shockG = shockG;
            [strong->_shockMeter setNeedsDisplay:YES];
            strong->_angleLabel.stringValue = [NSString stringWithFormat:@"%d°", (int)llroundf(lidTiltDeg)];
        });
    };

    _sensor.onSlap = ^(float strengthG) {
        LogoTubeAppDelegate *strong = weakSelf;
        if (!strong) return;
        if (!atomic_load(&strong->_slapSensorEnabled)) return;

        /* Normalize slap force into [0.65 .. 1.25] based on real physical G-force! */
        float normForce = fminf(1.25f, fmaxf(0.65f, strengthG / 0.28f));

        dispatch_async(dispatch_get_main_queue(), ^{
            [strong animateTubeShakeWithScale:(CGFloat)normForce];
        });

        /* Only trigger full audio/logo slap while lamp simulation is running */
        if (atomic_load(&strong->_running)) {
            atomic_store(&strong->_slapForce, normForce);
            atomic_store(&strong->_slapRequested, 1);
        }
    };

    if (_sensor.available && atomic_load(&_slapSensorEnabled)) {
        [_sensor setThresholdG:0.18f];
        [_sensor start];
    }
}

/* --- Menu Bar Status Item --- */
- (void)setupStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = _statusItem.button;
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"lightbulb.max" accessibilityDescription:@"老灯管 Logo"];
        [img setTemplate:YES];
        btn.image = img;
    } else {
        btn.title = @"💡";
    }
    btn.toolTip = @"老灯管 Logo — 点击打开控制面板";
    btn.target = self;
    btn.action = @selector(statusBarClicked:);
    [btn sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
}

- (void)updateStatusBarIcon:(BOOL)active {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(macOS 11.0, *)) {
            NSString *sym = active ? @"bolt.horizontal.fill" : @"lightbulb.max";
            NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"老灯管 Logo"];
            [img setTemplate:YES];
            self->_statusItem.button.image = img;
        }
    });
}

- (void)statusBarClicked:(id)sender {
    NSEvent *ev = [NSApp currentEvent];
    if (ev.type == NSEventTypeRightMouseUp || (ev.modifierFlags & NSEventModifierFlagControl)) {
        NSMenu *menu = [[NSMenu alloc] init];
        NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"打开控制面板" action:@selector(showWindowAndActivate) keyEquivalent:@""];
        openItem.target = self;
        [menu addItem:openItem];

        BOOL running = atomic_load(&_running) != 0;
        NSMenuItem *tog = [[NSMenuItem alloc] initWithTitle:(running ? @"停止并恢复原厂" : @"启动老灯管")
                                                     action:@selector(toggleRunning:)
                                              keyEquivalent:@""];
        tog.target = self;
        [menu addItem:tog];

        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *restoreItem = [[NSMenuItem alloc] initWithTitle:@"立即恢复原厂默认" action:@selector(restoreAction:) keyEquivalent:@""];
        restoreItem.target = self;
        [menu addItem:restoreItem];

        NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 老灯管 Logo" action:@selector(quitApp:) keyEquivalent:@"q"];
        quitItem.target = self;
        [menu addItem:quitItem];

        _statusItem.menu = menu;
        [_statusItem.button performClick:nil];
        _statusItem.menu = nil;
    } else {
        if (_window.isVisible && [NSApp isActive]) {
            [_window orderOut:nil];
        } else {
            [self showWindowAndActivate];
        }
    }
}

/* --- Main Floating Control Window (396 x 548) --- */
- (void)setupMainWindow {
    NSRect frame = NSMakeRect(0, 0, 396, 548);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView;
    _window = [[NSWindow alloc] initWithContentRect:frame styleMask:mask backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"老灯管 Logo";
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.movableByWindowBackground = YES;
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = [NSColor clearColor];
    _window.opaque = NO;
    [_window center];

    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:frame];
    root.material = NSVisualEffectMaterialHUDWindow;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    root.wantsLayer = YES;
    _window.contentView = root;

    /* Header Title */
    NSTextField *title = [self makeLabel:@"老灯管 Logo" size:17 weight:NSFontWeightSemibold color:[NSColor whiteColor]];
    title.frame = NSMakeRect(22, 500, 220, 24);
    [root addSubview:title];

    NSTextField *subtitle = [self makeLabel:@"PROLED XDR 背面发光 Logo 物理模拟器" size:11 weight:NSFontWeightRegular color:[NSColor colorWithWhite:1.0 alpha:0.55]];
    subtitle.frame = NSMakeRect(22, 480, 280, 16);
    [root addSubview:subtitle];

    /* Live Tube Preview Card */
    _tubeView = [[TubePreviewView alloc] initWithFrame:NSMakeRect(22, 376, 352, 92)];
    _tubeView.level = _hw.available ? 0.30 : 0.0;
    [root addSubview:_tubeView];

    /* Status & Nits Telemetry */
    _statusLabel = [self makeLabel:(_hw.available ? @"● 待机中（原厂常亮）" : @"⚠️ 未检测到 PROLED Logo 硬件")
                              size:12
                            weight:NSFontWeightMedium
                             color:[NSColor colorWithWhite:0.92 alpha:0.95]];
    _statusLabel.frame = NSMakeRect(24, 348, 250, 18);
    [root addSubview:_statusLabel];

    _nitsLabel = [self makeLabel:@"AUTO" size:11 weight:NSFontWeightSemibold color:[NSColor colorWithRed:0.55 green:0.86 blue:1.0 alpha:0.90]];
    _nitsLabel.alignment = NSTextAlignmentRight;
    _nitsLabel.frame = NSMakeRect(274, 348, 98, 18);
    [root addSubview:_nitsLabel];

    /* Style Selector */
    NSTextField *modeHeader = [self makeLabel:@"故障模式" size:11 weight:NSFontWeightSemibold color:[NSColor colorWithWhite:1.0 alpha:0.55]];
    modeHeader.frame = NSMakeRect(22, 318, 120, 16);
    [root addSubview:modeHeader];

    _styleControl = [NSSegmentedControl segmentedControlWithLabels:@[@"经典老灯管", @"恐怖走廊", @"快坏前兆", @"疯狂短路"]
                                                      trackingMode:NSSegmentSwitchTrackingSelectOne
                                                            target:self
                                                            action:@selector(styleChanged:)];
    _styleControl.frame = NSMakeRect(22, 282, 352, 30);
    _styleControl.selectedSegment = 0;
    [root addSubview:_styleControl];

    /* Audio Control Card */
    NSView *audioCard = [self makeCardWithFrame:NSMakeRect(22, 196, 352, 74)];
    [root addSubview:audioCard];

    NSTextField *soundTitle = [self makeLabel:@"🔊 50Hz 镇流器 + 启辉器同步音效" size:12.5 weight:NSFontWeightMedium color:[NSColor whiteColor]];
    soundTitle.frame = NSMakeRect(14, 42, 260, 20);
    [audioCard addSubview:soundTitle];

    _soundSwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(296, 40, 40, 22)];
    _soundSwitch.state = NSControlStateValueOn;
    _soundSwitch.target = self;
    _soundSwitch.action = @selector(soundSwitchChanged:);
    [audioCard addSubview:_soundSwitch];

    NSTextField *volTitle = [self makeLabel:@"音量" size:11.5 weight:NSFontWeightRegular color:[NSColor colorWithWhite:1.0 alpha:0.65]];
    volTitle.frame = NSMakeRect(14, 12, 34, 18);
    [audioCard addSubview:volTitle];

    _volumeSlider = [NSSlider sliderWithValue:0.70 minValue:0.0 maxValue:1.40 target:self action:@selector(volumeChanged:)];
    _volumeSlider.frame = NSMakeRect(50, 11, 242, 20);
    _volumeSlider.continuous = YES;
    [audioCard addSubview:_volumeSlider];

    _volumeValueLabel = [self makeLabel:@"70%" size:11.5 weight:NSFontWeightMedium color:[NSColor colorWithWhite:1.0 alpha:0.85]];
    _volumeValueLabel.alignment = NSTextAlignmentRight;
    _volumeValueLabel.frame = NSMakeRect(298, 12, 40, 18);
    [audioCard addSubview:_volumeValueLabel];

    /* Physical Lid Accelerometer Slap Card */
    NSView *slapCard = [self makeCardWithFrame:NSMakeRect(22, 112, 352, 74)];
    [root addSubview:slapCard];

    NSString *slapTitleStr = _sensor.available
        ? @"👋 真实拍屏触发（屏幕内置加速度计）"
        : @"👋 真实拍屏触发（未检测到加速度计）";
    NSTextField *slapTitle = [self makeLabel:slapTitleStr size:12.5 weight:NSFontWeightMedium color:[NSColor whiteColor]];
    slapTitle.frame = NSMakeRect(14, 42, 272, 20);
    [slapCard addSubview:slapTitle];

    _slapSensorSwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(296, 40, 40, 22)];
    _slapSensorSwitch.state = _sensor.available ? NSControlStateValueOn : NSControlStateValueOff;
    _slapSensorSwitch.enabled = _sensor.available;
    _slapSensorSwitch.target = self;
    _slapSensorSwitch.action = @selector(slapSensorSwitchChanged:);
    [slapCard addSubview:_slapSensorSwitch];

    _sensControl = [NSSegmentedControl segmentedControlWithLabels:@[@"灵敏", @"标准", @"用力"]
                                                     trackingMode:NSSegmentSwitchTrackingSelectOne
                                                           target:self
                                                           action:@selector(sensitivityChanged:)];
    _sensControl.controlSize = NSControlSizeSmall;
    _sensControl.frame = NSMakeRect(14, 10, 134, 22);
    _sensControl.selectedSegment = 1;
    _sensControl.enabled = _sensor.available;
    [slapCard addSubview:_sensControl];

    _shockMeter = [[ShockMeterView alloc] initWithFrame:NSMakeRect(158, 14, 132, 13)];
    _shockMeter.thresholdG = 0.18;
    _shockMeter.sensorEnabled = _sensor.available;
    [slapCard addSubview:_shockMeter];

    _angleLabel = [self makeLabel:(_sensor.available ? @"--°" : @"N/A")
                             size:11.5
                           weight:NSFontWeightSemibold
                            color:[NSColor colorWithRed:0.65 green:0.88 blue:1.0 alpha:0.90]];
    _angleLabel.alignment = NSTextAlignmentRight;
    _angleLabel.frame = NSMakeRect(294, 12, 44, 18);
    [slapCard addSubview:_angleLabel];

    /* Primary Start/Stop Button + Manual Slap Button */
    _toggleButton = [NSButton buttonWithTitle:@"▶  启动老灯管" target:self action:@selector(toggleRunning:)];
    _toggleButton.bezelStyle = NSBezelStyleRounded;
    _toggleButton.controlSize = NSControlSizeLarge;
    _toggleButton.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    _toggleButton.frame = NSMakeRect(22, 54, 226, 40);
    if (@available(macOS 11.0, *)) {
        _toggleButton.bezelColor = [NSColor colorWithRed:0.14 green:0.56 blue:0.95 alpha:1.0];
    }
    [root addSubview:_toggleButton];

    _slapButton = [NSButton buttonWithTitle:@"👋 点一下拍灯" target:self action:@selector(slapLampAction:)];
    _slapButton.bezelStyle = NSBezelStyleRounded;
    _slapButton.controlSize = NSControlSizeLarge;
    _slapButton.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    _slapButton.frame = NSMakeRect(256, 54, 118, 40);
    [root addSubview:_slapButton];

    /* Footer bar */
    NSButton *restoreBtn = [NSButton buttonWithTitle:@"恢复原厂常亮" target:self action:@selector(restoreAction:)];
    restoreBtn.bezelStyle = NSBezelStyleInline;
    restoreBtn.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    restoreBtn.frame = NSMakeRect(22, 18, 96, 22);
    [root addSubview:restoreBtn];

    NSTextField *hintLabel = [self makeLabel:@"直接轻拍屏幕边框即可拍打灯管" size:11 weight:NSFontWeightRegular color:[NSColor colorWithWhite:1.0 alpha:0.46]];
    hintLabel.alignment = NSTextAlignmentCenter;
    hintLabel.frame = NSMakeRect(120, 19, 194, 18);
    [root addSubview:hintLabel];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"退出" target:self action:@selector(quitApp:)];
    quitBtn.bezelStyle = NSBezelStyleInline;
    quitBtn.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    quitBtn.frame = NSMakeRect(322, 18, 52, 22);
    [root addSubview:quitBtn];
}

- (NSView *)makeCardWithFrame:(NSRect)frame {
    NSView *card = [[NSView alloc] initWithFrame:frame];
    card.wantsLayer = YES;
    card.layer.cornerRadius = 12.0;
    card.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.06].CGColor;
    card.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    card.layer.borderWidth = 1.0;
    return card;
}

- (NSTextField *)makeLabel:(NSString *)text size:(CGFloat)size weight:(NSFontWeight)weight color:(NSColor *)color {
    NSTextField *tf = [NSTextField labelWithString:text];
    tf.font = [NSFont systemFontOfSize:size weight:weight];
    tf.textColor = color;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    return tf;
}

- (void)showWindowAndActivate {
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

/* --- UI Actions --- */
- (void)styleChanged:(NSSegmentedControl *)sender {
    atomic_store(&_style, (int)sender.selectedSegment);
}

- (void)soundSwitchChanged:(NSSwitch *)sender {
    BOOL on = (sender.state == NSControlStateValueOn);
    atomic_store(&_soundEnabled, on ? 1 : 0);
    if (_audioStarted) {
        audio_set_volume(on ? atomic_load(&_volume) : 0.0f);
    }
}

- (void)volumeChanged:(NSSlider *)sender {
    float v = (float)sender.doubleValue;
    atomic_store(&_volume, v);
    _volumeValueLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)llroundf(v * 100.0f)];
    if (_audioStarted && atomic_load(&_soundEnabled)) {
        audio_set_volume(v);
    }
}

- (void)slapSensorSwitchChanged:(NSSwitch *)sender {
    BOOL on = (sender.state == NSControlStateValueOn);
    atomic_store(&_slapSensorEnabled, on ? 1 : 0);
    _shockMeter.sensorEnabled = on;
    _sensControl.enabled = on;
    if (on) {
        [_sensor start];
    } else {
        [_sensor stop];
        _shockMeter.shockG = 0.0;
        [_shockMeter setNeedsDisplay:YES];
        _angleLabel.stringValue = @"OFF";
    }
}

- (void)sensitivityChanged:(NSSegmentedControl *)sender {
    float thresholds[3] = {0.10f, 0.18f, 0.30f};
    NSInteger idx = sender.selectedSegment;
    if (idx < 0 || idx > 2) idx = 1;
    float th = thresholds[idx];
    [_sensor setThresholdG:th];
    _shockMeter.thresholdG = th;
    [_shockMeter setNeedsDisplay:YES];
}

- (void)slapLampAction:(id)sender {
    if (atomic_load(&_running) == 0) {
        [self startSimulation];
    }
    atomic_store(&_slapForce, 1.0f);
    atomic_store(&_slapRequested, 1);
    [self animateTubeShakeWithScale:1.0];
}

- (void)animateTubeShakeWithScale:(CGFloat)scale {
    CGFloat s = fmax(0.6, fmin(1.5, scale));
    NSArray<NSNumber *> *offsets = @[@(-7.5 * s), @(6.5 * s), @(-4.5 * s), @(3.0 * s), @(-1.5 * s), @(0.0)];
    for (NSUInteger i = 0; i < offsets.count; i++) {
        CGFloat off = offsets[i].doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 22 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            self->_tubeView.shakeOffset = off;
            [self->_tubeView setNeedsDisplay:YES];
        });
    }
}

- (void)toggleRunning:(id)sender {
    if (atomic_load(&_running)) {
        [self stopSimulationAndRestore];
    } else {
        [self startSimulation];
    }
}

- (void)restoreAction:(id)sender {
    [self stopSimulationAndRestore];
    [_hw restoreFactory];
    [self updateVisualLevel:0.30 warm:0.0 status:@"🟢 已恢复原厂默认常亮" nitsText:@"AUTO"];
}

- (void)quitApp:(id)sender {
    [_sensor stop];
    [self stopSimulationAndRestore];
    [NSApp terminate:nil];
}

/* --- Telemetry UI Update --- */
- (void)updateVisualLevel:(CGFloat)level warm:(CGFloat)warm status:(NSString *)status nitsText:(NSString *)nitsText {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_tubeView.level = level;
        self->_tubeView.warmEndGlow = warm;
        [self->_tubeView setNeedsDisplay:YES];
        if (status) self->_statusLabel.stringValue = status;
        if (nitsText) self->_nitsLabel.stringValue = nitsText;
    });
}

/* --- Start / Stop Worker --- */
- (void)startSimulation {
    if (atomic_load(&_running)) return;

    if (!_audioStarted) {
        float initVol = atomic_load(&_soundEnabled) ? atomic_load(&_volume) : 0.0f;
        if (audio_start(initVol) == 0) {
            _audioStarted = YES;
        }
    } else {
        audio_set_volume(atomic_load(&_soundEnabled) ? atomic_load(&_volume) : 0.0f);
    }

    [_hw unlockFullRange];
    atomic_store(&_running, 1);

    _toggleButton.title = @"■  停止并恢复原厂";
    if (@available(macOS 11.0, *)) {
        _toggleButton.bezelColor = [NSColor colorWithRed:0.86 green:0.24 blue:0.22 alpha:1.0];
    }
    [self updateStatusBarIcon:YES];

    if (pthread_create(&_workerThread, NULL, WorkerEntry, (__bridge void *)self) == 0) {
        _hasWorkerThread = YES;
    }
}

- (void)stopSimulationAndRestore {
    atomic_store(&_running, 0);
    if (_hasWorkerThread) {
        pthread_join(_workerThread, NULL);
        _hasWorkerThread = NO;
    }
    if (_audioStarted) {
        audio_set_lamp(0.0f, 0.0f);
        audio_stop();
        _audioStarted = NO;
    }
    [_hw restoreFactory];

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_toggleButton.title = @"▶  启动老灯管";
        if (@available(macOS 11.0, *)) {
            self->_toggleButton.bezelColor = [NSColor colorWithRed:0.14 green:0.56 blue:0.95 alpha:1.0];
        }
        [self updateStatusBarIcon:NO];
        [self updateVisualLevel:(self->_hw.available ? 0.30 : 0.0)
                           warm:0.0
                         status:(self->_hw.available ? @"● 待机中（原厂常亮）" : @"⚠️ 未检测到 PROLED Logo 硬件")
                       nitsText:@"AUTO"];
    });
}

/* =========================================================================
 * Real-Time Fluorescent Lamp Physics Engine (Background Thread)
 * ========================================================================= */
static void *WorkerEntry(void *ctx) {
    @autoreleasepool {
        LogoTubeAppDelegate *app = (__bridge LogoTubeAppDelegate *)ctx;
        [app runPhysicsLoop];
    }
    return NULL;
}

- (BOOL)isAlive {
    return atomic_load(&_running) != 0;
}

- (BOOL)waitSec:(double)sec {
    double end = CFAbsoluteTimeGetCurrent() + sec;
    while ([self isAlive] && CFAbsoluteTimeGetCurrent() < end) {
        if (atomic_load(&_slapRequested)) {
            return YES;
        }
        double rem = end - CFAbsoluteTimeGetCurrent();
        useconds_t us = (useconds_t)(fmin(0.006, fmax(0.0, rem)) * 1e6);
        if (us > 0) usleep(us);
    }
    return [self isAlive];
}

- (void)lampOffFade:(float)fade shutoffSound:(BOOL)sound status:(NSString *)status {
    [_hw setOffWithFade:fade];
    audio_set_lamp(0.0f, 0.0f);
    if (sound) audio_trigger_event(EVT_SHUTOFF_POP, (float)rand_range(0.55, 0.80));
    [self updateVisualLevel:0.0 warm:0.0 status:status nitsText:@"0 nits"];
}

- (void)lampSteadyNits:(double)nits buzz:(float)buzz fade:(float)fade snap:(BOOL)snap status:(NSString *)status {
    [_hw setNits:nits fade:fade snap:snap];
    audio_set_lamp((float)fmin(1.0, nits / 750.0 + 0.08), buzz);
    [self updateVisualLevel:fmin(1.0, nits / 600.0)
                       warm:0.0
                     status:status
                   nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(nits)]];
}

- (void)coldCathodeSpark {
    [_hw setOffWithFade:0.002f];
    audio_set_lamp(0.0f, 0.0f);
    if (![self waitSec:0.012]) return;
    audio_trigger_event(EVT_COLD_SPARK, (float)rand_range(0.55, 0.85));
    audio_set_lamp(0.14f, 0.55f);
    [_hw setNits:120.0 fade:(float)rand_range(0.22, 0.35) snap:NO];
    [self updateVisualLevel:0.10 warm:0.90 status:@"⚡ 启辉器预热微闪（起辉失败）" nitsText:@"~25 nits"];
    if (![self waitSec:rand_range(0.028, 0.058)]) return;
    [_hw setOffWithFade:0.004f];
    audio_set_lamp(0.0f, 0.0f);
    [self updateVisualLevel:0.0 warm:0.15 status:nil nitsText:@"0 nits"];
}

- (void)starterArcStrike {
    double peak = rand_range(550.0, 950.0);
    audio_trigger_event(EVT_ARC_STRIKE, (float)rand_range(0.75, 1.0));
    audio_set_lamp((float)fmin(1.0, peak / 850.0), 0.95f);
    [_hw setNits:peak fade:0.003f snap:YES];
    [self updateVisualLevel:1.0 warm:0.35 status:@"💥 镇流器高压打火爆闪（啪滋！）"
                   nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(peak)]];
    if (![self waitSec:rand_range(0.025, 0.055)]) return;

    if (rand_unit() < 0.45) {
        [_hw setOffWithFade:(float)rand_range(0.04, 0.09)];
        audio_set_lamp(0.10f, 0.35f);
        [self updateVisualLevel:0.16 warm:0.10 status:nil nitsText:@"余辉"];
        [self waitSec:rand_range(0.04, 0.08)];
        audio_set_lamp(0.0f, 0.0f);
        [self updateVisualLevel:0.0 warm:0.0 status:nil nitsText:@"0 nits"];
    } else {
        [_hw setOffWithFade:0.003f];
        audio_set_lamp(0.0f, 0.0f);
        [self updateVisualLevel:0.0 warm:0.0 status:nil nitsText:@"0 nits"];
    }
}

- (void)buzzTremorBase:(double)baseNits bursts:(int)bursts {
    for (int i = 0; i < bursts && [self isAlive]; i++) {
        if (atomic_load(&_slapRequested)) return;
        double r = rand_unit();
        if (r < 0.38) {
            [_hw setOffWithFade:0.002f];
            audio_set_lamp(0.0f, 0.0f);
            [self updateVisualLevel:0.0 warm:0.0 status:@"⚡ 镇流器滋滋抽搐（黑帧）" nitsText:@"0 nits"];
            if (![self waitSec:rand_range(0.018, 0.038)]) return;

            double rebound = (rand_unit() < 0.55) ? rand_range(380.0, 850.0) : baseNits;
            audio_trigger_event(EVT_TREMOR_CRACK, (float)rand_range(0.60, 0.95));
            audio_set_lamp((float)fmin(1.0, rebound / 800.0), 0.85f);
            [_hw setNits:rebound fade:0.003f snap:NO];
            [self updateVisualLevel:fmin(1.0, rebound / 650.0) warm:0.0 status:@"⚡ 镇流器滋滋抽搐..."
                           nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(rebound)]];
            if (![self waitSec:rand_range(0.025, 0.065)]) return;
        } else if (r < 0.72) {
            double low = rand_range(45.0, 90.0);
            audio_trigger_event(EVT_TREMOR_CRACK, (float)rand_range(0.35, 0.60));
            audio_set_lamp(0.14f, 0.70f);
            [_hw setNits:low fade:0.003f snap:YES];
            [self updateVisualLevel:0.14 warm:0.25 status:@"🌘 电压发虚低闪..."
                           nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(low)]];
            if (![self waitSec:rand_range(0.025, 0.065)]) return;
        } else {
            double hi = rand_range(450.0, 950.0);
            audio_trigger_event(EVT_ARC_STRIKE, (float)rand_range(0.55, 0.85));
            audio_set_lamp((float)fmin(1.0, hi / 850.0), 0.95f);
            [_hw setNits:hi fade:0.003f snap:YES];
            [self updateVisualLevel:1.0 warm:0.15 status:@"💥 高压过冲猛闪！"
                           nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(hi)]];
            if (![self waitSec:rand_range(0.020, 0.045)]) return;
        }
    }
}

- (void)handleSlapIfRequested {
    if (!atomic_exchange(&_slapRequested, 0)) return;
    float force = atomic_load(&_slapForce);
    audio_trigger_event(EVT_FIXTURE_SLAP, fminf(1.25f, fmaxf(0.65f, force)));
    [self updateVisualLevel:0.0 warm:0.25 status:@"👋 拍到灯罩了！（啪！）" nitsText:@"SLAP!"];
    usleep(30000);
    if (![self isAlive]) return;

    [self starterArcStrike];
    if (![self waitSec:0.035]) return;
    [self buzzTremorBase:260.0 bursts:rand_int(3, 6)];
    if (![self isAlive]) return;

    /* 70% chance slapping magically "fixes" it for a couple seconds, 30% chance it dies! */
    if (rand_unit() < 0.70) {
        [self lampSteadyNits:250.0 buzz:0.08f fade:0.015f snap:NO status:@"✨ 拍亮了！（暂时稳住…）"];
        [self waitSec:rand_range(1.6, 2.8)];
    } else {
        [self lampOffFade:0.05f shutoffSound:YES status:@"💀 拍坏了！直接熄火…"];
        [self waitSec:rand_range(0.9, 1.6)];
    }
}

- (void)runPhysicsLoop {
    [self lampOffFade:0.005f shutoffSound:NO status:@"⬛ 启辉器准备中..."];
    if (![self waitSec:0.35]) return;

    while ([self isAlive]) {
        [self handleSlapIfRequested];
        if (![self isAlive]) break;

        LampStyle style = (LampStyle)atomic_load(&_style);

        if (style == LampStyleClassic) {
            [self stepClassic];
        } else if (style == LampStyleHorror) {
            [self stepHorror];
        } else if (style == LampStyleSubtle) {
            [self stepSubtle];
        } else {
            [self stepShortCircuit];
        }
    }
}

- (void)stepClassic {
    double baseNits = 220.0;
    int attempts = rand_int(2, 4);
    for (int idx = 0; idx < attempts && [self isAlive]; idx++) {
        if (atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleClassic) return;
        if (rand_unit() < 0.35) {
            audio_trigger_event(EVT_STARTER_CLICK, (float)rand_range(0.55, 0.80));
            if (![self waitSec:rand_range(0.03, 0.08)]) return;
        }
        if (rand_unit() < 0.40) {
            [self coldCathodeSpark];
        } else {
            [self starterArcStrike];
            if (rand_unit() < 0.50 && [self isAlive] && !atomic_load(&_slapRequested)) {
                if (![self waitSec:rand_range(0.045, 0.095)]) return;
                [self starterArcStrike];
            }
        }
        double pause = (idx < attempts - 1) ? rand_range(0.22, 0.95) : rand_range(0.10, 0.35);
        if (![self waitSec:pause]) return;
    }
    if (![self isAlive] || atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleClassic) return;

    double strike = rand_range(600.0, 950.0);
    audio_trigger_event(EVT_ARC_STRIKE, 1.0f);
    audio_set_lamp(0.95f, 0.90f);
    [_hw setNits:strike fade:0.003f snap:YES];
    [self updateVisualLevel:1.0 warm:0.20 status:@"⚡ 击穿点亮！镇流器滋滋抽搐..."
                   nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(strike)]];
    if (![self waitSec:rand_range(0.035, 0.065)]) return;
    [self buzzTremorBase:baseNits bursts:rand_int(4, 9)];
    if (![self isAlive] || atomic_load(&_slapRequested)) return;

    if (rand_unit() < 0.25) {
        [self lampOffFade:(float)rand_range(0.05, 0.12) shutoffSound:YES status:@"⬛ 击穿失败，余辉熄灭"];
        [self waitSec:rand_range(0.6, 1.5)];
        return;
    }

    [self lampSteadyNits:baseNits buzz:0.07f fade:0.015f snap:NO status:@"💡 勉强稳住（100Hz 镇流器嗡鸣）"];
    double steadyEnd = CFAbsoluteTimeGetCurrent() + rand_range(1.6, 4.0);
    while ([self isAlive] && CFAbsoluteTimeGetCurrent() < steadyEnd) {
        if (atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleClassic) return;
        if (![self waitSec:rand_range(0.35, 1.1)]) return;
        if (![self isAlive] || atomic_load(&_slapRequested) || CFAbsoluteTimeGetCurrent() >= steadyEnd) break;

        double g = rand_unit();
        if (g < 0.50) {
            [self buzzTremorBase:baseNits bursts:rand_int(1, 3)];
            if (![self isAlive] || atomic_load(&_slapRequested)) return;
            [self lampSteadyNits:baseNits buzz:0.07f fade:0.01f snap:NO status:@"💡 勉强稳住（100Hz 镇流器嗡鸣）"];
        } else if (g < 0.85) {
            double sag = rand_range(65.0, 85.0);
            [_hw setNits:sag fade:0.005f snap:NO];
            audio_set_lamp(0.14f, 0.55f);
            [self updateVisualLevel:0.15 warm:0.15 status:@"🌘 电压发虚骤暗..."
                           nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(sag)]];
            if (![self waitSec:rand_range(0.12, 0.28)]) return;

            double pop = rand_range(350.0, 550.0);
            audio_trigger_event(EVT_TREMOR_CRACK, 0.75f);
            audio_set_lamp(0.70f, 0.75f);
            [_hw setNits:pop fade:0.004f snap:YES];
            [self updateVisualLevel:0.85 warm:0.0 status:@"⚡ 拉回过冲！"
                           nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(pop)]];
            if (![self waitSec:0.035]) return;
            [self lampSteadyNits:baseNits buzz:0.07f fade:0.01f snap:NO status:@"💡 勉强稳住（100Hz 镇流器嗡鸣）"];
        }
    }
    if (![self isAlive] || atomic_load(&_slapRequested)) return;

    [_hw setNits:70.0 fade:0.01f snap:NO];
    audio_set_lamp(0.16f, 0.68f);
    [self updateVisualLevel:0.14 warm:0.20 status:@"💀 电压发虚垮塌，临终抽搐..." nitsText:@"70 nits"];
    if (![self waitSec:rand_range(0.15, 0.30)]) return;
    [self buzzTremorBase:150.0 bursts:rand_int(3, 5)];
    if (![self isAlive] || atomic_load(&_slapRequested)) return;

    [self lampOffFade:(float)rand_range(0.06, 0.14) shutoffSound:YES status:@"⬛ 彻底熄火（启辉器冷却中）"];
    [self waitSec:rand_range(0.8, 2.2)];
}

- (void)stepHorror {
    [self lampOffFade:0.003f shutoffSound:NO status:@"⬛ 废弃走廊死寂黑暗..."];
    if (![self waitSec:rand_range(1.0, 2.8)]) return;
    if (atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleHorror) return;

    int cnt = rand_int(5, 12);
    for (int i = 0; i < cnt && [self isAlive]; i++) {
        if (atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleHorror) return;
        if (rand_unit() < 0.25) {
            [self coldCathodeSpark];
        } else {
            [self starterArcStrike];
        }
        if (![self waitSec:rand_range(0.025, 0.14)]) return;
    }

    if (rand_unit() < 0.45 && [self isAlive] && !atomic_load(&_slapRequested)) {
        double hi = rand_range(450.0, 820.0);
        [_hw setNits:hi fade:0.003f snap:YES];
        audio_set_lamp((float)fmin(1.0, hi / 800.0), 0.48f);
        [self updateVisualLevel:0.95 warm:0.0 status:@"💡 惨白强光硬撑一瞬（强嗡鸣）"
                       nitsText:[NSString stringWithFormat:@"%d nits", (int)llround(hi)]];
        if (![self waitSec:rand_range(0.25, 0.9)]) return;
        [self buzzTremorBase:400.0 bursts:rand_int(3, 6)];
        [self lampOffFade:0.05f shutoffSound:YES status:@"⬛ 瞬间归于死黑..."];
    }
}

- (void)stepSubtle {
    double baseNits = 220.0;
    [self lampSteadyNits:baseNits buzz:0.05f fade:0.04f snap:NO status:@"💡 看似正常亮着（轻柔 100Hz 嗡鸣）"];
    if (![self waitSec:rand_range(1.8, 4.8)]) return;
    if (atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleSubtle) return;

    double r = rand_unit();
    if (r < 0.55) {
        [self buzzTremorBase:baseNits bursts:rand_int(1, 3)];
    } else if (r < 0.85) {
        [_hw setNits:70.0 fade:0.01f snap:NO];
        audio_set_lamp(0.14f, 0.55f);
        [self updateVisualLevel:0.15 warm:0.10 status:@"🌘 突然电压发虚骤暗..." nitsText:@"70 nits"];
        if (![self waitSec:rand_range(0.18, 0.45)]) return;
        [self starterArcStrike];
    } else {
        [self lampOffFade:0.04f shutoffSound:YES status:@"💀 突然黑掉重打火！"];
        if (![self waitSec:rand_range(0.3, 0.8)]) return;
        [self starterArcStrike];
        if (![self waitSec:0.07]) return;
        [self buzzTremorBase:baseNits bursts:4];
    }
}

- (void)stepShortCircuit {
    [self buzzTremorBase:340.0 bursts:rand_int(6, 12)];
    if (![self isAlive] || atomic_load(&_slapRequested) || (LampStyle)atomic_load(&_style) != LampStyleShort) return;
    if (rand_unit() < 0.45) {
        [self starterArcStrike];
    }
    if (rand_unit() < 0.30) {
        [self lampOffFade:0.015f shutoffSound:YES status:@"⚡ 线路短路瞬间断电！"];
        [self waitSec:rand_range(0.18, 0.55)];
    }
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        LogoTubeAppDelegate *delegate = [[LogoTubeAppDelegate alloc] init];
        [app setDelegate:delegate];
        [app run];
    }
    return 0;
}
