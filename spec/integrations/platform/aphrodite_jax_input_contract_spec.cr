require "spec"
require "file_utils"
require "../../../src/integrations/platform/aphrodite_jax/qwen3"
require "./support/tiny_qwen3"

# Test-only introspection: snapshots own their arrays, not the model's reused
# slices. No production API is added. A nil/capacity change catches allocating
# or growing activation buffers before validating the entire input batch.
class AphroditeJax::Qwen3
  def input_contract_spec_snapshot
    {
      @buffers.try(&.tokens),
      @k_cache.map(&.to_a),
      @v_cache.map(&.to_a),
      @logits.to_a,
    }
  end
end

private module Qwen3InputContractFixtures
  alias Tensor = Tuple(String, Array(Int32), Array(Float32))
  MAX_LEN          = 6
  INVALID_MAX_LENS = [0, -1, Int32::MIN]
  FULL_TOKENS      = [0, 1, TinyQwen3::VOCAB - 1, 2, 3, 0]

  def self.with_model(& : String ->)
    dir = File.tempname("qwen3-input-contract")
    begin
      TinyQwen3.write(dir)
      yield dir
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  def self.config_json : String
    {
      "model_type" => "qwen3", "hidden_size" => 16,
      "num_hidden_layers" => 2, "num_attention_heads" => 4,
      "num_key_value_heads" => 2, "head_dim" => 4,
      "intermediate_size" => 32, "vocab_size" => TinyQwen3::VOCAB,
      "rope_theta" => 10000, "rms_norm_eps" => 1e-6,
      "tie_word_embeddings" => true,
    }.to_json
  end

  # Absent paths prove load's max_len check precedes config IO. Config-only
  # and corrupt-weight directories also prove it precedes TensorSet creation.
  def self.with_unreadable_model(kind : Symbol, & : String ->)
    dir = File.tempname("qwen3-input-contract-io")
    begin
      unless kind == :absent
        Dir.mkdir_p(dir)
        config = kind == :invalid_config ? "not JSON" : config_json
        File.write(File.join(dir, "config.json"), config)
        if kind == :corrupt_weights
          File.write(File.join(dir, "model.safetensors"), "not safetensors")
        end
      end
      yield dir
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  def self.construct(dir : String, entry_point : Symbol, max_len : Int32) : AphroditeJax::Qwen3
    if entry_point == :load
      AphroditeJax::Qwen3.load(dir, max_len)
    else
      config = AphroditeJax::Qwen3Config.new(JSON.parse(File.read(File.join(dir, "config.json"))))
      tensors = AphroditeJax::TensorSet.new(dir)
      AphroditeJax::Qwen3.new(config, tensors, max_len)
    end
  end

  def self.expect_max_len_error(&)
    error = expect_raises(ArgumentError) { yield }
    error.message.not_nil!.should contain("max_len")
  end

  # Retain readable, correct metadata but no payload. TensorSet construction
  # is legal; any attempt by Qwen3 to materialize weights would instead EOF.
  def self.remove_payload(dir : String)
    path = File.join(dir, "model.safetensors")
    header_only = File.open(path) do |file|
      length = file.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      file.rewind
      file.read_string((8_u64 + length).to_i32)
    end
    File.write(path, header_only)
  end

  def self.expect_logits_close(actual : Slice(Float32), expected : Slice(Float32))
    actual.size.should eq(TinyQwen3::VOCAB)
    expected.size.should eq(TinyQwen3::VOCAB)
    actual.all?(&.finite?).should be_true
    expected.all?(&.finite?).should be_true
    (0...actual.size).max_of { |i| (actual[i] - expected[i]).abs }.should be < 1e-4
  end

  def self.invalid_forwards : Array(Tuple(String, Array(Int32), Int32, Regex))
    cases = [
      {"empty tokens at zero", [] of Int32, 0, /tokens/},
      {"empty tokens at a positive position", [] of Int32, 1, /tokens/},
      {"negative start_pos", [0], -1, /start_pos/},
      {"another negative start_pos", [0, 1], -2, /start_pos/},
      {"minimum Int32 start_pos", [0], Int32::MIN, /start_pos/},
      {"start_pos at max_len", [0], MAX_LEN, /context length 7 exceeds/},
      {"start_pos beyond max_len", [0], MAX_LEN + 1, /context length 8 exceeds/},
      {"batch beyond max_len", [0, 1, 2, 3, 4, 5, 6], 0, /context length 7 exceeds/},
      {"batch crossing max_len", [0, 1], MAX_LEN - 1, /context length 7 exceeds/},
      {"maximum Int32 start_pos with one token", [0], Int32::MAX, /context length 2147483648 exceeds/},
      {"maximum Int32 start_pos plus two tokens", [0, 1], Int32::MAX, /context length 2147483649 exceeds/},
      {"near-maximum Int32 start_pos plus two tokens", [0, 1], Int32::MAX - 1, /context length 2147483648 exceeds/},
    ]
    [-1, TinyQwen3::VOCAB, Int32::MAX, Int32::MIN].each do |id|
      message = Regex.new("token id #{id} out of range")
      # Three tokens require buffer growth after the one-token cached prefix.
      cases << {"first token id #{id}", [id, 1, 2], 1, message}
      cases << {"late token id #{id}", [0, 1, id], 1, message}
    end
    cases
  end
end

describe "AphroditeJax::Qwen3 max_len input contract (offline)" do
  [:load, :new].each do |entry_point|
    describe "through Qwen3.#{entry_point}" do
      Qwen3InputContractFixtures::INVALID_MAX_LENS.each do |max_len|
        it "rejects max_len=#{max_len} on an otherwise valid model" do
          Qwen3InputContractFixtures.with_model do |dir|
            Qwen3InputContractFixtures.expect_max_len_error do
              Qwen3InputContractFixtures.construct(dir, entry_point, max_len)
            end
          end
        end
      end

      it "accepts max_len=1 and forwards exactly one token" do
        Qwen3InputContractFixtures.with_model do |dir|
          model = Qwen3InputContractFixtures.construct(dir, entry_point, 1)
          model.max_len.should eq(1)
          logits = model.forward([0], 0)
          logits.size.should eq(TinyQwen3::VOCAB)
          logits.all?(&.finite?).should be_true
        end
      end
    end
  end

  [:absent, :only_config, :invalid_config, :corrupt_weights].each do |kind|
    Qwen3InputContractFixtures::INVALID_MAX_LENS.each do |max_len|
      it "load rejects max_len=#{max_len} before IO for #{kind}" do
        Qwen3InputContractFixtures.with_unreadable_model(kind) do |dir|
          if kind == :absent
            Dir.exists?(dir).should be_false
          elsif kind == :only_config
            Dir.children(dir).should eq(["config.json"])
          end
          Qwen3InputContractFixtures.expect_max_len_error do
            AphroditeJax::Qwen3.load(dir, max_len)
          end
        end
      end
    end
  end

  [:missing_shapes, :missing_payload].each do |kind|
    Qwen3InputContractFixtures::INVALID_MAX_LENS.each do |max_len|
      it "direct new rejects max_len=#{max_len} before #{kind} and cache allocation" do
        Qwen3InputContractFixtures.with_model do |dir|
          config = AphroditeJax::Qwen3Config.new(JSON.parse(Qwen3InputContractFixtures.config_json))
          path = File.join(dir, "model.safetensors")
          if kind == :missing_shapes
            TinyQwen3.write_safetensors(path, [] of Qwen3InputContractFixtures::Tensor)
          else
            Qwen3InputContractFixtures.remove_payload(dir)
          end
          tensors = AphroditeJax::TensorSet.new(dir)
          if kind == :missing_shapes
            tensors.has?("model.embed_tokens.weight").should be_false
          else
            tensors.shape("model.embed_tokens.weight").should eq([TinyQwen3::VOCAB.to_i64, 16_i64])
            expect_raises(IO::EOFError) { tensors.bf16("model.embed_tokens.weight") }
          end
          Qwen3InputContractFixtures.expect_max_len_error do
            AphroditeJax::Qwen3.new(config, tensors, max_len)
          end
        end
      end
    end
  end
end

# Run malformed forward cases only against the input-preflight production
# patch. Old negative positions could reach unsafe cache pointer writes.
describe "AphroditeJax::Qwen3 forward input preflight contract (offline)" do
  Qwen3InputContractFixtures.invalid_forwards.each do |label, tokens, start_pos, message|
    it "rejects #{label} before first activation allocation or state changes" do
      Qwen3InputContractFixtures.with_model do |dir|
        model = AphroditeJax::Qwen3.load(dir, Qwen3InputContractFixtures::MAX_LEN)
        before = model.input_contract_spec_snapshot
        before[0].should be_nil
        expect_raises(ArgumentError, message) { model.forward(tokens, start_pos) }
        model.input_contract_spec_snapshot.should eq(before)
      end
    end

    it "rejects #{label} without changing returned logits or invalidating a cached prefix" do
      Qwen3InputContractFixtures.with_model do |dir|
        model = AphroditeJax::Qwen3.load(dir, Qwen3InputContractFixtures::MAX_LEN)
        full_tokens = Qwen3InputContractFixtures::FULL_TOKENS
        returned_logits = model.forward(full_tokens[0, 1], 0)
        saved_logits = returned_logits.to_a
        before = model.input_contract_spec_snapshot
        before[0].should eq(1)

        expect_raises(ArgumentError, message) { model.forward(tokens, start_pos) }
        returned_logits.to_a.should eq(saved_logits)
        model.input_contract_spec_snapshot.should eq(before)

        # The caller has initialized position zero and supplies its suffix at
        # position one; the contract adds no gap/session tracking semantics.
        continued = model.forward(full_tokens[1, full_tokens.size - 1], 1)
        fresh = AphroditeJax::Qwen3.load(dir, Qwen3InputContractFixtures::MAX_LEN)
        recomputed = fresh.forward(full_tokens, 0)
        Qwen3InputContractFixtures.expect_logits_close(continued, recomputed)
      end
    end
  end

  [0, TinyQwen3::VOCAB - 1].each do |id|
    it "accepts valid token id boundary #{id} at capacity one" do
      Qwen3InputContractFixtures.with_model do |dir|
        model = AphroditeJax::Qwen3.load(dir, 1)
        logits = model.forward([id], 0)
        logits.size.should eq(TinyQwen3::VOCAB)
        logits.all?(&.finite?).should be_true
      end
    end
  end

  it "accepts an exact-capacity batch and matches every incremental step through max_len" do
    Qwen3InputContractFixtures.with_model do |dir|
      tokens = Qwen3InputContractFixtures::FULL_TOKENS
      max_len = Qwen3InputContractFixtures::MAX_LEN
      tokens.size.should eq(max_len)
      batch_model = AphroditeJax::Qwen3.load(dir, max_len)
      batch = batch_model.forward(tokens, 0)
      incremental = AphroditeJax::Qwen3.load(dir, max_len)
      last = Slice(Float32).new(0)
      tokens.each_with_index do |id, position|
        last = incremental.forward([id], position)
        fresh = AphroditeJax::Qwen3.load(dir, max_len)
        prefix = fresh.forward(tokens[0, position + 1], 0)
        Qwen3InputContractFixtures.expect_logits_close(last, prefix)
      end
      Qwen3InputContractFixtures.expect_logits_close(last, batch)
    end
  end

  it "keeps valid overwrite-at-zero behavior without imposing session tracking" do
    Qwen3InputContractFixtures.with_model do |dir|
      model = AphroditeJax::Qwen3.load(dir, Qwen3InputContractFixtures::MAX_LEN)
      model.forward(Qwen3InputContractFixtures::FULL_TOKENS, 0)
      replacement = [TinyQwen3::VOCAB - 1, 0, 2]
      overwritten = model.forward(replacement, 0)
      fresh = AphroditeJax::Qwen3.load(dir, Qwen3InputContractFixtures::MAX_LEN)
      recomputed = fresh.forward(replacement, 0)
      Qwen3InputContractFixtures.expect_logits_close(overwritten, recomputed)
    end
  end
end
