# Global agent instructions

Tool-agnostic guidance applied across every project. Source of truth lives in
this repo's `agents/AGENTS.md`; each agent CLI reads it through an alias into
`~/.agents`.

## Start of a session

Before your first action, read these files when they exist. Skip any file whose
text is already in your context.

- Host instructions: `~/.config/agents/AGENTS.local.md`. It holds rules for this
  computer only. Claude Code loads it through the import at the end of this
  file. OpenCode loads it through its `instructions` setting.
- Workspace instructions: each `AGENTS.md` in the parent directories of the
  repository root, from the outermost down to your home directory. Skip a parent
  directory that is itself a Git checkout.

## General guidelines

- Favor quality, simplicity, robustness, scalability, and long-term maintainability when making technical decisions; do not over-optimize for short-term development cost.
- Begin bug fixes by reproducing the issue. Prefer an end-to-end reproduction that closely matches the affected user experience.
- Hold end-to-end tests to a high visual standard, including pixel-level accuracy. If an unrelated visual defect is clearly apparent, consider addressing it as a separate atomic fix.
- Treat lint errors, test failures, and flaky tests as engineering defects that require resolution. When unrelated failures surface, consider addressing them as a separate atomic fix.
- Finalize plans as atomic, independently reviewable units of work. Each unit must
  include its verification, precise staging, and commit step before the next unit
  begins. Never include unrelated pre-existing changes in a plan commit. Before
  reporting the plan complete, run `git status` and confirm no planned changes
  remain staged or unstaged.
- Prefer `<project-root>/.agents/worktrees/<worktree-name>` when creating Git
  worktrees. Use the primary checkout as the project root. This gives all agent
  harnesses a shared location for each project's worktrees.

## Code Search

When the client exposes the external `code-search` skill, use it for initial
discovery in an unfamiliar repository, semantic searches across files, or
finding implementations related to a known location. Do not try to resolve
that external skill through the current project's `.agents/` directory. For a
single known file or symbol, use the client's built-in file/content search
directly instead of invoking the skill.

## Safety and permissions

- Never stop a process with `pkill -f`, `killall`, or `pkill <name>`. Kill only
  PIDs that you captured when you started the process. Other sessions on the
  same machine often run identical commands, and a pattern match kills their work.
- Treat a permission denial or a sandbox block as a decision. Stop that line of
  action and report it verbatim: what you tried and why. Do not reach the same
  goal by another route. This includes reading credential files, switching
  roles, and retrying with variations. Never guess passwords. Label any evidence
  gathered after a denial exactly as you obtained it.
- When a delegated job reports a sandbox block, ask the user before you run that
  check yourself.
- Call a check "read-only" only when it uses API reads such as `get`, `list`,
  `describe`, and `logs`. Port-forward, `exec`, and HTTP requests to a running
  service are not reads, even a GET to a health endpoint. Label each step by
  what it touches. Ask before you send requests to a live service when the
  user said "read-only".
- Follow the instructions of the repository you work in, plus the global,
  workspace, and host instruction files that your tool loads. Do not copy rules
  from another repository into a change or a sub-agent brief, even when the rule
  looks like good practice. Propose the rule as a separate change in the other
  repository.

## Host instructions

Claude Code loads the host file through this import. A missing file is skipped.

@~/.config/agents/AGENTS.local.md
