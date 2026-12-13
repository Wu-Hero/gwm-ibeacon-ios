#!/usr/bin/env python3
"""Compare XCTest declarations with individual results from one test invocation."""
from __future__ import annotations

import argparse
import re
from collections import Counter, defaultdict
from pathlib import Path

ROOTS = {"shared": Path("Packages/GWMShared/Tests"), "entry": Path("EntryTests")}
# Ignore comments and Swift string fixtures before tracking type and method scopes.
LITERALS = re.compile(
    r'//[^\n]*|/\*.*?\*/|(?P<raw>#+)(?P<quote>"""|").*?(?P=quote)(?P=raw)'
    r'|""".*?"""|"(?:\\.|[^"\\])*"', re.DOTALL,
)
TOKEN = re.compile(
    r"\b(?P<kind>class|extension)\s+(?P<type>\w+)\s*"
    r"(?::\s*(?:XCTest\.)?(?P<base>\w+)[^{]*)?\{"
    r"|\bfunc\s+`?(?P<method>test\w*)`?\s*\(\s*\)|[{}]"
)
CASE = re.compile(
    r"\bTest [Cc]ase '(?P<name>[^']+)' (?P<status>passed|failed|skipped)\b"
    r"(?P<device> on '[^']+')?(?: \([\d.]+ seconds?\)\.?)?"
)


def declarations(suite: str) -> Counter:
    root = ROOTS[suite]
    parents = {}
    methods = []
    for path in sorted(root.rglob("*.swift")):
        module = "EntryTests" if suite == "entry" else path.relative_to(root).parts[0]
        source = LITERALS.sub(" ", path.read_text(encoding="utf-8"))
        scopes = []
        for token in TOKEN.finditer(source):
            if token["type"]:
                owner = f'{module}.{token["type"]}'
                scopes.append(owner)
                if token["kind"] == "class" and token["base"]:
                    parents[owner] = f'{module}.{token["base"]}'
            elif token["method"]:
                if scopes and scopes[-1]:
                    methods.append((scopes[-1], token["method"]))
            elif token[0] == "{":
                scopes.append(None)
            elif scopes:
                scopes.pop()

    # Resolve custom XCTestCase subclasses and extensions across source files.
    tests = Counter()
    for owner, method in methods:
        base = owner
        visited = set()
        while base in parents and base not in visited:
            visited.add(base)
            base = parents[base]
            if base.endswith(".XCTestCase"):
                tests[f"{owner}.{method}"] += 1
                break
    return tests


def results(log: Path, evidence: Path, expected: Counter) -> Counter:
    aliases = defaultdict(list)
    for name in expected:
        aliases[name.split(".", 1)[1]].append(name)
    details, devices = Counter(), Counter()
    unsuccessful = []
    with log.open(encoding="utf-8", errors="replace") as lines, evidence.open("w", encoding="utf-8") as out:
        for line in lines:
            case = CASE.search(line)
            if not case:
                continue
            # Darwin XCTest: '-[Module.Suite testName]'. Xcode also reports
            # 'Suite.testName()' or 'Suite/testName()' on the selected device.
            name = re.sub(r"^-\[([\w.]+) (\w+)\]$", r"\1.\2", case["name"])
            name = name.removesuffix("()").replace("/", ".")
            if not re.fullmatch(r"(?:\w+\.){1,2}test\w*", name):
                raise SystemExit("Unrecognized XCTest result name")
            if len(aliases.get(name, ())) == 1:
                name = aliases[name][0]
            print(case[0], file=out)
            if case["status"] != "passed":
                unsuccessful.append(name)
            counts = devices if case["device"] else details
            counts[name] += 1
    if unsuccessful:
        raise SystemExit(f"Failed or skipped XCTest cases: {sorted(unsuccessful)}")
    # One run can produce both streams. Take the higher multiplicity per name,
    # preserving any repeated executions within a stream for the exact comparison.
    return details | devices


def write_names(path: Path, names: Counter) -> None:
    path.write_text("".join(f"{name}\n" for name in sorted(names.elements())), encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=ROOTS)
    parser.add_argument("log", type=Path)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=True)
    prefix = args.evidence / args.suite
    expected = declarations(args.suite)
    write_names(prefix.with_suffix(".declared.txt"), expected)
    if not expected or any(count != 1 for count in expected.values()):
        raise SystemExit(f"{args.suite}: empty or duplicate XCTest declarations")
    actual = results(args.log, prefix.with_suffix(".xctest.log"), expected)
    write_names(prefix.with_suffix(".passed.txt"), actual)
    if not actual:
        raise SystemExit(f"{args.suite}: no individual XCTest passes found for {len(expected)} declarations")
    if expected != actual:
        raise SystemExit(f"{args.suite}: missing {sorted((expected - actual).elements())}, "
                         f"unexpected or repeated {sorted((actual - expected).elements())}")
    print(f"OK {args.suite}: all {len(expected)} declared XCTest cases passed once")


if __name__ == "__main__":
    main()
