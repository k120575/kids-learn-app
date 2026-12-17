import 'dart:async';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;

import '../content/audio_versions.dart';
import '../content/voice_manifest.dart';
import 'progress_store.dart';
import 'widgets/penguin.dart';

/// 全 App 的聲音出口：
/// - 語音：優先播放預先烤好的「HsiaoChen 國語音檔」（`assets/voice/<md5>.mp3`），
///   發音標準一致、完全離線；找不到對應音檔才退回裝置內建 TTS。
/// - 背景音樂：輕鬆無歌詞循環（`assets/music/bgm.mp3`）。**講話/出題時自動壓低
///   音量（ducking），講完再恢復**，不蓋過語音與題目音效。
/// - 點擊回饋：系統音效 + 觸覺回饋。
///
/// 音檔由 `tool/gen_voice.py`（edge-tts）產生，雜湊集合在 voice_manifest.dart；
/// 背景音樂由 `tool/gen_bgm.py` 合成。
class AudioService with WidgetsBindingObserver {
  AudioService._();
  static final AudioService instance = AudioService._();

  final FlutterTts _tts = FlutterTts();
  final AudioPlayer _voice = AudioPlayer(); // 語音
  final AudioPlayer _sfx = AudioPlayer(); // 題目音效（動物/樂器）
  final AudioPlayer _beat = AudioPlayer(); // 節奏鼓聲
  final AudioPlayer _cheer = AudioPlayer(); // 答對歡呼音
  final AudioPlayer _bgm = AudioPlayer(); // 背景音樂（循環）
  // 分開播放器：避免「歡呼音被下一題的動物聲切掉」「最後一拍被歡呼切掉」。

  // ----- 背景音樂閃避（ducking）-----
  /// 目前正在「講話/出題」的播放器集合；非空 → 壓低背景音樂。
  final Set<AudioPlayer> _talking = <AudioPlayer>{};
  Timer? _restoreTimer;
  bool _bgmPlaying = false;

  /// 背景音樂是否「因切到背景而被暫停」（回前景時據此決定要不要接著播）。
  bool _bgmPausedByLifecycle = false;

  /// 語音閘門：speak/speakForDuration 時「同步」開啟，語音自然播完
  /// （onPlayerComplete）或被 stop 時關閉。waitUntilVoiceIdle 等這個 gate，
  /// 確保「題目/音效」一定等關卡名稱（或上一句）念完才出聲。
  /// 用 gate 而非查 _voice.state：play() 還沒切到 playing 狀態時查 state 會誤判成
  /// 「沒在播」而不等待 → 聲音重疊。gate 在 speak 呼叫當下同步開啟，不會有此競態。
  Completer<void>? _voiceGate;

  /// 壓低時的音量倍率（相對使用者設定的背景音量）。
  static const double _duckFactor = 0.25;

  /// 「離開關卡」計數：每次 stop() +1。用來讓「等待後才出聲」的流程（如
  /// speakAfterVoice）自我取消——若在 await 期間發生過 stop()（玩家退出關卡），
  /// 喚醒後比對 epoch 不同就不再出聲，避免「退出後語音仍念到結束」。
  /// 用整數比較而非 Timer/旗標，純同步、測試安全（不會留 pending timer）。
  int _stopEpoch = 0;

  Future<void> init() async {
    try {
      // audio context：所有播放器「混音、互不搶焦點」。
      // 預設 gain 會讓每個播放器各自 requestAudioFocus(GAIN)，後播的會搶走焦點、
      // 把背景音樂暫停掉 → 改用 mixWithOthers（Android focus none）由我們自己用
      // 音量做 ducking。必須「逐一」設定（這些播放器在 setAudioContext 前就建立，
      // 不會自動套用全域設定）。
      final AudioContext ctx = AudioContextConfig(
        focus: AudioContextConfigFocus.mixWithOthers,
      ).build();
      await AudioPlayer.global.setAudioContext(ctx);
      for (final AudioPlayer pl in <AudioPlayer>[
        _voice,
        _sfx,
        _beat,
        _cheer,
        _bgm,
      ]) {
        await pl.setAudioContext(ctx);
      }
    } catch (_) {}
    try {
      for (final AudioPlayer pl in <AudioPlayer>[_voice, _sfx, _beat, _cheer]) {
        await pl.setReleaseMode(ReleaseMode.stop);
      }
      await _bgm.setReleaseMode(ReleaseMode.loop); // 背景音樂循環
    } catch (_) {}
    // 監聽「會講話的播放器」狀態，動態壓低/恢復背景音樂。
    for (final AudioPlayer pl in <AudioPlayer>[_voice, _sfx, _beat]) {
      pl.onPlayerStateChanged.listen((PlayerState st) => _onTalkState(pl, st));
    }
    // 語音自然播完 → 關閉語音閘門（讓等待中的題目/音效接著播）。
    _voice.onPlayerComplete.listen((_) => _closeVoiceGate());
    // 監聽 App 生命週期：切到背景時暫停音訊，省電（不然背景音樂會一直播）。
    WidgetsBinding.instance.addObserver(this);
    try {
      await _tts.setLanguage('zh-TW');
      await _tts.setSpeechRate(0.45);
      await _tts.setPitch(1.1);
      // false：發出即返回，不可阻塞遊戲流程。
      await _tts.awaitSpeakCompletion(false);
    } catch (_) {}
    // 依設定啟動背景音樂。
    // 網頁版不在這裡啟動：瀏覽器在第一次點擊前不會載入音檔，play() 會一直等不到
    // 「準備完成」而卡住整個啟動流程（白畫面）。改由 onFirstUserGesture() 啟動。
    if (ProgressStore.instance.musicEnabled && !kIsWeb) {
      await startBgm();
    }
  }

  /// App 切到背景/回前景時的音訊處理：背景時暫停背景音樂、停掉語音與音效，
  /// 避免在背景持續發聲耗電；回前景且音樂仍開著時無縫接著播。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 網頁版：切到別的頁籤時聲音照常播（像串流影音那樣常駐），不暫停也不打斷語音。
    // 暫停是為了手機 App 退到背景時省電；瀏覽器頁籤沒有這個問題，
    // 而且語音被切掉後不會重念，小孩回來會漏聽題目。
    if (kIsWeb) return;
    switch (state) {
      case AppLifecycleState.resumed:
        if (_bgmPausedByLifecycle) {
          _bgmPausedByLifecycle = false;
          // 用 startBgm 重新播放（比 resume 穩：長時間背景後播放器可能被系統回收，
          // resume 會失敗；startBgm 內部會自行檢查音樂是否開啟）。
          startBgm().catchError((Object _) {});
        }
        break;
      case AppLifecycleState.inactive:
        break; // 短暫狀態（如下拉通知）不處理，避免一直暫停/恢復閃爍
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        if (_bgmPlaying) _bgmPausedByLifecycle = true;
        _bgm.pause().catchError((Object _) {});
        _closeVoiceGate();
        for (final AudioPlayer pl in <AudioPlayer>[
          _voice,
          _sfx,
          _beat,
          _cheer,
        ]) {
          pl.stop().catchError((Object _) {});
        }
        _tts.stop().catchError((Object _) {});
        break;
    }
  }

  /// 網頁版在第一次點擊前一律不出聲：此時 play() 等不到音檔載入，
  /// 呼叫端若 await 它會整段流程卡住。點擊後（[onFirstUserGesture]）才放行。
  bool get _webLocked => kIsWeb && !_webGestureSeen;

  bool get _enabled => ProgressStore.instance.soundEnabled && !_webLocked;

  /// 音檔來源。網頁版一律走網址（UrlSource）而不是 AssetSource：
  /// audioplayers 6.7.0 的 AudioCache.load 在「同一個音檔第二次播放」時會呼叫
  /// dart:io 的 File.existsSync()（沒有 kIsWeb 判斷），在瀏覽器丟出
  /// `Unsupported operation: _Namespace` → 任何聲音在網頁上都只能播一次
  /// （切回頁籤後背景音樂回不來、重複的語音/音效全部靜音）。
  /// 走網址就完全不經過 AudioCache；瀏覽器自己會快取檔案。
  Source _asset(String path) =>
      kIsWeb ? UrlSource(webAudioUrl(path)) : AssetSource(path);

  /// 網頁版音檔網址，後面接「檔案內容的雜湊」：音檔重錄後網址就變，
  /// 瀏覽器不會再拿快取裡的舊音檔；沒改的音檔照樣用快取。
  @visibleForTesting
  static String webAudioUrl(String path) =>
      'assets/assets/$path?v=${audioVersions[path] ?? '0'}';

  /// 先下載到瀏覽器快取。網址必須和播放時完全相同，才用得到同一份快取。
  static Future<void> _fetchWebAudio(String asset) async {
    final String path = asset.substring('assets/'.length);
    final http.Response r = await http.get(
      Uri.base.resolve(webAudioUrl(path)),
    );
    if (r.statusCode != 200) throw Exception('音檔下載失敗 ${r.statusCode}');
  }

  String _key(String text) =>
      md5.convert(utf8.encode(text)).toString().substring(0, 16);

  /// 這句台詞有沒有烤好的音檔（沒有的話 speak 會靜音；呼叫端可據此改用別的念法）。
  bool hasVoice(String text) => voiceManifest.contains(_key(text));

  // ===================== 背景音樂 =====================

  /// 開始（或恢復）播放背景音樂。未啟用或缺檔則安靜略過。
  ///
  /// 注意：音量必須透過 [play] 的 volume 參數帶入。Android MediaPlayer 在「尚未
  /// 設定音源」時呼叫 setVolume 會進入錯誤狀態（error -38）導致整個播放失敗，
  /// 所以這裡不可先 setVolume 再 play。
  Future<void> startBgm() async {
    if (!ProgressStore.instance.musicEnabled) return;
    try {
      await _bgm.setReleaseMode(ReleaseMode.loop);
      await _bgm.play(_asset('music/bgm.mp3'), volume: _targetBgmVolume());
      _bgmPlaying = true;
    } catch (_) {
      _bgmPlaying = false; // 缺檔：保持安靜，不影響其他功能
    }
  }

  bool _webGestureSeen = false;

  /// 網頁版專用：瀏覽器在「使用者第一次點擊」之前會擋掉所有自動播放，
  /// 所以 init() 裡啟動的背景音樂在網頁上是無聲的。第一次點擊時由 App 根部呼叫這裡，
  /// 重新啟動背景音樂。其他平台不受此限制，直接略過。
  void onFirstUserGesture() {
    if (!kIsWeb || _webGestureSeen) return;
    _webGestureSeen = true;
    startBgm().catchError((Object _) {});
  }

  Future<void> stopBgm() async {
    _bgmPlaying = false;
    try {
      await _bgm.stop();
    } catch (_) {}
  }

  /// 設定改變（開關/音量）時呼叫，即時生效。
  Future<void> applyMusicSetting() async {
    if (ProgressStore.instance.musicEnabled) {
      if (_bgmPlaying) {
        await _bgm.setVolume(_targetBgmVolume());
      } else {
        await startBgm();
      }
    } else {
      await stopBgm();
    }
  }

  double _targetBgmVolume() {
    final double base = ProgressStore.instance.musicVolume;
    return _talking.isEmpty ? base : base * _duckFactor;
  }

  void _onTalkState(AudioPlayer pl, PlayerState st) {
    if (st == PlayerState.playing) {
      _talking.add(pl);
      _restoreTimer?.cancel();
      _applyBgmVolume();
    } else {
      // stopped / completed / paused → 該來源講完了。
      if (_talking.remove(pl) && _talking.isEmpty) {
        // 稍微延遲再恢復，避免「兩段語音之間」音量忽高忽低的抖動。
        _restoreTimer?.cancel();
        _restoreTimer = Timer(const Duration(milliseconds: 350), () {
          if (_talking.isEmpty) _applyBgmVolume();
        });
      }
    }
  }

  void _applyBgmVolume() {
    if (!_bgmPlaying) return;
    _bgm.setVolume(_targetBgmVolume()).catchError((Object _) {});
  }

  // ===================== 語音 =====================

  /// 開啟語音閘門（同步）。放掉上一個等待者再建新的。
  void _openVoiceGate() {
    final Completer<void>? old = _voiceGate;
    if (old != null && !old.isCompleted) old.complete();
    _voiceGate = Completer<void>();
  }

  /// 關閉語音閘門：喚醒所有 waitUntilVoiceIdle 的等待者。
  void _closeVoiceGate() {
    final Completer<void>? g = _voiceGate;
    if (g != null && !g.isCompleted) g.complete();
    _voiceGate = null;
  }

  /// 念一段話：只播烤好的國語音檔。沒有對應音檔就「不出聲」，
  /// 絕不使用裝置內建 TTS（那會是外國腔的爛中文，且會與音檔疊在一起）。
  Future<void> speak(String text) async {
    if (!_enabled || text.isEmpty) return;
    final String key = _key(text);
    if (!voiceManifest.contains(key)) return; // 沒烤的就靜音
    _openVoiceGate(); // 同步開閘：保證緊接著（甚至下一個 frame）的 waitUntilVoiceIdle 等得到
    final int epoch = _stopEpoch;
    try {
      await _voice.stop();
      if (epoch != _stopEpoch) return; // 準備期間已離開關卡
      await _voice.play(_asset('voice/$key.mp3'));
    } catch (_) {
      _closeVoiceGate();
    }
  }

  /// 等目前的語音（speak，例如剛進關卡時念的關卡名稱）播完才返回；
  /// 逾時保護避免卡住。用來確保題目/音效不會蓋過關卡名稱或上一句提示。
  Future<void> waitUntilVoiceIdle({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final Completer<void>? gate = _voiceGate;
    if (gate == null || gate.isCompleted) return;
    try {
      await gate.future.timeout(timeout);
    } catch (_) {}
  }

  /// 念一段話，但先等目前的語音（通常是進場時念的關卡名稱）播完再念，
  /// 避免第一句題目/提示蓋掉關卡名稱。用於每個遊戲「進場後的第一句」。
  Future<void> speakAfterVoice(String text) async {
    final int epoch = _stopEpoch;
    final Completer<void>? waited = _voiceGate;
    await waitUntilVoiceIdle();
    if (epoch != _stopEpoch) return; // 等待期間玩家已離開關卡 → 不再念
    // 等待期間已經開始念別的話（玩家提早作答）→ 這句引導語過時了，不要插進去切斷它。
    final Completer<void>? now = _voiceGate;
    if (now != null && !now.isCompleted && !identical(now, waited)) return;
    await speak(text);
  }

  Future<void> stop() async {
    _closeVoiceGate(); // 被打斷時也要放掉等待者，避免卡住
    _stopEpoch++; // 標記「離開」：等待後才出聲的流程喚醒後會比對而自我取消
    for (final AudioPlayer pl in <AudioPlayer>[_voice, _sfx, _beat, _cheer]) {
      try {
        await pl.stop();
      } catch (_) {}
    }
    try {
      await _tts.stop();
    } catch (_) {}
  }

  /// 念一段話並「等它播完」才返回（用於需要先講完再做下一步，例如節奏示範）。
  Future<void> speakAndWait(String text) async {
    if (!_enabled || text.isEmpty) return;
    final String key = _key(text);
    if (!voiceManifest.contains(key)) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      return;
    }
    _openVoiceGate();
    try {
      await _voice.stop();
      await _voice.play(_asset('voice/$key.mp3'));
      await _voice.onPlayerComplete.first.timeout(
        const Duration(seconds: 3),
        onTimeout: () {},
      );
    } catch (_) {
      _closeVoiceGate();
    }
  }

  /// 念一段話，並等「實際音檔長度 + [extra]」才返回（用 getDuration 取得真實長度，
  /// 不靠不可靠的完成事件）。節奏示範用：確保語音念完再敲鼓、不疊聲。
  Future<void> speakForDuration(
    String text, {
    Duration extra = const Duration(milliseconds: 500),
  }) async {
    if (!_enabled || text.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 800));
      return;
    }
    final String key = _key(text);
    if (!voiceManifest.contains(key)) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      return;
    }
    _openVoiceGate();
    final int epoch = _stopEpoch;
    try {
      await _voice.stop();
      await _voice.setSource(_asset('voice/$key.mp3'));
      final Duration? d = await _voice.getDuration();
      if (epoch != _stopEpoch) return; // 載入期間已離開關卡
      await _voice.resume();
      // 取不到長度時用保守的 2.8s 後備（最長提示語約 2.7s），避免鼓聲疊到語音。
      await Future<void>.delayed(
        (d ?? const Duration(milliseconds: 2800)) + extra,
      );
    } catch (_) {
      _closeVoiceGate();
      await Future<void>.delayed(const Duration(milliseconds: 2800));
    }
  }

  /// 「一段接一段念」用（例如逐字念算式：七、加、五、等於多少）。
  /// 先等音檔載入完、開始播了才開始算間隔：網頁版音檔第一次要從網路載入，
  /// 開始播的時間不固定，若發出後就開始算，下一段會把上一段切掉（聽起來字念一半）。
  ///
  /// 間隔長度＝max([minGap], 音檔長度 − 結尾留白)。原本只用固定間隔，個位數剛好，
  /// 但兩位數（「九十四」）還沒念完就被下一段切掉。烤出來的音檔結尾固定有約 0.87 秒
  /// 留白（實測），扣掉它就是「念完」的時間點。
  Future<void> speakPaced(String text, Duration minGap) async {
    Duration gap = minGap;
    final String key = _key(text);
    if (_enabled && text.isNotEmpty && voiceManifest.contains(key)) {
      _openVoiceGate();
      final int epoch = _stopEpoch;
      try {
        await _voice.stop();
        await _loadVoice(key);
        final Duration? d = await _voice.getDuration();
        if (epoch != _stopEpoch) return; // 載入期間已離開關卡 → 不要退出後才冒出聲音
        await _voice.resume();
        if (d != null) {
          final Duration spoken = d - _voiceTailSilence;
          if (spoken > gap) gap = spoken;
        }
      } catch (_) {
        _closeVoiceGate();
      }
    }
    await Future<void>.delayed(gap);
  }

  /// 載入一段語音（不播放）；網路太慢就放棄，不讓遊戲卡住。
  /// 網頁版失敗會自動重試一次。重試要換網址：audioplayers 網頁版對「同一個網址」
  /// 會直接回報已就緒、不會重新載入。期間已換成別句或已離開關卡就不重試。
  Future<void> _loadVoice(String key) async {
    const Duration limit = Duration(seconds: 4);
    final int epoch = _stopEpoch;
    final Completer<void>? gate = _voiceGate;
    try {
      await _voice.setSource(_asset('voice/$key.mp3')).timeout(limit);
    } catch (_) {
      if (!kIsWeb || epoch != _stopEpoch || !identical(gate, _voiceGate)) {
        rethrow;
      }
      await _voice
          .setSource(UrlSource('${webAudioUrl('voice/$key.mp3')}&retry=1'))
          .timeout(limit);
    }
  }

  /// 已經下載過（瀏覽器有快取）的語音。
  final Set<String> _preloaded = <String>{};

  /// 測試用：換掉實際下載動作（設定後非網頁環境也會走預載流程）。
  @visibleForTesting
  Future<void> Function(String asset)? debugVoiceFetcher;

  /// 把幾段語音先下載好（網頁版），失敗各自動重試到 [attempts] 次。
  /// 「一段接一段」念的題目（算式）開念前要先確認整題都拿得到，否則少一段就變成
  /// 只念「等於多少」。回傳 false＝有缺，呼叫端應整題不念，不要念一半。
  /// App 版音檔就在安裝包裡，直接回傳 true。
  Future<bool> preloadVoices(Iterable<String> texts, {int attempts = 3}) async {
    if (!_enabled) return true;
    final Future<void> Function(String)? fetch =
        debugVoiceFetcher ??
        (kIsWeb ? _fetchWebAudio : null);
    if (fetch == null) return true;
    Future<bool> one(String key) async {
      if (_preloaded.contains(key)) return true;
      for (int i = 0; i < attempts; i++) {
        try {
          await fetch(
            'assets/voice/$key.mp3',
          ).timeout(const Duration(seconds: 4));
          _preloaded.add(key);
          return true;
        } catch (_) {}
      }
      return false;
    }

    final List<bool> ok = await Future.wait(
      texts.map(_key).where(voiceManifest.contains).toSet().map(one),
    );
    return ok.every((bool b) => b);
  }

  /// 烤好的語音檔結尾留白（edge-tts 產生，實測約 0.87 秒）；保守取 0.75 秒。
  static const Duration _voiceTailSilence = Duration(milliseconds: 750);

  Future<bool> _playOn(AudioPlayer pl, String file) async {
    if (!_enabled) return false;
    final int epoch = _stopEpoch;
    try {
      await pl.stop();
      if (epoch != _stopEpoch) return true; // 準備期間已離開關卡
      await pl.play(_asset('sfx/$file'));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 題目音效（動物/樂器，`assets/sfx/<file>`）。缺檔回傳 false（退回語音）。
  /// 先等關卡名稱/上一句語音念完，避免聲音與語音重疊。
  Future<bool> playSfx(String file) async {
    final int epoch = _stopEpoch;
    await waitUntilVoiceIdle();
    if (epoch != _stopEpoch) return true; // 等待期間已離開關卡
    return _playOn(_sfx, file);
  }

  /// 播題目音效並「等它播完」才返回（用實際長度）。
  /// 用於聽音辨識遊戲（聲音尋寶/樂器配對）：必須先聽完聲音才開放作答。
  /// 缺檔或關音回傳 false（呼叫端退回語音提示）。
  Future<bool> playSfxAndWait(String file) async {
    if (!_enabled) return false;
    final int epoch = _stopEpoch;
    await waitUntilVoiceIdle(); // 先讓關卡名稱/上一句語音念完，避免重疊
    if (epoch != _stopEpoch) return true; // 等待期間已離開關卡
    try {
      await _sfx.stop();
      await _sfx.setSource(_asset('sfx/$file'));
      final Duration? d = await _sfx.getDuration();
      if (epoch != _stopEpoch) return true; // 載入期間已離開關卡
      await _sfx.resume();
      await Future<void>.delayed(
        (d ?? const Duration(milliseconds: 1500)) +
            const Duration(milliseconds: 300),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 節奏鼓聲（獨立播放器，不會被歡呼音切掉）。
  /// 先等關卡名稱/上一句語音念完，避免鼓聲與語音重疊。
  Future<bool> playBeat(String file) async {
    final int epoch = _stopEpoch;
    await waitUntilVoiceIdle();
    if (epoch != _stopEpoch) return true; // 等待期間已離開關卡
    return _playOn(_beat, file);
  }

  /// 答對歡呼音（獨立播放器，不會被下一題音效切掉）。
  Future<bool> playCheer(String file) => _playOn(_cheer, file);

  /// 點擊回饋。
  Future<void> tap() async {
    try {
      await SystemSound.play(SystemSoundType.click);
      await HapticFeedback.selectionClick();
    } catch (_) {}
  }

  static const List<String> _praises = <String>[
    '太棒了！',
    '答對了！',
    '你好厲害！',
    '你做到了！',
    '好棒喔！',
  ];
  int _praiseIdx = 0;

  /// 答對：觸覺 + 歡呼音（有 success 音檔就播，沒有則念鼓勵語）。
  Future<void> correct() async {
    Penguin.react(PenguinPose.cheer);
    try {
      await HapticFeedback.lightImpact();
      final bool cheered = await playCheer('success.mp3');
      if (!cheered) {
        final String p = _praises[_praiseIdx % _praises.length];
        _praiseIdx++;
        await speak(p);
      }
    } catch (_) {}
  }

  /// 答錯：溫和提示，不責備。
  Future<void> wrong() async {
    Penguin.react(PenguinPose.encourage);
    try {
      await HapticFeedback.mediumImpact();
      await speak('再試一次');
    } catch (_) {}
  }

  /// 完成一個遊戲；[newTrophy]＝這次有解鎖新獎盃，念完第一句再接著念獎盃那句。
  Future<void> finished({bool newTrophy = false}) async {
    await speak('全部完成，好棒！');
    if (newTrophy) await speakAfterVoice('太棒了，你得到一個新獎盃！');
  }
}
