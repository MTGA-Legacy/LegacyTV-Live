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
import android.content.res.AssetManager;
import android.graphics.SurfaceTexture;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.Log;
import android.view.Surface;

import androidx.annotation.NonNull;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;
import tv.danmaku.ijk.media.player.IMediaPlayer;
import tv.danmaku.ijk.media.player.IjkMediaPlayer;
import tv.danmaku.ijk.media.player.misc.IMediaDataSource;

public class FijkPlayer implements MethodChannel.MethodCallHandler {

    final private static AtomicInteger atomicId = new AtomicInteger(0);

    final private static int idle = 0;
    final private static int initialized = 1;
    final private static int asyncPreparing = 2;
    @SuppressWarnings("unused")
    final private static int prepared = 3;
    @SuppressWarnings("unused")
    final private static int started = 4;
    final private static int paused = 5;
    final private static int completed = 6;
    final private static int stopped = 7;
    @SuppressWarnings("unused")
    final private static int error = 8;
    final private static int end = 9;

    // Events formerly delivered by befovy's IjkEventListener. The blbl API19
    // AAR uses the standard IMediaPlayer callbacks instead, so the Flutter
    // bridge keeps the old event wire format here.
    final private static int PREPARED = 200;
    final private static int VIDEO_SIZE_CHANGED = 400;
    final private static int VIDEO_RENDERING_START = 402;
    final private static int AUDIO_RENDERING_START = 403;
    final private static int VIDEO_ROTATION_CHANGED = 404;
    final private static int BUFFERING_START = 500;
    final private static int BUFFERING_END = 501;
    final private static int BUFFERING_UPDATE = 502;
    final private static int CURRENT_POSITION_UPDATE = 510;
    final private static int SEEK_COMPLETE = 600;
    final private static int PLAYBACK_STATE_CHANGED = 700;
    final private static int ERROR = 100;

    final private int mPlayerId;
    final private IjkMediaPlayer mIjkMediaPlayer;
    final private FijkEngine mEngine;
    // non-local field prevent GC
    final private EventChannel mEventChannel;

    // non-local field prevent GC
    final private MethodChannel mMethodChannel;

    final private QueuingEventSink mEventSink = new QueuingEventSink();
    final private HostOption mHostOptions = new HostOption();

    private int mState;
    private int mRotate = -1;
    private int mWidth = 0;
    private int mHeight = 0;
    private TextureRegistry.SurfaceTextureEntry mSurfaceTextureEntry;
    private SurfaceTexture mSurfaceTexture;
    private Surface mSurface;
    final private boolean mJustSurface;
    private final Handler mPositionHandler = new Handler(Looper.getMainLooper());
    private boolean mPositionPolling = false;
    private final Runnable mPositionPoller = new Runnable() {
        @Override
        public void run() {
            if (!mPositionPolling || mJustSurface) {
                return;
            }
            emitPositionAndBuffer();
            mPositionHandler.postDelayed(this, 500L);
        }
    };

    FijkPlayer(@NonNull FijkEngine engine, boolean justSurface) {
        mEngine = engine;
        mPlayerId = atomicId.incrementAndGet();
        mState = 0;
        mJustSurface = justSurface;
        if (justSurface) {
            mIjkMediaPlayer = null;
            mEventChannel = null;
            mMethodChannel = null;
        } else {
            mIjkMediaPlayer = new IjkMediaPlayer();
            mIjkMediaPlayer.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "enable-position-notify", 1);
            mIjkMediaPlayer.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "start-on-prepared", 0);
            installNativeListeners();

            // IjkMediaPlayer.native_setLogLevel(IjkMediaPlayer.IJK_LOG_INFO);
            mMethodChannel = new MethodChannel(mEngine.messenger(), "befovy.com/fijkplayer/" + mPlayerId);
            mMethodChannel.setMethodCallHandler(this);

            mEventChannel = new EventChannel(mEngine.messenger(), "befovy.com/fijkplayer/event/" + mPlayerId);
            mEventChannel.setStreamHandler(new EventChannel.StreamHandler() {
                @Override
                public void onListen(Object o, EventChannel.EventSink eventSink) {
                    mEventSink.setDelegate(eventSink);
                }

                @Override
                public void onCancel(Object o) {
                    mEventSink.setDelegate(null);
                }
            });
        }
    }

    int getPlayerId() {
        return mPlayerId;
    }

    void setup() {
        if (mJustSurface)
            return;
        if (mHostOptions.getIntOption(HostOption.ENABLE_SNAPSHOT, 0) > 0) {
            // The blbl/debugly AAR does not expose befovy's GLES snapshot API.
            // Normal SurfaceTexture playback remains available.
            Log.w("FIJKPLAYER", "snapshot is not supported by the blbl IJK build");
        }
    }

    long setupSurface() {
        setup();
        if (mSurfaceTextureEntry == null) {
            TextureRegistry.SurfaceTextureEntry surfaceTextureEntry = mEngine.createSurfaceEntry();
            mSurfaceTextureEntry = surfaceTextureEntry;
            if (surfaceTextureEntry != null) {
                mSurfaceTexture = surfaceTextureEntry.surfaceTexture();
                mSurface = new Surface(mSurfaceTexture);
            }
            if (!mJustSurface) {
                mIjkMediaPlayer.setSurface(mSurface);
            }
        }
        if (mSurfaceTextureEntry != null)
            return mSurfaceTextureEntry.id();
        else {
            Log.e("FIJKPLAYER", "setup surface, null SurfaceTextureEntry");
            return -1;
        }
    }

    void release() {
        if (!mJustSurface) {
            stopPositionPolling();
            handleEvent(PLAYBACK_STATE_CHANGED, end, mState, null);
            mIjkMediaPlayer.release();
        }
        if (mSurfaceTextureEntry != null) {
            mSurfaceTextureEntry.release();
            mSurfaceTextureEntry = null;
        }
        if (mSurfaceTexture != null) {
            mSurfaceTexture.release();
            mSurfaceTexture = null;
        }
        if (mSurface != null) {
            mSurface.release();
            mSurface = null;
        }
        if (!mJustSurface) {
            mMethodChannel.setMethodCallHandler(null);
            mEventChannel.setStreamHandler(null);
        }
    }

    private boolean isPlayable(int state) {
        return state == started || state == paused || state == completed || state == prepared;
    }

    private void onStateChanged(int newState, int oldState) {
        if (newState == started && oldState != started) {
            mEngine.onPlayingChange(1);

            if (mHostOptions.getIntOption(HostOption.REQUEST_AUDIOFOCUS, 0) == 1) {
                mEngine.audioFocus(true);
            }

            if (mHostOptions.getIntOption(HostOption.REQUEST_SCREENON, 0) == 1) {
                mEngine.setScreenOn(true);
            }
        } else if (newState != started && oldState == started) {
            mEngine.onPlayingChange(-1);

            if (mHostOptions.getIntOption(HostOption.RELEASE_AUDIOFOCUS, 0) == 1) {
                mEngine.audioFocus(false);
            }

            if (mHostOptions.getIntOption(HostOption.REQUEST_SCREENON, 0) == 1) {
                mEngine.setScreenOn(false);
            }
        }

        if (isPlayable(newState) && !isPlayable(oldState)) {
            mEngine.onPlayableChange(1);
        } else if (!isPlayable(newState) && isPlayable(oldState)) {
            mEngine.onPlayableChange(-1);
        }
    }

    // Flutter 方法返回和事件通知分属两个通道。标记已经发出的事件，
    // 让 Dart 在 reset 后丢弃仍排队等待交付的上一轮回调。
    private int mSourceId = 0;

    private void handleEvent(int what, int arg1, int arg2, Object extra) {
        Map<String, Object> event = new HashMap<>();
        event.put("sourceId", mSourceId);

        switch (what) {
            case PREPARED:
                event.put("event", "prepared");
                long duration = mIjkMediaPlayer.getDuration();
                event.put("duration", duration);
                mEventSink.success(event);
                break;
            case PLAYBACK_STATE_CHANGED:
                if (arg2 < 0) arg2 = mState;
                mState = arg1;
                event.put("event", "state_change");
                event.put("new", arg1);
                event.put("old", arg2);
                onStateChanged(arg1, arg2);
                mEventSink.success(event);
                break;
            case VIDEO_RENDERING_START:
            case AUDIO_RENDERING_START:
                event.put("event", "rendering_start");
                event.put("type", what == VIDEO_RENDERING_START ? "video" : "audio");
                mEventSink.success(event);
                break;
            case BUFFERING_START:
            case BUFFERING_END:
                event.put("event", "freeze");
                event.put("value", what == BUFFERING_START);
                mEventSink.success(event);
                break;

            // buffer / cache position
            case BUFFERING_UPDATE:
                event.put("event", "buffering");
                event.put("head", arg1);
                event.put("percent", arg2);
                mEventSink.success(event);
                break;
            case CURRENT_POSITION_UPDATE:
                event.put("event", "pos");
                event.put("pos", arg1);
                mEventSink.success(event);
                break;
            case VIDEO_ROTATION_CHANGED:
                event.put("event", "rotate");
                event.put("degree", arg1);
                mRotate = arg1;
                mEventSink.success(event);
                if (mWidth > 0 && mHeight > 0) {
                    handleEvent(VIDEO_SIZE_CHANGED, mWidth, mHeight, null);
                }
                break;
            case VIDEO_SIZE_CHANGED:
                event.put("event", "size_changed");
                if (mRotate == 0 || mRotate == 180) {
                    event.put("width", arg1);
                    event.put("height", arg2);
                    mEventSink.success(event);
                } else if (mRotate == 90 || mRotate == 270) {
                    event.put("width", arg2);
                    event.put("height", arg1);
                    mEventSink.success(event);
                }
                // default mRotate is -1 which means unknown
                // do not send event if mRotate is unknown
                mWidth = arg1;
                mHeight = arg2;
                break;
            case SEEK_COMPLETE:
                event.put("event", "seek_complete");
                event.put("pos", arg1);
                event.put("err", arg2);
                mEventSink.success(event);
                break;
            case ERROR:
                mEventSink.error(String.valueOf(arg1), extra.toString(), arg2);
                break;
            default:
                // Log.d("FLUTTER", "jonEvent:" + what);
                break;
        }
    }

    private void installNativeListeners() {
        mIjkMediaPlayer.setOnPreparedListener(new IMediaPlayer.OnPreparedListener() {
            @Override
            public void onPrepared(IMediaPlayer mp) {
                handleEvent(PREPARED, 0, 0, null);
                handleEvent(PLAYBACK_STATE_CHANGED, prepared, mState, null);
            }
        });
        mIjkMediaPlayer.setOnCompletionListener(new IMediaPlayer.OnCompletionListener() {
            @Override
            public void onCompletion(IMediaPlayer mp) {
                stopPositionPolling();
                handleEvent(PLAYBACK_STATE_CHANGED, completed, mState, null);
            }
        });
        mIjkMediaPlayer.setOnBufferingUpdateListener(new IMediaPlayer.OnBufferingUpdateListener() {
            @Override
            public void onBufferingUpdate(IMediaPlayer mp, int percent) {
                handleEvent(BUFFERING_UPDATE, bufferHead(), percent, null);
            }
        });
        mIjkMediaPlayer.setOnSeekCompleteListener(new IMediaPlayer.OnSeekCompleteListener() {
            @Override
            public void onSeekComplete(IMediaPlayer mp) {
                handleEvent(SEEK_COMPLETE, safePosition(), 0, null);
            }
        });
        mIjkMediaPlayer.setOnVideoSizeChangedListener(new IMediaPlayer.OnVideoSizeChangedListener() {
            @Override
            public void onVideoSizeChanged(IMediaPlayer mp, int width, int height, int sarNum, int sarDen) {
                handleEvent(VIDEO_SIZE_CHANGED, width, height, null);
            }
        });
        mIjkMediaPlayer.setOnErrorListener(new IMediaPlayer.OnErrorListener() {
            @Override
            public boolean onError(IMediaPlayer mp, int what, int extra) {
                stopPositionPolling();
                handleEvent(PLAYBACK_STATE_CHANGED, error, mState, null);
                mEventSink.error(String.valueOf(what), "IjkMediaPlayer error extra=" + extra, extra);
                return true;
            }
        });
        mIjkMediaPlayer.setOnInfoListener(new IMediaPlayer.OnInfoListener() {
            @Override
            public boolean onInfo(IMediaPlayer mp, int what, int extra) {
                switch (what) {
                    case IMediaPlayer.MEDIA_INFO_BUFFERING_START:
                        handleEvent(BUFFERING_START, 0, 0, null);
                        break;
                    case IMediaPlayer.MEDIA_INFO_BUFFERING_END:
                        handleEvent(BUFFERING_END, 0, 0, null);
                        break;
                    case IMediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START:
                        if (mState != started) {
                            handleEvent(PLAYBACK_STATE_CHANGED, started, mState, null);
                        }
                        handleEvent(VIDEO_RENDERING_START, 0, 0, null);
                        break;
                    case IMediaPlayer.MEDIA_INFO_AUDIO_RENDERING_START:
                        handleEvent(AUDIO_RENDERING_START, 0, 0, null);
                        break;
                    case IMediaPlayer.MEDIA_INFO_VIDEO_ROTATION_CHANGED:
                        handleEvent(VIDEO_ROTATION_CHANGED, extra, 0, null);
                        break;
                    default:
                        break;
                }
                return false;
            }
        });
    }

    private int safePosition() {
        if (mJustSurface) return 0;
        try {
            long position = mIjkMediaPlayer.getCurrentPosition();
            return (int) Math.min(Integer.MAX_VALUE, Math.max(0L, position));
        } catch (RuntimeException ignored) {
            return 0;
        }
    }

    private int bufferHead() {
        if (mJustSurface) return 0;
        try {
            long position = Math.max(0L, mIjkMediaPlayer.getCurrentPosition());
            long video = Math.max(0L, mIjkMediaPlayer.getVideoCachedDuration());
            long audio = Math.max(0L, mIjkMediaPlayer.getAudioCachedDuration());
            long head = position + Math.max(video, audio);
            return (int) Math.min(Integer.MAX_VALUE, head);
        } catch (RuntimeException ignored) {
            return safePosition();
        }
    }

    private void emitPositionAndBuffer() {
        handleEvent(CURRENT_POSITION_UPDATE, safePosition(), 0, null);
        handleEvent(BUFFERING_UPDATE, bufferHead(), 0, null);
    }

    private void startPositionPolling() {
        if (mJustSurface) return;
        mPositionPolling = true;
        mPositionHandler.removeCallbacks(mPositionPoller);
        mPositionHandler.post(mPositionPoller);
    }

    private void stopPositionPolling() {
        mPositionPolling = false;
        mPositionHandler.removeCallbacks(mPositionPoller);
    }


    private void applyOptions(Object options) {
        if (options instanceof Map) {
            Map optionsMap = (Map) options;
            for (Object o : optionsMap.keySet()) {
                Object option = optionsMap.get(o);
                if (o instanceof Integer && option instanceof Map) {
                    int cat = (Integer) o;
                    Map optionMap = (Map) option;
                    for (Object key : optionMap.keySet()) {
                        Object value = optionMap.get(key);
                        if (key instanceof String && cat != 0) {
                            String name = (String) key;
                            if (value instanceof Integer) {
                                mIjkMediaPlayer.setOption(cat, name, (Integer) value);
                            } else if (value instanceof String) {
                                mIjkMediaPlayer.setOption(cat, name, (String) value);
                            }
                        } else if (key instanceof String) {
                            // cat == 0, hostCategory
                            String name = (String) key;
                            if (value instanceof Integer) {
                                mHostOptions.addIntOption(name, (Integer) value);
                            } else if (value instanceof String) {
                                mHostOptions.addStrOption(name, (String) value);
                            }
                        }
                    }
                }
            }
        }
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        //noinspection IfCanBeSwitch
        if (call.method.equals("setupSurface")) {
            long viewId = setupSurface();
            result.success(viewId);
        } else if (call.method.equals("setOption")) {
            Integer category = call.argument("cat");
            final String key = call.argument("key");
            if (call.hasArgument("long")) {
                final Integer value = call.argument("long");
                if (category != null && category != 0) {
                    mIjkMediaPlayer.setOption(category, key, value != null ? value.longValue() : 0);
                } else if (category != null) {
                    // cat == 0, hostCategory
                    mHostOptions.addIntOption(key, value);
                }
            } else if (call.hasArgument("str")) {
                final String value = call.argument("str");
                if (category != null && category != 0) {
                    mIjkMediaPlayer.setOption(category, key, value);
                } else if (category != null) {
                    // cat == 0, hostCategory
                    mHostOptions.addStrOption(key, value);
                }
            } else {
                Log.w("FIJKPLAYER", "error arguments for setOptions");
            }
            result.success(null);
        } else if (call.method.equals("applyOptions")) {
            applyOptions(call.arguments);
            result.success(null);
        } else if (call.method.equals("setDataSource")) {
            Integer sourceId = call.argument("sourceId");
            if (sourceId != null) mSourceId = sourceId;
            String url = call.argument("url");
            Uri uri = Uri.parse(url);
            boolean openAsset = false;
            if ("asset".equals(uri.getScheme())) {
                openAsset = true;
                String host = uri.getHost();
                String path = uri.getPath() != null ? uri.getPath().substring(1) : "";
                String asset = mEngine.lookupKeyForAsset(path, host);
                if (!TextUtils.isEmpty(asset)) {
                    uri = Uri.parse(asset);
                }
            }
            try {
                Context context = mEngine.context();
                if (openAsset && context != null) {
                    AssetManager assetManager = context.getAssets();
                    InputStream is = assetManager.open(uri.getPath() != null ? uri.getPath() : "", AssetManager.ACCESS_RANDOM);
                    mIjkMediaPlayer.setDataSource(new RawMediaDataSource(is));
                } else if (context != null){
                    if (TextUtils.isEmpty(uri.getScheme()) || "file".equals(uri.getScheme())) {
                        String path = uri.getPath() != null ? uri.getPath() : "";
                        IMediaDataSource dataSource = new FileMediaDataSource(new File(path));
                        mIjkMediaPlayer.setDataSource(dataSource);
                    } else {
                        mIjkMediaPlayer.setDataSource(mEngine.context(), uri);
                    }
                } else {
                    Log.e("FIJKPLAYER", "context null, can't setDataSource");
                }
                handleEvent(PLAYBACK_STATE_CHANGED, initialized, -1, null);
                if (context == null) {
                    handleEvent(PLAYBACK_STATE_CHANGED, error, -1, null);
                }
                result.success(null);
            } catch (FileNotFoundException e) {
                result.error("-875574348", "Local File not found:" + e.getMessage(), null);
            } catch (IOException e) {
                result.error("-1162824012", "Local IOException:" + e.getMessage(), null);
            }
        } else if (call.method.equals("prepareAsync")) {
            if (mState != initialized && mState != stopped) {
                result.error("invalid_state", "prepareAsync requires an initialized source", mState);
                return;
            }
            setup();
            mIjkMediaPlayer.prepareAsync();
            handleEvent(PLAYBACK_STATE_CHANGED, asyncPreparing, -1, null);
            startPositionPolling();
            result.success(null);
        } else if (call.method.equals("start")) {
            mIjkMediaPlayer.start();
            handleEvent(PLAYBACK_STATE_CHANGED, started, mState, null);
            result.success(null);
        } else if (call.method.equals("pause")) {
            mIjkMediaPlayer.pause();
            handleEvent(PLAYBACK_STATE_CHANGED, paused, mState, null);
            result.success(null);
        } else if (call.method.equals("stop")) {
            mIjkMediaPlayer.stop();
            stopPositionPolling();
            handleEvent(PLAYBACK_STATE_CHANGED, stopped, -1, null);
            result.success(null);
        } else if (call.method.equals("reset")) {
            stopPositionPolling();
            mIjkMediaPlayer.reset();
            mWidth = mHeight = 0;
            mRotate = -1;
            if (mSurface != null) mIjkMediaPlayer.setSurface(mSurface);
            handleEvent(PLAYBACK_STATE_CHANGED, idle, -1, null);
            result.success(null);
        } else if (call.method.equals("getVideoMetrics")) {
            Map<String, Object> metrics = new HashMap<>();
            metrics.put("videoDecodeFps", mIjkMediaPlayer.getVideoDecodeFramesPerSecond());
            metrics.put("videoOutputFps", mIjkMediaPlayer.getVideoOutputFramesPerSecond());
            metrics.put("videoCachedDurationMs", mIjkMediaPlayer.getVideoCachedDuration());
            metrics.put("audioCachedDurationMs", mIjkMediaPlayer.getAudioCachedDuration());
            // Expose counters that distinguish a slow network from a software
            // decoder that is dropping or failing to output video frames.
            metrics.put("videoCachedBytes", mIjkMediaPlayer.getVideoCachedBytes());
            metrics.put("audioCachedBytes", mIjkMediaPlayer.getAudioCachedBytes());
            metrics.put("videoCachedPackets", mIjkMediaPlayer.getVideoCachedPackets());
            metrics.put("audioCachedPackets", mIjkMediaPlayer.getAudioCachedPackets());
            metrics.put("dropFrameRate", mIjkMediaPlayer.getDropFrameRate());
            metrics.put("videoDecoder", mIjkMediaPlayer.getVideoDecoder());
            metrics.put("seekLoadDurationMs", mIjkMediaPlayer.getSeekLoadDuration());
            result.success(metrics);
        } else if (call.method.equals("getCurrentPosition")) {
            long pos = mIjkMediaPlayer.getCurrentPosition();
            result.success(pos);
        } else if (call.method.equals("setVolume")) {
            final Double volume = call.argument("volume");
            float vol = volume != null ? volume.floatValue() : 1.0f;
            mIjkMediaPlayer.setVolume(vol, vol);
            result.success(null);
        } else if (call.method.equals("seekTo")) {
            final Integer msec = call.argument("msec");
            if (mState == completed)
                handleEvent(PLAYBACK_STATE_CHANGED, paused, -1, null);
            mIjkMediaPlayer.seekTo(msec != null ? msec.longValue() : 0);
            result.success(null);
        } else if (call.method.equals("setLoop")) {
            final Integer loopCount = call.argument("loop");
            final int count = loopCount != null ? loopCount : 1;
            mIjkMediaPlayer.setLooping(count == 0 || count > 1);
            result.success(null);
        } else if (call.method.equals("setSpeed")) {
            final Double speed = call.argument("speed");
            mIjkMediaPlayer.setSpeed(speed != null ? speed.floatValue() : 1.0f);
            result.success(null);
        } else if (call.method.equals("snapshot")) {
            mMethodChannel.invokeMethod("_onSnapshot", "not support");
            result.success(null);
        } else {
            result.notImplemented();
        }
    }
}
