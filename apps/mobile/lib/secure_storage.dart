import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 配对 token、手机 E2EE 私钥与待吊销凭据共用的设备绑定安全存储。
/// iOS 项不进入 iCloud Keychain/设备迁移；Android 使用独立 KeyStore 命名空间，
/// 算法升级时先留加密备份，应用清单另行禁止系统云备份和设备迁移。
const appSecureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(
    storageNamespace: 'dsh_remote_credentials',
    migrateWithBackup: true,
  ),
  iOptions: IOSOptions(
    accountName: 'com.dshremote.credentials',
    accessibility: KeychainAccessibility.unlocked_this_device,
    synchronizable: false,
  ),
);
