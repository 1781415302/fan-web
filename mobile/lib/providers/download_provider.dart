import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../models/anime.dart';
import '../models/download.dart';
import '../models/session_stamp.dart';
import '../services/episode_downloader.dart';
import 'auth_provider.dart';

/// 下载根目录（未来可扩展为用户可选目录）。FutureProvider 包装 path_provider，
/// 测试用 overrideWith 指向临时目录——这是唯一的目录注入点。
final downloadsRootProvider = FutureProvider<String>((ref) async {
  return (await getApplicationDocumentsDirectory()).path;
});

/// app-scope（非 autoDispose）：页面关闭后下载继续。
final downloadProvider =
    NotifierProvider<DownloadNotifier, Map<DownloadKey, DownloadTaskState>>(
      DownloadNotifier.new,
    );

/// 恢复失败释放等待队列时的提示（可经重建 provider 重试）。
const _restoreFailedMessage = '下载目录不可用，请重试';

/// 索引恢复完成前登记的等待项（5.7 T10-1）：原会话快照、剧集、标题与等待 Future。
class _WaitingEnqueue {
  _WaitingEnqueue({
    required this.owner,
    required this.episode,
    required this.animeTitle,
  });

  final SessionStamp? owner;
  final Episode episode;
  final String animeTitle;
  final Completer<void> done = Completer<void>();

  void finish() {
    if (!done.isCompleted) {
      done.complete();
    }
  }
}

class DownloadNotifier extends Notifier<Map<DownloadKey, DownloadTaskState>> {
  // 载入失败的重试经重建 provider 完成：每次 build 重新赋值，不用 late final。
  late EpisodeDownloader _downloader;
  late Future<void> _ready;
  bool _restored = false;
  bool _restoreFailed = false;
  bool _disposed = false;

  // 恢复前的等待项：按 DownloadKey 插入有序（LinkedHashMap），entriesFor 可见。
  final Map<DownloadKey, _WaitingEnqueue> _waiting = {};

  // 恢复失败时释放的等待项与恢复失败后的入队：本次运行内 failed，可重试。
  final Map<DownloadKey, _WaitingEnqueue> _released = {};

  @override
  Map<DownloadKey, DownloadTaskState> build() {
    final downloader = EpisodeDownloader(ref, onStateChanged: _onEngineState);
    _downloader = downloader;
    _restored = false;
    _restoreFailed = false;
    _disposed = false;
    _waiting.clear();
    _released.clear();
    ref.onDispose(() {
      _disposed = true;
      // 取消、切服或 dispose 先移除等待项并完成其 Future。
      for (final item in _waiting.values) {
        item.finish();
      }
      _waiting.clear();
      _released.clear();
      downloader.dispose();
    });
    // 会话快照变化即清除不属于新会话的等待项与引擎任务。
    ref.listen<SessionStamp?>(
      authProvider.select((auth) => auth.stamp),
      (_, next) => _onSessionChanged(next),
      onError: (Object _, StackTrace _) {},
    );
    // 首次 build 注册一次恢复 Future；完成前不启动任何新文件写入。
    final ready = Future<void>.microtask(() => _restore(downloader));
    // 立即注册独立异常消费者：只 watch 状态的页面不产生未捕获异常，
    // await ready 的页面仍能拿到原错误。
    unawaited(ready.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    _ready = ready;
    return const {};
  }

  /// 同一个索引恢复 Future；恢复失败为 StateError（契约 4.10）。
  Future<void> get ready => _ready;

  Future<void> _restore(EpisodeDownloader downloader) async {
    try {
      await downloader.restoreIndex();
    } catch (error) {
      if (_isCurrent(downloader)) {
        _restoreFailed = true;
        _releaseWaiting();
      }
      throw StateError('下载索引恢复失败：$error');
    }
    if (!_isCurrent(downloader)) return;
    _restored = true;
    final next = Map<DownloadKey, DownloadTaskState>.of(state);
    for (final record in downloader.completedRecords) {
      next[DownloadKey(record.serverUrl, record.episodeId)] =
          DownloadTaskState(
            status: DownloadStatus.completed,
            receivedBytes: record.fileSize,
            totalBytes: record.fileSize,
          );
    }
    _setState(next);
    // 仅仍在表且归属匹配的等待项按原序交给引擎；交接与移出等待表之间不得 await。
    final waiting = List.of(_waiting.entries);
    _waiting.clear();
    final current = _currentStamp();
    for (final entry in waiting) {
      final key = entry.key;
      final item = entry.value;
      if (downloader.entry(key)?.task.status == DownloadStatus.completed) {
        // 已完成键保留 completed 并结束等待。
        item.finish();
        continue;
      }
      if (item.owner == null || item.owner != current) {
        _setState({
          ...state,
          key: const DownloadTaskState(status: DownloadStatus.idle),
        });
        item.finish();
        continue;
      }
      item.done.complete(
        downloader.enqueue(
          serverUrl: key.serverUrl,
          episode: item.episode,
          animeTitle: item.animeTitle,
        ),
      );
    }
  }

  /// 恢复失败：释放等待队列并以可重试错误提示。
  void _releaseWaiting() {
    final waiting = List.of(_waiting.entries);
    _waiting.clear();
    final next = Map<DownloadKey, DownloadTaskState>.of(state);
    for (final entry in waiting) {
      _released[entry.key] = entry.value;
      next[entry.key] = const DownloadTaskState(
        status: DownloadStatus.failed,
        errorMessage: _restoreFailedMessage,
      );
      entry.value.finish();
    }
    _setState(next);
  }

  void _onSessionChanged(SessionStamp? next) {
    if (_disposed) return;
    final cleared = <DownloadKey>[];
    for (final entry in List.of(_waiting.entries)) {
      if (entry.value.owner == next) continue;
      _waiting.remove(entry.key);
      entry.value.finish();
      cleared.add(entry.key);
    }
    for (final entry in List.of(_released.entries)) {
      if (entry.value.owner == next) continue;
      _released.remove(entry.key);
      cleared.add(entry.key);
    }
    if (cleared.isNotEmpty) {
      final map = Map<DownloadKey, DownloadTaskState>.of(state);
      for (final key in cleared) {
        map[key] = const DownloadTaskState(status: DownloadStatus.idle);
      }
      _setState(map);
    }
    _downloader.cancelForeign(next);
  }

  Future<void> enqueue({
    required String serverUrl,
    required Episode episode,
    required String animeTitle,
  }) {
    if (serverUrl.isEmpty || _disposed) {
      return Future.value();
    }
    final key = DownloadKey(serverUrl, episode.id);
    final existing = state[key];
    // 幂等：queued/downloading/completed 中 no-op；failed/idle 可重入。
    if (existing != null &&
        (existing.status == DownloadStatus.queued ||
            existing.status == DownloadStatus.downloading ||
            existing.status == DownloadStatus.completed)) {
      return Future.value();
    }
    _released.remove(key);
    if (_restored) {
      _setState({
        ...state,
        key: const DownloadTaskState(status: DownloadStatus.queued),
      });
      return _downloader.enqueue(
        serverUrl: serverUrl,
        episode: episode,
        animeTitle: animeTitle,
      );
    }
    final owner = _currentStamp();
    if (_restoreFailed) {
      // 恢复失败后不启动文件写入：记为可重试错误（重建 provider 后重试）。
      _released[key] = _WaitingEnqueue(
        owner: owner,
        episode: episode,
        animeTitle: animeTitle,
      );
      _setState({
        ...state,
        key: const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: _restoreFailedMessage,
        ),
      });
      return Future.value();
    }
    if (owner == null || owner.serverUrl != serverUrl) {
      // 无有效会话：引擎同步记为失败，不建请求、不写文件，恢复前交给它也安全。
      return _downloader.enqueue(
        serverUrl: serverUrl,
        episode: episode,
        animeTitle: animeTitle,
      );
    }
    final item = _WaitingEnqueue(
      owner: owner,
      episode: episode,
      animeTitle: animeTitle,
    );
    _waiting[key] = item;
    _setState({
      ...state,
      key: const DownloadTaskState(status: DownloadStatus.queued),
    });
    return item.done.future;
  }

  Future<void> cancel(String serverUrl, int episodeId) {
    final key = DownloadKey(serverUrl, episodeId);
    final item = _waiting.remove(key);
    if (item != null) {
      _setState({
        ...state,
        key: const DownloadTaskState(status: DownloadStatus.idle),
      });
      item.finish();
      return Future.value();
    }
    return _downloader.cancel(serverUrl, episodeId);
  }

  /// 恢复前的删除先移除等待项，再等 ready 后按恢复结果复核；恢复失败抛 StateError。
  Future<void> delete(String serverUrl, int episodeId) async {
    final key = DownloadKey(serverUrl, episodeId);
    final item = _waiting.remove(key);
    final released = _released.remove(key);
    if (item != null || released != null) {
      _setState({
        ...state,
        key: const DownloadTaskState(status: DownloadStatus.idle),
      });
      item?.finish();
    }
    final downloader = _downloader;
    if (!_restored) {
      await _ready;
      if (!_isCurrent(downloader)) return;
    }
    await downloader.delete(serverUrl, episodeId);
  }

  String? localFilePath(String serverUrl, int episodeId) {
    return _downloader.localFilePath(serverUrl, episodeId);
  }

  /// 当前服务器的下载条目：按番剧 ID、集号、行 ID 升序，排除 idle，每键一行且已完成优先（契约 4.10）。
  /// 包含恢复等待项、活动与本次失败记录、已完成索引；返回不可变快照。
  List<DownloadEntry> entriesFor(String serverUrl) {
    final keys = <DownloadKey>{
      ...state.keys,
      ..._waiting.keys,
      ..._released.keys,
    }.where((key) => key.serverUrl == serverUrl);
    final entries = <DownloadEntry>[];
    for (final key in keys) {
      final entry = _entryOf(key);
      if (entry == null || entry.task.status == DownloadStatus.idle) continue;
      entries.add(entry);
    }
    entries.sort((a, b) {
      final byAnime = a.episode.animeId.compareTo(b.episode.animeId);
      if (byAnime != 0) return byAnime;
      final byNumber = a.episode.epNumber.compareTo(b.episode.epNumber);
      if (byNumber != 0) return byNumber;
      return a.episode.id.compareTo(b.episode.id);
    });
    return List.unmodifiable(entries);
  }

  // 每键合并为一行：已完成优先，其次恢复等待项，再次引擎内活动/失败，最后恢复失败释放项。
  DownloadEntry? _entryOf(DownloadKey key) {
    final engine = _downloader.entry(key);
    if (engine != null && engine.task.status == DownloadStatus.completed) {
      return engine;
    }
    final item = _waiting[key];
    if (item != null) {
      return DownloadEntry(
        key: key,
        animeTitle: item.animeTitle,
        episode: item.episode,
        task: const DownloadTaskState(status: DownloadStatus.queued),
      );
    }
    if (engine != null) return engine;
    final released = _released[key];
    if (released != null) {
      return DownloadEntry(
        key: key,
        animeTitle: released.animeTitle,
        episode: released.episode,
        task: state[key] ??
            const DownloadTaskState(
              status: DownloadStatus.failed,
              errorMessage: _restoreFailedMessage,
            ),
      );
    }
    return null;
  }

  /// 仅重试本次运行内 failed 的任务（契约 4.10）：从当前身份新建任务。
  Future<void> retry(DownloadKey key) {
    final entry = _entryOf(key);
    if (entry == null || entry.task.status != DownloadStatus.failed) {
      return Future.value();
    }
    return enqueue(
      serverUrl: key.serverUrl,
      episode: entry.episode,
      animeTitle: entry.animeTitle,
    );
  }

  /// 指定番剧在本服已命中文件的剧集（契约 4.10）：按集号、行 ID 升序；
  /// 还原的 Episode 为 title=''、duration=0、filePath=fileName。
  List<Episode> localEpisodes(String serverUrl, int animeId) {
    final episodes = <Episode>[];
    for (final record in _downloader.completedRecords) {
      if (record.serverUrl != serverUrl || record.animeId != animeId) continue;
      if (_downloader.localFilePath(serverUrl, record.episodeId) == null) {
        continue;
      }
      final entry = _downloader.entry(DownloadKey(serverUrl, record.episodeId));
      if (entry == null) continue;
      episodes.add(entry.episode);
    }
    episodes.sort((a, b) {
      final byNumber = a.epNumber.compareTo(b.epNumber);
      if (byNumber != 0) return byNumber;
      return a.id.compareTo(b.id);
    });
    return List.unmodifiable(episodes);
  }

  bool _isCurrent(EpisodeDownloader downloader) =>
      !_disposed && identical(_downloader, downloader);

  SessionStamp? _currentStamp() {
    try {
      return ref.read(authProvider).stamp;
    } catch (_) {
      return null;
    }
  }

  // 引擎经回调推状态更新；回调写 state 前必须判 disposed
  // （仿 player_provider 的 _setState 守卫）。
  void _onEngineState(DownloadKey key, DownloadTaskState next) {
    _setState({...state, key: next});
  }

  void _setState(Map<DownloadKey, DownloadTaskState> next) {
    if (!_disposed) {
      state = next;
    }
  }
}
