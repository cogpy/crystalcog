require "spec"
# TruthValue loads Evidence, as in production, without the full AtomSpace/URE.
require "../../src/atomspace/truthvalue"

describe AtomSpace::Evidence do
  describe ".weight" do
    it "converts confidence to evidence in units of the prior" do
      AtomSpace::Evidence.weight(0.25).should be_close(1.0 / 3.0, 1e-12)
      AtomSpace::Evidence.weight(0.5).should eq(AtomSpace::Evidence::ASSUMED)
      AtomSpace::Evidence.weight(0.75).should be_close(3.0, 1e-12)
    end

    it "clamps confidence at zero and certainty" do
      AtomSpace::Evidence.weight(-0.25).should eq(0.0)
      AtomSpace::Evidence.weight(0.0).should eq(0.0)
      AtomSpace::Evidence.weight(1.0).should eq(Float64::INFINITY)
      AtomSpace::Evidence.weight(1.25).should eq(Float64::INFINITY)
    end

    it "uses a TruthValue's confidence rather than its explicit count" do
      value = AtomSpace::CountTruthValue.new(0.25, 0.75, 100.0)
      AtomSpace::Evidence.weight(value).should be_close(3.0, 1e-12)
    end
  end

  describe ".confidence" do
    it "converts finite evidence back to confidence" do
      AtomSpace::Evidence.confidence(1.0 / 3.0).should be_close(0.25, 1e-12)
      AtomSpace::Evidence.confidence(1.0).should be_close(0.5, 1e-12)
      AtomSpace::Evidence.confidence(3.0).should be_close(0.75, 1e-12)
    end

    it "handles absent and certain evidence" do
      AtomSpace::Evidence.confidence(-2.0).should eq(0.0)
      AtomSpace::Evidence.confidence(0.0).should eq(0.0)
      AtomSpace::Evidence.confidence(Float64::INFINITY).should eq(1.0)
    end
  end

  describe ".revise" do
    it "pools unequal independent weights symmetrically" do
      # Weights 1 and 3: strength (1/4 + 3 * 3/4) / 4 = 5/8,
      # confidence 4 / (1 + 4) = 4/5.
      [{0.25, 0.5, 0.75, 0.75}, {0.75, 0.75, 0.25, 0.5}].each do |inputs|
        strength, confidence = AtomSpace::Evidence.revise(*inputs)
        strength.should be_close(0.625, 1e-12)
        confidence.should be_close(0.8, 1e-12)
      end
    end

    it "leaves the evidenced estimate unchanged in either position" do
      AtomSpace::Evidence.revise(0.25, 0.75, 1.0, 0.0).should eq({0.25, 0.75})
      AtomSpace::Evidence.revise(1.0, 0.0, 0.25, 0.75).should eq({0.25, 0.75})
    end

    it "does not invent confidence when neither estimate has evidence" do
      _, confidence = AtomSpace::Evidence.revise(0.25, 0.0, 0.75, 0.0)
      confidence.should eq(0.0)
    end

    it "lets a certain estimate dominate in either position" do
      AtomSpace::Evidence.revise(0.25, 1.0, 0.75, 0.75).should eq({0.25, 1.0})
      AtomSpace::Evidence.revise(0.75, 0.75, 0.25, 1.0).should eq({0.25, 1.0})
    end

    it "averages two certain estimates without infinity arithmetic" do
      AtomSpace::Evidence.revise(0.25, 1.0, 0.75, 1.0).should eq({0.5, 1.0})
    end
  end

  describe ".propagate" do
    # Slopes use finite differences with STEP = 1e-6; allow 1e-8 for
    # numerical differentiation, rather than the 1e-12 of pure arithmetic.
    it "preserves the weight of an identity and leaves inputs unchanged" do
      values, weights = [0.375], [3.0]
      result = AtomSpace::Evidence.propagate(values, weights) { |v| v[0] }
      result.should be_close(3.0, 1e-8)
      values.should eq([0.375])
      weights.should eq([3.0])
    end

    it "uses both product derivatives below the conservation cap" do
      # Slopes 1/4 and 1/2: spread (1/4)^2 / 4 + (1/2)^2 / 1
      # = 17/64, giving weight 64/17, below the total weight 5.
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [4.0, 1.0]) { |v| v.product }
      result.should be_close(64.0 / 17.0, 1e-8)
    end

    it "returns no evidence when a required input has zero weight" do
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [0.0, 3.0]) { |v| v.product }
      result.should eq(0.0)
    end

    it "ignores a zero-weight input when the formula does not depend on it" do
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [3.0, 0.0]) { |v| v[0] }
      result.should be_close(3.0, 1e-8)
    end

    it "retains the total input evidence for a constant formula" do
      result = AtomSpace::Evidence.propagate([0.25, 0.75], [1.0, 3.0]) { |_| 0.5 }
      result.should eq(4.0)
    end

    it "gives an input-free constant no evidence" do
      result = AtomSpace::Evidence.propagate([] of Float64, [] of Float64) { |_| 0.5 }
      result.should eq(0.0)
    end

    it "caps attenuated uncertainty at the evidence the inputs bring" do
      # Slope 1/4 would give weight 1 / ((1/4)^2 / 2) = 32;
      # only the input's weight 2 is available.
      result = AtomSpace::Evidence.propagate([0.5], [2.0]) { |v| v[0] / 4.0 }
      result.should eq(2.0)
    end

    it "lets a finite input determine uncertainty beside a certain input" do
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [Float64::INFINITY, 3.0]) { |v| v.sum }
      result.should be_close(3.0, 1e-8)
    end

    it "keeps all-certain inputs certain" do
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [Float64::INFINITY, Float64::INFINITY]) { |v| v.product }
      result.should eq(Float64::INFINITY)
    end

    it "does not let certainty replace a required input's missing evidence" do
      result = AtomSpace::Evidence.propagate([0.5, 0.25], [Float64::INFINITY, 0.0]) { |v| v.product }
      result.should eq(0.0)
    end

    it "uses the moving side of a formula clamped at either strength bound" do
      [0.0, 1.0].each do |bound|
        result = AtomSpace::Evidence.propagate([bound], [3.0]) { |v| v[0].clamp(0.0, 1.0) }
        result.should be_close(3.0, 1e-8)
      end
    end

    it "counts both moving sides of a tied minimum" do
      # Each input has a one-sided slope 1, not a central slope 1/2:
      # weight 1 / (1/1 + 1/3) = 3/4.
      result = AtomSpace::Evidence.propagate([0.5, 0.5], [1.0, 3.0]) { |v| v.min }
      result.should be_close(0.75, 1e-8)
    end
  end

  describe ".conclude" do
    it "clamps strength above one but propagates the original formula" do
      # Strength 3 * 1/2 = 3/2 is clamped; slope 3 gives weight 1/9,
      # hence confidence (1/9) / (1 + 1/9) = 1/10.
      strength, confidence = AtomSpace::Evidence.conclude([0.5], [1.0]) { |v| 3.0 * v[0] }
      strength.should eq(1.0)
      confidence.should be_close(0.1, 1e-8)
    end

    it "clamps strength below zero without discarding input evidence" do
      strength, confidence = AtomSpace::Evidence.conclude([0.5], [3.0]) { |v| v[0] - 1.0 }
      strength.should eq(0.0)
      confidence.should be_close(0.75, 1e-8)
    end
  end

  describe ".derive" do
    it "derives a SimpleTruthValue from heterogeneous TruthValues' confidences" do
      values = [
        AtomSpace::SimpleTruthValue.new(0.5, 0.75),
        AtomSpace::CountTruthValue.new(0.25, 0.5, 100.0),
      ] of AtomSpace::TruthValue
      result = AtomSpace::Evidence.derive(values) { |v| v.product }
      result.should be_a(AtomSpace::SimpleTruthValue)
      result.valid?.should be_true
      result.strength.should be_close(0.125, 1e-12)
      # Weights 3 and 1 (not count 100): spread 1/48 + 1/4 = 13/48,
      # weight 48/13 is below total 4, confidence 48/(13 + 48) = 48/61.
      result.confidence.should be_close(48.0 / 61.0, 1e-8)
    end
  end

  describe ".revise_all" do
    it "leaves the prior standing when there is nothing to pool" do
      AtomSpace::Evidence.revise_all([] of Tuple(Float64, Float64)).should eq({0.5, 0.0})
    end

    it "returns a single estimate unchanged" do
      AtomSpace::Evidence.revise_all([{0.25, 0.75}]).should eq({0.25, 0.75})
    end

    it "agrees with binary revision for two estimates" do
      AtomSpace::Evidence.revise_all([{0.2, 0.75}, {0.8, 0.5}])
        .should eq(AtomSpace::Evidence.revise(0.2, 0.75, 0.8, 0.5))
    end

    it "does not depend on the order of the estimates" do
      estimates = [{0.2, 0.75}, {0.8, 0.5}, {0.5, 0.25}]
      expected = AtomSpace::Evidence.revise_all(estimates)
      estimates.permutations.each do |order|
        strength, confidence = AtomSpace::Evidence.revise_all(order)
        strength.should be_close(expected[0], 1e-12)
        confidence.should be_close(expected[1], 1e-12)
      end
    end

    it "adds the weights and takes the evidence-weighted mean strength" do
      # Three estimates of weight 1 each: total weight 3, confidence 3/4.
      strength, confidence = AtomSpace::Evidence.revise_all([{0.2, 0.5}, {0.6, 0.5}, {0.9, 0.5}])
      strength.should be_close(1.7 / 3.0, 1e-12)
      confidence.should be_close(0.75, 1e-12)
    end

    it "lets one certain estimate dominate every uncertain one" do
      AtomSpace::Evidence.revise_all([{0.25, 1.0}, {0.75, 0.75}, {0.5, 0.5}]).should eq({0.25, 1.0})
    end

    it "averages two or more certain estimates" do
      AtomSpace::Evidence.revise_all([{0.25, 1.0}, {0.75, 1.0}, {0.5, 1.0}]).should eq({0.5, 1.0})
    end

    it "ignores estimates without evidence" do
      AtomSpace::Evidence.revise_all([{0.25, 0.0}, {0.75, 0.75}]).should eq({0.75, 0.75})
    end
  end
end
