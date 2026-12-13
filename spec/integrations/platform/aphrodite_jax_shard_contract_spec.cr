require "spec"
require "file_utils"
require "../../../src/integrations/platform/aphrodite_jax/qwen3"
require "./support/tiny_qwen3"

# These fixtures never download weights or change the shared TinyQwen3 writer.
# Only valid, uniquely owned models reach forward; duplicate/corrupt fixtures
# are exercised at TensorSet construction and Qwen3's construction boundary.
private module Qwen3ShardContractFixtures
  alias Tensor = Tuple(String, Array(Int32), Array(Float32))

  def self.with_dir(& : String ->)
    dir = File.tempname("qwen3-shard-contract")
    begin
      Dir.mkdir_p(dir)
      yield dir
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  def self.with_model(& : String ->)
    with_dir do |dir|
      TinyQwen3.write(dir)
      yield dir
    end
  end

  def self.write(dir : String, basename : String, tensors : Array(Tensor), dtype = "BF16") : String
    path = File.join(dir, basename)
    TinyQwen3.write_safetensors(path, tensors, dtype)
    path
  end

  def self.tensors(dir : String) : Array(Tensor)
    file = AphroditeJax::Safetensors.new(File.join(dir, "model.safetensors"))
    file.entries.map do |name, entry|
      {name, entry.shape.map(&.to_i32), file.f32(name).to_a}
    end
  end

  # Stripe every TinyQwen3 tensor across the requested filenames, retaining
  # exact BF16-representable values and returning the expected unique owners.
  def self.split(dir : String, tensors : Array(Tensor), basenames : Array(String)) : Hash(String, String)
    shards = Array(Array(Tensor)).new(basenames.size) { [] of Tensor }
    owners = {} of String => String
    tensors.each_with_index do |tensor, index|
      shard = index % basenames.size
      shards[shard] << tensor
      owners[tensor[0]] = File.join(dir, basenames[shard])
    end
    File.delete(File.join(dir, "model.safetensors"))
    basenames.each_with_index { |basename, index| write(dir, basename, shards[index]) }
    owners
  end

  def self.construct(dir : String, entry_point : Symbol) : AphroditeJax::Qwen3
    if entry_point == :load
      AphroditeJax::Qwen3.load(dir, 16)
    else
      config = AphroditeJax::Qwen3Config.new(JSON.parse(File.read(File.join(dir, "config.json"))))
      AphroditeJax::Qwen3.new(config, AphroditeJax::TensorSet.new(dir), 16)
    end
  end

  def self.expect_duplicate(name : String, first_path : String, second_path : String, &)
    error = expect_raises(ArgumentError) { yield }
    message = error.message.not_nil!
    message.should contain(name)
    message.should contain(first_path)
    message.should contain(second_path)
  end

  def self.remove_payload(path : String)
    header_only = File.open(path) do |file|
      length = file.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      file.rewind
      file.read_string((8_u64 + length).to_i32)
    end
    File.write(path, header_only)
  end

  # Add real safetensors metadata while preserving the payload and its relative
  # offsets. Metadata deliberately lacks tensor fields such as data_offsets.
  def self.add_metadata(path : String)
    header, payload = File.open(path) do |file|
      length = file.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      json = JSON.parse(file.read_string(length.to_i32))
      bytes = Bytes.new((file.size - file.pos).to_i32)
      file.read_fully(bytes)
      {json, bytes}
    end
    header.as_h["__metadata__"] = JSON.parse({"format" => "pt", "shared" => "allowed"}.to_json)
    json = header.to_json
    File.open(path, "w") do |file|
      file.write_bytes(json.bytesize.to_u64, IO::ByteFormat::LittleEndian)
      file << json
      file.write(payload)
    end
  end

  def self.expect_logits_close(actual : Slice(Float32), expected : Slice(Float32))
    actual.size.should eq(TinyQwen3::VOCAB)
    expected.size.should eq(TinyQwen3::VOCAB)
    actual.all?(&.finite?).should be_true
    expected.all?(&.finite?).should be_true
    (0...actual.size).max_of { |i| (actual[i] - expected[i]).abs }.should be < 1e-4
  end
end

describe "AphroditeJax::TensorSet unique shard ownership contract (offline)" do
  it "rejects identical copies at construction even when created in reverse filename order" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      tensor = {"unused.weight", [2], [1_f32, -2_f32]}
      later = Qwen3ShardContractFixtures.write(dir, "z-backup.safetensors", [tensor])
      earlier = Qwen3ShardContractFixtures.write(dir, "a-primary.safetensors", [tensor])
      Qwen3ShardContractFixtures.expect_duplicate(tensor[0], earlier, later) do
        AphroditeJax::TensorSet.new(dir)
      end
    end
  end

  it "rejects the same name with different byte-consistent shapes rather than selecting a shard" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      first = Qwen3ShardContractFixtures.write(dir, "model-00001-of-00002.safetensors",
        [{"projection.weight", [2, 2], [1_f32, 2_f32, 3_f32, 4_f32]}])
      second = Qwen3ShardContractFixtures.write(dir, "model-00002-of-00002.safetensors",
        [{"projection.weight", [4], [1_f32, 2_f32, 3_f32, 4_f32]}])
      AphroditeJax::Safetensors.new(first).shape("projection.weight").should eq([2_i64, 2_i64])
      AphroditeJax::Safetensors.new(second).shape("projection.weight").should eq([4_i64])
      Qwen3ShardContractFixtures.expect_duplicate("projection.weight", first, second) do
        AphroditeJax::TensorSet.new(dir)
      end
    end
  end

  it "rejects same-shaped tensors with different values, including a duplicate after unique entries" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      first = Qwen3ShardContractFixtures.write(dir, "10-first.safetensors",
        [{"first.only", [1], [7_f32]}, {"shared.weight", [2], [1_f32, 2_f32]}])
      second = Qwen3ShardContractFixtures.write(dir, "2-second.safetensors",
        [{"second.only", [1], [8_f32]}, {"shared.weight", [2], [-3_f32, -4_f32]}])
      AphroditeJax::Safetensors.new(first).f32("shared.weight").to_a.should eq([1_f32, 2_f32])
      AphroditeJax::Safetensors.new(second).f32("shared.weight").to_a.should eq([-3_f32, -4_f32])
      Qwen3ShardContractFixtures.expect_duplicate("shared.weight", first, second) do
        AphroditeJax::TensorSet.new(dir)
      end
    end
  end

  it "reports the first conflicting sorted pair when three shards own the same tensor" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      tensor = {"tripled.weight", [1], [5_f32]}
      Qwen3ShardContractFixtures.write(dir, "z-third.safetensors", [tensor])
      first = Qwen3ShardContractFixtures.write(dir, "a-first.safetensors", [tensor])
      second = Qwen3ShardContractFixtures.write(dir, "m-second.safetensors", [tensor])
      Qwen3ShardContractFixtures.expect_duplicate(tensor[0], first, second) do
        AphroditeJax::TensorSet.new(dir)
      end
    end
  end

  it "routes every TinyQwen3 name, shape, and BF16/F32 value to its unique nonstandard shard" do
    Qwen3ShardContractFixtures.with_model do |dir|
      tensors = Qwen3ShardContractFixtures.tensors(dir)
      basenames = ["z-weights.safetensors", "model-00002-of-00003.safetensors", "02-custom.safetensors"]
      owners = Qwen3ShardContractFixtures.split(dir, tensors, basenames)
      Dir.children(dir).select(&.ends_with?(".safetensors")).sort.should eq(basenames.sort)
      set = AphroditeJax::TensorSet.new(dir)
      tensors.each do |name, shape, values|
        set.has?(name).should be_true
        set.file(name).path.should eq(owners[name])
        set.shape(name).should eq(shape.map(&.to_i64))
        set.bf16(name).to_a.should eq(values.map { |value| AphroditeJax.f32_to_bf16(value) })
        set.f32(name).to_a.should eq(values)
      end
    end
  end

  it "uses the owning shard for both BF16 and F32 source payloads" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      bf16 = Qwen3ShardContractFixtures.write(dir, "z-bf16.safetensors",
        [{"bf16.weight", [2], [1.5_f32, -2.25_f32]}])
      f32 = Qwen3ShardContractFixtures.write(dir, "a-f32.safetensors",
        [{"f32.weight", [1, 2], [3.5_f32, -4.25_f32]}], "F32")
      set = AphroditeJax::TensorSet.new(dir)
      [{"bf16.weight", bf16, [2_i64], [1.5_f32, -2.25_f32]},
       {"f32.weight", f32, [1_i64, 2_i64], [3.5_f32, -4.25_f32]}].each do |name, path, shape, values|
        set.has?(name).should be_true
        set.file(name).path.should eq(path)
        set.shape(name).should eq(shape)
        set.f32(name).to_a.should eq(values)
        set.bf16(name).to_a.should eq(values.map { |value| AphroditeJax.f32_to_bf16(value) })
      end
    end
  end

  it "permits shared __metadata__ and an empty shard without treating metadata as a tensor" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      left = Qwen3ShardContractFixtures.write(dir, "a-left.safetensors", [{"left", [1], [2_f32]}])
      empty = Qwen3ShardContractFixtures.write(dir, "m-empty.safetensors", [] of Qwen3ShardContractFixtures::Tensor)
      right = Qwen3ShardContractFixtures.write(dir, "z-right.safetensors", [{"right", [1], [-3_f32]}])
      [right, empty, left].each { |path| Qwen3ShardContractFixtures.add_metadata(path) }
      set = AphroditeJax::TensorSet.new(dir)
      set.has?("__metadata__").should be_false
      expect_raises(KeyError) { set.file("__metadata__") }
      set.file("left").path.should eq(left)
      set.file("right").path.should eq(right)
      set.f32("left").to_a.should eq([2_f32])
      set.f32("right").to_a.should eq([-3_f32])
      AphroditeJax::Safetensors.new(empty).entries.should be_empty
    end
  end

  it "accepts a directory whose only safetensors shard is empty" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      Qwen3ShardContractFixtures.write(dir, "empty.safetensors", [] of Qwen3ShardContractFixtures::Tensor)
      set = AphroditeJax::TensorSet.new(dir)
      set.has?("missing.weight").should be_false
      expect_raises(KeyError) { set.file("missing.weight") }
    end
  end

  it "preserves missing-name KeyError for file, shape, bf16, and f32 lookups" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      Qwen3ShardContractFixtures.write(dir, "weights.safetensors", [{"present.weight", [1], [1_f32]}])
      set = AphroditeJax::TensorSet.new(dir)
      name = "absent.weight"
      set.has?(name).should be_false
      errors = [
        expect_raises(KeyError) { set.file(name) },
        expect_raises(KeyError) { set.shape(name) },
        expect_raises(KeyError) { set.bf16(name) },
        expect_raises(KeyError) { set.f32(name) },
      ]
      errors.each { |error| error.message.not_nil!.should contain(name) }
    end
  end

  it "preserves the no-safetensors-files ArgumentError despite unrelated directory files" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      File.write(File.join(dir, "config.json"), "{}")
      File.write(File.join(dir, "weights.bin"), "ignored")
      error = expect_raises(ArgumentError) { AphroditeJax::TensorSet.new(dir) }
      error.message.not_nil!.should contain("no .safetensors files")
      error.message.not_nil!.should contain(dir)
    end
  end

  it "still parses a later shard header rather than stopping after an earlier valid shard" do
    Qwen3ShardContractFixtures.with_dir do |dir|
      Qwen3ShardContractFixtures.write(dir, "a-valid.safetensors", [{"present.weight", [1], [1_f32]}])
      File.open(File.join(dir, "z-invalid-header.safetensors"), "w") do |file|
        file.write_bytes(1_u64, IO::ByteFormat::LittleEndian)
        file << "{"
      end
      expect_raises(JSON::ParseException) { AphroditeJax::TensorSet.new(dir) }
    end
  end
end

describe "AphroditeJax::Qwen3 shard construction contract (offline)" do
  [:load, :new].each do |entry_point|
    describe "through Qwen3.#{entry_point}" do
      it "rejects a duplicate late-layer weight with both source paths before model construction" do
        Qwen3ShardContractFixtures.with_model do |dir|
          original = File.join(dir, "model.safetensors")
          tensor = Qwen3ShardContractFixtures.tensors(dir).find { |entry| entry[0] == "model.layers.1.mlp.down_proj.weight" }.not_nil!
          duplicate = Qwen3ShardContractFixtures.write(dir, "a-shadow.safetensors", [tensor])
          Qwen3ShardContractFixtures.expect_duplicate(tensor[0], duplicate, original) do
            Qwen3ShardContractFixtures.construct(dir, entry_point)
          end
        end
      end

      it "rejects duplicated unused extra tensors even though every required model weight is unique" do
        Qwen3ShardContractFixtures.with_model do |dir|
          extra = {"unused.extra.weight", [2], [9_f32, -9_f32]}
          first = Qwen3ShardContractFixtures.write(dir, "y-extra.safetensors", [extra])
          second = Qwen3ShardContractFixtures.write(dir, "z-extra-copy.safetensors", [extra])
          Qwen3ShardContractFixtures.expect_duplicate(extra[0], first, second) do
            Qwen3ShardContractFixtures.construct(dir, entry_point)
          end
        end
      end

      it "matches an unsharded TinyQwen3 for the same batch and every incremental token" do
        Qwen3ShardContractFixtures.with_model do |dir|
          reference_batch = AphroditeJax::Qwen3.load(dir, 16)
          reference_incremental = AphroditeJax::Qwen3.load(dir, 16)
          tensors = Qwen3ShardContractFixtures.tensors(dir)
          Qwen3ShardContractFixtures.split(dir, tensors,
            ["z-nonstandard.safetensors", "00-custom.safetensors", "model-00002-of-00003.safetensors"])
          sharded_batch = Qwen3ShardContractFixtures.construct(dir, entry_point)
          sharded_incremental = Qwen3ShardContractFixtures.construct(dir, entry_point)
          tokens = [259, 104, 256, 257, 111]
          batch = sharded_batch.forward(tokens, 0)
          Qwen3ShardContractFixtures.expect_logits_close(batch, reference_batch.forward(tokens, 0))
          tokens.each_with_index do |token, position|
            actual = sharded_incremental.forward([token], position)
            expected = reference_incremental.forward([token], position)
            Qwen3ShardContractFixtures.expect_logits_close(actual, expected)
            if position == tokens.size - 1
              Qwen3ShardContractFixtures.expect_logits_close(actual, batch)
            end
          end
        end
      end
    end
  end

  it "rejects duplicate ownership before a truncated weight payload can be read at every construction entry point" do
    Qwen3ShardContractFixtures.with_model do |dir|
      original = File.join(dir, "model.safetensors")
      tensor = Qwen3ShardContractFixtures.tensors(dir).find { |entry| entry[0] == "model.layers.1.mlp.down_proj.weight" }.not_nil!
      duplicate = Qwen3ShardContractFixtures.write(dir, "z-duplicate.safetensors", [tensor])
      Qwen3ShardContractFixtures.remove_payload(original)
      header_only = AphroditeJax::Safetensors.new(original)
      header_only.shape("model.embed_tokens.weight").should eq([TinyQwen3::VOCAB.to_i64, 16_i64])
      # Prove that an attempted weight read really would fail, without ever
      # forwarding an invalid model or requiring malformed tensor metadata.
      expect_raises(IO::EOFError) { header_only.bf16("model.embed_tokens.weight") }
      Qwen3ShardContractFixtures.expect_duplicate(tensor[0], original, duplicate) do
        AphroditeJax::TensorSet.new(dir)
      end
      [:load, :new].each do |entry_point|
        Qwen3ShardContractFixtures.expect_duplicate(tensor[0], original, duplicate) do
          Qwen3ShardContractFixtures.construct(dir, entry_point)
        end
      end
    end
  end
end
