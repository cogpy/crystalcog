# PLN Reasoning Module

This document describes the PLN (Probabilistic Logic Networks) reasoning module implemented for the Agent-Zero Genesis cognitive architecture.

## Overview

The PLN reasoning module provides probabilistic logic reasoning capabilities to the Agent-Zero system, enabling sophisticated inference, learning, and meta-cognitive reflection. It integrates seamlessly with the existing cognitive kernel and ECAN attention allocation systems.

## Features

### Core PLN Functionality
- **Backward Chaining**: Goal-driven inference from premises to conclusions
- **Forward Chaining**: Data-driven inference from facts to new knowledge
- **Truth Value Reasoning**: Handles probabilistic truth values with strength and confidence
- **Rule-based Inference**: Includes common PLN rules (modus ponens, deduction, induction, abduction)

### Cognitive Integration
- **Meta-Cognitive Reflection**: PLN-powered self-assessment and adaptation
- **Attention Integration**: Works with ECAN attention allocation
- **Kernel Integration**: Seamlessly integrates with cognitive kernels
- **Knowledge Management**: Efficient storage and retrieval of facts and rules

## Architecture

### Components

1. **PLN Reasoner** (`pln-reasoning.scm`)
   - Core reasoning engine
   - Rule management
   - Knowledge base operations
   - Truth value computations

2. **Meta-Cognition Integration** (`meta-cognition.scm`)
   - Enhanced with real PLN reasoning
   - Meta-cognitive reflection using PLN
   - Cognitive state analysis

3. **Test Suite** (`pln-reasoning-tests.scm`)
   - Comprehensive test coverage
   - Integration tests
   - Validation scripts

## Usage

### Basic PLN Reasoning

```scheme
;; Create a PLN reasoner
(define reasoner (make-pln-reasoner))

;; Add knowledge with truth values (strength . confidence)
(pln-add-knowledge reasoner 'intelligent-agent (cons 0.9 0.85))
(pln-add-knowledge reasoner 'learning-capable (cons 0.8 0.9))

;; Perform backward chaining
(define result (pln-query reasoner 'backward-chain 'intelligent-agent))
```

### Cognitive Integration

```scheme
;; Create cognitive kernel
(define kernel (spawn-cognitive-kernel '(64 32) 0.8))

;; Perform PLN-enhanced meta-cognitive reflection
(define reflection (meta-cognitive-reflection kernel))

;; Access results
(define self-assessment (assoc-ref reflection 'self-assessment))
(define adaptation-suggestions (assoc-ref reflection 'adaptation-suggestions))
```

### AtomSpace Integration

```scheme
;; Create atomspace and add knowledge
(define atomspace (make-atomspace))
(hash-set! atomspace 'concept1 (cons 0.8 0.9))

;; Perform PLN reasoning on atomspace
(define result (pln-backward-chaining atomspace 'concept1))
```

## API Reference

### Core Functions

#### `make-pln-reasoner`
Creates a new PLN reasoner instance with default configuration.

#### `pln-add-knowledge reasoner knowledge-item truth-value`
Adds knowledge to the reasoner's knowledge base.

#### `pln-query reasoner query-type target [options...]`
Performs PLN reasoning with specified query type ('backward-chain or 'forward-chain).

#### `pln-get-strength truth-value`
Extracts strength component from truth value.

#### `pln-get-confidence truth-value`
Extracts confidence component from truth value.

### Cognitive Integration Functions

#### `cognitive-pln-reasoning cognitive-state query`
Performs PLN reasoning on cognitive state for specific query.

#### `meta-pln-inference kernel meta-goals`
Performs meta-level PLN inference about kernel state and goals.

#### `meta-cognitive-reflection kernel`
Enhanced meta-cognitive reflection using PLN reasoning.

## Configuration

### Default PLN Configuration
```scheme
'((max-iterations . 100)
  (confidence-threshold . 0.7)
  (strength-threshold . 0.5)
  (complexity-penalty . 0.1)
  (target-tv-strength . 0.9)
  (target-tv-confidence . 0.9))
```

### Strength formulas in the Crystal engine

`PLN::Formulas` (`src/pln/pln.cr`) holds the strength formulas the Crystal rules use. `s_ab` reads P(B|A) and `s_a` is the term probability P(A).

| Rule | Formula |
|---|---|
| Deduction (A→B, B→C ⊢ A→C) | `s_ab*s_bc + (1 - s_ab)*(s_c - s_b*s_bc)/(1 - s_b)` |
| Inversion (A→B ⊢ B→A) | `s_ab*s_a/s_b` (Bayes) |
| Abduction (A→B, C→B ⊢ A→C) | invert C→B, then deduce through B |
| Induction (A→B, A→C ⊢ B→C) | invert A→B, then deduce through A |
| Modus ponens (A→B, A ⊢ B) | `s_ab*s_a + P(B|not A)*(1 - s_a)` |

- A node has a term probability when its truth value has confidence above zero; its strength is then read as P(node).
- When a node involved has none, deduction uses `s_ab*s_bc`, inversion keeps the strength, and abduction and induction use the odds that the two premises agree.
- Modus ponens reads P(B|not A) from a link of the same type from `(NotLink A)` to `B` when the AtomSpace has one, and otherwise takes 0.2.
- `Formulas.consistent?(s_a, s_b, s_ab)` tells whether a conditional probability is possible for the given term probabilities.
- Induction is available as a formula; the stock engine has no induction rule.

### Confidence is evidence

A confidence is read as evidence. PLN's `c = n/(n + k)` counts `n` observations against a prior worth `k`; `PLN::Evidence` (the AtomSpace's `AtomSpace::Evidence`, which the URE and the AtomSpace's own merging use too) works with the weight `w = c/(1 - c) = n/k`, the evidence in units of the prior, so `k` never has to be chosen.

- **Revision adds weights.** Two independent estimates of one thing give `w = w1 + w2`, and the strength is their mean weighted by `w1` and `w2`. Two estimates at confidence 0.5 give 2/3. A certain estimate (confidence 1) outweighs every uncertain one; two certain ones are averaged. The AtomSpace merges the truth values of an atom added twice the same way.
- **A rule's conclusion gets the weight its inputs give it.** For a conclusion `f(x_1, ..., x_m)` from inputs of weights `w_i`, `1/w = sum (df/dx_i)^2 / w_i`. Each input's uncertainty, taken as `1/w_i`, reaches the conclusion as far as the conclusion leans on that input. One input passed through unchanged keeps its weight. Inputs a product needs in full add like resistors in series. An input the conclusion barely depends on barely counts. The rates are taken by central differences on the strength formula itself; where the formula is held at 0 or 1 on one side, the side that still moves gives the rate.
- **What a formula reads is an input.** That means its premise links, and also the term probabilities it uses, each with its own weight.
- **An assumption is an input of weight 1**, the prior's own: as likely right as wrong. These are the assumptions:
  - Deduction without term probabilities assumes that the part of A outside B reaches no C. That assumption decides `1 - s_ab` of the answer: when every A is a B, the chain needs no assumption at all.
  - Inversion without term probabilities assumes `P(A) = P(B)`.
  - Abduction and induction without term probabilities assume even prior odds. The odds matter as much as `s*(1 - s)` of the answer, so a decisive agreement hardly rests on them.
  - Modus ponens without a `(NotLink A)` link takes `P(B|not A) = 0.2`.
  - The evaluation rule takes one application of a predicate to be like the predicate's other applications. That conclusion is never surer than 0.5.
- **No conclusion holds more evidence than its inputs bring together** (`w <= sum w_i`).

Two premises at confidence 0.9 (weight 9), chained with `s_ab = 1`, give weight 4.5, confidence 0.82. The same chain with `s_ab = 0.8` and no term probabilities also carries the assumption about the fifth of A outside B. `JointProbability`, the conditional and higher-order rules, and revision all use the same rule.

### How far one iteration goes

`PLNEngine#conclusions_per_premise` (default 1) is how many new conclusions one premise may yield to one rule in an iteration. With the default, an iteration's work stays near the size of the graph, and a premise's further conclusions come in later iterations. With `nil`, one pass draws all of them, so iteration `n` holds every conclusion `n` steps deep. On a dense graph that is most of the closure within two or three iterations: a random graph of 300 nodes and 600 links reaches 87,000 links. The stock context and the direct scan used with custom rules reach the same graph either way.

### Evidence is counted once

A conclusion can often be derived in more than one way. The engine combines a derivation with what is already known only when the two rest on different evidence, and then exactly once, however many iterations run:

- The first derivation creates the conclusion with the formula's strength and confidence.
- Every link rests on a set of asserted links: an asserted link on itself, a derived link on everything its premises rest on.
- A derivation of a conclusion that exists already is revised into it with `PLN.revise_truth_values`, which adds the evidence of the two, when its premises rest on none of the asserted links the conclusion rests on. The conclusion then rests on those as well.
- A derivation that shares any asserted link with the conclusion adds nothing. That covers the same premises met again, a second chain that reuses part of the first, and a conclusion coming back to itself: `A→B` inverted to `B→A` and inverted back is not new evidence for `A→B`, and nor is the longer way round, where `A→B` and `B→C` give `A→C`, then `C→A`, then `C→B`, whose inverse is `B→C` again.
- The same pair of premises is never tried a second time, so running more iterations does not inflate confidence.

`PLN::Provenance` keeps the record: which rule has used which premises, and for each link the asserted links it rests on, as a sorted list of numbers. `independent?(known, *premises)` compares those lists, so the check costs no more than their length. The stock deduction, inversion and abduction rules share one record per engine.

A chain that overlaps an earlier one only in part is left out whole, so the part of it that was new is not counted.

### Available PLN Rules
- **Modus Ponens**: If A implies B and A is true, then B is true
- **Deduction**: If A implies B and B implies C, then A implies C
- **Induction**: Generalization from specific instances
- **Abduction**: Inference to the best explanation
- **Similarity**: Symmetric similarity relationships
- **Inheritance**: Transitive inheritance relationships

## Testing

### Run PLN-specific Tests
```bash
# Run comprehensive PLN reasoning tests
./tests/agent-zero/pln-integration-test.sh
```

### Test Coverage
- PLN reasoner creation and configuration
- Knowledge management operations
- Backward and forward chaining
- Cognitive integration
- Meta-cognitive reflection
- Truth value operations
- Error handling

## Examples

See `examples/agent-zero-pln-usage.scm` for comprehensive usage examples including:
- Basic PLN reasoning
- Cognitive integration
- Knowledge-based reasoning
- Multi-kernel attention allocation
- Advanced PLN integration

## Integration with Agent-Zero Genesis

The PLN reasoning module is fully integrated into the Agent-Zero Genesis roadmap:

- ✅ **Implemented**: PLN reasoning module
- 🔄 **Next**: ECAN attention allocation enhancement
- 🔄 **Future**: MOSES optimization framework integration

## Performance Considerations

- Truth value computations are optimized for real-time reasoning
- Knowledge base uses efficient hash table storage
- Rule application is cached for common patterns
- Memory usage is managed through attention-based forgetting

## Future Enhancements

- Integration with external PLN rule bases
- Advanced truth value fusion algorithms
- Distributed PLN reasoning across multiple kernels
- Learning of new PLN rules from experience
- Integration with OpenCog PLN system

## Contributing

When contributing to the PLN reasoning module:

1. Follow existing code patterns and documentation
2. Add comprehensive tests for new functionality
3. Update this README for new features
4. Ensure integration with existing cognitive components
5. Validate with the integration test suite

## References

- [OpenCog PLN Documentation](https://github.com/opencog/pln)
- [Agent-Zero Genesis Roadmap](../AGENT-ZERO-GENESIS.md)
- [Probabilistic Logic Networks Theory](http://wiki.opencog.org/wikihome/index.php/PLN)