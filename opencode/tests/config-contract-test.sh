#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

require() {
  local file="$1" text="$2"
  grep -qF "$text" "$ROOT/$file" || { printf 'missing %s in %s\n' "$text" "$file" >&2; exit 1; }
}

require ../opencode/agent-defaults.nix 'gpt-5.6-terra'
require agents/auto-history-finalizer.md 'edit: deny'
require agents/auto-history-finalizer.md '"auto-history-finalize prepare *": allow'
require ../opencode/agent-defaults.nix 'gpt-5.3-codex'
if grep -q '"git \(rebase\|push\|fetch\)' "$ROOT/agents/auto-committer.md"; then
  printf 'committer must not have rewrite, push, or fetch permission\n' >&2
  exit 1
fi
require agents/auto.md 'post-plan-autonomy'
require agents/auto.md 'auto-history-finalizer'
require agents/auto-test-fixer.md 'question: deny'
require agents/auto-reviewer.md 'question: deny'
require skills/post-plan-autonomy/SKILL.md 'OUTCOME: continue | plan-delta | needs-context | safety-decision'
require install.sh 'auto-history-finalize'
require install.sh 'plugins/*.js'
require ../modules/local-llm-nixos.nix 'OLLAMA_NO_CLOUD'
require ../flake.nix 'local-config'
require ../modules/local-agents.nix 'local.opencode.agents'
require ../modules/local-agents.nix 'local.opencode.build'
require ../modules/local-agents.nix 'local.opencode.plan'
require ../modules/local-agents.nix 'localOpenCodeBuiltInAgents'
require local-profile.nix 'builtins.getFlake'
require local-profile.nix 'localConfigPath'
require plugins/local-llm-routing.js 'id: "local-llm-routing"'
require plugins/local-llm-routing.js 'execFile'
require plugins/local-llm-routing.js 'profile?.builtInAgents'
require plugins/local-llm-routing.js 'reasoningEffort'
require plugins/redact-credentials.js 'id: "redact-credentials"'
require plugins/redact-credentials.js '"execute.after"'
require ../home/default.nix 'plugins/redact-credentials.js'
if grep -qF 'local-agents.json' "$ROOT/../home/default.nix"; then
  printf 'Home Manager must not generate the OpenCode local profile\n' >&2
  exit 1
fi
if grep -qF 'config.model = profile.model' "$ROOT/plugins/local-llm-routing.js"; then
  printf 'local routing must not override the top-level OpenCode model\n' >&2
  exit 1
fi
# OpenCode v2 ignores a plugin that exports a function; it needs { id, setup }.
if grep -qE '^export default (async )?function' "$ROOT"/plugins/*.js; then
  printf 'plugins must export a v2 { id, setup } definition, not a function\n' >&2
  exit 1
fi

# Plugin behavior tests drive the real plugin files with a fake OpenCode context.
if command -v node >/dev/null 2>&1; then
  for plugin_test in "$ROOT"/tests/*-test.mjs; do
    output="$(node "$plugin_test" 2>&1)" || { printf '%s\n' "$output" >&2; exit 1; }
    printf '%s\n' "${output##*$'\n'}"
  done
else
  printf 'SKIPPED plugin behavior tests: node not found\n' >&2
fi

printf 'config contracts passed\n'
