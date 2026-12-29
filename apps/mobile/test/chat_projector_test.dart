import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_remote/chat_projector.dart';
import 'package:dsh_remote/models.dart';

void main() {
  test('原生历史完整回复分开，实时同文提示按消息 ID 去重', () {
    final p = ChatProjector();
    p.loadRemoteHistory([
      for (final text in ['第一条', '第二条'])
        {
          'kind': 'update',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': [
              {'type': 'text', 'text': text},
            ],
          },
        },
    ]);
    for (final id in ['1', '1', '2']) {
      p.applyAcpUpdate({
        'sessionUpdate': 'user_message',
        'messageId': id,
        'content': [
          {'type': 'text', 'text': '继续'},
        ],
      });
      if (id == '1' && p.project().length == 3) {
        p.applyAcpUpdate({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': '完成'},
        });
      }
    }
    expect(p.project().map((m) => m.text), ['第一条', '第二条', '继续', '完成', '继续']);
  });

  test('同名计划只更新当前轮，不覆盖历史位置', () {
    final p = ChatProjector();
    for (final text in ['第一轮', '第二轮']) {
      p.addLocalUser(text);
      p.applyAcpUpdate({'sessionUpdate': 'plan', 'content': '计划$text'});
    }
    expect(p.project().map((m) => m.text), ['第一轮', '计划第一轮', '第二轮', '计划第二轮']);
  });

  test('projects ACP assistant and tool updates', () {
    final projector = ChatProjector();
    projector.addLocalUser('修复测试');
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '已经完成'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'call-1',
      'title': '运行测试',
      'status': 'in_progress',
    });
    final items = projector.project();
    expect(
      items.map((item) => item.role),
      containsAll([MessageRole.user, MessageRole.assistant, MessageRole.tool]),
    );
    expect(items.any((item) => item.text.contains('已经完成')), isTrue);
  });

  test('工具调用更新合并到同一张卡片', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'call-9',
      'title': '读取文件',
      'status': 'in_progress',
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'call-9',
      'title': '读取完成',
      'status': 'completed',
      'content': 'ok',
    });
    final tools = projector
        .project()
        .where((item) => item.role == MessageRole.tool)
        .toList();
    expect(tools.length, 1);
    expect(tools.single.id, 'acp-tool-call-9');
    expect(tools.single.text, contains('读取文件'));
    expect(tools.single.text, contains('读取完成'));
  });

  test('工具调用中的嵌套截图与终端结果进入同一张卡片', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'browser-1',
      'title': '检查页面',
      'status': 'in_progress',
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'browser-1',
      'title': '页面截图',
      'status': 'completed',
      'content': [
        {
          'type': 'content',
          'content': {
            'type': 'image',
            'mimeType': 'image/png',
            'data': 'AQID',
            'name': 'screen.png',
          },
        },
        {'type': 'terminal', 'terminalId': 'term-7'},
      ],
    });

    final tool = projector.project().singleWhere(
      (item) => item.role == MessageRole.tool,
    );
    expect(tool.text, contains('终端输出 · term-7'));
    expect(tool.media, hasLength(1));
    expect(tool.media.single.name, 'screen.png');
    expect(tool.media.single.data, 'AQID');
  });

  test('ACP v2 终端快照、增量输出与退出码回填工具卡片', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'tests-1',
      'title': '运行测试',
      'status': 'in_progress',
      'content': [
        {'type': 'terminal', 'terminalId': 'term-tests'},
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'terminal_update',
      'terminalId': 'term-tests',
      'command': 'npm test',
      'cwd': '/workspace',
      'output': {'data': 'cnVubmluZwo='},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'terminal_output_chunk',
      'terminalId': 'term-tests',
      'data': 'cGFzc2VkCg==',
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'terminal_update',
      'terminalId': 'term-tests',
      'exitStatus': {'exitCode': 0, 'signal': null},
    });

    final tool = projector.project().singleWhere(
      (item) => item.id == 'acp-tool-tests-1',
    );
    expect(tool.text, contains(r'$ npm test'));
    expect(tool.text, contains('目录：/workspace'));
    expect(tool.text, contains('running'));
    expect(tool.text, contains('passed'));
    expect(tool.text, contains('退出码：0'));
  });

  test('ACP 精确停止能力仅在工具和终端仍运行时投影', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'cancel-work',
      'title': '运行检查',
      'status': 'in_progress',
      'capabilities': {'cancel': <String, dynamic>{}},
      'content': [
        {'type': 'terminal', 'terminalId': 'cancel-terminal'},
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'terminal_update',
      'terminalId': 'cancel-terminal',
      'capabilities': {'cancel': <String, dynamic>{}},
    });

    var tool = projector.project().single;
    expect(tool.meta?['cancellableTool'], isTrue);
    expect(tool.meta?['cancellableTerminalIds'], ['cancel-terminal']);

    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'cancel-work',
      'status': 'completed',
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'terminal_update',
      'terminalId': 'cancel-terminal',
      'exitStatus': {'exitCode': 0, 'signal': null},
    });

    tool = projector.project().single;
    expect(tool.meta?['cancellableTool'], isFalse);
    expect(tool.meta?['cancellableTerminalIds'], isEmpty);
  });

  test('ACP v2 工具内容块先增量追加，完整更新后按协议替换', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'stream-1',
      'title': '检查文件',
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': '第一段'},
        },
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_content_chunk',
      'toolCallId': 'stream-1',
      'content': {
        'type': 'content',
        'content': {'type': 'text', 'text': '第二段'},
      },
    });
    expect(
      projector.project().single.text,
      allOf(contains('第一段'), contains('第二段')),
    );

    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'stream-1',
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': '最终结果'},
        },
      ],
    });
    final replaced = projector.project().single.text;
    expect(replaced, contains('最终结果'));
    expect(replaced, isNot(contains('第一段')));
    expect(replaced, isNot(contains('第二段')));
  });

  test('ACP v2 diff 使用结构化 changes 展示路径并保留可渲染补丁', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'edit-1',
      'title': '修改配置',
      'status': 'completed',
      'content': [
        {
          'type': 'diff',
          'changes': [
            {
              'operation': 'move',
              'oldPath': '/repo/old.json',
              'path': '/repo/new.json',
              'fileType': 'text',
            },
            {
              'operation': 'modify',
              'path': '/repo/app.dart',
              'fileType': 'text',
            },
          ],
          'patch': {'format': 'git_patch', 'text': '@@ -1 +1 @@\n-old\n+new\n'},
        },
      ],
    });

    final tool = projector.project().single;
    expect(tool.text, contains('移动：/repo/old.json → /repo/new.json'));
    expect(tool.text, contains('修改：/repo/app.dart'));
    expect(tool.text, contains('@@ -1 +1 @@'));
  });

  test('ACP v2 工具 rawOutput 与 locations 遵循补丁语义展示测试摘要', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'test-summary',
      'title': '运行测试',
      'status': 'in_progress',
      'locations': [
        {'path': '/repo/test/widget_test.dart', 'line': 42},
      ],
      'rawOutput': {'passed': 18, 'failed': 1, 'skipped': 2},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'test-summary',
      'status': 'failed',
    });

    var tool = projector.project().single;
    expect(tool.text, contains('/repo/test/widget_test.dart:42'));
    expect(tool.text, contains('"passed": 18'));
    expect(tool.text, contains('"failed": 1'));

    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'test-summary',
      'locations': null,
      'rawOutput': null,
    });
    tool = projector.project().single;
    expect(tool.text, isNot(contains('/repo/test/widget_test.dart')));
    expect(tool.text, isNot(contains('"passed": 18')));
  });

  test('思考过程进入 system 角色', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_thought_chunk',
      'content': {'type': 'text', 'text': '先检查日志'},
    });
    final items = projector.project();
    expect(items.single.role, MessageRole.system);
    expect(items.single.text, '先检查日志');
  });

  test('连续 ACP 回复 chunk 合并为同一条 Codex 式消息', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'answer-1',
      'content': {'type': 'text', 'text': '已经'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'answer-1',
      'content': {'type': 'text', 'text': '完成'},
    });

    final replies = projector
        .project()
        .where((item) => item.role == MessageRole.assistant)
        .toList();
    expect(replies, hasLength(1));
    expect(replies.single.id, 'acp-message-answer-1');
    expect(replies.single.text, '已经完成');
  });

  test('工具调用形成回复流边界，后续文本不会拼回旧气泡', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '先检查'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'boundary-tool',
      'title': '读取日志',
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '发现问题'},
    });

    final items = projector.project();
    expect(items.map((item) => item.role), [
      MessageRole.assistant,
      MessageRole.tool,
      MessageRole.assistant,
    ]);
    expect(items.first.text, '先检查');
    expect(items.last.text, '发现问题');
  });

  test('不同 messageId 的连续回复保持为两条消息', () {
    final projector = ChatProjector();
    for (final id in ['one', 'two']) {
      projector.applyAcpUpdate({
        'sessionUpdate': 'agent_message_chunk',
        'messageId': id,
        'content': {'type': 'text', 'text': id},
      });
    }

    expect(
      projector.project().where((item) => item.role == MessageRole.assistant),
      hasLength(2),
    );
  });

  test('连续思考 chunk 合并但不会与正式回复混合', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_thought_chunk',
      'content': {'type': 'text', 'text': '检查'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_thought_chunk',
      'content': {'type': 'text', 'text': '日志'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '结论'},
    });

    final items = projector.project();
    expect(items, hasLength(2));
    expect(items.first.role, MessageRole.system);
    expect(items.first.text, '检查日志');
    expect(items.last.role, MessageRole.assistant);
  });

  test('恢复历史时按 user/update 条目重建时间线', () {
    final projector = ChatProjector();
    projector.loadRemoteHistory([
      {'kind': 'user', 'text': '你好'},
      {
        'kind': 'update',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': '你好，需要什么帮助？'},
        },
      },
    ]);
    final items = projector.project();
    expect(items.map((item) => item.role), [
      MessageRole.user,
      MessageRole.assistant,
    ]);
    expect(items.last.text, '你好，需要什么帮助？');
  });

  test('Bridge rewind tombstone 删除最近提示及其后历史', () {
    final projector = ChatProjector();
    projector.loadRemoteHistory([
      {'kind': 'user', 'text': '保留的提示'},
      {
        'kind': 'update',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': '保留的回答'},
        },
      },
      {'kind': 'user', 'text': '需要修改的提示'},
      {
        'kind': 'update',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': '应被删除的回答'},
        },
      },
      {'kind': 'rewind', 'cursorId': 'before:turn-2'},
      {'kind': 'user', 'text': '修改后的提示'},
    ]);

    final text = projector.project().map((item) => item.text).toList();
    expect(text, ['保留的提示', '保留的回答', '修改后的提示']);
  });

  test('reset 清空本地投影状态', () {
    final projector = ChatProjector();
    projector.addLocalUser('a');
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': 'b'},
    });
    expect(projector.project(), isNotEmpty);
    projector.reset();
    expect(projector.project(), isEmpty);
  });

  test('空内容块不产生空气泡', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': ''},
    });
    expect(projector.project(), isEmpty);
  });

  test('ACP 图片内容块保留在聊天时间线且不产生空文本', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {
        'type': 'image',
        'mimeType': 'image/png',
        'name': 'result.png',
        'data': 'AQID',
      },
    });

    final item = projector.project().single;
    expect(item.role, MessageRole.assistant);
    expect(item.text, isEmpty);
    expect(item.media.single.name, 'result.png');
  });

  test('原生 Steer 的 user_message 回声不会重复本地消息', () {
    final projector = ChatProjector();
    projector.addLocalUser('改查重连路径');
    projector.applyAcpUpdate({
      'sessionUpdate': 'user_message',
      'messageId': 'steer-1',
      'content': [
        {'type': 'text', 'text': '改查重连路径'},
      ],
    });
    expect(
      projector.project().where((item) => item.role == MessageRole.user),
      hasLength(1),
    );

    projector.applyAcpUpdate({
      'sessionUpdate': 'user_message',
      'messageId': 'remote-2',
      'content': [
        {'type': 'text', 'text': '另一个客户端的纠偏'},
      ],
    });
    expect(
      projector.project().where((item) => item.role == MessageRole.user),
      hasLength(2),
    );
  });

  test('ACP v1 checklist 计划更新同一张计划卡片', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'plan',
      'entries': [
        {'content': '检查实现', 'priority': 'high', 'status': 'pending'},
        {'content': '运行测试', 'priority': 'medium', 'status': 'in_progress'},
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'plan',
      'entries': [
        {'content': '检查实现', 'priority': 'high', 'status': 'completed'},
        {'content': '运行测试', 'priority': 'medium', 'status': 'completed'},
      ],
    });

    final plans = projector
        .project()
        .where((item) => item.role == MessageRole.plan)
        .toList();
    expect(plans, hasLength(1));
    expect(plans.single.text, contains('☑ 检查实现 · high'));
    expect(plans.single.text, contains('☑ 运行测试 · medium'));
  });

  test('ACP v2 markdown 计划可替换并移除', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'plan_update',
      'plan': {
        'type': 'markdown',
        'planId': 'plan-1',
        'content': '## 实施计划\n\n1. 修改代码',
      },
    });
    expect(projector.project().single.role, MessageRole.plan);
    expect(projector.project().single.text, contains('实施计划'));

    projector.applyAcpUpdate({
      'sessionUpdate': 'plan_removed',
      'planId': 'plan-1',
    });
    expect(projector.project(), isEmpty);
  });

  test('ACP 压缩摘要按 compactionId 原位创建、替换、追加和清空', () {
    final projector = ChatProjector();
    projector.addLocalUser('先完成这个任务');
    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_summary_chunk',
      'compactionId': 'compact-1',
      'content': {'type': 'text', 'text': '旧上下文'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '中间消息'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_update',
      'compactionId': 'compact-1',
      'status': 'completed',
      'summary': [
        {'type': 'text', 'text': '新摘要'},
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_summary_chunk',
      'compactionId': 'compact-1',
      'content': {'type': 'text', 'text': '，继续保留'},
    });

    final items = projector.project();
    final compacted = items.singleWhere(
      (item) => item.role == MessageRole.compaction,
    );
    expect(compacted.text, '新摘要，继续保留');
    expect(compacted.meta?['status'], 'completed');
    expect(items.indexOf(compacted), 1, reason: '后续更新不得移动压缩卡片的位置');

    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_update',
      'compactionId': 'compact-1',
      'summary': null,
    });
    expect(
      projector
          .project()
          .singleWhere((item) => item.role == MessageRole.compaction)
          .text,
      isEmpty,
    );
  });

  test('ACP 压缩失败采用补丁语义保留摘要并展示错误', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_update',
      'compactionId': 'compact-error',
      'status': 'in_progress',
      'summary': [
        {'type': 'text', 'text': '已收集的摘要'},
      ],
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'compaction_update',
      'compactionId': 'compact-error',
      'status': 'failed',
      'error': '上下文服务不可用',
    });

    final compacted = projector.project().single;
    expect(compacted.text, '已收集的摘要');
    expect(compacted.meta?['status'], 'failed');
    expect(compacted.meta?['error'], '上下文服务不可用');
  });

  test('ACP notice 投影为独立通知且不会伪装成聊天消息', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'notice',
      'level': 'warning',
      'title': '需要关注',
      'message': '凭据即将过期',
    });

    final notice = projector.project().single;
    expect(notice.role, MessageRole.notice);
    expect(notice.text, '凭据即将过期');
    expect(notice.meta?['title'], '需要关注');
    expect(notice.meta?['level'], 'warning');
  });

  test('ACP subagent_update 按子会话原位更新任务卡片', () {
    final projector = ChatProjector();
    projector.applyAcpUpdate({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'child-1',
      'title': '测试调查',
      'description': '定位失败用例',
      'state': {'state': 'running'},
    });
    projector.applyAcpUpdate({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'child-1',
      'state': {'state': 'requires_action'},
    });
    projector.applySubagentChildUpdate('child-1', {
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'child-message-1',
      'content': {'type': 'text', 'text': '发现时区边界问题'},
    });

    final child = projector.project().single;
    expect(child.role, MessageRole.subagent);
    expect(child.text, contains('测试调查'));
    expect(child.text, contains('requires_action'));
    expect(child.text, contains('回复：发现时区边界问题'));
    expect(asMap(child.meta?['state'])['state'], 'requires_action');
  });

  test('native history preserves timestamps and projects model retry rows', () {
    final projector = ChatProjector();
    projector.loadRemoteHistory([
      {
        'at': 1000,
        'kind': 'user',
        'text': 'hello',
        'content': [
          {'type': 'text', 'text': 'hello'},
        ],
      },
      {
        'at': 1100,
        'kind': 'update',
        'update': {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'c1',
          'title': '执行命令',
          'name': 'pwsh',
          'kind': 'execute',
          'status': 'in_progress',
          'content': {'command': 'dir'},
        },
      },
      {
        'at': 1200,
        'kind': 'update',
        'update': {
          'sessionUpdate': 'model_retry',
          'retryId': 'r1',
          'retry': 2,
          'maxRetries': 5,
          'delayMs': 600,
        },
      },
      {
        'at': 1300,
        'kind': 'update',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'm1',
          'content': {'type': 'text', 'text': 'done'},
        },
      },
      {
        'at': 1400,
        'kind': 'update',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'm1',
          'content': {'type': 'text', 'text': '!'},
        },
      },
    ]);

    final items = projector.project();
    expect(items.map((item) => item.role), [
      MessageRole.user,
      MessageRole.tool,
      MessageRole.retry,
      MessageRole.assistant,
    ]);
    expect(items[0].at, 1000);
    expect(items[1].at, 1100);
    expect(items[2].at, 1200);
    expect(items[2].meta?['retry'], 2);
    expect(items[2].meta?['maxRetries'], 5);
    expect(items[3].at, 1300, reason: 'merged stream keeps first chunk time');
    expect(items[3].text, 'done!');
  });
}
