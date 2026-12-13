require "spec"
require "file_utils"
require "../../../src/integrations/platform/aphrodite_jax/generator"
require "./support/tiny_qwen3"

# Own every value in the snapshot, including activation contents and identity.
# A rejected request must neither allocate/grow buffers nor alter reused slices.
class AphroditeJax::Qwen3
  property cache_prefix_spec_failure_position : Int32? = nil
  getter cache_prefix_spec_forward_calls = [] of {Array(Int32), Int32, Int32}

  def forward(tokens : Array(Int32), start_pos : Int32) : Slice(Float32)
    @cache_prefix_spec_forward_calls << {tokens.dup, start_pos, @initialized_length}
    previous_def
  end

  def cache_prefix_spec_snapshot
    {
      @initialized_length,
      @k_cache.map(&.to_a),
      @v_cache.map(&.to_a),
      @logits.to_a,
      @buffers.try do |b|
        {b.object_id, b.tokens,
         b.x.to_a, b.h.to_a, b.q.to_a, b.k.to_a, b.v.to_a,
         b.attn.to_a, b.o.to_a, b.gate.to_a, b.up.to_a, b.tmp.to_a}
      end,
    }
  end

  # Test-only fault before the first KV write, or after an earlier position
  # was written. With no injected failure, use the original RoPE unchanged.
  private def rope(dst : Slice(Float32), src : Slice(Float32), pos : Int32)
    raise "injected prefix inference failure" if pos == @cache_prefix_spec_failure_position
    previous_def
  end
end

class AphroditeJax::Generator
  def cache_prefix_spec_cached_tokens
    @cached.dup
  end
end

private module Qwen3CachePrefixFixtures
  TOKENS  = [0, 1, 2, 3, 4, 5]
  MAX_LEN = 8

  def self.with_model(entry_point : Symbol, & : AphroditeJax::Qwen3, String ->)
    dir = File.tempname("qwen3-cache-prefix")
    begin
      TinyQwen3.write(dir)
      model = if entry_point == :load
                AphroditeJax::Qwen3.load(dir, MAX_LEN)
              else
                config = AphroditeJax::Qwen3Config.new(JSON.parse(File.read(File.join(dir, "config.json"))))
                AphroditeJax::Qwen3.new(config, AphroditeJax::TensorSet.new(dir), MAX_LEN)
              end
      yield model, dir
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  def self.reject_unchanged(model, tokens, start_pos, message : Regex)
    before = model.cache_prefix_spec_snapshot
    expect_raises(ArgumentError, message) { model.forward(tokens, start_pos) }
    model.cache_prefix_spec_snapshot.should eq(before)
  end

  def self.expect_same_logits(actual, expected)
    actual.size.should eq(expected.size)
    actual.all?(&.finite?).should be_true
    expected.all?(&.finite?).should be_true
    (0...actual.size).max_of { |i| (actual[i] - expected[i]).abs }.should be < 1e-4
  end

  def self.expect_prompt_start(model, prompt_ids, start)
    first = model.cache_prefix_spec_forward_calls.first
    first[0].should eq(prompt_ids[start..])
    first[1].should eq(start)
    model.cache_prefix_spec_forward_calls.each do |_, actual_start, initialized|
      actual_start.should be >= 0
      actual_start.should be <= initialized
    end
  end
end

describe "AphroditeJax::Qwen3 initialized KV prefix contract (offline)" do
  [:load, :direct].each do |entry_point|
    describe "through #{entry_point}" do
      it "rejects fresh nonzero positions before activation allocation" do
        Qwen3CachePrefixFixtures.with_model(entry_point) do |model, _|
          model.initialized_length.should eq(0)
          model.cache_prefix_spec_snapshot[4].should be_nil
          [1, 3].each do |start|
            Qwen3CachePrefixFixtures.reject_unchanged(model, [1, 2], start, /initialized KV prefix length 0/)
          end
        end
      end

      it "rejects a skipped position after a prefix without buffer growth or logit changes" do
        Qwen3CachePrefixFixtures.with_model(entry_point) do |model, _|
          returned = model.forward([0], 0)
          saved_logits = returned.to_a
          model.initialized_length.should eq(1)
          # The four-token request would grow the one-token activation buffer.
          Qwen3CachePrefixFixtures.reject_unchanged(model, [1, 2, 3, 4], 2, /initialized KV prefix length 1/)
          returned.to_a.should eq(saved_logits)
          model.forward([1], 1)
          model.initialized_length.should eq(2)
        end
      end

      it "accepts exact appends through capacity and updates the initialized length" do
        Qwen3CachePrefixFixtures.with_model(entry_point) do |model, _|
          model.forward([0, 1], 0)
          model.initialized_length.should eq(2)
          model.forward([2, 3, 4], 2)
          model.initialized_length.should eq(5)
          model.forward([5, 6, 7], 5)
          model.initialized_length.should eq(model.max_len)
        end
      end

      [0, 2].each do |start|
        it "truncates a shorter rewrite at #{start} and rejects the stale suffix" do
          Qwen3CachePrefixFixtures.with_model(entry_point) do |model, dir|
            model.forward(Qwen3CachePrefixFixtures::TOKENS, 0)
            old = model.cache_prefix_spec_snapshot
            rewritten = model.forward([8], start)
            model.initialized_length.should eq(start + 1)
            # Logical invalidation does not bulk-zero the physically old tail.
            kv = model.config.kv_heads * model.config.head_dim
            after = model.cache_prefix_spec_snapshot
            [{after[1], old[1]}, {after[2], old[2]}].each do |cache, old_cache|
              model.config.layers.times do |layer|
                cache[layer][(start + 1) * kv..].should eq(old_cache[layer][(start + 1) * kv..])
              end
            end
            replacement = Qwen3CachePrefixFixtures::TOKENS[0, start] + [8]
            fresh = AphroditeJax::Qwen3.load(dir, model.max_len)
            Qwen3CachePrefixFixtures.expect_same_logits(rewritten, fresh.forward(replacement, 0))
            Qwen3CachePrefixFixtures.reject_unchanged(model, [9], start + 2, /initialized KV prefix length #{start + 1}/)
            model.forward([9], start + 1)
            model.initialized_length.should eq(start + 2)
          end
        end
      end

      it "keeps existing preflight precedence and all prior state for rejected rewinds and gaps" do
        Qwen3CachePrefixFixtures.with_model(entry_point) do |model, _|
          model.forward([0, 1, 2, 3], 0)
          # A valid rewind would shorten the prefix. Malformed rewinds must not.
          cases = [
            {[] of Int32, 0, /tokens: must not be empty/},
            {[0], -1, /start_pos: must be non-negative/},
            {[0, 1, 2], 7, /context length 10 exceeds 8/},
            {[0, TinyQwen3::VOCAB], 1, /token id 261 out of range/},
            {[0, TinyQwen3::VOCAB], 5, /token id 261 out of range/},
            {[0, 1, 2], 5, /initialized KV prefix length 4/},
          ]
          cases.each do |tokens, start, message|
            Qwen3CachePrefixFixtures.reject_unchanged(model, tokens, start, message)
          end
          model.initialized_length.should eq(4)
          model.forward([4], 4)
          model.initialized_length.should eq(5)
        end
      end

      it "accepts a valid reset at zero after rejecting gaps and an older tail" do
        Qwen3CachePrefixFixtures.with_model(entry_point) do |model, _|
          model.forward([0, 1, 2, 3], 0)
          model.forward([4], 1)
          Qwen3CachePrefixFixtures.reject_unchanged(model, [5], 3, /initialized KV prefix length 2/)
          model.forward([6, 7, 8], 0)
          model.initialized_length.should eq(3)
          model.forward([9], 3)
          model.initialized_length.should eq(4)
        end
      end
    end
  end

  [0, 1, 2].each do |failure_position|
    it "retains only positions before the rewind after inference fails at #{failure_position}" do
      Qwen3CachePrefixFixtures.with_model(:load) do |model, dir|
        config = model.config
        model.forward(Qwen3CachePrefixFixtures::TOKENS, 0)
        start = failure_position == 0 ? 0 : 1
        before = model.cache_prefix_spec_snapshot
        model.cache_prefix_spec_failure_position = failure_position
        expect_raises(Exception, /injected prefix inference failure/) { model.forward([7, 8], start) }
        model.initialized_length.should eq(start)
        kv = config.kv_heads * config.head_dim
        after = model.cache_prefix_spec_snapshot
        [{after[1], before[1]}, {after[2], before[2]}].each do |cache, old_cache|
          config.layers.times do |layer|
            cache[layer][0, start * kv].should eq(old_cache[layer][0, start * kv])
          end
        end
        model.cache_prefix_spec_failure_position = nil
        Qwen3CachePrefixFixtures.reject_unchanged(model, [9], start + 1, /initialized KV prefix length #{start}/)
        # The unaffected prefix can still support a retry and continuation.
        repaired = model.forward([7, 8], start)
        fresh = AphroditeJax::Qwen3.load(dir, 8)
        tokens = Qwen3CachePrefixFixtures::TOKENS[0, start] + [7, 8]
        Qwen3CachePrefixFixtures.expect_same_logits(repaired, fresh.forward(tokens, 0))
        model.initialized_length.should eq(start + 2)
      end
    end
  end
end

describe "AphroditeJax::Generator cache-prefix reuse (offline TinyQwen3)" do
  it "supports repeated, shortened, branched, and extended prompts after generation" do
    Qwen3CachePrefixFixtures.with_model(:load) do |model, dir|
      tokenizer = AphroditeJax::Tokenizer.from_file(File.join(dir, "tokenizer.json"))
      generator = AphroditeJax::Generator.new(model, tokenizer)
      params = AphroditeJax::SamplingParams.new(temperature: 0.0, max_tokens: 3, ignore_eos: true)
      # Tiny fixture ASCII bytes avoid a tokenizer correctness claim. Several
      # requests rewind at a nonzero shared prefix, not just reset to zero.
      [{"abc", 0}, {"abc", 2}, {"ab", 1}, {"abx", 2}, {"abxy", 3}, {"z", 0}].each do |prompt, start|
        model.cache_prefix_spec_forward_calls.clear
        result = generator.generate(prompt, params)
        Qwen3CachePrefixFixtures.expect_prompt_start(model, tokenizer.encode(prompt), start)
        fresh = AphroditeJax::Generator.load(dir, model.max_len).generate(prompt, params)
        result.should eq(fresh)
        model.initialized_length.should eq(tokenizer.encode(prompt).size + params.max_tokens - 1)
      end
    end
  end

  {"same old" => "abcd", "extended" => "abcde", "branched" => "abx", "shortened" => "ab"}.each do |kind, retry_prompt|
    it "recovers a #{kind} prompt after failed prompt forwarding with a stale token history" do
      # Two retained lengths, with a fault before the first write and after
      # one position of layer zero was written. Keep this fixture set small.
      [{2, "abxy", 2}, {2, "abxy", 3}, {0, "zxy", 0}, {0, "zxy", 1}].each do |retained, failed_prompt, failure_position|
        Qwen3CachePrefixFixtures.with_model(:load) do |model, dir|
          tokenizer = AphroditeJax::Tokenizer.from_file(File.join(dir, "tokenizer.json"))
          generator = AphroditeJax::Generator.new(model, tokenizer)
          params = AphroditeJax::SamplingParams.new(temperature: 0.0, max_tokens: 3, ignore_eos: true)
          generator.generate("abcd", params)
          cached = generator.cache_prefix_spec_cached_tokens
          cached.size.should eq(6)
          before = model.cache_prefix_spec_snapshot
          model.cache_prefix_spec_forward_calls.clear
          model.cache_prefix_spec_failure_position = failure_position
          expect_raises(Exception, /injected prefix inference failure/) do
            generator.generate(failed_prompt, params)
          end
          Qwen3CachePrefixFixtures.expect_prompt_start(model, tokenizer.encode(failed_prompt), retained)
          model.cache_prefix_spec_forward_calls.size.should eq(1)
          model.initialized_length.should eq(retained)
          generator.cache_prefix_spec_cached_tokens.should eq(cached)

          kv = model.config.kv_heads * model.config.head_dim
          after = model.cache_prefix_spec_snapshot
          [{after[1], before[1]}, {after[2], before[2]}].each do |cache, old_cache|
            model.config.layers.times do |layer|
              cache[layer][0, retained * kv].should eq(old_cache[layer][0, retained * kv])
            end
            if failure_position == retained
              cache.should eq(old_cache) # Fault precedes any KV write.
            else
              cache[0][retained * kv, kv].should_not eq(old_cache[0][retained * kv, kv])
            end
          end

          model.cache_prefix_spec_failure_position = nil
          model.cache_prefix_spec_forward_calls.clear
          result = generator.generate(retry_prompt, params)
          ids = tokenizer.encode(retry_prompt)
          start = Math.min(retained, ids.size - 1)
          Qwen3CachePrefixFixtures.expect_prompt_start(model, ids, start)
          model.cache_prefix_spec_forward_calls.first[2].should eq(retained)
          result.should eq(AphroditeJax::Generator.load(dir, model.max_len).generate(retry_prompt, params))
          model.initialized_length.should eq(ids.size + params.max_tokens - 1)

          # A successful recovery must restore ordinary nonzero prefix reuse.
          model.cache_prefix_spec_forward_calls.clear
          generator.generate(retry_prompt, params).should eq(result)
          Qwen3CachePrefixFixtures.expect_prompt_start(model, ids, ids.size - 1)
        end
      end
    end
  end

  it "bounds reuse after an external shorter model reset with a matching token prefix" do
    Qwen3CachePrefixFixtures.with_model(:load) do |model, dir|
      tokenizer = AphroditeJax::Tokenizer.from_file(File.join(dir, "tokenizer.json"))
      generator = AphroditeJax::Generator.new(model, tokenizer)
      params = AphroditeJax::SamplingParams.new(temperature: 0.0, max_tokens: 3, ignore_eos: true)
      generator.generate("abcd", params)
      cached = generator.cache_prefix_spec_cached_tokens
      # The generator can observe initialized length, not token identities
      # supplied by external model callers. Reset only to the matching "a".
      model.forward(tokenizer.encode("a"), 0)
      model.initialized_length.should eq(1)
      generator.cache_prefix_spec_cached_tokens.should eq(cached)
      model.cache_prefix_spec_forward_calls.clear
      result = generator.generate("abcde", params)
      Qwen3CachePrefixFixtures.expect_prompt_start(model, tokenizer.encode("abcde"), 1)
      result.should eq(AphroditeJax::Generator.load(dir, model.max_len).generate("abcde", params))
    end
  end
end
