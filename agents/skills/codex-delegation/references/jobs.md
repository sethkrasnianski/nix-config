# Running Codex jobs

Commands below use `C` for the companion script. Set it first:

```bash
C=$(ls -d ~/.claude/plugins/cache/openai-codex/codex/*/scripts/codex-companion.mjs | sort -V | tail -1)
```

## Launch

- Start a write job with `--cwd <primary checkout>`, and work in the worktree
  through `git -C <worktree>`. A job that starts inside a linked worktree can
  get that worktree's Git directory read-only.
- Use absolute paths with `git worktree add`. A relative path run from inside a
  worktree nests the new worktree.
- Run at most three jobs at once. The plugin queues a fourth job and it can stay
  queued after a slot frees. Cancel it and launch it again when two or fewer
  jobs run.
- Ask a write job for its report in the final message. The sandbox protects any
  `.agents` folder, so a job cannot write a report there. If you need a file,
  ask for `<worktree>/.reports/` and add that folder to `.git/info/exclude`.
- A job may fail to start `devenv shell`, because the sandbox makes the Nix
  cache lock read-only. Tell it which toolchain is already on `PATH`. A
  read-only job may also fail to run test runners that write cache files. Run
  those checks yourself.

## Status, result, and cancel

- Run `status`, `result`, and `cancel` from the primary checkout. The plugin
  keeps one broker for each working directory. From a worktree you see "No job
  found" or "No jobs recorded yet".
- Read a job's state from its JSON file instead of the status table. The file
  has `status`, `pid`, `threadId`, `logFile`, and `phase`. The files are in
  `~/.claude/plugins/data/codex-openai-codex/state/<workspace>/jobs/`.
- A finished job can stay listed as "running" or "finalizing". Then `result`
  can say "No job found". Read the final message from the job log, then cancel
  the stale entry.
- Killing the companion client does not stop the turn on the server. Use
  `node "$C" cancel <job>`.
- A cancel leaves the job's shell running under the shared app server. Stop it
  by its PID. Never stop the app server.
- A job can sit in `queued` with a dead PID and never start. Check the `status`
  field again after two minutes. If it is still `queued`, check the PID, then
  launch the job again.

## Is the job done

Do not wait for a completion message alone. A message can be lost. Check these
signs, in this order.

1. The `status` field in the job JSON is `completed`, `failed`, or `cancelled`.
2. For a Codex job, the rollout file ends with a `task_complete` event. Find it
   with `ls ~/.codex/sessions/YYYY/MM/DD/*<threadId>*.jsonl`. Check it with
   `tail -n 2 <rollout> | jq -r '.payload.type'`.
3. The changed files in the worktree have been quiet for 3 minutes. A job can
   report `completed` after an interim message while its thread, or the
   sub-agents it started, keep editing.

The log is stale when it has not changed for about 20 minutes. A cold build can
stay quiet for longer, so a brief may set another limit. Check the log with
`find <log> -mmin +20`. Then inspect the job. Inspecting is read-only. Check the
job status and whether its build processes still run. Never kill a process by
name. Report to the user before you cancel the job or launch it again.

## Watch jobs

- A watcher must end on a stale log as well as on completion. A watcher that
  waits only for the final status misses a hung job.
- On macOS under devenv, GNU `stat` shadows BSD `stat`. Use
  `/usr/bin/stat -f %m <file>` to read a file's modification time.
- zsh does not split an unquoted variable on spaces. Wrap a loop over a list of
  job IDs in `bash -c`, or use an array.
- Template for one or more jobs:

```bash
bash -c 'D=<jobs dir>; pending="task-a task-b"
while [ -n "$pending" ]; do
  next=""
  for t in $pending; do
    s=$(jq -r .status "$D/$t.json")
    case "$s" in
      completed|failed|cancelled) echo "$t $s" ;;
      *) if [ -n "$(find "$D/$t.log" -mmin +20)" ]; then echo "$t stale"; else next="$next $t"; fi ;;
    esac
  done
  pending=$(echo $next)
  [ -n "$pending" ] && sleep 60
done
echo all-done'
```

## Resume

- Do not use `--resume-last` when this session has more than one Codex task
  thread. It picks the newest thread of the session, which can be a thread you
  cancelled. It also throws while any task of the session still shows running.
- Start a fresh job with the original brief. Add a header that says an earlier
  job stopped part-way and that the job must continue from `git diff`.
- After any resume, check that the log line "Resuming thread" names the thread
  of the job you meant.
- A resumed thread keeps its first sandbox, even when you pass `--write`.
- A job that ends by asking a question may already have changed files. Inspect
  the branch before you launch it again. A fresh job with the full state is
  safer than a resume.
