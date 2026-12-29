import 'package:dsh_remote/chat_activity.dart';
import 'package:dsh_remote/models.dart';
import 'package:flutter_test/flutter_test.dart';

ChatItem _thought(String id, String text) =>
    ChatItem(id: id, role: MessageRole.system, text: text);

ChatItem _tool(
  String id,
  String rawName, {
  String? title,
  String kind = 'other',
  String extra = '',
}) => ChatItem(
  id: id,
  role: MessageRole.tool,
  text: '${title ?? rawName}\n状态：completed${extra.isEmpty ? '' : '\n$extra'}',
  meta: {'name': rawName, 'kind': kind, 'toolCallId': 'call-$id'},
);

void main() {
  test('失败、取消及处理中的操作在两级标题中均不显示成功', () {
    ChatItem tool(String status) => ChatItem(
      id: status,
      role: MessageRole.tool,
      text: 'pwsh',
      meta: {'name': 'pwsh', 'status': status},
    );
    for (final row in {
      'failed': '命令执行失败',
      'cancelled': '命令已取消',
      'in_progress': '正在处理命令',
    }.entries) {
      final item = tool(row.key);
      expect(displayToolDoneTitle(item), row.value);
      expect(ChatActivityGroup([item]).summary, row.value);
    }
    expect(
      ChatActivityGroup([
        tool('completed'),
        tool('failed'),
        tool('cancelled'),
      ]).summary,
      '3 次工具调用 · 1 次失败 · 1 次取消',
    );
  });
  test('连续思考与工具调用折叠成一段活动，用户/助手消息保持独立', () {
    final timeline = buildChatTimeline([
      const ChatItem(id: 'u1', role: MessageRole.user, text: '继续'),
      _thought('s1', '先检查代码'),
      _tool('t1', 'pwsh', kind: 'execute'),
      _tool('t2', 'read', kind: 'read'),
      _tool('t3', 'apply_patch', kind: 'edit'),
      _thought('s2', '再验证'),
      _tool('t4', 'grep', kind: 'search'),
      const ChatItem(id: 'a1', role: MessageRole.assistant, text: '完成'),
      _thought('s3', '最后思考'),
    ]);

    expect(timeline, hasLength(4));
    expect(timeline[0], isA<ChatItem>());
    expect(timeline[2], isA<ChatItem>());
    final first = timeline[1] as ChatActivityGroup;
    expect(first.items.map((item) => item.id), [
      's1',
      't1',
      't2',
      't3',
      's2',
      't4',
    ]);
    expect(first.toolCount, 4);
    expect(first.thoughtCount, 2);
    expect(first.summary, '执行了命令，已读取文件，修改了文件等');
    expect(
      first.detail,
      '4 个工具调用 · 1 条命令 · 1 个读取 · 1 个修改 · 1 次搜索 · 2 段分析 · 点击展开',
    );
    final last = timeline[3] as ChatActivityGroup;
    expect(last.summary, '已完成分析');
    expect(last.toolCount, 0);
  });

  test('工具类别来自 name 或 ACP kind，未知工具仍回退到原文标题', () {
    final group = ChatActivityGroup([
      _tool('t1', 'pwsh'),
      _tool('t2', 'mystery_tool', title: 'mystery_tool', kind: 'execute'),
      _tool('t3', 'apply_patch'),
    ]);
    expect(group.summary, '执行了命令并修改了文件');

    expect(displayToolTitle(_tool('t4', 'pwsh')), '执行命令');
    expect(displayToolTitle(_tool('t5', 'apply_patch')), '修改文件');
    expect(displayToolDoneTitle(_tool('t4', 'pwsh')), '执行了命令');
    expect(displayToolDoneTitle(_tool('t5', 'apply_patch')), '修改了文件');
    expect(
      displayToolTitle(
        const ChatItem(
          id: 't6',
          role: MessageRole.tool,
          text: '读取 README.md\n状态：completed',
        ),
      ),
      '读取 README.md',
    );
  });

  test('折叠不改变原始消息顺序，单个活动组也能正确计数', () {
    final timeline = buildChatTimeline([
      _tool('t1', 'write'),
      _thought('s1', '思考'),
      _tool('t2', 'team_task_create'),
      _tool('t3', 'create_goal'),
    ]);
    expect(timeline, hasLength(1));
    final group = timeline.single as ChatActivityGroup;
    expect(group.items, hasLength(4));
    expect(group.summary, '修改了文件，已协调子智能体，更新了计划');
    expect(group.detail, '3 个工具调用 · 1 个修改 · 1 次子任务 · 1 段分析 · 点击展开');
  });
}
