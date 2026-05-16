# frozen_string_literal: true
# rbs_inline: enabled

# Riffer::Workflow::Executor orchestrates a single workflow run.
#
# Lives only for the duration of one +.run+ call and owns the per-run state
# (current data, accumulated step results, timing) so that the Workflow class
# itself stays a stateless declaration. See +docs/15_WORKFLOWS.md+ Phase 3.
class Riffer::Workflow::Executor
  # [workflow_class] subclass of Riffer::Workflow whose .steps will be run.
  # [input] raw kwargs from .run; not yet validated.
  # [context] the per-run context kwarg; forwarded to every step.
  #
  #--
  #: (singleton(Riffer::Workflow), input: Hash[Symbol, untyped], context: Hash[Symbol, untyped]?) -> void
  def initialize(workflow_class, input:, context:)
    @workflow_class = workflow_class
    @raw_input = input
    @context = context
  end

  # Runs the workflow and returns a Riffer::Workflow::Result.
  # Configuration errors raised by preflight propagate; runtime failures
  # and tripwires are captured into the result.
  #
  #--
  #: () -> Riffer::Workflow::Result
  def call
    started_at = Time.now.utc
    monotonic_start = clock

    # Configuration errors raise here; they are not captured into a Result.
    @workflow_class.preflight!

    # On workflow input validation failure no step has run, so input is nil
    # and step_results is empty (per docs §"Error Handling").
    begin
      validated_input = @workflow_class.input.validate(@raw_input)
    rescue Riffer::ValidationError => e
      return build_result(
        status: :failure, error: e, input: nil, step_results: [],
        started_at: started_at, monotonic_start: monotonic_start
      )
    end

    step_results = []
    current_data = validated_input

    @workflow_class.steps.each do |step_def|
      step_result = execute_step(step_def, current_data)
      step_results << step_result

      if step_result.failure?
        return build_result(
          status: :failure, error: step_result.error, input: validated_input,
          step_results: step_results, failed_step: step_result,
          started_at: started_at, monotonic_start: monotonic_start
        )
      elsif step_result.tripwire?
        return build_result(
          status: :tripwire, tripwire: step_result.tripwire, input: validated_input,
          step_results: step_results, tripped_step: step_result,
          started_at: started_at, monotonic_start: monotonic_start
        )
      end

      # Step outputs replace, not merge (per docs §Assumptions).
      current_data = step_result.output
    end

    # No runtime workflow-output validation needed here: preflight already
    # enforces that the final step's declared output satisfies the workflow
    # output schema (see Workflow.check_subset_match!), and the step's own
    # output validation has already accepted current_data against that same
    # declared schema. Any future schema feature that can pass step output
    # validation yet still fail workflow output validation (e.g. value-level
    # enums on workflow output but not the step) would need a runtime check
    # to be reintroduced.
    final_output = filter_to_declared_keys(current_data, @workflow_class.output)

    build_result(
      status: :success, output: final_output, input: validated_input,
      step_results: step_results,
      started_at: started_at, monotonic_start: monotonic_start
    )
  end

  private

  # Executes one step's full lifecycle and returns a StepResult.
  # Owns its own timing so step durations are independent of the workflow's.
  #--
  #: (Hash[Symbol, untyped], Hash[Symbol, untyped]) -> Riffer::Workflow::StepResult
  def execute_step(step_def, current_input)
    started_at = Time.now.utc
    monotonic_start = clock

    data = run_step_lifecycle(step_def, current_input)

    Riffer::Workflow::StepResult.new(
      started_at: started_at,
      finished_at: Time.now.utc,
      duration: clock - monotonic_start,
      **data
    )
  end

  # Returns the StepResult fields (minus timing) for one step.
  #--
  #: (Hash[Symbol, untyped], Hash[Symbol, untyped]) -> Hash[Symbol, untyped]
  def run_step_lifecycle(step_def, current_input)
    name = step_def[:name]
    step_class = step_def[:klass]

    # Input validation failure is not retried (per docs §retry_on). The raw
    # upstream value is not exposed on the StepResult; instead .input is {}
    # to mirror how workflow input validation failure exposes .input == nil.
    begin
      validated_input = step_class.input.validate(current_input)
    rescue Riffer::ValidationError => e
      return base_step_data(name, step_class, :failure, {}, 0, error: e)
    end

    # State is mutated in place so we can read partial state after a
    # propagate_tripwire throw escapes (multi-assignment wouldn't survive
    # the throw).
    state = {attempts: 0, output: nil, exception: nil}

    tripwire = catch(Riffer::Workflow::Step::TRIPWIRE_THROW) do
      execute_call_with_retry(step_class, validated_input, state)
      nil
    end

    if tripwire.is_a?(Riffer::Guardrails::Tripwire)
      return base_step_data(name, step_class, :tripwire, validated_input, state[:attempts], tripwire: tripwire)
    end

    if state[:exception]
      return base_step_data(name, step_class, :failure, validated_input, state[:attempts], error: state[:exception])
    end

    # Convert non-Hash returns into a clear error rather than letting
    # Riffer::Params raise TypeError (per docs §call).
    output = state[:output]
    unless output.is_a?(Hash)
      err = Riffer::ValidationError.new("step #{name.inspect} must return a Hash, got #{output.class}")
      return base_step_data(name, step_class, :failure, validated_input, state[:attempts], error: err)
    end

    begin
      filtered = filter_to_declared_keys(output, step_class.output)
      validated_output = step_class.output.validate(filtered)
      base_step_data(name, step_class, :success, validated_input, state[:attempts], output: validated_output)
    rescue Riffer::ValidationError => e
      base_step_data(name, step_class, :failure, validated_input, state[:attempts], error: e)
    end
  end

  # Retry-wrapped call into the step. Updates state in place so callers
  # can read partial state after a propagate_tripwire throw escapes.
  #
  # Only exceptions matching retry_on are retried; everything else is
  # captured immediately. SystemExit/Interrupt are not caught (rescue
  # StandardError, not Exception).
  #--
  #: (singleton(Riffer::Workflow::Step), Hash[Symbol, untyped], Hash[Symbol, untyped]) -> void
  def execute_call_with_retry(step_class, validated_input, state)
    policy = step_class.retry_policy

    loop do
      state[:attempts] += 1
      begin
        state[:output] = step_class.new.call(context: @context, **validated_input)
        return
      rescue => e
        retryable = policy[:error_classes].any? { |c| e.is_a?(c) }
        if retryable && state[:attempts] < policy[:attempts]
          sleep(policy[:wait]) if policy[:wait] > 0 # constant backoff (MVP)
          next
        end
        state[:exception] = e
        return
      end
    end
  end

  # Drops keys not declared in the schema before validation
  # (per docs §call: "extra keys are dropped").
  #--
  #: (Hash[Symbol, untyped], Riffer::Params) -> Hash[Symbol, untyped]
  def filter_to_declared_keys(hash, schema)
    declared = schema.parameters.map(&:name)
    hash.slice(*declared)
  end

  #: (Symbol, singleton(Riffer::Workflow::Step), Symbol, Hash[Symbol, untyped], Integer, **untyped) -> Hash[Symbol, untyped]
  def base_step_data(name, step_class, status, input, attempts, **extras)
    {name: name, step: step_class, status: status, input: input, attempts: attempts}.merge(extras)
  end

  # Wraps Result construction so timing fields are filled consistently.
  #--
  #: (status: Symbol, started_at: Time, monotonic_start: Float, **untyped) -> Riffer::Workflow::Result
  def build_result(status:, started_at:, monotonic_start:, **opts)
    Riffer::Workflow::Result.new(
      status: status,
      started_at: started_at,
      finished_at: Time.now.utc,
      duration: clock - monotonic_start,
      **opts
    )
  end

  # Monotonic clock — never goes backwards if system time changes mid-run
  # (per docs §Results: durations use monotonic, not wall-clock subtraction).
  #--
  #: () -> Float
  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
