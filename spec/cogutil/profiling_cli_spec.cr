require "spec"
require "../../src/cogutil/profiling_cli"

def write_cli_profile(path : String, wall_time : Float64, memory_peak : UInt64 = 1_048_576_u64)
  session = CogUtil::PerformanceProfiler::Session.new
  metrics = CogUtil::PerformanceProfiler::Metrics.new
  metrics.wall_time = wall_time
  metrics.call_count = 100_u64
  metrics.memory_peak = memory_peak
  session.all_metrics["fixture_workload"] = metrics
  File.write(path, session.to_export_json)
end

def cli_temp_path(label : String) : String
  File.join(Dir.tempdir, "crystalcog-profiling-cli-#{label}-#{Process.pid}-#{Random.rand(1_000_000)}.json")
end

def write_cli_benchmark_report(
  path : String,
  retained : Float64,
  allocated : Float64,
  atom_count : Int32 = 1000,
  operation : String = "retained_hash_1000",
  iterations : Int32 = 10,
)
  File.write(path, JSON.build do |json|
    json.object do
      json.field "schema_version", 1
      json.field "generated_at", "2026-12-28T09:00:00Z"
      json.field "suite", "memory"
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
  end)
end

describe CogUtil::ProfilingCLI do
  it "can be instantiated" do
    cli = CogUtil::ProfilingCLI.new
    cli.should_not be_nil
  end

  it "exposes a run method accepting an argument array" do
    cli = CogUtil::ProfilingCLI.new
    cli.responds_to?(:run).should be_true
  end

  it "returns success for --help without terminating the process" do
    CogUtil::ProfilingCLI.new.execute(["--help"]).should eq(0)
  end

  it "returns success for --version without terminating the process" do
    CogUtil::ProfilingCLI.new.execute(["--version"]).should eq(0)
  end

  it "returns failure and usage for an empty command line" do
    CogUtil::ProfilingCLI.new.execute([] of String).should eq(1)
  end

  it "returns failure for an invalid option" do
    CogUtil::ProfilingCLI.new.execute(["--definitely-not-an-option"]).should eq(1)
  end

  it "serializes a detached session with its metrics" do
    CogUtil::PerformanceProfiler.start_session
    CogUtil::PerformanceProfiler.profile("cli_unit_work") { 1 + 1 }
    session = CogUtil::PerformanceProfiler.end_session

    session.should_not be_nil
    data = JSON.parse(session.not_nil!.to_export_json)
    data["metrics"]["cli_unit_work"]["call_count"].as_i.should eq(1)
  end

  it "writes a parseable JSON session for a zero-duration profile" do
    path = File.join(Dir.tempdir, "crystalcog-profiling-cli-#{Process.pid}-#{Random.rand(1_000_000)}.json")
    begin
      cli = CogUtil::ProfilingCLI.new
      status = cli.execute(["profile", "--duration", "0", "--format", "json", "--output", path])

      status.should eq(0)
      File.exists?(path).should be_true
      content = File.read(path)
      content.should contain("\"session_info\"")
      content.should contain("\"metrics\"")
      content.should contain("\"duration\"")

      session = CogUtil::PerformanceProfiler::Session.from_export(content)
      session.should be_a(CogUtil::PerformanceProfiler::Session)
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "writes a text report for a zero-duration profile" do
    path = File.join(Dir.tempdir, "crystalcog-profiling-cli-text-#{Process.pid}-#{Random.rand(1_000_000)}.txt")
    begin
      cli = CogUtil::ProfilingCLI.new
      cli.execute(["profile", "--duration", "0", "--output", path]).should eq(0)

      File.exists?(path).should be_true
      content = File.read(path)
      content.should contain("CrystalCog Performance Profiling Report")
      content.should_not contain("No active session")
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "analyzes the JSON session it just exported" do
    path = File.join(Dir.tempdir, "crystalcog-profiling-cli-analyze-#{Process.pid}-#{Random.rand(1_000_000)}.json")
    begin
      cli = CogUtil::ProfilingCLI.new
      cli.execute(["profile", "--duration", "0", "--format", "json", "--output", path]).should eq(0)
      cli.execute(["analyze", "--input", path]).should eq(0)
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "returns failure when analyze has no input file" do
    CogUtil::ProfilingCLI.new.execute(["analyze"]).should eq(1)
  end

  it "returns failure when analyze receives malformed JSON" do
    path = cli_temp_path("malformed")
    begin
      File.write(path, "not json")
      CogUtil::ProfilingCLI.new.execute(["analyze", "--input", path]).should eq(1)
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "returns failure when optimize has no input file" do
    CogUtil::ProfilingCLI.new.execute(["optimize"]).should eq(1)
  end

  it "returns failure when compare is missing a profile" do
    CogUtil::ProfilingCLI.new.execute(["compare"]).should eq(1)
  end

  it "returns failure for an unknown benchmark suite" do
    CogUtil::ProfilingCLI.new.execute(["benchmark", "--suite", "definitely-not-a-suite", "--iterations", "0"]).should eq(1)
  end

  it "passes a generous retained-memory budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--iterations", "1", "--max-retained-bytes-per-atom", "1048576"]
    ).should eq(0)
  end

  it "rejects a non-numeric retained-memory budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--max-retained-bytes-per-atom", "not-a-number"]
    ).should eq(1)
  end

  it "rejects a negative retained-memory budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--max-retained-bytes-per-atom", "-1"]
    ).should eq(1)
  end

  it "rejects a retained-memory budget for a non-memory suite" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "atomspace", "--max-retained-bytes-per-atom", "4096"]
    ).should eq(1)
  end

  it "passes a generous allocation budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--iterations", "1", "--max-allocated-bytes-per-atom", "1048576"]
    ).should eq(0)
  end

  it "passes when both memory budgets are generous" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--iterations", "1",
       "--max-retained-bytes-per-atom", "1048576",
       "--max-allocated-bytes-per-atom", "1048576"]
    ).should eq(0)
  end

  it "rejects a non-numeric allocation budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--max-allocated-bytes-per-atom", "not-a-number"]
    ).should eq(1)
  end

  it "rejects a negative allocation budget" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--max-allocated-bytes-per-atom", "-1"]
    ).should eq(1)
  end

  it "rejects an allocation budget for a non-memory suite" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "atomspace", "--max-allocated-bytes-per-atom", "4096"]
    ).should eq(1)
  end

  it "writes a machine-readable memory benchmark report" do
    path = cli_temp_path("benchmark-json")
    begin
      status = CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--format", "json", "--output", path,
         "--max-retained-bytes-per-atom", "1048576",
         "--max-allocated-bytes-per-atom", "1048576"]
      )

      status.should eq(0)
      data = JSON.parse(File.read(path))
      data["schema_version"].as_i.should eq(1)
      data["suite"].as_s.should eq("memory")
      data["iterations"].as_i.should eq(1)
      data["result"]["atom_count"].as_i.should eq(1000)
      data["result"]["retained_bytes_per_atom"].as_f.should be >= 0.0
      data["result"]["allocated_bytes_per_atom"].as_f.should be >= 0.0
      data["result"]["retained_budget_met"].as_bool.should be_true
      data["result"]["allocated_budget_met"].as_bool.should be_true
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "records null budgets when a JSON report has no budget gate" do
    path = cli_temp_path("benchmark-json-no-budget")
    begin
      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1", "--format", "json", "--output", path]
      ).should eq(0)

      data = JSON.parse(File.read(path))
      data["result"]["atom_count"].as_i.should eq(1000)
      data["result"]["retained_budget_bytes_per_atom"].raw.should be_nil
      data["result"]["allocated_budget_bytes_per_atom"].raw.should be_nil
      data["result"]["retained_budget_met"].raw.should be_nil
      data["result"]["allocated_budget_met"].raw.should be_nil
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "records at least one iteration in a JSON report" do
    path = cli_temp_path("benchmark-json-zero-iterations")
    begin
      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "0", "--format", "json", "--output", path]
      ).should eq(0)

      data = JSON.parse(File.read(path))
      data["iterations"].as_i.should eq(1)
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "requires an output file for a JSON benchmark report" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--format", "json"]
    ).should eq(1)
  end

  it "rejects JSON benchmark reports for non-memory suites" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "atomspace", "--format", "json", "--output", "/tmp/unused.json"]
    ).should eq(1)
  end

  it "rejects an unknown benchmark format" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--format", "yaml", "--output", "/tmp/unused.yaml"]
    ).should eq(1)
  end

  it "rejects an output file without the JSON format" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--output", "/tmp/unused.json"]
    ).should eq(1)
  end

  it "keeps compare backward compatible when a regression is detected" do
    baseline_path = cli_temp_path("compare-baseline")
    current_path = cli_temp_path("compare-current")
    begin
      write_cli_profile(baseline_path, 0.01)
      write_cli_profile(current_path, 0.02)

      CogUtil::ProfilingCLI.new.execute(["compare", "--baseline", baseline_path, "--current", current_path]).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "fails a compare only when --fail-on-regression is requested" do
    baseline_path = cli_temp_path("gate-baseline")
    current_path = cli_temp_path("gate-current")
    begin
      write_cli_profile(baseline_path, 0.01)
      write_cli_profile(current_path, 0.02)

      cli = CogUtil::ProfilingCLI.new
      cli.execute(["compare", "--baseline", baseline_path, "--current", current_path, "--fail-on-regression"]).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "passes a gated compare when the profiles match" do
    baseline_path = cli_temp_path("stable-baseline")
    current_path = cli_temp_path("stable-current")
    begin
      write_cli_profile(baseline_path, 0.01)
      write_cli_profile(current_path, 0.01)

      CogUtil::ProfilingCLI.new.execute(["compare", "--baseline", baseline_path, "--current", current_path, "--fail-on-regression"]).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "passes a gated benchmark comparison within the default threshold" do
    baseline_path = cli_temp_path("benchmark-stable-baseline")
    current_path = cli_temp_path("benchmark-stable-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      write_cli_benchmark_report(current_path, 91.0, 212.0)

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path, "--fail-on-regression"]
      ).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "fails a benchmark comparison when retained memory regresses" do
    baseline_path = cli_temp_path("benchmark-regressed-baseline")
    current_path = cli_temp_path("benchmark-regressed-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      write_cli_benchmark_report(current_path, 100.0, 210.0)

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path, "--fail-on-regression"]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "keeps a benchmark comparison informational without --fail-on-regression" do
    baseline_path = cli_temp_path("benchmark-informational-baseline")
    current_path = cli_temp_path("benchmark-informational-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      write_cli_benchmark_report(current_path, 100.0, 210.0)

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path]
      ).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "honors a wider benchmark regression threshold" do
    baseline_path = cli_temp_path("benchmark-wide-baseline")
    current_path = cli_temp_path("benchmark-wide-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      write_cli_benchmark_report(current_path, 100.0, 210.0)

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path,
         "--max-regression-percent", "20", "--fail-on-regression"]
      ).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "rejects an invalid benchmark regression threshold" do
    baseline_path = cli_temp_path("benchmark-invalid-threshold-baseline")
    current_path = cli_temp_path("benchmark-invalid-threshold-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      write_cli_benchmark_report(current_path, 90.0, 210.0)

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path,
         "--max-regression-percent", "-1"]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "rejects a benchmark comparison with a malformed report" do
    baseline_path = cli_temp_path("benchmark-malformed-baseline")
    current_path = cli_temp_path("benchmark-malformed-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)
      File.write(current_path, "not json")

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "rejects a benchmark comparison with different workloads" do
    baseline_path = cli_temp_path("benchmark-workload-baseline")
    current_path = cli_temp_path("benchmark-workload-current")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0, operation: "retained_hash_1000")
      write_cli_benchmark_report(current_path, 90.0, 210.0, operation: "other_workload")

      CogUtil::ProfilingCLI.new.execute(
        ["compare", "--baseline", baseline_path, "--current", current_path]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(current_path) if File.exists?(current_path)
    end
  end

  it "passes a one-shot benchmark gate with a generous baseline" do
    baseline_path = cli_temp_path("benchmark-oneshot-generous-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 1_000_000.0, 1_000_000.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--fail-on-regression"]
      ).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end

  it "fails a one-shot benchmark gate against a low baseline" do
    baseline_path = cli_temp_path("benchmark-oneshot-low-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 1.0, 1.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--fail-on-regression"]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end

  it "keeps a one-shot benchmark comparison informational without --fail-on-regression" do
    baseline_path = cli_temp_path("benchmark-oneshot-informational-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 1.0, 1.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1", "--baseline", baseline_path]
      ).should eq(0)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end

  it "rejects a one-shot baseline for a non-memory suite" do
    baseline_path = cli_temp_path("benchmark-oneshot-nonmemory-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "atomspace", "--baseline", baseline_path]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end

  it "rejects a missing one-shot baseline file" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--iterations", "1", "--baseline", "/tmp/does-not-exist-baseline.json"]
    ).should eq(1)
  end

  it "rejects a one-shot baseline with mismatched iterations" do
    baseline_path = cli_temp_path("benchmark-oneshot-iterations-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 90.0, 210.0, iterations: 10)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1", "--baseline", baseline_path]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end

  it "rejects benchmark regression flags without a baseline" do
    CogUtil::ProfilingCLI.new.execute(
      ["benchmark", "--suite", "memory", "--iterations", "1", "--fail-on-regression"]
    ).should eq(1)
  end

  it "writes a JSON report while passing a one-shot benchmark gate" do
    baseline_path = cli_temp_path("benchmark-oneshot-json-baseline")
    report_path = cli_temp_path("benchmark-oneshot-json-report")
    begin
      write_cli_benchmark_report(baseline_path, 1_000_000.0, 1_000_000.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--format", "json", "--output", report_path]
      ).should eq(0)

      data = JSON.parse(File.read(report_path))
      data["iterations"].as_i.should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(report_path) if File.exists?(report_path)
    end
  end

  it "writes a passing JSON comparison artifact for a one-shot gate" do
    baseline_path = cli_temp_path("benchmark-comparison-artifact-baseline")
    comparison_path = cli_temp_path("benchmark-comparison-artifact-output")
    begin
      write_cli_benchmark_report(baseline_path, 1_000_000.0, 1_000_000.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--comparison-output", comparison_path]
      ).should eq(0)

      data = JSON.parse(File.read(comparison_path))
      data["schema_version"].as_i.should eq(1)
      data["operation"].as_s.should eq("retained_hash_1000")
      data["atom_count"].as_i.should eq(1000)
      data["iterations"].as_i.should eq(1)
      data["max_regression_percent"].as_f.should eq(5.0)
      data["metrics"].as_a.size.should eq(2)
      data["regressions"].as_i.should eq(0)
      data["passed"].as_bool.should be_true
      data["enforced"].as_bool.should be_false
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(comparison_path) if File.exists?(comparison_path)
    end
  end

  it "writes a failing JSON comparison artifact when the gate is enforced" do
    baseline_path = cli_temp_path("benchmark-comparison-artifact-failing-baseline")
    comparison_path = cli_temp_path("benchmark-comparison-artifact-failing-output")
    begin
      write_cli_benchmark_report(baseline_path, 1.0, 1.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--comparison-output", comparison_path,
         "--fail-on-regression"]
      ).should eq(1)

      data = JSON.parse(File.read(comparison_path))
      data["regressions"].as_i.should be >= 1
      data["passed"].as_bool.should be_false
      data["enforced"].as_bool.should be_true
      allocated = data["metrics"].as_a.find { |metric| metric["metric"].as_s == "allocated_bytes_per_atom" }
      allocated.should_not be_nil
      allocated.not_nil!["regressed"].as_bool.should be_true
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(comparison_path) if File.exists?(comparison_path)
    end
  end

  it "writes an informational failing comparison artifact without enforcing it" do
    baseline_path = cli_temp_path("benchmark-comparison-artifact-informational-baseline")
    comparison_path = cli_temp_path("benchmark-comparison-artifact-informational-output")
    begin
      write_cli_benchmark_report(baseline_path, 1.0, 1.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--comparison-output", comparison_path]
      ).should eq(0)

      data = JSON.parse(File.read(comparison_path))
      data["regressions"].as_i.should be >= 1
      data["passed"].as_bool.should be_false
      data["enforced"].as_bool.should be_false
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(comparison_path) if File.exists?(comparison_path)
    end
  end

  it "rejects a comparison artifact without a baseline" do
    comparison_path = cli_temp_path("benchmark-comparison-artifact-no-baseline")
    begin
      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--comparison-output", comparison_path]
      ).should eq(1)
    ensure
      File.delete(comparison_path) if File.exists?(comparison_path)
    end
  end

  it "rejects a comparison artifact that would overwrite the benchmark report" do
    baseline_path = cli_temp_path("benchmark-comparison-artifact-same-path-baseline")
    report_path = cli_temp_path("benchmark-comparison-artifact-same-path-output")
    begin
      write_cli_benchmark_report(baseline_path, 1_000_000.0, 1_000_000.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--format", "json", "--output", report_path,
         "--comparison-output", report_path]
      ).should eq(1)
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
      File.delete(report_path) if File.exists?(report_path)
    end
  end

  it "rejects a comparison artifact that would overwrite the baseline" do
    baseline_path = cli_temp_path("benchmark-comparison-artifact-overwrite-baseline")
    begin
      write_cli_benchmark_report(baseline_path, 1_000_000.0, 1_000_000.0, iterations: 1)

      CogUtil::ProfilingCLI.new.execute(
        ["benchmark", "--suite", "memory", "--iterations", "1",
         "--baseline", baseline_path, "--comparison-output", baseline_path]
      ).should eq(1)

      data = JSON.parse(File.read(baseline_path))
      data["schema_version"].as_i.should eq(1)
      data["suite"].as_s.should eq("memory")
    ensure
      File.delete(baseline_path) if File.exists?(baseline_path)
    end
  end
end
