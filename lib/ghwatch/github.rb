# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "time"
require "uri"

module Ghwatch
  class Github
    MARKER_PREFIX = "<!-- ghwatch:"
    FOUND_ISSUE_KIND = "found-issue"
    # An issue split by the splitter: the plan is a comment on the parent, and
    # each part is an issue of its own. Both stay editable on GitHub, and
    # ghwatch reads them from there each time.
    SPLIT_PLAN_KIND = "split-plan"
    SPLIT_PART_KIND = "split-part"
    # Explicit dependency lines also apply to issues outside a split.
    PARENT_LINE = /^(?:Parent|親 Issue):\s*\[?#(\d+)/
    DEPENDS_LINE = /^(?:Depends on|依存):[ \t]*(.+)$/

    def initialize(project:, command:, log: Log.new)
      @project = project
      @command = command
      @log = log
      @repo_name = nil
      @default_branch = nil
    end

    def authenticated?
      @command.run("gh", "auth", "status", chdir: @project.root, timeout: 30).success?
    end

    def repo_name
      @repo_name ||= gh_json("repo", "view", "--json", "nameWithOwner").fetch("nameWithOwner")
    end

    # The repository owner when it is a person (organizations cannot be
    # mentioned usefully), so questions on PRs reach someone.
    def owner_login
      return @owner_login if defined?(@owner_login)

      owner = gh_api("repos/#{repo_name}").fetch("owner", {})
      @owner_login = (owner["type"] == "User") ? owner["login"] : nil
    end

    def default_branch
      @default_branch ||= gh_json("repo", "view", "--json", "defaultBranchRef").dig("defaultBranchRef", "name")
    end

    # A maintainer hands an issue or PR to someone else by labelling it or by
    # assigning it to another account; ghwatch then leaves it alone.
    HANDS_OFF_LABEL = "ghwatch:hands-off"
    # A PR made only for a test build or a measurement: ghwatch never merges
    # it, and a person closes it when it has served its purpose.
    NO_MERGE_LABEL = "ghwatch:no-merge"

    REIMPLEMENT_LABEL = "ghwatch:reimplement"

    def self.no_merge?(item)
      labelled?(item, NO_MERGE_LABEL)
    end

    def self.labelled?(item, name)
      item.is_a?(Hash) && Array(item["labels"]).any? { |label| (label.is_a?(Hash) ? label["name"] : label) == name }
    end

    # viewer: the account ghwatch works as, asked only when the item has
    # assignees.
    # Filed by a reviewer for a problem it found: a report, not a
    # maintainer's decision to do the work.
    def self.found_issue?(issue)
      issue.is_a?(Hash) && issue["body"].to_s.include?("#{MARKER_PREFIX}#{FOUND_ISSUE_KIND}:")
    end

    def self.split_part?(issue)
      issue.is_a?(Hash) && issue["body"].to_s.include?("#{MARKER_PREFIX}#{SPLIT_PART_KIND}:")
    end

    # The parent a part was split from.
    def self.split_parent(issue)
      return nil unless split_part?(issue)

      issue["body"].to_s[PARENT_LINE, 1]&.to_i
    end

    # Dependencies are editable in the issue body. Ignore self references.
    def self.split_dependencies(issue)
      return [] unless issue.is_a?(Hash)

      lines = issue["body"].to_s.scan(DEPENDS_LINE).flatten
      lines.join(" ").scan(/#(\d+)\b/).flatten.map(&:to_i).uniq - [issue["number"]]
    end

    # Older versions posted only the additions on each split. Recover the
    # missing rows until a complete, editable plan replaces that history.
    FULL_PLAN = "<!-- ghwatch:full-plan -->"

    def self.split_plan(comments)
      plans = Array(comments).select { |comment| comment["body"].to_s.include?("#{MARKER_PREFIX}#{SPLIT_PLAN_KIND}:") }
      latest = plans.pop or return
      return latest if plans.empty? || latest["body"].include?(FULL_PLAN)

      rows = split_plan_items(latest)
      plans.reverse_each do |plan|
        split_plan_items(plan).each { |number, line| rows[number] ||= line }
        break if plan["body"].include?(FULL_PLAN)
      end
      missing = rows.except(*split_plan_parts(latest))
      return latest if missing.empty?

      latest.merge("body" => [latest["body"], *missing.values].join("\n"))
    end

    def self.split_plan_items(comment)
      comment.to_h["body"].to_s.each_line.grep(IssueReferences::TASK_ITEM).each_with_object({}) do |line, rows|
        number = line[/#(\d+)/, 1]
        rows[number.to_i] = line.chomp if number
      end
    end

    def self.split_plan_parts(comment) = split_plan_items(comment).keys

    def self.hands_off?(item, viewer:)
      return false unless item.is_a?(Hash)

      labels = Array(item["labels"]).map { |label| label.is_a?(Hash) ? label["name"] : label }
      return true if labels.include?(HANDS_OFF_LABEL)

      assignees = Array(item["assignees"]).map { |assignee| assignee.is_a?(Hash) ? assignee["login"] : assignee }
      !assignees.empty? && !(assignees - [viewer.call]).empty?
    end

    # Whether an issue is planned for a milestone other than the active ones.
    # An issue without a milestone is not planned for later.
    def self.later_milestone?(issue, active:)
      active = Array(active)
      title = issue["milestone"]&.fetch("title", nil)
      !active.empty? && !title.nil? && !active.include?(title)
    end

    # Open issues and PRs updated at or after a time (all of them without
    # one), with their labels.
    def open_items_updated_since(time)
      path = "repos/#{repo_name}/issues?state=open&per_page=100"
      path += "&since=#{Time.at(time).utc.iso8601}" if time
      gh_api_paginated(path)
    end

    def viewer_login
      @viewer_login ||= gh_api("user").fetch("login")
    end

    def open_issues(limit: 100)
      gh_json(
        "issue", "list", "--state", "open", "--limit", limit.to_s,
        "--json", "number,title,body,updatedAt,url,labels,assignees,milestone"
      ).sort_by { |issue| issue.fetch("number") }
    end

    # Associations that may speak for the project: their comments can settle a
    # decision; anyone else's (including the reporter's) cannot.
    MAINTAINER_ASSOCIATIONS = %w[OWNER MEMBER COLLABORATOR].freeze

    def self.human_comment?(comment)
      !comment["body"].to_s.include?(MARKER_PREFIX) && comment.dig("user", "type") != "Bot" &&
        !comment.dig("user", "login").to_s.end_with?("[bot]")
    end

    def self.maintainer_comment?(comment)
      human_comment?(comment) && MAINTAINER_ASSOCIATIONS.include?(comment["author_association"] || comment["authorAssociation"])
    end

    def self.maintainer_issue?(issue)
      MAINTAINER_ASSOCIATIONS.include?(issue["authorAssociation"]) && !found_issue?(issue) && !split_part?(issue)
    end

    def self.maintainer_input?(issue)
      maintainer_issue?(issue) || Array(issue["comments"]).any? { |comment| maintainer_comment?(comment) }
    end

    def issue(number)
      gh_json(
        "issue", "view", number.to_s,
        "--json", "number,title,body,state,updatedAt,closedAt,url,author,labels,assignees,milestone"
      ).merge(
        "authorAssociation" => gh_api("repos/#{repo_name}/issues/#{number}")["author_association"],
        "comments" => issue_comments(number)
      )
    end

    # Only the scope is needed to check for work already assigned elsewhere.
    def issue_scope(number)
      gh_api("repos/#{repo_name}/issues/#{number}").slice("number", "title", "body", "state")
    end

    # The current state of an issue or PR another issue mentions as #N.
    def reference(number)
      item = gh_api("repos/#{repo_name}/issues/#{number}")
      pull = item["pull_request"]
      state = (pull && pull["merged_at"]) ? "merged" : item["state"]
      dependencies = Github.split_dependencies(item)
      {"number" => number, "kind" => pull ? "pull_request" : "issue", "title" => item["title"], "state" => state,
       "dependencies" => dependencies.empty? ? nil : dependencies,
       "closedAs" => (!pull && item["state"] == "closed") ? item["state_reason"] : nil,
       "closedAt" => (state == "open") ? nil : ((pull && pull["merged_at"]) || item["closed_at"])}.compact
    end

    # A file as it is on the default branch, or nil when there is none.
    def default_branch_file(path)
      item = gh_api("repos/#{repo_name}/contents/#{path}")
      (item["encoding"] == "base64") ? item["content"].to_s.unpack1("m").force_encoding(Encoding::UTF_8) : item["content"]
    rescue => e
      raise unless e.message.include?("Not Found") || e.message.include?("HTTP 404")

      nil
    end

    # The repository's labels, with their descriptions.
    def repository_labels
      gh_api_paginated("repos/#{repo_name}/labels?per_page=100").map { |item| item.slice("name", "description") }
    end

    # The labels an issue or PR has now.
    def labels_of(number)
      gh_api_paginated("repos/#{repo_name}/issues/#{number}/labels?per_page=100").map { |item| item.fetch("name") }
    end

    def issue_comments(number)
      gh_api_paginated("repos/#{repo_name}/issues/#{number}/comments?per_page=100")
    end

    # When the most recent merge happened, as epoch seconds (nil if none).
    # Merging updates a PR, so the latest merge is among the most recently
    # updated ones; listing by creation would miss a long-open PR merged now.
    def last_merged_at
      gh_json("pr", "list", "--state", "merged", "--search", "sort:updated-desc", "--limit", "20", "--json", "mergedAt")
        .filter_map { |pr| pr["mergedAt"] && Time.parse(pr["mergedAt"]).to_i }.max
    end

    def last_closed_issue_at
      gh_json("issue", "list", "--state", "closed", "--search", "sort:updated-desc", "--limit", "20", "--json", "closedAt")
        .filter_map { |issue| issue["closedAt"] && Time.parse(issue["closedAt"]).to_i }.max
    end

    def open_pull_requests(limit: 100)
      gh_json(
        "pr", "list", "--state", "open", "--limit", limit.to_s,
        "--json", "number,title,body,url,isDraft,headRefName,headRefOid,baseRefName,updatedAt,mergeable,statusCheckRollup," \
                  "labels,assignees"
      ).sort_by { |pull_request| pull_request.fetch("number") }
    end

    def pull_request(number)
      pull_request = gh_json(
        "pr", "view", number.to_s,
        "--json", "number,title,body,state,url,isDraft,headRefName,headRefOid,baseRefName,updatedAt,mergedAt," \
                  "mergeable,statusCheckRollup,reviewDecision,reviews,headRepository,headRepositoryOwner,labels,assignees,author"
      )
      head_repository = pull_request["headRepository"]
      owner = pull_request.dig("headRepositoryOwner", "login")
      if head_repository && owner && head_repository["name"]
        head_repository["nameWithOwner"] = "#{owner}/#{head_repository.fetch("name")}"
      end
      pull_request.merge(
        "closingIssuesReferences" => closing_issues_references(number),
        "comments" => issue_comments(number),
        "inlineComments" => gh_api_paginated("repos/#{repo_name}/pulls/#{number}/comments?per_page=100")
      )
    end

    # Fetched via GraphQL because `gh pr view --json closingIssuesReferences`
    # is not available in older gh releases (e.g. Debian's 2.46.0).
    def closing_issues_references(number)
      owner, name = repo_name.split("/", 2)
      query = <<~GRAPHQL
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              closingIssuesReferences(first: 10) { nodes { number url } }
            }
          }
        }
      GRAPHQL
      data = gh_json(
        "api", "graphql",
        "-f", "owner=#{owner}", "-f", "name=#{name}", "-F", "number=#{number}",
        "-f", "query=#{query}"
      )
      Array(data.dig("data", "repository", "pullRequest", "closingIssuesReferences", "nodes"))
    end

    # since: ignore PRs opened before this time. A reopened issue's new task
    # uses the same branch name as the one whose PR already merged.
    def pull_request_for_branch(branch, since: nil)
      prs = gh_json(
        "pr", "list", "--state", "all", "--head", branch, "--limit", "5",
        "--json", "number,title,state,url,headRefName,headRefOid,mergedAt,updatedAt,createdAt"
      )
      prs.find { |pr| since.nil? || pr["createdAt"].nil? || Time.parse(pr["createdAt"]).to_i >= since }
    end

    def post_issue_comment(number, body, kind:, model_signature: nil)
      marker = marker_for(kind)
      signed_body = human_body(body, marker: marker, model_signature: model_signature)
      gh("issue", "comment", number.to_s, "--body", signed_body)
      marker
    end

    def post_pr_comment(number, body, kind:, model_signature: nil)
      marker = marker_for(kind)
      signed_body = human_body(body, marker: marker, model_signature: model_signature)
      gh("pr", "comment", number.to_s, "--body", signed_body)
      marker
    end

    def workflow_run(id)
      gh_api("repos/#{repo_name}/actions/runs/#{Integer(id)}")
    end

    def successful_workflow_runs(workflow_id, limit:)
      gh_api("repos/#{repo_name}/actions/workflows/#{Integer(workflow_id)}/runs?status=success&per_page=#{limit}").fetch("workflow_runs", [])
    end

    def run_artifacts(id)
      gh_api("repos/#{repo_name}/actions/runs/#{Integer(id)}/artifacts?per_page=100").fetch("artifacts", [])
    end

    def artifact_url(run_id, artifact_id)
      "https://github.com/#{repo_name}/actions/runs/#{run_id}/artifacts/#{artifact_id}"
    end

    # Returns the new issue's number.
    def create_issue(title, body, kind:, model_signature: nil, milestone: nil)
      args = ["issue", "create", "--title", title, "--body", human_body(body, marker: marker_for(kind), model_signature: model_signature)]
      args += ["--milestone", milestone] if milestone
      url = gh(*args)
      Integer(url[%r{/issues/(\d+)}, 1])
    end

    # Shows the part under its parent on GitHub.
    def add_sub_issue(parent, child)
      id = gh_api("repos/#{repo_name}/issues/#{child}").fetch("id")
      gh("api", "--method", "POST", "repos/#{repo_name}/issues/#{parent}/sub_issues", "-F", "sub_issue_id=#{id}")
    end

    def open_issue_titled(title)
      issues = gh_json("issue", "list", "--state", "open", "--search", "#{title} in:title", "--json", "number,title", "--limit", "20")
      issues.find { |issue| issue["title"].strip == title.strip }
    end

    def close_issue(number, comment: nil, model_signature: nil)
      post_issue_comment(number, comment, kind: "completion", model_signature: model_signature) if comment && !comment.strip.empty?
      gh("issue", "close", number.to_s)
    end

    def sync_issue_state_label(number, label:, managed_labels:, color:, description:)
      current = gh_api_paginated("repos/#{repo_name}/issues/#{number}/labels?per_page=100").map { |item| item.fetch("name") }
      stale = (current & managed_labels) - [label]
      unless label.nil? || current.include?(label)
        available = gh_api_paginated("repos/#{repo_name}/labels?per_page=100").map { |item| item.fetch("name") }
        gh("label", "create", label, "--repo", repo_name, "--color", color, "--description", description) unless available.include?(label)
        gh("api", "--method", "POST", "repos/#{repo_name}/issues/#{number}/labels", "-f", "labels[]=#{label}")
      end
      stale.each do |name|
        encoded = URI.encode_www_form_component(name).gsub("+", "%20")
        gh("api", "--method", "DELETE", "repos/#{repo_name}/issues/#{number}/labels/#{encoded}")
      end
    end

    def add_issue_label(number, label, color:, description:)
      current = gh_api_paginated("repos/#{repo_name}/issues/#{number}/labels?per_page=100").map { |item| item.fetch("name") }
      return if current.include?(label)

      available = gh_api_paginated("repos/#{repo_name}/labels?per_page=100").map { |item| item.fetch("name") }
      gh("label", "create", label, "--repo", repo_name, "--color", color, "--description", description) unless available.include?(label)
      gh("api", "--method", "POST", "repos/#{repo_name}/issues/#{number}/labels", "-f", "labels[]=#{label}")
    end

    def remove_issue_label(number, label)
      current = gh_api_paginated("repos/#{repo_name}/issues/#{number}/labels?per_page=100").map { |item| item.fetch("name") }
      return unless current.include?(label)

      encoded = URI.encode_www_form_component(label).gsub("+", "%20")
      gh("api", "--method", "DELETE", "repos/#{repo_name}/issues/#{number}/labels/#{encoded}")
    end

    def close_pull_request(number, comment: nil)
      gh("pr", "close", number.to_s, *(comment ? ["--comment", comment] : []))
    end

    def reopen_pull_request(number)
      gh("pr", "reopen", number.to_s)
    end

    # Deletes a branch on GitHub; a branch already gone is fine.
    def delete_branch(branch)
      encoded = branch.split("/").map { |part| URI.encode_www_form_component(part) }.join("/")
      gh("api", "--method", "DELETE", "repos/#{repo_name}/git/refs/heads/#{encoded}")
    rescue => e
      raise unless e.message.match?(/Reference does not exist|Not Found|422|404/)
    end

    # A maintainer can turn a PR back into a draft to suspend review.
    # Check the latest head and the filtered events immediately before ready.
    def ready_pull_request(number, expected_head:)
      owner, name = repo_name.split("/", 2)
      query = <<~GRAPHQL
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              state isDraft headRefOid
              timelineItems(last: 1, itemTypes: [CONVERT_TO_DRAFT_EVENT]) { nodes { __typename } }
            }
          }
        }
      GRAPHQL
      data = gh_json("api", "graphql", "-f", "owner=#{owner}", "-f", "name=#{name}", "-F", "number=#{number}", "-f", "query=#{query}")
      pr = data.dig("data", "repository", "pullRequest")
      return false unless pr && pr["state"] == "OPEN" && pr["isDraft"] && pr["headRefOid"] == expected_head
      return false unless pr.dig("timelineItems", "nodes") == []

      gh("pr", "ready", number.to_s)
      true
    end

    def merge_pull_request(number, method: "merge")
      gh("pr", "merge", number.to_s, "--#{method}")
    end

    # Merges the base branch into the PR head on GitHub; refused when the head
    # moved past expected_head or the merge conflicts.
    def update_pull_request_branch(number, expected_head:)
      gh("api", "--method", "PUT", "repos/#{repo_name}/pulls/#{number}/update-branch",
        "-f", "expected_head_sha=#{expected_head}")
    end

    def human_comments_after(number, marker:)
      comments = issue_comments(number)
      marker_comment = comments.find { |comment| comment.fetch("body", "").include?(marker.to_s) }
      return [] unless marker_comment

      comments.select do |comment|
        comment.fetch("id").to_i > marker_comment.fetch("id").to_i &&
          !ghwatch_comment?(comment.fetch("body", ""))
      end
    end

    def issue_signature(issue)
      digest(
        "state" => issue["state"],
        "updatedAt" => issue["updatedAt"],
        "body" => issue["body"],
        "comments" => normalized_comments(issue["comments"])
      )
    end

    # What triage judges an issue by. Unlike issue_signature it leaves out
    # updatedAt, which changes whenever ghwatch relabels the issue.
    def issue_content_signature(issue)
      digest(
        "state" => issue["state"],
        "title" => issue["title"],
        "body" => issue["body"],
        "comments" => normalized_comments(issue["comments"])
      )
    end

    def review_signature(pr)
      return nil unless pr

      digest(
        "state" => pr["state"],
        "mergedAt" => pr["mergedAt"],
        "headRefOid" => pr["headRefOid"],
        "reviewDecision" => pr["reviewDecision"],
        "reviews" => Array(pr["reviews"]).map { |review| review.slice("state", "submittedAt", "body") },
        "comments" => normalized_comments(pr["comments"]),
        "inlineComments" => Array(pr["inlineComments"]).map { |comment| comment.slice("id", "updated_at", "body") }
      )
    end

    def pr_signature(pr)
      return nil unless pr

      digest(
        "state" => pr["state"],
        "mergedAt" => pr["mergedAt"],
        "headRefOid" => pr["headRefOid"],
        "mergeable" => pr["mergeable"],
        "reviewDecision" => pr["reviewDecision"],
        "checks" => normalized_checks(pr["statusCheckRollup"]),
        "reviews" => Array(pr["reviews"]).map { |review| review.slice("state", "submittedAt", "body") },
        "comments" => normalized_comments(pr["comments"]),
        "inlineComments" => Array(pr["inlineComments"]).map { |comment| comment.slice("id", "updated_at", "body") }
      )
    end

    FAILED_CONCLUSIONS = %w[FAILURE TIMED_OUT CANCELLED ACTION_REQUIRED STARTUP_FAILURE ERROR].freeze

    # Names of the PR's checks that finished unsuccessfully. A job GitHub
    # cancelled before any runner took it (stalled_checks) is not among them:
    # nothing in the PR failed.
    def failed_checks(pr)
      Array(pr["statusCheckRollup"]).filter_map do |check|
        conclusion = (check["conclusion"] || check["state"]).to_s.upcase
        next unless FAILED_CONCLUSIONS.include?(conclusion)
        next if conclusion == "CANCELLED" && never_ran?(check)

        check["name"] || check["context"]
      end
    end

    # Names of the PR's Actions jobs that were cancelled without a runner
    # ever taking them: GitHub gives up on a job it cannot find a runner for
    # (macOS ones at busy hours) after about 15 minutes.
    def stalled_checks(pr)
      Array(pr["statusCheckRollup"]).filter_map do |check|
        check["name"] if check["conclusion"].to_s.upcase == "CANCELLED" && never_ran?(check)
      end
    end

    # Reruns the jobs of each workflow run with a stalled check.
    def rerun_stalled_checks(pr)
      runs = Array(pr["statusCheckRollup"]).filter_map do |check|
        check["detailsUrl"].to_s[%r{/actions/runs/(\d+)}, 1] if check["conclusion"].to_s.upcase == "CANCELLED" && never_ran?(check)
      end
      runs.uniq.each { |run| gh("run", "rerun", run, "--failed") }
    end

    # Starts a workflow (by its file name, which must have a
    # workflow_dispatch trigger) on a branch of this repository.
    def dispatch_workflow(workflow, ref:)
      gh("workflow", "run", workflow, "--ref", ref)
    end

    # The runs of a workflow started by workflow_dispatch on a commit.
    def dispatched_runs(workflow, head_sha:)
      gh_api("repos/#{repo_name}/actions/workflows/#{workflow}/runs?event=workflow_dispatch&head_sha=#{head_sha}&per_page=20")
        .fetch("workflow_runs", []).map { |run| run.slice("id", "status", "conclusion", "created_at", "run_attempt", "html_url") }
    end

    def workflow_jobs(id)
      jobs = []
      page = 1
      loop do
        batch = gh_api("repos/#{repo_name}/actions/runs/#{Integer(id)}/jobs?filter=latest&per_page=100&page=#{page}").fetch("jobs")
        jobs.concat(batch.map { |job| job.slice("id", "name", "status", "conclusion", "html_url") })
        break if batch.length < 100

        page += 1
      end
      jobs.sort_by { |job| job.fetch("id") }
    end

    def rerun_final_checks(id)
      gh("run", "rerun", Integer(id).to_s, "--failed")
    end

    # Whether the PR's head is a branch of this repository, where a workflow
    # can be started.
    def own_branch?(pr)
      pr.dig("headRepository", "nameWithOwner").then { |name| name.nil? || name == repo_name }
    end

    # Reruns the failed jobs of each workflow run with a failed check.
    def rerun_failed_checks(pr)
      runs = Array(pr["statusCheckRollup"]).filter_map do |check|
        conclusion = (check["conclusion"] || check["state"]).to_s.upcase
        check["detailsUrl"].to_s[%r{/actions/runs/(\d+)}, 1] if FAILED_CONCLUSIONS.include?(conclusion)
      end
      runs.uniq.each { |run| gh("run", "rerun", run, "--failed") }
    end

    def checks_pending?(pr)
      Array(pr["statusCheckRollup"]).any? { |check| check["status"].to_s.upcase != "COMPLETED" }
    end

    def checks_green?(pr)
      checks = Array(pr["statusCheckRollup"])
      return false if checks.empty?

      checks.all? do |check|
        status = check["status"].to_s.upcase
        conclusion = check["conclusion"].to_s.upcase
        status == "COMPLETED" && %w[SUCCESS SKIPPED NEUTRAL].include?(conclusion)
      end
    end

    def mergeable?(pr)
      pr["mergeable"].to_s.upcase == "MERGEABLE"
    end

    private

    # An Actions job that ended before any runner took it: no steps, no
    # runner. Asked once per job; a finished job does not change.
    def never_ran?(check)
      job = check["detailsUrl"].to_s[%r{/actions/runs/\d+/job/(\d+)}, 1] or return false
      @never_ran ||= {}
      return @never_ran[job] if @never_ran.key?(job)

      data = gh_api("repos/#{repo_name}/actions/jobs/#{job}")
      @never_ran[job] = Array(data["steps"]).empty? && data["runner_name"].to_s.empty?
    rescue => e
      warn "could not read job #{job}: #{e.message}" if $VERBOSE
      false
    end

    def gh(*args)
      result = @command.run("gh", *args, chdir: @project.root, timeout: 300)
      raise "gh #{args.join(" ")} failed: #{result.text.strip}" unless result.success?

      result.stdout
    end

    def gh_json(*args)
      JSON.parse(gh(*args))
    end

    def gh_api(path)
      JSON.parse(gh("api", path))
    end

    # Avoids `--slurp`, which older gh releases lack; `--jq '.[]'` emits one
    # compact JSON item per line across all pages.
    def gh_api_paginated(path)
      gh("api", "--paginate", "--jq", ".[]", path).each_line.reject { |line| line.strip.empty? }.map { |line| JSON.parse(line) }
    end

    def marker_for(kind)
      "#{MARKER_PREFIX}#{kind}:#{SecureRandom.uuid} -->"
    end

    def human_body(body, marker:, model_signature:)
      parts = [body.to_s.strip]
      parts << "— ghwatch / #{model_signature}" if model_signature
      parts << marker
      parts.reject(&:empty?).join("\n\n")
    end

    def ghwatch_comment?(body)
      body.include?(MARKER_PREFIX)
    end

    def normalized_comments(comments)
      Array(comments).map do |comment|
        {
          "id" => comment["id"],
          "author" => comment.dig("user", "login") || comment.dig("author", "login"),
          "createdAt" => comment["created_at"] || comment["createdAt"],
          "updatedAt" => comment["updated_at"] || comment["updatedAt"],
          "body" => comment["body"]
        }
      end
    end

    def normalized_checks(checks)
      Array(checks).map do |check|
        check.slice("name", "status", "conclusion", "workflowName")
      end
    end

    def digest(object)
      Digest::SHA256.hexdigest(JSON.generate(object))
    end
  end
end
