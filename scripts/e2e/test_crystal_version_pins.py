#!/usr/bin/env python3
"""Fail if any workflow installs a Crystal older than the supported floor.

src/cogserver/cogserver.cr reopens HTTP::WebSocket and calls private stdlib
methods (do_ping) that exist in Crystal 1.20 but not in 1.12-1.14. The scheduled
workflows that still pinned 1.12-1.14 failed to compile it on 2026-11-27.

Workflows are parsed with PyYAML's BaseLoader (every scalar stays a string, so
"1.20" is not read as the float 1.2) and the node tree is walked, so YAML layout
does not matter: inline, flow lists, block lists and multi-line scalars are all
seen. Only Crystal pins are checked, so unrelated version literals are ignored:
  * every scalar under a key whose name contains "crystal" (crystal:,
    crystal-version:, CRYSTAL_VERSION:, CRYSTAL_ARM64_VERSION:, ...), including
    "|| 'x'" fallbacks and matrix lists; inside a mapping under such a key only
    "default" and further Crystal-named keys count, so descriptions are ignored;
  * crystal-named expression fallbacks such as inputs.crystal_version || 'x'
    in any value;
  * crystallang/crystal:<tag> container images in any value.

Run with --self-test to check the matcher against known good and bad snippets.
"""
import pathlib
import re
import sys

import yaml

FLOOR = (1, 20, 1)
ROOT = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"

IMAGE = re.compile(r"crystallang/crystal:(\d+\.\d+(?:\.\d+)?)")
FALLBACK = re.compile(r"crystal[\w.-]*\s*\|\|\s*['\"]?(\d+\.\d+(?:\.\d+)?)", re.I)
VERSION = re.compile(r"(?<![\w.])1\.(\d+)(?:\.(\d+))?(?![\w.])")


def parse(text):
    # A bare "1.20" floats to the latest 1.20.x, so it meets the floor.
    for v in VERSION.finditer(text):
        patch = int(v.group(2)) if v.group(2) else 999
        yield (1, int(v.group(1)), patch), v.group(0)


def scalar_pins(node, crystal):
    line = node.start_mark.line + 1
    value = node.value
    images = [m.group(1) for m in IMAGE.finditer(value)]
    for tag in images:
        for parsed, text in parse(tag):
            yield line, parsed, text
    for m in FALLBACK.finditer(value):
        for parsed, text in parse(m.group(1)):
            yield line, parsed, text
    if crystal and not images and not FALLBACK.search(value):
        for parsed, text in parse(value):
            yield line, parsed, text


def walk(node, crystal=False):
    if isinstance(node, yaml.ScalarNode):
        yield from scalar_pins(node, crystal)
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from walk(item, crystal)
    elif isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            name = key.value if isinstance(key, yaml.ScalarNode) else ""
            child = "crystal" in name.lower() or (crystal and name == "default")
            yield from walk(value, child)


def scan(text):
    """Yield (line number, parsed version, text) for every Crystal pin."""
    for document in yaml.compose_all(text, Loader=yaml.BaseLoader):
        if document is not None:
            yield from walk(document)


def check(path):
    bad = []
    for number, parsed, text in scan(path.read_text()):
        if parsed < FLOOR:
            bad.append(f"{path.name}:{number}: Crystal {text} is below 1.20.1")
    return bad


SELF_TEST = [
    # (snippet, expected number of findings below the floor)
    ("env:\n  CRYSTAL_VERSION: '1.20.1'\n", 0),
    ("env:\n  CRYSTAL_VERSION: '1.14.0'\n", 1),
    ("env:\n  CRYSTAL_ARM64_VERSION: '1.19.0'\n", 1),
    ("env:\n  CRYSTAL_ARM64_VERSION: '1.22.0'\n", 0),
    ("with:\n  crystal: 1.12.1\n", 1),
    ("with:\n  crystal: ${{ env.CRYSTAL_ARM64_VERSION }}\n", 0),
    ("matrix:\n  crystal: [1.20.1, 1.13.0, latest]\n", 1),
    ("matrix:\n  crystal: [1.20, latest]\n", 0),
    # Block-style and multi-line forms (Copilot review on #1339).
    ("matrix:\n  crystal:\n    - '1.20.1'\n    - '1.14.0'\n", 1),
    ("matrix:\n  crystal:\n    - 1.20\n    - latest\n", 0),
    ("matrix:\n  crystal: [\n    1.20.1,\n    1.13.0\n  ]\n", 1),
    ("env:\n  CRYSTAL_VERSION: >-\n    1.14.0\n", 1),
    ("matrix:\n  include:\n    - os: ubuntu-latest\n      crystal: '1.12.0'\n", 1),
    ("env:\n  CRYSTAL_VERSION: ${{ inputs.crystal_version || '1.14.0' }}\n", 1),
    ("env:\n  V: ${{ github.event.inputs.crystal_version || '1.13.0' }}\n", 1),
    ("inputs:\n  crystal_version:\n    description: x\n    default: '1.14.0'\n", 1),
    ("inputs:\n  crystal_version:\n    description: 'Crystal, e.g. 1.20.1 not 1.14.0'\n    default: '1.20.1'\n", 0),
    ("inputs:\n  node_version:\n    default: '1.5.0'\n", 0),
    ("inputs:\n  crystal_version:\n    default: '1.20.1'\n  tool_version:\n    default: '1.2.0'\n", 0),
    ("env:\n  TOOL: ${{ inputs.tool || '1.2.0' }}\n", 0),
    ("container: crystallang/crystal:1.14.0\n", 1),
    ("container:\n  image: crystallang/crystal:1.13\n", 1),
    ("steps:\n  - run: |\n      echo build\n      docker run crystallang/crystal:1.12.0 crystal spec\n", 1),
    ("steps:\n  - run: docker run crystallang/crystal:1.20.1 crystal spec\n", 0),
    ("env:\n  # CRYSTAL_VERSION: '1.12.0'\n  CRYSTAL_VERSION: '1.20.1' # was 1.14.0\n", 0),
]


def self_test():
    failures = 0
    for snippet, expected in SELF_TEST:
        found = [p for _, p, _ in scan(snippet) if p < FLOOR]
        if len(found) != expected:
            failures += 1
            print(f"self-test FAIL: expected {expected}, got {len(found)}: {snippet!r}")
    print(f"self-test: {len(SELF_TEST) - failures}/{len(SELF_TEST)} cases passed")
    return 1 if failures else 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    root = pathlib.Path(argv[1]) if len(argv) > 1 else ROOT
    bad = []
    for path in sorted(root.glob("*.yml")) + sorted(root.glob("*.yaml")):
        bad.extend(check(path))
    if bad:
        print("\n".join(bad))
        return 1
    print("all workflow Crystal pins are >= 1.20.1")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
