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

## Host instructions

Claude Code loads the host file through this import. A missing file is skipped.

@~/.config/agents/AGENTS.local.md
