# frozen_string_literal: true

require "test_helper"

describe Riffer::Workflow::Step do
  describe ".input" do
    it "stores a Riffer::Params schema from the block" do
      klass = Class.new(Riffer::Workflow::Step) do
        input { required :foo, String }
      end
      expect(klass.input).must_be_instance_of Riffer::Params
      expect(klass.input.parameters.map(&:name)).must_equal [:foo]
    end

    it "returns nil when not declared" do
      expect(Class.new(Riffer::Workflow::Step).input).must_be_nil
    end
  end

  describe ".output" do
    it "stores a Riffer::Params schema from the block" do
      klass = Class.new(Riffer::Workflow::Step) do
        output { required :bar, String }
      end
      expect(klass.output).must_be_instance_of Riffer::Params
      expect(klass.output.parameters.map(&:name)).must_equal [:bar]
    end

    it "returns nil when not declared" do
      expect(Class.new(Riffer::Workflow::Step).output).must_be_nil
    end
  end

  describe "#call" do
    it "raises NotImplementedError when not overridden" do
      klass = Class.new(Riffer::Workflow::Step)
      error = expect { klass.new.call(context: nil) }.must_raise(NotImplementedError)
      expect(error.message).must_match(/must implement #call/)
    end
  end

  describe ".retry_on" do
    it "stores a frozen policy hash with all four fields" do
      klass = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::TimeoutError, Riffer::ToolExecutionError,
          attempts: 3, wait: 0.5, backoff: :constant
      end
      policy = klass.retry_policy
      expect(policy[:error_classes]).must_equal [Riffer::TimeoutError, Riffer::ToolExecutionError]
      expect(policy[:attempts]).must_equal 3
      expect(policy[:wait]).must_equal 0.5
      expect(policy[:backoff]).must_equal :constant
      expect(policy.frozen?).must_equal true
    end

    it "defaults wait to 0" do
      klass = Class.new(Riffer::Workflow::Step) do
        retry_on Riffer::Error, attempts: 2
      end
      expect(klass.retry_policy[:wait]).must_equal 0.0
    end

    it "rejects empty error class list" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on attempts: 3 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/at least one error class/)
    end

    it "rejects non-StandardError classes" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on String, attempts: 3 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/StandardError subclasses/)
    end

    it "rejects Exception ancestors that aren't StandardError descendants" do
      [Exception, Interrupt, SystemExit].each do |c|
        error = expect {
          Class.new(Riffer::Workflow::Step) { retry_on c, attempts: 3 }
        }.must_raise(Riffer::ArgumentError)
        expect(error.message).must_match(/StandardError subclasses/)
      end
    end

    it "rejects zero attempts" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: 0 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/positive Integer/)
    end

    it "rejects negative attempts" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: -1 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/positive Integer/)
    end

    it "rejects non-Integer attempts" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: 1.5 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/positive Integer/)
    end

    it "rejects negative wait" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: 2, wait: -1 }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/non-negative Numeric/)
    end

    it "rejects non-numeric wait" do
      error = expect {
        Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: 2, wait: "slow" }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/non-negative Numeric/)
    end

    it "rejects backoff strategies other than :constant" do
      [:linear, :exponential, :jitter].each do |strategy|
        error = expect {
          Class.new(Riffer::Workflow::Step) { retry_on Riffer::Error, attempts: 2, backoff: strategy }
        }.must_raise(Riffer::ArgumentError)
        expect(error.message).must_match(/backoff must be :constant/)
      end
    end
  end

  describe ".retry_policy" do
    it "returns DEFAULT_RETRY_POLICY when retry_on is not declared" do
      klass = Class.new(Riffer::Workflow::Step)
      expect(klass.retry_policy).must_equal Riffer::Workflow::Step::DEFAULT_RETRY_POLICY
    end

    it "default policy has one attempt and no error classes" do
      policy = Riffer::Workflow::Step::DEFAULT_RETRY_POLICY
      expect(policy[:attempts]).must_equal 1
      expect(policy[:error_classes]).must_equal []
      expect(policy[:wait]).must_equal 0.0
    end
  end

  describe "#propagate_tripwire" do
    let(:guardrail_class) { Class.new(Riffer::Guardrail) }
    let(:tripwire) do
      Riffer::Guardrails::Tripwire.new(
        reason: "blocked",
        guardrail: guardrail_class,
        phase: :before
      )
    end
    let(:step_with_propagation) do
      tw = tripwire
      Class.new(Riffer::Workflow::Step) do
        define_method(:call) do |context:|
          propagate_tripwire(tw)
          {unreachable: true}
        end
      end
    end

    it "throws the tripwire to a catch block at TRIPWIRE_THROW" do
      caught = catch(Riffer::Workflow::Step::TRIPWIRE_THROW) do
        step_with_propagation.new.call(context: nil)
        :no_throw
      end
      expect(caught).must_be_same_as tripwire
    end

    it "does not return — code after the call is unreachable" do
      reached_after = false
      catch(Riffer::Workflow::Step::TRIPWIRE_THROW) do
        Class.new(Riffer::Workflow::Step) do
          define_method(:call) do |context:|
            propagate_tripwire(Riffer::Guardrails::Tripwire.new(
              reason: "x", guardrail: Class.new(Riffer::Guardrail), phase: :before
            ))
          end
        end.new.call(context: nil)
        reached_after = true
      end
      expect(reached_after).must_equal false
    end

    it "rejects a non-Tripwire argument" do
      bad_step = Class.new(Riffer::Workflow::Step) do
        def call(context:)
          propagate_tripwire("not a tripwire")
        end
      end
      error = expect { bad_step.new.call(context: nil) }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/requires a Riffer::Guardrails::Tripwire/)
    end

    it "throws past a rescue block (so retry_on cannot swallow it)" do
      tw = tripwire
      step_klass = Class.new(Riffer::Workflow::Step) do
        define_method(:call) do |context:|
          propagate_tripwire(tw)
        rescue => e
          {swallowed: e.message}
        end
      end
      caught = catch(Riffer::Workflow::Step::TRIPWIRE_THROW) do
        step_klass.new.call(context: nil)
        :no_throw
      end
      expect(caught).must_be_same_as tw
    end
  end
end
