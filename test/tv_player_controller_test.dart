import 'package:fijkplayer_ijkfix/fijkplayer_ijkfix.dart';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:legacytv_live/core/player/tv_player_controller.dart';
import 'package:legacytv_live/core/tv/models.dart';

void main() {
  test('进度前进时即使缓冲标记滞留也不重播', () {
    String? reason(int age, bool buffering) => TvPlayerController.recoveryReason(
      positionAgeMs: age,
      buffering: buffering,
      bufferingAgeMs: 10000,
      outputStalled: false,
    );
    expect(reason(50, true), isNull);
    expect(reason(3000, false), isNull);
    expect(reason(8000, true), isNotNull);
    expect(reason(6000, false), isNotNull);
  });

  testWidgets('重置隔离旧渲染和进度事件，只有新视频首帧能取消超时', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const plugin = MethodChannel('befovy.com/fijk');
    const native = MethodChannel('befovy.com/fijkplayer/9');
    const events = MethodChannel('befovy.com/fijkplayer/event/9');
    const codec = StandardMethodCodec();
    var source = 0;
    var prepares = 0;
    var refreshes = 0;
    Future<void> emit(int id, String event, Map<String, dynamic> data) async {
      await messenger.handlePlatformMessage(
        events.name,
        codec.encodeSuccessEnvelope({'sourceId': id, 'event': event, ...data}),
        (_) {},
      );
    }
    Future<void> state(int id, FijkState state) => emit(id, 'state_change', {'new': state.index, 'old': -1});
    messenger.setMockMethodCallHandler(plugin, (call) async => call.method == 'createPlayer' ? 9 : null);
    messenger.setMockMethodCallHandler(events, (call) async => null);
    messenger.setMockMethodCallHandler(native, (call) async {
      switch (call.method) {
        case 'setDataSource':
          source = call.arguments['sourceId'] as int;
          await state(source, FijkState.initialized);
          break;
        case 'prepareAsync':
          prepares++;
          await state(source, FijkState.asyncPreparing);
          break;
        case 'reset':
          await state(source, FijkState.idle);
          break;
      }
      return null;
    });

    final controller = TvPlayerController(refreshStream: () async { refreshes++; });
    await controller.initialize();
    const stream = TvStream(url: 'http://127.0.0.1/live.m3u8');
    await controller.play(stream);
    final old = source;
    await state(old, FijkState.started);
    await emit(old, 'rendering_start', {'type': 'video'});
    await emit(old, 'freeze', {'value': true});
    await emit(old, 'pos', {'pos': 1234});
    expect(controller.rendered, isTrue);
    expect(controller.buffering, isTrue);
    expect(controller.currentPosition.inMilliseconds, 1234);

    await controller.play(stream);
    expect(source, isNot(old));
    await state(old, FijkState.started);
    await emit(old, 'rendering_start', {'type': 'video'});
    await emit(old, 'pos', {'pos': 5678});
    await emit(old, 'freeze', {'value': true});
    await state(source, FijkState.prepared);
    await emit(source, 'rendering_start', {'type': 'audio'});
    expect(controller.rendered, isFalse);
    expect(controller.buffering, isFalse);
    expect(controller.currentPosition, Duration.zero);
    expect(controller.firstVideoFrameDelayMs, isNull);
    await tester.pump(const Duration(seconds: 36));
    await tester.pump();
    expect(refreshes, 1);
    expect(prepares, 2);

    await controller.play(const TvStream(url: 'http://127.0.0.1/replay.m3u8', catchup: true));
    await state(source, FijkState.completed);
    await state(source, FijkState.completed);
    await tester.pump(const Duration(seconds: 36));
    expect(controller.state, TvPlaybackState.completed);
    expect(refreshes, 1);
    // 控制器已有的播放队列与事件订阅均在 Widget 测试的虚拟时间区创建。
    var released = false;
    unawaited(controller.disposePlayer().then((_) => released = true));
    await tester.pump();
    expect(released, isTrue, reason: '播放队列和原生事件订阅应已释放');
  }, timeout: const Timeout(Duration(seconds: 25)));
}
