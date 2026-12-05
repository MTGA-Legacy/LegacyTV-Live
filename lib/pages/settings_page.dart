import 'dart:ui';

import 'package:flutter/material.dart';

import '../core/player/tv_player_controller.dart';
import '../core/tv/tv_store.dart';

class SettingsPage extends StatelessWidget {
  final TvStore store;
  final TvPlayerController player;

  const SettingsPage({super.key, required this.store, required this.player});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xff101010),
      appBar: AppBar(
        title: const Text('设置'),
        backgroundColor: const Color(0xff171717),
        leading: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.of(context).pop()),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(56, 28, 56, 40),
        children: [
          const Text('播放', style: TextStyle(color: Colors.lightBlueAccent, fontSize: 18)),
          _item('解码方式', '软件解码（IJK/FFmpeg）'),
          _item('当前画面', player.resolution == Size.zero ? '等待首帧' : '${player.resolution.width.toInt()} × ${player.resolution.height.toInt()}'),
          _item('播放状态', _stateLabel(player.state)),
          _item('诊断', player.diagnosis),
          _item('视频位置', '${player.currentPosition.inSeconds}s'),
          _item('缓冲状态', player.buffering ? '缓冲中 (${player.bufferPercent}%)' : '正常'),
          const SizedBox(height: 28),
          const Text('调试', style: TextStyle(color: Colors.lightBlueAccent, fontSize: 18)),
          _item('局域网调试接口', '端口 10381'),
          _item('当前频道', store.current?.name ?? '未选择'),
          _item('节目单', '${store.programs.length} 项'),
          const SizedBox(height: 34),
          const Text('返回键关闭设置。应用退到后台后会暂停播放并停止地址刷新。', style: TextStyle(color: Colors.white54, fontSize: 17, height: 1.5)),
        ],
      ),
    );
  }

  Widget _item(String title, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Row(children: [
          Text(title, style: const TextStyle(color: Colors.white, fontSize: 21)),
          const Spacer(),
          Text(value, style: const TextStyle(color: Colors.white60, fontSize: 19)),
        ]),
      );

  String _stateLabel(TvPlaybackState state) {
    switch (state) {
      case TvPlaybackState.loading:
        return '连接中';
      case TvPlaybackState.playing:
        return '播放中';
      case TvPlaybackState.completed:
        return '已结束';
      case TvPlaybackState.error:
        return '播放失败';
      case TvPlaybackState.idle:
        return '待机';
    }
  }
}
