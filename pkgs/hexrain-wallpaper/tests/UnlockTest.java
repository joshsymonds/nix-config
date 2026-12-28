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
                    if (previous >= 0) {
                        int gap = tick - previous;
                        assert gap >= hz / 60 && gap <= (hz + 59) / 60 : hz + " Hz gap " + gap;
                    }
                    previous = tick;
                    frames++;
                }
            }
            assert frames == 180 : hz + " Hz drew " + frames;
        }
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
}
