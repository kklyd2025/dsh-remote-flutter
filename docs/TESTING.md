# DSH Remote · 体验与验证

以下 8 张原图来自 iOS 模拟器上的 0.2.41 离线演示。画面中的「山野手记」、测试命令和通过数量是预设内容。当前源码为 0.2.43+45，个别界面可能有所变化。

| 选择工作区 | 浏览文件 |
| --- | --- |
| ![工作区](screens/06-workspaces.png) | ![文件列表](screens/08-files.png) |
| **查看变更清单** | **逐行审阅** |
| ![变更](screens/09-changes.png) | ![代码差异](screens/11-review.png) |
| **等待审批** | **允许一次后的模拟结果** |
| ![审批](screens/05-approval.png) | ![模拟结果](screens/07-result.png) |
| **拒绝后的反馈** | **任务列表** |
| ![拒绝](screens/12-rejected.png) | ![任务](screens/10-tasks.png) |

## 复现演示

进入「体验离线演示」，选择示例会话。对照「文件」和「变更」，打开差异页，然后回到对话核对命令与目录。选择「允许一次」后查看模拟结果。点击输入框左侧的盾牌重新体验审批，这次选择「拒绝」。退出后再次进入，确认演示已重置。

## 自动测试

在仓库根目录运行 `npm ci`，然后运行 `npm run verify`。首次公开前在 Windows、Node.js 24.13.0 上完成 28 个文件的语法检查，并用 `node --test --test-concurrency=1 test/*.test.mjs` 运行 200 项测试。198 项通过，0 项失败，2 项跳过（真实 Relay + Bridge + ACP 联调、SIGTERM 退出测试）。

移动端可在 `apps/mobile` 执行以下命令。上述 Node 统计不包含 Flutter 测试。

```sh
flutter pub get
flutter analyze
flutter test
```

## 真实连接验证建议

1. 使用专门的测试工作区。扫码直连后核对设备名称，确认只能在允许的目录中浏览文件。
2. 触发一项需要人工确认的无害操作，分别验证拒绝和允许一次后的实际行为。
3. 如果配置了自建中继，单独扫描中继码，切换到移动数据并重新打开会话。检查断网提示、重连和历史消息加载。
4. 完成验证后移除测试配对。对外分享时不要附带配对码、设备标识或真实会话。

## 开发辅助工具

- 在 `apps/mobile` 执行 `flutter run -t test_driver/questions_qa.dart` 可以单独预览模拟的单选、多选、补充提问和审批卡片。
- [CI 模板](dsh-remote-mobile.yml.example)保留了 Node、Android 和 iOS 的构建步骤。模板默认不执行。启用前请核对工具链、构建产物的可见性及运行费用。
- 在独立 Git 仓库中运行 `scripts/export-ios-source.ps1`，可从当前提交导出移动端源码和 iOS 构建脚本。未提交的修改不会被打包。
