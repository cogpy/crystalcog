require "spec"
require "../../src/pln/pln"

private def tv(s : Float64, c : Float64) : AtomSpace::SimpleTruthValue
  AtomSpace::SimpleTruthValue.new(s, c)
end

private def confidence_of(weight : Float64) : Float64
  weight / (1.0 + weight)
end

describe PLN::Evidence do
  it "reads a confidence as evidence in units of the prior" do
    PLN::Evidence.weight(0.5).should eq(1.0)
    PLN::Evidence.weight(0.9).should be_close(9.0, 1e-12)
    PLN::Evidence.weight(0.0).should eq(0.0)
    PLN::Evidence.weight(1.0).infinite?.should be_truthy
    PLN::Evidence.confidence(9.0).should be_close(0.9, 1e-12)
    PLN::Evidence.confidence(Float64::INFINITY).should eq(1.0)
    PLN::Evidence.confidence(0.0).should eq(0.0)
    # k = 800 observations or k = 1: 400 against 800 and 0.5 against 1 are
    # the same weight, and the same confidence.
    PLN::Evidence.confidence(400.0 / 800.0).should be_close(400.0 / 1200.0, 1e-12)
  end

  it "keeps the weight of an input passed through and adds a product's inputs in series" do
    same = PLN::Evidence.propagate([0.7], [9.0]) { |v| v[0] }
    same.should be_close(9.0, 1e-6)
    # At strength 1 a product needs each input in full: 1/w = 1/9 + 1/4.
    series = PLN::Evidence.propagate([1.0, 1.0], [9.0, 4.0]) { |v| (v[0] * v[1]).clamp(0.0, 1.0) }
    series.should be_close(1.0 / (1.0 / 9 + 1.0 / 4), 1e-6)
    # An input the formula leans on by 0.3 counts 0.09 of its uncertainty.
    leaning = PLN::Evidence.propagate([0.3, 1.0], [9.0, 4.0]) { |v| v[0] * v[1] }
    leaning.should be_close(1.0 / (1.0 / 9 + 0.09 / 4), 1e-6)
    # Leaning on both by half or less would make 1/(0.25/9 + 0.09/4), about
    # 19.9, more than the 13 the two bring; 13 is what it gets.
    PLN::Evidence.propagate([0.3, 0.5], [9.0, 4.0]) { |v| v[0] * v[1] }.should eq(13.0)
  end

  it "gives nothing where an input the formula needs has no evidence, and no more than the inputs bring" do
    PLN::Evidence.propagate([0.5, 0.5], [9.0, 0.0]) { |v| v[0] * v[1] }.should eq(0.0)
    # A constant formula leans on nothing: it gets all its inputs bring.
    PLN::Evidence.propagate([0.5, 0.5], [9.0, 4.0]) { |_| 0.25 }.should eq(13.0)
    certain = PLN::Evidence.propagate([0.5, 0.5], [Float64::INFINITY, Float64::INFINITY]) { |v| v[0] * v[1] }
    certain.infinite?.should be_truthy
  end

  it "takes the rate from the side that moves where the formula is held at a bound" do
    # x*y at x = y = 1 cannot rise; falling, it moves at rate 1 in each.
    PLN::Evidence.propagate([1.0, 1.0], [9.0, 9.0]) { |v| (v[0] * v[1]).clamp(0.0, 1.0) }.should be_close(4.5, 1e-6)
  end
end

describe "PLN revision with evidence weights" do
  it "adds the weights and weighs the strengths by them" do
    revised = PLN.revise_truth_values(tv(0.8, 0.9), tv(0.2, 0.5))
    revised.confidence.should be_close(10.0 / 11.0, 1e-12)
    revised.strength.should be_close((0.8 * 9 + 0.2 * 1) / 10.0, 1e-12)
    # Revision is the same in either order and grows with every piece.
    PLN.revise_truth_values(tv(0.2, 0.5), tv(0.8, 0.9)).confidence.should be_close(revised.confidence, 1e-12)
  end

  it "lets a certain estimate outweigh any other" do
    PLN.revise_truth_values(tv(0.3, 1.0), tv(0.9, 0.99)).should eq(tv(0.3, 1.0))
    PLN.revise_truth_values(tv(0.3, 0.5), tv(0.9, 1.0)).should eq(tv(0.9, 1.0))
    PLN.revise_truth_values(tv(0.2, 1.0), tv(0.6, 1.0)).strength.should be_close(0.4, 1e-12)
    PLN.revise_truth_values(tv(0.4, 0.0), tv(0.9, 0.0)).should eq(tv(0.4, 0.0))
  end
end

describe "PLN rules with evidence weights" do
  it "needs no assumption for a chain from a term wholly inside the middle one" do
    space = AtomSpace::AtomSpace.new
    a, b, c = %w(a b c).map { |name| space.add_concept_node(name) }
    premise = space.add_inheritance_link(a, b, tv(1.0, 0.9))
    space.add_inheritance_link(b, c, tv(0.6, 0.9))
    conclusion = PLN::DeductionRule.new.apply(premise, space).not_nil!
    # 1/w = 0.6**2/9 + 1/9; the assumption about a outside b decides nothing.
    w = 1.0 / (0.36 / 9 + 1.0 / 9)
    conclusion.truth_value.confidence.should be_close(confidence_of(w), 1e-6)
  end

  it "weakens a converse whose terms have no probability, and keeps one whose terms do" do
    space = AtomSpace::AtomSpace.new
    a = space.add_concept_node("a")
    b = space.add_concept_node("b")
    link = space.add_inheritance_link(a, b, tv(0.8, 0.9))
    plain = PLN::InversionRule.new.apply(link, space).not_nil!
    plain.truth_value.confidence.should be < 0.6

    known = AtomSpace::AtomSpace.new
    ka = known.add_concept_node("a", tv(0.3, 0.9))
    kb = known.add_concept_node("b", tv(0.6, 0.9))
    klink = known.add_inheritance_link(ka, kb, tv(0.8, 0.9))
    inverse = PLN::InversionRule.new.apply(klink, known).not_nil!
    inverse.truth_value.strength.should be_close(0.4, 1e-12)
    # s_ba = s_ab*s_a/s_b leans on its inputs by 0.5, 4/3 and -2/3.
    w = 9.0 / (0.25 + (0.8 / 0.6) ** 2 + (0.8 * 0.3 / 0.36) ** 2)
    inverse.truth_value.confidence.should be_close(confidence_of(w), 1e-6)
  end

  it "reads P(B|not A) from a link from (NotLink A) to B when there is one" do
    space = AtomSpace::AtomSpace.new
    rain = space.add_concept_node("rain", tv(0.6, 0.9))
    wet = space.add_concept_node("wet")
    rule = space.add_inheritance_link(rain, wet, tv(0.9, 0.9))
    # Without it: 0.2, assumed with the prior's weight.
    guessed = PLN::Formulas.modus_ponens_value(rule.as(AtomSpace::Link), rain.truth_value, space)
    guessed[0].should be_close(0.9 * 0.6 + 0.2 * 0.4, 1e-12)
    w = 1.0 / (0.6 ** 2 / 9 + 0.7 ** 2 / 9 + 0.4 ** 2 / 1)
    guessed[1].should be_close(confidence_of(w), 1e-6)

    dry = space.add_link(AtomSpace::AtomType::NOT_LINK, [rain])
    space.add_inheritance_link(dry, wet, tv(0.05, 0.95))
    read = PLN::Formulas.modus_ponens_value(rule.as(AtomSpace::Link), rain.truth_value, space)
    read[0].should be_close(0.9 * 0.6 + 0.05 * 0.4, 1e-12)
    w = 1.0 / (0.6 ** 2 / 9 + 0.85 ** 2 / 9 + 0.4 ** 2 / 19)
    read[1].should be_close(confidence_of(w), 1e-6)
    read[1].should be > guessed[1]

    concluded = PLN::ModusPonensRule.new.apply(rule, space).not_nil!
    concluded.truth_value.strength.should be_close(read[0], 1e-12)
  end

  it "takes a predicate's other applications for this one only as far as the assumption that it is typical" do
    space = AtomSpace::AtomSpace.new
    likes = space.add_node(AtomSpace::AtomType::PREDICATE_NODE, "likes")
    people = %w(ann bob cy dee).map { |name| space.add_concept_node(name) }
    space.add_link(AtomSpace::AtomType::EVALUATION_LINK, [likes, space.add_list_link([people[0], people[1]])], tv(0.9, 0.9))
    space.add_link(AtomSpace::AtomType::EVALUATION_LINK, [likes, space.add_list_link([people[0], people[2]])], tv(0.5, 0.5))
    unknown = space.add_link(AtomSpace::AtomType::EVALUATION_LINK, [likes, space.add_list_link([people[0], people[3]])], tv(0.5, 0.0))
    PLN::EvaluationRule.new.apply(unknown, space).should be(unknown)
    unknown.truth_value.strength.should be_close((0.9 * 9 + 0.5 * 1) / 10.0, 1e-9)
    # 1/w = 1/10 for the pooled evidence + 1 for the assumption.
    unknown.truth_value.confidence.should be_close(confidence_of(1.0 / 1.1), 1e-6)
    unknown.truth_value.confidence.should be < 0.5
  end

  it "weighs joint probabilities by the evidence of both parts" do
    joint = PLN::JointProbability.independent(tv(1.0, 0.9), tv(1.0, 0.8))
    joint.confidence.should be_close(confidence_of(1.0 / (1.0 / 9 + 1.0 / 4)), 1e-6)
    either = PLN::JointProbability.noisy_or(tv(0.0, 0.9), tv(0.0, 0.8))
    either.confidence.should be_close(joint.confidence, 1e-6)
  end
end

describe "PLN iterations" do
  it "draws one conclusion per premise and rule in an iteration, unless told to draw them all" do
    space = AtomSpace::AtomSpace.new
    hub = space.add_concept_node("hub")
    spokes = Array.new(5) { |i| space.add_concept_node("s#{i}") }
    root = space.add_concept_node("root")
    space.add_inheritance_link(root, hub, tv(0.9, 0.9))
    spokes.each { |spoke| space.add_inheritance_link(hub, spoke, tv(0.8, 0.9)) }

    engine = PLN.create_engine(space)
    engine.conclusions_per_premise.should eq(1)
    expect_raises(ArgumentError) { engine.conclusions_per_premise = 0 }
    engine.reason(1)
    spokes.count { |spoke| space.find_link(AtomSpace::AtomType::INHERITANCE_LINK, root, spoke) }.should eq(1)

    all = AtomSpace::AtomSpace.new
    all_hub = all.add_concept_node("hub")
    all_root = all.add_concept_node("root")
    all_spokes = Array.new(5) { |i| all.add_concept_node("s#{i}") }
    all.add_inheritance_link(all_root, all_hub, tv(0.9, 0.9))
    all_spokes.each { |spoke| all.add_inheritance_link(all_hub, spoke, tv(0.8, 0.9)) }
    drawing = PLN.create_engine(all)
    drawing.conclusions_per_premise = nil
    drawing.reason(1)
    # Iteration 1 holds every conclusion one step deep.
    all_spokes.each do |spoke|
      all.find_link(AtomSpace::AtomType::INHERITANCE_LINK, all_root, spoke).should_not be_nil
    end
  end

  it "reaches the same graph by the stock context and by direct scans" do
    build = -> do
      space = AtomSpace::AtomSpace.new
      nodes = Array.new(8) { |i| space.add_concept_node("n#{i}", tv(0.4, 0.8)) }
      random = Random.new(3)
      14.times { space.add_inheritance_link(nodes.sample(random), nodes.sample(random), tv(0.7, 0.8)) }
      space
    end
    signature = ->(space : AtomSpace::AtomSpace) do
      space.get_all_atoms.map { |atom| "#{atom}|#{atom.truth_value.strength}|#{atom.truth_value.confidence}" }.sort
    end
    [1, 2, nil].each do |limit|
      stock = build.call
      paced = PLN.create_engine(stock)
      paced.conclusions_per_premise = limit
      paced.reason(3)
      # A rule of the caller's own turns the context off; this one applies to nothing.
      direct = build.call
      engine = PLN::PLNEngine.new(direct)
      engine.add_rule(NoRule.new)
      engine.conclusions_per_premise = limit
      engine.reason(3)
      signature.call(direct).should eq(signature.call(stock))
    end
  end
end

private class NoRule < PLN::PLNRule
  def name : String
    "NoRule"
  end

  def applies_to?(premise : AtomSpace::Atom) : Bool
    false
  end

  def apply(premise : AtomSpace::Atom, atomspace : AtomSpace::AtomSpace) : AtomSpace::Atom?
    nil
  end
end
