#include "../Helper/Core/Scroll/RingWebKitGlide.h"

#include <assert.h>
#include <stdio.h>

static const uint64_t kFrameNs = 1000000000 / 120;
static uint64_t now = 1000000000;

static MFWebKitGlideSteps report(MFWebKitGlide *glide, int64_t dy) {
    now += kFrameNs;
    return MFWebKitGlideReport(glide, 0, dy, false, now);
}

static MFWebKitGlideSteps ringReport(MFWebKitGlide *glide, int64_t dx, int64_t dy) {
    now += kFrameNs;
    return MFWebKitGlideReport(glide, dx, dy, true, now);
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

static MFWebKitGlide settlingFlick(void) {
    MFWebKitGlide glide = {0};
    repeat(&glide, -90, 20);
    for (int64_t dy = -80; dy < 0 && !glide.isSettling; dy = dy * 4 / 5) report(&glide, dy);
    assert(glide.isSettling);
    return glide;
}

static void testAFlickSettlesUntilTheRingTurnsAgain(void) {
    MFWebKitGlide glide = settlingFlick();
    assert(report(&glide, -1).count == 0);
    MFWebKitGlideSteps out = report(&glide, 30);
    assert(has(out, kMFWebKitGlideStop) && has(out, kMFWebKitGlideFingerDown) && !glide.isSettling);
}

static void testSlowTurningIsFollowedOnceTheFlickHasSettled(void) {
    MFWebKitGlide glide = settlingFlick();
    uint64_t settledNs = now + kMFWebKitSettleNs;
    while (now + kFrameNs < settledNs) assert(ringReport(&glide, 0, -1).count == 0);
    assert(report(&glide, -1).count == 0);
    assert(has(ringReport(&glide, 0, -1), kMFWebKitGlideFingerDown));
    assert(has(ringReport(&glide, 0, -1), kMFWebKitGlideFingerMove));
}

static void testTheOtherRingIsFollowedWhileAFlickSettles(void) {
    MFWebKitGlide glide = settlingFlick();
    assert(has(ringReport(&glide, -4, -1), kMFWebKitGlideFingerDown));

    glide = settlingFlick();
    MFWebKitGlideSteps out = ringReport(&glide, 4, -11);
    assert(has(out, kMFWebKitGlideFingerDown) && out.steps[out.count - 1].dx == 4);

    glide = (MFWebKitGlide){0};
    repeat(&glide, 90, 20);
    for (int i = 0; i < 6; i++) ringReport(&glide, 3, 3);
    for (int i = 0; i < 6; i++) assert(ringReport(&glide, 4, 0).count > 0);

    glide = (MFWebKitGlide){0};
    repeat(&glide, 90, 20);
    ringReport(&glide, 27, 26);
    for (int i = 0; i < 10; i++) assert(ringReport(&glide, 4, 0).count > 0);
}

static void testAFinishedGlideLeavesNothingBehind(void) {
    MFWebKitGlide finished = {0}, fresh = {0};
    repeat(&finished, -100, 20);
    MFWebKitGlideFinish(&finished);
    for (int i = 0; i < 5; i++) {
        now += kFrameNs;
        MFWebKitGlideSteps after = MFWebKitGlideReport(&finished, 0, -75, true, now);
        MFWebKitGlideSteps expected = MFWebKitGlideReport(&fresh, 0, -75, true, now);
        assert(after.count == expected.count);
        for (size_t j = 0; j < after.count; j++) {
            assert(after.steps[j].kind == expected.steps[j].kind);
            assert(after.steps[j].hardwareDy == expected.steps[j].hardwareDy);
        }
    }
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
    testSlowTurningIsFollowedOnceTheFlickHasSettled();
    testTheOtherRingIsFollowedWhileAFlickSettles();
    testAFinishedGlideLeavesNothingBehind();
    testQuietStepsNeverBeginAndDifferFromTheirNeighbours();
    puts("RingWebKitGlide tests passed");
    return 0;
}
