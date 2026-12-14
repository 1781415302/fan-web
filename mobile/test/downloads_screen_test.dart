import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show DioException, DioExceptionType, RequestOptions;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/api/auth_api.dart';
import 'package:fan_web/api/media_api.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/download.dart';
import 'package:fan_web/models/user.dart';
import 'package:fan_web/providers/anime_provider.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/providers/download_provider.dart';
import 'package:fan_web/providers/player_provider.dart';
import 'package:fan_web/router.dart';
import 'package:fan_web/screens/downloads_screen.dart';
import 'package:fan_web/screens/player_screen.dart';
import 'package:fan_web/screens/server_login_screen.dart';
import 'package:fan_web/services/episode_downloader.dart';
import 'package:fan_web/theme/app_theme.dart';
import 'package:fan_web/widgets/user_sheet.dart';

import 'library_test_fakes.dart';

const _serverA = 'http://127.0.0.1:8080';
const _serverB = 'http://10.0.0.2:8080';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FWL 下载管理页', () {
    testWidgets('A 服 2 个已完成、1 个失败：容量只合计 2 个，B 服同集号不显示', (tester) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
          _completed(_serverA, animeId: 1, episodeId: 122, epNumber: 8, size: 2048),
          _failed(_serverA, animeId: 3, episodeId: 300, epNumber: 2, size: 4096),
          _completed(
            _serverB,
            animeId: 9,
            episodeId: 100,
            epNumber: 5,
            size: 8192,
            title: 'B服番剧',
          ),
        ],
      );
      final host = await _pumpDownloads(tester, script);

      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(find.text('已下载 2 集，共 3.0 KB'), findsOneWidget);
      expect(find.text('番剧A'), findsOneWidget);
      expect(find.text('番剧C'), findsOneWidget);
      expect(find.text('第1话'), findsOneWidget);
      expect(find.text('第8话'), findsOneWidget);
      expect(find.text('第2话'), findsOneWidget);
      expect(find.text('下载失败：网络错误'), findsOneWidget);
      expect(find.text('B服番剧'), findsNothing);
      expect(find.text('第5话'), findsNothing);
      // 分组按番剧 ID 升序：番剧A(1) 在 番剧C(3) 之前。
      expect(
        tester.getTopLeft(find.text('番剧A')).dy,
        lessThan(tester.getTopLeft(find.text('番剧C')).dy),
      );
      expect(script.calls, isEmpty);
      expect(host.animeApi.calls, isEmpty);
      await _unmount(tester);
    });

    testWidgets('空目录显示空态', (tester) async {
      final script = _DownloadScript(entries: []);
      await _pumpDownloads(tester, script);
      expect(find.text('还没有下载的剧集'), findsOneWidget);
      expect(find.byKey(const Key('downloads-total')), findsNothing);
      await _unmount(tester);
    });

    testWidgets('载入失败显示错误，重试重建 provider 后显示目录', (tester) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
        ],
        failReadyBuilds: {1},
      );
      await _pumpDownloads(tester, script);
      expect(find.text('下载目录载入失败，请重试'), findsOneWidget);
      expect(find.text('第1话'), findsNothing);
      expect(script.builds, 1);

      await tester.tap(find.text('重试'));
      await _settle(tester);
      expect(script.builds, 2);
      expect(find.text('下载目录载入失败，请重试'), findsNothing);
      expect(find.text('第1话'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('恢复未完成时显示载入中，完成后显示目录', (tester) async {
      final gate = Completer<void>();
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
        ],
        readyGate: gate,
      );
      await _pumpDownloads(tester, script);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('第1话'), findsNothing);
      gate.complete();
      await _settle(tester);
      expect(find.text('第1话'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('下载中显示已收/总字节，总量未知只显示实际字节；取消调用 cancel', (
      tester,
    ) async {
      final script = _DownloadScript(
        entries: [
          _entry(
            _serverA,
            animeId: 1,
            episodeId: 101,
            epNumber: 2,
            task: const DownloadTaskState(
              status: DownloadStatus.downloading,
              receivedBytes: 1024,
              totalBytes: 2048,
            ),
          ),
          _entry(
            _serverA,
            animeId: 1,
            episodeId: 102,
            epNumber: 3,
            task: const DownloadTaskState(
              status: DownloadStatus.downloading,
              receivedBytes: 512,
            ),
          ),
          _entry(
            _serverA,
            animeId: 1,
            episodeId: 103,
            epNumber: 4,
            task: const DownloadTaskState(status: DownloadStatus.queued),
          ),
        ],
      );
      await _pumpDownloads(tester, script);
      expect(find.text('下载中 1.0 KB / 2.0 KB'), findsOneWidget);
      expect(find.text('下载中 512 B'), findsOneWidget);
      expect(find.text('等待下载'), findsOneWidget);
      // 进行中的任务只能取消，不提供删除。
      expect(find.byKey(const Key('download-delete-101')), findsNothing);
      expect(find.text('已下载 0 集，共 0 B'), findsOneWidget);

      await tester.tap(find.byKey(const Key('download-cancel-101')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('download-cancel-103')));
      await _settle(tester);
      expect(script.calls, ['cancel:$_serverA:101', 'cancel:$_serverA:103']);
      expect(find.text('第2话'), findsNothing);
      expect(find.text('第4话'), findsNothing);
      expect(find.text('第3话'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('失败项重试调用 retry', (tester) async {
      final script = _DownloadScript(
        entries: [
          _failed(_serverA, animeId: 3, episodeId: 300, epNumber: 2, size: 0),
        ],
      );
      await _pumpDownloads(tester, script);
      await tester.tap(find.byKey(const Key('download-retry-300')));
      await _settle(tester);
      expect(script.calls, ['retry:$_serverA:300']);
      expect(find.text('等待下载'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('单集删除二次确认：取消不删，确认才删', (tester) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
          _completed(_serverA, animeId: 1, episodeId: 122, epNumber: 8, size: 2048),
        ],
      );
      await _pumpDownloads(tester, script);

      await tester.tap(find.byKey(const Key('download-delete-100')));
      await _settle(tester);
      expect(find.text('确定删除第1话的已下载文件吗？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await _settle(tester);
      expect(script.calls, isEmpty);
      expect(find.text('第1话'), findsOneWidget);

      await tester.tap(find.byKey(const Key('download-delete-100')));
      await _settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await _settle(tester);
      expect(script.calls, ['delete:$_serverA:100']);
      expect(find.text('第1话'), findsNothing);
      expect(find.text('第8话'), findsOneWidget);
      expect(find.text('已下载 1 集，共 2.0 KB'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('删除失败不谎报成功：显示可重试错误，条目保留', (tester) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
        ],
        deleteError: const FileSystemException('删除失败'),
      );
      await _pumpDownloads(tester, script);
      await tester.tap(find.byKey(const Key('download-delete-100')));
      await _settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await _settle(tester);
      expect(script.calls, ['delete:$_serverA:100']);
      expect(find.text('删除失败，请重试'), findsOneWidget);
      expect(find.text('第1话'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('完成项缺文件：经 delete 移除失效记录并提示重新下载，不进 watch、不调在线 API', (
      tester,
    ) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
        ],
        files: const {},
      );
      final host = await _pumpDownloads(tester, script);
      await tester.tap(find.text('第1话'));
      await _settle(tester);
      expect(script.calls, ['localFilePath:$_serverA:100', 'delete:$_serverA:100']);
      expect(find.text('本地文件不存在，已移除记录，请重新下载'), findsOneWidget);
      expect(find.text('watch-stub'), findsNothing);
      expect(find.text('第1话'), findsNothing);
      expect(host.animeApi.calls, isEmpty);
      await _unmount(tester);
    });

    testWidgets('完成项有文件：pushNamed watch，extra 带标题/集号/localOnly=true', (
      tester,
    ) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 122, epNumber: 8, size: 2048),
        ],
      );
      final host = await _pumpDownloads(tester, script);
      await tester.tap(find.text('第8话'));
      await _settle(tester);
      expect(find.text('watch-stub'), findsOneWidget);
      expect(host.watchParams, {'id': '1', 'epId': '122'});
      final launch = host.watchExtra! as PlayerLaunchInfo;
      expect(launch.animeTitle, '番剧A');
      expect(launch.episodeNumber, 8);
      expect(launch.localOnly, isTrue);
      expect(host.animeApi.calls, isEmpty);
      await _unmount(tester);
    });

    testWidgets('非管理员从用户菜单进入：先关闭 sheet，再用父页面上下文 pushNamed downloads', (
      tester,
    ) async {
      final script = _DownloadScript(
        entries: [
          _completed(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
        ],
      );
      await _pumpDownloads(tester, script, viaUserSheet: true);
      expect(find.byType(DownloadsScreen), findsNothing);
      await tester.tap(find.text('打开菜单'));
      // 等底部菜单入场动画结束。
      await _settle(tester, 50);
      expect(find.text('我的下载'), findsOneWidget);
      await tester.tap(find.byKey(const Key('user-sheet-downloads')));
      await _settle(tester, 30);
      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(find.byKey(const Key('user-sheet-downloads')), findsNothing);
      expect(find.text('第1话'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('离线冷启无快照：降级失败只到登录页，不能凭 token 进入下载页', (tester) async {
      final root = Directory.systemTemp.createTempSync('fwl_');
      addTearDown(() => root.deleteSync(recursive: true));
      final harness = _OfflineHarness(tester, root.path, withSnapshot: false);
      await harness.coldStart();
      expect(harness.container.read(authProvider).status, AuthStatus.unauthenticated);
      expect(find.byType(ServerLoginScreen), findsOneWidget);
      expect(find.byType(DownloadsScreen), findsNothing);
      expect(harness.router.state.uri.toString(), '/login');
      await harness.unmount();
    });

    testWidgets('离线冷启有快照：真实索引→下载页→watch 离线起播，只播本地、零网络请求', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('fwl_');
      addTearDown(() => root.deleteSync(recursive: true));
      final dirA = downloadDirFor(root.path, _serverA);
      final dirB = downloadDirFor(root.path, _serverB);
      Directory(dirA).createSync(recursive: true);
      Directory(dirB).createSync(recursive: true);
      File('$dirA/1_100.mkv').writeAsBytesSync(List.filled(1024, 1));
      File('$dirA/1_122.mkv').writeAsBytesSync(List.filled(2048, 1));
      File('$dirB/9_100.mkv').writeAsBytesSync(List.filled(8192, 1));
      File('${root.path}/downloads/index.json').writeAsStringSync(
        DownloadIndexCodec.encode([
          _record(_serverA, animeId: 1, episodeId: 100, epNumber: 1, size: 1024),
          _record(_serverA, animeId: 1, episodeId: 122, epNumber: 8, size: 2048),
          _record(
            _serverB,
            animeId: 9,
            episodeId: 100,
            epNumber: 5,
            size: 8192,
            title: 'B服番剧',
          ),
        ]),
      );

      final harness = _OfflineHarness(tester, root.path, withSnapshot: true);
      await harness.coldStart();
      final auth = harness.container.read(authProvider);
      expect(auth.status, AuthStatus.authenticated);
      expect(auth.isSessionDegraded, isTrue);
      expect(auth.user?.isAdmin, isFalse);
      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(find.text('番剧A'), findsOneWidget);
      expect(find.text('第1话'), findsOneWidget);
      expect(find.text('第8话'), findsOneWidget);
      expect(find.text('已下载 2 集，共 3.0 KB'), findsOneWidget);
      expect(find.text('B服番剧'), findsNothing);
      expect(find.text('第5话'), findsNothing);

      await tester.tap(find.text('第1话'));
      await _settleIo(tester, 30);
      expect(tester.takeException(), isNull);
      final screen = tester.widget<PlayerScreen>(find.byType(PlayerScreen));
      expect(screen.animeId, 1);
      expect(screen.episodeId, 100);
      expect(screen.animeTitle, '番剧A');
      expect(screen.episodeNumber, 1);
      expect(screen.localOnly, isTrue);
      expect(harness.players, hasLength(1));
      expect(harness.players.single.opened.single.uri, '$dirA/1_100.mkv');
      final state = harness.container.read(
        playerProvider(
          const PlayerConfig(
            animeId: 1,
            episodeId: 100,
            userId: 2,
            serverUrl: _serverA,
            token: 'tok',
            animeTitle: '番剧A',
            episodeNumber: 1,
            localOnly: true,
          ),
        ),
      );
      expect(state.isPlaying, isTrue);
      expect(state.error, isNull);
      // 离线起播：不取票、不读远端进度、不调在线集数/详情。
      expect(harness.mediaApi.fetchCount, 0);
      expect(harness.progressApi.getCount, 0);
      expect(harness.animeApi.calls, isEmpty);
      await harness.unmount();
    });
  });
}

// ── 测试替身（本文件私有，不跨私有库引用 FP4 的 fake） ──

DownloadRecord _record(
  String serverUrl, {
  required int animeId,
  required int episodeId,
  required int epNumber,
  required int size,
  String? title,
}) {
  return DownloadRecord(
    serverUrl: serverUrl,
    animeId: animeId,
    episodeId: episodeId,
    epNumber: epNumber,
    animeTitle: title ?? (animeId == 1 ? '番剧A' : '番剧C'),
    fileName: '${animeId}_$episodeId.mkv',
    fileSize: size,
    completedAt: '2026-12-01T00:00:00Z',
  );
}

DownloadEntry _entry(
  String serverUrl, {
  required int animeId,
  required int episodeId,
  required int epNumber,
  required DownloadTaskState task,
  DownloadRecord? record,
  String? title,
}) {
  return DownloadEntry(
    key: DownloadKey(serverUrl, episodeId),
    animeTitle: title ?? (animeId == 1 ? '番剧A' : '番剧C'),
    episode: Episode(
      id: episodeId,
      animeId: animeId,
      epNumber: epNumber,
      title: '',
      filePath: '${animeId}_$episodeId.mkv',
      duration: 0,
    ),
    task: task,
    record: record,
  );
}

DownloadEntry _completed(
  String serverUrl, {
  required int animeId,
  required int episodeId,
  required int epNumber,
  required int size,
  String? title,
}) {
  return _entry(
    serverUrl,
    animeId: animeId,
    episodeId: episodeId,
    epNumber: epNumber,
    title: title,
    task: DownloadTaskState(
      status: DownloadStatus.completed,
      receivedBytes: size,
      totalBytes: size,
    ),
    record: _record(
      serverUrl,
      animeId: animeId,
      episodeId: episodeId,
      epNumber: epNumber,
      size: size,
      title: title,
    ),
  );
}

DownloadEntry _failed(
  String serverUrl, {
  required int animeId,
  required int episodeId,
  required int epNumber,
  required int size,
}) {
  return _entry(
    serverUrl,
    animeId: animeId,
    episodeId: episodeId,
    epNumber: epNumber,
    task: DownloadTaskState(
      status: DownloadStatus.failed,
      receivedBytes: size ~/ 2,
      totalBytes: size,
      errorMessage: '网络错误',
    ),
  );
}

/// 下载目录脚本：跨 provider 重建保留条目、文件与调用记录。
class _DownloadScript {
  _DownloadScript({
    required this.entries,
    Map<int, String>? files,
    this.failReadyBuilds = const {},
    this.readyGate,
    this.deleteError,
  }) : files =
           files ??
           {
             for (final entry in entries)
               if (entry.task.status == DownloadStatus.completed)
                 entry.key.episodeId: '/dl/${entry.key.episodeId}.mkv',
           };

  final List<DownloadEntry> entries;
  final Map<int, String> files;
  // 第 N 次 build 的 ready 以 StateError 失败（从 1 计）。
  final Set<int> failReadyBuilds;
  final Completer<void>? readyGate;
  final Object? deleteError;
  final List<String> calls = <String>[];
  int builds = 0;
}

/// DownloadNotifier 替身：不创建引擎、不扫盘，只按脚本提供 ready 与目录快照。
class _FakeDownloads extends DownloadNotifier {
  _FakeDownloads(this.script);

  final _DownloadScript script;
  late Future<void> _fakeReady;

  @override
  Map<DownloadKey, DownloadTaskState> build() {
    script.builds++;
    final gate = script.readyGate;
    final Future<void> ready;
    if (script.failReadyBuilds.contains(script.builds)) {
      ready = Future<void>.error(StateError('下载索引恢复失败'));
    } else if (gate != null) {
      ready = gate.future;
    } else {
      ready = Future<void>.value();
    }
    unawaited(ready.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    _fakeReady = ready;
    return _snapshot();
  }

  Map<DownloadKey, DownloadTaskState> _snapshot() => {
    for (final entry in script.entries) entry.key: entry.task,
  };

  void _replace(DownloadKey key, DownloadEntry? next) {
    final index = script.entries.indexWhere((entry) => entry.key == key);
    if (index < 0) return;
    if (next == null) {
      script.entries.removeAt(index);
    } else {
      script.entries[index] = next;
    }
    state = _snapshot();
  }

  @override
  Future<void> get ready => _fakeReady;

  @override
  List<DownloadEntry> entriesFor(String serverUrl) {
    final out = script.entries
        .where(
          (entry) =>
              entry.key.serverUrl == serverUrl &&
              entry.task.status != DownloadStatus.idle,
        )
        .toList();
    out.sort((a, b) {
      final byAnime = a.episode.animeId.compareTo(b.episode.animeId);
      if (byAnime != 0) return byAnime;
      final byNumber = a.episode.epNumber.compareTo(b.episode.epNumber);
      if (byNumber != 0) return byNumber;
      return a.episode.id.compareTo(b.episode.id);
    });
    return List.unmodifiable(out);
  }

  @override
  String? localFilePath(String serverUrl, int episodeId) {
    script.calls.add('localFilePath:$serverUrl:$episodeId');
    return serverUrl == _serverA ? script.files[episodeId] : null;
  }

  @override
  List<Episode> localEpisodes(String serverUrl, int animeId) => const [];

  @override
  Future<void> cancel(String serverUrl, int episodeId) async {
    script.calls.add('cancel:$serverUrl:$episodeId');
    _replace(DownloadKey(serverUrl, episodeId), null);
  }

  @override
  Future<void> retry(DownloadKey key) async {
    script.calls.add('retry:${key.serverUrl}:${key.episodeId}');
    final current = script.entries.firstWhere((entry) => entry.key == key);
    _replace(
      key,
      DownloadEntry(
        key: key,
        animeTitle: current.animeTitle,
        episode: current.episode,
        task: const DownloadTaskState(status: DownloadStatus.queued),
      ),
    );
  }

  @override
  Future<void> delete(String serverUrl, int episodeId) async {
    script.calls.add('delete:$serverUrl:$episodeId');
    final error = script.deleteError;
    if (error != null) {
      throw error;
    }
    _replace(DownloadKey(serverUrl, episodeId), null);
  }
}

class _WidgetHost {
  final FakeAnimeApi animeApi = FakeAnimeApi();
  Map<String, String>? watchParams;
  Object? watchExtra;
}

/// 用户菜单宿主：模拟番剧库页的 showUserSheet(context, ref) 调用。
class _SheetHostPage extends ConsumerWidget {
  const _SheetHostPage();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      body: Center(
        child: FilledButton(
          onPressed: () => showUserSheet(context, ref),
          child: const Text('打开菜单'),
        ),
      ),
    );
  }
}

Future<_WidgetHost> _pumpDownloads(
  WidgetTester tester,
  _DownloadScript script, {
  bool viaUserSheet = false,
}) async {
  tester.view.devicePixelRatio = 1;
  // 用户菜单内容较长：加高视口，确保菜单按钮全部可点。
  tester.view.physicalSize = Size(400, viaUserSheet ? 2400 : 900);
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final host = _WidgetHost();
  final router = GoRouter(
    initialLocation: viaUserSheet ? '/' : '/downloads',
    routes: [
      GoRoute(
        path: '/',
        name: 'home',
        builder: (context, state) => const _SheetHostPage(),
      ),
      GoRoute(
        path: '/downloads',
        name: 'downloads',
        builder: (context, state) => const DownloadsScreen(),
      ),
      GoRoute(
        path: '/animes/:id/watch/:epId',
        name: 'watch',
        builder: (context, state) {
          host.watchParams = Map.of(state.pathParameters);
          host.watchExtra = state.extra;
          return const Scaffold(body: Text('watch-stub'));
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        apiClientProvider.overrideWithValue(ApiClient()..configure(_serverA)),
        authProvider.overrideWith(() => FixedAuthNotifier(userAuthState())),
        animeApiProvider.overrideWithValue(host.animeApi),
        downloadProvider.overrideWith(() => _FakeDownloads(script)),
      ],
      child: MaterialApp.router(
        theme: AppTheme.darkTheme,
        routerConfig: router,
      ),
    ),
  );
  await _settle(tester);
  return host;
}

Future<void> _settle(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

/// 推进帧并让真实事件循环处理文件与 SharedPreferences IO。
Future<void> _settleIo(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
  }
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await _settle(tester);
  expect(tester.takeException(), isNull);
}

DioException _offline(String path) => DioException(
  requestOptions: RequestOptions(path: path),
  type: DioExceptionType.connectionError,
  message: 'offline',
);

/// 断网的认证 API：/auth/me 恒为连接错误（离线冷启）。
class _OfflineAuthApi extends AuthApi {
  _OfflineAuthApi(super.client);

  @override
  Future<User> getCurrentUser() async => throw _offline('auth/me');
}

class _OfflineMediaApi extends MediaApi {
  _OfflineMediaApi() : super(ApiClient());

  int fetchCount = 0;

  @override
  Future<MediaTokenResult> fetchMediaToken(int episodeId) async {
    fetchCount++;
    throw _offline('episodes/$episodeId/media-token');
  }
}

class _OfflineProgressApi extends FakeProgressApi {
  int getCount = 0;

  @override
  Future<EpisodeProgress> getEpisodeProgress(int episodeId) async {
    getCount++;
    throw _offline('progress/$episodeId');
  }

  @override
  Future<void> reportProgress(
    int episodeId,
    int position,
    bool watched, {
    String? token,
  }) async {
    throw _offline('progress/$episodeId');
  }
}

/// 生产 AuthNotifier + 生产 routerProvider + 真实 DownloadNotifier（临时目录）的离线冷启宿主。
class _OfflineHarness {
  _OfflineHarness(this.tester, this.root, {required this.withSnapshot});

  final WidgetTester tester;
  final String root;
  final bool withSnapshot;
  final FakeAnimeApi animeApi = FakeAnimeApi();
  final _OfflineMediaApi mediaApi = _OfflineMediaApi();
  final _OfflineProgressApi progressApi = _OfflineProgressApi();
  final List<_FakeNativePlayer> players = <_FakeNativePlayer>[];
  late ProviderContainer container;
  late GoRouter router;

  Future<void> coldStart() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      fanWebServerUrlKey: _serverA,
      fanWebTokenKey: 'tok',
      if (withSnapshot)
        fanWebUserSnapshotKey: jsonEncode(testUser.toJson()),
    });
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        authApiProvider.overrideWith(
          (ref) => _OfflineAuthApi(ref.watch(apiClientProvider)),
        ),
        animeApiProvider.overrideWithValue(animeApi),
        progressApiProvider.overrideWithValue(progressApi),
        mediaApiProvider.overrideWithValue(mediaApi),
        downloadsRootProvider.overrideWith((ref) async => root),
        playerEngineFactoryProvider.overrideWithValue(() {
          final player = _FakeNativePlayer();
          players.add(player);
          return (player: player, videoController: _FakeVideoController(player));
        }),
      ],
    );
    // 与 main.dart 一致：启动时 init 恢复会话（断网 → 有快照降级登录）。
    await tester.runAsync(() => container.read(authProvider.notifier).init());
    router = container.read(routerProvider);
    router.go('/downloads');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: AppTheme.darkTheme,
          routerConfig: router,
        ),
      ),
    );
    await _settleIo(tester, 20);
  }

  Future<void> unmount() async {
    await tester.pumpWidget(const SizedBox());
    await _settleIo(tester);
    expect(tester.takeException(), isNull);
    container.dispose();
    await _settleIo(tester, 3);
  }
}

/// 原生 Player 替身：记录 open 的媒体，不加载 libmpv。
class _FakeNativePlayer implements mk.Player {
  final _playing = StreamController<bool>.broadcast();
  final _position = StreamController<Duration>.broadcast();
  final List<mk.Media> opened = <mk.Media>[];
  bool _isPlaying = false;

  @override
  mk.PlayerState get state => mk.PlayerState(
    playing: _isPlaying,
    duration: const Duration(minutes: 24),
  );

  @override
  late final mk.PlayerStream stream = mk.PlayerStream(
    const Stream.empty(),
    _playing.stream,
    const Stream.empty(),
    _position.stream,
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
    const Stream.empty(),
    const Stream.empty(),
  );

  @override
  mk.PlatformPlayer? get platform => null;

  @override
  Future<void> open(mk.Playable playable, {bool play = true}) async {
    if (playable is mk.Media) {
      opened.add(playable);
    }
  }

  @override
  Future<void> play() async {
    _isPlaying = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    _isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration duration) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setSubtitleTrack(mk.SubtitleTrack track) async {}

  @override
  Future<void> dispose() async {}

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
