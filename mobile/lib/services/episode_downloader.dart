import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/media_api.dart';
import '../models/anime.dart';
import '../models/download.dart';
import '../models/session_stamp.dart';
import '../providers/auth_provider.dart';
import '../providers/download_provider.dart';

// 进度回调节流：两者满足其一即上报，避免每 chunk 重建状态 map。
const _progressBytesThreshold = 256 * 1024;
const _progressInterval = Duration(milliseconds: 200);

/// 从 episode.filePath 推导落盘扩展名（含点）。
/// 服务端已保证合法视频扩展名；取不到时回退 .mp4。
String downloadFileExtension(String filePath) {
  final name = filePath.split('/').last;
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) {
    return '.mp4';
  }
  return name.substring(dot);
}

/// 下载目录：`root/downloads/sha256(serverUrl) hex 前 16 位`。
String downloadDirFor(String root, String serverUrl) {
  final digest = sha256.convert(utf8.encode(serverUrl)).toString();
  return '$root/downloads/${digest.substring(0, 16)}';
}

bool _isJsonContentType(String? contentType) {
  return (contentType ?? '').toLowerCase().contains('application/json');
}

/// 解析 206 的 Content-Range 总长，如 "bytes 4-9/10" -> 10。
/// 取不到返回 null（调用方按未知总长处理）。
int? parseContentRangeTotal(String? value) {
  if (value == null) return null;
  final slash = value.lastIndexOf('/');
  if (slash < 0 || slash == value.length - 1) return null;
  return int.tryParse(value.substring(slash + 1).trim());
}

class _DownloadJob {
  _DownloadJob({
    required this.serverUrl,
    required this.episode,
    required this.animeTitle,
    required this.owner,
  });

  final String serverUrl;
  final Episode episode;
  final String animeTitle;

  /// 创建作业时捕获的会话快照（契约 4.10）：整个作业（含 416 重试）只用它的票据，
  /// 不在实际请求时换成新会话。null 仅用于入队即失败的描述，不会运行。
  final SessionStamp? owner;

  /// 作业从创建即持有独立取消令牌：准备、请求、流各阶段共用。
  final CancelToken cancelToken = CancelToken();
  final Completer<void> done = Completer<void>();

  /// 取消状态：cancel / cancelForeign / delete / dispose 先置位，再等资源关闭。
  bool cancelled = false;

  /// 已进入最终 rename+索引提交临界区：此后取消以实际提交结果为准。
  bool committing = false;

  /// 本作业最近一次推送的状态（供 entry 还原）。
  DownloadTaskState state = const DownloadTaskState(
    status: DownloadStatus.queued,
  );

  DownloadKey get key => DownloadKey(serverUrl, episode.id);
}

/// `downloadsRoot/downloads/index.json` 的原子读写 + 串行链
/// （仿 ProgressOutbox._enqueueStorage）。
class DownloadIndexStore {
  DownloadIndexStore(this._ref);

  final Ref _ref;
  Future<void> _chain = Future<void>.value();

  // 引擎解析过的下载根目录：提交临界区在 dispose 后仍需落索引，届时不得再访问 Ref。
  String? _root;

  Future<String> _indexPath() async {
    final root = _root ?? await _ref.read(downloadsRootProvider.future);
    return '$root/downloads/index.json';
  }

  Future<List<DownloadRecord>> load() =>
      _enqueue(() async => (await _readDirect()).records);

  Future<void> upsert(DownloadRecord record) => _enqueue(() async {
    final current = await _readDirect();
    final all = current.records;
    all.removeWhere(
      (r) => r.serverUrl == record.serverUrl && r.episodeId == record.episodeId,
    );
    all.add(record);
    await _saveDirect(all, untrusted: !current.intact);
  });

  Future<void> remove(String serverUrl, int episodeId) => _enqueue(() async {
    final current = await _readDirect();
    final all = current.records;
    all.removeWhere(
      (r) => r.serverUrl == serverUrl && r.episodeId == episodeId,
    );
    await _saveDirect(all, untrusted: !current.intact);
  });

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _chain.then((_) => operation());
    _chain = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// 读取当前索引（所有读写路径共用）：优先 index.json；仅当其路径完全不存在时
  /// 退到遗留的 index.json.tmp（旧版保存在“删旧索引 → rename”之间中断）；两者都不存在
  /// 才是首次安装的可信空索引。records 恒为可修改列表（损坏输入按空列表容错）。
  /// intact=false：读取失败、JSON 损坏、结构不符、含无法解析或缺少必要字段
  /// （server_url / episode_id / file_name）的记录，或文件带持久化的 untrusted 标记。
  Future<({List<DownloadRecord> records, bool intact, bool fromTmp})>
  _readDirect() async {
    String path;
    try {
      path = await _indexPath();
    } catch (_) {
      return (records: <DownloadRecord>[], intact: false, fromTmp: false);
    }
    var fromTmp = false;
    try {
      var source = path;
      // 仅「路径完全不存在」视为无索引；被目录等占用时按读取失败处理。
      if (await FileSystemEntity.type(path) == FileSystemEntityType.notFound) {
        final tmpPath = '$path.tmp';
        if (await FileSystemEntity.type(tmpPath) ==
            FileSystemEntityType.notFound) {
          return (records: <DownloadRecord>[], intact: true, fromTmp: false);
        }
        source = tmpPath;
        fromTmp = true;
      }
      final raw = await File(source).readAsString();
      final records = List<DownloadRecord>.of(DownloadIndexCodec.decode(raw));
      return (
        records: records,
        intact: _isIntactIndex(raw, records.length),
        fromTmp: fromTmp,
      );
    } catch (_) {
      return (records: <DownloadRecord>[], intact: false, fromTmp: fromTmp);
    }
  }

  /// restoreIndex 专用：返回记录及索引是否可信（判定见 [_readDirect]）。
  /// 正式索引缺失而 .tmp 可信时改名恢复为正式索引；恢复失败按不可信处理。
  Future<({List<DownloadRecord> records, bool intact})> loadForRestore() =>
      _enqueue(() async {
        final current = await _readDirect();
        if (current.fromTmp && current.intact) {
          try {
            final path = await _indexPath();
            await File('$path.tmp').rename(path);
          } catch (_) {
            return (records: current.records, intact: false);
          }
        }
        return (records: current.records, intact: current.intact);
      });

  static bool _isIntactIndex(String raw, int decodedCount) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return false;
      // 不可信状态经写入持久化：此前索引已不可信时，后续 upsert/remove 写出的索引
      // 可能丢失了无法解析的原始条目，不能据此把未引用的视频当孤儿删除。
      if (decoded[DownloadIndexCodec.untrustedKey] == true) return false;
      final list = decoded['records'];
      if (list is! List || list.length != decodedCount) return false;
      // 每条记录都必须带齐定位落盘文件的必要字段，否则（如 {}）视为不完整，
      // 避免因空字段记录被剔除而把其对应视频当孤儿删除。
      return list.every(_hasRequiredFields);
    } catch (_) {
      return false;
    }
  }

  static bool _hasRequiredFields(Object? item) {
    if (item is! Map) return false;
    final serverUrl = item['server_url'];
    final episodeId = item['episode_id'];
    final fileName = item['file_name'];
    return serverUrl is String &&
        serverUrl.isNotEmpty &&
        episodeId is int &&
        episodeId > 0 &&
        fileName is String &&
        fileName.isNotEmpty;
  }

  /// [untrusted] 为 true（写入前读到的索引不可信）时写出 untrusted 标记，使不可信状态跨写入、
  /// 跨重启保持，restoreIndex 不会因索引被重写而删除未被引用的正式视频。
  Future<void> _saveDirect(
    List<DownloadRecord> all, {
    bool untrusted = false,
  }) async {
    final path = await _indexPath();
    final tmp = File('$path.tmp');
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      // 临时文件 + rename 原子替换，避免半写损坏。
      await tmp.writeAsString(
        DownloadIndexCodec.encode(all, untrusted: untrusted),
        flush: true,
      );
      // 直接 rename 覆盖旧索引（POSIX rename(2) 原子替换）；不先删旧文件，
      // 避免中断后只剩 .tmp 而正式索引缺失。
      await tmp.rename(file.path);
    } catch (e) {
      // 磁盘满等写入失败：尽力删除残余 .tmp 后透传，由调用方按 failed 处理。
      try {
        if (await tmp.exists()) {
          await tmp.delete();
        }
      } catch (_) {
        // .tmp 删除失败不掩盖原始写入错误。
      }
      rethrow;
    }
  }
}

/// 移动端下载引擎：串行队列 + dio 下载 + 断点续传 + 卡死检测。
/// 不 import 任何 widget/screen/player；索引走文件（不用 SharedPreferences）。
/// 作业从创建即持有独立取消令牌与原会话快照（契约 4.10）：只向原 serverUrl 发送原票据，
/// 会话切换由 [cancelForeign] 立即清除不属当前会话的排队/活动任务。
class EpisodeDownloader {
  EpisodeDownloader(
    this._ref, {
    Dio? dio,
    this.stallTimeout = const Duration(seconds: 60),
    this.onStateChanged,
  }) : _dio = dio ?? _createDio();

  final Ref _ref;
  final Dio _dio;

  /// 相邻数据块最大允许间隔；receiveTimeout 置 null，不依赖其语义。
  /// 测试可注入短超时覆盖卡死分支。
  final Duration stallTimeout;

  /// 状态推送回调（由 downloadProvider 注入，写 state 前判 disposed）。
  void Function(DownloadKey key, DownloadTaskState state)? onStateChanged;

  final List<_DownloadJob> _pending = [];
  _DownloadJob? _active;
  // 每键当前有效作业（排队或活动）：只有它能推送该键状态，被清除的旧作业迟到的状态被丢弃。
  final Map<DownloadKey, _DownloadJob> _live = {};
  // 本次运行内失败的作业描述（不持久化），供 entry 与重试。
  final Map<DownloadKey, _DownloadJob> _failed = {};
  final Map<DownloadKey, DownloadRecord> _completed = {};
  // 已知落盘文件名（含失败残留的 .part 定位），key -> "9_23.mp4"。
  final Map<DownloadKey, String> _fileNames = {};
  // 未完成 .part 的续用归属：写入该 .part 的会话。切换会话后清理先前会话的 .part。
  final Map<DownloadKey, SessionStamp?> _partOwners = {};
  // 切换会话后的 .part 清理链：新作业进入文件阶段前等待，清理结束前禁止同键重入。
  Future<void> _partCleanup = Future<void>.value();
  String? _cachedRoot;
  bool _disposed = false;
  late final DownloadIndexStore _store = DownloadIndexStore(_ref);

  static Dio _createDio() {
    // 独立 Dio 实例下载（仿 app_updater 先例），绝不写回全局 ApiClient。
    return Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        // 卡死由显式计时器判定，此处置 null。
        receiveTimeout: null,
        validateStatus: (status) => status != null && status < 500,
      ),
    );
  }

  List<DownloadRecord> get completedRecords =>
      List.unmodifiable(_completed.values);

  /// 立即标记并清除不属于 current 会话的排队/活动任务；不删已完成文件（契约 4.10）。
  /// 已进入提交临界区的作业以实际提交结果为准（已完成文件按服共享）。
  /// 同时清除先前会话的失败描述，并在其活动作业释放资源后删除先前会话未完成的 .part。
  void cancelForeign(SessionStamp? current) {
    if (_disposed) return;
    final active = _active;
    for (final job in List.of(_live.values)) {
      if (job.owner == current || job.committing) continue;
      _markCancelled(job, 'session-changed');
      _emitJob(job, const DownloadTaskState(status: DownloadStatus.idle));
      _live.remove(job.key);
      if (_pending.remove(job)) {
        _completeDone(job);
      }
    }
    for (final entry in List.of(_failed.entries)) {
      if (entry.value.owner == current) continue;
      _failed.remove(entry.key);
      _emit(entry.key, const DownloadTaskState(status: DownloadStatus.idle));
    }
    final previous = _partCleanup;
    _partCleanup = previous.then(
      (_) => _cleanForeignParts(current, active),
    );
  }

  /// 删除先前会话未完成任务的 .part（不删除共享的已完成文件）。
  /// 先等被取消的活动作业关闭响应流与 sink，避免与正在写入的文件并发。
  Future<void> _cleanForeignParts(
    SessionStamp? current,
    _DownloadJob? active,
  ) async {
    try {
      if (active != null && active.owner != current) {
        await active.done.future;
      }
      final root = _cachedRoot;
      for (final entry in List.of(_partOwners.entries)) {
        if (entry.value == current) continue;
        _partOwners.remove(entry.key);
        final name = _fileNames[entry.key];
        if (root == null || name == null) continue;
        try {
          final part = File(
            '${downloadDirFor(root, entry.key.serverUrl)}/$name.part',
          );
          if (await part.exists()) {
            await part.delete();
          }
        } catch (_) {
          // 单个 .part 删除失败留给下次 restoreIndex 的孤儿清理。
        }
      }
    } catch (_) {
      // 清理失败不阻塞后续作业。
    }
  }

  /// 返回内存任务或从索引还原的条目（契约 4.10）：已完成优先，其次排队/活动，
  /// 再次本次运行内的失败记录。已完成还原的 Episode：title=''、duration=0、filePath=fileName。
  DownloadEntry? entry(DownloadKey key) {
    final record = _completed[key];
    if (record != null) {
      return DownloadEntry(
        key: key,
        animeTitle: record.animeTitle,
        episode: Episode(
          id: record.episodeId,
          animeId: record.animeId,
          epNumber: record.epNumber,
          title: '',
          filePath: record.fileName,
          duration: 0,
        ),
        task: DownloadTaskState(
          status: DownloadStatus.completed,
          receivedBytes: record.fileSize,
          totalBytes: record.fileSize,
        ),
        record: record,
      );
    }
    final job = _live[key] ?? _failed[key];
    if (job == null) return null;
    return DownloadEntry(
      key: key,
      animeTitle: job.animeTitle,
      episode: job.episode,
      task: job.state,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    // 排队作业立即结束；活动作业经取消令牌关闭响应流与 sink 后由自身完成 done。
    for (final job in _pending) {
      _markCancelled(job, 'dispose');
      _completeDone(job);
    }
    _pending.clear();
    final active = _active;
    if (active != null) {
      _markCancelled(active, 'dispose');
    }
    _live.clear();
    try {
      _dio.close();
    } catch (_) {
      // 关闭失败不阻塞释放。
    }
  }

  /// 幂等：queued/downloading 中或已有 completed 记录时 no-op；
  /// failed/idle 时入队并 pump。入队时捕获当前有效会话快照并校验与 serverUrl 一致，
  /// 同步创建作业。返回的 Future 在本任务结束（完成/失败/取消）后完成，
  /// 便于测试等待；失败经状态回调表达，不抛异常。
  Future<void> enqueue({
    required String serverUrl,
    required Episode episode,
    required String animeTitle,
  }) {
    if (_disposed) {
      return Future.value();
    }
    final key = DownloadKey(serverUrl, episode.id);
    if (_completed.containsKey(key) || _live.containsKey(key)) {
      return Future.value();
    }
    final owner = _currentStamp();
    final job = _DownloadJob(
      serverUrl: serverUrl,
      episode: episode,
      animeTitle: animeTitle,
      owner: owner,
    );
    _failed.remove(key);
    if (owner == null || owner.serverUrl != serverUrl) {
      // 无有效会话或会话不属于该服务器：不建请求、不写文件，记为本次失败。
      job.state = const DownloadTaskState(
        status: DownloadStatus.failed,
        errorMessage: '请先登录',
      );
      _failed[key] = job;
      _emit(key, job.state);
      return Future.value();
    }
    _live[key] = job;
    _pending.add(job);
    _emitJob(job, const DownloadTaskState(status: DownloadStatus.queued));
    _pump();
    return job.done.future;
  }

  /// 取消活动/排队任务：先设置作业取消状态，再等资源关闭；.part 保留（同一会话重试可续传）；
  /// 未提交的取消回 idle，已进入提交临界区的以实际结果为准。
  /// 已 completed 的记录不受影响（删除走 delete）。
  Future<void> cancel(String serverUrl, int episodeId) async {
    final key = DownloadKey(serverUrl, episodeId);
    final job = _live[key];
    if (job == null) {
      // 非活动/排队任务（failed/completed/未知）不做状态改动。
      return;
    }
    _markCancelled(job, 'user-cancel');
    if (_pending.remove(job)) {
      // 尚未开始的作业：0 请求，直接回 idle。
      _emitJob(job, const DownloadTaskState(status: DownloadStatus.idle));
      _live.remove(key);
      _completeDone(job);
      return;
    }
    await job.done.future;
  }

  /// 先取消并等待同键作业结束（含提交临界区，不超时），再删文件 + 索引；
  /// completed 也允许直接删。任一文件或索引删除失败抛 [FileSystemException]
  /// （可重试），状态按实际文件结果：正式文件仍在保持 completed，否则回 idle。
  Future<void> delete(String serverUrl, int episodeId) async {
    final key = DownloadKey(serverUrl, episodeId);
    final job = _live[key];
    if (job != null) {
      _markCancelled(job, 'delete');
      if (_pending.remove(job)) {
        _live.remove(key);
        _completeDone(job);
      } else {
        await job.done.future;
      }
    }
    // 已被 cancelForeign 移出但仍在释放资源的同键活动作业同样要等它结束。
    final active = _active;
    if (active != null && active.key == key) {
      await active.done.future;
    }
    _failed.remove(key);
    var failed = false;
    var recordFileGone = true;
    String? root;
    try {
      root = _cachedRoot ?? await _resolveRoot();
    } catch (_) {
      // 根目录不可用：无法确认文件已删除，不改动索引与内存态。
      failed = true;
      recordFileGone = false;
    }
    if (root != null) {
      final dir = downloadDirFor(root, serverUrl);
      final record = _completed[key];
      final known = _fileNames[key];
      final names = <String>{
        if (record != null) record.fileName,
        if (known != null) ...[known, '$known.part'],
      };
      for (final name in names) {
        try {
          final file = File('$dir/$name');
          if (await file.exists()) {
            await file.delete();
          }
        } catch (_) {
          failed = true;
          if (record != null && name == record.fileName) {
            recordFileGone = false;
          }
        }
      }
      // 兜底：按 episodeId 精确匹配该集残留（含未知扩展名的 .part）。
      try {
        final directory = Directory(dir);
        if (await directory.exists()) {
          final pattern = RegExp('^\\d+_$episodeId\\..*(\\.part)?\$');
          await for (final entity in directory.list()) {
            if (entity is! File) continue;
            final name = entity.path.split('/').last;
            if (!pattern.hasMatch(name)) continue;
            try {
              await entity.delete();
            } catch (_) {
              failed = true;
              if (record != null && name == record.fileName) {
                recordFileGone = false;
              }
            }
          }
        }
      } catch (_) {
        failed = true;
      }
      if (recordFileGone) {
        try {
          await _store.remove(serverUrl, episodeId);
        } catch (_) {
          // 索引删除失败：文件已删，下次启动 restoreIndex 会剔除失效记录；本次如实报错。
          failed = true;
        }
      }
    }
    if (recordFileGone) {
      _completed.remove(key);
      _fileNames.remove(key);
      _partOwners.remove(key);
      _emit(key, const DownloadTaskState(status: DownloadStatus.idle));
    }
    if (failed) {
      throw const FileSystemException('删除下载失败，请重试');
    }
  }

  /// 加载 index.json、剔除文件已丢失的记录、删除所有孤儿 .part 与
  /// 未被有效记录引用的孤儿正式视频。调用时队列为空，任何 .part 都无主。
  /// 只清理 `$root/downloads/<serverHashDir>/` 一级子目录内的文件，
  /// 绝不触碰 `$root/downloads` 根目录文件（含 index.json / index.json.tmp）。
  /// 注意已知限制：App 进后台可能被系统杀死；被杀后 .part 会在下次启动
  /// 被此处清理删除，重新点击下载将从头下载；已完成的下载不受影响。
  /// index.json 存在但读取失败/损坏时只清 .part，不删任何正式视频（避免误删离线视频）。
  /// 根目录不可用时抛 [StateError]。直接构造的引擎不会自动调用（避免误删已有 .part）。
  Future<void> restoreIndex() async {
    final loaded = await _store.loadForRestore();
    final records = loaded.records;
    final indexIntact = loaded.intact;
    String root;
    try {
      root = await _resolveRoot();
    } catch (_) {
      // 根目录不可用时无法校验：抛 StateError 交由调用方（FD3 ready）提示错误。
      throw StateError('下载目录不可用');
    }
    final valid = <DownloadKey, DownloadRecord>{};
    for (final record in records) {
      final path =
          '${downloadDirFor(root, record.serverUrl)}/${record.fileName}';
      bool exists = false;
      try {
        exists = File(path).existsSync();
      } catch (_) {
        exists = false;
      }
      if (exists) {
        valid[DownloadKey(record.serverUrl, record.episodeId)] = record;
      } else if (indexIntact) {
        // 索引不可信时不改写 index.json：remove 会按解析结果整体重写，
        // 丢掉无法解析的原始条目，下次启动便会把对应视频当孤儿删除。
        try {
          await _store.remove(record.serverUrl, record.episodeId);
        } catch (_) {
          // 单条剔除失败不阻塞其余记录。
        }
      }
    }
    _completed
      ..clear()
      ..addAll(valid);
    // 保留集合：(serverHashDirName, fileName) 统一按 `/` 拼接比较，
    // 兼容 Windows 宿主机上 Directory.list 返回 `\` 分隔的路径。
    final keepKeys = <String>{
      for (final record in valid.values)
        '${_lastSegment(downloadDirFor(root, record.serverUrl))}/'
            '${record.fileName}',
    };
    // 孤儿 .part 与孤儿正式视频清理：只遍历一级哈希子目录中的非目录文件。
    try {
      final downloadsDir = Directory('$root/downloads');
      if (await downloadsDir.exists()) {
        await for (final serverDir in downloadsDir.list()) {
          if (serverDir is! Directory) continue;
          final hashDirName = _lastSegment(serverDir.path);
          try {
            await for (final entity in serverDir.list()) {
              if (entity is Directory) continue;
              final name = _lastSegment(entity.path);
              if (!name.endsWith('.part') &&
                  (!indexIntact || keepKeys.contains('$hashDirName/$name'))) {
                continue;
              }
              try {
                await entity.delete();
              } catch (_) {
                // 单个孤儿删除失败不阻塞。
              }
            }
          } catch (_) {
            // 单个子目录遍历失败不阻塞其余目录。
          }
        }
      }
    } catch (_) {
      // 清理失败不阻塞启动。
    }
  }

  /// 取路径最后一段，`/` 与 `\` 均视为分隔符。
  static String _lastSegment(String path) {
    return path.replaceAll('\\', '/').split('/').last;
  }

  /// 同步：completed 记录且文件存在时返回绝对路径，否则 null。
  /// 冷启动到索引加载完成的极短窗口内会瞬时 miss（回落网络流），已接受。
  String? localFilePath(String serverUrl, int episodeId) {
    final root = _cachedRoot;
    if (root == null) return null;
    final key = DownloadKey(serverUrl, episodeId);
    final record = _completed[key];
    if (record == null) return null;
    final path = '${downloadDirFor(root, serverUrl)}/${record.fileName}';
    try {
      return File(path).existsSync() ? path : null;
    } catch (_) {
      return null;
    }
  }

  void _pump() {
    if (_disposed || _active != null || _pending.isEmpty) return;
    final job = _pending.removeAt(0);
    _active = job;
    unawaited(_runAndComplete(job));
  }

  Future<void> _runAndComplete(_DownloadJob job) async {
    try {
      await _runJob(job);
    } catch (_) {
      // _runJob 内部分支已覆盖所有已知失败；此处仅兜底未知异常。
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
    } finally {
      if (identical(_active, job)) {
        _active = null;
      }
      if (identical(_live[job.key], job)) {
        _live.remove(job.key);
        if (job.state.status == DownloadStatus.failed) {
          _failed[job.key] = job;
        }
      }
      // 失败、取消、dispose 都必须完成 done；结束后不再访问 Ref。
      _completeDone(job);
      _pump();
    }
  }

  Future<void> _runJob(_DownloadJob job) async {
    final key = job.key;
    // 切换会话后的 .part 清理结束前不进入文件阶段（禁止同键复用先前会话的 .part）。
    await _partCleanup;
    if (_stopIfInvalid(job)) {
      return;
    }
    late final String root;
    try {
      root = await _resolveRoot();
    } catch (_) {
      if (_stopIfInvalid(job)) {
        return;
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    if (_stopIfInvalid(job)) {
      return;
    }
    final dir = downloadDirFor(root, job.serverUrl);
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {
      if (_stopIfInvalid(job)) {
        return;
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    final ext = downloadFileExtension(job.episode.filePath);
    final fileName = '${job.episode.animeId}_${job.episode.id}$ext';
    _fileNames[key] = fileName;
    final targetPath = '$dir/$fileName';
    final partPath = '$targetPath.part';
    int resumeFrom = 0;
    try {
      final partFile = File(partPath);
      if (await partFile.exists()) {
        resumeFrom = await partFile.length();
      }
    } catch (_) {
      resumeFrom = 0;
    }
    // token 固定为作业创建时捕获的原会话票据（_attempt 每次尝试先复核归属）。
    await _attempt(
      job: job,
      targetPath: targetPath,
      partPath: partPath,
      resumeFrom: resumeFrom,
      token: job.owner?.token ?? '',
      retried: false,
    );
  }

  Future<void> _attempt({
    required _DownloadJob job,
    required String targetPath,
    required String partPath,
    required int resumeFrom,
    required String token,
    required bool retried,
  }) async {
    // 每次尝试（含 416 重试）先核对原身份仍与当前会话、当前客户端一致，再发请求。
    if (_stopIfInvalid(job)) {
      return;
    }
    final cancelToken = job.cancelToken;
    _emitJob(
      job,
      DownloadTaskState(
        status: DownloadStatus.downloading,
        receivedBytes: resumeFrom,
      ),
    );
    final headers = <String, String>{'Authorization': 'Bearer $token'};
    if (resumeFrom > 0) {
      headers['Range'] = 'bytes=$resumeFrom-';
    }
    final url = buildDownloadUrl(job.serverUrl, job.episode.id);
    late final Response<ResponseBody> response;
    try {
      response = await _dio.get<ResponseBody>(
        url,
        options: Options(
          responseType: ResponseType.stream,
          validateStatus: (status) => status != null && status < 500,
          headers: headers,
          // 卡死由显式计时器判定，不依赖 receiveTimeout 语义。
          receiveTimeout: null,
        ),
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      if (CancelToken.isCancel(e) || cancelToken.isCancelled || job.cancelled) {
        // 用户取消（含 delete）：状态回 idle，.part 保留。
        _emitJob(job, const DownloadTaskState(status: DownloadStatus.idle));
        return;
      }
      if (e.response?.statusCode == 401) {
        _emitJob(
          job,
          const DownloadTaskState(
            status: DownloadStatus.failed,
            errorMessage: '登录状态已失效',
          ),
        );
        _expireIfCurrent(job);
        return;
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    } catch (_) {
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }

    // 请求返回后复核取消、归属与 disposed：已取消则关闭响应流，不再写文件。
    if (_stopIfInvalid(job)) {
      final body = response.data;
      if (body != null) {
        await _closeBody(body);
      }
      return;
    }
    final status = response.statusCode ?? 0;
    final contentType =
        response.headers.value('content-type') ??
        response.headers.value(Headers.contentTypeHeader);
    final payload = response.data;
    if (payload == null) {
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }

    if (status == 404) {
      await _drainBody(payload);
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '服务器不支持下载或文件不存在',
        ),
      );
      return;
    }
    if (status == 401) {
      await _drainBody(payload);
      if (_stopIfInvalid(job)) {
        return;
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '登录状态已失效',
        ),
      );
      _expireIfCurrent(job);
      return;
    }
    if (status == 416) {
      // .part 起点越界（服务器文件变小）：删 .part 从头下。
      await _drainBody(payload);
      if (!retried) {
        try {
          await File(partPath).delete();
        } catch (_) {
          // 删除失败也按从头下载继续。
        }
        await _attempt(
          job: job,
          targetPath: targetPath,
          partPath: partPath,
          resumeFrom: 0,
          token: token,
          retried: true,
        );
        return;
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    if (status == 200 && _isJsonContentType(contentType)) {
      // HTTP 200 + JSON = 信封错误（集数已删 1002、未登录 2001 等）。
      final body = await _readBody(payload);
      if (_stopIfInvalid(job)) {
        return;
      }
      final failure = _envelopeFailure(body);
      _emitJob(job, failure);
      if (_isUnauthorizedEnvelope(body)) {
        _expireIfCurrent(job);
      }
      return;
    }
    if (status == 206 || status == 200) {
      var offset = resumeFrom;
      var total = 0;
      if (status == 206) {
        // totalBytes 取 Content-Range 总长，不是 Content-Length（剩余字节数）。
        total = parseContentRangeTotal(
              response.headers.value('content-range'),
            ) ??
            0;
      } else {
        if (resumeFrom > 0) {
          // 服务器不支持 Range（回 200 全量）：删 .part 从头下，
          // 当前 200 体即全量内容，直接从头写入，无需重发请求。
          try {
            await File(partPath).delete();
          } catch (_) {
            // 删除失败也按从头写入继续。
          }
          offset = 0;
        }
        total =
            int.tryParse(response.headers.value('content-length') ?? '') ?? 0;
      }
      await _streamToFile(
        job: job,
        body: payload,
        targetPath: targetPath,
        partPath: partPath,
        offset: offset,
        total: total,
        cancelToken: cancelToken,
      );
      return;
    }
    // 其余 <500 状态：JSON 按信封解析，否则通用失败。
    if (_isJsonContentType(contentType)) {
      final body = await _readBody(payload);
      if (_stopIfInvalid(job)) {
        return;
      }
      _emitJob(job, _envelopeFailure(body));
      if (_isUnauthorizedEnvelope(body)) {
        _expireIfCurrent(job);
      }
      return;
    }
    await _drainBody(payload);
    _emitJob(
      job,
      const DownloadTaskState(
        status: DownloadStatus.failed,
        errorMessage: '下载失败，请重试',
      ),
    );
  }

  Future<void> _streamToFile({
    required _DownloadJob job,
    required ResponseBody body,
    required String targetPath,
    required String partPath,
    required int offset,
    required int total,
    required CancelToken cancelToken,
  }) async {
    final key = job.key;
    // 打开 .part 前复核：取消、归属变化或 dispose 后不得再写文件，只关闭响应流。
    if (_stopIfInvalid(job)) {
      await _closeBody(body);
      return;
    }
    // 记录 .part 续用归属：同一会话取消后可续传，切换会话后由 cancelForeign 清理。
    _partOwners[key] = job.owner;
    IOSink? sink;
    try {
      sink = File(
        partPath,
      ).openWrite(mode: offset > 0 ? FileMode.append : FileMode.write);
    } catch (_) {
      await _drainBody(body);
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }

    var received = offset;
    var lastReportBytes = offset;
    var lastReport = DateTime.now();
    var userCancelled = false;
    var stallFired = false;
    StreamSubscription<Uint8List>? subscription;
    Timer? stallTimer;
    final done = Completer<void>();
    Object? streamError;

    void finishStall() {
      stallTimer?.cancel();
      stallTimer = null;
    }

    void resetStall() {
      finishStall();
      stallTimer = Timer(stallTimeout, () {
        stallFired = true;
        try {
          unawaited(subscription?.cancel());
        } catch (_) {
          // 取消订阅失败也按超时失败处理。
        }
        if (!done.isCompleted) {
          done.complete();
        }
      });
    }

    void report({bool force = false}) {
      final now = DateTime.now();
      if (force ||
          received - lastReportBytes >= _progressBytesThreshold ||
          now.difference(lastReport) >= _progressInterval) {
        lastReportBytes = received;
        lastReport = now;
        _emitJob(
          job,
          DownloadTaskState(
            status: DownloadStatus.downloading,
            receivedBytes: received,
            totalBytes: total,
          ),
        );
      }
    }

    // 用户取消：中断订阅，_attempt 的 Cancel 分支之外此处也兜底。
    unawaited(
      cancelToken.whenCancel.then((_) {
        userCancelled = true;
        try {
          unawaited(subscription?.cancel());
        } catch (_) {
          // 取消订阅失败也按取消处理。
        }
        if (!done.isCompleted) {
          done.complete();
        }
      }),
    );

    resetStall();
    try {
      subscription = body.stream.listen(
        (chunk) {
          if (stallFired || userCancelled || done.isCompleted) return;
          try {
            sink?.add(chunk);
          } catch (_) {
            // 写入失败在收尾校验中体现，此处仅累计避免进度倒退。
          }
          // received 累计包含 .part 已有偏移。
          received += chunk.length;
          resetStall();
          report();
        },
        onDone: () {
          if (!done.isCompleted) {
            done.complete();
          }
        },
        onError: (Object e) {
          streamError = e;
          if (!done.isCompleted) {
            done.complete();
          }
        },
        cancelOnError: false,
      );
      await done.future;
    } catch (_) {
      streamError ??= const FileSystemException('下载流异常');
    } finally {
      finishStall();
    }

    // 错误/取消路径必须 drain/关闭响应流与 IOSink，避免 dio 连接泄漏。
    if (userCancelled || cancelToken.isCancelled || job.cancelled) {
      try {
        await subscription?.cancel();
      } catch (_) {
        // 订阅取消失败不阻塞清理。
      }
      try {
        await body.stream.drain<void>();
      } catch (_) {
        // drain 失败不阻塞清理。
      }
      try {
        await sink.flush();
      } catch (_) {
        // 刷盘失败不阻塞关闭。
      }
      try {
        await sink.close();
      } catch (_) {
        // 关闭失败不阻塞状态复位。
      }
      _emitJob(job, const DownloadTaskState(status: DownloadStatus.idle));
      return;
    }
    if (stallFired) {
      try {
        await subscription?.cancel();
      } catch (_) {
        // 订阅取消失败不阻塞清理。
      }
      try {
        await body.stream.drain<void>();
      } catch (_) {
        // drain 失败不阻塞清理。
      }
      try {
        await sink.flush();
      } catch (_) {
        // 刷盘失败不阻塞关闭。
      }
      try {
        await sink.close();
      } catch (_) {
        // 关闭失败不阻塞状态上报。
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载超时，请重试',
        ),
      );
      return;
    }
    if (streamError != null) {
      try {
        await subscription?.cancel();
      } catch (_) {
        // 订阅取消失败不阻塞清理。
      }
      try {
        await sink.flush();
      } catch (_) {
        // 刷盘失败不阻塞关闭。
      }
      try {
        await sink.close();
      } catch (_) {
        // 关闭失败不阻塞状态上报。
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }

    report(force: true);
    if (total > 0 && received != total) {
      try {
        await sink.flush();
      } catch (_) {
        // 刷盘失败不阻塞关闭。
      }
      try {
        await sink.close();
      } catch (_) {
        // 关闭失败不阻塞状态上报。
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载不完整',
        ),
      );
      return;
    }
    try {
      await sink.flush();
    } catch (_) {
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      try {
        await sink.close();
      } catch (_) {
        // 关闭失败不掩盖刷盘失败。
      }
      return;
    }
    try {
      await sink.close();
    } catch (_) {
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    // 进入提交临界区前最后复核取消、归属与 disposed：未提交的取消回 idle 并保留 .part。
    if (_stopIfInvalid(job)) {
      return;
    }
    // 提交临界区：此后取消请求等待提交结束，以实际结果为准（delete 必须等它结束再删）。
    job.committing = true;
    try {
      final target = File(targetPath);
      if (await target.exists()) {
        await target.delete();
      }
      await File(partPath).rename(targetPath);
    } catch (_) {
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    final record = DownloadRecord(
      serverUrl: job.serverUrl,
      animeId: job.episode.animeId,
      episodeId: job.episode.id,
      epNumber: job.episode.epNumber,
      animeTitle: job.animeTitle,
      fileName: targetPath.split('/').last,
      fileSize: received,
      completedAt: DateTime.now().toIso8601String(),
    );
    try {
      await _store.upsert(record);
    } catch (_) {
      // 索引写入失败：尽力删除刚 rename 成功的正式文件，避免即刻产生孤儿视频。
      try {
        final target = File(targetPath);
        if (await target.exists()) {
          await target.delete();
        }
      } catch (_) {
        // 删除失败留给下次 restoreIndex 的孤儿清理。
      }
      _emitJob(
        job,
        const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        ),
      );
      return;
    }
    _completed[key] = record;
    _partOwners.remove(key);
    _emitJob(
      job,
      DownloadTaskState(
        status: DownloadStatus.completed,
        receivedBytes: received,
        totalBytes: total > 0 ? total : received,
      ),
    );
  }

  DownloadTaskState _envelopeFailure(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) {
        return const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '下载失败，请重试',
        );
      }
      final map = Map<String, dynamic>.from(decoded);
      final code = (map['code'] as num?)?.toInt() ?? 9999;
      final message = map['message']?.toString() ?? '下载失败，请重试';
      if (code == 2001) {
        return const DownloadTaskState(
          status: DownloadStatus.failed,
          errorMessage: '登录状态已失效',
        );
      }
      return DownloadTaskState(
        status: DownloadStatus.failed,
        errorMessage: message,
      );
    } catch (_) {
      return const DownloadTaskState(
        status: DownloadStatus.failed,
        errorMessage: '下载失败，请重试',
      );
    }
  }

  Future<String> _readBody(ResponseBody body) async {
    try {
      final bytes = await body.stream.fold<List<int>>(
        <int>[],
        (previous, chunk) => previous..addAll(chunk),
      );
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  Future<void> _drainBody(ResponseBody body) async {
    try {
      await body.stream.drain<void>();
    } catch (_) {
      // drain 失败不阻塞后续处理。
    }
  }

  Future<String> _resolveRoot() async {
    final root = await _ref.read(downloadsRootProvider.future);
    _cachedRoot = root;
    _store._root = root;
    return root;
  }

  SessionStamp? _currentStamp() {
    if (_disposed) return null;
    try {
      return _ref.read(authProvider).stamp;
    } catch (_) {
      return null;
    }
  }

  /// 原身份仍是当前会话且当前客户端仍持有同一地址与票据（契约 4.8/4.10）。
  /// disposed 后不再访问 Ref。
  bool _owns(_DownloadJob job) {
    final owner = job.owner;
    if (_disposed || owner == null) return false;
    try {
      return ownsSession(_ref.read(authProvider), owner) &&
          _ref.read(apiClientProvider).matchesSession(owner);
    } catch (_) {
      return false;
    }
  }

  /// 每个 await 后复核：disposed、已取消或归属失效即停止。归属失效视同取消（回 idle，
  /// 保留 .part 供 cancelForeign 按会话清理）。返回 true 表示调用方应立即返回。
  bool _stopIfInvalid(_DownloadJob job) {
    if (_disposed) return true;
    if (!job.cancelled && _owns(job)) return false;
    job.cancelled = true;
    _emitJob(job, const DownloadTaskState(status: DownloadStatus.idle));
    return true;
  }

  /// 401 / 业务 2001：仅原身份仍是当前会话时才触发登录失效。
  void _expireIfCurrent(_DownloadJob job) {
    if (!_owns(job)) return;
    try {
      _ref.read(authProvider.notifier).onUnauthorized();
    } catch (_) {
      // 失效通知失败不影响下载状态。
    }
  }

  static bool _isUnauthorizedEnvelope(String body) {
    try {
      final decoded = jsonDecode(body);
      return decoded is Map &&
          decoded['code'] is num &&
          (decoded['code'] as num).toInt() == 2001;
    } catch (_) {
      return false;
    }
  }

  void _markCancelled(_DownloadJob job, String reason) {
    job.cancelled = true;
    try {
      job.cancelToken.cancel(reason);
    } catch (_) {
      // 取消信令失败则等待作业在下一个检查点自行结束。
    }
  }

  void _completeDone(_DownloadJob job) {
    if (!job.done.isCompleted) {
      job.done.complete();
    }
  }

  /// 取消后关闭未读取的响应流（不读完剩余数据）。
  Future<void> _closeBody(ResponseBody body) async {
    try {
      await body.stream.listen(null, cancelOnError: true).cancel();
    } catch (_) {
      // 关闭失败不阻塞取消。
    }
  }

  /// 仅同键当前有效作业可推送状态；被清除的旧作业迟到的状态一律丢弃。
  void _emitJob(_DownloadJob job, DownloadTaskState state) {
    if (!identical(_live[job.key], job)) return;
    job.state = state;
    _emit(job.key, state);
  }

  void _emit(DownloadKey key, DownloadTaskState state) {
    if (_disposed) return;
    try {
      onStateChanged?.call(key, state);
    } catch (_) {
      // 回调异常不中断下载流程。
    }
  }
}
