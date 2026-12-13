# frozen_string_literal: true

module Ghwatch
  # When an agent CLI that ran out of its quota says it can be used again,
  # read from its error text, as epoch seconds. nil when it does not say.
  #   Claude: "You've hit your 5-hour limit · resets 11am (Asia/Tokyo)"
  #           "... limit reached|1733889600"
  #   Codex:  "... or try again at 11:49 AM."  "try again in 2 days 3 hours"
  module QuotaReset
    MONTHS = %w[jan feb mar apr may jun jul aug sep oct nov dec].freeze
    CLOCK = /(\d{1,2})(?::(\d{2}))?\s*([ap]\.?m\.?)?/i
    AT = /(?:resets|try again at)\s+(?:(?:on\s+)?(#{MONTHS.join("|")})[a-z]*\.?\s+(\d{1,2}),?\s+(?:at\s+)?)?#{CLOCK}(?:\s*\(([^)]+)\))?/i
    IN = /try again in\s+((?:\d+\s*(?:days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b[\s,]*(?:and\s+)?)+)/i
    UNITS = {"d" => 86_400, "h" => 3600, "m" => 60, "s" => 1}.freeze
    # A CLI still refuses for a moment at the time it said, so a time of day
    # that passed this recently is that one, a little late, not tomorrow's.
    JUST_PASSED = 3600
    LATE = 300

    LINE = /limit|quota|tokens left/i
    # A warning that the limit is near, not that it was reached.
    WARNING = /\d\s*%|approach|nearing|almost|close to|running low/i

    module_function

    # The lines that say a limit was reached, last first: the output around
    # them is the agent's, and may say anything.
    def lines(text)
      text.to_s.lines.map(&:strip).grep(LINE).grep_v(WARNING).reverse
    end

    # When it is back and the line that said so, or nil.
    def said(text, now: Time.now)
      lines(text).each do |line|
        at = epoch(line) || after(line, now) || clock(line, now)
        return [at, line] if at && at > now.to_i
      end
      nil
    end

    def parse(text, now: Time.now) = said(text, now: now)&.first

    def epoch(text)
      text[/limit reached\|(\d{10})\b/, 1]&.to_i
    end

    def after(text, now)
      spans = text[IN, 1] or return nil
      seconds = spans.scan(/(\d+)\s*([a-z]+)/i).sum { |count, unit| count.to_i * UNITS.fetch(unit[0].downcase, 0) }
      seconds.positive? ? now.to_i + seconds : nil
    end

    def clock(text, now)
      match = AT.match(text) or return nil
      month, day, hour, minute, meridiem, zone = match.captures
      hour = hour.to_i
      return nil if hour > 23 || (meridiem && hour > 12)

      hour = hour % 12 + (meridiem.to_s.downcase.start_with?("p") ? 12 : 0) if meridiem
      offset = utc_offset(zone, now)
      local = now.getlocal(offset)
      year, mon, mday = month ? [local.year, MONTHS.index(month.downcase) + 1, day.to_i] : [local.year, local.month, local.day]
      at = Time.new(year, mon, mday, hour, minute.to_i, 0, offset)
      # A time of day without a date is the next one; a date without a year
      # that has passed is next year's.
      return now.to_i + LATE if !month && at <= now && at > now - JUST_PASSED
      at += 86_400 if !month && at <= now
      at = Time.new(year + 1, mon, mday, hour, minute.to_i, 0, offset) if month && at < now - 86_400
      at.to_i
    rescue ArgumentError
      nil
    end

    # The offset of a named zone (Asia/Tokyo), asked of the system's date
    # command so the zone database need not be loaded here; the local one
    # without a name or when that fails.
    def utc_offset(zone, now)
      return now.utc_offset if zone.nil? || zone.strip.empty?

      @offsets ||= {}
      @offsets[[zone, now.to_i / 86_400]] ||= begin
        out = IO.popen({"TZ" => zone.strip}, ["date", "-d", "@#{now.to_i}", "+%z"], err: File::NULL, &:read).to_s.strip
        out.match?(/\A[+-]\d{4}\z/) ? "#{out[0, 3]}:#{out[3, 2]}" : now.utc_offset
      rescue SystemCallError
        now.utc_offset
      end
    end
  end
end
