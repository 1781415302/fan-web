import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fan_web/api/api_client.dart';
import 'package:fan_web/api/progress_api.dart';
import 'package:fan_web/models/anime.dart';
import 'package:fan_web/models/session_stamp.dart';
import 'package:fan_web/models/user.dart';
import 'package:fan_web/providers/anime_provider.dart';
import 'package:fan_web/providers/auth_provider.dart';
import 'package:fan_web/services/progress_outbox.dart';

void main() {
  late ProviderContainer container;
  late ProgressOutbox outbox;
  late ApiClient apiClient;
  late _RecordingProgressApi progressApi;
  late SharedPreferences prefs;

  // 现有进度测试统一注入与 syncAll 参数一致的有效身份：同一个 ApiClient 配置
  // 匹配的地址和 token，另注入固定 AuthState（契约 5.6 第 6 条）。
  ProviderContainer buildContainer(SharedPreferences preferences) {
    return ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        apiClientProvider.overrideWithValue(apiClient),
        progressApiProvider.overrideWithValue(progressApi),
        authProvider.overrideWith(
          () => _SwitchableAuthNotifier(_authFor('http://a', 1, 'token')),
        ),
      ],
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    apiClient = ApiClient()
      ..configure('http://a')
      ..setToken('token');
    progressApi = _RecordingProgressApi(apiClient);
    container = buildContainer(prefs);
    outbox = container.read(progressOutboxProvider);
  });

  tearDown(() {
    container.dispose();
    apiClient.dispose();
  });

  group('ProgressOutbox.save', () {
    test('same episode keeps only latest position', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );
      final pending = await outbox.getPending('http://a', 1);
      expect(pending.length, 1);
      expect(pending.single.position, 200);
    });

    test('watched=true is not overridden by false', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 500,
          watched: true,
          updatedAt: '2026-01-01T00:00:00Z',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );
      final pending = await outbox.getPending('http://a', 1);
      expect(pending.single.watched, isTrue);
      expect(pending.single.position, 100);
    });

    test('concurrent writes preserve records for every episode', () async {
      await Future.wait([
        for (var episodeId = 1; episodeId <= 20; episodeId++)
          outbox.save(
            PendingProgress(
              serverUrl: 'http://a',
              userId: 1,
              episodeId: episodeId,
              position: episodeId * 10,
              watched: false,
              updatedAt:
                  '2026-01-01T00:00:${episodeId.toString().padLeft(2, '0')}Z',
            ),
          ),
      ]);

      final pending = await outbox.getPending('http://a', 1);
      expect(pending.length, 20);
      expect(pending.map((record) => record.episodeId).toSet().length, 20);
    });

    test(
      'an older concurrent write cannot roll back latest position',
      () async {
        await Future.wait([
          outbox.save(
            const PendingProgress(
              serverUrl: 'http://a',
              userId: 1,
              episodeId: 10,
              position: 300,
              watched: false,
              updatedAt: '2026-01-01T00:03:00Z',
            ),
          ),
          outbox.save(
            const PendingProgress(
              serverUrl: 'http://a',
              userId: 1,
              episodeId: 10,
              position: 100,
              watched: true,
              updatedAt: '2026-01-01T00:01:00Z',
            ),
          ),
        ]);

        final pending = await outbox.getPending('http://a', 1);
        expect(pending.single.position, 300);
        expect(pending.single.watched, isTrue);
        expect(pending.single.updatedAt, '2026-01-01T00:03:00Z');
      },
    );
  });

  group('ProgressOutbox.removeIfMatched', () {
    test('removes exact match', () async {
      const record = PendingProgress(
        serverUrl: 'http://a',
        userId: 1,
        episodeId: 10,
        position: 100,
        watched: false,
        updatedAt: '2026-01-01T00:00:00Z',
      );
      await outbox.save(record);
      await outbox.removeIfMatched(record);
      final pending = await outbox.getPending('http://a', 1);
      expect(pending, isEmpty);
    });

    test('does not delete if newer record arrived during send', () async {
      const old = PendingProgress(
        serverUrl: 'http://a',
        userId: 1,
        episodeId: 10,
        position: 100,
        watched: false,
        updatedAt: '2026-01-01T00:00:00Z',
      );
      await outbox.save(old);
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );
      await outbox.removeIfMatched(old);
      final pending = await outbox.getPending('http://a', 1);
      expect(pending.length, 1);
      expect(pending.single.position, 200);
    });
  });

  group('ProgressOutbox isolation', () {
    test('different users are isolated', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 2,
          episodeId: 10,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      final user1 = await outbox.getPending('http://a', 1);
      final user2 = await outbox.getPending('http://a', 2);
      expect(user1.single.position, 100);
      expect(user2.single.position, 200);
    });

    test('different servers are isolated', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://b',
          userId: 1,
          episodeId: 10,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      final serverA = await outbox.getPending('http://a', 1);
      final serverB = await outbox.getPending('http://b', 1);
      expect(serverA.single.position, 100);
      expect(serverB.single.position, 200);
    });
  });

  group('ProgressOutbox.clearForUser', () {
    test('removes only that user records', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 2,
          episodeId: 10,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01',
        ),
      );
      await outbox.clearForUser(1, 'http://a');
      final user1 = await outbox.getPending('http://a', 1);
      final user2 = await outbox.getPending('http://a', 2);
      expect(user1, isEmpty);
      expect(user2.length, 1);
    });
  });

  group('ProgressOutbox.syncAll', () {
    test('concurrent sync calls do not send the same records twice', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 11,
          position: 200,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );

      await Future.wait([
        outbox.syncAll('http://a', 1, 'token'),
        outbox.syncAll('http://a', 1, 'token'),
      ]);

      expect(progressApi.reportedEpisodeIds, [10, 11]);
      expect(progressApi.maxConcurrentReports, 1);
      expect(await outbox.getPending('http://a', 1), isEmpty);
    });

    test(
      'record saved while sending is not removed with stale request',
      () async {
        const oldRecord = PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 100,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        );
        await outbox.save(oldRecord);
        progressApi.pauseReports();

        final sync = outbox.syncAll('http://a', 1, 'token');
        await progressApi.reportStarted.future;
        await outbox.save(
          const PendingProgress(
            serverUrl: 'http://a',
            userId: 1,
            episodeId: 10,
            position: 200,
            watched: false,
            updatedAt: '2026-01-01T00:01:00Z',
          ),
        );
        progressApi.resumeReports();
        await sync;

        final pending = await outbox.getPending('http://a', 1);
        expect(pending.single.position, 200);
      },
    );
  });

  group('ProgressOutbox.syncAll error handling', () {
    const record10 = PendingProgress(
      serverUrl: 'http://a',
      userId: 1,
      episodeId: 10,
      position: 100,
      watched: false,
      updatedAt: '2026-01-01T00:00:00Z',
    );
    const record11 = PendingProgress(
      serverUrl: 'http://a',
      userId: 1,
      episodeId: 11,
      position: 200,
      watched: false,
      updatedAt: '2026-01-01T00:01:00Z',
    );

    test('permanent 1002 removes the record and continues to next', () async {
      await outbox.save(record10);
      await outbox.save(record11);
      progressApi.errorsByEpisode[10] = const ApiException(1002, '集数不存在');

      await outbox.syncAll('http://a', 1, 'token');

      // 第二条记录仍被上报，说明永久失败没有中断整轮同步。
      expect(progressApi.reportedEpisodeIds, [10, 11]);
      // 失败记录（集 10）被移除；集 11 上报成功也被移除，故 outbox 为空。
      // 若失败记录未被移除，这里会残留 episodeId == 10。
      final pending = await outbox.getPending('http://a', 1);
      expect(pending, isEmpty);
    });

    test('network timeout stops the round and keeps both records', () async {
      await outbox.save(record10);
      await outbox.save(record11);
      progressApi.errorsByEpisode[10] = DioException(
        requestOptions: RequestOptions(path: '/api/progress/10'),
        type: DioExceptionType.connectionTimeout,
      );

      await outbox.syncAll('http://a', 1, 'token');

      // 第二条记录未被上报，说明整轮同步被终止。
      expect(progressApi.reportedEpisodeIds, [10]);
      // 两条记录都保留，等待网络恢复后的下次同步。
      expect(await outbox.getPending('http://a', 1), hasLength(2));
    });

    test('401 business error stops the round', () async {
      await outbox.save(record10);
      await outbox.save(record11);
      progressApi.errorsByEpisode[10] = const ApiException(2001, '登录状态已失效');

      await outbox.syncAll('http://a', 1, 'token');

      expect(progressApi.reportedEpisodeIds, [10]);
      expect(await outbox.getPending('http://a', 1), hasLength(2));
    });

    test('server 5xx badResponse stops the round', () async {
      await outbox.save(record10);
      await outbox.save(record11);
      final options = RequestOptions(path: '/api/progress/10');
      progressApi.errorsByEpisode[10] = DioException(
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 500),
        type: DioExceptionType.badResponse,
      );

      await outbox.syncAll('http://a', 1, 'token');

      expect(progressApi.reportedEpisodeIds, [10]);
      expect(await outbox.getPending('http://a', 1), hasLength(2));
    });

    test('unknown error stops the round', () async {
      await outbox.save(record10);
      await outbox.save(record11);
      progressApi.errorsByEpisode[10] = StateError('未知异常');

      await outbox.syncAll('http://a', 1, 'token');

      expect(progressApi.reportedEpisodeIds, [10]);
      expect(await outbox.getPending('http://a', 1), hasLength(2));
    });

    test('permanently failed record is not resent on later sync', () async {
      await outbox.save(record10);
      progressApi.errorsByEpisode[10] = const ApiException(1002, '集数不存在');

      await outbox.syncAll('http://a', 1, 'token');
      expect(progressApi.reportedEpisodeIds, [10]);
      expect(await outbox.getPending('http://a', 1), isEmpty);

      // 记录已被移除，第二轮同步不应再次上报它。
      await outbox.syncAll('http://a', 1, 'token');
      expect(progressApi.reportedEpisodeIds, [10]);
    });
  });
  group('FWQ 本地断点与补报', () {
    const ownerA = SessionStamp(
      serverUrl: 'http://a',
      userId: 1,
      token: 'token',
      generation: 1,
    );

    _SwitchableAuthNotifier authNotifier() =>
        container.read(authProvider.notifier) as _SwitchableAuthNotifier;

    PendingProgress progressOf(
      int episodeId,
      int position, {
      bool watched = false,
      String serverUrl = 'http://a',
      int userId = 1,
    }) => PendingProgress(
      serverUrl: serverUrl,
      userId: userId,
      episodeId: episodeId,
      position: position,
      watched: watched,
      updatedAt: '2000-01-01T00:00:00Z',
    );

    Map<String, dynamic> rawStore(String key) {
      final raw = prefs.getString(key);
      if (raw == null) {
        return <String, dynamic>{};
      }
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    }

    // 切到用户 8：AuthState 与 ApiClient 票据同时切换。
    void switchToUser8() {
      apiClient.setToken('token-8');
      authNotifier().switchTo(
        _authFor('http://a', 8, 'token-8', generation: 2),
      );
    }

    test('保存 720 后离线重开恢复 720，新写为严格 UTC 时间戳', () async {
      expect(await outbox.persist(ownerA, progressOf(10, 720)), isTrue);
      final stored = rawStore('progress_outbox_v1')['http://a|1|10'] as Map;
      expect(stored['position'], 720);
      expect((stored['updated_at'] as String).endsWith('Z'), isTrue);
      expect(stored['updated_at'], isNot('2000-01-01T00:00:00Z'));

      // 模拟进程重启：新容器、新发件箱，同一份 SharedPreferences。
      container.dispose();
      container = buildContainer(prefs);
      outbox = container.read(progressOutboxProvider);
      final snap = await outbox.snapshot(ownerA, 10);
      expect(snap.pending, isTrue);
      expect(snap.local?.position, 720);
      expect(progressApi.reports, isEmpty);
    });

    test('主动 seek 到 8 秒并暂停后下次允许 8；0 不清正断点；watched 取或', () async {
      expect(
        await outbox.persist(ownerA, progressOf(10, 720, watched: true)),
        isTrue,
      );
      expect(await outbox.persist(ownerA, progressOf(10, 8)), isTrue);
      var snap = await outbox.snapshot(ownerA, 10);
      expect(snap.local?.position, 8);
      expect(snap.local?.watched, isTrue);

      expect(await outbox.persist(ownerA, progressOf(10, 0)), isTrue);
      snap = await outbox.snapshot(ownerA, 10);
      expect(snap.local?.position, 8);
      expect(snap.local?.watched, isTrue);
    });

    test('同秒两次更新：时间戳严格递增至少 1 微秒，重复快照合并不重写', () async {
      await Future.wait([
        outbox.persist(ownerA, progressOf(10, 100)),
        outbox.persist(ownerA, progressOf(10, 101)),
      ]);
      final first = await outbox.snapshot(ownerA, 10);
      expect(first.local?.position, 101);

      expect(await outbox.persist(ownerA, progressOf(10, 102)), isTrue);
      final second = await outbox.snapshot(ownerA, 10);
      final t1 = DateTime.parse(first.local!.updatedAt);
      final t2 = DateTime.parse(second.local!.updatedAt);
      expect(t1.isUtc && t2.isUtc, isTrue);
      expect(t2.difference(t1).inMicroseconds, greaterThanOrEqualTo(1));

      // 同一快照重复触发（定时器/暂停/退出）：合并为一次，不产生新写。
      expect(await outbox.persist(ownerA, progressOf(10, 102)), isTrue);
      final third = await outbox.snapshot(ownerA, 10);
      expect(third.local?.updatedAt, second.local?.updatedAt);
      expect(third.revision, second.revision);

      // 旧值晚于本机时钟（同秒 ACK 歧义的极端情形）：新写必须恰好晚 1 微秒以上。
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 20,
          position: 10,
          watched: false,
          updatedAt: '2999-01-01T00:00:00.000001Z',
        ),
      );
      expect(await outbox.persist(ownerA, progressOf(20, 11)), isTrue);
      final future1 = await outbox.snapshot(ownerA, 20);
      expect(future1.local?.updatedAt, '2999-01-01T00:00:00.000002Z');
      expect(await outbox.persist(ownerA, progressOf(20, 12)), isTrue);
      final future2 = await outbox.snapshot(ownerA, 20);
      expect(future2.local?.updatedAt, '2999-01-01T00:00:00.000003Z');
    });

    test('persist 身份不匹配或会话失效返回 false 且不落盘', () async {
      expect(
        await outbox.persist(ownerA, progressOf(10, 30, userId: 2)),
        isFalse,
      );
      expect(
        await outbox.persist(ownerA, progressOf(10, 30, serverUrl: 'http://b')),
        isFalse,
      );
      const staleGeneration = SessionStamp(
        serverUrl: 'http://a',
        userId: 1,
        token: 'token',
        generation: 0,
      );
      expect(
        await outbox.persist(staleGeneration, progressOf(10, 30)),
        isFalse,
      );
      // 入链后、实际写前身份切换：放弃写入。
      final queued = outbox.persist(ownerA, progressOf(11, 40));
      switchToUser8();
      expect(await queued, isFalse);
      expect(prefs.getString('progress_outbox_v1'), isNull);
    });

    test('ApiClient 地址不匹配时 persist 失效（AuthState 一致也不行）', () async {
      apiClient.configure('http://b');
      expect(await outbox.persist(ownerA, progressOf(10, 30)), isFalse);
      expect(prefs.getString('progress_outbox_v1'), isNull);
    });

    test('存储拒绝：setString 返回 false 或抛错均抛 StateError，内存不假成功', () async {
      for (final mode in _FailMode.values) {
        final flaky = _FlakyPreferences(
          prefs,
          failingKey: 'progress_outbox_v1',
          mode: mode,
        );
        container.dispose();
        container = buildContainer(flaky);
        outbox = container.read(progressOutboxProvider);

        await expectLater(
          outbox.persist(ownerA, progressOf(10, 720)),
          throwsA(isA<StateError>()),
        );
        expect(prefs.getString('progress_outbox_v1'), isNull);
        final snap = await outbox.snapshot(ownerA, 10);
        expect(snap.local, isNull);
        expect(snap.pending, isFalse);
        expect(await outbox.flushEpisode(ownerA, 10), isFalse);
        expect(progressApi.reports, isEmpty);
      }
    });

    test('整份不可解析禁止空写覆盖；单条损坏跳过', () async {
      await prefs.setString('progress_outbox_v1', 'not-json');
      await expectLater(
        outbox.persist(ownerA, progressOf(10, 30)),
        throwsA(isA<StateError>()),
      );
      await outbox.save(progressOf(10, 30));
      await outbox.clearForUser(1, 'http://a');
      expect(prefs.getString('progress_outbox_v1'), 'not-json');

      await prefs.setString(
        'progress_outbox_v1',
        jsonEncode({
          'ok': progressOf(10, 30).toJson(),
          'bad-user': {...progressOf(11, 30).toJson(), 'user_id': 0},
          'bad-type': {...progressOf(12, 30).toJson(), 'watched': 'yes'},
          'missing': {'server_url': 'http://a', 'user_id': 1},
          'scalar': 3,
        }),
      );
      final pending = await outbox.getPending('http://a', 1);
      expect(pending.map((r) => r.episodeId), [10]);
    });

    test('flushEpisode 只在确认发送 watched=true 时返回 true，网络错误不抛', () async {
      await outbox.persist(ownerA, progressOf(10, 300));
      expect(await outbox.flushEpisode(ownerA, 10), isFalse);
      expect(progressApi.reports.single, (10, 300, false, 'token'));
      var snap = await outbox.snapshot(ownerA, 10);
      expect(snap.pending, isFalse);
      expect(snap.local?.position, 300);

      await outbox.persist(ownerA, progressOf(11, 1400, watched: true));
      expect(await outbox.flushEpisode(ownerA, 11), isTrue);

      await outbox.persist(ownerA, progressOf(12, 50, watched: true));
      progressApi.errorsByEpisode[12] = DioException(
        requestOptions: RequestOptions(path: '/api/progress/12'),
        type: DioExceptionType.connectionTimeout,
      );
      expect(await outbox.flushEpisode(ownerA, 12), isFalse);
      snap = await outbox.snapshot(ownerA, 12);
      expect(snap.pending, isTrue);

      // 无记录可发：不发请求，返回 false。
      final before = progressApi.reports.length;
      expect(await outbox.flushEpisode(ownerA, 99), isFalse);
      expect(progressApi.reports.length, before);
    });

    test('flushEpisode 同键已发送中只安排一次后继，后继取最新合并值', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      progressApi.pauseReports();
      final inflight = outbox.flushEpisode(ownerA, 10);
      await progressApi.reportStarted.future;

      await outbox.persist(ownerA, progressOf(10, 200));
      await outbox.persist(ownerA, progressOf(10, 300, watched: true));
      final successor = outbox.flushEpisode(ownerA, 10);
      final merged = outbox.flushEpisode(ownerA, 10);
      expect(identical(successor, merged), isTrue);

      progressApi.resumeReports();
      expect(await inflight, isFalse);
      expect(await successor, isTrue);
      expect(progressApi.reports, [
        (10, 100, false, 'token'),
        (10, 300, true, 'token'),
      ]);
      expect(await outbox.getPending('http://a', 1), isEmpty);
    });

    test('ACK 后有新记录：旧 ACK 不清新内容，保留新位置与待发状态', () async {
      await outbox.persist(ownerA, progressOf(10, 100, watched: true));
      progressApi.pauseReports();
      final inflight = outbox.flushEpisode(ownerA, 10);
      await progressApi.reportStarted.future;
      await outbox.persist(ownerA, progressOf(10, 200));
      progressApi.resumeReports();
      expect(await inflight, isTrue);

      final snap = await outbox.snapshot(ownerA, 10);
      expect(snap.pending, isTrue);
      expect(snap.local?.position, 200);
      expect(snap.local?.watched, isTrue);
      // 已发记录与新记录不匹配：不写确认缓存。
      expect(rawStore('fan_web_resume_v1'), isEmpty);
    });

    test('A 正在发送时切到用户 8：不再发 A 的下一条，A 的记录保留', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      await outbox.persist(ownerA, progressOf(11, 200));
      progressApi.pauseReports();
      final sync = outbox.syncAll('http://a', 1, 'token');
      await progressApi.reportStarted.future;
      switchToUser8();
      progressApi.resumeReports();
      await sync;

      expect(progressApi.reports.map((r) => r.$1), [10]);
      final pending = rawStore('progress_outbox_v1');
      expect(pending.keys, containsAll(['http://a|1|10', 'http://a|1|11']));
      expect(rawStore('fan_web_resume_v1'), isEmpty);
      // 旧身份的单集补报同样停止。
      expect(await outbox.flushEpisode(ownerA, 11), isFalse);
    });

    test('出队前换服：已排队的单集补报不再发出', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      await outbox.persist(ownerA, progressOf(11, 200));
      progressApi.pauseReports();
      final first = outbox.flushEpisode(ownerA, 10);
      await progressApi.reportStarted.future;
      final second = outbox.flushEpisode(ownerA, 11);
      apiClient.configure('http://b');
      progressApi.resumeReports();
      await Future.wait([first, second]);

      expect(progressApi.reports.map((r) => r.$1), [10]);
      expect(rawStore('progress_outbox_v1').keys, contains('http://a|1|11'));
    });

    test('syncAll 按 updatedAt 升序、同刻 episodeId 升序，发出前重读最新记录', () async {
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 12,
          position: 12,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 10,
          position: 10,
          watched: false,
          updatedAt: '2026-01-01T00:01:00Z',
        ),
      );
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 11,
          position: 11,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        ),
      );
      progressApi.pauseReports();
      final sync = outbox.syncAll('http://a', 1, 'token');
      await progressApi.reportStarted.future;
      // 第一条发送期间集 10 有新记录：轮到它时发送的是最新值。
      await outbox.persist(ownerA, progressOf(10, 999));
      progressApi.resumeReports();
      await sync;

      expect(progressApi.reports, [
        (11, 11, false, 'token'),
        (10, 999, false, 'token'),
        (12, 12, false, 'token'),
      ]);
      expect(await outbox.getPending('http://a', 1), isEmpty);
    });

    test('syncAll 参数或 ApiClient 与当前会话不一致时不发送（不匹配反例）', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      await outbox.syncAll('http://a', 1, 'other-token');
      await outbox.syncAll('http://a', 2, 'token');
      await outbox.syncAll('http://b', 1, 'token');
      expect(progressApi.reports, isEmpty);

      apiClient.setToken('rotated');
      await outbox.syncAll('http://a', 1, 'token');
      expect(progressApi.reports, isEmpty);
      expect(await outbox.getPending('http://a', 1), hasLength(1));
    });

    test('1002 精确删除对应记录与旧缓存并继续；2001 停止并保留剩余项', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      await outbox.flushEpisode(ownerA, 10);
      expect(rawStore('fan_web_resume_v1').keys, ['http://a|1|10']);

      await outbox.persist(ownerA, progressOf(10, 150));
      await outbox.persist(ownerA, progressOf(11, 200));
      await outbox.persist(ownerA, progressOf(12, 300));
      progressApi.errorsByEpisode[10] = const ApiException(1002, '集数不存在');
      progressApi.errorsByEpisode[12] = const ApiException(2001, '登录状态已失效');
      await outbox.syncAll('http://a', 1, 'token');

      expect(progressApi.reports.skip(1).map((r) => r.$1), [10, 11, 12]);
      final snap10 = await outbox.snapshot(ownerA, 10);
      expect(snap10.local, isNull);
      expect(rawStore('fan_web_resume_v1').keys, ['http://a|1|11']);
      expect(rawStore('progress_outbox_v1').keys, ['http://a|1|12']);
    });

    test('rememberWatched 只合并已看并保留断点，不创建 pending、不触发补报', () async {
      await outbox.rememberWatched(ownerA, 10);
      expect(await outbox.getPending('http://a', 1), isEmpty);
      var snap = await outbox.snapshot(ownerA, 10);
      expect(snap.pending, isFalse);
      expect(snap.local?.watched, isTrue);
      expect(snap.local?.position, 0);
      await outbox.syncAll('http://a', 1, 'token');
      expect(progressApi.reports, isEmpty);

      // 已有确认断点 300：标记已看后保留 300。
      await outbox.persist(ownerA, progressOf(11, 300));
      await outbox.flushEpisode(ownerA, 11);
      await outbox.rememberWatched(ownerA, 11);
      snap = await outbox.snapshot(ownerA, 11);
      expect(snap.local?.position, 300);
      expect(snap.local?.watched, isTrue);

      // 已有待发记录：只合并 watched，位置与待发状态不变。
      await outbox.persist(ownerA, progressOf(12, 40));
      await outbox.rememberWatched(ownerA, 12);
      snap = await outbox.snapshot(ownerA, 12);
      expect(snap.pending, isTrue);
      expect(snap.local?.position, 40);
      expect(snap.local?.watched, isTrue);

      // 会话失效：不改动本地。
      switchToUser8();
      await outbox.rememberWatched(ownerA, 13);
      expect(
        rawStore('fan_web_resume_v1').keys,
        isNot(contains('http://a|1|13')),
      );
    });

    test('snapshot 无历史返回 (null,false,0)；失效读取抛 StateError', () async {
      final snap = await outbox.snapshot(ownerA, 10);
      expect(snap.local, isNull);
      expect(snap.pending, isFalse);
      expect(snap.revision, 0);

      switchToUser8();
      await expectLater(
        outbox.snapshot(ownerA, 10),
        throwsA(isA<StateError>()),
      );
    });

    test('acceptRemote 存储链内 CAS：版本不同、有 pending、身份变化均 false', () async {
      const remote = EpisodeProgress(
        episodeId: 10,
        position: 500,
        watched: false,
        updatedAt: '2026-01-01 00:00:00',
      );
      final first = await outbox.snapshot(ownerA, 10);
      expect(await outbox.acceptRemote(ownerA, remote, first.revision), isTrue);
      final afterAccept = await outbox.snapshot(ownerA, 10);
      expect(afterAccept.pending, isFalse);
      expect(afterAccept.local?.position, 500);
      expect(afterAccept.local?.updatedAt, '2026-01-01T00:00:00.000Z');
      expect(afterAccept.revision, greaterThan(first.revision));

      // 读取后版本变化（本地有新写）：旧响应被拒绝。
      expect(
        await outbox.acceptRemote(ownerA, remote, first.revision),
        isFalse,
      );

      // 远端 0 不清本地正断点，已看取并集。
      const remoteZero = EpisodeProgress(
        episodeId: 10,
        position: 0,
        watched: true,
        updatedAt: '2026-01-02T00:00:00Z',
      );
      expect(
        await outbox.acceptRemote(ownerA, remoteZero, afterAccept.revision),
        isTrue,
      );
      final merged = await outbox.snapshot(ownerA, 10);
      expect(merged.local?.position, 500);
      expect(merged.local?.watched, isTrue);

      // 有 pending：拒绝远端。
      await outbox.persist(ownerA, progressOf(10, 600));
      final withPending = await outbox.snapshot(ownerA, 10);
      expect(
        await outbox.acceptRemote(ownerA, remote, withPending.revision),
        isFalse,
      );
      expect((await outbox.snapshot(ownerA, 10)).local?.position, 600);

      // 身份变化：拒绝。
      final other = await outbox.snapshot(ownerA, 20);
      switchToUser8();
      expect(
        await outbox.acceptRemote(
          ownerA,
          const EpisodeProgress(
            episodeId: 20,
            position: 9,
            watched: false,
            updatedAt: '',
          ),
          other.revision,
        ),
        isFalse,
      );
      expect(
        rawStore('fan_web_resume_v1').keys,
        isNot(contains('http://a|1|20')),
      );
    });

    test(
      'R22G-P2_1 暂存补写快照后缓存已领先 1400：watched=true 的 1296 只合并已看、保留 1400',
      () async {
        final snap = await outbox.snapshot(ownerA, 30);
        final order = outbox.reserveWriteOrder();
        const remote = EpisodeProgress(
          episodeId: 30,
          position: 1400,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        );
        expect(
          await outbox.acceptRemote(ownerA, remote, snap.revision),
          isTrue,
        );
        expect(
          await outbox.persistIfNoNewer(
            ownerA,
            progressOf(30, 1296, watched: true),
            order,
            sinceRevision: snap.revision,
            writer: 2,
          ),
          isTrue,
        );
        final after = await outbox.snapshot(ownerA, 30);
        expect(after.pending, isTrue);
        expect(after.local?.position, 1400);
        expect(after.local?.watched, isTrue);
      },
    );

    test('R22G-P2_1 暂存补写快照后缓存已领先 1400：非已看的 1295 仍放弃', () async {
      final snap = await outbox.snapshot(ownerA, 31);
      final order = outbox.reserveWriteOrder();
      const remote = EpisodeProgress(
        episodeId: 31,
        position: 1400,
        watched: false,
        updatedAt: '2026-01-01T00:00:00Z',
      );
      expect(await outbox.acceptRemote(ownerA, remote, snap.revision), isTrue);
      expect(
        await outbox.persistIfNoNewer(
          ownerA,
          progressOf(31, 1295),
          order,
          sinceRevision: snap.revision,
          writer: 2,
        ),
        isFalse,
      );
      final after = await outbox.snapshot(ownerA, 31);
      expect(after.pending, isFalse);
      expect(after.local?.position, 1400);
      expect(after.local?.watched, isFalse);
    });

    test('R22I-P2_2 暂存补写已被更新次序取代：watched=true 只合并已看、保留新位置', () async {
      final order = outbox.reserveWriteOrder();
      final snap = await outbox.snapshot(ownerA, 40);
      final requestOrder = outbox.reserveWriteOrder();
      const remote = EpisodeProgress(
        episodeId: 40,
        position: 1400,
        watched: false,
        updatedAt: '2026-01-01T00:00:00Z',
      );
      expect(
        await outbox.acceptRemote(
          ownerA,
          remote,
          snap.revision,
          requestOrder: requestOrder,
        ),
        isTrue,
      );
      expect(
        await outbox.persistIfNoNewer(
          ownerA,
          progressOf(40, 1296, watched: true),
          order,
          sinceRevision: snap.revision,
          writer: 2,
        ),
        isTrue,
      );
      final after = await outbox.snapshot(ownerA, 40);
      expect(after.pending, isTrue);
      expect(after.local?.position, 1400);
      expect(after.local?.watched, isTrue);

      // 非已看的被取代暂存仍整体放弃。
      final order2 = outbox.reserveWriteOrder();
      final snap2 = await outbox.snapshot(ownerA, 41);
      final requestOrder2 = outbox.reserveWriteOrder();
      expect(
        await outbox.acceptRemote(
          ownerA,
          const EpisodeProgress(
            episodeId: 41,
            position: 1400,
            watched: false,
            updatedAt: '2026-01-01T00:00:00Z',
          ),
          snap2.revision,
          requestOrder: requestOrder2,
        ),
        isTrue,
      );
      expect(
        await outbox.persistIfNoNewer(
          ownerA,
          progressOf(41, 1295),
          order2,
          sinceRevision: snap2.revision,
          writer: 2,
        ),
        isFalse,
      );
      final after2 = await outbox.snapshot(ownerA, 41);
      expect(after2.pending, isFalse);
      expect(after2.local?.position, 1400);
      expect(after2.local?.watched, isFalse);
    });

    test('R22I-P2_2 容忍分支丢弃较早 pending：其 watched=true 并入远端结果并待补报', () async {
      final snap = await outbox.snapshot(ownerA, 42);
      final order = outbox.reserveWriteOrder();
      expect(
        await outbox.persistIfNoNewer(
          ownerA,
          progressOf(42, 1400, watched: true),
          order,
          sinceRevision: snap.revision,
          writer: 2,
        ),
        isTrue,
      );
      final requestOrder = outbox.reserveWriteOrder();
      expect(
        await outbox.acceptRemote(
          ownerA,
          const EpisodeProgress(
            episodeId: 42,
            position: 1400,
            watched: false,
            updatedAt: '2026-01-01T00:00:00Z',
          ),
          snap.revision,
          requestOrder: requestOrder,
          tolerateOlderWrites: true,
        ),
        isTrue,
      );
      final after = await outbox.snapshot(ownerA, 42);
      expect(after.local?.position, 1400);
      expect(after.local?.watched, isTrue);
      // 已看尚未上报：保留待发记录以补报 watched=true。
      expect(after.pending, isTrue);
    });

    // R22J-P2_1：pending 1296 已看、首次上报失败；容忍分支以远端 1400（未看）合并时存储失败。
    // (失败键, 该键第几次写入起失败)：缓存写失败、第二次 pending 写失败、第一次 pending 写失败。
    for (final watchedPending in [true, false]) {
      for (final (failKey, nth) in [
        ('fan_web_resume_v1', 1),
        ('progress_outbox_v1', 2),
        ('progress_outbox_v1', 1),
      ]) {
        for (final mode in _FailMode.values) {
          test('R22J-P2_1 合并远端时存储失败（${watchedPending ? '已看' : '未看'} pending，'
              '$failKey 第 $nth 次写起 ${mode.name}）：恢复后 pending 仍在可补报', () async {
            final armed = _ArmedPreferences(prefs);
            container.dispose();
            container = buildContainer(armed);
            outbox = container.read(progressOutboxProvider);
            final snap = await outbox.snapshot(ownerA, 50);
            await outbox.persist(
              ownerA,
              progressOf(50, 1296, watched: watchedPending),
            );
            progressApi.errorsByEpisode[50] = DioException(
              requestOptions: RequestOptions(path: '/api/progress/50'),
              type: DioExceptionType.connectionTimeout,
            );
            expect(await outbox.flushEpisode(ownerA, 50), isFalse);
            final requestOrder = outbox.reserveWriteOrder();
            armed.arm(failKey, nth, mode);
            final accepted = await outbox.acceptRemote(
              ownerA,
              const EpisodeProgress(
                episodeId: 50,
                position: 1400,
                watched: false,
                updatedAt: '2026-01-01T00:00:00Z',
              ),
              snap.revision,
              requestOrder: requestOrder,
              tolerateOlderWrites: true,
            );

            // 恢复存储并重新初始化（同一底层存储的新发件箱实例）。
            container.dispose();
            container = buildContainer(prefs);
            outbox = container.read(progressOutboxProvider);
            progressApi.errorsByEpisode.remove(50);
            progressApi.reports.clear();
            // 未获服务端确认的已看不得提前写成确认缓存。
            expect(
              rawStore('fan_web_resume_v1')['http://a|1|50']?['watched'] ??
                  false,
              isFalse,
            );
            final restored = await outbox.snapshot(ownerA, 50);
            if (!watchedPending && accepted) {
              // 未看的较早 pending 已被远端 1400 完整取代：合并成功后清除属正常。
              expect(restored.pending, isFalse);
              expect(restored.local?.position, 1400);
              return;
            }
            expect(restored.pending, isTrue);
            expect(restored.local?.watched, watchedPending);
            expect(restored.local!.position, greaterThanOrEqualTo(1296));
            await outbox.flushEpisode(ownerA, 50);
            expect(progressApi.reports, hasLength(1));
            expect(progressApi.reports.single.$3, watchedPending);
            final after = await outbox.snapshot(ownerA, 50);
            expect(after.pending, isFalse);
            expect(after.local?.watched, watchedPending);
          });
        }
      }
    }

    test('R22J-P2_1 合并远端成功路径：已看 pending 以 1400/已看待补报，确认后缓存才记已看', () async {
      final snap = await outbox.snapshot(ownerA, 51);
      await outbox.persist(ownerA, progressOf(51, 1296, watched: true));
      progressApi.errorsByEpisode[51] = DioException(
        requestOptions: RequestOptions(path: '/api/progress/51'),
        type: DioExceptionType.connectionTimeout,
      );
      expect(await outbox.flushEpisode(ownerA, 51), isFalse);
      final requestOrder = outbox.reserveWriteOrder();
      expect(
        await outbox.acceptRemote(
          ownerA,
          const EpisodeProgress(
            episodeId: 51,
            position: 1400,
            watched: false,
            updatedAt: '2026-01-01T00:00:00Z',
          ),
          snap.revision,
          requestOrder: requestOrder,
          tolerateOlderWrites: true,
        ),
        isTrue,
      );
      final merged = await outbox.snapshot(ownerA, 51);
      expect(merged.pending, isTrue);
      expect(merged.local?.position, 1400);
      expect(merged.local?.watched, isTrue);
      expect(rawStore('fan_web_resume_v1')['http://a|1|51']['position'], 1400);
      // 已看尚未获服务端确认：确认缓存不提前记已看。
      expect(
        rawStore('fan_web_resume_v1')['http://a|1|51']['watched'],
        isFalse,
      );
      progressApi.errorsByEpisode.remove(51);
      progressApi.reports.clear();
      expect(await outbox.flushEpisode(ownerA, 51), isTrue);
      expect(progressApi.reports.single, (51, 1400, true, 'token'));
      final after = await outbox.snapshot(ownerA, 51);
      expect(after.pending, isFalse);
      expect(after.local?.position, 1400);
      expect(after.local?.watched, isTrue);
    });

    test('R22J-P2_1 合并远端成功路径：未看较早 pending 被远端 1400 取代后清除', () async {
      final snap = await outbox.snapshot(ownerA, 52);
      await outbox.persist(ownerA, progressOf(52, 1296));
      progressApi.errorsByEpisode[52] = DioException(
        requestOptions: RequestOptions(path: '/api/progress/52'),
        type: DioExceptionType.connectionTimeout,
      );
      expect(await outbox.flushEpisode(ownerA, 52), isFalse);
      final requestOrder = outbox.reserveWriteOrder();
      expect(
        await outbox.acceptRemote(
          ownerA,
          const EpisodeProgress(
            episodeId: 52,
            position: 1400,
            watched: false,
            updatedAt: '2026-01-01T00:00:00Z',
          ),
          snap.revision,
          requestOrder: requestOrder,
          tolerateOlderWrites: true,
        ),
        isTrue,
      );
      final merged = await outbox.snapshot(ownerA, 52);
      expect(merged.pending, isFalse);
      expect(merged.local?.position, 1400);
      expect(merged.local?.watched, isFalse);
    });

    // R22K-P2_1：pending 203（首次上报失败）+ 远端 720（未看）经容忍分支合并；按写入内容注入
    // 存储失败：移除旧 pending 的写入、确认缓存写入、原位替换为合并值的写入。
    const k60 = 'http://a|1|60';
    // 第三项为失败次数（null 为持续失败）：原位替换按单次瞬时故障注入（R22L-P2_1 起重试一次），
    // 持续失败另见 R22L-P2_1 用例。
    final r22kFailures = <(String, bool Function(String, String), int?)>[
      (
        '移除旧 pending',
        (key, value) => key == 'progress_outbox_v1' && !value.contains(k60),
        null,
      ),
      ('写确认缓存', (key, value) => key == 'fan_web_resume_v1', null),
      (
        '原位替换为 720',
        (key, value) =>
            key == 'progress_outbox_v1' &&
            value.contains(k60) &&
            value.contains('"position":720'),
        1,
      ),
    ];

    Future<bool> r22kMerge(
      _ArmedPreferences armed, {
      required bool watched,
      bool Function(String, String)? failWhen,
      _FailMode mode = _FailMode.returnFalse,
      int? failTimes,
      void Function()? onFail,
    }) async {
      container.dispose();
      container = buildContainer(armed);
      outbox = container.read(progressOutboxProvider);
      final snap = await outbox.snapshot(ownerA, 60);
      await outbox.persist(ownerA, progressOf(60, 203, watched: watched));
      progressApi.errorsByEpisode[60] = DioException(
        requestOptions: RequestOptions(path: '/api/progress/60'),
        type: DioExceptionType.connectionTimeout,
      );
      expect(await outbox.flushEpisode(ownerA, 60), isFalse);
      progressApi.errorsByEpisode.remove(60);
      progressApi.reports.clear();
      final requestOrder = outbox.reserveWriteOrder();
      if (failWhen != null) {
        armed.armWhen(failWhen, mode, times: failTimes, onFail: onFail);
      }
      return outbox.acceptRemote(
        ownerA,
        const EpisodeProgress(
          episodeId: 60,
          position: 720,
          watched: false,
          updatedAt: '2026-01-01T00:00:00Z',
        ),
        snap.revision,
        requestOrder: requestOrder,
        tolerateOlderWrites: true,
      );
    }

    // 恢复存储并重新初始化（同一底层存储的新发件箱实例），按启动同步补报。
    Future<void> r22kRestartAndSync() async {
      container.dispose();
      container = buildContainer(prefs);
      outbox = container.read(progressOutboxProvider);
      progressApi.reports.clear();
      await outbox.syncAll('http://a', 1, 'token');
    }

    for (final watched in [false, true]) {
      for (final (label, failWhen, failTimes) in r22kFailures) {
        for (final mode in _FailMode.values) {
          test(
            'R22K-P2_1 ${watched ? '已看' : '未看'} pending 203 合并远端 720 时$label失败'
            '（${mode.name}）：重启后不回退到 203',
            () async {
              final armed = _ArmedPreferences(prefs);
              final accepted = await r22kMerge(
                armed,
                watched: watched,
                failWhen: failWhen,
                mode: mode,
                failTimes: failTimes,
              );
              // 未获服务端确认的已看不得提前写成确认缓存。
              expect(
                rawStore('fan_web_resume_v1')[k60]?['watched'] ?? false,
                isFalse,
              );
              final leftover = rawStore('progress_outbox_v1')[k60];
              if (label == '原位替换为 720') {
                // 单次瞬时故障：确认归属后重试一次成功（R22L-P2_1），随后照常重启补报校验。
                expect(accepted, isTrue);
              }
              if (leftover != null) {
                // 遗留记录必须是合并后的有效进度，不得是旧的 203。
                expect(leftover['position'], 720);
                expect(leftover['watched'], watched);
              } else {
                expect(watched, isFalse);
              }
              await r22kRestartAndSync();
              final positives = progressApi.reports
                  .where((c) => c.$1 == 60)
                  .toList();
              expect(positives.where((c) => c.$2 < 720), isEmpty);
              if (watched) {
                expect(positives.map((c) => (c.$2, c.$3)).toList(), [
                  (720, true),
                ]);
              }
              final after = await outbox.snapshot(ownerA, 60);
              expect(after.pending, isFalse);
              expect(after.local?.position, 720);
              expect(after.local?.watched, watched);
            },
          );
        }
      }
    }

    test('R22K-P2_1 成功路径：未看 pending 203 被远端 720 取代后清除，无补报', () async {
      final accepted = await r22kMerge(
        _ArmedPreferences(prefs),
        watched: false,
      );
      expect(accepted, isTrue);
      expect(rawStore('progress_outbox_v1')[k60], isNull);
      expect(rawStore('fan_web_resume_v1')[k60]['position'], 720);
      await r22kRestartAndSync();
      expect(progressApi.reports.where((c) => c.$1 == 60), isEmpty);
    });

    test('R22K-P2_1 成功路径：已看 pending 203 以 720/已看待补报，确认后缓存才记已看', () async {
      final accepted = await r22kMerge(_ArmedPreferences(prefs), watched: true);
      expect(accepted, isTrue);
      expect(rawStore('progress_outbox_v1')[k60]['position'], 720);
      expect(rawStore('fan_web_resume_v1')[k60]['watched'], isFalse);
      await r22kRestartAndSync();
      expect(progressApi.reports.where((c) => c.$1 == 60).toList(), [
        (60, 720, true, 'token'),
      ]);
      expect(rawStore('fan_web_resume_v1')[k60]['watched'], isTrue);
    });

    for (final (label, lower) in [('继续播放到 730', 730), ('主动回拖到 100', 100)]) {
      test('R22K-P2_1 移除失败遗留合并值后$label：本地新写照常胜出并上报', () async {
        final armed = _ArmedPreferences(prefs);
        await r22kMerge(armed, watched: false, failWhen: r22kFailures.first.$2);
        expect(rawStore('progress_outbox_v1')[k60]?['position'], 720);
        armed.armWhen((_, _) => false, _FailMode.returnFalse);
        await outbox.persist(ownerA, progressOf(60, lower));
        await outbox.flushEpisode(ownerA, 60);
        expect(progressApi.reports.where((c) => c.$1 == 60).map((c) => c.$2), [
          lower,
        ]);
        final after = await outbox.snapshot(ownerA, 60);
        expect(after.pending, isFalse);
        expect(after.local?.position, lower);
      });
    }

    // R22L-P2_1：首次原位替换写入失败时确认归属后只重试一次。
    bool r22lReplace(String key, String value) =>
        key == 'progress_outbox_v1' &&
        value.contains(k60) &&
        value.contains('"position":720');

    for (final watched in [false, true]) {
      for (final mode in _FailMode.values) {
        test('R22L-P2_1 ${watched ? '已看' : '未看'} pending 203 首次原位替换瞬时失败一次'
            '（${mode.name}）：重试一次成功，重启补报不低于 720', () async {
          final armed = _ArmedPreferences(prefs);
          final accepted = await r22kMerge(
            armed,
            watched: watched,
            failWhen: r22lReplace,
            mode: mode,
            failTimes: 1,
          );
          expect(accepted, isTrue);
          // 一次失败 + 一次重试成功。
          expect(armed.matchedWrites, 2);
          expect(rawStore('fan_web_resume_v1')[k60]['position'], 720);
          expect(rawStore('fan_web_resume_v1')[k60]['watched'], isFalse);
          await r22kRestartAndSync();
          final positives = progressApi.reports
              .where((c) => c.$1 == 60)
              .toList();
          expect(positives.where((c) => c.$2 < 720), isEmpty);
          expect(
            positives.map((c) => (c.$2, c.$3)).toList(),
            watched ? [(720, true)] : isEmpty,
          );
          final after = await outbox.snapshot(ownerA, 60);
          expect(after.pending, isFalse);
          expect(after.local?.position, 720);
          expect(after.local?.watched, watched);
        });
      }
    }

    test('R22L-P2_1 失败与重试之间身份已切换：不重试覆盖，旧记录保留，返回 false', () async {
      final armed = _ArmedPreferences(prefs);
      final accepted = await r22kMerge(
        armed,
        watched: false,
        failWhen: r22lReplace,
        failTimes: 1,
        onFail: switchToUser8,
      );
      expect(accepted, isFalse);
      expect(armed.matchedWrites, 1);
      expect(rawStore('progress_outbox_v1')[k60]['position'], 203);
      expect(rawStore('fan_web_resume_v1')[k60], isNull);
    });

    for (final (label, lower) in [('继续播放到 730', 730), ('主动回拖到 100', 100)]) {
      test('R22L-P2_1 失败与重试之间本地新写入队（$label）：新写在重试之后落盘并胜出', () async {
        final armed = _ArmedPreferences(prefs);
        Future<bool>? newer;
        final accepted = await r22kMerge(
          armed,
          watched: false,
          failWhen: r22lReplace,
          failTimes: 1,
          onFail: () => newer ??= outbox.persist(ownerA, progressOf(60, lower)),
        );
        expect(accepted, isTrue);
        expect(await newer, isTrue);
        expect(rawStore('progress_outbox_v1')[k60]['position'], lower);
        await outbox.flushEpisode(ownerA, 60);
        expect(progressApi.reports.where((c) => c.$1 == 60).map((c) => c.$2), [
          lower,
        ]);
        final after = await outbox.snapshot(ownerA, 60);
        expect(after.pending, isFalse);
        expect(after.local?.position, lower);
      });
    }

    for (final mode in _FailMode.values) {
      test(
        'R22L-P2_1 原位替换持续失败（${mode.name}）：只重试一次，旧记录保留并返回 false（已知局限）',
        () async {
          final armed = _ArmedPreferences(prefs);
          final accepted = await r22kMerge(
            armed,
            watched: false,
            failWhen: r22lReplace,
            mode: mode,
          );
          expect(accepted, isFalse);
          // 首次写入 + 恰好一次重试，不无限重试。
          expect(armed.matchedWrites, 2);
          expect(rawStore('progress_outbox_v1')[k60]['position'], 203);
          expect(rawStore('fan_web_resume_v1')[k60], isNull);
        },
      );
    }

    test('确认缓存每用户每服最多 500 集，待发记录不因上限淘汰', () async {
      final resume = <String, dynamic>{};
      for (var id = 1; id <= 500; id++) {
        final record = PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: id,
          position: id,
          watched: false,
          updatedAt: DateTime.utc(
            2026,
            1,
            1,
          ).add(Duration(minutes: id)).toIso8601String(),
        );
        resume[record.identityKey] = record.toJson();
      }
      final otherUser = progressOf(1, 1, userId: 2);
      resume[otherUser.identityKey] = otherUser.toJson();
      await prefs.setString('fan_web_resume_v1', jsonEncode(resume));
      // 很旧的待发记录。
      await outbox.save(
        const PendingProgress(
          serverUrl: 'http://a',
          userId: 1,
          episodeId: 1,
          position: 7,
          watched: false,
          updatedAt: '2000-01-01T00:00:00Z',
        ),
      );

      await outbox.persist(ownerA, progressOf(900, 30));
      await outbox.flushEpisode(ownerA, 900);

      final cached = rawStore('fan_web_resume_v1');
      final user1 = cached.keys.where((k) => k.startsWith('http://a|1|'));
      expect(user1.length, 500);
      expect(cached.keys, contains('http://a|1|900'));
      expect(cached.keys, isNot(contains('http://a|1|1')));
      expect(cached.keys, contains('http://a|2|1'));
      expect(rawStore('progress_outbox_v1').keys, contains('http://a|1|1'));
    });

    test('clearForUser 同时清除该身份的确认缓存', () async {
      await outbox.persist(ownerA, progressOf(10, 100));
      await outbox.flushEpisode(ownerA, 10);
      await outbox.persist(ownerA, progressOf(11, 100));
      await outbox.clearForUser(1, 'http://a');
      expect(rawStore('fan_web_resume_v1'), isEmpty);
      expect(rawStore('progress_outbox_v1'), isEmpty);
      final snap = await outbox.snapshot(ownerA, 10);
      expect(snap.local, isNull);
    });
  });
}

AuthState _authFor(
  String serverUrl,
  int userId,
  String token, {
  int generation = 1,
}) {
  return AuthState.authenticated(
    user: User(
      id: userId,
      username: 'user$userId',
      isAdmin: false,
      createdAt: '2026-01-01T00:00:00Z',
    ),
    token: token,
    serverUrl: serverUrl,
    generation: generation,
  );
}

// 注入固定 AuthState，可在测试中切换身份；不跳过任何生产守卫。
class _SwitchableAuthNotifier extends AuthNotifier {
  _SwitchableAuthNotifier(this._initial);

  final AuthState _initial;

  @override
  AuthState build() {
    super.build();
    return _initial;
  }

  void switchTo(AuthState next) => state = next;
}

enum _FailMode { returnFalse, throwError }

// 指定键的 setString 返回 false 或抛错，模拟存储拒绝写入。
class _FlakyPreferences implements SharedPreferences {
  _FlakyPreferences(
    this._inner, {
    required this.failingKey,
    required this.mode,
  });

  final SharedPreferences _inner;
  final String failingKey;
  final _FailMode mode;

  @override
  String? getString(String key) => _inner.getString(key);

  @override
  Future<bool> setString(String key, String value) async {
    if (key == failingKey) {
      if (mode == _FailMode.throwError) {
        throw Exception('磁盘已满');
      }
      return false;
    }
    return _inner.setString(key, value);
  }

  @override
  Future<bool> remove(String key) => _inner.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingProgressApi extends ProgressApi {
  _RecordingProgressApi(super.client);

  final List<int> reportedEpisodeIds = [];

  /// 每次上报的 (episodeId, position, watched, token)。
  final List<(int, int, bool, String?)> reports = [];
  int activeReports = 0;
  int maxConcurrentReports = 0;
  Completer<void> reportStarted = Completer<void>();
  Completer<void>? _reportRelease;

  /// 按集数配置本次上报要抛出的错误；未配置的集数正常上报成功。
  /// 上报仍会记录到 reportedEpisodeIds，仅抛出配置的错误。
  final Map<int, Object?> errorsByEpisode = {};

  void pauseReports() {
    reportStarted = Completer<void>();
    _reportRelease = Completer<void>();
  }

  void resumeReports() {
    _reportRelease?.complete();
    _reportRelease = null;
  }

  @override
  Future<void> reportProgress(
    int episodeId,
    int position,
    bool watched, {
    String? token,
  }) async {
    reportedEpisodeIds.add(episodeId);
    reports.add((episodeId, position, watched, token));
    activeReports++;
    if (activeReports > maxConcurrentReports) {
      maxConcurrentReports = activeReports;
    }
    if (!reportStarted.isCompleted) {
      reportStarted.complete();
    }
    try {
      // 先按配置抛出错误，模拟业务/网络异常；reportedEpisodeIds 已记录。
      final error = errorsByEpisode[episodeId];
      if (error != null) {
        throw error;
      }
      final release = _reportRelease;
      if (release != null) {
        await release.future;
      } else {
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      activeReports--;
    }
  }
}

/// R22J-P2_1：armed 后指定键自第 [nth] 次 setString 起返回 false 或抛错（之前的写入正常）。
class _ArmedPreferences implements SharedPreferences {
  _ArmedPreferences(this._inner);

  final SharedPreferences _inner;
  String? _failingKey;
  int _failFrom = 0;
  int _count = 0;
  _FailMode _mode = _FailMode.returnFalse;

  void arm(String key, int nth, _FailMode mode) {
    _failingKey = key;
    _failFrom = nth;
    _count = 0;
    _mode = mode;
  }

  /// R22K-P2_1：按写入内容选择失败的那一次（如"移除某集的 pending 写入"），与写入顺序无关。
  bool Function(String key, String value)? _failWhen;

  /// R22L-P2_1：[times] 非空时只让前 [times] 次匹配写入失败（单次瞬时故障）；[onFail]
  /// 在每次注入失败时同步调用（模拟失败与重试之间发生的归属变化）。
  int? _failTimes;
  void Function()? _onFail;

  /// 匹配 [armWhen] 条件的写入尝试次数（含失败与成功）。
  int matchedWrites = 0;

  void armWhen(
    bool Function(String key, String value) when,
    _FailMode mode, {
    int? times,
    void Function()? onFail,
  }) {
    _failWhen = when;
    _mode = mode;
    _failTimes = times;
    _onFail = onFail;
    matchedWrites = 0;
  }

  bool _shouldFailWhen(String key, String value) {
    final when = _failWhen;
    if (when == null || !when(key, value)) {
      return false;
    }
    matchedWrites++;
    final times = _failTimes;
    if (times != null && matchedWrites > times) {
      return false;
    }
    _onFail?.call();
    return true;
  }

  @override
  String? getString(String key) => _inner.getString(key);

  @override
  Future<bool> setString(String key, String value) async {
    if (_shouldFailWhen(key, value) ||
        (key == _failingKey && ++_count >= _failFrom)) {
      if (_mode == _FailMode.throwError) {
        throw Exception('磁盘已满');
      }
      return false;
    }
    return _inner.setString(key, value);
  }

  @override
  Future<bool> remove(String key) => _inner.remove(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
