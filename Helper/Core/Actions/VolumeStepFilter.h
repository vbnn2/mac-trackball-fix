//
// --------------------------------------------------------------------------
// VolumeStepFilter.h
// Pure policy for thinning bursts of volume key actions.
// --------------------------------------------------------------------------
//

#ifndef VolumeStepFilter_h
#define VolumeStepFilter_h

#include <stdbool.h>

/// A TB800 ring remapped to buttons delivers ~20ms bursts of 10+ presses per slow turn, with the opposite direction
/// mixed into the tail of a burst. One volume step per press makes the volume run away.
static const double kMFVolumeStepMinInterval = 0.1;
static const double kMFVolumeStepReverseQuiet = 0.3;

typedef struct {
    double lastAcceptedAt;
    double lastSameDirectionAt;
    int lastDirection;
} MFVolumeStepFilter;

static inline bool MFVolumeStepFilterAccept(MFVolumeStepFilter *filter, double now, int direction) {
    bool reversing = direction != filter->lastDirection;
    bool accept = now - filter->lastAcceptedAt >= kMFVolumeStepMinInterval
               && (!reversing || now - filter->lastSameDirectionAt >= kMFVolumeStepReverseQuiet);
    if (!reversing || accept) {
        filter->lastSameDirectionAt = now;
    }
    if (accept) {
        filter->lastAcceptedAt = now;
        filter->lastDirection = direction;
    }
    return accept;
}

#endif /* VolumeStepFilter_h */
