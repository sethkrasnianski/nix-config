---
name: restart-procedure
description: >
  Prepare every open agent session for a restart of this computer, then print
  the commands that resume each one. Use when the user runs "/restart-procedure",
  or says they must restart or reboot this machine or computer, or asks to save
  all their sessions before that. Do not use it to restart a single program,
  server, or container. Also use when a message says "Use the restart-procedure
  skill to join round ..." (save state and report ready) or "... to resume from
  round ..." (continue after the restart).
argument-hint: "[only NAME...]"
allowed-tools: Bash(~/.agents/skills/restart-procedure/scripts/restart-ledger.sh *), Bash(${CLAUDE_SKILL_DIR}/scripts/restart-ledger.sh *)
---

# restart-procedure

A restart ends every open agent session. This skill saves each session's state
first, then prints one command per session that resumes it.

All sessions share a ledger on disk. Readiness comes from files in it, not from
chat messages, so any harness that can run a shell command can take part.
Messages only wake sessions up. The ledger lives under
`~/.local/state/agent-restart/<round>/`, which survives a reboot.

Call the helper with this exact path (it is the one the permission rule allows):

```
~/.agents/skills/restart-procedure/scripts/restart-ledger.sh <subcommand>
```

Run it with `--help` for the subcommands. Below, `LEDGER` means that path.

Pick the mode from what triggered the skill:

- The user asked for a restart: **start**.
- A message says to join round `R`: **join**.
- A message says to resume from round `R`: **resume**.

## start — coordinator

1. `LEDGER begin` prints the round id `R`. Pass `--only NAME...` when the user
   named sessions; this session is always kept. Then `LEDGER status R`. Show
   one line per session. The word in brackets is the source: `guessed` means
   the helper matched an OpenCode terminal to the newest session in its
   directory, so the match may be wrong.

   Ask the user to confirm the list before you notify anyone if you chose this
   skill from the user's wording instead of the `/restart-procedure` command,
   or if the list has a `guessed` session.
2. Notify every session except this one:
   - **Claude session that `ListAgents` shows**: `SendMessage` to its name. The
     first line must stand alone: `Restart pending: save your state and report
     ready (restart-procedure round R).` The body: `Use the restart-procedure
     skill to join round R. Finish your current small step first, and start no
     new work. Coordinator: <your session name>.` Add the ` [ref]` only when two
     rows have the same name.
   - **OpenCode session**: `LEDGER notify-opencode R <sessionId>`.
   - **Anyone you cannot reach** (a background Claude session that
     `ListAgents` does not show, another harness): `LEDGER skip R <harness>
     <id, handle, or name> --reason "<why>"`. Use a value from `status`; `skip`
     refuses a session that is not in the round. Tell the user the line to
     paste into that session: `Use the restart-procedure skill to join round
     R.` For a background session, the user first runs `claude attach <handle
     or name>`.
   - If a send returns a delivery notice (held for approval, refused), tell the
     user which session needs approval. Do not retry.
3. Prepare this session with the **join** steps 2 to 5. Skip step 1 (you still
   have work to do) and step 6 (do not message yourself or end the turn). Do it
   before step 4, or the wait blocks on this session.

   Record the state of the work you had *before* the user asked for the
   restart, not the restart itself: `idle` if nothing else was open, `mid-task`
   if real work is unfinished. Add this line to the note: `Round R is
   finished. Do not run restart-procedure again.`
4. `LEDGER wait R`. In Claude Code run it with `run_in_background`; the default
   limit is 15 minutes, and peer replies that arrive meanwhile need no action.
   In a harness whose shell tool has a shorter limit, run `LEDGER wait R
   --timeout 60` and repeat after exit 3, up to 15 minutes in total. The user
   may interrupt at any time; `commands` works at any time.
5. Run `LEDGER commands R`. `status` and `commands` use the same order
   (confirmed sessions first). Show the sessions in that order with name,
   harness, and state, then the commands in one fenced block, one per line,
   each for its own new shell, in the same order. A session that stderr lists
   as `no resume command` has no line in the block. After the block, list
   every line `commands` printed on stderr: sessions that are not confirmed,
   with the reason, and any custom command to review before running. Give the
   round directory. Do not run the commands.

## join R — participant

1. Finish the current small step (one edit, one command). Start no new work.
   Do not commit, push, or stash unless the user already asked for it. Files
   on disk survive a restart.
2. List the processes that will die (dev servers, watchers, background tasks)
   and how to start each again.
3. If the harness has persistent memory, save durable facts you have not saved
   yet.
4. Save the note with the helper, so no file-write permission prompt blocks the
   round. Use a quoted here-document and do not write the file another way:

   ```
   LEDGER note R <<'EOF'
   state: mid-task | waiting (and the exact question) | idle
   goal and steps done: ...
   next step: ...
   processes to start again: ...
   git status: ...
   EOF
   ```

   Refer to plans, PRs, issues, and commits by path or URL; do not copy them.
   Redact secrets and personal data.
5. `LEDGER ready R --state mid-task|waiting|idle`. It refuses if the note is
   missing. Claude Code and OpenCode need no other flag: the helper builds the
   resume command. Any other harness must also pass `--harness H --session ID
   --cwd /absolute/launch/dir --resume-cmd '<command>'`, where the command
   starts with `cd` to that directory and reopens this session.
6. In Claude Code, reply to the coordinator with `SendMessage` (`to` is the
   `from` attribute of the notice): `Ready for restart: <your name>.` Then end
   the turn and do no more work.

## resume R — after the restart

1. `LEDGER note-show R` prints the note. If there is none, this session never
   confirmed; work from the conversation.
2. Check the real state, as in the `please-continue` skill: git status, and
   which processes died. Start again the processes the note lists, if the work
   in progress needs them.
3. By the state in the note:
   - `mid-task`: continue the work.
   - `waiting`: repeat the open question to the user, and stop.
   - `idle`: say in one line where things stand, and stop.

## Limits

- An OpenCode coordinator cannot message Claude sessions. Those sessions still
  get a resume command from the roster. Show the user the line to paste.
- OpenCode does not report which session a terminal has open. A terminal
  without `-s` on its command line is matched to the newest session in its
  directory, or in the directory it was started with. A fresh terminal that
  has no session yet is therefore matched to an older session, and the notice
  wakes that session. The user can leave it out with `--only`. Terminals
  started with `--standalone` or `--server` are not visible. A pending OpenCode
  session whose terminal process has gone counts as exited.
- OpenCode may only list the sessions of one directory. The helper asks again
  for each terminal's directory and fetches running sessions by id, but this is
  not verified against a service with many sessions.
- A Claude peer in a different permission mode may hold the notice until its
  user approves it.
- Resume commands run `cd <launch directory>` first; Claude finds a session
  only from the directory it started in. They do not repeat launch flags such
  as `--model`, `--add-dir`, or `--permission-mode`. The `claude` shell function
  adds the MCP config.
- Rounds stay on disk, and notes may hold sensitive context. Delete old round
  directories under `~/.local/state/agent-restart/` when they are no longer
  needed.
