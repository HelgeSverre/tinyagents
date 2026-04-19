import 'core.dart';
import 'embedded_prompts.dart';

enum ProviderKind { anthropic, groq }

const defaultExplorerModel = 'meta-llama/llama-4-scout-17b-16e-instruct';
const defaultPlannerModel = 'claude-opus-4-7';
const defaultCoderModel = 'claude-opus-4-7';

class AgentSpec {
  const AgentSpec({
    required this.kind,
    required this.provider,
    required this.model,
    required this.toolNames,
    required this.promptTemplate,
  });

  final AgentKind kind;
  final ProviderKind provider;
  final String model;
  final List<String> toolNames;
  final String promptTemplate;
}

AgentSpec agentSpec(AgentKind kind) => switch (kind) {
      AgentKind.explorer => const AgentSpec(
          kind: AgentKind.explorer,
          provider: ProviderKind.groq,
          model: defaultExplorerModel,
          toolNames: ['bash', 'grep', 'read', 'read_history'],
          promptTemplate: promptExplorer,
        ),
      AgentKind.planner => const AgentSpec(
          kind: AgentKind.planner,
          provider: ProviderKind.anthropic,
          model: defaultPlannerModel,
          toolNames: [
            'grep',
            'read',
            'read_history',
            'task_create',
            'task_update',
            'task_list',
            'task_get_active',
            'delegate',
          ],
          promptTemplate: promptPlanner,
        ),
      AgentKind.coder => const AgentSpec(
          kind: AgentKind.coder,
          provider: ProviderKind.anthropic,
          model: defaultCoderModel,
          toolNames: [
            'bash',
            'grep',
            'read',
            'write',
            'read_history',
            'task_create',
            'task_update',
            'task_list',
            'task_get_active',
            'delegate',
          ],
          promptTemplate: promptCoder,
        ),
    };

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
