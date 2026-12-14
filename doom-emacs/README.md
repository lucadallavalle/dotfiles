# Doom Emacs: agent workflow

One task = one git branch + one worktree + one Doom workspace + one agent.
Agents run through [ai-code](https://github.com/tninja/ai-code-interface.el); the backend is set in `config.el` (`claude-code`, later `pi`).

## Files

- `config.el`: ai-code setup, Magit worktree section, loads everything in `functions/`.
- `functions/agents.el`: the `SPC j` commands.
- `functions/sessions.el`: on the daemon's first frame, restores the last session and resumes all task agents; saves the session when idle.
- `tests/check.el`: the elisp checks pre-commit runs.

## Keys

| Key       | Action                                                        |
| --------- | ------------------------------------------------------------- |
| `SPC j n` | New task: branch, worktree, workspace, agent                  |
| `SPC j o` | Reopen an existing task worktree (workspace lost)             |
| `SPC j g` | Magit for this task's worktree                                |
| `SPC j e` | File tree (treemacs) for this task's worktree                 |
| `SPC j l` | Restore the layout: files, agent, file tree, dashboard        |
| `SPC j z` | Zoom the current window full frame; again to restore. Ends when you leave the workspace |
| `SPC j f` | Finish task (after merging): stop agent, remove worktree      |
| `SPC j r` | Resume the agent here, or restart the running one (`SPC u SPC j r`: fresh conversation) |
| `SPC j R` | Resume agents in all task workspaces                          |
| `SPC j p` | Pick an earlier conversation (stops the running agent)        |
| `SPC j h` | Workspace + agent on the main checkout, for questions         |
| `SPC j c` | Remove finished dispatched tasks in this repo (see Dispatch)  |
| `SPC j s` | Scratch agent in `~/scratch`                                  |
| `SPC j a` | One-off question, no session                                  |
| `SPC j d` | Toggle the sessions dashboard                                 |
| `SPC j j` | Jump to a workspace                                           |
| `SPC o c` | ai-code menu                                                  |

## How it works

- Worktrees live at `<repo>/.worktrees/<branch>`. They, `.ai.code.files/` and the task-file links are ignored through `.git/info/exclude`, so nothing of this is ever committed.
- Workspaces are named `repo:branch`. `SPC j h` in the workspace Doom made when the project was opened renames that one instead of adding a second. Each stores its worktree path as a workspace parameter, saved with the session.
- Resume continues the workspace's own conversation (`--resume <id>`), without a picker; with none recorded yet, the latest in the checkout (`--continue`).
- The task file is the prompt notebook: write under a heading, `C-c C-c` sends it to the task's agent. The real file is in the main checkout's `.ai.code.files/`, symlinked into the worktree, so it survives `SPC j f`.
- `SPC j n`, `SPC j o`, `SPC j h` and the restore open the file tree on the checkout and the dashboard.
- The dashboard refreshes every 10 seconds while visible. In it: `RET` jumps to the session's workspace, `g r` refreshes, `x` kills the session, `D` opens Magit, `q` hides it.

## Layout

Task and home workspaces keep one layout: files in the middle, agent on the right, file tree on the left, sessions dashboard at the bottom.

The layout check runs on `SPC j l`, on each switch to such a workspace, and at the end of `SPC j n`, `SPC j o`, `SPC j h`, `SPC j R`, `SPC j f` and `RET` in the dashboard.

| It finds                                         | It does                                                              |
|--------------------------------------------------|----------------------------------------------------------------------|
| The frame zoomed (`SPC j z`)                     | Leaves zoom                                                          |
| A panel (agent, tree, dashboard) in a file window | Unlocks the window and shows its last file, else the checkout folder (a dashboard's window is closed instead); logs `Layout repaired: …` in `*Messages*` |
| Nothing but panels                               | Turns the selected one into the file window, then as above           |
| A running agent, the tree or the dashboard not shown | Shows it in its panel                                            |

It leaves alone: splits and extra file windows, any other buffer in a file window (Magit, Doom dashboard), a panel on the wrong side, stray frames and their `#1` workspaces, an agent that isn't running (`SPC j r`).

## A task, start to finish

1. `SPC j n` from any file in the repo: it fetches and, if the main checkout is behind, offers to pull; then pick the start point, name the branch, say `y` to the task file.
2. In the task file, write the request under a heading and press `C-c C-c` on it. Three prompts follow:
   `Code change` (edit files) or `Ask question` (answer only); an instruction line to accept or extend with `RET`; whether the agent appends a summary to the task file.
3. Review with `SPC j g`. Merge from the main checkout: `SPC j h`, `SPC g g`, `m m`.
4. `SPC j f` in the task workspace.

After a daemon restart the task and home workspaces, agents (with their conversations), trees and dashboard come back by themselves.

## Dispatch

`agentfiles dispatch` starts sessions through `my/agent-task-start`, in `~/.config/agentfiles/config.json`:

```json
"launch": ["emacsclient", "--eval",
  "(my/agent-task-start (pop server-eval-args-left) (pop server-eval-args-left) \"auto\")",
  "{repo}", "/agentfiles:{skill} {args}"]
```

- Each launch: fetch `origin`, worktree `.worktrees/dispatch-<skill-args>-<time>` detached at `origin/main`, workspace `repo:dispatch-…` created in the background, agent started with the prompt as its first message and `--permission-mode auto` (kept on resume). If the agent isn't up after 3 seconds, all of it is removed and emacsclient exits 1, so the dispatcher retries.
- Finished dispatched tasks are removed at each launch in that repo and with `SPC j c`: agent exited, or idle with its conversation untouched for 3 hours. Kept when the worktree has uncommitted or unpushed work, or a frame shows its workspace.
- Timer: `systemd/user/agentfiles-dispatch.{service,timer}`, every 5 minutes; enable with `systemctl --user enable --now agentfiles-dispatch.timer`.

## Magit and review keys

Keys differ from stock Magit because of evil.

| Key                   | Where          | Action                                             |
| --------------------- | -------------- | -------------------------------------------------- |
| `TAB`                 | Magit          | Expand or collapse a file or hunk                  |
| `s` / `u`             | Magit          | Stage / unstage what is under the cursor           |
| `x`                   | Magit          | Discard what is under the cursor                   |
| `c c`, then `C-c C-c` | Magit          | Commit (`C-c C-k` cancels)                         |
| `]` / `[`             | Magit          | Next / previous file or hunk                       |
| `RET`                 | Magit          | Open the file at that line                         |
| `` SPC ` ``           | anywhere       | Back to the previous buffer                        |
| `SPC g ]` / `SPC g [` | file           | Next / previous changed hunk                       |
| `b b`, `b c`, `b x`   | Magit          | Switch, create, delete a branch                    |
| `m m`, `P p`, `F p`   | Magit          | Merge, push, pull                                  |
| `g r`, `q`, `?`       | Magit          | Refresh, close, all commands                       |
| `SPC w u`             | anywhere       | Undo the last window layout change                 |

## Why it is built this way

- **Worktree stored on the workspace, not derived from buffers.** Doom opens symlinks as their real file, so the task file looks like it belongs to the main checkout, and a workspace's buffer list can be empty.
- **Task files are re-tied to their worktree on open** (`find-file-hook`). ai-code keeps that link buffer-local, so it is lost on reopen and prompts would go to the main checkout.
- **`SPC j e` instead of `SPC o p`.** Treemacs keeps showing the main checkout in a task workspace.
- **`SPC j z` instead of `SPC w m m`.** Agent, tree and dashboard are side windows: `delete-other-windows` keeps them, and refuses to run from one.
- **Dashboard keys are rebound for evil.** Normal state hides the dashboard's own keys. `RET` is advised to switch workspace rather than pull the agent's buffer into the current one.
- **Dashboard refresh timer.** ai-code never refreshes it by itself.
- **Live agents are put back in the session list on every refresh.** ai-code cleans up a dead agent by buffer name and can drop a running one that reused the name.
- **No popup rule for the dashboard.** The `^\*` catch-all only exists with `(popup +all)`; this config uses `+defaults`.
- **`--continue`, not ai-code's resume.** ai-code's resume opens a picker per agent.
- **Each workspace records its conversation id** (saved with the session, refreshed when idle) and resumes that one. `--continue` alone takes the newest conversation in the directory, e.g. one run from a terminal there.
- **Backend specifics live in `my/agent-backend-specs`**: flags, how to read a running agent's conversation id, what to do before a continue. A backend without an entry uses ai-code's picker; without an id lookup, `--continue`.
- **A continue that fails falls back to a new conversation.** `--continue` exits when the checkout has no conversation yet, `--resume` when the id is gone; the start waits 3 seconds to see it. `SPC j R` waits once for all agents.
- **Background sessions are stopped before a `--continue` or a pick** (`claude stop`, conversation kept), not before `--resume <id>`: there they are copies with their own ids, possibly still working. In Claude Code, `←` on an empty prompt opens the agent view and moves the conversation to a background session, which outlives the terminal and makes `--continue` exit.
- **An exited agent's buffer is killed before the next start.** ai-code keeps it to show the error and counts it as running: the next start would ask for an instance name.
- **Handoffs stay in the repo's own `docs/HANDOVER.md`** (agentfiles convention), which works without Emacs. ai-code's handoff and task-resume commands are deliberately unbound.
- **`SPC TAB x` unbound.** Doom's "Kill session" deletes every workspace and agent in one key press.
- **Agents resume after every session load** (`SPC q l` too), not only at daemon start.
- **Layouts are saved without side windows**, and the panels are redrawn on each switch to a task or home workspace. Restoring side windows whose buffers are gone failed and lost the whole layout. Doom popups aren't saved either.
- **One layout check** (`my/agent--ensure-layout`, see Layout), not one per command. It isn't run on every window change: it would fight Magit, zoom and deliberate splits. A repair is logged because it means something put a panel in a file window: a bug to find.
- **Zoom ends when the workspace is left.** A workspace left while zoomed on a panel had that panel saved as its file window, locked to it; files then opened in a new frame.
- **`SPC j f` recognises squash merges**, in the main checkout or its fetched upstream. PRs are squash-merged, so the branch's own commits never reach `main`.
- **Dispatched worktrees are detached.** `execute-plan` cuts its chunk branches in worktrees of its own, `watch-pr` checks out the PR's branch: a generated branch would never be pushed, only deleted.
- **REPO and PROMPT go through `server-eval-args-left`**, not into the expression: a quote in a plan's file name can't break or inject elisp.
- **Folder trust**: Claude Code asks once per repo if the repo root is trusted, since worktrees live inside it.

## Not yet exercised

As of 2026-11-11: `SPC j o`, `SPC j s`, `SPC j a`, home workspace resume after a restart. As of 2026-11-14: `SPC j p`.

As of 2026-11-24, `SPC j p` once opened an extra Emacs frame; not reproduced since.

## After changes

- `config.el` or `functions/`: restart the daemon, or `M-x eval-buffer`.
- `init.el` or `packages.el`: `~/.config/emacs/bin/doom sync`, then restart the daemon.
- Restart the daemon: `systemctl --user restart emacs`, then `emacsclient -c`. `SPC q q` only closes the frame.
- The session saves itself after two idle minutes and on exit; `SPC q s` forces a save right now.
- `doom upgrade` can rebuild `.local` and drop the saved session: bring each task back with `SPC j o`.
- `doom upgrade` also updates ai-code, whose internal functions `functions/agents.el` relies on. A warning at startup names any that are gone; retest `SPC j n`, `SPC j g` and the dashboard anyway.
- Commits that touch elisp run `pre-commit run doom-elisp`: every file must read, `functions/` must byte-compile without warnings against the installed Doom and packages, and indentation must match Emacs (fixed in place; stage again).
