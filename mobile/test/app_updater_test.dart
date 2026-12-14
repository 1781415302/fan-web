import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fan_web/services/app_updater.dart';

const _listUrl = 'https://api.github.com/repos/1781415302/fan-web/releases';

String _pageUrl(int page) => '$_listUrl?per_page=100&page=$page';

/// 测试本地 Dio adapter：按固定 URL 返回预置页，禁止任何真实网络请求。
class _ReleasesAdapter implements HttpClientAdapter {
  _ReleasesAdapter(this.handler);

  Future<ResponseBody> Function(RequestOptions options) handler;
  final List<RequestOptions> requests = <RequestOptions>[];
  int closeCalls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {
    closeCalls++;
  }
}

ResponseBody _json(
  Object? data, {
  int statusCode = 200,
  Map<String, List<String>> headers = const {},
}) {
  return ResponseBody.fromString(
    jsonEncode(data),
    statusCode,
    headers: <String, List<String>>{
      Headers.contentTypeHeader: <String>['application/json'],
      ...headers,
    },
  );
}

Map<String, Object?> _asset(
  String name, {
  String? url,
  int size = 100,
}) => <String, Object?>{
  'name': name,
  'browser_download_url':
      url ?? 'https://github.com/1781415302/fan-web/releases/download/x/$name',
  'size': size,
};

Map<String, Object?> _release(
  String tag, {
  bool apk = false,
  bool server = false,
  bool sums = false,
  bool draft = false,
  bool prerelease = false,
  String? body,
  List<Map<String, Object?>> extra = const [],
}) {
  return <String, Object?>{
    'tag_name': tag,
    'draft': draft,
    'prerelease': prerelease,
    'body': body ?? 'notes $tag',
    'assets': <Map<String, Object?>>[
      if (server) _asset('fan-web-server-linux-amd64'),
      if (apk)
        _asset(
          'fan-web-app-$tag.apk',
          url:
              'https://github.com/1781415302/fan-web/releases/download/$tag/fan-web-app-$tag.apk',
          size: 4242,
        ),
      if (sums)
        _asset(
          'SHA256SUMS.txt',
          url:
              'https://github.com/1781415302/fan-web/releases/download/$tag/SHA256SUMS.txt',
        ),
      ...extra,
    ],
  };
}

/// 生成一整页仅含服务端附件的填充 Release（标签互不相同且低于测试版本）。
List<Map<String, Object?>> _fillerPage(int page) =>
    List.generate(100, (k) => _release('v0.$page.$k', server: true));

(Dio, _ReleasesAdapter) _dioWithPages(Map<int, ResponseBody Function()> pages) {
  final adapter = _ReleasesAdapter((options) async {
    final page = int.parse(options.uri.queryParameters['page']!);
    expect(options.uri.toString(), _pageUrl(page));
    final build = pages[page];
    if (build == null) fail('unexpected page $page request');
    return build();
  });
  final dio = Dio()..httpClientAdapter = adapter;
  return (dio, adapter);
}

void main() {
  group('isSha256SumsAssetName', () {
    test('exact names match case-insensitively', () {
      expect(isSha256SumsAssetName('SHA256SUMS.txt'), isTrue);
      expect(isSha256SumsAssetName('sha256sums'), isTrue);
      expect(isSha256SumsAssetName('SHA256SUMS'), isTrue);
    });

    test('loose or prefixed names do not match', () {
      expect(isSha256SumsAssetName('sha256-evil.txt'), isFalse);
      expect(isSha256SumsAssetName('sha256sums.txt.sig'), isFalse);
      expect(isSha256SumsAssetName('my-sha256sums.txt'), isFalse);
      expect(isSha256SumsAssetName(''), isFalse);
    });
  });

  group('downloadAndInstallApk fail-closed without SHA256SUMS', () {
    test('missing sha256sumsUrl throws ApkIntegrityException', () async {
      await expectLater(
        downloadAndInstallApk('https://x/fan-web-app-v1.0.0.apk'),
        throwsA(
          isA<ApkIntegrityException>().having(
            (e) => e.toString(),
            'message',
            contains('SHA256SUMS.txt'),
          ),
        ),
      );
    });

    test('empty sha256sumsUrl throws ApkIntegrityException', () async {
      await expectLater(
        downloadAndInstallApk(
          'https://x/fan-web-app-v1.0.0.apk',
          sha256sumsUrl: '',
        ),
        throwsA(
          isA<ApkIntegrityException>().having(
            (e) => e.toString(),
            'message',
            contains('SHA256SUMS.txt'),
          ),
        ),
      );
    });
  });

  group('FWJ selectAppRelease 表驱动向量', () {
    test('无本端：只有服务端发布时返回空结果', () {
      final r = selectAppRelease('v1.5.4', [
        _release('v1.6.0', server: true, sums: true),
        _release('v1.5.9', server: true),
      ]);
      expect(r.hasUpdate, isFalse);
      expect(r.currentVersion, 'v1.5.4');
      expect(r.latestVersion, '');
      expect(r.releaseNotes, '');
      expect(r.downloadUrl, isNull);
      expect(r.downloadSize, isNull);
      expect(r.sha256sumsUrl, isNull);
    });

    test('空列表等同无本端', () {
      final r = selectAppRelease('v1.5.4', const []);
      expect(r.hasUpdate, isFalse);
      expect(r.latestVersion, '');
    });

    test('契约例：v1.6.0 仅服务端、v1.5.5 仅 APK，v1.5.4 选 v1.5.5', () {
      final list = [
        _release('v1.6.0', server: true, sums: true),
        _release('v1.5.5', apk: true, sums: true),
        _release('v1.5.4', apk: true, server: true, sums: true),
      ];
      final r = selectAppRelease('v1.5.4', list);
      expect(r.hasUpdate, isTrue);
      expect(r.latestVersion, 'v1.5.5');
      expect(r.releaseNotes, 'notes v1.5.5');
      expect(
        r.downloadUrl,
        'https://github.com/1781415302/fan-web/releases/download/v1.5.5/fan-web-app-v1.5.5.apk',
      );
      expect(r.downloadSize, 4242);
      expect(
        r.sha256sumsUrl,
        'https://github.com/1781415302/fan-web/releases/download/v1.5.5/SHA256SUMS.txt',
      );
      // 当前已装 1.5.5 时不提示。
      final same = selectAppRelease('v1.5.5', list);
      expect(same.hasUpdate, isFalse);
      expect(same.latestVersion, 'v1.5.5');
    });

    test('仅另一端：较高 tag 只有服务端附件不挡住较低 APK 版本', () {
      final r = selectAppRelease('v1.0.0', [
        _release('v2.0.0', server: true),
        _release('v1.9.0', server: true, sums: true),
        _release('v1.2.0', apk: true, sums: true),
      ]);
      expect(r.hasUpdate, isTrue);
      expect(r.latestVersion, 'v1.2.0');
    });

    test('混发：同一 Release 同时带服务端、APK 与校验和', () {
      final r = selectAppRelease('v1.6.9', [
        _release('v1.7.0', apk: true, server: true, sums: true),
      ]);
      expect(r.hasUpdate, isTrue);
      expect(r.latestVersion, 'v1.7.0');
      expect(r.sha256sumsUrl, contains('/v1.7.0/SHA256SUMS.txt'));
    });

    test('乱序：v1.10.0 高于 v1.9.9（按三段数值而非字典序）', () {
      for (final list in [
        [
          _release('v1.9.9', apk: true, sums: true),
          _release('v1.10.0', apk: true, sums: true),
        ],
        [
          _release('v1.10.0', apk: true, sums: true),
          _release('v1.9.9', apk: true, sums: true),
        ],
      ]) {
        final r = selectAppRelease('v1.9.8', list);
        expect(r.latestVersion, 'v1.10.0');
        expect(r.downloadUrl, endsWith('fan-web-app-v1.10.0.apk'));
      }
    });

    test('预发布、草稿与非标准 tag 一律排除', () {
      final r = selectAppRelease('v1.0.0', [
        _release('v3.0.0', apk: true, sums: true, prerelease: true),
        _release('v3.0.1', apk: true, sums: true, draft: true),
        _release('v1.05.0', apk: true, sums: true),
        _release('v2.0', apk: true, sums: true),
        _release('2.1.0', apk: true, sums: true),
        _release('V2.2.0', apk: true, sums: true),
        _release('v2.3.0-beta', apk: true, sums: true),
        _release('v2147483648.0.0', apk: true, sums: true),
        _release('v1.1.0', apk: true, sums: true),
      ]);
      expect(r.latestVersion, 'v1.1.0');
      expect(r.hasUpdate, isTrue);
    });

    test('段值上限 2147483647 本身合法', () {
      final r = selectAppRelease('v1.0.0', [
        _release('v2147483647.0.0', apk: true, sums: true),
      ]);
      expect(r.latestVersion, 'v2147483647.0.0');
    });

    test('APK 文件名必须精确为 fan-web-app-<完整tag>.apk', () {
      final r = selectAppRelease('v1.0.0', [
        _release(
          'v1.3.0',
          sums: true,
          extra: [_asset('fan-web-app-v1.2.0.apk')],
        ),
        _release(
          'v1.2.9',
          sums: true,
          extra: [_asset('fan-web-app-1.2.9.apk')],
        ),
        _release('v1.1.0', apk: true, sums: true),
      ]);
      expect(r.latestVersion, 'v1.1.0');
    });

    test('相同/较旧版本不提示，沿用 isNewerVersion 的 dev、无 v 与构建后缀规则', () {
      final list = [_release('v1.5.5', apk: true, sums: true)];
      for (final current in [
        'v1.5.5',
        '1.5.5',
        'v1.5.5+9',
        '1.5.5-beta',
        'v1.6.0',
      ]) {
        final r = selectAppRelease(current, list);
        expect(r.hasUpdate, isFalse, reason: current);
        expect(r.currentVersion, current);
        expect(r.latestVersion, 'v1.5.5');
      }
      expect(selectAppRelease('dev', list).hasUpdate, isTrue);
      expect(selectAppRelease('1.5.4', list).hasUpdate, isTrue);
    });

    test('缺校验：仍显示目标版本但 sha256sumsUrl 为空，且不借用其他 Release 的校验和', () async {
      final r = selectAppRelease('v1.5.0', [
        _release('v1.6.0', server: true, sums: true),
        _release('v1.5.5', apk: true),
        _release('v1.5.4', apk: true, sums: true),
      ]);
      expect(r.hasUpdate, isTrue);
      expect(r.latestVersion, 'v1.5.5');
      expect(r.sha256sumsUrl, isNull);
      // 下载前拒绝，不会发起下载。
      await expectLater(
        downloadAndInstallApk(
          r.downloadUrl!,
          expectedSize: r.downloadSize,
          sha256sumsUrl: r.sha256sumsUrl,
        ),
        throwsA(isA<ApkIntegrityException>()),
      );
    });

    test('校验和名大小写不敏感精确匹配', () {
      final r = selectAppRelease('v1.0.0', [
        _release(
          'v1.1.0',
          apk: true,
          extra: [
            _asset('sha256sums-evil.txt', url: 'https://evil/x'),
            _asset('sha256sums', url: 'https://github.com/s/sha256sums'),
          ],
        ),
      ]);
      expect(r.sha256sumsUrl, 'https://github.com/s/sha256sums');
    });

    test('重复资产：APK 或校验和重复报异常，不降级到较低 Release', () {
      expect(
        () => selectAppRelease('v1.0.0', [
          _release(
            'v1.2.0',
            apk: true,
            sums: true,
            extra: [_asset('fan-web-app-v1.2.0.apk')],
          ),
          _release('v1.1.0', apk: true, sums: true),
        ]),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => selectAppRelease('v1.0.0', [
          _release(
            'v1.2.0',
            apk: true,
            sums: true,
            extra: [_asset('sha256sums')],
          ),
          _release('v1.1.0', apk: true, sums: true),
        ]),
        throwsA(isA<FormatException>()),
      );
    });

    test('目标下载地址为空或非 HTTPS 报异常', () {
      for (final url in [
        '',
        'http://github.com/a.apk',
        'ftp://x/a.apk',
        'not a url',
      ]) {
        expect(
          () => selectAppRelease('v1.0.0', [
            _release(
              'v1.2.0',
              sums: true,
              extra: [_asset('fan-web-app-v1.2.0.apk', url: url)],
            ),
            _release('v1.1.0', apk: true, sums: true),
          ]),
          throwsA(isA<FormatException>()),
          reason: url,
        );
      }
    });

    test('同 tag 重复：内容相同去重，内容不同要求重查', () {
      final a = _release('v1.2.0', apk: true, sums: true);
      final r = selectAppRelease('v1.0.0', [
        a,
        _release('v1.2.0', apk: true, sums: true),
      ]);
      expect(r.latestVersion, 'v1.2.0');
      expect(
        () => selectAppRelease('v1.0.0', [
          a,
          _release('v1.2.0', apk: true, sums: true, body: 'changed'),
        ]),
        throwsA(isA<FormatException>()),
      );
    });

    test('坏结构抛 FormatException', () {
      final bad = <Object?>[
        null,
        'v1.0.0',
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'prerelease': false,
          'body': null,
          'assets': [],
        },
        <String, Object?>{
          'tag_name': 1,
          'draft': false,
          'prerelease': false,
          'body': null,
          'assets': [],
        },
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'draft': false,
          'prerelease': false,
          'body': 3,
          'assets': [],
        },
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'draft': false,
          'prerelease': false,
          'body': null,
          'assets': {},
        },
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'draft': false,
          'prerelease': false,
          'body': null,
          'assets': [
            <String, Object?>{
              'name': 'a',
              'browser_download_url': 'https://x',
              'size': '1',
            },
          ],
        },
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'draft': false,
          'prerelease': false,
          'body': null,
          'assets': ['x'],
        },
      ];
      for (final item in bad) {
        expect(
          () => selectAppRelease('v0.9.0', [
            _release('v1.5.0', apk: true, sums: true),
            item,
          ]),
          throwsA(isA<FormatException>()),
          reason: '$item',
        );
      }
      // body 为 null 合法，releaseNotes 为空串。
      final ok = selectAppRelease('v0.9.0', [
        <String, Object?>{
          'tag_name': 'v1.0.0',
          'draft': false,
          'prerelease': false,
          'body': null,
          'assets': [_asset('fan-web-app-v1.0.0.apk')],
        },
      ]);
      expect(ok.releaseNotes, '');
      expect(ok.latestVersion, 'v1.0.0');
    });
  });

  group('FWJ fetchAppReleases 分页与失败', () {
    test('固定 URL 与 UA/Accept，短页停止，借用 dio 不关闭', () async {
      final (dio, adapter) = _dioWithPages({
        1: () => _json([
          _release('v1.6.0', server: true),
          _release('v1.5.5', apk: true, sums: true),
        ]),
      });
      final r = await fetchAppReleases('v1.5.4', dio);
      expect(r.hasUpdate, isTrue);
      expect(r.latestVersion, 'v1.5.5');
      expect(adapter.requests, hasLength(1));
      final req = adapter.requests.single;
      expect(req.method, 'GET');
      expect(req.uri.toString(), _pageUrl(1));
      expect(req.headers['User-Agent'], 'fan-web-app');
      expect(req.headers['Accept'], 'application/vnd.github+json');
      expect(adapter.closeCalls, 0);
      // 借用的 dio 仍可继续使用。
      await fetchAppReleases('v1.5.4', dio);
      expect(adapter.requests, hasLength(2));
    });

    test('分页：第一页满则取第二页，候选在第二页', () async {
      final (dio, adapter) = _dioWithPages({
        1: () => _json(_fillerPage(1)),
        2: () => _json([_release('v1.2.0', apk: true, sums: true)]),
      });
      final r = await fetchAppReleases('v1.0.0', dio);
      expect(r.latestVersion, 'v1.2.0');
      expect(adapter.requests.map((e) => e.uri.toString()), [
        _pageUrl(1),
        _pageUrl(2),
      ]);
    });

    test('分页：最多 3 页，第三页满且有 next 时按窗口内最高候选处理', () async {
      final page3 = _fillerPage(3)
        ..[99] = _release('v1.3.0', apk: true, sums: true);
      final (dio, adapter) = _dioWithPages({
        1: () => _json(_fillerPage(1)),
        2: () => _json(_fillerPage(2)),
        3: () => _json(
          page3,
          headers: {
            'link': [
              '<$_listUrl?per_page=100&page=4>; rel="next", <$_listUrl?per_page=100&page=9>; rel="last"',
            ],
          },
        ),
      });
      final r = await fetchAppReleases('v1.0.0', dio);
      expect(r.latestVersion, 'v1.3.0');
      expect(r.hasUpdate, isTrue);
      expect(adapter.requests, hasLength(3));
    });

    test('分页：第三页满且有 next 但无本端候选时报检查范围不足', () async {
      final (dio, adapter) = _dioWithPages({
        1: () => _json(_fillerPage(1)),
        2: () => _json(_fillerPage(2)),
        3: () => _json(
          _fillerPage(3),
          headers: {
            'link': ['<$_listUrl?per_page=100&page=4>; rel="next"'],
          },
        ),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('检查范围不足'),
          ),
        ),
      );
      expect(adapter.requests, hasLength(3));
    });

    test('分页：第三页满但无 next 且无候选时返回无本端结果', () async {
      final (dio, _) = _dioWithPages({
        1: () => _json(_fillerPage(1)),
        2: () => _json(_fillerPage(2)),
        3: () => _json(_fillerPage(3)),
      });
      final r = await fetchAppReleases('v1.0.0', dio);
      expect(r.hasUpdate, isFalse);
      expect(r.latestVersion, '');
    });

    test('同 tag 跨页重复：相同去重，不同要求重查', () async {
      final dup = _release('v1.2.0', apk: true, sums: true);
      final page1 = _fillerPage(1)..[99] = dup;
      final (dio, _) = _dioWithPages({
        1: () => _json(page1),
        2: () => _json([dup]),
      });
      expect((await fetchAppReleases('v1.0.0', dio)).latestVersion, 'v1.2.0');

      final (dio2, _) = _dioWithPages({
        1: () => _json(page1),
        2: () =>
            _json([_release('v1.2.0', apk: true, sums: true, body: 'other')]),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio2),
        throwsA(isA<FormatException>()),
      );
    });

    for (final status in [403, 429, 500, 404]) {
      test('限流/非 2xx：HTTP $status 按检查失败', () async {
        final (dio, _) = _dioWithPages({
          1: () =>
              _json({'message': 'API rate limit exceeded'}, statusCode: status),
        });
        await expectLater(
          fetchAppReleases('v1.0.0', dio),
          throwsA(
            isA<DioException>().having(
              (e) => e.response?.statusCode,
              'status',
              status,
            ),
          ),
        );
      });
    }

    test('非数组与非 JSON 按检查失败', () async {
      final (dio, _) = _dioWithPages({
        1: () => _json({'tag_name': 'v9.9.9'}),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio),
        throwsA(isA<FormatException>()),
      );
      final (dio2, _) = _dioWithPages({
        1: () => ResponseBody.fromString('<html>oops</html>', 200),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio2),
        throwsA(isA<FormatException>()),
      );
    });

    test('中断绝不使用部分结果：第二页失败时整体失败', () async {
      final page1 = _fillerPage(1)
        ..[0] = _release('v1.2.0', apk: true, sums: true);
      final (dio, _) = _dioWithPages({
        1: () => _json(page1),
        2: () => _json({'message': 'rate limited'}, statusCode: 429),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio),
        throwsA(isA<DioException>()),
      );
      final (dio2, _) = _dioWithPages({
        1: () => _json(page1),
        2: () => _json([
          <String, Object?>{'tag_name': 'v1.3.0'},
        ]),
      });
      await expectLater(
        fetchAppReleases('v1.0.0', dio2),
        throwsA(isA<FormatException>()),
      );
    });

    test('取消：请求被取消时按检查失败且不使用第一页结果', () async {
      final page1 = _fillerPage(1)
        ..[0] = _release('v1.2.0', apk: true, sums: true);
      final adapter = _ReleasesAdapter((options) async {
        final page = int.parse(options.uri.queryParameters['page']!);
        if (page == 1) return _json(page1);
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'cancel',
        );
      });
      final dio = Dio()..httpClientAdapter = adapter;
      await expectLater(
        fetchAppReleases('v1.0.0', dio),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
    });

    testWidgets('取消：超过 20s 总预算时取消请求并按检查失败', (tester) async {
      final adapter = _ReleasesAdapter(
        (options) => Completer<ResponseBody>().future,
      );
      final dio = Dio()..httpClientAdapter = adapter;
      Object? error;
      var done = false;
      unawaited(
        fetchAppReleases('v1.0.0', dio).then(
          (_) {
            done = true;
          },
          onError: (Object e) {
            error = e;
            done = true;
          },
        ),
      );
      await tester.pump(const Duration(seconds: 19));
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 2));
      expect(done, isTrue);
      expect(
        error,
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      );
    });

    test('检查后换版：再次检查读取新列表，旧结果仍只指向原 Release 的附件', () async {
      var list = <Object?>[_release('v1.2.0', apk: true, sums: true)];
      final adapter = _ReleasesAdapter((options) async => _json(list));
      final dio = Dio()..httpClientAdapter = adapter;
      final first = await fetchAppReleases('v1.0.0', dio);
      list = [
        _release('v1.3.0', apk: true),
        _release('v1.2.0', apk: true, sums: true),
      ];
      final second = await fetchAppReleases('v1.0.0', dio);
      expect(first.latestVersion, 'v1.2.0');
      expect(first.downloadUrl, contains('/v1.2.0/'));
      expect(first.sha256sumsUrl, contains('/v1.2.0/'));
      expect(second.latestVersion, 'v1.3.0');
      expect(second.downloadUrl, contains('/v1.3.0/'));
      // 新版本缺校验和时不回落到旧版本的 SHA256SUMS。
      expect(second.sha256sumsUrl, isNull);
    });
  });
}
