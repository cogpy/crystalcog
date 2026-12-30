require "spec"
require "../../src/cogutil/benchmark_report"

def benchmark_report_json(
  retained : Float64 = 90.0,
  allocated : Float64 = 210.0,
  atom_count : Int32 = 1000,
  operation : String = "retained_hash_1000",
  schema_version : Int32 = 1,
  suite : String = "memory",
  iterations : Int32 = 10,
) : String
  JSON.build do |json|
    json.object do
      json.field "schema_version", schema_version
      json.field "generated_at", "2026-12-28T09:00:00Z"
      json.field "suite", suite
      json.field "iterations", iterations
      json.field "result" do
        json.object do
          json.field "operation", operation
          json.field "atom_count", atom_count
          json.field "duration_ms", 12.5
          json.field "retained_bytes_per_atom", retained
          json.field "allocated_bytes", allocated * atom_count
          json.field "allocated_bytes_per_atom", allocated
          json.field "retained_budget_bytes_per_atom", nil
          json.field "allocated_budget_bytes_per_atom", nil
          json.field "retained_budget_met", nil
          json.field "allocated_budget_met", nil
        end
      end
    end
  end
end

describe CogUtil::BenchmarkReport do
  it "parses a schema version 1 memory report" do
    report = CogUtil::BenchmarkReport.parse(benchmark_report_json)

    report.schema_version.should eq(1)
    report.suite.should eq("memory")
    report.operation.should eq("retained_hash_1000")
    report.atom_count.should eq(1000)
    report.iterations.should eq(10)
    report.duration_ms.should eq(12.5)
    report.retained_bytes_per_atom.should eq(90.0)
    report.allocated_bytes_per_atom.should eq(210.0)
  end

  it "recognizes benchmark documents without accepting arbitrary JSON" do
    CogUtil::BenchmarkReport.benchmark_document?(benchmark_report_json).should be_true
    CogUtil::BenchmarkReport.benchmark_document?(%({"metrics":{}})).should be_false
    CogUtil::BenchmarkReport.benchmark_document?("not json").should be_false
  end

  it "rejects an unsupported schema version" do
    expect_raises(ArgumentError, /unsupported benchmark schema_version 2/) do
      CogUtil::BenchmarkReport.parse(benchmark_report_json(schema_version: 2))
    end
  end

  it "rejects a non-memory suite" do
    expect_raises(ArgumentError, /unsupported benchmark suite/) do
      CogUtil::BenchmarkReport.parse(benchmark_report_json(suite: "atomspace"))
    end
  end

  it "rejects a missing result object" do
    expect_raises(ArgumentError, /missing the result object/) do
      CogUtil::BenchmarkReport.parse(%({"schema_version":1,"suite":"memory","iterations":1}))
    end
  end

  it "rejects an atom count of zero" do
    expect_raises(ArgumentError, /atom_count must be greater than zero/) do
      CogUtil::BenchmarkReport.parse(benchmark_report_json(atom_count: 0))
    end
  end

  it "rejects a negative retained metric" do
    expect_raises(ArgumentError, /retained_bytes_per_atom must be finite and non-negative/) do
      CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: -1.0))
    end
  end

  it "accepts a stable report as non-regressed" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 90.0, allocated: 210.0))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 92.0, allocated: 214.0))

    comparisons = current.comparisons_against(baseline, 5.0)
    comparisons.size.should eq(2)
    comparisons.all? { |comparison| !comparison.regressed? }.should be_true
    comparisons.first.change_percent.not_nil!.should be_close(2.222, 0.01)
  end

  it "flags a retained-memory regression above the threshold" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 90.0, allocated: 210.0))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 100.0, allocated: 210.0))

    comparisons = current.comparisons_against(baseline, 5.0)
    comparisons.find { |comparison| comparison.metric == "retained_bytes_per_atom" }.not_nil!.regressed?.should be_true
    comparisons.find { |comparison| comparison.metric == "allocated_bytes_per_atom" }.not_nil!.regressed?.should be_false
  end

  it "flags an allocation regression above the threshold" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 90.0, allocated: 210.0))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 90.0, allocated: 250.0))

    comparisons = current.comparisons_against(baseline, 5.0)
    comparisons.find { |comparison| comparison.metric == "allocated_bytes_per_atom" }.not_nil!.regressed?.should be_true
  end

  it "treats a zero baseline as a regression only when the current value grows" do
    zero_baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 0.0, allocated: 0.0))
    grown = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 1.0, allocated: 0.0))
    unchanged = CogUtil::BenchmarkReport.parse(benchmark_report_json(retained: 0.0, allocated: 0.0))

    grown_comparisons = grown.comparisons_against(zero_baseline, 5.0)
    grown_comparisons.first.change_percent.should be_nil
    grown_comparisons.first.regressed?.should be_true

    unchanged_comparisons = unchanged.comparisons_against(zero_baseline, 5.0)
    unchanged_comparisons.all? { |comparison| !comparison.regressed? }.should be_true
  end

  it "rejects comparison of different operations" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(operation: "retained_hash_1000"))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(operation: "other_workload"))

    expect_raises(ArgumentError, /operations differ/) do
      current.comparisons_against(baseline, 5.0)
    end
  end

  it "rejects comparison of different atom counts" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(atom_count: 1000))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(atom_count: 2000))

    expect_raises(ArgumentError, /atom counts differ/) do
      current.comparisons_against(baseline, 5.0)
    end
  end

  it "rejects comparison of different iteration counts" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json(iterations: 10))
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json(iterations: 1))

    expect_raises(ArgumentError, /iteration counts differ/) do
      current.comparisons_against(baseline, 5.0)
    end
  end

  it "rejects an invalid regression threshold" do
    baseline = CogUtil::BenchmarkReport.parse(benchmark_report_json)
    current = CogUtil::BenchmarkReport.parse(benchmark_report_json)

    expect_raises(ArgumentError, /max regression percent/) do
      current.comparisons_against(baseline, -1.0)
    end
  end
end
