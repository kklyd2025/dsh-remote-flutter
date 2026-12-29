import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const read = (path) => readFile(new URL(path, import.meta.url), "utf8");

test("Android 禁止截屏和最近任务预览泄露远程内容", async () => {
  const source = await read("../apps/mobile/android/app/src/main/kotlin/com/dshremote/dsh_remote/MainActivity.kt");
  assert.match(source, /WindowManager\.LayoutParams\.FLAG_SECURE/);
  assert.match(source, /override fun onCreate\(savedInstanceState: Bundle\?\)/);
});

test("移动端凭据绑定本机且不进入系统备份或云同步", async () => {
  const manifest = await read("../apps/mobile/android/app/src/main/AndroidManifest.xml");
  const storage = await read("../apps/mobile/lib/secure_storage.dart");
  const backup = await read("../apps/mobile/android/app/src/main/res/xml/backup_rules.xml");
  const extraction = await read("../apps/mobile/android/app/src/main/res/xml/data_extraction_rules.xml");
  assert.match(manifest, /android:allowBackup="false"/);
  assert.match(manifest, /android:dataExtractionRules="@xml\/data_extraction_rules"/);
  assert.match(backup, /domain="sharedpref" path="\."/);
  assert.match(extraction, /<device-transfer>[\s\S]*domain="sharedpref" path="\."/);
  assert.match(storage, /storageNamespace:\s*'dsh_remote_credentials'/);
  assert.match(storage, /migrateWithBackup:\s*true/);
  assert.match(storage, /KeychainAccessibility\.unlocked_this_device/);
  assert.match(storage, /synchronizable:\s*false/);
});

test("iOS 在进入后台快照前覆盖远程内容", async () => {
  const source = await read("../apps/mobile/ios/Runner/SceneDelegate.swift");
  assert.match(source, /override func sceneWillResignActive/);
  assert.match(source, /window\.addSubview\(cover\)/);
  assert.match(source, /override func sceneDidBecomeActive/);
  assert.match(source, /privacyCover\?\.removeFromSuperview\(\)/);
});

test("iOS 工程具备推送、后台通知与隐私权限且不伪造加密豁免", async () => {
  const info = await read("../apps/mobile/ios/Runner/Info.plist");
  const appDelegate = await read("../apps/mobile/ios/Runner/AppDelegate.swift");
  const sceneDelegate = await read("../apps/mobile/ios/Runner/SceneDelegate.swift");
  const project = await read("../apps/mobile/ios/Runner.xcodeproj/project.pbxproj");
  const debugEntitlements = await read("../apps/mobile/ios/Runner/DebugProfile.entitlements");
  const releaseEntitlements = await read("../apps/mobile/ios/Runner/Release.entitlements");
  assert.match(info, /<key>UIBackgroundModes<\/key>[\s\S]*<string>remote-notification<\/string>/);
  assert.match(info, /<key>NSCameraUsageDescription<\/key>/);
  assert.match(info, /<key>NSPhotoLibraryUsageDescription<\/key>/);
  assert.match(info, /<key>NSFaceIDUsageDescription<\/key>/);
  assert.doesNotMatch(info, /<key>ITSAppUsesNonExemptEncryption<\/key>\s*<false\/>/);
  assert.match(debugEntitlements, /<key>aps-environment<\/key>/);
  assert.match(releaseEntitlements, /<key>aps-environment<\/key>/);
  assert.match(project, /APS_ENVIRONMENT = development;/);
  assert.match(project, /APS_ENVIRONMENT = production;/);
  assert.match(project, /CODE_SIGN_ENTITLEMENTS = Runner\/Release\.entitlements;/);
  assert.match(appDelegate, /com\.dshremote\/push/);
  assert.match(appDelegate, /registerForRemoteNotifications\(\)/);
  assert.match(appDelegate, /didRegisterForRemoteNotificationsWithDeviceToken/);
  assert.match(appDelegate, /userNotificationCenter[\s\S]*didReceive response/);
  assert.match(sceneDelegate, /connectionOptions\.notificationResponse/);
  assert.match(sceneDelegate, /handlePushOpen/);
});

test("Android 工程仅允许加密公网连接并声明相机与通知权限", async () => {
  const manifest = await read("../apps/mobile/android/app/src/main/AndroidManifest.xml");
  assert.match(manifest, /android\.permission\.INTERNET/);
  assert.match(manifest, /android\.permission\.CAMERA/);
  assert.match(manifest, /android\.permission\.POST_NOTIFICATIONS/);
  assert.match(manifest, /android:usesCleartextTraffic="false"/);
  assert.match(manifest, /android:scheme="dsh-remote" android:host="pair"/);
});

test("iOS 隐私清单随 Runner 打包且明确禁止追踪", async () => {
  const privacy = await read("../apps/mobile/ios/Runner/PrivacyInfo.xcprivacy");
  const project = await read("../apps/mobile/ios/Runner.xcodeproj/project.pbxproj");
  assert.match(privacy, /<key>NSPrivacyTracking<\/key>\s*<false\/>/);
  assert.match(privacy, /NSPrivacyCollectedDataTypeDeviceID/);
  assert.match(privacy, /NSPrivacyCollectedDataTypeOtherDataTypes/);
  assert.match(privacy, /NSPrivacyCollectedDataTypePurposeAppFunctionality/);
  assert.doesNotMatch(privacy, /NSPrivacyCollectedDataTypeTracking<\/key>\s*<true\/>/);
  assert.match(project, /PrivacyInfo\.xcprivacy in Resources/);
  assert.match(project, /path = PrivacyInfo\.xcprivacy/);
});

test("Android Release 只接受外部私有签名且绝不回退 debug 证书", async () => {
  const gradle = await read("../apps/mobile/android/app/build.gradle.kts");
  const example = await read("../apps/mobile/android/key.properties.example");
  const ignore = await read("../.gitignore");
  assert.doesNotMatch(gradle, /signingConfigs\.getByName\("debug"\)/);
  assert.match(gradle, /DSH_ANDROID_KEYSTORE/);
  assert.match(gradle, /DSH_ANDROID_STORE_PASSWORD/);
  assert.match(gradle, /releaseSigningValues\.any/);
  assert.match(example, /storeFile=/);
  assert.match(ignore, /^key\.properties$/m);
});
