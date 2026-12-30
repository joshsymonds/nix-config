package com.joshsymonds.hexrain;

import android.content.res.AssetManager;
import android.opengl.GLES30;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/** Hexrain Satin passes. All calls require a current GLES 3 context. */
final class Renderer {
    // Full-screen triangle. Into the pre-pass textures, qt_TexCoord0 row 0 is
    // texture row 0 (what the main pass samples); on screen, qt_TexCoord0
    // runs top-down as in a Qt item.
    private static final String TEXTURE_VERTEX = vertex("p.y");
    private static final String SCREEN_VERTEX = vertex("1.0 - p.y");
    // The reduced turn is already in screen orientation. Use the same
    // bilinear reconstruction during the turn and the handoff to home.
    private static final String TURN_FRAGMENT = "#version 300 es\n"
        + "precision highp float;\n"
        + "in vec2 qt_TexCoord0;\n"
        + "uniform highp sampler2D turnTex;\n"
        + "uniform vec2 drawnSize;\n"
        + "out vec4 color;\n"
        + "void main() {\n"
        // Clamp to the last drawn texel centre so filtering never reaches
        // stale pixels outside the smaller viewport.
        + "    vec2 p = min(qt_TexCoord0 * drawnSize, drawnSize - 0.5);\n"
        + "    color = texture(turnTex, p / vec2(textureSize(turnTex, 0)));\n"
        + "}\n";

    private static String vertex(String y) {
        return "#version 300 es\n"
            + "out vec2 qt_TexCoord0;\n"
            + "void main() {\n"
            + "    vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));\n"
            + "    qt_TexCoord0 = vec2(p.x, " + y + ");\n"
            + "    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);\n"
            + "}\n";
    }

    private final Pass cells;
    private final Pass light;
    private final Pass main;
    private final Pass desktop;
    private final Pass scatter;
    private final Pass presentTurn;
    private final int drawnSize;
    private final int vertexArray;
    // The cell data (heights, orientations, reach) wants full float; half
    // float is the fallback where float32 isn't colour-renderable.
    private final int cellFormat;

    private Scene.Frame frame;
    private HexrainGrid grid;
    private boolean scatterDrawn;
    private boolean desktopDrawn;
    private int width;
    private int height;
    private Target cellTarget;
    private Target lightTarget;
    private Target scatterTarget;
    private Target turnTarget;

    Renderer(AssetManager assets) throws IOException {
        cells = new Pass(TEXTURE_VERTEX, read(assets, "chrome_hexrain_cells.frag"));
        light = new Pass(TEXTURE_VERTEX, read(assets, "chrome_hexrain_light.frag"));
        main = new Pass(SCREEN_VERTEX, read(assets, "chrome_hexrain.frag"));
        desktop = new Pass(SCREEN_VERTEX, read(assets, "chrome_hexrain_desktop.frag"));
        scatter = new Pass(TEXTURE_VERTEX, read(assets, "chrome_hexrain_scatter.frag"));
        presentTurn = new Pass(TEXTURE_VERTEX, TURN_FRAGMENT);
        presentTurn.sampler("turnTex", 0);
        drawnSize = GLES30.glGetUniformLocation(presentTurn.program, "drawnSize");
        int[] ids = new int[1];
        GLES30.glGenVertexArrays(1, ids, 0);
        vertexArray = ids[0];
        String extensions = GLES30.glGetString(GLES30.GL_EXTENSIONS);
        cellFormat = extensions != null && extensions.contains("GL_EXT_color_buffer_float")
            ? GLES30.GL_RGBA32F : GLES30.GL_RGBA16F;
    }

    /** Sizes the pre-pass textures for a `width` × `height` screen showing `scene`. */
    void resize(Scene scene, int width, int height) {
        HexrainGrid next = new HexrainGrid((float) scene.get("cellSize"), width, height);
        frame = scene.new Frame(next);
        cells.configure(frame);
        light.configure(frame);
        main.configure(frame);
        desktop.configure(frame);
        scatter.configure(frame);
        // Surface recreation can leave both the context and texture sizes intact.
        if (grid != null && this.width == width && this.height == height
                && grid.cols == next.cols && grid.rows == next.rows) {
            return;
        }
        grid = next;
        this.width = width;
        this.height = height;
        if (cellTarget != null) {
            cellTarget.release();
            lightTarget.release();
            scatterTarget.release();
            turnTarget.release();
        }
        cellTarget = new Target(grid.cols * HexrainGrid.CELL_TEXELS, grid.rows, cellFormat, GLES30.GL_NEAREST);
        lightTarget = new Target(grid.lightCols * HexrainGrid.LIGHT_BLOCKS, grid.lightRows,
                                 GLES30.GL_RGBA16F, GLES30.GL_LINEAR);
        scatterTarget = new Target((width + 3) / 4, (height + 3) / 4,
                                   GLES30.GL_RGBA16F, GLES30.GL_LINEAR);
        turnTarget = new Target(Unlock.turnExtent(width), Unlock.turnExtent(height),
                                GLES30.GL_RGBA8, GLES30.GL_LINEAR);
    }

    /** Draws the frame at scene time `t` (seconds) into the current surface. */
    void draw(double t, float stage, float turnOpacity, Unlock.TurnScale scale) {
        boolean turning = stage > 2f && stage < 3f;
        int w = turning ? scale.pixels(turnTarget.width) : width;
        int h = turning ? scale.pixels(turnTarget.height) : height;
        // Give both the cell bounds and the edge filter the actual footprint.
        frame.update(t, stage, Math.max((float) width / w, (float) height / h));
        GLES30.glDisable(GLES30.GL_BLEND);
        GLES30.glDisable(GLES30.GL_DEPTH_TEST);
        GLES30.glBindVertexArray(vertexArray);

        cellTarget.bind();
        cells.run();
        lightTarget.bind();
        light.run();

        GLES30.glActiveTexture(GLES30.GL_TEXTURE1);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, cellTarget.texture);
        GLES30.glActiveTexture(GLES30.GL_TEXTURE2);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, lightTarget.texture);
        // Drivers can defer work until the first draw. On the wall, exercise
        // the unlock programs once per context at one pixel each. The real
        // passes overwrite both pixels before either can become visible.
        if (turning || (stage == 2f && !scatterDrawn)) {
            scatterTarget.bind();
            if (stage == 2f) {
                GLES30.glViewport(0, 0, 1, 1);
            }
            scatter.run();
            scatterDrawn = true;
        }
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0);
        GLES30.glActiveTexture(GLES30.GL_TEXTURE3);
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, scatterTarget.texture);
        if (stage == 2f && !desktopDrawn) {
            GLES30.glViewport(0, 0, 1, 1);
            desktop.run();
            desktopDrawn = true;
        }
        if (turning) {
            // All scales share one allocation. The presentation program
            // retains the last viewport size through the fade to native home.
            turnTarget.bind();
            GLES30.glViewport(0, 0, w, h);
            main.run();
            presentTurn.use();
            GLES30.glUniform2f(drawnSize, w, h);
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0);
        } else {
            GLES30.glViewport(0, 0, width, height);
            if (stage >= 3f) {
                desktop.run();
                desktopDrawn = true;
            } else {
                main.run();
            }
        }
        if (turnOpacity > 0f) {
            GLES30.glViewport(0, 0, width, height);
            GLES30.glActiveTexture(GLES30.GL_TEXTURE0);
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, turnTarget.texture);
            if (turnOpacity < 1f) {
                GLES30.glEnable(GLES30.GL_BLEND);
                GLES30.glBlendColor(0f, 0f, 0f, turnOpacity);
                GLES30.glBlendFunc(GLES30.GL_CONSTANT_ALPHA, GLES30.GL_ONE_MINUS_CONSTANT_ALPHA);
            }
            presentTurn.run();
        }
    }

    private static String read(AssetManager assets, String name) throws IOException {
        try (InputStream in = assets.open(name)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = in.read(buf)) > 0; ) {
                out.write(buf, 0, n);
            }
            return out.toString(StandardCharsets.UTF_8.name());
        }
    }

    /** A linked program and its active uniforms (qsb names the members of the Hexrain uniform block ubuf.*). */
    private static final class Pass {
        final int program;
        final String[] keys;
        final int[] locations;
        final int[] types;
        final int[] changing;
        final float[][] values;
        int changingCount;

        Pass(String vertexSource, String fragmentSource) {
            int vertex = compile(GLES30.GL_VERTEX_SHADER, vertexSource);
            int fragment = compile(GLES30.GL_FRAGMENT_SHADER, fragmentSource);
            program = GLES30.glCreateProgram();
            GLES30.glAttachShader(program, vertex);
            GLES30.glAttachShader(program, fragment);
            GLES30.glLinkProgram(program);
            GLES30.glDeleteShader(vertex);
            GLES30.glDeleteShader(fragment);
            int[] status = new int[1];
            GLES30.glGetProgramiv(program, GLES30.GL_LINK_STATUS, status, 0);
            if (status[0] == 0) {
                throw new IllegalStateException("link failed: " + GLES30.glGetProgramInfoLog(program));
            }
            use();
            sampler("cellTex", 1);
            sampler("lightTex", 2);
            sampler("scatterTex", 3);
            int[] count = new int[1];
            GLES30.glGetProgramiv(program, GLES30.GL_ACTIVE_UNIFORMS, count, 0);
            keys = new String[count[0]];
            locations = new int[count[0]];
            types = new int[count[0]];
            changing = new int[count[0]];
            values = new float[count[0]][];
            int[] size = new int[1];
            int[] type = new int[1];
            for (int u = 0; u < count[0]; u++) {
                String name = GLES30.glGetActiveUniform(program, u, size, 0, type, 0);
                keys[u] = name.startsWith("ubuf.") ? name.substring(5) : name;
                locations[u] = GLES30.glGetUniformLocation(program, name);
                types[u] = type[0];
            }
        }

        private static int compile(int kind, String source) {
            int shader = GLES30.glCreateShader(kind);
            GLES30.glShaderSource(shader, source);
            GLES30.glCompileShader(shader);
            int[] status = new int[1];
            GLES30.glGetShaderiv(shader, GLES30.GL_COMPILE_STATUS, status, 0);
            if (status[0] == 0) {
                String log = GLES30.glGetShaderInfoLog(shader);
                GLES30.glDeleteShader(shader);
                throw new IllegalStateException("compile failed: " + log);
            }
            return shader;
        }

        void use() {
            GLES30.glUseProgram(program);
        }

        void sampler(String name, int unit) {
            GLES30.glUniform1i(GLES30.glGetUniformLocation(program, name), unit);
        }

        /** Uniforms persist per program. Clocks, stage, sample pitch and sun slots change each frame. */
        void configure(Scene.Frame frame) {
            use();
            changingCount = 0;
            for (int u = 0; u < keys.length; u++) {
                float[] value = frame.changing.get(keys[u]);
                if (value != null) {
                    changing[changingCount++] = u;
                    values[u] = value;
                } else {
                    value = frame.fixed.get(keys[u]);
                    if (value != null) {
                        upload(u, value);
                    }
                }
            }
        }

        private void upload(int u, float[] v) {
            switch (types[u]) {
                case GLES30.GL_FLOAT:
                    GLES30.glUniform1f(locations[u], v[0]);
                    break;
                case GLES30.GL_FLOAT_VEC3:
                    GLES30.glUniform3f(locations[u], v[0], v[1], v[2]);
                    break;
                case GLES30.GL_FLOAT_VEC4:
                    GLES30.glUniform4f(locations[u], v[0], v[1], v[2], v[3]);
                    break;
                case GLES30.GL_FLOAT_MAT4:
                    GLES30.glUniformMatrix4fv(locations[u], 1, false, v, 0);
                    break;
                default:
                    break;
            }
        }

        void run() {
            use();
            for (int i = 0; i < changingCount; i++) {
                int u = changing[i];
                upload(u, values[u]);
            }
            GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
        }
    }

    /** A texture with a framebuffer rendering into it. */
    private static final class Target {
        final int texture;
        final int framebuffer;
        final int width;
        final int height;

        Target(int width, int height, int format, int filter) {
            this.width = width;
            this.height = height;
            int[] ids = new int[1];
            GLES30.glGenTextures(1, ids, 0);
            texture = ids[0];
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texture);
            GLES30.glTexStorage2D(GLES30.GL_TEXTURE_2D, 1, format, width, height);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, filter);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, filter);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE);
            GLES30.glGenFramebuffers(1, ids, 0);
            framebuffer = ids[0];
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, framebuffer);
            GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0,
                                          GLES30.GL_TEXTURE_2D, texture, 0);
            int status = GLES30.glCheckFramebufferStatus(GLES30.GL_FRAMEBUFFER);
            if (status != GLES30.GL_FRAMEBUFFER_COMPLETE) {
                throw new IllegalStateException("framebuffer incomplete: 0x" + Integer.toHexString(status));
            }
        }

        void bind() {
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, framebuffer);
            GLES30.glViewport(0, 0, width, height);
        }

        void release() {
            GLES30.glDeleteFramebuffers(1, new int[] {framebuffer}, 0);
            GLES30.glDeleteTextures(1, new int[] {texture}, 0);
        }
    }
}
