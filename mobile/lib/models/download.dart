import 'dart:convert';

import 'anime.dart';

enum DownloadStatus { idle, queued, downloading, completed, failed }

/// 身份键：服务器 + 集数（文件内容与用户无关，故意不含 userId）。
/// serverUrl 必须是规范化后的非空字符串（调用方负责解析）。
class DownloadKey {
  const DownloadKey(this.serverUrl, this.episodeId);

  final String serverUrl;
  final int episodeId;

  @override
  bool operator ==(Object other) {
    return other is DownloadKey &&
        other.serverUrl == serverUrl &&
        other.episodeId == episodeId;
  }

  @override
  int get hashCode => Object.hash(serverUrl, episodeId);

  @override
  String toString() => 'DownloadKey($serverUrl, $episodeId)';
}

/// UI 状态（仅存内存，由 Notifier 维护）。idle = 无任务无记录。
class DownloadTaskState {
  const DownloadTaskState({
    required this.status,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.errorMessage,
  });

  final DownloadStatus status;
  // downloading 时已收总字节（含 .part 已有偏移）。
  final int receivedBytes;
  // 文件总字节；0 = 未知（响应未给出总长）。
  final int totalBytes;
  final String? errorMessage;
}

/// 下载任务的内存描述（契约 4.10）：供下载页与播放器消费；record 只在 completed 存在。
/// 仅存内存，索引格式保持 v1。
final class DownloadEntry {
  const DownloadEntry({
    required this.key,
    required this.animeTitle,
    required this.episode,
    required this.task,
    this.record,
  });

  final DownloadKey key;
  final String animeTitle;
  final Episode episode;
  final DownloadTaskState task;
  final DownloadRecord? record;
}

/// 已完成下载的持久化记录（index.json 的 records 数组元素）。
class DownloadRecord {
  const DownloadRecord({
    required this.serverUrl,
    required this.animeId,
    required this.episodeId,
    required this.epNumber,
    required this.animeTitle,
    required this.fileName,
    required this.fileSize,
    required this.completedAt,
  });

  final String serverUrl;
  final int animeId;
  final int episodeId;
  final int epNumber;
  final String animeTitle;
  // 落盘文件名，形如 "9_23.mp4"。
  final String fileName;
  // 实际字节数。
  final int fileSize;
  // ISO8601。
  final String completedAt;

  Map<String, dynamic> toJson() => {
    'server_url': serverUrl,
    'anime_id': animeId,
    'episode_id': episodeId,
    'ep_number': epNumber,
    'anime_title': animeTitle,
    'file_name': fileName,
    'file_size': fileSize,
    'completed_at': completedAt,
  };

  factory DownloadRecord.fromJson(Map<String, dynamic> json) {
    return DownloadRecord(
      serverUrl: json['server_url']?.toString() ?? '',
      animeId: (json['anime_id'] as num?)?.toInt() ?? 0,
      episodeId: (json['episode_id'] as num?)?.toInt() ?? 0,
      epNumber: (json['ep_number'] as num?)?.toInt() ?? 0,
      animeTitle: json['anime_title']?.toString() ?? '',
      fileName: json['file_name']?.toString() ?? '',
      fileSize: (json['file_size'] as num?)?.toInt() ?? 0,
      completedAt: json['completed_at']?.toString() ?? '',
    );
  }
}

/// index.json 编解码：{"version":1,"records":[<DownloadRecord.toJson>...]}
class DownloadIndexCodec {
  static const int version = 1;

  /// 不可信标记键：仅在索引曾不可信后写出（`"untrusted": true`），合法索引不含此键。
  static const String untrustedKey = 'untrusted';

  static String encode(List<DownloadRecord> records, {bool untrusted = false}) {
    return jsonEncode({
      'version': version,
      'records': [for (final r in records) r.toJson()],
      if (untrusted) untrustedKey: true,
    });
  }

  // 损坏输入返回空列表（与 outbox 容错一致）。
  static List<DownloadRecord> decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const [];
      final list = decoded['records'];
      if (list is! List) return const [];
      final out = <DownloadRecord>[];
      for (final item in list) {
        try {
          if (item is Map<String, dynamic>) {
            out.add(DownloadRecord.fromJson(item));
          } else if (item is Map) {
            out.add(
              DownloadRecord.fromJson(Map<String, dynamic>.from(item)),
            );
          }
        } catch (_) {
          // 单条损坏跳过，不影响其余记录。
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }
}
