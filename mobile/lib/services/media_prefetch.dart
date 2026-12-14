import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/media_api.dart';
import '../models/session_stamp.dart';

/// 下一集媒体票据预读（契约 4.11 C11）：单槽内存缓存，键为 stamp + episodeId。
final mediaPrefetchProvider = Provider<MediaPrefetch>((ref) {
  return MediaPrefetch(ref);
});

/// FW_STAGE0：契约骨架，方法尚未实现，由 FP3 接管；生产路径尚未接入。
class MediaPrefetch {
  MediaPrefetch(Ref ref);

  /// 静默预取 episodeId 的媒体票据；失败清槽不重试。
  void warm(SessionStamp owner, int episodeId) {
    throw UnimplementedError('FW_STAGE0: MediaPrefetch.warm 尚未实现');
  }

  /// 命中则消费一次，否则回源一次；透传 MediaTokenUnsupported/API 异常，失效抛 StateError。
  Future<MediaTokenResult> take(SessionStamp owner, int episodeId) {
    throw UnimplementedError('FW_STAGE0: MediaPrefetch.take 尚未实现');
  }

  /// 清空缓存并作废在途预读。
  void clear() {
    throw UnimplementedError('FW_STAGE0: MediaPrefetch.clear 尚未实现');
  }
}
