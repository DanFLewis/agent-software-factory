#!/usr/bin/env python3
"""Generate compact C++ seam map (< 4.5 KB) directly from a git ref."""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = os.environ.get("FACTORY_STATE_DIR", os.path.join(os.path.dirname(SCRIPT_DIR), ".state"))
DEFAULT_REPO = os.environ.get("REPO_DIR", os.path.expanduser("~/projects/cockatrice").replace("\\", "/"))
DEFAULT_REF = os.environ.get("BASE_REF", "commander/commander-rules")
DEFAULT_OUT = os.environ.get("SEAM_MAP_FILE", os.path.join(STATE_DIR, "seam-map.md").replace("\\", "/"))
MAX_BYTES = 4599


def run_git(repo: str, *args: str) -> bytes:
    proc = subprocess.run(
        ["git", "-C", repo, *args],
        capture_output=True,
        check=True,
    )
    return proc.stdout


def get_head_info(repo: str, ref: str) -> tuple[str, str]:
    raw = run_git(repo, "log", "-1", "--format=%H %cI", ref).decode("utf-8", "replace").strip()
    parts = raw.split(" ", 1)
    sha = parts[0][:9]
    ts = parts[1] if len(parts) > 1 else ""
    return sha, ts


def get_tree_sizes(repo: str, ref: str) -> dict[str, int]:
    raw = run_git(repo, "ls-tree", "-l", "-r", ref).decode("utf-8", "replace")
    sizes: dict[str, int] = {}
    for line in raw.splitlines():
        # Format: <mode> <type> <object> <size>\t<path>
        meta, _, path = line.partition("\t")
        if not path:
            continue
        fields = meta.split()
        if len(fields) >= 4 and fields[3].isdigit():
            sizes[path] = int(fields[3])
    return sizes


def read_blob_lines(repo: str, ref: str, path: str) -> list[str]:
    raw = run_git(repo, "show", f"{ref}:{path}").decode("utf-8", "replace")
    return raw.splitlines()


def fmt_kb(size_bytes: int) -> str:
    return f"{size_bytes / 1024:.0f}K" if size_bytes >= 1024 else f"{size_bytes}B"


def find_line(lines: list[str], pattern: str, start: int = 1) -> int | None:
    rx = re.compile(pattern)
    for idx in range(start, len(lines) + 1):
        if rx.search(lines[idx - 1]):
            return idx
    return None


def find_first(lines: list[str], patterns: list[tuple[str, str]]) -> list[str]:
    out: list[str] = []
    for label, pat in patterns:
        ln = find_line(lines, pat)
        if ln is not None:
            out.append(f"{label}@L{ln}")
    return out


def extract_script_support(lines: list[str]) -> str:
    anchors = find_first(
        lines,
        [
            ("supportedApis", r"\bsupportedApis\s*\("),
            ("isCounterApi", r"\bbool\s+isCounterApi\s*\("),
            ("amountIsComputable", r"\bbool\s+amountIsComputable\s*\("),
            ("checkParams", r"\bvoid\s+checkParams\s*\("),
            ("checkTargets", r"\bvoid\s+checkTargets\s*\("),
            ("checkChain", r"\bvoid\s+checkChain\s*\("),
            ("checkStatic", r"\bvoid\s+checkStatic\s*\("),
            ("checkTrigger", r"\bvoid\s+checkTrigger\s*\("),
            ("checkKeywords", r"\bvoid\s+checkKeywords\s*\("),
            ("checkSupport", r"\bFaceSupport\s+checkSupport\s*\("),
            ("replCheck", r"ReplacementSpec::parse\s*\("),
        ],
    )
    return ", ".join(anchors)


def extract_core_rules(sizes: dict[str, int], repo: str, ref: str) -> list[str]:
    base = "libcockatrice_rules/libcockatrice/rules"
    specs = [
        ("card_script", r"CardScript::parse|CardFace\b|ScriptAbility::parse"),
        ("count_expr", r"CountExpr::parse|CountExpr::eval|evaluate\("),
        ("valid_selector", r"ValidSelector::parse|matches\("),
        ("defined_spec", r"DefinedSpec::parse"),
        ("token_effect", r"TokenEffect::parse|parseToken"),
        ("copy_spec", r"CopySpec::parse"),
        ("replacement_spec", r"ReplacementSpec::parse"),
        ("cost_payment", r"CostPayment::|canPay|planPayment"),
        ("cost_modifier", r"CostModifier::parse|applyCostModifiers"),
        ("mana_ability", r"parseManaLine\s*\(|manaAbilities\s*\("),
        ("statics/continuous", r"checkContinuous\s*\(|ContinuousEffect::parse"),
    ]
    rows: list[str] = []
    for stem, pat in specs:
        cpp = f"{base}/{stem}.cpp"
        hdr = f"{base}/{stem}.h"
        if cpp not in sizes and hdr not in sizes:
            continue
        sz_parts = []
        if hdr in sizes:
            sz_parts.append(f".h {fmt_kb(sizes[hdr])}")
        if cpp in sizes:
            sz_parts.append(f".cpp {fmt_kb(sizes[cpp])}")
        anchors: list[str] = []
        if cpp in sizes:
            lines = read_blob_lines(repo, ref, cpp)
            rx = re.compile(pat)
            seen: set[str] = set()
            for idx, line in enumerate(lines, 1):
                if line.lstrip().startswith("//") or line.lstrip().startswith("*"):
                    continue
                m = rx.search(line)
                if m and ("::" in line or "(" in line):
                    tok = m.group(0).rstrip("(")
                    if tok not in seen:
                        seen.add(tok)
                        anchors.append(f"{tok}@L{idx}")
                        if len(anchors) >= 2:
                            break
        anchor_str = f" — {', '.join(anchors)}" if anchors else ""
        rows.append(f"- `{stem}` ({', '.join(sz_parts)}){anchor_str}")
    return rows


def extract_stems(sizes: dict[str, int], prefix: str, suffix: str = ".cpp") -> list[str]:
    stems = []
    for path in sorted(sizes):
        if path.startswith(prefix) and path.endswith(suffix):
            name = path[len(prefix) : -len(suffix)]
            if "/" not in name:
                stems.append(name)
    return stems


def extract_network_seams(sizes: dict[str, int], repo: str, ref: str) -> list[str]:
    base = "libcockatrice_network/libcockatrice/network/server/remote/game"
    out: list[str] = []

    sce = f"{base}/server_card_effects.cpp"
    if sce in sizes:
        lines = read_blob_lines(repo, ref, sce)
        anchors = find_first(
            lines,
            [
                ("regenerateCard", r"\bvoid\s+regenerateCard\s*\("),
                ("resolvePermanentSpell", r"CardEffectResolver::resolvePermanentSpell\s*\("),
                ("resolve", r"CardEffectResolver::resolve\s*\("),
                ("resolveImpl", r"CardEffectResolver::resolveImpl\s*\("),
                ("stepSwitch", r"switch\s*\(\s*step\.kind\s*\)"),
                ("moveVerdict", r"\bmoveVerdict\s*\("),
                ("Step::Damage", r"case\s+Step::Damage\b"),
                ("Step::CreateTokens", r"undoStep\.kind\s*=\s*ResolveUndoStep::CreateTokens"),
            ],
        )
        out.append(f"- `server_card_effects.cpp` ({fmt_kb(sizes[sce])}): {', '.join(anchors)}")

    es = f"{base}/effect_support.cpp"
    if es in sizes:
        lines = read_blob_lines(repo, ref, es)
        anchors = find_first(
            lines,
            [
                ("moveVerdict", r"moveVerdict\s*\("),
                ("restoreCardState", r"restoreCardState\s*\("),
            ],
        )
        out.append(f"- `effect_support.cpp` ({fmt_kb(sizes[es])}): {', '.join(anchors)}")

    hooks = [
        ("server_card.h", [("CardRulesState", r"struct\s+CardRulesState|/// counters, P/T")]),
        ("server_card.cpp", [("resetState", r"Server_Card::resetState\s*\("), ("resetOnZoneChange", r"Server_Card::resetOnZoneChange\s*\(")]),
        ("server_rules_support.cpp", [("factsOf", r"factsOf\s*\("), ("spellFactsOf", r"spellFactsOf\s*\("), ("buildBoard", r"buildBoard\s*\(")]),
        ("server_game.cpp", [("offerZoneBatches", r"Server_Game::offerZoneBatches\s*\("), ("fillRulesGameState", r"Server_Game::fillRulesGameState\s*\("), ("registerTurnHooks", r"Server_Game::registerTurnHooks\s*\("), ("setActivePhase", r"Server_Game::setActivePhase\s*\("), ("nextTurn", r"Server_Game::nextTurn\s*\(")]),
        ("server_mana.cpp", [("ManaTapper::apply", r"ManaTapper::apply\s*\("), ("considerCostStatic", r"considerCostStatic\s*\("), ("applyAltPicks", r"applyAltPicks\s*\(")]),
        ("server_combat.cpp", [("enterAttacking", r"\benterAttacking\s*\("), ("declareAttacker", r"\bdeclareAttacker\s*\("), ("declareBlocker", r"\bdeclareBlocker\s*\("), ("CombatResolver::deal", r"CombatResolver::deal\s*\(")]),
        ("server_sba.cpp", [("runAdvisorySbas", r"\brunAdvisorySbas\s*\("), ("CounterCancel", r"SbaFinding::CounterCancel")]),
        ("defined_resolver.cpp", [("resolveCards", r"\bresolveCards\s*\("), ("resolvePlayers", r"\bresolvePlayers\s*\(")]),
    ]
    for fname, pats in hooks:
        p = f"{base}/{fname}"
        if p not in sizes:
            continue
        lines = read_blob_lines(repo, ref, p)
        anchors = find_first(lines, pats)
        out.append(f"- `{fname}` ({fmt_kb(sizes[p])}): {', '.join(anchors)}")
    return out


def extract_tests_section(sizes: dict[str, int]) -> list[str]:
    picks_mc = [
        "tests/movecard_tests/blocking_selector_test.cpp",
        "tests/movecard_tests/alter_attribute_test.cpp",
        "tests/movecard_tests/aura_enchant_only_test.cpp",
        "tests/movecard_tests/token_etb_test.cpp",
        "tests/movecard_tests/pump_params_test.cpp",
    ]
    picks_rules = [
        "tests/rules/zone_move_spec_test.cpp",
        "tests/rules/valid_selector_test.cpp",
        "tests/rules/cost_payment_test.cpp",
    ]
    lines: list[str] = []
    mc_str = ", ".join(
        f"`{os.path.basename(p)}` ({fmt_kb(sizes[p])})"
        for p in picks_mc
        if p in sizes and sizes[p] < 25 * 1024
    )
    ru_str = ", ".join(
        f"`{os.path.basename(p)}` ({fmt_kb(sizes[p])})"
        for p in picks_rules
        if p in sizes and sizes[p] < 25 * 1024
    )
    lines.append(f"- `tests/movecard_tests/` (register in `test-list.cmake`): {mc_str}")
    lines.append(f"- `tests/rules/` (register in `tests/rules/CMakeLists.txt`): {ru_str}")
    freeze = []
    for p in ("tests/movecard_tests/card_effects_test.cpp", "tests/rules/card_script_test.cpp"):
        if p in sizes:
            freeze.append(f"`{p}` ({fmt_kb(sizes[p])})")
    lines.append(f"- **DO NOT APPEND (FROZEN):** {', '.join(freeze)} — create a new focused `*_test.cpp` instead.")
    return lines


def build_markdown(repo: str, ref: str) -> str:
    sha, ts = get_head_info(repo, ref)
    sizes = get_tree_sizes(repo, ref)

    ss_path = "libcockatrice_rules/libcockatrice/rules/script_support.cpp"
    ss_lines = read_blob_lines(repo, ref, ss_path) if ss_path in sizes else []
    ss_anchors = extract_script_support(ss_lines)

    rules_eff = extract_stems(sizes, "libcockatrice_rules/libcockatrice/rules/effects/")
    rules_stat = extract_stems(sizes, "libcockatrice_rules/libcockatrice/rules/statics/")
    net_handlers = extract_stems(sizes, "libcockatrice_network/libcockatrice/network/server/remote/game/effects/", "_handler.cpp")
    net_arms = extract_stems(sizes, "libcockatrice_network/libcockatrice/network/server/remote/game/effects/", "_arm.cpp")

    sections = [
        f"# C++ Seam Map (`{ref}` @ `{sha}`, {ts})",
        "",
        "## 1. `libcockatrice_rules` Parser & Support Gates",
        f"- `script_support.cpp` ({fmt_kb(sizes.get(ss_path, 0))}): {ss_anchors}",
        *extract_core_rules(sizes, repo, ref),
        f"- `rules/statics/*.cpp` ({len(rules_stat)}): {', '.join(rules_stat)}",
        f"- `rules/effects/*.cpp` ({len(rules_eff)}): {', '.join(rules_eff)}",
        "",
        "## 2. `libcockatrice_network` Runtime Seams",
        *extract_network_seams(sizes, repo, ref),
        f"- `game/effects/*_handler.cpp` ({len(net_handlers)}): {', '.join(net_handlers)}",
        f"- `game/effects/*_arm.cpp` ({len(net_arms)}): {', '.join(net_arms)}",
        "",
        "## 3. Focused Test Templates (< 25 KB) & Freeze Notice",
        *extract_tests_section(sizes),
        "",
    ]
    return "\n".join(sections)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate compact C++ seam map from git ref.")
    parser.add_argument("--repo", default=DEFAULT_REPO)
    parser.add_argument("--ref", default=DEFAULT_REF)
    parser.add_argument("--out", default=DEFAULT_OUT)
    args = parser.parse_args()

    md = build_markdown(args.repo, args.ref)
    data = md.encode("utf-8")
    if len(data) > MAX_BYTES:
        print(f"ERROR: seam-map.md size {len(data)} exceeds {MAX_BYTES} bytes", file=sys.stderr)
        return 1

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(data)
    print(f"Wrote {args.out} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
