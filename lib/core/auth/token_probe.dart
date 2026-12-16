import 'dart:async';

import 'package:flutter/foundation.dart';

import '../net/nai_client.dart';

/// NAI 令牌在线校验状态。
sealed class TokenProbeState {
  const TokenProbeState();
}

final class TokenProbeIdle extends TokenProbeState {
  const TokenProbeIdle();
}

final class TokenProbeLoading extends TokenProbeState {
  const TokenProbeLoading(this.token);

  final String token;
}

final class TokenProbeVerified extends TokenProbeState {
  const TokenProbeVerified(this.token, this.subscription);

  final String token;
  final NaiSubscription subscription;
}

final class TokenProbeRejected extends TokenProbeState {
  const TokenProbeRejected(this.token);

  final String token;
}

final class TokenProbeError extends TokenProbeState {
  const TokenProbeError(this.token);

  final String token;
}

/// NAI 令牌在线校验:输入防抖 → 查订阅 → 暴露(档位 + 点数 / 查询中 / 失败 / 令牌被拒)。
/// 引导页与「账号与接入」共用一套判定,避免两处规则漂移。
///
/// 只读订阅接口,不写任何存储,也不动全局 anlasProvider(那个跟接入方式走)。
class TokenProbe extends ChangeNotifier {
  TokenProbe(this._fetch);

  final Future<NaiSubscription> Function(String token) _fetch;

  TokenProbeState _state = const TokenProbeIdle();
  TokenProbeState get state => _state;

  NaiSubscription? get sub => switch (_state) {
    TokenProbeVerified(:final subscription) => subscription,
    TokenProbeIdle() ||
    TokenProbeLoading() ||
    TokenProbeRejected() ||
    TokenProbeError() => null,
  };

  bool get loading => _state is TokenProbeLoading;

  bool get failed => _state is TokenProbeRejected || _state is TokenProbeError;

  /// [failed] 的原因是令牌被拒(见 [naiTokenRejected]),不是没查通。
  bool get rejected => _state is TokenProbeRejected;

  Timer? _debounce;
  bool _disposed = false;
  int _seq = 0;

  /// 当前有效输入与最近查询对应的令牌,用于丢弃过期响应。
  String _current = '';

  /// 令牌形态判定:NAI 持久令牌(`pst-` 开头)或网页会话 JWT
  /// (`头.载荷.签名` 三段式,浏览器 F12 里抓的那种,同样是 Bearer 直用)。
  /// 不成形就不查(省得每敲一个字符打一次网络)。
  static bool looksLikeToken(String t) {
    if (t.startsWith('pst-')) return t.length >= 30;
    final parts = t.split('.');
    return parts.length == 3 &&
        parts.every((p) => p.isNotEmpty) &&
        !t.contains(' ');
  }

  /// 输入变化入口(TextField listener 里调)。
  void input(String raw) {
    if (_disposed) return;
    final t = raw.trim();
    _current = t;
    _debounce?.cancel();
    if (!looksLikeToken(t)) {
      _seq++;
      if (_state is! TokenProbeIdle) {
        _state = const TokenProbeIdle();
        notifyListeners();
      }
      return;
    }
    switch (_state) {
      case TokenProbeLoading(:final token) when token == t:
      case TokenProbeVerified(:final token) when token == t:
        return;
      case TokenProbeIdle() ||
          TokenProbeLoading() ||
          TokenProbeVerified() ||
          TokenProbeRejected() ||
          TokenProbeError():
        break;
    }
    _debounce = Timer(const Duration(milliseconds: 600), () => run(t));
  }

  /// 立即查(失败后点按重试,或直接校验指定令牌)。
  Future<void> run(String token) async {
    if (_disposed) return;
    final t = token.trim();
    if (!looksLikeToken(t)) return;
    _current = t;
    final seq = ++_seq;
    _state = TokenProbeLoading(t);
    notifyListeners();
    try {
      final s = await _fetch(t);
      if (_disposed || seq != _seq || _current != t) return;
      _state = TokenProbeVerified(t, s);
    } catch (e) {
      if (_disposed || seq != _seq || _current != t) return;
      _state = naiTokenRejected(e) ? TokenProbeRejected(t) : TokenProbeError(t);
    }
    notifyListeners();
  }

  /// 清空(清除令牌时调)。
  void reset() {
    if (_disposed) return;
    _debounce?.cancel();
    _seq++;
    _current = '';
    if (_state is TokenProbeIdle) return;
    _state = const TokenProbeIdle();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _seq++;
    _debounce?.cancel();
    super.dispose();
  }
}
