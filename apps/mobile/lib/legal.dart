part of 'main.dart';

enum _Document {
  privacy('隐私政策', 'assets/privacy.md', Icons.privacy_tip_outlined),
  terms('用户协议', 'assets/terms.md', Icons.article_outlined);

  const _Document(this.title, this.asset, this.icon);
  final String title;
  final String asset;
  final IconData icon;
}

class _LegalLinks extends StatelessWidget {
  const _LegalLinks();
  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.center,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final doc in _Document.values)
        TextButton(
          onPressed: () => Navigator.of(
            context,
          ).push<void>(MaterialPageRoute(builder: (_) => _LegalPage(doc))),
          child: Text(doc.title),
        ),
    ],
  );
}

class _LegalPage extends StatefulWidget {
  const _LegalPage(this.document);
  final _Document document;
  @override
  State<_LegalPage> createState() => _LegalPageState();
}

class _LegalPageState extends State<_LegalPage> {
  late final content = rootBundle.loadString(widget.document.asset);
  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final doc = widget.document;
    return Scaffold(
      appBar: AppBar(title: Text(doc.title), centerTitle: true),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: FutureBuilder<String>(
              future: content,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return const Center(child: Text('文档读取失败，请稍后重试'));
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                return ListView(
                  padding: const EdgeInsets.fromLTRB(22, 16, 22, 44),
                  children: [
                    Row(
                      children: [
                        Icon(doc.icon, color: p.accent, size: 22),
                        const SizedBox(width: 8),
                        Text(
                          'DSH Remote',
                          style: TextStyle(
                            color: p.textSecondary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    MarkdownBody(
                      selectable: true,
                      data: snapshot.requireData,
                      styleSheet: dshMarkdownStyle(context).copyWith(
                        h2: TextStyle(
                          fontSize: 19,
                          height: 1.6,
                          fontWeight: FontWeight.w700,
                          color: p.textPrimary,
                        ),
                        blockSpacing: 15,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

Future<bool> _confirmRemoteUse(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认连接你的电脑'),
        scrollable: true,
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('配对后，这台手机可访问电脑上的工作区、会话和文件，并审批操作。请只连接你信任的电脑。'),
            SizedBox(height: 12),
            Text(
              '发送指令、附件或审批后，电脑端 DSH 可能把内容及相关项目上下文交给你配置的第三方模型处理。请先核对服务商，避免提交无权共享的数据。',
            ),
            _LegalLinks(),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('暂不连接'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('同意并连接'),
          ),
        ],
      ),
    ) ??
    false;
