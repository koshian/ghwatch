# frozen_string_literal: true

module Ghwatch
  module Actions
    # An issue triage found worth splitting is cut into parts before any work,
    # by the role that will review them: each part is what it would want to
    # review as one PR. The parts become issues under it and the plan a
    # comment on it, where people can edit them; ghwatch reads them from there.
    class Splitter < Base
      MAX_PARTS = 8

      def initialize(worktrees: nil, **kwargs)
        super(**kwargs)
        @worktrees = worktrees
      end

      def run(task)
        issue = with_split_plan(@github.issue(task.issue_number))
        context = @context_builder.splitter(task: task, issue: issue, estimate: @state.estimate(task.issue_number))
        # The splitter reads the code as it is on the base branch; it changes nothing.
        cwd = (task.worktree && File.directory?(task.worktree)) ? task.worktree : @project.root
        outcome = @roles.run("splitter", context: context, cwd: cwd, task: task)
        remember_outcome(task, outcome)
        return retry_failed_role(task, outcome, "splitter") unless outcome.success?

        task.clear_retry
        data = outcome.data
        case data["status"]
        when "split" then split(task, issue, data, outcome)
        when "no_split" then decide(task, "splitter", "no_split")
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

      def refuse(task, message)
        @log.warn("[#{task.id}] #{message}; splitting again later")
        task.last_error = message
        decide(task, "splitter", "failed")
        @state.save_task(task)
      end

      # Each part is filed once: a run that failed halfway picks up where it
      # stopped.
      def split(task, issue, data, outcome)
        parts = parts_from(data)
        if parts.size < 2
          @log.info("[#{task.id}] the splitter returned #{parts.size} part(s); working on the issue as one")
          return decide(task, "splitter", "no_split")
        end

        filed = task.metadata["split_parts"] ||= {}
        numbers = []
        parts.each_with_index do |part, index|
          numbers << (filed[part["title"]] ||= file_part(task, issue, part, index, parts.size, numbers, outcome))
        end
        unless task.metadata["split_plan_posted"]
          post_plan(issue, parts, numbers, data, outcome)
          task.metadata["split_plan_posted"] = true
        end
        record_split(task.issue_number, parts, numbers)
        @log.info("[#{task.id}] split into #{numbers.map { |number| "##{number}" }.join(", ")}")
        decide(task, "splitter", "split")
      end

      # Parts with a title and a body; dependencies only on earlier parts, so
      # each is filed after what it waits for.
      def parts_from(data)
        parts = Array(data["parts"]).select { |part| part.is_a?(Hash) && !part["title"].to_s.strip.empty? && !part["body"].to_s.strip.empty? }
        parts.first(MAX_PARTS).each_with_index.map do |part, index|
          depends = Array(part["depends_on"]).filter_map { |value| Integer(value, exception: false) }.select { |value| value.between?(1, index) }
          {"title" => part["title"].strip, "body" => part["body"].strip, "size" => Estimates.size(part["size"]), "depends_on" => depends.uniq}
        end
      end

      def file_part(task, issue, part, index, total, numbers, outcome)
        parent = issue["number"]
        depends = part["depends_on"].map { |position| "##{numbers[position - 1]}" }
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
        number
      end

      def post_plan(issue, parts, numbers, data, outcome)
        items = parts.each_with_index.map do |part, index|
          after = part["depends_on"].map { |position| "##{numbers[position - 1]}" }
          notes = [("size #{part["size"]}" if part["size"]),
            (japanese? ? "#{after.join(", ")} の後" : "after #{after.join(", ")}" unless after.empty?)].compact
          "- [ ] ##{numbers[index]}#{" (#{notes.join(", ")})" unless notes.empty?}"
        end
        intro = if japanese?
          "この Issue を次の #{parts.size} 個に分けました。それぞれの範囲と確認方法は各 Issue の本文にあります。" \
            "この計画も各 Issue も編集できます。ghwatch は作業やレビューのたびに、ここにある今の内容を読みます。" \
            "この Issue は、分けた Issue がすべて終わったら閉じます。"
        else
          "This issue is split into the #{parts.size} issues below; each one's body says its scope and how it will be checked. " \
            "This plan and the issues can be edited: ghwatch reads them as they are here for each piece of work and review. " \
            "This issue is closed once they are all done."
        end
        plan = data["plan"].to_s.strip
        body = [intro, items.join("\n"), plan].reject(&:empty?).join("\n\n")
        @github.post_issue_comment(issue["number"], body, kind: Github::SPLIT_PLAN_KIND, model_signature: outcome.signature)
      end

      # The estimate is not judged against an actual size: the parts are.
      def record_split(number, parts, numbers)
        basis = "split into " + numbers.each_with_index.map { |part, index| "##{part} (#{parts[index]["size"] || "?"})" }.join(", ")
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
