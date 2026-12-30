//
// --------------------------------------------------------------------------
// RingWebKitGlide.h
// Pure decisions that turn ring output into glides WebKit draws itself.
// --------------------------------------------------------------------------
//

#ifndef RingWebKitGlide_h
#define RingWebKitGlide_h

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

/// WebKit draws a glide on every display frame, starting at a speed it reads from the hardware deltas and slowing it
/// down from there. A glide is therefore restarted before the slowdown shows, or as soon as the ring's speed has left
/// it. Speeds are points per output frame at 120 Hz; the tables and limits were measured in WebKit at that rate.

typedef enum {
    kMFWebKitGlideFingerDown,
    kMFWebKitGlideFingerMove,
    kMFWebKitGlideFingerLift,
    kMFWebKitGlideFingerUpIntoGlide,
    kMFWebKitGlideStart,
    kMFWebKitGlideContinue,
    kMFWebKitGlideStop,
} MFWebKitGlideStepKind;

typedef struct {
    MFWebKitGlideStepKind kind;
    int64_t dx;
    int64_t dy;
    double hardwareDx;
    double hardwareDy;
    double hardwareAgeMs;
    /// WebKit merges equal events in a row, so every other quiet one sits a point to the side.
    bool isNudged;
} MFWebKitGlideStep;

enum { kMFWebKitGlideMaxSteps = 7 };

typedef struct {
    size_t count;
    MFWebKitGlideStep steps[kMFWebKitGlideMaxSteps];
} MFWebKitGlideSteps;

typedef struct {
    bool isTouching;
    bool isGliding;
    bool isSettling;
    bool isVertical;
    int direction;
    double speed;
    double followedSpeed;
    double peakSpeed;
    double glideSpeed;
    double settleSpeed;
    double lowestSettlingSpeed;
    uint64_t glideStartNs;
    uint64_t lastReportNs;
} MFWebKitGlide;

static const double kMFWebKitGlideAbove = 20;
static const double kMFWebKitTouchBelow = 3;
static const double kMFWebKitFlickAbove = 60;
static const double kMFWebKitSettleBelow = 14;
static const double kMFWebKitSettleBoost = 1.3;
/// How long WebKit's own last glide moves the page.
static const uint64_t kMFWebKitSettleNs = 776 * 1000 * 1000;
static const double kMFWebKitEarlyRestartRatio = 1.4;
static const uint64_t kMFWebKitEarliestRestartNs = 24 * 1000 * 1000;
static const uint64_t kMFWebKitRestartNs = 100 * 1000 * 1000;
static const double kMFWebKitQuietDelta = 0.05;
static const double kMFWebKitQuietGapMs = 148;

typedef struct { double speed, hardwareDelta; } MFWebKitGlidePoint;

static const MFWebKitGlidePoint kMFWebKitStartTable[] = {
    {0, 0}, {10, 41}, {15, 52}, {20, 61}, {30, 77}, {45, 99}, {60, 119}, {75, 139},
    {75.01, 157}, {100, 193}, {130, 236}, {165, 288}, {165.01, 310}, {200, 369}, {250, 458}, {300, 551},
};
static const MFWebKitGlidePoint kMFWebKitSettleTable[] = {
    {0, 0}, {6, 19.7}, {8, 23}, {11, 27.9}, {15, 33.3}, {19, 38.1}, {25, 45},
};

static inline double MFWebKitHardwareDelta(const MFWebKitGlidePoint *table, size_t count, double speed) {
    size_t i = 1;
    while (i < count - 1 && table[i].speed <= speed) i++;
    MFWebKitGlidePoint a = table[i - 1], b = table[i];
    return a.hardwareDelta + (speed - a.speed) * (b.hardwareDelta - a.hardwareDelta) / (b.speed - a.speed);
}

static inline void MFWebKitAddStep(MFWebKitGlideSteps *out, MFWebKitGlideStepKind kind, int64_t dx, int64_t dy) {
    out->steps[out->count++] = (MFWebKitGlideStep){
        .kind = kind, .dx = dx, .dy = dy, .hardwareDx = -(double)dx, .hardwareDy = -(double)dy,
    };
}

/// A step that moves nothing itself, but whose hardware delta WebKit reads for the speed of the glide.
static inline void MFWebKitAddHardwareStep(MFWebKitGlideSteps *out, MFWebKitGlideStepKind kind, int64_t dx, int64_t dy,
                                           double hardwareDelta, double ageMs, bool isNudged) {
    double scale = hardwareDelta / fmax(1, fmax(llabs(dx), llabs(dy)));
    out->steps[out->count++] = (MFWebKitGlideStep){
        .kind = kind, .hardwareDx = -(double)dx * scale, .hardwareDy = -(double)dy * scale,
        .hardwareAgeMs = ageMs, .isNudged = isNudged,
    };
}

/// Quiet moves ahead of the glide replace the deltas WebKit would otherwise speed it up by.
static inline void MFWebKitAddGlide(MFWebKitGlideSteps *out, int64_t dx, int64_t dy, double speed) {
    int quietCount = speed < 75 ? 2 : speed < 165 ? 3 : 4;
    double oldestMs = (quietCount - 1) * kMFWebKitQuietGapMs;
    for (int i = 0; i <= quietCount; i++) {
        double ageMs = i == 0 ? oldestMs + 200 : oldestMs - (i - 1) * kMFWebKitQuietGapMs;
        MFWebKitAddHardwareStep(out, kMFWebKitGlideFingerMove, dx, dy, kMFWebKitQuietDelta, ageMs, i % 2 == 1);
    }
    MFWebKitAddStep(out, kMFWebKitGlideFingerUpIntoGlide, 0, 0);
    double delta = MFWebKitHardwareDelta(
        kMFWebKitStartTable, sizeof kMFWebKitStartTable / sizeof *kMFWebKitStartTable, speed);
    MFWebKitAddHardwareStep(out, kMFWebKitGlideStart, dx, dy, delta, 0, false);
}

/// The last glide of a flick, which WebKit slows down to a stop by itself.
static inline void MFWebKitAddSettlingGlide(MFWebKitGlideSteps *out, int64_t dx, int64_t dy, double speed) {
    MFWebKitAddHardwareStep(out, kMFWebKitGlideFingerMove, dx, dy, kMFWebKitQuietDelta, 190, false);
    MFWebKitAddHardwareStep(out, kMFWebKitGlideFingerMove, dx, dy, 19, 0, true);
    MFWebKitAddStep(out, kMFWebKitGlideFingerUpIntoGlide, 0, 0);
    double delta = MFWebKitHardwareDelta(
        kMFWebKitSettleTable, sizeof kMFWebKitSettleTable / sizeof *kMFWebKitSettleTable, speed);
    MFWebKitAddHardwareStep(out, kMFWebKitGlideStart, dx, dy, delta, 0, false);
}

/// A freely spinning ring keeps reporting while it slows down, so a new report ends the last glide of a flick only once
/// WebKit has finished drawing it.
static inline MFWebKitGlideSteps MFWebKitGlideReport(MFWebKitGlide *glide, int64_t dx, int64_t dy,
                                                     bool isNewRingReport, uint64_t ns) {
    MFWebKitGlideSteps out = {0};
    uint64_t gapNs = ns - (ns < glide->lastReportNs ? ns : glide->lastReportNs);
    glide->lastReportNs = ns;

    bool isVertical = llabs(dy) >= llabs(dx);
    int64_t main = isVertical ? dy : dx;
    int sign = (main > 0) - (main < 0);
    double size = (double)llabs(main);
    bool isReversed = sign * glide->direction < 0;
    bool isNewAxis = glide->direction != 0 && isVertical != glide->isVertical;
    if (sign != 0) glide->direction = sign;
    bool isOtherRingTurned = glide->isVertical ? dx != 0 : dy != 0;
    glide->isVertical = isVertical;

    glide->followedSpeed = isReversed || gapNs > 100 * 1000 * 1000 ? size : glide->followedSpeed * 0.6 + size * 0.4;
    glide->speed = isReversed || isNewAxis ? size : glide->speed * 0.7 + size * 0.3;
    bool isNewFlick = isReversed || isNewAxis || gapNs > 150 * 1000 * 1000;
    glide->peakSpeed = isNewFlick ? glide->speed : fmax(glide->peakSpeed, glide->speed);

    if (glide->isSettling) {
        bool isSlowedOnPurpose = ns - glide->glideStartNs > 250 * 1000 * 1000 && glide->speed > glide->settleSpeed * 0.7;
        glide->lowestSettlingSpeed = fmin(glide->lowestSettlingSpeed, glide->speed);
        bool isFading = glide->speed < glide->lowestSettlingSpeed * 1.25 + 1;
        bool isFollowedAgain = isNewRingReport && ns - glide->glideStartNs >= kMFWebKitSettleNs;
        if (!isReversed && !isOtherRingTurned && !isFollowedAgain && !isSlowedOnPurpose
            && gapNs < 150 * 1000 * 1000 && isFading) return out;
        glide->isSettling = false;
        glide->isGliding = false;
        glide->isTouching = true;
        glide->peakSpeed = glide->speed;
        MFWebKitAddStep(&out, kMFWebKitGlideStop, 0, 0);
        MFWebKitAddStep(&out, kMFWebKitGlideFingerDown, dx, dy);
        return out;
    }

    if (glide->peakSpeed >= kMFWebKitFlickAbove && !isReversed && glide->isGliding
        && (dx == 0 || dy == 0) && glide->speed < kMFWebKitSettleBelow) {
        glide->isSettling = true;
        glide->settleSpeed = glide->speed;
        glide->lowestSettlingSpeed = glide->speed;
        glide->glideStartNs = ns;
        MFWebKitAddSettlingGlide(&out, isVertical ? 0 : sign, isVertical ? sign : 0,
                                 glide->speed * kMFWebKitSettleBoost);
        return out;
    }

    if (glide->speed < (glide->isGliding ? kMFWebKitTouchBelow : kMFWebKitGlideAbove)) {
        MFWebKitAddStep(&out, glide->isTouching ? kMFWebKitGlideFingerMove : kMFWebKitGlideFingerDown, dx, dy);
        glide->isGliding = false;
        glide->isTouching = true;
        return out;
    }

    uint64_t ageNs = ns - glide->glideStartNs;
    double wanted = fmax(glide->followedSpeed, 1);
    bool hasLeftGlide = glide->isGliding && ageNs >= kMFWebKitEarliestRestartNs
        && fmax(wanted / glide->glideSpeed, glide->glideSpeed / wanted) > kMFWebKitEarlyRestartRatio;
    if (glide->isGliding && !isReversed && ageNs < kMFWebKitRestartNs && !hasLeftGlide) {
        MFWebKitAddStep(&out, kMFWebKitGlideContinue, dx, dy);
        return out;
    }

    glide->isTouching = false;
    glide->isGliding = true;
    glide->glideStartNs = ns;
    glide->glideSpeed = glide->followedSpeed;
    MFWebKitAddGlide(&out, dx, dy, glide->glideSpeed);
    return out;
}

/// Closes an open gesture or glide; WebKit waits for the end of either.
static inline MFWebKitGlideSteps MFWebKitGlideFinish(MFWebKitGlide *glide) {
    MFWebKitGlideSteps out = {0};
    if (glide->isGliding) MFWebKitAddStep(&out, kMFWebKitGlideStop, 0, 0);
    else if (glide->isTouching) MFWebKitAddStep(&out, kMFWebKitGlideFingerLift, 0, 0);
    *glide = (MFWebKitGlide){0};
    return out;
}

#endif /* RingWebKitGlide_h */
