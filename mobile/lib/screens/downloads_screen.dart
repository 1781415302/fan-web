import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 下载管理页（契约 4.10 C10）：按当前服务器列出下载任务与已完成索引，完成项直接进入 watch。
/// FW_STAGE0：契约骨架，尚未实现且未挂路由，由 FL1 接管。
class DownloadsScreen extends ConsumerWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    throw UnimplementedError('FW_STAGE0: DownloadsScreen 尚未实现');
  }
}
