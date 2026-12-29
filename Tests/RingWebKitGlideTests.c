#include "../Helper/Core/Scroll/RingWebKitGlide.h"

#include <assert.h>
#include <stdio.h>

static const uint64_t kFrameNs = 1000000000 / 120;
static uint64_t now = 1000000000;

static MFWebKitGlideSteps report(MFWebKitGlide *glide, int64_t dy) {
    now += kFrameNs;
    return MFWebKitGlideReport(glide, 0, dy, now);
}

static bool has(MFWebKitGlideSteps out, MFWebKitGlideStepKind kind) {
    for (size_t i = 0; i < out.count; i++) if (out.steps[i].kind == kind) return true;
    return false;
}

static void repeat(MFWebKitGlide *glide, int64_t dy, int count) {
    for (int i = 0; i < count; i++) report(glide, dy);
}

static void testSlowOutputIsAFingerAndIsLifted(void) {
    MFWebKitGlide glide = {0};
    assert(report(&glide, -4).steps[0].kind == kMFWebKitGlideFingerDown);
    MFWebKitGlideSteps out = report(&glide, -4);
    assert(out.count == 1 && out.steps[0].kind == kMFWebKitGlideFingerMove && out.steps[0].dy == -4);
    assert(has(MFWebKitGlideFinish(&glide), kMFWebKitGlideFingerLift));
    assert(MFWebKitGlideFinish(&glide).count == 0);
}

static void testFastOutputGlidesAndIsStopped(void) {
    MFWebKitGlide glide = {0};
    repeat(&glide, -40, 30);
    assert(glide.isGliding);
    assert(has(MFWebKitGlideFinish(&glide), kMFWebKitGlideStop));
    assert(MFWebKitGlideFinish(&glide).count == 0);
}

static void testAReversalGlidesTheNewWayAtOnce(void) {
    MFWebKitGlide glide = {0};
    repeat(&glide, -40, 30);
    MFWebKitGlideSteps out = report(&glide, 40);
    MFWebKitGlideStep start = out.steps[out.count - 1];
    assert(start.kind == kMFWebKitGlideStart && start.hardwareDy < 0);
}

static void testAFlickSettlesUntilTheRingTurnsAgain(void) {
    MFWebKitGlide glide = {0};
    repeat(&glide, -90, 20);
    for (int64_t dy = -80; dy < 0 && !glide.isSettling; dy = dy * 4 / 5) report(&glide, dy);
    assert(glide.isSettling);
    assert(report(&glide, -1).count == 0);
    MFWebKitGlideSteps out = report(&glide, 30);
    assert(has(out, kMFWebKitGlideStop) && has(out, kMFWebKitGlideFingerDown) && !glide.isSettling);
}

/// WebKit holds back frames for the page at a "began", and merges equal events in a row.
static void testQuietStepsNeverBeginAndDifferFromTheirNeighbours(void) {
    for (int64_t speed = 25; speed <= 300; speed += 5) {
        MFWebKitGlide glide = {0};
        MFWebKitGlideSteps out = {0};
        while (!has(out, kMFWebKitGlideStart)) out = report(&glide, -speed);
        for (size_t i = 0; i < out.count; i++) {
            assert(out.steps[i].kind != kMFWebKitGlideFingerDown);
            if (i > 0 && out.steps[i].kind == kMFWebKitGlideFingerMove)
                assert(out.steps[i].isNudged != out.steps[i - 1].isNudged);
        }
    }
}

int main(void) {
    testSlowOutputIsAFingerAndIsLifted();
    testFastOutputGlidesAndIsStopped();
    testAReversalGlidesTheNewWayAtOnce();
    testAFlickSettlesUntilTheRingTurnsAgain();
    testQuietStepsNeverBeginAndDifferFromTheirNeighbours();
    puts("RingWebKitGlide tests passed");
    return 0;
}
