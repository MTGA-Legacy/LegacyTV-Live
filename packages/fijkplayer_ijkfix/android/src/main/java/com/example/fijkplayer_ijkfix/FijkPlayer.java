//MIT License
//
//Copyright (c) [2019-2020] [Befovy]
//
//Permission is hereby granted, free of charge, to any person obtaining a copy
//of this software and associated documentation files (the "Software"), to deal
//in the Software without restriction, including without limitation the rights
//to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//copies of the Software, and to permit persons to whom the Software is
//furnished to do so, subject to the following conditions:
//
//The above copyright notice and this permission notice shall be included in all
//copies or substantial portions of the Software.
//
//THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//SOFTWARE.

package com.example.fijkplayer_ijkfix;

import android.content.Context;
import android.content.res.AssetFileDescriptor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.DisplayMetrics;

import androidx.annotation.NonNull;

import org.videolan.libvlc.LibVLC;
import org.videolan.libvlc.Media;
import org.videolan.libvlc.MediaPlayer;
import org.videolan.libvlc.interfaces.IMedia;
import org.videolan.libvlc.interfaces.IVLCVout;

import java.io.IOException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;

/** Adapts LibVLC to the existing Flutter playback channels. */
public class FijkPlayer implements MethodChannel.MethodCallHandler {
    private static final AtomicInteger NEXT_ID = new AtomicInteger();

    // Keep the state indices used by the Flutter channel.
    private static final int IDLE = 0;
    private static final int INITIALIZED = 1;
    private static final int PREPARING = 2;
    private static final int PREPARED = 3;
    private static final int STARTED = 4;
    private static final int PAUSED = 5;
    private static final int COMPLETED = 6;
    private static final int STOPPED = 7;
    private static final int ERROR = 8;
    private static final int END = 9;

    private final int id = NEXT_ID.incrementAndGet();
    private final FijkEngine engine;
    private final LibVLC libVlc;
    private final boolean surfaceOnly;
    private final MethodChannel methods;
    private final EventChannel events;
    private final QueuingEventSink eventSink = new QueuingEventSink();
    private final HostOption hostOptions = new HostOption();
    private final Map<String, Object> mediaOptions = new HashMap<>();
    private final Handler handler = new Handler(Looper.getMainLooper());

    private TextureRegistry.SurfaceTextureEntry texture;
    private Media media;
    private MediaPlayer player;
    private AssetFileDescriptor asset;
    private int state = IDLE;
    private int sourceId;
    private long duration = -1;
    private long position = -1;
    private int videoWidth;
    private int videoHeight;
    private int bufferingPercent = -1;
    private boolean buffering;
    private boolean playRequested;
    private boolean pauseOnVideo;
    private boolean videoStarted;
    private boolean audioStarted;
    private int volume = 100;
    private float speed = 1.0f;
    private int repeatCount = 1;
    private IMedia.Stats previousStats;
    private long previousStatsAt;

    private final Runnable pollOutput = new Runnable() {
        @Override
        public void run() {
            if (player == null || (state != PREPARING && state != STARTED)) return;
            updatePosition(player.getTime());
            readOutput();
            handler.postDelayed(this, videoStarted && audioStarted ? 500L : 200L);
        }
    };

    FijkPlayer(@NonNull FijkEngine engine, boolean surfaceOnly) {
        this.engine = engine;
        this.surfaceOnly = surfaceOnly;
        if (surfaceOnly) {
            libVlc = null;
            methods = null;
            events = null;
            return;
        }
        libVlc = new LibVLC(engine.context(), new ArrayList<>(Arrays.asList("--avcodec-threads=2", "--stats")));
        methods = new MethodChannel(engine.messenger(), "befovy.com/fijkplayer/" + id);
        methods.setMethodCallHandler(this);
        events = new EventChannel(engine.messenger(), "befovy.com/fijkplayer/event/" + id);
        events.setStreamHandler(new EventChannel.StreamHandler() {
            @Override
            public void onListen(Object arguments, EventChannel.EventSink sink) {
                eventSink.setDelegate(sink);
            }

            @Override
            public void onCancel(Object arguments) {
                eventSink.setDelegate(null);
            }
        });
    }

    int getPlayerId() {
        return id;
    }

    long setupSurface() {
        if (texture == null) {
            texture = engine.createSurfaceEntry();
            if (texture == null) return -1;
        }
        if (player != null) attachSurface(player);
        return texture.id();
    }

    private void attachSurface(MediaPlayer activePlayer) {
        IVLCVout output = activePlayer.getVLCVout();
        if (output.areViewsAttached()) return;
        // LibVLC needs a nonzero window before playback. A live TS stream can
        // render without sending a video layout callback.
        DisplayMetrics display = engine.context().getResources().getDisplayMetrics();
        int windowWidth = Math.max(display.widthPixels, display.heightPixels);
        int windowHeight = Math.min(display.widthPixels, display.heightPixels);
        texture.surfaceTexture().setDefaultBufferSize(windowWidth, windowHeight);
        output.setWindowSize(windowWidth, windowHeight);
        output.setVideoSurface(texture.surfaceTexture());
        output.attachViews((vout, width, height, visibleWidth, visibleHeight, sarNum, sarDen) -> {
            if (player != activePlayer || width <= 0 || height <= 0) return;
            updateVideoLayout(visibleWidth > 0 ? visibleWidth : width,
                    visibleHeight > 0 ? visibleHeight : height, sarNum, sarDen);
        });
    }

    private void updateVideoLayout(int width, int height, int sarNum, int sarDen) {
        if (width <= 0 || height <= 0) return;
        int displayWidth = sarNum > 0 && sarDen > 0
                ? (int) Math.round(width * (double) sarNum / sarDen) : width;
        if (displayWidth == videoWidth && height == videoHeight) return;
        videoWidth = displayWidth;
        videoHeight = height;
        player.getVLCVout().setWindowSize(displayWidth, height);
        Map<String, Object> event = event("size_changed");
        event.put("width", displayWidth);
        event.put("height", height);
        eventSink.success(event);
    }

    private void updateVideoTrack() {
        if (videoWidth != 0) return;
        IMedia.VideoTrack track = player.getCurrentVideoTrack();
        if (track == null || track.width <= 0 || track.height <= 0) {
            for (int index = 0; index < media.getTrackCount(); index++) {
                IMedia.Track candidate = media.getTrack(index);
                if (candidate instanceof IMedia.VideoTrack) {
                    IMedia.VideoTrack videoTrack = (IMedia.VideoTrack) candidate;
                    if (videoTrack.width > 0 && videoTrack.height > 0) {
                        track = videoTrack;
                        break;
                    }
                }
            }
        }
        if (track == null || track.width <= 0 || track.height <= 0) return;
        int orientation = track.orientation;
        // A quarter turn swaps axes and pixel aspect ratio.
        if (orientation >= IMedia.VideoTrack.Orientation.LeftTop
                && orientation <= IMedia.VideoTrack.Orientation.RightBottom) {
            updateVideoLayout(track.height, track.width, track.sarDen, track.sarNum);
        } else {
            updateVideoLayout(track.width, track.height, track.sarNum, track.sarDen);
        }
    }

    void release() {
        closeSource();
        if (!surfaceOnly) {
            changeState(END);
            libVlc.release();
            methods.setMethodCallHandler(null);
            events.setStreamHandler(null);
            eventSink.setDelegate(null);
        }
        if (texture != null) {
            texture.release();
            texture = null;
        }
    }

    private void closeSource() {
        handler.removeCallbacks(pollOutput);
        MediaPlayer previous = player;
        player = null;
        if (previous != null) {
            // Retire the instance before stopping it, so queued events cannot reach the next source.
            previous.setEventListener(null);
            previous.stop();
            previous.getVLCVout().detachViews();
            previous.release();
        }
        if (media != null) {
            media.release();
            media = null;
        }
        if (asset != null) {
            try {
                asset.close();
            } catch (IOException ignored) {
                // LibVLC is already finished with the descriptor.
            }
            asset = null;
        }
        duration = position = -1;
        videoWidth = videoHeight = 0;
        bufferingPercent = -1;
        buffering = playRequested = pauseOnVideo = videoStarted = audioStarted = false;
        previousStats = null;
    }

    private Map<String, Object> event(String name) {
        Map<String, Object> event = new HashMap<>();
        event.put("event", name);
        event.put("sourceId", sourceId);
        return event;
    }

    private boolean isPlayable(int state) {
        return state == PREPARED || state == STARTED || state == PAUSED || state == COMPLETED;
    }

    private void changeState(int next) {
        int previous = state;
        if (next == previous) return;
        state = next;
        if (next == STARTED || previous == STARTED) {
            boolean playing = next == STARTED;
            engine.onPlayingChange(playing ? 1 : -1);
            if (hostOptions.getIntOption(playing ? HostOption.REQUEST_AUDIOFOCUS : HostOption.RELEASE_AUDIOFOCUS, 0) == 1) {
                engine.audioFocus(playing);
            }
            if (hostOptions.getIntOption(HostOption.REQUEST_SCREENON, 0) == 1) engine.setScreenOn(playing);
        }
        if (isPlayable(next) != isPlayable(previous)) engine.onPlayableChange(isPlayable(next) ? 1 : -1);
        Map<String, Object> event = event("state_change");
        event.put("new", next);
        event.put("old", previous);
        eventSink.success(event);
    }

    private void updateDuration(long length) {
        long available = Math.max(0, length);
        if (duration == available) return;
        duration = available;
        Map<String, Object> event = event("prepared");
        event.put("duration", duration);
        eventSink.success(event);
    }

    private void updatePosition(long time) {
        if (time < 0 || time == position) return;
        position = time;
        Map<String, Object> event = event("pos");
        event.put("pos", time);
        eventSink.success(event);
    }

    private void updateBuffering(int percent) {
        if (percent == bufferingPercent) return;
        bufferingPercent = percent;
        boolean freezing = percent < 100;
        if (freezing != buffering) {
            buffering = freezing;
            Map<String, Object> event = event("freeze");
            event.put("value", buffering);
            eventSink.success(event);
        }
        Map<String, Object> event = event("buffering");
        event.put("percent", percent);
        eventSink.success(event);
    }

    private void renderingStarted(String type) {
        Map<String, Object> event = event("rendering_start");
        event.put("type", type);
        eventSink.success(event);
    }

    private IMedia.Stats readOutput() {
        IMedia.Stats stats = media.getStats();
        if (stats == null) return null;
        if (!audioStarted && stats.playedAbuffers > 0) {
            audioStarted = true;
            renderingStarted("audio");
        }
        if (stats.displayedPictures > 0 && videoWidth == 0) updateVideoTrack();
        if (!videoStarted && stats.displayedPictures > 0) {
            videoStarted = true;
            renderingStarted("video");
            if (pauseOnVideo) {
                pauseOnVideo = false;
                pause();
            }
        }
        return stats;
    }

    private Map<String, Object> metrics() {
        Map<String, Object> metrics = new HashMap<>();
        IMedia.Stats stats = media == null ? null : media.getStats();
        long now = SystemClock.elapsedRealtime();
        if (stats == null) {
            previousStats = null;
            return metrics;
        }
        metrics.put("videoDecodedFrames", stats.decodedVideo);
        metrics.put("videoDisplayedFrames", stats.displayedPictures);
        metrics.put("videoLostFrames", stats.lostPictures);
        metrics.put("audioPlayedBuffers", stats.playedAbuffers);
        metrics.put("audioLostBuffers", stats.lostAbuffers);
        if (previousStats != null && now > previousStatsAt) {
            int decoded = stats.decodedVideo - previousStats.decodedVideo;
            int displayed = stats.displayedPictures - previousStats.displayedPictures;
            int lost = stats.lostPictures - previousStats.lostPictures;
            double intervalSeconds = (now - previousStatsAt) / 1000.0;
            if (decoded >= 0) metrics.put("videoDecodeFps", decoded / intervalSeconds);
            if (displayed >= 0) metrics.put("videoOutputFps", displayed / intervalSeconds);
            if (displayed >= 0 && lost >= 0 && displayed + lost > 0) {
                metrics.put("dropFrameRate", (double) lost / (displayed + lost));
            }
        }
        previousStats = stats;
        previousStatsAt = now;
        return metrics;
    }

    private void onPlayerEvent(MediaPlayer source, MediaPlayer.Event event) {
        if (player != source || state == STOPPED || state == COMPLETED || state == ERROR) return;
        switch (event.type) {
            case MediaPlayer.Event.Buffering:
                updateBuffering(Math.max(0, Math.min(100, (int) event.getBuffering())));
                break;
            case MediaPlayer.Event.Playing:
                source.setVolume(pauseOnVideo ? 0 : volume);
                if (speed != 1.0f) source.setRate(speed);
                updateDuration(source.getLength());
                if (state == PREPARING) changeState(PREPARED);
                if (playRequested || pauseOnVideo) {
                    changeState(STARTED);
                    handler.removeCallbacks(pollOutput);
                    handler.post(pollOutput);
                } else {
                    source.pause();
                }
                break;
            case MediaPlayer.Event.Paused:
                handler.removeCallbacks(pollOutput);
                updateBuffering(100);
                updateDuration(source.getLength());
                if (state == PREPARING) changeState(PREPARED);
                changeState(PAUSED);
                break;
            case MediaPlayer.Event.TimeChanged:
                updatePosition(event.getTimeChanged());
                break;
            case MediaPlayer.Event.LengthChanged:
                if (state != INITIALIZED && state != PREPARING) updateDuration(event.getLengthChanged());
                break;
            case MediaPlayer.Event.Vout:
                if (event.getVoutCount() > 0) updateVideoTrack();
                break;
            case MediaPlayer.Event.EndReached:
                handler.removeCallbacks(pollOutput);
                updateBuffering(100);
                changeState(COMPLETED);
                break;
            case MediaPlayer.Event.Stopped:
                handler.removeCallbacks(pollOutput);
                updateBuffering(100);
                changeState(STOPPED);
                break;
            case MediaPlayer.Event.EncounteredError:
                handler.removeCallbacks(pollOutput);
                updateBuffering(100);
                Map<String, Object> failure = event("error");
                failure.put("code", "libvlc_playback_error");
                failure.put("message", "LibVLC could not play the media");
                eventSink.success(failure);
                changeState(ERROR);
                break;
            default:
                break;
        }
    }

    private void configureOption(int category, String key, Object value) {
        if (category == 0) {
            if (value instanceof Integer) hostOptions.addIntOption(key, (Integer) value);
            if (value instanceof String) hostOptions.addStrOption(key, (String) value);
        } else if (value != null) {
            mediaOptions.put(key, value);
        }
    }

    private void applyOptions(Object options) {
        if (!(options instanceof Map)) return;
        Map<?, ?> categories = (Map<?, ?>) options;
        for (Map.Entry<?, ?> category : categories.entrySet()) {
            if (!(category.getKey() instanceof Integer) || !(category.getValue() instanceof Map)) continue;
            for (Map.Entry<?, ?> option : ((Map<?, ?>) category.getValue()).entrySet()) {
                if (option.getKey() instanceof String) {
                    configureOption((Integer) category.getKey(), (String) option.getKey(), option.getValue());
                }
            }
        }
    }

    private boolean enabled(String name) {
        return Integer.valueOf(1).equals(mediaOptions.get(name));
    }

    private void addMediaOption(String name) {
        Object value = mediaOptions.get(name);
        if (value != null && !"".equals(value)) media.addOption(":" + name + "=" + value);
    }

    private void setDataSource(String url, Integer nextSourceId) throws IOException {
        closeSource();
        if (nextSourceId != null) sourceId = nextSourceId;
        Uri uri = Uri.parse(url);
        Context context = engine.context();
        String scheme = uri.getScheme();
        if ("asset".equals(scheme)) {
            String path = uri.getPath();
            if (path == null || path.length() < 2) throw new IOException("Missing asset path");
            String key = engine.lookupKeyForAsset(path.substring(1), uri.getHost());
            asset = context.getAssets().openFd(key);
            media = new Media(libVlc, asset);
        } else if ("content".equals(scheme)) {
            asset = context.getContentResolver().openAssetFileDescriptor(uri, "r");
            if (asset == null) throw new IOException("Unable to open content source");
            media = new Media(libVlc, asset);
        } else if (scheme == null || "file".equals(scheme)) {
            media = new Media(libVlc, scheme == null ? url : uri.getPath());
        } else {
            media = new Media(libVlc, uri);
        }
        MediaPlayer source = new MediaPlayer(libVlc);
        player = source;
        source.setEventListener(event -> onPlayerEvent(source, event));
        changeState(INITIALIZED);
    }

    private void prepare() {
        if (setupSurface() < 0) throw new IllegalStateException("Unable to create video surface");
        playRequested = enabled("start-on-prepared");
        pauseOnVideo = !playRequested && enabled("cover-after-prepared");
        media.setHWDecoderEnabled(false, false);
        addMediaOption("network-caching");
        addMediaOption("http-referrer");
        addMediaOption("http-user-agent");
        if (!playRequested && !pauseOnVideo) media.addOption(":start-paused");
        if (repeatCount != 1) media.addOption(":input-repeat=" + (repeatCount == 0 ? -1 : repeatCount - 1));
        player.setMedia(media);
        player.setVolume(pauseOnVideo ? 0 : volume);
        changeState(PREPARING);
        updateBuffering(0);
        player.play();
    }

    private void pause() {
        playRequested = false;
        if (player != null && player.isPlaying()) player.pause();
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "setupSurface":
                result.success(setupSurface());
                return;
            case "setOption": {
                Integer category = call.argument("cat");
                configureOption(category != null ? category : 0, call.argument("key"),
                        call.hasArgument("long") ? call.argument("long") : call.argument("str"));
                break;
            }
            case "applyOptions":
                applyOptions(call.arguments);
                break;
            case "setDataSource":
                try {
                    setDataSource(call.argument("url"), call.argument("sourceId"));
                } catch (IOException | RuntimeException exception) {
                    closeSource();
                    changeState(ERROR);
                    result.error("libvlc_source_error", "Unable to open the media source", null);
                    return;
                }
                break;
            case "prepareAsync":
                if (state != INITIALIZED || player == null) {
                    result.error("invalid_state", "prepareAsync requires an initialized source", state);
                    return;
                }
                prepare();
                break;
            case "start":
                if (player != null) {
                    playRequested = true;
                    pauseOnVideo = false;
                    if (state == COMPLETED) changeState(PREPARED);
                    player.setVolume(volume);
                    player.play();
                }
                break;
            case "pause":
                pause();
                break;
            case "stop":
                if (player != null) {
                    changeState(STOPPED);
                    handler.removeCallbacks(pollOutput);
                    updateBuffering(100);
                    player.stop();
                }
                break;
            case "reset":
                closeSource();
                mediaOptions.clear();
                changeState(IDLE);
                break;
            case "getVideoMetrics":
                result.success(metrics());
                return;
            case "getCurrentPosition":
                result.success(Math.max(0L, position));
                return;
            case "setVolume": {
                Double fraction = call.argument("volume");
                volume = fraction == null ? 100 : (int) Math.round(fraction * 100);
                if (player != null) player.setVolume(volume);
                break;
            }
            case "seekTo": {
                Number time = call.argument("msec");
                if (player != null && player.isSeekable() && time != null) {
                    player.setTime(time.longValue());
                }
                eventSink.success(event("seek_complete"));
                break;
            }
            case "setLoop": {
                Integer count = call.argument("loop");
                repeatCount = count != null ? count : 1;
                break;
            }
            case "setSpeed": {
                Double value = call.argument("speed");
                speed = value != null ? value.floatValue() : 1.0f;
                if (player != null) player.setRate(speed);
                break;
            }
            case "snapshot":
                methods.invokeMethod("_onSnapshot", "not supported");
                break;
            default:
                result.notImplemented();
                return;
        }
        result.success(null);
    }
}
