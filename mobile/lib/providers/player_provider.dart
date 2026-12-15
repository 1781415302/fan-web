import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';

import '../api/api_client.dart';
import '../api/media_api.dart';
import '../api/progress_api.dart';
import '../models/anime.dart';
import '../models/playback_interaction.dart';
import '../models/playback_seek.dart' show seekBaselineWindow, seekEndMargin;
import '../models/session_stamp.dart';
import '../services/media_prefetch.dart';
import '../services/playback_interaction_controller.dart';
import '../services/progress_outbox.dart';
import '../utils/api_error.dart';
import 'anime_provider.dart';
import 'auth_provider.dart';
import 'download_provider.dart';

// 正常速率常量/函数已移至共享契约，这里重新导出以保持旧导入兼容。
export '../models/playback_interaction.dart'
    show playbackRateOptions, normalizePlaybackRate, playbackRateLabel;

/// 本地断点快照（契约 4.9 ProgressOutbox.snapshot 的结果）。
typedef _ResumeSnapshot = ({
  PendingProgress? local,
  bool pending,
  int revision,
});

@immutable
class PlayerLaunchInfo {
  const PlayerLaunchInfo({
    this.animeTitle,
    this.episodeNumber,
    this.localOnly = false,
  });

  final String? animeTitle;
  final int? episodeNumber;

  /// 来自下载页时为 true：只播放本地文件（契约 4.11）。
  final bool localOnly;
}

@immutable
class PlayerConfig {
  const PlayerConfig({
    required this.animeId,
    required this.episodeId,
    required this.userId,
    required this.serverUrl,
    required this.token,
    this.animeTitle,
    this.episodeNumber,
    this.localOnly = false,
  });

  final int animeId;
  final int episodeId;
  final int userId;
  final String serverUrl;
  final String token;
  final String? animeTitle;
  final int? episodeNumber;

  /// 只播放本地文件（契约 4.11）；参与 ==/hashCode。
  final bool localOnly;

  // 注意(P8):family 身份只由 animeId + episodeId + userId + serverUrl 决定,
  // token 为易变的一次性构造参数,不纳入 ==/hashCode,避免刷新后被误判为不同 provider 实例。
  @override
  bool operator ==(Object other) {
    return other is PlayerConfig &&
        other.animeId == animeId &&
        other.episodeId == episodeId &&
        other.userId == userId &&
        other.serverUrl == serverUrl &&
        other.animeTitle == animeTitle &&
        other.episodeNumber == episodeNumber &&
        other.localOnly == localOnly;
  }

  @override
  int get hashCode => Object.hash(
    animeId,
    episodeId,
    userId,
    serverUrl,
    animeTitle,
    episodeNumber,
    localOnly,
  );
}

@immutable
class PlayerState {
  const PlayerState({
    this.isInitialized = false,
    this.isLoading = false,
    this.isPlaying = false,
    this.isBuffering = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.error,
    this.isCompleted = false,
    this.subtitleTracks = const [],
    this.currentSubtitleTrack,
    this.isRestoring = false,
    this.savedPosition = 0,
    this.restoredPosition,
    this.volume = 1,
    this.brightness = 0.5,
    this.subtitleFontSize = 20,
    this.playbackRate = 1,
    this.notice,
    this.temporaryPlaybackRate,
    this.isWatched = false,
    this.isMarkingWatched = false,
  });

  final bool isInitialized;
  final bool isLoading;
  final bool isPlaying;
  final bool isBuffering;
  final Duration position;
  final Duration duration;
  final String? error;
  final bool isCompleted;
  final List<SubtitleTrack> subtitleTracks;
  final SubtitleTrack? currentSubtitleTrack;
  final bool isRestoring;
  final int savedPosition;
  final int? restoredPosition;
  final double volume;
  final double brightness;
  final double subtitleFontSize;
  final double playbackRate;
  final String? notice;

  /// 长按临时速率；null 表示未处于临时倍速。playbackRate 仍是正常选择。
  final double? temporaryPlaybackRate;

  /// 当前集是否已由服务端确认看完（与播放完成 isCompleted 无关）。
  final bool isWatched;

  /// 手动标为已看的请求是否在途。
  final bool isMarkingWatched;

  bool get isTemporaryBoosting => temporaryPlaybackRate != null;

  double get effectivePlaybackRate => temporaryPlaybackRate ?? playbackRate;

  /// 是否允许相对 seek：已知时长、无错误、非加载/恢复断点/播放完成。
  bool get canSeekRelative =>
      duration > Duration.zero &&
      error == null &&
      !isLoading &&
      !isRestoring &&
      !isCompleted;

  /// 手动「标为已看完」入口的显示资格。
  bool get canMarkWatched =>
      isInitialized &&
      !isLoading &&
      !isRestoring &&
      error == null &&
      !isWatched &&
      !isMarkingWatched;

  PlayerState copyWith({
    bool? isInitialized,
    bool? isLoading,
    bool? isPlaying,
    bool? isBuffering,
    Duration? position,
    Duration? duration,
    String? error,
    bool clearError = false,
    bool? isCompleted,
    List<SubtitleTrack>? subtitleTracks,
    SubtitleTrack? currentSubtitleTrack,
    bool clearCurrentSubtitleTrack = false,
    bool? isRestoring,
    int? savedPosition,
    int? restoredPosition,
    bool clearRestoredPosition = false,
    double? volume,
    double? brightness,
    double? subtitleFontSize,
    double? playbackRate,
    String? notice,
    bool clearNotice = false,
    double? temporaryPlaybackRate,
    bool clearTemporaryPlaybackRate = false,
    bool? isWatched,
    bool? isMarkingWatched,
  }) {
    return PlayerState(
      isInitialized: isInitialized ?? this.isInitialized,
      isLoading: isLoading ?? this.isLoading,
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      error: error ?? (clearError ? null : this.error),
      isCompleted: isCompleted ?? this.isCompleted,
      subtitleTracks: subtitleTracks ?? this.subtitleTracks,
      currentSubtitleTrack:
          currentSubtitleTrack ??
          (clearCurrentSubtitleTrack ? null : this.currentSubtitleTrack),
      isRestoring: isRestoring ?? this.isRestoring,
      savedPosition: savedPosition ?? this.savedPosition,
      restoredPosition:
          restoredPosition ??
          (clearRestoredPosition ? null : this.restoredPosition),
      volume: volume ?? this.volume,
      brightness: brightness ?? this.brightness,
      subtitleFontSize: subtitleFontSize ?? this.subtitleFontSize,
      playbackRate: playbackRate ?? this.playbackRate,
      notice: notice ?? (clearNotice ? null : this.notice),
      temporaryPlaybackRate:
          temporaryPlaybackRate ??
          (clearTemporaryPlaybackRate ? null : this.temporaryPlaybackRate),
      isWatched: isWatched ?? this.isWatched,
      isMarkingWatched: isMarkingWatched ?? this.isMarkingWatched,
    );
  }
}

/// 原生播放引擎（Player + VideoController）构造入口。
///
/// 生产固定为 media_kit 实现；测试可覆盖本 Provider 以轻量替身隔离 libmpv。
typedef PlayerEngine = ({Player player, VideoController videoController});

final playerEngineFactoryProvider = Provider<PlayerEngine Function()>((ref) {
  return () {
    final player = Player();
    return (player: player, videoController: VideoController(player));
  };
});

final playerProvider = NotifierProvider.autoDispose
    .family<PlayerNotifier, PlayerState, PlayerConfig>(PlayerNotifier.new);

class PlayerNotifier extends Notifier<PlayerState> {
  PlayerNotifier(this.config);

  final PlayerConfig config;

  late final Player player;
  late final VideoController videoController;

  /// 本会话唯一的交互控制器：速率串行通道、手势句柄、生命周期与播放意图。
  late final PlaybackInteractionController _interaction;

  final _subscriptions = <StreamSubscription<dynamic>>[];
  Timer? _progressTimer;
  Future<void>? _disposeFuture;

  late final ProgressApi _progressApi;
  int _savedPosition = 0;
  bool _restoreHandled = false;
  bool _openCompleted = false;
  bool _startedPlayback = false;
  bool _hasOpened = false;
  bool _brightnessChanged = false;
  bool _defaultSubtitleApplied = false;
  bool _subtitleUserSelected = false;
  bool _disposing = false;
  bool _disposed = false;
  DateTime? _mediaExpiresAt;
  Timer? _mediaRefreshTimer;
  Timer? _mediaRefreshGuardTimer;
  bool _mediaTokenRefreshInFlight = false;
  bool _mediaRefreshAborted = false;
  bool _didNearExpiryReopen = false;

  /// 首次打开的媒体票据（与进度读取并行请求），只消费一次。
  Future<MediaTokenResult>? _initialTicket;

  /// 断点恢复失败回退从头播时的原断点（秒）：实际位置追上它或用户主动 seek 成功前，
  /// 屏蔽所有自动进度写（含短暂停、切集、释放）；播放自然完成仍可上报已看。
  int? _autoWriteBlockedUntil;

  /// 超时后迟到、且领先当前播放位置的远端断点（秒）：实际位置达到它或用户主动 seek
  /// 成功前屏蔽自动进度写（含暂停、定时器、切集、释放），避免较小位置覆盖服务端断点；
  /// 播放自然完成仍可上报已看。只属于本会话（本集本身份），不跨集/跨会话。
  int? _lateRemoteFloor;

  /// 远端断点查询已超时但仍在途：期间非已看的自动进度写只暂存最新一次（不落盘），
  /// 由迟到结果裁决——远端领先则丢弃暂存，否则（含请求失败）补写暂存，不丢进度。
  /// 用户主动 seek 成功即结束在途协调并丢弃暂存。暂存同步捕获身份与发件箱，
  /// 释放（退出/换集）后迟到结果仍可裁决。暂存时向发件箱取写入次序 order，补写经
  /// [ProgressOutbox.persistIfNoNewer] 在同一存储操作内核对：其后同身份同集已有更新
  /// 进度落盘（如重开同集的新会话已保存）则放弃补写。
  bool _remoteResumeInFlight = false;
  _HeldProgress? _heldProgress;

  /// 发件箱最终裁决（R22F-P1_1）：本会话写入者标识与自动保存起点版本。起点在确定起播位置时
  /// 登记，主动 seek 成功时推进；其后其他来源产生的领先断点不被自动播放进度回退。
  int? _writerToken;
  int? _writeBase;

  /// 最近一次主动 seek 成功时的写入次序：发起早于它的查询迟到结果不阻止本会话回看保存。
  int? _seekOrder;

  /// 用户主动 seek 成功次数；迟到远端断点只在请求发出后没有成功 seek 时才保护
  /// （失败的 seek 不算用户已调整进度）。
  int _seekSuccessSeq = 0;

  /// 自动保存失败只提示一次，避免定时器反复弹出。
  bool _autoSaveFailureNotified = false;

  /// 连续 seek 基线：最近一次 seek 目标，在 seekBaselineWindow 内作为相对 seek 起点。
  Duration? _seekBaseline;
  Timer? _seekBaselineTimer;

  /// seek 请求单调序号；基线归属以序号识别，相同目标的不同请求也不同号。
  int _seekSeq = 0;
  int? _seekBaselineOwner;

  @override
  PlayerState build() {
    _progressApi = ref.read(progressApiProvider);
    final engine = ref.read(playerEngineFactoryProvider)();
    player = engine.player;
    videoController = engine.videoController;
    _interaction = PlaybackInteractionController(
      // 唯一原生速率写入端口。
      writeRate: (rate) => player.setRate(rate),
      pauseAndReport: pauseAndReport,
      onRateChanged: _handleRateChanged,
      onNotice: (message) {
        if (!_sessionActive) {
          return;
        }
        _setState(state.copyWith(notice: message));
      },
      initialLifecycleState:
          WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    );
    _setupListeners();
    _subscriptions.add(
      ref
          .read(progressOutboxProvider)
          .watchedConfirmations
          .listen(_handleWatchedConfirmed),
    );
    // 真实 autoDispose 回调内禁止读取 state/ref：只同步标记关闭、解除计时与订阅，
    // 并与显式 dispose() 共用同一释放 Future。
    ref.onDispose(() {
      unawaited(_releaseOnRefDispose());
    });
    unawaited(_initialize());
    unawaited(_loadBrightness());
    unawaited(_loadVolume());
    return PlayerState(isInitialized: true, isLoading: true);
  }

  PlayerState get currentState => state;

  /// 会话仍有效：未进入释放流程且 Ref 仍挂载。访问 state/ref 前先确认。
  bool get _sessionActive => !_disposed && !_disposing && ref.mounted;

  /// 当前播放意图版本，只读转发控制器。
  int get playbackIntentRevision => _interaction.intentRevision;

  void _handleRateChanged(PlaybackRateSnapshot snapshot) {
    if (!_sessionActive) {
      return;
    }
    final temporary = snapshot.temporaryRate;
    _setState(
      state.copyWith(
        playbackRate: snapshot.baseRate,
        temporaryPlaybackRate: temporary,
        clearTemporaryPlaybackRate: temporary == null,
      ),
    );
  }

  void _setupListeners() {
    _subscriptions.add(player.stream.playing.listen(_handlePlaying));
    _subscriptions.add(player.stream.completed.listen(_handleCompleted));
    _subscriptions.add(player.stream.position.listen(_handlePosition));
    _subscriptions.add(player.stream.duration.listen(_handleDuration));
    _subscriptions.add(player.stream.buffering.listen(_handleBuffering));
    _subscriptions.add(player.stream.tracks.listen(_handleTracks));
    _subscriptions.add(player.stream.track.listen(_handleTrack));
    _subscriptions.add(player.stream.error.listen(_handleError));
  }

  Future<void> _initialize() async {
    // 先让出一次微任务：build 返回初始 state 后才可能同步写错误态。
    await Future<void>.value();
    if (!_sessionActive) {
      return;
    }
    final authState = ref.read(authProvider);
    // 未登录/无有效身份时不应以 userId=0 写入或上报进度（P11）。
    if (authState.stamp == null) {
      _setState(state.copyWith(isLoading: false, error: '请先登录'));
      return;
    }
    // 初始身份或客户端与本会话不符：立即终止，不发票据或进度请求。
    final stamp = _stampForConfig(authState);
    if (stamp == null) {
      _setState(state.copyWith(isLoading: false, error: '登录状态已变化，请返回后重新进入'));
      return;
    }
    final episodeId = config.episodeId;
    final outbox = ref.read(progressOutboxProvider);
    // 本会话写入者标识（发件箱最终裁决区分来源，R22F-P1_1）。
    _writerToken ??= outbox.reserveWriteOrder();
    final downloads = ref.read(downloadProvider.notifier);
    final degraded = authState.isSessionDegraded;

    // 登录有效时先读取本地断点快照与下载索引就绪；两者都已在内部消费异常。
    final snapshotFuture = _readSnapshot(outbox, stamp, episodeId);
    final readyFuture = _awaitDownloadsReady(downloads);
    final snapshot = await snapshotFuture;
    await readyFuture;
    if (!_initStillValid()) {
      return;
    }

    final localPath = downloads.localFilePath(config.serverUrl, episodeId);
    if (config.localOnly && localPath == null) {
      // 下载页进入只允许本地：缺文件明确提示，不自动改播网络。
      _setState(state.copyWith(isLoading: false, error: '本地文件不存在，请在下载页重新下载'));
      return;
    }
    final local = snapshot?.local;
    final hasPending = snapshot?.pending ?? false;
    var position = local != null && local.position > 0 ? local.position : 0;
    // 只有确认缓存中的已看来自服务端确认；待发记录的 watched 不算。
    var watched = !hasPending && (local?.watched ?? false);
    if (hasPending) {
      // 补报异步交给发件箱，不在初始化前置等待。
      unawaited(_flushInBackground(outbox, stamp, episodeId));
    }
    if (localPath != null) {
      if (!hasPending && !degraded && !config.localOnly) {
        // 普通在线命中本地且无 pending：远端断点最多等待 800ms，超时回缓存。
        final remote = await _readRemoteResume(
          outbox,
          stamp,
          snapshot,
          const Duration(milliseconds: 800),
        );
        if (!_initStillValid()) {
          return;
        }
        if (remote != null) {
          position = remote.position;
          watched = watched || remote.watched;
        }
      }
      // 有 pending、降级登录或本地专用：以本地正位置或 0 立即起播，不等网络。
    } else {
      // 流媒体：票据与进度同时请求；有 pending 直接用本地，其他最多等 2s。
      _initialTicket = _takeTicket(stamp, episodeId);
      if (!hasPending) {
        final remote = await _readRemoteResume(
          outbox,
          stamp,
          snapshot,
          const Duration(seconds: 2),
        );
        if (!_initStillValid()) {
          return;
        }
        if (remote != null) {
          position = remote.position;
          watched = watched || remote.watched;
        }
      }
    }

    // 起播位置已确定：此前已存在的断点视为本会话起点，之后其他来源的领先断点受保护。
    _writeBase = outbox.revisionOf(config.serverUrl, config.userId, episodeId);
    _savedPosition = position < 0 ? 0 : position;
    _setState(
      state.copyWith(
        savedPosition: _savedPosition,
        isRestoring: _savedPosition > 0,
        // 服务端为观看状态权威；已确认的 true 不被 false 覆盖。
        isWatched: state.isWatched || watched,
      ),
    );

    if (_disposed || _disposing) {
      return;
    }

    try {
      final Media media = await _buildOpenMedia();
      if (_disposed || _disposing) {
        return;
      }
      // 紧邻实际 open 前挂起速率通道，等待在途 rate 结束后再检查守卫。
      await _interaction.suspendForMediaOpen();
      if (_disposed || _disposing) {
        return;
      }
      await _openWithRateChannel(media);
      if (_disposed || _disposing) {
        return;
      }
      _hasOpened = true;
      _openCompleted = true;
      _startProgressTimer();
      final duration = await _waitForDuration();
      await _restoreAndStart(duration);
    } on MediaTokenUnsupported {
      _setState(state.copyWith(isLoading: false, error: '当前服务器不支持媒体票据，请升级服务器'));
      return;
    } catch (_) {
      if (!_initStillValid()) {
        // 取消或会话已过期：不写 UI。
        return;
      }
      if (_isWithin60sOfExpiry() && !_didNearExpiryReopen) {
        _didNearExpiryReopen = true;
        // _refreshMediaToken 内部已捕获异常并设置错误态/复位标志,不会逃逸到 zone(P1)。
        await _refreshMediaToken();
        if (_disposed || _disposing) {
          return;
        }
        if (!_hasOpened) {
          // 临近过期重试刷新失败,错误态已由 _refreshMediaToken 设置。
          return;
        }
        _openCompleted = true;
        _startProgressTimer();
        final duration = await _waitForDuration();
        await _restoreAndStart(duration);
        return;
      }
      _setState(state.copyWith(isLoading: false, error: '播放失败，请检查网络或重新登录'));
      return;
    }
  }

  /// 读取本地断点快照；会话失效或存储不可读时返回 null（调用方随后自行核对会话）。
  Future<_ResumeSnapshot?> _readSnapshot(
    ProgressOutbox outbox,
    SessionStamp stamp,
    int episodeId,
  ) async {
    try {
      return await outbox.snapshot(stamp, episodeId);
    } catch (_) {
      return null;
    }
  }

  /// 等待下载索引恢复；恢复失败只表示没有可信本地文件，不阻塞在线播放。
  static Future<void> _awaitDownloadsReady(DownloadNotifier downloads) async {
    try {
      await downloads.ready;
    } catch (_) {
      // 恢复失败由下载页提示；播放器按无本地文件处理。
    }
  }

  /// 有限等待远端断点。超时或失败返回 null（调用方回缓存）；迟到结果只按 C9 更新缓存
  /// 与已看，不能二次 seek。可接受的远端记录按 C9 合并；读取前后 revision 改变则重读本地。
  Future<({int position, bool watched})?> _readRemoteResume(
    ProgressOutbox outbox,
    SessionStamp stamp,
    _ResumeSnapshot? snapshot,
    Duration timeout,
  ) async {
    final episodeId = config.episodeId;
    final revision = snapshot?.revision ?? 0;
    // 请求发出时的用户成功 seek 序号：迟到前用户已主动 seek 成功则不再保护远端断点。
    final seekSeq = _seekSuccessSeq;
    // 请求发起次序：其结果写缓存时，早于此暂存的旧会话进度不得再补写覆盖（R22C-P1_1）。
    final requestOrder = outbox.reserveWriteOrder();
    // 快照无 pending 时，快照后仅由早于本请求发起的写入（旧会话补写等）造成的版本变化
    // 不使本请求结果失效（R22D-P1_1）。
    final tolerateOlder = snapshot != null && !snapshot.pending;
    final request = _progressApi.getEpisodeProgress(episodeId);
    final EpisodeProgress remote;
    try {
      remote = await request.timeout(timeout);
    } on TimeoutException {
      if (_seekSuccessSeq == seekSeq) {
        _remoteResumeInFlight = true;
      }
      unawaited(
        request.then<void>(
          (late) => _acceptLateRemote(
            outbox,
            stamp,
            late,
            revision,
            seekSeq,
            requestOrder,
            tolerateOlder,
          ),
          // 请求最终失败：没有远端断点，按存储链内重读的有效断点裁决暂存；
          // 其他会话已写入的领先断点仍登记保护（R22E-P1_1）。
          onError: (Object _, StackTrace _) {
            _settleHeldProgress(null, revision);
            unawaited(_protectEffectiveSince(outbox, stamp, revision, seekSeq));
          },
        ),
      );
      // 超时回本地：在存储链内重读最新缓存，而非沿用初始化快照（R22F-P1_1）。
      return _rereadLocal(outbox, stamp, episodeId);
    } catch (_) {
      // 进度查询失败时回本地，避免一次接口异常阻塞播放；同样重读最新缓存（R22F-P1_1）。
      return _rereadLocal(outbox, stamp, episodeId);
    }
    if (!_initStillValid()) {
      return null;
    }
    if (await _acceptRemote(
      outbox,
      stamp,
      remote,
      revision,
      requestOrder,
      tolerateOlder,
    )) {
      final cached = snapshot?.local;
      final position = remote.position > 0
          ? remote.position
          // 远端 0 不清本地正断点。
          : (cached != null && cached.position > 0 ? cached.position : 0);
      return (position: position, watched: remote.watched);
    }
    if (!_initStillValid()) {
      return null;
    }
    // 版本变化或已有 pending：丢弃远端断点，重读本地；服务端已看仍取并集。
    final reread = await _readSnapshot(outbox, stamp, episodeId);
    if (reread == null) {
      return null;
    }
    final local = reread.local;
    return (
      position: local != null && local.position > 0 ? local.position : 0,
      watched: remote.watched || (!reread.pending && (local?.watched ?? false)),
    );
  }

  /// 远端不可用时重读本地最新断点（pending 优先，否则确认缓存）；只有确认缓存的已看算数。
  /// 会话失效或存储不可读返回 null（调用方沿用初始化快照）。
  Future<({int position, bool watched})?> _rereadLocal(
    ProgressOutbox outbox,
    SessionStamp stamp,
    int episodeId,
  ) async {
    if (!_initStillValid()) {
      return null;
    }
    final reread = await _readSnapshot(outbox, stamp, episodeId);
    if (reread == null) {
      return null;
    }
    final local = reread.local;
    return (
      position: local != null && local.position > 0 ? local.position : 0,
      watched: !reread.pending && (local?.watched ?? false),
    );
  }

  Future<bool> _acceptRemote(
    ProgressOutbox outbox,
    SessionStamp stamp,
    EpisodeProgress remote,
    int revision,
    int requestOrder,
    bool tolerateOlder, {
    int? writer,
  }) async {
    final bool accepted;
    try {
      accepted = await outbox.acceptRemote(
        stamp,
        remote,
        revision,
        requestOrder: requestOrder,
        tolerateOlderWrites: tolerateOlder,
        writer: writer,
      );
    } catch (_) {
      return false;
    }
    if (accepted && tolerateOlder) {
      // 容忍分支可能以本查询结果写入 pending（被取代的旧补写已上报时），照常异步补报；
      // 无 pending 时补报直接跳过。
      unawaited(_flushInBackground(outbox, stamp, remote.episodeId));
    }
    return accepted;
  }

  /// 超时后迟到的远端断点：只更新确认缓存与已看状态，不再定位；领先当前播放位置时
  /// 登记保护，防止随后的自动上报用较小位置覆盖服务端断点。
  Future<void> _acceptLateRemote(
    ProgressOutbox outbox,
    SessionStamp stamp,
    EpisodeProgress remote,
    int revision,
    int seekSeq,
    int requestOrder,
    bool tolerateOlder,
  ) async {
    await _acceptRemote(
      outbox,
      stamp,
      remote,
      revision,
      requestOrder,
      tolerateOlder,
      // 请求发出后本会话已主动 seek 成功：迟到结果不作为本会话的领先断点（与 R22-1 一致）。
      writer: _seekSuccessSeq == seekSeq ? null : _writerToken,
    );
    _settleHeldProgress(remote.position, revision);
    // 远端被拒时不以其位置为准：另按存储链内重读的有效断点登记保护（R22E-P1_1）。
    unawaited(_protectEffectiveSince(outbox, stamp, revision, seekSeq));
    if (!_mayApplyAsyncResult()) {
      return;
    }
    if (_seekSuccessSeq == seekSeq) {
      _protectLateRemote(remote.position);
    }
    if (remote.watched && !state.isWatched) {
      _setState(state.copyWith(isWatched: true));
    }
  }

  /// 结束在途协调：暂存位置领先远端（或远端无结果）时补写暂存，否则丢弃。补写在存储链内
  /// 以本会话快照版本 [revision] 重读有效断点：快照后已被其他来源推进到领先暂存时放弃。
  /// 不读 state/ref，会话已释放后仍可执行。
  void _settleHeldProgress(int? remotePosition, int revision) {
    _remoteResumeInFlight = false;
    final held = _heldProgress;
    _heldProgress = null;
    if (held == null) {
      return;
    }
    var record = held.record;
    if (remotePosition != null && record.position <= remotePosition) {
      if (!record.watched) {
        return;
      }
      // 位置保护与已看合并分离（R22H-P2_1）：远端领先时暂存位置作废，已看仍合并补报；
      // position=0 哨兵由发件箱保留已有断点。
      record = _watchedOnly(record);
    }
    _persistHeld(held, record, sinceRevision: revision);
  }

  /// 主动 seek 结束在途协调时：暂存位置作废，只合并已看补报（不读 state/ref）。
  void _persistHeldWatched(_HeldProgress held) =>
      _persistHeld(held, _watchedOnly(held.record));

  void _persistHeld(
    _HeldProgress held,
    PendingProgress record, {
    int? sinceRevision,
  }) {
    final persisted = held.outbox.persistIfNoNewer(
      held.stamp,
      record,
      held.order,
      sinceRevision: sinceRevision,
      writer: _writerToken,
    );
    unawaited(
      persisted.then<void>((ok) {
        if (ok) {
          unawaited(
            _flushInBackground(held.outbox, held.stamp, held.record.episodeId),
          );
        }
      }, onError: (Object _, StackTrace _) {}),
    );
  }

  /// 迟到结果裁决后：快照后有效断点已变动且领先当前播放位置时登记保护（会话仍有效、
  /// 请求发出后未成功 seek）。
  Future<void> _protectEffectiveSince(
    ProgressOutbox outbox,
    SessionStamp stamp,
    int revision,
    int seekSeq,
  ) async {
    if (!_mayApplyAsyncResult()) {
      return;
    }
    final int? effective;
    try {
      effective = await outbox.effectiveSince(
        stamp,
        config.episodeId,
        revision,
      );
    } catch (_) {
      return;
    }
    if (effective == null ||
        !_mayApplyAsyncResult() ||
        _seekSuccessSeq != seekSeq) {
      return;
    }
    _protectLateRemote(effective);
  }

  void _protectLateRemote(int remotePosition) {
    final current = state.isRestoring
        ? _savedPosition
        : state.position.inSeconds;
    if (remotePosition <= current) {
      return;
    }
    final floor = _lateRemoteFloor;
    if (floor == null || remotePosition > floor) {
      _lateRemoteFloor = remotePosition;
    }
  }

  /// 经预读槽取当前集票据；立即挂错误处理，实际消费方仍拿到原错误。
  Future<MediaTokenResult> _takeTicket(SessionStamp stamp, int episodeId) {
    final future = ref.read(mediaPrefetchProvider).take(stamp, episodeId);
    unawaited(future.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    return future;
  }

  /// 初始化仍有效：会话未释放，且当前登录与客户端仍属于本会话 config。
  bool _initStillValid() {
    if (!_sessionActive) {
      return false;
    }
    return _stampForConfig(ref.read(authProvider)) != null;
  }

  /// 当前会话快照仍属于本会话 config（同服同用户，票据刷新不改变归属）且
  /// 全局 ApiClient 地址与票据一致时返回它，否则 null。调用方须保证 Ref 仍挂载。
  SessionStamp? _stampForConfig(AuthState authState) {
    final stamp = authState.stamp;
    if (stamp == null ||
        stamp.serverUrl != config.serverUrl ||
        stamp.userId != config.userId) {
      return null;
    }
    try {
      return ref.read(apiClientProvider).matchesSession(stamp) ? stamp : null;
    } catch (_) {
      return null;
    }
  }

  // 使用媒体票据打开播放地址；票据接口不可用时按硬失败处理。
  // refresh=true 为续期：只向原媒体 API 取当前集新票，不读写预取槽。
  Future<Media> _buildOpenMedia({bool refresh = false}) async {
    final authState = ref.read(authProvider);
    final serverUrl = authState.serverUrl ?? config.serverUrl;
    final localPath = ref
        .read(downloadProvider.notifier)
        .localFilePath(serverUrl, config.episodeId);
    if (localPath != null) {
      _mediaExpiresAt = null;
      _scheduleMediaTokenRefresh(null);
      return Media(
        localPath,
        start: _savedPosition > 0 ? Duration(seconds: _savedPosition) : null,
      );
    }
    if (config.localOnly) {
      // 本地专用：缺文件明确报错，不自动改播网络。
      throw StateError('本地文件不存在');
    }
    final Future<MediaTokenResult> Function(int episodeId) requestMediaToken;
    if (refresh) {
      requestMediaToken = ref.read(mediaApiProvider).fetchMediaToken;
    } else {
      final initial = _initialTicket;
      _initialTicket = null;
      if (initial != null) {
        requestMediaToken = (_) => initial;
      } else {
        final stamp = _stampForConfig(authState);
        if (stamp == null) {
          throw StateError('会话已切换，放弃取票');
        }
        requestMediaToken = (episodeId) => _takeTicket(stamp, episodeId);
      }
    }
    final built = await buildPlayerMedia(
      requestMediaToken: requestMediaToken,
      serverUrl: serverUrl,
      episodeId: config.episodeId,
      startPositionSeconds: _savedPosition,
    );
    _mediaExpiresAt = built.expiresAt;
    _scheduleMediaTokenRefresh(built.expiresAt);
    return built.media;
  }

  void _scheduleMediaTokenRefresh(DateTime? expiresAt) {
    _mediaRefreshTimer?.cancel();
    if (expiresAt == null || !expiresAt.isAfter(DateTime.now())) {
      return;
    }
    var delay =
        expiresAt.difference(DateTime.now()) - const Duration(minutes: 5);
    if (delay < const Duration(minutes: 1)) {
      delay = const Duration(minutes: 1);
    }
    _mediaRefreshTimer = Timer(delay, () {
      // 临近过期前的主动续期:失败不弹错误(当前播放仍用旧票据),仅复位标志稍后重试(P1)。
      unawaited(_refreshMediaToken(setErrorOnFailure: false));
    });
  }

  bool _isWithin60sOfExpiry() {
    final expiresAt = _mediaExpiresAt;
    if (expiresAt == null) {
      return false;
    }
    return !DateTime.now().isBefore(
      expiresAt.subtract(const Duration(seconds: 60)),
    );
  }

  Future<void> _refreshMediaToken({bool setErrorOnFailure = true}) async {
    if (_mediaTokenRefreshInFlight || _disposed || _disposing) {
      return;
    }
    _mediaTokenRefreshInFlight = true;
    _mediaRefreshAborted = false;
    try {
      final media = await _buildOpenMedia(refresh: true);
      if (_disposed || _disposing || _mediaRefreshAborted) {
        return;
      }
      final resume = state.position;
      final wasPlaying = state.isPlaying;
      final capturedIntentRevision = _interaction.intentRevision;
      await _interaction.suspendForMediaOpen();
      if (_disposed || _disposing) {
        return;
      }
      if (_mediaRefreshAborted) {
        // 已挂起但放弃重开：旧引擎仍有效，恢复其速率通道。
        await _interaction.resumeAfterMediaOpen();
        return;
      }
      await _openWithRateChannel(media);
      if (_disposed || _disposing) {
        return;
      }
      _hasOpened = true;
      if (_mediaRefreshAborted) {
        // 守卫已进入终态错误：迟到的 open 不再定位或续播。
        return;
      }
      _didNearExpiryReopen = false;
      if (resume > Duration.zero) {
        try {
          await player.seek(resume);
        } catch (_) {}
        if (_disposed || _disposing || _mediaRefreshAborted) {
          return;
        }
      }
      // 以最新播放意图为准，不能让旧 isPlaying 快照推翻后续暂停/后台。
      if (_interaction.shouldPlayAfterMediaOpen(
        wasPlaying: wasPlaying,
        capturedIntentRevision: capturedIntentRevision,
      )) {
        try {
          await player.play();
        } catch (_) {}
      }
    } on MediaTokenUnsupported {
      // 媒体票据不支持(老服务器)时给出明确提示,避免静默卡死(P1)。
      if (setErrorOnFailure && !_disposed && !_disposing) {
        _setState(
          state.copyWith(isLoading: false, error: '当前服务器不支持媒体票据，请升级服务器'),
        );
      }
      _didNearExpiryReopen = false;
    } catch (_) {
      // 其它错误(如网络故障)降级为通用提示,并复位 NearExpiry 标志以便下次仍可尝试(P1)。
      if (setErrorOnFailure && !_disposed && !_disposing) {
        _setState(state.copyWith(isLoading: false, error: '播放失败，请检查网络或重新登录'));
      }
      _didNearExpiryReopen = false;
    } finally {
      _mediaRefreshGuardTimer?.cancel();
      _mediaRefreshGuardTimer = null;
      _mediaTokenRefreshInFlight = false;
    }
  }

  // 实际发起 open(play:false)：失败才标记 mediaOpenFailed；成功后强制应用最新基准速率。
  Future<void> _openWithRateChannel(Media media) async {
    try {
      await player.open(media, play: false);
    } catch (_) {
      _interaction.mediaOpenFailed();
      rethrow;
    }
    if (_disposed || _disposing) {
      return;
    }
    await _interaction.resumeAfterMediaOpen();
  }

  // 临近过期触发刷新后启动守卫:若刷新在超时内仍未完成(如网络挂起),
  // 回退到错误态,避免 _handleError 在刷新期间吞掉所有 player 错误导致无提示卡死(P10)。
  void _startMediaRefreshGuard() {
    _mediaRefreshGuardTimer?.cancel();
    _mediaRefreshGuardTimer = Timer(const Duration(seconds: 15), () {
      _mediaRefreshGuardTimer = null;
      if (_disposed || _disposing) {
        return;
      }
      if (_mediaTokenRefreshInFlight) {
        // 只置 abort 与错误态,不要在这里把 _mediaTokenRefreshInFlight 清回 false:
        // 原 _refreshMediaToken 仍可能卡在 _buildOpenMedia() 里,若提前清标志,
        // _handleError 会误判"无刷新在进行"而再开一次刷新;新刷新开头又把 abort 复位,
        // 旧请求检查 abort 时已失效,两条路径会同时 player.open(P10 第二轮 review)。
        // in-flight 标志交给进行中 _refreshMediaToken 的 finally 清理。
        _mediaRefreshAborted = true;
        _didNearExpiryReopen = false;
        // 终态错误撤销 boost 与本次刷新捕获的自动续播许可（同 _handleError 终态）。
        _interaction.requestPause();
        _setState(state.copyWith(isLoading: false, error: '播放失败，请检查网络或重新登录'));
      }
    });
  }

  void _handlePlaying(bool playing) {
    if (_disposed) {
      return;
    }
    final wasPlaying = state.isPlaying;
    _setState(state.copyWith(isPlaying: playing));
    _interaction.onPlayingChanged(playing);
    if (!playing &&
        wasPlaying &&
        !state.isRestoring &&
        !_disposing &&
        !_disposed) {
      _persistQuietly();
    }
  }

  void _handleCompleted(bool completed) {
    if (_disposed) {
      return;
    }
    _setState(
      state.copyWith(
        isCompleted: completed,
        isPlaying: completed ? false : state.isPlaying,
      ),
    );
    if (completed && !_disposing && !_disposed) {
      // 完成即撤销 boost 与旧自动播放许可。
      _interaction.requestPause();
      _persistQuietly(forceWatched: true);
    }
  }

  void _handlePosition(Duration position) {
    if (_disposed) {
      return;
    }
    final blockedUntil = _autoWriteBlockedUntil;
    if (blockedUntil != null &&
        !state.isRestoring &&
        position.inSeconds >= blockedUntil - 2) {
      // 实际位置已追上原断点：解除自动进度写屏蔽。
      _autoWriteBlockedUntil = null;
    }
    final lateFloor = _lateRemoteFloor;
    if (lateFloor != null &&
        !state.isRestoring &&
        position.inSeconds >= lateFloor) {
      // 自然播放已达到迟到的远端断点：恢复正常上报。
      _lateRemoteFloor = null;
    }
    _setState(state.copyWith(position: position));
  }

  void _handleDuration(Duration duration) {
    if (_disposed) {
      return;
    }
    _setState(state.copyWith(duration: duration));
  }

  void _handleBuffering(bool buffering) {
    if (_disposed) {
      return;
    }
    _setState(state.copyWith(isBuffering: buffering));
  }

  void _handleTracks(Tracks tracks) {
    if (_disposed) {
      return;
    }
    final subtitleTracks = tracks.subtitle
        .where((track) => track.id != 'auto' && track.id != 'no')
        .toList(growable: false);
    _setState(
      state.copyWith(subtitleTracks: List.unmodifiable(subtitleTracks)),
    );
    if (!_defaultSubtitleApplied &&
        !_subtitleUserSelected &&
        subtitleTracks.isNotEmpty) {
      unawaited(_applyDefaultSubtitle(subtitleTracks.first));
    }
  }

  Future<void> _applyDefaultSubtitle(SubtitleTrack track) async {
    _defaultSubtitleApplied = true;
    try {
      await player.setSubtitleTrack(track);
      if (!_disposed && !_disposing) {
        _setState(state.copyWith(currentSubtitleTrack: track));
      }
    } catch (_) {
      _defaultSubtitleApplied = false;
    }
  }

  void _handleTrack(Track track) {
    if (_disposed) {
      return;
    }
    final subtitle = track.subtitle;
    // 仅在字幕轨真正变化时更新当前字幕;视频/音频轨变化带来的空字幕轨
    // (SubtitleTrack.empty, id 为 '')不应覆盖已选字幕,否则 UI 会误显示已选中(P7)。
    if (subtitle.id.isEmpty) {
      return;
    }
    if (subtitle.id == 'auto' || subtitle.id == 'no') {
      _setState(state.copyWith(clearCurrentSubtitleTrack: true));
      return;
    }
    _setState(state.copyWith(currentSubtitleTrack: subtitle));
  }

  void _handleError(String message) {
    if (_disposed) {
      return;
    }
    if (_mediaTokenRefreshInFlight) {
      return;
    }
    if (_isWithin60sOfExpiry()) {
      if (!_didNearExpiryReopen) {
        _didNearExpiryReopen = true;
        unawaited(_refreshMediaToken());
        // 启动守卫:若刷新在超时内仍未恢复播放,回退到错误态(P10)。
        _startMediaRefreshGuard();
      }
      return;
    }
    // 终态错误撤销 boost 与旧自动播放许可。
    _interaction.requestPause();
    _setState(
      state.copyWith(
        isLoading: false,
        error: message.trim().isEmpty ? '播放失败，请检查网络或重新登录' : message,
      ),
    );
  }

  Future<Duration> _waitForDuration() async {
    final current = player.state.duration;
    if (current > Duration.zero) {
      return current;
    }
    try {
      return await player.stream.duration
          .firstWhere((duration) => duration > Duration.zero)
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      return player.state.duration;
    }
  }

  Future<void> _restoreAndStart(Duration duration) async {
    if (_disposed || _disposing || !_openCompleted || _restoreHandled) {
      return;
    }

    if (_savedPosition <= 0) {
      _restoreHandled = true;
      _setState(state.copyWith(isLoading: false, isRestoring: false));
      await _startPlaybackIfReady();
      return;
    }

    if (duration > Duration.zero && _savedPosition >= duration.inSeconds) {
      try {
        await player.seek(Duration.zero);
      } catch (_) {
        // 已看完或服务端记录越界时，仍允许从头播放。
      }
      if (_disposed || _disposing) {
        return;
      }
      _restoreHandled = true;
      _setState(
        state.copyWith(
          isLoading: false,
          isRestoring: false,
          position: Duration.zero,
        ),
      );
      await _startPlaybackIfReady();
      return;
    }

    final target = Duration(seconds: _savedPosition);
    final restored = await _confirmResumePosition(target);
    if (_disposed || _disposing) {
      return;
    }
    if (!restored) {
      // 断点恢复失败时不进入终态 error（媒体已加载、从头播放完全可行），
      // 回退为从头播放，但保留原来的正进度哨兵，避免后续 0 上报覆盖服务端断点。
      // 追上原断点或用户主动 seek 成功前屏蔽所有自动进度写，并提示从头播放。
      final origSaved = _savedPosition;
      _autoWriteBlockedUntil = origSaved;
      _restoreHandled = true;
      _setState(
        state.copyWith(
          isLoading: false,
          isRestoring: false,
          savedPosition: origSaved,
          position: Duration.zero,
          notice: '断点恢复失败，已从头播放',
        ),
      );
      try {
        await player.seek(Duration.zero);
      } catch (_) {
        // seek 失败也允许继续播放（不支持 seek 的流从当前位置开始）。
      }
      await _startPlaybackIfReady();
      return;
    }

    _restoreHandled = true;
    _setState(
      state.copyWith(
        position: player.state.position,
        isLoading: false,
        isRestoring: false,
        restoredPosition: _savedPosition,
      ),
    );
    await _startPlaybackIfReady();
  }

  Future<bool> _confirmResumePosition(Duration target) async {
    if (_isPositionNear(player.state.position, target)) {
      return true;
    }
    // Media.start 在 libmpv 的 on_load 钩子中生效，先等待原生层完成起播定位。
    if (await _waitForPosition(target, const Duration(seconds: 4))) {
      return true;
    }

    // 极慢网络下 on_load 可能延迟；文件已加载后再用 seek 做有限兜底。
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_disposed || _disposing) {
        return false;
      }
      if (_isPositionNear(player.state.position, target)) {
        return true;
      }
      try {
        await player.seek(target);
      } catch (_) {
        // 下一轮继续尝试，避免一次 seek 请求失败导致从 0 播放。
      }
      if (_isPositionNear(player.state.position, target)) {
        return true;
      }
      if (await _waitForPosition(target, const Duration(milliseconds: 1200))) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _waitForPosition(Duration target, Duration timeout) async {
    final completer = Completer<bool>();
    late final StreamSubscription<Duration> subscription;
    Timer? timer;

    void complete(bool value) {
      if (!completer.isCompleted) {
        completer.complete(value);
      }
    }

    subscription = player.stream.position.listen((position) {
      if (_isPositionNear(position, target)) {
        complete(true);
      }
    });
    timer = Timer(timeout, () => complete(false));

    final result = await completer.future;
    timer.cancel();
    await subscription.cancel();
    return result;
  }

  Future<void> _startPlaybackIfReady() async {
    if (!_openCompleted ||
        _startedPlayback ||
        !_restoreHandled ||
        state.isRestoring ||
        _disposed ||
        _disposing) {
      return;
    }
    // 初始化自动起播同样检查当前意图（含恢复失败回退从头播放）。
    if (!_interaction.mayPlay) {
      return;
    }
    _startedPlayback = true;
    try {
      await player.play();
    } catch (_) {
      _startedPlayback = false;
      if (_disposed || _disposing) {
        return;
      }
      _setState(state.copyWith(error: '播放失败，请检查网络或重新登录'));
    }
  }

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!_disposing &&
          !_disposed &&
          state.isPlaying &&
          !state.isBuffering &&
          !state.isRestoring) {
        _persistQuietly();
      }
    });
  }

  /// 普通播放按钮/双击不带版本；条件续播传入暂停后捕获的版本。
  Future<void> play({int? expectedIntentRevision}) async {
    if (_disposed || _disposing) {
      return;
    }
    if (!_interaction.requestPlay(
      expectedIntentRevision: expectedIntentRevision,
    )) {
      return;
    }
    await player.play();
  }

  Future<void> pause() => pauseAndReport();

  /// 暂停并登记本地保存：原生暂停与必要的本地持久化并行，二者都完成才算成功，
  /// HTTP ACK 不阻塞。原生失败沿原异常；落盘失败（含身份已切换未能写入）抛 StateError。
  /// 抛错前若会话仍挂载就设置 notice；调用方（换集等待）据此保留原集。
  Future<void> pauseAndReport() async {
    if (_disposed || _disposing) {
      return;
    }
    // 首次 await 前同步清除播放意图。
    _interaction.requestPause();
    // 同样在首个 await 前同步捕获旧集、位置、watched、身份与 outbox，并登记本地持久化；
    // native pause 返回后会话可能已被换集/退出释放，不能再读 state/ref。
    final persisted = _persistCurrentProgress();
    Object? nativeError;
    StackTrace? nativeStack;
    try {
      await player.pause();
    } catch (error, stackTrace) {
      nativeError = error;
      nativeStack = stackTrace;
    }
    StateError? persistError;
    try {
      if (!await persisted) {
        persistError = StateError('会话已切换，本地进度未保存');
      }
    } on StateError catch (error) {
      persistError = error;
    } catch (error) {
      persistError = StateError('本地进度保存失败：$error');
    }
    if (nativeError != null) {
      _noticeIfActive('暂停失败，请重试');
      Error.throwWithStackTrace(nativeError, nativeStack!);
    }
    if (persistError != null) {
      _noticeIfActive('本地保存进度失败，请重试');
      throw persistError;
    }
  }

  void _noticeIfActive(String message) {
    if (_sessionActive) {
      _setState(state.copyWith(notice: message));
    }
  }

  /// 将当前会话剧集单向标为已看：固定发送 position=0 哨兵与 watched=true。
  ///
  /// 不触碰播放器位置、播放/暂停、倍速与字幕；操作性异常在此消费并以 notice 提示。
  Future<void> markCurrentEpisodeWatched() async {
    if (!_sessionActive || !_hasOpened) {
      return;
    }
    if (!state.canMarkWatched) {
      return;
    }
    final episodeId = config.episodeId;
    if (episodeId <= 0) {
      return;
    }
    final authState = ref.read(authProvider);
    final token = authState.token;
    if (token == null || token.isEmpty || !_matchesSessionIdentity(authState)) {
      return;
    }
    // 第一个 await 前登记在途并发出请求；请求始终归属本会话的 episodeId。
    _setState(state.copyWith(isMarkingWatched: true));
    final request = _progressApi.reportProgress(
      episodeId,
      0,
      true,
      token: token,
    );
    try {
      await request;
    } catch (error) {
      if (!_mayApplyAsyncResult()) {
        return;
      }
      final message = error is ApiException && error.code == 1002
          ? '该集已不存在，请重新加载集数列表'
          : describeApiError(error);
      _setState(
        state.copyWith(isMarkingWatched: false, notice: '标记失败：$message'),
      );
      return;
    }
    if (!_mayApplyAsyncResult()) {
      return;
    }
    // 服务确认后只在本地合并已看并保留断点，不创建待发记录。
    final stamp = _stampForConfig(ref.read(authProvider));
    if (stamp != null) {
      final remembered = ref
          .read(progressOutboxProvider)
          .rememberWatched(stamp, episodeId);
      unawaited(
        remembered.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
    _setState(state.copyWith(isWatched: true, isMarkingWatched: false));
  }

  /// 异步结果回写资格：会话未关闭、Ref 仍有效，且当前 user/server 仍与本会话一致。
  /// 同用户同服务的票据刷新不改变归属。
  bool _mayApplyAsyncResult() {
    if (!_sessionActive) {
      return false;
    }
    return _matchesSessionIdentity(ref.read(authProvider));
  }

  /// 当前登录身份与本会话 config 一致：有效登录、正 user ID 相同、服务器相同，
  /// 且全局 ApiClient 指向对应的 `<serverUrl>/api/`。
  bool _matchesSessionIdentity(AuthState authState) {
    final user = authState.user;
    if (authState.status != AuthStatus.authenticated ||
        user == null ||
        user.id <= 0 ||
        user.id != config.userId ||
        authState.serverUrl != config.serverUrl) {
      return false;
    }
    final expectedBaseUrl = _apiBaseUrlFor(config.serverUrl);
    return expectedBaseUrl != null &&
        ref.read(apiClientProvider).baseUrl == expectedBaseUrl;
  }

  Future<void> seek(Duration position) async {
    if (_disposed || _disposing) {
      return;
    }
    final target = _clampDuration(position, state.duration);
    // 同步登记基线：position 流在 seek 期间可能仍报旧值，连点需基于目标累加。
    final seq = ++_seekSeq;
    _setSeekBaseline(target, seq);
    try {
      await player.seek(target);
      if (_disposed || _disposing) {
        return;
      }
      // 用户主动 seek 成功：解除恢复失败后的自动进度写屏蔽（失败不解锁）。
      _autoWriteBlockedUntil = null;
      // 主动 seek（含回看）成功同样解除迟到远端断点保护，并结束在途协调（丢弃暂存）。
      _lateRemoteFloor = null;
      _seekSuccessSeq++;
      _remoteResumeInFlight = false;
      // 暂存位置作废，但已达到的已看照常合并补报（R22I-P2_1）：position=0 哨兵保留已有断点，
      // 随后回看位置的保存再与之合并。
      final held = _heldProgress;
      _heldProgress = null;
      if (held != null && held.record.watched) {
        _persistHeldWatched(held);
      }
      // 主动 seek 成功：推进自动保存起点，此后允许保存低于既有断点的回看位置。
      if (_writeBase != null) {
        final outbox = ref.read(progressOutboxProvider);
        _writeBase = outbox.revisionOf(
          config.serverUrl,
          config.userId,
          config.episodeId,
        );
        _seekOrder = outbox.reserveWriteOrder();
      }
      _setState(state.copyWith(position: target, isCompleted: false));
    } catch (_) {
      if (_disposed || _disposing) {
        return;
      }
      // 仅清本次登记的基线；挂起期间后续 seek 已登记的新基线保持不动。
      if (_seekBaselineOwner == seq) {
        _clearSeekBaseline();
      }
      _setState(state.copyWith(notice: '跳转失败，请稍后重试'));
    }
  }

  /// 以「有效基线，否则 state.position」为起点位移 delta（正负皆可）。
  /// 返回钳制到 [0, duration - seekEndMargin] 后的目标；null 表示拒绝，
  /// 含钳制后目标未沿 delta 方向前进（delta > 0 且目标 <= 起点、
  /// delta < 0 且目标 >= 起点、delta == 0）。
  /// 目标通过既有 seek() 下发；seek 的失败仍走 notice，不抛错。
  Duration? seekBy(Duration delta) {
    if (_disposed || _disposing) {
      return null;
    }
    if (!state.canSeekRelative) {
      return null;
    }
    // 票据刷新重开后会 seek 回旧位置，此时相对 seek 会被覆盖。
    if (_mediaTokenRefreshInFlight) {
      return null;
    }
    final start = _seekBaseline ?? state.position;
    var upper = state.duration - seekEndMargin;
    if (upper < Duration.zero) {
      upper = Duration.zero;
    }
    var target = start + delta;
    if (target < Duration.zero) {
      target = Duration.zero;
    } else if (target > upper) {
      target = upper;
    }
    if (delta == Duration.zero ||
        (delta > Duration.zero && target <= start) ||
        (delta < Duration.zero && target >= start)) {
      return null;
    }
    unawaited(seek(target));
    return target;
  }

  void _setSeekBaseline(Duration target, int owner) {
    _seekBaseline = target;
    _seekBaselineOwner = owner;
    _seekBaselineTimer?.cancel();
    _seekBaselineTimer = Timer(seekBaselineWindow, _clearSeekBaseline);
  }

  void _clearSeekBaseline() {
    _seekBaselineTimer?.cancel();
    _seekBaselineTimer = null;
    _seekBaseline = null;
    _seekBaselineOwner = null;
  }

  Future<void> setVolume(double value) async {
    if (_disposed || _disposing) {
      return;
    }
    final normalized = _clamp01(value);
    try {
      await VolumeController.instance.setVolume(normalized);
    } catch (_) {
      // 某些平台不支持设置音量时保持播放不中断。
    }
    if (_disposed || _disposing) {
      return;
    }
    _setState(state.copyWith(volume: normalized));
  }

  Future<void> setBrightness(double value) async {
    if (_disposed || _disposing) {
      return;
    }
    final normalized = _clamp01(value);
    try {
      await ScreenBrightness.instance.setApplicationScreenBrightness(
        normalized,
      );
      _brightnessChanged = true;
    } catch (_) {
      // 某些平台不支持设置亮度时保持播放不中断。
    }
    if (_disposed || _disposing) {
      return;
    }
    _setState(state.copyWith(brightness: normalized));
  }

  Future<void> setSubtitleTrack(SubtitleTrack track) async {
    if (_disposed || _disposing) {
      return;
    }
    _subtitleUserSelected = true;
    try {
      await player.setSubtitleTrack(track);
      if (_disposed || _disposing) {
        return;
      }
      if (track.id == 'no' || track.id == 'auto') {
        _setState(state.copyWith(clearCurrentSubtitleTrack: true));
      } else {
        _setState(state.copyWith(currentSubtitleTrack: track));
      }
    } catch (_) {
      if (_disposed || _disposing) {
        return;
      }
      _setState(state.copyWith(notice: '字幕切换失败'));
    }
  }

  Future<void> setNoSubtitle() => setSubtitleTrack(SubtitleTrack.no());

  void setSubtitleFontSize(double value) {
    if (_disposed || _disposing) {
      return;
    }
    _setState(state.copyWith(subtitleFontSize: value.clamp(20, 28).toDouble()));
  }

  Future<void> setPlaybackRate(double value) async {
    if (_disposed || _disposing) {
      return;
    }
    // 正常菜单只走控制器速率通道，失败回滚/提示由控制器负责。
    _interaction.setBaseRate(value);
    await _interaction.flushRates();
  }

  /// 根据调用时最新状态判断是否允许开始长按临时倍速。
  TemporaryBoostSession? beginTemporaryBoost() {
    final current = state;
    final eligible =
        current.isPlaying &&
        !current.isLoading &&
        !current.isRestoring &&
        !current.isCompleted &&
        current.error == null &&
        !_disposing &&
        !_disposed;
    return _interaction.beginBoost(eligible: eligible);
  }

  /// 应用生命周期入口：由 PlayerScreen 转发，交给控制器决策。
  Future<void> handleAppLifecycleState(AppLifecycleState lifecycleState) async {
    if (_disposed || _disposing) {
      return;
    }
    await _interaction.handleLifecycleState(lifecycleState);
  }

  void consumeRestoredPosition() {
    if (_disposed || state.restoredPosition == null) {
      return;
    }
    _setState(state.copyWith(clearRestoredPosition: true));
  }

  void consumeNotice() {
    if (_disposed || state.notice == null) {
      return;
    }
    _setState(state.copyWith(clearNotice: true));
  }

  Future<void> _loadBrightness() async {
    try {
      final value = await ScreenBrightness.instance.system;
      if (!_disposed && !_disposing) {
        _setState(state.copyWith(brightness: _clamp01(value)));
      }
    } catch (_) {
      // 读取失败时使用默认亮度，不影响播放器。
    }
  }

  Future<void> _loadVolume() async {
    try {
      final value = await VolumeController.instance.getVolume();
      if (!_disposed && !_disposing) {
        _setState(state.copyWith(volume: _clamp01(value)));
      }
    } catch (_) {
      // 读取失败时使用默认音量，不影响播放器。
    }
  }

  /// 自动上报入口（定时器、播放停止、完成）：登记持久化并消费异常，不产生未处理 Future。
  void _persistQuietly({bool forceWatched = false}) {
    final Future<bool> persisted;
    try {
      persisted = _persistCurrentProgress(forceWatched: forceWatched);
    } catch (_) {
      return;
    }
    unawaited(
      persisted.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (_autoSaveFailureNotified) {
            return;
          }
          _autoSaveFailureNotified = true;
          _noticeIfActive('本地保存进度失败');
        },
      ),
    );
  }

  /// 按当前状态登记本地持久化。true 表示无需写入或已成功落盘；false 表示身份已不属于
  /// 本会话而未写入；存储拒绝抛 StateError。
  Future<bool> _persistCurrentProgress({bool forceWatched = false}) {
    if (_disposed) {
      return Future<bool>.value(true);
    }
    // 恢复失败回退从头播：追上原断点或主动 seek 成功前不写位置（自然完成仍可上报已看）。
    // 迟到远端断点领先当前位置：达到它或主动 seek 成功前同样不写位置。
    // 位置保护与已看合并分离（R22H-P2_1）：受保护期间自动达到已看阈值时只合并已看并补报，
    // 保留领先断点（position=0 哨兵），未达阈值不写。
    if ((_autoWriteBlockedUntil != null || _lateRemoteFloor != null) &&
        !forceWatched) {
      if (!_isWatched(state.position)) {
        return Future<bool>.value(true);
      }
      return _persistProgress(
        position: state.position,
        watched: true,
        watchedOnly: true,
        hold: _remoteResumeInFlight,
      );
    }
    return _persistProgress(
      position: state.position,
      watched: forceWatched || _isWatched(state.position),
      // 远端断点在途：只暂存，由迟到结果裁决（自然完成仍直接上报已看）。
      hold: _remoteResumeInFlight && !forceWatched,
    );
  }

  /// 同步捕获快照并登记本地持久化（第一个 await 前完成），落盘成功后再异步补报。
  ///
  /// 调用方须保证会话仍有效（Ref 挂载）；记录归属于本会话 config 的
  /// serverUrl/userId/episodeId，而非发送时的当前账号。
  ///
  /// [watchedOnly]：只合并已看，记录以 position=0 哨兵登记，由发件箱保留已有断点。
  Future<bool> _persistProgress({
    required Duration position,
    required bool watched,
    bool hold = false,
    bool watchedOnly = false,
  }) {
    if (_disposed || !_hasOpened) {
      return Future<bool>.value(true);
    }
    // 断点恢复确认完成前（媒体尚未定位到断点，position 为 0 或瞬态值）
    // 不写本地，避免覆盖已保存的断点；与 _handlePlaying/定时器路径一致。
    if (state.isRestoring) {
      return Future<bool>.value(true);
    }
    final safePosition = position.inSeconds < 0 ? 0 : position.inSeconds;
    if (!shouldQueueProgress(safePosition)) {
      return Future<bool>.value(true);
    }
    final stamp = _stampForConfig(ref.read(authProvider));
    if (stamp == null) {
      // 账号或服务器已变：不借当前账号写入旧身份的记录。
      return Future<bool>.value(false);
    }
    final episodeId = config.episodeId;
    final outbox = ref.read(progressOutboxProvider);
    final record = PendingProgress(
      serverUrl: config.serverUrl,
      userId: config.userId,
      episodeId: episodeId,
      position: watchedOnly ? 0 : safePosition,
      watched: watched,
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );
    if (hold) {
      _heldProgress = (
        outbox: outbox,
        stamp: stamp,
        record: record,
        order: outbox.reserveWriteOrder(),
      );
      return Future<bool>.value(true);
    }
    // 实际写入晚于任何暂存，暂存作废。
    _heldProgress = null;
    final persisted = outbox.persist(
      stamp,
      record,
      writer: _writerToken,
      autoBase: _writeBase,
      seekOrder: _seekOrder,
    );
    // 先完成持久化再异步启动补报；长寿命发件箱继续发送，不读失效 ref。
    unawaited(
      persisted.then<void>((ok) {
        if (ok) {
          unawaited(_flushInBackground(outbox, stamp, episodeId));
        }
      }, onError: (Object _, StackTrace _) {}),
    );
    return persisted;
  }

  /// 发件箱确认本会话所属身份与剧集 watched=true（含旧会话补报）：同步当前已看状态，
  /// 无需等待下一次暂存或暂停（R22J-P3_1）。其他剧集或身份的确认不影响本会话。
  void _handleWatchedConfirmed(String identityKey) {
    if (!_mayApplyAsyncResult() || state.isWatched) {
      return;
    }
    if (identityKey !=
        '${config.serverUrl}|${config.userId}|${config.episodeId}') {
      return;
    }
    _setState(state.copyWith(isWatched: true));
  }

  /// 后台单集补报：会话与身份未变时只合并服务端确认的 true，后来的 false 不覆盖 true。
  Future<void> _flushInBackground(
    ProgressOutbox outbox,
    SessionStamp stamp,
    int episodeId,
  ) async {
    final bool confirmedWatched;
    try {
      confirmedWatched = await outbox.flushEpisode(stamp, episodeId);
    } catch (_) {
      return;
    }
    if (confirmedWatched && _mayApplyAsyncResult() && !state.isWatched) {
      _setState(state.copyWith(isWatched: true));
    }
  }

  /// 只合并已看的同集记录：position=0 哨兵，发件箱据此保留已有断点。
  static PendingProgress _watchedOnly(PendingProgress record) =>
      PendingProgress(
        serverUrl: record.serverUrl,
        userId: record.userId,
        episodeId: record.episodeId,
        position: 0,
        watched: true,
        updatedAt: record.updatedAt,
      );

  bool _isWatched(Duration position) {
    final totalMilliseconds = state.duration.inMilliseconds;
    return totalMilliseconds > 0 &&
        position.inMilliseconds >= totalMilliseconds * 0.9;
  }

  /// 显式释放。存活状态下先按 pause 同样的规则同步登记末次本地保存，
  /// 再进入与真实 autoDispose 共用的释放 Future。
  Future<void> dispose() {
    final running = _disposeFuture;
    if (running != null) {
      return running;
    }
    Future<bool>? finalSave;
    if (!_disposed && !_disposing && ref.mounted) {
      try {
        finalSave = _persistCurrentProgress();
      } catch (_) {
        finalSave = null;
      }
    }
    final future = _disposeInternal(finalSave);
    _disposeFuture = future;
    return future;
  }

  /// 真实 ref.onDispose 入口：不进入会读取 state/ref 的显式保存分支。
  Future<void> _releaseOnRefDispose() {
    final running = _disposeFuture;
    if (running != null) {
      return running;
    }
    final future = _disposeInternal(null);
    _disposeFuture = future;
    return future;
  }

  Future<void> _disposeInternal(Future<bool>? registeredSave) async {
    if (_disposed) {
      return;
    }
    // 最先同步关闭交互控制器，不等待速率通道恢复。
    _interaction.dispose();
    _disposing = true;
    _disposed = true;
    _progressTimer?.cancel();
    _progressTimer = null;
    _mediaRefreshTimer?.cancel();
    _mediaRefreshTimer = null;
    _mediaRefreshGuardTimer?.cancel();
    _mediaRefreshGuardTimer = null;
    _clearSeekBaseline();
    // 同步发出全部取消，避免逐个 await 期间仍有事件投递到旧会话。
    final cancellations = [
      for (final subscription in _subscriptions) subscription.cancel(),
    ];
    _subscriptions.clear();
    try {
      await Future.wait(cancellations);
    } catch (_) {
      // 订阅取消失败不影响后续原生资源释放。
    }

    // 原生资源释放不依赖网络 ACK 或手动标记返回。
    try {
      await player.dispose();
    } catch (_) {
      // 释放失败也不能阻塞页面退出。
    }
    // 已登记的本地保存继续完成（不读取 state/ref）。
    if (registeredSave != null) {
      try {
        await registeredSave;
      } catch (_) {
        // 本地保存失败不影响释放。
      }
    }
    if (_brightnessChanged) {
      try {
        await ScreenBrightness.instance.resetApplicationScreenBrightness();
      } catch (_) {
        // 恢复系统亮度失败时交由系统生命周期处理。
      }
    }
    _disposing = false;
  }

  void _setState(PlayerState next) {
    if (!_disposed) {
      state = next;
    }
  }
}

/// 与 ApiClient.configure 一致的 `<serverUrl>/api/`；地址非法时返回 null。
String? _apiBaseUrlFor(String serverUrl) {
  try {
    return '${ApiClient.normalizeServerUrl(serverUrl)}/api/';
  } on FormatException {
    return null;
  }
}

bool _isPositionNear(Duration actual, Duration target) {
  return (actual.inSeconds - target.inSeconds).abs() <= 2;
}

class BuiltPlayerMedia {
  const BuiltPlayerMedia({required this.media, this.expiresAt});

  final Media media;
  final DateTime? expiresAt;
}

Episode? nextEpisodeOf(List<Episode> episodes, int episodeId) {
  final index = episodes.indexWhere((episode) => episode.id == episodeId);
  if (index < 0 || index + 1 >= episodes.length) {
    return null;
  }
  return episodes[index + 1];
}

Episode? prevEpisodeOf(List<Episode> episodes, int episodeId) {
  final index = episodes.indexWhere((episode) => episode.id == episodeId);
  if (index <= 0) {
    return null;
  }
  return episodes[index - 1];
}

/// Dispose / 未起播的 0 秒哨兵不得写入 outbox 或上报，以免覆盖已有正进度。
bool shouldQueueProgress(int positionSeconds) => positionSeconds >= 1;

Future<BuiltPlayerMedia> buildPlayerMedia({
  required Future<MediaTokenResult> Function(int episodeId) requestMediaToken,
  required String serverUrl,
  required int episodeId,
  required int startPositionSeconds,
}) async {
  final result = await requestMediaToken(episodeId);
  DateTime? expiresAt;
  final raw = result.expiresAt.trim();
  if (raw.isNotEmpty) {
    expiresAt = DateTime.tryParse(raw);
  }
  final url = buildStreamUrlWithMediaToken(serverUrl, episodeId, result.token);
  return BuiltPlayerMedia(
    media: Media(
      url,
      start: startPositionSeconds > 0
          ? Duration(seconds: startPositionSeconds)
          : null,
    ),
    expiresAt: expiresAt,
  );
}

double _clamp01(double value) => value.clamp(0.0, 1.0).toDouble();

Duration _clampDuration(Duration value, Duration duration) {
  if (value < Duration.zero) {
    return Duration.zero;
  }
  if (duration > Duration.zero && value > duration) {
    return duration;
  }
  return value;
}

/// 远端断点在途时暂存的自动进度：所属发件箱、身份、记录与暂存时取得的写入次序。
typedef _HeldProgress = ({
  ProgressOutbox outbox,
  SessionStamp stamp,
  PendingProgress record,
  int order,
});
