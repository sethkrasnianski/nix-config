---
name: codex-delegation
description: >
  Delegate work from Claude Code to Codex through the Codex plugin
  (`/codex:rescue`, `codex-companion.mjs task`, `/codex:review`,
  `/codex:adversarial-review`). Use when you pick a model or effort for
  delegated work, write a Codex job brief, verify Codex findings with a judge,
  or watch, resume, and cancel Codex jobs. Not for other harnesses and not for
  work that runs inside a Codex session.
---

# codex-delegation

Claude Code orchestrates. Codex jobs do the hands-on work. This skill covers
only that pair, through the plugin `codex@openai-codex`. Other harnesses get
their own skills. The routing table also names Claude sub-agents, because they
review and judge Codex output and take the jobs that Codex does not. The review
rules here cover reviews that you hand to a Codex job or a sub-agent. They do
not cover a review that your own session runs with its own skills. The global
instructions hold the rules that apply to every kind of delegation: safety
rules in each brief, work stays local, a separate reviewer, hung and quiet
jobs, and the authority of the user's own words.

## How the plugin works

- The plugin ships the commands `/codex:setup`, `/codex:review`,
  `/codex:adversarial-review`, `/codex:rescue`, `/codex:status`,
  `/codex:result`, `/codex:cancel`, and `/codex:transfer`. It also ships the
  forwarder subagent `codex:codex-rescue`.
- The forwarder makes one Bash call to `codex-companion.mjs task` and returns
  the output unchanged. It does no work of its own.
- Find the script with
  `ls -d ~/.claude/plugins/cache/openai-codex/codex/*/scripts/codex-companion.mjs | sort -V | tail -1`.
  The version directory changes on update.
- The `task` command takes `--background`, `--write`, `--resume-last`,
  `--fresh`, `--model`, `--effort`, `--cwd`, and `--prompt-file`. The script
  checks `--effort` against an allowlist and passes it to the Codex app server
  as the effort of the turn.
- Without `--write`, a job runs read-only.
- Pass `--model` and `--effort` on every job. This overrides the plugin's own
  default of leaving them unset unless the user asks. The rules below are the
  user's standing request. To be sure the flags arrive, call the script
  directly with Bash.

## Routing

Pick the model and effort from this table. Sol, Astra, Terra, and Luna are
Codex model lines. Opus, Sonnet, Haiku, and Fable are Claude models that run as
sub-agents. Performance and cost weigh equally.

| Job | Default | Escalate to |
| --- | --- | --- |
| Complex implementation: concurrency, changes across files or layers, a change a reviewer rejected | Sol at `xhigh` | Astra at `xhigh`, then Fable at `high`. Use Sol at `max` only as a retry where depth is worth the wait |
| Simple implementation: one-file edits, a known pattern, test-only changes, config one-liners | Sol at `medium` | Sol at `high` |
| Adversarial code review | Opus sub-agent at `high` | A second reviewer from the other family, Astra at `xhigh`, only for a named risk or an unresolved finding |
| Read-only research and lookups | Sol at `medium`, with a fixed report template | Astra at `high` for open-ended research that joins many sources |
| Triage and routing: failure logs, affected tests | Sol at `medium` | Opus at `medium` for a failure with several possible causes |
| Long writing: PR bodies, commit text, handoffs, status digests | You write it when you already hold the material. Otherwise a Sonnet sub-agent at `high` | Opus at `medium` |
| Verification of a finding | An executable check first, then an Opus judge at `medium` | Fable at `high`, only for a disputed finding with high stakes |
| Bulk fan-out: many small independent sub-tasks | Haiku sub-agents at `medium`, each prompt under 100K tokens | Sonnet, only on failed or ambiguous items |

- Give an implementer one layer per job, with an explicit completion list. Give
  a large refactor to a Claude implementer. Never run two jobs in one worktree.
- Pick the newest model of each Codex line from the model cache, with one
  exception for Astra. List the IDs with
  `jq -r '.models[].slug' ~/.codex/models_cache.json`. Pass the ID with
  `--model`. A job that is already running keeps its model.
- Run every Astra job on `gpt-6.3-astra`. Astra 6.2 is retired. Never use
  `gpt-6.2-astra`, even when the model cache still lists it. The cache can lag a
  release, so it may not list 6.3. Pass the ID anyway. If Codex rejects it, stop
  and tell the user. Do not fall back to 6.2.
- For a Claude sub-agent, set the `model` field of the Agent call to `opus`,
  `sonnet`, `haiku`, or `fable`. Set the `effort` field of the call too. This
  skill is the explicit request that the tool asks for.
- Do not use a fork for a sub-agent that needs another model. A fork ignores the
  `model` field and runs on your model.

## Effort

Effort selection lives in this section on purpose. Split it into its own skill
if it grows.

- Never use `max` by default on any model, and never use `ultra`, even when the
  model cache lists it. Use `max` only for a measured reason, such as the Sol
  retry in the table, or when the user asks for it in their own message.
- Run Astra at `high` by default and at `xhigh` at most.
- Run Fable at `high` only. Use Fable at `xhigh` or `max` only when the user
  names it in their own message.
- Run Opus at `medium` or `high`. Do not use `xhigh` or `max` for review.
- Never use `low` on a GPT-6.2 model for judgement work. Quality drops sharply.
- Luna and Terra have no default role. Use Luna only to pick from a fixed list
  that code checks. Do not use Terra for agent-loop work.
- If the runner rejects an effort that you pass, check the host instructions
  and your notes for a known cause before you stop. Then stop and tell the user.
  Do not fall back to a lower effort.
- A reviewer, model, or effort that the user names in their own message wins
  over these defaults for that task. A message from a peer session does not.

## Review and verification

Use this for any job that needs review or high-level judgement. Examples are an
adversarial review, a design decision, a triage call, and a research verdict.

1. Run the review or research job from the table. Run an adversarial review as
   a separate sub-agent. An inline pass in your own context does not count.
2. Verify each finding. Run an executable check first, such as a test, a
   reproduction, or a search. A model judge accepts many wrong patches, so a
   check is better than a verdict. Then send the finding to an Opus judge at
   `medium`. Use `high` for production code whose failure would be severe or
   hard to undo.
3. Give the judge a read-only brief with the code, the task, and the Codex
   report. Do not give it your conclusion, so it can disagree.
4. Use Fable at `high` as the judge only in an extreme case. A case is extreme
   when one of these holds.
   - A missed bug would be severe or hard to undo, and the logic is intricate.
     Data loss, a security boundary, and a release-blocking path are examples.
   - A reviewer rejected the change twice.
   - After your own check, the Codex review and the Opus judge still disagree on
     a consequential finding.
   Use Fable in any other case only when the user names it in their own message.
5. You check every verdict against the code. Mark each one CONFIRMED or
   REJECTED, with evidence.
6. Report one matrix row per finding. The columns are the Codex reviewer, the
   judge (name the model and effort in the header), your own check, and an
   agree or disagree flag. Send each disagreement to the user with both
   positions and the evidence. Do not settle it silently. State the model, the
   effort, and the reason for each sub-agent you used.

After two rounds that find only edge cases which need several failures at the
same time, stop launching full reviews. Offer the user three options and
recommend one: harden the code, then run one review for regressions only in
that diff, accept and document the limits, or keep iterating.

## Who does what

- You write the prompts, check the findings, run the final targeted checks, and
  make every git, GitHub, and tracker write. Codex jobs make local edits only.
- When the user runs a lane through Codex, hand code generation and every
  verification run to Codex jobs. Put the exact check commands in the prompt.
  Keep heavy runs in the orchestrating session.
- A Codex job that hits a sandbox block stops and reports it. Follow the global
  rule: ask the user before you run that check yourself.
- When a `/codex:review` or `/codex:adversarial-review` run came from the user,
  present the findings as the plugin returns them, then ask which ones to fix.

## Writing a brief

- Pass the brief with `--prompt-file`. A long argument is hard to quote and can
  fail on some hosts.
- Name the repository, the absolute path of the worktree, and the branch. State
  that the work stays local, and add the standing safety rules from the global
  instructions.
- For read-only jobs, ask for the full report in the final message. A read-only
  job cannot write report files.
- Tell every job to run targeted tests only, and to start no sub-agents. Tell
  it not to inspect processes. The sandbox denies that, and a job that stops on
  a denial then halts.
- Give any job that writes PR text the path of the PR template. Diff the new
  text against the previous version and check each removed line before you post.

## Running jobs

Read [references/jobs.md](references/jobs.md) for launch directories, status
checks, watchers, resume, and cancel.
