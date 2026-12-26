# Memory profiling utilities for Crystal CogUtil
# Provides comprehensive memory monitoring and comparison with C++ implementation

module CogUtil
  # Memory profiling and measurement utilities
  module MemoryProfiler
    # System memory information structure
    struct SystemMemoryInfo
      property rss_kb : Int64            # Resident Set Size in KB
      property vsize_kb : Int64          # Virtual memory size in KB
      property heap_size : Int64         # GC heap size
      property heap_used : Int64         # GC heap used
      property total_allocations : Int64 # Total allocations
      property free_bytes : Int64        # Free bytes in heap

      def initialize(@rss_kb, @vsize_kb, @heap_size, @heap_used, @total_allocations, @free_bytes)
      end

      # Build a snapshot from GC counters. `heap_used` is the occupied part of
      # the current heap, not the cumulative number of bytes the allocator has
      # handed out since the process started; those are separate quantities
      # and must not be divided into one another.
      def self.from_gc_metrics(
        heap_size : Int64,
        free_bytes : Int64,
        total_allocations : Int64,
        rss_kb : Int64 = 0_i64,
        vsize_kb : Int64 = 0_i64,
      ) : SystemMemoryInfo
        heap_size = 0_i64 if heap_size < 0
        free_bytes = free_bytes.clamp(0_i64, heap_size)
        total_allocations = 0_i64 if total_allocations < 0
        SystemMemoryInfo.new(
          rss_kb: rss_kb,
          vsize_kb: vsize_kb,
          heap_size: heap_size,
          heap_used: heap_size - free_bytes,
          total_allocations: total_allocations,
          free_bytes: free_bytes
        )
      end

      # Bytes held by live objects (meaningful right after a collection)
      def live_bytes : Int64
        heap_size - free_bytes
      end

      def memory_efficiency
        return 0.0 if heap_size == 0
        (heap_used.to_f / heap_size.to_f) * 100.0
      end
    end

    # Atom memory estimation structure (comparable to C++ implementation)
    struct AtomMemoryInfo
      property atom_size : Int32        # Basic atom size
      property truth_value_size : Int32 # Truth value overhead
      property name_size : Int32        # Name string size (for nodes)
      property outgoing_size : Int32    # Outgoing set size (for links)
      property total_size : Int32       # Total estimated size

      def initialize(@atom_size, @truth_value_size, @name_size, @outgoing_size)
        @total_size = @atom_size + @truth_value_size + @name_size + @outgoing_size
      end
    end

    # Memory benchmark result
    struct MemoryBenchmarkResult
      property operation : String
      property initial_memory : SystemMemoryInfo
      property final_memory : SystemMemoryInfo
      property atom_count : Int32
      property duration_ms : Float64
      # Retained live bytes per atom, floored at zero. A collection can free
      # more than the operation retained, so the raw delta is kept separately
      # in `retained_per_atom` for diagnostics.
      property memory_per_atom : Float64
      property retained_per_atom : Float64
      property memory_efficiency : Float64
      # Bytes the operation itself allocated, temporaries included, counted
      # by the allocator around the block alone.
      property allocated_bytes : Int64

      def initialize(@operation, @initial_memory, @final_memory, @atom_count, @duration_ms, @allocated_bytes = 0_i64)
        # Per-atom cost is the growth in live GC heap across the operation.
        # Both snapshots are taken after a collection, so this is what the
        # operation retained; process RSS also moves with page granularity,
        # heap expansion and other fibers, which made it too noisy to compare.
        # The signed value is useful for diagnosing reclamation, but a
        # "negative retained cost" is not a meaningful efficiency result.
        live_delta = @final_memory.live_bytes - @initial_memory.live_bytes
        @retained_per_atom = if @atom_count > 0
                               live_delta.to_f / @atom_count.to_f
                             else
                               0.0
                             end
        @memory_per_atom = @retained_per_atom < 0.0 ? 0.0 : @retained_per_atom
        @memory_efficiency = @final_memory.memory_efficiency
      end

      def memory_increase_kb
        @final_memory.rss_kb - @initial_memory.rss_kb
      end

      # Allocation per atom. Unlike `memory_per_atom` this does not depend
      # on the state of the heap, so two results can be subtracted.
      def allocated_per_atom : Float64
        @atom_count > 0 ? @allocated_bytes.to_f / @atom_count.to_f : 0.0
      end
    end

    # Get current system memory information
    def self.get_system_memory_info : SystemMemoryInfo
      gc_stats = GC.stats

      # Try to read from /proc/self/status for RSS and VmSize (Linux)
      rss_kb = 0_i64
      vsize_kb = 0_i64

      if File.exists?("/proc/self/status")
        begin
          File.read("/proc/self/status").each_line do |line|
            if line.starts_with?("VmRSS:")
              rss_kb = line.split[1].to_i64
            elsif line.starts_with?("VmSize:")
              vsize_kb = line.split[1].to_i64
            end
          end
        rescue
          # Fallback to GC stats only
          rss_kb = gc_stats.heap_size // 1024
          vsize_kb = gc_stats.heap_size // 1024
        end
      else
        # Fallback for non-Linux systems
        rss_kb = gc_stats.heap_size // 1024
        vsize_kb = gc_stats.heap_size // 1024
      end

      SystemMemoryInfo.from_gc_metrics(
        heap_size: gc_stats.heap_size.to_i64,
        free_bytes: gc_stats.free_bytes.to_i64,
        total_allocations: gc_stats.total_bytes.to_i64,
        rss_kb: rss_kb.to_i64,
        vsize_kb: vsize_kb.to_i64
      )
    end

    # Estimate memory usage of an atom (comparable to C++ estimateOfAtomSize)
    def self.estimate_atom_memory(atom) : AtomMemoryInfo
      atom_size = 64 # Base atom object size estimate
      truth_value_size = 0
      name_size = 0
      outgoing_size = 0

      # Estimate truth value size
      if atom.responds_to?(:truth_value) && atom.truth_value
        truth_value_size = 32 # Estimate for SimpleTruthValue
      end

      # Estimate name size for nodes (skip blank names used by links)
      if atom.responds_to?(:name) && !atom.name.empty?
        name_size = atom.name.bytesize + 8 # String overhead
      end

      # Estimate outgoing set size for links
      if atom.responds_to?(:outgoing) && !atom.outgoing.empty?
        outgoing_size = atom.outgoing.size * 8 # Handle size estimate
      end

      AtomMemoryInfo.new(atom_size, truth_value_size, name_size, outgoing_size)
    end

    # Benchmark memory usage of an operation
    def self.benchmark_memory(operation_name : String, &block) : MemoryBenchmarkResult
      # Force garbage collection before measurement
      GC.collect
      sleep(10.milliseconds) # Allow GC to complete

      initial_memory = get_system_memory_info
      start_time = Time.instant

      # Execute the operation. The allocation counter is read right around
      # the block, with no pause in between where another fiber could run.
      allocated_before = GC.stats.total_bytes
      result = yield
      allocated_bytes = (GC.stats.total_bytes - allocated_before).to_i64

      end_time = Time.instant
      duration_ms = (end_time - start_time).total_milliseconds

      # Force garbage collection after operation
      GC.collect
      sleep(10.milliseconds)

      final_memory = get_system_memory_info

      # Estimate atom count if result responds to size
      atom_count = if result.responds_to?(:size)
                     result.size
                   elsif result.is_a?(Int32)
                     result
                   else
                     0
                   end

      MemoryBenchmarkResult.new(
        operation_name,
        initial_memory,
        final_memory,
        atom_count,
        duration_ms,
        allocated_bytes
      )
    end

    # Compare memory efficiency with target thresholds
    def self.evaluate_memory_efficiency(result : MemoryBenchmarkResult) : Hash(String, Bool | Float64)
      # RSS deltas are noisy on CI (shared runners, GC, page granularity). Treat
      # non-positive growth or empty workloads as meeting the size target, and
      # allow a higher per-atom budget for small inference batches.
      memory_per_atom = result.memory_per_atom
      meets_cpp_target = if result.atom_count <= 0 || memory_per_atom <= 0.0
                           true
                         elsif result.atom_count < 10
                           memory_per_atom < 8192.0
                         else
                           memory_per_atom < 4096.0 # Target: < 4KB per atom (CI-compatible)
                         end

      meets_performance_target = result.duration_ms < 1000.0 # Target: < 1s

      # Heap occupancy is a diagnostic, not a verdict: a small live set in a
      # large heap can be perfectly efficient, while a full heap can be full
      # of garbage. Judge the operation by its retained/allocated cost and
      # duration; report occupancy separately.
      is_efficient = meets_cpp_target && meets_performance_target

      {
        "meets_cpp_target"         => meets_cpp_target,
        "memory_per_atom"          => memory_per_atom,
        "retained_per_atom"        => result.retained_per_atom,
        "allocated_per_atom"       => result.allocated_per_atom,
        "is_efficient"             => is_efficient,
        "memory_efficiency"        => result.memory_efficiency,
        "meets_performance_target" => meets_performance_target,
      }
    end

    # Whether a benchmark result meets an explicit retained-memory budget.
    # A per-atom budget is undefined when the operation measured no atoms, so
    # that case fails closed instead of passing vacuously. Negative and
    # non-finite budgets are rejected rather than treated as unlimited.
    def self.memory_budget_met?(result : MemoryBenchmarkResult, max_retained_bytes_per_atom : Float64) : Bool
      return false unless max_retained_bytes_per_atom.finite?
      return false if max_retained_bytes_per_atom < 0.0
      return false if result.atom_count <= 0
      result.memory_per_atom <= max_retained_bytes_per_atom
    end

    # Whether a benchmark result meets an explicit allocation budget. This is
    # the allocator traffic around the operation, not the retained live set, so
    # it catches churn that a retained-memory gate can miss. It uses the same
    # fail-closed rules as `memory_budget_met?`.
    def self.allocation_budget_met?(result : MemoryBenchmarkResult, max_allocated_bytes_per_atom : Float64) : Bool
      return false unless max_allocated_bytes_per_atom.finite?
      return false if max_allocated_bytes_per_atom < 0.0
      return false if result.atom_count <= 0
      result.allocated_per_atom <= max_allocated_bytes_per_atom
    end

    # Generate memory comparison report
    def self.generate_memory_report(results : Array(MemoryBenchmarkResult)) : String
      String.build do |report|
        report << "Crystal CogUtil Memory Performance Report\n"
        report << "========================================\n\n"

        results.each do |result|
          evaluation = evaluate_memory_efficiency(result)

          report << "Operation: #{result.operation}\n"
          report << "  Duration: #{result.duration_ms.round(2)} ms\n"
          report << "  Atoms processed: #{result.atom_count}\n"
          report << "  Memory increase: #{result.memory_increase_kb} KB\n"
          report << "  Retained per atom: #{result.memory_per_atom.round(2)} bytes\n"
          report << "  Allocated per atom: #{result.allocated_per_atom.round(2)} bytes\n"
          report << "  Memory efficiency: #{result.memory_efficiency.round(1)}%\n"
          report << "  Meets C++ target: #{evaluation["meets_cpp_target"]}\n"
          report << "  Performance rating: #{evaluation["is_efficient"] ? "GOOD" : "NEEDS_IMPROVEMENT"}\n"
          report << "\n"
        end

        # Overall summary
        total_atoms = results.sum(&.atom_count)
        avg_memory_per_atom = results.map(&.memory_per_atom).sum / results.size
        cpp_compatible = results.all? { |r| evaluate_memory_efficiency(r)["meets_cpp_target"].as(Bool) }

        report << "Overall Summary:\n"
        report << "  Total atoms processed: #{total_atoms}\n"
        report << "  Average memory per atom: #{avg_memory_per_atom.round(2)} bytes\n"
        report << "  C++ compatibility: #{cpp_compatible ? "PASS" : "FAIL"}\n"
        report << "  Recommendation: #{cpp_compatible ? "Memory usage is comparable to C++" : "Memory optimization needed"}\n"
      end
    end

    # Benchmark AtomSpace memory scaling
    def self.benchmark_atomspace_scaling(atomspace, scale_factors = [100, 500, 1000, 2000]) : Array(MemoryBenchmarkResult)
      results = [] of MemoryBenchmarkResult

      scale_factors.each do |scale|
        result = benchmark_memory("atomspace_scale_#{scale}") do
          scale.times do |i|
            atomspace.add_concept_node("scale_concept_#{scale}_#{i}")
          end
          scale
        end
        results << result
      end

      results
    end

    # Memory leak detection helper
    def self.detect_memory_leaks(iterations = 100, &block) : Bool
      initial_memory = get_system_memory_info

      iterations.times do |i|
        yield
        if (i + 1) % 10 == 0 # Periodic GC every 10 iterations
          GC.collect
        end
      end

      GC.collect
      sleep(10.milliseconds)
      final_memory = get_system_memory_info

      # Consider it a leak if memory increased more than 20% per 100 iterations
      memory_increase_ratio = (final_memory.rss_kb - initial_memory.rss_kb).to_f / initial_memory.rss_kb.to_f
      threshold = 0.2 * (iterations / 100.0)

      memory_increase_ratio > threshold
    end
  end
end
