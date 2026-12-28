package com.joshsymonds.hexrain;

public final class UnlockTest {
    private UnlockTest() {}

    public static void main(String[] args) {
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
