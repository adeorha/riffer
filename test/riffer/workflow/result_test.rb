# frozen_string_literal: true

require "test_helper"

describe Riffer::Workflow::Result do
  let(:now) { Time.utc(2026, 5, 11, 12, 0, 0) }
  let(:base_args) do
    {started_at: now, finished_at: now, duration: 0.01}
  end

  describe "#initialize" do
    it "rejects an unknown status" do
      error = expect {
        Riffer::Workflow::Result.new(status: :bogus, **base_args)
      }.must_raise(Riffer::ArgumentError)
      expect(error.message).must_match(/invalid status :bogus/)
    end

    it "accepts each valid status" do
      Riffer::Workflow::Result::STATUSES.each do |s|
        Riffer::Workflow::Result.new(status: s, **base_args) # no raise
      end
    end

    it "defaults optional fields to nil/empty" do
      r = Riffer::Workflow::Result.new(status: :success, **base_args)
      expect(r.input).must_be_nil
      expect(r.output).must_be_nil
      expect(r.error).must_be_nil
      expect(r.tripwire).must_be_nil
      expect(r.failed_step).must_be_nil
      expect(r.tripped_step).must_be_nil
      expect(r.step_results).must_equal []
    end
  end

  describe "predicates derived from #status" do
    it "success status only sets success?" do
      r = Riffer::Workflow::Result.new(status: :success, **base_args)
      expect(r.success?).must_equal true
      expect(r.failure?).must_equal false
      expect(r.tripwire?).must_equal false
    end

    it "failure status only sets failure?" do
      r = Riffer::Workflow::Result.new(status: :failure, **base_args)
      expect(r.success?).must_equal false
      expect(r.failure?).must_equal true
      expect(r.tripwire?).must_equal false
    end

    it "tripwire status only sets tripwire?" do
      r = Riffer::Workflow::Result.new(status: :tripwire, **base_args)
      expect(r.success?).must_equal false
      expect(r.failure?).must_equal false
      expect(r.tripwire?).must_equal true
    end
  end

  describe "#to_h" do
    it "serializes timestamps as ISO8601 UTC strings" do
      r = Riffer::Workflow::Result.new(status: :success, **base_args)
      h = r.to_h
      expect(h[:started_at]).must_equal "2026-05-11T12:00:00Z"
      expect(h[:finished_at]).must_equal "2026-05-11T12:00:00Z"
    end

    it "includes status, output, input, duration, step_results" do
      r = Riffer::Workflow::Result.new(
        status: :success, output: {y: 1}, input: {x: 1},
        **base_args
      )
      h = r.to_h
      expect(h[:status]).must_equal :success
      expect(h[:output]).must_equal({y: 1})
      expect(h[:input]).must_equal({x: 1})
      expect(h[:duration]).must_equal 0.01
      expect(h[:step_results]).must_equal []
    end

    it "serializes errors with class, message, and first 5 backtrace frames" do
      err = StandardError.new("boom")
      err.set_backtrace(["a", "b", "c", "d", "e", "f"])
      r = Riffer::Workflow::Result.new(status: :failure, error: err, **base_args)
      h = r.to_h
      expect(h[:error][:class]).must_equal "StandardError"
      expect(h[:error][:message]).must_equal "boom"
      expect(h[:error][:backtrace]).must_equal ["a", "b", "c", "d", "e"]
    end

    it "handles errors with no backtrace (uncaught)" do
      err = StandardError.new("boom")
      r = Riffer::Workflow::Result.new(status: :failure, error: err, **base_args)
      expect(r.to_h[:error][:backtrace]).must_equal []
    end

    it "serializes tripwire via its own #to_h" do
      tw = Riffer::Guardrails::Tripwire.new(
        reason: "blocked", guardrail: Class.new(Riffer::Guardrail), phase: :before
      )
      r = Riffer::Workflow::Result.new(status: :tripwire, tripwire: tw, **base_args)
      h = r.to_h
      expect(h[:tripwire]).must_equal tw.to_h
    end

    it "serializes failed_step and tripped_step as their names only" do
      step_klass = Class.new(Riffer::Workflow::Step) do
        input { required :x, String }
        output { required :y, String }
      end
      sr = Riffer::Workflow::StepResult.new(
        name: :only, step: step_klass, status: :failure,
        input: {}, attempts: 1, **base_args
      )
      r = Riffer::Workflow::Result.new(
        status: :failure, failed_step: sr, step_results: [sr], **base_args
      )
      h = r.to_h
      expect(h[:failed_step]).must_equal :only
      expect(h[:tripped_step]).must_be_nil
    end
  end
end
