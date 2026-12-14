/// 不可变会话快照（契约 4.8 C8）：异步请求、下载、进度发件箱据此核对归属。
/// serverUrl 为 ApiClient.normalizeServerUrl 结果（无尾斜杠），userId>0，token 非空，
/// generation≥0。仅存内存；toString 不输出 token。
final class SessionStamp {
  const SessionStamp({
    required this.serverUrl,
    required this.userId,
    required this.token,
    required this.generation,
  });

  final String serverUrl;
  final int userId;
  final String token;
  final int generation;

  @override
  bool operator ==(Object other) {
    return other is SessionStamp &&
        other.serverUrl == serverUrl &&
        other.userId == userId &&
        other.token == token &&
        other.generation == generation;
  }

  @override
  int get hashCode => Object.hash(serverUrl, userId, token, generation);

  @override
  String toString() =>
      'SessionStamp(serverUrl: $serverUrl, userId: $userId, generation: $generation)';
}
