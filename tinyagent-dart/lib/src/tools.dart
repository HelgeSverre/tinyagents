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

/// `task_list` markdown: `- [x] t1 text`, `- [ ]` pending, `- [~]`
/// in_progress, `- [-]` skipped; `no active task list` when there is none.
String renderActiveTasks(String tasksDir) {
  final doc = loadActiveTasks(tasksDir);
  if (doc == null) {
    return 'no active task list';
  }
  final buffer = StringBuffer('# ${stringValue(doc['title'])}\n');
  for (final itemRaw in asList(doc['items'])) {
    final item = asMap(itemRaw);
    final mark = switch (stringValue(item['status'])) {
      'done' => '[x]',
      'in_progress' => '[~]',
      'skipped' => '[-]',
      _ => '[ ]',
    };
    buffer.writeln('- $mark ${stringValue(item['id'])} ${stringValue(item['text'])}');
  }
  return buffer.toString().trimRight();
}

String _oneLine(String text, int max) {
  final line = text.replaceAll(RegExp(r'\s*\r?\n\s*'), ' ').trim();
  return line.length > max ? '${line.substring(0, max)}…' : line;
}

/// One `read_history` line:
/// `[<index>] <ts> <type> <agent/role/name>: <preview, 200 chars>`.
String renderHistoryEntry(int index, Map<String, dynamic> entry) {
  final type = stringValue(entry['type']);
  final who = [
    for (final key in ['agent', 'role', 'name'])
      if (stringValue(entry[key]) case final value when value.isNotEmpty) value,
  ].join('/');
  final preview = switch (type) {
    'message' => [
        for (final block in asList(entry['content']).map(asMap))
          switch (stringValue(block['type'])) {
            'text' => stringValue(block['text']),
            'tool_use' => '${stringValue(block['name'])}(${jsonEncode(block['input'])})',
            _ => '',
          },
      ].where((piece) => piece.isNotEmpty).join(' '),
    'tool_use' => jsonEncode(entry['input']),
    'tool_result' => stringValue(entry['content']),
    'delegate_start' => '${stringValue(entry['from'])} → ${stringValue(entry['to'])}: ${stringValue(entry['brief'])}',
    'delegate_end' => stringValue(entry['summary']),
    'session_start' => 'model=${stringValue(entry['model'])} cwd=${stringValue(entry['cwd'])}',
    _ => '',
  };
  return '[$index] ${stringValue(entry['ts'])} $type $who: ${_oneLine(preview, 200)}';
}

bool _matchesHistoryEntry(
  Map<String, dynamic> entry,
  String rendered, {
  required List<String> types,
  required String role,
  required String query,
}) {
  if (types.isNotEmpty && !types.contains(stringValue(entry['type']))) {
    return false;
  }
  if (role.isNotEmpty && stringValue(entry['role']) != role) {
    return false;
  }
  return query.isEmpty || rendered.toLowerCase().contains(query.toLowerCase());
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
        content: jsonEncode({'bytes_written': utf8.encode(content).length, 'path': path}),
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
      return runBash(
        stringValue(input['command']),
        Duration(seconds: intValue(input['timeout_s'], 120)),
        context,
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
      // The prior file moves, unchanged, to sessions/<ulid>/archive/.
      final prior = currentTaskFile(context.tasksDir);
      if (prior.isNotEmpty && File(prior).existsSync()) {
        final archive = Directory('${context.tasksDir}/archive')..createSync(recursive: true);
        File(prior).renameSync('${archive.path}/${prior.split('/').last}');
      }
      final taskId = newUuid();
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
      Directory(context.tasksDir).createSync(recursive: true);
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
      final path = currentTaskFile(context.tasksDir);
      if (path.isEmpty || !File(path).existsSync()) {
        return const ToolResult(content: 'null');
      }
      return ToolResult(content: File(path).readAsStringSync().trimRight());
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
      if (input['expand_index'] != null) {
        final index = intValue(input['expand_index']);
        if (index < 0 || index >= entries.length) {
          return ToolResult(content: 'index out of range: $index', isError: true);
        }
        return ToolResult(content: jsonEncode(entries[index]));
      }
      // offset is the entry index the scan starts at; filters apply from
      // there and limit caps the entries returned.
      final offset = intValue(input['offset']).clamp(0, entries.length);
      final limit = intValue(input['limit'], 20);
      final types = [for (final type in asList(input['types'])) stringValue(type)];
      final role = stringValue(input['role']);
      final query = stringValue(input['query']);
      final buffer = StringBuffer();
      var shown = 0;
      for (var index = offset; index < entries.length && shown < limit; index++) {
        final rendered = renderHistoryEntry(index, entries[index]);
        if (_matchesHistoryEntry(entries[index], rendered, types: types, role: role, query: query)) {
          buffer.writeln(rendered);
          shown += 1;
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
          'agent': {
            'type': 'string',
            'enum': ['explorer', 'planner'],
          },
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
      final agent = switch (stringValue(input['agent'])) {
        'explorer' => AgentKind.explorer,
        'planner' => AgentKind.planner,
        _ => null,
      };
      if (agent == null) {
        return ToolResult(
            content: 'unknown delegate target: ${stringValue(input['agent'])} (expected explorer|planner)',
            isError: true);
      }
      if (agent == context.currentAgent) {
        return ToolResult(
            content: 'cannot delegate to ${agentName(agent)}: it is the agent making the call',
            isError: true);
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

/// Runs the user's command in its own process group. Dart has no `setpgid`,
/// so a tiny bash wrapper turns on job control (`set -m`): the backgrounded
/// inner `bash -c` then leads a fresh group, and the wrapper reports its pgid
/// on stderr (the command's own stderr is merged into stdout). stdin is
/// /dev/null for the command and closed for the wrapper.
const _groupWrapper = r'''set -m
bash -c "$1" </dev/null 2>&1 &
printf '%s\n' "$!" >&2
wait "$!"''';

Future<ToolResult> runBash(String command, Duration timeout, ToolExecutionContext context) async {
  final Process process;
  try {
    process = await Process.start('bash', ['-c', _groupWrapper, 'tinyagent-bash', command]);
  } on ProcessException catch (error) {
    return ToolResult(content: 'spawn failed: ${error.message}', isError: true);
  }
  unawaited(process.stdin.close());
  // The first stderr line is the pgid; keep draining the rest (job-control
  // chatter) so the wrapper never dies of SIGPIPE.
  final pgidLine = Completer<int?>();
  final stderrDone = process.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    if (!pgidLine.isCompleted) {
      pgidLine.complete(int.tryParse(line.trim()));
    }
  }).asFuture<void>().whenComplete(() {
    if (!pgidLine.isCompleted) {
      pgidLine.complete(null);
    }
  });
  final pgid = pgidLine.future;

  final output = StringBuffer();
  final drained = process.stdout.transform(utf8.decoder).listen((chunk) {
    output.write(chunk);
    context.emit(chunk);
  }).asFuture<void>();

  String? killedBy;
  Future<void> killGroup(String reason) async {
    if (killedBy != null) {
      return;
    }
    killedBy = reason;
    final group = await pgid;
    void signal(ProcessSignal sig) {
      if (group != null) {
        Process.killPid(-group, sig);
      }
      process.kill(sig);
    }

    signal(ProcessSignal.sigterm);
    final gone = await drained.then((_) => true).timeout(const Duration(seconds: 2), onTimeout: () => false);
    if (!gone) {
      signal(ProcessSignal.sigkill);
    }
  }

  final timedOut = 'killed after ${timeout.inSeconds}s timeout';
  final timer = Timer(timeout, () => killGroup(timedOut));
  final unregister = context.cancelToken.onCancel(() => killGroup('cancelled'));
  final exitCode = await process.exitCode;
  await drained;
  await stderrDone;
  timer.cancel();
  unregister();

  if (killedBy == 'cancelled') return ToolResult.cancelled;
  final truncated = truncateOutput(output.toString());
  final body = truncated.body;
  // A non-zero exit is not an error; only timeout/cancel/spawn failure are.
  final status = killedBy ?? 'exit=$exitCode';
  return ToolResult(
    content: '$body${body.isEmpty || body.endsWith('\n') ? '' : '\n'}$status',
    isError: killedBy != null,
    truncated: truncated.truncated,
    originalBytes: truncated.originalBytes,
  );
}
