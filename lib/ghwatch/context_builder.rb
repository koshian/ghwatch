# frozen_string_literal: true

require "json"

module Ghwatch
  class ContextBuilder
    def initialize(config:)
      @config = config
    end

    def triage(candidates:, previous_assessments:, categories: nil)
      <<~TEXT
        You are triaging GitHub issues for autonomous work.

        Assess every candidate independently. `ready` means enough is known to implement now.
        Do not mark an issue blocked merely because it is large; blocked is specifically for
        missing human information or a human decision. Use deferred when the issue explicitly
        waits for a future dependency, upgrade, release, external event, or other condition.
        Do not ask humans to repeat decisions already present in the issue discussion.
        An explicit hold is a decision. Keep a previous deferred wait_for=maintainer
        until a maintainer explicitly lifts it. Design notes alone do not lift it.
        `referenced` gives the current state of the issues and pull requests a candidate
        mentions as #N: a wait for a pull request that is merged or an issue that is closed
        is over, so judge what remains rather than repeating the wait.

        Previous assessments may be stale; re-evaluate them against the current discussion.
        #{active_milestones_note}
        #{release_categories(categories, :triage)}

        Previous assessments:
        #{JSON.pretty_generate(previous_assessments)}

        Candidates:
        #{JSON.pretty_generate(candidates.map { |issue| triage_candidate(issue) })}
      TEXT
    end

    def worker(task:, issue:, pull_request:, split_note: nil, categories: nil)
      <<~TEXT
        You are the implementation worker for one durable ghwatch task.
        #{human_answer(task)}#{split_note}
        #{release_categories(categories, :worker)}
        Task state: #{task.state}
        Assigned issue: #{task.issue_number || "none"}
        Current pull request: #{task.pr_number || "none"}
        Branch: #{task.branch || "none"}
        Local workspace branch: #{task.metadata["local_branch"] || task.branch || "none"}
        #{rework_requested(task)}
        #{rework_rounds(task)}
        PR head repository: #{task.metadata["pr_head_repository"] || "see current PR"}

        Read the repository's AGENTS.md and relevant project/specification files before changing
        code. The existing worktree is the task's durable workspace; do not create another
        worktree. Resume from current repository and GitHub state rather than starting over.
        #{if (discarded = task.metadata["discarded_pr"])
            "PR ##{discarded} was discarded for excessive complexity. Read its closing comments, review and test evidence. " \
              "Check the proposed simpler design against those findings. Keep the regression coverage and do not restore the discarded implementation."
          end}

        You may edit files, run tests, commit, push, and create or update the task's pull request.
        Keep unrelated changes out of the diff. Do not merge your own pull request.
        When a current PR exists, update that PR rather than creating a replacement. Resolve
        conflicts with its base branch before requesting review. The local workspace branch
        may differ from the PR head branch: push HEAD to the existing PR head branch in its
        head repository, without force-pushing or changing the base branch. Before review
        ghwatch may merge the base branch into the PR head on GitHub, so fetch the remote
        PR head and integrate it into your workspace before committing more. If you cannot
        access that repository, return waiting_for_human_input with the specific blocker.

        #{SPLIT_PART_NOTE}
        If a human decision, clarification, reproduction detail, or environment-specific answer
        is required, do not guess. Return waiting_for_human_input with a concise complete
        question. For remaining manual checks use waiting_for_review and test_preparation.
        Diagnostic CI workflow: #{@config.respond_to?(:final_checks_workflow) && @config.final_checks_workflow || "none"}
        #{task.metadata["ci_note"]}
        #{verification(task, pull_request)}

        Current issue:
        #{JSON.pretty_generate(compact_issue(issue))}

        Current pull request:
        #{JSON.pretty_generate(compact_pull_request(pull_request))}
      TEXT
    end

    def reviewer(task:, issue:, pull_request:, role: "reviewer", categories: nil, allow_reimplementation: false)
      <<~TEXT
        Review the pull request as an independent reviewer. Read AGENTS.md and relevant project
        specifications. Inspect the current PR diff, CI/check state, review discussion, and the
        related issue when present. Compare the change with current main where useful.
        #{human_answer(task)}
        #{verification(task, pull_request)}
        ghwatch prepared the review workspace at PR commit #{pull_request["headRefOid"]}: the task
        worktree, shared with the worker, or a separate detached one for a PR ghwatch only reviews.
        Build and run the project's tests and verification tools in this workspace. Generated
        build outputs, logs and screenshots are allowed; do not edit source, commit, push,
        merge, or create or switch worktrees/branches. Do not approve merely because tests pass.
        Perform checks you can execute yourself, including GUI interaction through virtual
        displays such as Xvfb when the project provides that workflow. GUI tests are not
        automatically human-only. Follow project instructions for tools and test scenarios.
        Record the tested commit, commands, observations and evidence paths in the review body.
        Use changes_requested for defects or missing test infrastructure that needs code changes.
        Request human testing only for specific checks you cannot perform in this environment;
        explain what you tried and the remaining limitation. ghwatch posts the review on the PR
        and the request (reporter_message) on the source Issue, mentioning its reporter when
        available. The request needs the test build link, artifact name, startup instructions,
        exact steps and expected results, written for the reporter.
        If there is no source Issue, the request and reply belong on the PR instead.
        If a check requires a person to install a system package, return waiting_for_human_input
        with the exact apt package names, their purpose, observed errors, a copyable install
        command and verification steps. Ask a human to provision the environment and reply
        on this PR; rerun the checks yourself afterward. Do not send package installation
        to the worker as changes_requested or ask the human to perform the GUI review.
        Check correctness, regressions, error handling, concurrency/resources where relevant,
        maintainability, test coverage, and whether the implementation actually satisfies the
        issue. If project policy requires human verification, do not authorize merge until that
        report exists or a maintainer has declared it done.
        Complete this code review in every pass, even when another blocker such as pending CI,
        missing test preparation or a needed test build already prevents merge. Report every
        blocking problem you find in one result so the worker can fix them in a single round.
        When earlier ghwatch reviews exist on this PR, first check whether each requested
        change is resolved, then review what changed since for regressions. Raise new findings
        in code that did not change only when they are real defects within the issue's scope;
        put optional improvements in a non-blocking note.
        #{SPLIT_PART_NOTE} Review the PR against this part's scope: work that belongs to another
        part is not missing here, and work beyond this part's scope belongs in that part.
        #{split_declined(task)}
        #{release_categories(categories, :reviewer)}
        #{changes_since_review(task, pull_request, role)}
        #{if role == "deep_reviewer"
            allow_reimplementation ? "This worker PR permits reimplement once for this issue." : "Do not return reimplement for this PR. Review it in place."
          end}
        You may start the project's CI or test-build workflows for this PR commit yourself,
        for example with gh workflow run on the PR branch; that is not a source change. When
        human testing needs a test build, first check for a matching run for this commit
        and platform, especially after a connection error. Reuse a queued or running build,
        or a successful build with the required artifacts. Start one only if none fits. Put its
        run id in test_build_runs and return without waiting. ghwatch
        waits for the build and posts your request once it is built, with links to the run
        and its artifacts; if it fails, the PR comes back to you. Do not return
        changes_requested for a missing build.
        #{test_build_failure(task)}
        #{task.metadata["ci_feedback"]}
        Task state: #{task.state}
        Related issue: #{task.issue_number || "none"}
        Pull request: #{task.pr_number}
        #{rework_rounds(task)}#{review_only_note(task)}

        Decide whether a person must test this change and write the request yourself.

        What the worker verified and what it thinks only a person can check (confirm against
        the current PR commit and project policy):
        #{JSON.pretty_generate(task.metadata["test_preparation"])}
        #{proposed_human_test(task)}

        Issue snapshot:
        #{JSON.pretty_generate(compact_issue(issue))}

        Pull request snapshot:
        #{JSON.pretty_generate(compact_pull_request(pull_request))}
      TEXT
    end

    def splitter(task:, issue:, estimate:, pull_request: nil, categories: nil)
      <<~TEXT
        #{splitter_situation(task, pull_request)}
        Check the issue's scope against the code and discussion. Size 13 requires
        a split unless you correct the estimate to a smaller size and explain why.
        #{SPLIT_PART_NOTE}
        Compare the proposal with relatedIssues, including the parent's retained work,
        sibling scopes and existing children. Keep their dependencies valid. Choose
        no_split if the work overlaps or narrowing this task would invalidate their prerequisites.
        Do not edit files or post on GitHub. ghwatch files any new parts.
        #{release_categories(categories, :splitter)}
        #{human_answer(task)}
        The estimate and the effort so far:
        #{Estimates.summary(estimate)}

        Issue:
        #{JSON.pretty_generate(compact_issue(issue))}
        #{"\nCurrent pull request:\n#{JSON.pretty_generate(compact_pull_request(pull_request))}" if pull_request}
      TEXT
    end

    def test_judge(task:, issue:, pull_request:)
      <<~TEXT
        A reviewer reviewed this pull request at commit #{task.metadata["human_test_head"]} and asked a person to test
        it. The PR is still at that commit, so the review stands: judge only the person's answer.
        Do not review the code, build or run anything, or ask for checks the request did not
        contain. Read the related issue and PR conversation for anything posted after the answer.
        #{human_answer(task)}
        In the guidance above, "merge" is passed and "changes_requested" is problem here.

        Related issue: #{task.issue_number || "none"}
        Pull request: #{task.pr_number}

        Issue snapshot:
        #{JSON.pretty_generate(compact_issue(issue))}

        Pull request snapshot:
        #{JSON.pretty_generate(compact_pull_request(pull_request))}
      TEXT
    end

    def finalizer(task:, issue:, pull_request:, estimate: nil)
      <<~TEXT
        The implementation phase is over or the pull request has merged. Verify whether the
        related issue is actually resolved and whether any promised human verification is still
        outstanding. Do not edit source code.
        #{verification(task, pull_request)}
        #{human_answer(task)}
        Related issue: #{task.issue_number || "none"}
        Pull request: #{task.pr_number || "none"}

        Issue snapshot:
        #{JSON.pretty_generate(compact_issue(issue))}

        Pull request snapshot:
        #{JSON.pretty_generate(compact_pull_request(pull_request))}

        Effort on this issue so far:
        #{Estimates.summary(estimate)}
      TEXT
    end

    SPLIT_PART_NOTE = "When the issue has splitPlan, it is one part of a larger issue that ghwatch split, " \
      "and splitPlan is the plan on the parent as it reads now: keep to this part's scope as its body says; " \
      "the other parts are issues of their own."

    private

    # Issues are put off to a milestone; once ghwatch works on it, they wait
    # no longer, whatever the comment that put them off says.
    def active_milestones_note
      active = @config.respond_to?(:active_milestones) ? Array(@config.active_milestones) : []
      return "" if active.empty?

      "ghwatch now works on the milestone(s) #{active.join(", ")}; each candidate's milestone says where it is. " \
        "An issue in one of them is not waiting for that milestone: a decision or comment that put it off to " \
        "#{active.join(" or ")} is no reason to defer it now. Judge what else it waits for."
    end

    RELEASE_CATEGORY_USES = {
      triage: "Give category for each issue with work left: the label that fits the change it asks for, by its " \
        "purpose and what users will notice. An issue that has one of these labels already keeps it unless its " \
        "scope changed; ghwatch never replaces a label a person put.",
      worker: "The PR title is a line of the release notes under its category, read by users: say what was " \
        "added, improved or fixed as they will notice it, not how it was done.",
      reviewer: "Give category: the label that fits what this PR actually changes, which may differ from its " \
        "issue's. ghwatch labels the PR with it, but keeps a label a person put; if such a label does not fit, say " \
        "so in body. The PR title is a line of the release notes, read by users: if it would not tell them what " \
        "was added, improved or fixed, suggest a better one in body (by itself this does not block a merge).",
      splitter: "Give each part a category: the label that fits the change the part makes, by its purpose and " \
        "what users will notice."
    }.freeze
    RELEASE_CATEGORY_NONE = " When none of them fits, give null: the change then goes to the release notes' other changes."

    # The labels GitHub sorts merged PRs by in its generated release notes,
    # as the repository defines them; nothing when it defines none.
    def release_categories(categories, use)
      return "" if Array(categories).empty?

      lines = categories.map do |category|
        description = category["description"].to_s.empty? ? "" : ": #{category["description"]}"
        "- #{category["label"]} (section \"#{category["section"]}\")#{description}"
      end
      "Release note categories (labels GitHub sorts merged PRs by in its generated release notes):\n" \
        "#{lines.join("\n")}\n#{RELEASE_CATEGORY_USES.fetch(use)}#{RELEASE_CATEGORY_NONE unless use == :worker}"
    end

    def splitter_situation(task, pull_request)
      resume = task.metadata["split_resume"]
      unless resume
        return "Triage judged this issue better done as several pull requests than as one, before any work on it. " \
          "The workspace is the base branch. If the effort lists earlier pull requests, the issue was worked on " \
          "before and is open again: judge whether what is left is better as separate issues. Return split or no_split."
      end

      asker = Task::WORKER_STATES.include?(resume) ? "worker" : "reviewer"
      reason = task.metadata["split_reason"].to_s.strip
      work = pull_request ? "pull request ##{pull_request["number"]}, which is checked out in this workspace" : "work in this workspace, not yet in a pull request"
      "The work on this issue has started (#{work}), and the #{asker} found the issue too large for one pull request" \
        "#{": #{reason}" unless reason.empty?}. Decide which part the work under way keeps, and split off the rest: " \
        "return split_rest or no_split."
    end

    def split_declined(task)
      declined = task.metadata["split_declined"] or return ""
      "The splitter judged that this issue is one PR's work after all: #{declined} Do not return split again " \
        "unless the issue's scope has changed."
    end

    # A review covers the whole PR once; the next ones cover what came after
    # it, so each round does not repeat the reading and verification.
    def changes_since_review(task, pull_request, role)
      heads = task.metadata["reviewed_heads"]
      return "" unless heads.is_a?(Hash) && heads["pr"] == task.pr_number

      reviewed = heads[role]
      head = pull_request["headRefOid"]
      return "" if reviewed.nil? || reviewed == head

      <<~TEXT
        This role last reviewed this PR at commit #{reviewed}, and that review covered the whole
        PR. This review covers what came after it, not the whole PR again:

        - See what changed with `git log --first-parent #{reviewed}..#{head}` and
          `git diff #{reviewed} #{head}`. A merge of the base branch brings in changes that are
          not this PR's; leave those out.
        - Read the code those changes affect, such as callers and shared state, as far as needed
          to judge them. Review the whole PR again when the changes rework its design, a person
          asks for it, or the deep reviewer is investigating excessive complexity. Say why.
        - Run the builds, tests and GUI checks those changes can affect. Do not repeat scenarios
          they cannot affect; refer to the earlier review for those results.
        - Report the angles you are asked to evaluate for these changes.
        - If #{reviewed} is no longer in the PR's history, review the whole PR.
      TEXT
    end

    def review_only_note(task)
      return "" unless task.metadata["review_only"]

      "\nThis PR belongs to its author; ghwatch only reviews it and never changes it. Write\n" \
        "changes_requested for the author: they make the changes and push, and the PR is reviewed again."
    end

    # Only work that came back has something to redo: a new task has no PR
    # and no review, and reads as new work.
    def rework_requested(task)
      reason = task.metadata["rework_reason"]
      return "Rework requested: #{reason}" if reason
      return "Rework requested: see PR review discussion" if task.state == "changes_requested"
      return "" if task.pr_number

      "No pull request yet: this is new work, with no review to address."
    end

    # How many times the PR went back to the worker and why, so the agents
    # can tell when the rounds circle around one mechanism.
    def rework_rounds(task)
      rounds = task.metadata["rework_rounds"].to_i
      history = StateMachine.rework_history_lines(task)
      return "" if rounds.zero? && history.empty?

      text = "Rework round: #{rounds} of #{StateMachine::REWORK_LIMIT} (after that a person decides how to go on)"
      text += "\nEarlier rework rounds, oldest first:\n#{history.join("\n")}" unless history.empty?
      text
    end

    def test_build_failure(task)
      reason = task.metadata["test_build_failure"]
      return "" unless reason

      "The test build for your last request did not succeed: #{reason}. Read its logs: a cause in " \
        "the code is changes_requested; a cause outside it (a runner or network failure) means starting " \
        "the build again and returning the request with the new run in test_build_runs."
    end

    def verification(task, pr)
      checks = task.metadata["final_checks"]
      checks = nil unless checks && pr && checks["head"] == pr["headRefOid"]
      <<~TEXT
        Final workflow for this commit (separate from PR checks):
        #{JSON.generate(checks)}
        Previous human verification:
        #{JSON.generate(task.metadata["passed_test"])}
      TEXT
    end

    # Results from before the reviewer owned human testing may still carry one.
    def proposed_human_test(task)
      request = task.metadata["human_test_request"]
      return "" unless request

      "An earlier worker proposed this human test (not sent to anyone): #{JSON.generate(request)}"
    end

    # The reply to the last question ghwatch asked, wherever it was posted.
    def human_answer(task)
      answer = task.metadata["human_answer"]
      return "" unless answer

      <<~TEXT

        A person answered ghwatch's last request. Read this first; it is the answer, even if it
        was posted somewhere other than where the request was:

        #{JSON.pretty_generate(answer)}

        Who answered matters. A maintainer (authorIsMaintainer: true) settles what they decide:
        if a maintainer says the check is done or the PR may be merged, do not ask again; go on
        (merge when the change is otherwise acceptable) and record in the review that a
        maintainer accepted it. From the person who was asked, a short confirmation such as "OK"
        or "it works" is a passing result for what was asked; do not demand a more detailed
        report. Ask again only when they report a problem or clearly did not try what was asked.
        Do not add checks that were not in the request: when the answer covers it, the person's
        part is done, and anything else is yours to verify or to note as non-blocking. A merge of
        the base branch since the request does not undo their check of the PR's changes.

        Address every point of it and say how. Images in it are part of the answer: download
        them with authentication, for example
        `curl -sL -H "Authorization: token $(gh auth token)" -o shot.png URL`, and look at them.
        Judge it against the problem the issue describes, not against the scope the PR chose:
        if it shows that problem still happens somewhere (another screen, field or case), the
        issue is not fixed yet, which a reviewer reports as changes_requested. A different
        problem outside the issue does not block this work: tell the person it will be handled
        separately and note it for the maintainers. Repeat a request only if the answer does
        not cover it, and then say exactly what is still missing.
      TEXT
    end

    def triage_candidate(issue)
      referenced = Array(issue["referenced"])
      referenced.empty? ? compact_issue(issue) : compact_issue(issue).merge("referenced" => referenced)
    end

    def compact_issue(issue)
      return issue unless issue.is_a?(Hash)

      issue.slice("number", "title", "state", "url", "body", "updatedAt", "splitPlan", "parentWork", "relatedIssues").merge(
        "author" => login(issue["author"]),
        "authorIsMaintainer" => Github.maintainer_issue?(issue),
        "filedByGhwatch" => Github.found_issue?(issue) || nil,
        "labels" => Array(issue["labels"]).map { |label| label["name"] },
        "milestone" => issue.dig("milestone", "title"),
        "assignees" => Array(issue["assignees"]).map { |assignee| login(assignee) },
        "comments" => compact_comments(issue["comments"])
      ).compact
    end

    def compact_pull_request(pr)
      return pr unless pr.is_a?(Hash)

      pr.slice(
        "number", "title", "state", "url", "isDraft", "body", "headRefName", "headRefOid", "baseRefName",
        "updatedAt", "mergedAt", "mergeable", "reviewDecision"
      ).merge(
        "labels" => Array(pr["labels"]).map { |label| label.is_a?(Hash) ? label["name"] : label },
        "closingIssues" => Array(pr["closingIssuesReferences"]).map { |ref| ref["number"] },
        "checks" => Array(pr["statusCheckRollup"]).map { |check| check.slice("name", "workflowName", "status", "conclusion", "detailsUrl", "context", "state", "targetUrl") },
        "reviews" => Array(pr["reviews"]).map do |review|
          {"author" => login(review["author"]), "state" => review["state"], "submittedAt" => review["submittedAt"], "body" => review["body"]}
        end,
        "comments" => compact_comments(pr["comments"]),
        "inlineComments" => Array(pr["inlineComments"]).map do |comment|
          {
            "id" => comment["id"],
            "inReplyTo" => comment["in_reply_to_id"],
            "author" => login(comment["user"]),
            "path" => comment["path"],
            "line" => comment["line"] || comment["original_line"],
            "createdAt" => comment["created_at"],
            "body" => comment["body"]
          }.compact
        end
      ).compact
    end

    # nil when GitHub did not say, so agents never mistake unknown for "no".
    def maintainer(association)
      association && Github::MAINTAINER_ASSOCIATIONS.include?(association)
    end

    def compact_comments(comments)
      return nil if comments.nil?

      Array(comments).map do |comment|
        {
          "id" => comment["id"],
          "author" => login(comment["user"] || comment["author"]),
          "authorIsMaintainer" => Github.human_comment?(comment) && maintainer(comment["author_association"] || comment["authorAssociation"]),
          "createdAt" => comment["created_at"] || comment["createdAt"],
          "body" => comment["body"]
        }.compact
      end
    end

    def login(user)
      user.is_a?(Hash) ? user["login"] : user
    end
  end
end
