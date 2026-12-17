import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kids_learn_app/content/audio_versions.dart';
import 'package:kids_learn_app/content/voice_manifest.dart';

/// 換過音檔卻沒更新雜湊 → 玩家會繼續聽到瀏覽器快取的舊音檔。
void main() {
  test('音檔雜湊與實際檔案一致（不一致請跑 dart run tool/gen_audio_versions.dart）', () {
    audioVersions.forEach((String path, String v) {
      final String now = md5
          .convert(File('assets/$path').readAsBytesSync())
          .toString()
          .substring(0, 8);
      expect(v, now, reason: path);
    });
  });

  test('每段語音都有雜湊', () {
    for (final String key in voiceManifest) {
      expect(audioVersions, contains('voice/$key.mp3'));
    }
  });
}
