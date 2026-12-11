# frozen_string_literal: true

module Ghwatch
  # Agent models that ran out of their quota, and until when. A model is not
  # run again before then: the role falls back to the next one, and when all
  # are out, the work waits until the first comes back. Kept in the state
  # database, when there is one, so a restart remembers.
  class ModelLimits
    PREFIX = "model_limit:"

    def initialize(state: nil, clock: -> { Time.now.to_i })
      @state = state
      @clock = clock
      @memory = {}
    end

    # Until when the model is out, or nil when it may run.
    def until(runner, model)
      at = read(key(runner, model)).to_i
      (at > @clock.call) ? at : nil
    end

    # said: the line of the CLI's output it was read from, kept to see later
    # why the model was left.
    def limit(runner, model, until_at, said: nil)
      write(key(runner, model), until_at.to_i)
      write("#{key(runner, model)}:said", said.to_s[0, 500]) if said
    end

    # The line the last limit was read from.
    def said(runner, model) = read("#{key(runner, model)}:said")

    private

    def key(runner, model) = "#{PREFIX}#{runner}:#{model}"

    def read(key) = @state ? @state.setting(key) : @memory[key]

    def write(key, value) = @state ? @state.set_setting(key, value) : (@memory[key] = value)
  end
end
