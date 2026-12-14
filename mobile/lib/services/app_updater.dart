import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

const _githubOwner = '1781415302';
const _githubRepo = 'fan-web';
const _githubApi =
    'https://api.github.com/repos/$_githubOwner/$_githubRepo/releases';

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

/// 移动端发布产物的精确文件名：`fan-web-app-<完整tag>.apk`（契约 4.5 / 5.9）。
String _appAssetName(String tag) => 'fan-web-app-$tag.apk';

/// 标准正式版 tag：vX.Y.Z，每段十进制、0 或非 0 开头，且 ≤ 2147483647（5.9 第 2 条）。
final RegExp _releaseTagPattern = RegExp(
  r'^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$',
);
const int _maxTagSegment = 2147483647;

/// 解析标准 tag 为三段数值；非标准返回 null。
List<int>? _parseReleaseTag(String tag) {
  final m = _releaseTagPattern.firstMatch(tag);
  if (m == null) return null;
  final parts = <int>[];
  for (var g = 1; g <= 3; g++) {
    final s = m.group(g)!;
    // 位数超过上限位数必然越界，避免 int.parse 处理超长串。
    if (s.length > 10) return null;
    final n = int.parse(s);
    if (n > _maxTagSegment) return null;
    parts.add(n);
  }
  return parts;
}

int _compareTagParts(List<int> a, List<int> b) {
  for (var k = 0; k < 3; k++) {
    if (a[k] != b[k]) return a[k].compareTo(b[k]);
  }
  return 0;
}

class _ReleaseAsset {
  const _ReleaseAsset(this.name, this.url, this.size);

  final String name;
  final String url;
  final int size;
}

class _ParsedRelease {
  const _ParsedRelease(
    this.tagName,
    this.draft,
    this.prerelease,
    this.body,
    this.assets,
  );

  final String tagName;
  final bool draft;
  final bool prerelease;
  final String? body;
  final List<_ReleaseAsset> assets;

  /// 跨页同 tag 去重时比较内容是否完全一致。
  bool sameContentAs(_ParsedRelease o) {
    if (tagName != o.tagName ||
        draft != o.draft ||
        prerelease != o.prerelease ||
        body != o.body ||
        assets.length != o.assets.length) {
      return false;
    }
    for (var k = 0; k < assets.length; k++) {
      final a = assets[k];
      final b = o.assets[k];
      if (a.name != b.name || a.url != b.url || a.size != b.size) return false;
    }
    return true;
  }
}

/// 严格解析单个 GitHub Release 列表元素；任何字段缺失或类型不符都抛 FormatException。
_ParsedRelease _parseRelease(Object? raw) {
  if (raw is! Map) throw const FormatException('更新信息异常：Release 不是对象');
  final tag = raw['tag_name'];
  final draft = raw['draft'];
  final prerelease = raw['prerelease'];
  final body = raw['body'];
  final assetsRaw = raw['assets'];
  if (tag is! String ||
      draft is! bool ||
      prerelease is! bool ||
      (body != null && body is! String) ||
      assetsRaw is! List) {
    throw const FormatException('更新信息异常：Release 结构错误');
  }
  final assets = <_ReleaseAsset>[];
  for (final item in assetsRaw) {
    if (item is! Map) throw const FormatException('更新信息异常：附件不是对象');
    final name = item['name'];
    final url = item['browser_download_url'];
    final size = item['size'];
    if (name is! String || url is! String || size is! int) {
      throw const FormatException('更新信息异常：附件结构错误');
    }
    assets.add(_ReleaseAsset(name, url, size));
  }
  return _ParsedRelease(tag, draft, prerelease, body as String?, assets);
}

/// 从 GitHub Releases 列表元素中选出本端（Android APK）最高正式版（契约 4.5）；坏结构抛 FormatException。
///
/// 规则（5.9）：排除 draft/prerelease、非标准 vX.Y.Z 标签和缺 `fan-web-app-<tag>.apk` 的 Release，
/// 按三段数值取最高；较高 tag 只有服务端附件不会挡住较低的 APK 版本。
/// 选中 Release 的目标附件重复、下载地址为空或非 HTTPS 抛 FormatException，绝不降级到另一 Release；
/// 校验和只取同一条 Release（重复抛 FormatException，缺少时 sha256sumsUrl 为 null，由下载入口拒绝）。
/// 同 tag 重复且内容相同去重，不同则要求重新检查。
/// 无本端发布时返回 hasUpdate=false、latestVersion 与 releaseNotes 为空串、其余为 null。
UpdateCheckResult selectAppRelease(
  String currentVersion,
  List<Object?> releases,
) {
  // 先完整解析全部元素：结构错误整体失败，绝不使用部分结果。
  final parsed = releases.map(_parseRelease).toList();
  final byTag = <String, _ParsedRelease>{};
  final tagParts = <String, List<int>>{};
  for (final r in parsed) {
    if (r.draft || r.prerelease) continue;
    final parts = _parseReleaseTag(r.tagName);
    if (parts == null) continue;
    final seen = byTag[r.tagName];
    if (seen != null) {
      if (!seen.sameContentAs(r)) {
        throw const FormatException('同一版本的 Release 信息不一致，请重新检查更新');
      }
      continue;
    }
    byTag[r.tagName] = r;
    tagParts[r.tagName] = parts;
  }

  _ParsedRelease? best;
  List<int>? bestParts;
  for (final r in byTag.values) {
    final target = _appAssetName(r.tagName);
    if (!r.assets.any((a) => a.name == target)) continue;
    final parts = tagParts[r.tagName]!;
    if (bestParts == null || _compareTagParts(parts, bestParts) > 0) {
      best = r;
      bestParts = parts;
    }
  }
  if (best == null) {
    return UpdateCheckResult(
      hasUpdate: false,
      currentVersion: currentVersion,
      latestVersion: '',
      releaseNotes: '',
    );
  }

  final bestTag = best.tagName;
  final target = _appAssetName(bestTag);
  final apks = best.assets.where((a) => a.name == target).toList();
  if (apks.length != 1) {
    throw FormatException('Release $bestTag 的安装包附件重复');
  }
  final apk = apks.single;
  final apkUri = Uri.tryParse(apk.url);
  if (apk.url.isEmpty ||
      apkUri == null ||
      apkUri.scheme != 'https' ||
      apkUri.host.isEmpty) {
    throw FormatException('Release $bestTag 的安装包下载地址无效');
  }
  // 查找同一条 Release 附带的校验和文件（对齐服务器端 findSHA256Asset 的匹配口径）。
  final sums = best.assets.where((a) => isSha256SumsAssetName(a.name)).toList();
  if (sums.length > 1) {
    throw FormatException('Release $bestTag 的校验和附件重复');
  }
  // 服务器端与移动端共用同一个 Release 版本号；当前版本比较沿用 isNewerVersion
  // （保留 dev、无 v 前缀和构建后缀规则）。已装同版或更新版本时不提示。
  return UpdateCheckResult(
    hasUpdate: isNewerVersion(currentVersion, bestTag),
    currentVersion: currentVersion,
    latestVersion: bestTag,
    releaseNotes: best.body ?? '',
    downloadUrl: apk.url,
    downloadSize: apk.size,
    sha256sumsUrl: sums.isEmpty ? null : sums.single.url,
  );
}

const int _releasesPerPage = 100;
const int _releasesMaxPages = 3;
// 移动端整个列表检查的总预算（5.9 第 1 条）。
const Duration _releasesBudget = Duration(seconds: 20);

String _releasesPageUrl(int page) =>
    '$_githubApi?per_page=$_releasesPerPage&page=$page';

bool _hasNextLink(Headers headers) {
  final links = headers['link'] ?? const <String>[];
  for (final value in links) {
    for (final part in value.split(',')) {
      if (RegExp(r'''rel\s*=\s*"?next"?''').hasMatch(part)) return true;
    }
  }
  return false;
}

/// 用注入的 dio 分页读取 Releases 列表并选择本端版本（契约 4.5）；借用 dio，不关闭。
///
/// 每页 100 条，短页停止，最多 3 页（最近 300 条）；整个操作 20s 总预算，超时取消请求。
/// 取消、403/429、非 2xx、非数组、结构错误均作为检查失败抛出，绝不使用部分结果。
/// 第三页满且 Link 仍有 next 时，有本端候选按窗口内最高版本处理；没有则抛
/// FormatException 报检查范围不足，避免误报已是最新。
Future<UpdateCheckResult> fetchAppReleases(
  String currentVersion,
  Dio dio,
) async {
  final cancelToken = CancelToken();
  final budget = Timer(_releasesBudget, () {
    cancelToken.cancel('检查更新超时');
  });
  try {
    final all = <Object?>[];
    var truncated = false;
    for (var page = 1; page <= _releasesMaxPages; page++) {
      final resp = await dio.get<String>(
        _releasesPageUrl(page),
        cancelToken: cancelToken,
        options: Options(
          headers: {
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'fan-web-app',
          },
          // 自行解码，非 JSON 由 jsonDecode 抛 FormatException。
          responseType: ResponseType.plain,
        ),
      );
      final status = resp.statusCode ?? 0;
      if (status < 200 || status >= 300) {
        throw DioException.badResponse(
          statusCode: status,
          requestOptions: resp.requestOptions,
          response: resp,
        );
      }
      final decoded = jsonDecode(resp.data ?? '');
      if (decoded is! List) {
        throw const FormatException('更新信息异常：Releases 列表不是数组');
      }
      all.addAll(decoded);
      if (decoded.length < _releasesPerPage) break;
      if (page == _releasesMaxPages) truncated = _hasNextLink(resp.headers);
    }
    final result = selectAppRelease(currentVersion, all);
    if (truncated && result.latestVersion.isEmpty) {
      throw const FormatException('最近 300 条 Release 中未找到 Android 正式版，检查范围不足');
    }
    return result;
  } finally {
    budget.cancel();
  }
}

Future<UpdateCheckResult> checkAppUpdate(String currentVersion) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      // 服务器（或中间网络）连接建立后不返回响应时避免请求无限挂起，
      // 与项目其他 HTTP 入口（ApiClient、checkHealth）的超时口径一致。
      receiveTimeout: const Duration(seconds: 10),
    ),
  );
  try {
    final result = await fetchAppReleases(currentVersion, dio);
    // 仅当存在附带 APK 的正式 Release 时才可能提示更新；
    // 完全没有本端发布时报错，避免既有 UI 误报“已是最新版本”。
    if (result.latestVersion.isEmpty) {
      throw const FormatException('未找到 Android 正式版');
    }
    return result;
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
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 60),
    ),
  );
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
      failReason = '文件大小不匹配（GitHub 声明 $expectedSize 字节，实际 $actualSize 字节）';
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
Future<String?> _lookupApkSha256(
  String sha256sumsUrl,
  String downloadUrl,
) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );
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
