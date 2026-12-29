import 'models.dart';

const Map<String, String> _toolTitles = {
  'pwsh': '执行命令',
  'bash': '执行命令',
  'terminal': '执行命令',
  'shell': '执行命令',
  'cmd': '执行命令',
  'read': '读取文件',
  'read_file': '读取文件',
  'read_image': '查看图片',
  'write': '写入文件',
  'write_file': '写入文件',
  'apply_patch': '修改文件',
  'edit': '修改文件',
  'edit_file': '修改文件',
  'grep': '搜索代码',
  'glob': '查找文件',
  'list': '查看目录',
  'todo_write': '更新计划',
  'create_goal': '更新目标',
  'update_goal': '更新目标',
  'get_goal': '查看目标',
  'team_task_create': '创建子任务',
  'team_task_list': '查看子任务',
  'team_task_get': '查看子任务',
  'team_task_update': '更新子任务',
  'subagent': '启动子任务',
  'list_agents': '查看子任务',
  'wait_agent': '等待子任务',
  'send_message': '发送协作消息',
  'present': '交付文件',
  'job_list': '查看后台任务',
  'job_output': '查看后台任务',
  'job_kill': '停止后台任务',
  'load_workspace_dependencies': '查看工作区依赖',
  'working_directory': '查看工作目录',
  'structured_output': '提交结构化结果',
  'web_search': '搜索网页',
  'web_fetch': '读取网页',
  'ask_user_question': '询问用户',
};

const Map<String, String> _toolCategories = {
  'pwsh': 'execute',
  'bash': 'execute',
  'terminal': 'execute',
  'shell': 'execute',
  'cmd': 'execute',
  'read': 'read',
  'read_file': 'read',
  'read_image': 'read',
  'list': 'read',
  'write': 'edit',
  'write_file': 'edit',
  'apply_patch': 'edit',
  'edit': 'edit',
  'edit_file': 'edit',
  'grep': 'search',
  'glob': 'search',
  'web_search': 'search',
  'web_fetch': 'read',
  'todo_write': 'plan',
  'create_goal': 'plan',
  'update_goal': 'plan',
  'get_goal': 'plan',
  'team_task_create': 'task',
  'team_task_list': 'task',
  'team_task_get': 'task',
  'team_task_update': 'task',
  'subagent': 'task',
  'list_agents': 'task',
  'wait_agent': 'task',
  'send_message': 'task',
  'job_list': 'task',
  'job_output': 'task',
  'job_kill': 'execute',
  'load_workspace_dependencies': 'read',
  'working_directory': 'read',
  'structured_output': 'other',
};

String? _mappedToolTitle(String value) {
  final raw = value.trim().toLowerCase();
  if (raw.isEmpty) return null;
  if (_toolTitles.containsKey(raw)) return _toolTitles[raw];
  // ACP 有时给的是命令路径或带参数的字符串，取出首个词再匹配。
  final first = raw.split(RegExp(r'[\s(/\\]+')).first;
  return _toolTitles[first];
}

/// 手机端不能把 pwsh/apply_patch 这样的内部工具名原样当面展示。
String displayToolTitle(ChatItem item) {
  final meta = asMap(item.meta);
  final mappedMeta = _mappedToolTitle('${meta['name'] ?? ''}');
  if (mappedMeta != null) return mappedMeta;
  final end = item.text.indexOf('\n');
  final first = (end < 0 ? item.text : item.text.substring(0, end)).trim();
  return _mappedToolTitle(first) ?? (first.isEmpty ? '工具调用' : first);
}

String? _toolStateLabel(ChatItem item) {
  if (item.role != MessageRole.tool) return null;
  // 正常完成的工具不需要解析命令名，尤其是有大量终端输出的历史分组。
  bool command() => toolCategory(item) == 'execute';
  return switch (item.meta?['status']) {
    'failed' => command() ? '命令执行失败' : '工具调用失败',
    'cancelled' || 'canceled' => command() ? '命令已取消' : '工具调用已取消',
    'pending' || 'in_progress' => command() ? '正在处理命令' : '正在处理工具请求',
    _ => null,
  };
}

/// DSH 桌面端「已完成」态的活动文案：执行了命令 / 已读取文件 / 修改了文件 …
String displayToolDoneTitle(ChatItem item) {
  final state = _toolStateLabel(item);
  if (state != null) return state;
  final meta = asMap(item.meta);
  final raw = '${meta['name'] ?? ''}'.trim().toLowerCase();
  final direct = _toolDoneTitles[raw];
  if (direct != null) return direct;
  final first = raw.split(RegExp(r'[\s(/\\]+')).first;
  if (_toolDoneTitles[first] != null) return _toolDoneTitles[first]!;
  return switch (toolCategory(item)) {
    'execute' => '执行了命令',
    'read' => '已读取文件',
    'edit' => '修改了文件',
    'search' => '已搜索代码',
    'task' => '已协调子智能体',
    'plan' => '更新了计划',
    _ => '已调用工具',
  };
}

const Map<String, String> _toolDoneTitles = {
  'pwsh': '执行了命令',
  'bash': '执行了命令',
  'terminal': '执行了命令',
  'shell': '执行了命令',
  'cmd': '执行了命令',
  'read': '已读取文件',
  'read_file': '已读取文件',
  'read_image': '已读取图片',
  'list': '已读取文件',
  'write': '已写入文件',
  'write_file': '已写入文件',
  'apply_patch': '修改了文件',
  'edit': '修改了文件',
  'edit_file': '修改了文件',
  'grep': '已搜索代码',
  'glob': '已搜索代码',
  'web_search': '已搜索网页',
  'web_fetch': '已访问网页',
  'todo_write': '更新了计划',
  'create_goal': '更新了计划',
  'update_goal': '更新了计划',
  'get_goal': '更新了计划',
  'team_task_create': '已协调子智能体',
  'team_task_list': '已协调子智能体',
  'team_task_get': '已协调子智能体',
  'team_task_update': '已协调子智能体',
  'subagent': '已协调子智能体',
  'list_agents': '已协调子智能体',
  'wait_agent': '已协调子智能体',
  'send_message': '已协调子智能体',
  'job_list': '已调用工具',
  'job_output': '已调用工具',
  'job_kill': '执行了命令',
  'present': '已调用工具',
  'structured_output': '已调用工具',
  'ask_user_question': '向用户提出了问题',
};

String toolCategory(ChatItem item) {
  final meta = asMap(item.meta);
  final name = '${meta['name'] ?? ''}'.trim().toLowerCase();
  final direct = _toolCategories[name];
  if (direct != null) return direct;
  final kind = '${meta['kind'] ?? ''}'.trim().toLowerCase();
  switch (kind) {
    case 'execute':
    case 'run':
    case 'shell':
    case 'terminal':
      return 'execute';
    case 'read':
    case 'fetch':
      return 'read';
    case 'edit':
    case 'write':
    case 'delete':
      return 'edit';
    case 'search':
      return 'search';
    case 'task':
    case 'agent':
      return 'task';
    case 'plan':
      return 'plan';
  }
  final title = displayToolTitle(item).toLowerCase();
  if (title.contains('命令') ||
      title.contains('终端') ||
      title.contains('pwsh') ||
      title.contains('bash') ||
      title.contains('shell')) {
    return 'execute';
  }
  if (title.contains('修改') ||
      title.contains('写入') ||
      title.contains('编辑') ||
      title.contains('patch')) {
    return 'edit';
  }
  if (title.contains('读取') || title.contains('文件')) return 'read';
  if (title.contains('搜索') || title.contains('查找') || title.contains('grep')) {
    return 'search';
  }
  if (title.contains('子任务') || title.contains('协作')) return 'task';
  if (title.contains('计划') || title.contains('目标')) return 'plan';
  return 'other';
}

/// 与桌面端的步骤活动图标对齐。参数是 [toolCategory] 的返回值。
String toolIconName(String category) => switch (category) {
  'execute' => 'terminal',
  'read' => 'file',
  'edit' => 'edit',
  'search' => 'search',
  'task' => 'subagent',
  'plan' => 'plan',
  _ => 'tool',
};

/// 一段连续的思考 + 工具调用。桌面端把它们折叠成「执行了命令，已读取文件」这类
/// 进度摘要；手机端也按同样的粒度折叠，点击才展开原始工具详情。
class ChatActivityGroup {
  ChatActivityGroup(List<ChatItem> items)
    : assert(items.isNotEmpty),
      items = List<ChatItem>.unmodifiable(items);

  final List<ChatItem> items;

  String get key => items.first.id;
  bool get hasTool => items.any((item) => item.role == MessageRole.tool);
  bool get hasThought => items.any((item) => item.role == MessageRole.system);
  int get thoughtCount =>
      items.where((item) => item.role == MessageRole.system).length;
  int get toolCount =>
      items.where((item) => item.role == MessageRole.tool).length;

  bool get hasRetry => items.any((item) => item.role == MessageRole.retry);

  late final Map<String, int> _categoryCounts = _countCategories();

  Map<String, int> _countCategories() {
    final counts = <String, int>{};
    for (final item in items) {
      if (item.role != MessageRole.tool) continue;
      final category = toolCategory(item);
      counts[category] = (counts[category] ?? 0) + 1;
    }
    return counts;
  }

  String _doneLabel(String category) => switch (category) {
    'execute' => '执行了命令',
    'read' => '已读取文件',
    'edit' => '修改了文件',
    'search' => '已搜索代码',
    'task' => '已协调子智能体',
    'plan' => '更新了计划',
    'other' => '已调用工具',
    _ => '已调用工具',
  };

  /// 复刻 DSH 桌面端 processTitle：按出现量取前三个活动类别，不带次数；
  /// 例如「已调用工具，已读取文件，执行了命令等」。没有工具时显示「已完成分析」。
  bool get processingTool => items.any(
    (item) =>
        item.role == MessageRole.tool &&
        const {'pending', 'in_progress'}.contains(item.meta?['status']),
  );

  late final String summary = _summary();

  String _summary() {
    final tools = items.where((item) => item.role == MessageRole.tool);
    final states = tools.map(_toolStateLabel).whereType<String>().toList();
    if (states.isNotEmpty) {
      if (toolCount == 1) return states.single;
      final failed = tools
          .where((item) => item.meta?['status'] == 'failed')
          .length;
      final cancelled = tools
          .where(
            (item) =>
                const {'cancelled', 'canceled'}.contains(item.meta?['status']),
          )
          .length;
      return [
        '$toolCount 次工具调用',
        if (failed > 0) '$failed 次失败',
        if (cancelled > 0) '$cancelled 次取消',
        if (processingTool) '处理中',
      ].join(' · ');
    }
    final counts = _categoryCounts;
    if (counts.isEmpty) return hasThought ? '已完成分析' : '执行过程';
    final ranked = counts.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        if (byCount != 0) return byCount;
        return _categoryRank(a.key).compareTo(_categoryRank(b.key));
      });
    final labels = ranked
        .take(3)
        .map((entry) => _doneLabel(entry.key))
        .toList();
    if (labels.length == 1) return labels.first;
    if (labels.length == 2) {
      final first = labels[0];
      final second = labels[1];
      const prefix = '已';
      final shared = first.startsWith(prefix) && second.startsWith(prefix);
      return '$first并${shared ? second.substring(prefix.length) : second}';
    }
    final title = labels.join('，');
    return ranked.length > 3 ? '$title等' : title;
  }

  String get detail {
    final counts = _categoryCounts;
    final parts = <String>[
      if (toolCount > 0) '$toolCount 个工具调用',
      if ((counts['execute'] ?? 0) > 0) '${counts['execute']} 条命令',
      if ((counts['read'] ?? 0) > 0) '${counts['read']} 个读取',
      if ((counts['edit'] ?? 0) > 0) '${counts['edit']} 个修改',
      if ((counts['search'] ?? 0) > 0) '${counts['search']} 次搜索',
      if ((counts['task'] ?? 0) > 0) '${counts['task']} 次子任务',
      if (thoughtCount > 0) '$thoughtCount 段分析',
    ];
    return '${parts.join(' · ')} · 点击展开';
  }
}

int _categoryRank(String category) {
  const order = ['other', 'execute', 'read', 'edit', 'search', 'task', 'plan'];
  final index = order.indexOf(category);
  return index < 0 ? order.length : index;
}

/// 将消息流折叠为「单条消息」和「连续活动组」。不改变 ChatProjector 的数据，
/// 因此实时更新、审批、重连恢复的语义不受影响。
List<Object> buildChatTimeline(List<ChatItem> messages) {
  final output = <Object>[];
  final pending = <ChatItem>[];
  void flush() {
    if (pending.isEmpty) return;
    output.add(ChatActivityGroup(pending));
    pending.clear();
  }

  for (final item in messages) {
    if (item.role == MessageRole.tool || item.role == MessageRole.system) {
      pending.add(item);
    } else {
      flush();
      output.add(item);
    }
  }
  flush();
  return output;
}
