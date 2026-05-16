# frozen_string_literal: true

require "test_helper"

# End-to-end orchestration tests via Workflow.run. The Executor is exercised
# through its public entry point (Workflow.run) rather than directly, since
# that's how callers will use it.
describe Riffer::Workflow::Executor do
  describe "successful sequential execution" do
    it "runs steps in order and threads data step-to-step" do
      strip_step = Class.new(Riffer::Workflow::Step) do
        input { required :raw, String }
        output { required :clean, String }
        def call(context:, raw:)
          {clean: raw.strip}
        end
      end
      upcase_step = Class.new(Riffer::Workflow::Step) do
        input { required :clean, String }
        output { required :upper, String }
        def call(context:, clean:)
          {upper: clean.upcase}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :raw, String }
        output { required :upper, String }
        step :strip, strip_step
        step :upcase, upcase_step
      end

      result = wf.run(raw: "  hello  ")
      expect(result.success?).must_equal true
      expect(result.output).must_equal({upper: "HELLO"})
      expect(result.step_results.size).must_equal 2
      expect(result.step_results.map(&:name)).must_equal [:strip, :upcase]
      expect(result.step_results.first.output).must_equal({clean: "hello"})
      expect(result.duration).must_be :>, 0
    end

    it "passes context to every step" do
      seen = []
      ctx_step = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          seen << context
          {y: "#{x}-#{context[:tag]}"}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :one, ctx_step
        step :two, Class.new(Riffer::Workflow::Step) {
          input { required :y, String }
          output { required :y, String }
          def call(context:, y:)
            {y: y}
          end
        }
      end
      wf.run(x: "hi", context: {tag: "T1"})
      expect(seen.first).must_equal({tag: "T1"})
    end
  end

  describe "workflow input validation failure" do
    it "returns a failed Result with empty step_results, nil input, nil failed_step" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :only, step_klass
      end

      result = wf.run(x: 42) # not a String

      expect(result.failure?).must_equal true
      expect(result.input).must_be_nil
      expect(result.step_results).must_equal []
      expect(result.failed_step).must_be_nil
      expect(result.error).must_be_instance_of Riffer::ValidationError
    end
  end

  describe "step input validation failure" do
    it "captures into a failed StepResult and skips downstream steps" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        # bad: Integer, downstream needs String
        def call(context:, x:)
          {y: 123}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input { required :y, String }
        output { required :z, String }
        def call(context:, y:)
          {z: y}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :z, String }
        step :one, a
        step :two, b
      end

      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      # Failure surfaces as :one's output validation OR :two's input validation
      # depending on subset ordering — both prove the downstream isn't reached.
      expect(result.failed_step.name).must_equal :one
      expect(result.step_results.map(&:name)).must_equal [:one]
    end

    it "exposes step_result.input as {} when step input validation fails" do
      # Trigger step input validation failure via an optional downstream key
      # with a stricter type than the upstream provides. Preflight only checks
      # required keys, so this mismatch slips through to runtime.
      upstream = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output do
          required :y, String
          required :extra, String
        end
        def call(context:, x:)
          {y: x, extra: "abc"}
        end
      end
      downstream = Class.new(Riffer::Workflow::Step) do
        input do
          required :y, String
          optional :extra, Integer # type mismatch escapes preflight
        end
        output { required :z, String }
        def call(context:, y:, extra: nil)
          {z: y}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :z, String }
        step :up, upstream
        step :down, downstream
      end
      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.failed_step.name).must_equal :down
      expect(result.failed_step.input).must_equal({})
      expect(result.failed_step.attempts).must_equal 0
    end
  end

  describe "step exception with no retry_on" do
    it "fails after one attempt" do
      boom = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          raise "boom"
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :boom, boom
      end

      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.failed_step.attempts).must_equal 1
      expect(result.error.message).must_equal "boom"
    end
  end

  describe "step exception with retry_on" do
    it "succeeds on a later attempt and reports accurate attempts count" do
      attempts = 0
      flaky = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, attempts: 3, wait: 0
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          attempts += 1
          raise Riffer::TimeoutError, "boom" if attempts < 3
          {y: "ok"}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :flaky, flaky
      end

      result = wf.run(x: "hi")
      expect(result.success?).must_equal true
      expect(result.step_results.first.attempts).must_equal 3
    end

    it "captures as :failure when retries are exhausted" do
      always = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, attempts: 3, wait: 0
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          raise Riffer::TimeoutError, "always"
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :always, always
      end

      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.failed_step.attempts).must_equal 3
      expect(result.error).must_be_instance_of Riffer::TimeoutError
    end

    it "does not retry exceptions outside the retry_on list" do
      attempts = 0
      mixed = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, attempts: 3, wait: 0
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          attempts += 1
          raise StandardError, "not retryable"
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :mixed, mixed
      end

      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.failed_step.attempts).must_equal 1
    end

    it "retries Exception subclasses (is_a? matching)" do
      custom_timeout = Class.new(Riffer::TimeoutError)
      attempts = 0
      step_klass = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, attempts: 3, wait: 0
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          attempts += 1
          raise custom_timeout, "boom" if attempts < 2
          {y: "ok"}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :sub, step_klass
      end

      result = wf.run(x: "hi")
      expect(result.success?).must_equal true
      expect(result.step_results.first.attempts).must_equal 2
    end
  end

  describe "step output validation failures" do
    let(:wf_factory) do
      ->(step_klass) {
        Class.new(Riffer::Workflow) do
          input { required :x, String }
          output { required :y, String }
          step :only, step_klass
        end
      }
    end

    it "captures non-Hash returns with a clear message" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          "not a hash"
        end
      end
      result = wf_factory.call(step_klass).run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.error.message).must_match(/must return a Hash/)
    end

    it "captures string-keyed Hash returns (treated as missing required keys)" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {"y" => "value"}
        end
      end
      result = wf_factory.call(step_klass).run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.error).must_be_instance_of Riffer::ValidationError
    end

    it "captures missing required keys" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {}
        end
      end
      result = wf_factory.call(step_klass).run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.error.message).must_match(/y is required/)
    end

    it "captures wrong-type values" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: 123}
        end
      end
      result = wf_factory.call(step_klass).run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.error.message).must_match(/y must be a string/)
    end

    it "drops keys not declared in the output schema" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: "v", extra: "ignored"}
        end
      end
      result = wf_factory.call(step_klass).run(x: "hi")
      expect(result.success?).must_equal true
      expect(result.output.keys).must_equal [:y]
    end
  end

  describe "final workflow output schema mismatch" do
    it "is caught by preflight; there is no runtime branch for it" do
      # Workflow declares more than the final step provides. Preflight is the
      # only gate: subset matching guarantees that anything which passes step
      # output validation also satisfies the workflow output schema, so there
      # is no runtime workflow-output validation path to test.
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output do
          required :y, String
          required :z, String
        end
        step :only, step_klass
      end
      error = expect { wf.run(x: "hi") }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/workflow output requires :z but step :only does not declare it/)
    end
  end

  describe "tripwire propagation" do
    let(:guardrail_class) { Class.new(Riffer::Guardrail) }

    it "returns a tripped Result with status :tripwire and tripped_step" do
      gc = guardrail_class
      trip = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          tw = Riffer::Guardrails::Tripwire.new(reason: "PII", guardrail: gc, phase: :before)
          propagate_tripwire(tw)
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :trip, trip
      end

      result = wf.run(x: "hi")
      expect(result.tripwire?).must_equal true
      expect(result.failure?).must_equal false
      expect(result.error).must_be_nil
      expect(result.tripped_step.name).must_equal :trip
      expect(result.tripped_step.tripwire.reason).must_equal "PII"
      expect(result.tripwire.reason).must_equal "PII"
    end

    it "preserves the original tripwire reference (not a copy)" do
      gc = guardrail_class
      original = Riffer::Guardrails::Tripwire.new(reason: "PII", guardrail: gc, phase: :before)
      tw_holder = original
      trip = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          propagate_tripwire(tw_holder)
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :trip, trip
      end

      result = wf.run(x: "hi")
      expect(result.tripwire).must_be_same_as original
    end

    it "bypasses retry — tripwires are not retried even with retry_on configured" do
      gc = guardrail_class
      attempts = 0
      trip = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, attempts: 3, wait: 0
        input { required :x, String }
        output { required :y, String }
        define_method(:call) do |context:, x:|
          attempts += 1
          tw = Riffer::Guardrails::Tripwire.new(reason: "block", guardrail: gc, phase: :before)
          propagate_tripwire(tw)
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :trip, trip
      end

      result = wf.run(x: "hi")
      expect(result.tripwire?).must_equal true
      expect(result.tripped_step.attempts).must_equal 1
      expect(attempts).must_equal 1
    end
  end

  describe "halted execution" do
    it "step_results contains only attempted steps when the workflow stops early" do
      step1 = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      step2 = Class.new(Riffer::Workflow::Step) do
        input { required :y, String }
        output { required :z, String }
        def call(context:, y:)
          raise "stop here"
        end
      end
      step3 = Class.new(Riffer::Workflow::Step) do
        input { required :z, String }
        output { required :w, String }
        def call(context:, z:)
          {w: z}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :w, String }
        step :one, step1
        step :two, step2
        step :three, step3
      end

      result = wf.run(x: "hi")
      expect(result.failure?).must_equal true
      expect(result.step_results.map(&:name)).must_equal [:one, :two]
      expect(result.step_results.last.failure?).must_equal true
    end
  end

  describe "result serialization round-trip" do
    it "to_h returns a serializable Hash with all expected keys" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :only, step_klass
      end
      h = wf.run(x: "hi").to_h
      expect(h.keys).must_include :status
      expect(h.keys).must_include :step_results
      expect(h[:started_at]).must_match(/\A\d{4}-\d{2}-\d{2}T/)
      expect(h[:step_results].first[:name]).must_equal :only
    end
  end

  describe "configuration errors raise (not captured)" do
    it "raises when steps are not declared" do
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
      end
      expect { wf.run(x: "hi") }.must_raise(Riffer::ArgumentError)
    end

    it "raises on schema mismatch between adjacent steps" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input { required :z, String } # mismatch
        output { required :w, String }
        def call(context:, z:)
          {w: z}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :w, String }
        step :a, a
        step :b, b
      end
      expect { wf.run(x: "hi") }.must_raise(Riffer::ArgumentError)
    end
  end
end
