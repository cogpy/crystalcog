require "spec"
require "json"
require "digest/sha256"
require "set"

# Spec-only pinned genuine-model oracle. No production loader policy, Python,
# tokenizer, downloads, or external weights in the repository.
module Qwen3RealReference
  ROOT            = File.expand_path("../../../fixtures/qwen3_real_reference", __DIR__)
  REPOSITORY      = File.expand_path("../../../..", __DIR__)
  MANIFEST_SHA256 = "a25888cf97c265f5ee410b0f461d4fd5a5dc3803ddf893c616e7050d65e454d8"
  MODEL_REPO      = "Qwen/Qwen3-0.6B"
  REVISION        = "c1899de289a04d12100db370d81485cdf75e47ca"
  CONFIG_SHA256   = "660db3b73d788119c04535e48cf9be5f55bc3100841a718637ae695b442f27dd"
  WEIGHTS_SHA256  = "f47f71177f32bcd101b7573ec9171e6a57f4f4d31148d38e382306f42996874b"
  WEIGHTS_BYTES   = 1_503_300_328_i64
  VOCAB           =           151_936
  VECTOR_BYTES    = VOCAB.to_i64 * 4
  ABS_TOL         = 0.005
  REL_TOL         =  1e-4
  PROMPT          = [151644, 872, 198, 9707, 1879]
  CONTINUATION    = [151644, 872, 198, 9707, 1879, 0, 3555, 374, 279, 6722, 315, 9625]
  CASES           = {"prompt5" => PROMPT, "continuation12" => CONTINUATION}
  VERSIONS        = %({"torch":"2.7.1","transformers":"4.51.3","safetensors":"0.5.3","numpy":"2.2.6"})
  SOURCES         = {
    "configuration_qwen3.py" => "87f0d17326c44f2dfe1bfc329faf9201ab4b19a89ad555da085b4cc81461b201",
    "modeling_qwen3.py"      => "704c914530530a1acb0b443add1f520404e3ac2c28c0ab7e16f80f86cfe8ccb2",
  }

  @@manifest : JSON::Any? = nil
  @@validated_model_dirs = Set(String).new
  @@max_absolute_errors = {} of String => Float64

  def self.require_equal(actual, expected, label : String)
    unless actual == expected
      raise ArgumentError.new("Qwen3 real reference #{label}: expected #{expected.inspect}, got #{actual.inspect}")
    end
  end

  def self.digest(path : String) : String
    # Digest#update(IO) reads bounded blocks, never File.read(1.5 GB weights).
    digest = Digest::SHA256.new
    File.open(path) { |stream| digest.update(stream) }
    digest.hexfinal
  end

  def self.verify_file(path : String, bytes : Int64, sha256 : String)
    require_equal(File.size(path), bytes, "byte size #{path}")
    require_equal(digest(path), sha256, "SHA256 #{path}")
  end

  def self.parse_manifest(path : String) : JSON::Any
    require_equal(digest(path), MANIFEST_SHA256, "manifest SHA256")
    json = JSON.parse(File.read(path))
    require_equal(json["schema_version"].as_i, 1, "schema")
    artifact = json["artifact"]
    require_equal(artifact["repository"].as_s, MODEL_REPO, "model repository")
    require_equal(artifact["revision"].as_s, REVISION, "immutable revision")
    require_equal(artifact["files"].as_h.keys.sort, ["config.json", "model.safetensors"], "artifact files")
    {"config.json" => {726_i64, CONFIG_SHA256}, "model.safetensors" => {WEIGHTS_BYTES, WEIGHTS_SHA256}}.each do |name, pin|
      entry = artifact["files"][name]
      require_equal(entry["bytes"].as_i64, pin[0], "artifact bytes #{name}")
      require_equal(entry["sha256"].as_s, pin[1], "artifact digest #{name}")
      require_equal(entry["url"].as_s, "https://huggingface.co/#{MODEL_REPO}/resolve/#{REVISION}/#{name}", "artifact URL #{name}")
    end
    reference = json["reference"]
    require_equal(reference["class"].as_s, "transformers.Qwen3ForCausalLM", "reference class")
    require_equal(reference["versions"], JSON.parse(VERSIONS), "reference versions")
    require_equal(reference["device"].as_s, "cpu", "device")
    require_equal(reference["compute_dtype"].as_s, "Float32", "compute dtype")
    require_equal(reference["storage_dtype"].as_s, "BF16", "storage dtype")
    require_equal(reference["attention_implementation"].as_s, "eager", "attention")
    ["threads", "interop_threads"].each { |key| require_equal(reference[key].as_i, 1, key) }
    ["offline", "pretrained_weights", "deterministic_algorithms"].each { |key| require_equal(reference[key].as_bool, true, key) }
    ["mkldnn", "training", "tokenizer", "generation"].each { |key| require_equal(reference[key].as_bool, false, key) }
    SOURCES.each do |name, sha|
      require_equal(reference["sources"][name]["sha256"].as_s, sha, "source digest #{name}")
      require_equal(reference["sources"][name]["url"].as_s, "https://raw.githubusercontent.com/huggingface/transformers/v4.51.3/src/transformers/models/qwen3/#{name}", "source URL #{name}")
    end
    require_equal(json["encoding"], JSON.parse(%({"dtype":"Float32","byte_order":"little","layout":"final-position full vocabulary","bytes_per_logit":4})), "encoding")
    require_equal(json["tolerance"]["absolute"].as_f, ABS_TOL, "absolute tolerance")
    require_equal(json["tolerance"]["relative"].as_f, REL_TOL, "relative tolerance")
    require_equal(json["tolerance"]["rule"].as_s, "abs(actual - expected) <= absolute + relative * abs(expected)", "tolerance rule")
    generator = json["generator"]
    require_equal(generator["path"].as_s, "scripts/generate_qwen3_real_reference.py", "generator path")
    require_equal(digest(File.join(REPOSITORY, generator["path"].as_s)), generator["sha256"].as_s, "generator SHA256")
    require_equal(json["cases"].as_a.map { |entry| entry["id"].as_s }, CASES.keys, "bounded corpus")
    json["cases"].as_a.each do |entry|
      id = entry["id"].as_s
      tokens = CASES[id]
      require_equal(entry["input_ids"].as_a.map(&.as_i), tokens, "token IDs #{id}")
      require_equal(entry["positions"].as_i, tokens.size, "positions #{id}")
      require_equal(entry["final_position"].as_i, tokens.size - 1, "final position #{id}")
      require_equal(entry["vocab_size"].as_i, VOCAB, "vocabulary #{id}")
      filename = "#{id}.f32le"
      require_equal(entry["files"].as_h.keys, [filename], "vector files #{id}")
      require_equal(entry["files"][filename]["bytes"].as_i64, VECTOR_BYTES, "vector byte size #{id}")
    end
    json
  end

  def self.manifest : JSON::Any
    @@manifest ||= parse_manifest(File.join(ROOT, "manifest.json"))
  end

  def self.vector_metadata(id : String) : JSON::Any
    entry = manifest["cases"].as_a.find { |item| item["id"].as_s == id }
    raise ArgumentError.new("unknown pinned reference case #{id}") unless entry
    entry["files"]["#{id}.f32le"]
  end

  def self.vector(id : String) : Slice(Float32)
    metadata = vector_metadata(id)
    path = File.join(ROOT, "#{id}.f32le")
    verify_file(path, VECTOR_BYTES, metadata["sha256"].as_s)
    values = Slice(Float32).new(VOCAB)
    File.open(path) do |stream|
      VOCAB.times { |index| values[index] = stream.read_bytes(Float32, IO::ByteFormat::LittleEndian) }
    end
    raise ArgumentError.new("nonfinite or degenerate reference #{id}") unless values.all?(&.finite?) && values.max - values.min > 0.01
    values
  end

  def self.validate_model_dir(dir : String)
    # Explicit opt-in means this pinned artifact, not an arbitrary model. Never
    # silently skip numerics for another directory/revision. Cache once per
    # canonical directory for this spec process, not in the production loader.
    canonical = File.realpath(dir)
    return if @@validated_model_dirs.includes?(canonical)
    manifest
    verify_file(File.join(canonical, "config.json"), 726_i64, CONFIG_SHA256)
    verify_file(File.join(canonical, "model.safetensors"), WEIGHTS_BYTES, WEIGHTS_SHA256)
    @@validated_model_dirs << canonical
  end

  def self.check(actual : Slice(Float32), id : String, mode : Symbol)
    expected = vector(id)
    actual.size.should eq(VOCAB)
    maximum = 0.0
    first_failure : String? = nil
    actual.each_with_index do |value, index|
      target = expected[index].to_f64
      error = (value.to_f64 - target).abs
      maximum = Math.max(maximum, error) if error.finite?
      limit = ABS_TOL + REL_TOL * target.abs
      unless value.finite? && error <= limit
        first_failure ||= "#{id}/#{mode} vocabulary=#{index}: actual=#{value}, HF=#{target}, abs_error=#{error}, allowed=#{limit}"
      end
    end
    @@max_absolute_errors["#{id}/#{mode}"] = maximum
    fail first_failure if first_failure
  end

  def self.report
    @@max_absolute_errors.keys.sort.each do |key|
      puts "Qwen3 genuine HF full-vector max absolute error #{key}: #{@@max_absolute_errors[key]} (abs=#{ABS_TOL}, rel=#{REL_TOL})"
    end
  end
end

Spec.after_suite { Qwen3RealReference.report }
