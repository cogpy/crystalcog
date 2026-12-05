require "spec"
require "file_utils"
require "../../../src/integrations/platform/aphrodite_jax/qwen3"

# Configuration-only fixtures deliberately need no tensors, model downloads, or
# forward pass. Each mutation starts with a fresh, otherwise valid config.
private module Qwen3ConfigContractFixtures
  DIMENSIONS = {
    "hidden_size", "num_hidden_layers", "num_attention_heads",
    "num_key_value_heads", "head_dim", "intermediate_size", "vocab_size",
  }
  REQUIRED_DIMENSIONS = {
    "hidden_size", "num_hidden_layers", "num_attention_heads",
    "intermediate_size", "vocab_size",
  }

  def self.json : JSON::Any
    JSON.parse(<<-JSON)
      {
        "model_type": "qwen3",
        "hidden_size": 16,
        "num_hidden_layers": 2,
        "num_attention_heads": 4,
        "num_key_value_heads": 2,
        "head_dim": 4,
        "intermediate_size": 32,
        "vocab_size": 64,
        "rope_theta": 10000.0,
        "rms_norm_eps": 0.000001
      }
      JSON
  end

  def self.with_value(field : String, value : JSON::Any) : JSON::Any
    config = json
    config.as_h[field] = value
    config
  end

  def self.reject(config : JSON::Any, field : String)
    error = expect_raises(ArgumentError) { AphroditeJax::Qwen3Config.new(config) }
    error.message.not_nil!.should contain(field)
  end
end

describe "AphroditeJax::Qwen3Config validation contract (offline)" do
  Qwen3ConfigContractFixtures::DIMENSIONS.each do |field|
    it "rejects explicit null and non-integer JSON types for #{field}" do
      ["null", "true", "false", %q("4"), "4.0", "[]", "{}"].each do |literal|
        config = Qwen3ConfigContractFixtures.with_value(field, JSON.parse(literal))
        Qwen3ConfigContractFixtures.reject(config, field)
      end
    end

    it "rejects zero, negative, and out-of-Int32-range values for #{field}" do
      ["0", "-1", "2147483648", "-2147483649"].each do |literal|
        config = Qwen3ConfigContractFixtures.with_value(field, JSON.parse(literal))
        Qwen3ConfigContractFixtures.reject(config, field)
      end
    end
  end

  Qwen3ConfigContractFixtures::REQUIRED_DIMENSIONS.each do |field|
    it "names missing required #{field} in an ArgumentError" do
      json = Qwen3ConfigContractFixtures.json
      json.as_h.delete(field)
      Qwen3ConfigContractFixtures.reject(json, field)
    end
  end

  it "accepts the smallest positive dimensions with an explicit even head_dim" do
    json = Qwen3ConfigContractFixtures.json
    Qwen3ConfigContractFixtures::DIMENSIONS.each do |field|
      json.as_h[field] = JSON::Any.new(field == "head_dim" ? 2_i64 : 1_i64)
    end
    config = AphroditeJax::Qwen3Config.new(json)
    config.hidden.should eq(1)
    config.layers.should eq(1)
    config.heads.should eq(1)
    config.kv_heads.should eq(1)
    config.head_dim.should eq(2)
    config.intermediate.should eq(1)
    config.vocab.should eq(1)
  end

  it "accepts Int32 upper bounds without allocating model tensors" do
    json = Qwen3ConfigContractFixtures.json
    Qwen3ConfigContractFixtures::DIMENSIONS.each do |field|
      value = field == "head_dim" ? 2147483646_i64 : 2147483647_i64
      json.as_h[field] = JSON::Any.new(value)
    end
    config = AphroditeJax::Qwen3Config.new(json)
    config.hidden.should eq(Int32::MAX)
    config.layers.should eq(Int32::MAX)
    config.heads.should eq(Int32::MAX)
    config.kv_heads.should eq(Int32::MAX)
    config.head_dim.should eq(2147483646)
    config.intermediate.should eq(Int32::MAX)
    config.vocab.should eq(Int32::MAX)
  end

  it "infers both absent kv heads and head_dim from hidden_size and attention heads" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h.delete("num_key_value_heads")
    json.as_h.delete("head_dim")
    config = AphroditeJax::Qwen3Config.new(json)
    config.hidden.should eq(16)
    config.heads.should eq(4)
    config.kv_heads.should eq(4)
    config.head_dim.should eq(4)
  end

  it "defaults absent kv heads while preserving an explicit head_dim" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h.delete("num_key_value_heads")
    json.as_h["head_dim"] = JSON::Any.new(6_i64)
    config = AphroditeJax::Qwen3Config.new(json)
    config.kv_heads.should eq(4)
    config.head_dim.should eq(6)
  end

  it "infers absent head_dim while preserving explicit grouped-query kv heads" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h.delete("head_dim")
    config = AphroditeJax::Qwen3Config.new(json)
    config.kv_heads.should eq(2)
    config.head_dim.should eq(4)
  end

  it "accepts explicit asymmetric query width even when hidden_size is not divisible by heads" do
    json = Qwen3ConfigContractFixtures.with_value("num_attention_heads", JSON::Any.new(6_i64))
    config = AphroditeJax::Qwen3Config.new(json)
    config.hidden.should eq(16)
    config.heads.should eq(6)
    config.kv_heads.should eq(2)
    config.head_dim.should eq(4)
    (config.heads * config.head_dim).should_not eq(config.hidden)
  end

  it "rejects zero attention heads before inferring defaults rather than dividing by zero" do
    json = Qwen3ConfigContractFixtures.with_value("num_attention_heads", JSON::Any.new(0_i64))
    json.as_h.delete("num_key_value_heads")
    json.as_h.delete("head_dim")
    Qwen3ConfigContractFixtures.reject(json, "num_attention_heads")
  end

  it "rejects non-divisible hidden_size when head_dim must be inferred" do
    json = Qwen3ConfigContractFixtures.with_value("num_attention_heads", JSON::Any.new(6_i64))
    json.as_h.delete("head_dim")
    Qwen3ConfigContractFixtures.reject(json, "head_dim")
  end

  it "rejects kv heads that do not divide attention heads" do
    json = Qwen3ConfigContractFixtures.with_value("num_key_value_heads", JSON::Any.new(3_i64))
    Qwen3ConfigContractFixtures.reject(json, "num_key_value_heads")
  end

  it "rejects kv heads greater than attention heads" do
    json = Qwen3ConfigContractFixtures.with_value("num_key_value_heads", JSON::Any.new(8_i64))
    Qwen3ConfigContractFixtures.reject(json, "num_key_value_heads")
  end

  it "rejects positive odd explicit and inferred head_dim" do
    [1_i64, 3_i64].each do |value|
      json = Qwen3ConfigContractFixtures.with_value("head_dim", JSON::Any.new(value))
      Qwen3ConfigContractFixtures.reject(json, "head_dim")
    end
    json = Qwen3ConfigContractFixtures.with_value("hidden_size", JSON::Any.new(12_i64))
    json.as_h.delete("head_dim")
    Qwen3ConfigContractFixtures.reject(json, "head_dim")
  end

  ["rope_theta", "rms_norm_eps"].each do |field|
    it "rejects explicit null and non-numeric JSON types for #{field}" do
      ["null", "true", "false", %q("1"), "[]", "{}"].each do |literal|
        json = Qwen3ConfigContractFixtures.with_value(field, JSON.parse(literal))
        Qwen3ConfigContractFixtures.reject(json, field)
      end
    end

    it "rejects zero and negative integer and real values for #{field}" do
      ["0", "0.0", "-1", "-0.000001"].each do |literal|
        json = Qwen3ConfigContractFixtures.with_value(field, JSON.parse(literal))
        Qwen3ConfigContractFixtures.reject(json, field)
      end
    end

    it "rejects nonfinite values for #{field} through direct config construction" do
      # JSON text has no standard NaN/Infinity literals, but callers can supply
      # these JSON::Any numeric values directly to the public constructor.
      [Float64::NAN, Float64::INFINITY, -Float64::INFINITY].each do |value|
        json = Qwen3ConfigContractFixtures.with_value(field, JSON::Any.new(value))
        Qwen3ConfigContractFixtures.reject(json, field)
      end
    end
  end

  it "uses numeric defaults only when both optional scalar fields are absent" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h.delete("rope_theta")
    json.as_h.delete("rms_norm_eps")
    config = AphroditeJax::Qwen3Config.new(json)
    config.rope_theta.should eq(10000.0)
    config.eps.should eq(1e-6.to_f32)
  end

  it "preserves explicit positive real scalar values rather than replacing them with defaults" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h["rope_theta"] = JSON::Any.new(1234.5)
    json.as_h["rms_norm_eps"] = JSON::Any.new(0.125)
    config = AphroditeJax::Qwen3Config.new(json)
    config.rope_theta.should eq(1234.5)
    config.eps.should eq(0.125_f32)
  end

  it "accepts integer representations for rope_theta and rms_norm_eps" do
    json = Qwen3ConfigContractFixtures.json
    json.as_h["rope_theta"] = JSON::Any.new(10000_i64)
    json.as_h["rms_norm_eps"] = JSON::Any.new(1_i64)
    config = AphroditeJax::Qwen3Config.new(json)
    config.rope_theta.should eq(10000.0)
    config.eps.should eq(1_f32)
  end

  it "keeps finite positive rope_theta values outside the Float32 range" do
    [1e-300, 1e300].each do |value|
      json = Qwen3ConfigContractFixtures.with_value("rope_theta", JSON::Any.new(value))
      config = AphroditeJax::Qwen3Config.new(json)
      config.rope_theta.should eq(value)
      config.rope_theta.finite?.should be_true
      config.rope_theta.should be > 0.0
    end
  end

  it "rejects positive finite rms_norm_eps values that underflow to Float32 zero" do
    [1e-50, 1e-300].each do |value|
      value.finite?.should be_true
      value.should be > 0.0
      value.to_f32.should eq(0_f32)
      json = Qwen3ConfigContractFixtures.with_value("rms_norm_eps", JSON::Any.new(value))
      Qwen3ConfigContractFixtures.reject(json, "rms_norm_eps")
    end
  end

  it "rejects positive finite rms_norm_eps values that overflow Float32" do
    [1e39, 1e300].each do |value|
      value.finite?.should be_true
      value.should be > Float32::MAX.to_f64
      json = Qwen3ConfigContractFixtures.with_value("rms_norm_eps", JSON::Any.new(value))
      Qwen3ConfigContractFixtures.reject(json, "rms_norm_eps")
    end
  end

  it "accepts a positive subnormal Float32 epsilon that does not underflow to zero" do
    value = 1e-40
    json = Qwen3ConfigContractFixtures.with_value("rms_norm_eps", JSON::Any.new(value))
    config = AphroditeJax::Qwen3Config.new(json)
    config.eps.should eq(value.to_f32)
    config.eps.finite?.should be_true
    config.eps.should be > 0_f32
    config.eps.should be < Float32::MIN_POSITIVE
  end

  it "rejects an invalid config before Qwen3.load opens missing safetensors" do
    dir = File.tempname("qwen3-config-contract")
    begin
      Dir.mkdir_p(dir)
      json = Qwen3ConfigContractFixtures.with_value("num_attention_heads", JSON::Any.new(0_i64))
      json.as_h.delete("head_dim")
      File.write(File.join(dir, "config.json"), json.to_json)
      Dir.children(dir).should eq(["config.json"])
      error = expect_raises(ArgumentError) { AphroditeJax::Qwen3.load(dir, 16) }
      error.message.not_nil!.should contain("num_attention_heads")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
