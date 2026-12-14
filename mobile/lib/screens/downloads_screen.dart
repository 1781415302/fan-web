import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../models/download.dart';
import '../providers/auth_provider.dart';
import '../providers/download_provider.dart';
import '../providers/player_provider.dart';
import '../theme/app_theme.dart';
import '../widgets/state_widgets.dart';

/// 下载管理页（契约 4.10 C10）：按当前服务器列出下载任务与已完成索引，完成项直接进入 watch。
///
/// 只读本地下载目录（DownloadNotifier），不调用任何在线详情 API；离线冷启也可用。
class DownloadsScreen extends ConsumerStatefulWidget {
  const DownloadsScreen({super.key});

  @override
  ConsumerState<DownloadsScreen> createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends ConsumerState<DownloadsScreen> {
  // 当前绑定的 notifier 与其恢复 Future：载入失败重试重建 provider 后换成新实例。
  DownloadNotifier? _notifier;
  bool _ready = false;
  Object? _readyError;

  void _bindNotifier(DownloadNotifier notifier) {
    if (identical(_notifier, notifier)) {
      return;
    }
    _notifier = notifier;
    _ready = false;
    _readyError = null;
    unawaited(_awaitReady(notifier));
  }

  // 等待同一个恢复 Future；页面 await 原 Future 显示其错误。
  Future<void> _awaitReady(DownloadNotifier notifier) async {
    Object? error;
    try {
      await notifier.ready;
    } catch (e) {
      error = e;
    }
    if (!mounted || !identical(_notifier, notifier)) {
      return;
    }
    setState(() {
      _ready = error == null;
      _readyError = error;
    });
  }

  /// 载入失败重试：重建 provider（新 build 重新注册恢复 Future，避免 late final 重赋值）。
  void _retryLoad() {
    ref.invalidate(downloadProvider);
    setState(() {
      _notifier = null;
      _bindNotifier(ref.read(downloadProvider.notifier));
    });
  }

  @override
  Widget build(BuildContext context) {
    // watch 状态后从 notifier 取不可变快照（契约 4.10）。
    ref.watch(downloadProvider);
    final serverUrl = ref.watch(
      authProvider.select((auth) => auth.serverUrl),
    );
    final notifier = ref.read(downloadProvider.notifier);
    _bindNotifier(notifier);

    final Widget body;
    if (_readyError != null) {
      body = ErrorStateView(message: '下载目录载入失败，请重试', onRetry: _retryLoad);
    } else if (!_ready) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      final entries = serverUrl == null || serverUrl.isEmpty
          ? const <DownloadEntry>[]
          : notifier.entriesFor(serverUrl);
      body = entries.isEmpty
          ? const EmptyStateView(
              message: '还没有下载的剧集',
              icon: Icons.download_outlined,
            )
          : _buildList(entries);
    }

    return Scaffold(
      appBar: AppBar(title: const Text('我的下载')),
      body: body,
    );
  }

  Widget _buildList(List<DownloadEntry> entries) {
    // entriesFor 已按番剧 ID、集号、行 ID 升序；按 animeId 分组并保持原序。
    final groups = <int, List<DownloadEntry>>{};
    var completedCount = 0;
    var completedBytes = 0;
    for (final entry in entries) {
      groups.putIfAbsent(entry.episode.animeId, () => []).add(entry);
      if (entry.task.status == DownloadStatus.completed) {
        // 容量只合计已完成项。
        completedCount++;
        completedBytes += entry.record?.fileSize ?? entry.task.totalBytes;
      }
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        Text(
          '已下载 $completedCount 集，共 ${_formatBytes(completedBytes)}',
          key: const Key('downloads-total'),
          style: TextStyle(
            color: AppTheme.foreground.withValues(alpha: 0.72),
            fontSize: 13,
          ),
        ),
        for (final group in groups.values) ...[
          const SizedBox(height: 20),
          Text(
            _displayTitle(group.first.animeTitle),
            style: const TextStyle(
              color: AppTheme.foreground,
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          for (final entry in group) _buildEntry(entry),
        ],
      ],
    );
  }

  Widget _buildEntry(DownloadEntry entry) {
    final task = entry.task;
    final episodeId = entry.key.episodeId;
    final isCompleted = task.status == DownloadStatus.completed;
    final isFailed = task.status == DownloadStatus.failed;
    return Card(
      key: Key('download-entry-$episodeId'),
      color: AppTheme.muted,
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        onTap: isCompleted ? () => unawaited(_play(entry)) : null,
        title: Text('第${entry.episode.epNumber}话'),
        subtitle: Text(
          _statusText(task),
          style: TextStyle(
            color: isFailed
                ? AppTheme.destructive
                : AppTheme.foreground.withValues(alpha: 0.65),
            fontSize: 13,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (task.status == DownloadStatus.queued ||
                task.status == DownloadStatus.downloading)
              IconButton(
                key: Key('download-cancel-$episodeId'),
                tooltip: '取消下载',
                onPressed: () => unawaited(_cancel(entry)),
                icon: const Icon(Icons.close),
              ),
            if (isFailed)
              IconButton(
                key: Key('download-retry-$episodeId'),
                tooltip: '重试下载',
                onPressed: () => unawaited(_retry(entry)),
                icon: const Icon(Icons.refresh),
              ),
            if (isCompleted || isFailed)
              IconButton(
                key: Key('download-delete-$episodeId'),
                tooltip: '删除下载',
                onPressed: () => unawaited(_confirmDelete(entry)),
                icon: const Icon(Icons.delete_outline),
              ),
          ],
        ),
      ),
    );
  }

  static String _statusText(DownloadTaskState task) {
    switch (task.status) {
      case DownloadStatus.queued:
        return '等待下载';
      case DownloadStatus.downloading:
        // 总量未知时只显示实际已收字节。
        final received = _formatBytes(task.receivedBytes);
        return task.totalBytes > 0
            ? '下载中 $received / ${_formatBytes(task.totalBytes)}'
            : '下载中 $received';
      case DownloadStatus.completed:
        final size = task.totalBytes > 0 ? task.totalBytes : task.receivedBytes;
        return '已下载 · ${_formatBytes(size)}';
      case DownloadStatus.failed:
        final message = task.errorMessage?.trim();
        return message == null || message.isEmpty
            ? '下载失败'
            : '下载失败：$message';
      case DownloadStatus.idle:
        return '';
    }
  }

  /// 完成项点击：先查文件，再以 localOnly 进入 watch；缺文件移除失效记录并提示重新下载。
  Future<void> _play(DownloadEntry entry) async {
    final key = entry.key;
    final notifier = ref.read(downloadProvider.notifier);
    final path = notifier.localFilePath(key.serverUrl, key.episodeId);
    if (path == null) {
      String message;
      try {
        await notifier.delete(key.serverUrl, key.episodeId);
        message = '本地文件不存在，已移除记录，请重新下载';
      } catch (_) {
        message = '本地文件不存在，移除记录失败，请重试';
      }
      _showMessage(message);
      return;
    }
    if (!mounted) {
      return;
    }
    await context.pushNamed(
      'watch',
      pathParameters: {
        'id': '${entry.episode.animeId}',
        'epId': '${entry.episode.id}',
      },
      extra: PlayerLaunchInfo(
        animeTitle: _displayTitle(entry.animeTitle),
        episodeNumber: entry.episode.epNumber,
        localOnly: true,
      ),
    );
  }

  Future<void> _cancel(DownloadEntry entry) async {
    try {
      await ref
          .read(downloadProvider.notifier)
          .cancel(entry.key.serverUrl, entry.key.episodeId);
    } catch (_) {
      _showMessage('取消失败，请重试');
    }
  }

  Future<void> _retry(DownloadEntry entry) async {
    try {
      await ref.read(downloadProvider.notifier).retry(entry.key);
    } catch (_) {
      _showMessage('重试失败，请稍后再试');
    }
  }

  Future<void> _confirmDelete(DownloadEntry entry) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('删除下载'),
          content: Text('确定删除第${entry.episode.epNumber}话的已下载文件吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('删除'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    try {
      await ref
          .read(downloadProvider.notifier)
          .delete(entry.key.serverUrl, entry.key.episodeId);
    } catch (_) {
      // 删除失败不谎报成功：显示可重试错误。
      _showMessage('删除失败，请重试');
    }
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  static String _displayTitle(String title) {
    final trimmed = title.trim();
    return trimmed.isEmpty ? '未命名番剧' : trimmed;
  }
}

/// 字节数的可读格式（B/KB/MB/GB，保留一位小数）。
String _formatBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(1)} ${units[unit]}';
}
