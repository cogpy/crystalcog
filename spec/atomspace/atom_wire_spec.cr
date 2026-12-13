require "spec"
require "../../src/atomspace/atomspace_core"
require "../../src/atomspace/atom_wire"

# Direct coverage for src/atomspace/atom_wire.cr: the content-addressed JSON
# form used to move atoms between AtomSpaces whose handles differ.

private def wire(atom)
  JSON.parse(AtomSpace::AtomWire.to_json(atom))
end

describe AtomSpace::AtomWire do
  describe ".to_json / .read" do
    it "writes a node with its name and truth value" do
      node = AtomSpace::ConceptNode.new("cat", AtomSpace::SimpleTruthValue.new(0.9, 0.8))
      data = wire(node)
      data["type"].as_s.should eq("CONCEPT_NODE")
      data["name"].as_s.should eq("cat")
      data["outgoing"]?.should be_nil
      data["truth_value"]["strength"].as_f.should eq(0.9)
      data["truth_value"]["confidence"].as_f.should eq(0.8)
    end

    it "nests a link's children instead of writing handles" do
      cat = AtomSpace::ConceptNode.new("cat")
      animal = AtomSpace::ConceptNode.new("animal")
      link = AtomSpace::InheritanceLink.new(cat, animal)
      data = wire(link)
      data["name"]?.should be_nil
      data["outgoing"].as_a.map { |c| c["name"].as_s }.should eq(["cat", "animal"])
    end

    it "round-trips a nested link detached from any AtomSpace" do
      link = AtomSpace::InheritanceLink.new(
        AtomSpace::ConceptNode.new("cat"),
        AtomSpace::ConceptNode.new("animal"),
        AtomSpace::SimpleTruthValue.new(0.7, 0.6))
      copy = AtomSpace::AtomWire.read(wire(link))
      copy.type.should eq(AtomSpace::AtomType::INHERITANCE_LINK)
      copy.outgoing.map(&.name).should eq(["cat", "animal"])
      copy.truth_value.strength.should eq(0.7)
      copy.truth_value.confidence.should eq(0.6)
    end

    it "round-trips every truth value kind" do
      tvs = [
        AtomSpace::SimpleTruthValue.new(0.5, 0.25),
        AtomSpace::CountTruthValue.new(0.5, 0.25, 12.0),
        AtomSpace::IndefiniteTruthValue.new(0.2, 0.6, 0.3),
        AtomSpace::FuzzyTruthValue.new(0.5, 0.25, 0.1),
      ] of AtomSpace::TruthValue
      tvs.each do |tv|
        back = AtomSpace::AtomWire.read(wire(AtomSpace::ConceptNode.new("x", tv))).truth_value
        back.class.should eq(tv.class)
        back.should eq(tv)
        back.count.should eq(tv.count)
        back.confidence.should eq(tv.confidence)
      end
    end

    it "uses the default truth value when none is given" do
      data = JSON.parse(%({"type": "CONCEPT_NODE", "name": "bare"}))
      AtomSpace::AtomWire.read(data).truth_value.should eq(AtomSpace::TruthValue::DEFAULT_TV)
    end

    it "reads integer truth value numbers" do
      data = JSON.parse(%({"type": "CONCEPT_NODE", "name": "n", "truth_value": {"strength": 1, "confidence": 0}}))
      AtomSpace::AtomWire.read(data).truth_value.strength.should eq(1.0)
    end

    it "resolves integer outgoing handles through the receiver's block" do
      known = AtomSpace::ConceptNode.new("known")
      data = JSON.parse(%({"type": "LIST_LINK", "outgoing": [#{known.handle}, {"type": "CONCEPT_NODE", "name": "inline"}]}))
      link = AtomSpace::AtomWire.read(data) { |h| h == known.handle ? known.as(AtomSpace::Atom) : nil }
      link.outgoing.first.should be(known)
      link.outgoing.last.name.should eq("inline")
    end

    it "raises for an unknown handle and for abstract types" do
      data = JSON.parse(%({"type": "LIST_LINK", "outgoing": [424242]}))
      expect_raises(ArgumentError, /Unknown outgoing handle: 424242/) { AtomSpace::AtomWire.read(data) }
      expect_raises(ArgumentError, /concrete node or link/) do
        AtomSpace::AtomWire.read(JSON.parse(%({"type": "NODE", "name": "abstract"})))
      end
    end
  end

  describe ".address" do
    it "is stable across handles and sensitive to name, type and children" do
      a = AtomSpace::ConceptNode.new("cat")
      b = AtomSpace::ConceptNode.new("cat")
      AtomSpace::AtomWire.address(a).should eq(AtomSpace::AtomWire.address(b))
      AtomSpace::AtomWire.address(a).size.should eq(32)
      AtomSpace::AtomWire.address(a).should_not eq(AtomSpace::AtomWire.address(AtomSpace::ConceptNode.new("dog")))
      AtomSpace::AtomWire.address(a).should_not eq(AtomSpace::AtomWire.address(AtomSpace::PredicateNode.new("cat")))
    end

    it "hashes links over children in order" do
      x = AtomSpace::ConceptNode.new("x")
      y = AtomSpace::ConceptNode.new("y")
      xy = AtomSpace::AtomWire.address(AtomSpace::ListLink.new([x, y] of AtomSpace::Atom))
      yx = AtomSpace::AtomWire.address(AtomSpace::ListLink.new([y, x] of AtomSpace::Atom))
      xy.should_not eq(yx)
      xy.should eq(AtomSpace::AtomWire.address(AtomSpace::ListLink.new([x, y] of AtomSpace::Atom)))
    end

    it "matches pinned values, so every cluster node computes the same address" do
      cat = AtomSpace::ConceptNode.new("cat")
      animal = AtomSpace::ConceptNode.new("animal")
      AtomSpace::AtomWire.address(cat).should eq("bbbf60bb403ac6eac728968eeb65fbcf")
      AtomSpace::AtomWire.address(AtomSpace::InheritanceLink.new(cat, animal)).should eq("3cb710f395dca864197af87473fd67d0")
    end

    it "does not confuse names that differ only by length-prefix boundaries" do
      AtomSpace::AtomWire.address(AtomSpace::ConceptNode.new("a:b")).should_not eq(
        AtomSpace::AtomWire.address(AtomSpace::ConceptNode.new("a")))
    end
  end

  describe ".ring_position" do
    it "is deterministic and spreads different keys" do
      AtomSpace::AtomWire.ring_position("node-1").should eq(AtomSpace::AtomWire.ring_position("node-1"))
      AtomSpace::AtomWire.ring_position("node-1").should_not eq(AtomSpace::AtomWire.ring_position("node-2"))
      AtomSpace::AtomWire.ring_position("node-1").should eq(3861585884071264842_u64)
    end
  end

  describe ".intern" do
    it "adds a detached tree to an AtomSpace and returns the space's own atoms" do
      space = AtomSpace::AtomSpace.new
      link = AtomSpace::AtomWire.read(JSON.parse(
        %({"type": "INHERITANCE_LINK", "outgoing": [{"type": "CONCEPT_NODE", "name": "cat"}, {"type": "CONCEPT_NODE", "name": "animal"}]})))
      added = AtomSpace::AtomWire.intern(link, space)
      space.size.should eq(3)
      space.get_atom(added.handle).should be(added)
      AtomSpace::AtomWire.intern(link, space).should be(added)
      space.size.should eq(3)
    end

    it "returns an atom that is already the space's own instance" do
      space = AtomSpace::AtomSpace.new
      own = space.add_concept_node("own")
      AtomSpace::AtomWire.intern(own, space).should be(own)
      space.size.should eq(1)
    end

    it "overwrites an existing truth value when replace is set" do
      space = AtomSpace::AtomSpace.new
      space.add_concept_node("tv", AtomSpace::SimpleTruthValue.new(0.9, 0.9))
      incoming = AtomSpace::ConceptNode.new("tv", AtomSpace::SimpleTruthValue.new(0.1, 0.2))
      replaced = AtomSpace::AtomWire.intern(incoming, space, replace: true)
      replaced.truth_value.should eq(incoming.truth_value)
      space.size.should eq(1)
      space.get_nodes_by_name("tv").first.truth_value.strength.should eq(0.1)
    end
  end
end

private def wire_edge_node(name = "cat", tv : AtomSpace::TruthValue = AtomSpace::SimpleTruthValue.new(0.9, 0.8))
  AtomSpace::Node.new(AtomSpace::AtomType::CONCEPT_NODE, name, tv)
end

private def wire_edge_link
  AtomSpace::Link.new(AtomSpace::AtomType::INHERITANCE_LINK,
    [wire_edge_node, wire_edge_node("animal")] of AtomSpace::Atom,
    AtomSpace::SimpleTruthValue.new(0.7, 0.6))
end

describe AtomSpace::AtomWire do
  describe "wire edge cases" do
    it "allows the writer to be embedded in another JSON document" do
      data = JSON.parse(JSON.build do |json|
        json.object do
          json.field "atom" { AtomSpace::AtomWire.write(json, wire_edge_node) }
        end
      end)
      data["atom"].should eq(wire(wire_edge_node))
    end

    it "escapes quotes, newlines and Unicode in node names" do
      name = "a \"quoted\"\n猫"
      data = wire(wire_edge_node(name))
      data["name"].as_s.should eq(name)
      AtomSpace::AtomWire.read(data).name.should eq(name)
    end

    it "round-trips explicit count evidence without losing the count" do
      tv = AtomSpace::CountTruthValue.new(0.5, 0.6, 7.0)
      data = wire(wire_edge_node(tv: tv))
      data["truth_value"]["count"].as_f.should eq(7.0)
      restored = AtomSpace::AtomWire.read(data).truth_value.as(AtomSpace::CountTruthValue)
      restored.strength.should eq(0.5)
      restored.confidence.should eq(0.6)
      restored.count.should eq(7.0)
    end

    it "round-trips indefinite lower and upper bounds explicitly" do
      tv = AtomSpace::IndefiniteTruthValue.new(0.2, 0.8, 0.6)
      restored = AtomSpace::AtomWire.read(wire(wire_edge_node(tv: tv))).truth_value.as(AtomSpace::IndefiniteTruthValue)
      restored.lower.should eq(0.2)
      restored.upper.should eq(0.8)
      restored.confidence.should eq(0.6)
    end

    it "round-trips fuzzy uncertainty explicitly" do
      tv = AtomSpace::FuzzyTruthValue.new(0.4, 0.5, 0.3)
      restored = AtomSpace::AtomWire.read(wire(wire_edge_node(tv: tv))).truth_value.as(AtomSpace::FuzzyTruthValue)
      restored.strength.should eq(0.4)
      restored.confidence.should eq(0.5)
      restored.uncertainty.should eq(0.3)
    end

    it "defaults an explicitly null truth value" do
      data = JSON.parse(%({"type":"CONCEPT_NODE","name":"dog","truth_value":null}))
      AtomSpace::AtomWire.read(data).truth_value.should eq(AtomSpace::TruthValue::DEFAULT_TV)
    end

    it "propagates the resolver through nested links" do
      known = wire_edge_node
      data = JSON.parse(%({"type":"LIST_LINK","outgoing":[{"type":"LIST_LINK","outgoing":[#{known.handle}]}]}))
      atom = AtomSpace::AtomWire.read(data) { |handle| handle == known.handle ? known : nil }
      atom.outgoing[0].outgoing[0].should be(known)
    end

    it "rejects a handle the supplied resolver cannot find" do
      data = JSON.parse(%({"type":"LIST_LINK","outgoing":[42]}))
      expect_raises(ArgumentError, "Unknown outgoing handle: 42") do
        AtomSpace::AtomWire.read(data) { |_handle| nil.as(AtomSpace::Atom?) }
      end
    end
  end

  describe "content address edge cases" do
    it "uses UTF-8 byte length rather than character count" do
      # Enum interpolation uses AtomType#to_s(IO), without underscores.
      expected = Digest::SHA256.hexdigest("N:CONCEPTNODE:3:猫")[0, 32]
      AtomSpace::AtomWire.address(wire_edge_node("猫")).should eq(expected)
    end

    it "keeps content addresses independent of truth values" do
      first = wire_edge_node
      second = wire_edge_node(tv: AtomSpace::SimpleTruthValue.new(0.1, 0.2))
      first.handle.should_not eq(second.handle)
      first.truth_value.should_not eq(second.truth_value)
      AtomSpace::AtomWire.address(first).should eq(AtomSpace::AtomWire.address(second))
    end

    it "hashes links over independently computed child addresses" do
      cat = Digest::SHA256.hexdigest("N:CONCEPTNODE:3:cat")[0, 32]
      animal = Digest::SHA256.hexdigest("N:CONCEPTNODE:6:animal")[0, 32]
      expected = Digest::SHA256.hexdigest("L:INHERITANCELINK:#{cat},#{animal}")[0, 32]
      AtomSpace::AtomWire.address(wire_edge_link).should eq(expected)
    end

    it "gives a round-tripped nested graph with repeated children the same address" do
      child = wire_edge_link
      original = AtomSpace::Link.new(AtomSpace::AtomType::LIST_LINK, [child, child] of AtomSpace::Atom)
      restored = AtomSpace::AtomWire.read(wire(original))
      AtomSpace::AtomWire.address(restored).should eq(AtomSpace::AtomWire.address(original))
    end

    it "matches a fixed independent big-endian hash-ring vector" do
      # SHA-256("cat") starts 77af778b51abd4a3.
      AtomSpace::AtomWire.ring_position("cat").should eq(0x77af778b51abd4a3_u64)
    end
  end

  describe "intern merge and replacement" do
    it "pools differing truth values by default instead of replacing them" do
      space = AtomSpace::AtomSpace.new
      original_tv = AtomSpace::SimpleTruthValue.new(0.1, 0.1)
      incoming = wire_edge_node
      before = space.add_node(AtomSpace::AtomType::CONCEPT_NODE, "cat", original_tv)
      expected = original_tv.merge(incoming.truth_value)
      added = AtomSpace::AtomWire.intern(incoming, space)
      added.should be(before)
      added.truth_value.should eq(expected)
      added.truth_value.should_not eq(incoming.truth_value)
      space.size.should eq(1)
    end

    it "replaces both link and child truth values when requested" do
      space = AtomSpace::AtomSpace.new
      old_tv = AtomSpace::SimpleTruthValue.new(0.1, 0.1)
      cat = space.add_node(AtomSpace::AtomType::CONCEPT_NODE, "cat", old_tv)
      animal = space.add_node(AtomSpace::AtomType::CONCEPT_NODE, "animal", old_tv)
      existing = space.add_link(AtomSpace::AtomType::INHERITANCE_LINK, [cat, animal] of AtomSpace::Atom, old_tv)
      incoming = wire_edge_link
      replaced = AtomSpace::AtomWire.intern(incoming, space, replace: true)
      replaced.should be(existing)
      replaced.truth_value.should eq(incoming.truth_value)
      replaced.outgoing.map(&.truth_value).should eq(incoming.outgoing.map(&.truth_value))
      space.size.should eq(3)
    end
  end
end
