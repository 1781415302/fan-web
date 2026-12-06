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
    // 30 秒内过期：播放器 error 时走临近过期刷新与 15 秒守卫路径。
    return MediaTokenResult(
      token: 'media-$fetchCount',
      expiresAt: DateTime.now()
          .add(const Duration(seconds: 30))
          .toUtc()
          .toIso8601String(),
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

  @override
  String? localFilePath(String serverUrl, int episodeId) => null;
}

class _Natives {
  _Natives({
    FakeAnimeApi? animeApi,
    FakeProgressApi? progressApi,
    this.apiServerUrl = 'http://127.0.0.1:8080',
  }) : animeApi = animeApi ?? FakeAnimeApi(),
       progressApi = progressApi ?? _SessionProgressApi();

  final List<_FakeNativePlayer> players = <_FakeNativePlayer>[];
  final _FakeMediaApi mediaApi = _FakeMediaApi();
  final FakeAnimeApi animeApi;
  final FakeProgressApi progressApi;
  // 全局 ApiClient 配置到的测试服务器（保留进度 API 替身）。
  final String apiServerUrl;
  late SharedPreferences prefs;
  late _MutableAuthNotifier authNotifier;

  Future<List<Override>> overrides() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    return [
      sharedPreferencesProvider.overrideWithValue(prefs),
      apiClientProvider.overrideWithValue(ApiClient()..configure(apiServerUrl)),
      authProvider.overrideWith(
        () => authNotifier = _MutableAuthNotifier(userAuthState()),
      ),
      animeApiProvider.overrideWithValue(animeApi),
      progressApiProvider.overrideWithValue(progressApi),
      mediaApiProvider.overrideWithValue(mediaApi),
      downloadProvider.overrideWith(_NoDownloadNotifier.new),
      playerEngineFactoryProvider.overrideWithValue(() {
        final player = _FakeNativePlayer();
        players.add(player);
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

  void setAuth(AuthState next) => state = next;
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

  List<_ReportCall> get manualReports =>
      reports.where((call) => call.position == 0).toList(growable: false);

  @override
  Future<EpisodeProgress> getEpisodeProgress(int episodeId) async {
    return EpisodeProgress(
      episodeId: episodeId,
      position: 0,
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
}) => PlayerConfig(
  animeId: 1,
  episodeId: episodeId,
  userId: userId,
  serverUrl: _serverUrl,
  token: 'tok',
  animeTitle: '番剧',
  episodeNumber: episodeNumber,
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
      extra: const PlayerLaunchInfo(animeTitle: '番剧', episodeNumber: 1),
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
  _RouteHarness(this.tester, this.natives);

  final WidgetTester tester;
  final _Natives natives;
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
  final state = harness.stateOf(_routeConfig(100, episodeNumber: 1));
  expect(state.isPlaying, isTrue);
  expect(state.isLoading, isFalse);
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
List<Map<String, dynamic>> _outboxRecords(_Natives natives) {
  final raw = natives.prefs.getString('progress_outbox_v1');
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
      expect(
        progress.reports.where((call) => call.position == 10 && !call.watched),
        isNotEmpty,
      );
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
      expect(harness.stateOf(userTwo).isWatched, isFalse);

      progress.manualGate!.complete();
      await _settleIo(tester);
      expect(tester.takeException(), isNull);
      final state = harness.stateOf(userTwo);
      expect(state.isWatched, isFalse);
      expect(state.isMarkingWatched, isFalse);
      expect(find.byTooltip('标为已看完'), findsOneWidget);
      expect(progress.manualReports, [
        (episodeId: 100, position: 0, watched: true, token: 'tok3'),
      ]);

      await harness.unmount();
    });

    testWidgets('全局 ApiClient 指向其它服务器：身份不匹配不发请求', (tester) async {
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
      final notifier = container.read(playerProvider(_configFor(7)).notifier);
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
