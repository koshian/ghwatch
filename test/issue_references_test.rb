# frozen_string_literal: true

require_relative "test_helper"

# A parent issue names its child issues in a task list, often after many
# other mentions; those are what it waits for, so they are always looked up.
class IssueReferencesTest < Minitest::Test
  def references(body)
    looked_up = []
    found = Ghwatch::IssueReferences.new(lookup: ->(number) { looked_up << number && {"number" => number} })
      .for({"number" => 1, "body" => body})
    [found.map { |item| item["number"] }, looked_up]
  end

  def test_task_list_items_are_looked_up_first
    body = "Background: #{(100..140).map { |n| "##{n}" }.join(" ")}\n\n- [x] #50 done\n- [ ] #51 open\n* [X] #52\n"
    numbers, looked_up = references(body)
    assert_equal [50, 51, 52], numbers.first(3)
    assert_equal Ghwatch::IssueReferences::MAX, numbers.size
    assert_equal numbers, looked_up
  end

  def test_other_mentions_keep_their_order_and_each_is_looked_up_once
    numbers, = references("After #5 and #3; see #5 again, not #1 itself.\n- [ ] #3")
    assert_equal [3, 5], numbers
  end

  def test_explicit_split_dependencies_take_priority_over_background_mentions
    body = "#{(200..229).map { |n| "##{n}" }.join(" ")}\nDepends on: #5, #6\n<!-- ghwatch:split-part:x -->"
    numbers, = references(body)
    assert_equal [5, 6], numbers.first(2)
    assert_equal Ghwatch::IssueReferences::MAX, numbers.size
  end

  def test_a_parent_issue_with_many_mentions_still_sees_its_last_child
    body = "#{(200..229).map { |n| "##{n}" }.join(" ")}\n\n## Tracking\n- [x] #262\n- [ ] #622\n- [ ] #623\n"
    numbers, = references(body)
    assert_includes numbers, 623
  end
end
