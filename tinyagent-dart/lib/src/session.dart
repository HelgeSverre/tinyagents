import 'dart:convert';
import 'dart:io';

import 'core.dart';

String homeDir() {
  final home = Platform.environment['HOME'] ?? '';
  if (home.isNotEmpty) {
    return home;
  }
  return Platform.environment['USERPROFILE'] ?? Directory.current.path;
}

String sessionsDir() => '${homeDir()}/.tinyagent/sessions';

/// Creates [file] (and `~/.tinyagent/sessions/`) on first use: directories
/// 0700, the session file 0600, since sessions hold tool output. dart:io has
/// no chmod, so one `chmod` call sets all three modes.
void _createPrivate(File file) {
  final dir = file.parent;
  dir.createSync(recursive: true);
  file.createSync();
  if (!Platform.isWindows) {
    Process.runSync('chmod', ['700', dir.parent.path, dir.path]);
    Process.runSync('chmod', ['600', file.path]);
  }
}

/// The current branch (or short detached sha) of the repository containing
/// [dir], or null outside git. Walks up to the nearest `.git`, which may be
/// a directory or a worktree's `gitdir:` pointer file.
String? gitBranchOf(String dir) {
  for (var current = Directory(dir).absolute;; current = current.parent) {
    final dotGit = '${current.path}/.git';
    String? head;
    try {
      if (FileSystemEntity.isDirectorySync(dotGit)) {
        head = File('$dotGit/HEAD').readAsStringSync();
      } else if (FileSystemEntity.isFileSync(dotGit)) {
        final pointer = File(dotGit).readAsStringSync().trim();
        if (pointer.startsWith('gitdir:')) {
          var gitDir = pointer.substring('gitdir:'.length).trim();
          if (!gitDir.startsWith('/')) gitDir = '${current.path}/$gitDir';
          head = File('$gitDir/HEAD').readAsStringSync();
        }
      }
    } on FileSystemException {
      return null;
    }
    if (head != null) {
      final raw = head.trim();
      const prefix = 'ref: refs/heads/';
      if (raw.startsWith(prefix)) return raw.substring(prefix.length);
      return raw.length >= 7 ? raw.substring(0, 7) : null;
    }
    if (current.parent.path == current.path) return null;
  }
}

/// One append-only JSONL file. Nothing touches the filesystem until the first
/// entry is appended, so a turn that fails its key check leaves no trace.
/// Everything a resume needs is derived from the log itself.
class SessionLog {
  SessionLog._({
    required this.id,
    required this.pwd,
    required this.agent,
    this.lastUsage,
    this.missingCwd,
    String? pendingStartModel,
  })  : gitBranch = gitBranchOf(pwd),
        _pendingStartModel = pendingStartModel;

  /// A new session; its `session_start` line is written with the first entry.
  factory SessionLog.create(String pwd, AgentKind agent, String model) =>
      SessionLog._(id: newUlid(), pwd: pwd, agent: agent, pendingStartModel: model);

  /// Reopens `<id>.jsonl`. Returns null when the file does not exist.
  static SessionLog? resume(String id) {
    final file = File('${sessionsDir()}/$id.jsonl');
    if (!file.existsSync()) {
      return null;
    }
    final entries = loadEntries(file.path);
    final start = entries.firstWhere(
      (entry) => entry['type'] == 'session_start',
      orElse: () => const <String, dynamic>{},
    );
    final cwd = stringValue(start['cwd']);
    final agent = _tryAgent(stringValue(start['agent'])) ?? AgentKind.coder;
    // Status line: the session agent's latest assistant usage.
    Usage? usage;
    for (final entry in entries) {
      if (entry case {'type': 'message', 'role': 'assistant', 'usage': final Map<String, dynamic> raw}
          when entry['agent'] == agentName(agent)) {
        usage = Usage(
          inTokens: intValue(raw['in']),
          outTokens: intValue(raw['out']),
          cacheRead: intValue(raw['cache_read']),
        );
      }
    }
    final exists = cwd.isNotEmpty && Directory(cwd).existsSync();
    return SessionLog._(
      id: id,
      pwd: exists ? cwd : Directory.current.path,
      agent: agent,
      lastUsage: usage,
      missingCwd: exists ? null : cwd,
    );
  }

  final String id;

  /// The session's working directory: `session_start.cwd` on resume when it
  /// still exists, else the current directory (and [missingCwd] is set).
  final String pwd;
  final String? missingCwd;
  final String? gitBranch;

  /// The one agent this session runs; the others are reached by `delegate`.
  final AgentKind agent;

  /// Usage of the session agent's latest assistant message (status line).
  Usage? lastUsage;
  String? _pendingStartModel;

  String get path => '${sessionsDir()}/$id.jsonl';
  String get tasksDir => '${sessionsDir()}/$id';

  int get contextUsed => switch (lastUsage) {
        null => 0,
        final usage => usage.inTokens + usage.outTokens,
      };

  void _writeLine(Map<String, dynamic> entry) {
    final file = File(path);
    if (!file.existsSync()) _createPrivate(file);
    file.writeAsStringSync('${jsonEncode(entry)}\n', mode: FileMode.append, flush: true);
  }

  /// Every entry's header; the first one also writes the pending `session_start`.
  Map<String, dynamic> _header(String type) {
    if (_pendingStartModel case final model?) {
      _pendingStartModel = null;
      _writeLine({
        ..._header('session_start'),
        'cwd': pwd,
        'git_branch': gitBranch,
        'agent': agentName(agent),
        'model': model,
      });
    }
    return {'type': type, 'id': newUlid(), 'ts': nowIso()};
  }

  void appendMessage(
    String role,
    AgentKind agent,
    List<ContentBlock> blocks, {
    Usage? usage,
    String stopReason = '',
  }) {
    _writeLine({
      ..._header('message'),
      'role': role,
      'agent': agentName(agent),
      'content': [for (final block in blocks) block.toJson()],
      if (usage != null) 'usage': usage.toJson(),
      if (stopReason.isNotEmpty) 'stop_reason': stopReason,
    });
    if (usage != null && agent == this.agent) lastUsage = usage;
  }

  void appendToolUse(AgentKind agent, ToolUseBlock call) => _writeLine({
        ..._header('tool_use'),
        'agent': agentName(agent),
        'call_id': call.callId,
        'name': call.name,
        'input': call.input,
      });

  void appendToolResult(AgentKind agent, String callId, ToolResult result) => _writeLine({
        ..._header('tool_result'),
        'agent': agentName(agent),
        'call_id': callId,
        'is_error': result.isError,
        'content': result.content,
        'truncated': result.truncated,
        'original_bytes': result.originalBytes,
      });

  void appendDelegateStart(AgentKind from, AgentKind to, String parentCallId, String brief) =>
      _writeLine({
        ..._header('delegate_start'),
        'from': agentName(from),
        'to': agentName(to),
        'parent_call_id': parentCallId,
        'brief': brief,
      });

  void appendDelegateEnd(AgentKind from, AgentKind to, String parentCallId, String summary) =>
      _writeLine({
        ..._header('delegate_end'),
        'from': agentName(from),
        'to': agentName(to),
        'parent_call_id': parentCallId,
        'summary': summary,
      });
}

AgentKind? _tryAgent(String name) {
  try {
    return parseAgentKind(name);
  } on ArgumentError {
    return null;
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

/// The most recently modified `<ulid>.jsonl`, or '' when there is none.
String lastSessionId() {
  final dir = Directory(sessionsDir());
  if (!dir.existsSync()) {
    return '';
  }
  DateTime? best;
  var bestId = '';
  for (final entity in dir.listSync()) {
    if (entity is! File || !entity.path.endsWith('.jsonl')) {
      continue;
    }
    final modified = entity.statSync().modified;
    if (best == null || modified.isAfter(best)) {
      best = modified;
      bestId = entity.uri.pathSegments.last.replaceFirst('.jsonl', '');
    }
  }
  return bestId;
}
