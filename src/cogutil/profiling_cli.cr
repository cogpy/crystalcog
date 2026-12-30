require "option_parser"
require "colorize"
require "json"
require "./performance_profiler"
require "./performance_regression"
require "./optimization_engine"
require "./performance_monitor"
require "./memory_profiler"
require "./benchmark_report"

# Comprehensive performance profiling command-line interface
# Provides easy access to all profiling and optimization tools
module CogUtil
  class ProfilingCLI
    @profiler_session : PerformanceProfiler::Session?
    @regression_detector : PerformanceRegression?
    @optimization_engine : OptimizationEngine?
    @monitor : PerformanceMonitor?
    @output_format : String = "text"
    @verbose : Bool = false

    def initialize
      setup_signal_handlers
    end

    def run(args : Array(String))
      exit(execute(args))
    end

    # Parse and execute a command, returning the process status instead of
    # terminating the process. `run` preserves the CLI exit-code contract.
    def execute(args : Array(String)) : Int32
      command = ""
      options = Hash(String, String).new
      help_requested = false
      version_requested = false

      parser = OptionParser.new do |parser|
        parser.banner = "CrystalCog Performance Profiling Tools\n\nUsage: profiler [command] [options]"

        parser.on("profile", "Start a profiling session") do
          command = "profile"

          parser.on("--output FILE", "Output file for profiling results") do |file|
            options["output"] = file
          end

          parser.on("--format FORMAT", "Output format (text, json, html)") do |format|
            @output_format = format
          end

          parser.on("--duration SECONDS", "Profiling duration in seconds") do |duration|
            options["duration"] = duration
          end
        end

        parser.on("analyze", "Analyze existing profiling data") do
          command = "analyze"

          parser.on("--input FILE", "Input profiling data file") do |file|
            options["input"] = file
          end

          parser.on("--baseline FILE", "Baseline data for regression analysis") do |file|
            options["baseline"] = file
          end
        end

        parser.on("monitor", "Start real-time performance monitoring") do
          command = "monitor"

          parser.on("--port PORT", "Dashboard port (default: 8080)") do |port|
            options["port"] = port
          end

          parser.on("--interval SECONDS", "Monitoring interval (default: 1)") do |interval|
            options["interval"] = interval
          end

          parser.on("--alerts FILE", "Alert configuration file") do |file|
            options["alerts"] = file
          end
        end

        parser.on("optimize", "Generate optimization recommendations") do
          command = "optimize"

          parser.on("--input FILE", "Input profiling data file") do |file|
            options["input"] = file
          end

          parser.on("--priority LEVEL", "Minimum priority level (1-100)") do |level|
            options["priority"] = level
          end
        end

        parser.on("compare", "Compare performance between versions") do
          command = "compare"

          parser.on("--baseline FILE", "Baseline performance data") do |file|
            options["baseline"] = file
          end

          parser.on("--current FILE", "Current performance data") do |file|
            options["current"] = file
          end

          parser.on("--max-regression-percent PERCENT", "Maximum allowed regression for memory benchmark reports (default: 5)") do |percent|
            options["max_regression_percent"] = percent
          end

          parser.on("--fail-on-regression", "Exit non-zero when a regression is detected") do
            options["fail_on_regression"] = "true"
          end
        end

        parser.on("benchmark", "Run built-in benchmarks") do
          command = "benchmark"

          parser.on("--suite SUITE", "Benchmark suite to run") do |suite|
            options["suite"] = suite
          end

          parser.on("--iterations N", "Number of iterations") do |n|
            options["iterations"] = n
          end

          parser.on("--max-retained-bytes-per-atom BYTES", "Fail when retained live bytes per atom exceed BYTES (memory suite only)") do |bytes|
            options["max_retained_bytes_per_atom"] = bytes
          end

          parser.on("--max-allocated-bytes-per-atom BYTES", "Fail when allocated bytes per atom exceed BYTES (memory suite only)") do |bytes|
            options["max_allocated_bytes_per_atom"] = bytes
          end

          parser.on("--format FORMAT", "Benchmark output format (text, json)") do |format|
            options["format"] = format
          end

          parser.on("--output FILE", "Write the JSON benchmark report to FILE") do |file|
            options["output"] = file
          end

          parser.on("--baseline FILE", "Compare the memory result against a baseline JSON report") do |file|
            options["baseline"] = file
          end

          parser.on("--max-regression-percent PERCENT", "Maximum allowed regression against the baseline (default: 5)") do |percent|
            options["max_regression_percent"] = percent
          end

          parser.on("--fail-on-regression", "Exit non-zero when the baseline comparison regresses") do
            options["fail_on_regression"] = "true"
          end

          parser.on("--comparison-output FILE", "Write the baseline comparison as a JSON artifact") do |file|
            options["comparison_output"] = file
          end
        end

        parser.on("report", "Generate performance report") do
          command = "report"

          parser.on("--template TEMPLATE", "Report template") do |template|
            options["template"] = template
          end

          parser.on("--period DAYS", "Report period in days") do |days|
            options["period"] = days
          end
        end

        parser.on("-v", "--verbose", "Verbose output") do
          @verbose = true
        end

        parser.on("-h", "--help", "Show this help") do
          help_requested = true
        end

        parser.on("--version", "Show version information") do
          version_requested = true
        end
      end

      begin
        parser.parse(args)

        if help_requested
          puts parser
          return 0
        end

        if version_requested
          show_version
          return 0
        end

        if command.empty?
          puts parser
          return 1
        end

        execute_command(command, options) ? 0 : 1
      rescue ex : OptionParser::InvalidOption
        puts "Error: #{ex.message}".colorize(:red)
        puts parser
        1
      rescue ex
        puts "Error: #{ex.message}".colorize(:red)
        1
      end
    end

    private def execute_command(command : String, options : Hash(String, String)) : Bool
      case command
      when "profile"
        run_profiling_session(options)
      when "analyze"
        analyze_profiling_data(options)
      when "monitor"
        start_monitoring(options)
        true
      when "optimize"
        generate_optimizations(options)
      when "compare"
        compare_performance(options)
      when "benchmark"
        run_benchmarks(options)
      when "report"
        generate_report(options)
      else
        puts "Unknown command: #{command}".colorize(:red)
        false
      end
    end

    private def run_profiling_session(options : Hash(String, String)) : Bool
      puts "🚀 Starting Performance Profiling Session".colorize(:green)

      duration = options["duration"]?.try(&.to_i?) || 60
      output_file = options["output"]? || "profile_#{Time.utc.to_unix}.#{@output_format}"

      PerformanceProfiler.start_session

      puts "Profiling for #{duration} seconds..."
      puts "Press Ctrl+C to stop early"

      # Example profiling - in real usage, this would profile the actual application
      start_time = Time.instant

      while (Time.instant - start_time).total_seconds < duration
        # Simulate some work to profile
        PerformanceProfiler.profile("example_computation") do
          result = 0
          1000.times { |i| result += i * i }
          result
        end

        PerformanceProfiler.profile("example_memory_allocation") do
          large_array = Array(Int32).new(1000) { |i| i }
          large_array.sum
        end

        sleep 0.1.seconds
      end

      session = PerformanceProfiler.end_session

      if session
        save_profiling_results(session, output_file)
        puts "Profiling complete! Results saved to #{output_file}".colorize(:green)

        if @verbose
          puts PerformanceProfiler.generate_report(session)
        end
        true
      else
        puts "Error: No profiling session data available".colorize(:red)
        false
      end
    end

    private def analyze_profiling_data(options : Hash(String, String)) : Bool
      puts "🔍 Analyzing Profiling Data".colorize(:blue)

      input_file = options["input"]?
      unless input_file && File.exists?(input_file)
        puts "Error: Input file not found or not specified".colorize(:red)
        return false
      end

      puts "Loading profiling data from #{input_file}..."
      session = load_session(input_file)
      return false unless session

      @regression_detector = PerformanceRegression.new

      if baseline_file = options["baseline"]?
        puts "Performing regression analysis against baseline: #{baseline_file}"
        baseline = load_session(baseline_file)
        return false unless baseline
        regressions = @regression_detector.not_nil!.compare_sessions(baseline, session)
        if regressions.empty?
          puts "✅ No regressions against baseline".colorize(:green)
        else
          puts @regression_detector.not_nil!.generate_regression_report(regressions)
        end
      else
        puts "No baseline specified, performing standalone analysis"
        print_session_summary(session)
      end

      puts "Analysis complete!".colorize(:green)
      true
    end

    private def start_monitoring(options : Hash(String, String))
      puts "📊 Starting Real-time Performance Monitoring".colorize(:cyan)

      port = options["port"]?.try(&.to_i?) || 8080
      interval = options["interval"]?.try(&.to_i?) || 1

      @monitor = PerformanceMonitor.new

      # Load custom alert rules if specified
      if alerts_file = options["alerts"]?
        load_alert_configuration(alerts_file)
      end

      puts "Starting dashboard on port #{port}..."
      @monitor.try(&.start_dashboard(port))

      puts "Starting monitoring with #{interval}s interval..."
      @monitor.try(&.start_monitoring(interval.seconds))

      puts "Performance monitoring active!".colorize(:green)
      puts "Dashboard: http://localhost:#{port}"
      puts "Press Ctrl+C to stop"

      # Keep the process running
      sleep
    end

    private def generate_optimizations(options : Hash(String, String)) : Bool
      puts "💡 Generating Optimization Recommendations".colorize(:yellow)

      input_file = options["input"]?
      unless input_file && File.exists?(input_file)
        puts "Error: Input file not found or not specified".colorize(:red)
        return false
      end

      min_priority = options["priority"]?.try(&.to_i?) || 0

      # Initialize optimization engine
      @optimization_engine = OptimizationEngine.new

      session = load_session(input_file)
      return false unless session

      recommendations = @optimization_engine.try(&.analyze_and_recommend(session)) || [] of OptimizationEngine::Recommendation

      # Filter by priority
      filtered_recommendations = recommendations.select { |r| r.priority >= min_priority }

      puts "Found #{filtered_recommendations.size} optimization opportunities".colorize(:green)

      if filtered_recommendations.any?
        report = @optimization_engine.try(&.generate_optimization_report(filtered_recommendations)) || ""
        puts report

        # Generate roadmap
        roadmap = @optimization_engine.try(&.get_optimization_roadmap(filtered_recommendations))
        if roadmap
          puts "\n🗺️ OPTIMIZATION ROADMAP:".colorize(:cyan)
          puts "=" * 30

          roadmap.each do |phase, recs|
            puts "\n#{phase}:".colorize(:yellow)
            recs.each_with_index do |rec, i|
              puts "  #{i + 1}. #{rec.function_name}: #{rec.optimization_strategy}"
            end
          end
        end
      else
        puts "No optimization opportunities found with priority >= #{min_priority}".colorize(:green)
      end
      true
    end

    private def compare_performance(options : Hash(String, String)) : Bool
      puts "⚖️ Comparing Performance Data".colorize(:magenta)

      baseline_file = options["baseline"]?
      current_file = options["current"]?

      unless baseline_file && current_file
        puts "Error: Both baseline and current files must be specified".colorize(:red)
        return false
      end

      unless File.exists?(baseline_file) && File.exists?(current_file)
        puts "Error: One or both files not found".colorize(:red)
        return false
      end

      threshold_arg = options["max_regression_percent"]?
      threshold = threshold_arg.try(&.to_f64?) || 5.0
      if threshold_arg && threshold.nil?
        puts "Error: --max-regression-percent must be a number".colorize(:red)
        return false
      end
      unless threshold.finite? && threshold >= 0.0
        puts "Error: --max-regression-percent must be a finite, non-negative number".colorize(:red)
        return false
      end

      baseline_content = File.read(baseline_file)
      current_content = File.read(current_file)
      baseline_benchmark = CogUtil::BenchmarkReport.benchmark_document?(baseline_content)
      current_benchmark = CogUtil::BenchmarkReport.benchmark_document?(current_content)
      if baseline_benchmark || current_benchmark
        unless baseline_benchmark && current_benchmark
          puts "Error: both files must be schema_version #{CogUtil::BenchmarkReport::SCHEMA_VERSION} memory benchmark reports".colorize(:red)
          return false
        end
        return compare_benchmark_reports(
          baseline_file,
          current_file,
          baseline_content,
          current_content,
          threshold,
          !options["fail_on_regression"]?.nil?
        )
      end

      if threshold_arg
        puts "Error: --max-regression-percent requires memory benchmark reports".colorize(:red)
        return false
      end

      puts "Comparing #{current_file} against baseline #{baseline_file}..."

      # Initialize regression detector
      @regression_detector = PerformanceRegression.new

      baseline = load_session_content(baseline_file, baseline_content)
      return false unless baseline
      current = load_session_content(current_file, current_content)
      return false unless current
      regressions = @regression_detector.not_nil!.compare_sessions(baseline, current)

      if regressions.any?
        report = @regression_detector.try(&.generate_regression_report(regressions)) || ""
        puts report

        # Summary
        critical = regressions.count(&.critical?)
        warnings = regressions.count { |r| r.warning? && !r.critical? }

        puts "\nComparison Summary:".colorize(:cyan)
        puts "  Critical Regressions: #{critical}"
        puts "  Warning Regressions: #{warnings}"
        puts "  Total Issues: #{regressions.size}"

        if options["fail_on_regression"]?
          puts "Failing because --fail-on-regression was requested".colorize(:red)
          return false
        end
      else
        puts "✅ No performance regressions detected!".colorize(:green)
      end
      true
    end

    private def compare_benchmark_reports(
      baseline_file : String,
      current_file : String,
      baseline_content : String,
      current_content : String,
      max_regression_percent : Float64,
      fail_on_regression : Bool,
    ) : Bool
      baseline = CogUtil::BenchmarkReport.parse(baseline_content)
      current = CogUtil::BenchmarkReport.parse(current_content)
      compare_benchmark_models(baseline, current, max_regression_percent, fail_on_regression, baseline_file, current_file)
    rescue ex : ArgumentError
      puts "Error: #{ex.message}".colorize(:red)
      false
    end

    private def compare_benchmark_models(
      baseline : CogUtil::BenchmarkReport,
      current : CogUtil::BenchmarkReport,
      max_regression_percent : Float64,
      fail_on_regression : Bool,
      baseline_label : String,
      current_label : String,
      comparison_output : String? = nil,
    ) : Bool
      comparisons = current.comparisons_against(baseline, max_regression_percent)

      puts "Comparing #{current_label} against benchmark baseline #{baseline_label}..."
      puts "  operation: #{current.operation} (#{current.atom_count} atoms, #{current.iterations} iterations)"
      puts "  max allowed regression: #{max_regression_percent.round(2)}%"
      puts "  duration: #{baseline.duration_ms.round(3)}ms -> #{current.duration_ms.round(3)}ms (informational)"

      comparisons.each do |comparison|
        change = comparison.change_percent
        change_text = change ? "#{change.round(2)}%" : "n/a (zero baseline)"
        status = comparison.regressed? ? "REGRESSED" : "ok"
        puts "  #{comparison.metric}: #{comparison.baseline.round(2)} -> #{comparison.current.round(2)} (#{change_text}) #{status}"
      end

      if comparison_output
        begin
          write_benchmark_comparison_json(
            comparison_output,
            baseline,
            current,
            comparisons,
            max_regression_percent,
            baseline_label,
            current_label,
            fail_on_regression
          )
          puts "Comparison artifact written to #{comparison_output}".colorize(:green)
        rescue ex : IO::Error
          puts "Error: could not write comparison artifact #{comparison_output}: #{ex.message}".colorize(:red)
          return false
        end
      end

      regressions = comparisons.select(&.regressed?)
      if regressions.any?
        puts "Memory benchmark regressions: #{regressions.size}".colorize(:red)
        if fail_on_regression
          puts "Failing because --fail-on-regression was requested".colorize(:red)
          return false
        end
      else
        puts "✅ No memory benchmark regressions detected!".colorize(:green)
      end
      true
    end

    private def write_benchmark_comparison_json(
      path : String,
      baseline : CogUtil::BenchmarkReport,
      current : CogUtil::BenchmarkReport,
      comparisons : Array(CogUtil::BenchmarkComparison),
      max_regression_percent : Float64,
      baseline_label : String,
      current_label : String,
      enforced : Bool,
    )
      File.open(path, "w") do |file|
        JSON.build(file) do |json|
          json.object do
            json.field "schema_version", 1
            json.field "generated_at", Time.utc.to_rfc3339
            json.field "baseline", baseline_label
            json.field "current", current_label
            json.field "operation", current.operation
            json.field "atom_count", current.atom_count
            json.field "iterations", current.iterations
            json.field "max_regression_percent", max_regression_percent
            json.field "duration_ms" do
              json.object do
                json.field "baseline", baseline.duration_ms
                json.field "current", current.duration_ms
              end
            end
            json.field "metrics" do
              json.array do
                comparisons.each do |comparison|
                  json.object do
                    json.field "metric", comparison.metric
                    json.field "baseline", comparison.baseline
                    json.field "current", comparison.current
                    json.field "change_percent", comparison.change_percent
                    json.field "regressed", comparison.regressed?
                  end
                end
              end
            end
            json.field "regressions", comparisons.count(&.regressed?)
            json.field "passed", !comparisons.any?(&.regressed?)
            json.field "enforced", enforced
          end
        end
      end
    end

    private def run_benchmarks(options : Hash(String, String)) : Bool
      puts "🏃 Running Performance Benchmarks".colorize(:blue)

      suite = options["suite"]? || "all"
      iterations = options["iterations"]?.try(&.to_i?) || 10
      iterations = 1 if iterations < 1
      format = options["format"]? || "text"
      output = options["output"]?
      retained_arg = options["max_retained_bytes_per_atom"]?
      max_retained = retained_arg.try(&.to_f64?)
      allocated_arg = options["max_allocated_bytes_per_atom"]?
      max_allocated = allocated_arg.try(&.to_f64?)
      baseline_file = options["baseline"]?
      comparison_output = options["comparison_output"]?
      threshold_arg = options["max_regression_percent"]?
      threshold = threshold_arg.try(&.to_f64?) || 5.0

      if format != "text" && format != "json"
        puts "Error: --format must be text or json".colorize(:red)
        return false
      end

      if format == "json"
        if suite != "memory"
          puts "Error: --format json requires --suite memory".colorize(:red)
          return false
        end
        unless output
          puts "Error: --format json requires --output FILE".colorize(:red)
          return false
        end
      elsif output
        puts "Error: --output requires --format json".colorize(:red)
        return false
      end

      if retained_arg && max_retained.nil?
        puts "Error: --max-retained-bytes-per-atom must be a number".colorize(:red)
        return false
      end

      if allocated_arg && max_allocated.nil?
        puts "Error: --max-allocated-bytes-per-atom must be a number".colorize(:red)
        return false
      end

      if max_retained && !(max_retained.finite? && max_retained >= 0.0)
        puts "Error: --max-retained-bytes-per-atom must be a finite, non-negative number".colorize(:red)
        return false
      end

      if max_allocated && !(max_allocated.finite? && max_allocated >= 0.0)
        puts "Error: --max-allocated-bytes-per-atom must be a finite, non-negative number".colorize(:red)
        return false
      end

      if (max_retained || max_allocated) && suite != "memory" && suite != "all"
        puts "Error: memory budget flags require --suite memory or all".colorize(:red)
        return false
      end

      if threshold_arg && threshold.nil?
        puts "Error: --max-regression-percent must be a number".colorize(:red)
        return false
      end

      unless threshold.finite? && threshold >= 0.0
        puts "Error: --max-regression-percent must be a finite, non-negative number".colorize(:red)
        return false
      end

      if baseline_file
        if suite != "memory" && suite != "all"
          puts "Error: --baseline requires --suite memory or all".colorize(:red)
          return false
        end
        unless File.exists?(baseline_file)
          puts "Error: baseline file not found: #{baseline_file}".colorize(:red)
          return false
        end
      elsif threshold_arg || options["fail_on_regression"]?
        puts "Error: --max-regression-percent and --fail-on-regression require --baseline".colorize(:red)
        return false
      end

      if comparison_output
        unless baseline_file
          puts "Error: --comparison-output requires --baseline".colorize(:red)
          return false
        end
        if File.expand_path(comparison_output) == File.expand_path(baseline_file.not_nil!)
          puts "Error: --comparison-output must differ from --baseline".colorize(:red)
          return false
        end
        if output && File.expand_path(comparison_output) == File.expand_path(output)
          puts "Error: --comparison-output must differ from --output".colorize(:red)
          return false
        end
      end

      puts "Running benchmark suite: #{suite}"
      puts "Iterations: #{iterations}"

      # Run built-in benchmarks
      memory_result : MemoryProfiler::MemoryBenchmarkResult? = nil
      success = true
      capture_memory = format == "json" || !baseline_file.nil?
      case suite
      when "all"
        run_atomspace_benchmarks(iterations)
        run_pln_benchmarks(iterations)
        success, memory_result = run_memory_benchmarks(iterations, max_retained, max_allocated, capture_memory)
        run_concurrency_benchmarks(iterations)
      when "atomspace"
        run_atomspace_benchmarks(iterations)
      when "pln"
        run_pln_benchmarks(iterations)
      when "memory"
        success, memory_result = run_memory_benchmarks(iterations, max_retained, max_allocated, capture_memory)
      when "concurrent"
        run_concurrency_benchmarks(iterations)
      else
        puts "Unknown benchmark suite: #{suite}".colorize(:red)
        return false
      end

      if format == "json"
        if result = memory_result
          write_benchmark_json(output.not_nil!, result, iterations, max_retained, max_allocated)
        else
          puts "Error: no memory benchmark result to export".colorize(:red)
          return false
        end
      end

      if baseline_file
        if result = memory_result
          begin
            baseline = CogUtil::BenchmarkReport.parse(File.read(baseline_file))
            current = CogUtil::BenchmarkReport.new(
              schema_version: CogUtil::BenchmarkReport::SCHEMA_VERSION,
              suite: CogUtil::BenchmarkReport::SUITE,
              operation: result.operation,
              atom_count: result.atom_count,
              iterations: iterations,
              duration_ms: result.duration_ms,
              retained_bytes_per_atom: result.memory_per_atom,
              allocated_bytes_per_atom: result.allocated_per_atom
            ).validate!
            comparison_ok = compare_benchmark_models(
              baseline,
              current,
              threshold,
              !options["fail_on_regression"]?.nil?,
              baseline_file,
              output || "current run",
              comparison_output
            )
            success = false unless comparison_ok
          rescue ex : ArgumentError
            puts "Error: #{ex.message}".colorize(:red)
            return false
          rescue ex : JSON::ParseException
            puts "Error: baseline #{baseline_file} is not valid JSON: #{ex.message}".colorize(:red)
            return false
          end
        else
          puts "Error: no memory benchmark result to compare".colorize(:red)
          return false
        end
      end

      unless success
        puts "Benchmarks failed".colorize(:red)
        return false
      end

      puts "Benchmarks complete!".colorize(:green)
      true
    end

    private def generate_report(options : Hash(String, String)) : Bool
      puts "📄 Generating Performance Report".colorize(:green)

      template = options["template"]? || "comprehensive"
      period_days = options["period"]?.try(&.to_i?) || 7

      puts "Generating #{template} report for last #{period_days} days..."

      # Initialize components
      @regression_detector = PerformanceRegression.new
      @monitor = PerformanceMonitor.new

      # Generate comprehensive report
      report = String.build do |str|
        str << "CrystalCog Performance Report\n"
        str << "=" * 40 << "\n"
        str << "Period: Last #{period_days} days\n"
        str << "Generated: #{Time.utc}\n"
        str << "Template: #{template}\n\n"

        # Add monitoring report
        if monitor = @monitor
          str << monitor.generate_monitoring_report
          str << "\n"
        end

        # Add trend analysis
        str << generate_trend_analysis(period_days)
      end

      puts report

      # Save to file
      report_file = "performance_report_#{Time.utc.to_unix}.txt"
      File.write(report_file, report)
      puts "\nReport saved to #{report_file}".colorize(:green)
      true
    end

    private def save_profiling_results(session : PerformanceProfiler::Session, filename : String)
      case @output_format
      when "json"
        File.write(filename, session.to_export_json)
      when "html"
        html_report = generate_html_report(session)
        File.write(filename, html_report)
      else
        File.write(filename, PerformanceProfiler.generate_report(session))
      end
    end

    private def generate_html_report(session : PerformanceProfiler::Session) : String
      <<-HTML
      <!DOCTYPE html>
      <html>
      <head>
          <title>CrystalCog Performance Profile Report</title>
          <style>
              body { font-family: Arial, sans-serif; margin: 40px; line-height: 1.6; }
              .header { background: #34495e; color: white; padding: 20px; border-radius: 8px; }
              .metric { background: #ecf0f1; padding: 15px; margin: 10px 0; border-radius: 5px; }
              .metric-name { font-weight: bold; color: #2c3e50; }
              .metric-value { color: #e74c3c; font-size: 1.2em; }
              .recommendations { background: #fff3cd; padding: 20px; border-radius: 8px; margin: 20px 0; }
          </style>
      </head>
      <body>
          <div class="header">
              <h1>🚀 CrystalCog Performance Profile Report</h1>
              <p>Generated: #{Time.utc}</p>
              <p>Session Duration: #{session.session_duration.round(4)}s</p>
          </div>
          
          <h2>📊 Performance Metrics</h2>
          #{generate_metrics_html(session)}
          
          <div class="recommendations">
              <h2>💡 Recommendations</h2>
              <p>Based on the profiling data, consider reviewing functions with high execution times or frequent calls.</p>
              <p>Use the optimization engine for detailed recommendations.</p>
          </div>
      </body>
      </html>
      HTML
    end

    private def generate_metrics_html(session : PerformanceProfiler::Session) : String
      String.build do |str|
        session.all_metrics.each do |name, metrics|
          str << %(<div class="metric">)
          str << %(<div class="metric-name">#{name}</div>)
          str << %(<div class="metric-value">Total Time: #{metrics.wall_time.round(6)}s</div>)
          str << %(<div>Calls: #{metrics.call_count}</div>)
          str << %(<div>Memory Peak: #{format_bytes(metrics.memory_peak)}</div>)
          str << %(<div>Errors: #{metrics.errors}</div>)
          str << %(</div>)
        end
      end
    end

    private def format_bytes(bytes : UInt64) : String
      units = ["B", "KB", "MB", "GB"]
      size = bytes.to_f64
      unit_index = 0

      while size >= 1024 && unit_index < units.size - 1
        size /= 1024
        unit_index += 1
      end

      "#{size.round(2)} #{units[unit_index]}"
    end

    # Load a session saved with `--format json` (PerformanceProfiler.export_metrics).
    private def load_session(filename : String) : PerformanceProfiler::Session?
      unless File.exists?(filename)
        puts "Error: #{filename} not found".colorize(:red)
        return nil
      end
      load_session_content(filename, File.read(filename))
    end

    private def load_session_content(filename : String, content : String) : PerformanceProfiler::Session?
      session = PerformanceProfiler::Session.from_export(content)
      if session.all_metrics.empty?
        puts "Warning: #{filename} contains no metrics".colorize(:yellow)
      end
      session
    rescue ex : JSON::ParseException
      puts "Error: #{filename} is not a JSON profile (save it with --format json): #{ex.message}".colorize(:red)
      nil
    end

    private def print_session_summary(session : PerformanceProfiler::Session)
      metrics = session.all_metrics
      puts "Functions profiled: #{metrics.size}"
      puts "Session duration: #{session.session_duration.round(4)}s"
      metrics.to_a.sort_by { |_, m| -m.wall_time }.each do |name, m|
        avg_ms = m.call_count > 0 ? m.wall_time / m.call_count * 1000 : 0.0
        puts "  #{name}: #{m.call_count} calls, total #{(m.wall_time * 1000).round(3)}ms, avg #{avg_ms.round(3)}ms, errors #{m.errors}, peak #{format_bytes(m.memory_peak)}"
      end
    end

    # Alert rules file: JSON array (or {"rules": [...]}) of objects with
    # name, metric_pattern, threshold, comparison (gt|lt|eq), duration_seconds,
    # severity and optional enabled.
    private def load_alert_configuration(filename : String)
      puts "Loading alert configuration from #{filename}..."
      unless File.exists?(filename)
        puts "Error: #{filename} not found".colorize(:red)
        return
      end

      data = JSON.parse(File.read(filename))
      rules = data.as_a? || data.as_h?.try(&.["rules"]?).try(&.as_a?) || [] of JSON::Any
      loaded = 0
      rules.each do |rule|
        next unless rule.as_h?
        name = rule["name"]?.try(&.as_s?)
        pattern = rule["metric_pattern"]?.try(&.as_s?)
        threshold = rule["threshold"]?.try { |t| t.as_f? || t.as_i64?.try(&.to_f64) }
        unless name && pattern && threshold
          puts "  Skipping rule without name/metric_pattern/threshold: #{rule.to_json}".colorize(:yellow)
          next
        end
        seconds = rule["duration_seconds"]?.try { |d| d.as_f? || d.as_i64?.try(&.to_f64) } || 0.0
        @monitor.try &.add_alert_rule(
          name, pattern, threshold,
          rule["comparison"]?.try(&.as_s?) || "gt",
          seconds.seconds,
          rule["severity"]?.try(&.as_s?) || "warning",
          rule["enabled"]?.try(&.as_bool?) != false
        )
        loaded += 1
      end
      puts "Alert configuration loaded: #{loaded} rule(s)".colorize(:green)
    rescue ex : JSON::ParseException
      puts "Error: invalid alert configuration #{filename}: #{ex.message}".colorize(:red)
    end

    # Run `iterations` timed samples of `block` and print the mean.
    private def time_samples(label : String, iterations : Int32, &block : Int32 ->)
      iterations = 1 if iterations < 1
      total = 0.0
      iterations.times do |i|
        start = Time.instant
        block.call(i)
        total += (Time.instant - start).total_seconds
        step = Math.max(iterations // 10, 1)
        if @verbose && (i + 1) % step == 0
          puts "  Progress: #{((i + 1).to_f / iterations * 100).round(1)}%"
        end
      end
      puts "  #{label}: #{(total / iterations * 1000).round(3)}ms per iteration".colorize(:green)
    end

    # Store-shaped workload (no AtomSpace dependency in cogutil): intern
    # names, index by type, and walk an outgoing-set map like links do.
    private def run_atomspace_benchmarks(iterations : Int32)
      puts "Running AtomSpace benchmarks (#{iterations} iterations)...".colorize(:blue)
      time_samples("insert+index+lookup of 1000 atoms", iterations) do |i|
        by_name = Hash(String, UInt64).new
        by_outgoing = Hash(Array(UInt64), UInt64).new
        1000.times do |j|
          handle = (i * 1000 + j).to_u64
          by_name["concept_#{j}"] = handle
          by_outgoing[[handle, handle &+ 1]] = handle if j.even?
        end
        1000.times { |j| by_name["concept_#{j}"]? }
      end
    end

    # PLN deduction strength/confidence formula over chains of truth values.
    private def run_pln_benchmarks(iterations : Int32)
      puts "Running PLN reasoning benchmarks (#{iterations} iterations)...".colorize(:blue)
      rng = Random.new(42)
      acc = 0.0
      time_samples("10000 deduction steps", iterations) do
        s_ab, s_bc, s_b, s_c = rng.rand, rng.rand, rng.rand(0.01..0.99), rng.rand
        10000.times do
          s_ac = s_ab * s_bc + (1.0 - s_ab) * (s_c - s_b * s_bc) / (1.0 - s_b)
          s_ab = s_ac.clamp(0.0, 1.0)
          acc += s_ab
        end
      end
      puts "  checksum: #{acc.round(6)}" if @verbose
    end

    private def run_memory_benchmarks(iterations : Int32, max_retained : Float64? = nil, max_allocated : Float64? = nil, capture : Bool = false) : {Bool, MemoryProfiler::MemoryBenchmarkResult?}
      puts "Running memory allocation benchmarks (#{iterations} iterations)...".colorize(:blue)
      before = GC.stats.total_bytes
      time_samples("allocate 10000 small objects", iterations) do
        arrays = Array(Array(Int32)).new(10000) { |k| [k, k + 1, k + 2] }
        arrays.size
      end
      allocated = GC.stats.total_bytes - before
      puts "  Allocated #{format_bytes(allocated.to_u64)} total".colorize(:green)

      return {true, nil} unless max_retained || max_allocated || capture

      atom_count = 1000
      result = MemoryProfiler.benchmark_memory("retained_hash_#{atom_count}") do
        table = Hash(String, UInt64).new
        atom_count.times { |k| table["concept_#{k}"] = k.to_u64 }
        table
      end

      puts "  Retained live bytes per atom: #{result.memory_per_atom.round(2)}" +
           (max_retained ? " (budget: #{max_retained.round(2)})" : "")
      puts "  Allocated bytes per atom: #{result.allocated_per_atom.round(2)}" +
           (max_allocated ? " (budget: #{max_allocated.round(2)})" : "")

      retained_met = if budget = max_retained
                       MemoryProfiler.memory_budget_met?(result, budget)
                     else
                       true
                     end
      allocated_met = if budget = max_allocated
                        MemoryProfiler.allocation_budget_met?(result, budget)
                      else
                        true
                      end

      if retained_met && allocated_met
        puts "  Memory budgets met".colorize(:green)
        {true, result}
      else
        exceeded = [] of String
        exceeded << "retained" unless retained_met
        exceeded << "allocated" unless allocated_met
        puts "  Memory budget exceeded: #{exceeded.join(", ")}".colorize(:red)
        {false, result}
      end
    end

    private def write_benchmark_json(path : String, result : MemoryProfiler::MemoryBenchmarkResult, iterations : Int32, max_retained : Float64?, max_allocated : Float64?)
      File.open(path, "w") do |file|
        JSON.build(file) do |json|
          json.object do
            json.field "schema_version", 1
            json.field "generated_at", Time.utc.to_rfc3339
            json.field "suite", "memory"
            json.field "iterations", iterations
            json.field "result" do
              json.object do
                json.field "operation", result.operation
                json.field "atom_count", result.atom_count
                json.field "duration_ms", result.duration_ms
                json.field "retained_bytes_per_atom", result.memory_per_atom
                json.field "allocated_bytes", result.allocated_bytes
                json.field "allocated_bytes_per_atom", result.allocated_per_atom
                json.field "retained_budget_bytes_per_atom", max_retained
                json.field "allocated_budget_bytes_per_atom", max_allocated
                if budget = max_retained
                  json.field "retained_budget_met", MemoryProfiler.memory_budget_met?(result, budget)
                else
                  json.field "retained_budget_met", nil
                end
                if budget = max_allocated
                  json.field "allocated_budget_met", MemoryProfiler.allocation_budget_met?(result, budget)
                else
                  json.field "allocated_budget_met", nil
                end
              end
            end
          end
        end
      end
      puts "Benchmark report written to #{path}".colorize(:green)
    end

    private def run_concurrency_benchmarks(iterations : Int32)
      puts "Running concurrency benchmarks (#{iterations} iterations)...".colorize(:blue)
      time_samples("100 fibers x 100 channel messages", iterations) do
        channel = Channel(Int32).new(64)
        done = Channel(Nil).new
        100.times do
          spawn do
            100.times { |k| channel.send(k) }
            done.send(nil)
          end
        end
        spawn { 100.times { done.receive }; channel.close }
        while channel.receive?
        end
      end
    end

    private def generate_trend_analysis(days : Int32) : String
      String.build do |str|
        str << "📈 TREND ANALYSIS (Last #{days} days):\n"
        str << "-" * 40 << "\n"
        detector = @regression_detector || PerformanceRegression.new
        functions = detector.tracked_functions
        if functions.empty?
          str << "No historical samples recorded yet\n\n"
        else
          functions.each do |name|
            if trend = detector.get_trend_analysis(name, days)
              str << "• #{name}: time trend #{trend["time_trend"].round(4)}, memory trend #{trend["memory_trend"].round(2)}, samples #{trend["samples"].to_i}\n"
            else
              str << "• #{name}: fewer than 2 samples in window\n"
            end
          end
          str << "\n"
        end
      end
    end

    private def setup_signal_handlers
      # Windows has no POSIX signals (Signal#trap raises NotImplementedError)
      {% if flag?(:win32) %}
        return
      {% end %}

      Signal::INT.trap do
        puts "\n🛑 Profiling interrupted by user".colorize(:yellow)

        # Clean shutdown
        @monitor.try(&.stop_monitoring)
        @monitor.try(&.stop_dashboard)

        if session = PerformanceProfiler.end_session
          puts "Saving partial results..."
          save_profiling_results(session, "interrupted_profile_#{Time.utc.to_unix}.txt")
        end

        exit(0)
      end
    end

    private def show_version
      puts "CrystalCog Performance Profiling Tools"
      puts "Version: 1.0.0"
      puts "Crystal Version: #{Crystal::VERSION}"
      puts "Built: #{Time.utc}"
    end
  end
end

# Main entry point for CLI tool
if PROGRAM_NAME.includes?("profiling_cli")
  cli = CogUtil::ProfilingCLI.new
  cli.run(ARGV)
end
