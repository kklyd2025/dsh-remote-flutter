<img src="apps/mobile/assets/brand.png" width="76" alt="DSH Remote">

# DSH Remote

**电脑上跑 DSH，手机上看进度、审改动、做决定。**

DSH Remote 是我为 DeepSeek Harness（DSH）做的个人项目。电脑端插件把已有的工作区和会话接到 Flutter 客户端。在手机上可以看文件和 Git 差异，核对待执行的命令，再决定允许一次还是拒绝。

支持 Android 和 iOS。同一局域网可以直接扫码，跨网络需要自建中继。项目不提供公共中继或大模型服务，与 DeepSeek 官方无隶属关系。

[下载电脑端插件 0.3.20](https://github.com/kklyd2025/dsh-remote-flutter/releases/tag/bridge-v0.3.20) · [Android 0.2.42 测试包和旧版插件](https://github.com/kklyd2025/dsh-remote-flutter/releases/tag/v0.2.42-android)

<p>
  <img src="docs/screens/06-workspaces.png" width="23%" alt="按工作区找会话">
  <img src="docs/screens/11-review.png" width="23%" alt="审阅每行差异">
  <img src="docs/screens/05-approval.png" width="23%" alt="核对操作并审批">
  <img src="docs/screens/07-result.png" width="23%" alt="在对话中看模拟结果">
</p>

上图来自 iOS 模拟器的离线演示，项目、指令、结果均为示例。[查看全部 8 张截图和测试记录](docs/TESTING.md)

## 先在手机上体验

准备 Flutter（Dart 3.10 或更新的 3.x 版本）和对应平台工具链。Android 需要 Android SDK 和 JDK 17，iOS 需要 macOS 和 Xcode。

```sh
cd apps/mobile
flutter pub get
flutter run
```

在欢迎页点「体验离线演示」。可以打开示例文件、审阅变更、批准或拒绝模拟测试。演示无需电脑配对，退出后清空。真机安装需自行配置对应平台签名。

## 连接自己的电脑

在已安装 DSH 的电脑上准备 Node.js 22.19+ 和 npm。从仓库根目录运行以下命令。

```sh
npm ci
npm run bridge:pack:lan
```

1. 在 DSH 的「插件 → 添加插件」中粘贴生成的 `dist/dsh-remote-bridge-0.3.20.tgz` 的完整路径，安装并启用「DSH 远程连接」。
2. 打开插件的「连接手机」，选择「局域网直连」。也可以用电脑浏览器访问 [本机配对页](http://127.0.0.1:49731/)。
3. 手机和电脑连到同一私有 IPv4 子网，打开 DSH Remote 扫码。电脑可以用网线。若有多个网卡，选择手机可达的地址。
4. 在手机上核对电脑名，打开工作区。建议先用测试项目确认文件访问和审批行为。

配对码为一次性凭据，请勿转发或截图分享。默认直连端口为 TCP 49732，仅在可信局域网使用。不要把配对页或直连端口映射到公网。

### 在外使用移动数据

按[中继部署说明](deploy/OPERATIONS.md)配置自己的 HTTPS / WSS 服务。在电脑插件中保存中继地址，切换到「中继」并扫码，手机可保留两种连接。先确认电脑在线、中继可达，再切换到移动数据测试。

## 项目目录

| 目录 | 内容 |
| --- | --- |
| [apps/mobile](apps/mobile) | Flutter 客户端、原生平台代码和离线演示 |
| [apps/bridge](apps/bridge) | DSH 插件、会话同步、文件访问与审批 |
| [apps/relay](apps/relay) | 可选的自建中继 |
| [deploy](deploy) | Docker Compose、Caddy 和部署检查 |
| [docs/PROTOCOL.md](docs/PROTOCOL.md) | 配对流程与消息协议 |

## 源码说明

当前移动端版本为 `0.2.43+45`，Bridge 为 `0.3.20`。Releases 提供电脑端插件和使用测试证书签名的 Android 测试包。iOS 需自行签名。源码不包含个人配置或预设中继。应用内协议和隐私说明为测试版本，正式分发前需按实际运营情况核对。

本项目公开源码供查阅，暂未授予开源许可。第三方依赖各自遵循其原有许可。
