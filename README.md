# Sweep

English | [中文](README.zh-CN.md)

A macOS menu bar utility that automatically cleans up build caches, idle dependencies, download caches and stale AI-agent conversations, so your disk always keeps enough free space. It can also end idle processes that agents leave behind, to give memory back.

It started when a Next.js project's Turbopack dev cache quietly grew to 136 GB. Together with agent session logs and package caches, that filled a 1 TB disk to 97%.

## Components

| Part | Location | Role |
|---|---|---|
| `SweepCore` | `Sources/SweepCore` | Rules, scanning, deletion, the pin list and scheduling — all the logic lives here |
| `sweep` | `~/.local/bin/sweep` | Command-line tool, called by the scheduled job and by agents |
| `Sweep.app` | `/Applications/Sweep.app` | Menu bar panel: status, per-rule details, settings, manual cleanup |
| Scheduled job | `~/Library/LaunchAgents/com.jacklee.sweep.daily.plist` | Runs `sweep run --scheduled` every 10 minutes |

The menu bar app is only a window for viewing and control. Scheduled cleanup keeps running when it is closed.

## Install and upgrade

**Download** (recommended): grab `Sweep-x.y.z.dmg` from [Releases](https://github.com/jackleeio/sweep/releases), open it and drag Sweep into Applications. It is signed with a Developer ID and notarized by Apple, so it opens without warnings. It runs on Apple silicon and Intel Macs with macOS 13 or later; the rounded Liquid Glass look needs macOS 26 or later.

On first launch the app sets itself up:

- It registers the scheduled job as a background item. If macOS asks, allow Sweep under System Settings › General › Login Items & Extensions.
- It links its built-in CLI to `~/.local/bin/sweep`, which agents use to pin conversations. An existing file or an unrelated link at that path is never replaced. Add `~/.local/bin` to your `PATH` if it isn't there yet.

Automatic cleanup stays off until you confirm a cleanup by hand once.

**From source**:

```bash
./scripts/install.sh     # build and install; run again to upgrade
./scripts/uninstall.sh   # uninstall (keeps settings, pin list and logs)
```

Requires Xcode or Apple Command Line Tools (the Swift toolchain; tests use Swift Testing and run without full Xcode). A source install puts its own scheduled job in `~/Library/LaunchAgents`, and the app then skips registering its bundled one.

## When it cleans

The scheduled job wakes up every 10 minutes and almost always exits immediately:

- **Daily**: the first wake-up after 03:00 runs a cleanup. If the Mac was asleep, it catches up after waking.
- **Low space**: when free space drops below the floor (100 GB by default), it cleans right away instead of waiting for the next day — at most once an hour.
- **Below target**: if free space is still under the target (300 GB by default) after the daily cleanup, it runs a second pass with tighter rules.
- **Not yet confirmed**: until you confirm a cleanup by hand once, it only scans and notifies; nothing is deleted.

Tighter rules mean: cache rules go from "untouched for 3 days" to "untouched for 1 hour", package caches are emptied regardless of their cap, and the idle-dependency threshold drops to 3 days. Conversation rules are never tightened — low disk space never speeds up conversation deletion.

## Rules

| Rule | Scope | Cleaned when | Default |
|---|---|---|---|
| Build caches | `.next`, `.next-*`, `.turbo`, `.nuxt`, `.output`, `.svelte-kit`, `.astro`, `.parcel-cache`, `.expo`, SwiftPM `.build/{out,index-build,arm64-apple-macosx,x86_64-apple-macosx}` (never `checkouts`/`repositories`), `*.bun-build`, `src-tauri/target` (with valid 43-byte `CACHEDIR.TAG`) under `~/Projects` (plus auto-discovered `~/Documents/Projects`, `~/Documents/Codex`) | Untouched for 3 days, or a single cache over 10 GB | On |
| Idle project dependencies | `node_modules`, and virtual envs that have a lockfile or requirements file | The project hasn't changed for 14 days | On |
| Worktrees and build copies | `~/Projects/*-worktrees/*`, `~/Projects/*-build*`, `~/.codex/worktrees/*/*`, `~/.claude/worktrees/*/*` | Clean git worktrees, untouched for 14 days, with all commits on a branch | Off |
| Package and tool caches | Yarn, npm, pnpm, bun, uv, pip, `Homebrew/downloads`, `Homebrew/Cask` (never `Homebrew/api`), Docker Scout | All emptied once their total exceeds 20 GB | On |
| App caches | Other apps' caches in `~/Library/Caches` (skipping `Homebrew`, `Google`, and common EDR/security prefixes, with Chromium `SingletonLock` live-lock detection), stateless cache leaves of AI apps (Codex, Antigravity, Claude, Chrome DevTools MCP), and Chromium `code_sign_clone` leftovers under `/private/var/folders` | Untouched for 3 days (and app closed / 5-guard verified for `code_sign_clone`) | On |
| Agent temp directories | `~/.cache/bnbot-*`, `~/Library/Caches/bnbot-*`, `~/.gemini/antigravity/crashes/*`, and old AI agent version binaries (Claude Desktop, Claude CLI, Cursor Agent, `agent-browser`) | Untouched for 3 days; old versions keep the active version + 1 previous version (skipped if active version is uncertain) | On |
| Codex conversations | Session files in `~/.codex/sessions` and `archived_sessions`, including compressed `.jsonl.zst` | See the next section | On |
| Claude conversations | `~/.claude/projects/*/<uuid>.jsonl` and the matching directory | Untouched for 7 days and not pinned | On |
| Antigravity conversations | Conversation DBs, `brain/<uuid>`, and annotations under `~/.gemini/antigravity` (plus `-ide`, `-cli`) | See the next section | On |
| Agent artifacts | `~/.codex/visualizations`, `generated_images`, `~/.gemini/antigravity/browser_recordings` | Untouched for 30 days | Off |
| Voice-input recordings | Shandianshuo's `workspace/history/recordings` | Older than 7 days | On |
| Other large items | Docker's virtual disk, the Claude desktop VM image, Codex's index database, Antigravity's index database, BNBot's log database | Never cleaned, only shown | — |

These are the built-in defaults. Switches and thresholds can be changed under Settings in the menu bar panel and are stored in `~/Library/Application Support/Sweep/config.json`. Built-in path lists live in the code; the config file only stores additions (`extraPaths` and so on) and `excludes` (paths no rule will ever touch).

Rules that are switched off are still measured during a scan, so the panel shows how much they would free — but they don't clean anything and don't count toward the totals.

Some trade-offs:

- **Default project roots auto-discovery.** When `projectRoots` stays at its default `["~/Projects"]`, Sweep also includes `~/Documents/Projects` and `~/Documents/Codex` if they exist (without double-counting them in personal files). Explicitly customized `projectRoots` are never altered.
- **Build caches have a size cap and keypair protection.** A project you use every day is never "untouched for 3 days", which is exactly how that 136 GB cache grew. When a cache is over the cap but a dev server is running, Sweep leaves it alone and sends a notification instead. Any build cache containing `*-keypair.json` is never deleted, and `src-tauri/target` is only matched after verifying the standard 43-byte `CACHEDIR.TAG` signature.
- **Package caches are capped by size, not age.** They are in constant use, so emptying them on a schedule would only cause repeated downloads. Homebrew cleanup targets only `Homebrew/downloads` and `Homebrew/Cask`, never `Homebrew/api`.
- **Dependencies follow project activity.** A project's activity time is the newest of its source files, git operations and last install; all packages in one git repository share that time, so a monorepo is never half-cleaned.
- **App caches are hardened; AI apps only clean stateless cache leaves.** Top-level caches under `~/Library/Caches` skip `Homebrew`, `Google`, common EDR/security prefixes, AI tools (by default), and any directory with a live Chromium `SingletonLock`. For Codex, Antigravity, Claude, and Chrome DevTools MCP, Sweep targets only known stateless cache leaves (`Cache`, `Code Cache`, `GPUCache`, etc.) once the app has exited — cookies, tokens, and local storage are never touched. Chromium `code_sign_clone` leftovers under `/private/var/folders` require all 5 fail-closed guards (whitelisted Chromium bundle ID, single `.app`/`.app.bundle` child with matching `CFBundleIdentifier` and non-symlink executable, idle ≥ 1 hour, browser not running, and no open file handles).
- **Old agent versions prune fail-closed.** For Claude Desktop, Claude CLI, Cursor Agent, and `agent-browser`, Sweep keeps the active version plus 1 previous version; if the active version or running command list cannot be confirmed, nothing is deleted.
- **Only safe worktrees are removed.** A worktree must be a git worktree with no uncommitted or untracked changes, and its current commit must be on a branch. Removal only deletes the checked-out files; the branch stays in the main repository. Plain copies that aren't git worktrees are only ever shown.

### How Codex conversations are judged

Sweep reads Codex's own state (`state_5.sqlite` and `.codex-global-state.json`) read-only and sorts conversations into groups, each shown in the panel with its count and size:

| Group | Action |
|---|---|
| Pinned in Codex | Keep |
| In a pinned project (by working directory, assignment or sidebar order) | Keep |
| Marked with `sweep keep` | Keep |
| Updated within 7 days | Keep |
| Untouched for more than 7 days | Delete |
| Archived | Delete after 3 quiet days |
| Sub-agent sessions | Follow their parent conversation: kept if it is kept, deleted if it is deleted |
| Files Codex no longer has a record of | Delete if untouched for more than 7 days |

If Codex's state can't be read, no Codex conversation is deleted.

Codex compresses old sessions into `.jsonl.zst`, and compressed files can't be searched for pin markers. So every scan binds `sweep keep` markers to their session IDs while the session file is still uncompressed. For markers that haven't been bound yet, any compressed file updated after the marker was created is treated as "might be it" and kept.

### How Antigravity (`agy`) conversations are judged

Sweep reads Antigravity's `conversation_summaries.db` and `annotations/<uuid>.pbtxt` read-only and groups UUID-named items across `conversations/`, `conversations_archive/`, `brain/<uuid>/`, `annotations/<uuid>.pbtxt`, and `implicit/<uuid>.pb` (never touching `knowledge/`, global `scratch/`, `builtin/`, or config):

| Group | Action |
|---|---|
| Running or not fully idle (`RUNNING` / `CANCELLING` / `not_fully_idle`) | Keep |
| Pinned or starred in Antigravity | Keep |
| Marked with `sweep keep` (via `ANTIGRAVITY_CONVERSATION_ID` or `transcript.jsonl` markers) | Keep |
| Updated or viewed within 7 days (ignoring `.db-shm` and empty `.db-wal` from read-only opens) | Keep |
| Untouched for more than 7 days | Delete (`.db` / `-wal` / `-shm`, `brain/<uuid>`, and annotation together) |
| Archived | Delete after 3 quiet days |
| Sub-agents and side questions | Follow their root conversation: kept if it is kept, deleted if it is deleted |

If `conversation_summaries.db` can't be read, no Antigravity conversation is deleted; an unreadable annotation file keeps that conversation.

## Safety rules

These are hard-coded and covered by tests:

1. Every item is re-validated right before deletion: it must exist, must not itself be a symlink, and after resolving symlinks must sit strictly inside its rule's root directory.
2. Any path containing a `memory` or `.git` component is refused, so Claude's memory directory can never be deleted.
3. Conversations are matched only by UUID-shaped file names; other files next to them never match.
4. Build caches and dependencies are skipped if they contain any git-tracked file, and also when git can't give an answer. Build caches containing `*-keypair.json` are always kept, and `target` directories must carry a valid 43-byte `CACHEDIR.TAG` signature.
5. Projects referenced from outside the project directory keep their dependencies. References include globally linked packages, commands on the PATH, agent skill links and scheduled-job configurations. `sweep refs` lists the references it currently detects.
6. Directories that can't be fully read are kept.
7. A corrupt config file aborts the whole run instead of falling back to defaults.
8. A corrupt pin list means no conversation is deleted.
9. Each deletion is logged immediately, so even an interrupted cleanup leaves a record.

Rules 5 and 9 were added after real mistakes: an early version deleted `bnbot-kit/cli/node_modules`, which the `bnbot` command was npm-linked to; and when that cleanup was interrupted, the log had nothing in it.

## Pinning conversations you want to keep

Tell the agent "pin this conversation, don't delete it". The agent runs:

```bash
sweep keep "label"
```

The instruction for this lives in `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`.

Conversations are recognized in two ways:

- Claude Code and Antigravity expose `CLAUDE_CODE_SESSION_ID` and `ANTIGRAVITY_CONVERSATION_ID`, so the session ID goes straight into the pin list.
- The command prints a marker (`sweep-pin:v1:<uuid>`). Command output is written into the session file, and before deleting, Sweep searches the file for markers in the pin list. Codex and Antigravity transcripts support this layer.

Only markers registered in the pin list count, so the prefix appearing in docs or source code never pins anything by accident.

```bash
sweep pins                 # list pinned conversations
sweep unkeep "label"       # unpin
```

## Full disk usage

The "Full disk usage" section of the panel breaks the whole disk down by area: project code, agents and developer tools, caches, app data, app containers, temporary files, your files, applications, the system, and the part that can't be measured. Each area shows its size, how much of it Sweep can clean, and whether it can be deleted and how to deal with it.

Measuring the whole home folder cold takes a couple of minutes, so it runs in the background after a scan and is cached for 6 hours; subsequent warm scans reuse the persistent directory cache. You can also click Refresh or run `sweep storage [--refresh]`. "Can't be measured" is used space minus everything that could be measured — mostly system-protected folders such as WeChat, browsers, Mail, the Photos library and the Trash.

### Three-layer scanning engine

To keep both menu bar scans and scheduled cleanups fast without giving up accuracy:

1. **L1 `getattrlistbulk` bulk traversal**: fetches entry types, sizes, mtimes, link counts, and inode numbers in batches to cut down per-file syscalls while deduplicating hard links.
2. **L2 cleanup-mode early exit**: during cleanup runs (`ScanMode.cleanup`), skips disabled rules and display-only items, and aborts directory traversal as soon as a file newer than the idle cutoff is found.
3. **L3 persistent directory cache + `FSEvents` incremental invalidation**: stores directory measurements in `dir-cache.bin` and replays `FSEvents` on the next run to invalidate only modified paths and their ancestors (falling back to a full rescan if events are dropped or the cache metadata doesn't match).

## Ending idle agent processes

Agents fill up memory as well as disk: every conversation starts its own set of MCP servers, dev servers and test runs are left running when the work is done, and terminal sessions stay open long after anyone uses them. In one investigation, processes on a 32 GB machine added up to 71 GB, and about half of it was this kind of leftover. The largest single one was a Turbopack dev server that had been running for a few hours and had grown to 8 GB.

This is off by default. Turn it on under Settings in the menu bar, or run `sweep procs on`. It doesn't depend on the "Automatic cleanup" switch: turning it on is the confirmation.

Once on, the scheduled job looks at the process table every 10 minutes and records how much CPU each process has used in total. A process that used less than 1% of a core between two looks counts as idle; terminal sessions use 5% and also require that their terminal received no input. A process tree is ended only after every process in it has been idle long enough, and then the whole tree goes together: SIGTERM first, then SIGKILL for anything still there after 5 seconds.

| Category | How it is recognised | Idle time before ending |
|---|---|---|
| Orphaned leftovers | Parent has exited and launchd adopted it, and it is itself an MCP server, a test, a build or a dev server, or runs from a temporary directory | 1 hour; dev servers and builds 3 hours |
| Codex tool processes | The MCP and tool processes the Codex app starts for each conversation (rea, blender, computer-use, node_repl and so on) | 3 hours |
| Dev servers and builds left by agents | `next dev`, `npm run build`, `bun test`, `tsc`, `vite` and the like with an agent (Claude Code, Codex, grok and others) among their ancestors, counted from the topmost one | 3 hours |
| Idle agent terminal sessions | Agent CLIs running in a terminal | 24 hours, and only while the system reports memory pressure |

When several agent-started dev servers run in the same project directory, only the one used most recently is kept; the others are ended after 30 minutes idle. Agents working on the same project only need one dev server between them.

There is also an optional cap: a dev server started by an agent is ended even while in use once its memory goes above the set value. It is off by default. A long-running Turbopack server keeps growing, and since someone is always using it, the idle condition never holds. The cap and the one-per-project rule above apply only to long-running dev servers, not to builds or tests: a build is supposed to use a lot of memory and exits by itself, and ending it halfway only makes the agent start over.

Safety rules:

1. Only recognised processes are ended. Long-running services you started yourself (proxies, sync daemons and so on) don't look like agent leftovers and are never touched.
2. A process seen for the first time is never ended, and an unreadable observation record starts over from scratch. Idle time counts from when the feature was turned on.
3. Only your own processes are ended. A tree containing another user's process is kept whole.
4. Services managed by launchd are not orphans. If launchd's service list can't be read, the orphan rule ends nothing.
5. Programs inside apps, extensions and XPC services are not orphans, and an orphan with a terminal counts only if it is an MCP server.
6. Claude Code's background tasks also have launchd as their parent. A process that refers to a session's temporary directory is kept as long as that session has shown activity within the last 6 hours.
7. Sweep itself and its ancestors are never ended, nor is any tree whose command line contains any text listed in `processes.excludes`.
8. The pid and start time are checked again right before ending, so a reused pid never gets the wrong process killed.
9. Rehearsals with `SWEEP_HOME` set only look and never end anything.
10. Each ended group is logged immediately (an `END` line).

```bash
sweep procs [--all]   # list processes agents left behind: whether each group would be ended, and why
sweep procs --end     # end the ones that have been idle long enough, now
sweep procs on | off  # turn automatic ending on / off
```

## Command line

```bash
sweep scan [--all] [--tight] [--rule <rule>] # scan only and list what would be cleaned; repeat --rule to filter specific rules
sweep scan --timing [--rule <rule>]          # time each rule's scan
sweep run [--dry-run] [--tight]              # clean now
sweep status                                 # status
sweep refs                                   # project paths referenced from outside
sweep storage [--refresh]                    # full disk usage and what can be deleted (--refresh bypasses DirCache)
sweep arm | disarm                           # turn automatic cleanup on / off
sweep procs|processes [--all] [--end]        # processes agents left behind (processes is an alias for procs); --end ends idle ones now
sweep procs|processes on | off               # turn automatic ending of idle processes on / off
```

Set `SWEEP_HOME=/some/dir` to point every path at another directory, for rehearsals that never touch real data.

## File locations

| Content | Path |
|---|---|
| Settings, pin list, run state, last scan results, directory cache (`dir-cache.bin`), process observations | `~/Library/Application Support/Sweep/` |
| Cleanup log (what was deleted or ended, how big, and why) | `~/Library/Logs/Sweep/sweep.log` |
| Scheduled-job output | `~/Library/Logs/Sweep/launchd.log` |

## Known limitations

- **Codex's index databases are not cleaned.** `~/.codex/state_5.sqlite` records each session file's path, and `thread_history_1.sqlite` holds another projection of the conversation contents (about 7 GB). Sweep only deletes session files and never touches these databases.
- **Sizes are estimates.** Hard links are handled, but APFS clones can't be detected, so the space actually freed may be less than shown.
- **System-protected folders can't be read.** WeChat, Chrome profiles, Mail, the Trash and similar require Full Disk Access; Sweep doesn't touch them.
- **Runs only in your own graphical session.** The scheduled job is a per-user LaunchAgent and doesn't run while you're logged out.
- **Process idleness is judged by CPU.** A process that sits waiting for you to look at it, using almost no CPU, also counts as idle; add such processes to `processes.excludes`. Terminal sessions also check for input, but switching window focus counts as input too, so a session can only be ended later than expected, never earlier.

## Development

```bash
swift test                                                       # all tests
.build/release/SweepApp --snapshot out.png --open conversations  # render the panel offscreen to an image (without the glass window)
SWEEP_DEBUG_FRAME=frame.txt .build/release/SweepApp --show-panel # keep the real panel open and write its frame, for screenshots
```
