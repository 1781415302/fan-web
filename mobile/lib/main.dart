import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models/session_stamp.dart';
import 'providers/auth_provider.dart';
import 'router.dart';
import 'services/progress_outbox.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  final preferences = await SharedPreferences.getInstance();

  runApp(
    ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
      child: const FanWebApp(),
    ),
  );
}

class FanWebApp extends ConsumerStatefulWidget {
  const FanWebApp({super.key});

  @override
  ConsumerState<FanWebApp> createState() => _FanWebAppState();
}

class _FanWebAppState extends ConsumerState<FanWebApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(authProvider.notifier).init();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _onAppResumed();
    }
  }

  /// 前台恢复补报的在途任务：同一会话重复的恢复事件合并为一次。
  Future<void>? _resumeSync;
  SessionStamp? _resumeSyncStamp;

  void _onAppResumed() {
    final auth = ref.read(authProvider);
    final stamp = auth.stamp;
    if (stamp == null) {
      return;
    }
    // 会话降级时只尝试恢复；成功后由 AuthNotifier 补报一次，这里不再补报。
    // retrySession 自身按原 stamp 合并在途请求。
    if (auth.isSessionDegraded) {
      unawaited(
        ref
            .read(authProvider.notifier)
            .retrySession()
            .catchError((Object _) {}),
      );
      return;
    }
    // 正常登录：同一会话已有在途补报时合并，不重复排队。
    if (_resumeSync != null && _resumeSyncStamp == stamp) {
      return;
    }
    final outbox = ref.read(progressOutboxProvider);
    late final Future<void> future;
    future = outbox
        .syncAll(stamp.serverUrl, stamp.userId, stamp.token)
        .catchError((Object _) {})
        .whenComplete(() {
          if (identical(_resumeSync, future)) {
            _resumeSync = null;
            _resumeSyncStamp = null;
          }
        });
    _resumeSync = future;
    _resumeSyncStamp = stamp;
    unawaited(future);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarColor: AppTheme.background,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: MaterialApp.router(
        title: 'fan-web',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.darkTheme,
        routerConfig: ref.watch(routerProvider),
      ),
    );
  }
}
