import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/download.dart';
import 'package:fan_web/providers/anime_provider.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/providers/download_provider.dart';
import 'package:fan_web/screens/anime_detail_screen.dart';
import 'package:fan_web/theme/app_theme.dart';

import 'library_test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeAnimeApi animeApi;
  late FakeProgressApi progressApi;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    animeApi = FakeAnimeApi();
    progressApi = FakeProgressApi();
  });

  Future<void> pumpDetail(
    WidgetTester tester, {
    required AuthState auth,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final router = GoRouter(
      initialLocation: '/animes/7',
      routes: [
        GoRoute(
          path: '/',
          name: 'home',
          builder: (context, state) => const Scaffold(body: Text('home')),
        ),
        GoRoute(
          path: '/animes/:id',
          name: 'animeDetail',
          builder: (context, state) => const AnimeDetailScreen(animeId: 7),
        ),
        GoRoute(
          path: '/animes/:id/watch/:epId',
          name: 'watch',
          builder: (context, state) => const Scaffold(body: Text('watch')),
        ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          apiClientProvider.overrideWithValue(ApiClient()),
          authProvider.overrideWith(() => FixedAuthNotifier(auth)),
          animeApiProvider.overrideWithValue(animeApi),
          progressApiProvider.overrideWithValue(progressApi),
        ],
        child: MaterialApp.router(
          theme: AppTheme.darkTheme,
          routerConfig: router,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('admin sees delete and rescan, no rebind or edit form', (
    tester,
  ) async {
    await pumpDetail(tester, auth: adminAuthState());
    expect(find.text('扫描文件'), findsWidgets);
    expect(find.text('删除番剧'), findsWidgets);
    expect(find.text('重绑'), findsNothing);
    expect(find.text('重绑定'), findsNothing);
    expect(find.text('编辑信息'), findsNothing);
    expect(find.text('编辑'), findsNothing);
  });

  testWidgets('non-admin does not see delete or rescan', (tester) async {
    await pumpDetail(tester, auth: userAuthState());
    expect(find.text('扫描文件'), findsNothing);
    expect(find.text('删除番剧'), findsNothing);
    expect(find.byKey(const Key('anime-rescan')), findsNothing);
    expect(find.byKey(const Key('anime-delete')), findsNothing);
  });

  testWidgets('admin rescan calls scanAnime', (tester) async {
    await pumpDetail(tester, auth: adminAuthState());
    await tester.tap(find.byKey(const Key('anime-rescan')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(animeApi.calls, contains('scanAnime:7'));
  });

  group('R22-7 详情页下载操作失败：捕获预期异常、明确提示、状态以 Notifier 为准', () {
    const server = 'http://127.0.0.1:8080';
    // 第 1 话已下载（删除）、第 2 话排队中（取消）、第 3 话未下载（入队）。
    const completedKey = DownloadKey(server, 11);
    const queuedKey = DownloadKey(server, 12);
    const idleKey = DownloadKey(server, 13);

    Future<_ThrowingDownloads> pumpWithDownloads(
      WidgetTester tester, {
      Object? deleteError,
      Object? cancelError,
      Object? enqueueError,
    }) async {
      animeApi.episodes = const <Episode>[
        Episode(
          id: 11,
          animeId: 7,
          epNumber: 1,
          title: '01',
          filePath: '01.mkv',
          duration: 0,
        ),
        Episode(
          id: 12,
          animeId: 7,
          epNumber: 2,
          title: '02',
          filePath: '02.mkv',
          duration: 0,
        ),
        Episode(
          id: 13,
          animeId: 7,
          epNumber: 3,
          title: '03',
          filePath: '03.mkv',
          duration: 0,
        ),
      ];
      final downloads = _ThrowingDownloads(
        initial: {
          completedKey: const DownloadTaskState(
            status: DownloadStatus.completed,
            receivedBytes: 100,
            totalBytes: 100,
          ),
          queuedKey: const DownloadTaskState(status: DownloadStatus.queued),
        },
        deleteError: deleteError,
        cancelError: cancelError,
        enqueueError: enqueueError,
      );
      final prefs = await SharedPreferences.getInstance();
      final router = GoRouter(
        initialLocation: '/animes/7',
        routes: [
          GoRoute(
            path: '/animes/:id',
            name: 'animeDetail',
            builder: (context, state) => const AnimeDetailScreen(animeId: 7),
          ),
          GoRoute(
            path: '/animes/:id/watch/:epId',
            name: 'watch',
            builder: (context, state) => const Scaffold(body: Text('watch')),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            apiClientProvider.overrideWithValue(ApiClient()),
            authProvider.overrideWith(() => FixedAuthNotifier(userAuthState())),
            animeApiProvider.overrideWithValue(animeApi),
            progressApiProvider.overrideWithValue(progressApi),
            downloadProvider.overrideWith(() => downloads),
          ],
          child: MaterialApp.router(
            theme: AppTheme.darkTheme,
            routerConfig: router,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      return downloads;
    }

    // 页面封面有不定进度动画，pumpAndSettle 不会结束：按固定帧推进对话框与提示动画。
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> confirmDelete(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.download_done));
      await settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await settle(tester);
    }

    for (final error in <Object>[
      const FileSystemException('删除下载失败，请重试'),
      StateError('下载索引恢复失败'),
    ]) {
      testWidgets('R22-7 删除失败（${error.runtimeType}）：提示失败、条目保留、无未捕获异常', (
        tester,
      ) async {
        final downloads = await pumpWithDownloads(tester, deleteError: error);
        await confirmDelete(tester);

        expect(downloads.calls, ['delete:$server:11']);
        expect(find.text('删除失败，请重试'), findsOneWidget);
        // 删除失败：条目仍以 Notifier 实际状态显示为已下载。
        expect(downloads.state[completedKey]?.status, DownloadStatus.completed);
        expect(find.byIcon(Icons.download_done), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('R22-7 取消失败：提示失败、任务保留、无未捕获异常', (tester) async {
      final downloads = await pumpWithDownloads(
        tester,
        cancelError: StateError('下载引擎不可用'),
      );
      await tester.tap(find.byIcon(Icons.schedule));
      await settle(tester);

      expect(downloads.calls, ['cancel:$server:12']);
      expect(find.text('取消失败，请重试'), findsOneWidget);
      expect(downloads.state[queuedKey]?.status, DownloadStatus.queued);
      expect(find.byIcon(Icons.schedule), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R22-7 入队失败：提示失败、不显示为排队、无未捕获异常', (tester) async {
      final downloads = await pumpWithDownloads(
        tester,
        enqueueError: const FileSystemException('下载目录不可用'),
      );
      await tester.tap(find.byIcon(Icons.download));
      await settle(tester);

      expect(downloads.calls, ['enqueue:$server:13']);
      expect(find.text('加入下载失败，请重试'), findsOneWidget);
      expect(downloads.state[idleKey], isNull);
      expect(find.byIcon(Icons.download), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R22-7 成功路径不变：删除、取消、入队均无失败提示', (tester) async {
      final downloads = await pumpWithDownloads(tester);
      await confirmDelete(tester);
      await tester.tap(find.byIcon(Icons.schedule));
      await settle(tester);
      // 删除和取消后第 1、2 话回到未下载，第 3 话本就未下载：入队第 3 话。
      expect(find.byIcon(Icons.download), findsNWidgets(3));
      await tester.tap(find.byIcon(Icons.download).last);
      await settle(tester);

      expect(downloads.calls, [
        'delete:$server:11',
        'cancel:$server:12',
        'enqueue:$server:13',
      ]);
      expect(downloads.state[completedKey]?.status, DownloadStatus.idle);
      expect(downloads.state[queuedKey]?.status, DownloadStatus.idle);
      expect(downloads.state[idleKey]?.status, DownloadStatus.queued);
      expect(find.text('删除失败，请重试'), findsNothing);
      expect(find.text('取消失败，请重试'), findsNothing);
      expect(find.text('加入下载失败，请重试'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

/// DownloadNotifier 替身：不创建引擎、不扫盘；按脚本抛出删除、取消、入队异常。
/// 失败时不改状态（与引擎一致：文件仍在保持 completed，任务仍在保持 queued）。
class _ThrowingDownloads extends DownloadNotifier {
  _ThrowingDownloads({
    required this.initial,
    this.deleteError,
    this.cancelError,
    this.enqueueError,
  });

  final Map<DownloadKey, DownloadTaskState> initial;
  final Object? deleteError;
  final Object? cancelError;
  final Object? enqueueError;
  final List<String> calls = <String>[];

  @override
  Map<DownloadKey, DownloadTaskState> build() => Map.of(initial);

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Future<void> delete(String serverUrl, int episodeId) async {
    calls.add('delete:$serverUrl:$episodeId');
    // 先让出事件循环，模拟引擎的真实异步失败。
    await Future<void>.delayed(Duration.zero);
    final error = deleteError;
    if (error != null) throw error;
    state = {
      ...state,
      DownloadKey(serverUrl, episodeId): const DownloadTaskState(
        status: DownloadStatus.idle,
      ),
    };
  }

  @override
  Future<void> cancel(String serverUrl, int episodeId) async {
    calls.add('cancel:$serverUrl:$episodeId');
    await Future<void>.delayed(Duration.zero);
    final error = cancelError;
    if (error != null) throw error;
    state = {
      ...state,
      DownloadKey(serverUrl, episodeId): const DownloadTaskState(
        status: DownloadStatus.idle,
      ),
    };
  }

  @override
  Future<void> enqueue({
    required String serverUrl,
    required Episode episode,
    required String animeTitle,
  }) async {
    calls.add('enqueue:$serverUrl:${episode.id}');
    await Future<void>.delayed(Duration.zero);
    final error = enqueueError;
    if (error != null) throw error;
    state = {
      ...state,
      DownloadKey(serverUrl, episode.id): const DownloadTaskState(
        status: DownloadStatus.queued,
      ),
    };
  }
}
