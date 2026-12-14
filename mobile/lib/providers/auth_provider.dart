import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart';
import '../api/auth_api.dart';
import '../models/session_stamp.dart';
import '../models/user.dart';
import '../services/progress_outbox.dart';
import 'anime_provider.dart';

// 安全提示(P3):以下 Token 与用户快照以明文写入 SharedPreferences(默认非加密存储)。
// 风险:root/备份/同设备其它有存储权限的应用可读到长期 Token 并冒用账号。
// 完整迁移到 flutter_secure_storage 需改动同步读取路径(如降级会话),此处暂仅标注风险;
// 登出/失效时已立即清除(见 _clearStoredToken / _clearUserSnapshot 各调用点)。
const fanWebTokenKey = 'fan_web_token';
const fanWebServerUrlKey = 'fan_web_server_url';
const fanWebUserSnapshotKey = 'fan_web_user_snapshot';

enum AuthStatus { initial, authenticated, unauthenticated }

class AuthState {
  const AuthState({
    required this.status,
    this.user,
    this.token,
    this.serverUrl,
    this.isSessionDegraded = false,
    this.generation = 0,
  });

  const AuthState.initial() : this(status: AuthStatus.initial);

  const AuthState.authenticated({
    required User user,
    required String token,
    required String serverUrl,
    bool isSessionDegraded = false,
    int generation = 0,
  }) : this(
         status: AuthStatus.authenticated,
         user: user,
         token: token,
         serverUrl: serverUrl,
         isSessionDegraded: isSessionDegraded,
         generation: generation,
       );

  const AuthState.unauthenticated({String? serverUrl, int generation = 0})
    : this(
        status: AuthStatus.unauthenticated,
        serverUrl: serverUrl,
        generation: generation,
      );

  final AuthStatus status;
  final User? user;
  final String? token;
  final String? serverUrl;
  final bool isSessionDegraded;

  /// 会话代次（契约 4.8）：由 AuthNotifier 单调递增，仅内存，不持久化；initial 固定 0。
  final int generation;

  /// 当前会话快照（契约 4.8）：仅 authenticated 且字段合法才返回，降级登录有效。
  SessionStamp? get stamp {
    final currentUser = user;
    final currentToken = token;
    final currentServerUrl = serverUrl;
    if (status != AuthStatus.authenticated ||
        currentUser == null ||
        currentUser.id <= 0 ||
        currentToken == null ||
        currentToken.isEmpty ||
        currentServerUrl == null ||
        currentServerUrl.isEmpty ||
        currentServerUrl.endsWith('/') ||
        generation < 0) {
      return null;
    }
    return SessionStamp(
      serverUrl: currentServerUrl,
      userId: currentUser.id,
      token: currentToken,
      generation: generation,
    );
  }

  AuthState copyWith({
    AuthStatus? status,
    User? user,
    String? token,
    String? serverUrl,
    bool? isSessionDegraded,
    int? generation,
  }) {
    return AuthState(
      status: status ?? this.status,
      user: user ?? this.user,
      token: token ?? this.token,
      serverUrl: serverUrl ?? this.serverUrl,
      isSessionDegraded: isSessionDegraded ?? this.isSessionDegraded,
      generation: generation ?? this.generation,
    );
  }
}

/// 逐项核对 state 当前会话是否仍为 stamp 所属会话（契约 4.8）。
bool ownsSession(AuthState state, SessionStamp stamp) {
  final current = state.stamp;
  return current != null &&
      current.serverUrl == stamp.serverUrl &&
      current.userId == stamp.userId &&
      current.token == stamp.token &&
      current.generation == stamp.generation;
}

final apiClientProvider = Provider<ApiClient>((ref) {
  final client = ApiClient();
  ref.onDispose(client.dispose);
  return client;
});

final authApiProvider = Provider<AuthApi>((ref) {
  return AuthApi(ref.watch(apiClientProvider));
});

final sharedPreferencesProvider = Provider<SharedPreferences>((ref) {
  throw StateError('SharedPreferences 未注入');
});

final authProvider = NotifierProvider<AuthNotifier, AuthState>(
  AuthNotifier.new,
);

class AuthNotifier extends Notifier<AuthState> {
  late final ApiClient _apiClient;
  late final AuthApi _authApi;
  late final SharedPreferences _preferences;
  Future<void>? _initFuture;
  int _initGeneration = -1;

  /// 会话代次（契约 4.8）：实例持有、单调递增。init、login、logout、onUnauthorized
  /// 在入口同步递增以作废旧操作；旧操作每个 await 后核对，不一致即放弃写入。
  int _generation = 0;

  /// 身份接管纪元：仅 init、login 递增。登出/失效的存储清理入链后据此复核，
  /// 期间已有新身份接管时放弃清理，避免等待中的旧清理清掉新值。
  int _ownerEpoch = 0;

  /// 登录凭据、快照写入与失效清理的唯一串行链；链内不等待 HTTP。
  Future<void> _storageChain = Future<void>.value();

  /// retrySession 按原 stamp 合并在途请求。
  Future<void>? _retryFuture;
  SessionStamp? _retryStamp;

  @override
  AuthState build() {
    _apiClient = ref.watch(apiClientProvider);
    _authApi = ref.watch(authApiProvider);
    _preferences = ref.watch(sharedPreferencesProvider);
    _apiClient.onUnauthorized = onUnauthorized;
    return const AuthState.initial();
  }

  Future<void> init() async {
    final running = _initFuture;
    if (running != null && _initGeneration == _generation) {
      return running;
    }

    final generation = ++_generation;
    _ownerEpoch++;
    final future = _restoreSession(generation);
    _initFuture = future;
    _initGeneration = generation;
    try {
      await future;
    } finally {
      if (identical(_initFuture, future)) {
        _initFuture = null;
      }
    }
  }

  Future<void> _restoreSession(int generation) async {
    final stored = await _enqueueStorage(
      () async => (
        serverUrl: _preferences.getString(fanWebServerUrlKey),
        token: _preferences.getString(fanWebTokenKey),
      ),
    );
    if (!_isCurrent(generation)) {
      return;
    }
    final storedServerUrl = stored.serverUrl;
    final storedToken = stored.token;

    if (storedServerUrl == null ||
        storedServerUrl.isEmpty ||
        storedToken == null ||
        storedToken.isEmpty) {
      _apiClient.setToken(null);
      state = AuthState.unauthenticated(
        serverUrl: storedServerUrl,
        generation: generation,
      );
      return;
    }

    final String serverUrl;
    try {
      serverUrl = ApiClient.normalizeServerUrl(storedServerUrl);
    } on FormatException {
      _apiClient.setToken(null);
      state = AuthState.unauthenticated(
        serverUrl: storedServerUrl,
        generation: generation,
      );
      return;
    }

    _apiClient.configure(serverUrl);
    _apiClient.setToken(storedToken);
    final User user;
    try {
      user = await _authApi.getCurrentUser();
    } catch (error) {
      // 迟到的旧恢复结果（成功、401/2001 或网络失败）都无权改动新会话。
      if (!_isCurrent(generation) || !_clientHolds(serverUrl, storedToken)) {
        return;
      }
      if (_isUnauthorizedError(error)) {
        await _expireSession(serverUrl);
      } else {
        // 降级会话同样使用规范化后的 serverUrl,与 _apiClient 配置及 outbox 键保持一致(P2)。
        await _enterDegradedSession(
          generation: generation,
          serverUrl: serverUrl,
          token: storedToken,
        );
      }
      return;
    }

    final restored = SessionStamp(
      serverUrl: serverUrl,
      userId: user.id,
      token: storedToken,
      generation: generation,
    );
    bool owns() =>
        _isCurrent(generation) &&
        user.id > 0 &&
        _apiClient.matchesSession(restored);
    if (!owns()) {
      return;
    }
    await _saveUserSnapshot(user, owns);
    if (!owns()) {
      return;
    }
    state = AuthState.authenticated(
      user: user,
      token: storedToken,
      serverUrl: serverUrl,
      generation: generation,
    );
    _syncOutbox(state.stamp);
  }

  /// 尝试恢复会话（从降级状态回到正常）。网络恢复后调用。
  /// 只捕获原 stamp，不递增代次；同一 stamp 的在途恢复合并为一次请求。
  Future<void> retrySession() {
    final stamp = state.stamp;
    if (stamp == null || !state.isSessionDegraded) {
      return Future<void>.value();
    }
    final running = _retryFuture;
    if (running != null && _retryStamp == stamp) {
      return running;
    }

    final future = _retrySession(stamp);
    _retryFuture = future;
    _retryStamp = stamp;
    return future.whenComplete(() {
      if (identical(_retryFuture, future)) {
        _retryFuture = null;
        _retryStamp = null;
      }
    });
  }

  Future<void> _retrySession(SessionStamp stamp) async {
    bool owns() =>
        ref.mounted &&
        ownsSession(state, stamp) &&
        _apiClient.matchesSession(stamp);
    final User user;
    try {
      user = await _authApi.getCurrentUser();
    } catch (error) {
      if (!owns()) {
        return;
      }
      if (_isUnauthorizedError(error)) {
        await _expireSession(stamp.serverUrl);
      }
      // 非认证错误保留 token 和降级状态，等待下次恢复。
      return;
    }

    if (!owns()) {
      return;
    }
    if (user.id != stamp.userId) {
      // 票据返回的用户与降级快照不一致：视作原身份失效。
      await _expireSession(stamp.serverUrl);
      return;
    }
    await _saveUserSnapshot(user, owns);
    if (!owns()) {
      return;
    }
    state = state.copyWith(user: user, isSessionDegraded: false);
    // 会话恢复成功后由 AuthNotifier 补报一次 outbox
    _syncOutbox(state.stamp);
  }

  Future<void> login(String serverUrl, String username, String password) async {
    final normalizedServerUrl = ApiClient.normalizeServerUrl(serverUrl);
    final generation = ++_generation;
    _ownerEpoch++;
    _apiClient.configure(normalizedServerUrl);
    _apiClient.setToken(null);
    if (ref.mounted) {
      state = AuthState.unauthenticated(
        serverUrl: state.serverUrl,
        generation: generation,
      );
    }

    // 健康检查走独立的无鉴权 Dio，不经已登录的 ApiClient。
    final reachable = await _authApi.checkHealth(normalizedServerUrl);
    if (!_isCurrent(generation)) {
      return;
    }
    if (!reachable) {
      throw const ApiException(-1, '无法连接服务器');
    }
    // 配置登录服务器后核对仍是同次意图才发登录。
    if (_apiClient.baseUrl != '$normalizedServerUrl/api/') {
      return;
    }

    final LoginResponse result;
    try {
      result = await _authApi.login(username.trim(), password);
    } catch (_) {
      // 过时的登录失败不触发新页面错误。
      if (!_isCurrent(generation)) {
        return;
      }
      rethrow;
    }
    if (!_isCurrent(generation)) {
      return;
    }

    // 换账号先移除旧 token，再写服务器与用户快照，最后写 token；入链再验归属。
    final saved = await _enqueueStorage<bool?>(() async {
      if (!_isCurrent(generation)) {
        return null;
      }
      return await _removeKey(fanWebTokenKey) &&
          await _writeString(fanWebServerUrlKey, normalizedServerUrl) &&
          await _writeString(
            fanWebUserSnapshotKey,
            jsonEncode(result.user.toJson()),
          ) &&
          await _writeString(fanWebTokenKey, result.token);
    });
    if (!_isCurrent(generation)) {
      return;
    }
    if (saved != true) {
      // 落盘失败保持未登录：不留下半套凭据。
      await _enqueueStorage(() async {
        if (_isCurrent(generation)) {
          await _removeKey(fanWebTokenKey);
        }
      });
      throw const ApiException(9999, '本地保存登录信息失败');
    }

    _apiClient.setToken(result.token);
    state = AuthState.authenticated(
      user: result.user,
      token: result.token,
      serverUrl: normalizedServerUrl,
      generation: generation,
    );
    _syncOutbox(state.stamp);
  }

  void _syncOutbox(SessionStamp? stamp) {
    if (stamp == null) {
      return;
    }
    try {
      final outbox = ref.read(progressOutboxProvider);
      unawaited(outbox.syncAll(stamp.serverUrl, stamp.userId, stamp.token));
    } catch (_) {}
  }

  Future<void> logout() async {
    // 在发起请求前捕获用户身份，避免登出请求触发 2001/401 级联
    // onUnauthorized 清空 state.user 后，finally 中无法再取到 userId。
    final userId = state.user?.id;
    final serverUrl = state.serverUrl;
    final token = state.token;
    final generation = ++_generation;
    final epoch = _ownerEpoch;

    // 清除番剧列表缓存。clearCache 同步按当前 auth 计算缓存键，必须在身份
    // 仍可确定时（state 切换前）调用。注(P9):此处与 anime_provider 形成双向引用
    // (auth 登出清其缓存,anime 在 build 内 watch auth)。保留此依赖是因为登出清缓存
    // 需要登出前的 userId 才能命中原缓存键;当前可正常加载,故未移除。
    final cacheCleared = _clearAnimeListCache();
    final outboxCleared = userId == null
        ? Future<void>.value()
        : _clearProgressOutbox(userId, serverUrl);
    // 立即切换状态：旧会话不再启动新请求。
    if (ref.mounted) {
      state = AuthState.unauthenticated(
        serverUrl: serverUrl,
        generation: generation,
      );
    }
    final storageCleared = _enqueueStorage(() async {
      // 期间已有新身份接管（init/login 递增纪元）时，仅当持久化票据仍是本次
      // 登出的原身份才清除：新登录可能随后失败而从未落盘，不能因纪元变化跳过
      // 清理让原身份在重启后复活；新身份已落盘的凭据（票据已不同）不受影响。
      if (epoch != _ownerEpoch &&
          (token == null ||
              token.isEmpty ||
              _preferences.getString(fanWebTokenKey) != token)) {
        return;
      }
      await _removeKey(fanWebTokenKey);
      await _removeKey(fanWebUserSnapshotKey);
    });

    try {
      if (token != null && token.isNotEmpty) {
        // 请求仍需经拦截器注入原票据，故 ApiClient 票据在发出后才清理。
        await _authApi.logout();
      }
    } catch (_) {
      // 网络异常不应阻塞本地登出。
    } finally {
      if (epoch == _ownerEpoch &&
          serverUrl != null &&
          token != null &&
          token.isNotEmpty &&
          _clientHolds(serverUrl, token)) {
        _apiClient.setToken(null);
      }
      await storageCleared;
      await outboxCleared;
      await cacheCleared;
    }
  }

  void onUnauthorized() {
    // 仅当前已登录会话可被踢出：恢复中、登录中的未授权由各自流程处理。
    if (!ref.mounted || state.status != AuthStatus.authenticated) {
      return;
    }
    unawaited(_expireSession(state.serverUrl));
  }

  bool _isUnauthorizedError(Object error) {
    if (error is ApiException) {
      return error.code == 2001;
    }
    if (error is DioException) {
      if (error.response?.statusCode == 401) {
        return true;
      }
      final nestedError = error.error;
      return nestedError is ApiException && nestedError.code == 2001;
    }
    return false;
  }

  bool _isCurrent(int generation) => ref.mounted && generation == _generation;

  // matchesSession 只比较规范地址与票据（契约 4.8），userId 占位不参与比较。
  bool _clientHolds(String serverUrl, String token) {
    return _apiClient.matchesSession(
      SessionStamp(
        serverUrl: serverUrl,
        userId: 1,
        token: token,
        generation: 0,
      ),
    );
  }

  /// 会话失效：递增代次、同步清空内存票据与状态，并入链清除持久化 token。
  /// 保留用户快照与 outbox，供同身份重登。
  Future<void> _expireSession(String? serverUrl) {
    final generation = ++_generation;
    final epoch = _ownerEpoch;
    _apiClient.setToken(null);
    if (ref.mounted) {
      state = AuthState.unauthenticated(
        serverUrl: serverUrl,
        generation: generation,
      );
    }
    return _enqueueStorage(() async {
      if (epoch != _ownerEpoch) {
        return;
      }
      await _removeKey(fanWebTokenKey);
    });
  }

  Future<void> _enterDegradedSession({
    required int generation,
    required String serverUrl,
    required String token,
  }) async {
    final snapshot = await _enqueueStorage(() async => _loadUserSnapshot());
    if (!_isCurrent(generation) || !_clientHolds(serverUrl, token)) {
      return;
    }
    _apiClient.setToken(token);
    if (snapshot == null || snapshot.id <= 0) {
      state = AuthState.unauthenticated(
        serverUrl: serverUrl,
        generation: generation,
      );
      return;
    }
    state = AuthState.authenticated(
      user: snapshot,
      token: token,
      serverUrl: serverUrl,
      isSessionDegraded: true,
      generation: generation,
    );
  }

  Future<T> _enqueueStorage<T>(Future<T> Function() operation) {
    final result = _storageChain.then((_) => operation());
    _storageChain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  // setString 返回 false 或抛错均视为失败。
  Future<bool> _writeString(String key, String value) async {
    try {
      return await _preferences.setString(key, value);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _removeKey(String key) async {
    try {
      return await _preferences.remove(key);
    } catch (_) {
      return false;
    }
  }

  /// 入链写用户快照；入链后再验归属，过时写入直接放弃。
  Future<void> _saveUserSnapshot(User user, bool Function() owns) {
    return _enqueueStorage(() async {
      if (!owns()) {
        return;
      }
      await _writeString(fanWebUserSnapshotKey, jsonEncode(user.toJson()));
    });
  }

  User? _loadUserSnapshot() {
    try {
      final json = _preferences.getString(fanWebUserSnapshotKey);
      if (json == null || json.isEmpty) return null;
      return User.fromJson(jsonDecode(json) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearAnimeListCache() {
    try {
      // 经 container 读取：animeListProvider 在 build 内 watch 本 provider，经 ref.read
      // 反向读取会在调试构建触发 CircularDependencyError 而被静默吞掉，缓存未清。
      return ref.container.read(animeListProvider.notifier).clearCache();
    } catch (_) {
      return Future<void>.value();
    }
  }

  Future<void> _clearProgressOutbox(int userId, String? serverUrl) async {
    // 委托给 ProgressOutbox 清理，避免循环依赖
    try {
      final outbox = ref.read(progressOutboxProvider);
      await outbox.clearForUser(userId, serverUrl);
    } catch (_) {}
  }
}
