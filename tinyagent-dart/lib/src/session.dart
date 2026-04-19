import 'dart:convert';
import 'dart:io';

import 'core.dart';

String tinyagentDir() {
  final home = Platform.environment['HOME'] ?? '.';
  final dir = Directory('$home/.tinyagent');
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  final sessions = Directory('${dir.path}/sessions');
  if (!sessions.existsSync()) {
    sessions.createSync(recursive: true);
  }
  return dir.path;
}

String sessionsDir() => '${tinyagentDir()}/sessions';

String gitBranchOf(String dir) {
  final head = File('$dir/.git/HEAD');
  if (!head.existsSync()) {
    return '';
  }
  try {
    final raw = head.readAsStringSync().trim();
    const prefix = 'ref: refs/heads/';
    if (raw.startsWith(prefix)) {
      return raw.substring(prefix.length);
    }
    if (raw.length >= 7) {
      return raw.substring(0, 7);
    }
  } catch (_) {
    return '';
  }
  return '';
}

class SessionLog {
  SessionLog({
    required this.id,
    required this.path,
    required this.metaPath,
    required this.tasksDir,
    required this.pwd,
    required this.gitBranch,
    required this.createdAt,
    this.entryCount = 0,
    this.lastAgent = AgentKind.coder,
    this.lastModel = '',
    Usage? tokens,
  }) : tokens = tokens ?? Usage();

  final String id;
  final String path;
  final String metaPath;
  final String tasksDir;
  final String pwd;
  final String gitBranch;
  final String createdAt;
  int entryCount;
  AgentKind lastAgent;
  String lastModel;
  final Usage tokens;

  static SessionLog openSession(String id, String pwd) {
    final base = sessionsDir();
    final logPath = '$base/$id.jsonl';
    final metaPath = '$base/$id.meta.json';
    final tasksDir = '$base/$id';
    final tasks = Directory(tasksDir);
    if (!tasks.existsSync()) {
      tasks.createSync(recursive: true);
    }
    final logFile = File(logPath);
    final isNew = !logFile.existsSync();
    if (isNew) {
      logFile.createSync(recursive: true);
    }
    final session = SessionLog(
      id: id,
      path: logPath,
      metaPath: metaPath,
      tasksDir: tasksDir,
      pwd: pwd,
      gitBranch: gitBranchOf(pwd),
      createdAt: nowIso(),
    );
    final metaFile = File(metaPath);
    if (!isNew && metaFile.existsSync()) {
      try {
        final meta = asMap(jsonDecode(metaFile.readAsStringSync()));
        session.entryCount = intValue(meta['entry_count']);
        session.lastModel = stringValue(meta['last_model']);
        final lastAgentRaw = stringValue(meta['last_agent']);
        if (lastAgentRaw.isNotEmpty) {
          session.lastAgent = parseAgentKind(lastAgentRaw);
        }
        final created = stringValue(meta['created_at']);
        if (created.isNotEmpty) {
          session._createdAt = created;
        }
        final tokenMap = asMap(meta['tokens']);
        session.tokens.inTokens = intValue(tokenMap['in']);
        session.tokens.outTokens = intValue(tokenMap['out']);
        session.tokens.cacheRead = intValue(tokenMap['cache_read']);
      } catch (_) {
        // Ignore corrupt meta and rebuild on close.
      }
    }
    return session;
  }

  String _createdAt = '';

  String get actualCreatedAt => _createdAt.isEmpty ? createdAt : _createdAt;

  void writeMeta() {
    final meta = {
      'id': id,
      'created_at': actualCreatedAt,
      'updated_at': nowIso(),
      'pwd': pwd,
      'git_branch': gitBranch,
      'last_agent': agentName(lastAgent),
      'last_model': lastModel,
      'entry_count': entryCount,
      'tokens': tokens.toJson(),
    };
    File(metaPath).writeAsStringSync('${prettyJson(meta)}\n', flush: true);
  }

  void _writeLine(Map<String, dynamic> entry) {
    File(path).writeAsStringSync(
      '${jsonEncode(entry)}\n',
      mode: FileMode.append,
      flush: true,
    );
    entryCount += 1;
  }

  void appendSessionStart(AgentKind agent, String model) {
    lastAgent = agent;
    lastModel = model;
    _writeLine({
      'type': 'session_start',
      'id': newUlid(),
      'ts': nowIso(),
      'cwd': pwd,
      'agent': agentName(agent),
      'model': model,
    });
  }

  void appendMessage(
    String role,
    AgentKind agent,
    List<ContentBlock> blocks, {
    Usage? usage,
    String stopReason = '',
  }) {
    final entry = <String, dynamic>{
      'type': 'message',
      'id': newUlid(),
      'ts': nowIso(),
      'role': role,
      'agent': agentName(agent),
      'content': blocks.map((block) => block.toJson()).toList(),
    };
    if (usage != null) {
      entry['usage'] = usage.toJson();
      tokens.add(usage);
    }
    if (stopReason.isNotEmpty) {
      entry['stop_reason'] = stopReason;
    }
    lastAgent = agent;
    _writeLine(entry);
  }

  void appendToolUse(
    String callId,
    String name,
    Map<String, dynamic> input,
    AgentKind agent,
  ) {
    _writeLine({
      'type': 'tool_use',
      'id': newUlid(),
      'ts': nowIso(),
      'call_id': callId,
      'name': name,
      'agent': agentName(agent),
      'input': input,
    });
  }

  void appendToolResult(String callId, ToolResult result, AgentKind agent) {
    _writeLine({
      'type': 'tool_result',
      'id': newUlid(),
      'ts': nowIso(),
      'call_id': callId,
      'agent': agentName(agent),
      'is_error': result.isError,
      'content': result.content,
      'truncated': result.truncated,
      'original_bytes': result.originalBytes,
    });
  }

  void appendDelegateStart(
    AgentKind fromAgent,
    AgentKind toAgent,
    String brief, {
    String parentCallId = '',
  }) {
    final entry = <String, dynamic>{
      'type': 'delegate_start',
      'id': newUlid(),
      'ts': nowIso(),
      'from': agentName(fromAgent),
      'to': agentName(toAgent),
      'brief': brief,
    };
    if (parentCallId.isNotEmpty) {
      entry['parent_call_id'] = parentCallId;
    }
    _writeLine(entry);
  }

  void appendDelegateEnd(String parentCallId, String summary) {
    _writeLine({
      'type': 'delegate_end',
      'id': newUlid(),
      'ts': nowIso(),
      'parent_call_id': parentCallId,
      'summary': summary,
    });
  }

  void close() {
    writeMeta();
  }
}

List<Map<String, dynamic>> loadEntries(String logPath) {
  final file = File(logPath);
  if (!file.existsSync()) {
    return <Map<String, dynamic>>[];
  }
  final out = <Map<String, dynamic>>[];
  for (final line in file.readAsLinesSync()) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    try {
      out.add(asMap(jsonDecode(trimmed)));
    } catch (_) {
      // Skip malformed lines.
    }
  }
  return out;
}

String lastSessionId() {
  final dir = Directory(sessionsDir());
  if (!dir.existsSync()) {
    return '';
  }
  FileStat? bestStat;
  String bestId = '';
  for (final entity in dir.listSync()) {
    if (entity is! File || !entity.path.endsWith('.jsonl')) {
      continue;
    }
    final stat = entity.statSync();
    if (bestStat == null ||
        stat.modified.isAfter(bestStat.modified)) {
      bestStat = stat;
      bestId = entity.uri.pathSegments.last.replaceFirst('.jsonl', '');
    }
  }
  return bestId;
}
