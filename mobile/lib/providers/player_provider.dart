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
import '../services/playback_interaction_controller.dart';
import '../services/progress_outbox.dart';
import '../utils/api_error.dart';
import 'anime_provider.dart';
import 'auth_provider.dart';
import 'download_provider.dart';

// 正常速率常量/函数已移至共享契约，这里重新导出以保持旧导入兼容。
export '../models/playback_interaction.dart'
    show playbackRateOptions, normalizePlaybackRate, playbackRateLabel;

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
  Future<void>? _reportChain;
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
    // 先同步 outbox 中待上传的进度，确保服务端有最新位置后再查询断点
    final authState = ref.read(authProvider);
    final serverUrl = authState.serverUrl ?? config.serverUrl;
    final userId = authState.user?.id ?? 0;
    final token = authState.token ?? config.token;
    // 未登录/无有效身份时不应以 userId=0 写入或上报进度（P11）。
    if (userId <= 0 || token.isEmpty) {
      _setState(state.copyWith(isLoading: false, error: '请先登录'));
      return;
    }
    try {
      final outbox = ref.read(progressOutboxProvider);
      await outbox.syncAll(serverUrl, userId, token);
    } catch (_) {}
    if (_disposed || _disposing) {
      return;
    }

    try {
      final progress = await _progressApi.getEpisodeProgress(config.episodeId);
      if (_disposed || _disposing) {
        return;
      }
      _savedPosition = progress.position < 0 ? 0 : progress.position;
      _setState(
        state.copyWith(
          savedPosition: _savedPosition,
          isRestoring: _savedPosition > 0,
          // 服务端为观看状态权威；已确认的 true 不被 false 覆盖。
          isWatched: state.isWatched || progress.watched,
        ),
      );
    } catch (_) {
      // 进度查询失败时仍尝试打开视频，避免一次接口异常阻塞播放。
    }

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

  // 使用媒体票据打开播放地址；票据接口不可用时按硬失败处理。
  Future<Media> _buildOpenMedia() async {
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
    final mediaApi = ref.read(mediaApiProvider);
    final built = await buildPlayerMedia(
      requestMediaToken: mediaApi.fetchMediaToken,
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
      final media = await _buildOpenMedia();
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
      unawaited(_queueCurrentProgress());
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
      unawaited(_queueCurrentProgress(forceWatched: true));
    }
  }

  void _handlePosition(Duration position) {
    if (_disposed) {
      return;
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
      final origSaved = _savedPosition;
      _restoreHandled = true;
      _setState(
        state.copyWith(
          isLoading: false,
          isRestoring: false,
          savedPosition: origSaved,
          position: Duration.zero,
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
        unawaited(_queueCurrentProgress());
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

  Future<void> pause() async {
    if (_disposed || _disposing) {
      return;
    }
    // 首次 await 前同步清除播放意图。
    _interaction.requestPause();
    // 同样在首个 await 前同步捕获旧集、位置、watched、身份与 outbox，并登记本地保存；
    // native pause 返回后会话可能已被换集/退出释放，不能再读 state/ref。
    final queued = _queueCurrentProgress();
    try {
      await player.pause();
    } finally {
      await queued;
    }
  }

  Future<void> pauseAndReport() => pause();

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

  Future<void> _queueCurrentProgress({bool forceWatched = false}) async {
    if (_disposed) {
      return;
    }
    await _queueProgressReport(
      position: state.position,
      watched: forceWatched || _isWatched(state.position),
    );
  }

  /// 同步捕获快照并登记本地保存（第一个 await 前完成），之后再串行发送。
  ///
  /// 调用方须保证会话仍有效（Ref 挂载）；记录归属于本会话 config 的
  /// serverUrl/userId/episodeId，而非发送时的当前账号。
  Future<void> _queueProgressReport({
    required Duration position,
    required bool watched,
  }) async {
    if (_disposed || !_hasOpened) {
      return;
    }
    // 断点恢复确认完成前（媒体尚未定位到断点，position 为 0 或瞬态值）
    // 不上报也不写 outbox，避免覆盖服务端已保存的断点；与 _handlePlaying/定时器路径一致。
    if (state.isRestoring) {
      return;
    }
    final safePosition = position.inSeconds < 0 ? 0 : position.inSeconds;
    if (!shouldQueueProgress(safePosition)) {
      return;
    }
    final now = DateTime.now().toIso8601String();
    final episodeId = config.episodeId;
    final outbox = ref.read(progressOutboxProvider);
    // 立即持久化到 outbox，防止进程在网络请求期间被杀死导致进度丢失
    final record = PendingProgress(
      serverUrl: config.serverUrl,
      userId: config.userId,
      episodeId: episodeId,
      position: safePosition,
      watched: watched,
      updatedAt: now,
    );
    await outbox.save(record);
    if (_disposed || _disposing) {
      return Future<void>.value();
    }
    // 网络发送放入串行队列，失败时 outbox 中的记录保留
    final previous = _reportChain ?? Future<void>.value();
    final next = previous.then<void>((_) async {
      // 发送前再次核对：会话失效、账号或服务器已变则跳过 HTTP，保留 outbox，
      // 不借当前账号发送旧身份的记录。
      if (!_sessionActive) {
        return;
      }
      final authState = ref.read(authProvider);
      final token = authState.token;
      if (token == null ||
          token.isEmpty ||
          !_matchesSessionIdentity(authState)) {
        return;
      }
      try {
        await _progressApi.reportProgress(
          episodeId,
          safePosition,
          watched,
          token: token,
        );
        await outbox.removeIfMatched(record);
      } catch (_) {
        // 上报失败不打断播放或后续上报，outbox 中的记录会在下次重试。
        return;
      }
      // 明确成功且会话与身份未变时，只合并确认的 true，旧 false 永不覆盖 true。
      if (watched && _mayApplyAsyncResult() && !state.isWatched) {
        _setState(state.copyWith(isWatched: true));
      }
    });
    _reportChain = next;
    return next;
  }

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
    Future<void>? finalSave;
    if (!_disposed && !_disposing && ref.mounted) {
      finalSave = _queueCurrentProgress();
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

  Future<void> _disposeInternal(Future<void>? registeredSave) async {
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
