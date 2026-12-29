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

    // The first moving frame already overlaps keyguard dismissal. Start
    // with one sample per 2x2 pixels, then adapt inside that allocation.
    static int turnExtent(int size) {
        return size / 2 + size % 2;
    }

    enum TurnScale {
        FULL(1, 1), REDUCED(4, 5), LOW(2, 3);

        private final int numerator;
        private final int denominator;

        TurnScale(int numerator, int denominator) {
            this.numerator = numerator;
            this.denominator = denominator;
        }

        int pixels(int size) {
            return (size * numerator + denominator - 1) / denominator;
        }
    }

    /** Pace the scene and unlock together on the display's vsync timeline. */
    static final class FrameClock {
        static final long REDRAW = Long.MIN_VALUE;
        private static final long INTERVAL_NS = 1_000_000_000L / 60;
        private static final long SLACK_NS = 2_000_000L;
        private static final long DETAIL_FADE_NS = 100_000_000L;
        private long lastTurnNs = Long.MIN_VALUE;
        private long nextNs = Long.MIN_VALUE;
        private long lastElapsedNs;
        private long windowStartNs = Long.MIN_VALUE;
        private long previousDrawNs = Long.MIN_VALUE;
        private int consecutiveMisses;
        private int intervals;
        private int streak;
        private TurnScale scale = TurnScale.FULL;

        TurnScale turnScale() {
            return scale;
        }

        void reset() {
            nextNs = Long.MIN_VALUE;
            lastTurnNs = Long.MIN_VALUE;
            resetQuality();
        }

        private void resetQuality() {
            windowStartNs = Long.MIN_VALUE;
            previousDrawNs = Long.MIN_VALUE;
            consecutiveMisses = 0;
            intervals = 0;
            streak = 0;
            scale = TurnScale.FULL;
        }

        // Reuse the last reduced turn for the first few native home frames.
        // Use elapsed time so redraws agree and a delayed return expires the
        // blend. Never carry a snapshot across a lock or a surface change.
        float turnOpacity(float stage, long vsyncNs) {
            reduceTransition(stage, vsyncNs);
            if (stage > 2f && stage < 3f) {
                lastTurnNs = lastElapsedNs;
                return 1f;
            }
            if (stage < 3f || lastTurnNs == Long.MIN_VALUE
                    || lastElapsedNs - lastTurnNs >= DETAIL_FADE_NS) {
                lastTurnNs = Long.MIN_VALUE;
                return 0f;
            }
            float t = (float) (lastElapsedNs - lastTurnNs) / DETAIL_FADE_NS;
            return 1f - t * t * (3f - 2f * t);
        }

        // Track additional reductions relative to the turn target.
        boolean reduceTransition(float stage, long vsyncNs) {
            if (stage <= 2f || stage >= 3f) {
                resetQuality();
                return false;
            }
            if (vsyncNs == REDRAW) {
                return scale != TurnScale.FULL;
            }
            // Three consecutive draws at roughly 30 fps merit an early
            // reduction. A single hitch or uneven 90 Hz cadence does not.
            if (scale != TurnScale.LOW && previousDrawNs != Long.MIN_VALUE
                    && vsyncNs - previousDrawNs >= 2 * INTERVAL_NS - SLACK_NS) {
                consecutiveMisses++;
            } else {
                consecutiveMisses = 0;
            }
            previousDrawNs = vsyncNs;
            if (consecutiveMisses == 3) {
                // Require a fresh streak at the reduced size before
                // cutting further. Count only actual drawn intervals.
                scale = scale == TurnScale.FULL ? TurnScale.REDUCED : TurnScale.LOW;
                consecutiveMisses = 0;
                windowStartNs = vsyncNs;
                intervals = 0;
                streak = 0;
                return true;
            }
            // Measure six drawn intervals together to absorb uneven vsync
            // spacing. Require two slow windows to drop and five clean to recover.
            if (windowStartNs == Long.MIN_VALUE) {
                windowStartNs = vsyncNs;
            } else if (++intervals == 6) {
                long overrun = vsyncNs - windowStartNs - intervals * INTERVAL_NS;
                boolean reduced = scale != TurnScale.FULL;
                boolean change = reduced ? overrun <= 6_000_000L : overrun > 8_000_000L;
                streak = change ? streak + 1 : 0;
                if (streak == (reduced ? 5 : 2)) {
                    scale = scale == TurnScale.REDUCED ? TurnScale.FULL : TurnScale.REDUCED;
                    consecutiveMisses = 0;
                    streak = 0;
                }
                windowStartNs = vsyncNs;
                intervals = 0;
            }
            return scale != TurnScale.FULL;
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
