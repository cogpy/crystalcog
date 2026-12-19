require "spec"
require "../../src/cogutil/profiling_cli"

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
end
