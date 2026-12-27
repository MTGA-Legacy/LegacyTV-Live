#!/usr/bin/env python3
"""用播放指标和 ADB 截屏验证直播，需安装 Pillow。"""
import argparse
import io
import json
import statistics
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path
from urllib.request import ProxyHandler, build_opener


def capture_video(adb_command):
    from PIL import Image

    png = subprocess.run(
        [*adb_command, "exec-out", "screencap", "-p"],
        capture_output=True, check=True, timeout=5,
    ).stdout
    with Image.open(io.BytesIO(png)) as screen:
        width, height = screen.size
        # 避开台标、顶部信息栏和底部节目进度条。
        crop = screen.crop((width // 4, height // 4, width * 3 // 4, height * 3 // 4))
        return crop.convert("L").resize((64, 36), Image.Resampling.BOX)


def compare_video(frame, previous):
    from PIL import ImageChops, ImageStat

    dark_fraction = sum(frame.histogram()[:17]) / (64 * 36)
    dark = dark_fraction >= 0.98
    flat = ImageStat.Stat(frame).stddev[0] < 4
    changed_tiles = 0
    if previous is not None and not dark and not flat:
        delta = ImageChops.difference(frame, previous)
        for top in range(0, 36, 9):
            for left in range(0, 64, 16):
                histogram = delta.crop((left, top, left + 16, top + 9)).histogram()
                if sum(histogram[13:]) >= 8:
                    changed_tiles += 1
    return {
        "screen_near_black": dark,
        "screen_flat": flat,
        "screen_changed_tiles": changed_tiles,
        "screen_motion": changed_tiles >= 2,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:10381")
    parser.add_argument("--adb", default="adb", help="ADB 可执行文件路径")
    parser.add_argument("--serial", required=True, help="adb devices 显示的设备序列号")
    parser.add_argument("--build", required=True, help="APK 版本名中应包含的提交短哈希")
    parser.add_argument("--backend", help="预期的播放器内核，匹配诊断接口的 playerBackend")
    parser.add_argument("--height", type=int, default=1080)
    parser.add_argument("--seconds", type=int, default=600)
    parser.add_argument("--recovery-timeout", type=int, default=120, help="连续没有画面变化及正常播放指标时提前停止的秒数")
    parser.add_argument("--freeze-seconds", type=int, default=12, help="正常播放指标下连续静止或黑屏的判定时长")
    parser.add_argument("--channel", default="CCTV1 综合")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if min(args.seconds, args.height, args.recovery_timeout, args.freeze_seconds) < 1 or not args.build.strip():
        parser.error("测试时长、恢复时限、目标分辨率和构建标记必须有效")
    try:
        from PIL import Image
    except ImportError:
        parser.error("截屏分析需要 Pillow，请先安装 python3 的 Pillow 包")
    adb_command = [args.adb, "-s", args.serial]
    try:
        state = subprocess.check_output([*adb_command, "get-state"], text=True, timeout=5).strip()
    except (OSError, subprocess.SubprocessError):
        parser.error("无法连接指定的 ADB 设备")
    if state != "device":
        parser.error("指定的 ADB 设备没有在线")
    args.output.mkdir(parents=True, exist_ok=False)
    opener = build_opener(ProxyHandler({}))
    endpoint = args.url.rstrip("/") + "/api/debug/player/metrics"
    proxy_fields = (
        "manifestRequests", "manifestFailures", "mediaRequests", "mediaFailures",
        "mediaSuccesses", "mediaCancelled", "consecutiveMediaFailures",
        "lastMediaStatusCode", "lastMediaErrorStage",
    )
    fields = (
        "versionName", "channel", "quality", "playerBackend", "attempt", "playerState", "nativeState",
        "backgroundPaused", "diagnosis", "currentPositionMs", "positionAgeMs",
        "videoOutputFps", "videoMetricsSupported", "resolution", "videoRenderStart", "firstVideoFrameDelayMs",
        "buffering", "videoStalled", "audioVideoStalled",
    )
    begin = time.monotonic()
    first_frame = None
    last_position = None
    last_advance = None
    last_attempt = None
    last_normal = begin
    last_motion = None
    previous_frame = None
    previous_frame_attempt = None
    longest_no_motion = 0
    motion_samples = 0
    visual_samples = 0
    black_samples = 0
    flat_samples = 0
    last_proxy = {}
    start_proxy = {}
    longest_stall = 0
    normal_samples = 0
    playback_samples = 0
    fps_samples = 0
    good = []
    issues = Counter()
    stop_reason = "完成采样"
    with (args.output / "samples.jsonl").open("w", encoding="utf-8") as samples:
        while True:
            height = None
            try:
                with opener.open(endpoint, timeout=3) as response:
                    data = json.load(response)
                row = {key: data.get(key) for key in fields}
                row["proxy"] = {key: (data.get("hlsManifest") or {}).get(key) for key in proxy_fields}
                if args.build not in (data.get("versionName") or "") or not data.get("deepDiagnostics"):
                    raise SystemExit("安装的不是指定构建的深度诊断包。")
                if args.backend and data.get("playerBackend") != args.backend:
                    raise SystemExit(f"实际播放内核为 {data.get('playerBackend')}，与预期不符。")
                if data.get("channel") and data["channel"] != args.channel:
                    raise SystemExit(f"当前频道是 {data['channel']}，期望 {args.channel}。")
                height = (data.get("resolution") or {}).get("height")
                if height and height != args.height:
                    row["other_resolution"] = height
                ready = data.get("videoRenderStart") and data.get("playerState") == "playing"
            except (OSError, ValueError) as error:
                row = {"request_error": type(error).__name__}
                ready = False
            # A missing native video-size callback must not suppress the screen check.
            # Capture whenever the player reports rendered video, and report size separately.
            visible_candidate = ready and not row.get("backgroundPaused")
            row["screen_motion"] = False
            if visible_candidate:
                try:
                    frame = capture_video(adb_command)
                    attempt = row.get("attempt")
                    previous = previous_frame if previous_frame_attempt == attempt else None
                    row.update(compare_video(frame, previous))
                    # 纯灰画面和黑屏之间的全屏亮度跳变也不算节目画面变化。
                    previous_frame = None if row["screen_near_black"] or row["screen_flat"] else frame
                    previous_frame_attempt = attempt
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    row["screen_error"] = type(error).__name__
                    previous_frame = None
            else:
                previous_frame = None
            now = time.monotonic()
            if first_frame is None and ready:
                first_frame = now
                last_advance = now
                last_normal = now
                last_motion = now
                start_proxy = row["proxy"]
                print(f"播放器已报告首帧，开始 {args.seconds} 秒画面和播放指标采样。", flush=True)
            if first_frame is not None:
                if "screen_near_black" in row:
                    visual_samples += 1
                    black_samples += int(row["screen_near_black"])
                    flat_samples += int(row["screen_flat"])
                if row["screen_motion"]:
                    motion_samples += 1
                    last_motion = now
                row["seconds_without_screen_motion"] = round(now - last_motion, 2)
                longest_no_motion = max(longest_no_motion, now - last_motion)
            row["elapsed_seconds"] = round(now - (first_frame if first_frame is not None else begin), 2)
            row["phase"] = "playing" if first_frame is not None else "startup"
            samples.write(json.dumps(row, ensure_ascii=False) + "\n")
            samples.flush()
            if first_frame is None:
                if now - begin >= args.recovery_timeout:
                    stop_reason = "等待首帧超时"
                    issues[stop_reason] += 1
                    break
            else:
                playback_samples += 1
                if "request_error" in row:
                    issues["诊断请求失败"] += 1
                else:
                    if "screen_error" in row:
                        issues["截屏失败"] += 1
                    if not ready:
                        issues["未在播放"] += 1
                    if row.get("backgroundPaused"):
                        issues["应用进入后台"] += 1
                    if "other_resolution" in row:
                        issues["实际分辨率偏离目标"] += 1
                    if not height:
                        issues["缺少实际视频分辨率"] += 1
                    attempt, pos = row.get("attempt"), row.get("currentPositionMs")
                    if not isinstance(pos, int):
                        issues["缺少播放位置"] += 1
                    if last_attempt is not None and last_attempt != attempt:
                        issues["播放尝试切换"] += 1
                    elif last_position is not None and isinstance(pos, int) and pos < last_position:
                        issues["播放时钟回退"] += 1
                    fps = row.get("videoOutputFps")
                    fps_known = row.get("videoMetricsSupported") is not False and isinstance(fps, (int, float))
                    advances = isinstance(pos, int) and last_position is not None and pos > last_position
                    if advances:
                        last_advance = now
                        if (
                            visible_candidate and (not fps_known or fps >= 20)
                            and row["screen_motion"]
                        ):
                            last_normal = now
                            normal_samples += 1
                    last_attempt = attempt
                    if isinstance(pos, int):
                        last_position = pos
                    if fps_known:
                        fps_samples += 1
                    if fps_known and fps > 0:
                        good.append(fps)
                    if ready and now - first_frame >= 6 and fps_known and fps < 20:
                        issues["输出低于 20 帧每秒的采样"] += 1
                    last_proxy = row["proxy"]
                longest_stall = max(longest_stall, now - last_advance)
                if now - last_normal >= args.recovery_timeout:
                    stop_reason = "播放未在时限内恢复"
                    issues[stop_reason] += 1
                    break
                if now - first_frame >= args.seconds:
                    break
            time.sleep(2)
    if longest_stall >= 8:
        issues["进度至少停滞 8 秒"] += 1
    if longest_no_motion >= args.freeze_seconds:
        issues["画面连续无明显变化"] += 1
    if first_frame is not None and motion_samples == 0:
        issues["从未观察到有效的画面变化"] += 1
    summary = {
        "channel": args.channel,
        "build": args.build,
        "expected_backend": args.backend,
        "target_height": args.height,
        "stop_reason": stop_reason,
        "recovery_timeout_seconds": args.recovery_timeout,
        "seconds_observed": round(now - first_frame, 1) if first_frame is not None else 0,
        "first_frame_wait_s": round(first_frame - begin, 1) if first_frame is not None else None,
        "longest_position_stall_seconds": round(longest_stall, 1),
        "longest_without_screen_motion_seconds": round(longest_no_motion, 1),
        "screen_freeze_threshold_seconds": args.freeze_seconds,
        "visual_samples": visual_samples,
        "motion_samples": motion_samples,
        "near_black_samples": black_samples,
        "flat_samples": flat_samples,
        "median_output_fps": round(statistics.median(good), 2) if good else None,
        "fps_samples": fps_samples,
        "normal_samples": normal_samples,
        "playback_samples": playback_samples,
        "proxy_delta": {
            key: value - start_proxy[key]
            for key, value in last_proxy.items()
            if isinstance(value, int) and isinstance(start_proxy.get(key), int)
        },
        "issues": dict(issues),
    }
    report = json.dumps(summary, ensure_ascii=False, indent=2)
    (args.output / "summary.json").write_text(report + "\n", encoding="utf-8")
    print(report, flush=True)
    return int(bool(issues))


if __name__ == "__main__":
    sys.exit(main())
