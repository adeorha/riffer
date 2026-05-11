# Workflows

Workflows are deterministic, sequential pipelines for multi-step tasks. Use a workflow when the order of operations should be explicit and repeatable, rather than left to an agent to decide at runtime.

Use an agent when the model should decide what to do next. Use a workflow when the application should decide the steps and the model, tools, or plain Ruby code should only perform individual parts.

## User-facing API Example

Define reusable steps by subclassing `Riffer::Workflow::Step`, then compose them in a `Riffer::Workflow`:

```ruby
class NormalizeLocation < Riffer::Workflow::Step
  input do
    required :location, String
  end

  output do
    required :city, String
    required :country, String
  end

  def call(context:, location:)
    city, country = location.split(",").map(&:strip)
    {city: city, country: country || "Unknown"}
  end
end

class FetchWeather < Riffer::Workflow::Step
  retry_on Riffer::TimeoutError, Riffer::ToolExecutionError,
    attempts: 3,
    wait: 0.25,
    backoff: :constant

  input do
    required :city, String
    required :country, String
  end

  output do
    required :forecast, String
  end

  def call(context:, city:, country:)
    response = WeatherTool.new.call_with_validation(context: context, city: city, country: country)
    raise Riffer::Error, response.error_message if response.error?

    {forecast: response.content}
  end
end

class SummarizeWeather < Riffer::Workflow::Step
  input do
    required :forecast, String
  end

  output do
    required :summary, String
  end

  def call(context:, forecast:)
    response = WeatherSummaryAgent.generate(forecast, context: context)
    propagate_tripwire(response.tripwire) if response.blocked?
    raise Riffer::Error, "Agent interrupted: #{response.interrupt_reason}" if response.interrupted?

    {summary: response.content}
  end
end

class WeatherWorkflow < Riffer::Workflow
  input do
    required :location, String
  end

  output do
    required :summary, String
  end

  step :normalize_location, NormalizeLocation
  step :fetch_weather, FetchWeather
  step :summarize_weather, SummarizeWeather
end

result = WeatherWorkflow.run(location: "Vancouver, Canada", context: {request_id: "abc-123"})

if result.success?
  puts result.output[:summary]
elsif result.tripwire?
  warn "Blocked: #{result.tripwire.reason}"
else
  warn "#{result.failed_step&.name}: #{result.error.message}"
end
```

`input` and `output` blocks use the same `Riffer::Params` DSL as tools and structured output. Validation failures are not silently ignored (unlike best-effort agent structured output): an invalid workflow input or step output stops execution and surfaces on the result.

## Workflow API

Create a workflow by subclassing `Riffer::Workflow`.

```ruby
class MyWorkflow < Riffer::Workflow
  input do
    required :topic, String
  end

  output do
    required :summary, String
  end

  step :research, ResearchStep
  step :summarize, SummarizeStep
end
```

### input

Defines the workflow input schema. The schema is validated before the first step runs.

```ruby
input do
  required :topic, String
  optional :max_length, Integer, default: 200
end
```

Workflow input cannot declare a parameter named `:context`. The `:context` key is reserved for the per-run context passed to `run`. Declaring it raises `Riffer::ArgumentError` at class load time.

### output

Defines the final workflow output schema. The workflow output is the output of the final step, validated against this schema.

```ruby
output do
  required :summary, String
end
```

The final step's declared output must satisfy the workflow output schema during preflight. A declared mismatch raises `Riffer::ArgumentError` before any step runs.

### step

Adds a step to the sequential pipeline.

```ruby
step :normalize_location, NormalizeLocation
step :fetch_weather, FetchWeather
```

The step name is the step's unique identifier within the workflow. Step names must be unique within a workflow. Step classes must inherit from `Riffer::Workflow::Step`.

### run

Runs the workflow in memory and returns a `Riffer::Workflow::Result`.

```ruby
result = WeatherWorkflow.run(location: "Vancouver, Canada")
result = WeatherWorkflow.run(location: "Vancouver, Canada", context: {request_id: "abc-123"})
```

Inputs are passed as keyword arguments. `context:` is a reserved keyword that is forwarded to every step and is not part of the validated workflow input.

## Step API

Create a step by subclassing `Riffer::Workflow::Step`.

```ruby
class MyStep < Riffer::Workflow::Step
  input do
    required :topic, String
  end

  output do
    required :summary, String
  end

  def call(context:, topic:)
    {summary: "Summary for #{topic}"}
  end
end
```

### input

Defines the hash shape this step expects. The first step receives the workflow input. Every later step receives the previous step's output (step outputs replace, not merge).

Step input is validated at runtime by the workflow runner immediately before the step's `call` method is invoked. If the actual input value does not satisfy the step's input schema, the workflow stops before calling the step and returns a failed `Riffer::Workflow::Result`.

`input` is required. Use `input {}` to declare an intentionally empty schema. Schemas are never inferred from `call`'s signature. A step with empty input still receives `context:` in `call`.

### output

Defines the hash shape this step returns. Step output is validated before the next step runs.

`output` is required. Use `output {}` to declare an intentionally empty schema.

### call

Implements the step. It receives validated step input as keyword arguments plus `context:`.

```ruby
def call(context:, city:)
  {city: city.strip}
end
```

`call` must return a value that satisfies the step's `output` schema. Wrong type, missing keys, or wrong types all fail output validation and stop the workflow. Output validation drops keys that are not declared in the schema.

A step can call agents, tools, or plain Ruby code inside `call`. See [Agents and Tools](#agents-and-tools) for examples.

### retry_on

Configures retry behavior for exceptions raised by `call`.

```ruby
class FetchWeather < Riffer::Workflow::Step
  retry_on Riffer::TimeoutError, Riffer::ToolExecutionError,
    attempts: 3,
    wait: 0.25,
    backoff: :constant
end
```

Multiple exception classes can be passed. A retry is attempted when the raised exception `is_a?` any configured class. This means subclasses also match.

`attempts:` is the total number of attempts, including the first call. `wait:` is the delay in seconds between failed attempts. `backoff:` accepts a retry strategy. The MVP supports only `:constant`; other values raise `Riffer::ArgumentError`.

Retry only applies to exceptions raised while executing `call`. Input validation failures, invalid return values, output validation failures, and final workflow output validation failures are not retried.

### propagate_tripwire

Stops the workflow by forwarding an existing `Riffer::Guardrails::Tripwire` from a blocked agent response.

```ruby
def call(context:, forecast:)
  response = WeatherSummaryAgent.generate(forecast, context: context)
  propagate_tripwire(response.tripwire) if response.blocked?

  {summary: response.content}
end
```

`propagate_tripwire` does not return. It halts the step's execution immediately, like `raise`. Code after the call is unreachable.

The helper accepts only an existing `Riffer::Guardrails::Tripwire` object; it is intended for forwarding a guardrail block, not for application-level halts. To stop a workflow from your own application logic, raise an exception inside `call`. The runner converts it into a failed `Riffer::Workflow::StepResult` with status `:failure`.

The forwarded tripwire object is preserved on the step result and workflow result. The workflow result status is `:tripwire`, not `:failure`. Tripwires are not retried.

## Results

`Riffer::Workflow::Result` describes the whole run.

```ruby
result.status         # => :success, :failure, or :tripwire
result.success?       # => true or false
result.failure?       # => true or false
result.tripwire?      # => true or false
result.input          # => validated workflow input, or nil if input validation failed
result.output         # => final output when successful, nil otherwise
result.error          # => exception that stopped the workflow, nil unless failed
result.tripwire       # => tripwire that stopped the workflow, nil unless tripped
result.step_results   # => StepResult objects for attempted steps
result.failed_step    # => failed StepResult, nil unless a step failed
result.tripped_step   # => tripped StepResult, nil unless a step tripped
result.started_at     # => UTC Time when the workflow started
result.finished_at    # => UTC Time when the workflow finished
result.duration       # => elapsed runtime in seconds
result.to_h           # => serializable hash
```

`result.failed_step` is also nil for failures that happen before any step runs (workflow input validation) or after the last step (final workflow output validation). In those cases, inspect `result.error` directly.

`Riffer::Workflow::StepResult` describes one step.

```ruby
step_result.name        # => :fetch_weather, the unique step identifier within the workflow
step_result.step        # => FetchWeather
step_result.status      # => :success, :failure, or :tripwire
step_result.input       # => input passed to this step
step_result.output      # => output returned by this step, nil unless successful
step_result.error       # => exception for this step, nil unless failed
step_result.tripwire    # => tripwire for this step, nil unless tripped
step_result.attempts    # => number of call attempts made
step_result.started_at  # => UTC Time when the step started
step_result.finished_at # => UTC Time when the step finished
step_result.duration    # => elapsed runtime in seconds
step_result.success?    # => true or false
step_result.failure?    # => true or false
step_result.tripwire?   # => true or false
step_result.to_h        # => serializable hash
```

`status` is the source of truth. Predicate methods are derived from `status`, so `success?`, `failure?`, and `tripwire?` cannot drift out of sync.

A tripwire is distinct from a failure:

- `:failure` means validation failed or code raised an unexpected runtime error.
- `:tripwire` means a guardrail or policy intentionally stopped execution.

This is an intentional difference from systems that model a tripped step as a failed step with attached tripwire data. In Riffer's workflow API, a user should not need to inspect a failed step to discover that it was actually blocked by policy. The step and workflow both use `status == :tripwire`, with `failure? == false`, `error == nil`, and `tripwire` populated.

`started_at` and `finished_at` are UTC `Time` values. `to_h` serializes them as ISO8601 UTC strings.

Durations are measured in seconds as `Float` values using a monotonic clock, not by subtracting wall-clock timestamps. Workflow duration covers the full run, including validation, attempted steps, retries, and retry waits. Step duration covers that step's validation, call attempts, retry waits, and output validation.

The `tripwire` and `error` objects on the result are the same Ruby references that originated upstream (e.g. the same `Riffer::Guardrails::Tripwire` returned by a blocked agent response). The objects are not copied or cloned. Their attributes are read-only `attr_reader`s, but any mutable internals (like `metadata` hashes) are shared.

## Agents and Tools

Workflows do not introduce a separate integration layer for agents or tools. Steps call existing Riffer primitives directly.

```ruby
class SummarizeWeather < Riffer::Workflow::Step
  input do
    required :forecast, String
  end

  output do
    required :summary, String
  end

  def call(context:, forecast:)
    response = WeatherSummaryAgent.generate(forecast, context: context)
    propagate_tripwire(response.tripwire) if response.blocked?
    raise Riffer::Error, "Agent interrupted: #{response.interrupt_reason}" if response.interrupted?

    {summary: response.content}
  end
end
```

When a step propagates an agent tripwire, the workflow preserves the original `Riffer::Guardrails::Tripwire`:

```ruby
result = WeatherWorkflow.run(location: "Vancouver, Canada")

if result.tripwire?
  result.tripwire           # same tripwire object from the blocked agent response
  result.tripwire.reason
  result.tripped_step.name
end
```

Tools can be used through their existing validated execution API:

```ruby
class FetchWeather < Riffer::Workflow::Step
  input do
    required :city, String
    required :country, String
  end

  output do
    required :forecast, String
  end

  def call(context:, city:, country:)
    response = WeatherTool.new.call_with_validation(context: context, city: city, country: country)
    raise Riffer::Error, response.error_message if response.error?

    {forecast: response.content}
  end
end
```

## Error Handling

Workflows stop at the first terminal outcome. A workflow can complete successfully, fail, or trip.

Ordinary runtime failures are captured in the result instead of being raised to the caller.

Captured failures include:

- Workflow input validation failures.
- Step input validation failures.
- Exceptions raised by a step after retry attempts are exhausted.
- Step return values that fail the step's `output` schema validation.
- Final workflow output validation failures.

Captured tripwires include:

- A step calling `propagate_tripwire(response.tripwire)` with a `Riffer::Guardrails::Tripwire` from a blocked agent response.

Configuration errors still raise because they indicate invalid code, not a failed run. Examples include duplicate step names, step classes that do not inherit from `Riffer::Workflow::Step`, running a workflow with no steps, declared schema mismatches between adjacent steps, a final step's declared output not satisfying the workflow's declared output, and declaring `:context` as a workflow input parameter.

Step-to-step compatibility is checked during preflight using subset matching: every required key in the downstream step's `input` must exist as a key in the upstream step's `output` with a compatible type. Extra upstream output keys are allowed and are dropped before passing data to the next step. Optional downstream input keys are allowed even if not present in upstream output. A failed match raises `Riffer::ArgumentError` before executing any steps.

Failed workflow input validation produces a `Riffer::Workflow::Result` with an empty `result.step_results` array, `result.failed_step == nil`, and `result.input == nil`. Inspect `result.error` for the validation message. The raw invalid input is not exposed.

Failed step input validation, step exceptions, and step output validation produce a failed `Riffer::Workflow::StepResult` for that step, accessible as `result.failed_step`. Steps after the failed step do not run.

A tripped step produces a tripped `Riffer::Workflow::StepResult` for that step and a `Riffer::Workflow::Result` with `status == :tripwire`. The workflow is not considered failed in this case: `failure?` is false, `error` is nil, and `tripwire?` is true.

`result.step_results` contains only steps that were attempted. If a workflow stops at step 2, the workflow result includes step 1 and step 2 `StepResult` objects, but not later unrun steps.

## Constraints

The MVP is intentionally narrow:

- **Sequential execution.** Steps run one after another in declaration order. No parallelism, branching, conditional steps, looping, or fan-out/fan-in.
- **In-memory execution.** No persistence layer. A workflow run lives for the duration of the `run` call.
- **Single process.** No remote workers, queues, or distributed execution.
- **No suspend/resume.** A workflow run cannot be paused and resumed across processes.
- **No streaming.** `run` returns a single `Result`; intermediate progress is not exposed via callbacks or events.
- **No new runtime dependencies.** The implementation reuses `Riffer::Params`, `Riffer::Guardrails::Tripwire`, and the existing `Riffer::Error` hierarchy.

## Trade-offs Made and Why

- Subclass DSL over builder objects: workflows and steps use subclasses with class-level DSL methods instead of `Workflow.new.then(...)` style builders. This is less flexible for dynamic workflow construction, but it matches `Riffer::Agent` and `Riffer::Tool`, keeps examples Ruby-idiomatic, and lets Zeitwerk and RDoc discover public classes naturally.
- Keyword arguments over raw input hashes: `Step#call` receives validated input as keyword arguments plus `context:` instead of one raw `input` hash. This makes dynamic forwarding less generic, but gives step authors a cleaner method signature and matches `Riffer::Tool#call`.
- `input`/`output` over `params`: workflows and steps name their schemas `input` and `output` instead of reusing `params`. This adds a second schema DSL name, but makes the dataflow clearer because workflow data is moving between steps rather than being exposed as one callable tool argument list.
- Reuse `Riffer::Params` over adding a new schema library: workflow validation uses the existing params DSL instead of adding a Zod-like dependency or a workflow-only schema system. This limits expressiveness to what `Riffer::Params` supports today, but keeps the MVP dependency-free and consistent with tools and agent structured output.
- Tool-like validation behavior over agent structured-output behavior: workflow validation failures become explicit workflow failures instead of best-effort nil structured output. This is stricter, but workflow input and step output are deterministic program data, so invalid data should be visible and stop the run.
- Explicit `status` over deriving state from `error`: workflow and step results store `:success`, `:failure`, or `:tripwire` instead of treating `error.nil?` as the full state model. This is a little more state to maintain, but it cleanly represents tripwires as intentional policy stops rather than runtime failures.
- Separate `:tripwire` status over Mastra-style failed steps with tripwire data: a tripped step is not reported as failed. This diverges from Mastra's internal representation, but keeps Riffer's guardrail semantics clear: callers can check `tripwire?` directly instead of inspecting a failed step to discover it was policy-blocked.
- UTC timestamps plus monotonic duration over deriving duration from wall-clock timestamps: results expose human-readable UTC `started_at` and `finished_at`, while `duration` comes from a monotonic clock. This stores two notions of time, but avoids incorrect elapsed durations if the system clock changes during a run.
- Direct agent/tool calls over adapter wrappers: steps call agents and tools directly instead of supporting first-class agent-step or tool-step adapters in the MVP. This is more verbose for simple agent-only steps, but avoids designing wrapper APIs before the core step contract has real usage. The runner only requires steps with `input`, `output`, and `call`, so future agent-to-step adapters can generate regular step classes without changing the execution model.
- Explicit tripwire propagation over automatic agent-response inspection: a step calls `propagate_tripwire(response.tripwire)` when it wants to forward an agent guardrail block. This requires one line of step code, but avoids the workflow framework guessing how every agent response should be handled.
- Step-level retry over workflow-level retry: retries are configured on individual steps, not on the whole workflow. This requires more per-step configuration, but retry safety depends on the operation: fetching weather may be safe to retry while sending an email or charging a card may not be.
- Constant backoff only over full retry policies: the MVP supports `backoff: :constant` and reserves the option for future strategies. This provides fewer retry controls now, but keeps implementation small while preserving the public API shape for linear, exponential, or jittered backoff later.
- Stop-on-first-terminal-step over skipped-step tracking: workflows stop at the first failed or tripped step and `result.step_results` includes only attempted steps. This means unrun steps are not represented, but keeps sequential results compact and avoids inventing skipped-state semantics before branching exists.
- Subset matching for step-to-step schemas over strict equality: the downstream step's required input keys must exist in the upstream step's output with compatible types, but extra upstream keys are allowed (and dropped). This is more permissive than strict equality, but matches the way real pipelines evolve. For shapes that do not subset-match, a future `.map`-style transform between steps (mirroring Mastra's `.map()`) would let users reshape data without writing a passthrough step.
- Explicit step name over deriving from class: `step :normalize_location, NormalizeLocation` repeats information that could be auto-derived from the class identifier. This is slightly more verbose, but lets the same step class appear under different identifiers within one workflow (or across workflows), and keeps result naming stable when classes are renamed.
- Context shared by reference, not frozen or cloned: `context:` is forwarded to every step as the same object. This is faster and lets steps share large structures cheaply, but steps that mutate `context` will affect subsequent steps. Mutating `context` is undefined behavior and should be avoided.

## What I Would Build Next

- Additional retry strategies such as linear backoff, exponential backoff, and jitter.
- Per-step and per-workflow timeouts.
- Branching and conditional steps.
- A `.map`-style transform between steps for schemas that do not subset-match (matching Mastra's `.map()`).
- Workflow execution events for logging and observability.
- Creating workflow steps directly from agents.
- Converting workflows into agent-callable tools.
- Persistence and resumable workflow runs.

## Assumptions

- Step outputs replace the current data passed to the next step. The MVP does not merge each step output into a cumulative hash.
- Declared step compatibility is checked during `Workflow.run` preflight, before any step is called. Ruby does not have a static compile step here, so this is a runtime configuration check. Actual values are still validated as each step executes.
- A failed `Riffer::Tools::Response` does not automatically fail a workflow. The step decides whether to raise, return fallback data, or include the tool error in its output.
- A blocked `Riffer::Agent::Response` does not automatically trip a workflow. The step propagates it by calling `propagate_tripwire(response.tripwire)`, or handles it another way.
- An interrupted `Riffer::Agent::Response` does not automatically fail a workflow. The step decides whether to raise, return fallback data, or include the interruption in its output.
- Retry attempts are counted only around the step's `call` method. Validation before and after `call` is always attempted once.
- `started_at` and `finished_at` are for logs, auditability, and human-readable ordering. `duration` is for elapsed-time debugging and observability.

## Open Questions

- Should `propagate_tripwire` accept a plain string for application-level halts (constructing a workflow-owned `Riffer::Guardrails::Tripwire` with synthetic `guardrail` and `phase` values)? This would let users trip a workflow from their own logic without raising. The current MVP only forwards existing tripwires.
- Should `step Class` infer the step name from the class identifier (snake_case), with `step Class, as: :name` to override? This would remove the duplication in the common case but trade away the explicitness of always seeing the name at the step site.
- Should `context` be deep-frozen at workflow start to make read-only-by-convention enforceable? This would cost cycles for large contexts and may surprise callers who pass mutable structures intentionally; worth a benchmark before deciding.
- Should a future agent-step adapter use the agent identifier as the default step name, accept a `Riffer::Params` output schema for structured output, and expose an `on_finish` callback? This is intentionally left out of the MVP until direct step usage clarifies the API.

## Implementation Plan

The implementation is broken into phases. Each phase is independently shippable and testable. The plan mirrors the decisions documented above; if a behavior in code diverges from the doc, the doc wins (or the doc gets updated alongside the code).

### Phase 1: Core classes and schema

1. Add `Riffer::Workflow` (subclass-DSL base class).
2. Add `Riffer::Workflow::Step` (subclass-DSL base class).
3. Add `Riffer::Workflow::Result`:
   - `#status` reader returning `:success`, `:failure`, or `:tripwire`.
   - Predicates `#success?`, `#failure?`, `#tripwire?` derived from `#status` (so they cannot drift out of sync).
   - `attr_reader`s for `input`, `output`, `error`, `tripwire`, `step_results`, `failed_step`, `tripped_step`, `started_at`, `finished_at`, `duration`.
   - `#to_h` serializes `Time` as ISO8601 UTC strings; tripwires via their existing `#to_h`; errors via `class.name` + `message` + `backtrace.first(5)`.
4. Add `Riffer::Workflow::StepResult`:
   - Same `#status`/predicates/`#to_h` shape as `Result`.
   - `attr_reader`s for `name`, `step`, `input`, `output`, `error`, `tripwire`, `attempts`, `started_at`, `finished_at`, `duration`.
5. Wire up `input` and `output` DSL on both `Workflow` and `Step` to instantiate `Riffer::Params` from the block. Both blocks are required on every step.
6. Reject `:context` as a workflow input parameter at class load time, raising `Riffer::ArgumentError`.

### Phase 2: Step lifecycle and retry

1. Implement `Step.retry_on(*error_classes, attempts:, wait: 0, backoff: :constant)` with validation:
   - At least one error class.
   - `attempts` must be a positive integer.
   - `wait` must be a non-negative numeric.
   - `backoff` must be `:constant`; other values raise `Riffer::ArgumentError`.
2. Implement the step-level `propagate_tripwire(tripwire)` helper:
   - Accepts only `Riffer::Guardrails::Tripwire`; other inputs raise `Riffer::ArgumentError`.
   - Halts execution via `throw` (mirroring `Agent#interrupt!`).
   - The thrown value carries the tripwire to the runner.
3. Implement default `Step#call` that raises `NotImplementedError`.

### Phase 3: Workflow orchestration

1. Implement class-level `Workflow.run(context: nil, **input)` as a thin delegator to a new `Riffer::Workflow::Executor`. The `Executor` lives for one run and owns per-run state (step results, timing, current data); the `Workflow` class itself stays a stateless declaration of steps and schemas.
2. Implement `Workflow.preflight!`: walk declared steps in order and verify subset-match between each step's `output` and the next step's `input`. Verify the final step's `output` satisfies the workflow `output`. Raise `Riffer::ArgumentError` on mismatch.
3. `Executor#call` runs preflight first (configuration errors raise; not captured), then validates workflow input via `Riffer::Params`. On failure, return a failed `Result` with empty `step_results` and `input == nil`.
4. For each step, in declaration order, the `Executor`:
   1. Validates step input against the step's `input` schema. On failure, builds a failed `StepResult` and stops.
   2. Applies retry policy around `call`. Each attempt:
      - Catches only the `retry_on` error classes.
      - Sleeps `wait` between attempts (constant backoff only).
      - Catches the `propagate_tripwire` `throw` at the step boundary and short-circuits to a tripped `StepResult`.
   3. Validates the return value against the step's `output` schema. Converts non-Hash returns into a clear validation error rather than letting `Riffer::Params` raise `TypeError`. Drops output keys not in the schema. On failure, builds a failed `StepResult` and stops.
   4. Appends the successful `StepResult` to the result.
5. Validates the final step's output against the workflow `output` schema. On failure, returns a failed `Result` (no `failed_step`).
6. Captures `started_at`/`finished_at` as UTC `Time`. Captures duration via `Process.clock_gettime(Process::CLOCK_MONOTONIC)`.

### Phase 4: Tests

Tests mirror the `lib/riffer/workflow*` file layout under `test/riffer/`. Each file is scoped to one component, so failures point at the right place to look.

#### `test/riffer/workflow_test.rb` — Workflow class (DSL + preflight)

- `input` / `output` DSL store schemas; return `nil` when not declared.
- `step` DSL appends in declaration order; rejects non-Step classes; rejects duplicate names; coerces String names to Symbols.
- `:context` rejected as a workflow input parameter at class load (raises `Riffer::ArgumentError`).
- `Workflow.run` delegates to `Executor` and returns a `Result`.
- `Workflow.preflight!` raises `Riffer::ArgumentError` for: missing workflow input, missing workflow output, no steps, missing step input/output, adjacent schema mismatch (missing key, type mismatch), workflow output not satisfied by final step.
- `preflight!` allows extra upstream output keys (subset matching) and optional downstream input keys missing upstream.

#### `test/riffer/workflow/step_test.rb` — Step class (DSL + retry + tripwire)

- `input` / `output` DSL store schemas.
- Default `Step#call` raises `NotImplementedError`.
- `retry_on` stores a frozen policy with all four fields; `wait` defaults to 0.
- `retry_on` validation: rejects empty error-class list, non-`Exception` classes, zero/negative/non-Integer `attempts`, negative/non-Numeric `wait`, `backoff` other than `:constant`.
- `retry_policy` returns `DEFAULT_RETRY_POLICY` when `retry_on` not declared (one attempt, no error classes).
- `propagate_tripwire` throws to the `TRIPWIRE_THROW` tag with the tripwire payload.
- `propagate_tripwire` does not return — code after the call is unreachable.
- `propagate_tripwire` rejects non-Tripwire arguments.
- `propagate_tripwire`'s `throw` escapes a `rescue` block (so `retry_on` cannot swallow it).

#### `test/riffer/workflow/result_test.rb` — Result API

- Constructor rejects unknown status; accepts each valid status; defaults optional fields to `nil`/`[]`.
- Predicates `success?`, `failure?`, `tripwire?` derive from `status` (no drift).
- `to_h` serializes timestamps as ISO8601 UTC strings.
- `to_h` includes `status`, `output`, `input`, `duration`, `step_results`.
- `to_h` serializes errors as `class` + `message` + first 5 backtrace frames; handles errors with no backtrace.
- `to_h` serializes tripwire via its own `#to_h`.
- `to_h` serializes `failed_step` / `tripped_step` as their names only.

#### `test/riffer/workflow/step_result_test.rb` — StepResult API

- Same status/predicate/timestamp/error/tripwire shape as `Result`.
- Exposes `name`, `step`, `input`, `attempts`.
- `to_h` serializes `step` as the class name string.

#### `test/riffer/workflow/executor_test.rb` — Orchestration end-to-end (via `Workflow.run`)

- **Happy path:** sequential execution, data flows step-to-step, `context:` is forwarded to every step.
- **Workflow input validation failure:** empty `step_results`, `input == nil`, `failed_step == nil`.
- **Step input validation failure:** failed `StepResult`, downstream steps not run.
- **Step exception, no `retry_on`:** failed after one attempt.
- **Step exception, with `retry_on`:** succeeds on a later attempt with accurate `attempts` counter; exhausted retries become `:failure`; non-listed exceptions are not retried; `is_a?` matches subclasses.
- **Step output validation failure:** non-Hash returns, string keys, missing required keys, wrong types — all captured as `:failure`.
- **Output filtering:** keys not declared in the output schema are dropped.
- **Tripwire propagation:** tripped `StepResult`, workflow `:tripwire` status, original tripwire reference preserved (not copied), retry bypass even with `retry_on` configured.
- **Halted execution:** only attempted steps appear in `step_results`.
- **Result serialization:** `to_h` round-trip with ISO8601 timestamps.
- **Configuration errors raise (not captured):** no steps, adjacent schema mismatch.

Agent and tool usage inside steps is not separately tested here — workflows call `Riffer::Agent.generate` and `Riffer::Tool#call_with_validation` unchanged, and those primitives are already covered by `test/riffer/agent_test.rb` and `test/riffer/tool_test.rb`.

### Phase 5: Documentation integration

1. Confirm `docs/15_WORKFLOWS.md` follows the existing numbered-docs convention.
2. Add a link from the docs index/overview so the file is discoverable from the rest of the documentation.
3. Cross-link from `docs/03_AGENTS.md` and `docs/06_TOOLS.md` where workflow integration is relevant.
