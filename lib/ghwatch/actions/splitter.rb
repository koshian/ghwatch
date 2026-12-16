# frozen_string_literal: true

module Ghwatch
  module Actions
    # An issue is cut into parts by the role that will review them: each part
    # is what it would want to review as one PR. Before any work, the whole
    # issue is split; during the work (the worker or the reviewer found it
    # too large), the work under way keeps a part and the rest is split off.
    # The parts become issues under it and the plan a comment on it, where
    # people can edit them; ghwatch reads them from there.
    class Splitter < Base
      MAX_PARTS = 8
      # In depends_on, the part the issue's own work keeps.
      KEPT = 0

      def initialize(worktrees: nil, **kwargs)
        super(**kwargs)
        @worktrees = worktrees
      end

      def run(task)
        issue = @github.issue(task.issue_number)
        if !during_work?(task) && Github.split_part?(issue)
          return decline(task, "Start this part as one PR.")
        end
        if during_work?(task) && task.metadata["split_reason"].to_s.strip.empty?
          return decline(task, "No reason for splitting the work was given.")
        end

        issue = with_split_plan(issue)
        if Github.split_part?(issue) && !issue["splitPlan"]
          return decline(task, "The parent plan could not be checked.")
        end
        issue = issue.merge("relatedIssues" => related_issues(issue))
        # An existing child can start as soon as the retained PR merges.
        # Narrowing that PR again could move its prerequisite to a new part.
        if (child = dependent_child(issue))
          return decline(task, "Keep the work that open child ##{child["number"]} depends on in this PR.")
        end
        pull_request = (during_work?(task) && task.pr_number) ? @github.pull_request(task.pr_number) : nil
        context = @context_builder.splitter(task: task, issue: issue, estimate: @state.estimate(task.issue_number),
          pull_request: pull_request, categories: category_list)
        # The splitter reads the code; it changes nothing.
        cwd = (task.worktree && File.directory?(task.worktree)) ? task.worktree : @project.root
        outcome = @roles.run("splitter", context: context, cwd: cwd, task: task)
        remember_outcome(task, outcome)
        return retry_failed_role(task, outcome, "splitter") unless outcome.success?

        task.clear_retry
        data = outcome.data
        if retry_unreachable_host?(task, data)
          decide(task, "splitter", "failed")
          return @state.save_task(task)
        end

        case data["status"]
        when "split", "split_rest"
          if Array(data["parts"]).any? { |part| part.is_a?(Hash) && Estimates.size(part["size"]) == Estimates::SPLIT }
            return refuse(task, "each proposed child must be smaller than 13")
          end
          if (reason = reject_split(issue, data))
            return decline(task, reason)
          end
          during_work?(task) ? split_rest(task, issue, data, outcome) : split(task, issue, data, outcome)
        when "no_split" then keep_whole(task, data)
        when "waiting_for_human_input"
          question = data["question"].to_s.strip
          return refuse(task, "the splitter asked to wait without a question") if question.empty?

          wait_for_human(task, question, outcome, kind: "split-question")
          decide(task, "splitter", "waiting_for_human_input")
        else
          return refuse(task, "unknown splitter status #{data["status"].inspect}")
        end
        @state.save_task(task)
      end

      private

      def during_work?(task) = task.metadata.key?("split_resume")

      def existing_parts(issue)
        Github.split_plan_items(Github.split_plan(issue["comments"]))
      end

      def dependent_child(issue)
        children = existing_parts(issue)
        issue.fetch("relatedIssues").find do |item|
          children.key?(item["number"]) && item["state"] != "closed" && Github.split_dependencies(item).include?(issue["number"])
        end
      end

      # The parent's checklist gives numbers, but only the issue bodies
      # say what each sibling already owns.
      def related_issues(issue)
        plan = issue["splitPlan"]
        numbers = existing_parts(issue).keys
        if plan
          numbers << plan["parent"]
          numbers.concat(Github.split_plan_parts({"body" => plan["plan"]}))
        end
        (numbers.uniq - [issue["number"]]).map { |number| @github.issue_scope(number) }
      end

      def reject_split(issue, data)
        related = issue.fetch("relatedIssues")
        if related.any?
          return "No unforeseen work was identified." if data["discovery"].to_s.strip.empty?

          checked = data["scope_check"].to_s.scan(IssueReferences::MENTION).flatten.map(&:to_i)
          missing = related.map { |item| item["number"] } - checked
          return "Missing scope comparison for #{missing.join(", ")}." if missing.any?
        end

        titles = [issue, *related].map { |item| normalized_title(item["title"]) }
        Array(data["parts"]).each do |part|
          next unless part.is_a?(Hash)

          title = normalized_title(part["title"])
          return "A proposed part repeats an existing title: #{title}" if titles.include?(title)

          titles << title
        end
        nil
      end

      def normalized_title(title) = title.to_s.strip.downcase.gsub(/\s+/, " ")

      def decline(task, reason)
        task.clear_retry
        keep_whole(task, {"reason" => reason})
        @state.save_task(task)
      end

      def refuse(task, message)
        @log.warn("[#{task.id}] #{message}; splitting again later")
        task.last_error = message
        decide(task, "splitter", "failed")
        @state.save_task(task)
      end

      # One PR will do. Asked during the work, the answer is remembered so
      # the worker and the reviewer do not ask again.
      def keep_whole(task, data)
        number = task.issue_number
        estimate = @state.estimate(number)
        if estimate&.dig(:verdict) != "split" &&
            (estimate&.dig(:size) == Estimates::SPLIT || @state.assessment(number)&.dig(:size) == Estimates::SPLIT)
          size = Estimates.size(data["size"])
          reason = data["reason"].to_s.strip
          unless data["status"] == "no_split" && size && size < Estimates::SPLIT && !reason.empty?
            return refuse(task, "size 13 requires a split or an explicit smaller estimate with a reason")
          end

          Estimates.label_size(@github, number, size)
          @state.revise_split_estimate(number, size: size, basis: reason)
          @log.info("[#{task.id}] corrected size 13 to #{size}: #{reason}")
        end
        if during_work?(task)
          task.metadata["split_declined"] = data["reason"].to_s.strip
          @log.info("[#{task.id}] the splitter kept the issue whole: #{data["reason"]}")
        end
        finish(task)
        decide(task, "splitter", "no_split")
      end

      def split(task, issue, data, outcome)
        parts = parts_from(data, kept: false)
        return keep_whole(task, data) if parts.size < 2

        numbers = file_parts(task, issue, parts, outcome)
        post_plan_once(task, issue, parts, numbers, data, outcome)
        record_split(issue, parts, numbers)
        @log.info("[#{task.id}] split into #{numbers.map { |number| "##{number}" }.join(", ")}")
        finish(task)
        decide(task, "splitter", "split")
      end

      # The work under way keeps one part; the rest becomes issues. The worker
      # narrows its work to that part, unless the PR already does just that.
      def split_rest(task, issue, data, outcome)
        keep = data["keep"].to_s.strip
        return refuse(task, "the splitter split the work without saying what this issue keeps") if keep.empty?

        parts = parts_from(data, kept: true)
        return keep_whole(task, data) if parts.empty?

        numbers = file_parts(task, issue, parts, outcome)
        post_plan_once(task, issue, parts, numbers, data, outcome, keep: keep, pr: task.pr_number)
        record_split(issue, parts, numbers, keep: keep)
        rest = (existing_parts(issue).keys | numbers).map { |number| "##{number}" }.join(", ")
        @log.info("[#{task.id}] split the rest into #{rest}; this issue keeps: #{keep.lines.first.strip}")
        task.metadata.delete("split_declined")
        finish(task)
        if task.pr_number && data["pr_matches_keep"] == true
          decide(task, "splitter", "keep_pr")
        else
          task.metadata["rework_reason"] = "The issue was split during the work. This issue now keeps only this part:\n#{keep}\n" \
            "The rest is in #{rest}, which other tasks will do: leave it to them, and take out of the PR what belongs " \
            "to them. Then hand the PR to review as usual."
          decide(task, "splitter", "narrow")
        end
      end

      # What only a run that stopped halfway needs.
      def finish(task)
        %w[split_parts split_plan_posted split_reason].each { |key| task.metadata.delete(key) }
      end

      # Parts with a title and a body; dependencies only on earlier parts (and
      # on the kept work, during the work), so each is filed after what it
      # waits for.
      def parts_from(data, kept:)
        parts = Array(data["parts"]).select { |part| part.is_a?(Hash) && !part["title"].to_s.strip.empty? && !part["body"].to_s.strip.empty? }
        first = kept ? KEPT : 1
        parts.first(MAX_PARTS).each_with_index.map do |part, index|
          depends = Array(part["depends_on"]).filter_map { |value| Integer(value, exception: false) }.select { |value| value.between?(first, index) }
          {"title" => part["title"].strip, "body" => part["body"].strip, "size" => Estimates.size(part["size"]), "depends_on" => depends.uniq,
           "category" => part["category"]}
        end
      end

      # Each part is filed once: a run that failed halfway picks up where it
      # stopped.
      def file_parts(task, issue, parts, outcome)
        filed = task.metadata["split_parts"] ||= {}
        offset = existing_parts(issue).size
        numbers = []
        parts.each_with_index do |part, index|
          numbers << (filed[part["title"]] ||= file_part(task, issue, part, offset + index, offset + parts.size, numbers, outcome))
        end
        numbers
      end

      def file_part(task, issue, part, index, total, numbers, outcome)
        parent = issue["number"]
        depends = waits(part, numbers, parent)
        footer = if japanese?
          ["親 Issue: ##{parent} (#{index + 1}/#{total})", ("依存: #{depends.join(", ")}" unless depends.empty?)]
        else
          ["Parent: ##{parent} (part #{index + 1} of #{total})", ("Depends on: #{depends.join(", ")}" unless depends.empty?)]
        end
        number = @github.create_issue(part["title"], "#{part["body"]}\n\n#{footer.compact.join("\n")}",
          kind: Github::SPLIT_PART_KIND, model_signature: outcome.signature, milestone: issue.dig("milestone", "title"))
        @log.info("[#{task.id}] filed part #{index + 1} of #{total} as ##{number}: #{part["title"]}")
        best_effort(task, "link ##{number} under ##{parent}") { @github.add_sub_issue(parent, number) }
        best_effort(task, "label ##{number} with its size") { Estimates.label_size(@github, number, part["size"]) } if part["size"]
        @categories.apply(number, part["category"]) if @categories && part["category"]
        number
      end

      # A part that waits for the kept work waits for the parent: triage
      # starts it once the parent's own work is finished.
      def waits(part, numbers, parent)
        part["depends_on"].map { |position| "##{(position == KEPT) ? parent : numbers[position - 1]}" }
      end

      def post_plan_once(task, issue, parts, numbers, data, outcome, keep: nil, pr: nil)
        return if task.metadata["split_plan_posted"]

        post_plan(issue, parts, numbers, data, outcome, keep: keep, pr: pr)
        task.metadata["split_plan_posted"] = true
      end

      def post_plan(issue, parts, numbers, data, outcome, keep:, pr:)
        parent = issue["number"]
        items = parts.each_with_index.map do |part, index|
          after = waits(part, numbers, parent)
          notes = [("size #{part["size"]}" if part["size"]),
            (unless after.empty?
               japanese? ? "#{after.join(", ")} の後" : "after #{after.join(", ")}"
             end)].compact
          "- [ ] ##{numbers[index]}#{" (#{notes.join(", ")})" unless notes.empty?}"
        end
        items = existing_parts(issue).values + items
        work = if pr
          "PR ##{pr}"
        else
          (japanese? ? "今の作業" : "the work under way")
        end
        intro = if keep && japanese?
          "作業の途中で、この Issue を分けました。この Issue (#{work}) で行うのは次の範囲です:\n\n#{keep}\n\n" \
            "残りは次の #{items.size} 個の Issue で行います。それぞれの範囲と確認方法は各 Issue の本文にあります。" \
            "この計画も各 Issue も編集できます。ghwatch は作業やレビューのたびに、ここにある今の内容を読みます。" \
            "この Issue は、分けた Issue がすべて終わったら閉じます。"
        elsif keep
          "This issue was split during the work. This issue (#{work}) now does only this:\n\n#{keep}\n\n" \
            "The rest is in the #{items.size} issues below. Each issue describes its scope and checks. " \
            "This plan and the issues can be edited: ghwatch reads them as they are here for each piece of work and review. " \
            "This issue is closed once they are all done."
        elsif japanese?
          "この Issue を次の #{items.size} 個に分けました。それぞれの範囲と確認方法は各 Issue の本文にあります。" \
            "この計画も各 Issue も編集できます。ghwatch は作業やレビューのたびに、ここにある今の内容を読みます。" \
            "この Issue は、分けた Issue がすべて終わったら閉じます。"
        else
          "This issue is split into the #{items.size} issues below. Each issue describes its scope and checks. " \
            "This plan and the issues can be edited: ghwatch reads them as they are here for each piece of work and review. " \
            "This issue is closed once they are all done."
        end
        plan = data["plan"].to_s.strip
        body = [intro, items.join("\n"), plan, Github::FULL_PLAN].reject(&:empty?).join("\n\n")
        @github.post_issue_comment(parent, body, kind: Github::SPLIT_PLAN_KIND, model_signature: outcome.signature)
      end

      # The estimate is not judged against an actual size: the parts are.
      def record_split(issue, parts, numbers, keep: nil)
        number = issue["number"]
        previous = existing_parts(issue).keys.map { |part| "##{part}" }
        added = numbers.each_with_index.map { |part, index| "##{part} (#{parts[index]["size"] || "?"})" }
        list = (previous + added).join(", ")
        basis = keep ? "split during the work; kept: #{keep.lines.first.strip}; the rest: #{list}" : "split into #{list}"
        @state.complete_estimate(number, actual_size: nil, actual_basis: basis, verdict: "split")
        Estimates.label_verdict(@github, number, "split")
      rescue => e
        @log.warn("[issue-#{number}] could not record the split: #{e.message}")
      end

      def best_effort(task, what)
        yield
      rescue => e
        @log.warn("[#{task.id}] could not #{what}: #{e.message}")
      end

      def japanese? = @config.respond_to?(:human_language) && @config.human_language.to_s.start_with?("ja")
    end
  end
end
