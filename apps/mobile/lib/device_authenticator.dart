import 'package:local_auth/local_auth.dart';

/// 系统身份验证入口。抽成接口后，锁定页状态机可以在 widget 测试中模拟
/// 无锁屏凭据、用户取消和验证成功等平台结果。
abstract interface class DeviceAuthenticator {
  Future<bool> isDeviceSupported();
  Future<bool> authenticate();
}

class LocalDeviceAuthenticator implements DeviceAuthenticator {
  LocalDeviceAuthenticator([LocalAuthentication? auth])
    : _auth = auth ?? LocalAuthentication();

  final LocalAuthentication _auth;

  @override
  Future<bool> isDeviceSupported() => _auth.isDeviceSupported();

  @override
  Future<bool> authenticate() => _auth.authenticate(
    localizedReason: '解锁 DSH Remote 的远程会话与审批',
    biometricOnly: false,
    sensitiveTransaction: true,
    persistAcrossBackgrounding: true,
  );
}
