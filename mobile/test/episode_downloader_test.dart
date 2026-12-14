import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/api/media_api.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/download.dart';
import 'package:fan_web/models/user.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/providers/download_provider.dart';
import 'package:fan_web/services/episode_downloader.dart';

const _serverUrl = 'http://192.168.1.10:8080';
const _animeTitle = '超辉夜姬！';

const _authedState = AuthState.authenticated(
  user: User(id: 1, username: 'tester', isAdmin: false, createdAt: ''),
  token: 'jwt-token',
  serverUrl: _serverUrl,
);

/// 测试文件内自带的流式 stub（不改公共 http_stub.dart）。
class _StreamStubAdapter implements HttpClientAdapter {
  _StreamStubAdapter(this.handler);

  final FutureOr<ResponseBody> Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(this.fixed);

  final AuthState fixed;

  // 下载 401 / 2001 触发的登录失效次数（只记录，不改状态）。
  int unauthorizedCalls = 0;

  @override
  AuthState build() => fixed;

  void setAuth(AuthState next) => state = next;

  @override
  void onUnauthorized() {
    unauthorizedCalls++;
  }
}

/// 已配置与登录态相同 URL 和 token 的 ApiClient（契约 5.7 T10-5）。
ApiClient _clientFor(AuthState auth) {
  final client = ApiClient();
  final serverUrl = auth.serverUrl;
  if (serverUrl != null) {
    client.configure(serverUrl);
  }
  client.setToken(auth.token);
  return client;
}

final _probeProvider = Provider<Ref>((ref) => ref);

Episode _episode({
  int id = 23,
  int animeId = 9,
  int epNumber = 1,
  String filePath = '9_23.mp4',
}) {
  return Episode(
    id: id,
    animeId: animeId,
    epNumber: epNumber,
    title: 'test',
    filePath: filePath,
    duration: 0,
  );
}

ResponseBody _bytesBody(
  List<int> bytes, {
  required int status,
  Map<String, List<String>>? headers,
}) {
  return ResponseBody(
    Stream<Uint8List>.fromIterable([Uint8List.fromList(bytes)]),
    status,
    headers: headers,
  );
}

ResponseBody _jsonEnvelope(int code, String message, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode({'code': code, 'message': message, 'data': null}),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
}

String _expectedDir(String root, String serverUrl) {
  final digest = sha256.convert(utf8.encode(serverUrl)).toString();
  return '$root/downloads/${digest.substring(0, 16)}';
}

const _authOtherUser = AuthState.authenticated(
  user: User(id: 2, username: 'other', isAdmin: false, createdAt: ''),
  token: 'jwt-b',
  serverUrl: _serverUrl,
  generation: 1,
);

/// 轮询等待条件成立（真实 IO 与 Dio 异步链，不依赖固定延时）。
Future<void> _until(bool Function() condition, {String reason = ''}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时：$reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// 可控流响应：先推送 [first]，之后由测试决定继续推送、关闭或保持挂起。
ResponseBody _controlledBody(
  StreamController<Uint8List> controller, {
  required int status,
  required int total,
  List<int> first = const [1, 2, 3, 4],
}) {
  controller.add(Uint8List.fromList(first));
  return ResponseBody(
    controller.stream,
    status,
    headers: {
      'content-type': ['application/octet-stream'],
      'content-length': ['$total'],
    },
  );
}

ResponseBody _fullBody(List<int> bytes) => _bytesBody(
  bytes,
  status: 200,
  headers: {
    'content-type': ['application/octet-stream'],
    'content-length': ['${bytes.length}'],
  },
);

int _episodeIdOf(String path) {
  final match = RegExp(r'/episodes/(\d+)/download').firstMatch(path);
  return match == null ? -1 : int.parse(match.group(1)!);
}

/// 本机回环 HTTP 桩（仅 127.0.0.1，替代真实下载）：DownloadNotifier 内部自建 Dio，
/// 只能经回环服务注入响应。记录每个请求的集 ID、票据与 Range。
class _LocalServer {
  _LocalServer._(this._server) {
    _server.listen((request) async {
      requests.add((
        episodeId: _episodeIdOf(request.uri.path),
        authorization: request.headers.value('authorization'),
        range: request.headers.value('range'),
      ));
      try {
        await (onRequest ?? _respondBytes)(request);
      } catch (_) {
        // 客户端取消导致的写入失败不影响断言。
      }
    });
  }

  final HttpServer _server;
  final List<({int episodeId, String? authorization, String? range})>
  requests = [];
  Future<void> Function(HttpRequest request)? onRequest;

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_LocalServer> start() async {
    return _LocalServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
  }

  static Future<void> _respondBytes(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.binary;
    response.contentLength = 3;
    response.add([1, 2, 3]);
    await response.close();
  }

  Future<void> close() => _server.close(force: true);
}

AuthState _authAt(String serverUrl, {int userId = 1, String token = 'jwt-token'}) {
  return AuthState.authenticated(
    user: User(id: userId, username: 'u$userId', isAdmin: false, createdAt: ''),
    token: token,
    serverUrl: serverUrl,
    generation: userId,
  );
}

class _ProviderHarness {
  _ProviderHarness({
    required this.container,
    required this.server,
    required this.tempDir,
    required this.apiClient,
  });

  final ProviderContainer container;
  final _LocalServer server;
  final Directory tempDir;
  final ApiClient apiClient;

  DownloadNotifier get notifier => container.read(downloadProvider.notifier);
  Map<DownloadKey, DownloadTaskState> get state =>
      container.read(downloadProvider);
  _FakeAuthNotifier get auth =>
      container.read(authProvider.notifier) as _FakeAuthNotifier;

  void switchTo(AuthState next) {
    apiClient.configure(next.serverUrl!);
    apiClient.setToken(next.token);
    auth.setAuth(next);
  }

  Future<void> dispose() async {
    container.dispose();
    await server.close();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  }
}

Future<_ProviderHarness> _setUpProvider({
  Future<String> Function(String tempPath)? root,
  Future<void> Function(String root, String serverUrl)? seed,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('dl_provider_test_');
  final server = await _LocalServer.start();
  if (seed != null) {
    await seed(tempDir.path, server.url);
  }
  final authState = _authAt(server.url);
  final apiClient = _clientFor(authState);
  final container = ProviderContainer(
    // 关闭 Riverpod 自动重试：根目录不可用立即暴露为错误，不进入退避重试。
    retry: (_, _) => null,
    overrides: [
      downloadsRootProvider.overrideWith(
        (ref) => root == null ? tempDir.path : root(tempDir.path),
      ),
      authProvider.overrideWith(() => _FakeAuthNotifier(authState)),
      apiClientProvider.overrideWithValue(apiClient),
    ],
  );
  // app-scope provider：保持监听，避免测试中途被回收。
  container.listen(downloadProvider, (_, _) {});
  return _ProviderHarness(
    container: container,
    server: server,
    tempDir: tempDir,
    apiClient: apiClient,
  );
}

Future<void> _seedRecords(
  String root,
  List<DownloadRecord> records, {
  bool writeFiles = true,
}) async {
  for (final record in records) {
    final dir = _expectedDir(root, record.serverUrl);
    await Directory(dir).create(recursive: true);
    if (writeFiles) {
      await File('$dir/${record.fileName}').writeAsBytes(
        List<int>.filled(record.fileSize, 7),
      );
    }
  }
  await Directory('$root/downloads').create(recursive: true);
  await File(
    '$root/downloads/index.json',
  ).writeAsString(DownloadIndexCodec.encode(records));
}

DownloadRecord _record(
  String serverUrl, {
  required int animeId,
  required int episodeId,
  required int epNumber,
  int fileSize = 3,
}) {
  return DownloadRecord(
    serverUrl: serverUrl,
    animeId: animeId,
    episodeId: episodeId,
    epNumber: epNumber,
    animeTitle: _animeTitle,
    fileName: '${animeId}_$episodeId.mp4',
    fileSize: fileSize,
    completedAt: '2026-09-06T21:00:00.000',
  );
}

class _Harness {
  _Harness({
    required this.container,
    required this.downloader,
    required this.adapter,
    required this.states,
    required this.tempDir,
    required this.apiClient,
  });

  final ProviderContainer container;
  final EpisodeDownloader downloader;
  final _StreamStubAdapter adapter;
  final List<MapEntry<DownloadKey, DownloadTaskState>> states;
  final Directory tempDir;
  final ApiClient apiClient;

  _FakeAuthNotifier get auth =>
      container.read(authProvider.notifier) as _FakeAuthNotifier;

  /// 切换会话：先切换全局客户端地址与票据，再切换登录态（与 AuthNotifier 顺序一致）。
  void switchTo(AuthState next) {
    final serverUrl = next.serverUrl;
    if (serverUrl != null) {
      apiClient.configure(serverUrl);
    }
    apiClient.setToken(next.token);
    auth.setAuth(next);
  }

  DownloadTaskState? stateFor(int episodeId) {
    for (var i = states.length - 1; i >= 0; i--) {
      final entry = states[i];
      if (entry.key.episodeId == episodeId) {
        return entry.value;
      }
    }
    return null;
  }

  Future<void> dispose() async {
    downloader.dispose();
    container.dispose();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  }
}

Future<_Harness> _setUp({
  required FutureOr<ResponseBody> Function(RequestOptions options) handler,
  AuthState authState = _authedState,
  Duration stallTimeout = const Duration(seconds: 60),
  Future<String> Function(String tempPath)? root,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('dl_test_');
  final adapter = _StreamStubAdapter(handler);
  final dio = Dio()..httpClientAdapter = adapter;
  final apiClient = _clientFor(authState);
  final container = ProviderContainer(
    // 关闭 Riverpod 自动重试：根目录不可用立即暴露为错误，不进入退避重试。
    retry: (_, _) => null,
    overrides: [
      downloadsRootProvider.overrideWith(
        (ref) => root == null ? tempDir.path : root(tempDir.path),
      ),
      authProvider.overrideWith(() => _FakeAuthNotifier(authState)),
      apiClientProvider.overrideWithValue(apiClient),
    ],
  );
  final ref = container.read(_probeProvider);
  final states = <MapEntry<DownloadKey, DownloadTaskState>>[];
  final downloader = EpisodeDownloader(
    ref,
    dio: dio,
    stallTimeout: stallTimeout,
    onStateChanged: (key, state) {
      states.add(MapEntry(key, state));
    },
  );
  return _Harness(
    container: container,
    downloader: downloader,
    adapter: adapter,
    states: states,
    tempDir: tempDir,
    apiClient: apiClient,
  );
}

void main() {
  group('buildDownloadUrl', () {
    test('builds download path without any token', () {
      expect(
        buildDownloadUrl('http://192.168.1.10:8080///', 23),
        'http://192.168.1.10:8080/api/episodes/23/download',
      );
    });
  });

  group('DownloadIndexCodec', () {
    test('round-trips records', () {
      const record = DownloadRecord(
        serverUrl: _serverUrl,
        animeId: 9,
        episodeId: 23,
        epNumber: 1,
        animeTitle: _animeTitle,
        fileName: '9_23.mp4',
        fileSize: 10,
        completedAt: '2026-09-06T21:00:00.000',
      );
      final decoded = DownloadIndexCodec.decode(
        DownloadIndexCodec.encode([record]),
      );
      expect(decoded, hasLength(1));
      expect(decoded.single.fileName, '9_23.mp4');
      expect(decoded.single.fileSize, 10);
    });

    test('damaged input returns empty list', () {
      expect(DownloadIndexCodec.decode('not-json'), isEmpty);
      expect(DownloadIndexCodec.decode(''), isEmpty);
      expect(DownloadIndexCodec.decode('{"version":1}'), isEmpty);
    });
  });

  group('EpisodeDownloader', () {
    test('206 resume accumulates the existing .part offset', () async {
      final remaining = [5, 6, 7, 8, 9, 10];
      final harness = await _setUp(
        handler: (options) => _bytesBody(
          remaining,
          status: 206,
          headers: {
            'content-range': ['bytes 4-9/10'],
            'content-type': ['application/octet-stream'],
            'content-length': ['6'],
          },
        ),
      );
      try {
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        await Directory(dir).create(recursive: true);
        await File('$dir/9_23.mp4.part').writeAsBytes([1, 2, 3, 4]);

        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        expect(
          harness.adapter.requests.single.headers['Range'],
          'bytes=4-',
        );
        final path = harness.downloader.localFilePath(_serverUrl, 23);
        expect(path, isNotNull);
        expect(await File(path!).readAsBytes(), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.completed);
        // received 含 .part 偏移：完成态累计为全量 10 字节。
        expect(last?.receivedBytes, 10);
        expect(last?.totalBytes, 10);
      } finally {
        await harness.dispose();
      }
    });

    test('200 JSON envelope surfaces the business message', () async {
      final harness = await _setUp(
        handler: (options) => _jsonEnvelope(1002, '集数不存在'),
      );
      try {
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        await Directory(dir).create(recursive: true);
        final part = File('$dir/9_23.mp4.part');
        await part.writeAsBytes([1, 2, 3]);

        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, '集数不存在');
        // 信封错误保留 .part。
        expect(await part.exists(), isTrue);
        expect(harness.downloader.localFilePath(_serverUrl, 23), isNull);
      } finally {
        await harness.dispose();
      }
    });

    test('404 maps to the unsupported message', () async {
      final harness = await _setUp(
        handler: (options) => ResponseBody.fromString(
          'not found',
          404,
          headers: {
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, '服务器不支持下载或文件不存在');
      } finally {
        await harness.dispose();
      }
    });

    test('stall beyond the injected timeout fails', () async {
      final controller = StreamController<Uint8List>();
      controller.add(Uint8List.fromList([1, 2, 3, 4]));
      // 此后不再推送也不关闭，模拟连接卡死。
      final harness = await _setUp(
        stallTimeout: const Duration(milliseconds: 200),
        handler: (options) => ResponseBody(
          controller.stream,
          206,
          headers: {
            'content-range': ['bytes 0-99/100'],
            'content-type': ['application/octet-stream'],
          },
        ),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, contains('超时'));
        // 卡死失败保留 .part（含已收的首块）。
        final part = File(
          '${_expectedDir(harness.tempDir.path, _serverUrl)}/9_23.mp4.part',
        );
        expect(await part.exists(), isTrue);
        expect(await part.length(), 4);
      } finally {
        await harness.dispose();
        try {
          await controller.close();
        } catch (_) {
          // 控制器关闭失败不影响断言。
        }
      }
    });

    test('size mismatch fails with incomplete error', () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody(
          [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
          status: 206,
          headers: {
            'content-range': ['bytes 0-9/100'],
            'content-type': ['application/octet-stream'],
            'content-length': ['10'],
          },
        ),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, '下载不完整');
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        expect(await File('$dir/9_23.mp4.part').exists(), isTrue);
      } finally {
        await harness.dispose();
      }
    });

    test('empty token fails with login message without requesting', () async {
      final harness = await _setUp(
        authState: const AuthState.unauthenticated(serverUrl: _serverUrl),
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, '请先登录');
        expect(harness.adapter.requests, isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    test('completed download persists through restoreIndex', () async {
      final bytes = [for (var i = 0; i < 8; i++) i];
      final harness = await _setUp(
        handler: (options) => _bytesBody(
          bytes,
          status: 200,
          headers: {
            'content-type': ['application/octet-stream'],
            'content-length': ['8'],
          },
        ),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(filePath: 'dir/clip.mkv'),
          animeTitle: _animeTitle,
        );
        expect(harness.stateFor(24 - 1)?.status, DownloadStatus.completed);

        final indexFile = File(
          '${harness.tempDir.path}/downloads/index.json',
        );
        expect(await indexFile.exists(), isTrue);

        // 用同一 ref 新建引擎模拟重启后恢复。
        final ref = harness.container.read(_probeProvider);
        final restoredStates = <MapEntry<DownloadKey, DownloadTaskState>>[];
        final second = EpisodeDownloader(
          ref,
          dio: Dio()..httpClientAdapter = _StreamStubAdapter(
            (options) => _bytesBody([9], status: 200),
          ),
          onStateChanged: (key, state) {
            restoredStates.add(MapEntry(key, state));
          },
        );
        try {
          await second.restoreIndex();
          expect(
            second.localFilePath(_serverUrl, 23),
            harness.downloader.localFilePath(_serverUrl, 23),
          );
          expect(second.completedRecords, hasLength(1));
          expect(second.completedRecords.single.fileName, '9_23.mkv');
        } finally {
          second.dispose();
        }
      } finally {
        await harness.dispose();
      }
    });
  });

  group('DownloadIndexStore', () {
    test('_saveDirect failure removes .tmp and rethrows', () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        // index.json 被占成非空目录：.tmp 可写但 rename 必然失败。
        await Directory('$root/downloads/index.json/blocker')
            .create(recursive: true);
        final store = DownloadIndexStore(harness.container.read(_probeProvider));
        await expectLater(
          store.upsert(
            const DownloadRecord(
              serverUrl: _serverUrl,
              animeId: 9,
              episodeId: 23,
              epNumber: 1,
              animeTitle: _animeTitle,
              fileName: '9_23.mp4',
              fileSize: 1,
              completedAt: '2026-09-06T21:00:00.000',
            ),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await File('$root/downloads/index.json.tmp').exists(), isFalse);
      } finally {
        await harness.dispose();
      }
    });
  });

  group('EpisodeDownloader index failure & orphan cleanup', () {
    test('upsert failure deletes the renamed file and stays failed', () async {
      final bytes = [1, 2, 3, 4];
      final harness = await _setUp(
        handler: (options) => _bytesBody(
          bytes,
          status: 200,
          headers: {
            'content-type': ['application/octet-stream'],
            'content-length': ['4'],
          },
        ),
      );
      try {
        final root = harness.tempDir.path;
        await Directory('$root/downloads/index.json/blocker')
            .create(recursive: true);

        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );

        final last = harness.stateFor(23);
        expect(last?.status, DownloadStatus.failed);
        expect(last?.errorMessage, '下载失败，请重试');
        final dir = _expectedDir(root, _serverUrl);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        expect(await File('$dir/9_23.mp4.part').exists(), isFalse);
        expect(await File('$root/downloads/index.json.tmp').exists(), isFalse);
        expect(harness.downloader.completedRecords, isEmpty);
        expect(harness.downloader.localFilePath(_serverUrl, 23), isNull);
      } finally {
        await harness.dispose();
      }
    });

    test(
      'restoreIndex removes orphans and .part per hash dir, keeps root files',
      () async {
        const otherServer = 'http://10.0.0.2:8080';
        final harness = await _setUp(
          handler: (options) => _bytesBody([1], status: 200),
        );
        try {
          final root = harness.tempDir.path;
          final dirA = _expectedDir(root, _serverUrl);
          final dirB = _expectedDir(root, otherServer);
          await Directory('$dirA/nested').create(recursive: true);
          await Directory(dirB).create(recursive: true);

          const records = [
            DownloadRecord(
              serverUrl: _serverUrl,
              animeId: 9,
              episodeId: 23,
              epNumber: 1,
              animeTitle: _animeTitle,
              fileName: '9_23.mp4',
              fileSize: 3,
              completedAt: '2026-09-06T21:00:00.000',
            ),
            DownloadRecord(
              serverUrl: otherServer,
              animeId: 1,
              episodeId: 2,
              epNumber: 2,
              animeTitle: _animeTitle,
              fileName: '1_2.mkv',
              fileSize: 3,
              completedAt: '2026-09-06T21:00:00.000',
            ),
          ];
          final indexJson = DownloadIndexCodec.encode(records);
          final indexFile = File('$root/downloads/index.json');
          await indexFile.writeAsString(indexJson);
          final indexTmp = File('$root/downloads/index.json.tmp');
          await indexTmp.writeAsString('pending');
          final rootStray = File('$root/downloads/stray.mp4');
          await rootStray.writeAsBytes([7]);

          // 有效记录文件。
          final keptA = File('$dirA/9_23.mp4');
          await keptA.writeAsBytes([1, 2, 3]);
          final keptB = File('$dirB/1_2.mkv');
          await keptB.writeAsBytes([1, 2, 3]);
          // 孤儿正式视频与 .part。
          final orphanA = File('$dirA/9_24.mp4');
          await orphanA.writeAsBytes([1]);
          final partA = File('$dirA/9_25.mp4.part');
          await partA.writeAsBytes([1]);
          final orphanB = File('$dirB/1_3.mkv');
          await orphanB.writeAsBytes([1]);
          // 跨 hash 子目录：同名文件只在所属服务器目录内被保留。
          final crossHash = File('$dirB/9_23.mp4');
          await crossHash.writeAsBytes([1]);
          // 二级以下目录不遍历。
          final nested = File('$dirA/nested/deep.mp4');
          await nested.writeAsBytes([1]);

          await harness.downloader.restoreIndex();

          expect(await keptA.exists(), isTrue);
          expect(await keptB.exists(), isTrue);
          expect(await orphanA.exists(), isFalse);
          expect(await partA.exists(), isFalse);
          expect(await orphanB.exists(), isFalse);
          expect(await crossHash.exists(), isFalse);
          expect(await nested.exists(), isTrue);
          // 根目录文件绝不清理。
          expect(await indexFile.exists(), isTrue);
          expect(await indexFile.readAsString(), indexJson);
          expect(await indexTmp.exists(), isTrue);
          expect(await rootStray.exists(), isTrue);

          expect(harness.downloader.completedRecords, hasLength(2));
          expect(
            harness.downloader.localFilePath(_serverUrl, 23),
            keptA.path,
          );
          expect(
            harness.downloader.localFilePath(otherServer, 2),
            keptB.path,
          );
        } finally {
          await harness.dispose();
        }
      },
    );

    test('restoreIndex drops records whose file is missing and cleans dir',
        () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        final dir = _expectedDir(root, _serverUrl);
        await Directory(dir).create(recursive: true);
        const records = [
          DownloadRecord(
            serverUrl: _serverUrl,
            animeId: 9,
            episodeId: 23,
            epNumber: 1,
            animeTitle: _animeTitle,
            fileName: '9_23.mp4',
            fileSize: 3,
            completedAt: '2026-09-06T21:00:00.000',
          ),
        ];
        final indexFile = File('$root/downloads/index.json');
        await indexFile.writeAsString(DownloadIndexCodec.encode(records));
        // 记录对应文件缺失；同目录仅有一个无主正式视频。
        final orphan = File('$dir/9_30.mp4');
        await orphan.writeAsBytes([1]);

        await harness.downloader.restoreIndex();

        expect(harness.downloader.completedRecords, isEmpty);
        expect(await orphan.exists(), isFalse);
        expect(await indexFile.exists(), isTrue);
        expect(DownloadIndexCodec.decode(await indexFile.readAsString()), isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    // 计划者 review #4：index.json 存在但损坏/读失败时只清 .part，不删正式视频。
    for (final entry in <String, Future<void> Function(String)>{
      'garbage json': (path) => File(path).writeAsString('{"version":1,"rec'),
      'records not a list': (path) =>
          File(path).writeAsString('{"version":1,"records":{}}'),
      'partially corrupt record': (path) => File(path).writeAsString(
        jsonEncode({
          'version': 1,
          'records': [
            jsonDecode(
              DownloadIndexCodec.encode(const [
                DownloadRecord(
                  serverUrl: _serverUrl,
                  animeId: 9,
                  episodeId: 23,
                  epNumber: 1,
                  animeTitle: _animeTitle,
                  fileName: '9_23.mp4',
                  fileSize: 3,
                  completedAt: '2026-09-06T21:00:00.000',
                ),
              ]),
            )['records'][0],
            'broken',
          ],
        }),
      ),
      // 计划者复审 #2：缺少必要字段的记录 {} 不能被视为完整索引。
      'record missing required fields': (path) => File(path).writeAsString(
        jsonEncode({
          'version': 1,
          'records': [<String, dynamic>{}],
        }),
      ),
      'record with empty file_name': (path) => File(path).writeAsString(
        jsonEncode({
          'version': 1,
          'records': [
            {'server_url': _serverUrl, 'episode_id': 23, 'file_name': ''},
          ],
        }),
      ),
      'unreadable (directory)': (path) =>
          Directory('$path/blocker').create(recursive: true),
    }.entries) {
      test('restoreIndex keeps videos when index is ${entry.key}', () async {
        final harness = await _setUp(
          handler: (options) => _bytesBody([1], status: 200),
        );
        try {
          final root = harness.tempDir.path;
          final dir = _expectedDir(root, _serverUrl);
          await Directory(dir).create(recursive: true);
          await entry.value('$root/downloads/index.json');
          final kept = File('$dir/9_23.mp4');
          await kept.writeAsBytes([1, 2, 3]);
          final video = File('$dir/9_24.mp4');
          await video.writeAsBytes([1]);
          final part = File('$dir/9_25.mp4.part');
          await part.writeAsBytes([1]);

          await harness.downloader.restoreIndex();

          expect(await kept.exists(), isTrue);
          expect(await video.exists(), isTrue);
          expect(await part.exists(), isFalse);

          // 再次启动：首次 restore 不得改写不可信索引，否则第二次会误删。
          await harness.downloader.restoreIndex();

          expect(await kept.exists(), isTrue);
          expect(await video.exists(), isTrue);
        } finally {
          await harness.dispose();
        }
      });
    }

    // 计划者复审 #1：保存在“删旧 index.json → rename .tmp”之间被中断，只剩完整的 index.json.tmp。
    test('restoreIndex recovers intact index.json.tmp when index.json missing',
        () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        final dir = _expectedDir(root, _serverUrl);
        await Directory(dir).create(recursive: true);
        const record = DownloadRecord(
          serverUrl: _serverUrl,
          animeId: 9,
          episodeId: 23,
          epNumber: 1,
          animeTitle: _animeTitle,
          fileName: '9_23.mp4',
          fileSize: 3,
          completedAt: '2026-09-06T21:00:00.000',
        );
        final tmpJson = DownloadIndexCodec.encode(const [record]);
        final tmp = File('$root/downloads/index.json.tmp');
        await tmp.writeAsString(tmpJson);
        final kept = File('$dir/9_23.mp4');
        await kept.writeAsBytes([1, 2, 3]);
        final orphan = File('$dir/9_24.mp4');
        await orphan.writeAsBytes([1]);

        await harness.downloader.restoreIndex();

        expect(await kept.exists(), isTrue);
        expect(await orphan.exists(), isFalse);
        expect(harness.downloader.localFilePath(_serverUrl, 23), kept.path);
        final index = File('$root/downloads/index.json');
        expect(await index.exists(), isTrue);
        expect(await index.readAsString(), tmpJson);
        expect(await tmp.exists(), isFalse);

        // 再次启动仍保留。
        await harness.downloader.restoreIndex();
        expect(await kept.exists(), isTrue);
      } finally {
        await harness.dispose();
      }
    });

    test('restoreIndex keeps videos when index.json missing and .tmp corrupt',
        () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        final dir = _expectedDir(root, _serverUrl);
        await Directory(dir).create(recursive: true);
        final tmp = File('$root/downloads/index.json.tmp');
        await tmp.writeAsString('{"version":1,"rec');
        final video = File('$dir/9_23.mp4');
        await video.writeAsBytes([1, 2, 3]);
        final part = File('$dir/9_25.mp4.part');
        await part.writeAsBytes([1]);

        await harness.downloader.restoreIndex();
        await harness.downloader.restoreIndex();

        expect(await video.exists(), isTrue);
        expect(await part.exists(), isFalse);
        expect(await tmp.exists(), isTrue);
        expect(await File('$root/downloads/index.json').exists(), isFalse);
      } finally {
        await harness.dispose();
      }
    });

    test('upsert replaces index.json without deleting it first', () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        final store = DownloadIndexStore(harness.container.read(_probeProvider));
        DownloadRecord rec(int ep) => DownloadRecord(
          serverUrl: _serverUrl,
          animeId: 9,
          episodeId: ep,
          epNumber: ep,
          animeTitle: _animeTitle,
          fileName: '9_$ep.mp4',
          fileSize: 1,
          completedAt: '2026-09-06T21:00:00.000',
        );
        await store.upsert(rec(1));
        final index = File('$root/downloads/index.json');
        // 保存期间旧 index.json 不得被先删除（rename 直接覆盖即原子替换）。
        final watcher = index.parent.watch();
        var deletedSeen = false;
        final sub = watcher.listen((e) {
          if (e is FileSystemDeleteEvent && e.path.endsWith('index.json')) {
            deletedSeen = true;
          }
        });
        await store.upsert(rec(2));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await sub.cancel();
        expect(deletedSeen, isFalse);
        expect(DownloadIndexCodec.decode(await index.readAsString()), hasLength(2));
        // 合法索引写入不带不可信标记。
        expect(await index.readAsString(), isNot(contains('untrusted')));
      } finally {
        await harness.dispose();
      }
    });

    // 计划者复审第四轮：真实下载第 23 集 → 索引被破坏 → 第一次 restore 保留视频 →
    // 正常下载（或删除）另一集触发索引写入 → 第二次 restore 仍不得删除第 23 集。
    for (final entry in <String, Future<void> Function(String root)>{
      'episode_id is a string': (root) async {
        final file = File('$root/downloads/index.json');
        final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        (doc['records'] as List).first['episode_id'] = 'bad';
        await file.writeAsString(jsonEncode(doc));
      },
      'episode_id is negative': (root) async {
        final file = File('$root/downloads/index.json');
        final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        (doc['records'] as List).first['episode_id'] = -1;
        await file.writeAsString(jsonEncode(doc));
      },
      'index.json missing and .tmp corrupt': (root) async {
        await File('$root/downloads/index.json').delete();
        await File('$root/downloads/index.json.tmp')
            .writeAsString('{"version":1,"rec');
      },
      'index.json garbage': (root) async {
        await File('$root/downloads/index.json').writeAsString('{"vers');
      },
    }.entries) {
      for (final viaDelete in [false, true]) {
        test(
          'untrusted index (${entry.key}) survives later '
          '${viaDelete ? 'download+delete' : 'download'} and restart',
          () async {
            final harness = await _setUp(
              handler: (options) => _bytesBody(
                [1, 2, 3],
                status: 200,
                headers: {
                  'content-type': ['application/octet-stream'],
                  'content-length': ['3'],
                },
              ),
            );
            try {
              final root = harness.tempDir.path;
              final dir = _expectedDir(root, _serverUrl);
              await harness.downloader.enqueue(
                serverUrl: _serverUrl,
                episode: _episode(),
                animeTitle: _animeTitle,
              );
              final ep23 = File('$dir/9_23.mp4');
              expect(await ep23.exists(), isTrue);

              await entry.value(root);
              await harness.downloader.restoreIndex();
              expect(await ep23.exists(), isTrue);

              await harness.downloader.enqueue(
                serverUrl: _serverUrl,
                episode: _episode(id: 24, epNumber: 2, filePath: '9_24.mp4'),
                animeTitle: _animeTitle,
              );
              final ep24 = File('$dir/9_24.mp4');
              expect(await ep24.exists(), isTrue);
              if (viaDelete) {
                await harness.downloader.delete(_serverUrl, 24);
                expect(await ep24.exists(), isFalse);
              }

              await harness.downloader.restoreIndex();
              expect(await ep23.exists(), isTrue);
              if (!viaDelete) {
                expect(await ep24.exists(), isTrue);
                expect(
                  harness.downloader.localFilePath(_serverUrl, 24),
                  ep24.path,
                );
              }
              // 不可信状态随写入持久化；第三次启动仍保留。
              final index = File('$root/downloads/index.json');
              final saved =
                  jsonDecode(await index.readAsString()) as Map<String, dynamic>;
              expect(saved['untrusted'], isTrue);
              await harness.downloader.restoreIndex();
              expect(await ep23.exists(), isTrue);
            } finally {
              await harness.dispose();
            }
          },
        );
      }
    }

    test('restoreIndex without index.json still cleans orphan videos', () async {
      final harness = await _setUp(
        handler: (options) => _bytesBody([1], status: 200),
      );
      try {
        final root = harness.tempDir.path;
        final dir = _expectedDir(root, _serverUrl);
        await Directory(dir).create(recursive: true);
        final orphan = File('$dir/9_24.mp4');
        await orphan.writeAsBytes([1]);
        final part = File('$dir/9_25.mp4.part');
        await part.writeAsBytes([1]);

        await harness.downloader.restoreIndex();

        expect(await File('$root/downloads/index.json').exists(), isFalse);
        expect(await orphan.exists(), isFalse);
        expect(await part.exists(), isFalse);
      } finally {
        await harness.dispose();
      }
    });
  });
  group('FWD 下载引擎：作业取消令牌、会话归属与提交', () {
    test('准备阶段取消：0 请求、回 idle、job.done 完成且不写 .part', () async {
      final gate = Completer<String>();
      final harness = await _setUp(
        root: (_) => gate.future,
        handler: (options) => _fullBody([1, 2, 3]),
      );
      try {
        final enqueued = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        await pumpEventQueue();
        expect(harness.stateFor(23)?.status, DownloadStatus.queued);
        final cancelled = harness.downloader.cancel(_serverUrl, 23);
        gate.complete(harness.tempDir.path);
        await cancelled;
        await enqueued.timeout(const Duration(seconds: 5));

        expect(harness.adapter.requests, isEmpty);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
        expect(
          harness.downloader.entry(const DownloadKey(_serverUrl, 23)),
          isNull,
        );
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(await File('$dir/9_23.mp4.part').exists(), isFalse);
      } finally {
        await harness.dispose();
      }
    });

    test('排队中取消：未创建网络请求的任务 0 请求', () async {
      final controller = StreamController<Uint8List>();
      final harness = await _setUp(
        handler: (options) =>
            _controlledBody(controller, status: 200, total: 8),
      );
      try {
        final first = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final second = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(id: 24, epNumber: 2),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 1,
          reason: '第一集发出请求',
        );
        await harness.downloader.cancel(_serverUrl, 24);
        await second.timeout(const Duration(seconds: 5));
        expect(harness.stateFor(24)?.status, DownloadStatus.idle);

        controller.add(Uint8List.fromList([5, 6, 7, 8]));
        await controller.close();
        await first.timeout(const Duration(seconds: 5));
        expect(harness.stateFor(23)?.status, DownloadStatus.completed);
        expect(
          harness.adapter.requests.map((r) => r.uri.path),
          ['/api/episodes/23/download'],
        );
      } finally {
        await harness.dispose();
      }
    });

    test('请求阶段取消：等待中的请求被取消令牌终止并回 idle', () async {
      final release = Completer<void>();
      final harness = await _setUp(
        handler: (options) async {
          await release.future;
          return _fullBody([1, 2, 3]);
        },
      );
      try {
        final enqueued = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 1,
          reason: '请求已发出',
        );
        await harness.downloader
            .cancel(_serverUrl, 23)
            .timeout(const Duration(seconds: 5));
        await enqueued.timeout(const Duration(seconds: 5));
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
        release.complete();
        await pumpEventQueue();
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        expect(harness.downloader.completedRecords, isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    test('流中取消保留 .part，同一会话再次入队按 Range 续传', () async {
      final controller = StreamController<Uint8List>();
      var calls = 0;
      final harness = await _setUp(
        handler: (options) {
          calls++;
          if (calls == 1) {
            return _controlledBody(controller, status: 200, total: 10);
          }
          return _bytesBody(
            [5, 6, 7, 8, 9, 10],
            status: 206,
            headers: {
              'content-range': ['bytes 4-9/10'],
              'content-type': ['application/octet-stream'],
            },
          );
        },
      );
      try {
        final first = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 1,
          reason: '首个请求',
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await harness.downloader
            .cancel(_serverUrl, 23)
            .timeout(const Duration(seconds: 5));
        await first.timeout(const Duration(seconds: 5));
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
        expect(await File('$dir/9_23.mp4.part').readAsBytes(), [1, 2, 3, 4]);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);

        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(harness.adapter.requests, hasLength(2));
        expect(harness.adapter.requests[1].headers['Range'], 'bytes=4-');
        expect(
          harness.adapter.requests[1].headers['Authorization'],
          'Bearer jwt-token',
        );
        expect(
          await File('$dir/9_23.mp4').readAsBytes(),
          [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
        );
        expect(harness.stateFor(23)?.status, DownloadStatus.completed);
        await controller.close();
      } finally {
        await harness.dispose();
      }
    });

    test('cancelForeign 立即清除旧会话排队/活动任务与 .part，保留已完成文件，新会话从头下载',
        () async {
      final controller = StreamController<Uint8List>();
      var calls = 0;
      final harness = await _setUp(
        handler: (options) {
          calls++;
          if (calls == 1) return _fullBody([3, 3, 3]);
          if (calls == 2) {
            return _controlledBody(controller, status: 200, total: 10);
          }
          return _fullBody([9, 9, 9]);
        },
      );
      try {
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(id: 30, epNumber: 5, filePath: '9_30.mp4'),
          animeTitle: _animeTitle,
        );
        expect(harness.stateFor(30)?.status, DownloadStatus.completed);

        final active = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final queued = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(id: 24, epNumber: 2),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 2,
          reason: '活动任务请求',
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        harness.switchTo(_authOtherUser);
        harness.downloader.cancelForeign(_authOtherUser.stamp);
        // 同步立即标记：不等资源释放。
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
        expect(harness.stateFor(24)?.status, DownloadStatus.idle);
        expect(
          harness.downloader.entry(const DownloadKey(_serverUrl, 23)),
          isNull,
        );
        expect(
          harness.downloader.entry(const DownloadKey(_serverUrl, 24)),
          isNull,
        );
        await active.timeout(const Duration(seconds: 5));
        await queued.timeout(const Duration(seconds: 5));

        // 新会话同键入队：等旧 .part 清理结束后从头下载，只带新票据。
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(harness.adapter.requests, hasLength(3));
        final fresh = harness.adapter.requests[2];
        expect(fresh.uri.path, '/api/episodes/23/download');
        expect(fresh.headers['Range'], isNull);
        expect(fresh.headers['Authorization'], 'Bearer jwt-b');
        expect(await File('$dir/9_23.mp4').readAsBytes(), [9, 9, 9]);
        // 排队任务从未发出请求；共享的已完成文件保留。
        expect(
          harness.adapter.requests.where(
            (r) => r.uri.path == '/api/episodes/24/download',
          ),
          isEmpty,
        );
        expect(await File('$dir/9_30.mp4').exists(), isTrue);
        expect(harness.downloader.localFilePath(_serverUrl, 30), isNotNull);
        await controller.close();
      } finally {
        await harness.dispose();
      }
    });

    test('cancelForeign 清除旧会话失败描述；同会话的描述保留', () async {
      final harness = await _setUp(
        handler: (options) => ResponseBody.fromString('gone', 404),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        const key = DownloadKey(_serverUrl, 23);
        expect(
          harness.downloader.entry(key)?.task.status,
          DownloadStatus.failed,
        );
        harness.downloader.cancelForeign(_authedState.stamp);
        expect(harness.downloader.entry(key)?.task.status, DownloadStatus.failed);
        harness.downloader.cancelForeign(null);
        expect(harness.downloader.entry(key), isNull);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
      } finally {
        await harness.dispose();
      }
    });

    test('尝试前核对当前客户端：客户端票据已不是原会话时不发请求', () async {
      final harness = await _setUp(
        handler: (options) => _fullBody([1, 2, 3]),
      );
      try {
        harness.apiClient.setToken('rotated-token');
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(harness.adapter.requests, isEmpty);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
      } finally {
        await harness.dispose();
      }
    });

    test('入队校验会话与 serverUrl 一致：异服入队不发请求', () async {
      final harness = await _setUp(
        handler: (options) => _fullBody([1, 2, 3]),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: 'http://10.0.0.2:8080',
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(harness.adapter.requests, isEmpty);
        final state = harness.stateFor(23);
        expect(state?.status, DownloadStatus.failed);
        expect(state?.errorMessage, '请先登录');
      } finally {
        await harness.dispose();
      }
    });

    test('401 仅当前会话触发失效；只向原 download URL 发送原票据', () async {
      final harness = await _setUp(
        handler: (options) => ResponseBody.fromString('denied', 401),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final request = harness.adapter.requests.single;
        expect(request.uri.toString(), buildDownloadUrl(_serverUrl, 23));
        expect(request.headers['Authorization'], 'Bearer jwt-token');
        expect(harness.stateFor(23)?.errorMessage, '登录状态已失效');
        expect(harness.auth.unauthorizedCalls, 1);
      } finally {
        await harness.dispose();
      }
    });

    test('业务 2001 同样只由当前会话触发失效', () async {
      final harness = await _setUp(
        handler: (options) => _jsonEnvelope(2001, '未登录'),
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(harness.stateFor(23)?.errorMessage, '登录状态已失效');
        expect(harness.auth.unauthorizedCalls, 1);
      } finally {
        await harness.dispose();
      }
    });

    test('迟到的 401：请求期间会话已切换，不触发新会话失效', () async {
      late _Harness harness;
      harness = await _setUp(
        handler: (options) {
          harness.switchTo(_authOtherUser);
          return ResponseBody.fromString('denied', 401);
        },
      );
      try {
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(
          harness.adapter.requests.single.headers['Authorization'],
          'Bearer jwt-token',
        );
        expect(harness.auth.unauthorizedCalls, 0);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
      } finally {
        await harness.dispose();
      }
    });

    test('416 重试仍属同一作业：同一取消令牌、原票据、从头下载', () async {
      var calls = 0;
      final harness = await _setUp(
        handler: (options) {
          calls++;
          if (calls == 1) return ResponseBody.fromString('', 416);
          return _fullBody([1, 2, 3]);
        },
      );
      try {
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        await Directory(dir).create(recursive: true);
        await File('$dir/9_23.mp4.part').writeAsBytes([1, 2, 3, 4, 5]);
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final requests = harness.adapter.requests;
        expect(requests, hasLength(2));
        expect(requests[0].headers['Range'], 'bytes=5-');
        expect(requests[1].headers['Range'], isNull);
        expect(
          identical(requests[0].cancelToken, requests[1].cancelToken),
          isTrue,
        );
        expect(
          requests.map((r) => r.headers['Authorization']),
          everyElement('Bearer jwt-token'),
        );
        expect(await File('$dir/9_23.mp4').readAsBytes(), [1, 2, 3]);
      } finally {
        await harness.dispose();
      }
    });

    test('取消与删除交错：delete 等活动作业释放后清 .part 与索引', () async {
      final controller = StreamController<Uint8List>();
      final harness = await _setUp(
        handler: (options) =>
            _controlledBody(controller, status: 200, total: 10),
      );
      try {
        final enqueued = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 1,
          reason: '请求已发出',
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final cancelled = harness.downloader.cancel(_serverUrl, 23);
        final deleted = harness.downloader.delete(_serverUrl, 23);
        await Future.wait([
          cancelled,
          deleted,
          enqueued,
        ]).timeout(const Duration(seconds: 5));
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(await File('$dir/9_23.mp4.part').exists(), isFalse);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
        expect(
          harness.downloader.entry(const DownloadKey(_serverUrl, 23)),
          isNull,
        );
        await controller.close();
      } finally {
        await harness.dispose();
      }
    });

    test('删除失败不谎报成功：索引写入失败抛出可重试错误，重试后成功', () async {
      final harness = await _setUp(
        handler: (options) => _fullBody([1, 2, 3]),
      );
      try {
        final root = harness.tempDir.path;
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final index = File('$root/downloads/index.json');
        await index.delete();
        await Directory('$root/downloads/index.json/blocker')
            .create(recursive: true);

        await expectLater(
          harness.downloader.delete(_serverUrl, 23),
          throwsA(isA<FileSystemException>()),
        );
        expect(harness.downloader.localFilePath(_serverUrl, 23), isNull);

        await Directory('$root/downloads/index.json').delete(recursive: true);
        await harness.downloader.delete(_serverUrl, 23);
        expect(harness.stateFor(23)?.status, DownloadStatus.idle);
      } finally {
        await harness.dispose();
      }
    });

    test('应用退出：dispose 结束活动与排队作业，之后不再回调且保留 .part', () async {
      final controller = StreamController<Uint8List>();
      final harness = await _setUp(
        handler: (options) =>
            _controlledBody(controller, status: 200, total: 10),
      );
      try {
        final active = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final queued = harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(id: 24, epNumber: 2),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.adapter.requests.length == 1,
          reason: '请求已发出',
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final before = harness.states.length;
        harness.downloader.dispose();
        await Future.wait([active, queued]).timeout(const Duration(seconds: 5));
        await pumpEventQueue();
        expect(harness.states.length, before);
        expect(harness.adapter.requests, hasLength(1));
        final dir = _expectedDir(harness.tempDir.path, _serverUrl);
        expect(await File('$dir/9_23.mp4.part').readAsBytes(), [1, 2, 3, 4]);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        // dispose 后入队不再建作业。
        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(id: 25, epNumber: 3),
          animeTitle: _animeTitle,
        );
        expect(harness.adapter.requests, hasLength(1));
        await controller.close();
      } finally {
        await harness.dispose();
      }
    });

    test('entry：已完成从索引还原，失败记录保留原剧集描述', () async {
      final harness = await _setUp(
        handler: (options) => ResponseBody.fromString('gone', 404),
      );
      try {
        final root = harness.tempDir.path;
        await _seedRecords(root, [
          _record(_serverUrl, animeId: 9, episodeId: 22, epNumber: 1),
        ]);
        await harness.downloader.restoreIndex();
        final completed = harness.downloader.entry(
          const DownloadKey(_serverUrl, 22),
        );
        expect(completed?.task.status, DownloadStatus.completed);
        expect(completed?.record?.fileName, '9_22.mp4');
        expect(completed?.episode.title, '');
        expect(completed?.episode.duration, 0);
        expect(completed?.episode.filePath, '9_22.mp4');
        expect(completed?.episode.epNumber, 1);

        await harness.downloader.enqueue(
          serverUrl: _serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final failed = harness.downloader.entry(
          const DownloadKey(_serverUrl, 23),
        );
        expect(failed?.task.status, DownloadStatus.failed);
        expect(failed?.episode.title, 'test');
        expect(failed?.animeTitle, _animeTitle);
        expect(failed?.record, isNull);
      } finally {
        await harness.dispose();
      }
    });

    test('恢复根目录不可用时 restoreIndex 抛 StateError', () async {
      final harness = await _setUp(
        root: (_) async => throw const FileSystemException('no root'),
        handler: (options) => _fullBody([1]),
      );
      try {
        await expectLater(
          harness.downloader.restoreIndex(),
          throwsA(isA<StateError>()),
        );
      } finally {
        await harness.dispose();
      }
    });
  });

  group('FWD DownloadNotifier 恢复屏障、会话切换与目录', () {
    test('恢复前入队只登记等待项，ready 后按原序交给引擎；已完成键结束等待', () async {
      final gate = Completer<void>();
      late String serverUrl;
      final harness = await _setUpProvider(
        root: (path) async {
          await gate.future;
          return path;
        },
        seed: (root, url) async {
          serverUrl = url;
          await _seedRecords(root, [
            _record(url, animeId: 9, episodeId: 26, epNumber: 4),
          ]);
        },
      );
      try {
        final notifier = harness.notifier;
        final f23 = notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 23, epNumber: 1),
          animeTitle: _animeTitle,
        );
        final f24 = notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 24, epNumber: 2),
          animeTitle: _animeTitle,
        );
        final f25 = notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 25, epNumber: 3),
          animeTitle: _animeTitle,
        );
        final f26 = notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 26, epNumber: 4),
          animeTitle: _animeTitle,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          harness.state[DownloadKey(serverUrl, 23)]?.status,
          DownloadStatus.queued,
        );
        expect(
          notifier.entriesFor(serverUrl).map((e) => e.episode.id),
          [23, 24, 25, 26],
        );
        expect(notifier.entriesFor(serverUrl).first.animeTitle, _animeTitle);
        // 恢复完成前不启动任何新文件写入。
        expect(harness.server.requests, isEmpty);
        final dir = _expectedDir(harness.tempDir.path, serverUrl);
        expect(
          Directory(dir).listSync().map((e) => e.path.split('/').last),
          ['9_26.mp4'],
        );

        await notifier.cancel(serverUrl, 25);
        await f25.timeout(const Duration(seconds: 5));
        expect(
          harness.state[DownloadKey(serverUrl, 25)]?.status,
          DownloadStatus.idle,
        );

        gate.complete();
        await notifier.ready;
        await Future.wait([f23, f24, f26]).timeout(const Duration(seconds: 5));
        expect(harness.server.requests.map((r) => r.episodeId), [23, 24]);
        expect(
          harness.server.requests.map((r) => r.authorization),
          everyElement('Bearer jwt-token'),
        );
        for (final id in [23, 24, 26]) {
          expect(
            harness.state[DownloadKey(serverUrl, id)]?.status,
            DownloadStatus.completed,
          );
        }
        expect(
          harness.state[DownloadKey(serverUrl, 25)]?.status,
          DownloadStatus.idle,
        );
      } finally {
        await harness.dispose();
      }
    });

    test('恢复前切换会话：等待项移除并结束，ready 后不发请求', () async {
      final gate = Completer<void>();
      final harness = await _setUpProvider(
        root: (path) async {
          await gate.future;
          return path;
        },
      );
      try {
        final serverUrl = harness.server.url;
        final waiting = harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        harness.switchTo(_authAt(serverUrl, userId: 2, token: 'jwt-b'));
        await waiting.timeout(const Duration(seconds: 5));
        expect(
          harness.state[DownloadKey(serverUrl, 23)]?.status,
          DownloadStatus.idle,
        );
        expect(harness.notifier.entriesFor(serverUrl), isEmpty);
        gate.complete();
        await harness.notifier.ready;
        await pumpEventQueue();
        expect(harness.server.requests, isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    test('队列换服：切到其他服务器立即清除活动与排队任务，排队项 0 请求', () async {
      final hold = Completer<void>();
      final harness = await _setUpProvider();
      try {
        final serverUrl = harness.server.url;
        harness.server.onRequest = (request) async {
          final response = request.response;
          response.headers.contentType = ContentType.binary;
          response.contentLength = 10;
          response.add([1, 2, 3, 4]);
          await response.flush();
          await hold.future;
          await response.close();
        };
        await harness.notifier.ready;
        final active = harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        final queued = harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 24, epNumber: 2),
          animeTitle: _animeTitle,
        );
        await _until(
          () => harness.server.requests.length == 1,
          reason: '活动任务请求',
        );
        harness.switchTo(_authAt('http://10.0.0.2:8080', userId: 1));
        expect(
          harness.state[DownloadKey(serverUrl, 23)]?.status,
          DownloadStatus.idle,
        );
        expect(
          harness.state[DownloadKey(serverUrl, 24)]?.status,
          DownloadStatus.idle,
        );
        expect(harness.notifier.entriesFor(serverUrl), isEmpty);
        await Future.wait([active, queued]).timeout(const Duration(seconds: 5));
        hold.complete();
        await pumpEventQueue();
        expect(harness.server.requests.map((r) => r.episodeId), [23]);
      } finally {
        if (!hold.isCompleted) hold.complete();
        await harness.dispose();
      }
    });

    test('恢复失败：ready 为 StateError，等待项释放为可重试失败；重建 provider 后恢复',
        () async {
      var rootAvailable = false;
      final harness = await _setUpProvider(
        root: (path) async {
          if (!rootAvailable) {
            throw const FileSystemException('no root');
          }
          return path;
        },
      );
      try {
        final serverUrl = harness.server.url;
        final waiting = harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        await expectLater(harness.notifier.ready, throwsA(isA<StateError>()));
        await waiting.timeout(const Duration(seconds: 5));
        final state = harness.state[DownloadKey(serverUrl, 23)];
        expect(state?.status, DownloadStatus.failed);
        expect(state?.errorMessage, contains('下载目录不可用'));
        final entries = harness.notifier.entriesFor(serverUrl);
        expect(entries.single.episode.id, 23);
        expect(entries.single.task.status, DownloadStatus.failed);
        expect(harness.server.requests, isEmpty);

        rootAvailable = true;
        harness.container.invalidate(downloadsRootProvider);
        harness.container.invalidate(downloadProvider);
        await harness.notifier.ready;
        await harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        expect(
          harness.state[DownloadKey(serverUrl, 23)]?.status,
          DownloadStatus.completed,
        );
      } finally {
        await harness.dispose();
      }
    });

    test('只 watch 状态时恢复失败不产生未捕获异常', () async {
      final harness = await _setUpProvider(
        root: (_) async => throw const FileSystemException('no root'),
      );
      try {
        expect(harness.state, isEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(harness.state, isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    test('entriesFor 每键一行、排序与异服过滤；localEpisodes 仅命中文件；retry 仅限失败',
        () async {
      late String serverUrl;
      const otherServer = 'http://10.0.0.2:8080';
      final harness = await _setUpProvider(
        seed: (root, url) async {
          serverUrl = url;
          await _seedRecords(root, [
            _record(url, animeId: 9, episodeId: 23, epNumber: 2, fileSize: 5),
            _record(url, animeId: 5, episodeId: 40, epNumber: 1, fileSize: 7),
            _record(otherServer, animeId: 9, episodeId: 23, epNumber: 2),
          ]);
        },
      );
      try {
        await harness.notifier.ready;
        harness.server.onRequest = (request) async {
          request.response.statusCode = 404;
          await request.response.close();
        };
        await harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 22, epNumber: 1),
          animeTitle: _animeTitle,
        );
        // 完成键重复入队不再请求。
        await harness.notifier.enqueue(
          serverUrl: serverUrl,
          episode: _episode(id: 23, epNumber: 2),
          animeTitle: _animeTitle,
        );
        expect(harness.server.requests, hasLength(1));

        final entries = harness.notifier.entriesFor(serverUrl);
        expect(entries.map((e) => e.episode.id), [40, 22, 23]);
        expect(entries.map((e) => e.task.status), [
          DownloadStatus.completed,
          DownloadStatus.failed,
          DownloadStatus.completed,
        ]);
        final completedBytes = entries
            .where((e) => e.record != null)
            .fold<int>(0, (sum, e) => sum + e.record!.fileSize);
        expect(completedBytes, 12);
        expect(() => entries.add(entries.first), throwsUnsupportedError);
        expect(
          harness.notifier.entriesFor(otherServer).map((e) => e.episode.id),
          [23],
        );

        expect(
          harness.notifier.localEpisodes(serverUrl, 9).map((e) => e.id),
          [23],
        );
        final local = harness.notifier.localEpisodes(serverUrl, 9).single;
        expect(local.title, '');
        expect(local.duration, 0);
        expect(local.filePath, '9_23.mp4');
        final dir = _expectedDir(harness.tempDir.path, serverUrl);
        await File('$dir/9_23.mp4').delete();
        expect(harness.notifier.localEpisodes(serverUrl, 9), isEmpty);

        // 重试已完成键无效果；失败键从当前身份新建任务。
        await harness.notifier.retry(DownloadKey(serverUrl, 40));
        expect(harness.server.requests, hasLength(1));
        harness.server.onRequest = null;
        await harness.notifier.retry(DownloadKey(serverUrl, 22));
        expect(harness.server.requests, hasLength(2));
        expect(
          harness.state[DownloadKey(serverUrl, 22)]?.status,
          DownloadStatus.completed,
        );
        expect(
          harness.notifier
              .entriesFor(serverUrl)
              .where((e) => e.episode.id == 22)
              .single
              .record
              ?.fileName,
          '9_22.mp4',
        );
      } finally {
        await harness.dispose();
      }
    });

    test('恢复前 delete 等 ready 后复核并删除已完成文件与索引', () async {
      final gate = Completer<void>();
      late String serverUrl;
      final harness = await _setUpProvider(
        root: (path) async {
          await gate.future;
          return path;
        },
        seed: (root, url) async {
          serverUrl = url;
          await _seedRecords(root, [
            _record(url, animeId: 9, episodeId: 23, epNumber: 1),
          ]);
        },
      );
      try {
        var deleted = false;
        final deleting = harness.notifier
            .delete(serverUrl, 23)
            .then((_) => deleted = true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(deleted, isFalse);
        gate.complete();
        await deleting.timeout(const Duration(seconds: 5));
        final root = harness.tempDir.path;
        final dir = _expectedDir(root, serverUrl);
        expect(await File('$dir/9_23.mp4').exists(), isFalse);
        final index = File('$root/downloads/index.json');
        expect(DownloadIndexCodec.decode(await index.readAsString()), isEmpty);
        expect(
          harness.state[DownloadKey(serverUrl, 23)]?.status,
          DownloadStatus.idle,
        );
        expect(harness.notifier.localFilePath(serverUrl, 23), isNull);
      } finally {
        await harness.dispose();
      }
    });

    test('损坏索引经 provider 恢复：保留正式视频、清理 .part，ready 正常完成', () async {
      late String serverUrl;
      final harness = await _setUpProvider(
        seed: (root, url) async {
          serverUrl = url;
          final dir = _expectedDir(root, url);
          await Directory(dir).create(recursive: true);
          await File('$dir/9_23.mp4').writeAsBytes([1, 2, 3]);
          await File('$dir/9_24.mp4.part').writeAsBytes([1]);
          await File('$root/downloads/index.json').writeAsString('{"vers');
        },
      );
      try {
        await harness.notifier.ready;
        final dir = _expectedDir(harness.tempDir.path, serverUrl);
        expect(await File('$dir/9_23.mp4').exists(), isTrue);
        expect(await File('$dir/9_24.mp4.part').exists(), isFalse);
        expect(harness.notifier.entriesFor(serverUrl), isEmpty);
      } finally {
        await harness.dispose();
      }
    });

    test('应用退出：dispose 结束恢复前的等待项', () async {
      final gate = Completer<void>();
      final harness = await _setUpProvider(
        root: (path) async {
          await gate.future;
          return path;
        },
      );
      try {
        final waiting = harness.notifier.enqueue(
          serverUrl: harness.server.url,
          episode: _episode(),
          animeTitle: _animeTitle,
        );
        harness.container.dispose();
        await waiting.timeout(const Duration(seconds: 5));
        gate.complete();
        await pumpEventQueue();
        expect(harness.server.requests, isEmpty);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await harness.server.close();
        try {
          await harness.tempDir.delete(recursive: true);
        } catch (_) {
          // 临时目录清理失败不影响断言。
        }
      }
    });
  });
}
