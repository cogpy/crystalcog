require "spec"
require "../../src/cogutil/memory_profiler"
require "../../src/atomspace/atomspace"

# Unit coverage for CogUtil::MemoryProfiler
describe CogUtil::MemoryProfiler do
  describe "SystemMemoryInfo" do
    it "stores memory fields and computes efficiency" do
      info = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        rss_kb: 1000_i64,
        vsize_kb: 2000_i64,
        heap_size: 500_i64,
        heap_used: 250_i64,
        total_allocations: 250_i64,
        free_bytes: 250_i64
      )

      info.rss_kb.should eq(1000)
      info.vsize_kb.should eq(2000)
      info.heap_size.should eq(500)
      info.heap_used.should eq(250)
      info.memory_efficiency.should eq(50.0)
      info.live_bytes.should eq(250)
    end

    it "returns zero efficiency when heap size is zero" do
      info = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64
      )
      info.memory_efficiency.should eq(0.0)
    end

    it "derives occupied heap from heap size and free bytes, keeping allocations separate" do
      info = CogUtil::MemoryProfiler::SystemMemoryInfo.from_gc_metrics(
        heap_size: 500_i64,
        free_bytes: 250_i64,
        total_allocations: 10_000_i64,
        rss_kb: 1000_i64,
        vsize_kb: 2000_i64
      )

      info.heap_used.should eq(250)
      info.live_bytes.should eq(250)
      info.total_allocations.should eq(10_000)
      info.memory_efficiency.should eq(50.0)
    end

    it "clamps free bytes to the heap and never reports negative live bytes" do
      info = CogUtil::MemoryProfiler::SystemMemoryInfo.from_gc_metrics(
        heap_size: 100_i64,
        free_bytes: 150_i64,
        total_allocations: 500_i64
      )

      info.heap_used.should eq(0)
      info.live_bytes.should eq(0)
      info.free_bytes.should eq(100)
      info.memory_efficiency.should eq(0.0)
    end
  end

  describe "AtomMemoryInfo" do
    it "sums component sizes into total_size" do
      info = CogUtil::MemoryProfiler::AtomMemoryInfo.new(64, 32, 16, 8)
      info.atom_size.should eq(64)
      info.truth_value_size.should eq(32)
      info.name_size.should eq(16)
      info.outgoing_size.should eq(8)
      info.total_size.should eq(120)
    end
  end

  describe "MemoryBenchmarkResult" do
    it "computes memory_per_atom and memory_increase_kb" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      # Live heap grows from 80 to 2128 bytes
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1002_i64, 2000_i64, 2200_i64, 90_i64, 90_i64, 72_i64
      )

      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "create_atoms",
        initial,
        final,
        2,
        12.5
      )

      result.operation.should eq("create_atoms")
      result.atom_count.should eq(2)
      result.duration_ms.should eq(12.5)
      result.memory_increase_kb.should eq(2)
      # 2048 live bytes / 2 atoms = 1024 bytes/atom
      result.memory_per_atom.should eq(1024.0)
      result.retained_per_atom.should eq(1024.0)
      result.memory_efficiency.should eq(final.memory_efficiency)
    end

    it "floors negative retained growth at zero and keeps the signed delta" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 1000_i64, 1000_i64, 10_000_i64, 0_i64
      )
      # The operation ends with 500 fewer live bytes than it started with.
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 1000_i64, 500_i64, 12_000_i64, 500_i64
      )

      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "reclaiming_op",
        initial,
        final,
        10,
        5.0,
        2_000_i64
      )

      result.retained_per_atom.should eq(-50.0)
      result.memory_per_atom.should eq(0.0)
      result.allocated_per_atom.should eq(200.0)
    end

    it "reports what the operation allocated per atom" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 50_i64, 25_i64, 25_i64, 25_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new("alloc", memory, memory, 4, 1.0, 1024_i64)
      result.allocated_bytes.should eq(1024)
      result.allocated_per_atom.should eq(256.0)
      # Not given: nothing counted, and no division by a zero atom count.
      CogUtil::MemoryProfiler::MemoryBenchmarkResult.new("none", memory, memory, 0, 1.0).allocated_per_atom.should eq(0.0)

      measured = CogUtil::MemoryProfiler.benchmark_memory("strings") do
        Array.new(100) { |i| "value #{i}" * 10 }
      end
      measured.atom_count.should eq(100)
      measured.allocated_bytes.should be >= 100 * 80
    end

    it "returns zero memory_per_atom when atom_count is zero" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 50_i64, 25_i64, 25_i64, 25_i64
      )
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        110_i64, 200_i64, 50_i64, 30_i64, 30_i64, 20_i64
      )

      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "noop",
        initial,
        final,
        0,
        1.0
      )

      result.memory_per_atom.should eq(0.0)
      result.memory_increase_kb.should eq(10)
    end
  end

  describe ".get_system_memory_info" do
    it "returns non-negative system memory stats" do
      info = CogUtil::MemoryProfiler.get_system_memory_info

      info.should be_a(CogUtil::MemoryProfiler::SystemMemoryInfo)
      info.rss_kb.should be >= 0
      info.vsize_kb.should be >= 0
      info.heap_size.should be >= 0
      info.heap_used.should be >= 0
      info.free_bytes.should be >= 0
      info.total_allocations.should be >= 0
      info.memory_efficiency.should be >= 0.0
    end
  end

  describe ".estimate_atom_memory" do
    it "estimates memory for a concept node including name and truth value" do
      atomspace = AtomSpace::AtomSpace.new
      node = atomspace.add_concept_node("memory_test_node")
      node.truth_value = AtomSpace::SimpleTruthValue.new(0.8, 0.9)

      estimate = CogUtil::MemoryProfiler.estimate_atom_memory(node)

      estimate.atom_size.should eq(64)
      estimate.truth_value_size.should eq(32)
      estimate.name_size.should eq("memory_test_node".bytesize + 8)
      estimate.outgoing_size.should eq(0)
      estimate.total_size.should eq(
        estimate.atom_size + estimate.truth_value_size + estimate.name_size + estimate.outgoing_size
      )
    end

    it "estimates memory for a link including outgoing set" do
      atomspace = AtomSpace::AtomSpace.new
      a = atomspace.add_concept_node("a")
      b = atomspace.add_concept_node("b")
      link = atomspace.add_inheritance_link(a, b)

      estimate = CogUtil::MemoryProfiler.estimate_atom_memory(link)

      estimate.atom_size.should eq(64)
      estimate.name_size.should eq(0) # Links expose a blank name; no name overhead
      estimate.outgoing_size.should eq(link.outgoing.size * 8)
      estimate.total_size.should be > estimate.atom_size
    end
  end

  describe ".benchmark_memory" do
    it "benchmarks a block that returns an Int32 atom count" do
      result = CogUtil::MemoryProfiler.benchmark_memory("int_count_op") do
        5
      end

      result.operation.should eq("int_count_op")
      result.atom_count.should eq(5)
      result.duration_ms.should be >= 0.0
      result.initial_memory.should be_a(CogUtil::MemoryProfiler::SystemMemoryInfo)
      result.final_memory.should be_a(CogUtil::MemoryProfiler::SystemMemoryInfo)
    end

    it "benchmarks a block that returns a sized collection" do
      result = CogUtil::MemoryProfiler.benchmark_memory("array_op") do
        Array(Int32).new(3) { |i| i }
      end

      result.atom_count.should eq(3)
      result.operation.should eq("array_op")
    end

    it "uses zero atom count when the block result has no size" do
      result = CogUtil::MemoryProfiler.benchmark_memory("bool_op") do
        true
      end

      result.atom_count.should eq(0)
      result.memory_per_atom.should eq(0.0)
    end
  end

  describe ".evaluate_memory_efficiency" do
    it "treats empty workloads as meeting the C++ target" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "empty", initial, final, 0, 10.0
      )

      evaluation = CogUtil::MemoryProfiler.evaluate_memory_efficiency(result)

      evaluation["meets_cpp_target"].should eq(true)
      evaluation["memory_per_atom"].should eq(0.0)
      evaluation["retained_per_atom"].should eq(0.0)
      evaluation["allocated_per_atom"].should eq(0.0)
      evaluation["meets_performance_target"].should eq(true)
      evaluation["is_efficient"].should eq(true)
      evaluation["memory_efficiency"].should eq(result.memory_efficiency)
    end

    it "allows a higher per-atom budget for small batches" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      # 4096 live bytes for 2 atoms => 2048 bytes/atom (under 8192 small-batch limit)
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1004_i64, 2000_i64, 4200_i64, 90_i64, 90_i64, 24_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "small_batch", initial, final, 2, 5.0
      )

      evaluation = CogUtil::MemoryProfiler.evaluate_memory_efficiency(result)
      evaluation["meets_cpp_target"].should eq(true)
      evaluation["memory_per_atom"].should eq(2048.0)
      evaluation["retained_per_atom"].should eq(2048.0)
      evaluation["allocated_per_atom"].should eq(0.0)
    end

    it "flags slow operations as missing the performance target" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        100_i64, 200_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "slow", initial, final, 0, 1500.0
      )

      evaluation = CogUtil::MemoryProfiler.evaluate_memory_efficiency(result)
      evaluation["meets_performance_target"].should eq(false)
      evaluation["is_efficient"].should eq(false)
    end

    it "does not use heap occupancy as the efficiency verdict" do
      # Both snapshots hold 200 live bytes in a 1000-byte heap: 20% occupancy.
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 1000_i64, 200_i64, 10_000_i64, 800_i64
      )
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 1000_i64, 200_i64, 12_000_i64, 800_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "low_occupancy", initial, final, 2, 5.0, 1024_i64
      )

      evaluation = CogUtil::MemoryProfiler.evaluate_memory_efficiency(result)

      evaluation["memory_efficiency"].should eq(20.0)
      evaluation["meets_cpp_target"].should eq(true)
      evaluation["meets_performance_target"].should eq(true)
      evaluation["is_efficient"].should eq(true)
    end

    it "flags an operation over the per-atom budget as inefficient" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 20_i64, 80_i64, 80_i64
      )
      # 10 atoms retain 50,000 bytes: 5,000 bytes/atom, over the 4 KiB target.
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 50_100_i64, 50_000_i64, 50_000_i64, 100_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "over_budget", initial, final, 10, 5.0, 60_000_i64
      )

      evaluation = CogUtil::MemoryProfiler.evaluate_memory_efficiency(result)

      evaluation["meets_cpp_target"].should eq(false)
      evaluation["is_efficient"].should eq(false)
    end
  end

  describe ".memory_budget_met?" do
    it "passes at or under an explicit retained-memory budget" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      # Live heap grows by 2048 bytes for 2 atoms: 1024 bytes/atom.
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1002_i64, 2000_i64, 2200_i64, 90_i64, 90_i64, 72_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "within_budget", initial, final, 2, 5.0
      )

      CogUtil::MemoryProfiler.memory_budget_met?(result, 1024.0).should be_true
      CogUtil::MemoryProfiler.memory_budget_met?(result, 1023.9).should be_false
    end

    it "fails closed when the operation measured no atoms" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "no_atoms", memory, memory, 0, 5.0
      )

      CogUtil::MemoryProfiler.memory_budget_met?(result, 4096.0).should be_false
    end

    it "rejects negative and non-finite budgets" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "valid", memory, memory, 1, 5.0
      )

      CogUtil::MemoryProfiler.memory_budget_met?(result, -1.0).should be_false
      CogUtil::MemoryProfiler.memory_budget_met?(result, Float64::NAN).should be_false
      CogUtil::MemoryProfiler.memory_budget_met?(result, Float64::INFINITY).should be_false
    end
  end

  describe ".allocation_budget_met?" do
    it "passes at or under an explicit allocation budget" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      # 2048 allocated bytes for 2 atoms: 1024 bytes/atom.
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "allocated", memory, memory, 2, 5.0, 2048_i64
      )

      CogUtil::MemoryProfiler.allocation_budget_met?(result, 1024.0).should be_true
      CogUtil::MemoryProfiler.allocation_budget_met?(result, 1023.9).should be_false
    end

    it "fails closed when the operation measured no atoms" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "no_atoms", memory, memory, 0, 5.0, 2048_i64
      )

      CogUtil::MemoryProfiler.allocation_budget_met?(result, 4096.0).should be_false
    end

    it "rejects negative and non-finite budgets" do
      memory = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      result = CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
        "valid", memory, memory, 1, 5.0, 512_i64
      )

      CogUtil::MemoryProfiler.allocation_budget_met?(result, -1.0).should be_false
      CogUtil::MemoryProfiler.allocation_budget_met?(result, Float64::NAN).should be_false
      CogUtil::MemoryProfiler.allocation_budget_met?(result, Float64::INFINITY).should be_false
    end
  end

  describe ".generate_memory_report" do
    it "builds a human-readable report with summary" do
      initial = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1000_i64, 2000_i64, 100_i64, 80_i64, 80_i64, 20_i64
      )
      final = CogUtil::MemoryProfiler::SystemMemoryInfo.new(
        1001_i64, 2000_i64, 100_i64, 90_i64, 90_i64, 10_i64
      )
      results = [
        CogUtil::MemoryProfiler::MemoryBenchmarkResult.new(
          "report_op", initial, final, 10, 3.25
        ),
      ]

      report = CogUtil::MemoryProfiler.generate_memory_report(results)

      report.should contain("Crystal CogUtil Memory Performance Report")
      report.should contain("Operation: report_op")
      report.should contain("Atoms processed: 10")
      report.should contain("Overall Summary:")
      report.should contain("Total atoms processed: 10")
      report.should contain("C++ compatibility:")
      report.should contain("Recommendation:")
    end
  end

  describe ".benchmark_atomspace_scaling" do
    it "returns one result per scale factor" do
      atomspace = AtomSpace::AtomSpace.new
      scale_factors = [5, 10]

      results = CogUtil::MemoryProfiler.benchmark_atomspace_scaling(atomspace, scale_factors)

      results.size.should eq(2)
      results[0].operation.should eq("atomspace_scale_5")
      results[0].atom_count.should eq(5)
      results[1].operation.should eq("atomspace_scale_10")
      results[1].atom_count.should eq(10)
      atomspace.size.should be >= 15
    end
  end

  describe ".detect_memory_leaks" do
    it "returns a boolean for a lightweight workload" do
      has_leak = CogUtil::MemoryProfiler.detect_memory_leaks(20) do
        # Allocate and drop a small temporary array
        Array(Int32).new(10) { |i| i }.sum
      end

      has_leak.should be_a(Bool)
    end

    it "does not flag short-lived allocations as leaks" do
      has_leak = CogUtil::MemoryProfiler.detect_memory_leaks(30) do
        Array(Int32).new(8) { |i| i }.sum
      end

      has_leak.should be_false
    end
  end
end
