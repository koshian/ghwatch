# Architecture: task state machine

This document is the specification of how a ghwatch task moves between states. It is the
reference for checking the code against, and for reasoning about the state machine itself.

**Status:** this is the target agreed on 2026-10-07. The code does not implement all of it
yet; [Differences from the current code](#differences-from-the-current-code) lists what is
still missing. When code and document disagree, decide which is wrong and fix one of them.

## Principles

- **One place decides transitions.** Actions (worker, reviewer, finalizer) return a
  decision; only the state machine changes `task.state`. Every combination of state and
  event below has a defined outcome.
- **Agents run when their basis changes, not when time passes.** Each decision records
  what it was based on (PR head, checks, comments, human replies). An agent runs again
  only when that basis has changed, or when a retry after a failure is due. The poll
  timer exists to look at GitHub, which is cheap, not to rerun agents.
- **Leaving a state cleans up after it.** Leaving a human wait clears its marker
  and conversation. A pending split dependency keeps the interrupted state until
  the task can resume.
- **Every decision and transition is logged.**

## States

| State | Meaning | What runs |
| --- | --- | --- |
| `implementing` | Started from an issue; no PR yet | worker |
| `continuing` | The worker is continuing its work | worker |
| `changes_requested` | Reworking after review, a conflict or failed checks | worker |
| `waiting_for_review` | Waiting for review | reviewer (and deep reviewer) |
| `checking_test_result` | A person answered the reviewer's test request | test judge |
| `ready_to_merge` | Approved; waiting for checks and the merge | merge step |
| `waiting_for_human_input` | Waiting for a person's reply | nothing |
| `waiting_for_split_dependencies` | Waiting for declared prerequisites after a reply or for findings from review | checked each poll |
| `waiting_for_human_test` | Waiting for a person's test result | nothing |
| `finalizing` | Merged; finishing the issue | finalizer |
| `done` | Finished | nothing |

"Worker states" are `implementing`, `continuing` and `changes_requested`. A human wait is
"from work" when the worker or reviewer asked (resume state is a worker or review state),
and "from the finalizer" when the finalizer asked (resume state is `finalizing`).
The work wait also covers a saved reply or a review pending dependencies. A push or
failed check cannot release that wait while a prerequisite is outstanding.

## Diagrams

### Overall

Every transition in one picture; dense, but useful for checking that nothing is missing.

```mermaid
stateDiagram-v2
    [*] --> implementing: triage starts an issue
    [*] --> waiting_for_review: open PR discovered (no issue)

    implementing --> waiting_for_review: worker opened a PR / non-draft PR found
    implementing --> continuing: worker continue / no PR yet
    continuing --> waiting_for_review: worker ready for review
    changes_requested --> waiting_for_review: worker ready for review
    implementing --> done: worker deferred
    continuing --> done: worker deferred

    waiting_for_review --> ready_to_merge: reviewer merge
    waiting_for_review --> changes_requested: reviewer changes requested / conflict
    ready_to_merge --> waiting_for_review: PR changed after review
    ready_to_merge --> changes_requested: conflict
    ready_to_merge --> waiting_for_review: required checks failed
    waiting_for_review --> waiting_for_dependency: existing issue blocks CI
    waiting_for_dependency --> ready_to_merge: dependency resolved, verify CI
    waiting_for_dependency --> waiting_for_review: changed patch or discussion
    ready_to_merge --> finalizing: merged

    implementing --> waiting_for_human_input: worker asks
    continuing --> waiting_for_human_input: worker asks
    changes_requested --> waiting_for_human_input: worker asks
    waiting_for_review --> waiting_for_human_input: reviewer asks
    waiting_for_review --> waiting_for_human_test: reviewer requests a test
    ready_to_merge --> waiting_for_human_input: merge refused

    waiting_for_human_input --> waiting_for_review: reply (resume) / pushed
    waiting_for_human_input --> waiting_for_split_dependencies: reply with pending prerequisites
    waiting_for_review --> waiting_for_split_dependencies: prerequisite findings
    waiting_for_split_dependencies --> waiting_for_review: findings closed
    waiting_for_split_dependencies --> implementing: prerequisites resolved (resume interrupted state)
    waiting_for_human_test --> checking_test_result: reply (asked by reviewer)
    waiting_for_human_test --> waiting_for_review: PR changes pushed
    checking_test_result --> ready_to_merge: test passed
    checking_test_result --> changes_requested: problem reported / conflict
    checking_test_result --> waiting_for_human_test: answer incomplete
    checking_test_result --> waiting_for_review: PR changed since the test
    waiting_for_human_input --> waiting_for_review: checks failed
    waiting_for_human_test --> waiting_for_review: checks failed

    waiting_for_review --> finalizing: merged
    checking_test_result --> finalizing: merged
    waiting_for_human_input --> finalizing: merged
    waiting_for_human_test --> finalizing: merged

    waiting_for_review --> implementing: PR closed unmerged
    ready_to_merge --> implementing: PR closed unmerged
    waiting_for_human_input --> implementing: PR closed unmerged

    finalizing --> waiting_for_human_input: finalizer asks
    finalizing --> waiting_for_human_test: finalizer requests a test
    waiting_for_human_input --> finalizing: reply (asked by finalizer)
    waiting_for_human_test --> finalizing: reply (asked by finalizer)
    finalizing --> done: finalizer done

    implementing --> done: issue closed (PR closed, branch deleted)
    waiting_for_review --> done: issue closed
    checking_test_result --> done: issue closed
    ready_to_merge --> done: issue closed
    waiting_for_human_input --> done: issue closed
    finalizing --> done: issue closed
    waiting_for_review --> done: PR closed (no issue)
    done --> [*]
```

The diagrams show the paths; the tables below are complete and take precedence.

### Main path

The usual course of an issue, without waits or exceptions.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> implementing: triage starts an issue
    implementing --> continuing: worker continues
    implementing --> waiting_for_review: PR ready
    continuing --> waiting_for_review: PR ready
    [*] --> waiting_for_review: open PR discovered
    waiting_for_review --> changes_requested: changes requested
    changes_requested --> waiting_for_review: reworked
    waiting_for_review --> ready_to_merge: approved
    ready_to_merge --> waiting_for_review: PR changed
    ready_to_merge --> finalizing: merged
    finalizing --> done: issue finished
    done --> [*]
```

### Human waits

Where a task starts waiting for a person and what ends the wait. A wait from work and a
wait from the finalizer use the same two states, told apart by their resume state.

```mermaid
stateDiagram-v2
    direction LR
    state "Worker states" as work
    state "waiting_for_review" as review
    state "ready_to_merge" as merge
    state "checking_test_result" as checking
    state "finalizing" as final
    state "Wait from work" as wait_work {
        direction TB
        waiting_for_human_input
        waiting_for_human_test
        waiting_for_human_input --> waiting_for_split_dependencies: reply with pending prerequisites
    }
    state "Wait from the finalizer" as wait_final {
        direction TB
        input_f: waiting_for_human_input
        test_f: waiting_for_human_test
    }
    work --> wait_work: worker asks
    review --> wait_work: reviewer asks or requests a test
    merge --> wait_work: merge refused
    wait_work --> review: reply on PR or issue, or a push
    wait_work --> checking: reply to the reviewer's test request
    checking --> merge: test passed
    checking --> wait_work: answer incomplete
    wait_work --> work: worker asked and a reply came
    wait_work --> review: failed checks
    final --> wait_final: finalizer asks or requests a test
    wait_final --> final: reply on PR or issue
```

### Outside events

Events that apply to whole groups of states. Each box stands for the states listed in it.

```mermaid
stateDiagram-v2
    state "PR open<br/>(worker states, waiting_for_review, checking_test_result,<br/>waiting_for_dependency, ready_to_merge, wait from work)" as open
    state "After merge<br/>(finalizing, wait from the finalizer)" as after
    open --> after: PR merged
    open --> implementing: PR closed unmerged (no issue - done)
    open --> continuing: PR not found
    open --> done: issue closed (PR closed, branch deleted)
    after --> done: issue closed, or finalizer done
    done --> [*]
```

## Transitions

The tables below are generated from `lib/ghwatch/state_machine.rb` (`rake docs`), the
single place that changes a task's state; a test fails when they drift apart. Actions
report a result, the engine reports events it observed on GitHub, and each row says what
happens next. "Run now" makes the task due immediately; "retry after `retry_after`"
schedules the next attempt.

Every action reports exactly one result; a result without a row is an error. Events are
evaluated on every poll and before every action, in the row order of the reactions table;
the first one with a rule for the task's group is applied.

<!-- BEGIN GENERATED: rake docs -->
### Results

**splitter**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `split` | `done`; forget where the work was; remove worktrees | Before any work: the parts are filed as issues under this one, with the plan as a comment on it; triage starts each part |
| `keep_pr` | `waiting_for_review`; forget where the work was; forget the last review; run now | During the work: the rest is filed as parts, and the PR already does just what this issue keeps |
| `narrow` | `changes_requested` (no PR: `continuing`); forget where the work was; run now | During the work: the rest is filed as parts, and the worker narrows its work to what this issue keeps |
| `no_split` | the state before splitting (before any work: `implementing`); forget where the work was; forget the last review; run now | One PR is enough after all: the work starts, or goes on where it was (reviewed again) |
| `waiting_for_human_input` | `waiting_for_human_input`; resumes the current state; start waiting | Where to cut is a decision for a maintainer; ask on the issue |
| `failed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |

**worker**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `ci_pending` | unchanged; retry after `checks_poll_interval` |  |
| `waiting_for_review` | `waiting_for_review`; forget the last review; run now | Human testing is the reviewer's decision; an older `waiting_for_human_test` result is treated alike |
| `waiting_for_human_input` | `waiting_for_human_input`; resumes the current state; start waiting |  |
| `continue` | `continuing` (after 3 in a row: ask a person, resuming `continuing`); count a `continue`; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |
| `done` | `waiting_for_review`; run now | The PR is open |
| `merged` | `finalizing` (no issue: `done`); run now | `done` reported and the PR is already merged |
| `deferred` | `done`; remove worktrees | The issue's assessment becomes `deferred` |
| `needs_split` | `splitting`; remember where the work was; run now | The issue turned out to be more than one PR; the splitter decides what this task keeps |
| `no_pr` | `continuing`; retry after `retry_after` (when every model is out of quota, once the first comes back) | Ready reported, but no PR exists |
| `no_pr_limit` | `waiting_for_human_input`; resumes `continuing`; start waiting | Ready reported without a PR 3 times in a row; ask on the issue |
| `no_change_needed` | `waiting_for_human_input`; resumes `continuing`; start waiting | Done without a change or a PR; post what the worker found on the issue and let a person decide |
| `no_change` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | `continue` without any change to the repository or the PR |
| `not_handed_off` | `continuing`; run now | Handed to review with tracked changes or unpushed commits left; sent back once to finish |
| `handoff_failed` | `waiting_for_human_input`; resumes `waiting_for_review`; start waiting | Still not ready to merge as handed over after being sent back; ask on the PR |
| `failed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |

**reviewer**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `issue_first` | `waiting_for_split_dependencies`; resumes `waiting_for_review`; forget the last review; start waiting | Wait for prerequisite findings to close, then review the PR again |
| `waiting_for_dependency` | `waiting_for_dependency`; retry after `retry_after` (when every model is out of quota, once the first comes back) | The PR is approved but CI needs a separate issue fixed |
| `ci_regression` | `changes_requested` (after 3 rounds, or instead of review round 3 in a row on one theme: ask a person, resuming `changes_requested`); rework: failed checks; count a rework round; forget the last review; run now | The reviewer linked the failed checks to this change |
| `draft_wait` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | Leave this draft for its author to mark ready |
| `draft_ready` | `waiting_for_review`; forget the last review; run now | The worker's draft is ready. Refresh the PR before review |
| `rerunning` | `ready_to_merge`; retry after `checks_poll_interval` | The reviewer requested a rerun of transient CI failures |
| `branch_updated` | unchanged; run now | The PR was behind its base and was updated; review the new head |
| `merge` | `ready_to_merge`; run now | Approved; with `auto_merge` off a person merges |
| `split` | `splitting`; remember where the work was; run now | The PR is a good part of an issue too large for one PR; the splitter decides what it keeps |
| `changes_requested` | `changes_requested` (after 3 rounds, or instead of review round 3 in a row on one theme: ask a person, resuming `changes_requested`); rework: the latest review; count a rework round; run now |  |
| `author_changes` | `waiting_for_review`; retry after `retry_after` (when every model is out of quota, once the first comes back) | Changes requested on a PR ghwatch only reviews; its author makes them |
| `workspace_diverged` | `waiting_for_human_input`; resumes `waiting_for_review`; start waiting | The task worktree cannot follow the PR head without losing something; ask on the PR |
| `waiting_for_human_input` | `waiting_for_human_input`; resumes `waiting_for_review`; start waiting |  |
| `waiting_for_human_test` | `waiting_for_human_test`; resumes `checking_test_result`; start waiting |  |
| `test_build` | `waiting_for_test_build`; wait for an event | A person must run a test build the reviewer started; the request is posted once it is built |
| `comment` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | Non-blocking; the same head is not reviewed again until something changes |
| `retry` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |
| `already_reviewed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | Nothing changed since the last review of this head |
| `pr_changed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | The PR changed during the review |
| `failed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |

**dependency**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `pending` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |
| `updating` | unchanged; retry after `checks_poll_interval` | Wait for the base branch update |
| `resolved` | `ready_to_merge`; retry after `checks_poll_interval` | The issue closed and the change is still approved. Check CI again |
| `changed` | `waiting_for_review`; forget the last review; run now | The PR or the basis for approval changed |

**test_build**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `ready` | `waiting_for_human_test`; resumes `checking_test_result`; start waiting | The test build succeeded; the reviewer's request is posted with its links |
| `failed` | `waiting_for_review`; forget the last review; run now | The test build failed or did not finish in time; the reviewer reads why |

**test_judge**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `passed` | `ready_to_merge`; run now | Everything asked was confirmed, or a maintainer accepted it |
| `problem` | `changes_requested` (after 3 rounds, or instead of review round 3 in a row on one theme: ask a person, resuming `changes_requested`); rework: the latest review; count a rework round; run now | The answer reports that the problem remains |
| `changes_requested` | `changes_requested`; rework: the latest review; run now | A maintainer asked for code changes instead of answering the check; the worker makes them, and the check is asked again after the next review. Not counted as a rework round |
| `author_changes` | `waiting_for_review`; retry after `retry_after` (when every model is out of quota, once the first comes back) | The problem remains on a PR ghwatch only reviews; its author fixes it |
| `incomplete` | `waiting_for_human_test`; resumes `checking_test_result`; start waiting | Part of the request is unanswered; ask for that part only |
| `delegated` | `waiting_for_review`; forget the last review; run now | The person asked ghwatch to do the check itself; the reviewer does it, with their reply |
| `pr_changed` | `waiting_for_review`; run now | The head is not the one the person tested; ghwatch checks this before the judge runs |
| `retry` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |
| `failed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |

**merge**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `ci_failed` | `waiting_for_review`; forget the last review; run now | Failed checks need review |
| `pr_changed` | `waiting_for_review`; run now | The PR changed after the review |
| `pending` | unchanged; retry after `checks_poll_interval` | Checks still running, the final checks (`final_checks_workflow`) started or running, jobs no runner took run again, or GitHub has not computed mergeability |
| `manual` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | `auto_merge` is off, or the final checks cannot be started on a fork's branch; wait for a person |
| `no_merge` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) | The PR is labelled `ghwatch:no-merge`; say so once and wait for a person to close it |
| `refused` | `waiting_for_human_input`; resumes `waiting_for_review`; start waiting | GitHub refused the merge; ask on the PR with the reason |
| `checks_failed` | `waiting_for_human_input`; resumes `waiting_for_review`; start waiting | A runner or workflow could not be started after retries |
| `merged` | `finalizing` (no issue: `done`); remove the review workspace; run now |  |

**finalizer**

| Result | Next state and effects | Notes |
| --- | --- | --- |
| `not_merged` | `waiting_for_review` (no PR: `continuing`); retry after `retry_after` (when every model is out of quota, once the first comes back) | The PR is not merged after all |
| `no_issue` | `done`; remove worktrees | A task without an issue has nothing to finish |
| `done` | `done`; remove worktrees |  |
| `not_resolved` | `done`; remove worktrees | The merge did not resolve the issue; triage judges it again and new work starts with a new PR |
| `waiting_for_human_input` | `waiting_for_human_input`; resumes `finalizing`; start waiting |  |
| `waiting_for_human_test` | `waiting_for_human_test`; resumes `finalizing`; start waiting |  |
| `retry` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |
| `failed` | unchanged; retry after `retry_after` (when every model is out of quota, once the first comes back) |  |

### Reactions

| Event | `splitting` | Worker states | `waiting_for_review` | `waiting_for_dependency` | `waiting_for_test_build` | `checking_test_result` | `ready_to_merge` | Wait (work) | Wait (finalizer) | `finalizing` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PR merged | — | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | `finalizing` (no issue: `done`); clear the wait; reset the rework and `continue` counts; remove the review workspace; run now | — | — |
| Issue closed by someone (tasks ghwatch started) | `done`; clear the wait; remove worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; close the PR, delete the branch and worktrees | `done`; clear the wait; remove worktrees | `done`; clear the wait; remove worktrees |
| Someone else took the issue or PR (assigned to them, or labelled `ghwatch:hands-off`) | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees | `done`; clear the wait; leave the PR and its branch to them; remove worktrees |
| Worker PR closed unmerged with `ghwatch:reimplement` | — | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | `implementing`; remove the review workspace; start a new branch from the default branch, record the discarded PR on the issue and reset PR state; clear the wait; forget the last review; run now | — | — |
| PR closed unmerged | — | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | `implementing` (no issue, or a `ghwatch:no-merge` PR: `done`); clear the wait; reset the rework and `continue` counts; forget the PR (tasks with an issue); remove the review workspace; for a `ghwatch:no-merge` PR: say on the issue that it closed unmerged, and remove worktrees; run now | — | — |
| PR not found | — | — | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) | `continuing` (no issue: unchanged); clear the wait; retry after `retry_after` (when every model is out of quota, once the first comes back) | — | `continuing` (no issue: unchanged); retry after `retry_after` (when every model is out of quota, once the first comes back) |
| PR found | — | `waiting_for_review` (draft: unchanged); record the PR; run now | — | — | — | — | — | unchanged; record the PR | — | — |
| Conflict with the base | — | unchanged; run now; only when newly observed | `changes_requested`; rework: conflict; forget the last review; run now; not for PRs ghwatch only reviews | `changes_requested`; rework: conflict; forget the last review; run now; not for PRs ghwatch only reviews | `changes_requested`; rework: conflict; forget the last review; run now; not for PRs ghwatch only reviews | `changes_requested`; rework: conflict; forget the last review; run now; not for PRs ghwatch only reviews | `changes_requested`; rework: conflict; forget the last review; run now; not for PRs ghwatch only reviews | — | — | — |
| Required checks failed | — | unchanged; run now; only when newly observed | — | — | — | — | `waiting_for_review`; send failed checks to review; run now; once per PR head | `waiting_for_review`; clear the wait; send failed checks to review; run now; only when newly observed; once per PR head | — | — |
| Someone pushed to the PR | — | unchanged; run now | unchanged; run now | — | `waiting_for_review`; run now; unless only the base was merged in | `waiting_for_review`; run now; unless only the base was merged in | `waiting_for_review`; run now | `waiting_for_review`; clear the wait; run now; unless only the base was merged in | — | — |
| A person replied but an issue dependency is pending | — | — | — | — | — | — | — | `waiting_for_split_dependencies`; clear the question but keep the interrupted state; reset the rework and `continue` counts; give the answer to the next runs; wait for an event | — | — |
| Issue or review dependencies are resolved | — | — | — | — | — | — | — | the interrupted state (`waiting_for_review` for a worker state on a PR ghwatch only reviews); clear the wait; run now | — | — |
| A person replied after the question (PR or issue) | — | — | — | — | — | — | — | the interrupted state (`waiting_for_review` for a worker state on a PR ghwatch only reviews); clear the wait; reset the rework and `continue` counts; give the answer to the next runs; run now | the interrupted state (`waiting_for_review` for a worker state on a PR ghwatch only reviews); clear the wait; reset the rework and `continue` counts; give the answer to the next runs; run now | — |
| Reclassify an earlier escalation for failed checks | — | — | — | — | — | — | — | `waiting_for_review`; clear the wait; discard the unclassified CI escalation; run now | — | — |
| Resume review after a draft blocked an earlier merge | — | — | — | — | — | — | — | `waiting_for_review`; clear the wait; forget the last review; restore the reviewed draft handoff; run now | — | — |
| Reassess a worker request to run automated tests | — | — | — | — | — | — | — | the interrupted state (`waiting_for_review` for a worker state on a PR ghwatch only reviews); clear the wait; run now | — | — |
| Reassess an earlier test request with final CI results | — | — | — | — | — | — | — | — | `finalizing`; run now | — |
| New comment or review by a person | — | unchanged; run now | unchanged; run now | — | `waiting_for_review`; run now | — | `waiting_for_review`; run now | — | — | — |
<!-- END GENERATED -->

### Notes on reactions

- A merge comes before the issue closing: merging a PR that says "Fixes #N" closes the
  issue in the same moment, and that is not a reason to abandon the work. After the
  merge (`finalizing` and the finalizer's waits), closing the issue counts only when it
  happened after the task got there.
- "Issue closed" applies only to tasks ghwatch started from an issue, never to an external
  PR that merely links one.
- A push or a comment is reported once: what was seen is recorded after every poll and
  every action, so the task's own work is not news. After an action the last comment seen
  stays where it was when the agent started: a person's comment posted while it ran is
  still news. "Only when newly observed" applies the same to a conflict or failed checks
  that are still there.
- A reply is any comment without a ghwatch marker posted after the question, on the PR or
  the issue, or posted while the agent that asked was running, since it never saw it. No
  agent of that task runs during the wait, so such comments are a person's.
- A conflict does not end a human wait: the question stands until a person answers, and
  the conflict is resolved when the work resumes. Nothing merges while a task waits, and
  merging the base does not undo a person's check.
- An answer to the reviewer's test request is judged, not reviewed: the PR the person
  tested was already reviewed, so `checking_test_result` runs only the test judge, which
  needs no workspace or build, and the PR is not updated from its base first. A PR whose
  changes differ from the tested head (recorded when the request was made) goes back to
  review instead. A test the finalizer requested resumes `finalizing` as before.
- A push that only merged the base in ("Update branch") does not end a wait or the check
  of a test result: the PR's changes are those a person was asked about. ghwatch compares
  the patch id of each head's diff from its fork point; any other edit, a base change next
  to the PR's own lines, or a head it cannot compare counts as a change.
- Reaching the rework limit asks a person with the reason of this round (the latest
  review, the conflict or the failed checks), not an older one, followed by one line per
  round, whether the latest reviewer sees the issue's own problem as solved, and the ways
  to simplify reviewers suggested.
- Each counted round records why the PR went back (`rework_history`: the reviewer's or
  test judge's one-line summary, or the failed checks). The worker and reviewers are given
  the round number and this history, so from the second round on they can tell when fixes
  keep circling a mechanism the PR added, and consider narrowing, removing or replacing it
  instead of patching it again. The history is reset with the rework count.
- `waiting_for_review` also counts a change in the PR's checks as activity, so a review
  that waited for CI runs again when it finishes; the merge step looks at checks itself.
- Time alone does nothing. Results schedule retries; a `waiting_for_review` task with
  nothing scheduled is given a retry, and the reviewer skips a head it already reviewed.
  Human waits have no deadline and no reminder.
- Agent failures try the role's fallback models first (see README), then report `failed`.

## Scheduling

ghwatch runs one agent at a time. Work that needs no agent (looking at GitHub and
reacting, attempting a merge, syncing labels) is done for every task on every poll. Agent
work is chosen again before every single action (`TaskEngine#run_due`):

1. Look at every task again if the last look is over a minute old.
2. Among the tasks that can run now, take the oldest, whatever work it needs (review,
   rework, implementation, finalizing). Age is the number of the issue the task came from,
   or the PR's number for an external PR; GitHub numbers both in one sequence.
3. Run one action for it, then start over.

So older work is finished before newer work is touched, and a reply or push on an older
task is picked up after the current action instead of after a whole round of others.
A task runs at most 6 actions in one call; after that it waits for the next poll. Triage,
which starts new issues, runs when this is over and only what waits for CI or a person is
left, and only while a worker slot is free. Issues unchanged since they were judged are
not read again or sent to a model, so an idle poll costs one issue listing.
A poll that took over a minute looks at the tasks and open PRs again before waiting, so
what happened while agents ran is not left for a whole poll interval.

Two limits stop a task that does not converge from taking all the agent time; both ask a
person instead (on the PR, or the issue without one), and both counts are reset when they
reply, and when the PR merges or closes:

- Rework rounds: a PR may go back to the worker `REWORK_LIMIT` (3) times for review changes
  or CI regressions attributed to the PR. Conflicts and unrelated failures do not count.
- `continue`: a worker may report it `CONTINUE_LIMIT` (3) times in a row.

Known limits: what happens while an agent runs (up to its timeout) is looked at only after
it finishes, and newer work waits while older work is ready.

## Differences from the current code

Updated with the state machine (stage 1). Remove entries as they are implemented.

| # | Gap | Status |
| --- | --- | --- |
| 3 | Human waits have no deadline | Unchanged by decision |
| 11 | Reviews of an unchanged basis are skipped only after `comment`; other results rely on their own transitions | Stage 2: one recorded basis per decision, agents run only when it changes |
| 13 | Each decision's basis is spread over ad hoc metadata (`commented_review`, `failed_checks_head`, `branch_updated_from`, `observed`, ...) | Stage 2 |
| 14 | No history of decisions and transitions beyond the log | Stage 3: `task_events` table and `ghwatch log` |
