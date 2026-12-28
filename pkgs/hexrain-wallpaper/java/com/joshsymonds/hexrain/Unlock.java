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

    /** Pace the scene and unlock together on the display's vsync timeline. */
    static final class FrameClock {
        private static final long INTERVAL_NS = 1_000_000_000L / 60;
        private static final long SLACK_NS = 2_000_000L;
        private long nextNs = Long.MIN_VALUE;
        private long lastElapsedNs;

        void reset() {
            nextNs = Long.MIN_VALUE;
        }

        boolean due(long vsyncNs) {
            if (vsyncNs + SLACK_NS < nextNs) {
                return false;
            }
            // Preserve the phase across uneven vsync spacing (e.g. 90 Hz).
            // After a stall, start fresh instead of drawing catch-up frames.
            if (nextNs == Long.MIN_VALUE || vsyncNs - nextNs >= INTERVAL_NS) {
                nextNs = vsyncNs;
            }
            nextNs += INTERVAL_NS;
            return true;
        }

        // A synchronous surface redraw can be newer than a queued vsync.
        double seconds(long elapsedNs, long callbackDelayNs) {
            lastElapsedNs = Math.max(lastElapsedNs, elapsedNs - Math.max(0, callbackDelayNs));
            return lastElapsedNs / 1e9;
        }
    }
}
