package com.joshsymonds.hexrain;

public final class UnlockTest {
    private UnlockTest() {}

    public static void main(String[] args) {
        for (int hz : new int[] {60, 90, 120, 144}) {
            Unlock.FrameClock pacing = new Unlock.FrameClock();
            int frames = 0;
            int previous = -1;
            for (int tick = 0; tick < hz * 3; tick++) {
                long vsync = tick * 1_000_000_000L / hz;
                if (pacing.due(vsync)) {
                    assert !pacing.reduceTransition(2.5f, vsync) : hz + " Hz false slowdown";
                    if (previous >= 0) {
                        int gap = tick - previous;
                        assert gap >= hz / 60 && gap <= (hz + 59) / 60 : hz + " Hz gap " + gap;
                    }
                    previous = tick;
                    frames++;
                }
            }
            assert frames == 180 : hz + " Hz drew " + frames;
            checkRecovery(hz);
        }
        checkTurnBudget();
        checkTransitionQuality();
        checkRepeatedMisses();
        checkPersistentDrops();
        checkDetailHandoff();
        checkKeyguardExit();
        Unlock.FrameClock clock = new Unlock.FrameClock();
        assert clock.due(0);
        assert !clock.due(8_333_333);
        assert clock.due(16_000_000); // Slightly early vsync.
        assert clock.due(500_000_000); // Stall.
        assert !clock.due(508_333_333);
        clock.reset();
        assert clock.due(509_000_000); // First frame on resume.
        assert clock.seconds(81_505_000_000L, 5_000_000) == 81.5;
        assert clock.seconds(81_506_000_000L, 0) == 81.506;
        assert clock.seconds(81_507_000_000L, 7_000_000) == 81.506;
        assert clock.seconds(150_001_000_000L, 1_000_000) == 150;

        Unlock turn = new Unlock(3);
        turn.setLocked(false, 0);
        assert turn.stage(0) == 3; // Starting on home.
        turn.setLocked(true, 1);
        assert turn.stage(80) == 2;
        turn.setLocked(false, 80);
        assert turn.stage(80) == 2;
        turn.setLocked(false, 81); // Visibility and user-present can arrive in either order.
        assert turn.stage(81.5) == 2.5;
        assert turn.stage(83) == 3;
        turn.setLocked(false, 100);
        assert turn.stage(100) == 3;
        turn.setLocked(true, 110);
        turn.setLocked(false, 115);
        turn.setLocked(true, 116);
        assert turn.stage(116) == 2;
        turn.setLocked(false, 120);
        assert turn.stage(150) == 3; // Unlocked into an opaque app, then returned home.
    }

    private static void checkTurnBudget() {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        int w = Unlock.turnExtent(1344);
        int h = Unlock.turnExtent(2992);
        assert w * h * 4 == 1344 * 2992;
        assert Unlock.turnExtent(1) == 1;
        assert Unlock.turnExtent(1081) == 541;
        assert clock.turnOpacity(2f, 0) == 0f;
        assert clock.turnOpacity(2.001f, Unlock.FrameClock.REDRAW) == 1f;
        for (int i = 0; i <= 6; i++) {
            assert clock.turnOpacity(2.5f, i * 33_333_333L) == 1f;
            assert clock.turnScale().pixels(w) == (i < 3 ? 672 : i < 6 ? 538 : 448);
            assert clock.turnScale().pixels(h) == (i < 3 ? 1496 : i < 6 ? 1197 : 998);
        }
        assert clock.turnOpacity(2f, 250_000_000L) == 0f;
        // Fade also applies to a smooth turn with no additional reductions.
        clock.seconds(1_000_000_000L, 0);
        assert clock.turnOpacity(2.99f, 1_000_000_000L) == 1f;
        clock.seconds(1_050_000_000L, 0);
        assert clock.turnOpacity(3f, 1_050_000_000L) == 0.5f;
    }

    private static void checkKeyguardExit() {
        Unlock turn = new Unlock(3);
        turn.setLocked(true, 0);
        turn.beginDismissal(1);
        turn.refreshLocked(true, 1.05); // Surface became visible before keyguard disappeared.
        turn.beginDismissal(1.1); // Duplicate wallpaper command.
        assert turn.stage(1.15) == 2.05f;
        turn.setLocked(false, 1.25); // USER_PRESENT confirms the original start.
        assert turn.lastLeadMillis() == 250;
        turn.beginDismissal(1.4); // Late command cannot replay the turn.
        assert turn.stage(2.5) == 2.5f;
        assert turn.stage(4) == 3f;

        turn.setLocked(true, 5);
        turn.beginDismissal(6);
        turn.setLocked(true, 6.1); // Screen off, keyguard reappeared or dismissal cancelled.
        assert turn.stage(7) == 2f;
        turn.refreshLocked(false, 8); // No command on this unlock.
        assert turn.stage(9.5) == 2.5f;
        assert turn.lastLeadMillis() == 0;
    }

    private static long slowTurn(Unlock.FrameClock clock) {
        long now = 0;
        for (int i = 0; i <= 12; i++) {
            assert clock.reduceTransition(2.5f, now) == (i == 12);
            now += 25_000_000L;
        }
        return now;
    }

    private static void checkRecovery(int hz) {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        long start = slowTurn(clock);
        int frames = 0;
        boolean reduced = true;
        for (int tick = 0; tick < hz; tick++) {
            long vsync = start + tick * 1_000_000_000L / hz;
            if (clock.due(vsync)) {
                reduced = clock.reduceTransition(2.5f, vsync);
                if (++frames < 30) assert reduced : "recovered too soon";
            }
        }
        assert !reduced : hz + " Hz failed to recover";
    }

    private static void checkDetailHandoff() {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        long now = slowTurn(clock);
        clock.seconds(now, 0);
        assert clock.turnOpacity(2.99f, now) == 1f;
        clock.seconds(now + 20_000_000L, 0);
        float start = clock.turnOpacity(3f, now + 20_000_000L);
        assert start < 1f && start > 0.5f;
        clock.seconds(now + 50_000_000L, 0);
        assert clock.turnOpacity(3f, Unlock.FrameClock.REDRAW) == 0.5f;
        clock.seconds(now + 100_000_000L, 0);
        assert clock.turnOpacity(3f, now + 100_000_000L) == 0f;

        for (boolean relock : new boolean[] {false, true}) {
            clock.reset();
            slowTurn(clock);
            assert clock.turnOpacity(2.99f, now) == 1f;
            if (relock) {
                assert clock.turnOpacity(2f, Unlock.FrameClock.REDRAW) == 0f;
            } else {
                clock.reset();
            }
            assert clock.turnOpacity(3f, Unlock.FrameClock.REDRAW) == 0f;
        }
    }

    private static void checkRepeatedMisses() {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        long now = 0;
        // A 30 fps plateau repeatedly misses the 60 fps budget. Avoid
        // spending the first 400 ms drawing every tile at native size.
        for (int i = 0; i < 3; i++) {
            assert !clock.reduceTransition(2.25f, now);
            now += 33_333_333L;
        }
        assert clock.reduceTransition(2.25f, now) : "three consecutive misses";
        assert clock.reduceTransition(2.25f, Unlock.FrameClock.REDRAW);
        assert !clock.reduceTransition(2f, now) : "lock must be native";
        assert !clock.reduceTransition(2.1f, now + 500_000_000L) : "new turn";

        clock.reset();
        // Neither redraws nor an isolated hitch count toward a streak.
        assert !clock.reduceTransition(2.5f, 0);
        assert !clock.reduceTransition(2.5f, 33_333_333L);
        assert !clock.reduceTransition(2.5f, Unlock.FrameClock.REDRAW);
        assert !clock.reduceTransition(2.5f, 66_666_666L);
        assert !clock.reduceTransition(2.5f, 83_333_333L);
        assert !clock.reduceTransition(2.5f, 116_666_666L);
        clock.reset();
        assert !clock.reduceTransition(2.5f, 200_000_000L);
    }

    private static void checkPersistentDrops() {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        long now = 0;
        for (int i = 0; i <= 6; i++) {
            clock.turnOpacity(2.5f, now);
            int expected = i < 3 ? 1344 : i < 6 ? 1076 : 896;
            assert clock.turnScale().pixels(1344) == expected : "resolution after " + i + " slow intervals";
            now += 33_333_333L;
        }
        clock.turnOpacity(2.5f, Unlock.FrameClock.REDRAW);
        assert clock.turnScale().pixels(2992) == 1995;
        assert clock.turnScale().pixels(1) == 1;
        now -= 33_333_333L;
        for (int i = 1; i <= 60; i++) {
            now += 16_666_667L;
            clock.turnOpacity(2.5f, now);
            int expected = i < 30 ? 896 : i < 60 ? 1076 : 1344;
            assert clock.turnScale().pixels(1344) == expected : "recovery after " + i + " clean intervals";
        }
        for (int i = 0; i < 6; i++) {
            now += 33_333_333L;
            clock.turnOpacity(2.5f, now);
        }
        assert clock.turnScale().pixels(1344) == 896;
        assert clock.turnOpacity(2f, now) == 0f;
        assert clock.turnScale().pixels(1344) == 1344;
    }

    private static void checkTransitionQuality() {
        Unlock.FrameClock clock = new Unlock.FrameClock();
        for (int i = 0; i < 30; i++) {
            long vsync = i * 16_666_667L + (i < 4 ? 0 : 100_000_000L);
            assert !clock.reduceTransition(2.5f, vsync) : "one stall";
        }
        clock.reset();
        long now = slowTurn(clock);
        for (int i = 0; i < 60; i++) {
            assert clock.reduceTransition(2.6f, Unlock.FrameClock.REDRAW);
            assert clock.reduceTransition(2.6f, now) : "borderline cadence";
            now += 17_800_000L;
        }
        assert !clock.reduceTransition(3f, now) : "first desktop frame";
        slowTurn(clock);
        assert !clock.reduceTransition(2f, Unlock.FrameClock.REDRAW) : "relocked";
        slowTurn(clock);
        clock.reset();
        assert !clock.reduceTransition(2.7f, now + 1_000_000_000L) : "resume";
    }
}
