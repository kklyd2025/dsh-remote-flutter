import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_remote/models.dart';

void main() {
  test('会话摘要解析标题、时间、来源并回退默认标题', () {
    final rich = SessionSummary.fromJson({
      'sessionId': 'session-1',
      'cwd': r'D:\demo\sample',
      'title': '把 PSD 转成 Spine 骨骼',
      'createdAt': 1700000000000,
      'updatedAt': 1700000600000,
      'origin': 'subagent',
      'messageCount': 12,
      'preview': '把 PSD 转成 Spine 骨骼…',
      'pinned': true,
      'running': true,
    });
    expect(rich.id, 'session-1');
    expect(rich.title, '把 PSD 转成 Spine 骨骼');
    expect(rich.updatedAt, 1700000600000);
    expect(rich.isSubagent, isTrue);
    expect(rich.messageCount, 12);
    expect(rich.pinned, isTrue);
    expect(rich.running, isTrue);

    final bare = SessionSummary.fromJson({
      'sessionId': 'session-2',
      'cwd': '/tmp',
    });
    expect(bare.title, '新会话');
    expect(bare.isSubagent, isFalse);
    expect(bare.updatedAt, 0);
  });

  test('会话摘要兼容 projections.values 里的标题', () {
    final item = SessionSummary.fromJson({
      'id': 'abc',
      'projections': {
        'values': {'title': '投影标题'},
      },
    });
    expect(item.id, 'abc');
    expect(item.title, '投影标题');
  });

  test('配对记录可往返序列化', () {
    const pairing = Pairing(
      deviceId: 'office-pc',
      name: '工作电脑',
      platform: 'win32 · ACP v1',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-1',
      expiresAt: '2026-02-01T00:00:00.000Z',
      lastUsedAt: 1700000000000,
    );
    final restored = Pairing.fromJson(pairing.toJson());
    expect(restored.deviceId, pairing.deviceId);
    expect(restored.name, pairing.name);
    expect(restored.token, pairing.token);
    expect(restored.relayUrl, pairing.relayUrl);
    expect(restored.lastUsedAt, pairing.lastUsedAt);
    expect(restored.label, '工作电脑');
    expect(restored.hostname, isEmpty);
    final cached = Pairing.fromJson(
      restored.copyWith(hostname: '  STUDIO-PC  ').toJson(),
    );
    expect(cached.label, 'STUDIO-PC');
    expect(cached.name, '工作电脑');
    expect(cached.copyWith(expiresAt: 'later').hostname, 'STUDIO-PC');
    expect(cached.copyWith(hostname: '  ').label, '工作电脑');
    expect(BridgeInfo.fromJson({'hostname': 42}).hostname, isEmpty);
    expect(BridgeInfo.fromJson({'name': '工作电脑'}).hostname, isEmpty);
    expect(
      const Pairing(
        deviceId: 'pc',
        name: '',
        platform: '',
        relayHttp: '',
        relayUrl: '',
        token: '',
      ).label,
      'pc',
    );
  });

  test('相对时间按区间渲染', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    expect(relativeTime(0), '');
    expect(relativeTime(now - 10 * 1000), '刚刚');
    expect(relativeTime(now - 5 * 60 * 1000), '5 分钟前');
    expect(relativeTime(now - 3 * 3600 * 1000), '3 小时前');
    expect(relativeTime(now - 2 * 24 * 3600 * 1000), '2 天前');
    expect(
      relativeTime(now - 30 * 24 * 3600 * 1000),
      matches(r'^\d{4}-\d{2}-\d{2}$'),
    );
  });

  test('内容块拼接文本与附件名', () {
    expect(contentText('纯文本'), '纯文本');
    expect(
      contentText([
        {'type': 'text', 'text': '第一行'},
        {
          'type': 'file',
          'attachment': {'name': 'a.png'},
        },
      ]),
      '第一行\n📎 a.png',
    );
    expect(contentText(null), '');
    const image = 'AQID';
    expect(
      contentMedia([
        {
          'type': 'image',
          'mimeType': 'image/png',
          'data': image,
          'name': '../../a bad.png',
        },
        {'type': 'image', 'mimeType': 'image/svg+xml', 'data': image},
        {'type': 'image', 'mimeType': 'image/png', 'data': 'not-base64'},
      ]),
      [
        isA<ChatMedia>()
            .having((item) => item.name, 'name', 'a_bad.png')
            .having((item) => item.mediaType, 'mediaType', 'image/png'),
      ],
    );
  });

  test('审批保留所有带原始 optionId 的协议选项', () {
    const interaction = PendingInteraction(
      eventId: 'approval-a',
      event: 'approval/request',
      request: {
        'options': [
          {'optionId': 'allow-once', 'kind': 'allow_once'},
          {'optionId': 'unknown', 'kind': 'custom_action'},
          {'kind': 'reject_once'},
        ],
      },
    );

    expect(interaction.options, hasLength(2));
    expect(interaction.options.map((item) => item['optionId']), [
      'allow-once',
      'unknown',
    ]);
  });

  test('结构化问题暴露规范化字段和必填集合', () {
    const interaction = PendingInteraction(
      eventId: 'question-a',
      event: 'elicitation/request',
      request: {
        'title': '选择实现方向',
        'message': '请选择策略并说明原因',
        'schema': {
          'type': 'object',
          'properties': {
            'strategy': {
              'type': 'string',
              'title': '策略',
              'choices': [
                {'value': 'safe', 'title': '保守'},
              ],
            },
          },
          'required': ['strategy'],
        },
      },
    );

    expect(interaction.isElicitation, isTrue);
    expect(interaction.isApproval, isFalse);
    expect(interaction.title, '选择实现方向');
    expect(interaction.description, '请选择策略并说明原因');
    expect(interaction.properties.keys, ['strategy']);
    expect(interaction.requiredFields, {'strategy'});
  });

  test('审批命令上下文完整展示命令和目录', () {
    const interaction = PendingInteraction(
      eventId: 'approval-command',
      event: 'approval/request',
      request: {
        'title': '运行发布测试？',
        'subject': {
          'type': 'command',
          'command': 'npm run verify -- --full',
          'cwd': r'D:\repo',
        },
      },
    );

    expect(
      interaction.permissionContext,
      contains(r'$ npm run verify -- --full'),
    );
    expect(interaction.permissionContext, contains(r'目录：D:\repo'));
  });
}
