# ghwatch

`ghwatch` is a project-local orchestrator for GitHub issues, pull requests, coding agents,
review agents, and asynchronous human feedback.

It runs as one durable foreground state machine. GitHub is the shared conversation surface:
implementation questions and worker test requests are posted to issues, human replies
wake the task again, and pull-request discussion drives review and rework.

The agent CLIs and models used for each role are configured per project. Built-in prompts can
also be overridden per project while the machine-readable ghwatch result protocol remains
stable.

> Status: early implementation. The core architecture, durable state, runner adapters,
> prompt overrides, issue triage, worker/reviewer/finalizer state transitions, human-response
> wakeups, worktree lifecycle, and CLI are implemented. Treat it as alpha until it has been
> exercised against several real repositories and agent CLI versions.

## Requirements

- Ruby 3.2+
- Git
- GitHub CLI (`gh`) authenticated for the repository
- at least the agent CLI(s) selected in `.ghwatch/config.toml`

The default configuration uses Claude, Codex, and OpenCode, but none is hard-coded to a role.
You can configure any supported runner/model combination.

## Install

Build and install the gem from a checkout. `--user-install` installs into your RubyGems user
directory, so it works with a distribution Ruby (e.g. Debian's `ruby` package) without root:

```sh
gem build ghwatch.gemspec
gem install --user-install ./ghwatch-*.gem
ghwatch --help
```

The same thing via Rake (builds into `pkg/`):

```sh
rake install:user    # gem install --user-install (no bundle install needed)
rake install:local   # gem install into the default GEM_HOME
```

The installed gem does not need Bundler or the source checkout.

### Putting `ghwatch` on your PATH

With `--user-install`, RubyGems puts the `ghwatch` executable in the `bin` directory of its
user gem directory, which is usually *not* `~/.local/bin`. On Debian with Ruby 3.3 it is
`~/.local/share/gem/ruby/3.3.0/bin`. Ask RubyGems where it is:

```sh
ruby -r rubygems -e 'puts Gem.user_dir'
```

and add its `bin` subdirectory to your PATH, e.g. in `~/.profile` or `~/.bashrc`:

```sh
export PATH="$(ruby -r rubygems -e 'puts Gem.user_dir')/bin:$PATH"
```

### Native extensions

The `sqlite3` dependency ships precompiled binaries for common platforms, and on Ruby 3.3
the `racc` gem needed by `toml-rb` is already bundled with Ruby, so a normal install does
not compile anything. If RubyGems does need to build a native extension (unusual platform,
or an isolated `GEM_HOME` that hides the bundled gems), install a compiler and the Ruby
headers first, e.g. `sudo apt install build-essential ruby-dev` on Debian.

### From a checkout (development)

```sh
bundle config set --local path vendor/bundle
bundle install
bundle exec ruby bin/ghwatch --help
```

Setting `path` keeps the bundle inside the checkout. Without it, Bundler tries to install into
the system gem directory, which is not writable without root on a distribution Ruby.

## Start a project

From a Git repository:

```sh
ghwatch init
```

This creates:

```text
.ghwatch/
└── config.toml
```

The configuration is intended to be committed with the project.

Then verify the local tools:

```sh
ghwatch doctor
```

Run ghwatch in the foreground:

```sh
ghwatch
```

or explicitly:

```sh
ghwatch run
```

For live agent stdout/stderr and a spinner with elapsed seconds, use `ghwatch -v`
or `ghwatch run --verbose`. The spinner appears only on a terminal; redirected output
contains agent text without animation. Only output emitted by the agent CLI can be
displayed: a CLI that buffers its answer will show a spinner until it emits output.
Normal invocation keeps the concise logs. Verbose display does not change result parsing.
The spinner runs while an agent subprocess is executing. Between cycles, a log reports
the next check time; the scheduler wakes at the earlier of the poll interval and the next
task retry deadline, rather than silently waiting past a retry.

Inspect durable state:

```sh
ghwatch status
```

## Updating

When ghwatch runs from an installed gem, installing a new version (for example
`rake install:user`) is enough: ghwatch notices the new files, waits until they stop
changing, and restarts into the new version with the same arguments at the next point
where no agent runs (between two actions, between cycles, or within a minute while it
waits). A run from a
source checkout does not restart itself.

## Durable state

The task state machine (states, transitions and reactions to outside events) is specified
in [ARCHITECTURE.md](ARCHITECTURE.md).

By default ghwatch reflects each task's state on its source Issue using a single managed
label, for example `ghwatch:implementing`, `ghwatch:changes-requested`,
`ghwatch:waiting-for-review`, `ghwatch:ready-to-merge`, `ghwatch:finalizing`, or `ghwatch:done`.
Human waits use `ghwatch:waiting-for-human-input` and `ghwatch:waiting-for-human-test`.
When ghwatch requests changes on another author's PR, the label and
`ghwatch status` show `ghwatch:waiting-for-author` and `waiting_for_author` respectively.
The task stays on the review lane. A push or a reply resumes review without
letting a worker change the author's branch.
Other task states use the same names with underscores replaced by hyphens. `done` means
the task completed; the Issue may remain open if more work is needed.

Every open Issue carries one of these labels, so none is left without a reason. Without an
active task it shows the triage assessment (or the task's end, whichever is newer):
`ghwatch:ready` (starts when a worker is free), `ghwatch:needs-split`, `ghwatch:blocked`,
`ghwatch:needs-discussion`, `ghwatch:deferred`, `ghwatch:followup`, `ghwatch:skip`, or
`ghwatch:untriaged` when triage has not judged it yet (for example beyond
`project.candidate_limit`). `ghwatch status` shows the reasons. An Issue left for a later
milestone (see `triage.active_milestones`) shows `ghwatch:deferred`.

To give an Issue or PR to someone else, assign it to them (any account other than the one
ghwatch works as) or label it `ghwatch:hands-off`. ghwatch then leaves it alone: triage
skips the Issue, the PR is not reviewed, and a task already working on either stops,
removing its worktrees but leaving the PR and its branch for them to take over. Such an
Issue carries none of ghwatch's status labels. Removing the mark makes the Issue a triage
candidate again; a PR of a stopped task stays out of review.

A PR made only for a test build or a measurement carries `ghwatch:no-merge`. A maintainer may
add it, and a worker or reviewer adds it when the Issue or a maintainer says the PR is not to
be merged. ghwatch never merges such a PR: reviews judge only whether it serves its purpose
safely, without asking for specification updates or polish, and once it passes, ghwatch says
so on the PR and waits. When a person closes it, the task ends instead of opening another PR,
and a note on the Issue lets triage judge what is left.

### Starting over when a PR has grown too complex

From the first review, disproportionate production code, duplicated work,
new state or abstractions and accumulating special cases prompt a deep review.
The deep reviewer checks the existing code and verifies constraints before
proposing a simpler approach. It requests changes in place where possible
and asks a person about unresolved requirements.

The deep reviewer can return `reimplement` once per issue for a worker PR
targeting the repository's default branch. It must explain why starting over
is preferable, give evidence and a concrete simpler design that meets the
same requirements, and identify regression tests to preserve. Size and review
count alone never trigger a restart. ghwatch posts the handoff on the PR,
records the PR number and reviewed commit locally, adds `ghwatch:reimplement`,
rechecks the issue and PR, and closes the PR unmerged.

ghwatch checks the result immediately and on the next poll, including after
an interruption. If the PR is still open, ghwatch removes the automatic
label and reviews it again. If a push raced the close, ghwatch reopens the PR
for review. Only a confirmed close at the reviewed commit counts toward the
one automatic restart per issue. That record survives reopening the issue.

Maintainers can also start over manually. Leave the issue open, add
`ghwatch:reimplement` to the PR, then close it without merging. Include the
reason, useful test results and any design constraints in the closing comment.
Create the label once in the repository if needed.

The label blocks automatic merging. On close, ghwatch links the old PR from
the issue and gives the worker a fresh branch from the latest default branch
in the existing worktree. The branch name ends in `-after-<old PR number>`.
The worker reads the old review and preserves regression coverage. Review,
CI and human waits start fresh. Local changes or a different local head stop
the switch. Remote cleanup uses a lease so a newer push survives.

Closing without this label keeps the existing branch. `ghwatch:no-merge`
takes precedence and ends the task. External PRs do not trigger reimplementation.

Open PRs that ghwatch works on carry a label from the same set: `implementing` (draft),
`changes-requested` (the worker is reworking it), `waiting-for-review`, `waiting-for-test-build`, `waiting-for-dependency`,
`ready-to-merge`,
`waiting-for-human-input` and `waiting-for-human-test`. PRs without a source Issue are
labelled too. When the PR merges or closes, or the task moves to another PR, its labels are
removed. Questions ghwatch asks on a PR mention `github.human_mentions`, or the repository
owner when that list is empty and the owner is a person, since nobody else is notified.

Required check failures return to review for diagnosis. While ghwatch waits for a
human reply or test, a new failure can send the PR back to review once per commit.
Known failures leave the wait intact even if some checks recover.
Only a regression attributed to the PR counts as CI rework. On upgrade, a task
that reached the rework limit solely because of an unclassified failure resumes
review with earlier rounds intact.

Labels are synchronized on task saves and each poll, including existing waiting tasks
after restart. A poll reads the open Issues and the open PRs updated on GitHub since the
last poll (in a few listing calls), and writes only labels that differ. Closed Issues are not
read. Only the known state labels are replaced; other labels remain intact.
An active task takes precedence over completed tasks for the same Issue. API failures
warn and retry on later synchronization without discarding saved task state.
Set `github.status_labels = false` to disable synchronization; existing labels remain.
The GitHub credential needs permission to create repository labels and edit Issue and PR labels.

Runtime state is not stored under `.ghwatch/`. It lives inside the repository's Git directory:

```text
.git/ghwatch/state.sqlite3
```

That means:

- `.ghwatch/` is project configuration and may be committed.
- `.git/ghwatch/` is machine-local runtime state.
- stopping `ghwatch`, logging out, or rebooting does not lose task state.
- worktrees can be resumed after a restart.

State is written through SQLite at each meaningful transition rather than only when the main
loop exits.

## Worktrees

By default implementation tasks use:

```text
.worktrees/issue-123
```

and branches such as:

```text
ghwatch/issue-123
```

The worktree survives repeated agent invocations. After finalization, ghwatch removes the
worktree, prunes Git worktree metadata, and removes the local task branch.

If a task worktree directory has disappeared (removed by hand, for example), the worker
recreates it from the local task branch, or from the PR head or pushed branch when the
local branch is gone; the finalizer, which edits nothing, runs from the repository root
instead. Removal makes read-only build outputs (such as Go's module cache) writable when
`git worktree remove` stops on them. A review workspace directory that Git no longer
knows about is removed only when its `.git` file still names that workspace's missing
administrative directory; other directories are refused.

While a task waits for a person (`waiting_for_human_input` or `waiting_for_human_test`),
ghwatch frees disk space: it removes the review workspace and runs
`project.human_wait_cleanup` in the task worktree, once per wait. The default,
`git clean -fdX`, deletes only Git-ignored files such as build outputs; commits, tracked
changes and other untracked files remain. Set it to `""` to keep everything, for example
when people test a build from the task worktree, or to another shell command such as
`cargo clean`. Existing waits are released on the next reconciliation.

The same command runs, once, when a PR is approved (`ready_to_merge`, then `finalizing`):
from then on nothing builds in the task worktree, since the merge waits on GitHub's checks
and the finalizer only reads, and a build can take tens of gigabytes. The review workspace
goes too. If changes are requested later, the worker builds again. Each look at GitHub
also removes `issue-N` and `review-pr-N` directories that Git no longer knows and no
active task uses, left when a removal stopped halfway, under the same `.git` file check
as above.

When issues need a triage agent, ghwatch fetches the default branch from `origin` and
updates a dedicated detached worktree named `ghwatch-triage` under `project.worktree_root`.
This leaves the user's checkout and local edits alone. If the fetch or checkout fails,
ghwatch logs the problem and retries on a later poll. Unchanged assessments and issues
settled by screening need no checkout.

A project's instructions may tell agents to make a worktree of their own. Extra worktrees
created during runs from the repository root or the triage checkout are removed with any
branch made with them once those runs finish. ghwatch excludes its own worktrees. One is
kept, with a warning, when a process works in it, when it has changes, or when its commit
is on no remote branch, since it may then be a person's or hold work. Agents are told
that human test instructions must not depend on files in these workspaces.

### Persistent build caches

To reuse dependencies across task worktrees, add this optional section to
`.ghwatch/config.toml` in a trusted project.

```toml
[build_cache]
enabled = true
slots = 2

[build_cache.env]
CARGO_TARGET_DIR = "{cache}/target"
```

Each worker, reviewer or deep reviewer holds an exclusive file lock during
its run, including model fallbacks. ghwatch expands `{cache}` in environment
values to the absolute path of a slot under `.git/ghwatch/build-cache/`.
Two slots cover the worker and review lanes. The same task and worktree
get their previous slot when available. When all slots are busy, the agent
runs with its usual environment. Other projects default to caching disabled.

For Cargo use the exact value above. On checkout or task changes ghwatch
runs `cargo metadata --frozen --all-features --format-version 1` and cleans
local packages by name with `cargo clean -p` for dev and release. This avoids
using a different checkout's code when incoming files have older timestamps.
Registry and Git dependencies remain cached unless they share a local
package's name.

ghwatch keeps packages under the workspace root's `vendor/` when the actual
tree, root `Cargo.toml` and `Cargo.lock` match the previous run. It checks
file contents including uncommitted files. Changes during a run, interrupted
runs, symlinks in the tree and unreadable inputs prevent cross-checkout reuse.
Only use this with self-contained vendored sources. Cargo still decides
whether to rebuild retained files. Older slots refresh on first use. If
metadata or cleanup fails, the agent uses its usual environment.
Use this with a root Cargo workspace, a current lockfile and standard host
profiles. Custom profiles, cross targets and separate build directories
are outside this cleanup. Scripts should read binaries from
`$CARGO_TARGET_DIR/debug` or `$CARGO_TARGET_DIR/release`. Worktree-local
`target/tmp` remains available for test data.

Slots persist after worktree removal and have no size limit. To reclaim
space, stop ghwatch and its agents before removing the build-cache directory.

### Agent writes

On Linux, `ghwatch status` reports writes and cancellations separately for
agent attempts completed in the last 24 hours. The counters come from
`/proc/PID/io` and include children the agent waited for, including builds and
tests. They omit detached processes and system-wide activity such as swap.
They cannot measure physical SSD writes. Unavailable or timed-out samples
are recorded as NULL and excluded from the measured count.

Each model attempt, including fallbacks, gets a row in `agent_runs` in
`.git/ghwatch/state.sqlite3`. The `cache` column records ghwatch's decision
(`cold`, `same`, `vendor`, `refresh`, `disabled`, `busy` or `fallback`).
To compare completed attempts by day and cache decision, run this query in SQLite.

```sql
SELECT date(started_at + seconds, 'unixepoch', 'localtime') AS day, cache,
       count(write_bytes) AS measured, count(*) AS attempts, sum(seconds) AS seconds,
       round(sum(write_bytes) / 1e9, 2) AS written_gb,
       round(sum(cancelled_write_bytes) / 1e9, 2) AS cancelled_gb
FROM agent_runs GROUP BY day, cache ORDER BY day DESC, cache;
```

### Comparing model attempts

`ghwatch runs` prints one JSON object per attempt, oldest first. Pass a task
ID to select one task. Add `--diff` to compute file, binary file, addition and
deletion counts from the two recorded commits at report time.

```sh
ghwatch runs issue-7 --diff
ghwatch runs > /tmp/ghwatch-runs.jsonl
```

- `prompt_version` fingerprints the role instructions (including overrides),
  result contract and language rules. `prompt_sha256` and `prompt_bytes` cover
  the exact stdin including task context and cache instructions. The metrics
  store neither prompt nor response text.
- `task_state`, `issue_number` and `pr_number` describe the task at launch.
  `result_status` is the model's response after protocol validation, before
  the action checks the handoff. `error_kind` and `exit_code` distinguish
  protocol errors, quota failures, timeouts and other failed attempts.
- The Codex and Claude runners request JSONL and JSON respectively, so
  `-v` can show structured events. Their usage covers the invocation. `input_tokens`
  includes cache reads (`cached_input_tokens`) and Claude cache creation
  (`cache_creation_tokens`). `output_tokens` is the reported output count.
  Missing counts, including OpenCode and plain text outputs, are null.
  Compare within a runner and model, and check the measured sample count.
- Linux `cpu_ms` includes waited-for children. `peak_rss_kib` samples VmHWM
  of the CLI process alone and can miss the last 100 ms. A launcher may show
  much less memory than its child processes use.
- `head_before` and `head_after` are local HEADs. The diff includes any base
  updates during that attempt and excludes uncommitted files. Missing commits
  give a null diff. For an entire PR compare its base and final head directly,
  since summing attempts can count rework twice.

Older rows retain their original measurements. For example, to check worker
outcomes and token coverage for each prompt version in SQLite, use

```sql
SELECT runner, model, substr(prompt_version, 1, 12) AS version, result_status, error_kind,
       count(*) AS attempts, count(input_tokens) AS measured,
       round(avg(input_tokens - cached_input_tokens)) AS avg_input_excluding_reads,
       round(avg(output_tokens)) AS avg_output, sum(seconds) AS seconds
FROM agent_runs WHERE role = 'worker' AND prompt_version IS NOT NULL
GROUP BY runner, model, prompt_version, result_status, error_kind;
```

## Roles and models

Everything is configured per project in `.ghwatch/config.toml`.

Example:

```toml
[roles.worker]
prompt = "worker.md"

[[roles.worker.models]]
runner = "claude"
model = "sonnet"
fallback_on = ["capacity", "quota"]

[[roles.worker.models]]
runner = "codex"
model = "gpt-5.6-luna"

[roles.reviewer]
prompt = "reviewer.md"

[[roles.reviewer.models]]
runner = "codex"
model = "gpt-6-luna"
```

The first worker is preferred. In this example Codex is used only when Claude reports a
capacity/quota condition. Ordinary command failures do not silently fall through.
Claude's limit messages ("You've hit your weekly / session / 5-hour limit") are classified
as `quota`, so they also trigger a fallback when `quota` is listed in `fallback_on`.

A model out of quota is not run again until its CLI says it comes back ("resets 7:50pm
(Asia/Tokyo)", "try again at 11:49 AM", "try again in 2 hours"; `retry_after` when it does not
say), so the role goes straight to the next model meanwhile. When every model a role may use
is out, the task (or triage) waits until the first one is back rather than trying again every
`retry_after`. A model is tried again within an hour whatever its CLI said, so a misread
message costs no more than that. Warnings that a limit is near ("used 90% of your weekly
limit") are not taken for being out of it. The times, and the line each was read from
(`model_limit:<runner>:<model>:said`), are kept in the state database, so a restart remembers
them and you can see why a model was left.

`test_judge` reads a person's answer to a reviewer's test request (see below). It needs no
build or workspace, so a light model will do; without `[roles.test_judge]` it runs on the
reviewer's models.

The built-in runners currently are:

- `claude`
- `codex`
- `opencode`

Runner executable paths and timeouts can also be overridden:

```toml
[runners.claude]
command = "claude"
timeout = "90m"
```

Agents build, test, push and call `gh`. Codex's own sandbox forbids the network and writes
outside the working directory (where a worktree's Git data lives), so ghwatch runs Codex
without it by default, as the other runners run. `[runners.codex] sandbox` chooses
`read-only`, `workspace-write` or `danger-full-access` instead of `none`.

## Prompt overrides

Built-in prompts ship inside the gem. A project only needs to store prompts that it wants to
customize, so upgrading ghwatch can improve the defaults without freezing every repository on
an old copied prompt.

List roles:

```sh
ghwatch prompt list
```

Copy one prompt into the project:

```sh
ghwatch prompt eject worker
```

This creates:

```text
.ghwatch/prompts/worker.md
```

From then on that file overrides the built-in worker prompt.

To start with all prompts editable:

```sh
ghwatch init --with-prompts
```

The machine-readable result contract is appended by ghwatch after the project prompt. A local
prompt can change policy and style without accidentally removing the protocol that the state
machine needs.

Prompt files are read for every invocation, so edits take effect immediately. `config.toml` is
also reloaded when its modification time changes; model assignments, timeouts, and most policy
knobs can therefore be tuned while ghwatch is running. Invalid edited TOML is reported and the
last valid configuration remains active.

## Humans are asynchronous participants

When an agent cannot safely proceed, it does not wait for terminal input. It returns a
structured `waiting_for_human_input` result. ghwatch posts the question to the related issue
with a hidden durable marker.

The flow is:

```text
agent
  -> waiting_for_human_input
  -> ghwatch posts an Issue comment
  -> human replies on the Issue
  -> ghwatch detects a later non-ghwatch comment
  -> ghwatch rechecks the dependencies in the current issue body
  -> the durable task resumes
```

If a dependency is still pending, ghwatch saves the answer and marks the task
`ghwatch:waiting-for-split-dependencies`. It checks again each poll without using
a worker slot. When the dependency is resolved or removed, work resumes with the
saved reply. The retained work on a parent does not wait for its own checklist.
Any issue can declare prerequisites in its body with `Depends on: #12, #34`
or `依存: #12, #34`. The numbers can refer to issues or PRs. These lines also
gate initial triage. Ordinary mentions in comments do not create dependencies.

Real-person verification uses the separate `waiting_for_human_test` state.

Workers prepare human testing according to the project's own development/test workflow:
complete available autonomous checks, prepare the required test subject, and record evidence
and usable instructions for the tested commit. Their `waiting_for_human_test` result is a
proposal: ghwatch persists its preparation information and sends the task to review first.
The reviewer runs applicable verification itself, returns preparation requiring code changes
to the worker with `changes_requested`, and requests
human testing only when the project requirements are met. Requests include the commit,
verified and remaining checks, access/startup instructions and expected results; no artifact
is required when the request explains why. These are agent instructions, not automatic
validation of builds or evidence. Existing human waits are not migrated.

An answer to the reviewer's test request is not reviewed again: in `checking_test_result`
the test judge reads it and the PR goes to the merge step when everything asked was
confirmed, back to the worker when the problem remains or a maintainer asked for code
changes instead (the check is asked again for the new head), or the person is asked for what
is missing. Only a PR whose changes differ from the tested head goes back to review; merging
the base in ("Update branch") neither does that nor ends a wait for a person.

This keeps product decisions, reproduction details, and test reports next to the GitHub work
that motivated them.

## State model

The important task states are:

```text
implementing
changes_requested
continuing
waiting_for_review
waiting_for_re_review
waiting_for_human_input
waiting_for_split_dependencies
waiting_for_human_test
checking_test_result
ready_to_merge
finalizing
done
```

Only implementation/rework states consume `max_workers`. A task that already has a PR and is
waiting for review does not block another issue from starting.

Between actions, at most once a minute, ghwatch looks at its tasks on GitHub again and
looks for new PRs, so a long backlog of agent work does not hide them until the cycle ends.

With `parallel_review = true` in `[project]`, actions run on two lanes at once: the worker
lane (implementing, rework and issue triage) and the review lane (reviews, test results,
merges and finalizing), so a review or a merge does not wait for a long worker run. Each lane
takes its oldest due task, as above. The main thread only looks at GitHub (every minute while
an agent runs, otherwise every `poll_interval`) and wakes the lanes. A task is acted on by one
thread at a time, and the look at GitHub leaves alone a task an agent is working on; git
commands on the repository run one at a time. With `-v`, one spinner line shows every agent
running. A new install, or INT, takes over once both lanes have finished their current
action. The setting is read at startup.

During long waits the scheduler checks both lane threads every minute, without
polling GitHub more often. If a lane exits unexpectedly, the scheduler logs the
restart and starts only that lane, at most once a minute. The lane reads the
current task state again. A slow or stalled thread that is still alive is left
alone to avoid running an action twice.

Each cycle discovers and processes existing PR tasks before triaging issues and running
tasks without a PR. PR rework, review, merging and finalization take precedence over new
issue implementation. Human waits and future retries are still respected, so a blocked PR
does not prevent unrelated issues from progressing. Issue tasks retain their registration
order; PR tasks run in ascending PR number order. Each PR can progress
through rework, review, merge and finalization in the same cycle, with at most six actions.
After each PR, runnable PR tasks are selected again from oldest to newest, including tasks
whose retry time arrived during another PR's execution. Issue triage starts only after
this pass has no remaining runnable PR tasks. PR tasks are checked again after triage,
before issue implementation, to account for retry times reached while triage was running.
Each PR is processed at most once per pass so an unchanged result cannot cause a busy loop.
An unchanged state stops that pass; repeated transitions reach the limit and schedule a
retry. Priority does not bypass review, checks or required human verification.

An open non-draft PR reported as `CONFLICTING` returns to its worker before human testing;
`UNKNOWN` is not treated as a conflict. Actual human-input blockers and failed-action retry
times remain respected. Externally discovered PRs get a reserved `.worktrees/pr-N` workspace
and local `ghwatch/pr-N` branch from their verified GitHub head. The task retains the original
PR head identity; the worker updates that existing head repository/branch without merging
or force-pushing. Existing unrelated workspace paths or branches are refused. Workspace
ownership is persisted so interrupted setup can resume without overwriting local work.

The normal reviewer first decides whether a PR needs the deep reviewer (subtle state or
concurrency, untrusted input or other security-sensitive behavior, performance-critical
paths, architectural changes, hard-to-verify platform behavior) and hands it over before
running long verification; routine changes it reviews itself. Both reviewers evaluate
correctness, security, performance, design and tests, and write the review as what is
good, what is wrong or risky, and concrete improvements, followed by what was checked.
Project-specific review concerns belong in the project's own instructions (AGENTS.md).

Before normal or deep review, ghwatch checks whether the PR head contains the current head
of its base branch. If not, it merges the base into the PR on GitHub (the "Update branch"
API, guarded by the expected head SHA) and reviews the new head on a later pass, so reviews
see what would merge, including newer verification tools on the base branch. A refused
update, such as a conflict or a fork without maintainer edits, is logged and the PR is
reviewed as is; the same head is not updated again. Workers are told to integrate the
remote PR head before committing more. Set `github.update_pr_branches = false` to disable.

A worker hands a PR to review only as it could be merged: when it does, ghwatch checks that
the task worktree has no tracked changes and no commits the PR lacks. Untracked files may
stay. A worker that left something is sent back once with the files and commits named; if
it hands over the same way again, a person is asked on the PR.

The review then runs in the task worktree, so it reuses what the worker built (`target/`
and the like) instead of building everything again. ghwatch first brings that worktree to
the PR head when nothing is lost: it fast-forwards a worktree that is behind (for example
after the branch update above), and moves one whose commits are all in the PR in another
form (a rebase someone pushed). A worktree that is not on its branch, has tracked changes,
or has commits the PR does not, means the work went astray: a person is asked on the PR,
and the review resumes when they reply. Before each worker run the worktree follows the PR
the same way, and is otherwise left for the worker to integrate.

Reviewers must leave the shared worktree as they found it. ghwatch records its branch, HEAD
and untracked files before the review and puts it back afterwards: tracked changes are saved
as a patch and reverted, new untracked files are moved out, and a moved branch or HEAD is
reset. What it finds is recorded on the task (the latest five) and kept under
`.git/ghwatch/review-leftovers/<task>/`; a review ghwatch did not see finish is put back when
ghwatch starts. Ignored files, such as build outputs, stay.

A PR ghwatch only reviews has no task worktree; ghwatch prepares a separate detached worktree
at `.worktrees/review-pr-N` for it, fetching the PR head and checking it matches the snapshot
SHA. An existing owned review workspace is updated to that SHA. Reviewers may build, run tests and use project-provided GUI verification tools
such as Xvfb; they cannot edit source, commit, push or merge. Review feedback must describe
the tested SHA, commands, observations and evidence paths. Human requests are limited to
checks the reviewer cannot perform. Reviewers may start CI or test-build workflows for the
PR commit, so a missing test build does not by itself send the PR back to the worker.

Reviewers start test builds only for a person's check or for measurements the issue asks for
(build time, package size). They measure once the PR has no blocking findings, and reuse an
earlier round's numbers when nothing since changes what is built. A check left for a person is
reported under its own heading, not as a blocking finding.

For a human test, reviewers return every required Actions run ID in `test_build_runs`,
including successful builds they reuse. They start only missing builds. The task waits in
`waiting_for_test_build` while a separate thread checks the runs. Once all succeed, ghwatch
adds links to every run and its unexpired artifacts to both the PR and issue requests.

Only unfinished runs set the wait. The thread checks at the latest expected finish time,
then every 30 seconds. If all runs are complete, the next poll picks them up. Each estimate
uses the workflow's median duration over its last ten successes, including queueing, or five
minutes without history. Each run allows three times that duration, at least 30 minutes,
from its start. A failure or a wait past the latest deadline sends the PR back to review.
A push or a person's comment also ends the wait and triggers another review.

Every review pass completes the code review, even when pending CI or test preparation
already blocks merge, and reports all blocking problems together. Re-reviews first check
the previously requested changes and the changes since, raising new findings in unchanged
code only for real defects within the issue's scope. Once a role has reviewed a PR, ghwatch
tells it the commit it reviewed, and its later reviews read and verify what came after that
commit instead of the whole PR, unless the changes rework the design or a person asks. A
normal review does not count for the deep reviewer, which sees the whole PR at least once.
When investigating excessive complexity, the deep reviewer considers the whole
design even during a re-review. See [Starting over](#starting-over-when-a-pr-has-grown-too-complex).
Otherwise, only a defect or regression the PR
introduces or worsens, or an unmet completion condition of the issue, blocks a PR. Problems
the base branch already has, and rare failure paths outside the issue that lose no data in
ordinary use, are filed as separate issues and linked in the review (`file_found_issues`,
default on; an open issue with the same title is linked instead). Filing also runs
when a review requests a CI rerun, waits for a dependency, retries or hands off to
deep review, even if the review has no public comment. Triage treats such an issue
as a report. For each finding the reviewer chooses an `order` based on which
change needs the other. Sharing a file alone does not imply a dependency.

- `independent` is the default. Both changes can proceed.
- `pr_first` adds a dependency on the current PR to the newly filed issue.
  Triage reassesses it when the PR merges or closes. Existing issues with the
  same title keep their original body.
- `issue_first` pauses the PR in `waiting_for_split_dependencies` until all
  prerequisite findings close. The next review starts fresh, including when
  a finding was closed without a fix. No worker slot is held during the wait.

When rework added a mechanism,
reviewers first ask whether a simpler form would do. After two review rounds in a row on one
theme, ghwatch asks a person to choose a direction instead of sending the PR back a third
time. Human test requests are posted on the source Issue
with its reporter mentioned, PR and test-build links, the tested SHA, artifact/startup
instructions, and steps with expected results. Replies are monitored on that Issue.
PR-only tasks use the PR conversation; existing waits retain their recorded reply channel.

The reviewer chooses how a person checks. When only a judgment of how it looks is left, it
asks them to look at screenshots it took under Xvfb instead of running a test build; when
they have to run it, it asks as above. ghwatch publishes the reviewer's screenshots as one
commit holding only the images, on a new branch named after `github.screenshot_branch_prefix`
(default `ghwatch-assets/`; empty turns this off), and appends them, numbered and linked to
that commit, to both the PR review and the request. A screenshot check whose screenshots
cannot be published is not sent; the review runs again. A person is asked to run only a test
build (or, in a project without one, to build it from commands). When the test build cannot
make what the check needs, such as a feature it leaves out, the reviewer answers it with
screenshots if they can, and otherwise asks a person what to do and files the missing support
as an issue. A maintainer's reply about how checks may be asked goes back to the reviewer,
which writes the request again.

When a check requires a person to install a system package, the reviewer returns
`waiting_for_human_input`. The PR request lists verified package names, their
purpose, observed errors, a copyable apt installation command and verification steps.
The human provisions the environment and replies on the PR; ghwatch then resumes review
so the reviewer performs the blocked checks itself. ghwatch does not install OS packages.

Separate review workspaces survive retries and CI waits. ghwatch removes them when the task starts
waiting for a person, and after confirming merge or closure, including externally
merged/closed PRs during reconciliation. The next review recreates the workspace.
Unowned directories, attached branches and tracked source changes are refused rather than
overwritten or deleted. Generated build outputs may be removed with the owned workspace;
publish evidence elsewhere if it must remain available after the PR closes. A PR changed
during review is retried against its new head before accepting the review result.

Reviewers must not change tracked files. After every review run in a separate workspace,
and when ghwatch starts, ghwatch checks each such workspace for tracked changes and, when it finds some, records
the time, what had just happened (which role and model ran, or the startup) and the changed
files on the task, keeping the latest five. Nothing is reverted, so the evidence stays;
the review stops as before until a person has looked. `ghwatch status` shows each active
task's last error and latest workspace change.

Agents often start servers, virtual displays and apps that detach into their own
sessions and outlive the agent. ghwatch marks every agent run with a `GHWATCH_RUN_ID`
environment variable, which such descendants inherit, and after the run stops (TERM,
then KILL) every process that still carries the mark. This uses `/proc` and does
nothing on systems without it.

Failures and protocol no-ops get a persisted retry time. A task does not become permanently
silent merely because a subprocess exited without producing the required ghwatch result.
Non-blocking review comments also schedule a retry, and CI/mergeability changes wake pending
reviews. Check changes alone do not invalidate an accepted review in `ready_to_merge`.
In `changes_requested`, a new non-ghwatch PR comment after the latest requested-changes
comment returns the task to review, even during a failed worker's retry delay. This lets
the reviewer consider new instructions or an environment fix. Each reply is consumed
once; confirmed conflicts stay with the worker and actual human-input waits retain their
existing reply channel.

## Triage

Discovery fetches up to 100 open issues and 100 open pull requests, then processes each
list in ascending number order (oldest first). Triage takes the oldest eligible issues
up to `candidate_limit`; previous assessment status does not change that order. The
triage agent still decides which candidates are ready to implement.

The triage role classifies issues as:

- `ready` — autonomous implementation can start now
- `blocked` — a human answer is required now
- `discussion` — a maintainer must first decide whether and how to do it
- `deferred` — waiting for a dependency, event or explicit instruction to resume work.
  This includes a parent issue whose child issues are still open
- `followup` — the issue's own work is done, and only a person's verification or reply is worth watching
- `skip` — not actionable for ghwatch
- `close` — nothing left to do or watch, such as a parent issue whose child issues are all
  completed; ghwatch closes it with a note. It does so only when every issue it mentions is
  closed as completed, or a maintainer wrote the last comment; otherwise it stays `deferred`

Triage runs at the end of every poll, once everything that could run has run and what is
left waits for CI or a person, and only while a worker slot is free: issues are looked for
when a worker can take one. New, reopened and newly discussed issues are therefore picked
up on the next idle poll. It runs in up to three stages and skips work it has already done:

1. When a maintainer explicitly postpones work until further notice, ghwatch records
   `deferred` with `wait_for=maintainer` locally. To resume, a maintainer must comment
   on the issue. Changes to maintainer comments go to the triage role to check for
   a new instruction. For `blocked` and `discussion`, ghwatch asks once and waits
   for changes to the title, body or human comments. These waits survive restarts
   and have no time limit. Bot comments, ghwatch posts, relabeling and unrelated
   merges leave them in place.

   Other assessments expire after `triage.reassess_after` (default `1d`).
   Unchanged means the same state,
   title, body and comments; ghwatch relabeling an issue does not count, and an issue
   whose `updatedAt` in the issue list is the one last seen usually needs no further read.
   A split part is reassessed when a declared dependency appears in or disappears
   from the open issue list. ghwatch checks the dependency itself to verify completion.
   An issue that is still open after its task finished (reopened, or waiting for
   verification) is judged again. An event-based `deferred` or `followup` issue is also judged again after any PR
   merge or issue close, since that is usually what it waits for. An unchanged
   `ready` issue starts as soon as a worker slot opens. Issues that are ready start oldest
   (lowest number) first; the model decides which are ready, not the order.
2. With `[triage.screening]` enabled, a decision model (TypeSafe Jev, `POST /v1/systemone`)
   judges eligible issues. It is given the full issue body, human comments (dated, with the ones
   posted since the last assessment marked), the open PRs, and the current state of the
   issues and PRs it mentions as `#N`, so it can tell whether what a `deferred` issue waits
   for is done. Inputs over 60,000 bytes go directly to the LLM.
   When there is maintainer input, Jev also checks for an explicit postponement
   and whether it still applies. Both answers must agree on an active hold and
   each meet the higher of `min_confidence` and 0.8. Older unanswered questions
   get this check on reassessment without repeating the question.

   Otherwise Jev can confirm `followup`, `skip` or an existing dependency wait at
   `min_confidence` (default 0.8). The LLM decides when a dependency wait begins.
   Issues it would start or comment on, replies to recorded human waits, issues that mention an issue or PR
   closed or merged since their last assessment (the wait may be over, and the model tends
   to keep it), and large issues go on. A split part whose declared dependencies are
   all completed goes straight to the LLM even if its parent is still open or the
   dependencies finished before the last assessment. If the API
   key (`TYPESAFE_API_KEY` by default) is missing or the call fails, everything goes on.
   Screening is off by default because the API is paid and needs a key.
3. The triage role (an LLM, with model fallbacks as for any role) judges the rest. It is
   given the same states of what each issue mentions as `#N`. Up to 30 mentions are looked
   up per issue, prioritizing task list items (`- [ ] #N`) and then declared split
   dependencies. When ghwatch closes an issue, it discards the cached state so the
   next lookup in the same run sees the change.

To plan work by milestone, list the ones to work on now in `triage.active_milestones`. An
Issue in any other milestone is left for later: triage does not read it, so it never starts,
and it carries `ghwatch:deferred`. Issues without a milestone are triaged as usual, and with
the setting absent milestones do not matter. Moving an Issue to an active milestone, or
adding its milestone to the list, makes it a triage candidate again. Triage is told each
issue's milestone and which ones are active, so an issue put off to a milestone now active no
longer waits for it. When the list changes, the LLM reassesses eligible issues
except those waiting on people. This decides only what
starts: a task already running on an Issue goes on, whatever its milestone becomes.

Triage asks whether an issue should be done before whether it can be. Proposals of
doubtful value or outside the project's goals, requests for behavior that could harm users
or third parties (hidden data collection, weakened security, malware-like behavior), and
large architectural changes become `discussion`, never `ready`, until a maintainer has
decided. ghwatch posts the concern and the decision needed once, labels the issue
`ghwatch:needs-discussion` (one of the status labels), and triages it again when the
discussion changes. Only comments
by the repository's owner, members and collaborators settle a decision: every issue and
comment given to agents says whether its author is one (`authorIsMaintainer`), so a
reporter cannot approve their own request. A maintainer's refusal turns it into `skip`.
Set `project.harmful_issues = "skip"` to ignore harmful requests silently, like a spam
filter, instead of putting them in front of a maintainer (the default, `"discussion"`).

A blocked issue may receive a concise clarification request. ghwatch avoids reposting the same
blocker when the reason and question have not changed.

### Size estimates

Triage estimates how much work each issue with work left takes, all its PRs together, as a
developer would spend it, on 1, 2, 3, 5, 8 and 13: 1 is done right away, 5 takes about half a
day (5 to 6 hours), and 13 is too large for one PR. The numbers between them are kept for when
it cannot choose. The estimate goes on the issue as a `size:N` label; a maintainer may change
the label, and triage keeps it unless the issue's scope changes. Size 13 requires
splitting. If the splitter finds the estimate was too high, it must give a smaller
estimate and explain why one PR suffices. Before implementation starts, ghwatch
updates the size label and both stored estimates, keeping the effort already recorded.
A missing correction or an invalid split plan leaves the task with the splitter.

An issue keeps its estimate once implementation starts. ghwatch adds up the time each agent
role spent on it and the PRs it took, across all of them. When the finalizer closes the issue,
it judges on the same scale what the work turned out to be, and ghwatch labels it `actual:N`
and `estimate:hit`, `estimate:under` (it took more) or `estimate:over` (it took less). Closed
issues can then be searched by estimate and outcome, for example
`is:closed label:size:3 label:estimate:under`. The estimates, effort and outcomes are also kept
in the state database's `estimates` table.

### Splitting issues

ghwatch prefers one PR per issue, including size 8. Triage sends a top-level issue
to the splitter at size 13 or when there is a concrete benefit to merging and verifying
changes separately. Such an issue is assessed `split` (labelled `ghwatch:needs-split`),
and its task starts in `splitting`. Each child must fit a single PR. A proposed child
of size 13 sends the plan back for revision before any children are filed. Triage
reassesses a child estimated at 13 and sends it directly to the worker once ready
with a smaller estimate, even after a previous PR.

How to cut it is the reviewer's decision, since it reviews the parts: the `splitter` role
runs with the reviewer's models (configure `[roles.splitter]` to change them) and reads the
issue and the code. It may find one PR enough after all, and then the worker starts; or ask a
maintainer when where to cut is a specification choice. Otherwise ghwatch files each part as
an issue, with its scope and how it will be checked, a `size:N` label, the parent's milestone,
and the lines `Parent: #N` and, for a part that needs an earlier one merged first,
`Depends on: #M` (`親 Issue:` and `依存:` in Japanese). The parts are linked as sub-issues of
the parent, and the plan is posted on the parent as a task list.

The plan and the parts can be edited on GitHub. The worker and reviewer see the current
parent plan. Each new plan includes the earlier checklist entries and dependencies.
For older plans posted in fragments, ghwatch reads the combined checklist until a new
complete plan is posted. Editing that complete plan replaces the earlier list.
Triage starts a part
once what it depends on is closed, keeps the parent deferred while a part in the plan is open,
and closes it itself, without asking a model, once they are all completed. A parent is never
worked on again: when a part is closed as not planned, it stays deferred until a maintainer
replies on it or edits the plan. The parent's estimate is labelled
`estimate:split`; each part is estimated and judged on its own.

During implementation or review, the worker can return `needs_split` or the reviewer
can return `split` on ghwatch's own PR. Both must explain why separate PRs are needed.
Time spent alone is insufficient. For a child or a further split, the splitter must
identify unexpected substantial work and compare its scope with the parent, siblings
and existing children. ghwatch checks that the comparison cites each related issue
and rejects repeated titles before filing any parts. The splitter judges overlap
between differently worded proposals. If an open child explicitly depends on the
work its parent kept, ghwatch declines to split that work again. The child may
need anything in that PR, and moving it to a new part could start the child too
early. Independent or closed children do not prevent a further split.
Unrelated findings follow the separate
issue-reporting process.

The splitter decides what the work under way keeps and files the rest as parts.
A part can wait for the kept work (`Depends on: #parent`), and triage starts
it once the parent's task is finished and its PR has merged. The parent issue itself stays
open for its children. Triage passes the parent's task and PR state to the model and
rechecks the child when either changes, even when the child issue hasn't been edited.
Dependencies on siblings still wait for their issues to close. The kept part is posted
on the parent with the plan.
The worker then narrows the PR to that part, or, when the PR already does just that, it is
reviewed again as it is. When the splitter keeps the issue whole, the work goes on where it
was, and the worker and reviewer are told not to ask again. The finalizer does not close the
parent when its own PR merges. It waits for the parts like any split issue. A top-level
issue open again after a PR of its own goes to the splitter before more work starts on it.

### Release note categories

GitHub's generated release notes sort merged PRs into sections by label, as the repository's
`.github/release.yml` (or `.yaml`) says under `changelog.categories`. When the default branch
has that file, ghwatch keeps one of its labels on each change, with no extra model call:

- triage gives each issue with work left the category that fits its purpose and what users
  will notice, and the splitter gives one to each part it files;
- a new PR takes its issue's label;
- the reviewer gives the category of what the PR actually changes, and ghwatch relabels the PR
  if it differs. The worker is told the PR title becomes a line of the release notes, and the
  reviewer suggests a better title when it would not tell users what changed.

The categories are the labels the file lists, with the descriptions of those labels in the
repository; `*` and ghwatch's own labels (`ghwatch:*`, `size:*`, `estimate:*`) are left out.
ghwatch only replaces a category label it put itself: a label a person put stays, and so does
one a PR took from an issue a person labelled. ghwatch never edits `release.yml`. Without it,
nothing is labelled. Project-specific rules for choosing go in prompt overrides (see above).

## Pull requests

When `review_all_open_prs = true`, ghwatch also creates review tasks for open non-draft pull
requests that were not created by one of its own issue tasks. This lets Dependabot or
human-created PRs use the same review pipeline.

A PR written by someone other than the account ghwatch works as is only reviewed: its
branch is its author's. Changes the review or a test asks for are posted for the author and
the PR waits for them to push or comment; conflicts and failed checks are theirs to fix
too, and an answer to a question goes back to the reviewer, never to the worker. A PR
opened by hand from ghwatch's own account is reworked by the worker as usual.

Review agents are instructed to be read-only. ghwatch, rather than the reviewer process,
performs comments and merges from the structured review result.

The originating issue number and PR number are separate task identities. Worker-reported
PR numbers are fetched as pull requests and checked against the task branch before being
attached. Otherwise ghwatch discovers the PR by its head branch. An issue's existence never
substitutes for a PR. Without a PR, review and finalization wait and issue tasks return to
the existing worker retry flow; finalization requires a merged PR. Workers never merge.

Reviewer test requests are posted to the PR, and replies are watched on that same PR.
Worker and finalizer questions remain on the related issue. Existing pending issue requests
continue watching their original conversation after an upgrade.

When `require_green_checks = true`, an accepted PR waits in `ready_to_merge` until GitHub checks
are green and GitHub reports the PR mergeable. It looks at them again every
`checks_poll_interval` (default `10m`); set it to about how often your CI may finish. A code/review-discussion change invalidates the
previous review and sends the PR back through review.

A job GitHub cancelled because no runner took it (no steps ran; hosted macOS runners at busy
hours) is not a failure of the PR: ghwatch runs it again, waiting 15 minutes, then 30, 60 and
120, and asks on the PR only after 5 tries.

Checks too slow or scarce to run on every push can be left to the end. Have the PR's own runs
check one platform, give the full workflow a `workflow_dispatch` trigger, and set
`github.final_checks_workflow = "ci.yml"`: once a PR is approved and its own checks pass,
ghwatch starts that workflow on the approved head. The newest dispatch for this commit
must finish before merge. A failure returns to review with job results and log links.
The same policy applies to ordinary and final checks. The reviewer requests changes
for a regression, requests a rerun for a transient failure, or investigates again if
the cause is unclear. A failed check cannot be waived by a review comment.
Before acting on a rerun request, ghwatch checks the final workflow again.
If another attempt started during review, ghwatch follows that attempt and
sends any new failure back for review.

For an existing defect or unrelated dependency advisory blocking an otherwise approved PR,
the reviewer identifies an open issue or supplies one to file when `file_found_issues`
is enabled. ghwatch checks for a matching title and refuses circular dependencies.
The PR stays in `waiting_for_dependency` without occupying a worker. After closure,
ghwatch updates the branch when allowed and checks CI on the new head, or reruns
failed checks if the head is unchanged. A changed patch or review discussion requires
fresh review. Closing the dependency as not planned also returns it to review.
A fork's branch still needs a manual merge.

When a worker opens a draft for an issue, ghwatch keeps it in draft during
implementation and diagnostic CI. At review handoff, ghwatch checks the PR number,
branch, repository, author and commit and runs `gh pr ready` before starting review.
It leaves externally opened PRs and PRs converted back to draft alone. If an older
version stopped on a draft merge refusal, ghwatch can resume review for the same
reviewed commit with a worker summary from its own account.

During implementation the worker can request `needs_ci` on its open PR to diagnose
a platform-specific failure. ghwatch starts the configured workflow on the task
branch in the same repository or reuses a run for the current commit. It polls
without starting another agent and resumes the worker with job links even on failure.
A new head ends that wait. Diagnostic runs follow the same rules at merge time.

For `waiting_for_human_input`, agents must identify the missing decision, information,
access or setup and explain why automation cannot provide it. Before requesting
`environment_setup`, agents are instructed to look up earlier successful checks,
check project tools and caches beyond `PATH`, and try a temporary local install
when permitted. If a command fails, they check its arguments, paths and initialization.
They report what they tried, what failed and which step requires a person.

On upgrade, ghwatch revisits old worker questions containing recognized test commands
when the PR is open and a final workflow is configured. A human reply takes precedence.

When an agent reports `no route to host`, `network is unreachable`, `EHOSTUNREACH`
or `ENETUNREACH` in the `automation_limit` of an access or environment setup request,
ghwatch retries the task after `retry_after` up to twice before posting the question.
The count survives restarts. The same limit applies to route errors when merging
a PR or updating its branch to enable final checks. Each retry checks the current
PR first. Reviewers check for a matching test build on the same
commit for each required product and platform before dispatching another one.

The finalizer refreshes these results after merge and sees earlier human test results.
A failed workflow can still contain a successful job that resolves the issue.
Reviewers and finalizers must describe the manual observation, why automation cannot
supply it and what has already been verified before requesting a human test.
On upgrade ghwatch reassesses existing post-merge test waits with a recorded dispatch
once, keeping the original request if human verification is still needed.

## Default project configuration

Run `ghwatch init` to get the exact current defaults. The main knobs are:

```toml
[project]
poll_interval = "10m"
retry_after = "10m"
max_workers = 2
parallel_review = false
candidate_limit = 20
worktree_root = ".worktrees"
human_wait_cleanup = "git clean -fdX"
branch_prefix = "ghwatch/issue-"
review_all_open_prs = true

[github]
auto_merge = true
merge_method = "merge"
update_pr_branches = true
human_language = "auto"
close_issue_after_merge = true
screenshot_branch_prefix = "ghwatch-assets/"
require_green_checks = true
checks_poll_interval = "10m"
# final_checks_workflow = "ci.yml"
file_found_issues = true

[triage]
reassess_after = "1d"
active_milestones = ["1.1.0"]
```

`human_language` controls human-facing GitHub text for every role, including PR titles
and descriptions, review comments, questions, and test requests. Set it explicitly to
`"ja"`, `"en"`, or a language name such as `"Japanese"` in `[github]`.

The default, `"auto"` (also used when omitted), infers the language from the ghwatch
process environment in this order: `LC_ALL`, `LANGUAGE`, `LC_MESSAGES`, `LANG`.
Empty or unrecognized values are skipped; colon-separated preferences use the first
recognized locale. For example, `ja_JP.UTF-8` becomes `ja-JP`. `C` / `POSIX` locales
and environments without a recognizable locale use English (`en`). Explicit configuration
takes precedence over the environment and the language of the existing discussion.
Protocol keys and status values remain unchanged.

## Development

```sh
bundle exec rake
bundle exec standardrb
```

The code intentionally favors small concern-specific Ruby classes and explicit English-like
method names over metaprogramming.
