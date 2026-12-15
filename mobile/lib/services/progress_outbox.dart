import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart';
import '../api/progress_api.dart';
import '../models/anime.dart';
import '../models/session_stamp.dart';
import '../providers/anime_provider.dart';
import '../providers/auth_provider.dart';

/// 一条待同步的进度记录。
class PendingProgress {
  const PendingProgress({
    required this.serverUrl,
    required this.userId,
    required this.episodeId,
    required this.position,
    required this.watched,
    required this.updatedAt,
  });

  final String serverUrl;
  final int userId;
  final int episodeId;
  final int position;
  final bool watched;
  final String updatedAt;

  Map<String, dynamic> toJson() => {
    'server_url': serverUrl,
    'user_id': userId,
    'episode_id': episodeId,
    'position': position,
    'watched': watched,
    'updated_at': updatedAt,
  };

  factory PendingProgress.fromJson(Map<String, dynamic> json) {
    return PendingProgress(
      serverUrl: json['server_url'] as String? ?? '',
      userId: (json['user_id'] as num?)?.toInt() ?? 0,
      episodeId: (json['episode_id'] as num?)?.toInt() ?? 0,
      position: (json['position'] as num?)?.toInt() ?? 0,
      watched: json['watched'] == true,
      updatedAt: json['updated_at'] as String? ?? '',
    );
  }

  /// 身份键：服务器地址 + 用户 ID + 集数 ID
  String get identityKey => '$serverUrl|$userId|$episodeId';
}

final progressOutboxProvider = Provider<ProgressOutbox>((ref) {
  final outbox = ProgressOutbox(ref);
  ref.onDispose(outbox._closeWatchedConfirmations);
  return outbox;
});

/// 单次发送的结果：跳过（无记录）、已确认、永久失效（1002）、停止本轮。
enum _SendOutcome { skipped, confirmed, permanent, stopped }

/// 维护本地待同步进度记录与最近确认断点，按服务器和用户隔离。
/// 同一服务器、同一用户、同一集只保留最新一条。
///
/// 自动上报的唯一出口（契约 4.9）：存储操作一律经 [_storageChain] 串行，
/// 网络发送一律经 [_syncChain] 串行；网络链可以等待短存储操作，反向禁止。
class ProgressOutbox {
  ProgressOutbox(this._ref);

  final Ref _ref;
  static const _storageKey = 'progress_outbox_v1';

  /// 最近确认断点缓存：只存服务端已确认的记录。
  static const _resumeKey = 'fan_web_resume_v1';

  /// 每个用户每服按更新时间保留的确认缓存条数；待发记录绝不因此淘汰。
  static const _resumeLimit = 500;

  Future<void> _storageChain = Future<void>.value();
  Future<void> _syncChain = Future<void>.value();

  /// 进程内按身份键递增的版本号：缓存或待发记录每次变动都递增，供 snapshot/acceptRemote CAS。
  final Map<String, int> _revisions = <String, int>{};

  /// persist 最近一次签发的时间戳，保证新写严格递增。
  DateTime? _lastIssued;

  /// 进程内全局递增的写入次序：persist 入队与 [reserveWriteOrder] 都同步取号，
  /// 反映自动进度写的原始发起顺序。
  int _writeOrder = 0;

  /// 按身份键记录最近一次已落盘（含合并）persist 的写入次序，以及带 requestOrder 的
  /// [acceptRemote] 实际写缓存时其远端请求的发起次序，供 [persistIfNoNewer] 判定。
  final Map<String, int> _persistedOrders = <String, int>{};

  /// 按身份键记录带写入次序的变动中最大的次序（persist 落盘、其确认、带 requestOrder 的
  /// acceptRemote 写缓存），以及最近一次不带次序变动后的版本号。供 [acceptRemote] 区分
  /// 快照后的版本变化是否全部来自早于本次远端查询发起的写入（如旧会话补写）。
  final Map<String, int> _touchOrders = <String, int>{};
  final Map<String, int> _untaggedRevisions = <String, int>{};

  /// 按身份键记录当前 pending 由哪次 persist（写入次序）写入，确认时沿用该次序。
  final Map<String, int> _pendingOrders = <String, int>{};

  /// 按身份键记录产生当前有效断点位置的来源：写入者标识（persist 传入的会话标识；远端结果
  /// 与未标识写入为 0）、写入后的版本号，以及发起次序（persist/暂存取号时的写入次序；远端
  /// 结果为其查询发起次序），供自动保存的最终裁决区分"其他来源的新断点"。
  final Map<String, ({int writer, int revision, int order})> _positionSources =
      <String, ({int writer, int revision, int order})>{};

  /// 按身份键记录最近一次 [_confirmSent] 确认后的版本号，以及正在发送中的键：
  /// 供 [acceptRemote] 容忍分支判断被取代的较早写入是否已（或正在）上报到服务端。
  final Map<String, int> _confirmedRevisions = <String, int>{};
  final Set<String> _sendingKeys = <String>{};

  /// 已排入网络链但尚未开始的单集补报：同键只安排一次后继。
  final Map<String, ({SessionStamp owner, Future<bool> future})>
  _queuedFlushes = <String, ({SessionStamp owner, Future<bool> future})>{};

  /// 服务端确认某集 watched=true 的上报后广播其身份键（serverUrl|userId|episodeId），
  /// 供正在播放该集的会话同步已看状态（含旧会话补报确认，R22J-P3_1）。
  final StreamController<String> _watchedConfirmed =
      StreamController<String>.broadcast();

  Stream<String> get watchedConfirmations => _watchedConfirmed.stream;

  void _closeWatchedConfirmations() => _watchedConfirmed.close();

  SharedPreferences get _prefs => _ref.read(sharedPreferencesProvider);
  ProgressApi get _progressApi => _ref.read(progressApiProvider);

  /// 自动上报唯一持久化入口（契约 4.9）：入队与实际写前核对归属；失效 false、成功落盘 true，
  /// 存储拒绝抛 StateError。
  ///
  /// 依输入时序保留最新正位置（0 不清已有正断点），watched 取或；每次实际新写
  /// 签发严格递增的 UTC 时间戳（至少比旧值晚 1 微秒），忽略 record.updatedAt。
  /// 内容与已有待发记录相同时视为合并，不重写。只负责落盘，补报由调用方随后
  /// 异步调用 [flushEpisode]。
  ///
  /// 播放器自动保存（R22F-P1_1，最终写入裁决）：传入本会话写入者标识 [writer] 与起点版本
  /// [autoBase]（会话确定起播位置时、或其后最近一次主动 seek 成功时的版本）。同一存储操作内
  /// 重读有效断点（pending 优先，否则确认缓存）：自动写低于该断点、且该断点由其他
  /// 来源（其他会话的写入或远端结果）在 [autoBase] 之后产生时不回退位置：非已看写入拒绝，
  /// 返回 true（无需写入，不落盘、补报无新记录可发）；携带 watched=true 的写入保留领先位置、
  /// 只合并已看后落盘补报（R22G-P2_1）。本会话自己的写入与 [autoBase] 之前已存在的断点不阻止写入。
  /// [seekOrder]：本会话最近一次主动 seek 成功时经 [reserveWriteOrder] 取得的次序；发起次序
  /// 早于它的来源（如 seek 前已发出、seek 后才迟到的远端查询）不阻止写入，用户回看优先。
  Future<bool> persist(
    SessionStamp owner,
    PendingProgress record, {
    int? writer,
    int? autoBase,
    int? seekOrder,
  }) => _persistOrdered(
    owner,
    record,
    ++_writeOrder,
    onlyIfNoNewer: false,
    writer: writer,
    autoBase: autoBase,
    seekOrder: seekOrder,
  );

  /// 本集当前版本号（同步读取，供播放器登记自动保存起点版本）。
  int revisionOf(String serverUrl, int userId, int episodeId) =>
      _revisions['$serverUrl|$userId|$episodeId'] ?? 0;

  /// 同步签发一个写入次序：暂存（不落盘）的自动进度在暂存时取号，记录其原始写入顺序。
  int reserveWriteOrder() => ++_writeOrder;

  /// 条件补写：在同一存储链操作内先核对同身份同集自 [order] 之后是否已有更新的 persist
  /// 落盘；有则放弃位置（非已看返回 false，不落盘、调用方不得补报；watched=true 时保留当前
  /// 有效断点，只合并已看后落盘补报），否则按 [persist] 写入。
  ///
  /// [sinceRevision]（暂存所属会话的快照版本）：同一操作内重读当前有效断点（pending 优先，
  /// 否则确认缓存）；快照后该集已有变动且有效断点领先暂存位置（如其他会话迟到的远端断点
  /// 已写缓存）时同样放弃。
  Future<bool> persistIfNoNewer(
    SessionStamp owner,
    PendingProgress record,
    int order, {
    int? sinceRevision,
    int? writer,
  }) => _persistOrdered(
    owner,
    record,
    order,
    onlyIfNoNewer: true,
    sinceRevision: sinceRevision,
    writer: writer,
  );

  /// 快照后该集若已有变动，返回当前有效断点（pending 优先，否则确认缓存）；未变动、无记录、
  /// 存储不可读或会话失效返回 null。供超时迟到结果裁决后登记领先断点保护。
  Future<int?> effectiveSince(SessionStamp owner, int episodeId, int revision) {
    if (episodeId <= 0 || !_owns(owner)) {
      return Future<int?>.value();
    }
    return _enqueueStorage(() async {
      if (!_owns(owner)) {
        return null;
      }
      final key = _keyOf(owner, episodeId);
      if ((_revisions[key] ?? 0) == revision) {
        return null;
      }
      try {
        return _readStore(_storageKey)[key]?.position ??
            _readStore(_resumeKey)[key]?.position;
      } on StateError {
        return null;
      }
    });
  }

  Future<bool> _persistOrdered(
    SessionStamp owner,
    PendingProgress record,
    int order, {
    required bool onlyIfNoNewer,
    int? sinceRevision,
    int? writer,
    int? autoBase,
    int? seekOrder,
  }) {
    if (!_belongsTo(owner, record) || record.position < 0 || !_owns(owner)) {
      return Future<bool>.value(false);
    }
    // 首个 await 之前排入存储链，保留输入时序。
    return _enqueueStorage(() async {
      if (!_owns(owner)) {
        return false;
      }
      final key = record.identityKey;
      final newest = _persistedOrders[key] ?? 0;
      final superseded = onlyIfNoNewer && newest > order;
      if (superseded && !record.watched) {
        // 暂存之后同身份同集已有更新的进度落盘：旧暂存不得覆盖。
        return false;
      }
      final pending = _readStore(_storageKey);
      final existing = pending[key];
      final confirmed = _readResumeOrNull()?[key];
      // 位置裁决与已看合并分离（R22G-P2_1）：受保护的领先断点只阻止位置回退；
      // 携带 watched=true 的写入（如自动达到 90%）保留领先位置，仅合并已看。
      int? keptPosition;
      if (superseded) {
        // 已被更新进度取代的已看暂存：位置作废，保留当前有效断点，只合并已看（R22I-P2_2）。
        final current = _firstPositive([
          existing?.position,
          confirmed?.position,
        ]);
        if (current > 0) {
          keptPosition = current;
        }
      }
      if (sinceRevision != null && (_revisions[key] ?? 0) != sinceRevision) {
        final effective = existing?.position ?? confirmed?.position;
        if (effective != null && effective > record.position) {
          // 快照后其他来源写入的领先断点：暂存不得回退它。
          if (!record.watched) {
            return false;
          }
          keptPosition = effective;
        }
      }
      if (autoBase != null) {
        final effective = existing?.position ?? confirmed?.position;
        final source = _positionSources[key];
        if (effective != null &&
            effective > record.position &&
            source != null &&
            source.writer != writer &&
            source.revision > autoBase &&
            (seekOrder == null || source.order > seekOrder)) {
          // 起点之后其他来源产生的领先断点：自动播放进度不得回退它（主动 seek 会推进起点）。
          if (!record.watched) {
            return true;
          }
          keptPosition = effective;
        }
      }
      final position =
          keptPosition ??
          (record.position > 0
              ? record.position
              : _firstPositive([existing?.position, confirmed?.position]));
      final watched =
          record.watched ||
          (existing?.watched ?? false) ||
          (confirmed?.watched ?? false);
      if (existing != null &&
          existing.position == position &&
          existing.watched == watched) {
        // 定时器、暂停、退出等重复触发同一快照：合并，不产生新写。
        _persistedOrders[key] = order > newest ? order : newest;
        return true;
      }
      final updatedAt = _nextTimestamp([
        existing?.updatedAt,
        confirmed?.updatedAt,
      ]);
      pending[key] = PendingProgress(
        serverUrl: owner.serverUrl,
        userId: owner.userId,
        episodeId: record.episodeId,
        position: position,
        watched: watched,
        updatedAt: updatedAt,
      );
      // 实际写前再核对归属：身份已切换则放弃写入。
      if (!_owns(owner)) {
        return false;
      }
      await _writeStore(_storageKey, pending);
      _touch(key, order: order);
      // 保留的领先位置仍归原来源：仅合并已看不改变位置出处。
      if (keptPosition == null) {
        _markSource(key, writer, order);
      }
      _pendingOrders[key] = order;
      _persistedOrders[key] = order > newest ? order : newest;
      return true;
    });
  }

  /// 后台单集补报：成功确认本次发送 watched=true 才返回 true，其余 false，不抛网络错误（契约 4.9）。
  ///
  /// 发送时取该集最新合并值；同键已在发送中时只安排一次后继，重复调用复用该后继。
  Future<bool> flushEpisode(SessionStamp owner, int episodeId) {
    if (episodeId <= 0 || !_owns(owner)) {
      return Future<bool>.value(false);
    }
    final key = _keyOf(owner, episodeId);
    final queued = _queuedFlushes[key];
    if (queued != null && queued.owner == owner) {
      return queued.future;
    }
    late final Future<bool> future;
    future = _enqueueSync(() async {
      // 开始发送后不再接受合并，之后的调用另行安排一次后继。
      if (identical(_queuedFlushes[key]?.future, future)) {
        _queuedFlushes.remove(key);
      }
      try {
        final result = await _sendLatest(owner, key);
        return result.outcome == _SendOutcome.confirmed && result.watched;
      } catch (_) {
        return false;
      }
    });
    _queuedFlushes[key] = (owner: owner, future: future);
    return future;
  }

  /// 仅本地合并已看并保留断点，不创建 pending（契约 4.9）。
  ///
  /// 手动标记成功后调用：确认缓存与已有待发记录只合并 watched=true，保留最近正断点。
  Future<void> rememberWatched(SessionStamp owner, int episodeId) {
    if (episodeId <= 0 || !_owns(owner)) {
      return Future<void>.value();
    }
    return _enqueueStorage(() async {
      if (!_owns(owner)) {
        return;
      }
      final key = _keyOf(owner, episodeId);
      final resume = _readStore(_resumeKey);
      final confirmed = resume[key];
      if (confirmed == null || !confirmed.watched) {
        resume[key] = PendingProgress(
          serverUrl: owner.serverUrl,
          userId: owner.userId,
          episodeId: episodeId,
          position: confirmed?.position ?? 0,
          watched: true,
          updatedAt: DateTime.now().toUtc().toIso8601String(),
        );
        _trimResume(resume, owner.serverUrl, owner.userId);
        await _writeStore(_resumeKey, resume);
        _touch(key);
      }
      final pending = _readStore(_storageKey);
      final current = pending[key];
      if (current != null && !current.watched) {
        pending[key] = _withWatched(current);
        await _writeStore(_storageKey, pending);
        _touch(key);
      }
    });
  }

  /// 并发 GET 前读取本地快照：优先 pending，否则最近确认缓存；无历史返回 (null,false,0)（契约 4.9）。
  /// 会话已失效的读取抛 StateError，调用方丢弃。
  Future<({PendingProgress? local, bool pending, int revision})> snapshot(
    SessionStamp owner,
    int episodeId,
  ) {
    if (!_owns(owner)) {
      return Future.error(StateError('会话已切换，丢弃本次断点读取'));
    }
    return _enqueueStorage(() async {
      if (!_owns(owner)) {
        throw StateError('会话已切换，丢弃本次断点读取');
      }
      final key = _keyOf(owner, episodeId);
      final revision = _revisions[key] ?? 0;
      final pending = _readStore(_storageKey)[key];
      if (pending != null) {
        return (local: pending, pending: true, revision: revision);
      }
      final confirmed = _readStore(_resumeKey)[key];
      return (local: confirmed, pending: false, revision: revision);
    });
  }

  /// [writer]：远端结果的来源标识，缺省 0（视为其他来源，对任何会话的自动保存都是领先断点）；
  /// 发起会话在请求后已主动 seek 时传本会话标识，不阻止该会话的回看保存。
  ///
  /// 存储链内 CAS 接受远端进度：版本不同、有 pending、身份变化均 false（契约 4.9）。
  /// true 时已更新确认缓存（已看取并集，远端 0 不清本地正断点），允许调用方使用该响应。
  ///
  /// [requestOrder] 为远端请求发起时经 [reserveWriteOrder] 取得的次序：实际写入缓存时
  /// 按该次序登记为同集最新进度，晚于它暂存的进度补写不受影响，早于它暂存的放弃补写。
  ///
  /// [tolerateOlderWrites]（调用方快照无 pending 时）：快照后的版本变化若全部来自次序早于
  /// [requestOrder] 的写入（如旧会话迟到补写及其确认、旧查询写缓存），视为本查询更新，
  /// 不因此失效：远端位置不低于这些写入的当前结果（pending 优先，否则确认缓存）时，丢弃
  /// 其 pending 并写入远端（已上报时再以本查询次序写 pending 重新上报）；远端更低则拒绝，
  /// 本地胜出。当前会话在查询发起后的新写（次序更晚）或不带次序的变动仍使 CAS 失败。
  Future<bool> acceptRemote(
    SessionStamp owner,
    EpisodeProgress progress,
    int revision, {
    int? requestOrder,
    bool tolerateOlderWrites = false,
    int? writer,
  }) {
    if (progress.episodeId <= 0 || !_owns(owner)) {
      return Future<bool>.value(false);
    }
    return _enqueueStorage(() async {
      if (!_owns(owner)) {
        return false;
      }
      final key = _keyOf(owner, progress.episodeId);
      final startRevision = _revisions[key] ?? 0;
      final changed = startRevision != revision;
      if (changed &&
          !(tolerateOlderWrites &&
              requestOrder != null &&
              (_untaggedRevisions[key] ?? 0) <= revision &&
              (_touchOrders[key] ?? 0) < requestOrder)) {
        return false;
      }
      // 被容忍的较早写入已确认上报或正在发送：服务端可能停在更低的旧位置，接受后需重新上报。
      final reassert =
          changed &&
          ((_confirmedRevisions[key] ?? 0) > revision ||
              _sendingKeys.contains(key));
      try {
        final pending = _readStore(_storageKey);
        if (changed) {
          // 容忍分支只接受不低于较早写入当前结果（pending 优先，否则确认缓存）的远端位置：
          // 远端更低时按原规则拒绝（本地胜出），不回滚缓存、不重新上报；相等时接受。
          final local =
              pending[key]?.position ?? _readStore(_resumeKey)[key]?.position;
          if (local != null && progress.position < local) {
            return false;
          }
        }
        // 先落盘可恢复的 pending、再写确认缓存、最后才删除被取代的 pending（R22J-P2_1）：
        // 任一步存储失败都不丢失待同步记录；未获服务端确认的已看只进 pending，不写入确认缓存。
        // 被取代的 pending 先原位替换为合并后的有效进度（R22K-P2_1）：之后任一步失败遗留的
        // 都是合并值，重发无害，不会以旧位置回退服务端。
        final dropped = pending[key];
        if (dropped != null && !changed) {
          return false;
        }
        // 快照时无 pending：它由早于本查询的写入（旧会话补写）留下，由本查询结果取代。
        // 位置被取代，但其已看并入结果（R22I-P2_2）。
        final droppedPending = dropped != null;
        final droppedWatched = dropped?.watched ?? false;
        final resume = _readStore(_resumeKey);
        final current = resume[key];
        final position = progress.position > 0
            ? progress.position
            : (current?.position ?? 0);
        // 确认缓存只记服务端已确认的已看（远端结果或既有确认缓存）。
        final confirmedWatched =
            progress.watched || (current?.watched ?? false);
        final watched = confirmedWatched || droppedWatched;
        // 被丢弃 pending 的已看尚未被远端确认：与重新上报相同，以本查询次序写 pending 补报。
        final reportWatched = droppedWatched && !progress.watched;
        // 有效断点位置由远端结果决定（丢弃了较早 pending 或改变了缓存位置）：来源记为远端。
        final remoteSourced = droppedPending || current?.position != position;
        final writeResume =
            current == null ||
            current.position != position ||
            current.watched != confirmedWatched;
        final resumeRecord = writeResume
            ? PendingProgress(
                serverUrl: owner.serverUrl,
                userId: owner.userId,
                episodeId: progress.episodeId,
                position: position,
                watched: confirmedWatched,
                updatedAt: _remoteTimestamp(progress.updatedAt),
              )
            : current;
        final repend = (reassert || reportWatched) && position > 0;
        if (repend || (droppedPending && position > 0)) {
          // 以本查询次序原位替换 pending（单次写入，不先删后建）。需补报时由调用方随后触发的
          // 补报重新上报远端位置与已看；无需补报时它只是待清除的合并值，清除失败时重发无害。
          final replaced = PendingProgress(
            serverUrl: owner.serverUrl,
            userId: owner.userId,
            episodeId: progress.episodeId,
            position: position,
            watched: watched,
            updatedAt: _nextTimestamp([resumeRecord.updatedAt]),
          );
          pending[key] = replaced;
          try {
            await _writeStore(_storageKey, pending);
          } on StateError {
            // 单次瞬时存储故障（R22L-P2_1）：重新确认会话归属、本集版本未变且待替换的仍是
            // 本次读到的记录后，只重试一次；不满足或再次失败按原规则放弃（返回 false）。
            final again = _owns(owner) ? _readStore(_storageKey) : null;
            final unchanged =
                again != null &&
                (_revisions[key] ?? 0) == startRevision &&
                (dropped == null
                    ? !again.containsKey(key)
                    : (again[key] != null &&
                          _sameContent(again[key]!, dropped)));
            if (!unchanged) {
              rethrow;
            }
            again[key] = replaced;
            await _writeStore(_storageKey, again);
            pending
              ..clear()
              ..addAll(again);
          }
          _pendingOrders[key] = requestOrder!;
          _touch(key, order: requestOrder);
        }
        if (writeResume) {
          resume[key] = resumeRecord;
          _trimResume(resume, owner.serverUrl, owner.userId);
          await _writeStore(_resumeKey, resume);
          _touch(key, order: requestOrder);
          if (requestOrder != null &&
              requestOrder > (_persistedOrders[key] ?? 0)) {
            _persistedOrders[key] = requestOrder;
          }
        }
        if (droppedPending && !repend) {
          pending.remove(key);
          await _writeStore(_storageKey, pending);
          _pendingOrders.remove(key);
          _touch(key, order: requestOrder);
        }
        if (remoteSourced || reassert) {
          // 发起次序缺省按当前最新次序（视为最新查询）。
          _markSource(key, writer, requestOrder ?? _writeOrder);
        }
        return true;
      } on StateError {
        // 本地存储不可读或写入失败：不能宣称已更新缓存。
        return false;
      }
    });
  }

  /// 旧写入入口：保留传入时间串，按 updatedAt 先后合并（同刻后写优先），watched 取逻辑或。
  Future<void> save(PendingProgress record) => _enqueueStorage(() async {
    try {
      final all = _readStore(_storageKey);
      final existing = all[record.identityKey];
      final latest =
          existing == null ||
              _isAtLeastAsNew(record.updatedAt, existing.updatedAt)
          ? record
          : existing;
      final merged = existing == null
          ? record
          : PendingProgress(
              serverUrl: latest.serverUrl,
              userId: latest.userId,
              episodeId: latest.episodeId,
              position: latest.position,
              watched: record.watched || existing.watched,
              updatedAt: latest.updatedAt,
            );
      all[record.identityKey] = merged;
      await _writeStore(_storageKey, all);
      _touch(record.identityKey);
      _markSource(record.identityKey, null, _writeOrder);
    } on StateError {
      // 旧入口保持不抛：整份不可解析时禁止空写覆盖，写入失败保留原内容。
    }
  });

  /// 删除指定记录（仅当内容完全匹配时）。
  Future<void> removeIfMatched(PendingProgress record) =>
      _enqueueStorage(() async {
        try {
          await _removeIfMatchedLocked(record);
        } on StateError {
          // 存储不可用时保留记录，下次重试。
        }
      });

  /// 获取指定用户和服务器的所有待同步记录（按 updatedAt 升序，同刻按 episodeId 升序）。
  Future<List<PendingProgress>> getPending(String serverUrl, int userId) =>
      _enqueueStorage(() async {
        try {
          return _pendingFor(serverUrl, userId);
        } on StateError {
          return <PendingProgress>[];
        }
      });

  /// 清除指定用户和服务器的所有待同步记录与确认断点缓存。
  Future<void> clearForUser(int userId, String? serverUrl) =>
      _enqueueStorage(() async {
        bool matches(PendingProgress record) =>
            record.userId == userId &&
            (serverUrl == null || record.serverUrl == serverUrl);
        for (final storageKey in const [_storageKey, _resumeKey]) {
          try {
            final all = _readStore(storageKey);
            final removed = all.values.where(matches).toList();
            if (removed.isEmpty) {
              continue;
            }
            for (final record in removed) {
              all.remove(record.identityKey);
            }
            await _writeStore(storageKey, all);
            for (final record in removed) {
              _touch(record.identityKey);
            }
          } on StateError {
            // 整份不可解析或写入失败：不空写覆盖，继续清理另一份。
          }
        }
      });

  /// 尝试同步所有待同步记录。
  ///
  /// 同步调用时捕获当前会话 stamp，参数必须与之一致；入链后及每次实际发出前
  /// 都再次核对归属，会话切换后尚未发送的记录全部停下。按 updatedAt 升序、
  /// 同刻 episodeId 升序只取候选键，每条发出前在存储链重读该键最新记录。
  ///
  /// 对失败做分类处理：仅"该集已被服务端删除"（业务码 1002）属于永久失败，
  /// 删除对应记录并继续同步其余记录；其余任何错误（网络、401、5xx、未知
  /// 异常）都立即终止本轮同步并保留剩余记录，等下次同步再重试。避免播放器
  /// 初始化时因逐条等待超时（每条最多约 10s）而被阻塞数分钟，也避免网络
  /// 故障时对剩余记录发起无意义的请求风暴。
  Future<void> syncAll(String serverUrl, int userId, String token) {
    final owner = _currentStamp();
    if (owner == null ||
        owner.serverUrl != serverUrl ||
        owner.userId != userId ||
        owner.token != token ||
        !_owns(owner)) {
      return Future<void>.value();
    }
    return _enqueueSync(() async {
      if (!_owns(owner)) {
        return;
      }
      final List<String> keys;
      try {
        keys = await _enqueueStorage(
          () async => _pendingFor(
            serverUrl,
            userId,
          ).map((record) => record.identityKey).toList(),
        );
      } on StateError {
        return;
      }
      for (final key in keys) {
        final result = await _sendLatest(owner, key);
        if (result.outcome == _SendOutcome.stopped) {
          return;
        }
      }
    });
  }

  /// syncAll 与 flushEpisode 共用的唯一私有发送函数；只在网络链内调用，不再 enqueueSync。
  ///
  /// 本次上报只用 owner 的票据走单次请求，绝不写回全局 ApiClient。
  Future<({_SendOutcome outcome, bool watched})> _sendLatest(
    SessionStamp owner,
    String key,
  ) async {
    const stopped = (outcome: _SendOutcome.stopped, watched: false);
    if (!_owns(owner)) {
      return stopped;
    }
    final PendingProgress? record;
    try {
      record = await _enqueueStorage(
        () async => _owns(owner) ? _readStore(_storageKey)[key] : null,
      );
    } on StateError {
      return stopped;
    }
    if (!_owns(owner)) {
      return stopped;
    }
    if (record == null) {
      return (outcome: _SendOutcome.skipped, watched: false);
    }
    // 发送到确认完成之前登记为发送中（网络链串行，同键不会并发）。
    _sendingKeys.add(key);
    try {
      return await _sendRecord(owner, key, record);
    } finally {
      _sendingKeys.remove(key);
    }
  }

  Future<({_SendOutcome outcome, bool watched})> _sendRecord(
    SessionStamp owner,
    String key,
    PendingProgress record,
  ) async {
    const stopped = (outcome: _SendOutcome.stopped, watched: false);
    try {
      await _progressApi.reportProgress(
        record.episodeId,
        record.position,
        record.watched,
        token: owner.token,
      );
    } catch (error) {
      if (_isPermanentFailure(error)) {
        // 该集已被服务端删除，重试永远不会成功：精确删除这条记录（发送期间
        // 新到达的更新不受影响）与该集旧缓存，并继续同步其余记录。
        try {
          await _enqueueStorage(() async {
            if (!_owns(owner)) {
              return;
            }
            await _removeIfMatchedLocked(record);
            final resume = _readStore(_resumeKey);
            if (resume.remove(key) != null) {
              await _writeStore(_resumeKey, resume);
              _touch(key);
            }
          });
        } on StateError {
          // 存储不可用：保留记录，下次再判定。
        }
        return (outcome: _SendOutcome.permanent, watched: false);
      }
      // 其余错误一律停止本轮同步，保留剩余记录等待下次重试：
      // - ApiException 2001：登录失效，由 ApiClient.onUnauthorized
      //   统一走重新登录流程；
      // - DioException 网络类 / badResponse 5xx / ApiException 9999：
      //   属临时故障或服务端内部错误，继续上报大概率仍失败；
      // - 未知异常：保守停止，避免请求风暴。
      return stopped;
    }
    final stillOwned = await _confirmSent(owner, record);
    if (stillOwned && record.watched && !_watchedConfirmed.isClosed) {
      _watchedConfirmed.add(key);
    }
    return (
      outcome: _SendOutcome.confirmed,
      watched: stillOwned && record.watched,
    );
  }

  /// 发送成功后在同一个存储链操作内先核验 owner 与已发记录：仍匹配才先写确认缓存、
  /// 再清对应 pending；期间有新记录则保留其位置与待发状态，只合并已确认的 true。
  /// 返回确认时 owner 是否仍拥有会话；身份已切换时不改动任何本地记录。
  Future<bool> _confirmSent(SessionStamp owner, PendingProgress sent) async {
    try {
      return await _enqueueStorage(() async {
        if (!_owns(owner)) {
          return false;
        }
        final key = sent.identityKey;
        final pending = _readStore(_storageKey);
        final current = pending[key];
        if (current == null) {
          return true;
        }
        if (_sameContent(current, sent)) {
          // 确认沿用写入该 pending 的 persist 次序。
          final order = _pendingOrders[key];
          final resume = _readStore(_resumeKey);
          resume[key] = sent;
          _trimResume(resume, sent.serverUrl, sent.userId);
          await _writeStore(_resumeKey, resume);
          _touch(key, order: order);
          await _removeIfMatchedLocked(sent, order: order);
          _confirmedRevisions[key] = _revisions[key] ?? 0;
        } else if (sent.watched && !current.watched) {
          pending[key] = _withWatched(current);
          await _writeStore(_storageKey, pending);
          _touch(key);
        }
        return true;
      });
    } on StateError {
      // 本地记账失败：pending 保留，下次幂等重传；服务端确认结果仍有效。
      return _owns(owner);
    }
  }

  /// removeIfMatched 的私有不入链版本：调用方必须已在存储链内，禁止嵌套排队。
  Future<void> _removeIfMatchedLocked(
    PendingProgress record, {
    int? order,
  }) async {
    final all = _readStore(_storageKey);
    final existing = all[record.identityKey];
    if (existing == null || !_sameContent(existing, record)) {
      return;
    }
    all.remove(record.identityKey);
    await _writeStore(_storageKey, all);
    _pendingOrders.remove(record.identityKey);
    _touch(record.identityKey, order: order);
  }

  List<PendingProgress> _pendingFor(String serverUrl, int userId) {
    return _readStore(_storageKey).values
        .where((r) => r.serverUrl == serverUrl && r.userId == userId)
        .toList()
      ..sort((a, b) {
        final byTime = _compareTime(a.updatedAt, b.updatedAt);
        return byTime != 0 ? byTime : a.episodeId.compareTo(b.episodeId);
      });
  }

  Future<T> _enqueueStorage<T>(Future<T> Function() operation) {
    final result = _storageChain.then((_) => operation());
    _storageChain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<T> _enqueueSync<T>(Future<T> Function() operation) {
    final result = _syncChain.then((_) => operation());
    _syncChain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// 当前会话快照；provider 已释放或读取失败视为无会话。
  SessionStamp? _currentStamp() {
    if (!_ref.mounted) {
      return null;
    }
    try {
      return _ref.read(authProvider).stamp;
    } catch (_) {
      return null;
    }
  }

  /// owner 仍拥有当前会话：ref 仍挂载、AuthState 逐项一致且 ApiClient 地址与票据一致。
  bool _owns(SessionStamp owner) {
    if (!_ref.mounted) {
      return false;
    }
    try {
      return ownsSession(_ref.read(authProvider), owner) &&
          _ref.read(apiClientProvider).matchesSession(owner);
    } catch (_) {
      return false;
    }
  }

  static bool _belongsTo(SessionStamp owner, PendingProgress record) {
    return record.serverUrl == owner.serverUrl &&
        record.userId == owner.userId &&
        record.episodeId > 0;
  }

  static String _keyOf(SessionStamp owner, int episodeId) =>
      '${owner.serverUrl}|${owner.userId}|$episodeId';

  void _markSource(String key, int? writer, int order) {
    _positionSources[key] = (
      writer: writer ?? 0,
      revision: _revisions[key] ?? 0,
      order: order,
    );
  }

  /// 版本号递增；[order] 为该变动的写入次序，缺省视为不带次序的变动。
  void _touch(String key, {int? order}) {
    final revision = (_revisions[key] ?? 0) + 1;
    _revisions[key] = revision;
    if (order == null) {
      _untaggedRevisions[key] = revision;
    } else if (order > (_touchOrders[key] ?? 0)) {
      _touchOrders[key] = order;
    }
  }

  static int _firstPositive(List<int?> candidates) {
    for (final value in candidates) {
      if (value != null && value > 0) {
        return value;
      }
    }
    return 0;
  }

  static bool _sameContent(PendingProgress a, PendingProgress b) {
    return a.position == b.position &&
        a.watched == b.watched &&
        a.updatedAt == b.updatedAt;
  }

  static PendingProgress _withWatched(PendingProgress record) {
    return PendingProgress(
      serverUrl: record.serverUrl,
      userId: record.userId,
      episodeId: record.episodeId,
      position: record.position,
      watched: true,
      updatedAt: record.updatedAt,
    );
  }

  /// 签发严格递增的 UTC 时间戳：不早于当前时间，且至少比已知旧值晚 1 微秒。
  String _nextTimestamp(List<String?> previous) {
    var floor = _lastIssued;
    for (final value in previous) {
      final parsed = value == null ? null : DateTime.tryParse(value)?.toUtc();
      if (parsed != null && (floor == null || parsed.isAfter(floor))) {
        floor = parsed;
      }
    }
    var next = DateTime.now().toUtc();
    if (floor != null && !next.isAfter(floor)) {
      next = floor.add(const Duration(microseconds: 1));
    }
    _lastIssued = next;
    return next.toIso8601String();
  }

  /// 远端时间无时区时按服务端 UTC 解释；无法解析时取当前 UTC。
  static String _remoteTimestamp(String value) {
    final parsed = DateTime.tryParse(value);
    if (parsed == null) {
      return DateTime.now().toUtc().toIso8601String();
    }
    if (parsed.isUtc) {
      return parsed.toIso8601String();
    }
    final hasZone = RegExp(r'(Z|[+-]\d\d:?\d\d)$').hasMatch(value.trim());
    final utc = hasZone
        ? parsed.toUtc()
        : DateTime.utc(
            parsed.year,
            parsed.month,
            parsed.day,
            parsed.hour,
            parsed.minute,
            parsed.second,
            parsed.millisecond,
            parsed.microsecond,
          );
    return utc.toIso8601String();
  }

  /// 判断一次上报失败是否属于"永久失败"：即该集已从服务端删除，重试永远
  /// 不可能成功，应当丢弃本地记录而不是反复上报。
  ///
  /// 目前只有业务错误码 1002（"集数不存在"，见后端 handlers/episode.go）
  /// 被当作永久失败。其余错误都不算永久失败，调用方会停止本轮同步并保留
  /// 记录等待下次重试，逐类说明如下：
  /// - ApiException 2001：登录状态已失效，属可恢复状态，由
  ///   ApiClient.onUnauthorized 统一触发重新登录流程；
  /// - DioException 网络类（connectionError / connectionTimeout /
  ///   sendTimeout / receiveTimeout）：断网或超时，本轮重试大概率仍失败，
  ///   应停止以避开请求风暴，等网络恢复后的下次同步再上报；
  /// - DioException badResponse 且响应 statusCode >= 500：服务端临时故障，
  ///   保留记录等下次同步再试；
  /// - ApiException 9999：服务端内部错误，保留记录等下次同步再试；
  /// - 其它未知异常：宁可保守停止，也不要反复重试造成请求风暴。
  bool _isPermanentFailure(Object error) {
    if (error is ApiException) {
      return error.code == 1002;
    }
    return false;
  }

  bool _isAtLeastAsNew(String candidate, String current) =>
      _compareTime(candidate, current) >= 0;

  /// 按时间先后比较；旧本地时间（无时区）按设备本地解释，均可解析时比较绝对时刻。
  static int _compareTime(String a, String b) {
    final aTime = DateTime.tryParse(a);
    final bTime = DateTime.tryParse(b);
    if (aTime != null && bTime != null) {
      return aTime.compareTo(bTime);
    }
    return a.compareTo(b);
  }

  /// 每个用户每服按更新时间只保留最近 [_resumeLimit] 条确认缓存。
  void _trimResume(
    Map<String, PendingProgress> resume,
    String serverUrl,
    int userId,
  ) {
    final scoped = resume.values
        .where((r) => r.serverUrl == serverUrl && r.userId == userId)
        .toList();
    if (scoped.length <= _resumeLimit) {
      return;
    }
    scoped.sort((a, b) {
      final byTime = _compareTime(b.updatedAt, a.updatedAt);
      return byTime != 0 ? byTime : b.episodeId.compareTo(a.episodeId);
    });
    for (final record in scoped.skip(_resumeLimit)) {
      resume.remove(record.identityKey);
      _touch(record.identityKey);
    }
  }

  /// 确认缓存可读时返回其内容；不可解析时返回 null（只读用途，不阻断待发写入）。
  Map<String, PendingProgress>? _readResumeOrNull() {
    try {
      return _readStore(_resumeKey);
    } on StateError {
      return null;
    }
  }

  /// 读取一份进度存储。身份从值重建并校验正数，单条损坏跳过；
  /// 整份不可解析抛 StateError，调用方禁止空写覆盖。
  Map<String, PendingProgress> _readStore(String storageKey) {
    final String? raw;
    try {
      raw = _prefs.getString(storageKey);
    } catch (_) {
      throw StateError('本地进度保存失败：$storageKey 无法读取');
    }
    if (raw == null || raw.isEmpty) {
      return <String, PendingProgress>{};
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw StateError('本地进度保存失败：$storageKey 无法解析');
    }
    if (decoded is! Map) {
      throw StateError('本地进度保存失败：$storageKey 无法解析');
    }
    final result = <String, PendingProgress>{};
    for (final value in decoded.values) {
      final record = _decodeRecord(value);
      if (record != null) {
        result[record.identityKey] = record;
      }
    }
    return result;
  }

  static PendingProgress? _decodeRecord(Object? value) {
    if (value is! Map) {
      return null;
    }
    final serverUrl = value['server_url'];
    final userId = _wholeInt(value['user_id']);
    final episodeId = _wholeInt(value['episode_id']);
    final position = _wholeInt(value['position']);
    final watched = value['watched'];
    final updatedAt = value['updated_at'];
    if (serverUrl is! String ||
        serverUrl.isEmpty ||
        userId == null ||
        userId <= 0 ||
        episodeId == null ||
        episodeId <= 0 ||
        position == null ||
        position < 0 ||
        watched is! bool ||
        updatedAt is! String ||
        updatedAt.isEmpty) {
      return null;
    }
    return PendingProgress(
      serverUrl: serverUrl,
      userId: userId,
      episodeId: episodeId,
      position: position,
      watched: watched,
      updatedAt: updatedAt,
    );
  }

  static int? _wholeInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num && value == value.truncate()) {
      return value.toInt();
    }
    return null;
  }

  /// 写入一份进度存储。setString 返回 false 或抛错均为失败：尽力回滚
  /// SharedPreferences 内存缓存后抛 StateError，不留内存假成功。
  Future<void> _writeStore(
    String storageKey,
    Map<String, PendingProgress> all,
  ) async {
    String? previous;
    try {
      previous = _prefs.getString(storageKey);
    } catch (_) {
      previous = null;
    }
    final encoded = jsonEncode(
      all.map((key, value) => MapEntry(key, value.toJson())),
    );
    var ok = false;
    try {
      ok = await _prefs.setString(storageKey, encoded);
    } catch (_) {
      ok = false;
    }
    if (ok) {
      return;
    }
    try {
      if (previous == null) {
        await _prefs.remove(storageKey);
      } else {
        await _prefs.setString(storageKey, previous);
      }
    } catch (_) {}
    throw StateError('本地进度保存失败');
  }
}
