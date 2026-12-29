import 'package:dsh_remote/app_lifecycle_policy.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('只有 resumed 允许主动弹出身份验证', () {
    for (final state in AppLifecycleState.values) {
      expect(
        lifecycleAllowsAuthentication(state),
        state == AppLifecycleState.resumed,
        reason: '$state',
      );
    }
  });

  test('后台、隐藏与销毁阶段强制锁定，inactive 不打断系统认证', () {
    expect(lifecycleRequiresLock(AppLifecycleState.resumed), isFalse);
    expect(lifecycleRequiresLock(AppLifecycleState.inactive), isFalse);
    expect(lifecycleRequiresLock(AppLifecycleState.hidden), isTrue);
    expect(lifecycleRequiresLock(AppLifecycleState.paused), isTrue);
    expect(lifecycleRequiresLock(AppLifecycleState.detached), isTrue);
  });
}
