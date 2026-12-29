package com.joshsymonds.hexrain;

/** Stage 2 is the wall, 3 the desktop. Time keeps advancing behind opaque apps. */
final class Unlock {
    private final double duration;
    private enum State { WALL, DISMISSING, HOME }
    private State state = State.HOME;
    private double start = Double.NEGATIVE_INFINITY;
    private volatile long lastLeadMillis = -1;

    Unlock(double seconds) {
        duration = seconds;
    }

    void beginDismissal(double now) {
        if (state == State.WALL) {
            state = State.DISMISSING;
            start = now;
        }
    }

    void refreshLocked(boolean locked, double now) {
        // Visibility can return while the departing keyguard still reports locked.
        if (!locked || state != State.DISMISSING) {
            setLocked(locked, now);
        }
    }

    void setLocked(boolean locked, double now) {
        if (locked) {
            state = State.WALL;
        } else if (state != State.HOME) {
            if (state == State.WALL) {
                start = now;
            }
            lastLeadMillis = Math.round((now - start) * 1000);
            state = State.HOME;
        }
    }

    long lastLeadMillis() {
        return lastLeadMillis;
    }

    float stage(double now) {
        return state == State.WALL ? 2f : (float) (2 + Math.min(1, Math.max(0, now - start) / duration));
    }

    /** Pace the scene and unlock together on the display's vsync timeline. */
    static final class FrameClock {
        static final long REDRAW = Long.MIN_VALUE;
        private static final long INTERVAL_NS = 1_000_000_000L / 60;
        private static final long SLACK_NS = 2_000_000L;
        private static final long DETAIL_FADE_NS = 100_000_000L;
        private long lastReducedNs = Long.MIN_VALUE;
        private long nextNs = Long.MIN_VALUE;
        private long lastElapsedNs;
        private long windowStartNs = Long.MIN_VALUE;
        private int intervals;
        private int streak;
        private boolean reduced;

        void reset() {
            nextNs = Long.MIN_VALUE;
            lastReducedNs = Long.MIN_VALUE;
            resetQuality();
        }

        private void resetQuality() {
            windowStartNs = Long.MIN_VALUE;
            intervals = 0;
            streak = 0;
            reduced = false;
        }

        // Reuse the last reduced turn for the first few native home frames.
        // Use elapsed time so redraws agree and a delayed return expires the
        // blend. Never carry a snapshot across a lock or a surface change.
        float turnOpacity(float stage, long vsyncNs) {
            if (reduceTransition(stage, vsyncNs)) {
                lastReducedNs = lastElapsedNs;
                return 1f;
            }
            if (stage < 3f || lastReducedNs == Long.MIN_VALUE
                    || lastElapsedNs - lastReducedNs >= DETAIL_FADE_NS) {
                lastReducedNs = Long.MIN_VALUE;
                return 0f;
            }
            float t = (float) (lastElapsedNs - lastReducedNs) / DETAIL_FADE_NS;
            return 1f - t * t * (3f - 2f * t);
        }

        boolean reduceTransition(float stage, long vsyncNs) {
            if (stage <= 2f || stage >= 3f) {
                resetQuality();
                return false;
            }
            if (vsyncNs == REDRAW) {
                return reduced;
            }
            // Measure six drawn intervals together to absorb uneven vsync
            // spacing. Require two slow windows to drop and five clean to recover.
            if (windowStartNs == Long.MIN_VALUE) {
                windowStartNs = vsyncNs;
            } else if (++intervals == 6) {
                long overrun = vsyncNs - windowStartNs - intervals * INTERVAL_NS;
                boolean change = reduced ? overrun <= 6_000_000L : overrun > 8_000_000L;
                streak = change ? streak + 1 : 0;
                if (streak == (reduced ? 5 : 2)) {
                    reduced = !reduced;
                    streak = 0;
                }
                windowStartNs = vsyncNs;
                intervals = 0;
            }
            return reduced;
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
