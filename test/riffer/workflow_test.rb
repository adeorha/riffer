# frozen_string_literal: true

require "test_helper"

describe Riffer::Workflow do
  let(:trivial_step) do
    Class.new(Riffer::Workflow::Step) do
      input { required :x, String }
      output { required :y, String }
      def call(context:, x:)
        {y: x}
      end
    end
  end

  let(:trivial_workflow) do
    step_klass = trivial_step
    Class.new(Riffer::Workflow) do
      input { required :x, String }
      output { required :y, String }
      step :only, step_klass
    end
  end

  describe ".input" do
    it "stores a Riffer::Params schema from the block" do
      schema = trivial_workflow.input
      expect(schema).must_be_instance_of Riffer::Params
      expect(schema.parameters.map(&:name)).must_equal [:x]
    end

    it "returns nil when not declared" do
      klass = Class.new(Riffer::Workflow)
      expect(klass.input).must_be_nil
    end

    it "rejects :context as a workflow input parameter at class load" do
      error = expect {
        Class.new(Riffer::Workflow) do
          input { required :context, Hash }
        end
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/cannot declare reserved keys.*:context/)
    end
  end

  describe ".output" do
    it "stores a Riffer::Params schema from the block" do
      schema = trivial_workflow.output
      expect(schema).must_be_instance_of Riffer::Params
      expect(schema.parameters.map(&:name)).must_equal [:y]
    end

    it "returns nil when not declared" do
      klass = Class.new(Riffer::Workflow)
      expect(klass.output).must_be_nil
    end
  end

  describe ".step" do
    it "appends a step in declaration order" do
      step_klass = trivial_step
      wf = Class.new(Riffer::Workflow) do
        step :a, step_klass
        step :b, step_klass
      end
      expect(wf.steps.map { |s| s[:name] }).must_equal [:a, :b]
    end

    it "rejects a non-Step class" do
      error = expect {
        Class.new(Riffer::Workflow) { step :bad, String }
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/must inherit from Riffer::Workflow::Step/)
    end

    it "rejects duplicate step names" do
      step_klass = trivial_step
      error = expect {
        Class.new(Riffer::Workflow) do
          step :dup, step_klass
          step :dup, step_klass
        end
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/duplicate step name :dup/)
    end

    it "coerces a String name to a Symbol" do
      step_klass = trivial_step
      wf = Class.new(Riffer::Workflow) { step "named", step_klass }
      expect(wf.steps.first[:name]).must_equal :named
    end
  end

  describe ".steps" do
    it "is empty by default" do
      expect(Class.new(Riffer::Workflow).steps).must_equal []
    end
  end

  describe ".run" do
    it "delegates to Executor and returns a Result" do
      result = trivial_workflow.run(x: "hello")
      expect(result).must_be_instance_of Riffer::Workflow::Result
      expect(result.success?).must_equal true
    end
  end

  describe ".preflight!" do
    it "raises when workflow input is not declared" do
      step_klass = trivial_step
      wf = Class.new(Riffer::Workflow) do
        output { required :y, String }
        step :only, step_klass
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/must declare input/)
    end

    it "raises when workflow output is not declared" do
      step_klass = trivial_step
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        step :only, step_klass
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/must declare output/)
    end

    it "raises when no steps are declared" do
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/has no steps/)
    end

    it "raises when a step has no input declared" do
      bad_step = Class.new(Riffer::Workflow::Step) do
        output { required :y, String }
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :bad, bad_step
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/must declare input/)
    end

    it "raises when a step has no output declared" do
      bad_step = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :y, String }
        step :bad, bad_step
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/must declare output/)
    end

    it "raises when adjacent step schemas do not subset-match (missing key)" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input { required :z, String }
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
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/step :b requires :z but step :a does not declare it/)
    end

    it "raises when adjacent step schemas have mismatched types" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, Integer }
        def call(context:, x:)
          {y: 1}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input { required :y, String }
        output { required :w, String }
        def call(context:, y:)
          {w: y}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :w, String }
        step :a, a
        step :b, b
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/expects :y as String, but step :a declares it as Integer/)
    end

    it "raises when final step output does not satisfy workflow output" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :final, String }
        step :only, step_klass
      end
      error = expect { wf.preflight! }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/workflow output requires :final but step :only does not declare it/)
    end

    it "allows extra upstream output keys (subset match)" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output do
          required :y, String
          required :extra, String
        end
        def call(context:, x:)
          {y: x, extra: "x"}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input { required :y, String }
        output { required :w, String }
        def call(context:, y:)
          {w: y}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :w, String }
        step :a, a
        step :b, b
      end
      # No exception
      wf.preflight!
    end

    it "allows optional downstream input keys not present upstream" do
      a = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
        def call(context:, x:)
          {y: x}
        end
      end
      b = Class.new(Riffer::Workflow::Step) do
        input do
          required :y, String
          optional :missing, String
        end
        output { required :w, String }
        def call(context:, y:, missing: nil)
          {w: y}
        end
      end
      wf = Class.new(Riffer::Workflow) do
        input { required :x, String }
        output { required :w, String }
        step :a, a
        step :b, b
      end
      wf.preflight!
    end
  end
end
