# frozen_string_literal: true
# rbs_inline: enabled

# Riffer::Workflow::StepResult describes a single step's outcome within a
# workflow run. See +docs/15_WORKFLOWS.md+ ("Results").
class Riffer::Workflow::StepResult
  STATUSES = [:success, :failure, :tripwire].freeze #: Array[Symbol]

  attr_reader :name        #: Symbol
  attr_reader :step        #: singleton(Riffer::Workflow::Step)
  attr_reader :status      #: Symbol
  attr_reader :input       #: Hash[Symbol, untyped]
  attr_reader :output      #: Hash[Symbol, untyped]?
  attr_reader :error       #: Exception?
  attr_reader :tripwire    #: Riffer::Guardrails::Tripwire?
  attr_reader :attempts    #: Integer
  attr_reader :started_at  #: Time
  attr_reader :finished_at #: Time
  attr_reader :duration    #: Float

  # Creates a step result.
  #
  # Raises Riffer::ArgumentError if +status+ is not in +STATUSES+.
  #
  #--
  #: (name: Symbol, step: singleton(Riffer::Workflow::Step), status: Symbol, input: Hash[Symbol, untyped], attempts: Integer, started_at: Time, finished_at: Time, duration: Float, ?output: Hash[Symbol, untyped]?, ?error: Exception?, ?tripwire: Riffer::Guardrails::Tripwire?) -> void
  def initialize(name:, step:, status:, input:, attempts:,
    started_at:, finished_at:, duration:,
    output: nil, error: nil, tripwire: nil)
    raise Riffer::ArgumentError, "invalid status #{status.inspect}" unless STATUSES.include?(status)
    @name = name
    @step = step
    @status = status
    @input = input
    @output = output
    @error = error
    @tripwire = tripwire
    @attempts = attempts
    @started_at = started_at
    @finished_at = finished_at
    @duration = duration
  end

  # Predicates derive from #status so they cannot drift out of sync.

  #--
  #: () -> bool
  def success?
    status == :success
  end

  #--
  #: () -> bool
  def failure?
    status == :failure
  end

  #--
  #: () -> bool
  def tripwire?
    status == :tripwire
  end

  # Serializes the step result. Times are ISO8601 UTC strings; tripwires
  # use their own +#to_h+; errors include class, message, and the first
  # 5 backtrace frames.
  #
  #--
  #: () -> Hash[Symbol, untyped]
  def to_h
    {
      name: name,
      step: step.name,
      status: status,
      input: input,
      output: output,
      error: error_to_h,
      tripwire: tripwire&.to_h,
      attempts: attempts,
      started_at: started_at.utc.iso8601,
      finished_at: finished_at.utc.iso8601,
      duration: duration
    }
  end

  private

  def error_to_h # :nodoc:
    return nil unless error
    {
      class: error.class.name,
      message: error.message,
      backtrace: (error.backtrace || []).first(5)
    }
  end
end
