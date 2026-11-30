import 'dart:io';

import 'core.dart';
import 'embedded_prompts.dart';
import 'providers.dart';

class AgentSpec {
  const AgentSpec({
    required this.kind,
    required this.provider,
    required this.model,
    required this.toolNames,
    required this.promptTemplate,
  });

  final AgentKind kind;
  final Provider provider;
  final String model;
  final List<String> toolNames;
  final String promptTemplate;
}

String defaultModel(ProviderKind provider, AgentKind agent) => switch ((provider, agent)) {
      (ProviderKind.openai, _) => 'gpt-6-luna',
      (ProviderKind.anthropic, AgentKind.explorer) => 'claude-haiku-5-5',
      (ProviderKind.anthropic, AgentKind.planner || AgentKind.coder) => 'claude-opus-5-5',
    };

const _taskTools = ['task_create', 'task_update', 'task_list', 'task_get_active'];

/// Provider: `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → openai.
/// Model: `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → provider default.
/// Throws [ConfigError] on an unknown provider value.
AgentSpec resolveAgent(AgentKind kind, Map<String, String> env) {
  String? lookup(String suffix) {
    for (final name in ['TINYAGENT_${agentName(kind).toUpperCase()}_$suffix', 'TINYAGENT_$suffix']) {
      final value = env[name] ?? '';
      if (value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }

  final providerKind = ProviderKind.parse(lookup('PROVIDER') ?? 'openai');
  return AgentSpec(
    kind: kind,
    provider: Provider.of(providerKind, env),
    model: lookup('MODEL') ?? defaultModel(providerKind, kind),
    toolNames: switch (kind) {
      AgentKind.explorer => const ['bash', 'grep', 'read', 'read_history'],
      AgentKind.planner => const ['grep', 'read', 'read_history', ..._taskTools, 'delegate'],
      AgentKind.coder => const ['bash', 'grep', 'read', 'write', 'read_history', ..._taskTools, 'delegate'],
    },
    promptTemplate: switch (kind) {
      AgentKind.explorer => promptExplorer,
      AgentKind.planner => promptPlanner,
      AgentKind.coder => promptCoder,
    },
  );
}

/// Resolved once from the process environment (lazily, on first use).
final Map<AgentKind, AgentSpec> _roster = {
  for (final kind in AgentKind.values) kind: resolveAgent(kind, Platform.environment),
};

AgentSpec agentSpec(AgentKind kind) => _roster[kind]!;

/// Forces resolution so an unknown provider fails at startup.
void validateAgentConfig() => _roster;

String renderPrompt(
  String template,
  String pwd,
  String gitBranch,
  String model,
  String tasksMd,
  String toolsMd,
) {
  return template
      .replaceAll('{{pwd}}', pwd)
      .replaceAll('{{git_branch}}', gitBranch.isEmpty ? '-' : gitBranch)
      .replaceAll('{{date}}', nowIso().split('T').first)
      .replaceAll('{{model}}', model)
      .replaceAll('{{tools}}', toolsMd)
      .replaceAll('{{task}}', tasksMd.isEmpty ? 'none' : tasksMd)
      .replaceAll('{{observations}}', '');
}
