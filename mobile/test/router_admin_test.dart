import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/download.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/providers/download_provider.dart';
import 'package:fan_web/providers/player_provider.dart';
import 'package:fan_web/router.dart';
import 'package:fan_web/screens/downloads_screen.dart';
import 'package:fan_web/screens/player_screen.dart';
import 'package:fan_web/screens/server_login_screen.dart';
import 'package:fan_web/theme/app_theme.dart';

import 'library_test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<GoRouter> routerFor(AuthState auth) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        apiClientProvider.overrideWithValue(ApiClient()),
        authProvider.overrideWith(() => FixedAuthNotifier(auth)),
      ],
    );
    addTearDown(container.dispose);
    return container.read(routerProvider);
  }

  test(
    'registers /animes/new before /animes/:id and keeps one watch route',
    () async {
      final router = await routerFor(adminAuthState());
      final paths = router.configuration.routes
          .whereType<GoRoute>()
          .map((route) => route.path)
          .toList();
      expect(paths.indexOf('/animes/new'), greaterThanOrEqualTo(0));
      expect(
        paths.indexOf('/animes/:id'),
        greaterThan(paths.indexOf('/animes/new')),
      );
      expect(paths.where((path) => path.contains('watch')).length, 1);
    },
  );

  group('FWL 下载页路由', () {
    late _MutableAuthNotifier authNotifier;

    Future<GoRouter> mountAt(
      WidgetTester tester,
      AuthState auth,
      String location,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          apiClientProvider.overrideWithValue(ApiClient()),
          authProvider.overrideWith(
            () => authNotifier = _MutableAuthNotifier(auth),
          ),
          downloadProvider.overrideWith(_EmptyDownloads.new),
        ],
      );
      final router = container.read(routerProvider);
      router.go(location);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            theme: AppTheme.darkTheme,
            routerConfig: router,
          ),
        ),
      );
      await _settle(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        container.dispose();
      });
      return router;
    }

    test('注册 name=downloads、path=/downloads 且只有一条', () async {
      final router = await routerFor(userAuthState());
      final downloads = router.configuration.routes
          .whereType<GoRoute>()
          .where((route) => route.path == '/downloads')
          .toList();
      expect(downloads, hasLength(1));
      expect(downloads.single.name, 'downloads');
      expect(router.namedLocation('downloads'), '/downloads');
    });

    testWidgets('未登录访问 /downloads 被登录守卫送到 /login', (tester) async {
      final router = await mountAt(
        tester,
        const AuthState.unauthenticated(serverUrl: 'http://127.0.0.1:8080'),
        '/downloads',
      );
      expect(router.state.uri.toString(), '/login');
      expect(find.byType(ServerLoginScreen), findsOneWidget);
      expect(find.byType(DownloadsScreen), findsNothing);
    });

    testWidgets('非管理员可进入 /downloads（不同于管理员专用的 /animes/new）', (tester) async {
      final router = await mountAt(tester, userAuthState(), '/downloads');
      expect(router.state.uri.toString(), '/downloads');
      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(find.text('还没有下载的剧集'), findsOneWidget);
    });

    testWidgets('停留在下载页时登录失效：只返回登录页', (tester) async {
      final router = await mountAt(tester, userAuthState(), '/downloads');
      expect(find.byType(DownloadsScreen), findsOneWidget);
      authNotifier.set(
        const AuthState.unauthenticated(
          serverUrl: 'http://127.0.0.1:8080',
          generation: 1,
        ),
      );
      // 等页面切换动画结束，旧页面完全移除。
      await _settle(tester, 60);
      expect(router.state.uri.toString(), '/login');
      expect(find.byType(ServerLoginScreen), findsOneWidget);
      expect(find.byType(DownloadsScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('watch 路由透传 PlayerLaunchInfo.localOnly，缺省为 false', (
      tester,
    ) async {
      final router = await routerFor(userAuthState());
      final watch = router.configuration.routes
          .whereType<GoRoute>()
          .singleWhere((route) => route.name == 'watch');
      late BuildContext context;
      await tester.pumpWidget(
        Builder(
          builder: (c) {
            context = c;
            return const SizedBox();
          },
        ),
      );

      GoRouterState stateWith(Object? extra) => GoRouterState(
        router.configuration,
        uri: Uri.parse('/animes/1/watch/100'),
        matchedLocation: '/animes/1/watch/100',
        fullPath: '/animes/:id/watch/:epId',
        pathParameters: const {'id': '1', 'epId': '100'},
        pageKey: const ValueKey<String>('watch'),
        extra: extra,
      );

      final local = watch.builder!(
        context,
        stateWith(
          const PlayerLaunchInfo(
            animeTitle: '番剧',
            episodeNumber: 3,
            localOnly: true,
          ),
        ),
      );
      expect(local, isA<PlayerScreen>());
      final localScreen = local as PlayerScreen;
      expect(localScreen.animeId, 1);
      expect(localScreen.episodeId, 100);
      expect(localScreen.animeTitle, '番剧');
      expect(localScreen.episodeNumber, 3);
      expect(localScreen.localOnly, isTrue);

      final online = watch.builder!(
        context,
        stateWith(const PlayerLaunchInfo(animeTitle: '番剧', episodeNumber: 3)),
      );
      expect((online as PlayerScreen).localOnly, isFalse);

      final noExtra = watch.builder!(context, stateWith(null));
      expect((noExtra as PlayerScreen).localOnly, isFalse);
      expect(noExtra.animeTitle, isNull);
    });
  });
}

Future<void> _settle(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

/// 可切换登录状态的认证替身（模拟会话失效）。
class _MutableAuthNotifier extends FixedAuthNotifier {
  _MutableAuthNotifier(super.fixed);

  void set(AuthState next) => state = next;
}

/// 空下载目录替身：恢复已完成、无任何条目，不创建引擎、不扫盘。
class _EmptyDownloads extends DownloadNotifier {
  final Future<void> _done = Future<void>.value();

  @override
  Map<DownloadKey, DownloadTaskState> build() => const {};

  @override
  Future<void> get ready => _done;

  @override
  List<DownloadEntry> entriesFor(String serverUrl) => const [];

  @override
  String? localFilePath(String serverUrl, int episodeId) => null;

  @override
  List<Episode> localEpisodes(String serverUrl, int animeId) => const [];
}
