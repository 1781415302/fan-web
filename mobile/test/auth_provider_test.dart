import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/api/auth_api.dart';
import 'package:fan_web/models/session_stamp.dart';
import 'package:fan_web/models/user.dart';
import 'package:fan_web/providers/anime_provider.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/services/progress_outbox.dart';

import 'library_test_fakes.dart';

void main() {
  const serverUrl = 'http://192.168.1.10:8080';
  const token = 'saved-token';
  const snapshot = User(
    id: 7,
    username: 'tester',
    isAdmin: false,
    createdAt: '2026-08-01T00:00:00Z',
  );

  late SharedPreferences preferences;
  late ApiClient apiClient;
  late _StubAuthApi authApi;
  late ProviderContainer container;
  late _RecordingOutbox recordingOutbox;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      fanWebServerUrlKey: serverUrl,
      fanWebTokenKey: token,
      fanWebUserSnapshotKey: jsonEncode(snapshot.toJson()),
    });
    preferences = await SharedPreferences.getInstance();
    apiClient = ApiClient();
    authApi = _StubAuthApi(apiClient)..currentUser = snapshot;
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        apiClientProvider.overrideWithValue(apiClient),
        authApiProvider.overrideWithValue(authApi),
        progressOutboxProvider.overrideWith((ref) {
          recordingOutbox = _RecordingOutbox(ref);
          return recordingOutbox;
        }),
      ],
    );
    container.read(progressOutboxProvider);
  });

  tearDown(() {
    container.dispose();
    apiClient.dispose();
  });

  Future<AuthState> restoreWith(Object error) async {
    authApi.currentUserError = error;
    final notifier = container.read(authProvider.notifier);
    await notifier.init();
    return container.read(authProvider);
  }

  void expectDegradedSession(AuthState state) {
    expect(state.status, AuthStatus.authenticated);
    expect(state.isSessionDegraded, isTrue);
    expect(state.token, token);
    expect(state.user?.id, snapshot.id);
    expect(preferences.getString(fanWebTokenKey), token);
  }

  group('AuthNotifier.restoreSession', () {
    test(
      'connection timeout preserves token and enters degraded state',
      () async {
        final state = await restoreWith(
          _dioError(DioExceptionType.connectionTimeout),
        );

        expectDegradedSession(state);
      },
    );

    test(
      'connection failure preserves token and enters degraded state',
      () async {
        final state = await restoreWith(
          _dioError(DioExceptionType.connectionError),
        );

        expectDegradedSession(state);
      },
    );

    test('HTTP 500 preserves token and enters degraded state', () async {
      final state = await restoreWith(
        _dioError(DioExceptionType.badResponse, statusCode: 500),
      );

      expectDegradedSession(state);
    });

    test('non-authentication business error preserves token', () async {
      final state = await restoreWith(const ApiException(9999, '服务器响应格式错误'));

      expectDegradedSession(state);
    });

    test('HTTP 401 clears token', () async {
      final state = await restoreWith(
        _dioError(DioExceptionType.badResponse, statusCode: 401),
      );

      expect(state.status, AuthStatus.unauthenticated);
      expect(state.serverUrl, serverUrl);
      expect(preferences.getString(fanWebTokenKey), isNull);
    });

    test('business code 2001 clears token', () async {
      final state = await restoreWith(const ApiException(2001, '登录状态已失效'));

      expect(state.status, AuthStatus.unauthenticated);
      expect(state.serverUrl, serverUrl);
      expect(preferences.getString(fanWebTokenKey), isNull);
    });
  });

  test(
    'degraded session returns to authenticated after retry succeeds',
    () async {
      final notifier = container.read(authProvider.notifier);
      authApi.currentUserError = _dioError(DioExceptionType.connectionError);
      await notifier.init();
      expectDegradedSession(container.read(authProvider));

      authApi.currentUserError = null;
      await notifier.retrySession();
      await Future<void>.delayed(Duration.zero);

      final state = container.read(authProvider);
      expect(state.status, AuthStatus.authenticated);
      expect(state.isSessionDegraded, isFalse);
      expect(state.user?.id, snapshot.id);
    },
  );

  test('unauthorized retry clears a degraded session', () async {
    final notifier = container.read(authProvider.notifier);
    authApi.currentUserError = _dioError(DioExceptionType.connectionError);
    await notifier.init();

    authApi.currentUserError = const ApiException(2001, '登录状态已失效');
    await notifier.retrySession();

    expect(container.read(authProvider).status, AuthStatus.unauthenticated);
    expect(preferences.getString(fanWebTokenKey), isNull);
  });

  test('successful restoreSession syncs outbox', () async {
    final notifier = container.read(authProvider.notifier);
    await notifier.init();
    await Future<void>.delayed(Duration.zero);
    expect(container.read(authProvider).isSessionDegraded, isFalse);
    expect(recordingOutbox.syncCalls, 1);
  });

  test('degraded restoreSession does not sync outbox', () async {
    await restoreWith(_dioError(DioExceptionType.connectionTimeout));
    await Future<void>.delayed(Duration.zero);
    expect(recordingOutbox.syncCalls, 0);
  });

  test('login syncs outbox', () async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    container.dispose();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        apiClientProvider.overrideWithValue(apiClient),
        authApiProvider.overrideWithValue(authApi),
        progressOutboxProvider.overrideWith((ref) {
          recordingOutbox = _RecordingOutbox(ref);
          return recordingOutbox;
        }),
      ],
    );
    final notifier = container.read(authProvider.notifier);
    await notifier.login(serverUrl, 'tester', 'secret');
    await Future<void>.delayed(Duration.zero);
    expect(recordingOutbox.syncCalls, 1);
  });

  test('logout clears user data and outbox but preserves server URL', () async {
    final notifier = container.read(authProvider.notifier);
    await notifier.init();
    final outbox = container.read(progressOutboxProvider);
    await outbox.save(
      const PendingProgress(
        serverUrl: serverUrl,
        userId: 7,
        episodeId: 11,
        position: 120,
        watched: false,
        updatedAt: '2026-08-07T12:00:00Z',
      ),
    );

    await notifier.logout();

    expect(container.read(authProvider).status, AuthStatus.unauthenticated);
    expect(preferences.getString(fanWebServerUrlKey), serverUrl);
    expect(preferences.getString(fanWebTokenKey), isNull);
    expect(preferences.getString(fanWebUserSnapshotKey), isNull);
    expect(await outbox.getPending(serverUrl, snapshot.id), isEmpty);
  });

  group('FWM AuthNotifier 会话代次与读写屏障', () {
    const serverB = 'http://192.168.1.20:8080';
    const user8 = User(
      id: 8,
      username: 'user8',
      isAdmin: false,
      createdAt: '2026-08-02T00:00:00Z',
    );
    late _GatedAuthApi gated;
    late ProviderContainer scoped;
    late _RecordingOutbox scopedOutbox;

    ProviderContainer buildScoped(SharedPreferences prefs) {
      gated = _GatedAuthApi(apiClient)
        ..meUser = snapshot
        ..accounts['tester'] = const LoginResponse(
          token: 'token-7b',
          expiresAt: '2026-08-18T00:00:00Z',
          user: snapshot,
        )
        ..accounts['user8'] = const LoginResponse(
          token: 'token-8',
          expiresAt: '2026-08-18T00:00:00Z',
          user: user8,
        );
      final created = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          apiClientProvider.overrideWithValue(apiClient),
          authApiProvider.overrideWithValue(gated),
          animeApiProvider.overrideWithValue(FakeAnimeApi()),
          progressOutboxProvider.overrideWith((ref) {
            scopedOutbox = _RecordingOutbox(ref);
            return scopedOutbox;
          }),
        ],
      );
      created.read(progressOutboxProvider);
      addTearDown(created.dispose);
      return created;
    }

    setUp(() {
      scoped = buildScoped(preferences);
    });

    AuthNotifier notifierOf() => scoped.read(authProvider.notifier);
    AuthState stateOf() => scoped.read(authProvider);

    Future<void> waitUntil(bool Function() condition) async {
      for (var i = 0; i < 50 && !condition(); i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(condition(), isTrue);
    }

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    Future<void> enterDegraded() async {
      gated.meError = _dioError(DioExceptionType.connectionError);
      await notifierOf().init();
      gated.meError = null;
      expect(stateOf().isSessionDegraded, isTrue);
    }

    void expectUser8Session() {
      final state = stateOf();
      expect(state.status, AuthStatus.authenticated);
      expect(state.user?.id, 8);
      expect(state.token, 'token-8');
      expect(state.isSessionDegraded, isFalse);
      expect(preferences.getString(fanWebTokenKey), 'token-8');
      final storedUser = jsonDecode(
        preferences.getString(fanWebUserSnapshotKey)!,
      );
      expect((storedUser as Map)['id'], 8);
      expect(apiClient.matchesSession(state.stamp!), isTrue);
    }

    test('stamp 仅 authenticated 且字段合法时返回，降级有效；ownsSession 逐项核对', () {
      const valid = AuthState.authenticated(
        user: snapshot,
        token: token,
        serverUrl: serverUrl,
        generation: 5,
      );
      expect(
        valid.stamp,
        const SessionStamp(
          serverUrl: serverUrl,
          userId: 7,
          token: token,
          generation: 5,
        ),
      );
      expect(valid.stamp.toString(), isNot(contains(token)));
      expect(
        const AuthState.authenticated(
          user: snapshot,
          token: token,
          serverUrl: serverUrl,
          isSessionDegraded: true,
        ).stamp,
        isNotNull,
      );
      expect(const AuthState.initial().stamp, isNull);
      expect(const AuthState.initial().generation, 0);
      expect(
        const AuthState.unauthenticated(serverUrl: serverUrl).stamp,
        isNull,
      );
      expect(
        const AuthState.authenticated(
          user: snapshot,
          token: '',
          serverUrl: serverUrl,
        ).stamp,
        isNull,
      );
      expect(
        const AuthState.authenticated(
          user: User(id: 0, username: 'x', isAdmin: false, createdAt: ''),
          token: token,
          serverUrl: serverUrl,
        ).stamp,
        isNull,
      );
      expect(
        const AuthState.authenticated(
          user: snapshot,
          token: token,
          serverUrl: '$serverUrl/',
        ).stamp,
        isNull,
      );
      expect(valid.copyWith(generation: 6).generation, 6);

      final stamp = valid.stamp!;
      expect(ownsSession(valid, stamp), isTrue);
      expect(ownsSession(valid.copyWith(generation: 6), stamp), isFalse);
      expect(ownsSession(valid.copyWith(token: 'other'), stamp), isFalse);
      expect(ownsSession(valid.copyWith(serverUrl: serverB), stamp), isFalse);
      expect(ownsSession(valid.copyWith(user: user8), stamp), isFalse);
      expect(
        ownsSession(const AuthState.unauthenticated(generation: 5), stamp),
        isFalse,
      );
    });

    test('代次单调递增：initial 为 0，init 与 login 各自递增', () async {
      expect(stateOf().generation, 0);
      await notifierOf().init();
      final restored = stateOf().generation;
      expect(restored, greaterThan(0));
      await notifierOf().login(serverUrl, 'user8', 'secret');
      expect(stateOf().generation, greaterThan(restored));
      expectUser8Session();
    });

    Future<void> restoreCrossedByLogin(
      void Function(Completer<User>) finish,
    ) async {
      gated.gateMe = true;
      final restoring = notifierOf().init();
      await waitUntil(() => gated.meGates.length == 1);
      gated.gateMe = false;

      await notifierOf().login(serverUrl, 'user8', 'secret');
      expectUser8Session();
      final generation = stateOf().generation;

      finish(gated.meGates.single);
      await restoring;
      await settle();

      expectUser8Session();
      expect(stateOf().generation, generation);
      expect(scopedOutbox.syncs, [(serverUrl, 8, 'token-8')]);
    }

    test('用户7恢复中切到用户8：迟到的成功不覆盖新会话', () async {
      await restoreCrossedByLogin((gate) => gate.complete(snapshot));
    });

    test('用户7恢复中切到用户8：迟到的 HTTP 401 不清新登录', () async {
      await restoreCrossedByLogin(
        (gate) => gate.completeError(
          _dioError(DioExceptionType.badResponse, statusCode: 401),
        ),
      );
    });

    test('用户7恢复中切到用户8：迟到的业务 2001 不清新登录', () async {
      await restoreCrossedByLogin(
        (gate) => gate.completeError(const ApiException(2001, '登录状态已失效')),
      );
    });

    test('用户7恢复中切到用户8：迟到的网络失败不改成降级', () async {
      await restoreCrossedByLogin(
        (gate) =>
            gate.completeError(_dioError(DioExceptionType.connectionError)),
      );
    });

    test('换服务器：旧服务器的恢复迟到成功不改回旧服', () async {
      gated.gateMe = true;
      final restoring = notifierOf().init();
      await waitUntil(() => gated.meGates.length == 1);
      gated.gateMe = false;

      await notifierOf().login('$serverB/', 'tester', 'secret');
      gated.meGates.single.complete(snapshot);
      await restoring;
      await settle();

      final state = stateOf();
      expect(state.serverUrl, serverB);
      expect(state.token, 'token-7b');
      expect(apiClient.baseUrl, '$serverB/api/');
      expect(preferences.getString(fanWebServerUrlKey), serverB);
      expect(preferences.getString(fanWebTokenKey), 'token-7b');
      expect(scopedOutbox.syncs, [(serverB, 7, 'token-7b')]);
    });

    for (final lateError in <Object?>[
      null,
      const ApiException(2001, '登录状态已失效'),
    ]) {
      test(
        '同人重登：旧 retrySession 迟到${lateError == null ? '成功' : ' 2001'}不改新会话',
        () async {
          await enterDegraded();
          gated.gateMe = true;
          final retrying = notifierOf().retrySession();
          await waitUntil(() => gated.meGates.length == 1);
          gated.gateMe = false;

          await notifierOf().logout();
          await notifierOf().login(serverUrl, 'tester', 'secret');
          final relogged = stateOf();
          expect(relogged.token, 'token-7b');

          if (lateError == null) {
            gated.meGates.single.complete(snapshot);
          } else {
            gated.meGates.single.completeError(lateError);
          }
          await retrying;
          await settle();

          final state = stateOf();
          expect(state.status, AuthStatus.authenticated);
          expect(state.token, 'token-7b');
          expect(state.generation, relogged.generation);
          expect(state.isSessionDegraded, isFalse);
          expect(preferences.getString(fanWebTokenKey), 'token-7b');
          expect(apiClient.matchesSession(state.stamp!), isTrue);
          expect(scopedOutbox.syncs, [(serverUrl, 7, 'token-7b')]);
        },
      );
    }

    test('先退出再登录的读写屏障：旧登出迟到不清新凭据与新票据', () async {
      await notifierOf().init();
      await settle();
      scopedOutbox.syncs.clear();
      await scopedOutbox.save(
        const PendingProgress(
          serverUrl: serverUrl,
          userId: 7,
          episodeId: 11,
          position: 120,
          watched: false,
          updatedAt: '2026-08-07T12:00:00Z',
        ),
      );

      gated.logoutGate = Completer<void>();
      final loggingOut = notifierOf().logout();
      // 登出意图同步生效：旧会话立即失去 stamp。
      expect(stateOf().status, AuthStatus.unauthenticated);
      expect(stateOf().stamp, isNull);

      await notifierOf().login(serverUrl, 'user8', 'secret');
      expectUser8Session();

      gated.logoutGate!.completeError(
        _dioError(DioExceptionType.connectionError),
      );
      await loggingOut;
      await settle();

      expectUser8Session();
      expect(preferences.getString(fanWebServerUrlKey), serverUrl);
      expect(await scopedOutbox.getPending(serverUrl, 7), isEmpty);
      expect(gated.logoutCalls, 1);
    });

    test('主动退出按捕获的原身份清除列表缓存，网络失败不回退', () async {
      await notifierOf().init();
      await settle();
      final encoded = base64Url.encode(utf8.encode(serverUrl));
      final oldKey = 'anime_list_cache_v2_${encoded}_7';
      final anonymousKey = 'anime_list_cache_v2_${encoded}_0';
      await preferences.setString(oldKey, '{}');
      await preferences.setString(anonymousKey, '{}');

      gated.logoutGate = Completer<void>()
        ..completeError(_dioError(DioExceptionType.connectionTimeout));
      await notifierOf().logout();

      expect(preferences.getString(oldKey), isNull);
      expect(preferences.getString(anonymousKey), '{}');
      expect(stateOf().status, AuthStatus.unauthenticated);
      expect(preferences.getString(fanWebTokenKey), isNull);
      expect(preferences.getString(fanWebUserSnapshotKey), isNull);
      expect(
        apiClient.matchesSession(
          const SessionStamp(
            serverUrl: serverUrl,
            userId: 7,
            token: token,
            generation: 0,
          ),
        ),
        isFalse,
      );
    });

    test('retrySession 返回的用户与降级快照不一致：视作原身份失效', () async {
      await enterDegraded();
      gated.meUser = user8;
      await notifierOf().retrySession();

      expect(stateOf().status, AuthStatus.unauthenticated);
      expect(stateOf().serverUrl, serverUrl);
      expect(preferences.getString(fanWebTokenKey), isNull);
      expect(scopedOutbox.syncs, isEmpty);
    });

    test('retrySession 同一 stamp 并发合并为一次请求，成功后只补报一次', () async {
      await enterDegraded();
      gated.gateMe = true;
      final first = notifierOf().retrySession();
      final second = notifierOf().retrySession();
      await waitUntil(() => gated.meGates.isNotEmpty);
      await settle();
      expect(gated.meGates, hasLength(1));
      gated.meGates.single.complete(snapshot);
      await Future.wait([first, second]);
      await settle();

      expect(stateOf().isSessionDegraded, isFalse);
      expect(scopedOutbox.syncs, [(serverUrl, 7, token)]);
    });

    test('自动失效保留 outbox 与快照，但无 token 不能凭快照进入', () async {
      await notifierOf().init();
      await scopedOutbox.save(
        const PendingProgress(
          serverUrl: serverUrl,
          userId: 7,
          episodeId: 12,
          position: 30,
          watched: false,
          updatedAt: '2026-08-07T12:00:00Z',
        ),
      );
      final before = stateOf().generation;
      apiClient.onUnauthorized!.call();
      expect(stateOf().status, AuthStatus.unauthenticated);
      expect(stateOf().generation, greaterThan(before));
      await settle();

      expect(preferences.getString(fanWebTokenKey), isNull);
      expect(preferences.getString(fanWebUserSnapshotKey), isNotNull);
      expect(await scopedOutbox.getPending(serverUrl, 7), hasLength(1));

      scoped.dispose();
      scoped = buildScoped(preferences);
      await notifierOf().init();
      expect(stateOf().status, AuthStatus.unauthenticated);
    });

    test('登录落盘失败保持未登录并抛错', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingPreferences(
        await SharedPreferences.getInstance(),
        failingKey: fanWebTokenKey,
      );
      scoped = buildScoped(failing);
      await expectLater(
        notifierOf().login(serverUrl, 'user8', 'secret'),
        throwsA(isA<ApiException>()),
      );
      expect(stateOf().status, AuthStatus.unauthenticated);
      expect(stateOf().stamp, isNull);
      expect(failing.getString(fanWebTokenKey), isNull);
      expect(scopedOutbox.syncs, isEmpty);
    });

    test('旧登录迟到失败不抛新页面错误，也不覆盖新登录', () async {
      gated.gateLogin = true;
      final stale = notifierOf().login(serverUrl, 'tester', 'secret');
      await waitUntil(() => gated.loginGates.length == 1);
      gated.gateLogin = false;

      await notifierOf().login(serverUrl, 'user8', 'secret');
      gated.loginGates.single.completeError(
        const ApiException(2003, '用户名或密码错误'),
      );
      await stale;
      expectUser8Session();
    });

    group('R22-3 主动登出后立即登录新身份：原身份持久化凭据必须清除', () {
      // 登录 A，并让登出请求挂起在途。
      Future<void> loginAWithPendingLogout() async {
        await notifierOf().init();
        await settle();
        expect(stateOf().user?.id, 7);
        expect(preferences.getString(fanWebTokenKey), token);
        gated.logoutGate = Completer<void>();
      }

      // 登出 A 后、其持久化清理执行前（同一同步段内）立即登录 B。
      (Future<void>, Future<void>) logoutAThenLoginB(
        String server,
        String username,
        String password,
      ) {
        final loggingOut = notifierOf().logout();
        final loggingIn = notifierOf().login(server, username, password);
        // 登出清理已入链但尚未执行，持久化凭据仍是 A。
        expect(preferences.getString(fanWebTokenKey), token);
        return (loggingOut, loggingIn);
      }

      Future<void> finishLogout(Future<void> loggingOut) async {
        gated.logoutGate!.complete();
        await loggingOut;
        await settle();
      }

      // 模拟 App 重启：新容器重新 init，me 接口仍认 A 的旧票据。
      Future<void> reinit({required User me}) async {
        scoped.dispose();
        scoped = buildScoped(preferences);
        gated.meUser = me;
        await notifierOf().init();
        await settle();
      }

      void expectAGone() {
        expect(preferences.getString(fanWebTokenKey), isNull);
        expect(preferences.getString(fanWebUserSnapshotKey), isNull);
      }

      test('R22-3 新登录健康检查失败：重启后不恢复 A', () async {
        await loginAWithPendingLogout();
        gated.healthGate = Completer<bool>()..complete(false);
        final (loggingOut, loggingIn) = logoutAThenLoginB(
          serverB,
          'user8',
          'secret',
        );
        await expectLater(loggingIn, throwsA(isA<ApiException>()));
        await finishLogout(loggingOut);
        expect(stateOf().status, AuthStatus.unauthenticated);
        expectAGone();

        await reinit(me: snapshot);
        expect(stateOf().status, AuthStatus.unauthenticated);
        expect(stateOf().stamp, isNull);
      });

      test('R22-3 新登录认证失败（密码错误）：重启后不恢复 A', () async {
        await loginAWithPendingLogout();
        gated.gateLogin = true;
        final (loggingOut, loggingIn) = logoutAThenLoginB(
          serverUrl,
          'user8',
          'wrong',
        );
        await waitUntil(() => gated.loginGates.length == 1);
        gated.loginGates.single.completeError(
          const ApiException(2003, '用户名或密码错误'),
        );
        await expectLater(loggingIn, throwsA(isA<ApiException>()));
        await finishLogout(loggingOut);
        expectAGone();

        await reinit(me: snapshot);
        expect(stateOf().status, AuthStatus.unauthenticated);
        expect(stateOf().stamp, isNull);
      });

      test('R22-3 新登录 HTTP 401：重启后不恢复 A', () async {
        await loginAWithPendingLogout();
        gated.gateLogin = true;
        final (loggingOut, loggingIn) = logoutAThenLoginB(
          serverUrl,
          'user8',
          'secret',
        );
        await waitUntil(() => gated.loginGates.length == 1);
        gated.loginGates.single.completeError(
          _dioError(DioExceptionType.badResponse, statusCode: 401),
        );
        await expectLater(loggingIn, throwsA(isA<DioException>()));
        await finishLogout(loggingOut);
        expectAGone();

        await reinit(me: snapshot);
        expect(stateOf().status, AuthStatus.unauthenticated);
        expect(stateOf().stamp, isNull);
      });

      test('R22-3 新登录成功：B 凭据保留，重启恢复 B 而非 A', () async {
        await loginAWithPendingLogout();
        final (loggingOut, loggingIn) = logoutAThenLoginB(
          serverUrl,
          'user8',
          'secret',
        );
        await loggingIn;
        expectUser8Session();
        await finishLogout(loggingOut);
        expectUser8Session();

        await reinit(me: user8);
        final state = stateOf();
        expect(state.status, AuthStatus.authenticated);
        expect(state.user?.id, 8);
        expect(state.token, 'token-8');
        expect(state.isSessionDegraded, isFalse);
        expect(preferences.getString(fanWebTokenKey), 'token-8');
      });
    });

    test('健康检查期间意图已变：旧登录不再发送登录请求', () async {
      gated.healthGate = Completer<bool>();
      final staleHealth = gated.healthGate!;
      final stale = notifierOf().login(serverB, 'tester', 'secret');
      await settle();

      await notifierOf().login(serverUrl, 'user8', 'secret');
      staleHealth.complete(true);
      await stale;

      expect(gated.loginCalls, ['user8']);
      expectUser8Session();
      expect(apiClient.baseUrl, '$serverUrl/api/');
    });
  });
}

DioException _dioError(
  DioExceptionType type, {
  int? statusCode,
  Object? error,
}) {
  final request = RequestOptions(path: 'auth/me');
  return DioException(
    requestOptions: request,
    response: statusCode == null
        ? null
        : Response<dynamic>(requestOptions: request, statusCode: statusCode),
    type: type,
    error: error,
  );
}

class _StubAuthApi extends AuthApi {
  _StubAuthApi(super.client);

  late User currentUser;
  Object? currentUserError;

  @override
  Future<User> getCurrentUser() async {
    final error = currentUserError;
    if (error != null) {
      throw error;
    }
    return currentUser;
  }

  @override
  Future<bool> checkHealth(String serverUrl) async => true;

  @override
  Future<LoginResponse> login(String username, String password) async {
    return LoginResponse(
      token: 'login-token',
      expiresAt: '2026-08-18T00:00:00Z',
      user: currentUser,
    );
  }

  @override
  Future<void> logout() async {}
}

class _RecordingOutbox extends ProgressOutbox {
  _RecordingOutbox(super.ref);

  int syncCalls = 0;
  final List<(String, int, String)> syncs = <(String, int, String)>[];

  @override
  Future<void> syncAll(String serverUrl, int userId, String token) async {
    syncCalls++;
    syncs.add((serverUrl, userId, token));
  }
}

// 可逐次挂起的 AuthApi 替身：模拟请求在途期间会话切换。不跳过任何生产守卫。
class _GatedAuthApi extends AuthApi {
  _GatedAuthApi(super.client);

  User? meUser;
  Object? meError;
  bool gateMe = false;
  final List<Completer<User>> meGates = <Completer<User>>[];

  final Map<String, LoginResponse> accounts = <String, LoginResponse>{};
  final List<String> loginCalls = <String>[];
  bool gateLogin = false;
  final List<Completer<void>> loginGates = <Completer<void>>[];

  Completer<bool>? healthGate;
  Completer<void>? logoutGate;
  int logoutCalls = 0;

  @override
  Future<User> getCurrentUser() async {
    if (gateMe) {
      final gate = Completer<User>();
      meGates.add(gate);
      return gate.future;
    }
    final error = meError;
    if (error != null) {
      throw error;
    }
    return meUser!;
  }

  @override
  Future<bool> checkHealth(String serverUrl) async {
    final gate = healthGate;
    healthGate = null;
    return gate == null ? true : gate.future;
  }

  @override
  Future<LoginResponse> login(String username, String password) async {
    loginCalls.add(username);
    if (gateLogin) {
      final gate = Completer<void>();
      loginGates.add(gate);
      await gate.future;
    }
    return accounts[username]!;
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    final gate = logoutGate;
    if (gate != null) {
      await gate.future;
    }
  }
}

// 指定键的 setString 返回 false，模拟存储拒绝写入。
class _FailingPreferences implements SharedPreferences {
  _FailingPreferences(this._inner, {required this.failingKey});

  final SharedPreferences _inner;
  final String failingKey;

  @override
  String? getString(String key) => _inner.getString(key);

  @override
  Future<bool> setString(String key, String value) async {
    if (key == failingKey) {
      return false;
    }
    return _inner.setString(key, value);
  }

  @override
  Future<bool> remove(String key) => _inner.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
