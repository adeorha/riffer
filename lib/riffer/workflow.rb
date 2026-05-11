# frozen_string_literal: true
# rbs_inline: enabled

# Riffer::Workflow is the base class for sequential, deterministic pipelines.
#
# Subclass and use the class-level DSL methods +input+, +output+, and +step+
# to compose a workflow. Run with +.run+. See +docs/15_WORKFLOWS.md+.
#
#   class WeatherWorkflow < Riffer::Workflow
#     input  { required :location, String }
#     output { required :summary, String }
#
#     step :normalize_location, NormalizeLocation
#     step :fetch_weather,      FetchWeather
#     step :summarize_weather,  SummarizeWeather
#   end
#
#   result = WeatherWorkflow.run(location: "Vancouver, Canada")
#
class Riffer::Workflow
  # Reserved kwarg names on +.run+; cannot appear in workflow input.
  RESERVED_INPUT_KEYS = [:context].freeze #: Array[Symbol]

  # Defines or returns the workflow input schema.
  #
  # Raises Riffer::ArgumentError if the schema declares a reserved key.
  #
  #--
  #: () ?{ () -> void } -> Riffer::Params?
  def self.input(&block)
    return @input_schema if block.nil?
    schema = Riffer::Params.new
    schema.instance_eval(&block)
    reject_reserved_input_keys!(schema)
    @input_schema = schema
  end

  # Defines or returns the workflow output schema.
  #
  #--
  #: () ?{ () -> void } -> Riffer::Params?
  def self.output(&block)
    return @output_schema if block.nil?
    schema = Riffer::Params.new
    schema.instance_eval(&block)
    @output_schema = schema
  end

  # Adds a step to the sequential pipeline.
  #
  # Raises Riffer::ArgumentError on a non-Step class or duplicate name.
  #
  #--
  #: (Symbol, singleton(Riffer::Workflow::Step)) -> void
  def self.step(name, klass)
    name = name.to_sym
    unless klass.is_a?(Class) && klass < Riffer::Workflow::Step
      raise Riffer::ArgumentError,
        "step #{name.inspect} class must inherit from Riffer::Workflow::Step, got #{klass.inspect}"
    end
    if steps.any? { |s| s[:name] == name }
      raise Riffer::ArgumentError, "duplicate step name #{name.inspect}"
    end
    # explicit name (not derived from class) so the same Step can appear
    # under different identifiers in one workflow
    @steps = steps + [{name: name, klass: klass}]
  end

  # Returns declared steps in order; each entry is +{ name:, klass: }+.
  #
  #--
  #: () -> Array[Hash[Symbol, untyped]]
  def self.steps
    @steps ||= []
  end

  # Runs the workflow in memory and returns a Riffer::Workflow::Result.
  #
  # Inputs are passed as keyword arguments. +context:+ is reserved and
  # forwarded to every step; it is not part of the validated input.
  #
  #--
  #: (?context: Hash[Symbol, untyped]?, **untyped) -> Riffer::Workflow::Result
  def self.run(context: nil, **input)
    Riffer::Workflow::Executor.new(self, input: input, context: context).call
  end

  # Static configuration check. Raises Riffer::ArgumentError on misconfig.
  # Called by Executor before any step runs; configuration errors raise
  # rather than being captured (see docs/15_WORKFLOWS.md "Error Handling").
  #
  #--
  #: () -> void
  def self.preflight!
    raise Riffer::ArgumentError, "#{self} must declare input" if input.nil?
    raise Riffer::ArgumentError, "#{self} must declare output" if output.nil?
    raise Riffer::ArgumentError, "#{self} has no steps" if steps.empty?

    steps.each do |step_def|
      klass = step_def[:klass]
      raise Riffer::ArgumentError, "step #{step_def[:name].inspect} (#{klass}) must declare input" if klass.input.nil?
      raise Riffer::ArgumentError, "step #{step_def[:name].inspect} (#{klass}) must declare output" if klass.output.nil?
    end

    # Adjacent steps: downstream input must subset-match upstream output
    steps.each_cons(2) do |upstream, downstream|
      check_subset_match!(
        downstream[:klass].input, upstream[:klass].output,
        "step #{downstream[:name].inspect}", "step #{upstream[:name].inspect}"
      )
    end

    # Final step output must satisfy workflow output
    last = steps.last
    check_subset_match!(output, last[:klass].output, "workflow output", "step #{last[:name].inspect}")
  end

  #: (Riffer::Params) -> void
  def self.reject_reserved_input_keys!(schema)
    reserved = schema.parameters.map(&:name) & RESERVED_INPUT_KEYS
    return if reserved.empty?
    raise Riffer::ArgumentError,
      "workflow input cannot declare reserved keys: #{reserved.map(&:inspect).join(", ")}"
  end
  private_class_method :reject_reserved_input_keys!

  # Subset match: every required key in downstream must exist in upstream
  # with a matching top-level type. Extra upstream keys are allowed (dropped
  # at runtime). See docs/15_WORKFLOWS.md ("Error Handling", "Trade-offs").
  #
  #: (Riffer::Params, Riffer::Params, String, String) -> void
  def self.check_subset_match!(downstream, upstream, downstream_label, upstream_label)
    upstream_by_name = upstream.parameters.each_with_object({}) { |p, h| h[p.name] = p }

    downstream.parameters.each do |down|
      next unless down.required # optional downstream keys never block the match

      up = upstream_by_name[down.name]
      if up.nil?
        raise Riffer::ArgumentError,
          "#{downstream_label} requires #{down.name.inspect} but #{upstream_label} does not declare it"
      end

      unless up.type == down.type
        raise Riffer::ArgumentError,
          "#{downstream_label} expects #{down.name.inspect} as #{down.type}, " \
          "but #{upstream_label} declares it as #{up.type}"
      end
    end
  end
  private_class_method :check_subset_match!
end
