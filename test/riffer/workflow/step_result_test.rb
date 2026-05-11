# frozen_string_literal: true

require "test_helper"

describe Riffer::Workflow::StepResult do
  let(:now) { Time.utc(2026, 5, 11, 12, 0, 0) }
  let(:step_klass) do
    Class.new(Riffer::Workflow::Step) do
      input { required :x, String }
      output { required :y, String }
    end
  end
  let(:base_args) do
    {
      name: :only, step: step_klass, input: {x: "v"},
      attempts: 1, started_at: now, finished_at: now, duration: 0.005
    }
  end

  describe "#initialize" do
    it "rejects an unknown status" do
      error = expect {
        Riffer::Workflow::StepResult.new(status: :bogus, **base_args)
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/invalid status :bogus/)
    end

    it "accepts each valid status" do
      Riffer::Workflow::StepResult::STATUSES.each do |s|
        Riffer::Workflow::StepResult.new(status: s, **base_args) # no raise
      end
    end

    it "defaults output, error, and tripwire to nil" do
      sr = Riffer::Workflow::StepResult.new(status: :success, **base_args)
      expect(sr.output).must_be_nil
      expect(sr.error).must_be_nil
      expect(sr.tripwire).must_be_nil
    end

    it "exposes name, step, input, attempts" do
      sr = Riffer::Workflow::StepResult.new(status: :success, **base_args)
      expect(sr.name).must_equal :only
      expect(sr.step).must_equal step_klass
      expect(sr.input).must_equal({x: "v"})
      expect(sr.attempts).must_equal 1
    end
  end

  describe "predicates derived from #status" do
    it "success status only sets success?" do
      sr = Riffer::Workflow::StepResult.new(status: :success, **base_args)
      expect(sr.success?).must_equal true
      expect(sr.failure?).must_equal false
      expect(sr.tripwire?).must_equal false
    end

    it "failure status only sets failure?" do
      sr = Riffer::Workflow::StepResult.new(status: :failure, **base_args)
      expect(sr.failure?).must_equal true
      expect(sr.success?).must_equal false
      expect(sr.tripwire?).must_equal false
    end

    it "tripwire status only sets tripwire?" do
      sr = Riffer::Workflow::StepResult.new(status: :tripwire, **base_args)
      expect(sr.tripwire?).must_equal true
      expect(sr.success?).must_equal false
      expect(sr.failure?).must_equal false
    end
  end

  describe "#to_h" do
    it "serializes timestamps as ISO8601 UTC strings" do
      sr = Riffer::Workflow::StepResult.new(status: :success, **base_args)
      h = sr.to_h
      expect(h[:started_at]).must_equal "2026-05-11T12:00:00Z"
      expect(h[:finished_at]).must_equal "2026-05-11T12:00:00Z"
    end

    it "includes name, status, attempts, input, output" do
      sr = Riffer::Workflow::StepResult.new(
        status: :success, output: {y: "o"}, **base_args
      )
      h = sr.to_h
      expect(h[:name]).must_equal :only
      expect(h[:status]).must_equal :success
      expect(h[:attempts]).must_equal 1
      expect(h[:input]).must_equal({x: "v"})
      expect(h[:output]).must_equal({y: "o"})
    end

    it "serializes step as the class name string" do
      named_step = Class.new(Riffer::Workflow::Step)
      Object.const_set(:NamedTestStep, named_step)
      begin
        args = base_args.merge(step: named_step)
        sr = Riffer::Workflow::StepResult.new(status: :success, **args)
        expect(sr.to_h[:step]).must_equal "NamedTestStep"
      ensure
        Object.send(:remove_const, :NamedTestStep)
      end
    end

    it "serializes errors with class, message, and first 5 backtrace frames" do
      err = StandardError.new("boom")
      err.set_backtrace(["a", "b", "c", "d", "e", "f"])
      sr = Riffer::Workflow::StepResult.new(status: :failure, error: err, **base_args)
      h = sr.to_h
      expect(h[:error][:class]).must_equal "StandardError"
      expect(h[:error][:message]).must_equal "boom"
      expect(h[:error][:backtrace]).must_equal ["a", "b", "c", "d", "e"]
    end

    it "serializes tripwire via its own #to_h" do
      tw = Riffer::Guardrails::Tripwire.new(
        reason: "blocked", guardrail: Class.new(Riffer::Guardrail), phase: :before
      )
      sr = Riffer::Workflow::StepResult.new(status: :tripwire, tripwire: tw, **base_args)
      expect(sr.to_h[:tripwire]).must_equal tw.to_h
    end
  end
end
