import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

const _githubOwner = '1781415302';
const _githubRepo = 'fan-web';
const _githubApi =
    'https://api.github.com/repos/$_githubOwner/$_githubRepo/releases/latest';

class UpdateCheckResult {
  const UpdateCheckResult({
    required this.hasUpdate,
    required this.currentVersion,
    required this.latestVersion,
    required this.releaseNotes,
    this.downloadUrl,
    this.downloadSize,
    this.sha256sumsUrl,
  });

  final bool hasUpdate;
  final String currentVersion;
  final String latestVersion;
  final String releaseNotes;
  final String? downloadUrl;
  final int? downloadSize;
  final String? sha256sumsUrl;
}


/// 判断 Release 资产名是否为校验和文件。
/// 大小写不敏感，精确等于 'sha256sums.txt' 或 'sha256sums'。
/// 与 backend/services/updater.go findSHA256Asset 同口径。
bool isSha256SumsAssetName(String assetName) {
  final n = assetName.toLowerCase();
  return n == 'sha256sums.txt' || n == 'sha256sums';
}

bool isNewerVersion(String current, String latest) {
  List<int> normalize(String v) {
    v = v.trim();
    if (v.startsWith('v') || v.startsWith('V')) v = v.substring(1);
    if (v.isEmpty || v == 'dev') return [0, 0, 0];
    v = v.split('-').first.split('+').first;
    return v.split('.').map((p) {
      final n = int.tryParse(p.trim());
      return n ?? 0;
    }).toList();
  }

  final c = normalize(current);
  final l = normalize(latest);
  final maxLen = c.length > l.length ? c.length : l.length;
  for (var i = 0; i < maxLen; i++) {
    final cv = i < c.length ? c[i] : 0;
    final lv = i < l.length ? l[i] : 0;
    if (lv > cv) return true;
    if (lv < cv) return false;
  }
  return false;
}

/// 从 GitHub Releases 列表元素中选出本端（Android APK）最高正式版（契约 4.5）；坏结构抛 FormatException。
/// FW_STAGE0：契约骨架，尚未实现，由 FJ1 接管。
UpdateCheckResult selectAppRelease(
  String currentVersion,
  List<Object?> releases,
) {
  throw UnimplementedError('FW_STAGE0: selectAppRelease 尚未实现');
}

/// 用注入的 dio 分页读取 Releases 列表并选择本端版本（契约 4.5）；借用 dio，不关闭。
/// FW_STAGE0：契约骨架，尚未实现，由 FJ1 接管。
Future<UpdateCheckResult> fetchAppReleases(String currentVersion, Dio dio) {
  throw UnimplementedError('FW_STAGE0: fetchAppReleases 尚未实现');
}

Future<UpdateCheckResult> checkAppUpdate(String currentVersion) async {
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    // 服务器（或中间网络）连接建立后不返回响应时避免请求无限挂起，
    // 与项目其他 HTTP 入口（ApiClient、checkHealth）的超时口径一致。
    receiveTimeout: const Duration(seconds: 10),
  ));
  try {
    final resp = await dio.get<dynamic>(
      _githubApi,
      options: Options(headers: {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'fan-web-app',
      }),
    );
  final data = resp.data as Map<String, dynamic>;
  final tagName = (data['tag_name'] as String?) ?? '';
  final body = (data['body'] as String?) ?? '';
  if (tagName.isEmpty) throw const FormatException('更新信息异常');
  final hasNewerTag = isNewerVersion(currentVersion, tagName);
  String? downloadUrl;
  int? downloadSize;
  String? sha256sumsUrl;
  if (hasNewerTag) {
    final assets = (data['assets'] as List?) ?? [];
    for (final item in assets) {
      if (item is! Map) continue;
      final name = (item['name'] as String?) ?? '';
      // 查找发布附带的校验和文件（对齐服务器端 findSHA256Asset 的匹配口径）。
      if (sha256sumsUrl == null && isSha256SumsAssetName(name)) {
        sha256sumsUrl = item['browser_download_url'] as String?;
      }
      if (name.startsWith('fan-web-app-') && name.endsWith('.apk')) {
        downloadUrl = item['browser_download_url'] as String?;
        final size = item['size'];
        if (size is int) downloadSize = size;
        if (size is num) downloadSize = size.toInt();
      }
    }
  }
  // 服务器端与移动端共用同一个 Release 版本号。
  // 仅当本次发布附带 APK 时才视为移动端“有更新”，
  // 纯服务器端发布不会在 App 内弹出更新提示。
  final hasUpdate = hasNewerTag && downloadUrl != null;
  return UpdateCheckResult(
    hasUpdate: hasUpdate,
    currentVersion: currentVersion,
    latestVersion: tagName,
    releaseNotes: body,
    downloadUrl: downloadUrl,
    downloadSize: downloadSize,
    sha256sumsUrl: sha256sumsUrl,
  );
  } finally {
    // 一次性请求结束后关闭 Dio，避免连接/定时器资源泄漏积累。
    dio.close();
  }
}

/// 发布缺少 SHA256SUMS 时在下载前抛出，阻止 fail-open 安装。
class ApkIntegrityException implements Exception {
  const ApkIntegrityException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 下载成功但系统安装器启动失败时抛出。
/// 携带已下载 APK 的路径，UI 可用它提供“直接打开安装包、不再重新下载”的重试路径。
class ApkInstallException implements Exception {
  const ApkInstallException(this.message, this.filePath);

  final String message;
  final String filePath;

  @override
  String toString() => message;
}

Future<String> downloadAndInstallApk(
  String url, {
  int? expectedSize,
  String? sha256sumsUrl,
  void Function(int received, int total)? onProgress,
  CancelToken? cancelToken,
}) async {
  if (sha256sumsUrl == null || sha256sumsUrl.isEmpty) {
    throw const ApkIntegrityException('发布缺少 SHA256SUMS.txt,已取消更新');
  }
  final dir = await getTemporaryDirectory();
  final filePath = '${dir.path}/fan-web-update.apk';
  // 大文件下载设置整体超时，避免慢网或卡死连接下更新界面永久挂起且无法取消。
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 30),
    receiveTimeout: const Duration(seconds: 60),
  ));
  try {
    await dio.download(
      url,
      filePath,
      options: Options(headers: {'User-Agent': 'fan-web-app'}),
      onReceiveProgress: onProgress,
      cancelToken: cancelToken,
      deleteOnError: true,
    );
  } finally {
    // 一次性下载请求结束后关闭 Dio，避免连接/定时器资源泄漏积累。
    dio.close();
  }
  final file = File(filePath);
  if (!await file.exists()) throw const FileSystemException('下载文件不存在');
  // 交给系统安装器前先做完整性校验（GitHub 声明的 size + SHA256SUMS.txt），
  // 与服务器端自更新（backend/services/updater.go PerformUpdate）口径对齐。
  await _verifyDownloadIntegrity(file, url, expectedSize, sha256sumsUrl);
  final result = await OpenFilex.open(filePath);
  if (result.type != ResultType.done) {
    throw ApkInstallException(result.message, filePath);
  }
  return filePath;
}

/// 直接打开已下载的安装包（不重新下载），供安装器启动失败后重试。
Future<void> openDownloadedApk(String filePath) async {
  final file = File(filePath);
  if (!await file.exists()) {
    throw const FileSystemException('安装包文件不存在，请重新下载');
  }
  final result = await OpenFilex.open(filePath);
  if (result.type != ResultType.done) {
    throw ApkInstallException(result.message, filePath);
  }
}

/// 校验下载文件的完整性：
/// 1. 若 GitHub 声明了 size，比对文件大小，不符视为下载损坏；
/// 2. 用发布附带的 SHA256SUMS.txt 比对本 APK 的 sha256（调用方已保证 URL 非空）。
/// 校验失败时删除已下载文件并抛异常，由调用方提示重新下载。
Future<void> _verifyDownloadIntegrity(
  File file,
  String url,
  int? expectedSize,
  String sha256sumsUrl,
) async {
  var failReason = '';
  if (expectedSize != null && expectedSize > 0) {
    final actualSize = await file.length();
    if (actualSize != expectedSize) {
      failReason =
          '文件大小不匹配（GitHub 声明 $expectedSize 字节，实际 $actualSize 字节）';
    }
  }
  if (failReason.isEmpty) {
    String? expectedHash;
    try {
      expectedHash = await _lookupApkSha256(sha256sumsUrl, url);
    } catch (_) {
      failReason = '无法获取 SHA256SUMS.txt';
    }
    if (failReason.isEmpty) {
      if (expectedHash == null || expectedHash.isEmpty) {
        failReason = 'SHA256SUMS.txt 未包含本 APK 记录';
      } else {
        final digest = await sha256.bind(file.openRead()).first;
        if (digest.toString() != expectedHash.toLowerCase()) {
          failReason = 'SHA256 校验失败';
        }
      }
    }
  }
  if (failReason.isNotEmpty) {
    try {
      await file.delete();
    } catch (_) {
      // 删除失败不掩盖校验失败本身。
    }
    throw Exception('安装包校验失败（$failReason），已删除，请重新下载');
  }
}

/// 从 SHA256SUMS.txt 中查找本 APK 资产对应的 sha256。
Future<String?> _lookupApkSha256(String sha256sumsUrl, String downloadUrl) async {
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 10),
  ));
  try {
    final resp = await dio.get<String>(
      sha256sumsUrl,
      options: Options(
        headers: {'User-Agent': 'fan-web-app'},
        // 校验和文件是纯文本，需按 plain 读取，避免 JSON 解析失败。
        responseType: ResponseType.plain,
      ),
    );
    final assetName = downloadUrl.split('/').last;
    final content = resp.data ?? '';
    if (assetName.isEmpty || content.isEmpty) return null;
    for (final line in content.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      var entryName = parts.sublist(1).join(' ');
      // 兼容 sha256sum -b 二进制模式产生的 `*` 前缀（与 backend updater.go 对齐）。
      if (entryName.startsWith('*')) entryName = entryName.substring(1);
      if (entryName == assetName || entryName.endsWith('/$assetName')) {
        return parts[0];
      }
    }
    return null;
  } finally {
    // 一次性请求结束后关闭 Dio，避免连接/定时器资源泄漏积累。
    dio.close();
  }
}
