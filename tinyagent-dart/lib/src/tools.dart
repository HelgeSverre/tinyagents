import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core.dart';
import 'providers.dart';
import 'session.dart';

class ToolSpec {
  const ToolSpec({
    required this.name,
    required this.description,
    required this.inputSchema,
  });

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
}

typedef ToolRunner = Future<ToolResult> Function(
  Map<String, dynamic> input,
  ToolExecutionContext context,
);

class ToolEntry {
  const ToolEntry({
    required this.spec,
    required this.runner,
  });

  final ToolSpec spec;
  final ToolRunner runner;
}

class ToolExecutionContext {
  const ToolExecutionContext({
    required this.sessionPath,
    required this.tasksDir,
    required this.sessionId,
    required this.currentAgent,
    required this.depth,
    required this.runDelegate,
    required this.emit,
    required this.cancelToken,
  });

  final String sessionPath;
  final String tasksDir;
  final String sessionId;
  final AgentKind currentAgent;
  final int depth;
  final Future<String> Function(AgentKind agent, String brief) runDelegate;
  final void Function(String text) emit;
  final CancelToken cancelToken;
}

class ToolRegistry {
  final Map<String, ToolEntry> entries = <String, ToolEntry>{};

  void register(ToolSpec spec, ToolRunner runner) {
    entries[spec.name] = ToolEntry(spec: spec, runner: runner);
  }

  Future<ToolResult> dispatch(
    String name,
    Map<String, dynamic> input,
    ToolExecutionContext context,
  ) async {
    final entry = entries[name];
    if (entry == null) {
      return const ToolResult(content: 'unknown tool', isError: true);
    }
    try {
      return await entry.runner(input, context);
    } catch (error) {
      return ToolResult(content: 'tool error: $error', isError: true);
    }
  }

  List<Map<String, dynamic>> toolsJson(List<String> names) {
    return [
      for (final name in names)
        if (entries.containsKey(name))
          {
            'name': entries[name]!.spec.name,
            'description': entries[name]!.spec.description,
            'input_schema': entries[name]!.spec.inputSchema,
          },
    ];
  }
}

String validateSchema(Map<String, dynamic> input, Map<String, dynamic> schema) {
  final requiredFields = asList(schema['required']);
  for (final field in requiredFields) {
    final key = stringValue(field);
    if (!input.containsKey(key) || input[key] == null) {
      return 'missing required field: $key';
    }
  }
  final props = asMap(schema['properties']);
  for (final entry in props.entries) {
    if (!input.containsKey(entry.key)) {
      continue;
    }
    final want = stringValue(asMap(entry.value)['type']);
    final value = input[entry.key];
    final ok = switch (want) {
      'string' => value is String,
      'integer' => value is int,
      'number' => value is num,
      'boolean' => value is bool,
      'array' => value is List,
      'object' => value is Map,
      _ => true,
    };
    if (!ok) {
      return 'field ${entry.key} expected $want';
    }
  }
  return '';
}

String _activeTasksPointer(String tasksDir) => '$tasksDir/.active';

String currentTaskFile(String tasksDir) {
  final pointer = File(_activeTasksPointer(tasksDir));
  if (!pointer.existsSync()) {
    return '';
  }
  final name = pointer.readAsStringSync().trim();
  if (name.isEmpty) {
    return '';
  }
  return '$tasksDir/$name';
}

Map<String, dynamic>? loadActiveTasks(String tasksDir) {
  final path = currentTaskFile(tasksDir);
  if (path.isEmpty) {
    return null;
  }
  final file = File(path);
  if (!file.existsSync()) {
    return null;
  }
  try {
    return asMap(jsonDecode(file.readAsStringSync()));
  } catch (_) {
    return null;
  }
}

void saveActiveTasks(String tasksDir, Map<String, dynamic> doc) {
  final path = currentTaskFile(tasksDir);
  if (path.isEmpty) {
    return;
  }
  File(path).writeAsStringSync('${prettyJson(doc)}\n', flush: true);
}

String renderActiveTasks(String tasksDir) {
  final doc = loadActiveTasks(tasksDir);
  if (doc == null) {
    return 'none';
  }
  final buffer = StringBuffer('# ${stringValue(doc['title'])}\n');
  for (final itemRaw in asList(doc['items'])) {
    final item = asMap(itemRaw);
    final mark = switch (stringValue(item['status'])) {
      'done' => '[x]',
      'in_progress' => '[>]',
      'skipped' => '[-]',
      _ => '[ ]',
    };
    buffer.writeln('$mark ${stringValue(item['text'])}');
  }
  return buffer.toString().trimRight();
}

String previewEntry(Map<String, dynamic> entry) {
  switch (stringValue(entry['type'])) {
    case 'message':
      final pieces = <String>[];
      for (final blockRaw in asList(entry['content'])) {
        final block = asMap(blockRaw);
        if (stringValue(block['type']) == 'text') {
          pieces.add(stringValue(block['text']));
        }
      }
      var text = pieces.join(' ').trim();
      if (text.length > 200) {
        text = '${text.substring(0, 200)}…';
      }
      return '${stringValue(entry['role'])}(${stringValue(entry['agent'])}): $text';
    case 'tool_use':
      final input = jsonEncode(entry['input']);
      final preview = input.length > 100 ? '${input.substring(0, 100)}…' : input;
      return 'tool_use ${stringValue(entry['name'])}($preview)';
    case 'tool_result':
      final content = stringValue(entry['content']);
      return content.length > 200
          ? 'tool_result: ${content.substring(0, 200)}…'
          : 'tool_result: $content';
    case 'delegate_start':
      return 'delegate ${stringValue(entry['from'])}->${stringValue(entry['to'])}: ${stringValue(entry['brief'])}';
    case 'delegate_end':
      final summary = stringValue(entry['summary']);
      return summary.length > 200
          ? 'delegate_end: ${summary.substring(0, 200)}…'
          : 'delegate_end: $summary';
    case 'session_start':
      return 'session_start agent=${stringValue(entry['agent'])} model=${stringValue(entry['model'])}';
    default:
      return stringValue(entry['type']);
  }
}

bool _matchesHistoryEntry(
  Map<String, dynamic> entry, {
  required List<String> types,
  required String role,
  required String query,
}) {
  final type = stringValue(entry['type']);
  if (types.isNotEmpty && !types.contains(type)) {
    return false;
  }
  if (role.isNotEmpty && stringValue(entry['role']) != role) {
    return false;
  }
  if (query.isNotEmpty) {
    final haystack = jsonEncode(entry).toLowerCase();
    if (!haystack.contains(query.toLowerCase())) {
      return false;
    }
  }
  return true;
}

String buildManifest(String sessionPath, int keepRecent) {
  final entries = loadEntries(sessionPath);
  if (entries.length <= keepRecent) {
    return '';
  }
  final cutoff = entries.length - keepRecent;
  final counts = <String, int>{};
  for (var i = 0; i < cutoff; i++) {
    final type = stringValue(entries[i]['type']);
    counts[type] = (counts[type] ?? 0) + 1;
  }
  final summary = counts.entries.map((entry) => '${entry.value} ${entry.key}').join(', ');
  return '# History manifest\n'
      'Entries [0..${cutoff - 1}] have scrolled out of the safe buffer.\n'
      'Counts: $summary.\n'
      'Call `read_history` with {offset, limit, types?, role?, query?} or {expand_index} to retrieve older content.\n';
}

ToolRegistry makeRegistry() {
  final registry = ToolRegistry();

  registry.register(
    const ToolSpec(
      name: 'read',
      description: 'Read a text file, optionally a [offset, offset+limit) line window.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
        },
        'required': ['path'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['path'],
        'properties': {
          'path': {'type': 'string'},
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final path = stringValue(input['path']);
      final offset = intValue(input['offset']);
      final limit = input.containsKey('limit') ? intValue(input['limit']) : 2000;
      final file = File(path);
      if (!file.existsSync()) {
        return ToolResult(content: 'no such file: $path', isError: true);
      }
      final bytes = file.readAsBytesSync();
      if (looksBinary(bytes)) {
        return ToolResult(content: 'binary file rejected: $path', isError: true);
      }
      final lines = const LineSplitter().convert(utf8.decode(bytes));
      final start = offset < 0 ? 0 : offset;
      final stop = start + limit > lines.length ? lines.length : start + limit;
      final body = <String>[
        for (var i = start; i < stop; i++) lines[i],
      ].join('\n');
      final truncated = truncateOutput(body.isEmpty ? '' : '$body\n');
      return ToolResult(
        content: truncated.body,
        truncated: truncated.truncated,
        originalBytes: truncated.originalBytes,
      );
    },
  );

  registry.register(
    const ToolSpec(
      name: 'write',
      description: 'Write content to a file. Creates parent directories. Overwrites freely.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'content': {'type': 'string'},
        },
        'required': ['path', 'content'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['path', 'content'],
        'properties': {
          'path': {'type': 'string'},
          'content': {'type': 'string'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final path = stringValue(input['path']);
      final content = stringValue(input['content']);
      final parent = File(path).parent;
      if (!parent.existsSync()) {
        parent.createSync(recursive: true);
      }
      File(path).writeAsStringSync(content, flush: true);
      return ToolResult(
        content: jsonEncode({'bytes_written': content.length, 'path': path}),
        originalBytes: content.length,
      );
    },
  );

  registry.register(
    const ToolSpec(
      name: 'grep',
      description: 'Search files with ripgrep (or grep -R fallback). Respects .gitignore.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'pattern': {'type': 'string'},
          'path': {'type': 'string'},
          'glob': {'type': 'string'},
          'case_insensitive': {'type': 'boolean'},
        },
        'required': ['pattern'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['pattern'],
        'properties': {
          'pattern': {'type': 'string'},
          'path': {'type': 'string'},
          'glob': {'type': 'string'},
          'case_insensitive': {'type': 'boolean'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final pattern = stringValue(input['pattern']);
      final path = stringValue(input['path'], '.');
      final glob = stringValue(input['glob']);
      final caseInsensitive = boolValue(input['case_insensitive']);
      final hasRg = (await Process.run('which', ['rg'])).exitCode == 0;
      ProcessResult result;
      if (hasRg) {
        final args = <String>['--no-heading', '--line-number', '--color=never'];
        if (caseInsensitive) {
          args.add('-i');
        }
        if (glob.isNotEmpty) {
          args.addAll(['--glob', glob]);
        }
        args.addAll([pattern, path]);
        result = await Process.run('rg', args);
      } else {
        final args = <String>['-R', '-n'];
        if (caseInsensitive) {
          args.add('-i');
        }
        args.addAll([pattern, path]);
        result = await Process.run('grep', args);
      }
      final output = '${result.stdout}${result.stderr}';
      final truncated = truncateOutput(output);
      final isError = result.exitCode != 0 && result.exitCode != 1;
      return ToolResult(
        content: truncated.body,
        isError: isError,
        truncated: truncated.truncated,
        originalBytes: truncated.originalBytes,
      );
    },
  );

  registry.register(
    const ToolSpec(
      name: 'bash',
      description: 'Run a bash command, capture merged stdout+stderr, return output.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'command': {'type': 'string'},
          'timeout_s': {'type': 'integer'},
        },
        'required': ['command'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['command'],
        'properties': {
          'command': {'type': 'string'},
          'timeout_s': {'type': 'integer'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final command = stringValue(input['command']);
      final timeout = intValue(input['timeout_s'], 120);
      final output = StringBuffer();
      var killed = false;
      Process? process;
      Timer? timer;
      final setsid = _setsidPath;
      try {
        process = setsid == null
            ? await Process.start('/bin/bash', ['-lc', '$command 2>&1'])
            : await Process.start(setsid, ['/bin/bash', '-lc', '$command 2>&1']);
      } catch (spawnError) {
        return ToolResult(content: 'spawn failed: $spawnError', isError: true);
      }
      final pid = process.pid;
      timer = Timer(Duration(seconds: timeout), () async {
        killed = true;
        // With setsid the shell leads its own process group; without it
        // (macOS has no setsid) kill the direct children, then the shell.
        final ignore = (Object _) => ProcessResult(0, 1, '', '');
        if (setsid == null) {
          await Process.run('kill', ['-STOP', '$pid']).catchError(ignore);
          await Process.run('pkill', ['-KILL', '-P', '$pid']).catchError(ignore);
        }
        await Process.run('kill', ['-KILL', setsid == null ? '$pid' : '-$pid']).catchError(ignore);
        process?.kill(ProcessSignal.sigkill);
      });
      final stdoutDone = process.stdout.transform(utf8.decoder).listen((chunk) {
        output.write(chunk);
        context.emit(chunk);
      }).asFuture<void>();
      final stderrDone = process.stderr.transform(utf8.decoder).listen((chunk) {
        output.write(chunk);
        context.emit(chunk);
      }).asFuture<void>();
      final exitCode = await process.exitCode;
      await stdoutDone;
      await stderrDone;
      timer.cancel();
      if (killed) {
        output.write('\n[... command killed after ${timeout}s timeout ...]');
      }
      final truncated = truncateOutput(output.toString());
      final header = '\$ $command\n[exit=$exitCode]\n';
      return ToolResult(
        content: '$header${truncated.body}',
        isError: exitCode != 0 && !killed,
        truncated: truncated.truncated,
        originalBytes: truncated.originalBytes,
      );
    },
  );

  registry.register(
    const ToolSpec(
      name: 'task_create',
      description: 'Create a new task list (archives any prior active list).',
      inputSchema: {
        'type': 'object',
        'properties': {
          'title': {'type': 'string'},
          'items': {'type': 'array'},
        },
        'required': ['title', 'items'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['title', 'items'],
        'properties': {
          'title': {'type': 'string'},
          'items': {'type': 'array'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final prior = currentTaskFile(context.tasksDir);
      if (prior.isNotEmpty && File(prior).existsSync()) {
        File(prior).renameSync(prior.replaceFirst('.json', '.archive.json'));
      }
      final taskId = newUlid();
      final name = 'tasks-$taskId.json';
      final doc = <String, dynamic>{
        'id': taskId,
        'session_id': context.sessionId,
        'created_at': nowIso(),
        'updated_at': nowIso(),
        'title': stringValue(input['title']),
        'items': [
          for (var i = 0; i < asList(input['items']).length; i++)
            {
              'id': 't${i + 1}',
              'status': 'pending',
              'text': stringValue(asList(input['items'])[i]),
            },
        ],
      };
      File('${context.tasksDir}/$name').writeAsStringSync(
        '${prettyJson(doc)}\n',
        flush: true,
      );
      File(_activeTasksPointer(context.tasksDir)).writeAsStringSync('$name\n', flush: true);
      return ToolResult(content: jsonEncode({'task_id': taskId, 'items': asList(doc['items']).length}));
    },
  );

  registry.register(
    const ToolSpec(
      name: 'task_update',
      description: 'Update a task status or text by id.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
          'status': {'type': 'string'},
          'text': {'type': 'string'},
        },
        'required': ['id'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['id'],
        'properties': {
          'id': {'type': 'string'},
          'status': {'type': 'string'},
          'text': {'type': 'string'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final doc = loadActiveTasks(context.tasksDir);
      if (doc == null) {
        return const ToolResult(content: 'no active task list', isError: true);
      }
      var found = false;
      for (final itemRaw in asList(doc['items'])) {
        final item = asMap(itemRaw);
        if (stringValue(item['id']) != stringValue(input['id'])) {
          continue;
        }
        if (input.containsKey('status')) {
          item['status'] = input['status'];
        }
        if (input.containsKey('text')) {
          item['text'] = input['text'];
        }
        found = true;
        break;
      }
      if (!found) {
        return ToolResult(content: 'no such task id: ${stringValue(input['id'])}', isError: true);
      }
      doc['updated_at'] = nowIso();
      saveActiveTasks(context.tasksDir, doc);
      return const ToolResult(content: 'ok');
    },
  );

  registry.register(
    const ToolSpec(
      name: 'task_list',
      description: 'Return the active task list as markdown.',
      inputSchema: {
        'type': 'object',
        'properties': {},
      },
    ),
    (input, context) async =>
        ToolResult(content: renderActiveTasks(context.tasksDir)),
  );

  registry.register(
    const ToolSpec(
      name: 'task_get_active',
      description: 'Return the active task list as raw JSON.',
      inputSchema: {
        'type': 'object',
        'properties': {},
      },
    ),
    (input, context) async {
      final doc = loadActiveTasks(context.tasksDir);
      if (doc == null) {
        return const ToolResult(content: '(no active task list)');
      }
      return ToolResult(content: jsonEncode(doc));
    },
  );

  registry.register(
    const ToolSpec(
      name: 'read_history',
      description: 'Read older session entries (paged summaries, or one fully expanded).',
      inputSchema: {
        'type': 'object',
        'properties': {
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
          'types': {'type': 'array'},
          'role': {'type': 'string'},
          'query': {'type': 'string'},
          'expand_index': {'type': 'integer'},
        },
      },
    ),
    (input, context) async {
      final entries = loadEntries(context.sessionPath);
      if (input.containsKey('expand_index')) {
        final index = intValue(input['expand_index']);
        if (index < 0 || index >= entries.length) {
          return ToolResult(content: 'index out of range: $index', isError: true);
        }
        return ToolResult(content: prettyJson(entries[index]));
      }
      final offset = intValue(input['offset']);
      final limit = intValue(input['limit'], 20);
      final types = [for (final type in asList(input['types'])) stringValue(type)];
      final role = stringValue(input['role']);
      final query = stringValue(input['query']);
      final buffer = StringBuffer();
      var shown = 0;
      for (var index = 0; index < entries.length; index++) {
        final entry = entries[index];
        if (!_matchesHistoryEntry(entry, types: types, role: role, query: query)) {
          continue;
        }
        if (shown >= offset && shown < offset + limit) {
          buffer.writeln('[$index] ${previewEntry(entry)}');
        }
        shown += 1;
        if (shown >= offset + limit) {
          break;
        }
      }
      if (buffer.isEmpty) {
        return const ToolResult(content: '(no matching entries)');
      }
      return ToolResult(content: buffer.toString());
    },
  );

  registry.register(
    const ToolSpec(
      name: 'delegate',
      description: 'Run a sub-agent (explorer|planner) with a brief; returns its summary.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'agent': {'type': 'string'},
          'brief': {'type': 'string'},
        },
        'required': ['agent', 'brief'],
      },
    ),
    (input, context) async {
      final error = validateSchema(input, {
        'required': ['agent', 'brief'],
        'properties': {
          'agent': {'type': 'string'},
          'brief': {'type': 'string'},
        },
      });
      if (error.isNotEmpty) {
        return ToolResult(content: error, isError: true);
      }
      final brief = stringValue(input['brief']);
      AgentKind agent;
      try {
        agent = parseAgentKind(stringValue(input['agent']));
      } catch (_) {
        return ToolResult(content: 'unknown agent: ${stringValue(input['agent'])}', isError: true);
      }
      if (agent == context.currentAgent) {
        return ToolResult(content: 'cannot delegate to the same agent', isError: true);
      }
      if (context.depth >= 4) {
        return const ToolResult(content: 'max delegate depth reached', isError: true);
      }
      final summary = await context.runDelegate(agent, brief);
      return ToolResult(content: summary);
    },
  );

  return registry;
}

/// `setsid` lives in util-linux; macOS doesn't ship it.
final String? _setsidPath = const [
  '/usr/bin/setsid',
  '/bin/setsid',
  '/usr/local/bin/setsid',
  '/opt/homebrew/bin/setsid',
].where((candidate) => File(candidate).existsSync()).firstOrNull;
