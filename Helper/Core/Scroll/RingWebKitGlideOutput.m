//
// --------------------------------------------------------------------------
// RingWebKitGlideOutput.m
// Posts ring output as gestures and glides that WebKit draws itself.
// --------------------------------------------------------------------------
//

#import "RingWebKitGlideOutput.h"

#import "RingWebKitGlide.h"
#import "ScrollSyntheticEvent.h"
#import "MFHIDEventImports.h"
#import "Constants.h"

#import <mach/mach_time.h>
#import <time.h>

static const int64_t kMFSilenceBeforeFinishNs = 100 * NSEC_PER_MSEC;
static const int64_t kMFSettlingBeforeFinishNs = 900 * NSEC_PER_MSEC;

/// Undocumented fields that a Magic Mouse event also carries.
static const CGEventField kMFFieldIsFromDevice = 137;
static const CGEventField kMFFieldAcceleratedDeltaY = 176;
static const CGEventField kMFFieldAcceleratedDeltaX = 175;
static const CGEventField kMFFieldRawDeltaY = 178;
static const CGEventField kMFFieldRawDeltaX = 177;

static const uint32_t kMFHIDEventIsAccelerated = 0x10000;
static const double kMFAcceleratedPerRawDelta = 0.1;

typedef struct {
    int64_t scrollPhase;
    int64_t momentumPhase;
    uint16_t hidPhase;
    uint32_t hidMomentum;
} MFWebKitGlidePhases;

static const MFWebKitGlidePhases kMFWebKitGlidePhases[] = {
    [kMFWebKitGlideFingerDown] = {1, 0, 0x01, 0},
    [kMFWebKitGlideFingerMove] = {2, 0, 0x02, 0},
    [kMFWebKitGlideFingerLift] = {4, 0, 0x04, 0},
    [kMFWebKitGlideFingerUpIntoGlide] = {4, 0, 0x04, 8},
    [kMFWebKitGlideStart] = {0, 1, 0x20, 2},
    [kMFWebKitGlideContinue] = {0, 2, 0x10, 1},
    [kMFWebKitGlideStop] = {0, 3, 0x40, 4 | 16},
};

static uint64_t machTimeBeforeNow(double milliseconds) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ mach_timebase_info(&timebase); });
    return mach_absolute_time() - (uint64_t)(milliseconds * NSEC_PER_MSEC * timebase.denom / timebase.numer);
}

static IOHIDEventRef createHIDScroll(MFWebKitGlideStep step, double scale, uint32_t options, uint64_t senderID) {
    IOHIDEventRef event = IOHIDEventCreateScrollEvent(
        kCFAllocatorDefault, machTimeBeforeNow(step.hardwareAgeMs),
        step.hardwareDx * scale, step.hardwareDy * scale, 0, options);
    IOHIDEventSetPhase(event, kMFWebKitGlidePhases[step.kind].hidPhase);
    IOHIDEventSetScrollMomentum(event, kMFWebKitGlidePhases[step.kind].hidMomentum);
    IOHIDEventSetSenderID(event, senderID);
    return event;
}

static void attachHIDScroll(CGEventRef event, MFWebKitGlideStep step, uint64_t senderID) {
    IOHIDEventRef raw = createHIDScroll(step, 1, 0, senderID);
    if (step.dx != 0 || step.dy != 0) {
        IOHIDEventRef accelerated = createHIDScroll(
            step, kMFAcceleratedPerRawDelta, kMFHIDEventIsAccelerated, senderID);
        IOHIDEventAppendEvent(raw, accelerated, 0);
        CFRelease(accelerated);
    }
    SLEventSetIOHIDEvent(event, raw);
    CFRelease(raw);
}

static CGEventRef createEvent(MFWebKitGlideStep step, uint64_t senderID) {
    CGEventRef event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, 0, 0);
    MFScrollMarkSyntheticEvent(event);
    CGEventSetFlags(event, CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState));

    double dyLines = step.dy / 10.0, dxLines = step.dx / 10.0;
    CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1, step.dy / 10);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2, step.dx / 10);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1, step.dy);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2, step.dx);
    CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1, dyLines);
    CGEventSetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2, dxLines);
    CGEventSetDoubleValueField(event, kMFFieldAcceleratedDeltaY, dyLines);
    CGEventSetDoubleValueField(event, kMFFieldAcceleratedDeltaX, dxLines);
    CGEventSetDoubleValueField(event, kMFFieldRawDeltaY, step.dy);
    CGEventSetDoubleValueField(event, kMFFieldRawDeltaX, step.dx);

    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, kMFWebKitGlidePhases[step.kind].scrollPhase);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventMomentumPhase, kMFWebKitGlidePhases[step.kind].momentumPhase);
    CGEventSetIntegerValueField(event, (CGEventField)kMFCGEventFieldSenderID, (int64_t)senderID);
    CGEventSetIntegerValueField(event, kMFFieldIsFromDevice, 1);
    attachHIDScroll(event, step, senderID);

    if (step.isNudged) {
        CGPoint location = CGEventGetLocation(event);
        CGEventSetLocation(event, CGPointMake(location.x + 1, location.y));
    }
    return event;
}

@implementation RingWebKitGlideOutput {
    dispatch_queue_t _queue;
    dispatch_source_t _finishTimer;
    MFWebKitGlide _glide;
    uint64_t _senderID;
    uint64_t _lastSequence;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    self = [super init];
    if (self) {
        _queue = queue;
        _finishTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        __weak RingWebKitGlideOutput *weakSelf = self;
        dispatch_source_set_event_handler(_finishTimer, ^{ [weakSelf finish_Unsafe]; });
        dispatch_source_set_timer(_finishTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(_finishTimer);
    }
    return self;
}

- (void)send_UnsafeWithDx:(int64_t)dx dy:(int64_t)dy senderID:(uint64_t)senderID sequence:(uint64_t)sequence {
    bool isNewRingReport = sequence != _lastSequence;
    _lastSequence = sequence;
    _senderID = senderID;
    [self post_Unsafe:MFWebKitGlideReport(
        &_glide, dx, dy, isNewRingReport, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))];
    int64_t delay = _glide.isSettling ? kMFSettlingBeforeFinishNs : kMFSilenceBeforeFinishNs;
    dispatch_source_set_timer(_finishTimer, dispatch_time(DISPATCH_TIME_NOW, delay), DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
}

- (void)finish {
    dispatch_async(_queue, ^{ [self finish_Unsafe]; });
}

- (void)finish_Unsafe {
    [self post_Unsafe:MFWebKitGlideFinish(&_glide)];
}

/// Not at the HID tap: an event posted there can move the pointer, and nudged events sit a point beside it.
- (void)post_Unsafe:(MFWebKitGlideSteps)steps {
    for (size_t i = 0; i < steps.count; i++) {
        CGEventRef event = createEvent(steps.steps[i], _senderID);
        CGEventPost(kCGSessionEventTap, event);
        CFRelease(event);
    }
}

@end
