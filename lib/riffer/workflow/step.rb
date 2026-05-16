# frozen_string_literal: true
# rbs_inline: enabled

# Riffer::Workflow::Step is the base class for individual workflow steps.
#
# Subclass and declare +input+ and +output+ schemas; implement +call+.
# Steps are composed into a sequential pipeline by Riffer::Workflow.
# See +docs/15_WORKFLOWS.md+.
#
#   class NormalizeLocation < Riffer::Workflow::Step
#     input  { required :location, String }
#     output { required :city, String; required :country, String }
#
#     def call(context:, location:)
#       city, country = location.split(",").map(&:strip)
#       {city: city, country: country || "Unknown"}
#     end
#   end
#
class Riffer::Workflow::Step
  # Throw tag the runner catches to detect propagated tripwires.
  # Using throw/catch (not raise/rescue) keeps tripwires from being
  # swallowed by retry_on. Mirrors Agent#interrupt!.
  TRIPWIRE_THROW = :riffer_workflow_tripwire #: Symbol

  # Default policy when retry_on isn't declared: one attempt, no retries.
  DEFAULT_RETRY_POLICY = {
    error_classes: [].freeze,
    attempts: 1,
    wait: 0.0,
    backoff: :constant
  }.freeze #: Hash[Symbol, untyped]

  # Defines or returns the step input schema.
  #
  #--
  #: () ?{ () -> void } -> Riffer::Params?
  def self.input(&block)
    return @input_schema if block.nil?
    schema = Riffer::Params.new
    schema.instance_eval(&block)
    @input_schema = schema
  end

  # Defines or returns the step output schema.
  #
  #--
  #: () ?{ () -> void } -> Riffer::Params?
  def self.output(&block)
    return @output_schema if block.nil?
    schema = Riffer::Params.new
    schema.instance_eval(&block)
    @output_schema = schema
  end

  # Configures retry behavior for exceptions raised by +#call+.
  # Only applies to exceptions; tripwires are not retried.
  #
  # Raises Riffer::ArgumentError on invalid configuration.
  #
  #--
  #: (*Class, attempts: Integer, ?wait: Numeric, ?backoff: Symbol) -> void
  def self.retry_on(*error_classes, attempts:, wait: 0, backoff: :constant)
    raise Riffer::ArgumentError, "retry_on requires at least one error class" if error_classes.empty?

    # The runner uses `rescue => e` (i.e. `rescue StandardError`), so anything
    # outside StandardError (Interrupt, SystemExit, etc.) cannot actually be
    # retried in practice — reject at declaration time so the policy and the
    # runtime behaviour stay aligned.
    unless error_classes.all? { |c| c.is_a?(Class) && c <= StandardError }
      raise Riffer::ArgumentError, "retry_on error classes must be StandardError subclasses"
    end

    unless attempts.is_a?(Integer) && attempts > 0
      raise Riffer::ArgumentError, "retry_on attempts must be a positive Integer, got #{attempts.inspect}"
    end

    unless wait.is_a?(Numeric) && wait >= 0
      raise Riffer::ArgumentError, "retry_on wait must be a non-negative Numeric, got #{wait.inspect}"
    end

    # MVP only supports :constant; reserve the option for linear/exponential/jitter later
    unless backoff == :constant
      raise Riffer::ArgumentError, "retry_on backoff must be :constant, got #{backoff.inspect}"
    end

    @retry_policy = {
      error_classes: error_classes.freeze,
      attempts: attempts,
      wait: wait.to_f,
      backoff: backoff
    }.freeze
  end

  # Returns the configured retry policy, or the default (one attempt, no retries).
  #
  #--
  #: () -> Hash[Symbol, untyped]
  def self.retry_policy
    @retry_policy || DEFAULT_RETRY_POLICY
  end

  # Implements the step. Receives validated input as keyword arguments
  # plus +context:+. Must return a value satisfying the output schema.
  #
  # Raises NotImplementedError if not implemented by subclass.
  #
  #--
  #: (context: Hash[Symbol, untyped]?, **untyped) -> Hash[Symbol, untyped]
  def call(context:, **kwargs)
    raise NotImplementedError, "#{self.class} must implement #call"
  end

  # Stops the workflow by forwarding an existing Riffer::Guardrails::Tripwire
  # from a blocked agent response. Does not return — execution halts here.
  #
  # Uses throw (not raise) so retry_on cannot swallow it.
  #
  # Raises Riffer::ArgumentError if the argument is not a Tripwire.
  #
  #--
  #: (Riffer::Guardrails::Tripwire) -> void
  def propagate_tripwire(tripwire)
    unless tripwire.is_a?(Riffer::Guardrails::Tripwire)
      raise Riffer::ArgumentError,
        "propagate_tripwire requires a Riffer::Guardrails::Tripwire, got #{tripwire.inspect}"
    end
    throw TRIPWIRE_THROW, tripwire
  end
end
