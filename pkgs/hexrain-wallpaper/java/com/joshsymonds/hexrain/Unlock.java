package com.joshsymonds.hexrain;

/** Stage 2 is the wall, 3 the desktop. Time keeps advancing behind opaque apps. */
final class Unlock {
    private final double duration;
    private boolean locked;
    private double start = Double.NEGATIVE_INFINITY;

    Unlock(double seconds) {
        duration = seconds;
    }

    void setLocked(boolean showWall, double now) {
        if (locked && !showWall) {
            start = now;
        }
        locked = showWall;
    }

    float stage(double now) {
        return locked ? 2f : (float) (2 + Math.min(1, Math.max(0, now - start) / duration));
    }
}
