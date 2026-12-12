#!/usr/bin/env python3
"""Convert llvm-cov LCOV output to SonarQube Generic Test Data XML.

Reference:
https://docs.sonarsource.com/sonarqube-cloud/enriching/test-coverage/generic-test-data/
"""

from __future__ import annotations

import argparse
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def parse_lcov(
    lines: list[str], repo_root: Path
) -> dict[str, tuple[dict[int, int], dict[int, dict[tuple[str, str], bool]]]]:
    """Parse LCOV records into per-file line hits and optional branch hits."""
    repo_root_real = repo_root.resolve()
    files: dict[str, tuple[dict[int, int], dict[int, dict[tuple[str, str], bool]]]] = {}
    current_rel_path: str | None = None

    for raw_line in lines:
        line = raw_line.strip()
        if not line:
            continue

        if line.startswith("SF:"):
            source_path = Path(line[3:]).resolve()
            try:
                rel = source_path.relative_to(repo_root_real).as_posix()
            except ValueError:
                current_rel_path = None
                continue

            # Exclude build artifacts and test targets from source coverage XML.
            if "/.build/" in f"/{rel}" or "/Tests/" in f"/{rel}":
                current_rel_path = None
                continue

            current_rel_path = rel
            files.setdefault(rel, ({}, {}))
            continue

        if line == "end_of_record":
            current_rel_path = None
            continue

        if current_rel_path is None:
            continue

        line_hits, branch_hits = files[current_rel_path]

        if line.startswith("DA:"):
            parts = line[3:].split(",")
            if len(parts) < 2:
                continue
            try:
                line_num = int(parts[0])
                hits = int(parts[1])
            except ValueError:
                continue
            line_hits[line_num] = max(line_hits.get(line_num, 0), hits)
        elif line.startswith("BRDA:"):
            parts = line[5:].split(",")
            if len(parts) < 4:
                continue
            try:
                line_num = int(parts[0])
            except ValueError:
                continue
            key = (parts[1], parts[2])
            taken = parts[3] != "-" and int(parts[3]) > 0
            per_line = branch_hits.setdefault(line_num, {})
            per_line[key] = per_line.get(key, False) or taken

    return files


def build_generic_xml(
    files: dict[str, tuple[dict[int, int], dict[int, dict[tuple[str, str], bool]]]]
) -> ET.ElementTree:
    """Build a SonarQube Generic Coverage XML ElementTree."""
    root = ET.Element("coverage", {"version": "1"})

    for rel_path in sorted(files):
        line_hits, branch_hits = files[rel_path]
        if not line_hits:
            continue
        file_elem = ET.SubElement(root, "file", {"path": rel_path})
        for line_num in sorted(line_hits):
            attrs: dict[str, str] = {
                "lineNumber": str(line_num),
                "covered": "true" if line_hits[line_num] > 0 else "false",
            }
            if line_num in branch_hits and branch_hits[line_num]:
                branches = branch_hits[line_num]
                attrs["branchesToCover"] = str(len(branches))
                attrs["coveredBranches"] = str(sum(1 for covered in branches.values() if covered))
            ET.SubElement(file_elem, "lineToCover", attrs)

    ET.indent(root, space="  ")
    return ET.ElementTree(root)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        default=os.getcwd(),
        help="Repository root directory used to compute relative file paths.",
    )
    parser.add_argument(
        "--input",
        default="-",
        help="Input LCOV file path, or '-' to read from stdin.",
    )
    parser.add_argument(
        "--output",
        required=True,
        help="Output path for SonarQube Generic Coverage XML.",
    )
    args = parser.parse_args()

    if args.input == "-":
        raw_lines = sys.stdin.readlines()
    else:
        raw_lines = Path(args.input).read_text(encoding="utf-8").splitlines()

    files = parse_lcov(raw_lines, Path(args.repo_root))
    covered_files = {path: data for path, data in files.items() if data[0]}
    if not covered_files:
        print("ERROR: No source file coverage records found in LCOV input.", file=sys.stderr)
        return 1

    tree = build_generic_xml(covered_files)
    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    tree.write(output_path, encoding="utf-8", xml_declaration=False)
    output_path.write_text(output_path.read_text(encoding="utf-8") + "\n", encoding="utf-8")

    total_lines = sum(len(data[0]) for data in covered_files.values())
    covered_lines = sum(
        sum(1 for hits in data[0].values() if hits > 0) for data in covered_files.values()
    )
    pct = (covered_lines / total_lines * 100.0) if total_lines else 0.0
    print(
        f"Wrote {output_path} ({len(covered_files)} files, "
        f"{covered_lines}/{total_lines} lines covered = {pct:.2f}%)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
