import 'dart:convert';

enum MessageRole {
  user,
  assistant,
  system,
  tool,
  plan,
  notice,
  compaction,
  subagent,
  retry,
}

class ChatItem {
  const ChatItem({
    required this.id,
    required this.role,
    required this.text,
    this.streaming = false,
    this.meta,
    this.media = const [],
    this.at = 0,
  });
  final String id;
  final MessageRole role;
  final String text;
  final bool streaming;
  final Map<String, dynamic>? meta;
  final List<ChatMedia> media;

  /// 消息在桌面端产生时的 Unix 毫秒时间；本地临时消息用本机时间。
  final int at;
}

class ChatMedia {
  const ChatMedia({
    required this.data,
    required this.mediaType,
    this.name = 'image',
  });

  final String data;
  final String mediaType;
  final String name;
}

class DesktopWorkspace {
  const DesktopWorkspace(
    this.id,
    this.title,
    this.path, {
    this.available = true,
  });
  final String id;
  final String title;
  final String path;
  final bool available;
  bool get canCreate => available && path.isNotEmpty;
}

class SessionSummary {
  const SessionSummary({
    required this.id,
    required this.title,
    required this.cwd,
    required this.running,
    required this.pinned,
    required this.archived,
    this.createdAt = 0,
    this.updatedAt = 0,
    this.origin = 'user',
    this.messageCount = 0,
    this.preview = '',
    this.historySource = '',
    this.sideChat = false,
    this.parentSessionId = '',
    this.workspaceId = '',
  });
  final String id;
  final String title;
  final String cwd;
  final bool running;
  final bool pinned;
  final bool archived;
  final int createdAt;
  final int updatedAt;
  final String origin;
  final int messageCount;
  final String preview;
  final String historySource;
  final bool sideChat;
  final String parentSessionId;
  final String workspaceId;

  bool get isSubagent => origin == 'subagent';

  SessionSummary copyWith({
    String? title,
    bool? pinned,
    bool? archived,
    bool? running,
  }) => SessionSummary(
    id: id,
    title: title ?? this.title,
    cwd: cwd,
    running: running ?? this.running,
    pinned: pinned ?? this.pinned,
    archived: archived ?? this.archived,
    createdAt: createdAt,
    updatedAt: updatedAt,
    origin: origin,
    messageCount: messageCount,
    preview: preview,
    historySource: historySource,
    sideChat: sideChat,
    parentSessionId: parentSessionId,
    workspaceId: workspaceId,
  );

  factory SessionSummary.fromJson(Map<String, dynamic> json) {
    final projections =
        (json['projections'] as Map?)?.cast<String, dynamic>() ?? const {};
    final values =
        (projections['values'] as Map?)?.cast<String, dynamic>() ?? projections;
    final title = '${json['title'] ?? values['title'] ?? ''}'.trim();
    return SessionSummary(
      id: '${json['sessionId'] ?? json['id']}',
      title: title.isEmpty ? '新会话' : title,
      cwd: '${json['cwd'] ?? ''}',
      running: json['running'] == true,
      pinned: json['pinned'] == true,
      archived: json['archived'] == true,
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      origin: '${json['origin'] ?? 'user'}',
      messageCount: (json['messageCount'] as num?)?.toInt() ?? 0,
      preview: '${json['preview'] ?? ''}',
      historySource: '${json['historySource'] ?? ''}',
      sideChat: json['sideChat'] == true,
      parentSessionId: '${json['parentSessionId'] ?? ''}',
      workspaceId: '${json['workspaceId'] ?? ''}',
    );
  }
}

String _hostname(dynamic value) => value is String ? value.trim() : '';

/// 一台已配对电脑。token 是该电脑的长期设备令牌，只存系统安全存储。
class Pairing {
  const Pairing({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.relayHttp,
    required this.relayUrl,
    required this.token,
    this.hostname = '',
    this.lanPin = '',
    this.e2eePrivateKey = '',
    this.e2eePublicKey = '',
    this.bridgePublicKey = '',
    this.expiresAt = '',
    this.lastUsedAt = 0,
  });
  final String deviceId;
  final String name;
  // 加密连接上次同步的系统主机名，独立于配对时的别名。
  final String hostname;
  final String platform;
  final String relayHttp;
  final String relayUrl;
  final String token;
  final String lanPin;
  bool get isLan => lanPin.isNotEmpty;
  String get connectionLabel => isLan ? '局域网直连' : '中继';
  final String e2eePrivateKey;
  final String e2eePublicKey;
  final String bridgePublicKey;
  final String expiresAt;
  final int lastUsedAt;

  String get label {
    if (hostname.trim().isNotEmpty) return hostname.trim();
    return name.trim().isEmpty ? deviceId : name.trim();
  }

  bool get hasE2eeKeys =>
      e2eePrivateKey.isNotEmpty && bridgePublicKey.isNotEmpty;

  Pairing copyWith({
    String? name,
    String? hostname,
    String? platform,
    String? relayHttp,
    String? relayUrl,
    String? token,
    String? e2eePrivateKey,
    String? e2eePublicKey,
    String? bridgePublicKey,
    String? expiresAt,
    int? lastUsedAt,
  }) => Pairing(
    deviceId: deviceId,
    name: name ?? this.name,
    hostname: hostname ?? this.hostname,
    platform: platform ?? this.platform,
    relayHttp: relayHttp ?? this.relayHttp,
    relayUrl: relayUrl ?? this.relayUrl,
    token: token ?? this.token,
    lanPin: lanPin,
    e2eePrivateKey: e2eePrivateKey ?? this.e2eePrivateKey,
    e2eePublicKey: e2eePublicKey ?? this.e2eePublicKey,
    bridgePublicKey: bridgePublicKey ?? this.bridgePublicKey,
    expiresAt: expiresAt ?? this.expiresAt,
    lastUsedAt: lastUsedAt ?? this.lastUsedAt,
  );

  factory Pairing.fromJson(Map<String, dynamic> json) => Pairing(
    deviceId: '${json['deviceId'] ?? ''}',
    name: '${json['name'] ?? ''}',
    hostname: _hostname(json['hostname']),
    platform: '${json['platform'] ?? ''}',
    relayHttp: '${json['relayHttp'] ?? ''}',
    relayUrl: '${json['relayUrl'] ?? ''}',
    token: '${json['token'] ?? ''}',
    lanPin: '${json['lanPin'] ?? ''}',
    e2eePrivateKey: '${json['e2eePrivateKey'] ?? ''}',
    e2eePublicKey: '${json['e2eePublicKey'] ?? ''}',
    bridgePublicKey: '${json['bridgePublicKey'] ?? ''}',
    expiresAt: '${json['expiresAt'] ?? ''}',
    lastUsedAt: (json['lastUsedAt'] as num?)?.toInt() ?? 0,
  );

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'name': name,
    if (hostname.isNotEmpty) 'hostname': hostname,
    'platform': platform,
    'relayHttp': relayHttp,
    'relayUrl': relayUrl,
    'token': token,
    if (isLan) 'lanPin': lanPin,
    'e2eePrivateKey': e2eePrivateKey,
    'e2eePublicKey': e2eePublicKey,
    'bridgePublicKey': bridgePublicKey,
    'expiresAt': expiresAt,
    'lastUsedAt': lastUsedAt,
  };
}

class PendingInteraction {
  const PendingInteraction({
    required this.eventId,
    required this.event,
    required this.request,
  });
  final String eventId;
  final String event;
  final Map<String, dynamic> request;
  bool get isApproval => event == 'approval/request';
  bool get isElicitation => event == 'elicitation/request';
  String get title =>
      '${request['title'] ?? request['toolName'] ?? (event == 'approval/request' ? '需要操作授权' : '需要你的回答')}';
  String get description =>
      '${request['displayReason']?['zh'] ?? request['reason'] ?? request['description'] ?? request['message'] ?? ''}';
  List<Map<String, dynamic>> get options =>
      asList(request['options']).map(asMap).where((item) {
        return '${item['optionId'] ?? ''}'.trim().isNotEmpty;
      }).toList();
  Map<String, dynamic> get subject => asMap(request['subject']);
  String get permissionContext {
    final value = subject;
    if (value.isEmpty) return '';
    final type = '${value['type'] ?? 'unknown'}';
    if (type == 'command') {
      final command = '${value['command'] ?? ''}'.trim();
      final cwd = '${value['cwd'] ?? ''}'.trim();
      return [
        if (command.isNotEmpty) r'$ ' + command,
        if (cwd.isNotEmpty) '目录：$cwd',
      ].join('\n');
    }
    if (type == 'tool_call') {
      final tool = asMap(value['toolCall']);
      final title = '${tool['title'] ?? tool['name'] ?? '工具调用'}'.trim();
      final locations = asList(tool['locations'])
          .map(asMap)
          .map((item) {
            final path = '${item['path'] ?? ''}'.trim();
            final line = (item['line'] as num?)?.toInt();
            return path.isEmpty
                ? ''
                : line != null && line > 0
                ? '$path:$line'
                : path;
          })
          .where((item) => item.isNotEmpty)
          .toList();
      final detail = contentText(tool['content']);
      return [
        if (title.isNotEmpty) title,
        ...locations,
        if (detail.isNotEmpty) detail,
      ].join('\n');
    }
    final encoded = pretty(value);
    return encoded.length <= 20000
        ? encoded
        : '${encoded.substring(0, 20000)}\n…审批上下文过长，已截断';
  }

  Map<String, dynamic> get schema => asMap(request['schema']);
  Map<String, dynamic> get properties => asMap(schema['properties']);
  Set<String> get requiredFields =>
      asList(schema['required']).map((item) => '$item').toSet();
}

class WorkspaceEntry {
  const WorkspaceEntry({
    required this.name,
    required this.path,
    required this.directory,
    required this.bytes,
    this.modifiedAt = 0,
  });
  final String name;
  final String path;
  final bool directory;
  final int bytes;
  final int modifiedAt;
  factory WorkspaceEntry.fromJson(Map<String, dynamic> json) => WorkspaceEntry(
    name: '${json['name']}',
    path: '${json['path']}',
    directory: json['directory'] == true,
    bytes: (json['bytes'] as num?)?.toInt() ?? 0,
    modifiedAt: (json['modifiedAt'] as num?)?.toInt() ?? 0,
  );
}

class FilePreview {
  const FilePreview({
    required this.path,
    required this.kind,
    required this.bytes,
    this.text,
    this.data,
    this.mediaType,
    this.language,
  });
  final String path;
  final String kind;
  final int bytes;
  final String? text;
  final String? data;
  final String? mediaType;
  final String? language;
  factory FilePreview.fromJson(Map<String, dynamic> json) => FilePreview(
    path: '${json['path']}',
    kind: '${json['kind']}',
    bytes: (json['bytes'] as num?)?.toInt() ?? 0,
    text: json['text'] as String?,
    data: json['data'] as String?,
    mediaType: json['mediaType'] as String?,
    language: json['language'] as String?,
  );
}

class ChangedFile {
  const ChangedFile({
    required this.status,
    required this.path,
    this.oldPath = '',
  });
  final String status;
  final String path;
  final String oldPath;
  factory ChangedFile.fromJson(Map<String, dynamic> json) => ChangedFile(
    status: '${json['status']}',
    path: '${json['path']}',
    oldPath: '${json['oldPath'] ?? ''}',
  );
}

class BridgeInfo {
  const BridgeInfo({
    required this.deviceId,
    required this.name,
    this.hostname = '',
    required this.workspace,
    required this.version,
    required this.acpName,
    required this.acpVersion,
    this.supportsFork = false,
    this.supportsForkAt = false,
    this.supportsDesktop = false,
    this.supportsSpeech = false,
    this.supportsPromptEdit = false,
    this.supportsSteer = false,
    this.supportsQueueStart = false,
  });
  final String deviceId;
  final String name;
  final String hostname;
  final String workspace;
  final String version;
  final String acpName;
  final String acpVersion;
  final bool supportsFork;
  final bool supportsForkAt;
  final bool supportsDesktop;
  final bool supportsSpeech;
  final bool supportsPromptEdit;
  final bool supportsSteer;
  final bool supportsQueueStart;
  factory BridgeInfo.fromJson(Map<String, dynamic> json) {
    final acp = asMap(json['acp']);
    return BridgeInfo(
      deviceId: '${json['deviceId'] ?? ''}',
      name: '${json['name'] ?? ''}',
      hostname: _hostname(json['hostname']),
      workspace: '${json['workspace'] ?? ''}',
      version: '${json['version'] ?? ''}',
      acpName: '${acp['name'] ?? ''}',
      acpVersion: '${acp['version'] ?? ''}',
      supportsFork: asMap(json['capabilities'])['fork'] == true,
      supportsForkAt: asMap(json['capabilities'])['forkAt'] == true,
      supportsDesktop: asMap(json['capabilities'])['desktop'] == true,
      supportsSpeech: asMap(json['capabilities'])['speech'] == true,
      supportsPromptEdit: asMap(json['capabilities'])['promptEdit'] == true,
      supportsSteer: asMap(json['capabilities'])['steer'] == true,
      supportsQueueStart: asMap(json['capabilities'])['queueStart'] == true,
    );
  }
}

String contentText(dynamic content) {
  if (content is Map) return _contentPartText(content, 0);
  if (content is String) return content;
  if (content is! List) return '';
  return content
      .map((part) => _contentPartText(part, 0))
      .where((text) => text.isNotEmpty)
      .join('\n');
}

String _contentPartText(dynamic part, int depth) {
  if (depth > 5 || part == null) return '';
  if (part is String) return part;
  if (part is List) {
    return part
        .map((item) => _contentPartText(item, depth + 1))
        .where((text) => text.isNotEmpty)
        .join('\n');
  }
  if (part is! Map) return '';
  final text = part['text'];
  if (text is String && text.isNotEmpty) return text;
  if (part['type'] == 'file') {
    return '📎 ${part['attachment']?['name'] ?? '文件'}';
  }
  if (part['type'] == 'diff') {
    final changes = asList(part['changes']).map(asMap).toList();
    final lines = <String>[];
    for (final change in changes) {
      final operation = '${change['operation'] ?? 'change'}';
      final path = '${change['path'] ?? ''}'.trim();
      final oldPath = '${change['oldPath'] ?? ''}'.trim();
      if (path.isEmpty) continue;
      final label = switch (operation) {
        'add' => '新增',
        'delete' => '删除',
        'modify' => '修改',
        'move' => '移动',
        'copy' => '复制',
        _ => '变更',
      };
      lines.add(
        (operation == 'move' || operation == 'copy') && oldPath.isNotEmpty
            ? '$label：$oldPath → $path'
            : '$label：$path',
      );
    }
    final patch = asMap(part['patch']);
    final patchText = patch['format'] == 'git_patch'
        ? '${patch['text'] ?? ''}'.trimRight()
        : '';
    if (patchText.isNotEmpty) lines.add(patchText);
    return lines.isEmpty ? '代码变更' : lines.join('\n');
  }
  if (part['type'] == 'terminal') {
    final terminalId = '${part['terminalId'] ?? ''}'.trim();
    return terminalId.isEmpty ? '终端输出' : '终端输出 · $terminalId';
  }
  if (part['type'] == 'session') {
    final sessionId = '${part['sessionId'] ?? ''}'.trim();
    return sessionId.isEmpty ? '关联子会话' : '关联子会话：$sessionId';
  }
  if (part.containsKey('content')) {
    return _contentPartText(part['content'], depth + 1);
  }
  return '';
}

const _maxChatImageBytes = 10 * 1024 * 1024;

String _chatImageName(dynamic raw, String mediaType) {
  final extension = switch (mediaType) {
    'image/jpeg' => '.jpg',
    'image/gif' => '.gif',
    'image/webp' => '.webp',
    _ => '.png',
  };
  var name = '${raw ?? ''}'.split(RegExp(r'[/\\]')).last.trim();
  name = name.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  if (name.isEmpty) return 'image$extension';
  if (name.length > 120) name = name.substring(name.length - 120);
  if (!name.contains('.')) name = '$name$extension';
  return name;
}

List<ChatMedia> contentMedia(dynamic content) {
  final output = <ChatMedia>[];
  void collect(dynamic raw, int depth) {
    if (depth > 5 || raw == null) return;
    if (raw is List) {
      for (final item in raw) {
        collect(item, depth + 1);
      }
      return;
    }
    if (raw is! Map) return;
    if (raw['type'] != 'image') {
      if (raw.containsKey('content')) collect(raw['content'], depth + 1);
      return;
    }
    final data = '${raw['data'] ?? ''}'.trim();
    if (data.isEmpty) return;
    try {
      final bytes = base64Decode(data);
      if (bytes.isEmpty || bytes.length > _maxChatImageBytes) return;
    } catch (_) {
      return;
    }
    final mediaType = '${raw['mimeType'] ?? raw['mediaType'] ?? ''}';
    if (!{
      'image/png',
      'image/jpeg',
      'image/gif',
      'image/webp',
    }.contains(mediaType)) {
      return;
    }
    output.add(
      ChatMedia(
        data: data,
        mediaType: mediaType,
        name: _chatImageName(raw['name'], mediaType),
      ),
    );
  }

  collect(content, 0);
  return output;
}

Map<String, dynamic> asMap(dynamic value) =>
    value is Map ? value.cast<String, dynamic>() : <String, dynamic>{};
List<dynamic> asList(dynamic value) => value is List ? value : const [];
String pretty(dynamic value) =>
    const JsonEncoder.withIndent('  ').convert(value);

/// 把毫秒时间戳渲染成「刚刚 / 12 分钟前 / 3 天前 / 2026-01-02」。
String relativeTime(int milliseconds) {
  if (milliseconds <= 0) return '';
  final moment = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  final delta = DateTime.now().difference(moment);
  if (delta.isNegative || delta.inMinutes < 1) return '刚刚';
  if (delta.inMinutes < 60) return '${delta.inMinutes} 分钟前';
  if (delta.inHours < 24) return '${delta.inHours} 小时前';
  if (delta.inDays < 7) return '${delta.inDays} 天前';
  String pad(int value) => value.toString().padLeft(2, '0');
  return '${moment.year}-${pad(moment.month)}-${pad(moment.day)}';
}
