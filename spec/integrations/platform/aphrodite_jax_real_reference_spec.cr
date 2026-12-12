require "spec"
require "file_utils"
require "./support/qwen3_real_reference"

# Frozen genuine-model outputs only: no external weights, Python, or network.
# Numerical execution remains in the three existing QWEN3_MODEL_DIR examples.
describe "AphroditeJax genuine Qwen3 frozen-reference integrity (offline)" do
  it "anchors actual HF provenance and both complete finite little-endian vectors" do
    manifest = Qwen3RealReference.manifest
    manifest["reference"]["pretrained_weights"].as_bool.should be_true
    manifest["hf_max_absolute_error"].as_h.each_value do |error|
      error.as_f.finite?.should be_true
      error.as_f.should be <= 0.0005
    end
    prompt = Qwen3RealReference.vector("prompt5")
    continuation = Qwen3RealReference.vector("continuation12")
    prompt.size.should eq(151936)
    continuation.size.should eq(151936)
    prompt.should_not eq(continuation)
    top = (0...prompt.size).to_a.sort_by { |i| -prompt[i] }.first(5)
    top.should eq([198, 0, 4894, 11, 304])
    prompt[198].should be_close(15.221, 0.01)
  end

  it "rejects corpus or provenance drift even if a replacement manifest is valid JSON" do
    path = File.tempname("qwen3-real-manifest-drift")
    begin
      json = JSON.parse(File.read(File.join(Qwen3RealReference::ROOT, "manifest.json")))
      json["cases"][0]["input_ids"].as_a[0] = JSON::Any.new(0_i64)
      File.write(path, json.to_json)
      expect_raises(ArgumentError, /manifest SHA256/) { Qwen3RealReference.parse_manifest(path) }
      json = JSON.parse(File.read(File.join(Qwen3RealReference::ROOT, "manifest.json")))
      json["artifact"].as_h["revision"] = JSON::Any.new("unreviewed-revision")
      File.write(path, json.to_json)
      expect_raises(ArgumentError, /manifest SHA256/) { Qwen3RealReference.parse_manifest(path) }
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  it "rejects same-size logit corruption and truncation without modifying any model or frozen fixture" do
    path = File.tempname("qwen3-real-vector-corruption")
    begin
      source = File.join(Qwen3RealReference::ROOT, "prompt5.f32le")
      metadata = Qwen3RealReference.vector_metadata("prompt5")
      FileUtils.cp(source, path)
      File.open(path, "r+") do |stream|
        stream.pos = 64
        byte = stream.read_byte.not_nil!
        stream.pos = 64
        stream.write_byte(byte ^ 1_u8)
      end
      expect_raises(ArgumentError, /SHA256/) do
        Qwen3RealReference.verify_file(path, Qwen3RealReference::VECTOR_BYTES, metadata["sha256"].as_s)
      end
      File.write(path, "truncated")
      expect_raises(ArgumentError, /byte size/) do
        Qwen3RealReference.verify_file(path, Qwen3RealReference::VECTOR_BYTES, metadata["sha256"].as_s)
      end
    ensure
      File.delete(path) if File.exists?(path)
    end
  end
end
