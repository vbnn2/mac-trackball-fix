//
// --------------------------------------------------------------------------
// VolumeStepFilterTests.c
// Standalone deterministic regression checks. Run with:
//   clang -std=c11 Tests/VolumeStepFilterTests.c -o /tmp/volume-step-tests
//   /tmp/volume-step-tests
// --------------------------------------------------------------------------
//

#include <assert.h>
#include <stdio.h>

#include "../Helper/Core/Actions/VolumeStepFilter.h"

static int acceptedCount(MFVolumeStepFilter *filter, double start, int presses, double interval, int direction) {
    int accepted = 0;
    for (int i = 0; i < presses; i++) {
        accepted += MFVolumeStepFilterAccept(filter, start + i * interval, direction);
    }
    return accepted;
}

static void testBurstIsThinnedToOneStepPerInterval(void) {
    /// Captured 2026-11-06: one slow ring turn sent 12 presses 20-35ms apart.
    MFVolumeStepFilter filter = {0};
    assert(acceptedCount(&filter, 100.0, 12, 0.03, +1) == 3);
}

static void testReversalInsideBurstTailIsIgnored(void) {
    MFVolumeStepFilter filter = {0};
    acceptedCount(&filter, 100.0, 12, 0.03, +1);
    assert(acceptedCount(&filter, 100.36, 3, 0.02, -1) == 0);
}

static void testDeliberateReversalAfterQuietIsAccepted(void) {
    MFVolumeStepFilter filter = {0};
    acceptedCount(&filter, 100.0, 12, 0.03, +1);
    assert(MFVolumeStepFilterAccept(&filter, 100.34 + kMFVolumeStepReverseQuiet, -1));
}

static void testContinuousReversalIsAcceptedOnceOldDirectionGoesQuiet(void) {
    MFVolumeStepFilter filter = {0};
    acceptedCount(&filter, 100.0, 12, 0.03, +1);
    assert(acceptedCount(&filter, 100.36, 30, 0.03, -1) > 0);
}

static void testSeparateClicksAreAllAccepted(void) {
    MFVolumeStepFilter filter = {0};
    assert(acceptedCount(&filter, 100.0, 5, 0.25, -1) == 5);
}

int main(void) {
    testBurstIsThinnedToOneStepPerInterval();
    testReversalInsideBurstTailIsIgnored();
    testDeliberateReversalAfterQuietIsAccepted();
    testContinuousReversalIsAcceptedOnceOldDirectionGoesQuiet();
    testSeparateClicksAreAllAccepted();
    puts("VolumeStepFilterTests passed");
    return 0;
}
