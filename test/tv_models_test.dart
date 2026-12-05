import 'package:flutter_test/flutter_test.dart';

import 'package:legacytv_live/core/tv/models.dart';

void main() {
  test('节目单和直播流可以往返序列化', () {
    final program = TvProgram(
      title: '新闻联播',
      start: DateTime.utc(2026, 12, 5, 19),
      end: DateTime.utc(2026, 12, 5, 19, 30),
      group: '央视',
      children: const [TvProgram(title: '子节目')],
    );
    final restoredProgram = TvProgram.fromJson(program.toJson());
    expect(restoredProgram.title, '新闻联播');
    expect(restoredProgram.children.single.title, '子节目');

    const stream = TvStream(
      url: 'https://live.cctv.cn/main.m3u8',
      candidates: ['https://live.cctv.cn/main.m3u8', 'https://live.cctv.cn/backup.m3u8'],
      catchup: true,
      source: 'bkliveinfo',
    );
    final restoredStream = TvStream.fromJson(stream.toJson());
    expect(restoredStream.url, stream.url);
    expect(restoredStream.candidates, stream.candidates);
    expect(restoredStream.catchup, isTrue);
  });

  test('清晰度默认高质量', () {
    expect(TvQualityLabel.fromKey(null), TvQuality.high);
    expect(TvQualityLabel.fromKey('standard'), TvQuality.standard);
  });
}
