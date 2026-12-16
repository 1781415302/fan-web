import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/media_api.dart';
import '../models/session_stamp.dart';
import '../providers/anime_provider.dart';
import '../providers/auth_provider.dart';

/// 下一集媒体票据预读（契约 4.11 C11）：单槽内存缓存，键为 stamp + episodeId。
///
/// 不随单集播放器 autoDispose 释放，切到目标集时仍可命中；票据只在内存，
/// 不写日志、索引或 SharedPreferences。
final mediaPrefetchProvider = Provider<MediaPrefetch>((ref) {
  return MediaPrefetch(ref);
});

/// 预读票据可存入槽位的最短剩余有效期。
const _minRemainingValidity = Duration(minutes: 5);

/// 预读票据在槽位中的最长停留时间。
const _maxCacheAge = Duration(minutes: 5);

/// 单槽缓存：一次只保留一个下一集票据（含在途预读）。
class MediaPrefetch {
  MediaPrefetch(this._ref);

  final Ref _ref;

  _PrefetchSlot? _slot;

  /// 静默预取 episodeId 的媒体票据；失败清槽不重试。
  void warm(SessionStamp owner, int episodeId) {
    if (episodeId <= 0 || !_owns(owner)) {
      return;
    }
    final current = _slot;
    if (current != null &&
        current.owner == owner &&
        current.episodeId == episodeId &&
        (current.result == null || _isFresh(current))) {
      // 同键已在途或仍有效：不重复取票。
      return;
    }
    final Future<MediaTokenResult> future;
    try {
      future = _ref.read(mediaApiProvider).fetchMediaToken(episodeId);
    } catch (_) {
      _slot = null;
      return;
    }
    final slot = _PrefetchSlot(
      owner: owner,
      episodeId: episodeId,
      future: future,
    );
    _slot = slot;
    // 立即挂错误处理：预读失败静默清槽，不重试。
    unawaited(
      future.then<void>(
        (result) {
          if (!identical(_slot, slot)) {
            return;
          }
          final now = DateTime.now();
          if (!_isStorable(result, now)) {
            // 无有效到期时间或剩余不足 5 分钟：不存。
            _slot = null;
            return;
          }
          slot.result = result;
          slot.fetchedAt = now;
        },
        onError: (Object _, StackTrace _) {
          if (identical(_slot, slot)) {
            _slot = null;
          }
        },
      ),
    );
  }

  /// 命中则消费一次，否则回源一次；透传 MediaTokenUnsupported/API 异常，失效抛 StateError。
  Future<MediaTokenResult> take(SessionStamp owner, int episodeId) async {
    if (!_owns(owner)) {
      throw StateError('会话已切换，放弃取票');
    }
    final slot = _slot;
    // 无论命中与否，槽位都只消费一次；非目标集即清空。
    _slot = null;
    if (slot != null && slot.owner == owner && slot.episodeId == episodeId) {
      final cached = slot.result;
      if (cached != null) {
        if (_isFresh(slot)) {
          return cached;
        }
      } else {
        // 复用同键在途预读（刚取得的票据与立即回源等价）；仅复用失败时重新回源一次。
        MediaTokenResult? reused;
        try {
          reused = await slot.future;
        } catch (_) {
          reused = null;
        }
        if (!_owns(owner)) {
          throw StateError('会话已切换，放弃取票');
        }
        if (reused != null) {
          return reused;
        }
      }
    }
    final result = await _ref.read(mediaApiProvider).fetchMediaToken(episodeId);
    if (!_owns(owner)) {
      throw StateError('会话已切换，放弃取票');
    }
    return result;
  }

  /// 清空缓存并作废在途预读。
  void clear() {
    _slot = null;
  }

  /// owner 仍拥有当前会话：AuthState 逐项一致且 ApiClient 地址与票据一致。
  bool _owns(SessionStamp owner) {
    if (!_ref.mounted) {
      return false;
    }
    try {
      return ownsSession(_ref.read(authProvider), owner) &&
          _ref.read(apiClientProvider).matchesSession(owner);
    } catch (_) {
      return false;
    }
  }

  static bool _isFresh(_PrefetchSlot slot) {
    final result = slot.result;
    final fetchedAt = slot.fetchedAt;
    if (result == null || fetchedAt == null) {
      return false;
    }
    final now = DateTime.now();
    return now.difference(fetchedAt) <= _maxCacheAge &&
        _isStorable(result, now);
  }

  /// 有效期剩余须大于 5 分钟；无有效到期时间不存。
  static bool _isStorable(MediaTokenResult result, DateTime now) {
    final raw = result.expiresAt.trim();
    if (result.token.isEmpty || raw.isEmpty) {
      return false;
    }
    final expiresAt = DateTime.tryParse(raw);
    if (expiresAt == null) {
      return false;
    }
    return expiresAt.difference(now) > _minRemainingValidity;
  }
}

class _PrefetchSlot {
  _PrefetchSlot({
    required this.owner,
    required this.episodeId,
    required this.future,
  });

  final SessionStamp owner;
  final int episodeId;
  final Future<MediaTokenResult> future;
  MediaTokenResult? result;
  DateTime? fetchedAt;
}
