import 'dart:convert';

import 'models.dart';

class ChatProjector {
  final List<Map<String, dynamic>> _events = [];
  final Map<String, String> _liveText = {};
  final List<ChatItem> _acpItems = [];
  final Map<String, Map<String, dynamic>> _toolStates = {};
  final Map<String, Map<String, dynamic>> _terminalStates = {};

  final Set<String> _seenUsers = {};
  String? _pendingEcho;
  int _turn = 0;

  void reset() {
    _seenUsers.clear();
    _pendingEcho = null;
    _turn = 0;
    _earliestTurn = 0;
    _events.clear();
    _liveText.clear();
    _acpItems.clear();
    _toolStates.clear();
    _terminalStates.clear();
  }

  void addLocalUser(
    String text, {
    List<ChatMedia> media = const [],
    int at = 0,
    bool local = true,
    String? promptId,
    String messageId = '',
  }) {
    if (messageId.isNotEmpty && !_seenUsers.add(messageId)) return;
    _turn++;
    final id = promptId != null
        ? 'prompt-$promptId'
        : messageId.isEmpty
        ? 'user-$_turn-${DateTime.now().microsecondsSinceEpoch}'
        : 'acp-user-$messageId';
    _pendingEcho = local ? id : null;
    _acpItems.add(
      ChatItem(
        id: id,
        role: MessageRole.user,
        text: text,
        media: media,
        at: at > 0 ? at : DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void rejectLocalPrompt(String promptId) {
    final id = 'prompt-$promptId';
    if (_pendingEcho == id) _pendingEcho = null;
    // 已有后续结果时保留上下文；只撤回尚未产生回复的本地回显。
    if (_acpItems.isNotEmpty && _acpItems.last.id == id) _acpItems.removeLast();
  }

  /// 真正的 session rewind 会删除最近一条用户提示及其后的所有对话。
  /// Bridge 缓存用同样的投影规则处理 tombstone，避免断线后重放已删除内容。
  void rewindLatestUser() {
    final itemIndex = _acpItems.lastIndexWhere(
      (item) => item.role == MessageRole.user,
    );
    if (itemIndex >= 0) {
      _seenUsers.removeWhere((id) => 'acp-user-$id' == _acpItems[itemIndex].id);
      _pendingEcho = null;
      _acpItems.removeRange(itemIndex, _acpItems.length);
    } else {
      final eventIndex = _events.lastIndexWhere(
        (event) => event['type'] == 'user/message',
      );
      if (eventIndex >= 0) _events.removeRange(eventIndex, _events.length);
    }
    _liveText.clear();
  }

  // Build older rows separately so pending replies, streamed text and the live
  // turn stay intact. A tool may start on one page and finish on the next.
  int _earliestTurn = 0;

  int prependRemoteHistory(List<dynamic> entries) {
    final older = ChatProjector();
    _earliestTurn -=
        entries.where((row) => asMap(row)['kind'] == 'user').length + 1;
    older._turn = _earliestTurn;
    older._readHistory(entries);
    _seenUsers.addAll(older._seenUsers);
    for (final tool in older._toolStates.entries) {
      final current = _toolStates[tool.key];
      if (current == null) {
        _toolStates[tool.key] = tool.value;
      } else {
        _toolStates[tool.key] = {
          ...tool.value,
          ...current,
          if (tool.value['initialTitle'] != null)
            'initialTitle': tool.value['initialTitle'],
        };
        _renderTool(tool.key);
      }
    }
    final ids = _acpItems.map((item) => item.id).toSet();
    final prefix = older._acpItems.where((item) => ids.add(item.id)).toList();
    _acpItems.insertAll(0, prefix);
    return prefix.length;
  }

  void loadRemoteHistory(List<dynamic> entries) {
    reset();
    _readHistory(entries);
  }

  void _readHistory(List<dynamic> entries) {
    for (final raw in entries) {
      final entry = asMap(raw);
      if (entry['kind'] == 'user') {
        addLocalUser(
          '${entry['text'] ?? ''}',
          media: contentMedia(entry['content']),
          local: false,
          messageId: '${entry['messageId'] ?? ''}',
          at: (entry['at'] as num?)?.toInt() ?? 0,
        );
      }
      if (entry['kind'] == 'rewind') rewindLatestUser();
      if (entry['kind'] == 'update') {
        applyAcpUpdate(
          asMap(entry['update']),
          at: (entry['at'] as num?)?.toInt() ?? 0,
        );
      }
    }
  }

  // 旧 Bridge 的原生日志整条回复是内容数组，流式 ACP 则逐块发送。
  void _appendAcpChunk({
    required MessageRole role,
    required String text,
    required List<ChatMedia> media,
    required Map<String, dynamic> update,
    int at = 0,
  }) {
    if (text.isEmpty && media.isEmpty) return;
    _pendingEcho = null;
    final effectiveAt = at > 0
        ? at
        : (update['at'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch;
    final explicitId = '${update['messageId'] ?? ''}'.trim();
    final messageId = explicitId.isEmpty && update['content'] is List
        ? 'native-${_acpItems.length}-$effectiveAt'
        : explicitId;
    final previous = _acpItems.isEmpty ? null : _acpItems.last;
    final previousMessageId = '${previous?.meta?['messageId'] ?? ''}'.trim();
    final sameExplicitMessage =
        messageId.isNotEmpty && previousMessageId == messageId;
    final sameImplicitStream = messageId.isEmpty && previousMessageId.isEmpty;
    if (previous != null &&
        previous.role == role &&
        (sameExplicitMessage || sameImplicitStream)) {
      _acpItems[_acpItems.length - 1] = ChatItem(
        id: previous.id,
        role: previous.role,
        text: '${previous.text}$text',
        streaming: previous.streaming,
        meta: previous.meta,
        media: [...previous.media, ...media],
        at: previous.at > 0 ? previous.at : effectiveAt,
      );
      return;
    }
    final kind = role == MessageRole.system ? 'thought' : 'message';
    _acpItems.add(
      ChatItem(
        id: messageId.isEmpty
            ? 'acp-$kind-${DateTime.now().microsecondsSinceEpoch}'
            : 'acp-$kind-$messageId',
        role: role,
        text: text,
        media: media,
        meta: messageId.isEmpty
            ? null
            : {
                'messageId': messageId,
                if (update['atSeq'] is int) 'atSeq': update['atSeq'],
              },
        at: effectiveAt,
      ),
    );
  }

  void applyAcpUpdate(Map<String, dynamic> update, {int at = 0}) {
    final type = '${update['sessionUpdate'] ?? update['type'] ?? ''}';
    final effectiveAt = at > 0
        ? at
        : (update['at'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch;
    if (type == 'terminal_update' || type == 'terminal_output_chunk') {
      _applyTerminalUpdate(update, append: type == 'terminal_output_chunk');
      return;
    }
    if (type == 'tool_call_content_chunk') {
      _applyToolContentChunk(update, at: effectiveAt);
      return;
    }
    if (type == 'plan' || type == 'plan_update') {
      final body = asMap(update['plan']);
      final source = body.isEmpty ? update : body;
      final planId = '${source['planId'] ?? update['planId'] ?? 'current'}';
      final entries = asList(source['entries'] ?? source['items']);
      var text = '${source['content'] ?? source['markdown'] ?? ''}'.trim();
      if (entries.isNotEmpty) {
        text = entries
            .map((raw) {
              final item = asMap(raw);
              final status = '${item['status'] ?? 'pending'}';
              final marker = switch (status) {
                'completed' => '☑',
                'in_progress' => '◉',
                'cancelled' => '⊘',
                _ => '☐',
              };
              final content = item['content'] is String
                  ? '${item['content']}'
                  : contentText(item['content']);
              final priority = '${item['priority'] ?? ''}';
              return '$marker $content${priority.isEmpty ? '' : ' · $priority'}';
            })
            .join('\n');
      }
      final id = 'acp-plan-$_turn-$planId';
      final item = ChatItem(
        id: id,
        role: MessageRole.plan,
        text: text.isEmpty ? '计划为空' : text,
        meta: source,
        at: effectiveAt,
      );
      final index = _acpItems.indexWhere((existing) => existing.id == id);
      if (index < 0) {
        _acpItems.add(item);
      } else {
        _acpItems[index] = item;
      }
    } else if (type == 'plan_removed') {
      final planId =
          '${update['planId'] ?? asMap(update['plan'])['planId'] ?? 'current'}';
      _acpItems.removeWhere((item) => item.id == 'acp-plan-$_turn-$planId');
    } else if (type == 'compaction_update') {
      final compactionId = '${update['compactionId'] ?? ''}';
      if (compactionId.isEmpty) return;
      final id = 'acp-compaction-$compactionId';
      final index = _acpItems.indexWhere((item) => item.id == id);
      final previous = index < 0 ? null : _acpItems[index];
      final previousMeta = previous?.meta ?? const <String, dynamic>{};
      final hasSummary = update.containsKey('summary');
      final summary = hasSummary
          ? contentText(update['summary'])
          : previous?.text ?? '';
      final meta = <String, dynamic>{
        ...previousMeta,
        'status': update.containsKey('status')
            ? '${update['status'] ?? 'in_progress'}'
            : '${previousMeta['status'] ?? 'in_progress'}',
        if (update.containsKey('error')) 'error': '${update['error'] ?? ''}',
      };
      final item = ChatItem(
        id: id,
        role: MessageRole.compaction,
        text: summary,
        meta: meta,
      );
      if (index < 0) {
        _acpItems.add(item);
      } else {
        _acpItems[index] = item;
      }
    } else if (type == 'compaction_summary_chunk') {
      final compactionId = '${update['compactionId'] ?? ''}';
      if (compactionId.isEmpty) return;
      final id = 'acp-compaction-$compactionId';
      final index = _acpItems.indexWhere((item) => item.id == id);
      final previous = index < 0 ? null : _acpItems[index];
      final chunk = contentText([update['content']]);
      final item = ChatItem(
        id: id,
        role: MessageRole.compaction,
        text: '${previous?.text ?? ''}$chunk',
        meta: previous?.meta ?? const {'status': 'in_progress'},
      );
      if (index < 0) {
        _acpItems.add(item);
      } else {
        _acpItems[index] = item;
      }
    } else if (type == 'notice') {
      final title = '${update['title'] ?? 'DSH 通知'}';
      final body =
          update['message'] ?? update['content'] ?? update['description'];
      final text = body is String ? body : contentText(body);
      _acpItems.add(
        ChatItem(
          id: 'acp-notice-${DateTime.now().microsecondsSinceEpoch}',
          role: MessageRole.notice,
          text: text,
          meta: {...update, 'title': title},
          at: effectiveAt,
        ),
      );
    } else if (type == 'subagent_update') {
      final childSessionId = '${update['sessionId'] ?? ''}';
      if (childSessionId.isEmpty) return;
      _upsertSubagent(childSessionId, update);
    } else if (type == 'user_message') {
      final content = update['content'];
      final text = contentText(content);
      final media = contentMedia(content);
      final lastUserIndex = _acpItems.lastIndexWhere(
        (item) => item.role == MessageRole.user,
      );
      final previous = lastUserIndex < 0 ? null : _acpItems[lastUserIndex];
      final sameMedia =
          previous != null &&
          previous.media.length == media.length &&
          List.generate(
            media.length,
            (index) =>
                previous.media[index].data == media[index].data &&
                previous.media[index].mediaType == media[index].mediaType,
          ).every((same) => same);
      final id = '${update['messageId'] ?? ''}'.trim();
      if (id.isNotEmpty && _seenUsers.contains(id)) return;
      final promptId = update['promptId'];
      if (promptId != null &&
          _acpItems.any((m) => m.id == 'prompt-$promptId')) {
        if (id.isNotEmpty) _seenUsers.add(id);
        if (_pendingEcho == 'prompt-$promptId') _pendingEcho = null;
        return;
      }
      if (previous != null &&
          previous.id == _pendingEcho &&
          previous.text == text &&
          sameMedia) {
        _pendingEcho = null;
        if (id.isNotEmpty) _seenUsers.add(id);
        return;
      }
      addLocalUser(
        text,
        media: media,
        at: effectiveAt,
        local: false,
        messageId: id,
      );
    } else if (type == 'agent_message_chunk' || type == 'agent_thought_chunk') {
      final content = [update['content'] ?? update];
      final text = contentText(content);
      final media = contentMedia(content);
      _appendAcpChunk(
        role: type == 'agent_thought_chunk'
            ? MessageRole.system
            : MessageRole.assistant,
        text: text,
        media: media,
        update: update,
        at: effectiveAt,
      );
    } else if (type == 'model_retry') {
      final retryId = '${update['retryId'] ?? ''}'.trim();
      final retry = (update['retry'] as num?)?.toInt() ?? 0;
      final maxRetries = (update['maxRetries'] as num?)?.toInt() ?? 0;
      if (retry <= 0) return;
      _acpItems.add(
        ChatItem(
          id: retryId.isNotEmpty
              ? 'acp-retry-$retryId'
              : 'acp-retry-$retry-${DateTime.now().microsecondsSinceEpoch}',
          role: MessageRole.retry,
          text: '',
          meta: {...update, if (maxRetries > 0) 'maxRetries': maxRetries},
          at: effectiveAt,
        ),
      );
    } else if (type == 'tool_call' || type == 'tool_call_update') {
      _applyToolUpdate(update, at: effectiveAt);
    }
  }

  void _applyToolUpdate(Map<String, dynamic> update, {int at = 0}) {
    final callId = '${update['toolCallId'] ?? ''}'.trim();
    if (callId.isEmpty) return;
    final state = _toolStates.putIfAbsent(
      callId,
      () => <String, dynamic>{'toolCallId': callId, 'content': <dynamic>[]},
    );
    if (at > 0 && state['at'] == null) state['at'] = at;
    final title = '${update['title'] ?? ''}'.trim();
    if (title.isNotEmpty && '${state['initialTitle'] ?? ''}'.isEmpty) {
      state['initialTitle'] = title;
    }
    for (final key in [
      'title',
      'name',
      'kind',
      'status',
      'locations',
      'rawInput',
      'rawOutput',
      'capabilities',
    ]) {
      if (update.containsKey(key)) {
        if (update[key] == null) {
          state.remove(key);
        } else {
          state[key] = update[key];
        }
      }
    }
    if (update.containsKey('content')) {
      final content = update['content'];
      state['content'] = content == null
          ? <dynamic>[]
          : content is List
          ? List<dynamic>.from(content)
          : <dynamic>[content];
    }
    _renderTool(callId);
  }

  void _applyToolContentChunk(Map<String, dynamic> update, {int at = 0}) {
    final callId = '${update['toolCallId'] ?? ''}'.trim();
    if (callId.isEmpty || !update.containsKey('content')) return;
    final state = _toolStates.putIfAbsent(
      callId,
      () => <String, dynamic>{'toolCallId': callId, 'content': <dynamic>[]},
    );
    if (at > 0 && state['at'] == null) state['at'] = at;
    final content = state['content'] is List
        ? List<dynamic>.from(state['content'] as List)
        : <dynamic>[];
    content.add(update['content']);
    state['content'] = content;
    _renderTool(callId);
  }

  void _applyTerminalUpdate(
    Map<String, dynamic> update, {
    required bool append,
  }) {
    final terminalId = '${update['terminalId'] ?? ''}'.trim();
    if (terminalId.isEmpty) return;
    final state = _terminalStates.putIfAbsent(
      terminalId,
      () => <String, dynamic>{'terminalId': terminalId, 'transcript': ''},
    );
    for (final key in [
      'command',
      'cwd',
      'size',
      'exitStatus',
      'capabilities',
    ]) {
      if (update.containsKey(key)) {
        if (update[key] == null) {
          state.remove(key);
        } else {
          state[key] = update[key];
        }
      }
    }
    if (!append && update.containsKey('output') && update['output'] == null) {
      state['transcript'] = '';
    }
    final encoded = update['data'] ?? asMap(update['output'])['data'];
    if (encoded is String && encoded.isNotEmpty) {
      try {
        final decoded = utf8.decode(
          base64Decode(encoded),
          allowMalformed: true,
        );
        final previous = append ? '${state['transcript'] ?? ''}' : '';
        final combined = '$previous$decoded';
        state['transcript'] = combined.length > 200000
            ? combined.substring(combined.length - 200000)
            : combined;
      } catch (_) {
        // 非法终端字节只忽略该块，不能破坏整条会话时间线。
      }
    }
    for (final entry in _toolStates.entries) {
      if (_terminalIds(entry.value['content']).contains(terminalId)) {
        _renderTool(entry.key);
      }
    }
  }

  Set<String> _terminalIds(dynamic value) {
    final output = <String>{};
    void collect(dynamic item, int depth) {
      if (depth > 5 || item == null) return;
      if (item is List) {
        for (final child in item) {
          collect(child, depth + 1);
        }
      } else if (item is Map) {
        if (item['type'] == 'terminal') {
          final id = '${item['terminalId'] ?? ''}'.trim();
          if (id.isNotEmpty) output.add(id);
        }
        if (item.containsKey('content')) collect(item['content'], depth + 1);
      }
    }

    collect(value, 0);
    return output;
  }

  String _terminalTranscript(String terminalId) {
    final terminal = _terminalStates[terminalId];
    if (terminal == null) return '';
    final lines = <String>[];
    final command = '${terminal['command'] ?? ''}'.trim();
    final cwd = '${terminal['cwd'] ?? ''}'.trim();
    final transcript = '${terminal['transcript'] ?? ''}'.trimRight();
    if (command.isNotEmpty) lines.add(r'$ ' + command);
    if (cwd.isNotEmpty) lines.add('目录：$cwd');
    if (transcript.isNotEmpty) lines.add(transcript);
    final exit = asMap(terminal['exitStatus']);
    if (exit.isNotEmpty) {
      final code = exit['exitCode'];
      final signal = '${exit['signal'] ?? ''}'.trim();
      lines.add(signal.isNotEmpty ? '进程结束：$signal' : '退出码：${code ?? '未知'}');
    }
    return lines.join('\n');
  }

  String _boundedToolValue(dynamic value) {
    if (value == null) return '';
    final text = value is String ? value : pretty(value);
    const max = 120000;
    return text.length <= max ? text : '${text.substring(0, max)}\n…结果过长，已截断';
  }

  String _toolLocations(dynamic value) {
    final locations = asList(value).map(asMap).toList();
    final lines = <String>[];
    for (final location in locations) {
      final path = '${location['path'] ?? ''}'.trim();
      if (path.isEmpty) continue;
      final line = (location['line'] as num?)?.toInt();
      lines.add(line != null && line > 0 ? '$path:$line' : path);
    }
    return lines.join('\n');
  }

  void _renderTool(String callId) {
    final state = _toolStates[callId];
    if (state == null) return;
    final content = state['content'] is List
        ? List<dynamic>.from(state['content'] as List)
        : <dynamic>[];
    final initialTitle = '${state['initialTitle'] ?? ''}'.trim();
    final latestTitle = '${state['title'] ?? ''}'.trim();
    final kind = '${state['kind'] ?? ''}'.trim();
    final status = '${state['status'] ?? ''}'.trim();
    final title = initialTitle.isNotEmpty
        ? initialTitle
        : latestTitle.isNotEmpty
        ? latestTitle
        : kind.isNotEmpty
        ? kind
        : '工具调用';
    final detail = contentText(content);
    final locations = _toolLocations(state['locations']);
    final rawOutput = _boundedToolValue(state['rawOutput']);
    final lines = <String>[
      title,
      if (latestTitle.isNotEmpty && latestTitle != title) latestTitle,
      if (status.isNotEmpty) '状态：$status',
      if (detail.isNotEmpty) detail,
      if (locations.isNotEmpty) '涉及文件\n$locations',
      for (final terminalId in _terminalIds(content))
        if (_terminalTranscript(terminalId).isNotEmpty)
          _terminalTranscript(terminalId),
      if (rawOutput.isNotEmpty && rawOutput != detail) '工具结果\n$rawOutput',
    ];
    if (detail.isEmpty && content.isNotEmpty && contentMedia(content).isEmpty) {
      lines.add(pretty(content));
    }
    final finalStatus = ['completed', 'failed', 'cancelled'].contains(status);
    final cancellableTerminals = <String>[
      for (final terminalId in _terminalIds(content))
        if (_terminalStates[terminalId]?['capabilities'] is Map &&
            asMap(_terminalStates[terminalId]?['capabilities'])['cancel'] !=
                null &&
            _terminalStates[terminalId]?['exitStatus'] == null)
          terminalId,
    ];
    final item = ChatItem(
      id: 'acp-tool-$callId',
      role: MessageRole.tool,
      text: lines.join('\n'),
      meta: {
        ...Map<String, dynamic>.from(state),
        'cancellableTool':
            !finalStatus && asMap(state['capabilities'])['cancel'] != null,
        'cancellableTerminalIds': cancellableTerminals,
      },
      media: contentMedia(content),
      at: (state['at'] as num?)?.toInt() ?? 0,
    );
    final index = _acpItems.indexWhere((entry) => entry.id == item.id);
    if (index < 0) {
      _acpItems.add(item);
    } else {
      _acpItems[index] = item;
    }
  }

  void applySubagentChildUpdate(
    String childSessionId,
    Map<String, dynamic> update,
  ) {
    if (childSessionId.isEmpty) return;
    final type = '${update['sessionUpdate'] ?? update['type'] ?? ''}';
    final patch = <String, dynamic>{'lastUpdate': update};
    String append = '';
    if (type == 'state_update') {
      patch['state'] = update;
    } else if (type == 'agent_message_chunk') {
      final value = contentText([update['content'] ?? update]);
      if (value.isNotEmpty) append = '回复：$value';
    } else if (type == 'agent_thought_chunk') {
      final value = contentText([update['content'] ?? update]);
      if (value.isNotEmpty) append = '思考：$value';
    } else if (type == 'tool_call' || type == 'tool_call_update') {
      final title = '${update['title'] ?? update['kind'] ?? '工具调用'}';
      final status = '${update['status'] ?? ''}';
      append = '工具：$title${status.isEmpty ? '' : ' · $status'}';
    } else if (type == 'session_message' || type == 'session_message_chunk') {
      final content = update['content'];
      final value = content is List
          ? contentText(content)
          : contentText([content]);
      if (value.isNotEmpty) append = '协作消息：$value';
    } else if (type == 'plan' || type == 'plan_update') {
      append = '计划已更新';
    }
    _upsertSubagent(childSessionId, patch, append: append);
  }

  void _upsertSubagent(
    String childSessionId,
    Map<String, dynamic> patch, {
    String append = '',
  }) {
    final id = 'acp-subagent-$childSessionId';
    final index = _acpItems.indexWhere((item) => item.id == id);
    final previous = index < 0 ? null : _acpItems[index];
    final oldMeta = previous?.meta ?? const <String, dynamic>{};
    final transcript = <String>[
      ...asList(oldMeta['transcript']).map((item) => '$item'),
      if (append.isNotEmpty) append,
    ];
    if (transcript.length > 30) {
      transcript.removeRange(0, transcript.length - 30);
    }
    final meta = <String, dynamic>{
      ...oldMeta,
      ...patch,
      'sessionId': childSessionId,
      'transcript': transcript,
    };
    final title = '${meta['title'] ?? '子任务'}';
    final description = '${meta['description'] ?? ''}'.trim();
    final state = '${asMap(meta['state'])['state'] ?? 'unknown'}';
    final item = ChatItem(
      id: id,
      role: MessageRole.subagent,
      text: [
        title,
        if (description.isNotEmpty) description,
        state,
        ...transcript,
      ].join('\n'),
      meta: meta,
    );
    if (index < 0) {
      _acpItems.add(item);
    } else {
      _acpItems[index] = item;
    }
  }

  void replaceSnapshot(Map<String, dynamic> snapshot) {
    _events
      ..clear()
      ..addAll(
        asList(snapshot['records']).map((record) {
          final wrapped = asMap(record);
          return asMap(wrapped['event'] ?? wrapped);
        }),
      );
    _liveText.clear();
    final attempt = asMap(asMap(snapshot['assistantStream'])['activeAttempt']);
    if (attempt.isNotEmpty) {
      _liveText['${attempt['attemptId']}'] = _compactStreamText(
        attempt['stream'],
      );
    }
  }

  void appendEvent(Map<String, dynamic> event) => _events.add(event);

  void applyLive(Map<String, dynamic> frame) {
    final id = '${frame['attemptId'] ?? ''}';
    if (id.isEmpty) return;
    switch (frame['type']) {
      case 'start':
        _liveText[id] = '';
        break;
      case 'chunk':
        final chunk = asMap(frame['chunk']);
        if (chunk['type'] == 'text-delta') {
          _liveText[id] = '${_liveText[id] ?? ''}${chunk['text'] ?? ''}';
        }
        break;
      case 'end':
        _liveText.remove(id);
        break;
    }
  }

  List<ChatItem> project() {
    final output = <ChatItem>[..._acpItems];
    final tools = <String, int>{};
    for (final event in _events) {
      final type = '${event['type'] ?? ''}';
      final data = asMap(event['data']);
      final seq = '${event['seq'] ?? output.length}';
      if (type == 'user/message') {
        final content = data['content'];
        output.add(
          ChatItem(
            id: 'u-$seq',
            role: MessageRole.user,
            text: contentText(content),
            media: contentMedia(content),
          ),
        );
      } else if (type == 'assistant/message') {
        final message = asMap(data['message']);
        final content = message['content'];
        output.add(
          ChatItem(
            id: 'a-$seq',
            role: MessageRole.assistant,
            text: contentText(content),
            media: contentMedia(content),
          ),
        );
      } else if (type == 'system/message') {
        final content = asMap(data['message'])['content'];
        output.add(
          ChatItem(
            id: 's-$seq',
            role: MessageRole.system,
            text: contentText(content),
            media: contentMedia(content),
          ),
        );
      } else if (type == 'tool/call') {
        final callId = '${data['callId'] ?? data['id'] ?? seq}';
        tools[callId] = output.length;
        output.add(
          ChatItem(
            id: 't-$callId',
            role: MessageRole.tool,
            text: '${data['name'] ?? '工具调用'}\n${pretty(data['args'] ?? {})}',
            meta: data,
          ),
        );
      } else if (type == 'tool/result') {
        final callId = '${data['callId'] ?? data['id'] ?? seq}';
        final result = data['result'] ?? data['content'] ?? data;
        final index = tools[callId];
        if (index != null) {
          final previous = output[index];
          output[index] = ChatItem(
            id: previous.id,
            role: previous.role,
            text:
                '${previous.text}\n\n结果\n${result is String ? result : pretty(result)}',
            meta: data,
            media: previous.media,
          );
        }
      }
    }
    for (final entry in _liveText.entries) {
      output.add(
        ChatItem(
          id: 'live-${entry.key}',
          role: MessageRole.assistant,
          text: entry.value,
          streaming: true,
        ),
      );
    }
    return output;
  }

  String _compactStreamText(dynamic stream) => asList(stream).map((item) {
    final row = asMap(item);
    if (row['type'] == 'text-chunks') return asList(row['texts']).join();
    final chunk = asMap(row['chunk']);
    return chunk['type'] == 'text-delta' ? '${chunk['text'] ?? ''}' : '';
  }).join();
}
