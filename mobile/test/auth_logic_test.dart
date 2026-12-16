import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/models/session_stamp.dart';

// 每个请求挂起到测试放行，用于模拟「请求在途期间会话已切换」。
class _GatedAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = <RequestOptions>[];
  final List<Completer<ResponseBody>> _pending = <Completer<ResponseBody>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    final completer = Completer<ResponseBody>();
    _pending.add(completer);
    return completer.future;
  }

  void respond(int index, Object body, {int statusCode = 200}) {
    _pending[index].complete(
      ResponseBody.fromString(
        jsonEncode(body),
        statusCode,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>['application/json'],
        },
      ),
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('ApiClient.normalizeServerUrl', () {
    test('prepends http:// when protocol is missing', () {
      expect(
        ApiClient.normalizeServerUrl('192.168.1.100:8080'),
        'http://192.168.1.100:8080',
      );
    });

    test('preserves https and strips trailing slashes', () {
      expect(
        ApiClient.normalizeServerUrl('https://fan.example.com/'),
        'https://fan.example.com',
      );
    });

    test('strips multiple trailing slashes', () {
      expect(
        ApiClient.normalizeServerUrl('http://localhost:8080///'),
        'http://localhost:8080',
      );
    });

    test('trims whitespace', () {
      expect(
        ApiClient.normalizeServerUrl('  http://localhost:8080  '),
        'http://localhost:8080',
      );
    });

    test('throws FormatException for empty string', () {
      expect(
        () => ApiClient.normalizeServerUrl(''),
        throwsA(isA<FormatException>()),
      );
    });

    test('throws FormatException for whitespace only', () {
      expect(
        () => ApiClient.normalizeServerUrl('   '),
        throwsA(isA<FormatException>()),
      );
    });

    test('throws FormatException for no host', () {
      expect(
        () => ApiClient.normalizeServerUrl('http://'),
        throwsA(isA<FormatException>()),
      );
    });
  });
  group('ApiClient unauthorized ownership', () {
    late _GatedAdapter adapter;
    late ApiClient client;
    late int unauthorizedCalls;

    const unauthorizedEnvelope = <String, dynamic>{
      'code': 2001,
      'message': '登录状态已失效',
      'data': null,
    };

    setUp(() {
      adapter = _GatedAdapter();
      final dio = Dio();
      dio.httpClientAdapter = adapter;
      client = ApiClient(dio: dio);
      client.configure('http://server-a:8080');
      unauthorizedCalls = 0;
      client.onUnauthorized = () => unauthorizedCalls++;
    });

    Future<Object?> pendingPost({String? token}) {
      return client.dio
          .post<dynamic>(
            'progress/3',
            options: token == null
                ? null
                : Options(headers: {'Authorization': 'Bearer $token'}),
          )
          .then<Object?>((_) => null, onError: (Object error) => error);
    }

    Future<void> flushRequests(int count) async {
      for (var i = 0; i < 20 && adapter.requests.length < count; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests, hasLength(count));
    }

    test('business 2001 on the current session still notifies', () async {
      client.setToken('token-a');
      final result = pendingPost();
      await flushRequests(1);
      adapter.respond(0, unauthorizedEnvelope);
      final error = await result;
      expect(unauthorizedCalls, 1);
      expect((error! as DioException).error, isA<ApiException>());
    });

    test('bare HTTP 401 on the current session still notifies', () async {
      client.setToken('token-a');
      final result = pendingPost();
      await flushRequests(1);
      adapter.respond(0, <String, dynamic>{}, statusCode: 401);
      await result;
      expect(unauthorizedCalls, 1);
    });

    test(
      '401 on a request without token still notifies while no token is set',
      () async {
        final result = pendingPost();
        await flushRequests(1);
        expect(adapter.requests.single.headers['Authorization'], isNull);
        adapter.respond(0, <String, dynamic>{}, statusCode: 401);
        await result;
        expect(unauthorizedCalls, 1);
      },
    );

    test(
      'late 2001 of an old token does not notify after switching account',
      () async {
        client.setToken('token-a');
        final result = pendingPost();
        await flushRequests(1);
        client.setToken('token-b');
        adapter.respond(0, unauthorizedEnvelope);
        final error = await result;
        expect(unauthorizedCalls, 0);
        final apiError = (error! as DioException).error;
        expect(apiError, isA<ApiException>());
        expect((apiError! as ApiException).code, 2001);
      },
    );

    test(
      'late bare 401 of an old token does not notify after switching account',
      () async {
        client.setToken('token-a');
        final result = pendingPost();
        await flushRequests(1);
        client.setToken('token-b');
        adapter.respond(0, unauthorizedEnvelope, statusCode: 401);
        final error = await result;
        expect(unauthorizedCalls, 0);
        expect((error! as DioException).response?.statusCode, 401);
      },
    );

    test(
      'late 2001 from the previous server does not notify after switching server',
      () async {
        client.setToken('token-a');
        final result = pendingPost();
        await flushRequests(1);
        client.configure('http://server-b:8080');
        adapter.respond(0, unauthorizedEnvelope);
        await result;
        expect(unauthorizedCalls, 0);
      },
    );

    test(
      'request-scoped token notifies only when it equals the current session token',
      () async {
        client.setToken('token-b');
        final stale = pendingPost(token: 'token-a');
        final current = pendingPost(token: 'token-b');
        await flushRequests(2);
        adapter.respond(0, unauthorizedEnvelope);
        await stale;
        expect(unauthorizedCalls, 0);
        adapter.respond(1, unauthorizedEnvelope);
        await current;
        expect(unauthorizedCalls, 1);
      },
    );
  });
  group('FWM ApiClient 请求归属与跨服隔离', () {
    late _GatedAdapter adapter;
    late ApiClient client;
    late int unauthorizedCalls;

    const unauthorizedEnvelope = <String, dynamic>{
      'code': 2001,
      'message': '登录状态已失效',
      'data': null,
    };
    const okEnvelope = <String, dynamic>{
      'code': 0,
      'message': 'ok',
      'data': null,
    };

    setUp(() {
      adapter = _GatedAdapter();
      final dio = Dio();
      dio.httpClientAdapter = adapter;
      client = ApiClient(dio: dio);
      client.configure('http://server-a:8080');
      unauthorizedCalls = 0;
      client.onUnauthorized = () => unauthorizedCalls++;
    });

    Future<Object?> pendingGet(String path, {String? token}) {
      return client.dio
          .get<dynamic>(
            path,
            options: token == null
                ? null
                : Options(headers: {'Authorization': 'Bearer $token'}),
          )
          .then<Object?>((_) => null, onError: (Object error) => error);
    }

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('matchesSession 比较规范地址与票据，不比较代次与用户', () {
      client.setToken('token-a');
      const stamp = SessionStamp(
        serverUrl: 'http://server-a:8080',
        userId: 7,
        token: 'token-a',
        generation: 5,
      );
      expect(client.matchesSession(stamp), isTrue);
      expect(
        client.matchesSession(
          const SessionStamp(
            serverUrl: 'http://server-a:8080',
            userId: 8,
            token: 'token-a',
            generation: 7,
          ),
        ),
        isTrue,
      );
      expect(
        client.matchesSession(
          const SessionStamp(
            serverUrl: 'http://server-a:8080',
            userId: 7,
            token: 'token-b',
            generation: 5,
          ),
        ),
        isFalse,
      );
      client.configure('http://server-b:8080/');
      expect(client.matchesSession(stamp), isFalse);
      client.configure('http://server-a:8080///');
      expect(client.matchesSession(stamp), isTrue);
      client.setToken(null);
      expect(client.matchesSession(stamp), isFalse);
    });

    test('组装后发出前换票据：旧请求以 cancel 终止，不会带上新 token', () async {
      client.setToken('token-a');
      final result = pendingGet('auth/me');
      client.setToken('token-b');
      final error = await result;
      await settle();
      expect(adapter.requests, isEmpty);
      expect(error, isA<DioException>());
      expect((error! as DioException).type, DioExceptionType.cancel);
      expect(unauthorizedCalls, 0);
    });

    test('组装后发出前换服务器：旧请求以 cancel 终止，不发往新服务器', () async {
      client.setToken('token-a');
      final result = pendingGet('progress/3', token: 'token-a');
      client.configure('http://server-b:8080');
      final error = await result;
      await settle();
      expect(adapter.requests, isEmpty);
      expect((error! as DioException).type, DioExceptionType.cancel);
    });

    test('同代同源注入当前票据，显式票据不被覆盖', () async {
      client.setToken('token-a');
      final implicit = pendingGet('auth/me');
      final explicit = pendingGet('progress/3', token: 'token-old');
      for (var i = 0; i < 20 && adapter.requests.length < 2; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests, hasLength(2));
      expect(adapter.requests[0].headers['Authorization'], 'Bearer token-a');
      expect(adapter.requests[1].headers['Authorization'], 'Bearer token-old');
      expect(
        adapter.requests[0].uri.toString(),
        'http://server-a:8080/api/auth/me',
      );
      adapter.respond(0, okEnvelope);
      adapter.respond(1, okEnvelope);
      expect(await implicit, isNull);
      expect(await explicit, isNull);
    });

    test('切换后新组装的请求只带新票据', () async {
      client.setToken('token-a');
      client.setToken('token-b');
      final result = pendingGet('auth/me');
      for (var i = 0; i < 20 && adapter.requests.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(
        adapter.requests.single.headers['Authorization'],
        'Bearer token-b',
      );
      adapter.respond(0, okEnvelope);
      expect(await result, isNull);
    });

    test('绝对地址指向其他主机时不注入默认票据', () async {
      client.setToken('token-a');
      final result = pendingGet('http://elsewhere:9000/file');
      for (var i = 0; i < 20 && adapter.requests.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests.single.headers['Authorization'], isNull);
      adapter.respond(0, okEnvelope);
      await result;
    });

    test('A 代请求跨过 B 代后票据切回同值：迟到 401/2001 均不通知', () async {
      client.setToken('token-a');
      final business = pendingGet('auth/me');
      final bare = pendingGet('auth/me');
      for (var i = 0; i < 20 && adapter.requests.length < 2; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests, hasLength(2));
      client.setToken('token-b');
      client.setToken('token-a');
      adapter.respond(0, unauthorizedEnvelope);
      adapter.respond(1, unauthorizedEnvelope, statusCode: 401);
      final businessError = await business;
      final bareError = await bare;
      expect(unauthorizedCalls, 0);
      expect(
        ((businessError! as DioException).error! as ApiException).code,
        2001,
      );
      expect((bareError! as DioException).response?.statusCode, 401);
    });

    test('旧无鉴权请求的迟到 401 不能踢掉新登录', () async {
      final login = pendingGet('auth/login');
      for (var i = 0; i < 20 && adapter.requests.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests.single.headers['Authorization'], isNull);
      client.setToken('token-new');
      adapter.respond(0, <String, dynamic>{}, statusCode: 401);
      await login;
      expect(unauthorizedCalls, 0);
    });

    test('当前代请求的 401 与 2001 仍复核后通知', () async {
      client.setToken('token-a');
      final business = pendingGet('auth/me');
      final bare = pendingGet('auth/me');
      for (var i = 0; i < 20 && adapter.requests.length < 2; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      adapter.respond(0, unauthorizedEnvelope);
      await business;
      expect(unauthorizedCalls, 1);
      adapter.respond(1, <String, dynamic>{}, statusCode: 401);
      await bare;
      expect(unauthorizedCalls, 2);
    });
  });

  group('R22-2 ApiClient 规范化 URI 判定请求归属', () {
    late _GatedAdapter adapter;
    late ApiClient client;

    const okEnvelope = <String, dynamic>{
      'code': 0,
      'message': 'ok',
      'data': null,
    };

    setUp(() {
      adapter = _GatedAdapter();
      final dio = Dio();
      dio.httpClientAdapter = adapter;
      client = ApiClient(dio: dio);
    });

    // 发出一次请求，返回发到适配器时的 Authorization 头。
    Future<Object?> authorizationFor(String path) async {
      final before = adapter.requests.length;
      final result = client.dio
          .get<dynamic>(path)
          .then<Object?>((_) => null, onError: (Object error) => error);
      for (var i = 0; i < 20 && adapter.requests.length == before; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(adapter.requests, hasLength(before + 1));
      final header = adapter.requests.last.headers['Authorization'];
      adapter.respond(before, okEnvelope);
      await result;
      return header;
    }

    for (final server in <String>[
      'https://example.test:443',
      'https://EXAMPLE.test',
      'http://localhost:80',
      'HTTPS://Example.Test:443/',
    ]) {
      test('R22-2 合法地址 $server 的相对请求携带票据', () async {
        client.configure(server);
        client.setToken('token-a');
        expect(await authorizationFor('auth/me'), 'Bearer token-a');
      });
    }

    test('R22-2 绝对地址按协议/主机/有效端口/API 路径边界判定', () async {
      client.configure('https://example.test:443');
      client.setToken('token-a');
      // 同源（默认端口省略或显式、主机大小写不同）且在 /api 边界内：注入。
      expect(
        await authorizationFor('https://example.test/api/auth/me'),
        'Bearer token-a',
      );
      expect(
        await authorizationFor('https://Example.TEST:443/api/auth/me'),
        'Bearer token-a',
      );
      expect(
        await authorizationFor('https://example.test/api'),
        'Bearer token-a',
      );
      // 跨服隔离：协议、主机、端口任一不同均不注入。
      expect(await authorizationFor('http://example.test/api/auth/me'), isNull);
      expect(
        await authorizationFor('https://example.test:8443/api/auth/me'),
        isNull,
      );
      expect(await authorizationFor('https://other.test/api/auth/me'), isNull);
      // 路径边界：/apix 与 API 之外的路径不注入。
      expect(await authorizationFor('https://example.test/apix/x'), isNull);
      expect(await authorizationFor('https://example.test/file'), isNull);
    });

    test('R22-2 http 默认端口：显式 80 与省略等价，8080 仍隔离', () async {
      client.configure('http://localhost');
      client.setToken('token-a');
      expect(
        await authorizationFor('http://localhost:80/api/auth/me'),
        'Bearer token-a',
      );
      expect(
        await authorizationFor('http://localhost:8080/api/auth/me'),
        isNull,
      );
      expect(
        await authorizationFor('https://localhost/api/auth/me'),
        isNull,
      );
    });

    test('R22-2 会话代次保护不变：组装后换票据的旧请求仍被取消', () async {
      client.configure('https://example.test:443');
      client.setToken('token-a');
      final result = client.dio
          .get<dynamic>('auth/me')
          .then<Object?>((_) => null, onError: (Object error) => error);
      client.setToken('token-b');
      final error = await result;
      expect(adapter.requests, isEmpty);
      expect((error! as DioException).type, DioExceptionType.cancel);
    });
  });
}
