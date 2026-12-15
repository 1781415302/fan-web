import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart'
    show DioException, DioExceptionType, RequestOptions;
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/api/media_api.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/download.dart';
import 'package:fan_web/models/user.dart';
import 'package:fan_web/providers/anime_provider.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/providers/download_provider.dart';
import 'package:fan_web/models/playback_interaction.dart' as model;
import 'package:fan_web/providers/player_provider.dart';
import 'package:fan_web/screens/player_screen.dart';
import 'package:fan_web/services/progress_outbox.dart'
    show progressOutboxProvider;
import 'package:fan_web/widgets/player_gesture_surface.dart';

import 'library_test_fakes.dart';

void main() {
  group('buildPlayerMedia', () {
    test('uses a media token and preserves resume position', () async {
      final built = await buildPlayerMedia(
        requestMediaToken: (episodeId) async {
          expect(episodeId, 7);
          return const MediaTokenResult(
            token: 'media+/token',
            expiresAt: '2026-08-17T12:00:00Z',
          );
        },
        serverUrl: 'http://127.0.0.1:8080/',
        episodeId: 7,
        startPositionSeconds: 125,
      );

      expect(
        built.media.uri.toString(),
        'http://127.0.0.1:8080/api/episodes/7/stream?media_token=media%2B%2Ftoken',
      );
      expect(
        built.media.uri.toString(),
        isNot(contains('LOGIN_MUST_NOT_APPEAR')),
      );
      expect(built.media.uri.toString(), isNot(contains('?token=')));
      expect(built.media.start, const Duration(seconds: 125));
      expect(built.expiresAt, DateTime.parse('2026-08-17T12:00:00Z'));
    });

    test('treats MediaTokenUnsupported as a hard fail', () async {
      String? url;
      await expectLater(() async {
        final built = await buildPlayerMedia(
          requestMediaToken: (_) async => throw const MediaTokenUnsupported(),
          serverUrl: 'http://127.0.0.1:8080',
          episodeId: 7,
          startPositionSeconds: 0,
        );
        url = built.media.uri.toString();
        return built.media;
      }, throwsA(isA<MediaTokenUnsupported>()));
      expect(url, isNull);
      expect(url ?? '', isNot(contains('token=')));
    });

    for (final error in <Object>[
      const ApiException(2001, '未登录'),
      const ApiException(9999, '服务器错误'),
      TimeoutException('timeout'),
      const FormatException('bad response'),
    ]) {
      test('does not fall back for ${error.runtimeType}', () async {
        expect(
          () => buildPlayerMedia(
            requestMediaToken: (_) async => throw error,
            serverUrl: 'http://127.0.0.1:8080',
            episodeId: 7,
            startPositionSeconds: 0,
          ),
          throwsA(same(error)),
        );
      });
    }
  });

  group('shouldQueueProgress', () {
    test('dispose-0 sentinel must not queue', () {
      expect(shouldQueueProgress(0), isFalse);
      expect(shouldQueueProgress(-1), isFalse);
    });

    test('positive position may queue', () {
      expect(shouldQueueProgress(1), isTrue);
      expect(shouldQueueProgress(590), isTrue);
    });
  });

  group('playbackRateOptions', () {
    test('exposes five rates and no 0.75', () {
      expect(playbackRateOptions, <double>[0.5, 1, 1.25, 1.5, 2]);
      expect(playbackRateOptions.contains(0.75), isFalse);
    });

    test('unknown rate falls back to 1 and is not persisted', () {
      expect(normalizePlaybackRate(0.75), 1);
      expect(normalizePlaybackRate(3), 1);
      expect(normalizePlaybackRate(1.25), 1.25);
      expect(playbackRateLabel(1), '1x');
      expect(playbackRateLabel(1.25), '1.25x');
    });
  });

  group('nextEpisodeOf', () {
    const first = Episode(
      id: 10,
      animeId: 1,
      epNumber: 1,
      title: '01',
      filePath: '01.mkv',
      duration: 0,
    );
    const second = Episode(
      id: 11,
      animeId: 1,
      epNumber: 2,
      title: '02',
      filePath: '02.mkv',
      duration: 0,
    );

    test('returns the next episode id when present', () {
      expect(nextEpisodeOf([first, second], 10)?.id, 11);
    });

    test('returns null on the last episode', () {
      expect(nextEpisodeOf([first, second], 11), isNull);
      expect(nextEpisodeOf([first], 10), isNull);
    });
  });

  group('prevEpisodeOf', () {
    const first = Episode(
      id: 10,
      animeId: 1,
      epNumber: 1,
      title: '01',
      filePath: '01.mkv',
      duration: 0,
    );
    const second = Episode(
      id: 11,
      animeId: 1,
      epNumber: 2,
      title: '02',
      filePath: '02.mkv',
      duration: 0,
    );

    test('returns the previous episode id when present', () {
      expect(prevEpisodeOf([first, second], 11)?.id, 10);
    });

    test('returns null on the first episode', () {
      expect(prevEpisodeOf([first, second], 10), isNull);
      expect(prevEpisodeOf([first], 10), isNull);
    });
  });
  group('PlayerState temporary rate', () {
    test('defaults to no temporary rate and keeps normal rate 1', () {
      const state = PlayerState();
      expect(state.playbackRate, 1);
      expect(state.temporaryPlaybackRate, isNull);
      expect(state.isTemporaryBoosting, isFalse);
      expect(state.effectivePlaybackRate, 1);
    });

    test('effective rate prefers temporary over normal selection', () {
      const state = PlayerState(playbackRate: 1.25, temporaryPlaybackRate: 3);
      expect(state.isTemporaryBoosting, isTrue);
      expect(state.effectivePlaybackRate, 3);
      expect(state.playbackRate, 1.25);
    });

    test('copyWith keeps temporary rate when not passed', () {
      const state = PlayerState(playbackRate: 2, temporaryPlaybackRate: 1.5);
      final next = state.copyWith(isPlaying: true, position: Duration.zero);
      expect(next.temporaryPlaybackRate, 1.5);
      expect(next.playbackRate, 2);
      expect(next.effectivePlaybackRate, 1.5);
    });

    test('copyWith clears temporary rate with the clear flag', () {
      const state = PlayerState(playbackRate: 2, temporaryPlaybackRate: 1.5);
      final next = state.copyWith(clearTemporaryPlaybackRate: true);
      expect(next.temporaryPlaybackRate, isNull);
      expect(next.isTemporaryBoosting, isFalse);
      expect(next.effectivePlaybackRate, 2);
    });

    test('copyWith value wins over clear flag', () {
      const state = PlayerState(temporaryPlaybackRate: 2);
      final next = state.copyWith(
        temporaryPlaybackRate: 2.5,
        clearTemporaryPlaybackRate: true,
      );
      expect(next.temporaryPlaybackRate, 2.5);
    });

    test('copyWith preserves existing nullable clear flags', () {
      const state = PlayerState(
        error: 'e',
        notice: 'n',
        restoredPosition: 10,
        temporaryPlaybackRate: 2,
      );
      final next = state.copyWith(clearError: true, clearNotice: true);
      expect(next.error, isNull);
      expect(next.notice, isNull);
      expect(next.restoredPosition, 10);
      expect(next.temporaryPlaybackRate, 2);
    });
  });

  group('player_provider rate re-export', () {
    test('re-exports the shared normal rate definitions', () {
      expect(identical(playbackRateOptions, model.playbackRateOptions), isTrue);
      expect(normalizePlaybackRate(3), model.normalizePlaybackRate(3));
      expect(playbackRateLabel(3), '1x');
      expect(model.temporaryPlaybackRateLabel(3), '3x');
    });
  });

  _sessionWiringTests();
  _seekByTests();
  _skipSeekWiringTests();
  _manualWatchedTests();
  _episodePickerTests();
  _fwpTests();
  _r22Tests();
  _r22bTests();
  _r22cTests();
  _r22dTests();
  _r22eTests();
  _r22fTests();
  _r22gTests();
  _r22hTests();
  _r22iTests();
  _r22jTests();
  _r22lTests();
}

// ── 生产 Notifier / PlayerScreen 接线层测试：轻量原生替身，不加载 libmpv ──

/// 记录型原生 Player 替身：open/seek 可用 Completer 阻塞。
class _FakeNativePlayer implements mk.Player {
  final playingController = StreamController<bool>.broadcast();
  final positionController = StreamController<Duration>.broadcast();
  final errorController = StreamController<String>.broadcast();
  // 默认不 emit：既有用例中 state.duration 仍为 0、未完成。
  final durationController = StreamController<Duration>.broadcast();
  final completedController = StreamController<bool>.broadcast();

  int openCount = 0;
  int playCount = 0;
  int pauseCount = 0;
  int disposeCount = 0;
  // 非空时 native pause 挂起到 gate 完成。
  Completer<void>? pauseGate;
  // 默认关闭：开启后下一次 pause 抛错（仅生效一次）。
  bool failNextPause = false;
  final List<Duration> seeks = <Duration>[];
  final List<double> rateWrites = <double>[];
  Completer<void>? openGate;
  Completer<void>? seekGate;
  // 默认关闭：开启后下一次 seek 在 gate 完成后抛错（仅生效一次）。
  bool failNextSeek = false;
  // 每次 open 的媒体（地址与起播位置）。
  final List<mk.Media> opened = <mk.Media>[];
  // 开启后 seek 不改变实际位置（模拟起播定位确认失败的流）。
  bool ignoreSeeks = false;

  bool _playing = false;
  Duration _position = Duration.zero;

  void setPosition(Duration position) {
    _position = position;
    positionController.add(position);
  }

  @override
  mk.PlayerState get state => mk.PlayerState(
    playing: _playing,
    position: _position,
    duration: const Duration(minutes: 24),
  );

  @override
  late final mk.PlayerStream stream = mk.PlayerStream(
    const Stream.empty(),
    playingController.stream,
    completedController.stream,
    positionController.stream,
    durationController.stream,
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    const Stream.empty(),
    errorController.stream,
  );

  @override
  mk.PlatformPlayer? get platform => null;

  @override
  Future<void> open(mk.Playable playable, {bool play = true}) async {
    openCount++;
    if (playable is mk.Media) {
      opened.add(playable);
    }
    final gate = openGate;
    if (gate != null) {
      await gate.future;
    }
  }

  @override
  Future<void> play() async {
    playCount++;
    _playing = true;
    playingController.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    final shouldFail = failNextPause;
    failNextPause = false;
    final gate = pauseGate;
    if (gate != null) {
      await gate.future;
    }
    if (shouldFail) {
      throw StateError('pause failed');
    }
    _playing = false;
    playingController.add(false);
  }

  @override
  Future<void> seek(Duration duration) async {
    seeks.add(duration);
    final shouldFail = failNextSeek;
    failNextSeek = false;
    final gate = seekGate;
    if (gate != null) {
      await gate.future;
    }
    if (shouldFail) {
      throw StateError('seek failed');
    }
    if (ignoreSeeks) {
      return;
    }
    _position = duration;
  }

  @override
  Future<void> setRate(double rate) async {
    rateWrites.add(rate);
  }

  @override
  Future<void> setSubtitleTrack(mk.SubtitleTrack track) async {}

  @override
  Future<void> dispose() async {
    disposeCount++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeVideoController implements mkv.VideoController {
  _FakeVideoController(this.player);

  @override
  final mk.Player player;

  @override
  final notifier = ValueNotifier<mkv.PlatformVideoController?>(null);

  @override
  final ValueNotifier<int?> id = ValueNotifier<int?>(null);

  @override
  final ValueNotifier<Rect?> rect = ValueNotifier<Rect?>(null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMediaApi extends MediaApi {
  _FakeMediaApi() : super(ApiClient());

  int fetchCount = 0;
  final List<int> requestedEpisodeIds = <int>[];
  Completer<void>? fetchGate;
  Object? fetchError;
  // 依次消费的一次性取票失败。
  final List<Object> nextErrors = <Object>[];
  // 票据有效期；默认 30 秒（不满足预读缓存的 5 分钟剩余要求）。
  Duration tokenLifetime = const Duration(seconds: 30);

  @override
  Future<MediaTokenResult> fetchMediaToken(int episodeId) async {
    fetchCount++;
    requestedEpisodeIds.add(episodeId);
    final gate = fetchGate;
    if (gate != null) {
      await gate.future;
    }
    final error = fetchError;
    if (error != null) {
      throw error;
    }
    if (nextErrors.isNotEmpty) {
      throw nextErrors.removeAt(0);
    }
    // 默认 30 秒内过期：播放器 error 时走临近过期刷新与 15 秒守卫路径。
    return MediaTokenResult(
      token: 'media-$fetchCount',
      expiresAt: DateTime.now().add(tokenLifetime).toUtc().toIso8601String(),
    );
  }
}

class _SessionProgressApi extends FakeProgressApi {
  @override
  Future<EpisodeProgress> getEpisodeProgress(int episodeId) async {
    return EpisodeProgress(
      episodeId: episodeId,
      position: 0,
      watched: false,
      updatedAt: '',
    );
  }

  @override
  Future<void> reportProgress(
    int episodeId,
    int position,
    bool watched, {
    String? token,
  }) async {}
}

class _NoDownloadNotifier extends DownloadNotifier {
  @override
  Map<DownloadKey, DownloadTaskState> build() => const {};

  // 已完成的恢复 Future 与空目录（5.7：3P 的替身提供）。
  @override
  Future<void> get ready => Future<void>.value();

  @override
  String? localFilePath(String serverUrl, int episodeId) => null;

  @override
  List<Episode> localEpisodes(String serverUrl, int animeId) =>
      const <Episode>[];
}

/// 下载替身：已完成 ready（可挂起）与给定的本地文件 / 本地集数目录。
class _LocalDownloadNotifier extends _NoDownloadNotifier {
  _LocalDownloadNotifier(this.files, [this.episodes = const <Episode>[]]);

  final Map<int, String> files;
  final List<Episode> episodes;

  @override
  String? localFilePath(String serverUrl, int episodeId) =>
      serverUrl == _serverUrl ? files[episodeId] : null;

  @override
  List<Episode> localEpisodes(String serverUrl, int animeId) => [
    for (final episode in episodes)
      if (serverUrl == _serverUrl &&
          episode.animeId == animeId &&
          files.containsKey(episode.id))
        episode,
  ];
}

/// 可挂起 / 注入失败的 SharedPreferences 包装（只实现生产路径用到的方法）。
class _GatedPrefs implements SharedPreferences {
  _GatedPrefs(this.inner);

  final SharedPreferences inner;
  // 非空时 setString 挂起到 gate 完成。
  Completer<void>? setGate;
  // 开启后下一次 setString 返回 false（仅生效一次）。
  bool failNextSet = false;
  int setCount = 0;

  @override
  String? getString(String key) => inner.getString(key);

  @override
  Future<bool> setString(String key, String value) async {
    setCount++;
    final gate = setGate;
    if (gate != null) {
      await gate.future;
    }
    if (failNextSet) {
      failNextSet = false;
      return false;
    }
    return inner.setString(key, value);
  }

  @override
  Future<bool> remove(String key) => inner.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Natives {
  _Natives({
    FakeAnimeApi? animeApi,
    FakeProgressApi? progressApi,
    this.apiServerUrl = 'http://127.0.0.1:8080',
    this.downloads,
    this.initialPrefs = const <String, Object>{},
    this.gatePrefs = false,
    this.onPlayerCreated,
  }) : animeApi = animeApi ?? FakeAnimeApi(),
       progressApi = progressApi ?? _SessionProgressApi();

  // 非空时替换默认的空下载目录。
  final DownloadNotifier Function()? downloads;
  // SharedPreferences 初始值（预置 pending / 确认缓存）。
  final Map<String, Object> initialPrefs;
  // 开启后以 _GatedPrefs 包装，可挂起或注入存储失败。
  final bool gatePrefs;
  // 新原生播放器创建时回调（起播前配置替身行为）。
  final void Function(_FakeNativePlayer player)? onPlayerCreated;
  _GatedPrefs? gatedPrefs;

  final List<_FakeNativePlayer> players = <_FakeNativePlayer>[];
  final _FakeMediaApi mediaApi = _FakeMediaApi();
  final FakeAnimeApi animeApi;
  final FakeProgressApi progressApi;
  // 全局 ApiClient 配置到的测试服务器（保留进度 API 替身）。
  final String apiServerUrl;
  late SharedPreferences prefs;
  late _MutableAuthNotifier authNotifier;

  Future<List<Override>> overrides() async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    prefs = await SharedPreferences.getInstance();
    final SharedPreferences effectivePrefs = gatePrefs
        ? (gatedPrefs = _GatedPrefs(prefs))
        : prefs;
    return [
      sharedPreferencesProvider.overrideWithValue(effectivePrefs),
      // 与固定 AuthState 同步配置地址与票据；apiServerUrl 可故意错配。
      apiClientProvider.overrideWithValue(
        ApiClient()
          ..configure(apiServerUrl)
          ..setToken(userAuthState().token),
      ),
      authProvider.overrideWith(
        () => authNotifier = _MutableAuthNotifier(userAuthState()),
      ),
      animeApiProvider.overrideWithValue(animeApi),
      progressApiProvider.overrideWithValue(progressApi),
      mediaApiProvider.overrideWithValue(mediaApi),
      downloadProvider.overrideWith(downloads ?? _NoDownloadNotifier.new),
      playerEngineFactoryProvider.overrideWithValue(() {
        final player = _FakeNativePlayer();
        players.add(player);
        onPlayerCreated?.call(player);
        return (player: player, videoController: _FakeVideoController(player));
      }),
    ];
  }
}

PlayerConfig _configFor(int episodeId) => PlayerConfig(
  animeId: 1,
  episodeId: episodeId,
  userId: 2,
  serverUrl: 'http://127.0.0.1:8080',
  token: 'tok',
);

Future<void> _settle(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

/// 在 Ref 仍有效时完成生产 dispose（幂等），再释放 Provider。
///
/// 现有 dispose 在 await 后读取 state；若等 autoDispose/容器释放后再跑会抛
/// UnmountedRefException（与本轮修复无关的既有时序），测试里先显式收尾。
Future<void> _disposeWhileMounted(
  WidgetTester tester,
  PlayerNotifier notifier,
) async {
  var done = false;
  unawaited(notifier.dispose().whenComplete(() => done = true));
  for (var i = 0; i < 50 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    if (!done) {
      // outbox 使用 SharedPreferences mock，需让真实事件循环推进一次。
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }
  expect(done, isTrue);
}

class _ProviderSession {
  _ProviderSession(this.natives, this.container, this.subscription);

  final _Natives natives;
  final ProviderContainer container;
  final ProviderSubscription<PlayerState> subscription;

  _FakeNativePlayer get player => natives.players.single;
  PlayerState get state => subscription.read();
  PlayerNotifier get notifier =>
      container.read(playerProvider(_configFor(7)).notifier);

  Future<void> close(WidgetTester tester) async {
    // 先在 Ref 仍有效时走生产 dispose（幂等），再释放容器。
    await _disposeWhileMounted(tester, notifier);
    subscription.close();
    container.dispose();
    await _settle(tester);
  }
}

/// 运行生产 PlayerNotifier 初始化，直到首播 play 完成。
Future<_ProviderSession> _startProviderSession(WidgetTester tester) async {
  final natives = _Natives();
  final container = ProviderContainer(overrides: await natives.overrides());
  final subscription = container.listen<PlayerState>(
    playerProvider(_configFor(7)),
    (_, _) {},
  );
  await _settle(tester);
  final session = _ProviderSession(natives, container, subscription);
  expect(session.player.openCount, 1);
  expect(session.player.playCount, 1);
  expect(session.state.isPlaying, isTrue);
  return session;
}

class _ScreenHost extends StatefulWidget {
  const _ScreenHost({super.key});

  @override
  State<_ScreenHost> createState() => _ScreenHostState();
}

class _ScreenHostState extends State<_ScreenHost> {
  int episodeId = 1;

  void switchEpisode(int next) => setState(() => episodeId = next);

  @override
  Widget build(BuildContext context) {
    return PlayerScreen(
      key: const ValueKey('player-screen'),
      animeId: 1,
      episodeId: episodeId,
    );
  }
}

void _sessionWiringTests() {
  group('PlayerScreen 重绑接线', () {
    testWidgets('长按中同一 State 换集：无构建期 Provider 写入，旧句柄不影响新会话', (tester) async {
      final natives = _Natives();
      final hostKey = GlobalKey<_ScreenHostState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: await natives.overrides(),
          child: MaterialApp(home: _ScreenHost(key: hostKey)),
        ),
      );
      await _settle(tester);
      // 等初始控制层自动隐藏，长按落在手势层。
      await tester.pump(const Duration(seconds: 4));
      await _settle(tester);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(PlayerScreen)),
      );
      final oldPlayer = natives.players.single;
      final oldNotifier = container.read(
        playerProvider(_configFor(1)).notifier,
      );
      // 保持旧会话存活，以便断言帧后结束的旧句柄只作用于旧会话。
      final keepOld = container.listen<PlayerState>(
        playerProvider(_configFor(1)),
        (_, _) {},
      );
      expect(container.read(playerProvider(_configFor(1))).isPlaying, isTrue);
      final screenState = tester.state(find.byType(PlayerScreen));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(PlayerGestureSurface)),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await tester.pump();
      expect(
        container.read(playerProvider(_configFor(1))).temporaryPlaybackRate,
        2,
      );
      expect(oldPlayer.rateWrites.last, 2);

      // 保持按住，更新同一 PlayerScreen 的播放配置进入 didUpdateWidget。
      hostKey.currentState!.switchEpisode(2);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        identical(tester.state(find.byType(PlayerScreen)), screenState),
        isTrue,
      );

      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(natives.players, hasLength(2));
      // 捕获的旧句柄在帧后结束：旧会话恢复基准（或旧控制器已关闭时安全空操作）。
      expect(oldPlayer.rateWrites.last, 1);
      final newPlayer = natives.players.last;
      final newState = container.read(playerProvider(_configFor(2)));
      expect(newState.isPlaying, isTrue);

      // 旧手指继续右滑后松手：旧输入已失效，不能改变新会话速率。
      await gesture.moveBy(const Offset(240, 0));
      await tester.pump();
      await gesture.up();
      await _settle(tester);
      expect(tester.takeException(), isNull);
      final after = container.read(playerProvider(_configFor(2)));
      expect(after.temporaryPlaybackRate, isNull);
      expect(after.playbackRate, 1);
      expect(newPlayer.rateWrites.where((rate) => rate != 1), isEmpty);

      await _disposeWhileMounted(tester, oldNotifier);
      keepOld.close();
      await _disposeWhileMounted(
        tester,
        container.read(playerProvider(_configFor(2)).notifier),
      );
      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
    });
  });

  group('媒体票据刷新守卫与续播', () {
    testWidgets('A 守卫超时后迟到 open 完成：play 0 次，无临时倍速', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      player.openGate = Completer<void>();
      player.errorController.add('stream broken');
      await _settle(tester);
      expect(player.openCount, 2);

      await tester.pump(const Duration(seconds: 16));
      await _settle(tester);
      expect(session.state.error, isNotNull);
      expect(session.state.temporaryPlaybackRate, isNull);

      player.openGate!.complete();
      await _settle(tester);
      expect(player.playCount - 1, 0);
      expect(session.natives.mediaApi.fetchCount, 2);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('B 守卫超时后迟到 seek 完成：不自动播放', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      player.setPosition(const Duration(seconds: 100));
      await _settle(tester);
      player.seekGate = Completer<void>();
      player.errorController.add('stream broken');
      await _settle(tester);
      expect(player.openCount, 2);
      expect(player.seeks, [const Duration(seconds: 100)]);

      await tester.pump(const Duration(seconds: 16));
      await _settle(tester);
      expect(session.state.error, isNotNull);

      player.seekGate!.complete();
      await _settle(tester);
      expect(player.playCount - 1, 0);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('C 正常刷新无超时无暂停：按原意图续播一次，无重复 open', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      player.errorController.add('stream broken');
      await _settle(tester);
      expect(player.openCount, 2);
      expect(player.playCount - 1, 1);
      expect(session.state.error, isNull);
      expect(session.natives.mediaApi.fetchCount, 2);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('C 刷新期间用户暂停：open 完成后不恢复', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      player.openGate = Completer<void>();
      player.errorController.add('stream broken');
      await _settle(tester);
      unawaited(session.notifier.pause());
      player.openGate!.complete();
      await _settle(tester);
      expect(player.playCount - 1, 0);
      expect(player.openCount, 2);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('C 刷新期间真正后台：open 完成后不恢复', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      player.openGate = Completer<void>();
      player.errorController.add('stream broken');
      await _settle(tester);
      unawaited(
        session.notifier.handleAppLifecycleState(AppLifecycleState.paused),
      );
      player.openGate!.complete();
      await _settle(tester);
      expect(player.playCount - 1, 0);
      expect(player.pauseCount, 1);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('C 刷新取票失败：旧引擎调速仍可用，不重开', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      session.natives.mediaApi.fetchError = const ApiException(9999, '服务器错误');
      player.errorController.add('stream broken');
      await _settle(tester);
      expect(player.openCount, 1);
      expect(session.state.error, isNotNull);

      unawaited(session.notifier.setPlaybackRate(1.5));
      await _settle(tester);
      expect(player.rateWrites.last, 1.5);
      expect(session.state.playbackRate, 1.5);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });

    testWidgets('C 取票阻塞超时：守卫期间不重入第二条刷新，迟到票据不 open', (tester) async {
      final session = await _startProviderSession(tester);
      final player = session.player;
      final mediaApi = session.natives.mediaApi;
      mediaApi.fetchGate = Completer<void>();
      player.errorController.add('stream broken');
      await _settle(tester);
      expect(mediaApi.fetchCount, 2);

      await tester.pump(const Duration(seconds: 16));
      await _settle(tester);
      expect(session.state.error, isNotNull);
      player.errorController.add('stream broken again');
      await _settle(tester);
      expect(mediaApi.fetchCount, 2);

      mediaApi.fetchGate!.complete();
      await _settle(tester);
      expect(player.openCount, 1);
      expect(player.playCount - 1, 0);

      unawaited(session.notifier.setPlaybackRate(1.5));
      await _settle(tester);
      expect(player.rateWrites.last, 1.5);
      expect(tester.takeException(), isNull);
      await session.close(tester);
    });
  });
}

void _seekByTests() {
  group('PlayerState.canSeekRelative', () {
    const ready = PlayerState(duration: Duration(minutes: 24));

    test('全部满足时允许', () {
      expect(ready.canSeekRelative, isTrue);
    });

    test('duration=0 拒绝', () {
      expect(const PlayerState().canSeekRelative, isFalse);
    });

    test('error 拒绝', () {
      expect(ready.copyWith(error: '播放失败').canSeekRelative, isFalse);
    });

    test('isLoading 拒绝', () {
      expect(ready.copyWith(isLoading: true).canSeekRelative, isFalse);
    });

    test('isRestoring 拒绝', () {
      expect(ready.copyWith(isRestoring: true).canSeekRelative, isFalse);
    });

    test('isCompleted 拒绝', () {
      expect(ready.copyWith(isCompleted: true).canSeekRelative, isFalse);
    });
  });

  group('PlayerNotifier.seekBy', () {
    const step = Duration(seconds: 80);
    const window = Duration(milliseconds: 1600);

    Future<_ProviderSession> startWithDuration(WidgetTester tester) async {
      final session = await _startProviderSession(tester);
      session.player.durationController.add(const Duration(minutes: 24));
      await _settle(tester, 2);
      expect(session.state.duration, const Duration(minutes: 24));
      expect(session.state.canSeekRelative, isTrue);
      return session;
    }

    Future<void> moveTo(
      WidgetTester tester,
      _ProviderSession session,
      Duration position,
    ) async {
      session.player.setPosition(position);
      await _settle(tester, 2);
      expect(session.state.position, position);
    }

    testWidgets('duration=24:00 时 seekBy(80s) 从当前位置下发', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      final target = session.notifier.seekBy(step);
      expect(target, const Duration(minutes: 11, seconds: 20));
      expect(session.player.seeks.last, target);
      await _settle(tester, 2);
      expect(session.state.position, target);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('seek 未完成且 position 仍报旧值时连调累加，且不触碰 play/pause', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));
      final playBefore = session.player.playCount;
      final pauseBefore = session.player.pauseCount;
      session.player.seekGate = Completer<void>();

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 11, seconds: 20),
      );
      await tester.pump(const Duration(milliseconds: 150));
      session.player.setPosition(const Duration(minutes: 10));
      await tester.pump(const Duration(milliseconds: 150));
      expect(session.state.position, const Duration(minutes: 10));

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 12, seconds: 40),
      );
      expect(
        session.player.seeks.last,
        const Duration(minutes: 12, seconds: 40),
      );

      session.player.seekGate!.complete();
      session.player.seekGate = null;
      await _settle(tester, 2);
      expect(session.player.playCount, playBefore);
      expect(session.player.pauseCount, pauseBefore);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('基线窗口到期后起点回到 state.position', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 11, seconds: 20),
      );
      await _settle(tester, 2);
      await tester.pump(window);
      // 窗口到期后 position 流回报的新位置成为起点。
      await moveTo(tester, session, const Duration(minutes: 5));
      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 6, seconds: 20),
      );

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('seek(15:00) 后立即 seekBy 从 15:00 起算', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      unawaited(session.notifier.seek(const Duration(minutes: 15)));
      await tester.pump(const Duration(milliseconds: 100));
      session.player.setPosition(const Duration(minutes: 10));
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 16, seconds: 20),
      );

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('末尾钳制到 duration-1s，已在上限时返回 null', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 23, seconds: 30));

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 23, seconds: 59),
      );
      await _settle(tester, 2);
      await tester.pump(window);

      await moveTo(tester, session, const Duration(minutes: 23, seconds: 59));
      final seeksBefore = session.player.seeks.length;
      expect(session.notifier.seekBy(step), isNull);
      expect(session.player.seeks.length, seeksBefore);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('23:59.5 时 seekBy(+80s) 不回退，返回 null 且不下发 seek', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(
        tester,
        session,
        const Duration(minutes: 23, seconds: 59, milliseconds: 500),
      );

      final seeksBefore = session.player.seeks.length;
      expect(session.notifier.seekBy(step), isNull);
      expect(session.player.seeks.length, seeksBefore);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('0:00:00.5 时 seekBy(-80s) 钳到 0 并下发 seek(0)', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(milliseconds: 500));

      expect(session.notifier.seekBy(-step), Duration.zero);
      expect(session.player.seeks.last, Duration.zero);
      await _settle(tester, 2);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('seek#1 失败不清除 seek#2 已登记的基线', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      final gate1 = Completer<void>();
      session.player.seekGate = gate1;
      session.player.failNextSeek = true;
      unawaited(session.notifier.seek(const Duration(minutes: 5)));
      await tester.pump(const Duration(milliseconds: 50));

      // seek#2 不挂起，完成后 position 流仍报旧值。
      session.player.seekGate = null;
      unawaited(session.notifier.seek(const Duration(minutes: 15)));
      await _settle(tester, 2);
      session.player.setPosition(const Duration(minutes: 10));
      await _settle(tester, 2);
      expect(session.state.position, const Duration(minutes: 10));

      gate1.complete();
      await _settle(tester, 2);
      expect(session.state.notice, '跳转失败，请稍后重试');

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 16, seconds: 20),
      );

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('相同目标：seek#1 失败不清除仍挂起的 seek#2 基线', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      // seek#1 → 15:00，挂起并最终失败。
      final gate1 = Completer<void>();
      session.player.seekGate = gate1;
      session.player.failNextSeek = true;
      var seek1Done = false;
      unawaited(
        session.notifier
            .seek(const Duration(minutes: 15))
            .whenComplete(() => seek1Done = true),
      );
      await tester.pump(const Duration(milliseconds: 50));

      // seek#2 → 同样 15:00，保持挂起。
      final gate2 = Completer<void>();
      session.player.seekGate = gate2;
      var seek2Done = false;
      unawaited(
        session.notifier
            .seek(const Duration(minutes: 15))
            .whenComplete(() => seek2Done = true),
      );
      await tester.pump(const Duration(milliseconds: 50));
      session.player.seekGate = null;

      gate1.complete();
      await _settle(tester, 2);
      expect(seek1Done, isTrue);
      expect(session.state.notice, '跳转失败，请稍后重试');
      expect(seek2Done, isFalse);
      expect(session.state.position, const Duration(minutes: 10));

      expect(
        session.notifier.seekBy(step),
        const Duration(minutes: 16, seconds: 20),
      );
      expect(
        session.player.seeks.last,
        const Duration(minutes: 16, seconds: 20),
      );
      await _settle(tester, 2);

      gate2.complete();
      await _settle(tester, 2);
      expect(seek2Done, isTrue);

      await tester.pump(window);
      await session.close(tester);
    });

    testWidgets('duration 未知时返回 null 且不下发 seek', (tester) async {
      final session = await _startProviderSession(tester);
      expect(session.state.duration, Duration.zero);

      expect(session.notifier.seekBy(step), isNull);
      expect(session.player.seeks, isEmpty);

      await session.close(tester);
    });

    testWidgets('emit completed 后返回 null', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));
      session.player.completedController.add(true);
      await _settle(tester, 2);
      expect(session.state.isCompleted, isTrue);

      final seeksBefore = session.player.seeks.length;
      expect(session.notifier.seekBy(step), isNull);
      expect(session.player.seeks.length, seeksBefore);

      await session.close(tester);
    });

    testWidgets('基线窗口内 dispose：无 pending timer', (tester) async {
      final session = await startWithDuration(tester);
      await moveTo(tester, session, const Duration(minutes: 10));

      expect(session.notifier.seekBy(step), isNotNull);
      await _settle(tester, 2);
      // 不推进 1.5 s 窗口直接销毁；测试框架会在结束时校验 pending timer。
      final notifier = session.notifier;
      await session.close(tester);
      expect(notifier.seekBy(step), isNull);
      expect(tester.takeException(), isNull);
    });
  });
}

/// 三集夹具：PlayerScreen 取中间集，保证上一集/下一集按钮都存在。
FakeAnimeApi _threeEpisodeApi() => FakeAnimeApi()
  ..episodes = const <Episode>[
    Episode(
      id: 1,
      animeId: 1,
      epNumber: 1,
      title: '01',
      filePath: '01.mkv',
      duration: 0,
    ),
    Episode(
      id: 2,
      animeId: 1,
      epNumber: 2,
      title: '02',
      filePath: '02.mkv',
      duration: 0,
    ),
    Episode(
      id: 3,
      animeId: 1,
      epNumber: 3,
      title: '03',
      filePath: '03.mkv',
      duration: 0,
    ),
  ];

class _MountedScreen {
  _MountedScreen(this.tester, this.natives);

  final WidgetTester tester;
  final _Natives natives;

  _FakeNativePlayer get player => natives.players.single;
  ProviderContainer get container =>
      ProviderScope.containerOf(tester.element(find.byType(PlayerScreen)));
  PlayerState get state => container.read(playerProvider(_configFor(2)));
  PlayerNotifier get notifier =>
      container.read(playerProvider(_configFor(2)).notifier);

  Future<void> close() async {
    await _disposeWhileMounted(tester, notifier);
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
  }
}

/// 以指定逻辑尺寸挂载真实 PlayerScreen（episodeId=2，前后集都存在）。
Future<_MountedScreen> _mountSkipScreen(
  WidgetTester tester, {
  Size size = const Size(360, 640),
  double textScale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final natives = _Natives();
  final overrides = await natives.overrides();
  // _Natives.overrides() 第 4 项为 animeApiProvider，替换为三集夹具。
  overrides[3] = animeApiProvider.overrideWithValue(_threeEpisodeApi());
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const PlayerScreen(animeId: 1, episodeId: 2),
      ),
    ),
  );
  await _settle(tester);
  final mounted = _MountedScreen(tester, natives);
  expect(mounted.player.openCount, 1);
  expect(mounted.state.isPlaying, isTrue);
  return mounted;
}

TextButton _skipButton(WidgetTester tester) => tester.widget<TextButton>(
  find.descendant(
    of: find.byKey(const Key('player-skip-forward')),
    matching: find.byType(TextButton),
  ),
);

void _skipSeekWiringTests() {
  group('跳过按钮接线', () {
    testWidgets('点击按钮：seeks 含 起点+80s，pause/play 计数不变', (tester) async {
      final screen = await _mountSkipScreen(tester);
      screen.player.durationController.add(const Duration(minutes: 24));
      screen.player.setPosition(const Duration(minutes: 10));
      await _settle(tester, 2);
      expect(screen.state.canSeekRelative, isTrue);
      expect(_skipButton(tester).onPressed, isNotNull);
      final pauses = screen.player.pauseCount;
      final plays = screen.player.playCount;

      await tester.tap(find.byKey(const Key('player-skip-forward')));
      await _settle(tester, 2);
      expect(tester.takeException(), isNull);
      expect(
        screen.player.seeks,
        contains(const Duration(minutes: 11, seconds: 20)),
      );
      expect(screen.player.pauseCount, pauses);
      expect(screen.player.playCount, plays);

      await tester.pump(const Duration(seconds: 2));
      await screen.close();
    });

    testWidgets('未 emit duration（加载态）时按钮 onPressed 为 null', (tester) async {
      final screen = await _mountSkipScreen(tester);
      expect(screen.state.duration, Duration.zero);
      expect(_skipButton(tester).onPressed, isNull);
      await screen.close();
    });

    testWidgets('尺寸矩阵 + textScaler 1.5：无 overflow，按钮不与居中簇相交', (tester) async {
      const sizes = [Size(360, 640), Size(800, 360), Size(320, 568)];
      for (final size in sizes) {
        final screen = await _mountSkipScreen(
          tester,
          size: size,
          textScale: 1.5,
        );
        screen.player.durationController.add(const Duration(minutes: 24));
        await _settle(tester, 2);
        expect(tester.takeException(), isNull, reason: '$size');
        expect(find.byTooltip('上一集'), findsOneWidget, reason: '$size');
        expect(find.byTooltip('下一集'), findsOneWidget, reason: '$size');
        final play = find.byTooltip(screen.state.isPlaying ? '暂停' : '播放');
        final cluster = tester
            .getRect(find.byTooltip('上一集'))
            .expandToInclude(tester.getRect(play))
            .expandToInclude(tester.getRect(find.byTooltip('下一集')));
        final button = tester.getRect(
          find.byKey(const Key('player-skip-forward')),
        );
        expect(button.width, lessThanOrEqualTo(64), reason: '$size');
        expect(button.height, greaterThanOrEqualTo(40), reason: '$size');
        expect(
          button.overlaps(cluster),
          isFalse,
          reason: '$size $button $cluster',
        );
        await screen.close();
      }
    });
  });

  group('拖动灵敏度接线', () {
    Future<Duration> dragOnce(
      WidgetTester tester, {
      required Size size,
      required Duration duration,
    }) async {
      final screen = await _mountSkipScreen(tester, size: size);
      screen.player.durationController.add(duration);
      const start = Duration(minutes: 5);
      screen.player.setPosition(start);
      await _settle(tester, 2);
      // 等控制层自动隐藏，拖动落在手势层。
      await tester.pump(const Duration(seconds: 4));
      await _settle(tester);
      final seeksBefore = screen.player.seeks.length;

      await tester.drag(
        find.byType(PlayerGestureSurface),
        const Offset(100, 0),
      );
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(screen.player.seeks.length, greaterThan(seeksBefore));
      final delta = screen.player.seeks.last - start;
      expect(delta, greaterThan(Duration.zero));
      expect(delta, lessThanOrEqualTo(const Duration(seconds: 30)));

      await tester.pump(const Duration(seconds: 2));
      await screen.close();
      return delta;
    }

    testWidgets('手势层右拖 100px：增量在 (0, 30s]，与屏宽和时长无关', (tester) async {
      final narrow = await dragOnce(
        tester,
        size: const Size(360, 640),
        duration: const Duration(minutes: 24),
      );
      final wide = await dragOnce(
        tester,
        size: const Size(800, 360),
        duration: const Duration(minutes: 24),
      );
      final longer = await dragOnce(
        tester,
        size: const Size(360, 640),
        duration: const Duration(minutes: 48),
      );
      expect(wide, narrow);
      expect(longer, narrow);
    });
  });
}

// ── 选集与手动标为已看完：真实 GoRouter + PlayerScreen + PlayerNotifier ──

const _serverUrl = 'http://127.0.0.1:8080';

/// 推进帧并让真实事件循环跑一轮：真实 autoDispose 的释放回调在 FakeAsync 之外调度，
/// 其后续（订阅取消、原生释放、outbox 写入）需要真实事件循环推进。
Future<void> _settleIo(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

const _otherUser = User(
  id: 3,
  username: 'viewer2',
  isAdmin: false,
  createdAt: '2026-08-01T00:00:00Z',
);

/// 可在测试中切换登录状态的认证替身（同服换账号 / 只换 token）。
class _MutableAuthNotifier extends FixedAuthNotifier {
  _MutableAuthNotifier(super.fixed);

  /// 切号时显式联动全局 ApiClient 的地址与票据（与生产 AuthNotifier 一致）。
  void setAuth(AuthState next) {
    final client = ref.read(apiClientProvider);
    final serverUrl = next.serverUrl;
    if (serverUrl != null && serverUrl.isNotEmpty) {
      client.configure(serverUrl);
    }
    client.setToken(
      next.status == AuthStatus.authenticated ? next.token : null,
    );
    state = next;
  }
}

typedef _ReportCall = ({
  int episodeId,
  int position,
  bool watched,
  String? token,
});

/// 进度 API 替身：按集返回 watched，记录全部上报并可挂起/注入失败。
class _ScriptedProgressApi extends _SessionProgressApi {
  final Set<int> watchedEpisodes = <int>{};
  final List<_ReportCall> reports = <_ReportCall>[];
  // 非空时手动标记（position=0 哨兵）挂起到 gate 完成。
  Completer<void>? manualGate;
  // 依次消费的手动标记失败。
  final List<Object> manualErrors = <Object>[];
  // 自动上报（正位置）统一失败，模拟离线。
  Object? autoReportError;
  // 非空时自动上报（正位置）挂起到 gate 完成（ACK 挂起）。
  Completer<void>? autoGate;
  // 远端断点（秒），缺省 0。
  final Map<int, int> remotePositions = <int, int>{};
  // 非空时进度 GET 挂起到 gate 完成。
  Completer<void>? progressGate;
  // 进度 GET 统一失败（离线）。
  Object? progressError;
  int getCount = 0;

  List<_ReportCall> get manualReports =>
      reports.where((call) => call.position == 0).toList(growable: false);

  @override
  Future<EpisodeProgress> getEpisodeProgress(int episodeId) async {
    getCount++;
    final gate = progressGate;
    if (gate != null) {
      await gate.future;
    }
    final error = progressError;
    if (error != null) {
      throw error;
    }
    return EpisodeProgress(
      episodeId: episodeId,
      position: remotePositions[episodeId] ?? 0,
      watched: watchedEpisodes.contains(episodeId),
      updatedAt: '',
    );
  }

  @override
  Future<void> reportProgress(
    int episodeId,
    int position,
    bool watched, {
    String? token,
  }) async {
    reports.add((
      episodeId: episodeId,
      position: position,
      watched: watched,
      token: token,
    ));
    if (position == 0) {
      final gate = manualGate;
      if (gate != null) {
        await gate.future;
      }
      if (manualErrors.isNotEmpty) {
        throw manualErrors.removeAt(0);
      }
      return;
    }
    final autoGateFuture = autoGate?.future;
    if (autoGateFuture != null) {
      await autoGateFuture;
    }
    final error = autoReportError;
    if (error != null) {
      throw error;
    }
  }
}

/// 集数 API 替身：可注入失败、挂起并计数。
class _ScriptedAnimeApi extends FakeAnimeApi {
  int listEpisodesCount = 0;
  Completer<void>? listGate;
  final List<Object> listEpisodesErrors = <Object>[];

  @override
  Future<List<Episode>> listEpisodes(int animeId) async {
    listEpisodesCount++;
    final gate = listGate;
    if (gate != null) {
      await gate.future;
    }
    if (listEpisodesErrors.isNotEmpty) {
      throw listEpisodesErrors.removeAt(0);
    }
    return episodes;
  }
}

/// 列表 ID 与集号不同：[100, 105, 122] 显示第 [1, 5, 8] 话；
/// 另含异番、非正 ID 与重复 ID 行，验证过滤与去重。
_ScriptedAnimeApi _pickerAnimeApi() =>
    _ScriptedAnimeApi()
      ..episodes = const <Episode>[
        Episode(
          id: 100,
          animeId: 1,
          epNumber: 1,
          title: '序章',
          filePath: '01.mkv',
          duration: 1440,
        ),
        Episode(
          id: 0,
          animeId: 1,
          epNumber: 2,
          title: '无效',
          filePath: '02.mkv',
          duration: 1440,
        ),
        Episode(
          id: 105,
          animeId: 1,
          epNumber: 5,
          title: '第五话',
          filePath: '05.mkv',
          duration: 1440,
        ),
        Episode(
          id: 105,
          animeId: 1,
          epNumber: 6,
          title: '重复',
          filePath: '06.mkv',
          duration: 1440,
        ),
        Episode(
          id: 300,
          animeId: 9,
          epNumber: 7,
          title: '异番',
          filePath: '07.mkv',
          duration: 1440,
        ),
        Episode(
          id: 122,
          animeId: 1,
          epNumber: 8,
          title: '',
          filePath: '08.mkv',
          duration: 1440,
        ),
      ];

/// 与 PlayerScreen 生产构造一致的 family key（经 watch 路由进入，标题「番剧」）。
PlayerConfig _routeConfig(
  int episodeId, {
  required int episodeNumber,
  int userId = 2,
  bool localOnly = false,
}) => PlayerConfig(
  animeId: 1,
  episodeId: episodeId,
  userId: userId,
  serverUrl: _serverUrl,
  token: 'tok',
  animeTitle: '番剧',
  episodeNumber: episodeNumber,
  localOnly: localOnly,
);

/// 模拟详情页 / 继续看：await pushNamed('watch') 返回后才刷新。
class _EntryPage extends StatefulWidget {
  const _EntryPage({required this.harness});

  final _RouteHarness harness;

  @override
  State<_EntryPage> createState() => _EntryPageState();
}

class _EntryPageState extends State<_EntryPage> {
  Future<void> _open() async {
    await context.pushNamed(
      'watch',
      pathParameters: const {'id': '1', 'epId': '100'},
      extra: PlayerLaunchInfo(
        animeTitle: '番剧',
        episodeNumber: 1,
        localOnly: widget.harness.localOnly,
      ),
    );
    if (mounted) {
      widget.harness.refreshCount++;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: FilledButton(
          key: const Key('open-player'),
          onPressed: () => unawaited(_open()),
          child: const Text('播放'),
        ),
      ),
    );
  }
}

class _RouteHarness {
  _RouteHarness(this.tester, this.natives, {this.localOnly = false});

  final WidgetTester tester;
  final _Natives natives;
  // 模拟下载页进入（PlayerLaunchInfo.localOnly）。
  final bool localOnly;
  late final GoRouter router;
  int refreshCount = 0;

  ProviderContainer get container =>
      ProviderScope.containerOf(tester.element(find.byType(PlayerScreen)));

  PlayerState stateOf(PlayerConfig config) =>
      container.read(playerProvider(config));

  String get location => router.state.uri.toString();

  Future<void> unmount() async {
    // 真实卸载：不提前显式释放 notifier，由 autoDispose/容器释放走生产回调。
    await tester.pumpWidget(const SizedBox());
    await _settleIo(tester);
    expect(tester.takeException(), isNull);
  }
}

/// 以真实 GoRouter 挂载入口页，并通过 pushNamed('watch') 进入第 1 话（ID 100）。
Future<_RouteHarness> _mountWatchRoute(
  WidgetTester tester, {
  _Natives? natives,
  Size size = const Size(360, 640),
  double textScale = 1,
  bool localOnly = false,
  bool expectPlaying = true,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final harness = _RouteHarness(
    tester,
    natives ??
        _Natives(
          animeApi: _pickerAnimeApi(),
          progressApi: _ScriptedProgressApi(),
        ),
    localOnly: localOnly,
  );
  final router = GoRouter(
    initialLocation: '/',
    routes: [
      GoRoute(
        path: '/',
        builder: (context, state) => _EntryPage(harness: harness),
      ),
      GoRoute(
        path: '/animes/:id/watch/:epId',
        name: 'watch',
        builder: (context, state) {
          final launch = state.extra is PlayerLaunchInfo
              ? state.extra! as PlayerLaunchInfo
              : null;
          return PlayerScreen(
            animeId: int.parse(state.pathParameters['id']!),
            episodeId: int.parse(state.pathParameters['epId']!),
            animeTitle: launch?.animeTitle,
            episodeNumber: launch?.episodeNumber,
            localOnly: launch?.localOnly ?? false,
          );
        },
      ),
    ],
  );
  harness.router = router;
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: await harness.natives.overrides(),
      child: MaterialApp.router(
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
      ),
    ),
  );
  await _settleIo(tester);
  await tester.tap(find.byKey(const Key('open-player')));
  await _settleIo(tester, 20);
  expect(find.byType(PlayerScreen), findsOneWidget);
  expect(harness.natives.players, hasLength(1));
  if (expectPlaying) {
    final state = harness.stateOf(
      _routeConfig(100, episodeNumber: 1, localOnly: localOnly),
    );
    expect(state.isPlaying, isTrue);
    expect(state.isLoading, isFalse);
  }
  return harness;
}

IconButton _markButton(WidgetTester tester) =>
    tester.widget<IconButton>(find.byKey(const Key('player-mark-watched')));

IconButton _iconButtonWithTooltip(WidgetTester tester, String tooltip) =>
    tester.widget<IconButton>(
      find.ancestor(
        of: find.byTooltip(tooltip),
        matching: find.byType(IconButton),
      ),
    );

Future<void> _openPicker(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('player-episode-picker')));
  await _settleIo(tester, 30);
}

/// 选集面板打开时控制层透明度（1 = 可见）。
double _controlsOpacity(WidgetTester tester) => tester
    .widget<AnimatedOpacity>(
      find
          .ancestor(
            of: find.byTooltip('退出播放器'),
            matching: find.byType(AnimatedOpacity),
          )
          .first,
    )
    .opacity;

/// 当前 outbox 中的记录（progress_outbox_v1 原样解码）。
List<Map<String, dynamic>> _outboxRecords(_Natives natives) =>
    _storeRecords(natives, 'progress_outbox_v1');

/// 当前确认断点缓存（fan_web_resume_v1 原样解码）。
List<Map<String, dynamic>> _resumeRecords(_Natives natives) =>
    _storeRecords(natives, 'fan_web_resume_v1');

List<Map<String, dynamic>> _storeRecords(_Natives natives, String key) {
  final raw = natives.prefs.getString(key);
  if (raw == null || raw.isEmpty) {
    return const [];
  }
  final decoded = jsonDecode(raw);
  final values = decoded is Map ? decoded.values : decoded as List;
  return values
      .whereType<Map>()
      .map(Map<String, dynamic>.from)
      .toList(growable: false);
}

void _manualWatchedTests() {
  group('Player manual watched', () {
    testWidgets('暂停且 0 秒、时长未知时标记：发 (id,0,true,token)，无播放器操作，不写 outbox', (
      tester,
    ) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final player = harness.natives.players.single;
      final config = _routeConfig(100, episodeNumber: 1);

      await tester.tap(find.byTooltip('暂停'));
      await _settleIo(tester);
      var state = harness.stateOf(config);
      expect(state.isPlaying, isFalse);
      expect(state.position, Duration.zero);
      expect(state.duration, Duration.zero);
      expect(state.canMarkWatched, isTrue);
      expect(find.byTooltip('标为已看完'), findsOneWidget);
      final pauses = player.pauseCount;
      final plays = player.playCount;
      final seeks = player.seeks.length;
      final rates = player.rateWrites.length;
      final opens = player.openCount;

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      expect(progress.manualReports, [
        (episodeId: 100, position: 0, watched: true, token: 'tok'),
      ]);
      state = harness.stateOf(config);
      expect(state.isWatched, isTrue);
      expect(state.isMarkingWatched, isFalse);
      expect(state.isPlaying, isFalse);
      expect(state.position, Duration.zero);
      expect(state.isCompleted, isFalse);
      expect(find.byTooltip('已看完'), findsOneWidget);
      expect(_markButton(tester).onPressed, isNull);
      expect(player.pauseCount, pauses);
      expect(player.playCount, plays);
      expect(player.seeks.length, seeks);
      expect(player.rateWrites.length, rates);
      expect(player.openCount, opens);
      // 手动 0 秒不写入 PendingProgress。
      expect(
        _outboxRecords(harness.natives).where((r) => r['episode_id'] == 100),
        isEmpty,
      );

      await harness.unmount();
    });

    testWidgets('在途重复点击只发一次：显示标记中…，ACK 后只变更标记 UI', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final player = harness.natives.players.single;
      final config = _routeConfig(100, episodeNumber: 1);
      progress.manualGate = Completer<void>();
      final plays = player.playCount;
      final pauses = player.pauseCount;

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester, 2);
      expect(harness.stateOf(config).isMarkingWatched, isTrue);
      expect(find.byTooltip('标记中…'), findsOneWidget);
      expect(_markButton(tester).onPressed, isNull);
      await tester.tap(
        find.byKey(const Key('player-mark-watched')),
        warnIfMissed: false,
      );
      // 绕过 UI 再调一次：在途资格不满足，不发第二个请求。
      await harness.container
          .read(playerProvider(config).notifier)
          .markCurrentEpisodeWatched();
      await _settleIo(tester, 2);
      expect(progress.manualReports, hasLength(1));

      progress.manualGate!.complete();
      await _settleIo(tester);
      final state = harness.stateOf(config);
      expect(state.isWatched, isTrue);
      expect(state.isMarkingWatched, isFalse);
      expect(state.isPlaying, isTrue);
      expect(find.byTooltip('已看完'), findsOneWidget);
      expect(progress.manualReports, hasLength(1));
      expect(player.playCount, plays);
      expect(player.pauseCount, pauses);
      expect(player.seeks, isEmpty);

      await harness.unmount();
    });

    testWidgets('离线失败不显示成功、可重试；期间无 seek/pause/play', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final player = harness.natives.players.single;
      final config = _routeConfig(100, episodeNumber: 1);
      progress.manualErrors.add(
        DioException(
          requestOptions: RequestOptions(path: 'progress/100'),
          type: DioExceptionType.connectionError,
        ),
      );
      final plays = player.playCount;
      final pauses = player.pauseCount;

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      var state = harness.stateOf(config);
      expect(state.isWatched, isFalse);
      expect(state.isMarkingWatched, isFalse);
      expect(state.error, isNull);
      expect(find.text('标记失败：无法连接服务器，请检查地址或网络'), findsWidgets);
      expect(find.byTooltip('标为已看完'), findsOneWidget);
      expect(_markButton(tester).onPressed, isNotNull);

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester);
      state = harness.stateOf(config);
      expect(state.isWatched, isTrue);
      expect(progress.manualReports, hasLength(2));
      expect(
        progress.manualReports.every(
          (call) =>
              call.episodeId == 100 && call.watched && call.token == 'tok',
        ),
        isTrue,
      );
      expect(player.playCount, plays);
      expect(player.pauseCount, pauses);
      expect(player.seeks, isEmpty);

      await harness.unmount();
    });

    testWidgets('业务码 1002：提示已不存在，不设已看、不换集', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final config = _routeConfig(100, episodeNumber: 1);
      progress.manualErrors.add(const ApiException(1002, '集数不存在'));

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('标记失败：该集已不存在，请重新加载集数列表'), findsWidgets);
      final state = harness.stateOf(config);
      expect(state.isWatched, isFalse);
      expect(state.isMarkingWatched, isFalse);
      expect(harness.natives.players, hasLength(1));
      expect(find.text('番剧  第1话'), findsOneWidget);

      await harness.unmount();
    });

    testWidgets('初始化读取 watched=true：入口为禁用的已看完；自动上报 false 不降级', (tester) async {
      final progress = _ScriptedProgressApi()..watchedEpisodes.add(100);
      final harness = await _mountWatchRoute(
        tester,
        natives: _Natives(animeApi: _pickerAnimeApi(), progressApi: progress),
      );
      final config = _routeConfig(100, episodeNumber: 1);
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(find.byTooltip('已看完'), findsOneWidget);
      expect(_markButton(tester).onPressed, isNull);

      harness.natives.players.single.setPosition(const Duration(seconds: 10));
      await _settleIo(tester, 2);
      await harness.container.read(playerProvider(config).notifier).pause();
      await _settleIo(tester);
      // 3P：自动上报经发件箱 persist，watched 与确认缓存取或（契约 4.9/5.6），
      // 故补报为 (10,true)；这里只断言正断点已补报且界面已看不降级。
      expect(progress.reports.where((call) => call.position == 10), isNotEmpty);
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(progress.manualReports, isEmpty);

      await harness.unmount();
    });

    testWidgets('自动上报 ended 明确成功后合并 watched=true（使用当下单请求 token）', (
      tester,
    ) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final player = harness.natives.players.single;
      final config = _routeConfig(100, episodeNumber: 1);
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(minutes: 23, seconds: 50));
      await _settleIo(tester, 2);
      expect(harness.stateOf(config).isWatched, isFalse);

      player.completedController.add(true);
      await _settleIo(tester);
      expect(
        progress.reports.where(
          (call) =>
              call.episodeId == 100 &&
              call.watched &&
              call.position > 0 &&
              call.token == 'tok',
        ),
        isNotEmpty,
      );
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(progress.manualReports, isEmpty);

      await harness.unmount();
    });

    testWidgets('旧请求在真实换集后完成：不污染新集，旧 provider 已真实释放', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final oldPlayer = harness.natives.players.single;
      progress.manualGate = Completer<void>();

      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester, 2);
      expect(find.byTooltip('标记中…'), findsOneWidget);

      await _openPicker(tester);
      await tester.tap(find.byKey(const Key('player-episode-option-122')));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(2));
      expect(oldPlayer.disposeCount, 1);
      final newConfig = _routeConfig(122, episodeNumber: 8);
      var state = harness.stateOf(newConfig);
      expect(state.isMarkingWatched, isFalse);
      expect(state.isWatched, isFalse);
      expect(find.byTooltip('标为已看完'), findsOneWidget);

      progress.manualGate!.complete();
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      state = harness.stateOf(newConfig);
      expect(state.isWatched, isFalse);
      expect(state.isMarkingWatched, isFalse);
      expect(find.byTooltip('标为已看完'), findsOneWidget);
      // 请求仍归原 ID。
      expect(progress.manualReports, [
        (episodeId: 100, position: 0, watched: true, token: 'tok'),
      ]);

      await harness.unmount();
    });

    testWidgets('同服换用户不沿用旧 watched，迟到结果不写给新用户', (tester) async {
      final progress = _ScriptedProgressApi()..watchedEpisodes.add(100);
      final harness = await _mountWatchRoute(
        tester,
        natives: _Natives(animeApi: _pickerAnimeApi(), progressApi: progress),
      );
      expect(find.byTooltip('已看完'), findsOneWidget);
      final userTwoPlayer = harness.natives.players.single;

      // 同服切到用户 3：服务端对用户 3 尚无已看记录。
      progress.watchedEpisodes.clear();
      harness.natives.authNotifier.setAuth(
        const AuthState.authenticated(
          user: _otherUser,
          token: 'tok3',
          serverUrl: _serverUrl,
        ),
      );
      await _settleIo(tester, 20);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(2));
      expect(userTwoPlayer.disposeCount, 1);
      final userThree = _routeConfig(100, episodeNumber: 1, userId: 3);
      expect(harness.stateOf(userThree).isWatched, isFalse);
      expect(find.byTooltip('标为已看完'), findsOneWidget);

      // 用户 3 的标记在途时切回用户 2，迟到 ACK 不得写给用户 2。
      progress.manualGate = Completer<void>();
      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester, 2);
      expect(find.byTooltip('标记中…'), findsOneWidget);
      harness.natives.authNotifier.setAuth(userAuthState());
      await _settleIo(tester, 20);
      expect(harness.natives.players, hasLength(3));
      final userTwo = _routeConfig(100, episodeNumber: 1);
      // 3P：用户 2 自己的确认缓存含已看（初次进入时服务端确认），按 C9 取并集。
      expect(harness.stateOf(userTwo).isWatched, isTrue);
      final userTwoResume = _resumeRecords(
        harness.natives,
      ).where((r) => r['user_id'] == 2).toList();

      progress.manualGate!.complete();
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      final state = harness.stateOf(userTwo);
      expect(state.isWatched, isTrue);
      expect(state.isMarkingWatched, isFalse);
      expect(find.byTooltip('已看完'), findsOneWidget);
      // 迟到 ACK 不写本地：用户 2 的确认缓存不变，用户 3 的缓存没有合并已看。
      expect(
        _resumeRecords(harness.natives).where((r) => r['user_id'] == 2),
        userTwoResume,
      );
      expect(
        _resumeRecords(
          harness.natives,
        ).where((r) => r['user_id'] == 3 && r['watched'] == true),
        isEmpty,
      );
      expect(progress.manualReports, [
        (episodeId: 100, position: 0, watched: true, token: 'tok3'),
      ]);

      await harness.unmount();
    });

    testWidgets('全局 ApiClient 指向其它服务器：身份不匹配不发请求', (tester) async {
      final progress = _ScriptedProgressApi();
      final natives = _Natives(progressApi: progress);
      final container = ProviderContainer(overrides: await natives.overrides());
      final subscription = container.listen<PlayerState>(
        playerProvider(_configFor(7)),
        (_, _) {},
      );
      await _settleIo(tester);
      final notifier = container.read(playerProvider(_configFor(7)).notifier);
      // 3P（5.8.5）：先以匹配身份完成初始化，再把全局 ApiClient 改指其它服务器。
      container.read(apiClientProvider).configure('http://10.0.0.9:8080');
      expect(subscription.read().canMarkWatched, isTrue);

      await notifier.markCurrentEpisodeWatched();
      await _settleIo(tester, 2);
      expect(progress.manualReports, isEmpty);
      expect(subscription.read().isMarkingWatched, isFalse);
      expect(subscription.read().isWatched, isFalse);

      await _disposeWhileMounted(tester, notifier);
      subscription.close();
      container.dispose();
      await _settleIo(tester);
    });
  });
}

void _episodePickerTests() {
  group('Player episode picker', () {
    testWidgets('列表 ID≠集号：选非相邻集以新 ID 取票起播，Video 不复用，旧 provider 真实释放', (
      tester,
    ) async {
      final harness = await _mountWatchRoute(tester);
      final animeApi = harness.natives.animeApi as _ScriptedAnimeApi;
      final oldPlayer = harness.natives.players.single;
      final screenState = tester.state(find.byType(PlayerScreen));
      final oldVideoState = tester.state(find.byType(mkv.Video));
      expect(find.text('番剧  第1话'), findsOneWidget);
      expect(find.byTooltip('上一集'), findsNothing);
      expect(find.byTooltip('下一集'), findsOneWidget);

      // 同账号同服只换 token：保留实例与列表，不重新请求。
      harness.natives.authNotifier.setAuth(
        const AuthState.authenticated(
          user: testUser,
          token: 'tok-refreshed',
          serverUrl: _serverUrl,
        ),
      );
      await _settleIo(tester);
      expect(harness.natives.players, hasLength(1));
      expect(animeApi.listEpisodesCount, 1);

      await _openPicker(tester);
      expect(
        find.byKey(const Key('player-episode-option-100')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('player-episode-option-105')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('player-episode-option-122')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('player-episode-option-0')), findsNothing);
      expect(find.byKey(const Key('player-episode-option-300')), findsNothing);
      expect(find.byType(ListTile), findsNWidgets(3));
      expect(find.text('第8话'), findsOneWidget);
      expect(find.text('第五话'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('player-episode-option-100')),
          matching: find.text('当前'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('player-episode-option-122')));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(oldPlayer.pauseCount, greaterThanOrEqualTo(1));
      expect(harness.natives.players, hasLength(2));
      expect(harness.natives.mediaApi.requestedEpisodeIds, [100, 122]);
      final newPlayer = harness.natives.players.last;
      expect(newPlayer.openCount, 1);
      expect(
        harness.stateOf(_routeConfig(122, episodeNumber: 8)).isPlaying,
        isTrue,
      );
      expect(find.text('番剧  第8话'), findsOneWidget);
      expect(
        identical(tester.state(find.byType(PlayerScreen)), screenState),
        isTrue,
      );
      final newVideoState = tester.state(find.byType(mkv.Video));
      expect(identical(newVideoState, oldVideoState), isFalse);
      expect(
        identical(
          tester.widget<mkv.Video>(find.byType(mkv.Video)).controller.player,
          newPlayer,
        ),
        isTrue,
      );
      // 旧 provider 被真实 autoDispose 释放（未显式调用 dispose），且无异常。
      expect(oldPlayer.disposeCount, 1);
      // 上一集为 105（共用页内换集入口），无下一集。
      expect(find.byTooltip('上一集'), findsOneWidget);
      expect(find.byTooltip('下一集'), findsNothing);
      // 路由仍保留进入时的集 ID。
      expect(harness.location, '/animes/1/watch/100');

      await tester.tap(find.byTooltip('上一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(3));
      expect(harness.natives.mediaApi.requestedEpisodeIds.last, 105);
      expect(find.text('番剧  第5话'), findsOneWidget);
      expect(newPlayer.disposeCount, 1);
      expect(
        identical(tester.state(find.byType(PlayerScreen)), screenState),
        isTrue,
      );
      // 同身份换集复用列表。
      expect(animeApi.listEpisodesCount, 1);
      expect(harness.refreshCount, 0);

      await harness.unmount();
      expect(harness.natives.players.every((p) => p.disposeCount == 1), isTrue);
    });

    testWidgets('身份暂时失效后恢复为同一账号：作废已请求记录并重新加载列表', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final animeApi = harness.natives.animeApi as _ScriptedAnimeApi;
      expect(animeApi.listEpisodesCount, 1);

      // 身份暂时不可用（登录失效）：列表被清空。
      harness.natives.authNotifier.setAuth(
        const AuthState.unauthenticated(serverUrl: _serverUrl),
      );
      await _settleIo(tester, 20);
      expect(tester.takeException(), isNull);
      expect(find.byType(PlayerScreen), findsOneWidget);

      // 恢复为同一账号、同一服务器：必须重新请求，面板不得停在加载中。
      harness.natives.authNotifier.setAuth(userAuthState());
      await _settleIo(tester, 20);
      expect(tester.takeException(), isNull);
      expect(animeApi.listEpisodesCount, 2);
      await _openPicker(tester);
      expect(
        find.byKey(const Key('player-episode-option-100')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('player-episode-option-122')),
        findsOneWidget,
      );

      await harness.unmount();
    });

    testWidgets('取消（关闭/遮罩/返回键）：不换集、不离开播放器；面板打开时控制层不隐藏', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final player = harness.natives.players.single;
      final config = _routeConfig(100, episodeNumber: 1);
      final pauses = player.pauseCount;

      await _openPicker(tester);
      await tester.pump(const Duration(seconds: 4));
      await _settleIo(tester);
      expect(_controlsOpacity(tester), 1);
      expect(harness.stateOf(config).isPlaying, isTrue);
      await tester.tap(find.byTooltip('关闭'));
      await _settleIo(tester, 30);
      expect(find.byKey(const Key('player-episode-option-100')), findsNothing);
      // 关闭后恢复控制层隐藏机制。
      await tester.pump(const Duration(seconds: 4));
      await _settleIo(tester);
      expect(_controlsOpacity(tester), 0);

      // 单击画面重新显示控制层（等待双击判定超时）。
      await tester.tapAt(const Offset(180, 320));
      await tester.pump(const Duration(milliseconds: 400));
      await _settleIo(tester);
      expect(_controlsOpacity(tester), 1);
      await _openPicker(tester);
      expect(
        find.byKey(const Key('player-episode-option-100')),
        findsOneWidget,
      );
      // 点击遮罩关闭。
      await tester.tapAt(const Offset(180, 60));
      await _settleIo(tester, 30);
      expect(find.byKey(const Key('player-episode-option-100')), findsNothing);

      await _openPicker(tester);
      expect(
        find.byKey(const Key('player-episode-option-100')),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await _settleIo(tester, 30);
      expect(find.byKey(const Key('player-episode-option-100')), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);

      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(1));
      expect(player.pauseCount, pauses);
      expect(harness.stateOf(config).isPlaying, isTrue);
      expect(harness.refreshCount, 0);

      await harness.unmount();
    });

    testWidgets('点击已加载的当前集只关闭面板', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final player = harness.natives.players.single;
      await _openPicker(tester);
      await tester.tap(find.byKey(const Key('player-episode-option-100')));
      await _settleIo(tester, 30);
      expect(find.byKey(const Key('player-episode-option-100')), findsNothing);
      expect(harness.natives.players, hasLength(1));
      expect(player.pauseCount, 0);
      expect(find.text('番剧  第1话'), findsOneWidget);
      await harness.unmount();
    });

    testWidgets('失败显示重试并在同一面板内更新；空列表显示暂无可选集数', (tester) async {
      final animeApi = _pickerAnimeApi()
        ..listEpisodesErrors.add(const ApiException(9999, '服务器错误'));
      final harness = await _mountWatchRoute(
        tester,
        natives: _Natives(
          animeApi: animeApi,
          progressApi: _ScriptedProgressApi(),
        ),
      );
      expect(animeApi.listEpisodesCount, 1);
      expect(find.byTooltip('下一集'), findsNothing);

      await _openPicker(tester);
      expect(find.text('加载集数失败'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      animeApi.listGate = Completer<void>();
      await tester.tap(find.text('重试'));
      await _settleIo(tester, 2);
      expect(animeApi.listEpisodesCount, 2);
      expect(find.text('加载集数失败'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      // 加载中刷新不可用：同一身份一次只有一个请求在途。
      final refresh = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.refresh),
          matching: find.byType(IconButton),
        ),
      );
      expect(refresh.onPressed, isNull);

      animeApi.listGate!.complete();
      animeApi.listGate = null;
      await _settleIo(tester);
      expect(animeApi.listEpisodesCount, 2);
      expect(
        find.byKey(const Key('player-episode-option-122')),
        findsOneWidget,
      );
      // 父页共用快照：下一集出现。
      expect(find.byTooltip('下一集'), findsOneWidget);

      animeApi.episodes = const <Episode>[];
      await tester.tap(find.byTooltip('刷新集数'));
      await _settleIo(tester);
      expect(animeApi.listEpisodesCount, 3);
      expect(find.text('暂无可选集数'), findsOneWidget);
      expect(find.byType(ListTile), findsNothing);

      await tester.tap(find.byTooltip('关闭'));
      await _settleIo(tester, 30);
      expect(find.byTooltip('下一集'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(1));
      await harness.unmount();
    });

    testWidgets('真实 GoRouter：选集不提前完成 pushNamed Future，退出返回原入口后刷新一次', (
      tester,
    ) async {
      final harness = await _mountWatchRoute(tester);
      await _openPicker(tester);
      await tester.tap(find.byKey(const Key('player-episode-option-122')));
      await _settleIo(tester, 30);
      expect(find.text('番剧  第8话'), findsOneWidget);
      expect(harness.refreshCount, 0);
      expect(harness.location, '/animes/1/watch/100');

      // 页内上一集同样不完成原入口的等待 Future。
      await tester.tap(find.byTooltip('上一集'));
      await _settleIo(tester, 30);
      expect(find.text('番剧  第5话'), findsOneWidget);
      expect(harness.refreshCount, 0);
      expect(harness.location, '/animes/1/watch/100');

      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(tester.takeException(), isNull);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(find.byKey(const Key('open-player')), findsOneWidget);
      expect(harness.location, '/');
      expect(harness.refreshCount, 1);
      expect(harness.natives.players.every((p) => p.disposeCount == 1), isTrue);

      await tester.pumpWidget(const SizedBox());
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('native pause 挂起时退出：释放 gate 后无失效 Ref 异常，旧集正断点进入其身份的 outbox', (
      tester,
    ) async {
      final progress = _ScriptedProgressApi()
        ..autoReportError = DioException(
          requestOptions: RequestOptions(path: 'progress/100'),
          type: DioExceptionType.connectionError,
        );
      final harness = await _mountWatchRoute(
        tester,
        natives: _Natives(animeApi: _pickerAnimeApi(), progressApi: progress),
      );
      final player = harness.natives.players.single;
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 100));
      await _settleIo(tester, 2);
      player.pauseGate = Completer<void>();

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester);
      expect(player.pauseCount, 1);
      // 切换等待期间禁用播放、标记与新的选集；允许退出。
      expect(_markButton(tester).onPressed, isNull);
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('player-episode-picker')))
            .onPressed,
        isNull,
      );
      expect(_iconButtonWithTooltip(tester, '下一集').onPressed, isNull);

      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(harness.refreshCount, 1);
      expect(player.disposeCount, 1);

      player.pauseGate!.complete();
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      // 未换集：没有为下一集创建新会话。
      expect(harness.natives.players, hasLength(1));
      expect(harness.natives.mediaApi.requestedEpisodeIds, [100]);
      final records = _outboxRecords(harness.natives);
      expect(
        records.where(
          (r) =>
              r['server_url'] == _serverUrl &&
              r['user_id'] == 2 &&
              r['episode_id'] == 100 &&
              r['position'] == 100 &&
              r['watched'] == false,
        ),
        hasLength(1),
      );

      await tester.pumpWidget(const SizedBox());
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('暂停抛错：保持原集、释放门闩、提示重试，不强制恢复播放', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final player = harness.natives.players.single;
      final plays = player.playCount;
      player.failNextPause = true;

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('切换失败，请重试'), findsWidgets);
      expect(harness.natives.players, hasLength(1));
      expect(find.text('番剧  第1话'), findsOneWidget);
      expect(_iconButtonWithTooltip(tester, '下一集').onPressed, isNotNull);
      expect(player.playCount, plays);

      await harness.unmount();
    });

    testWidgets('窄屏与横屏（textScaler 1.5）：顶栏入口与面板可用、无溢出', (tester) async {
      const sizes = [Size(320, 568), Size(800, 360)];
      for (final size in sizes) {
        final harness = await _mountWatchRoute(
          tester,
          size: size,
          textScale: 1.5,
        );
        expect(tester.takeException(), isNull, reason: '$size');
        final picker = tester.getRect(
          find.byKey(const Key('player-episode-picker')),
        );
        final mark = tester.getRect(
          find.byKey(const Key('player-mark-watched')),
        );
        expect(picker.right, lessThanOrEqualTo(size.width), reason: '$size');
        expect(mark.right, lessThanOrEqualTo(size.width), reason: '$size');
        expect(picker.overlaps(mark), isFalse, reason: '$size');

        await _openPicker(tester);
        expect(tester.takeException(), isNull, reason: '$size');
        final option = find.byKey(const Key('player-episode-option-122'));
        await tester.scrollUntilVisible(
          option,
          60,
          scrollable: find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.tap(option);
        await _settleIo(tester, 30);
        expect(tester.takeException(), isNull, reason: '$size');
        expect(find.text('番剧  第8话'), findsOneWidget, reason: '$size');
        expect(harness.natives.players, hasLength(2), reason: '$size');

        await tester.tap(find.byKey(const Key('player-mark-watched')));
        await _settleIo(tester);
        expect(find.byTooltip('已看完'), findsOneWidget, reason: '$size');
        await harness.unmount();
      }
    });
  });
}

/// 预置进度存储（progress_outbox_v1 / fan_web_resume_v1）的 JSON：集 ID → (位置, 已看)。
String _progressStoreJson(Map<int, (int, bool)> entries, {int userId = 2}) {
  return jsonEncode({
    for (final entry in entries.entries)
      '$_serverUrl|$userId|' + entry.key.toString(): {
        'server_url': _serverUrl,
        'user_id': userId,
        'episode_id': entry.key,
        'position': entry.value.$1,
        'watched': entry.value.$2,
        'updated_at': '2026-12-14T00:00:00.000Z',
      },
  });
}

/// 同时推进假时钟与真实时间：异步存储在 runAsync 中恢复后创建的计时器属于真实区。
Future<void> _elapse(WidgetTester tester, Duration duration) async {
  const step = Duration(milliseconds: 100);
  for (var spent = Duration.zero; spent < duration; spent += step) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(step);
  }
  await _settleIo(tester);
}

DioException _offline(String path) => DioException(
  requestOptions: RequestOptions(path: path),
  type: DioExceptionType.connectionError,
);

const _localEpisodes = <Episode>[
  Episode(
    id: 100,
    animeId: 1,
    epNumber: 1,
    title: '',
    filePath: '100.mkv',
    duration: 0,
  ),
  Episode(
    id: 105,
    animeId: 1,
    epNumber: 5,
    title: '',
    filePath: '105.mkv',
    duration: 0,
  ),
  Episode(
    id: 122,
    animeId: 1,
    epNumber: 8,
    title: '',
    filePath: '122.mkv',
    duration: 0,
  ),
];

/// 把当前集推进到 80% 以上（时长 24 分钟、位置 20 分钟）。
Future<void> _reachEightyPercent(
  WidgetTester tester,
  _FakeNativePlayer player,
) async {
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(minutes: 20));
  await _settleIo(tester);
}

void _fwpTests() {
  group('FWP 播放本地优先、换集门闩与预读', () {
    testWidgets('初始就错服：零票据、零进度请求、不打开媒体、不写本地', (tester) async {
      final progress = _ScriptedProgressApi();
      final natives = _Natives(
        progressApi: progress,
        apiServerUrl: 'http://10.0.0.9:8080',
      );
      final container = ProviderContainer(overrides: await natives.overrides());
      final subscription = container.listen<PlayerState>(
        playerProvider(_configFor(7)),
        (_, _) {},
      );
      await _settleIo(tester);
      expect(natives.mediaApi.fetchCount, 0);
      expect(progress.getCount, 0);
      expect(progress.reports, isEmpty);
      expect(natives.players.single.openCount, 0);
      expect(subscription.read().error, isNotNull);
      expect(subscription.read().isLoading, isFalse);
      expect(_outboxRecords(natives), isEmpty);
      expect(_resumeRecords(natives), isEmpty);

      await _disposeWhileMounted(
        tester,
        container.read(playerProvider(_configFor(7)).notifier),
      );
      subscription.close();
      container.dispose();
      await _settleIo(tester);
    });

    testWidgets(
      '离线 720 秒重开：本地文件 + pending 立即本地起播；恢复前 8 秒瞬态不写；主动回拖 8 秒后下次从 8 秒起',
      (tester) async {
        final progress = _ScriptedProgressApi()
          ..autoReportError = _offline('progress/100')
          ..progressError = _offline('progress/100');
        final natives = _Natives(
          animeApi: _pickerAnimeApi(),
          progressApi: progress,
          downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
          initialPrefs: {
            'progress_outbox_v1': _progressStoreJson({100: (720, false)}),
          },
        );
        natives.mediaApi.fetchError = _offline('episodes/100/media-token');
        final harness = await _mountWatchRoute(
          tester,
          natives: natives,
          expectPlaying: false,
        );
        final config = _routeConfig(100, episodeNumber: 1);
        final player = natives.players.single;
        expect(player.opened.single.uri, '/dl/100.mkv');
        expect(player.opened.single.start, const Duration(seconds: 720));
        // 不等网络：无票据、无远端断点读取。
        expect(natives.mediaApi.fetchCount, 0);
        expect(progress.getCount, 0);
        expect(harness.stateOf(config).isRestoring, isTrue);

        // 恢复确认前的瞬态 8 秒与暂停：不写本地，pending 仍为 720。
        player.setPosition(const Duration(seconds: 8));
        await _settleIo(tester, 2);
        final notifier = harness.container.read(
          playerProvider(config).notifier,
        );
        await notifier.pause();
        await _settleIo(tester);
        expect(_outboxRecords(natives).single['position'], 720);

        player.setPosition(const Duration(seconds: 720));
        await _settleIo(tester);
        expect(harness.stateOf(config).isRestoring, isFalse);
        expect(_outboxRecords(natives).single['position'], 720);

        // 主动回拖到 8 秒并暂停：允许写 8。
        await notifier.seek(const Duration(seconds: 8));
        await notifier.pause();
        await _settleIo(tester);
        expect(_outboxRecords(natives).single['position'], 8);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byTooltip('退出播放器'));
        await _settleIo(tester, 60);
        expect(find.byType(PlayerScreen), findsNothing);
        await tester.tap(find.byKey(const Key('open-player')));
        await _settleIo(tester, 20);
        expect(natives.players, hasLength(2));
        final reopened = natives.players.last;
        expect(reopened.opened.single.uri, '/dl/100.mkv');
        expect(reopened.opened.single.start, const Duration(seconds: 8));
        reopened.setPosition(const Duration(seconds: 8));
        await _settleIo(tester);
        expect(harness.stateOf(config).isRestoring, isFalse);
        expect(natives.mediaApi.fetchCount, 0);

        await harness.unmount();
      },
    );

    testWidgets('首播 0：无历史不 seek、不恢复；立即暂停不写 0 秒', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final config = _routeConfig(100, episodeNumber: 1);
      final player = harness.natives.players.single;
      expect(player.opened.single.start, isNull);
      expect(player.seeks, isEmpty);
      expect(harness.stateOf(config).isRestoring, isFalse);

      await harness.container.read(playerProvider(config).notifier).pause();
      await _settleIo(tester);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('断点确认失败：从头播并提示；短暂停不写，主动 seek 失败不解锁，成功后才写', (tester) async {
      // 自动补报离线：落盘记录留在 pending，便于观察是否写入。
      final progress = _ScriptedProgressApi()
        ..remotePositions[100] = 300
        ..autoReportError = _offline('progress/100');
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        onPlayerCreated: (player) => player.ignoreSeeks = true,
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      expect(player.opened.single.start, const Duration(seconds: 300));
      // 4s 起播定位等待 + 3 轮 seek 兜底（各 1.2s）。
      await _elapse(tester, const Duration(seconds: 8));
      final state = harness.stateOf(config);
      expect(state.isRestoring, isFalse);
      expect(state.isPlaying, isTrue);
      expect(state.savedPosition, 300);
      expect(find.text('断点恢复失败，已从头播放'), findsWidgets);

      final notifier = harness.container.read(playerProvider(config).notifier);
      player.setPosition(const Duration(seconds: 30));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(_outboxRecords(natives), isEmpty);

      player.failNextSeek = true;
      await notifier.seek(const Duration(seconds: 50));
      await notifier.pause();
      await _settleIo(tester);
      expect(_outboxRecords(natives), isEmpty);
      expect(progress.reports.where((c) => c.position > 0), isEmpty);

      await notifier.seek(const Duration(seconds: 60));
      await notifier.pause();
      await _settleIo(tester);
      expect(_outboxRecords(natives).single['position'], 60);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('本地文件在线无 pending：远端断点最多等 800ms 后用缓存起播，迟到结果不二次 seek', (
      tester,
    ) async {
      final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      expect(progress.getCount, 1);
      expect(player.openCount, 0);

      await _elapse(tester, const Duration(milliseconds: 900));
      expect(player.opened.single.uri, '/dl/100.mkv');
      expect(player.opened.single.start, const Duration(seconds: 200));
      player.setPosition(const Duration(seconds: 200));
      await _settleIo(tester);
      expect(harness.stateOf(config).isRestoring, isFalse);
      expect(harness.stateOf(config).isPlaying, isTrue);

      progress.remotePositions[100] = 500;
      progress.watchedEpisodes.add(100);
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(player.openCount, 1);
      expect(player.seeks, isNot(contains(const Duration(seconds: 500))));
      expect(harness.stateOf(config).position, const Duration(seconds: 200));
      // 迟到记录只按 C9 更新确认缓存与已看。
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(_resumeRecords(natives).single['position'], 500);
      expect(natives.mediaApi.fetchCount, 0);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('流媒体：票据与进度并行请求，进度超过 2s 回缓存起播', (tester) async {
      final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      // 票据已与进度同时发出，媒体尚未打开。
      expect(natives.mediaApi.fetchCount, 1);
      expect(progress.getCount, 1);
      expect(player.openCount, 0);

      expect(player.openCount, 0);
      await _elapse(tester, const Duration(milliseconds: 2100));
      expect(player.opened.single.start, const Duration(seconds: 200));
      expect(player.opened.single.uri, contains('media_token=media-1'));
      player.setPosition(const Duration(seconds: 200));
      await _settleIo(tester);
      expect(harness.stateOf(config).isPlaying, isTrue);

      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(player.openCount, 1);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('ACK 挂起：持久化成功即换集，不等 HTTP；ACK 到达后清对应 pending', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final progress = harness.natives.progressApi as _ScriptedProgressApi;
      final player = harness.natives.players.single;
      progress.autoGate = Completer<void>();
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 100));
      await _settleIo(tester, 2);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 100),
        isNotEmpty,
      );
      expect(
        _outboxRecords(
          harness.natives,
        ).where((r) => r['episode_id'] == 100 && r['position'] == 100),
        hasLength(1),
      );

      progress.autoGate!.complete();
      progress.autoGate = null;
      await _settleIo(tester);
      expect(
        _outboxRecords(harness.natives).where((r) => r['episode_id'] == 100),
        isEmpty,
      );
      expect(find.text('番剧  第5话'), findsOneWidget);

      await harness.unmount();
    });

    testWidgets('原生暂停挂起：落盘已先完成，原集保留直到暂停成功才换集', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final player = harness.natives.players.single;
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 100));
      await _settleIo(tester, 2);
      player.pauseGate = Completer<void>();

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester);
      expect(player.pauseCount, 1);
      expect(harness.natives.players, hasLength(1));
      expect(find.text('番剧  第1话'), findsOneWidget);
      // 暂停仍挂起时 100 秒已落盘（并已由后台补报确认进入确认缓存）。
      expect(
        [
          ..._outboxRecords(harness.natives),
          ..._resumeRecords(harness.natives),
        ].where((r) => r['episode_id'] == 100 && r['position'] == 100),
        isNotEmpty,
      );

      player.pauseGate!.complete();
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);

      await harness.unmount();
    });

    testWidgets('存储挂起：换集等待落盘；落盘失败保留原集、释放门闩并提示', (tester) async {
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: _ScriptedProgressApi(),
        gatePrefs: true,
      );
      final harness = await _mountWatchRoute(tester, natives: natives);
      final prefs = natives.gatedPrefs!;
      final player = natives.players.single;
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 100));
      await _settleIo(tester, 2);
      prefs.setGate = Completer<void>();

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester);
      expect(player.pauseCount, 1);
      expect(harness.natives.players, hasLength(1));
      expect(find.text('番剧  第1话'), findsOneWidget);

      final gate = prefs.setGate!;
      prefs.setGate = null;
      gate.complete();
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(harness.natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);

      final second = natives.players.last;
      second.durationController.add(const Duration(minutes: 24));
      second.setPosition(const Duration(seconds: 200));
      await _settleIo(tester, 2);
      prefs.failNextSet = true;
      await tester.tap(find.byTooltip('上一集'));
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('切换失败，请重试'), findsWidgets);
      expect(harness.natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);
      expect(_iconButtonWithTooltip(tester, '上一集').onPressed, isNotNull);
      expect(
        _outboxRecords(natives).where((r) => r['episode_id'] == 105),
        isEmpty,
      );

      await harness.unmount();
    });

    testWidgets('手动标记成功：只合并确认缓存的已看，不创建待发', (tester) async {
      final harness = await _mountWatchRoute(tester);
      await tester.tap(find.byKey(const Key('player-mark-watched')));
      await _settleIo(tester);
      expect(find.byTooltip('已看完'), findsOneWidget);
      expect(
        _resumeRecords(
          harness.natives,
        ).where((r) => r['episode_id'] == 100 && r['watched'] == true),
        hasLength(1),
      );
      expect(_outboxRecords(harness.natives), isEmpty);

      await harness.unmount();
    });

    testWidgets('离线列表断网起播：localOnly 只查下载索引，不取票、不读远端、不调在线集数', (tester) async {
      final animeApi = _pickerAnimeApi()
        ..listEpisodesErrors.add(_offline('animes/1/episodes'));
      final progress = _ScriptedProgressApi()
        ..progressError = _offline('progress/100')
        ..autoReportError = _offline('progress/100');
      final natives = _Natives(
        animeApi: animeApi,
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({
          100: '/dl/100.mkv',
          122: '/dl/122.mkv',
        }, _localEpisodes),
      );
      natives.mediaApi.fetchError = _offline('episodes/100/media-token');
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        localOnly: true,
      );
      final player = natives.players.single;
      expect(player.opened.single.uri, '/dl/100.mkv');
      expect(animeApi.listEpisodesCount, 0);
      expect(progress.getCount, 0);
      expect(natives.mediaApi.fetchCount, 0);

      await _openPicker(tester);
      expect(
        find.byKey(const Key('player-episode-option-100')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('player-episode-option-122')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('player-episode-option-105')), findsNothing);
      await tester.tap(find.byTooltip('刷新集数'));
      await _settleIo(tester);
      expect(animeApi.listEpisodesCount, 0);
      await tester.tap(find.byTooltip('关闭'));
      await _settleIo(tester, 30);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.players, hasLength(2));
      expect(natives.players.last.opened.single.uri, '/dl/122.mkv');
      expect(find.text('番剧  第8话'), findsOneWidget);
      expect(
        harness
            .stateOf(_routeConfig(122, episodeNumber: 8, localOnly: true))
            .isPlaying,
        isTrue,
      );
      expect(natives.mediaApi.fetchCount, 0);
      expect(progress.getCount, 0);
      expect(animeApi.listEpisodesCount, 0);

      await harness.unmount();
    });

    testWidgets('localOnly 缺文件：明确提示，不改播网络、不发请求', (tester) async {
      final progress = _ScriptedProgressApi();
      final natives = _Natives(progressApi: progress);
      final container = ProviderContainer(overrides: await natives.overrides());
      const config = PlayerConfig(
        animeId: 1,
        episodeId: 7,
        userId: 2,
        serverUrl: _serverUrl,
        token: 'tok',
        localOnly: true,
      );
      final subscription = container.listen<PlayerState>(
        playerProvider(config),
        (_, _) {},
      );
      await _settleIo(tester);
      expect(subscription.read().error, '本地文件不存在，请在下载页重新下载');
      expect(subscription.read().isLoading, isFalse);
      expect(natives.mediaApi.fetchCount, 0);
      expect(progress.getCount, 0);
      expect(natives.players.single.openCount, 0);

      await _disposeWhileMounted(
        tester,
        container.read(playerProvider(config).notifier),
      );
      subscription.close();
      container.dispose();
      await _settleIo(tester);
    });

    testWidgets('预取命中：首次到 80% 只预取下一集一次，切到目标集复用票据不再回源', (tester) async {
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: _ScriptedProgressApi(),
      );
      natives.mediaApi.tokenLifetime = const Duration(hours: 1);
      final harness = await _mountWatchRoute(tester, natives: natives);
      final player = natives.players.single;
      player.setPosition(const Duration(minutes: 18));
      await _settleIo(tester);
      expect(natives.mediaApi.requestedEpisodeIds, [100]);

      await _reachEightyPercent(tester, player);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);
      player.setPosition(const Duration(minutes: 21));
      await _settleIo(tester);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.players, hasLength(2));
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);
      expect(
        natives.players.last.opened.single.uri,
        contains('/api/episodes/105/stream?media_token=media-2'),
      );
      expect(
        harness.stateOf(_routeConfig(105, episodeNumber: 5)).isPlaying,
        isTrue,
      );

      await harness.unmount();
    });

    testWidgets('预取过期：剩余不足 5 分钟不存，切集重新取票', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final natives = harness.natives;
      await _reachEightyPercent(tester, natives.players.single);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105, 105]);
      expect(
        natives.players.last.opened.single.uri,
        contains('media_token=media-3'),
      );

      await harness.unmount();
    });

    testWidgets('预取失败：清槽不重试，切集回源一次并正常起播', (tester) async {
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: _ScriptedProgressApi(),
      );
      natives.mediaApi.tokenLifetime = const Duration(hours: 1);
      final harness = await _mountWatchRoute(tester, natives: natives);
      natives.mediaApi.nextErrors.add(const ApiException(9999, '服务器错误'));
      final player = natives.players.single;
      await _reachEightyPercent(tester, player);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);
      player.setPosition(const Duration(minutes: 22));
      await _settleIo(tester);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105, 105]);
      expect(
        harness.stateOf(_routeConfig(105, episodeNumber: 5)).isPlaying,
        isTrue,
      );

      await harness.unmount();
    });

    testWidgets('预取非相邻集：预取 105 后选 122 必须为 122 单独取票，旧槽作废', (tester) async {
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: _ScriptedProgressApi(),
      );
      natives.mediaApi.tokenLifetime = const Duration(hours: 1);
      final harness = await _mountWatchRoute(tester, natives: natives);
      await _reachEightyPercent(tester, natives.players.single);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105]);

      await _openPicker(tester);
      await tester.tap(find.byKey(const Key('player-episode-option-122')));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105, 122]);
      expect(find.text('番剧  第8话'), findsOneWidget);

      await tester.tap(find.byTooltip('上一集'));
      await _settleIo(tester, 30);
      expect(natives.mediaApi.requestedEpisodeIds, [100, 105, 122, 105]);
      expect(find.text('番剧  第5话'), findsOneWidget);

      await harness.unmount();
    });

    testWidgets('预取跳过：时长未知或后继已下载时不取票', (tester) async {
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: _ScriptedProgressApi(),
        downloads: () => _LocalDownloadNotifier({105: '/dl/105.mkv'}),
      );
      natives.mediaApi.tokenLifetime = const Duration(hours: 1);
      final harness = await _mountWatchRoute(tester, natives: natives);
      final player = natives.players.single;
      // 时长未知：位置再大也不预取。
      player.setPosition(const Duration(minutes: 23));
      await _settleIo(tester);
      expect(natives.mediaApi.requestedEpisodeIds, [100]);
      // 后继已下载：不取票，切集直接走本地文件。
      await _reachEightyPercent(tester, player);
      expect(natives.mediaApi.requestedEpisodeIds, [100]);

      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(natives.players.last.opened.single.uri, '/dl/105.mkv');
      expect(natives.mediaApi.requestedEpisodeIds, [100]);

      await harness.unmount();
    });

    testWidgets('退出时原生暂停失败：即时返回、无未处理异常', (tester) async {
      final harness = await _mountWatchRoute(tester);
      final player = harness.natives.players.single;
      player.failNextPause = true;
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(tester.takeException(), isNull);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(harness.refreshCount, 1);
      expect(player.disposeCount, 1);

      await tester.pumpWidget(const SizedBox());
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
    });
  });
}

/// R22-1 共用起步：本地缓存 200、服务端 500；远端 GET 超时后从 200 起播，再放行迟到的 500。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)>
_r22LateRemoteStart(WidgetTester tester) async {
  final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
  final natives = _Natives(
    animeApi: _pickerAnimeApi(),
    progressApi: progress,
    downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
    initialPrefs: {
      'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
    },
  );
  final harness = await _mountWatchRoute(
    tester,
    natives: natives,
    expectPlaying: false,
  );
  final config = _routeConfig(100, episodeNumber: 1);
  final player = natives.players.single;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(player.opened.single.start, const Duration(seconds: 200));
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(seconds: 200));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  expect(harness.stateOf(config).isPlaying, isTrue);

  progress.remotePositions[100] = 500;
  progress.progressGate!.complete();
  await _settleIo(tester);
  expect(_resumeRecords(natives).single['position'], 500);
  expect(harness.stateOf(config).position, const Duration(seconds: 200));
  final notifier = harness.container.read(playerProvider(config).notifier);
  return (harness, progress, notifier);
}

void _r22Tests() {
  group('R22-1 迟到远端断点保护', () {
    testWidgets('R22-1 复现：缓存 200/服务端 500，超时从 200 起播，迟到 500 后播到 208 暂停不上报 208', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22LateRemoteStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 208));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      // 不得向服务端发送低于 500 的位置，确认缓存仍为 500，也不留待发记录。
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position > 0),
        isEmpty,
      );
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);

      // 接近但未达到 500（498）同样不写。
      player.setPosition(const Duration(seconds: 498));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position > 0),
        isEmpty,
      );
      expect(_resumeRecords(harness.natives).single['position'], 500);
      expect(tester.takeException(), isNull);

      await harness.unmount();
      // 退出（释放时的末次保存）也不写低位置。
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position > 0),
        isEmpty,
      );
      expect(_resumeRecords(harness.natives).single['position'], 500);
    });

    testWidgets('R22-1 主动回看：迟到 500 后 seek 到 100，暂停正常上报 100 及之后', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22LateRemoteStart(tester);
      final player = harness.natives.players.single;
      await notifier.seek(const Duration(seconds: 100));
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 100),
        hasLength(1),
      );
      expect(_resumeRecords(harness.natives).single['position'], 100);

      player.setPosition(const Duration(seconds: 130));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 130),
        hasLength(1),
      );
      expect(_resumeRecords(harness.natives).single['position'], 130);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('R22-1 迟到前已主动回看：迟到 500 不建立保护，回看位置照常上报', (tester) async {
      final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      await _elapse(tester, const Duration(milliseconds: 900));
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 200));
      await _settleIo(tester);
      final notifier = harness.container.read(playerProvider(config).notifier);
      // 用户先回看到 50，迟到的 500 才到达。
      await notifier.seek(const Duration(seconds: 50));
      await _settleIo(tester, 2);
      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);

      player.setPosition(const Duration(seconds: 60));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 60),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('R22-1 自然播放追上 500 后恢复正常上报', (tester) async {
      final (harness, progress, notifier) = await _r22LateRemoteStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 500));
      await _settleIo(tester, 2);
      player.setPosition(const Duration(seconds: 510));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 510),
        hasLength(1),
      );
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position < 500),
        isEmpty,
      );
      expect(_resumeRecords(harness.natives).single['position'], 510);
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });

    testWidgets('R22-1 换集不泄漏：旧集保护不影响新集上报', (tester) async {
      final (harness, progress, _) = await _r22LateRemoteStart(tester);
      final natives = harness.natives;
      // 关闭遮住底部按钮的「已恢复到」提示。
      ScaffoldMessenger.of(
        tester.element(find.byType(PlayerScreen)),
      ).removeCurrentSnackBar();
      await _settleIo(tester);
      expect(_controlsOpacity(tester), 1);
      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);
      // 旧集切走时（受保护）不写低于 500 的位置。
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position > 0),
        isEmpty,
      );

      final config = _routeConfig(105, episodeNumber: 5);
      final second = natives.players.last;
      second.durationController.add(const Duration(minutes: 24));
      second.setPosition(const Duration(seconds: 30));
      await _settleIo(tester, 2);
      await harness.container.read(playerProvider(config).notifier).pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 105 && c.position == 30),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);

      await harness.unmount();
    });
  });
}

/// R22B-P1_1 共用起步：本地缓存 200、服务端 500；远端 GET 超时后从 200 起播，远端响应仍在途。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)> _r22bPendingStart(
  WidgetTester tester,
) async {
  final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
  final natives = _Natives(
    animeApi: _pickerAnimeApi(),
    progressApi: progress,
    downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
    initialPrefs: {
      'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
    },
  );
  final harness = await _mountWatchRoute(
    tester,
    natives: natives,
    expectPlaying: false,
  );
  final config = _routeConfig(100, episodeNumber: 1);
  final player = natives.players.single;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(player.opened.single.start, const Duration(seconds: 200));
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(seconds: 200));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  expect(harness.stateOf(config).isPlaying, isTrue);
  final notifier = harness.container.read(playerProvider(config).notifier);
  return (harness, progress, notifier);
}

Iterable<_ReportCall> _r22bLowReports(_ScriptedProgressApi progress) => progress
    .reports
    .where((c) => c.episodeId == 100 && c.position > 0 && c.position < 500);

void _r22bTests() {
  group('R22B-P1_1 远端断点在途时的自动保存协调', () {
    testWidgets('R22B-P1_1 场景1：远端返回前播到 203 暂停，迟到 500 后不上报 203、缓存保持 500', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 203));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);

      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(_r22bLowReports(progress), isEmpty);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);

      // 迟到 500 之后照旧受 R22-1 保护：继续播到 210 暂停也不写。
      player.setPosition(const Duration(seconds: 210));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(_r22bLowReports(progress), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端返回前退出播放器：末次保存不以 203 覆盖迟到的 500', (tester) async {
      final (harness, progress, _) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 203));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(tester.takeException(), isNull);
      expect(find.byType(PlayerScreen), findsNothing);

      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester, 30);
      expect(_r22bLowReports(progress), isEmpty);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端返回前换集：旧集不以 203 覆盖迟到的 500，新集正常上报', (tester) async {
      final (harness, progress, _) = await _r22bPendingStart(tester);
      final natives = harness.natives;
      natives.players.single.setPosition(const Duration(seconds: 203));
      await _settleIo(tester, 2);
      ScaffoldMessenger.of(
        tester.element(find.byType(PlayerScreen)),
      ).removeCurrentSnackBar();
      await _settleIo(tester);
      expect(_controlsOpacity(tester), 1);
      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      expect(natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);

      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester, 30);
      expect(_r22bLowReports(progress), isEmpty);
      expect(
        _resumeRecords(
          natives,
        ).where((r) => r['episode_id'] == 100).single['position'],
        500,
      );

      final config = _routeConfig(105, episodeNumber: 5);
      final second = natives.players.last;
      second.durationController.add(const Duration(minutes: 24));
      second.setPosition(const Duration(seconds: 30));
      await _settleIo(tester, 2);
      await harness.container.read(playerProvider(config).notifier).pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 105 && c.position == 30),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 场景2：远端返回前 seek 失败，迟到 500 仍建立保护，208 暂停不上报', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.failNextSeek = true;
      await notifier.seek(const Duration(seconds: 150));
      await _settleIo(tester, 2);
      expect(player.seeks.last, const Duration(seconds: 150));

      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);
      player.setPosition(const Duration(seconds: 208));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(_r22bLowReports(progress), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 迟到 500 后 seek 失败不解除保护', (tester) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);
      player.failNextSeek = true;
      await notifier.seek(const Duration(seconds: 150));
      await _settleIo(tester, 2);
      player.setPosition(const Duration(seconds: 208));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(_r22bLowReports(progress), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 500);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端返回前主动 seek 成功：回看位置立即正常上报，迟到 500 不覆盖', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      await notifier.seek(const Duration(seconds: 50));
      await _settleIo(tester, 2);
      player.setPosition(const Duration(seconds: 60));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 60),
        hasLength(1),
      );
      expect(_resumeRecords(harness.natives).single['position'], 60);

      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(_resumeRecords(harness.natives).single['position'], 60);
      player.setPosition(const Duration(seconds: 70));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 70),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端最终失败：在途期间暂停的 203 补写，不丢进度', (tester) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 203));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);

      progress.progressError = StateError('offline');
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 203),
        hasLength(1),
      );
      expect(_resumeRecords(harness.natives).single['position'], 203);

      // 之后恢复正常自动保存。
      player.setPosition(const Duration(seconds: 220));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 220),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 迟到远端低于本地：在途期间暂停的 203 补写', (tester) async {
      final (harness, progress, notifier) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(seconds: 203));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);

      progress.remotePositions[100] = 100;
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 203),
        hasLength(1),
      );
      expect(_resumeRecords(harness.natives).single['position'], 203);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端在途时自然播完仍上报已看', (tester) async {
      final (harness, progress, _) = await _r22bPendingStart(tester);
      final player = harness.natives.players.single;
      player.setPosition(const Duration(minutes: 24));
      await _settleIo(tester, 2);
      player.completedController.add(true);
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.watched),
        isNotEmpty,
      );
      progress.remotePositions[100] = 500;
      progress.progressGate!.complete();
      await _settleIo(tester);
      expect(_resumeRecords(harness.natives).single['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22B-P1_1 远端未超时时正常播放与上报不受影响', (tester) async {
      final progress = _ScriptedProgressApi()..remotePositions[100] = 500;
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      await _settleIo(tester);
      expect(player.opened.single.start, const Duration(seconds: 500));
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 500));
      await _settleIo(tester);
      player.setPosition(const Duration(seconds: 510));
      await _settleIo(tester, 2);
      await harness.container.read(playerProvider(config).notifier).pause();
      await _settleIo(tester);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.position == 510),
        hasLength(1),
      );
      expect(_resumeRecords(natives).single['position'], 510);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22C-P1_1 共用：首播远端在途时播到 203 退出（暂存 203），旧请求 gate 仍未完成。
Future<(_RouteHarness, _ScriptedProgressApi, Completer<void>)> _r22cExitHeld203(
  WidgetTester tester,
) async {
  final (harness, progress, _) = await _r22bPendingStart(tester);
  final firstGate = progress.progressGate!;
  harness.natives.players.single.setPosition(const Duration(seconds: 203));
  await _settleIo(tester, 2);
  await tester.tap(find.byTooltip('退出播放器'));
  await _settleIo(tester, 60);
  expect(tester.takeException(), isNull);
  expect(find.byType(PlayerScreen), findsNothing);
  // 暂存未落盘：缓存仍为 200，无上报。
  expect(_outboxRecords(harness.natives), isEmpty);
  expect(_resumeRecords(harness.natives).single['position'], 200);
  return (harness, progress, firstGate);
}

/// R22C-P1_1：立即重开同一集；新请求同样弱网超时（独立 gate），从缓存 200 起播。
Future<(PlayerNotifier, Completer<void>)> _r22cReopen(
  WidgetTester tester,
  _RouteHarness harness,
  _ScriptedProgressApi progress,
) async {
  final secondGate = Completer<void>();
  progress.progressGate = secondGate;
  await tester.tap(find.byKey(const Key('open-player')));
  await _settleIo(tester, 20);
  final natives = harness.natives;
  expect(natives.players, hasLength(2));
  final config = _routeConfig(100, episodeNumber: 1);
  final player = natives.players.last;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(player.opened.single.start, const Duration(seconds: 200));
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(seconds: 200));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  return (harness.container.read(playerProvider(config).notifier), secondGate);
}

Iterable<int> _r22cReportedPositions(_ScriptedProgressApi progress) => progress
    .reports
    .where((c) => c.episodeId == 100 && c.position > 0)
    .map((c) => c.position);

void _r22cTests() {
  group('R22C-P1_1 旧会话暂存补写不覆盖新会话断点', () {
    Future<void> runReopenScenario(
      WidgetTester tester,
      void Function(_ScriptedProgressApi progress) settleOld,
    ) async {
      final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
      final (notifier, secondGate) = await _r22cReopen(
        tester,
        harness,
        progress,
      );
      final player = harness.natives.players.last;
      await notifier.seek(const Duration(seconds: 720));
      await _settleIo(tester, 2);
      player.setPosition(const Duration(seconds: 720));
      await _settleIo(tester, 2);
      await notifier.pause();
      await _settleIo(tester);
      expect(_r22cReportedPositions(progress), [720]);
      expect(_resumeRecords(harness.natives).single['position'], 720);

      // 第一次播放的旧请求迟到返回。
      settleOld(progress);
      firstGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress), [720]);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 720);

      // 新会话自身的在途请求随后结束，也不改变 720。
      secondGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress), [720]);
      expect(_resumeRecords(harness.natives).single['position'], 720);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    }

    testWidgets('R22C-P1_1 退出后重开跳到 720 保存，旧请求迟到失败：不补写 203、缓存保持 720', (
      tester,
    ) async {
      await runReopenScenario(
        tester,
        (progress) => progress.progressError = StateError('offline'),
      );
    });

    testWidgets('R22C-P1_1 退出后重开跳到 720 保存，旧请求迟到返回较低远端：不补写 203、缓存保持 720', (
      tester,
    ) async {
      await runReopenScenario(
        tester,
        (progress) => progress.remotePositions[100] = 100,
      );
    });

    Future<void> runReopenRemoteScenario(
      WidgetTester tester,
      void Function(_ScriptedProgressApi progress) settleOld,
    ) async {
      final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
      // 重开同一集：新会话远端 GET 立即成功返回 500，经 acceptRemote 写入缓存。
      progress.progressGate = null;
      progress.remotePositions[100] = 500;
      await tester.tap(find.byKey(const Key('open-player')));
      await _settleIo(tester, 20);
      final natives = harness.natives;
      expect(natives.players, hasLength(2));
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.last;
      expect(player.opened.single.start, const Duration(seconds: 500));
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 500));
      await _settleIo(tester);
      expect(harness.stateOf(config).isRestoring, isFalse);
      expect(_resumeRecords(natives).single['position'], 500);

      // 第一次播放的旧请求迟到返回。
      settleOld(progress);
      firstGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress).toList(), isEmpty);
      expect(_outboxRecords(natives), isEmpty);
      expect(_resumeRecords(natives).single['position'], 500);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    }

    testWidgets('R22C-P1_1 退出后重开、新会话远端 500 已写缓存，旧请求迟到失败：不补写 203、缓存保持 500', (
      tester,
    ) async {
      await runReopenRemoteScenario(
        tester,
        (progress) => progress.progressError = StateError('offline'),
      );
    });

    testWidgets('R22C-P1_1 退出后重开、新会话远端 500 已写缓存，旧请求迟到返回较低远端：不补写 203、缓存保持 500', (
      tester,
    ) async {
      // 旧请求与新请求共用替身：改为较低远端仅影响尚未完成的旧请求。
      await runReopenRemoteScenario(
        tester,
        (progress) => progress.remotePositions[100] = 100,
      );
    });

    testWidgets('R22C-P1_1 正常退出后旧请求迟到失败：无更新进度时仍补写暂存 203', (tester) async {
      final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
      progress.progressError = StateError('offline');
      firstGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress), [203]);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 203);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22C-P1_1 正常退出后旧请求迟到返回较低远端：无更新进度时仍补写暂存 203', (tester) async {
      final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
      progress.remotePositions[100] = 100;
      firstGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress), [203]);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 203);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22C-P1_1 重开同一集但新会话尚未保存：旧请求迟到失败仍补写 203', (tester) async {
      final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
      final (_, secondGate) = await _r22cReopen(tester, harness, progress);
      progress.progressError = StateError('offline');
      firstGate.complete();
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress), [203]);
      expect(_resumeRecords(harness.natives).single['position'], 203);
      secondGate.complete();
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22D-P1_1 旧请求的迟到结果：失败 / 较低远端 100 / 高于暂存但低于新请求的 350。
enum _R22dOld { fail, lower100, mid350 }

void _r22dApplyOld(_ScriptedProgressApi progress, _R22dOld old) {
  switch (old) {
    case _R22dOld.fail:
      progress.progressError = StateError('offline');
    case _R22dOld.lower100:
      progress.remotePositions[100] = 100;
    case _R22dOld.mid350:
      progress.remotePositions[100] = 350;
  }
}

/// R22D-P1_1：首播暂存 203 退出后立即重开同集，新远端查询已发出（独立 gate），
/// 两个请求按 [oldFirst] 指定顺序返回；新请求返回 720。返回新会话 notifier 与配置。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)> _r22dCross(
  WidgetTester tester, {
  required bool oldFirst,
  required _R22dOld old,
}) async {
  final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
  final secondGate = Completer<void>();
  progress.progressGate = secondGate;
  await tester.tap(find.byKey(const Key('open-player')));
  await _settleIo(tester, 5);
  final natives = harness.natives;
  expect(natives.players, hasLength(2));
  // 新会话的远端查询已发出，尚在 800ms 等待窗口内。
  expect(progress.getCount, 2);

  Future<void> releaseOld() async {
    _r22dApplyOld(progress, old);
    firstGate.complete();
    await _settleIo(tester, 10);
  }

  Future<void> releaseNew() async {
    progress.progressError = null;
    progress.remotePositions[100] = 720;
    secondGate.complete();
    await _settleIo(tester, 10);
  }

  if (oldFirst) {
    await releaseOld();
    await releaseNew();
  } else {
    await releaseNew();
  }
  final config = _routeConfig(100, episodeNumber: 1);
  final player = natives.players.last;
  await _settleIo(tester, 20);
  expect(player.opened.single.start, const Duration(seconds: 720));
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(seconds: 720));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  if (!oldFirst) {
    await releaseOld();
    await _settleIo(tester, 20);
  }
  return (
    harness,
    progress,
    harness.container.read(playerProvider(config).notifier),
  );
}

/// R22D-P1_1：首播从 200 起播到 [held] 退出（暂存 [held]），立即重开同集；旧请求先返回
/// [old]（补写 [held] 并上报确认），新请求随后返回低于 [held] 的陈旧远端 [newRemote]。
/// 返回新会话实际起播位置（秒）。
Future<(_RouteHarness, _ScriptedProgressApi, int)> _r22dStaleLowerNew(
  WidgetTester tester, {
  required int held,
  required _R22dOld old,
  required int newRemote,
}) async {
  final (harness, progress, _) = await _r22bPendingStart(tester);
  final firstGate = progress.progressGate!;
  final natives = harness.natives;
  natives.players.single.setPosition(Duration(seconds: held));
  await _settleIo(tester, 2);
  await tester.tap(find.byTooltip('退出播放器'));
  await _settleIo(tester, 60);
  expect(find.byType(PlayerScreen), findsNothing);
  expect(_outboxRecords(natives), isEmpty);
  expect(_resumeRecords(natives).single['position'], 200);

  final secondGate = Completer<void>();
  progress.progressGate = secondGate;
  await tester.tap(find.byKey(const Key('open-player')));
  await _settleIo(tester, 5);
  expect(natives.players, hasLength(2));
  expect(progress.getCount, 2);

  _r22dApplyOld(progress, old);
  firstGate.complete();
  await _settleIo(tester, 10);
  // 旧会话补写的 held 已上报并确认。
  expect(_r22cReportedPositions(progress).toList(), [held]);

  progress.progressError = null;
  progress.remotePositions[100] = newRemote;
  secondGate.complete();
  await _settleIo(tester, 30);
  final player = natives.players.last;
  final start = player.opened.single.start?.inSeconds ?? 0;
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(Duration(seconds: start));
  await _settleIo(tester);
  expect(
    harness.stateOf(_routeConfig(100, episodeNumber: 1)).isRestoring,
    isFalse,
  );
  return (harness, progress, start);
}

void _r22dTests() {
  group('R22D-P1_1 重开同集两次远端查询交叉返回', () {
    for (final c in [
      (held: 203, old: _R22dOld.fail, newRemote: 200),
      (held: 1000, old: _R22dOld.fail, newRemote: 200),
      (held: 203, old: _R22dOld.lower100, newRemote: 150),
    ]) {
      testWidgets(
        'R22D-P1_1 旧请求先返回 ${c.old.name}、补写 ${c.held} 已上报，新请求返回更低的 ${c.newRemote}：本地 ${c.held} 胜出，不回滚不重新上报',
        (tester) async {
          final (harness, progress, start) = await _r22dStaleLowerNew(
            tester,
            held: c.held,
            old: c.old,
            newRemote: c.newRemote,
          );
          expect(_r22cReportedPositions(progress).toList(), [c.held]);
          expect(_outboxRecords(harness.natives), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], c.held);
          expect(start, c.held);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    for (final oldFirst in [true, false]) {
      for (final old in _R22dOld.values) {
        final order = oldFirst ? '旧请求先返回' : '新请求先返回';
        testWidgets(
          'R22D-P1_1 $order、旧结果 ${old.name}：恢复到新请求的 720，再播 5 秒缓存 725',
          (tester) async {
            final (harness, progress, notifier) = await _r22dCross(
              tester,
              oldFirst: oldFirst,
              old: old,
            );
            final natives = harness.natives;
            expect(_resumeRecords(natives).single['position'], 720);
            final player = natives.players.last;
            player.setPosition(const Duration(seconds: 725));
            await _settleIo(tester, 2);
            await notifier.pause();
            await _settleIo(tester, 20);
            expect(_outboxRecords(natives), isEmpty);
            expect(_resumeRecords(natives).single['position'], 725);
            expect(_r22cReportedPositions(progress).last, 725);
            if (!oldFirst) {
              // 新请求已写缓存后，旧会话暂存的 203 不再补写或上报。
              expect(_r22cReportedPositions(progress), isNot(contains(203)));
            }
            expect(tester.takeException(), isNull);
            await harness.unmount();
          },
        );
      }
    }

    for (final old in [_R22dOld.fail, _R22dOld.lower100]) {
      testWidgets(
        'R22D-P1_1 旧请求先返回、旧结果 ${old.name}：旧补写已上报 203 后，新请求 720 自动重新上报，服务端不倒退',
        (tester) async {
          final (harness, progress, _) = await _r22dCross(
            tester,
            oldFirst: true,
            old: old,
          );
          // 旧会话补写的 203 已上报到服务端。
          expect(_r22cReportedPositions(progress), contains(203));
          // 无需任何用户操作，服务端最后收到的是新请求的 720。
          expect(_r22cReportedPositions(progress).last, 720);
          expect(_outboxRecords(harness.natives), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], 720);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    testWidgets('R22D-P1_1 旧请求先返回 mid350（未上报）：新请求 720 不额外重新上报', (tester) async {
      final (harness, progress, _) = await _r22dCross(
        tester,
        oldFirst: true,
        old: _R22dOld.mid350,
      );
      expect(_r22cReportedPositions(progress), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 720);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    for (final oldFirst in [true, false]) {
      final order = oldFirst ? '旧请求先返回' : '新请求先返回';
      testWidgets('R22D-P1_1 $order后在新会话主动回看到 50：保存 50，不被旧结果或 720 覆盖', (
        tester,
      ) async {
        final (harness, progress, notifier) = await _r22dCross(
          tester,
          oldFirst: oldFirst,
          old: _R22dOld.lower100,
        );
        final natives = harness.natives;
        final player = natives.players.last;
        await notifier.seek(const Duration(seconds: 50));
        await _settleIo(tester, 2);
        player.setPosition(const Duration(seconds: 50));
        await _settleIo(tester, 2);
        await notifier.pause();
        await _settleIo(tester, 20);
        expect(_r22cReportedPositions(progress).last, 50);
        expect(_outboxRecords(natives), isEmpty);
        expect(_resumeRecords(natives).single['position'], 50);
        expect(tester.takeException(), isNull);
        await harness.unmount();
      });
    }
  });
}

/// R22E-P1_1 远端查询结果：失败 / 返回指定秒数。
void _r22eRelease(
  _ScriptedProgressApi progress,
  Completer<void> gate,
  int? position,
) {
  progress.progressError = position == null ? StateError('offline') : null;
  if (position != null) {
    progress.remotePositions[100] = position;
  }
  gate.complete();
}

/// R22E-P1_1 双请求均超时：首播 200 起播到 203 退出（暂存 203），立即重开同集，
/// 第二次查询同样超时从 200 起播。返回两个 gate 与第二次会话 notifier。
Future<
  (
    _RouteHarness,
    _ScriptedProgressApi,
    Completer<void>,
    Completer<void>,
    PlayerNotifier,
  )
>
_r22eDualTimeout(WidgetTester tester) async {
  final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
  final (notifier, secondGate) = await _r22cReopen(tester, harness, progress);
  return (harness, progress, firstGate, secondGate, notifier);
}

Future<void> _r22ePause(
  WidgetTester tester,
  _RouteHarness harness,
  PlayerNotifier notifier,
  int seconds,
) async {
  harness.natives.players.last.setPosition(Duration(seconds: seconds));
  await _settleIo(tester, 2);
  await notifier.pause();
  await _settleIo(tester, 20);
}

void _r22eTests() {
  group('R22E-P1_1 双请求均超时的暂存裁决', () {
    // (旧请求先返回?, 旧结果, 新结果) → (最终缓存, 期望上报序列)
    final cases =
        <({bool oldFirst, int? old, int? fresh, int cache, List<int> reports})>[
          // 审阅三行：旧请求迟到 720 已写缓存，随后第二次播放 208 暂停，第二次查询结束。
          (oldFirst: true, old: 720, fresh: null, cache: 720, reports: []),
          (oldFirst: true, old: 720, fresh: 200, cache: 720, reports: []),
          (oldFirst: true, old: 720, fresh: 720, cache: 720, reports: []),
          // 旧请求失败先返回：旧补写 203 上报；新会话 208 领先 203 照常补写，新 720 则胜出并重新上报。
          (
            oldFirst: true,
            old: null,
            fresh: null,
            cache: 208,
            reports: [203, 208],
          ),
          (
            oldFirst: true,
            old: null,
            fresh: 200,
            cache: 208,
            reports: [203, 208],
          ),
          (
            oldFirst: true,
            old: null,
            fresh: 720,
            cache: 720,
            reports: [203, 720],
          ),
          // 新请求先结束：失败或 200 时新会话 208 补写（本地新写胜出，旧 720 迟到被拒）；
          // 新 720 时远端胜出；旧失败的 203 暂存始终不再补写。
          (oldFirst: false, old: 720, fresh: null, cache: 208, reports: [208]),
          (oldFirst: false, old: 720, fresh: 200, cache: 208, reports: [208]),
          (oldFirst: false, old: 720, fresh: 720, cache: 720, reports: []),
          (oldFirst: false, old: null, fresh: null, cache: 208, reports: [208]),
          (oldFirst: false, old: null, fresh: 200, cache: 208, reports: [208]),
          (oldFirst: false, old: null, fresh: 720, cache: 720, reports: []),
        ];
    for (final c in cases) {
      final order = c.oldFirst ? '旧请求先迟到' : '新请求先结束';
      testWidgets(
        'R22E-P1_1 $order、旧${c.old ?? '失败'}、新${c.fresh ?? '失败'}：缓存 ${c.cache}，上报 ${c.reports}',
        (tester) async {
          final (harness, progress, firstGate, secondGate, notifier) =
              await _r22eDualTimeout(tester);
          if (c.oldFirst) {
            _r22eRelease(progress, firstGate, c.old);
            await _settleIo(tester, 30);
            await _r22ePause(tester, harness, notifier, 208);
            _r22eRelease(progress, secondGate, c.fresh);
            await _settleIo(tester, 30);
          } else {
            await _r22ePause(tester, harness, notifier, 208);
            _r22eRelease(progress, secondGate, c.fresh);
            await _settleIo(tester, 30);
            _r22eRelease(progress, firstGate, c.old);
            await _settleIo(tester, 30);
          }
          expect(_outboxRecords(harness.natives), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], c.cache);
          expect(_r22cReportedPositions(progress).toList(), c.reports);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    for (final fresh in [null, 200]) {
      testWidgets(
        'R22E-P1_1 旧请求先迟到 720、新${fresh ?? '失败'}后继续播到 212 暂停：仍受领先断点保护，不写低于 720 的位置',
        (tester) async {
          final (harness, progress, firstGate, secondGate, notifier) =
              await _r22eDualTimeout(tester);
          _r22eRelease(progress, firstGate, 720);
          await _settleIo(tester, 30);
          await _r22ePause(tester, harness, notifier, 208);
          _r22eRelease(progress, secondGate, fresh);
          await _settleIo(tester, 30);
          await _r22ePause(tester, harness, notifier, 212);
          expect(_r22cReportedPositions(progress).toList(), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], 720);
          // 主动回拖成功解除保护：回看位置正常保存上报。
          await notifier.seek(const Duration(seconds: 100));
          await _settleIo(tester, 2);
          await _r22ePause(tester, harness, notifier, 100);
          expect(_r22cReportedPositions(progress).toList(), [100]);
          expect(_resumeRecords(harness.natives).single['position'], 100);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    testWidgets('R22E-P1_1 旧请求先迟到 720 后在第二次播放主动回拖到 50：保存 50，新请求失败不改变', (
      tester,
    ) async {
      final (harness, progress, firstGate, secondGate, notifier) =
          await _r22eDualTimeout(tester);
      _r22eRelease(progress, firstGate, 720);
      await _settleIo(tester, 30);
      await notifier.seek(const Duration(seconds: 50));
      await _settleIo(tester, 2);
      await _r22ePause(tester, harness, notifier, 50);
      expect(_r22cReportedPositions(progress).toList(), [50]);
      _r22eRelease(progress, secondGate, null);
      await _settleIo(tester, 30);
      expect(_r22cReportedPositions(progress).toList(), [50]);
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 50);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22F-P1_1 场景一：双请求均超时，第二次查询先结束（[fresh]，null 为失败），
/// 第一次查询随后返回 720 写入确认缓存；此时第二次播放仍在 200 附近、无主动回拖。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)> _r22fLate720(
  WidgetTester tester,
  int? fresh,
) async {
  final (harness, progress, firstGate, secondGate, notifier) =
      await _r22eDualTimeout(tester);
  _r22eRelease(progress, secondGate, fresh);
  await _settleIo(tester, 30);
  _r22eRelease(progress, firstGate, 720);
  await _settleIo(tester, 30);
  expect(_resumeRecords(harness.natives).single['position'], 720);
  return (harness, progress, notifier);
}

/// R22F-P1_1 复审：双请求均超时，第二次查询先结束（[fresh]），用户在第二次播放中主动回拖到
/// 100 成功后，第一次查询才迟到返回 720 并写入缓存。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)>
_r22fSeekThenLate720(WidgetTester tester, int? fresh) async {
  final (harness, progress, firstGate, secondGate, notifier) =
      await _r22eDualTimeout(tester);
  _r22eRelease(progress, secondGate, fresh);
  await _settleIo(tester, 30);
  await notifier.seek(const Duration(seconds: 100));
  await _settleIo(tester, 2);
  harness.natives.players.last.setPosition(const Duration(seconds: 100));
  await _settleIo(tester, 2);
  _r22eRelease(progress, firstGate, 720);
  await _settleIo(tester, 30);
  return (harness, progress, notifier);
}

void _r22fTests() {
  group('R22F-P1_1 发件箱统一裁决自动保存', () {
    for (final fresh in [null, 200]) {
      testWidgets(
        'R22F-P1_1 复审 新查询${fresh ?? '失败'}后主动回拖到 100，旧查询 720 迟到：110 暂停照常保存上报',
        (tester) async {
          final (harness, progress, notifier) = await _r22fSeekThenLate720(
            tester,
            fresh,
          );
          await _r22ePause(tester, harness, notifier, 110);
          expect(_r22cReportedPositions(progress).toList(), [110]);
          expect(_outboxRecords(harness.natives), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], 110);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    testWidgets('R22F-P1_1 复审 回拖到 100 后旧查询 720 迟到：定时器自动保存 120 照常保存上报', (
      tester,
    ) async {
      final (harness, progress, _) = await _r22fSeekThenLate720(tester, null);
      harness.natives.players.last.setPosition(const Duration(seconds: 120));
      await _settleIo(tester, 2);
      await _elapse(tester, const Duration(seconds: 16));
      expect(_r22cReportedPositions(progress), contains(120));
      expect(_resumeRecords(harness.natives).single['position'], 120);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    for (final fresh in [null, 200, 720]) {
      testWidgets(
        'R22F-P1_1 场景一 新查询${fresh ?? '失败'}先结束、旧查询 720 后到：208 暂停不覆盖 720',
        (tester) async {
          final (harness, progress, notifier) = await _r22fLate720(
            tester,
            fresh,
          );
          await _r22ePause(tester, harness, notifier, 208);
          expect(_r22cReportedPositions(progress), isNot(contains(208)));
          expect(_outboxRecords(harness.natives), isEmpty);
          expect(_resumeRecords(harness.natives).single['position'], 720);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );
    }

    testWidgets('R22F-P1_1 场景一 定时器自动保存 208 不覆盖 720', (tester) async {
      final (harness, progress, _) = await _r22fLate720(tester, null);
      harness.natives.players.last.setPosition(const Duration(seconds: 208));
      await _settleIo(tester, 2);
      await _elapse(tester, const Duration(seconds: 16));
      expect(_r22cReportedPositions(progress), isNot(contains(208)));
      expect(_resumeRecords(harness.natives).single['position'], 720);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22F-P1_1 场景一 退出播放器末次保存 208 不覆盖 720', (tester) async {
      final (harness, progress, _) = await _r22fLate720(tester, 200);
      harness.natives.players.last.setPosition(const Duration(seconds: 208));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(_r22cReportedPositions(progress), isNot(contains(208)));
      expect(_outboxRecords(harness.natives), isEmpty);
      expect(_resumeRecords(harness.natives).single['position'], 720);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22F-P1_1 720 落盘后主动回拖到 100：保存并上报 100，随后自动进度 110 继续保存', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22fLate720(tester, null);
      await notifier.seek(const Duration(seconds: 100));
      await _settleIo(tester, 2);
      await _r22ePause(tester, harness, notifier, 100);
      expect(_r22cReportedPositions(progress).toList(), [100]);
      expect(_resumeRecords(harness.natives).single['position'], 100);
      await notifier.play();
      await _settleIo(tester, 2);
      await _r22ePause(tester, harness, notifier, 110);
      expect(_r22cReportedPositions(progress).toList(), [100, 110]);
      expect(_resumeRecords(harness.natives).single['position'], 110);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets(
      'R22F-P1_1 场景二 新查询 800ms 内直接失败而缓存已是 720：重读最新缓存从 720 起播，不上报 208',
      (tester) async {
        final (harness, progress, firstGate) = await _r22cExitHeld203(tester);
        final secondGate = Completer<void>();
        progress.progressGate = secondGate;
        await tester.tap(find.byKey(const Key('open-player')));
        await _settleIo(tester, 5);
        final natives = harness.natives;
        expect(natives.players, hasLength(2));
        expect(progress.getCount, 2);
        // 第一次查询返回 720 写入缓存（第二次会话快照已读，仍为 200）。
        _r22eRelease(progress, firstGate, 720);
        await _settleIo(tester, 5);
        expect(_resumeRecords(natives).single['position'], 720);
        // 第二次查询在窗口内直接失败。
        _r22eRelease(progress, secondGate, null);
        await _settleIo(tester, 20);
        final config = _routeConfig(100, episodeNumber: 1);
        final player = natives.players.last;
        expect(player.opened.single.start, const Duration(seconds: 720));
        player.durationController.add(const Duration(minutes: 24));
        player.setPosition(const Duration(seconds: 720));
        await _settleIo(tester);
        expect(harness.stateOf(config).isRestoring, isFalse);
        final notifier = harness.container.read(
          playerProvider(config).notifier,
        );
        await _r22ePause(tester, harness, notifier, 724);
        expect(_r22cReportedPositions(progress).toList(), [724]);
        expect(_resumeRecords(natives).single['position'], 724);
        expect(tester.takeException(), isNull);
        await harness.unmount();
      },
    );

    testWidgets('R22F-P1_1 正常离线续播：远端直接失败，从缓存 200 起播，210 暂停照常保存上报', (
      tester,
    ) async {
      final progress = _ScriptedProgressApi()
        ..progressError = StateError('offline');
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.single;
      await _settleIo(tester);
      expect(player.opened.single.start, const Duration(seconds: 200));
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 200));
      await _settleIo(tester);
      final notifier = harness.container.read(playerProvider(config).notifier);
      await _r22ePause(tester, harness, notifier, 210);
      expect(_r22cReportedPositions(progress).toList(), [210]);
      expect(_resumeRecords(natives).single['position'], 210);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22F-P1_1 720 已缓存后全新打开：从 720 起播，730 暂停照常保存上报', (tester) async {
      final (harness, progress, _) = await _r22fLate720(tester, null);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      progress.progressGate = null;
      progress.progressError = StateError('offline');
      await tester.tap(find.byKey(const Key('open-player')));
      await _settleIo(tester, 20);
      final natives = harness.natives;
      expect(natives.players, hasLength(3));
      final config = _routeConfig(100, episodeNumber: 1);
      final player = natives.players.last;
      expect(player.opened.single.start, const Duration(seconds: 720));
      player.durationController.add(const Duration(minutes: 24));
      player.setPosition(const Duration(seconds: 720));
      await _settleIo(tester);
      final notifier = harness.container.read(playerProvider(config).notifier);
      await _r22ePause(tester, harness, notifier, 730);
      expect(_r22cReportedPositions(progress), contains(730));
      expect(_resumeRecords(natives).single['position'], 730);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22G-P2_1：时长 1440 秒，双请求均超时，第二次查询失败后第一次查询迟到返回 1400 写入
/// 确认缓存（其他会话产生的领先断点）；第二次播放未主动 seek。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)> _r22gLate1400(
  WidgetTester tester,
) async {
  final (harness, progress, firstGate, secondGate, notifier) =
      await _r22eDualTimeout(tester);
  _r22eRelease(progress, secondGate, null);
  await _settleIo(tester, 30);
  _r22eRelease(progress, firstGate, 1400);
  await _settleIo(tester, 30);
  expect(_resumeRecords(harness.natives).single['position'], 1400);
  return (harness, progress, notifier);
}

void _r22gTests() {
  group('R22G-P2_1 已看合并与位置裁决分离', () {
    testWidgets('R22G-P2_1 90% 阈值前 1295 暂停：不判已看，领先断点 1400 保持', (tester) async {
      final (harness, progress, notifier) = await _r22gLate1400(tester);
      await _r22ePause(tester, harness, notifier, 1295);
      expect(_r22cReportedPositions(progress).toList(), isEmpty);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1400);
      expect(cached['watched'], isFalse);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets(
      'R22G-P2_1 90% 阈值后 1296 暂停：已看合并为 true，位置保持领先 1400，上报不回退到 1296',
      (tester) async {
        final (harness, progress, notifier) = await _r22gLate1400(tester);
        await _r22ePause(tester, harness, notifier, 1296);
        expect(_r22cReportedPositions(progress), isNot(contains(1296)));
        expect(
          progress.reports.where((c) => c.episodeId == 100 && c.watched),
          isNotEmpty,
        );
        expect(
          progress.reports
              .where((c) => c.episodeId == 100 && c.watched)
              .every((c) => c.position == 1400),
          isTrue,
        );
        expect(_outboxRecords(harness.natives), isEmpty);
        final cached = _resumeRecords(harness.natives).single;
        expect(cached['position'], 1400);
        expect(cached['watched'], isTrue);
        expect(tester.takeException(), isNull);
        await harness.unmount();
      },
    );

    testWidgets('R22G-P2_1 定时器在 1300 自动保存：已看合并、位置保持 1400', (tester) async {
      final (harness, progress, _) = await _r22gLate1400(tester);
      harness.natives.players.last.setPosition(const Duration(seconds: 1300));
      await _settleIo(tester, 2);
      await _elapse(tester, const Duration(seconds: 16));
      expect(_r22cReportedPositions(progress), isNot(contains(1300)));
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1400);
      expect(cached['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22G-P2_1 主动回拖到 1300（≥90%）后暂停：保存较低的 1300 且已看', (tester) async {
      final (harness, progress, notifier) = await _r22gLate1400(tester);
      await notifier.seek(const Duration(seconds: 1300));
      await _settleIo(tester, 2);
      await _r22ePause(tester, harness, notifier, 1300);
      expect(_r22cReportedPositions(progress).toList(), [1300]);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1300);
      expect(cached['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22G-P2_1 领先断点存在时自然播完：照常上报已看', (tester) async {
      final (harness, progress, _) = await _r22gLate1400(tester);
      final player = harness.natives.players.last;
      player.setPosition(const Duration(minutes: 24));
      await _settleIo(tester, 2);
      player.completedController.add(true);
      await _settleIo(tester, 20);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.watched),
        isNotEmpty,
      );
      expect(_resumeRecords(harness.natives).single['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22H-P2_1 共用起步：时长 1440 秒（90% 阈值 1296），本地缓存 1290、服务端 1400 未看完；
/// 远端 GET 超时后同一会话从 1290 起播，远端结果挂起由各测试决定何时放行。
Future<(_RouteHarness, _ScriptedProgressApi, PlayerNotifier)> _r22hStart1290(
  WidgetTester tester,
) async {
  final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
  final natives = _Natives(
    animeApi: _pickerAnimeApi(),
    progressApi: progress,
    downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
    initialPrefs: {
      'fan_web_resume_v1': _progressStoreJson({100: (1290, false)}),
    },
  );
  final harness = await _mountWatchRoute(
    tester,
    natives: natives,
    expectPlaying: false,
  );
  final config = _routeConfig(100, episodeNumber: 1);
  final player = natives.players.single;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(player.opened.single.start, const Duration(seconds: 1290));
  player.durationController.add(const Duration(minutes: 24));
  player.setPosition(const Duration(seconds: 1290));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  progress.remotePositions[100] = 1400;
  final notifier = harness.container.read(playerProvider(config).notifier);
  return (harness, progress, notifier);
}

Future<void> _r22hReleaseRemote(
  WidgetTester tester,
  _ScriptedProgressApi progress,
) async {
  progress.progressGate!.complete();
  await _settleIo(tester, 20);
}

/// 已看上报全部位于领先断点 1400，且从未上报 1296 等低位置。
void _r22hExpectWatchedAt1400(
  _RouteHarness harness,
  _ScriptedProgressApi progress,
) {
  final positives = progress.reports.where(
    (c) => c.episodeId == 100 && c.position > 0,
  );
  expect(positives.where((c) => c.position < 1400), isEmpty);
  final watched = positives.where((c) => c.watched);
  expect(watched, isNotEmpty);
  expect(watched.every((c) => c.position == 1400), isTrue);
  expect(_outboxRecords(harness.natives), isEmpty);
  final cached = _resumeRecords(harness.natives).single;
  expect(cached['position'], 1400);
  expect(cached['watched'], isTrue);
}

void _r22hTests() {
  group('R22H-P2_1 同一会话迟到远端断点下自动已看不丢失', () {
    final config = _routeConfig(100, episodeNumber: 1);

    testWidgets('R22H-P2_1 先暂停 1296 再收到迟到 1400：保存 1400 且已看，上报 1400/已看', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22ePause(tester, harness, notifier, 1296);
      expect(progress.reports.where((c) => c.episodeId == 100), isEmpty);
      await _r22hReleaseRemote(tester, progress);
      _r22hExpectWatchedAt1400(harness, progress);
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 先收到迟到 1400 再暂停 1296：保存 1400 且已看，上报 1400/已看', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      expect(_resumeRecords(harness.natives).single['position'], 1400);
      await _r22ePause(tester, harness, notifier, 1296);
      _r22hExpectWatchedAt1400(harness, progress);
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 阈值前 1295 先暂停再收到 1400：不判已看、无上报，保持 1400', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22ePause(tester, harness, notifier, 1295);
      await _r22hReleaseRemote(tester, progress);
      expect(progress.reports.where((c) => c.episodeId == 100), isEmpty);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1400);
      expect(cached['watched'], isFalse);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 阈值前 1295 收到 1400 后暂停：不判已看、无上报，保持 1400', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      await _r22ePause(tester, harness, notifier, 1295);
      expect(progress.reports.where((c) => c.episodeId == 100), isEmpty);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1400);
      expect(cached['watched'], isFalse);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 收到 1400 后定时器在 1300 自动保存：已看合并、位置保持 1400', (
      tester,
    ) async {
      final (harness, progress, _) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      harness.natives.players.single.setPosition(const Duration(seconds: 1300));
      await _settleIo(tester, 2);
      await _elapse(tester, const Duration(seconds: 16));
      await _settleIo(tester, 10);
      _r22hExpectWatchedAt1400(harness, progress);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 收到 1400 后在 1296 退出播放器：末次保存合并已看、位置保持 1400', (
      tester,
    ) async {
      final (harness, progress, _) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      harness.natives.players.single.setPosition(const Duration(seconds: 1296));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      _r22hExpectWatchedAt1400(harness, progress);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 收到 1400 后主动回拖到 1300 暂停：保存较低的 1300 且已看', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      await notifier.seek(const Duration(seconds: 1300));
      await _settleIo(tester, 2);
      await _r22ePause(tester, harness, notifier, 1300);
      expect(
        progress.reports
            .where((c) => c.episodeId == 100 && c.position > 0)
            .map((c) => (c.position, c.watched))
            .toList(),
        [(1300, true)],
      );
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 1300);
      expect(cached['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22H-P2_1 断点 1400 恢复失败从头播、追上前到达 1300 暂停：只合并已看、位置保持 1400', (
      tester,
    ) async {
      final progress = _ScriptedProgressApi()..remotePositions[100] = 1400;
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        onPlayerCreated: (player) => player.ignoreSeeks = true,
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final player = natives.players.single;
      expect(player.opened.single.start, const Duration(seconds: 1400));
      await _elapse(tester, const Duration(seconds: 8));
      expect(harness.stateOf(config).savedPosition, 1400);
      expect(find.text('断点恢复失败，已从头播放'), findsWidgets);
      player.durationController.add(const Duration(minutes: 24));
      await _settleIo(tester, 2);
      final notifier = harness.container.read(playerProvider(config).notifier);
      await _r22ePause(tester, harness, notifier, 1295);
      expect(progress.reports.where((c) => c.position > 0), isEmpty);
      await _r22ePause(tester, harness, notifier, 1300);
      _r22hExpectWatchedAt1400(harness, progress);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

/// R22I-P2_2 共用：本地缓存 [start]、远端在途（gate1）时播到 [exitAt] 退出（暂存），立即重开
/// 同集，新请求同样超时（gate2）从 [start] 起播。返回两个 gate。
Future<(_RouteHarness, _ScriptedProgressApi, Completer<void>, Completer<void>)>
_r22iExitReopen(WidgetTester tester, int start, int exitAt) async {
  final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
  final natives = _Natives(
    animeApi: _pickerAnimeApi(),
    progressApi: progress,
    downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
    initialPrefs: {
      'fan_web_resume_v1': _progressStoreJson({100: (start, false)}),
    },
  );
  final harness = await _mountWatchRoute(
    tester,
    natives: natives,
    expectPlaying: false,
  );
  final config = _routeConfig(100, episodeNumber: 1);
  final first = natives.players.single;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(first.opened.single.start, Duration(seconds: start));
  first.durationController.add(const Duration(minutes: 24));
  first.setPosition(Duration(seconds: start));
  await _settleIo(tester);
  expect(harness.stateOf(config).isRestoring, isFalse);
  final firstGate = progress.progressGate!;
  first.setPosition(Duration(seconds: exitAt));
  await _settleIo(tester, 2);
  await tester.tap(find.byTooltip('退出播放器'));
  await _settleIo(tester, 60);
  expect(find.byType(PlayerScreen), findsNothing);
  // 暂存未落盘：缓存仍为起播断点，无上报。
  expect(progress.reports.where((c) => c.episodeId == 100), isEmpty);
  expect(_resumeRecords(natives).single['position'], start);

  final secondGate = Completer<void>();
  progress.progressGate = secondGate;
  await tester.tap(find.byKey(const Key('open-player')));
  await _settleIo(tester, 20);
  expect(natives.players, hasLength(2));
  final second = natives.players.last;
  await _elapse(tester, const Duration(milliseconds: 900));
  expect(second.opened.single.start, Duration(seconds: start));
  second.durationController.add(const Duration(minutes: 24));
  second.setPosition(Duration(seconds: start));
  await _settleIo(tester);
  progress.remotePositions[100] = 1400;
  return (harness, progress, firstGate, secondGate);
}

/// 上报序列：存在 watched=true，且最后一次上报为 ([position], true)；无低于 [floor] 的正位置上报。
void _r22iExpectReports(
  _ScriptedProgressApi progress, {
  required int position,
  required int floor,
}) {
  final positives = progress.reports
      .where((c) => c.episodeId == 100 && c.position > 0)
      .toList();
  expect(positives.where((c) => c.watched), isNotEmpty);
  expect(positives.where((c) => c.position < floor), isEmpty);
  expect((positives.last.position, positives.last.watched), (position, true));
}

void _r22iTests() {
  group('R22I-P2_1 达到已看阈值后立即回拖不丢已看', () {
    testWidgets('R22I-P2_1 远端返回前：1296 暂停后回拖 600 再退出，最终 600 且已看', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22ePause(tester, harness, notifier, 1296);
      await notifier.seek(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      harness.natives.players.single.setPosition(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      await _r22hReleaseRemote(tester, progress);
      _r22iExpectReports(progress, position: 600, floor: 600);
      expect(_outboxRecords(harness.natives), isEmpty);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 600);
      expect(cached['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22I-P2_1 远端返回后：1296 暂停后回拖 600 再退出，最终 600 且已看', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22hReleaseRemote(tester, progress);
      await _r22ePause(tester, harness, notifier, 1296);
      await notifier.seek(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      harness.natives.players.single.setPosition(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      expect(find.byType(PlayerScreen), findsNothing);
      _r22iExpectReports(progress, position: 600, floor: 600);
      expect(_outboxRecords(harness.natives), isEmpty);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 600);
      expect(cached['watched'], isTrue);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22I-P2_1 阈值前 1295 暂停后回拖 600 再退出（远端返回前）：600 且未看，无已看上报', (
      tester,
    ) async {
      final (harness, progress, notifier) = await _r22hStart1290(tester);
      await _r22ePause(tester, harness, notifier, 1295);
      await notifier.seek(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      harness.natives.players.single.setPosition(const Duration(seconds: 600));
      await _settleIo(tester, 2);
      await tester.tap(find.byTooltip('退出播放器'));
      await _settleIo(tester, 60);
      await _r22hReleaseRemote(tester, progress);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.watched),
        isEmpty,
      );
      expect(_r22cReportedPositions(progress).last, 600);
      final cached = _resumeRecords(harness.natives).single;
      expect(cached['position'], 600);
      expect(cached['watched'], isFalse);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });

  group('R22I-P2_2 达到已看阈值后退出并立即重开不丢已看', () {
    for (final newFirst in [true, false]) {
      final order = newFirst ? '新请求先返回' : '旧请求先返回';
      testWidgets(
        'R22I-P2_2 1295 起播到 1296 退出重开，$order：最终 1400 且已看、上报 1400/已看',
        (tester) async {
          final (harness, progress, firstGate, secondGate) =
              await _r22iExitReopen(tester, 1295, 1296);
          final gates = newFirst
              ? [secondGate, firstGate]
              : [firstGate, secondGate];
          for (final gate in gates) {
            _r22eRelease(progress, gate, 1400);
            await _settleIo(tester, 30);
          }
          _r22iExpectReports(progress, position: 1400, floor: 1400);
          expect(_outboxRecords(harness.natives), isEmpty);
          final cached = _resumeRecords(harness.natives).single;
          expect(cached['position'], 1400);
          expect(cached['watched'], isTrue);
          expect(tester.takeException(), isNull);
          await harness.unmount();
        },
      );

      testWidgets('R22I-P2_2 阈值前 1290 起播到 1295 退出重开，$order：1400 且未看、无上报', (
        tester,
      ) async {
        final (harness, progress, firstGate, secondGate) =
            await _r22iExitReopen(tester, 1290, 1295);
        final gates = newFirst
            ? [secondGate, firstGate]
            : [firstGate, secondGate];
        for (final gate in gates) {
          _r22eRelease(progress, gate, 1400);
          await _settleIo(tester, 30);
        }
        expect(progress.reports.where((c) => c.episodeId == 100), isEmpty);
        final cached = _resumeRecords(harness.natives).single;
        expect(cached['position'], 1400);
        expect(cached['watched'], isFalse);
        expect(tester.takeException(), isNull);
        await harness.unmount();
      });
    }
  });
}

void _r22jTests() {
  group('R22J-P3_1 旧会话补报已看确认后当前播放器同步已看', () {
    testWidgets('R22J-P3_1 1296 退出后重开同集，新请求先返回、旧会话已看补报成功：当前播放器无需暂停即显示已看', (
      tester,
    ) async {
      final (harness, progress, firstGate, secondGate) = await _r22iExitReopen(
        tester,
        1295,
        1296,
      );
      final config = _routeConfig(100, episodeNumber: 1);
      _r22eRelease(progress, secondGate, 1400);
      await _settleIo(tester, 30);
      expect(harness.stateOf(config).isWatched, isFalse);
      expect(_markButton(tester).onPressed, isNotNull);
      _r22eRelease(progress, firstGate, 1400);
      await _settleIo(tester, 30);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.watched),
        isNotEmpty,
      );
      expect(_resumeRecords(harness.natives).single['watched'], isTrue);
      // 未再暂停：当前会话已看状态与按钮随确认同步。
      expect(harness.stateOf(config).isWatched, isTrue);
      expect(_markButton(tester).onPressed, isNull);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });

    testWidgets('R22J-P3_1 旧集 100 已看补报确认时当前播放的是第 5 话：第 5 话不受影响', (
      tester,
    ) async {
      final progress = _ScriptedProgressApi()..progressGate = Completer<void>();
      final natives = _Natives(
        animeApi: _pickerAnimeApi(),
        progressApi: progress,
        downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
        initialPrefs: {
          'fan_web_resume_v1': _progressStoreJson({100: (1295, false)}),
        },
      );
      final harness = await _mountWatchRoute(
        tester,
        natives: natives,
        expectPlaying: false,
      );
      final first = natives.players.single;
      await _elapse(tester, const Duration(milliseconds: 900));
      first.durationController.add(const Duration(minutes: 24));
      first.setPosition(const Duration(seconds: 1295));
      await _settleIo(tester);
      first.setPosition(const Duration(seconds: 1296));
      await _settleIo(tester, 2);
      ScaffoldMessenger.of(
        tester.element(find.byType(PlayerScreen)),
      ).removeCurrentSnackBar();
      await _settleIo(tester);
      await tester.tap(find.byTooltip('下一集'));
      await _settleIo(tester, 30);
      expect(natives.players, hasLength(2));
      expect(find.text('番剧  第5话'), findsOneWidget);
      final config = _routeConfig(105, episodeNumber: 5);
      final second = natives.players.last;
      second.durationController.add(const Duration(minutes: 24));
      second.setPosition(const Duration(seconds: 30));
      await _settleIo(tester, 2);

      _r22eRelease(progress, progress.progressGate!, 1400);
      await _settleIo(tester, 30);
      expect(
        progress.reports.where((c) => c.episodeId == 100 && c.watched),
        isNotEmpty,
      );
      expect(harness.stateOf(config).isWatched, isFalse);
      expect(_markButton(tester).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
      await harness.unmount();
    });
  });
}

void _r22lTests() {
  group('R22L-P2_1 合并远端首次原位替换瞬时失败重试一次', () {
    testWidgets(
      'R22L-P2_1 播放器：旧会话补写 203 上报失败、新查询返回 720 时首次原位替换失败一次：重试后同步不回退到 203',
      (tester) async {
        final progress = _ScriptedProgressApi()
          ..progressGate = Completer<void>();
        final natives = _Natives(
          animeApi: _pickerAnimeApi(),
          progressApi: progress,
          downloads: () => _LocalDownloadNotifier({100: '/dl/100.mkv'}),
          initialPrefs: {
            'fan_web_resume_v1': _progressStoreJson({100: (200, false)}),
          },
          gatePrefs: true,
        );
        final harness = await _mountWatchRoute(
          tester,
          natives: natives,
          expectPlaying: false,
        );
        final player = natives.players.single;
        await _elapse(tester, const Duration(milliseconds: 900));
        expect(player.opened.single.start, const Duration(seconds: 200));
        player.durationController.add(const Duration(minutes: 24));
        player.setPosition(const Duration(seconds: 200));
        await _settleIo(tester);
        final firstGate = progress.progressGate!;
        player.setPosition(const Duration(seconds: 203));
        await _settleIo(tester, 2);
        await tester.tap(find.byTooltip('退出播放器'));
        await _settleIo(tester, 60);
        expect(find.byType(PlayerScreen), findsNothing);
        final (_, secondGate) = await _r22cReopen(tester, harness, progress);

        // 旧请求失败：暂存 203 补写为 pending，首次上报离线失败。
        progress.autoReportError = _offline('progress/100');
        _r22eRelease(progress, firstGate, null);
        await _settleIo(tester, 30);
        expect(_outboxRecords(natives).single['position'], 203);

        // 新查询返回 720：合并时首次原位替换写入瞬时失败一次。
        final gated = natives.gatedPrefs!;
        gated.failNextSet = true;
        _r22eRelease(progress, secondGate, 720);
        await _settleIo(tester, 30);
        expect(gated.failNextSet, isFalse);
        expect(_resumeRecords(natives).single['position'], 720);

        // 网络恢复后同步：不得以 203 回退服务端。
        progress.autoReportError = null;
        progress.reports.clear();
        await harness.container
            .read(progressOutboxProvider)
            .syncAll('http://127.0.0.1:8080', 2, 'tok');
        await _settleIo(tester, 10);
        expect(_r22cReportedPositions(progress).where((p) => p < 720), isEmpty);
        expect(_resumeRecords(natives).single['position'], 720);
        expect(_outboxRecords(natives), isEmpty);
        expect(tester.takeException(), isNull);
        await harness.unmount();
      },
    );
  });
}
