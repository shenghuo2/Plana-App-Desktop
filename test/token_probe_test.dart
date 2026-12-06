import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/auth/token_probe.dart';
import 'package:plana_app/core/net/nai_client.dart';

NaiSubscription _sub(int anlas) => (
  anlas: anlas,
  fixedAnlas: anlas,
  purchasedAnlas: 0,
  isOpus: true,
  tier: 3,
  usage: null,
);

const _validTokenA = 'pst-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _validTokenB = 'pst-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

void main() {
  test('直接调用 run() 不依赖 input(),不会永久卡在 loading', () async {
    final probe = TokenProbe((t) async => _sub(1234));
    await probe.run(_validTokenA);

    expect(probe.state, isA<TokenProbeVerified>());
    expect(probe.loading, isFalse);
    expect(probe.failed, isFalse);
    expect(probe.rejected, isFalse);
    expect(probe.sub?.anlas, 1234);
  });

  test('input() 防抖取消早期未发出的令牌', () async {
    final queried = <String>[];
    final probe = TokenProbe((t) async {
      queried.add(t);
      return _sub(500);
    });

    probe.input(_validTokenA);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    probe.input(_validTokenB);
    await Future<void>.delayed(const Duration(milliseconds: 700));

    expect(queried, [_validTokenB]);
    expect(probe.state, isA<TokenProbeVerified>());
  });

  test('乱序响应丢弃旧令牌结果,且新查询立即清除旧 sub', () async {
    final cA = Completer<NaiSubscription>();
    final cB = Completer<NaiSubscription>();
    final probe = TokenProbe((t) => t == _validTokenA ? cA.future : cB.future);

    final fA = probe.run(_validTokenA);
    cA.complete(_sub(100));
    await fA;
    expect(probe.sub?.anlas, 100);

    final fB = probe.run(_validTokenB);
    // Initiating a new probe clears the old subscription immediately.
    expect(probe.loading, isTrue);
    expect(probe.sub, isNull);

    // Switching back to A while B is still in flight drops B's late reply.
    final cA2 = Completer<NaiSubscription>();
    final probe2 = TokenProbe(
      (t) => t == _validTokenB ? cB.future : cA2.future,
    );
    final first = probe2.run(_validTokenB);
    final second = probe2.run(_validTokenA);
    cA2.complete(_sub(300));
    await second;
    cB.complete(_sub(999));
    await first;

    expect(probe2.sub?.anlas, 300);
    await fB;
  });

  test('401 与网络异常区分 TokenProbeRejected 与 TokenProbeError', () async {
    final rejectedProbe = TokenProbe(
      (_) async => throw NaiException('Unauthorized', status: 401),
    );
    await rejectedProbe.run(_validTokenA);
    expect(rejectedProbe.state, isA<TokenProbeRejected>());
    expect(rejectedProbe.failed, isTrue);
    expect(rejectedProbe.rejected, isTrue);
    expect(rejectedProbe.sub, isNull);

    final errorProbe = TokenProbe((_) async => throw StateError('timeout'));
    await errorProbe.run(_validTokenA);
    expect(errorProbe.state, isA<TokenProbeError>());
    expect(errorProbe.failed, isTrue);
    expect(errorProbe.rejected, isFalse);
  });

  test('reset() 取消防抖并恢复 Idle,dispose() 后在途返回不抛异常', () async {
    var notified = 0;
    final pending = Completer<NaiSubscription>();
    final probe = TokenProbe((_) => pending.future)
      ..addListener(() => notified++);

    final inFlight = probe.run(_validTokenA);
    expect(notified, 1);

    probe.dispose();
    pending.complete(_sub(42));
    await inFlight;
    expect(notified, 1);

    final resetProbe = TokenProbe((_) async => _sub(1));
    resetProbe.input(_validTokenA);
    resetProbe.reset();
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(resetProbe.state, isA<TokenProbeIdle>());
  });
}
