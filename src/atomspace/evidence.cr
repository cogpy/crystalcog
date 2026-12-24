# How much evidence stands behind a truth value, shared by PLN and the URE.

module AtomSpace
  # How much evidence stands behind a truth value, and how it carries
  # through a formula.
  #
  # A confidence is c = n/(n + k): n observations against a prior worth
  # k. The weight w = c/(1 - c) = n/k is the evidence in units of the
  # prior, and k drops out of everything below.
  #
  # - Two independent estimates of one thing add their weights (revision).
  # - A conclusion drawn by a formula f from inputs x_i of weights w_i has
  #   1/w = sum_i (df/dx_i)^2 / w_i: each input's uncertainty, taken as
  #   1/w_i, reaches the conclusion as much as the conclusion leans on that
  #   input. One input passed through unchanged keeps its weight; inputs a
  #   product needs in full add like resistors in series, so the conclusion
  #   is never surer than its weakest input; an input the conclusion
  #   barely depends on barely matters.
  # - An assumption is an input of weight 1, the prior's own: as likely
  #   right as wrong.
  # - No conclusion holds more evidence than its inputs bring together.
  module Evidence
    ASSUMED =    1.0
    STEP    = 1.0e-6

    def self.weight(tv : TruthValue) : Float64
      weight(tv.confidence)
    end

    def self.weight(confidence : Float64) : Float64
      c = confidence.clamp(0.0, 1.0)
      c >= 1.0 ? Float64::INFINITY : c / (1.0 - c)
    end

    def self.confidence(weight : Float64) : Float64
      return 1.0 if weight.infinite?
      return 0.0 unless weight > 0.0
      (weight / (1.0 + weight)).clamp(0.0, 1.0)
    end

    # The weight of formula(values), from the weights of the values.
    def self.propagate(values : Array(Float64), weights : Array(Float64), &formula : Array(Float64) -> Float64) : Float64
      spread = 0.0
      values.each_index do |i|
        w = weights[i]
        next if w.infinite?
        rate = slope(values, i, formula)
        next if rate == 0.0
        return 0.0 unless w > 0.0
        spread += rate * rate / w
      end
      total = weights.sum
      spread > 0.0 ? Math.min(1.0 / spread, total) : total
    end

    # Strength and confidence of formula(values).
    def self.conclude(values : Array(Float64), weights : Array(Float64), &formula : Array(Float64) -> Float64) : {Float64, Float64}
      {formula.call(values).clamp(0.0, 1.0), confidence(propagate(values, weights, &formula))}
    end

    # Revision: two independent estimates of one thing pool their
    # evidence. The weights add and the strength is the mean of the two,
    # weighted by evidence. Certain estimates outweigh any others; two
    # certain ones are averaged.
    def self.revise(strength1 : Float64, confidence1 : Float64, strength2 : Float64, confidence2 : Float64) : {Float64, Float64}
      w1 = weight(confidence1)
      w2 = weight(confidence2)
      # An estimate without evidence adds nothing, and the other stands as
      # it is.
      return {strength1, confidence1} unless w2 > 0.0
      return {strength2, confidence2} unless w1 > 0.0
      if w1.infinite? || w2.infinite?
        strength = if w1.infinite? && w2.infinite?
                     (strength1 + strength2) / 2.0
                   else
                     w1.infinite? ? strength1 : strength2
                   end
        return {strength.clamp(0.0, 1.0), 1.0}
      end
      total = w1 + w2
      {((w1 * strength1 + w2 * strength2) / total).clamp(0.0, 1.0), confidence(total)}
    end

    # Revision of any number of independent estimates of one thing, in one
    # pass: the weights add and the strength is their weighted mean, so the
    # result does not depend on the order the estimates arrive in. A certain
    # estimate dominates every uncertain one, and two or more certain
    # estimates average, exactly as repeated binary revision would.
    # Estimates without evidence contribute nothing; with no estimates at
    # all the prior stands, half sure and without evidence.
    def self.revise_all(estimates : Enumerable(Tuple(Float64, Float64))) : {Float64, Float64}
      total = 0.0
      weighted = 0.0
      certain = 0.0
      certain_count = 0
      estimates.each do |(strength, confidence)|
        w = weight(confidence)
        if w.infinite?
          certain += strength
          certain_count += 1
          next
        end
        next unless w > 0.0
        total += w
        weighted += strength * w
      end
      unless certain_count == 0
        return {(certain / certain_count).clamp(0.0, 1.0), 1.0}
      end
      return {0.5, 0.0} if total == 0.0
      {(weighted / total).clamp(0.0, 1.0), confidence(total)}
    end

    # The truth value formula(strengths) has, with the evidence the truth
    # values bring.
    def self.derive(values : Array(TruthValue), &formula : Array(Float64) -> Float64) : SimpleTruthValue
      strength, confidence = conclude(values.map(&.strength), values.map { |tv| weight(tv) }, &formula)
      SimpleTruthValue.new(strength, confidence)
    end

    # The formula's rate of change in input i, by a central difference.
    # Where the formula does not move on one side, held at a bound (a
    # strength of 1 cannot rise) or at the least of equal values (raising
    # one of two equal parts of a minimum leaves it), the side that still
    # moves gives the rate.
    private def self.slope(values : Array(Float64), i : Int32, formula : Array(Float64) -> Float64) : Float64
      here = formula.call(values)
      shifted = values.dup
      shifted[i] = values[i] + STEP
      up = formula.call(shifted)
      shifted[i] = values[i] - STEP
      down = formula.call(shifted)
      if up == here
        (here - down) / STEP
      elsif down == here
        (up - here) / STEP
      else
        (up - down) / (2.0 * STEP)
      end
    end
  end
end
