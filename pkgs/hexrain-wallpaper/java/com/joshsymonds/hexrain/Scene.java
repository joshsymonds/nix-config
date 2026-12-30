package com.joshsymonds.hexrain;

import java.util.HashMap;
import java.util.Map;

/**
 * The wallpaper's uniform values: Halmasuit’s Hexrain scene (wallpaper.json, baked in
 * at build time) fitted to a phone screen.
 *
 * <p>The scene was tuned on Gnomon for a 5120 px wide canvas at 1x scale.
 * Lengths that size the scales themselves (cell size, heights, thickness,
 * dome) are taken as dp, so the scales come out the size they are on the
 * desktop rather than a few phone pixels; lengths that set the perspective
 * (camera and front-sun heights) scale with the canvas, so the field is
 * seen at the same angles. The suns drift a fraction of the canvas per
 * second, and a phone canvas spans far fewer of those desktop-sized scales,
 * so their drift is sped up by the ratio to cross the scales at the
 * desktop's pace (their lifetimes stay). Everything else in the scene is
 * relative to the canvas or unitless already.
 */
final class Scene {
    private static final float DESKTOP_CANVAS = 5120f;
    private static final String[] SCALE_LENGTHS = {"cellSize", "heightRange", "slabThickness", "domeHeight"};
    private static final String[] VIEW_LENGTHS = {"cameraDistance", "frontSunHeight"};
    private static final String[] SUN_SPEEDS = {
        "backSunSpeed", "backNegSunSpeed", "frontSunSpeed", "frontNegSunSpeed", "fastBackSunSpeed",
    };

    private final Map<String, float[]> values;
    /** The harness.speed setting gives scene seconds per real second. */
    final double timeScale;

    /** `values` holds the scene's uniforms as stored in the scene (floats, colours as rgba). */
    Scene(Map<String, float[]> values, double timeScale) {
        this.values = values;
        this.timeScale = timeScale;
    }

    double get(String key) {
        float[] v = values.get(key);
        if (v == null) {
            throw new IllegalArgumentException("scene has no " + key);
        }
        return v[0];
    }

    /**
     * The uniforms for a `width` × `height` screen of `density` px per dp:
     * one surface showing the whole canvas, no bar zone (there's no DMS bar
     * on a phone).
     */
    Scene forScreen(int width, int height, float density) {
        Map<String, float[]> out = new HashMap<>(values);
        for (String key : SCALE_LENGTHS) {
            out.put(key, new float[] {(float) get(key) * density});
        }
        out.put("grainScale", new float[] {(float) get("grainScale") / density});
        float canvas = Math.max(width, height) / DESKTOP_CANVAS;
        for (String key : VIEW_LENGTHS) {
            out.put(key, new float[] {(float) get(key) * canvas});
        }
        // Desktop canvas over this one, both in dp: how many times fewer
        // scales the suns have to cross here.
        float sunPace = DESKTOP_CANVAS * density / Math.max(width, height);
        for (String key : SUN_SPEEDS) {
            out.put(key, new float[] {(float) get(key) * sunPace});
        }
        out.put("barZoneEnabled", new float[] {0f});
        out.put("iResolution", new float[] {width, height, 1f});
        out.put("windowGeom", new float[] {0f, 0f, width, height});
        out.put("qt_Opacity", new float[] {1f});
        out.put("qt_Matrix", new float[] {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1});
        return new Scene(out, timeScale);
    }

    /** Per-screen storage. Programs keep references to the changing arrays across draws. */
    final class Frame {
        final Map<String, float[]> fixed = new HashMap<>(values);
        final Map<String, float[]> changing = new HashMap<>();
        private final SunField suns;
        private final double heightDriftSpeed = get("heightDriftSpeed");
        private final double tiltDriftSpeed = get("tiltDriftSpeed");
        private final double backSunPaletteSpeed = get("backSunPaletteSpeed");
        private final double frontSunPaletteSpeed = get("frontSunPaletteSpeed");
        private final float[] time = scalar("iTime");
        private final float[] height = scalar("heightClock");
        private final float[] tilt = scalar("tiltClock");
        private final float[] back = scalar("backPaletteClock");
        private final float[] front = scalar("frontPaletteClock");
        private final float[] stage = scalar("hsStage");
        private final float[] pitch = scalar("turnPitch");

        private float[] scalar(String name) {
            float[] value = new float[1];
            changing.put(name, value);
            return value;
        }

        Frame(HexrainGrid grid) {
            suns = new SunField(Scene.this, this);
            fixed.put("gridCols", new float[] {grid.cols});
            fixed.put("gridRows", new float[] {grid.rows});
            fixed.put("gridMargin", new float[] {HexrainGrid.MARGIN});
            fixed.put("gridCellTexels", new float[] {HexrainGrid.CELL_TEXELS});
            fixed.put("lightCols", new float[] {grid.lightCols});
            fixed.put("lightRows", new float[] {grid.lightRows});
            fixed.put("lightTexelPx", new float[] {HexrainGrid.LIGHT_TEXEL_PX});
        }

        void update(double t, float hsStage, float turnPitch) {
            time[0] = (float) t;
            height[0] = (float) (t * heightDriftSpeed);
            tilt[0] = (float) (t * tiltDriftSpeed);
            back[0] = (float) (t * backSunPaletteSpeed);
            front[0] = (float) (t * frontSunPaletteSpeed);
            stage[0] = hsStage;
            pitch[0] = turnPitch;
            suns.update(t);
        }
    }
}
