import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fan_web/api/api_client.dart';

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
}
