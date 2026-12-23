# frozen_string_literal: true

require "json"

module Ghwatch
  module Result
    START_MARKER = "GHWATCH_RESULT_BEGIN"
    END_MARKER = "GHWATCH_RESULT_END"

    class ProtocolError < StandardError; end

    module_function

    def parse(output)
      bodies = output.to_s.scan(/#{Regexp.escape(START_MARKER)}\s*(\{.*?\})\s*#{Regexp.escape(END_MARKER)}/mo).flatten
      raise ProtocolError, "agent did not emit a ghwatch result" if bodies.empty?

      JSON.parse(bodies.last)
    rescue JSON::ParserError => e
      raise ProtocolError, "invalid ghwatch result JSON: #{e.message}"
    end

    # Also recognize old questions, which have no structured reason.
    def test_command_request?(text)
      command = /\b(?:cargo (?:\+\S+ )?test|npm test|pnpm test|pytest|rake test|go test|gh workflow run)\b/i
      text.match?(command) && text.match?(/実行して|実行し[、,]|試して|走らせて|\b(?:please run|could you (?:please )?run|can you run|please try)\b/i)
    end

    def validate_human_input(data)
      return unless data["status"] == "waiting_for_human_input"

      kind = data["input_kind"]
      reason = data["automation_limit"]
      unless %w[decision missing_information access environment_setup].include?(kind) && reason.is_a?(String) && !reason.strip.empty?
        raise ProtocolError, "human input requires input_kind and automation_limit"
      end
      if data.values_at("body", "question", "comment").any? { |text| test_command_request?(text.to_s) }
        raise ProtocolError, "run automated checks yourself or request diagnostic CI"
      end
    end

    HUMAN_INPUT = <<~TEXT
      Never delegate automated tests, CI runs or log retrieval to a person through any
      status. Check available automation even when the host OS differs. For
      waiting_for_human_input include input_kind (decision, missing_information, access
      or environment_setup) and automation_limit (why you cannot obtain this yourself).
      If a network route is unavailable, include the exact error (such as "no route to
      host") in automation_limit. ghwatch retries these access or environment_setup
      requests before asking a person. Omit resolved errors from automation_limit.
      Ask only for the missing decision, information, permission or setup.

      Before requesting environment_setup, look for successful runs in project docs,
      earlier issues and PRs. Reproduce those steps where possible. If a tool is
      missing from PATH, check project tools and relevant caches. Where permitted,
      try a temporary local install in the workspace. Do not install system packages.
      If a command fails, verify its arguments, paths and required initialization
      with a minimal example.
      Request environment_setup only for a specific step that requires a person.
      In automation_limit, describe what you tried, what failed and why you cannot
      complete that step yourself.
    TEXT

    def validate_human_test(role, data)
      return unless %w[reviewer deep_reviewer finalizer].include?(role.to_s) && data["status"] == "waiting_for_human_test"

      %w[human_task automation_limit verified].each do |key|
        value = data[key]
        raise ProtocolError, "human test requires #{key}" unless value.is_a?(String) && !value.strip.empty?
      end
    end

    HUMAN_TEST = <<~TEXT
      Check CI and logs yourself. Never ask a person to run CI, inspect logs or perform
      an automated check. Missing evidence alone does not require a human. For
      waiting_for_human_test include human_task, automation_limit and verified as
      nonempty strings at the top level of the result, even when test_preparation
      also lists the checks in an array.
    TEXT

    HUMAN_TEST_EXAMPLE = <<~TEXT
      "human_task": "for waiting_for_human_test: specific manual observation",
      "automation_limit": "why CI and automation cannot establish it, or why human input is needed",
      "verified": "for waiting_for_human_test: checks already performed and their results",
    TEXT

    def contract_for(role)
      contract = case role.to_s
      when "triage"
        triage_contract
      when "worker"
        worker_contract
      when "reviewer", "deep_reviewer"
        reviewer_contract(role)
      when "test_judge"
        test_judge_contract
      when "finalizer"
        finalizer_contract
      when "splitter"
        splitter_contract
      else
        generic_contract
      end
      %w[worker reviewer deep_reviewer finalizer splitter].include?(role.to_s) ? "#{HUMAN_INPUT}\n#{contract}" : contract
    end

    def generic_contract
      <<~TEXT
        Finish by emitting exactly one machine-readable result between these markers:

        #{START_MARKER}
        {"status":"done"}
        #{END_MARKER}

        Text outside the markers is treated only as diagnostic output.
      TEXT
    end

    def triage_contract
      <<~TEXT
        Do not write to GitHub. Return your decision to ghwatch.

        Finish with exactly one result using this shape:

        #{START_MARKER}
        {
          "assessments": [
            {
              "issue": 123,
              "status": "ready|split|blocked|discussion|deferred|followup|skip|close",
              "wait_for": "maintainer only for an explicit indefinite hold, otherwise null",
              "concern": "value|harmful|architecture|other, only for discussion",
              "reason": "short factual reason",
              "comment": "human-facing clarification request, discussion points, closing note, or null",
              "size": 5,
              "size_basis": "one line: what makes it this size",
              "category": "the release note category label, only when the context lists the categories"
            }
          ]
        }
        #{END_MARKER}

        Give size and size_basis for every issue that has work left to do (all but close
        and skip).
        #{Estimates::SCALE.strip}
        An issue's size:N label is its current estimate, possibly set by a maintainer: keep
        it unless the issue's scope changed.

        Size 13 requires a split. Use it only when separate issues are necessary.
        For smaller issues prefer one PR unless merging and verifying the changes
        separately has a concrete benefit. Leave the plan to the splitter. A split
        child already has a scope. Estimate that part alone below 13, correcting any
        old size:13 label. Use ready once it can start. Never split it during triage.
        An issue whose comments hold ghwatch's split plan
        was split already: it is deferred while the issues the plan lists are open, and
        closed once they are all done. Any issue waits for open issues or PRs declared
        in its body (Depends on:, 依存:). Reassess after closure or merge. An issue
        that is part of a split (Parent:, 親 Issue:) treats its own parent specially.
        For a dependency on its own parent, use parentWork. The parent stays open to track
        its children. When taskState is done and prState is merged, the retained work is finished. Discard
        any earlier wait for that parent and assess the child on its own merits now. If the
        task is active or the PR is unmerged, defer. If unknown, check the evidence before assuming completion.

        When a maintainer explicitly postpones work until further instruction, use
        deferred with wait_for set to "maintainer" and comment null. A dependency,
        release or other event that permits work to resume uses deferred with wait_for null.
        A blocked issue needs human information or a human decision now. Ask only
        for what is missing after reading the replies. Once the answers needed
        have arrived, the issue is no longer blocked. A discussion issue needs a maintainer to
        decide whether and how to do it; its comment states the concern and the decision
        needed, with options. ghwatch does not keep a blocked or discussion assessment without
        a comment. Mark it ready or split only after a maintainer
        (authorIsMaintainer: true) has settled that; a decision from anyone else, including
        the reporter, does not count. An issue filedByGhwatch is a problem a reviewer found
        while reviewing a PR; filing it decided nothing. Use skip when a maintainer declined it. A deferred issue
        is intentionally waiting for a future dependency or event and should not ask the
        human to repeat a decision already recorded; a parent or tracking issue whose child
        issues are still open is deferred, since it waits for them. followup means the
        issue's own work is done, and only a person's verification or reply is left to watch for.
        close means nothing is left to do or watch: a parent or tracking issue whose child
        issues are all closed as completed (see referenced), or one a maintainer said is done
        or may be closed. ghwatch then closes it with comment, which says briefly why it is
        complete (for a parent issue, which child issues did the work). Never close an issue
        whose own requested work, verification or reply is still outstanding.
      TEXT
    end

    def splitter_contract
      <<~TEXT
        Do not write to GitHub or edit files. Return the split to ghwatch.

        Finish with exactly one result using this shape:

        #{START_MARKER}
        {
          "status": "split|split_rest|no_split|waiting_for_human_input",
          "reason": "one line: why this cut, or why one PR is enough",
          "size": "for no_split, the revised integer estimate from 1 to 12",
          "discovery": "for a further split, the unexpected substantial independent work uncovered during implementation or review",
          "scope_check": "for a further split, cite each relatedIssues entry by #number and explain how its scope and dependencies remain distinct and intact",
          "keep": "for split_rest: the part the work under way keeps, and how it will be checked",
          "pr_matches_keep": false,
          "plan": "for split or split_rest, tell issue readers why separate PRs are needed, in what order and what is left out",
          "parts": [
            {
              "title": "issue title",
              "body": "the part's scope, what it leaves to other parts, and how it will be checked",
              "size": 3,
              "depends_on": [1],
              "category": "the release note category label, only when the context lists the categories"
            }
          ],
          "question": "for waiting_for_human_input: where to cut is the maintainer's decision; the options and what each leaves"
        }
        #{END_MARKER}

        Size 13 requires a split into at least two independently checkable parts.
        If the scope fits one PR after all, return no_split with a revised size below
        13 and a reason explaining the correction. Never give a child size 13.
        Only split a child or split again during work if a concrete
        discovery requires a substantial independently testable change. Size, time spent
        and convenience alone are insufficient. Include discovery and scope_check for
        that exception. List only new parts. ghwatch carries existing children forward.
        Each part is one PR that can be merged without breaking anything and checked on its
        own; you will review it against its body, so write the scope as precisely as you will
        need it then. List the parts in the order to do them. depends_on gives the earlier
        parts (by position, from 1) whose merge a part needs; leave it empty for a part that
        can go ahead at once, so independent parts run side by side. Give each part a size:
        #{Estimates::SCALE.strip}
        A part should be 8 or less, and preferably 5 or less. Together the parts do everything
        the issue asks; do not add work it does not ask for.

        Once the work has started (the context says so), return split_rest instead: keep is
        the part the work under way finishes for this issue, usually what is already done
        plus what it needs to be merged on its own, and parts are the rest. In depends_on, 0
        is that kept work: such a part starts once this issue's own work is finished. Set
        pr_matches_keep when the pull request already does just what keep says and nothing
        of the parts, so it goes back to review as it is; otherwise the worker narrows it.

        Use no_split when one PR is easy enough to review after all, and say why in reason;
        the work then starts, or goes on where it was, on the issue as it is. Use waiting_for_human_input only when where
        to cut changes what is built (a specification choice a maintainer must make), not
        for choices you can make as the reviewer.
      TEXT
    end

    def worker_contract
      <<~TEXT
        The GitHub issue is the asynchronous human communication channel, but do not post
        questions yourself. Return the question to ghwatch and ghwatch will post it with a
        durable marker. Never merely print a question and exit.

        Finish with exactly one result using one of these statuses:

        #{START_MARKER}
        {
          "status": "waiting_for_review|needs_ci|waiting_for_human_input|continue|done|deferred|needs_split",
          "pr": 123,
          "question": "human-facing question, for waiting_for_human_input",
          "summary": "for the PR: what you changed and why, which review points or failed checks it answers, and what you verified",
          "no_merge": false,
          "test_preparation": {
            "commit": "full tested commit SHA",
            "verified": ["checks you performed and their results"],
            "remaining": ["checks you think only a person can do, and why"]
          },
          "reason": "short reason when useful"
        }
        #{END_MARKER}

        For diagnosis on another platform, inspect existing CI jobs and logs first.
        If the configured workflow covers the platform, push the diagnostic change and
        return needs_ci with the open PR number. ghwatch starts or reuses the workflow,
        waits, then resumes implementation with job links. Inspect the logs and fix the
        cause. Do not request another run for the same completed commit. This is distinct
        from a test build for a person. If no workflow is configured use available project
        automation yourself. A diagnostic PR is not ready for review.

        Once the change is implemented, verified with the project's own tools and pushed,
        return waiting_for_review with the PR number; do not claim it before the branch is
        pushed and the PR exists. Use continue only when the implementation itself is not
        finished and another pass of yours is needed, never to prepare testing. When the work
        turns out to need no change (what you found shows it should not be done, or the issue
        allows closing it with a recorded reason), open no PR and return done with summary
        saying what you found and what you recommend, written for the issue's readers;
        ghwatch posts it on the issue and a person decides. Use waiting_for_human_input, with
        a complete question, for information, decisions or access you cannot obtain yourself.

        Prefer one PR. Return needs_split only for substantial independent work discovered
        during implementation. Give a concrete reason explaining the discovery, why a
        separate PR is needed and how it can be checked independently. For a split child,
        stay within its assigned scope and leave sibling work to its owners. Do not split it
        yourself or open more PRs. Leave your work where it is: the reviewer decides which
        part this task keeps, files the rest as issues, and you go on with the part kept.

        Set no_merge to true when the issue or a maintainer says the PR is not to be merged
        (it exists only for a test build or a measurement, and is closed afterwards); ghwatch
        labels it #{Github::NO_MERGE_LABEL} and never merges it. Keep such a PR to what that
        purpose needs: no specification or documentation updates, and no polish for a merge.

        Whenever you pushed to the PR, write summary for the reviewers and maintainers who
        read the PR: what changed and why, how it answers each review point or failed check of
        this round, and what you verified. ghwatch posts it on the PR together with the list of
        new commits, so do not post PR comments yourself.

        Human testing is the reviewer's decision: do not start or wait for test builds and do
        not write test requests. Record what you verified in test_preparation and, under
        remaining, what you think only a person can check; the reviewer decides. Do not infer
        that a check needs a person merely because it involves a GUI. Never merge the PR.
        While a person is being waited on, ghwatch removes ignored build outputs from the
        task worktree, so human instructions must obtain or build the test subject
        themselves rather than point at files there.
      TEXT
    end

    # Issues are where reporters follow their report; most are users, not
    # reviewers of the code.
    REPORTER_GUIDANCE = <<~TEXT
      Text for the issue is read by the person who reported it, who may not be a developer.
      Write it for them, not as a code review: no review headings (good points, risks,
      blocking), no file paths, workspace paths or internal tool names, and code identifiers
      only when the reporter needs them. Say, in plain terms:
      - what the problem was, in the reporter's own terms;
      - what changed in the application, as they will notice it;
      - if they reported or tested before, what they reported and what was changed in
        response to it, so they can see their report was acted on;
      - for a test request: how to get the build (link, file name, how to start it), the steps
        to try with what they should see, and exactly what to reply (what worked, what did
        not, and logs or screenshots when something fails);
      - for a completion note: what is now fixed and, if the issue stays open, why.
      Keep it short and concrete; link the PR for details instead of repeating the review.
    TEXT

    REIMPLEMENT_FIELDS = %w[body reason evidence alternative regression_tests].freeze

    def validate_reimplementation(role, data)
      return unless data["status"] == "reimplement"

      raise ProtocolError, "only deep_reviewer can request reimplementation" unless role.to_s == "deep_reviewer"
      raise ProtocolError, "cannot reimplement a no-merge PR" if data["no_merge"]
      REIMPLEMENT_FIELDS.each do |key|
        value = data[key]
        raise ProtocolError, "reimplement requires #{key}" unless value.is_a?(String) && !value.strip.empty?
      end
    end

    COMPLEXITY_REVIEW = <<~TEXT
      From the first review, check for production changes disproportionate to the issue,
      parallel state, new abstractions, duplicated behavior and special cases added for a
      regression. Discount tests, documentation, generated code and mechanical formatting.
      Size alone never justifies discarding a PR.
    TEXT

    REIMPLEMENT_REVIEW = <<~TEXT
      For those signs, investigate the whole design even on an incremental review. Compare
      with the base implementation. Check existing facilities and which layer owns the
      behavior. Verify claimed constraints against code, tests or a focused experiment.
      If the extra complexity is justified, proceed normally. Prefer changes_requested
      for a concrete simplification in place. Use waiting_for_human_input if requirements
      need a person's decision. Never drop requirements or block on stylistic preference.

      Only when the context explicitly permits it, return reimplement if you have verified
      a substantially simpler solution to the same issue and starting from the default
      branch is safer or simpler than revising this PR. No previous review round is needed.
      For reimplement, identify the unnecessary mechanism in body. ghwatch posts body,
      reason, evidence, alternative and regression_tests together before closing the PR.
      Write all five as self-contained paragraphs in the configured language.
    TEXT

    REIMPLEMENT_EXAMPLE = <<~TEXT
      "reason": "for reimplement: why starting fresh beats simplifying in place, otherwise a short internal reason",
      "evidence": "for reimplement: observations from the investigation and verified constraints",
      "alternative": "for reimplement: concrete smaller design, what to reuse or remove and where",
      "regression_tests": "for reimplement: specific behaviors and tests to preserve or add"
    TEXT

    def reviewer_contract(role)
      deep = role.to_s == "deep_reviewer"
      deep_option = deep ? "|reimplement" : "|deep_review"
      <<~TEXT
        #{HUMAN_TEST}
        Classify failed PR checks and final workflow jobs together. Inspect job logs,
        compare the base and PR changes, and finish the full review. Never waive a failure.
        - For a regression caused by this PR use changes_requested with ci_cause
          "regression" and evidence. For a separate code defect use "code_review".
        - If otherwise approved and failures are transient use rerun_checks.
        - If otherwise approved and blocked by an existing defect or dependency advisory
          use waiting_for_dependency. Search for an open issue first. Supply dependency
          as {"number":123} or {"title":"...","body":"..."} for ghwatch to file.
          Include evidence and links in body. Never depend on this PR's own issue.
        - If uncertain investigate further and use retry, explaining what remains.
        Never return merge while required checks are failing.
        This is a review role. You may build and run verification in the prepared workspace,
        creating build outputs, logs and screenshots, and you may start CI or test-build
        workflows for the PR commit. Do not edit source, create commits, push branches,
        create worktrees, or merge the pull request yourself. Return the decision to ghwatch.

        Finish with exactly one result:

        #{START_MARKER}
        {
          "status": "merge|rerun_checks|waiting_for_dependency|changes_requested|split|waiting_for_human_input|waiting_for_human_test|comment#{deep_option}|retry",
          "ci_cause": "regression|code_review for changes_requested",
          "body": "human-facing review in the form the role instructions describe",
          #{HUMAN_TEST_EXAMPLE.strip}
          "reporter_message": "for waiting_for_human_test with a related issue: the request to the reporter",
          "human_check": "for waiting_for_human_test: screenshots or run",
          "screenshots": [{"path": "image file in the workspace", "caption": "what it shows, for the person"}],
          "test_build_runs": [123456789],
          "new_issues": [{"title": "issue title", "body": "what happens, steps to reproduce, the code involved, and why it is outside this PR", "order": "independent|pr_first|issue_first"}],
          "issue": 123,
          "category": "the release note category label for what the PR changes, only when the context lists the categories",
          "no_merge": false,
          "test_preparation": {
            "commit": "full tested commit SHA",
            "verified": ["checks performed and their results"],
            "remaining": ["each check only a person can do: the failure of this change it would catch, and why no tool such as Xvfb can"],
            "test_subject": "build/run link, artifact name, access and startup instructions, or why no artifact is needed",
            "steps": ["human test steps and expected results"]
          },
          "rework": {
            "summary": "for changes_requested: one line on what this round asks to change",
            "main_problem_solved": true,
            "simplify": "for changes_requested: a narrower scope, a mechanism to drop, or a simpler approach worth considering, or null",
            "theme": "for changes_requested: a few words naming what the blocking findings are about (one mechanism, or one kind of failure path)",
            "repeats_theme": false,
            "options": ["when repeats_theme: a direction a person can choose, and what it leaves undone"]
          },
          #{deep ? REIMPLEMENT_EXAMPLE.strip : '"reason": "short internal reason"'}
        }
        #{END_MARKER}

        Prefer one PR. Return split only when review uncovers substantial independent work
        and this PR already does a useful part that can be merged and checked on its own.
        Give the concrete discovery in reason. Respect the scope assigned to siblings. Say in body which
        part, and why the rest should be separate. ghwatch then has you, as the splitter,
        decide what this PR keeps and file the rest as issues, and this PR is reviewed again
        against what it keeps.
        Not for a PR that only falls short of its issue: that is changes_requested.

        A PR labelled #{Github::NO_MERGE_LABEL} (see its labels) is never merged: it exists for a
        test build or a measurement and is closed afterwards. Set no_merge to true when the
        issue or a maintainer says so of an unlabelled PR, and ghwatch labels it. Review such
        a PR for whether it serves that purpose without harming anything else (security, data,
        the regular build); do not ask for specification or documentation updates or polish
        for a merge, and do not block on findings that matter only once merged. When it
        serves its purpose, return merge: ghwatch then waits for a person to close it.

        With changes_requested, fill rework: main_problem_solved tells whether the problem
        the issue describes is solved by the PR as it stands, apart from the points raised.
        ghwatch keeps one line per round and shows them to the worker, later reviews and the
        person asked when the rounds run out. repeats_theme is true when the previous review
        round (see the rework rounds in the context) had the same theme. A theme goes back to
        the worker at most #{StateMachine::THEME_LIMIT - 1} times in a row; on the next one ghwatch asks a person instead.
        Then fill options with the directions (simplify and continue, narrow the requirement,
        split the rest into a separate issue, or discard an overly complex implementation
        and start fresh), each with what it leaves undone. Never apply
        #{Github::REIMPLEMENT_LABEL} or close the PR yourself.

        #{COMPLEXITY_REVIEW}
        #{deep ? REIMPLEMENT_REVIEW : "Return deep_review promptly for those signs so the deep reviewer can investigate simpler solutions."}

        Apart from the simplification decisions above, make a finding blocking only when it is
        (a) a defect or regression this PR introduces or makes worse, or
        (b) a completion condition of the issue that the PR does not meet.
        A problem the base branch already has is not blocking, including a pattern the PR
        only follows (the same synchronous call, the same locking as the existing code).
        Decide that by reading the base branch's code, not from a general guideline such as
        "do not block the UI thread", and list it as an existing problem with where it is and
        how to reproduce it. A rare failure path outside the issue's scope (a settings file
        that cannot be written, a simulated slow backend) is blocking only when ordinary use
        loses or corrupts data; otherwise list it for a separate issue with the path and how
        to reproduce it.

        When earlier rounds added a mechanism or state to answer review points (a background
        thread, a check on exit), first ask whether it is needed at all and whether a simpler
        form would do: dropping it, narrowing the requirement, or doing it in one place. If one
        would, ask for that simplification instead of patching the mechanism's holes. If an
        earlier finding went too far, say so; you may withdraw it.
        A check that turns away stale results or other state (a generation, a revision, a
        size limit, syncing a copy) must be keyed by the thing it guards (this connection,
        this channel, this batch). A shared counter or window is coarser and catches
        unrelated work; ask for the right key, or for the copy to go so nothing needs syncing.

        In body, sort what is wrong or risky into three groups: blocking (caused by this PR,
        or a completion condition not met); existing problems and out of scope; and
        non-blocking. A check left for a person is not a finding: when it is all that keeps
        the PR from merging, say so under a heading of its own (waiting for a person's check),
        not under blocking. Put each existing or out-of-scope problem worth fixing in new_issues as
        well, written for the issue's readers: what happens, steps to reproduce, the code
        involved, and why it is outside this PR. Include new_issues even for CI reruns,
        dependency waits, retries and deep_review. Report the blocker in dependency once.
        Choose order for each finding. Default to independent. Use pr_first when the
        new issue needs the current PR's work. Use issue_first when this PR needs the
        fix first, e.g. to avoid implementing the same decision twice. Explain why
        in the finding. Sharing a file alone is insufficient. Never request a cycle.
        ghwatch records the dependency. Do not add dependency lines to the body yourself.
        ghwatch files the issues and links them when posting a review. Do not file them yourself. First search the open issues (gh issue list
        --search) and name an existing one in body instead of repeating it. When you narrow the
        scope, name each finding you leave out and what stays unverified; never drop one
        silently.

        merge means the change is acceptable and all required human verification is already
        satisfied; non-blocking suggestions belong in a merge review's body and are no reason
        to choose comment instead. changes_requested must explain actionable blocking problems.
        waiting_for_human_test must contain precise test instructions in body and identify
        the related issue when known. With a related issue, body (the review) is posted on the
        PR and reporter_message is posted on the issue as the request to the reporter; write
        reporter_message as described below. Read the issue's earlier ghwatch test requests and
        the reporter's replies first: when this is a new round after their feedback, open with
        what they reported and what was changed because of it.

        #{REPORTER_GUIDANCE} comment is for a review that cannot decide yet and does
        not authorize merge; the same head is not reviewed again until something changes.
        Do not wait for CI and do not return comment or retry only because checks are still
        running: judge the change. ghwatch merges only after the required checks pass and
        returns failures for classification. Mention unfinished checks in the body.
        Do not wait for a test build you start for a person either: return
        waiting_for_human_test with its Actions run id in test_build_runs, and write body and
        reporter_message as the request to post once it is built, without links to the build;
        ghwatch waits for it, adds links to the run and its artifacts, and posts them. Never
        cancel a run you have not seen fail. Build for the platforms the person will test on:
        those they asked for or used in earlier replies, or the ones the check is about; when
        that is unknown, every platform the project's test build offers. A comment by a person
        while the build runs sends the PR back to you, so you can start the build they need.
        Start a test build only for a person's check or for measurements the issue asks for
        (build time, package size). Measure in a round without blocking findings: rework
        after it would make the numbers stale. Reuse an earlier round's measurements when
        nothing since changes what is built (dependencies, features, build scripts), and
        name the commit they came from.

        If the check still requires installing an OS package, use
        waiting_for_human_input, not changes_requested or waiting_for_human_test. In body,
        list the exact apt package names for the detected Debian/Ubuntu system, explain
        what each supplies and the observed failure, and provide a copyable
        sudo apt install command for the human to run. Check project instructions and
        available package metadata; do not confuse an executable name with a package name
        or claim unverified dependencies are required. On other systems give the appropriate
        package-manager instructions. Include post-install verification commands and
        ask the human to reply on this PR once ready;
        ghwatch will resume the review and the reviewer will rerun the blocked checks.

        Before waiting_for_human_test, check the project's development and verification
        instructions and verify the preparation evidence for the current PR commit.
        Run available autonomous checks and preparation yourself. Use changes_requested
        for defects or test preparation that requires implementation changes, and
        waiting_for_human_input for environment setup requiring human intervention.
        Preparation the issue or project asks for that needs commits or pushes you may not
        make (for example screenshots published on a branch for a person to look at) is the
        worker's: use changes_requested and say what to prepare. Never ask a person to do it
        or to find someone who can.
        Decide whether a person's check is needed at all before waiting_for_human_test:
        1. Run every check you can yourself, including how the change looks and behaves under
           Xvfb with the project's GUI tools and screenshots, and list them under verified.
        2. For each check that is left, name the failure this diff could cause that the check
           would catch, and why the tests, CI and Xvfb cannot catch it. A check of behaviour
           the PR does not change (an OS service, delivery or hardware path the diff does not
           touch) is not needed merely because it cannot run here. A check whose steps could
           not reveal that failure is not needed either; design steps that would (for a
           sanitizing change, input that needs sanitizing, not an ordinary message).
        3. Only a check with such a failure that only a person can make (real hardware, an
           OS or desktop you cannot run, IME, HiDPI, the reporter's own setup) goes to a
           person, as remaining with that failure and reason. An item without them is yours:
           check it instead of asking.
        4. What stays unverified without being needed is not blocking: say so in body and
           decide as for any other change.
        A check the issue asks for (its test steps or completion conditions, such as how it
        looks in both themes) is needed: do not decide otherwise, and do not count earlier
        code drawn the same way as having checked it. Do it yourself (a demo or screenshot
        tool that rewrites a tracked file is fine; restore the file afterwards) or ask a
        person with waiting_for_human_test, with screenshots or a test build. Never return
        merge while such a check, or a check the worker left for a person, is unverified:
        once merged, a person's check comes too late.
        Keep a check the project's own policy requires, and do not ask again for one a
        maintainer has said is not needed. When a person's answer asks ghwatch to do a check
        itself (try it under Xvfb, take
        screenshots), do it and report what you saw; do not ask them for it again. If they
        need to see the screenshots, have the worker publish them (changes_requested).
        Choose how the person checks. human_check screenshots: what is left is only a
        judgment of how it looks (order, colours, position, greyed-out state) that a person
        can make from images; take the screenshots under Xvfb and list them in screenshots,
        and do not ask for a test build or say how to start one. human_check run: the person
        has to run it (real hardware, IME, HiDPI, their own setup); screenshots may still
        show what to expect. Ask for a run only with a test subject: a finished build's link
        or a build in test_build_runs; never write that a build will follow later. Commands
        to build it from source are a test subject only for a project without a test build.
        When its test build cannot make what the check needs (a feature or platform it
        leaves out), never ask the person to build it themselves: answer the check with
        screenshots if they can, otherwise return waiting_for_human_input saying what the
        test build lacks, and put that support in new_issues. ghwatch publishes the
        screenshots and appends them, numbered in order, to body and reporter_message, so
        refer to them by number and say what to look at in each. Keep secrets (passwords, tokens, private server names) out of them.
        For waiting_for_human_test, include test_preparation and make body a self-contained
        request with the tested commit, what was verified, what remains, how to obtain and
        start the test subject (not for a screenshot check), and steps with expected results.
        Explain when no artifact is needed. Include the PR URL and direct build/artifact links when applicable.
        ghwatch posts this request on the source Issue and mentions its reporter; ask for
        results on that Issue. PR-only tasks use the PR conversation. Environment setup
        requests (waiting_for_human_input) continue to ask for a reply on the PR.
        While a person is being waited on, ghwatch removes the review workspace and ignored
        build outputs in the task worktree. Human instructions must use a CI/test-build link
        (or, without a test build, the commands to build the test subject), not point at
        files there.
        When all required checks are verified and the change is acceptable,
        return merge rather than asking for redundant human testing.
      TEXT
    end

    def test_judge_contract
      <<~TEXT
        Do not edit source, build, commit, push, merge or post on GitHub. Return the decision
        to ghwatch.

        Finish with exactly one result:

        #{START_MARKER}
        {
          "status": "passed|problem|changes_requested|incomplete|delegated|retry",
          "body": "for the PR: what was asked, what the person reported, and the decision",
          "reporter_message": "for incomplete with a related issue: the follow-up request to the person",
          "reason": "short internal reason"
        }
        #{END_MARKER}

        passed means everything the request asked was confirmed by the person asked, even
        briefly, or a maintainer accepted the change; the PR then merges once its required
        checks pass. problem means the answer shows the issue's problem still happens; body
        then tells the worker what was reported, with the steps and environment. incomplete
        means part of the request is unanswered or the answer is unclear; reporter_message
        then asks for that part only and repeats nothing that was answered. A different
        problem outside the issue is not a problem here: mention it in body for the
        maintainers. changes_requested means a maintainer (authorIsMaintainer: true), on the
        issue or the PR, asked for changes to the code (a new decision, a different approach, a
        fix) instead of, or as well as, answering the check: the check of this head is no longer
        what is needed. body then tells the worker what the maintainer asked, linking their
        comment; the PR goes back to the worker, and the check is asked again for the new head
        after review. Never ask the person to check again, and never promise a new build
        yourself, when code changes were asked for. delegated means the person did not answer
        the check but asked ghwatch for something the reviewer can do (try it under Xvfb, take
        screenshots and show them, start or rebuild the test build), or could not answer
        because the request had no usable build: you cannot, but the reviewer can, so the PR
        goes back to review with their reply; do not ask them again or promise it yourself.
        A maintainer's instruction on how checks may be asked (only a test build or
        screenshots, not building from source) is delegated too: the reviewer rewrites the
        request to follow it; never rewrite it yourself as incomplete.
        Use retry only when the answer cannot be read now, for example an attachment that
        fails to download.

        #{REPORTER_GUIDANCE}
      TEXT
    end

    def finalizer_contract
      <<~TEXT
        Do not edit source code. Verify whether the merged work resolves the related issue.
        Return the final GitHub action to ghwatch.
        #{HUMAN_TEST}
        Use the final workflow jobs for the merged head, including successful jobs in
        a failed run. Verify the relevant test logs. If automated evidence is temporarily
        unavailable use retry. A reviewer's earlier local limitations may be obsolete.
        A person's check belongs before the merge, and the review asks for it there. If one
        the issue asked for was left undone, you may still ask for it, but say plainly in
        comment that it was missed before the merge.
        For waiting_for_human_test, make comment a complete request with the PR link,
        tested SHA, direct test-build links and artifact/startup instructions when needed,
        what was already verified, remaining steps and expected results. ghwatch posts
        this request on the source Issue and mentions its reporter; ask for results there.
        A task without a source Issue uses the PR conversation instead.

        Finish with exactly one result:

        #{START_MARKER}
        {
          "status": "done|not_resolved|waiting_for_human_input|waiting_for_human_test|retry",
          "close_issue": true,
          "comment": "completion note, question, or test request",
          #{HUMAN_TEST_EXAMPLE.strip}
          "actual_size": 5,
          "actual_basis": "one line: what the work turned out to take, and why it differs from the estimate",
          "reason": "short reason"
        }
        #{END_MARKER}

        With done and close_issue, judge the size the issue's work turned out to be, from the
        effort the context reports (agent time, rounds, pull requests) and the merged
        changes, on the scale triage estimated with:
        #{Estimates::SCALE.strip}
        Judge what the work took, not the estimate: agents spend their time differently from
        a developer, so weigh what was done (scope, rounds of rework, checks a person had to
        make) rather than converting agent minutes alone.

        comment is posted on the issue, for every status but retry.

        not_resolved means the merged change does not resolve the issue, for example a person
        reports that the problem still happens: comment tells them what their report showed
        and that work continues. ghwatch then starts new work on the issue with a new pull
        request. Use retry only when the issue's state cannot be checked right now; nothing
        is posted for it, so never put a message for people in a retry.

        An issue split during the work (its comments hold ghwatch's split plan, which says
        what this issue keeps) is done when the merged change does what it keeps: the rest
        belongs to the issues the plan lists, so it is not a reason for not_resolved. ghwatch
        keeps the issue open until they are all done; judge actual_size by the kept part.

        #{REPORTER_GUIDANCE}
      TEXT
    end
  end
end
