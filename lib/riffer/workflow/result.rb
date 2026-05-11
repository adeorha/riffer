# frozen_string_literal: true
# rbs_inline: enabled

# Riffer::Workflow::Result describes a complete workflow run.
#
# A run ends in one of three statuses: +:success+, +:failure+, or
# +:tripwire+. See +docs/15_WORKFLOWS.md+ ("Results", "Error Handling").
class Riffer::Workflow::Result
  STATUSES = [:success, :failure, :tripwire].freeze #: Array[Symbol]

  attr_reader :status        #: Symbol
  attr_reader :input         #: Hash[Symbol, untyped]?
  attr_reader :output        #: Hash[Symbol, untyped]?
  attr_reader :error         #: Exception?
  attr_reader :tripwire      #: Riffer::Guardrails::Tripwire?
  attr_reader :step_results  #: Array[Riffer::Workflow::StepResult]
  attr_reader :failed_step   #: Riffer::Workflow::StepResult?
  attr_reader :tripped_step  #: Riffer::Workflow::StepResult?
  attr_reader :started_at    #: Time
  attr_reader :finished_at   #: Time
  attr_reader :duration      #: Float

  # Creates a workflow result.
  #
  # Raises Riffer::ArgumentError if +status+ is not in +STATUSES+.
  #
  #--
  #: (status: Symbol, started_at: Time, finished_at: Time, duration: Float, ?input: Hash[Symbol, untyped]?, ?output: Hash[Symbol, untyped]?, ?error: Exception?, ?tripwire: Riffer::Guardrails::Tripwire?, ?step_results: Array[Riffer::Workflow::StepResult], ?failed_step: Riffer::Workflow::StepResult?, ?tripped_step: Riffer::Workflow::StepResult?) -> void
  def initialize(status:, started_at:, finished_at:, duration:,
    input: nil, output: nil, error: nil, tripwire: nil,
    step_results: [], failed_step: nil, tripped_step: nil)
    raise Riffer::ArgumentError, "invalid status #{status.inspect}" unless STATUSES.include?(status)
    @status = status
    @input = input
    @output = output
    @error = error
    @tripwire = tripwire
    @step_results = step_results
    @failed_step = failed_step
    @tripped_step = tripped_step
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

  # Serializes the result. Times are ISO8601 UTC strings; tripwires use
  # their own +#to_h+; errors include class, message, and the first 5
  # backtrace frames.
  #
  #--
  #: () -> Hash[Symbol, untyped]
  def to_h
    {
      status: status,
      input: input,
      output: output,
      error: error_to_h,
      tripwire: tripwire&.to_h,
      step_results: step_results.map(&:to_h),
      failed_step: failed_step&.name,
      tripped_step: tripped_step&.name,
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
