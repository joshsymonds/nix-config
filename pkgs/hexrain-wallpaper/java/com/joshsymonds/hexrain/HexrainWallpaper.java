package com.joshsymonds.hexrain;

import android.app.KeyguardManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.graphics.PixelFormat;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLExt;
import android.opengl.EGLSurface;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.service.wallpaper.WallpaperService;
import android.util.Log;
import android.view.Choreographer;
import android.view.SurfaceHolder;
import java.io.ByteArrayOutputStream;
import java.io.FileDescriptor;
import java.io.IOException;
import java.io.InputStream;
import java.io.PrintWriter;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import org.json.JSONException;
import org.json.JSONObject;

/** Android live wallpaper using Halmasuit’s Hexrain bundle. */
public final class HexrainWallpaper extends WallpaperService {
    private static final String TAG = "hexrain";

    @Override
    public Engine onCreateEngine() {
        return new HexrainEngine();
    }

    /** Halmasuit’s wallpaper.json, baked into the APK at build time. */
    private Scene loadScene() throws IOException, JSONException {
        String text;
        try (InputStream in = getAssets().open("scene.json")) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = in.read(buf)) > 0; ) {
                out.write(buf, 0, n);
            }
            text = out.toString(StandardCharsets.UTF_8.name());
        }
        JSONObject json = new JSONObject(text);
        JSONObject shader = json.getJSONObject("shader");
        Map<String, float[]> values = new HashMap<>();
        for (Iterator<String> keys = shader.keys(); keys.hasNext(); ) {
            String key = keys.next();
            Object v = shader.get(key);
            if (v instanceof Number) {
                values.put(key, new float[] {((Number) v).floatValue()});
            } else if (v instanceof String && ((String) v).startsWith("#")) {
                int rgb = Integer.parseInt(((String) v).substring(1, 7), 16);
                values.put(key, new float[] {
                    ((rgb >> 16) & 0xff) / 255f, ((rgb >> 8) & 0xff) / 255f, (rgb & 0xff) / 255f, 1f,
                });
            }
        }
        return new Scene(values, json.getJSONObject("harness").optDouble("speed", 1.0));
    }

    /**
     * One wallpaper instance (the home/lock screen, or the picker's preview).
     * Renders on its own thread, 60 frames a second while visible (an even
     * divisor of 120 Hz panels): at 30 the suns' light visibly steps as it
     * crosses the scales. Nothing renders while hidden.
     */
    private final class HexrainEngine extends Engine implements Choreographer.FrameCallback {
        private final HandlerThread thread = new HandlerThread("hexrain");
        private Handler handler;

        private final KeyguardManager keyguard = getSystemService(KeyguardManager.class);
        private final Handler main = new Handler(getMainLooper());
        private final Runnable reconcile = () -> postLock(keyguard.isKeyguardLocked());
        private final BroadcastReceiver screenEvents = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                String action = intent.getAction();
                // Screen-off can precede keyguard. Prepare the wall without
                // scheduling a frame. User-present can precede visibility.
                if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                    postLock(true);
                } else if (Intent.ACTION_USER_PRESENT.equals(action)) {
                    postLock(false);
                } else {
                    refreshLock();
                }
            }
        };

        private void postLock(boolean locked) {
            main.removeCallbacks(reconcile);
            double now = SystemClock.elapsedRealtimeNanos() / 1e9;
            handler.post(() -> unlock.setLocked(locked, now));
        }

        private void refreshLock() {
            if (!isPreview()) {
                boolean locked = keyguard.isKeyguardLocked();
                if (!locked) {
                    main.removeCallbacks(reconcile);
                }
                double now = SystemClock.elapsedRealtimeNanos() / 1e9;
                handler.post(() -> unlock.refreshLocked(locked, now));
            }
        }

        @Override
        public Bundle onCommand(String action, int x, int y, int z, Bundle extras, boolean resultRequested) {
            // AOSP WallpaperManager's keyguard commands have no public SDK
            // constants. Treat them as visual hints. USER_PRESENT and the
            // normal visibility checks still work on builds without them.
            if (!isPreview() && "android.wallpaper.keyguardgoingaway".equals(action)) {
                double now = SystemClock.elapsedRealtimeNanos() / 1e9;
                handler.post(() -> unlock.beginDismissal(now));
                // If dismissal was cancelled silently, check once at the end
                // of the turn. No per-frame queries or extra rendering.
                if (!main.hasCallbacks(reconcile)) {
                    main.postDelayed(reconcile, Math.round(scene.get("flipDuration") * 1000));
                }
            } else if (!isPreview() && "android.wallpaper.keyguardappearing".equals(action)) {
                postLock(true);
            }
            return super.onCommand(action, x, y, z, extras, resultRequested);
        }

        @Override
        protected void dump(String prefix, FileDescriptor fd, PrintWriter out, String[] args) {
            super.dump(prefix, fd, out, args);
            if (unlock != null) {
                out.println(prefix + "Hexrain last dismissal lead (ms): " + unlock.lastLeadMillis());
            }
        }

        // Everything below is touched only on `thread`.
        private Unlock unlock;
        private Choreographer choreographer;
        private EGLDisplay display = EGL14.EGL_NO_DISPLAY;
        private EGLConfig config;
        private EGLContext context = EGL14.EGL_NO_CONTEXT;
        private EGLSurface surface = EGL14.EGL_NO_SURFACE;
        private Scene scene;
        private Renderer renderer;
        private boolean surfaceReady;
        private boolean visible;
        private boolean frameRequested;
        private final Unlock.FrameClock clock = new Unlock.FrameClock();

        @Override
        public void onCreate(SurfaceHolder holder) {
            super.onCreate(holder);
            holder.setFormat(PixelFormat.RGBX_8888);
            thread.start();
            handler = new Handler(thread.getLooper());
            runAndWait(() -> {
                choreographer = Choreographer.getInstance();
                try {
                    scene = loadScene();
                    unlock = new Unlock(scene.get("flipDuration"));
                } catch (IOException | JSONException e) {
                    throw new IllegalStateException("scene.json", e);
                }
                initEgl();
            });
            if (!isPreview()) {
                IntentFilter filter = new IntentFilter(Intent.ACTION_USER_PRESENT);
                filter.addAction(Intent.ACTION_SCREEN_OFF);
                filter.addAction(Intent.ACTION_SCREEN_ON);
                registerReceiver(screenEvents, filter);
                refreshLock();
            }
        }

        @Override
        public void onSurfaceCreated(SurfaceHolder holder) {
            super.onSurfaceCreated(holder);
            refreshLock();
            runAndWait(() -> createSurface(holder));
        }

        @Override
        public void onSurfaceChanged(SurfaceHolder holder, int format, int width, int height) {
            super.onSurfaceChanged(holder, format, width, height);
            runAndWait(() -> {
                clock.reset();
                float density = getResources().getDisplayMetrics().density;
                renderer.resize(scene.forScreen(width, height, density), width, height);
                surfaceReady = true;
                drawFrame(Unlock.FrameClock.REDRAW);
                requestFrame();
            });
        }

        @Override
        public void onSurfaceRedrawNeeded(SurfaceHolder holder) {
            super.onSurfaceRedrawNeeded(holder);
            runAndWait(() -> drawFrame(Unlock.FrameClock.REDRAW));
        }

        @Override
        public void onSurfaceDestroyed(SurfaceHolder holder) {
            runAndWait(this::destroySurface);
            super.onSurfaceDestroyed(holder);
        }

        @Override
        public void onVisibilityChanged(boolean visible) {
            if (visible) {
                refreshLock();
            }
            handler.post(() -> {
                if (!visible) {
                    clock.reset();
                }
                this.visible = visible;
                requestFrame();
            });
        }

        @Override
        public void onDestroy() {
            main.removeCallbacks(reconcile);
            if (!isPreview()) {
                unregisterReceiver(screenEvents);
            }
            runAndWait(this::release);
            thread.quitSafely();
            super.onDestroy();
        }

        @Override
        public void doFrame(long frameTimeNanos) {
            frameRequested = false;
            if (!visible || !surfaceReady) {
                return;
            }
            if (clock.due(frameTimeNanos)) {
                drawFrame(frameTimeNanos);
            }
            requestFrame();
        }

        private void requestFrame() {
            if (visible && !frameRequested && surfaceReady) {
                frameRequested = true;
                choreographer.postFrameCallback(this);
            }
        }

        private void initEgl() {
            display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
            int[] version = new int[2];
            if (!EGL14.eglInitialize(display, version, 0, version, 1)) {
                throw new IllegalStateException("eglInitialize: 0x" + Integer.toHexString(EGL14.eglGetError()));
            }
            int[] attribs = {
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_RENDERABLE_TYPE, EGLExt.EGL_OPENGL_ES3_BIT_KHR,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
                EGL14.EGL_NONE,
            };
            EGLConfig[] configs = new EGLConfig[1];
            int[] count = new int[1];
            if (!EGL14.eglChooseConfig(display, attribs, 0, configs, 0, 1, count, 0) || count[0] == 0) {
                throw new IllegalStateException("no GLES 3 window config");
            }
            config = configs[0];
            context = EGL14.eglCreateContext(display, config, EGL14.EGL_NO_CONTEXT,
                new int[] {EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE}, 0);
            if (context == EGL14.EGL_NO_CONTEXT) {
                throw new IllegalStateException("eglCreateContext: 0x" + Integer.toHexString(EGL14.eglGetError()));
            }
        }

        private void createSurface(SurfaceHolder holder) {
            surface = EGL14.eglCreateWindowSurface(display, config, holder.getSurface(),
                new int[] {EGL14.EGL_NONE}, 0);
            if (surface == EGL14.EGL_NO_SURFACE) {
                throw new IllegalStateException("eglCreateWindowSurface: 0x" + Integer.toHexString(EGL14.eglGetError()));
            }
            EGL14.eglMakeCurrent(display, surface, surface, context);
            if (renderer == null) {
                try {
                    renderer = new Renderer(getAssets());
                } catch (IOException e) {
                    throw new IllegalStateException("shader assets", e);
                }
            }
        }

        private void drawFrame(long vsyncNs) {
            if (!visible || !surfaceReady) {
                return;
            }
            // Choreographer uses nanoTime. Subtract callback latency from
            // the boot clock, which also includes time spent asleep.
            long callbackDelayNs = vsyncNs == Unlock.FrameClock.REDRAW ? 0 : System.nanoTime() - vsyncNs;
            double now = clock.seconds(SystemClock.elapsedRealtimeNanos(), callbackDelayNs);
            float stage = unlock.stage(now);
            float opacity = clock.turnOpacity(stage, vsyncNs);
            renderer.draw(now * scene.timeScale, stage, opacity, clock.turnScale());
            if (!EGL14.eglSwapBuffers(display, surface)) {
                Log.w(TAG, "eglSwapBuffers: 0x" + Integer.toHexString(EGL14.eglGetError()));
            }
        }

        private void destroySurface() {
            surfaceReady = false;
            clock.reset();
            if (surface != EGL14.EGL_NO_SURFACE) {
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
                EGL14.eglDestroySurface(display, surface);
                surface = EGL14.EGL_NO_SURFACE;
            }
        }

        // Destroying the context frees the renderer's GL objects with it. The
        // display stays initialised: the preview and the wallpaper share this
        // process, and terminating it would pull it from under the other.
        private void release() {
            destroySurface();
            if (context != EGL14.EGL_NO_CONTEXT) {
                EGL14.eglDestroyContext(display, context);
                context = EGL14.EGL_NO_CONTEXT;
            }
            renderer = null;
        }

        private void runAndWait(Runnable task) {
            CountDownLatch done = new CountDownLatch(1);
            RuntimeException[] failure = new RuntimeException[1];
            handler.post(() -> {
                try {
                    task.run();
                } catch (RuntimeException e) {
                    failure[0] = e;
                } finally {
                    done.countDown();
                }
            });
            boolean interrupted = false;
            while (true) {
                try {
                    done.await();
                    break;
                } catch (InterruptedException e) {
                    interrupted = true;
                }
            }
            if (interrupted) {
                Thread.currentThread().interrupt();
            }
            if (failure[0] != null) {
                Log.e(TAG, "render thread", failure[0]);
                throw failure[0];
            }
        }
    }
}
