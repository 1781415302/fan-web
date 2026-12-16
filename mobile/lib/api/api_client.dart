import 'package:dio/dio.dart';

import '../models/session_stamp.dart';

typedef UnauthorizedCallback = void Function();

/// 请求组装时由 Dio 从 BaseOptions.extra 复制到 RequestOptions.extra 的客户端序号键（契约 4.8）。
const _clientSequenceKey = 'fan_web_client_sequence';

class ApiException implements Exception {
  const ApiException(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => message;
}

class ApiClient {
  ApiClient({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 10),
            ),
          ) {
    _publishSequence();
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: _onRequest,
        onResponse: _onResponse,
        onError: _onError,
      ),
    );
  }

  final Dio _dio;
  String? _token;

  /// 内部客户端序号：configure 或 setToken 改变地址或凭据时递增。
  /// 请求组装时经 BaseOptions.extra 固定在请求上，拦截器据此识别跨越切换的旧请求。
  int _sequence = 0;

  UnauthorizedCallback? onUnauthorized;

  Dio get dio => _dio;

  String? get baseUrl =>
      _dio.options.baseUrl.isEmpty ? null : _dio.options.baseUrl;

  void configure(String serverUrl) {
    final normalized = normalizeServerUrl(serverUrl);
    final baseUrl = '$normalized/api/';
    if (_dio.options.baseUrl == baseUrl) {
      return;
    }
    _dio.options.baseUrl = baseUrl;
    _advanceSequence();
  }

  void setToken(String? token) {
    final next = token == null || token.isEmpty ? null : token;
    if (next == _token) {
      return;
    }
    _token = next;
    _advanceSequence();
  }

  /// 当前规范 baseUrl 与 token 是否仍属于 stamp（契约 4.8）；代次由 AuthState 校验。
  bool matchesSession(SessionStamp stamp) {
    final token = _token;
    return token != null &&
        token == stamp.token &&
        _dio.options.baseUrl == '${stamp.serverUrl}/api/';
  }

  static String normalizeServerUrl(String serverUrl) {
    var normalized = serverUrl.trim();
    if (normalized.isEmpty) {
      throw const FormatException('请输入服务器地址');
    }
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(normalized)) {
      normalized = 'http://$normalized';
    }
    normalized = normalized.replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) {
      throw const FormatException('服务器地址格式不正确');
    }
    return normalized;
  }

  void _onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    // 组装后、发出前地址或凭据已切换：旧请求一律终止，不能把之后的 token
    // 补给已组装的旧请求，也不能让它带着旧票据继续发往新会话（契约 4.8）。
    if (!_isCurrentRequest(options)) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          message: '登录状态已切换，旧请求已取消',
        ),
      );
      return;
    }
    // 请求级已带 Authorization 时不覆盖：outbox 补报会为单次上报传入
    // 独立票据，不能让全局会话票据（可能已空）把它顶掉。
    final existing = options.headers['Authorization'];
    final token = _token;
    if (token != null && existing == null && _targetsBaseUrl(options)) {
      options.headers['Authorization'] = 'Bearer $token';
    }
    handler.next(options);
  }

  // 请求组装时固定的客户端序号与 baseUrl 均与当前一致，才算同代同源。
  bool _isCurrentRequest(RequestOptions options) {
    return options.extra[_clientSequenceKey] == _sequence &&
        options.baseUrl == _dio.options.baseUrl;
  }

  // 默认票据只发给本 fan-web 服务：绝对地址指向其他主机时不注入。
  // 按规范化 URI 比较协议、主机（均不区分大小写）、有效端口（省略时取 80/443
  // 等默认端口）与 API 路径边界：Dart 会把 https://example.test:443 规范成
  // https://example.test，字符串前缀比较会误判为跨服。
  static bool _targetsBaseUrl(RequestOptions options) {
    final baseUrl = options.baseUrl;
    if (baseUrl.isEmpty) {
      return false;
    }
    final base = Uri.tryParse(baseUrl);
    final Uri target;
    try {
      target = options.uri;
    } catch (_) {
      return false;
    }
    if (base == null || !base.hasAuthority || !target.hasAuthority) {
      return false;
    }
    if (base.scheme.toLowerCase() != target.scheme.toLowerCase() ||
        base.host.toLowerCase() != target.host.toLowerCase() ||
        base.port != target.port) {
      return false;
    }
    final basePath = base.path.replaceFirst(RegExp(r'/+$'), '');
    final targetPath = target.path;
    return basePath.isEmpty ||
        targetPath == basePath ||
        targetPath.startsWith('$basePath/');
  }

  void _advanceSequence() {
    _sequence++;
    _publishSequence();
  }

  // 序号写入 BaseOptions.extra：Dio 组装请求时会复制一份到 RequestOptions.extra。
  void _publishSequence() {
    _dio.options.extra = <String, dynamic>{
      ..._dio.options.extra,
      _clientSequenceKey: _sequence,
    };
  }

  void _onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (response.statusCode == 401) {
      _notifyUnauthorizedFor(response.requestOptions);
      handler.reject(_errorFor(response, const ApiException(2001, '登录状态已失效')));
      return;
    }

    final envelope = response.data;
    if (envelope is! Map) {
      handler.reject(
        _errorFor(response, const ApiException(9999, '服务器响应格式错误')),
      );
      return;
    }

    final codeValue = envelope['code'];
    if (codeValue is! num) {
      handler.reject(
        _errorFor(response, const ApiException(9999, '服务器响应格式错误')),
      );
      return;
    }

    final code = codeValue.toInt();
    final message = envelope['message']?.toString() ?? '请求失败';
    if (code == 0) {
      response.data = envelope['data'];
      handler.next(response);
      return;
    }

    final exception = ApiException(code, message);
    if (code == 2001) {
      _notifyUnauthorizedFor(response.requestOptions);
    }
    handler.reject(_errorFor(response, exception));
  }

  void _onError(DioException error, ErrorInterceptorHandler handler) {
    // _onResponse 里 reject 的响应已经处理过未授权，且它的 error 一定是本类
    // 构造的 ApiException；reject 后会再次进入此处，必须跳过，否则一次未授权
    // 响应会触发两次回调（重复弹窗 / 重复 push 登录路由）。
    if (error.error is ApiException) {
      handler.next(error);
      return;
    }
    // Dio 默认只放行 2xx：真 HTTP 401 不会进 _onResponse，只会到这里。
    // 反代或旧服务返回的裸 401（以及 401 包着业务码 2001 的响应）同样必须
    // 触发 onUnauthorized，否则用户会一直卡在已失效的会话里。
    final response = error.response;
    if (response?.statusCode == 401 ||
        _isUnauthorizedEnvelope(response?.data)) {
      _notifyUnauthorizedFor(error.requestOptions);
    }
    handler.next(error);
  }

  // 响应体仍是未展开的信封（code/message/data）时为 true，用于识别裸 401
  // 上携带的业务码 2001。
  static bool _isUnauthorizedEnvelope(Object? data) {
    if (data is! Map) {
      return false;
    }
    final code = data['code'];
    return code is num && code.toInt() == 2001;
  }

  DioException _errorFor(Response<dynamic> response, ApiException exception) {
    return DioException(
      requestOptions: response.requestOptions,
      response: response,
      type: DioExceptionType.badResponse,
      error: exception,
      message: exception.message,
    );
  }

  // 仅当失败请求实际使用的服务端与 Authorization 仍是当前会话时才触发登出：
  // 换账号/换服务器前发出的旧请求迟到返回 401/2001，只把错误交给调用方，
  // 不能清掉新会话。无 token 请求在当前也无 token 时视为同一会话（保持原行为）。
  // 序号不同说明请求组装后地址或凭据已变化（即使 token 字符串碰巧相同）。
  void _notifyUnauthorizedFor(RequestOptions options) {
    if (!_isCurrentRequest(options)) {
      return;
    }
    final token = _token;
    final currentAuthorization = token == null || token.isEmpty
        ? null
        : 'Bearer $token';
    if (options.headers['Authorization'] != currentAuthorization) {
      return;
    }
    onUnauthorized?.call();
  }

  void dispose() {
    _dio.close(force: true);
  }
}
