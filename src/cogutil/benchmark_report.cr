require "json"

module CogUtil
  # A parsed `profiler benchmark --format json` memory report.
  #
  # Only schema version 1 memory reports are accepted. Parsing is deliberately
  # strict: a malformed or incomplete report must not be compared as if it were
  # a valid baseline.
  class BenchmarkReport
    SCHEMA_VERSION = 1
    SUITE          = "memory"

    getter schema_version : Int32
    getter suite : String
    getter operation : String
    getter atom_count : Int32
    getter iterations : Int32
    getter duration_ms : Float64
    getter retained_bytes_per_atom : Float64
    getter allocated_bytes_per_atom : Float64

    def initialize(
      @schema_version : Int32,
      @suite : String,
      @operation : String,
      @atom_count : Int32,
      @iterations : Int32,
      @duration_ms : Float64,
      @retained_bytes_per_atom : Float64,
      @allocated_bytes_per_atom : Float64,
    )
    end

    # True when the document claims to be a benchmark report, even if its
    # schema is unsupported. This lets the CLI distinguish "not a benchmark
    # report" from "a benchmark report this version cannot read".
    def self.benchmark_document?(content : String) : Bool
      data = JSON.parse(content)
      hash = data.as_h?
      return false unless hash
      hash.has_key?("schema_version") || hash.has_key?("suite")
    rescue JSON::ParseException
      false
    end

    def self.parse(content : String) : self
      data = JSON.parse(content)
      hash = data.as_h?
      raise ArgumentError.new("benchmark report must be a JSON object") unless hash

      schema = integer(hash["schema_version"]?, "schema_version")
      unless schema == SCHEMA_VERSION
        raise ArgumentError.new("unsupported benchmark schema_version #{schema}; expected #{SCHEMA_VERSION}")
      end

      suite = string(hash["suite"]?, "suite")
      unless suite == SUITE
        raise ArgumentError.new("unsupported benchmark suite #{suite.inspect}; expected #{SUITE.inspect}")
      end

      result = hash["result"]?
      result_hash = result.try(&.as_h?)
      raise ArgumentError.new("benchmark report is missing the result object") unless result_hash

      report = new(
        schema_version: schema,
        suite: suite,
        operation: string(result_hash["operation"]?, "result.operation"),
        atom_count: integer(result_hash["atom_count"]?, "result.atom_count"),
        iterations: integer(hash["iterations"]?, "iterations"),
        duration_ms: number(result_hash["duration_ms"]?, "result.duration_ms"),
        retained_bytes_per_atom: number(result_hash["retained_bytes_per_atom"]?, "result.retained_bytes_per_atom"),
        allocated_bytes_per_atom: number(result_hash["allocated_bytes_per_atom"]?, "result.allocated_bytes_per_atom")
      )
      report.validate!
      report
    end

    def validate!
      raise ArgumentError.new("result.operation must not be empty") if @operation.empty?
      raise ArgumentError.new("result.atom_count must be greater than zero") unless @atom_count > 0
      raise ArgumentError.new("iterations must be greater than zero") unless @iterations > 0
      raise ArgumentError.new("result.duration_ms must be finite and non-negative") unless finite_non_negative?(@duration_ms)
      unless finite_non_negative?(@retained_bytes_per_atom)
        raise ArgumentError.new("result.retained_bytes_per_atom must be finite and non-negative")
      end
      unless finite_non_negative?(@allocated_bytes_per_atom)
        raise ArgumentError.new("result.allocated_bytes_per_atom must be finite and non-negative")
      end
      self
    end

    # Compare this (current) report against `baseline`. Both reports must
    # describe the same operation and atom count; otherwise the byte-per-atom
    # values are not comparable.
    def comparisons_against(baseline : BenchmarkReport, max_regression_percent : Float64) : Array(BenchmarkComparison)
      unless max_regression_percent.finite? && max_regression_percent >= 0.0
        raise ArgumentError.new("max regression percent must be finite and non-negative")
      end
      unless @operation == baseline.operation
        raise ArgumentError.new(
          "benchmark operations differ: baseline #{baseline.operation.inspect}, current #{@operation.inspect}"
        )
      end
      unless @atom_count == baseline.atom_count
        raise ArgumentError.new(
          "benchmark atom counts differ: baseline #{baseline.atom_count}, current #{@atom_count}"
        )
      end
      unless @iterations == baseline.iterations
        raise ArgumentError.new(
          "benchmark iteration counts differ: baseline #{baseline.iterations}, current #{@iterations}"
        )
      end

      [
        BenchmarkComparison.new("retained_bytes_per_atom", baseline.retained_bytes_per_atom, @retained_bytes_per_atom, max_regression_percent),
        BenchmarkComparison.new("allocated_bytes_per_atom", baseline.allocated_bytes_per_atom, @allocated_bytes_per_atom, max_regression_percent),
      ]
    end

    private def finite_non_negative?(value : Float64) : Bool
      value.finite? && value >= 0.0
    end

    private def self.string(value : JSON::Any?, field : String) : String
      text = value.try(&.as_s?)
      raise ArgumentError.new("#{field} must be a string") unless text
      text
    end

    private def self.integer(value : JSON::Any?, field : String) : Int32
      raise ArgumentError.new("#{field} must be an integer") unless value
      case raw = value.raw
      when Int32
        raw
      when Int64
        raw.to_i32
      else
        raise ArgumentError.new("#{field} must be an integer")
      end
    rescue OverflowError
      raise ArgumentError.new("#{field} is outside the supported integer range")
    end

    private def self.number(value : JSON::Any?, field : String) : Float64
      raise ArgumentError.new("#{field} must be a number") unless value
      case raw = value.raw
      when Float64
        raw
      when Int32
        raw.to_f64
      when Int64
        raw.to_f64
      else
        raise ArgumentError.new("#{field} must be a number")
      end
    end
  end

  # One metric's baseline/current delta. A zero baseline is treated as a
  # regression only when the current value is greater than zero; percent
  # change is undefined in that case and is reported as nil.
  class BenchmarkComparison
    getter metric : String
    getter baseline : Float64
    getter current : Float64
    getter change_percent : Float64?
    getter regressed : Bool

    def initialize(@metric : String, @baseline : Float64, @current : Float64, max_regression_percent : Float64)
      @change_percent = @baseline == 0.0 ? nil : (@current - @baseline) / @baseline * 100.0
      @regressed = if @baseline == 0.0
                     @current > 0.0
                   else
                     @change_percent.not_nil! > max_regression_percent
                   end
    end

    def regressed? : Bool
      @regressed
    end
  end
end
