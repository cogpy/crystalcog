require "spec"
require "digest/sha256"
require "../../../src/integrations/platform/aphrodite_jax/qwen3"

# Frozen outputs from the actual pinned Hugging Face Qwen3ForCausalLM, not
# Crystal-generated expectations. This spec has no Python/runtime/network path.
private module Qwen3Reference
  ROOT            = File.expand_path("../../fixtures/qwen3_reference", __DIR__)
  REPOSITORY      = File.expand_path("../../..", __DIR__)
  MANIFEST_SHA256 = "2833f4cf555578294668eea1d8cd9134d2998f66efacb1e746ee7436eb36c1cb"
  ABS_TOL         = 5e-5
  REL_TOL         = 1e-5
  IDS             = ["tied_mha", "untied_asymmetric_gqa"]

  @@max_absolute_errors = {} of String => Float64

  def self.record(id : String, mode : Symbol, error : Float64)
    key = "#{id}/#{mode}"
    @@max_absolute_errors[key] = Math.max(@@max_absolute_errors[key]? || 0.0, error)
  end

  def self.report
    @@max_absolute_errors.keys.sort.each do |key|
      puts "Qwen3 HF oracle max absolute error #{key}: #{@@max_absolute_errors[key]} (abs=#{ABS_TOL}, rel=#{REL_TOL})"
    end
  end

  def self.manifest : JSON::Any
    path = File.join(ROOT, "manifest.json")
    # Anchor the manifest as well as its entries: merely editing an entry's
    # digest must not silently bless drift in the weights or expected logits.
    Digest::SHA256.hexdigest(File.read(path)).should eq(MANIFEST_SHA256)
    json = JSON.parse(File.read(path))
    json["schema_version"].as_i.should eq(1)
    reference = json["reference"]
    reference["class"].as_s.should eq("transformers.Qwen3ForCausalLM")
    reference["versions"].should eq(JSON.parse(%({"torch":"2.7.1","transformers":"4.51.3","safetensors":"0.5.3","numpy":"2.2.6"})))
    reference["device"].as_s.should eq("cpu")
    reference["compute_dtype"].as_s.should eq("Float32")
    reference["storage_dtype"].as_s.should eq("BF16")
    reference["attention_implementation"].as_s.should eq("eager")
    reference["offline"].as_bool.should be_true
    reference["pretrained_weights"].as_bool.should be_false
    reference["tokenizer"].as_bool.should be_false
    reference["training"].as_bool.should be_false
    reference["sources"]["modeling_qwen3.py"]["sha256"].as_s.should eq("704c914530530a1acb0b443add1f520404e3ac2c28c0ab7e16f80f86cfe8ccb2")
    reference["sources"]["modeling_qwen3.py"]["url"].as_s.should eq("https://raw.githubusercontent.com/huggingface/transformers/v4.51.3/src/transformers/models/qwen3/modeling_qwen3.py")
    json["tolerance"]["absolute"].as_f.should eq(ABS_TOL)
    json["tolerance"]["relative"].as_f.should eq(REL_TOL)
    json["tolerance"]["rule"].as_s.should eq("abs(actual - expected) <= absolute + relative * abs(expected)")
    generator = json["generator"]
    generator["path"].as_s.should eq("scripts/generate_qwen3_reference.py")
    Digest::SHA256.hexdigest(File.read(File.join(REPOSITORY, generator["path"].as_s))).should eq(generator["sha256"].as_s)
    json["cases"].as_a.map { |entry| entry["id"].as_s }.should eq(IDS)
    json
  end

  class Fixture
    getter id : String
    getter config : AphroditeJax::Qwen3Config
    getter tokens : Array(Int32)
    getter expected : Array(Array(Float64))
    getter partitions : Array(Array(Int32))
    getter dir : String

    def initialize(@id : String)
      entry = Qwen3Reference.manifest["cases"].as_a.find { |item| item["id"].as_s == @id }.not_nil!
      @dir = File.join(ROOT, @id)
      entry["files"].as_h.keys.sort.should eq(["config.json", "logits.json", "model.safetensors"])
      entry["files"].as_h.each do |name, metadata|
        path = File.join(@dir, name)
        File.size(path).should eq(metadata["bytes"].as_i64)
        Digest::SHA256.hexdigest(File.read(path)).should eq(metadata["sha256"].as_s)
      end
      @config = AphroditeJax::Qwen3Config.new(JSON.parse(File.read(File.join(@dir, "config.json"))))
      oracle = JSON.parse(File.read(File.join(@dir, "logits.json")))
      @tokens = oracle["input_ids"].as_a.map(&.as_i)
      @expected = oracle["logits"].as_a.map { |row| row.as_a.map(&.as_f) }
      @partitions = entry["chunk_partitions"].as_a.map { |partition| partition.as_a.map(&.as_i) }
      @tokens.size.should eq(entry["positions"].as_i)
      @tokens.size.should eq(5)
      @expected.size.should eq(@tokens.size)
      @config.vocab.should eq(entry["vocab_size"].as_i)
      @tokens.each { |token| (0 <= token < @config.vocab).should be_true }
      @expected.each do |row|
        row.size.should eq(@config.vocab)
        row.all?(&.finite?).should be_true
        (row.max - row.min).should be > 0.01
      end
      @expected.first.should_not eq(@expected.last)
      @partitions.should eq([[2, 2, 1], [1, 3, 1], [3, 2]])
      entry["hf_max_absolute_error"].as_h.each_value do |error|
        error.as_f.finite?.should be_true
        error.as_f.should be <= 2e-6
      end
    end

    def construct(entry_point : Symbol) : AphroditeJax::Qwen3
      # Every route uses exactly the five-position capacity, including the
      # final full prefix, incremental token, and chunk ending at capacity.
      model = if entry_point == :load
                AphroditeJax::Qwen3.load(@dir, @tokens.size)
              else
                AphroditeJax::Qwen3.new(@config, AphroditeJax::TensorSet.new(@dir), @tokens.size)
              end
      model.max_len.should eq(@tokens.size)
      model
    end

    def check(actual : Slice(Float32), position : Int32, mode : Symbol)
      row = @expected[position]
      actual.size.should eq(row.size)
      actual.each_with_index do |value, vocab_index|
        target = row[vocab_index]
        unless value.finite? && target.finite?
          fail "#{@id} #{mode} position=#{position} vocabulary=#{vocab_index}: nonfinite logit"
        end
        error = (value.to_f64 - target).abs
        Qwen3Reference.record(@id, mode, error)
        limit = ABS_TOL + REL_TOL * target.abs
        unless error <= limit
          fail "#{@id} #{mode} position=#{position} vocabulary=#{vocab_index}: actual=#{value}, HF=#{target}, abs_error=#{error}, allowed=#{limit}"
        end
      end
    end
  end
end

Spec.after_suite { Qwen3Reference.report }

describe "AphroditeJax::Qwen3 independent Hugging Face full-logit oracle (offline, synthetic weights)" do
  Qwen3Reference::IDS.each do |id|
    describe id do
      it "has pinned provenance, intact config/weights/logits, and nondegenerate BF16 weights" do
        fixture = Qwen3Reference::Fixture.new(id)
        tensors = AphroditeJax::Safetensors.new(File.join(fixture.dir, "model.safetensors"))
        tensors.entries.each_value { |entry| entry.dtype.should eq("BF16") }
        tensors.f32("model.norm.weight").to_a.uniq.size.should be > 1
        2.times do |layer|
          ["input_layernorm", "post_attention_layernorm", "self_attn.q_norm", "self_attn.k_norm"].each do |name|
            tensors.f32("model.layers.#{layer}.#{name}.weight").to_a.uniq.size.should be > 1
          end
        end
        if id == "tied_mha"
          fixture.config.tie_embeddings.should be_true
          fixture.config.hidden.should eq(8)
          fixture.config.heads.should eq(2)
          fixture.config.kv_heads.should eq(2)
          fixture.config.vocab.should eq(9)
          tensors.has?("lm_head.weight").should be_false
        else
          fixture.config.tie_embeddings.should be_false
          fixture.config.hidden.should eq(12)
          fixture.config.heads.should eq(4)
          fixture.config.kv_heads.should eq(2)
          fixture.config.vocab.should eq(11)
          (fixture.config.heads * fixture.config.head_dim).should eq(16)
          tensors.shape("model.layers.0.self_attn.q_proj.weight").should eq([16_i64, 12_i64])
          tensors.shape("model.layers.0.self_attn.o_proj.weight").should eq([12_i64, 16_i64])
          tensors.bf16("lm_head.weight").to_a.should_not eq(tensors.bf16("model.embed_tokens.weight").to_a)
        end
        fixture.config.layers.should eq(2)
        fixture.config.head_dim.should eq(4)
      end

      [:load, :direct].each do |entry_point|
        it "matches every vocabulary logit of every full prefix through #{entry_point}" do
          fixture = Qwen3Reference::Fixture.new(id)
          fixture.tokens.size.times do |position|
            model = fixture.construct(entry_point)
            fixture.check(model.forward(fixture.tokens[0, position + 1], 0), position, :prefix)
          end
        end

        it "matches every incremental token through #{entry_point} at exact capacity" do
          fixture = Qwen3Reference::Fixture.new(id)
          model = fixture.construct(entry_point)
          fixture.tokens.each_with_index do |token, position|
            fixture.check(model.forward([token], position), position, :incremental)
          end
        end

        it "matches chunked prefill and append through #{entry_point} at exact capacity" do
          fixture = Qwen3Reference::Fixture.new(id)
          fixture.partitions.each do |partition|
            model = fixture.construct(entry_point)
            start = 0
            partition.each do |length|
              logits = model.forward(fixture.tokens[start, length], start)
              fixture.check(logits, start + length - 1, :chunked)
              start += length
            end
            start.should eq(fixture.tokens.size)
          end
        end

        it "matches the HF vectors after reusing a prefix and shortening its correct tail through #{entry_point}" do
          fixture = Qwen3Reference::Fixture.new(id)
          model = fixture.construct(entry_point)
          model.forward(fixture.tokens, 0)
          fixture.check(model.forward(fixture.tokens[1, 2], 1), 2, :reused_prefix)
          model.initialized_length.should eq(3)
          expect_raises(ArgumentError, /initialized KV prefix length 3/) { model.forward([fixture.tokens[4]], 4) }
          fixture.check(model.forward(fixture.tokens[3, 2], 3), 4, :reused_continuation)
          model.initialized_length.should eq(fixture.tokens.size)
        end

        it "matches the HF vectors after zero and nonzero branch rewrites and continuation through #{entry_point}" do
          fixture = Qwen3Reference::Fixture.new(id)
          # Each old branch shares exactly the first `shared` reference tokens.
          # Rewrite its next token, compare that reference prefix in full, then
          # append the reference continuation. No new golden data is generated.
          (0...fixture.tokens.size - 1).each do |shared|
            model = fixture.construct(entry_point)
            old_tokens = fixture.tokens.map_with_index do |token, position|
              position < shared ? token : (token + 1) % fixture.config.vocab
            end
            model.forward(old_tokens, 0)
            fixture.check(model.forward([fixture.tokens[shared]], shared), shared, :rewritten_prefix)
            model.initialized_length.should eq(shared + 1)
            if shared + 2 < model.max_len
              expect_raises(ArgumentError, /initialized KV prefix length #{shared + 1}/) do
                model.forward([fixture.tokens.last], shared + 2)
              end
            end
            suffix = fixture.tokens[shared + 1..]
            fixture.check(model.forward(suffix, shared + 1), 4, :rewritten_continuation)
            model.initialized_length.should eq(fixture.tokens.size)
          end
        end
      end
    end
  end
end
