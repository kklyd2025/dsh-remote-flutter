part of 'main.dart';

class _Welcome extends StatelessWidget {
  const _Welcome(this.controller, this.onScan);
  final AppController controller;
  final VoidCallback onScan;

  void _guide(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 520),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 0, 22, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '连接电脑',
                style: Theme.of(ctx).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 16),
              const _PairingGuide(),
              const _PairingHelp(),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  onScan();
                },
                child: const Text('开始扫码'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = dark ? const Color(0xff87cfff) : const Color(0xff254acc);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(20),
    );
    final compact = MediaQuery.sizeOf(context).height < 720;
    final size = compact ? 80.0 : 104.0;
    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -.6),
            radius: .9,
            colors: dark
                ? const [
                    Color(0xff162952),
                    Color(0xff101621),
                    Color(0xff0d0f14),
                  ]
                : const [
                    Color(0xffdce9ff),
                    Color(0xfff6f9ff),
                    Color(0xffffffff),
                  ],
          ),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, bounds) => SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: bounds.maxHeight),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 456),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: bounds.maxWidth < 360 ? 18 : 28,
                        vertical: 20,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(size * .23),
                                boxShadow: [
                                  BoxShadow(
                                    color: const Color(
                                      0xff386cff,
                                    ).withValues(alpha: .2),
                                    blurRadius: 48,
                                    offset: const Offset(0, 16),
                                  ),
                                ],
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(size * .23),
                                child: Image.asset(
                                  'assets/brand.png',
                                  width: size,
                                  height: size,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(height: compact ? 16 : 26),
                          const Text(
                            'DSH Remote',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 33,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -1.1,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '在手机上跟进电脑上的开发任务',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: p.textSecondary,
                              fontSize: 15,
                            ),
                          ),
                          SizedBox(height: compact ? 30 : 52),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xff3865ed),
                              foregroundColor: Colors.white,
                              shape: shape,
                              minimumSize: const Size(0, 56),
                            ),
                            onPressed: controller.busy ? null : onScan,
                            icon: const Icon(
                              Icons.qr_code_scanner_rounded,
                              size: 21,
                            ),
                            label: Text(
                              controller.busy ? '正在连接…' : '扫描电脑上的配对二维码',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 16,
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: p.textPrimary.withValues(
                                alpha: .07,
                              ),
                              foregroundColor: p.textPrimary,
                              shape: shape,
                              minimumSize: const Size(0, 56),
                            ),
                            onPressed: controller.busy
                                ? null
                                : () => Navigator.push<void>(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => const _OfflineDemo(),
                                    ),
                                  ),
                            icon: const Icon(
                              Icons.play_circle_outline_rounded,
                              size: 22,
                            ),
                            label: const Text(
                              '体验离线演示',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (controller.errorMessage != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: Text(
                                controller.errorMessage!,
                                style: TextStyle(color: p.error),
                              ),
                            ),
                          const SizedBox(height: 16),
                          Wrap(
                            alignment: WrapAlignment.spaceEvenly,
                            children: [
                              TextButton(
                                onPressed: () => _guide(context),
                                child: Text(
                                  '如何安装电脑插件',
                                  style: TextStyle(color: accent),
                                ),
                              ),
                              TextButton(
                                onPressed: () => Navigator.push<void>(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        PairPage(controller, addOnly: true),
                                  ),
                                ),
                                child: Text(
                                  '手动配对',
                                  style: TextStyle(color: accent),
                                ),
                              ),
                            ],
                          ),
                          SizedBox(height: compact ? 14 : 36),
                          const Divider(height: 1),
                          const SizedBox(height: 8),
                          const _LegalLinks(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 首次配对时说明如何从本地安装包启用电脑插件。
class _PairingGuide extends StatelessWidget {
  const _PairingGuide();

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    Widget step(int number, String title, String body, {String? value}) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: .13),
              shape: BoxShape.circle,
            ),
            child: Text(
              '$number',
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                color: p.accent,
                fontSize: 13,
              ),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: p.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  body,
                  style: TextStyle(
                    color: p.textSecondary,
                    fontSize: 13.5,
                    height: 1.5,
                  ),
                ),
                if (value != null) ...[
                  const SizedBox(height: 3),
                  SelectableText(
                    value,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      letterSpacing: .05,
                      color: p.textPrimary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: p.bgLayer2.withValues(alpha: .72),
            borderRadius: BorderRadius.circular(22),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                step(
                  1,
                  '在电脑上安装插件',
                  '打开 DSH「插件」→「添加插件」，粘贴配套 .tgz 安装包的完整路径，点「安装」。',
                  value: '@dsh-remote/bridge',
                ),
                const SizedBox(height: 15),
                step(
                  2,
                  '启用「DSH 远程连接」',
                  '在插件里点「连接手机」，或用这台电脑的浏览器打开',
                  value: 'http://127.0.0.1:49731/',
                ),
                const SizedBox(height: 15),
                step(3, '同一网络下扫码直连', '扫描「局域网直连」二维码，无需中继。跨网络时可选择中继。'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}

class _PairingHelp extends StatelessWidget {
  const _PairingHelp();
  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      leading: const Icon(Icons.help_outline_rounded, size: 20),
      title: const Text('找不到二维码？'),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.only(bottom: 16),
      children: [
        Text(
          '本机配对页只能在运行 DSH 的电脑上打开。若改过端口，请使用插件设置里的「本机配对页端口」。',
          style: TextStyle(color: p.textSecondary, height: 1.55),
        ),
        const SizedBox(height: 10),
        Text(
          '请确认手机和电脑处于同一局域网。若电脑有多张网卡，请选择与手机同网段的地址。访客网络隔离、电脑防火墙或地址变化都可能导致连接失败。',
          style: TextStyle(color: p.textSecondary, height: 1.55),
        ),
        const SizedBox(height: 10),
        Text(
          '跨网络使用时，请在电脑插件里配置中继并选择中继二维码。配对码过期时点「刷新配对码」。请勿分享二维码、配对码或完整链接。',
          style: TextStyle(color: p.textSecondary, height: 1.55),
        ),
      ],
    );
  }
}
