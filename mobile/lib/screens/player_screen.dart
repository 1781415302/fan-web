import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart' show SubtitleTrack;
import 'package:media_kit_video/media_kit_video.dart';

import '../models/anime.dart';
import '../models/playback_interaction.dart'
    show TemporaryBoostSession, temporaryPlaybackRateLabel;
import '../models/playback_seek.dart';
import '../providers/anime_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/download_provider.dart';
import '../providers/player_provider.dart';
import '../services/media_prefetch.dart';
import '../theme/app_theme.dart';
import '../widgets/player_gesture_surface.dart';

class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({
    required this.animeId,
    required this.episodeId,
    this.animeTitle,
    this.episodeNumber,
    this.localOnly = false,
    super.key,
  });

  final int animeId;
  final int episodeId;
  final String? animeTitle;
  final int? episodeNumber;

  /// 来自下载页时为 true：只播放本地文件（契约 4.11）；集数列表只查下载索引。
  final bool localOnly;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen>
    with WidgetsBindingObserver {
  PlayerConfig? _config;
  PlayerNotifier? _notifier;
  String? _boundServerUrl;
  String? _boundToken;
  int? _boundUserId;
  // Video key 随 PlayerConfig 与原生 VideoController 身份更换，避免同一 VideoState 只换 controller。
  GlobalKey<VideoState> _videoKey = GlobalKey<VideoState>();
  PlayerConfig? _videoKeyConfig;
  VideoController? _videoKeyController;
  Timer? _controlsTimer;
  Timer? _hintTimer;
  bool _controlsVisible = true;
  bool _isExiting = false;
  _GestureAxis? _gestureAxis;
  bool _gestureLeftSide = false;
  bool _panGestureStarted = false;
  bool _dragWasPlaying = false;
  // 水平 pan 本次 pause 后捕获的播放意图版本，seek 完成后仅凭它条件续播。
  int? _dragIntentRevision;
  double _dragStartX = 0;
  double _dragStartY = 0;
  Duration _dragStartPosition = Duration.zero;
  Duration _dragTarget = Duration.zero;
  double _dragStartBrightness = 0.5;
  double _dragStartVolume = 1;
  String? _gestureHint;
  IconData? _gestureHintIcon;
  bool _sliderDragging = false;
  bool _sliderWasPlaying = false;
  int? _sliderIntentRevision;
  Duration _sliderPosition = Duration.zero;
  int _controlsHideGeneration = 0;
  bool _initialControlsHideScheduled = false;
  DateTime? _controlsShownAt;
  EdgeInsets? _requestedSubtitlePadding;
  // 页内选择的当前集；为 null 时以页面进入参数为准。
  Episode? _selectedEpisode;
  // 页面持有的集数列表快照：上一/下一集与选集面板共用。
  final ValueNotifier<({_EpisodeListStatus status, List<Episode> items})>
  _episodeList =
      ValueNotifier<({_EpisodeListStatus status, List<Episode> items})>((
        status: _EpisodeListStatus.loading,
        items: const <Episode>[],
      ));
  // 列表身份 (serverUrl, userId, animeId, localOnly)；无有效登录时为 null。
  _ListIdentity? _listIdentity;
  // 当前快照所属身份：与 _listIdentity 不一致时快照不可见。
  _ListIdentity? _publishedListIdentity;
  // 已主动加载过的身份：不变身份的首次进入只加载一次。
  _ListIdentity? _requestedListIdentity;
  int _listGeneration = 0;
  bool _listLoading = false;
  bool _listSyncScheduled = false;
  // 选集面板打开中：控制层不得自动隐藏。
  bool _pickerOpen = false;
  // 页内换集同步门闩；_switchSerial 用于作废迟到的切换。
  bool _switching = false;
  int _switchSerial = 0;
  // 仅表示应用处于 resumed（可接受输入）；不据此暂停播放。
  bool _inputFocused = true;
  // 本页通过 onBoostStart 拿到的当前临时倍速句柄，用于打开菜单/切集等前结束。
  TemporaryBoostSession? _activeBoost;
  // 当前触摸序列开始时控制层是否可见，序列结束只按原状态重启隐藏计时。
  bool _interactionControlsVisible = false;
  // 下一集票据预读槽（长寿命）；离开播放页、后台、换身份即清空。
  late final MediaPrefetch _prefetch;
  // 应用处于真正后台（hidden/paused/detached）：跳过预读。
  bool _appInBackground = false;
  // 本会话已判定过下一集预读（首次到 80% 只判定一次）。
  PlayerConfig? _prefetchJudgedFor;
  // 已发出预读的下一集 ID；切到其他集时清槽。
  int? _warmedEpisodeId;

  static const _controlsAutoHideDelay = Duration(seconds: 3);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    _inputFocused =
        lifecycleState == null || lifecycleState == AppLifecycleState.resumed;
    _appInBackground =
        lifecycleState == AppLifecycleState.hidden ||
        lifecycleState == AppLifecycleState.paused ||
        lifecycleState == AppLifecycleState.detached;
    _prefetch = ref.read(mediaPrefetchProvider);
    _bindConfig();
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  @override
  void didUpdateWidget(PlayerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animeId != widget.animeId ||
        oldWidget.episodeId != widget.episodeId ||
        oldWidget.animeTitle != widget.animeTitle ||
        oldWidget.episodeNumber != widget.episodeNumber ||
        oldWidget.localOnly != widget.localOnly) {
      // 入参改番、改 episodeId 或切换来源时重置本地选择，采用新参数。
      if (oldWidget.animeId != widget.animeId ||
          oldWidget.episodeId != widget.episodeId ||
          oldWidget.localOnly != widget.localOnly) {
        _selectedEpisode = null;
      }
      // 配置重绑处于 widget 更新阶段：只同步失效本地句柄，旧句柄延后结束。
      _endActiveBoostAfterFrame();
      _bindConfig();
    }
  }

  void _bindConfig() {
    final authState = ref.read(authProvider);
    final serverUrl = authState.serverUrl;
    final token = authState.token;
    final userId = authState.user?.id;
    _boundServerUrl = serverUrl;
    _boundToken = token;
    _boundUserId = userId;
    final valid =
        serverUrl != null &&
        serverUrl.isNotEmpty &&
        token != null &&
        token.isNotEmpty &&
        userId != null &&
        userId > 0;
    final identity = valid
        ? (serverUrl, userId, widget.animeId, widget.localOnly)
        : null;
    if (identity != _listIdentity) {
      // 服务器/账号/番剧/来源切换：旧列表与旧选择立即不可见，作废未完成的加载。
      _listIdentity = identity;
      // 换身份即清预读缓存并作废旧完成事件。
      _clearPrefetch();
      _listGeneration++;
      _listLoading = false;
      if (identity == null) {
        // 身份失效：一并作废「已请求」记录，恢复为同一身份时才会重新加载列表。
        _requestedListIdentity = null;
      }
      _selectedEpisode = null;
      _scheduleEpisodeListSync();
    }
    final previous = _config;
    if (valid) {
      final selected = _selectedEpisode;
      _config = PlayerConfig(
        animeId: widget.animeId,
        episodeId: selected?.id ?? widget.episodeId,
        userId: userId,
        serverUrl: serverUrl,
        token: token,
        animeTitle: widget.animeTitle,
        episodeNumber: selected?.epNumber ?? widget.episodeNumber,
        localOnly: widget.localOnly,
      );
    } else {
      _config = null;
    }
    if (previous != _config) {
      _prefetchJudgedFor = null;
      final warmed = _warmedEpisodeId;
      final current = _config;
      if (warmed != null && (current == null || current.episodeId != warmed)) {
        // 切到非目标集：清槽；切到目标集保留，由新会话取票时消费。
        _clearPrefetch();
      }
      _resetSessionUi();
    }
  }

  void _clearPrefetch() {
    _warmedEpisodeId = null;
    _prefetch.clear();
  }

  /// 会话重绑：重置首个控制层隐藏标记、取消旧手势提示定时器并清除旧提示，
  /// 旧会话的计时回调不得在新集重排控制层。
  void _resetSessionUi() {
    _initialControlsHideScheduled = false;
    _cancelControlsHide();
    _controlsShownAt = null;
    _controlsVisible = true;
    _hintTimer?.cancel();
    _hintTimer = null;
    _gestureHint = null;
    _gestureHintIcon = null;
    _requestedSubtitlePadding = null;
    _sliderDragging = false;
    _panGestureStarted = false;
    _gestureAxis = null;
    _dragIntentRevision = null;
    _sliderIntentRevision = null;
  }

  /// 依赖变化引发的列表加载调度到帧后，避免构建中写状态。
  void _scheduleEpisodeListSync() {
    if (_listSyncScheduled) {
      return;
    }
    _listSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _listSyncScheduled = false;
      if (!mounted) {
        return;
      }
      _syncEpisodeList();
    });
  }

  void _syncEpisodeList() {
    final identity = _listIdentity;
    if (identity == null) {
      // 无有效身份：禁用列表。
      _publishEpisodeList(null, _EpisodeListStatus.loading, const <Episode>[]);
      return;
    }
    if (_requestedListIdentity == identity) {
      return;
    }
    _requestedListIdentity = identity;
    unawaited(_loadEpisodes());
  }

  void _publishEpisodeList(
    _ListIdentity? identity,
    _EpisodeListStatus status,
    List<Episode> items,
  ) {
    _publishedListIdentity = identity;
    _episodeList.value = (status: status, items: items);
  }

  /// 按当前身份加载集数；同一身份一次只允许一个请求在途。
  Future<void> _loadEpisodes() async {
    final identity = _listIdentity;
    if (identity == null || _listLoading) {
      return;
    }
    final generation = _listGeneration;
    final animeId = identity.$3;
    _listLoading = true;
    _publishEpisodeList(
      identity,
      _EpisodeListStatus.loading,
      const <Episode>[],
    );
    try {
      final List<Episode> episodes;
      if (identity.$4) {
        // 本地专用：下载索引就绪后只查索引（刷新同样），不调用在线集数 API。
        final downloads = ref.read(downloadProvider.notifier);
        await downloads.ready;
        if (!mounted || generation != _listGeneration) {
          return;
        }
        episodes = downloads.localEpisodes(identity.$1, animeId);
      } else {
        episodes = await ref.read(animeApiProvider).listEpisodes(animeId);
      }
      if (!mounted || generation != _listGeneration) {
        return;
      }
      _listLoading = false;
      _publishEpisodeList(
        identity,
        _EpisodeListStatus.ready,
        _normalizeEpisodes(episodes, animeId),
      );
    } catch (error) {
      debugPrint('加载集数列表失败: $error');
      if (!mounted || generation != _listGeneration) {
        return;
      }
      _listLoading = false;
      _publishEpisodeList(
        identity,
        _EpisodeListStatus.failed,
        const <Episode>[],
      );
    }
  }

  /// 当前身份下可见的列表快照；身份不一致时视为加载中且无条目。
  ({_EpisodeListStatus status, List<Episode> items}) get _visibleEpisodeList {
    final identity = _listIdentity;
    if (identity == null || _publishedListIdentity != identity) {
      return (status: _EpisodeListStatus.loading, items: const <Episode>[]);
    }
    return _episodeList.value;
  }

  List<Episode> get _readyEpisodes {
    final snapshot = _visibleEpisodeList;
    return snapshot.status == _EpisodeListStatus.ready
        ? snapshot.items
        : const <Episode>[];
  }

  int get _currentEpisodeId => _config?.episodeId ?? widget.episodeId;

  Episode? get _nextEpisode => nextEpisodeOf(_readyEpisodes, _currentEpisodeId);
  Episode? get _prevEpisode => prevEpisodeOf(_readyEpisodes, _currentEpisodeId);

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    // 先同步使输入失效，再交给 Notifier 统一决策；inactive 不暂停播放。
    final focused = lifecycleState == AppLifecycleState.resumed;
    if (!focused) {
      _activeBoost = null;
    }
    switch (lifecycleState) {
      case AppLifecycleState.resumed:
        _appInBackground = false;
      case AppLifecycleState.inactive:
        break;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        // 真正后台：清预读缓存并作废旧完成事件。
        _appInBackground = true;
        _clearPrefetch();
    }
    if (focused != _inputFocused && mounted) {
      setState(() {
        _inputFocused = focused;
      });
    } else {
      _inputFocused = focused;
    }
    final notifier = _notifier;
    if (notifier != null) {
      unawaited(notifier.handleAppLifecycleState(lifecycleState));
    }
  }

  /// 结束本页持有的临时倍速句柄；句柄 end 幂等，旧会话句柄无副作用。
  void _endActiveBoost() {
    final boost = _activeBoost;
    _activeBoost = null;
    boost?.end();
  }

  /// widget 更新阶段使用：同步清除本地句柄引用使旧输入失效，捕获旧句柄，
  /// 帧结束后再 end，避免构建期同步写 Provider。只操作捕获的旧句柄，
  /// 不重新查找当前 Notifier；旧控制器已关闭时 end 为幂等空操作。
  void _endActiveBoostAfterFrame() {
    final boost = _activeBoost;
    _activeBoost = null;
    if (boost == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      boost.end();
    });
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    if (authState.serverUrl != _boundServerUrl ||
        authState.token != _boundToken ||
        authState.user?.id != _boundUserId) {
      _bindConfig();
    }
    final config = _config;
    if (config == null) {
      return const _PlayerUnavailableScreen();
    }

    final provider = playerProvider(config);
    final playerState = ref.watch(provider);
    final notifier = ref.read(provider.notifier);
    _notifier = notifier;
    if (!identical(_videoKeyController, notifier.videoController) ||
        _videoKeyConfig != config) {
      // 新会话换新 Video key；字幕 padding 缓存同一边界失效。
      _videoKey = GlobalKey<VideoState>();
      _videoKeyController = notifier.videoController;
      _videoKeyConfig = config;
      _requestedSubtitlePadding = null;
    }
    ref.listen<PlayerState>(provider, (previous, next) {
      _maybeScheduleInitialControlsHide(next, notifier);
      _maybePrefetchNext(config, next);
      final notice = next.notice;
      if (notice != null && notice.isNotEmpty) {
        notifier.consumeNotice();
        if (mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !identical(notifier, _notifier)) {
              return;
            }
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(SnackBar(content: Text(notice)));
          });
        }
      }
      final restoredPosition = next.restoredPosition;
      if (restoredPosition == null) {
        return;
      }
      notifier.consumeRestoredPosition();
      if (!mounted) {
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(notifier, _notifier)) {
          return;
        }
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('已恢复到 ${formatTime(restoredPosition)}')),
          );
      });
    });
    _maybeScheduleInitialControlsHide(playerState, notifier);

    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final subtitlePadding = EdgeInsets.fromLTRB(
      16,
      0,
      16,
      _controlsVisible ? (isLandscape ? 64 : 132) : (isLandscape ? 16 : 24),
    );
    _syncSubtitlePadding(subtitlePadding);

    return PopScope<void>(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop || _isExiting) {
          return;
        }
        _isExiting = true;
        _endActiveBoost();
        _cancelControlsHide();
        // 返回键退出即时 pop：保存由长寿命队列继续，失败已由 notifier 提示。
        unawaited(_consumeErrors(notifier.pauseAndReport()));
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            Video(
              key: _videoKey,
              controller: notifier.videoController,
              fit: BoxFit.contain,
              fill: Colors.black,
              controls: null,
              // 生命周期暂停/恢复由项目策略统一负责，关闭插件自带行为。
              pauseUponEnteringBackgroundMode: false,
              resumeUponEnteringForegroundMode: false,
              subtitleViewConfiguration: SubtitleViewConfiguration(
                visible: playerState.currentSubtitleTrack != null,
                style: TextStyle(
                  height: 1.3,
                  fontSize: playerState.subtitleFontSize,
                  color: Colors.white,
                  fontWeight: FontWeight.w500,
                  backgroundColor: const Color(0xAA000000),
                ),
                textScaler: MediaQuery.textScalerOf(context),
                padding: subtitlePadding,
              ),
            ),
            Positioned.fill(child: _buildGestureLayer(playerState, notifier)),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: AnimatedOpacity(
                  opacity: _controlsVisible ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: _buildControls(playerState, notifier),
                ),
              ),
            ),
            if (_gestureHint != null) _buildGestureHint(),
            if (playerState.temporaryPlaybackRate != null)
              _buildTemporaryRateHud(playerState),
            if (playerState.isLoading) _buildLoadingOverlay(),
            if (playerState.error != null)
              _buildErrorOverlay(playerState.error!),
          ],
        ),
      ),
    );
  }

  Widget _buildGestureLayer(PlayerState playerState, PlayerNotifier notifier) {
    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final topControlInset = _controlsVisible
        ? (isLandscape ? 72.0 : 80.0)
        : 0.0;
    final bottomControlInset = _controlsVisible
        ? (isLandscape ? 128.0 : 168.0)
        : 0.0;

    return Padding(
      padding: EdgeInsets.only(
        top: topControlInset,
        bottom: bottomControlInset,
      ),
      child: PlayerGestureSurface(
        sessionIdentity: notifier,
        enabled: _inputFocused && !_isExiting && !_switching,
        boostEnabled:
            _inputFocused &&
            !_isExiting &&
            !_switching &&
            playerState.isPlaying &&
            !playerState.isLoading &&
            !playerState.isRestoring &&
            !playerState.isCompleted &&
            playerState.error == null,
        onBoostStart: () {
          // 绑定本次 notifier；最终资格由 Notifier 按调用时最新状态判断。
          final boost = notifier.beginTemporaryBoost();
          _activeBoost = boost;
          return boost;
        },
        onTap: _toggleControls,
        onDoubleTap: () {
          final notifier = _notifier;
          if (notifier == null || _switching) {
            return;
          }
          unawaited(_togglePlayback(notifier));
        },
        onPanStart: _onPanStart,
        onPanUpdate: _onPanUpdate,
        onPanEnd: _onPanEnd,
        onPanCancel: _onPanCancel,
        onInteractionStart: _onGestureInteractionStart,
        onInteractionEnd: _onGestureInteractionEnd,
      ),
    );
  }

  void _onGestureInteractionStart() {
    // 原始按下即暂停控制层自动隐藏。
    _interactionControlsVisible = _controlsVisible;
    _cancelControlsHide();
  }

  void _onGestureInteractionEnd() {
    _activeBoost = null;
    // 仅按原可见状态重启隐藏计时；不 toggle/show，失焦或退出时不重排。
    if (!mounted || !_inputFocused || _isExiting) {
      return;
    }
    if (_interactionControlsVisible && _controlsVisible) {
      _scheduleControlsHide();
    }
  }

  Widget _buildTemporaryRateHud(PlayerState playerState) {
    final temporaryRate = playerState.temporaryPlaybackRate!;
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Center(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${temporaryPlaybackRateLabel(temporaryRate)} · 左右滑动调速',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '松手恢复 ${playbackRateLabel(playerState.playbackRate)}',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildControls(PlayerState playerState, PlayerNotifier notifier) {
    final isLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final playButtonSize = isLandscape ? 44.0 : 52.0;

    return SafeArea(
      child: Column(
        children: [
          _buildControlsTouchRegion(
            child: ColoredBox(
              color: const Color(0xB3000000),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: '退出播放器',
                      onPressed: () => unawaited(_exit(notifier)),
                      icon: const Icon(Icons.arrow_back),
                      color: Colors.white,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        _playerTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    _buildPlaybackRateButton(playerState, notifier),
                    IconButton(
                      key: const Key('player-episode-picker'),
                      tooltip: '选集',
                      onPressed: _isExiting || _switching
                          ? null
                          : () => unawaited(_showEpisodePicker(notifier)),
                      icon: const Icon(Icons.playlist_play),
                      color: Colors.white,
                    ),
                    _buildMarkWatchedButton(playerState, notifier),
                    IconButton(
                      tooltip: '字幕',
                      onPressed: playerState.subtitleTracks.isEmpty
                          ? null
                          : () => unawaited(
                              _showSubtitleSheet(playerState, notifier),
                            ),
                      icon: const Icon(Icons.subtitles_outlined),
                      color: Colors.white,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const Spacer(),
          _buildControlsTouchRegion(
            child: ColoredBox(
              color: const Color(0xB3000000),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  12,
                  isLandscape ? 4 : 8,
                  12,
                  isLandscape ? 6 : 10,
                ),
                child: Column(
                  children: [
                    _buildProgressSlider(
                      playerState,
                      notifier,
                      compact: isLandscape,
                    ),
                    Row(
                      children: [
                        SizedBox(
                          width: 52,
                          child: Text(
                            formatTime(
                              _sliderDragging
                                  ? _sliderPosition.inSeconds
                                  : playerState.position.inSeconds,
                            ),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const Spacer(),
                        SizedBox(
                          width: 52,
                          child: Text(
                            formatTime(playerState.duration.inSeconds),
                            textAlign: TextAlign.right,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: isLandscape ? 2 : 4),
                    // 跳过按钮贴右，不影响原居中播放按钮簇的布局。
                    Stack(
                      alignment: Alignment.center,
                      children: [
                        ValueListenableBuilder<
                          ({_EpisodeListStatus status, List<Episode> items})
                        >(
                          valueListenable: _episodeList,
                          builder: (context, _, _) => _buildPlaybackButtons(
                            playerState,
                            notifier,
                            playButtonSize: playButtonSize,
                            isLandscape: isLandscape,
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: _buildSkipForwardButton(notifier, playerState),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 上一集/播放/下一集按钮簇；上一/下一集来自共用列表快照。
  Widget _buildPlaybackButtons(
    PlayerState playerState,
    PlayerNotifier notifier, {
    required double playButtonSize,
    required bool isLandscape,
  }) {
    final prevEpisode = _prevEpisode;
    final nextEpisode = _nextEpisode;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (prevEpisode != null)
          SizedBox.square(
            dimension: playButtonSize,
            child: IconButton(
              tooltip: '上一集',
              onPressed: _switching
                  ? null
                  : () => unawaited(_switchEpisode(notifier, prevEpisode)),
              icon: Icon(
                Icons.skip_previous,
                size: isLandscape ? 26 : 30,
                color: Colors.white,
              ),
            ),
          ),
        SizedBox.square(
          dimension: playButtonSize,
          child: IconButton.filled(
            tooltip: playerState.isPlaying ? '暂停' : '播放',
            onPressed: playerState.error == null && !_switching
                ? () => unawaited(_togglePlayback(notifier))
                : null,
            icon: Icon(
              playerState.isPlaying ? Icons.pause : Icons.play_arrow,
              size: isLandscape ? 26 : 30,
            ),
            style: IconButton.styleFrom(
              backgroundColor: AppTheme.accent,
              foregroundColor: AppTheme.background,
            ),
          ),
        ),
        if (nextEpisode != null)
          SizedBox.square(
            dimension: playButtonSize,
            child: IconButton(
              tooltip: '下一集',
              onPressed: _switching
                  ? null
                  : () => unawaited(_switchEpisode(notifier, nextEpisode)),
              icon: Icon(
                Icons.skip_next,
                size: isLandscape ? 26 : 30,
                color: Colors.white,
              ),
            ),
          ),
      ],
    );
  }

  /// 顶栏「标为已看完」入口：不触碰播放器，状态完全来自当前会话。
  Widget _buildMarkWatchedButton(
    PlayerState playerState,
    PlayerNotifier notifier,
  ) {
    final String label;
    final Widget icon;
    if (playerState.isMarkingWatched) {
      label = '标记中…';
      icon = const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
      );
    } else if (playerState.isWatched) {
      label = '已看完';
      icon = const Icon(Icons.check_circle, color: AppTheme.accent);
    } else {
      label = '标为已看完';
      icon = const Icon(Icons.check_circle_outline);
    }
    final enabled = playerState.canMarkWatched && !_switching && !_isExiting;
    return IconButton(
      key: const Key('player-mark-watched'),
      tooltip: label,
      onPressed: enabled ? () => _markCurrentEpisodeWatched(notifier) : null,
      icon: icon,
      color: Colors.white,
      disabledColor: playerState.isWatched ? AppTheme.accent : Colors.white38,
    );
  }

  void _markCurrentEpisodeWatched(PlayerNotifier notifier) {
    if (_isExiting || _switching || !identical(notifier, _notifier)) {
      return;
    }
    unawaited(notifier.markCurrentEpisodeWatched());
  }

  Widget _buildSkipForwardButton(
    PlayerNotifier notifier,
    PlayerState playerState,
  ) {
    final enabled = playerState.canSeekRelative && !_switching;
    final color = enabled ? Colors.white : Colors.white38;
    return Tooltip(
      message: '快进 1 分 20 秒',
      child: SizedBox(
        key: const Key('player-skip-forward'),
        width: 64,
        height: 44,
        child: TextButton(
          onPressed: enabled ? () => _skipForward(notifier) : null,
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(64, 44),
            foregroundColor: Colors.white,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          // 字体度量差异时整体缩小，保证总宽不超过 64 且不溢出。
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.fast_forward, size: 18, color: color),
                const SizedBox(width: 2),
                Text(
                  '1:20',
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    color: color,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 一键快进 [skipForwardStep]；连点由 Provider 的 seek 基线累加。
  void _skipForward(PlayerNotifier notifier) {
    if (_isExiting || _switching || _sliderDragging || _panGestureStarted) {
      return;
    }
    _endActiveBoost();
    final target = notifier.seekBy(skipForwardStep);
    if (target == null) {
      return;
    }
    _setGestureHint(
      '快进 ${formatTime(skipForwardStep.inSeconds)} → ${formatTime(target.inSeconds)}',
      Icons.fast_forward,
    );
    _showControls();
  }

  Widget _buildControlsTouchRegion({required Widget child}) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => _cancelControlsHide(),
      onPointerUp: (_) => _scheduleControlsHide(),
      onPointerCancel: (_) => _scheduleControlsHide(),
      child: child,
    );
  }

  Widget _buildProgressSlider(
    PlayerState playerState,
    PlayerNotifier notifier, {
    bool compact = false,
  }) {
    final maximum = playerState.duration.inMilliseconds <= 0
        ? 1.0
        : playerState.duration.inMilliseconds / 1000;
    final position = _sliderDragging
        ? _sliderPosition.inMilliseconds / 1000
        : playerState.position.inMilliseconds / 1000;
    final value = position.clamp(0.0, maximum).toDouble();
    // 换集等待或退出期间禁用新的拖动。
    final seekable =
        playerState.duration > Duration.zero && !_switching && !_isExiting;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 3,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
        padding: compact ? EdgeInsets.zero : null,
        activeTrackColor: AppTheme.accent,
        inactiveTrackColor: Colors.white30,
        thumbColor: AppTheme.accent,
        overlayColor: AppTheme.accent.withValues(alpha: 0.22),
      ),
      child: SizedBox(
        height: compact ? 32 : 48,
        child: Slider(
          min: 0,
          max: maximum,
          value: value,
          onChangeStart: !seekable
              ? null
              : (_) {
                  _endActiveBoost();
                  _sliderDragging = true;
                  _sliderWasPlaying = playerState.isPlaying;
                  _sliderPosition = playerState.position;
                  if (_sliderWasPlaying) {
                    unawaited(_consumeErrors(notifier.pause()));
                  }
                  // pause 已同步更新意图，紧接着捕获版本供 seek 后条件续播。
                  _sliderIntentRevision = notifier.playbackIntentRevision;
                  _showControls();
                  setState(() {});
                },
          onChanged: !seekable
              ? null
              : (value) {
                  setState(() {
                    _sliderPosition = Duration(
                      milliseconds: (value * 1000).round(),
                    );
                  });
                },
          onChangeEnd: !seekable
              ? null
              : (value) {
                  final target = Duration(milliseconds: (value * 1000).round());
                  _sliderDragging = false;
                  unawaited(
                    _finishSliderDrag(
                      notifier,
                      target,
                      _sliderWasPlaying,
                      _sliderIntentRevision,
                    ),
                  );
                  setState(() {});
                },
        ),
      ),
    );
  }

  Widget _buildGestureHint() {
    return Center(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_gestureHintIcon != null) ...[
                Icon(_gestureHintIcon, color: Colors.white, size: 24),
                const SizedBox(width: 10),
              ],
              Text(
                _gestureHint!,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingOverlay() {
    return const ColoredBox(
      color: Color(0x66000000),
      child: Center(child: CircularProgressIndicator(color: AppTheme.accent)),
    );
  }

  Widget _buildErrorOverlay(String message) {
    return ColoredBox(
      color: const Color(0xCC000000),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline,
                color: AppTheme.destructive,
                size: 42,
              ),
              const SizedBox(height: 14),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, height: 1.45),
              ),
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: () => unawaited(_exit(_notifier)),
                icon: const Icon(Icons.arrow_back),
                label: const Text('返回详情'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _exit(PlayerNotifier? notifier) async {
    if (_isExiting) {
      return;
    }
    _isExiting = true;
    _endActiveBoost();
    _cancelControlsHide();
    if (notifier != null) {
      unawaited(_consumeErrors(notifier.pauseAndReport()));
    }
    if (mounted) {
      context.pop();
    }
  }

  Future<void> _togglePlayback(PlayerNotifier notifier) async {
    if (_switching || _isExiting) {
      return;
    }
    try {
      if (notifier.currentState.isPlaying) {
        await notifier.pause();
      } else {
        await notifier.play();
      }
    } catch (error) {
      // 暂停失败的提示由 notifier 设置；这里只消费异常。
      debugPrint('切换播放状态失败: $error');
    }
    if (!identical(notifier, _notifier)) {
      return;
    }
    _showControls();
  }

  void _toggleControls() {
    if (_controlsVisible) {
      _cancelControlsHide();
      _controlsShownAt = null;
      setState(() {
        _controlsVisible = false;
      });
    } else {
      _showControls();
    }
  }

  void _showControls() {
    if (!mounted) {
      return;
    }
    _cancelControlsHide();
    _controlsShownAt = DateTime.now();
    setState(() {
      _controlsVisible = true;
    });
    _scheduleControlsHide();
  }

  void _cancelControlsHide() {
    _controlsHideGeneration++;
    _controlsTimer?.cancel();
    _controlsTimer = null;
  }

  void _scheduleControlsHide() {
    // 选集面板打开或切换中不得隐藏控制层。
    if (!mounted ||
        !_controlsVisible ||
        _isExiting ||
        _pickerOpen ||
        _switching) {
      return;
    }
    final generation = ++_controlsHideGeneration;
    final shownAt = DateTime.now();
    _controlsShownAt = shownAt;
    _controlsTimer?.cancel();
    _controlsTimer = Timer(_controlsAutoHideDelay, () {
      if (!mounted ||
          !_controlsVisible ||
          _pickerOpen ||
          _switching ||
          generation != _controlsHideGeneration ||
          shownAt != _controlsShownAt) {
        return;
      }
      _controlsTimer = null;
      _controlsShownAt = null;
      setState(() {
        _controlsVisible = false;
      });
    });
  }

  void _maybeScheduleInitialControlsHide(
    PlayerState playerState,
    PlayerNotifier notifier,
  ) {
    if (!identical(notifier, _notifier) ||
        _initialControlsHideScheduled ||
        playerState.isLoading ||
        playerState.error != null) {
      return;
    }
    _initialControlsHideScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _controlsVisible && identical(notifier, _notifier)) {
        _scheduleControlsHide();
      }
    });
  }

  void _syncSubtitlePadding(EdgeInsets padding) {
    if (_requestedSubtitlePadding == padding) {
      return;
    }
    _requestedSubtitlePadding = padding;
    // 帧回调只更新其捕获的当前 Video。
    final videoKey = _videoKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _requestedSubtitlePadding != padding ||
          !identical(videoKey, _videoKey)) {
        return;
      }
      videoKey.currentState?.setSubtitleViewPadding(
        padding,
        duration: const Duration(milliseconds: 180),
      );
    });
  }

  void _onPanStart(DragStartDetails details) {
    final notifier = _notifier;
    if (notifier == null || _switching || _isExiting) {
      return;
    }
    _panGestureStarted = true;
    _cancelControlsHide();
    final state = notifier.currentState;
    _gestureAxis = null;
    _gestureLeftSide =
        details.localPosition.dx < MediaQuery.sizeOf(context).width / 2;
    _dragWasPlaying = state.isPlaying;
    _dragIntentRevision = null;
    _dragStartX = details.localPosition.dx;
    _dragStartY = details.localPosition.dy;
    _dragStartPosition = state.position;
    _dragTarget = state.position;
    _dragStartBrightness = state.brightness;
    _dragStartVolume = state.volume;
    _hintTimer?.cancel();
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final notifier = _notifier;
    if (notifier == null) {
      return;
    }
    final dx = details.localPosition.dx - _dragStartX;
    final dy = details.localPosition.dy - _dragStartY;
    if (_gestureAxis == null) {
      final horizontalDelta = dx.abs();
      final verticalDelta = dy.abs();
      if (horizontalDelta < 4 && verticalDelta < 4) {
        return;
      }
      _gestureAxis = horizontalDelta >= verticalDelta
          ? _GestureAxis.horizontal
          : _GestureAxis.vertical;
      if (_gestureAxis == _GestureAxis.horizontal && _dragWasPlaying) {
        unawaited(_consumeErrors(notifier.pause()));
      }
      if (_gestureAxis == _GestureAxis.horizontal) {
        // 本次 pause 后立即捕获意图版本，不在 seek 完成时重取最新版本。
        _dragIntentRevision = notifier.playbackIntentRevision;
      }
    }

    if (_gestureAxis == _GestureAxis.horizontal) {
      final duration = notifier.currentState.duration;
      if (duration <= Duration.zero) {
        return;
      }
      _dragTarget = _clampPlayerDuration(
        _dragStartPosition + horizontalDragSeekDelta(dx),
        duration,
      );
      _setGestureHint(
        '${dx >= 0 ? '快进' : '快退'} ${formatTime(_dragTarget.inSeconds)}',
        dx >= 0 ? Icons.fast_forward : Icons.fast_rewind,
      );
      return;
    }

    final height = MediaQuery.sizeOf(context).height;
    final delta = height <= 0 ? 0.0 : -dy / height;
    if (_gestureLeftSide) {
      final brightness = _clamp01(_dragStartBrightness + delta);
      unawaited(notifier.setBrightness(brightness));
      _setGestureHint(
        '亮度 ${(brightness * 100).round()}%',
        Icons.brightness_6_outlined,
      );
    } else {
      final volume = _clamp01(_dragStartVolume + delta);
      unawaited(notifier.setVolume(volume));
      _setGestureHint(
        '音量 ${(volume * 100).round()}%',
        volume == 0 ? Icons.volume_off : Icons.volume_up,
      );
    }
  }

  void _onPanEnd(DragEndDetails details) {
    if (!_panGestureStarted) {
      return;
    }
    _panGestureStarted = false;
    final notifier = _notifier;
    final axis = _gestureAxis;
    if (notifier != null && axis == _GestureAxis.horizontal) {
      final target = _dragTarget;
      final wasPlaying = _dragWasPlaying;
      unawaited(
        _finishHorizontalDrag(
          notifier,
          target,
          wasPlaying,
          _dragIntentRevision,
        ),
      );
    }
    _gestureAxis = null;
    _showControls();
  }

  void _onPanCancel() {
    if (!_panGestureStarted) {
      return;
    }
    _panGestureStarted = false;
    _gestureAxis = null;
    _showControls();
  }

  Future<void> _finishHorizontalDrag(
    PlayerNotifier notifier,
    Duration target,
    bool wasPlaying,
    int? intentRevision,
  ) async {
    await notifier.seek(target);
    if (wasPlaying && intentRevision != null) {
      await notifier.play(expectedIntentRevision: intentRevision);
    }
    // 旧会话的拖动收尾不得在新集重排控制层。
    if (!identical(notifier, _notifier)) {
      return;
    }
    _scheduleControlsHide();
  }

  Future<void> _finishSliderDrag(
    PlayerNotifier notifier,
    Duration target,
    bool wasPlaying,
    int? intentRevision,
  ) async {
    await notifier.seek(target);
    if (wasPlaying && intentRevision != null) {
      await notifier.play(expectedIntentRevision: intentRevision);
    }
    if (!identical(notifier, _notifier)) {
      return;
    }
    _showControls();
  }

  void _setGestureHint(String hint, IconData icon) {
    if (!mounted) {
      return;
    }
    _hintTimer?.cancel();
    setState(() {
      _gestureHint = hint;
      _gestureHintIcon = icon;
    });
    _hintTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) {
        setState(() {
          _gestureHint = null;
          _gestureHintIcon = null;
        });
      }
    });
  }

  Future<void> _showSubtitleSheet(
    PlayerState playerState,
    PlayerNotifier notifier,
  ) async {
    _endActiveBoost();
    _showControls();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: AppTheme.muted,
      showDragHandle: true,
      builder: (sheetContext) {
        var selectedTrack = playerState.currentSubtitleTrack;
        var selectedFontSize = playerState.subtitleFontSize;
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.92,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            '字幕',
                            style: TextStyle(
                              color: AppTheme.foreground,
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: () => Navigator.of(sheetContext).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                    _SubtitleOption(
                      icon: Icons.subtitles_off_outlined,
                      title: '关闭字幕',
                      selected: selectedTrack == null,
                      onTap: () {
                        selectedTrack = null;
                        setSheetState(() {});
                        unawaited(notifier.setNoSubtitle());
                      },
                    ),
                    for (final track in playerState.subtitleTracks)
                      _SubtitleOption(
                        icon: Icons.subtitles_outlined,
                        title: _subtitleName(track),
                        selected: selectedTrack == track,
                        onTap: () {
                          selectedTrack = track;
                          setSheetState(() {});
                          unawaited(notifier.setSubtitleTrack(track));
                        },
                      ),
                    const SizedBox(height: 12),
                    const Text(
                      '字号',
                      style: TextStyle(
                        color: AppTheme.foreground,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<double>(
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(value: 20, label: Text('小')),
                          ButtonSegment(value: 24, label: Text('中')),
                          ButtonSegment(value: 28, label: Text('大')),
                        ],
                        selected: {selectedFontSize},
                        onSelectionChanged: (values) {
                          final value = values.first;
                          selectedFontSize = value;
                          setSheetState(() {});
                          notifier.setSubtitleFontSize(value);
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    _showControls();
  }

  Widget _buildPlaybackRateButton(
    PlayerState playerState,
    PlayerNotifier notifier,
  ) {
    return PopupMenuButton<double>(
      tooltip: '倍速',
      initialValue: playerState.playbackRate,
      color: AppTheme.muted,
      onOpened: _endActiveBoost,
      onSelected: (value) => unawaited(notifier.setPlaybackRate(value)),
      itemBuilder: (context) {
        return [
          for (final rate in playbackRateOptions)
            PopupMenuItem<double>(
              value: rate,
              child: Text(playbackRateLabel(rate)),
            ),
        ];
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Text(
          playbackRateLabel(playerState.playbackRate),
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// 本页是否可接受新的选集动作：活动会话、未退出/切换、已聚焦且无拖动。
  bool _canAcceptEpisodeAction(PlayerNotifier notifier) {
    return mounted &&
        !_isExiting &&
        !_switching &&
        _inputFocused &&
        !_sliderDragging &&
        !_panGestureStarted &&
        identical(notifier, _notifier);
  }

  /// 页内选集面板；返回值为 episode ID，取消为 null。
  Future<void> _showEpisodePicker(PlayerNotifier notifier) async {
    if (_pickerOpen || !_canAcceptEpisodeAction(notifier)) {
      return;
    }
    _endActiveBoost();
    _showControls();
    _cancelControlsHide();
    _pickerOpen = true;
    final identity = _listIdentity;
    final currentId = _currentEpisodeId;
    int? selectedId;
    try {
      selectedId = await showModalBottomSheet<int>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: AppTheme.muted,
        showDragHandle: true,
        builder: (sheetContext) {
          return ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.92,
            ),
            child: SafeArea(
              top: false,
              child:
                  ValueListenableBuilder<
                    ({_EpisodeListStatus status, List<Episode> items})
                  >(
                    valueListenable: _episodeList,
                    builder: (context, _, _) => _buildEpisodePickerBody(
                      sheetContext,
                      currentId: currentId,
                      identity: identity,
                    ),
                  ),
            ),
          );
        },
      );
    } finally {
      _pickerOpen = false;
    }
    if (!mounted) {
      return;
    }
    Episode? target;
    if (selectedId != null &&
        selectedId != currentId &&
        identity == _listIdentity &&
        _canAcceptEpisodeAction(notifier)) {
      for (final episode in _readyEpisodes) {
        if (episode.id == selectedId) {
          target = episode;
          break;
        }
      }
    }
    if (target == null) {
      // 取消、选回当前集、未知 ID 或面板结果已失效：恢复控制层隐藏机制。
      _scheduleControlsHide();
      return;
    }
    await _switchEpisode(notifier, target);
  }

  Widget _buildEpisodePickerBody(
    BuildContext sheetContext, {
    required int currentId,
    required _ListIdentity? identity,
  }) {
    final snapshot = identity == _listIdentity
        ? _visibleEpisodeList
        : (status: _EpisodeListStatus.failed, items: const <Episode>[]);
    final Widget body;
    switch (snapshot.status) {
      case _EpisodeListStatus.loading:
        body = const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(
            child: CircularProgressIndicator(color: AppTheme.accent),
          ),
        );
      case _EpisodeListStatus.failed:
        body = Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '加载集数失败',
                style: TextStyle(color: AppTheme.foreground),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: identity == _listIdentity
                    ? () => unawaited(_loadEpisodes())
                    : null,
                child: const Text('重试'),
              ),
            ],
          ),
        );
      case _EpisodeListStatus.ready:
        if (snapshot.items.isEmpty) {
          body = const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Text(
                '暂无可选集数',
                style: TextStyle(color: AppTheme.foreground),
              ),
            ),
          );
        } else {
          body = ListView.builder(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 12),
            itemCount: snapshot.items.length,
            itemBuilder: (context, index) {
              final episode = snapshot.items[index];
              final current = episode.id == currentId;
              final title = episode.title.trim();
              return ListTile(
                key: Key('player-episode-option-${episode.id}'),
                selected: current,
                selectedColor: AppTheme.accent,
                textColor: AppTheme.foreground,
                title: Text(
                  '第${episode.epNumber}话',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: title.isEmpty
                    ? null
                    : Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: current
                    ? const Text('当前', style: TextStyle(color: AppTheme.accent))
                    : null,
                // 点击当前集只关闭面板。
                onTap: () =>
                    Navigator.of(sheetContext).pop(current ? null : episode.id),
              );
            },
          );
        }
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 8, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  '选集',
                  style: TextStyle(
                    color: AppTheme.foreground,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                tooltip: '刷新集数',
                onPressed:
                    identity == _listIdentity &&
                        snapshot.status != _EpisodeListStatus.loading
                    ? () => unawaited(_loadEpisodes())
                    : null,
                icon: const Icon(Icons.refresh),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.of(sheetContext).pop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        Flexible(child: body),
      ],
    );
  }

  /// 上一集、下一集与面板共用的页内换集入口，消费可预期的异步异常。
  Future<void> _switchEpisode(PlayerNotifier notifier, Episode episode) async {
    // 同步门闩：核对页、列表、账号、当前 notifier 与目标。
    if (!_canAcceptEpisodeAction(notifier)) {
      return;
    }
    final config = _config;
    final identity = _listIdentity;
    if (config == null ||
        identity == null ||
        episode.animeId != widget.animeId ||
        episode.id <= 0 ||
        episode.id == config.episodeId ||
        !_readyEpisodes.any((item) => identical(item, episode))) {
      return;
    }
    final serial = ++_switchSerial;
    _switching = true;
    _endActiveBoost();
    _cancelControlsHide();
    setState(() {});
    try {
      await notifier.pauseAndReport();
    } catch (error) {
      debugPrint('切换集数时暂停失败: $error');
      if (!mounted || serial != _switchSerial) {
        return;
      }
      // 保持原集、释放门闩、提示重试，不强制恢复播放。
      setState(() {
        _switching = false;
      });
      if (!_isExiting) {
        // notifier 抛错前设置的 notice 在帧后显示；切换提示排在其后，保持最终可见。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _isExiting) {
            return;
          }
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(const SnackBar(content: Text('切换失败，请重试')));
        });
        _scheduleControlsHide();
      }
      return;
    }
    if (!mounted || serial != _switchSerial) {
      return;
    }
    if (_isExiting ||
        !identical(notifier, _notifier) ||
        identity != _listIdentity ||
        _config != config ||
        !_readyEpisodes.any((item) => item.id == episode.id)) {
      // 退出或身份/列表已变化：本次切换作废。
      setState(() {
        _switching = false;
      });
      return;
    }
    setState(() {
      _selectedEpisode = episode;
      _switching = false;
      _bindConfig();
    });
  }

  /// 普通播放已稳定且当前进度首次到 80% 后，按 nextEpisodeOf 预取一个后继票据；
  /// 时长未知、已下载后继、无后继、后台、降级、本地专用或会话不符则跳过。
  void _maybePrefetchNext(PlayerConfig config, PlayerState playerState) {
    if (!mounted || _prefetchJudgedFor == config || _config != config) {
      return;
    }
    final duration = playerState.duration;
    if (duration <= Duration.zero ||
        !playerState.isPlaying ||
        playerState.isBuffering ||
        playerState.isLoading ||
        playerState.isRestoring ||
        playerState.isCompleted ||
        playerState.error != null ||
        playerState.position.inMilliseconds < duration.inMilliseconds * 0.8) {
      return;
    }
    if (_appInBackground || _isExiting || _switching || config.localOnly) {
      return;
    }
    final authState = ref.read(authProvider);
    final stamp = authState.stamp;
    if (authState.isSessionDegraded ||
        stamp == null ||
        stamp.serverUrl != config.serverUrl ||
        stamp.userId != config.userId ||
        !ref.read(apiClientProvider).matchesSession(stamp)) {
      return;
    }
    final next = _nextEpisode;
    if (next == null) {
      return;
    }
    // 首次到 80%：本会话只判定一次，失败不重试。
    _prefetchJudgedFor = config;
    if (ref
            .read(downloadProvider.notifier)
            .localFilePath(config.serverUrl, next.id) !=
        null) {
      // 已下载后继：起播走本地文件，无需票据。
      return;
    }
    _warmedEpisodeId = next.id;
    _prefetch.warm(stamp, next.id);
  }

  String get _playerTitle {
    final title = _config?.animeTitle?.trim() ?? '';
    final episode = _config?.episodeNumber ?? _currentEpisodeId;
    return title.isEmpty ? '第$episode话' : '$title  第$episode话';
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _activeBoost = null;
    _switchSerial++;
    _listGeneration++;
    // 离开播放页即清预读缓存并作废旧完成事件。
    _clearPrefetch();
    _cancelControlsHide();
    _hintTimer?.cancel();
    _episodeList.dispose();
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }
}

class _SubtitleOption extends StatelessWidget {
  const _SubtitleOption({
    required this.icon,
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon, color: selected ? AppTheme.accent : Colors.white70),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: selected
          ? const Icon(Icons.check, color: AppTheme.accent)
          : null,
      onTap: onTap,
    );
  }
}

class _PlayerUnavailableScreen extends StatelessWidget {
  const _PlayerUnavailableScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: FilledButton.icon(
          onPressed: () => context.pop(),
          icon: const Icon(Icons.arrow_back),
          label: const Text('返回详情'),
        ),
      ),
    );
  }
}

enum _GestureAxis { horizontal, vertical }

/// 集数列表身份：(serverUrl, userId, animeId, localOnly)。
typedef _ListIdentity = (String, int, int, bool);

/// 消费 fire-and-forget 入口的异常（退出、返回键、手势暂停），避免未处理 Future；
/// 用户提示由 notifier 在抛错前设置。
Future<void> _consumeErrors(Future<void> future) {
  return future.then<void>(
    (_) {},
    onError: (Object error, StackTrace _) {
      debugPrint('播放器后台操作失败: $error');
    },
  );
}

/// 集数列表快照的三态。
enum _EpisodeListStatus { loading, ready, failed }

/// 保留服务端顺序，忽略非本番或 ID 非正的行，同 ID 去重保留首次。
List<Episode> _normalizeEpisodes(List<Episode> episodes, int animeId) {
  final seen = <int>{};
  final result = <Episode>[];
  for (final episode in episodes) {
    if (episode.animeId != animeId || episode.id <= 0) {
      continue;
    }
    if (seen.add(episode.id)) {
      result.add(episode);
    }
  }
  return List<Episode>.unmodifiable(result);
}

String _subtitleName(SubtitleTrack track) {
  final title = track.title?.trim() ?? '';
  if (title.isNotEmpty) {
    return title;
  }
  final language = track.language?.trim() ?? '';
  if (language.isNotEmpty) {
    return language;
  }
  return '字幕 ${track.id}';
}

String formatTime(int seconds) {
  final safeSeconds = seconds < 0 ? 0 : seconds;
  final hours = safeSeconds ~/ 3600;
  final minutes = (safeSeconds % 3600) ~/ 60;
  final remainder = safeSeconds % 60;
  if (hours > 0) {
    return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${remainder.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:${remainder.toString().padLeft(2, '0')}';
}

Duration _clampPlayerDuration(Duration value, Duration duration) {
  if (value < Duration.zero) {
    return Duration.zero;
  }
  if (duration > Duration.zero && value > duration) {
    return duration;
  }
  return value;
}

double _clamp01(double value) => value.clamp(0.0, 1.0).toDouble();
