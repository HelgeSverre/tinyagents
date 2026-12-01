module main

const prompt_coder = $embed_file('../prompts/coder.md').to_string()
const prompt_planner = $embed_file('../prompts/planner.md').to_string()
const prompt_explorer = $embed_file('../prompts/explorer.md').to_string()

fn render_system_prompt(agent string, vars map[string]string) string {
	mut tmpl := match agent {
		'planner' { prompt_planner }
		'explorer' { prompt_explorer }
		else { prompt_coder }
	}
	for k, v in vars {
		tmpl = tmpl.replace('{{${k}}}', v).replace('{{ ${k} }}', v)
	}
	return tmpl
}
