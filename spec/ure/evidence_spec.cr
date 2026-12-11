require "spec"
require "../../src/ure/ure"

private def tv(s : Float64, c : Float64) : AtomSpace::SimpleTruthValue
  AtomSpace::SimpleTruthValue.new(s, c)
end

private def fact(space : AtomSpace::AtomSpace, predicate : String, a : String, b : String,
                 value : AtomSpace::TruthValue) : AtomSpace::Atom
  space.add_evaluation_link(space.add_predicate_node(predicate),
    space.add_list_link([space.add_concept_node(a), space.add_concept_node(b)] of AtomSpace::Atom), value)
end

private def implication(space : AtomSpace::AtomSpace, from : AtomSpace::Atom, to : AtomSpace::Atom,
                        value : AtomSpace::TruthValue) : AtomSpace::Atom
  space.add_link(AtomSpace::AtomType::IMPLICATION_LINK, [from, to] of AtomSpace::Atom, value)
end

describe "URE conclusions hold the evidence of their premises" do
  it "draws modus ponens as sure as the evidence for the weaker premise" do
    space = AtomSpace::AtomSpace.new
    rain = fact(space, "falls", "rain", "town", tv(0.6, 0.5))
    wet = space.add_evaluation_link(space.add_predicate_node("wet"),
      space.add_list_link([space.add_concept_node("street")] of AtomSpace::Atom))
    rule = implication(space, rain, wet, tv(0.9, 0.9))

    # The antecedent, at 0.6, is what holds the conclusion down; the
    # implication could move a little and change nothing.
    concluded = URE::ModusPonensRule.new.apply([rule, rain], space).not_nil!
    concluded.truth_value.strength.should be_close(0.6, 1e-9)
    concluded.truth_value.confidence.should be_close(0.5, 1e-9)

    # Turn it round: an antecedent surer of being true than the
    # implication leaves the implication to decide, with its evidence.
    space2 = AtomSpace::AtomSpace.new
    rain2 = fact(space2, "falls", "rain", "town", tv(0.95, 0.5))
    wet2 = space2.add_evaluation_link(space2.add_predicate_node("wet"),
      space2.add_list_link([space2.add_concept_node("street")] of AtomSpace::Atom))
    rule2 = implication(space2, rain2, wet2, tv(0.9, 0.9))
    concluded2 = URE::ModusPonensRule.new.apply([rule2, rain2], space2).not_nil!
    concluded2.truth_value.strength.should be_close(0.9, 1e-9)
    concluded2.truth_value.confidence.should be_close(0.9, 1e-9)
  end

  it "keeps a conclusion from certain premises certain" do
    space = AtomSpace::AtomSpace.new
    cat = space.add_concept_node("cat")
    mammal = space.add_concept_node("mammal")
    animal = space.add_concept_node("animal")
    first = space.add_inheritance_link(cat, mammal, tv(1.0, 1.0))
    second = space.add_inheritance_link(mammal, animal, tv(1.0, 1.0))

    concluded = URE::InheritanceTransitivityRule.new.apply([first, second], space).not_nil!
    {concluded.truth_value.strength, concluded.truth_value.confidence}.should eq({1.0, 1.0})
  end

  it "adds the premises of a chain in series, so each step is less sure" do
    space = AtomSpace::AtomSpace.new
    nodes = %w(a b c d).map { |name| space.add_concept_node(name) }
    links = 3.times.map { |i| space.add_inheritance_link(nodes[i], nodes[i + 1], tv(1.0, 0.9)) }.to_a
    rule = URE::InheritanceTransitivityRule.new

    # At strength 1 the product needs each link in full: weights 9 and 9
    # give 1/(1/9 + 1/9) = 4.5, and with the third link 1/(1/4.5 + 1/9) = 3.
    two = rule.apply([links[0], links[1]], space).not_nil!
    two.truth_value.confidence.should be_close(AtomSpace::Evidence.confidence(4.5), 1e-9)
    three = rule.apply([two, links[2]], space).not_nil!
    three.truth_value.confidence.should be_close(AtomSpace::Evidence.confidence(3.0), 1e-9)
  end

  it "has a pattern rule's own formula decide how the evidence carries" do
    space = AtomSpace::AtomSpace.new
    knows = fact(space, "knows", "ann", "bob", tv(0.8, 0.9))
    met = fact(space, "met", "bob", "ann", tv(0.4, 0.5))
    x, y = AtomSpace::VariableNode.new("$X"), AtomSpace::VariableNode.new("$Y")
    pattern = ->(predicate : String, a : AtomSpace::Atom, b : AtomSpace::Atom) {
      AtomSpace::Link.new(AtomSpace::AtomType::EVALUATION_LINK, [
        AtomSpace::Node.new(AtomSpace::AtomType::PREDICATE_NODE, predicate).as(AtomSpace::Atom),
        AtomSpace::Link.new(AtomSpace::AtomType::LIST_LINK, [a, b] of AtomSpace::Atom).as(AtomSpace::Atom),
      ] of AtomSpace::Atom).as(AtomSpace::Atom)
    }
    # Friends when either holds: a noisy-or, which leans on each premise
    # by how false the other is.
    rule = URE::PatternRule.new("friends", [pattern.call("knows", x, y), pattern.call("met", y, x)],
      pattern.call("friends", x, y)) do |values|
      AtomSpace::Evidence.derive(values) { |s| 1.0 - (1.0 - s[0]) * (1.0 - s[1]) }.as(AtomSpace::TruthValue)
    end

    concluded = rule.apply([knows, met], space).not_nil!
    concluded.truth_value.strength.should be_close(1.0 - 0.2 * 0.6, 1e-9)
    # d/d(knows) = 0.6, d/d(met) = 0.2; weights 9 and 1 give
    # 1/(0.36/9 + 0.04/1) = 12.5. That is more than the 10 the two bring
    # together, and no conclusion holds more evidence than its premises.
    (1.0 / (0.36 / 9.0 + 0.04 / 1.0)).should be_close(12.5, 1e-9)
    concluded.truth_value.confidence.should be_close(AtomSpace::Evidence.confidence(10.0), 1e-9)

    # Surer of met, and the formula's own figure is under the cap.
    space2 = AtomSpace::AtomSpace.new
    knows2 = fact(space2, "knows", "ann", "bob", tv(0.8, 0.5))
    met2 = fact(space2, "met", "bob", "ann", tv(0.4, 0.9))
    lighter = rule.apply([knows2, met2], space2).not_nil!
    lighter.truth_value.confidence.should be_close(AtomSpace::Evidence.confidence(1.0 / (0.36 / 1.0 + 0.04 / 9.0)), 1e-9)
  end

  it "answers a truth value query with the target's own truth value" do
    space = AtomSpace::AtomSpace.new
    dog = space.add_concept_node("dog")
    mammal = space.add_concept_node("mammal")
    animal = space.add_concept_node("animal")
    space.add_inheritance_link(dog, mammal, tv(0.9, 0.9))
    space.add_inheritance_link(mammal, animal, tv(0.5, 0.2))
    target = space.add_inheritance_link(dog, animal, tv(0.7, 0.6))
    chainer = URE::BackwardChainer.new(space)
    chainer.add_default_rules

    answer = chainer.truth_value_fulfillment_query(target).not_nil!
    {answer.strength, answer.confidence}.should eq({target.truth_value.strength, target.truth_value.confidence})
  end
end

describe "Merging truth values in the AtomSpace" do
  it "pools evidence, so two halfway-sure estimates make a surer one and not a certain one" do
    merged = tv(0.6, 0.5).merge(tv(0.8, 0.5))
    merged.strength.should be_close(0.7, 1e-12)
    merged.confidence.should be_close(2.0 / 3.0, 1e-12)
  end

  it "lets an estimate without evidence leave the other exactly as it was" do
    {tv(1.0, 0.0).merge(tv(0.7, 0.6)).strength, tv(1.0, 0.0).merge(tv(0.7, 0.6)).confidence}.should eq({0.7, 0.6})
    {tv(0.7, 0.6).merge(tv(1.0, 0.0)).strength, tv(0.7, 0.6).merge(tv(1.0, 0.0)).confidence}.should eq({0.7, 0.6})
  end

  it "lets a certain estimate outweigh any other" do
    merged = tv(0.2, 1.0).merge(tv(0.9, 0.99))
    {merged.strength, merged.confidence}.should eq({0.2, 1.0})
  end
end
