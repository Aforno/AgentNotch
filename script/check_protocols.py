"""Count concrete production conformers using the Swift compiler's symbol graph."""
import json
from collections import defaultdict
from pathlib import Path
import subprocess
import sys

output = subprocess.check_output(
    ["swift", "package", "dump-symbol-graph", "--minimum-access-level", "private"], text=True
)
directory = Path(output.split("Files written to ")[-1].strip().rstrip("."))
graphs = sorted(directory.glob("*.symbols.json"))
if not graphs:
    sys.exit("SwiftPM produced no symbol graphs")

protocols = {}
children = defaultdict(set)
for path in graphs:
    graph = json.loads(path.read_text())
    for symbol in graph["symbols"]:
        if symbol["kind"]["identifier"] == "swift.protocol":
            protocols[symbol["identifier"]["precise"]] = symbol["names"]["title"]
    for edge in graph["relationships"]:
        if edge["kind"] in {"conformsTo", "inheritsFrom"}:
            children[edge["target"]].add(edge["source"])

def concrete_descendants(root):
    pending = list(children[root])
    seen = set()
    while pending:
        child = pending.pop()
        if child not in seen:
            seen.add(child)
            pending.extend(children[child])
    return seen - protocols.keys()

failed = False
for identifier, name in sorted(protocols.items()):
    count = len(concrete_descendants(identifier))
    if count < 2:
        print(f"lint: protocol {name} has {count} production conformer(s), needs two", file=sys.stderr)
        failed = True
sys.exit(int(failed))
