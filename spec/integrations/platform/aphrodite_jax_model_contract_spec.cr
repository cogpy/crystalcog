require "spec"
require "file_utils"
require "../../../src/integrations/platform/aphrodite_jax/qwen3"
require "./support/tiny_qwen3"

# All fixture mutations are local to this spec. Rewriting both shapes and
# values keeps safetensors byte counts valid, so its payload-size checks cannot
# accidentally stand in for Qwen3's architecture checks.
private module Qwen3ContractFixtures
  alias Tensor = Tuple(String, Array(Int32), Array(Float32))

  def self.with_model(& : String ->)
    dir = File.tempname("qwen3-model-contract")
    begin
      TinyQwen3.write(dir)
      yield dir
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  def self.path(dir : String) : String
    File.join(dir, "model.safetensors")
  end

  def self.tensors(dir : String) : Array(Tensor)
    file = AphroditeJax::Safetensors.new(path(dir))
    file.entries.map do |name, entry|
      {name, entry.shape.map(&.to_i32), file.f32(name).to_a}
    end
  end

  def self.reshape(dir : String, name : String, shape : Array(Int32))
    rewritten = tensors(dir).map do |tensor|
      if tensor[0] == name
        {name, shape, tensor[2][0, shape.product]}
      else
        tensor
      end
    end
    TinyQwen3.write_safetensors(path(dir), rewritten)
    # Prove the malformed tensor itself is readable and byte-consistent.
    file = AphroditeJax::Safetensors.new(path(dir))
    file.shape(name).should eq(shape.map(&.to_i64))
    file.bf16(name).size.should eq(shape.product)
  end

  def self.remove(dir : String, name : String)
    TinyQwen3.write_safetensors(path(dir), tensors(dir).reject { |tensor| tensor[0] == name })
    AphroditeJax::TensorSet.new(dir).has?(name).should be_false
  end

  def self.tie_embeddings(dir : String, tied : Bool)
    path = File.join(dir, "config.json")
    json = JSON.parse(File.read(path))
    json.as_h["tie_word_embeddings"] = JSON::Any.new(tied)
    File.write(path, json.to_json)
  end

  def self.add_head(dir : String)
    rewritten = tensors(dir)
    # A zero head has an unambiguous forward result and proves an explicitly
    # supplied head is actually used rather than silently replaced by embed.
    rewritten << {"lm_head.weight", [TinyQwen3::VOCAB, 16], Array(Float32).new(TinyQwen3::VOCAB * 16, 0_f32)}
    TinyQwen3.write_safetensors(path(dir), rewritten)
  end

  def self.construct(dir : String, entry_point : Symbol) : AphroditeJax::Qwen3
    if entry_point == :load
      AphroditeJax::Qwen3.load(dir, 16)
    else
      config = AphroditeJax::Qwen3Config.new(JSON.parse(File.read(File.join(dir, "config.json"))))
      AphroditeJax::Qwen3.new(config, AphroditeJax::TensorSet.new(dir), 16)
    end
  end

  def self.expect_shape_error(dir : String, entry_point : Symbol, name : String,
                              expected : Array(Int32), got : Array(Int32))
    error = expect_raises(ArgumentError) { construct(dir, entry_point) }
    message = error.message.not_nil!
    message.should contain(name)
    message.should match(/expected/i)
    message.should match(/got/i)
    message.should contain(expected.inspect)
    message.should contain(got.inspect)
  end

  def self.expected_shapes : Hash(String, Array(Int32))
    shapes = {
      "model.embed_tokens.weight" => [TinyQwen3::VOCAB, 16],
      "model.norm.weight"         => [16],
    }
    2.times do |i|
      prefix = "model.layers.#{i}."
      shapes["#{prefix}input_layernorm.weight"] = [16]
      shapes["#{prefix}post_attention_layernorm.weight"] = [16]
      shapes["#{prefix}self_attn.q_norm.weight"] = [4]
      shapes["#{prefix}self_attn.k_norm.weight"] = [4]
      shapes["#{prefix}self_attn.q_proj.weight"] = [16, 16]
      shapes["#{prefix}self_attn.k_proj.weight"] = [8, 16]
      shapes["#{prefix}self_attn.v_proj.weight"] = [8, 16]
      shapes["#{prefix}self_attn.o_proj.weight"] = [16, 16]
      shapes["#{prefix}mlp.gate_proj.weight"] = [32, 16]
      shapes["#{prefix}mlp.up_proj.weight"] = [32, 16]
      shapes["#{prefix}mlp.down_proj.weight"] = [16, 32]
    end
    shapes
  end

  def self.wrong_shape(expected : Array(Int32)) : Array(Int32)
    if expected.size == 1
      [1, expected[0]] # Same element count, but norms must be rank one.
    elsif expected[0] != expected[1]
      expected.reverse # A transposed rectangular projection is not equivalent.
    else
      [expected[0], expected[1], 1] # Square projections still require exact rank.
    end
  end
end

describe "AphroditeJax::Qwen3 tensor shape contract (offline)" do
  it "loads and forwards when heads times head_dim differs from hidden_size" do
    Qwen3ContractFixtures.with_model do |dir|
      config_path = File.join(dir, "config.json")
      json = JSON.parse(File.read(config_path))
      json.as_h["num_attention_heads"] = JSON::Any.new(6_i64)
      File.write(config_path, json.to_json)
      rewritten = Qwen3ContractFixtures.tensors(dir).map do |tensor|
        name, shape, values = tensor
        if name.ends_with?("self_attn.q_proj.weight") || name.ends_with?("self_attn.o_proj.weight")
          shape = name.ends_with?("self_attn.q_proj.weight") ? [24, 16] : [16, 24]
          values = Array(Float32).new(shape.product) { |i| values[i % values.size] }
        end
        {name, shape, values}
      end
      TinyQwen3.write_safetensors(Qwen3ContractFixtures.path(dir), rewritten)
      model = AphroditeJax::Qwen3.load(dir, 16)
      model.config.heads.should eq(6)
      model.config.hidden.should eq(16)
      logits = model.forward([259, 104, 256, 257, 111], 0)
      logits.size.should eq(TinyQwen3::VOCAB)
      logits.all?(&.finite?).should be_true
    end
  end

  [:load, :new].each do |entry_point|
    describe "through Qwen3.#{entry_point}" do
      it "accepts a tiny tied model with no lm_head and produces finite logits" do
        Qwen3ContractFixtures.with_model do |dir|
          AphroditeJax::TensorSet.new(dir).has?("lm_head.weight").should be_false
          model = Qwen3ContractFixtures.construct(dir, entry_point)
          logits = model.forward([259, 104, 256, 257, 111], 0)
          logits.size.should eq(TinyQwen3::VOCAB)
          logits.all?(&.finite?).should be_true
          logits.any? { |value| value != 0_f32 }.should be_true
        end
      end

      Qwen3ContractFixtures.expected_shapes.each do |name, expected|
        it "rejects byte-consistent wrong shape for #{name}" do
          Qwen3ContractFixtures.with_model do |dir|
            got = Qwen3ContractFixtures.wrong_shape(expected)
            got.product.should eq(expected.product)
            Qwen3ContractFixtures.reshape(dir, name, got)
            Qwen3ContractFixtures.expect_shape_error(dir, entry_point, name, expected, got)
          end
        end
      end

      it "rejects an undersized embedding even when its payload matches its declared shape" do
        Qwen3ContractFixtures.with_model do |dir|
          name = "model.embed_tokens.weight"
          expected = [TinyQwen3::VOCAB, 16]
          got = [TinyQwen3::VOCAB - 1, 16]
          Qwen3ContractFixtures.reshape(dir, name, got)
          Qwen3ContractFixtures.expect_shape_error(dir, entry_point, name, expected, got)
        end
      end

      ["model.embed_tokens.weight", "model.norm.weight",
       "model.layers.0.self_attn.q_proj.weight", "model.layers.1.mlp.down_proj.weight"].each do |name|
        it "reports missing required tensor #{name} as ArgumentError" do
          Qwen3ContractFixtures.with_model do |dir|
            Qwen3ContractFixtures.remove(dir, name)
            error = expect_raises(ArgumentError) { Qwen3ContractFixtures.construct(dir, entry_point) }
            error.message.not_nil!.should contain(name)
          end
        end
      end

      it "requires an explicit lm_head when embeddings are untied" do
        Qwen3ContractFixtures.with_model do |dir|
          Qwen3ContractFixtures.tie_embeddings(dir, false)
          error = expect_raises(ArgumentError) { Qwen3ContractFixtures.construct(dir, entry_point) }
          error.message.not_nil!.should contain("lm_head.weight")
        end
      end

      it "accepts and uses an explicit correctly shaped untied lm_head in forward" do
        Qwen3ContractFixtures.with_model do |dir|
          Qwen3ContractFixtures.tie_embeddings(dir, false)
          Qwen3ContractFixtures.add_head(dir)
          model = Qwen3ContractFixtures.construct(dir, entry_point)
          logits = model.forward([259, 104, 256, 257, 111], 0)
          logits.size.should eq(TinyQwen3::VOCAB)
          logits.all? { |value| value == 0_f32 }.should be_true
        end
      end

      [true, false].each do |tied|
        it "shape-checks an explicit malformed lm_head with tie_word_embeddings=#{tied}" do
          Qwen3ContractFixtures.with_model do |dir|
            Qwen3ContractFixtures.tie_embeddings(dir, tied)
            Qwen3ContractFixtures.add_head(dir)
            expected = [TinyQwen3::VOCAB, 16]
            got = [16, TinyQwen3::VOCAB]
            Qwen3ContractFixtures.reshape(dir, "lm_head.weight", got)
            Qwen3ContractFixtures.expect_shape_error(dir, entry_point, "lm_head.weight", expected, got)
          end
        end
      end

      it "validates the last layer's metadata before reading a corrupt earlier payload" do
        Qwen3ContractFixtures.with_model do |dir|
          name = "model.layers.1.mlp.down_proj.weight"
          expected = [16, 32]
          got = [32, 16]
          Qwen3ContractFixtures.reshape(dir, name, got)
          path = Qwen3ContractFixtures.path(dir)
          # Keep all metadata and byte-consistent offsets, but omit the entire
          # data section. Any attempt to load embed's payload would raise EOF.
          header_only = File.open(path) do |file|
            header_length = file.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
            file.rewind
            file.read_string((8_u64 + header_length).to_i32)
          end
          File.write(path, header_only)
          AphroditeJax::TensorSet.new(dir).shape(name).should eq(got.map(&.to_i64))
          expect_raises(IO::EOFError) do
            AphroditeJax::TensorSet.new(dir).bf16("model.embed_tokens.weight")
          end
          Qwen3ContractFixtures.expect_shape_error(dir, entry_point, name, expected, got)
        end
      end
    end
  end
end
