#!/usr/bin/env bash
# Build the Antigravity plugin package from canonical Praxis content.
#
# Antigravity's plugin format (antigravity.google/docs/cli/plugins) is its own:
#   • plugin.json at the package ROOT — MINIMAL: $schema + name (required) +
#     optional description/version. NOT Claude's arrays, NOT Codex's schema.
#   • Slash commands come from nested skills/<name>/SKILL.md dirs that carry a
#     `name:` frontmatter key (no commands/ dir; agy discovers nested
#     skills/<name>/SKILL.md and ignores flat skills/*.md). The 12 workflow
#     command-skills are HAND-AUTHORED in antigravity-plugin-assets/skills/<name>/
#     SKILL.md (the Antigravity analog of
#     codex-plugin-assets/) — harness-correct: prose delegation instead of Claude's
#     Task() API, and no Claude-specific paths.
#   • Agents are markdown (no TOML transform — unlike Codex).
#   • Installed/auto-discovered under .agents/plugins/<name>/ (workspace) or
#     ~/.gemini/antigravity-cli/plugins/ (global).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/plugins/praxis-antigravity"
SRC="$ROOT/antigravity-plugin-assets"

if [[ ! -d "$SRC" ]]; then
  echo "ERROR: missing Antigravity source overlay: $SRC" >&2
  exit 2
fi

if [[ -e "$OUT" && ! -f "$OUT/.generated-by-praxis-antigravity-build" ]]; then
  if [[ "$OUT" == "$ROOT/plugins/praxis-antigravity" ]]; then
    echo "WARN: replacing interrupted Antigravity plugin package: $OUT" >&2
  else
    echo "ERROR: refusing to replace non-generated directory: $OUT" >&2
    exit 3
  fi
fi

python3 - "$ROOT" "$OUT" "$SRC" <<'PY'
import json
import shutil
import sys
from pathlib import Path

root = Path(sys.argv[1])
out = Path(sys.argv[2])
src = Path(sys.argv[3])

# The generated package is a PUBLIC artifact. This build refreshes every file in
# place, then reconciles OUT against the exact set of files it produced and
# REMOVES anything left over. If a stale file cannot be removed (delete-restricted
# filesystem), the build FAILS rather than publish a mirror with an orphan.
expected = set()


def place_tree(source: Path, dest: Path):
    for p in source.rglob("*"):
        if p.name == ".DS_Store" or p.suffix == ".pyc" or "__pycache__" in p.parts:
            continue
        rel = p.relative_to(source)
        target = dest / rel
        if p.is_dir():
            target.mkdir(parents=True, exist_ok=True)
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(p, target)
            expected.add(target.relative_to(out).as_posix())


def record(target: Path):
    expected.add(target.relative_to(out).as_posix())


out.mkdir(parents=True, exist_ok=True)

# Canonical library the assistant reads. Antigravity consumes markdown agents
# directly (no TOML transform), so agents/ is copied as-is.
for name in ("skills", "agents", "workflows", "governance", "references", "patterns"):
    source = root / name
    if source.exists():
        place_tree(source, out / name)

# Antigravity custom agents (antigravity.google/docs/subagents, /docs/build-plugins)
# accept a per-agent MODEL TIER — `model: inherit | flash | pro` — and a `tools:`
# allowlist of ANTIGRAVITY tool names. The canonical agents carry Claude Code
# frontmatter (`model: opus`, `effort: high`, `tools: Read, Grep, ...`), which
# agy cannot use: an unmapped tool name can hang the subagent. So for the agy
# package this build:
#   • replaces `model:` with the tier's agy model from governance/model-routing.yaml
#     (antigravity.map), and drops `effort:` (agy has no per-agent effort field);
#   • translates `tools:` to agy tool names.
# Canonical agents/ are untouched (Claude Code needs them).
import re as _re

# Current agy tool names (antigravity.google/docs/hooks, Dec 2026). agy has no
# separate glob/grep/list tools: searching goes through run_command. An unknown
# name in `tools:` can hang a subagent, so only documented names appear here.
AGY_TOOL_MAP = {
    "Read": ["read_file"],
    "Glob": ["run_command"],
    "Grep": ["run_command"],
    "Bash": ["run_command"],
    "Write": ["write_file"],
    "Edit": ["edit_file"],
    "Task": ["invoke_subagent"],
    "Agent": ["invoke_subagent"],
    "WebSearch": ["search_web"],
    "WebFetch": ["search_web"],
}
# Agents a person may pick as the main agent; the rest are subagents only
# (`mainAgent: false`), which keeps the agent picker short.
AGY_MAIN_AGENT_CAPABILITIES = {"orchestrator", "phase-lead"}


def _agy_tier_models():
    text = (root / "governance" / "model-routing.yaml").read_text()
    block = _re.search(r"^  antigravity:\n(.*?)(?=^\S|\Z)", text, _re.S | _re.M)
    models = {"deep": "pro", "standard": "flash", "light": "flash"}
    if block:
        mm = _re.search(r"^    map:\n((?:      .*\n)+)", block.group(1), _re.M)
        if mm:
            for tier, val in _re.findall(r"^\s+(deep|standard|light):\s*([^\s#]+)", mm.group(1), _re.M):
                models[tier] = val
    return models


_tier_models = _agy_tier_models()
for _ap in sorted((out / "agents").glob("*.md")):
    _txt = _ap.read_text()
    _m = _re.match(r"^(---\n)(.*?)(\n---\n)(.*)$", _txt, _re.S)
    if not _m:
        continue
    _lines, _tier, _cap = [], None, None
    for l in _m.group(2).split("\n"):
        _cm = _re.match(r"capability:\s*(\S+)", l)
        if _cm:
            _cap = _cm.group(1)
        if _re.match(r"\s*(model|effort|maxTurns)\s*:", l):  # Claude Code-only fields
            continue
        _tm = _re.match(r"capability_tier:\s*(\S+)", l)
        if _tm:
            _tier = _tm.group(1)
        _tl = _re.match(r"tools:\s*(.*)$", l)
        if _tl:
            _agy = []
            for name in [x.strip() for x in _tl.group(1).strip("[]").split(",") if x.strip()]:
                if name not in AGY_TOOL_MAP:
                    raise SystemExit(f"{_ap.name}: no Antigravity mapping for tool {name!r} "
                                     "(add it to AGY_TOOL_MAP in build-antigravity-plugin.sh)")
                for a in AGY_TOOL_MAP[name]:
                    if a not in _agy:
                        _agy.append(a)
            l = "tools: [" + ", ".join(_agy) + "]"
        _lines.append(l)
    if _tier not in _tier_models:
        raise SystemExit(f"{_ap.name}: missing or unknown capability_tier")
    _out = []
    for l in _lines:
        _out.append(l)
        if l.startswith("capability_tier:"):
            _out.append(f"model: {_tier_models[_tier]}")
            if _cap not in AGY_MAIN_AGENT_CAPABILITIES:
                _out.append("mainAgent: false")
    _ap.write_text(_m.group(1) + "\n".join(_out) + _m.group(3) + _m.group(4))

# Antigravity command-skills come from the hand-authored overlay
# (antigravity-plugin-assets/skills/) — harness-correct <name>/SKILL.md with `name:`
# frontmatter, prose delegation, and no Claude-specific paths. This is the
# Antigravity analog of codex-plugin-assets/; the build copies them in as-is.
overlay_skills = src / "skills"
if overlay_skills.exists():
    place_tree(overlay_skills, out / "skills")

# Lifecycle hooks: the agy hook manifest ships at the package root, and any
# sibling hook scripts (e.g. io-delegate-read-agy.py) ship alongside it in
# hooks/. agy exposes no token/cost/cache data, so telemetry logs only what is
# real: model-per-step (routing), tool activity, session stops, and IO delegation
# decisions. A SessionStart hook injects the project summary.
hooks_manifest = src / "hooks.json"
if hooks_manifest.exists():
    shutil.copy2(hooks_manifest, out / "hooks.json")
    record(out / "hooks.json")
hooks_dir = src / "hooks"
if hooks_dir.exists():
    place_tree(hooks_dir, out / "hooks")
# The shared guard (kill switch, read-only reviewers, evidence gate, steering,
# goal continuation) is one script for every harness; ship the canonical copy.
# praxis_project.py is the shared layout/evidence/memory-map module the guard,
# the session-start hook and the runner import; praxis_commit_trailer.py is the
# git prepare-commit-msg hook that session start installs.
for name in ("praxis_guard.py", "praxis_project.py", "praxis_commit_trailer.py"):
    src_hook = root / "hooks" / name
    if src_hook.exists():
        (out / "hooks").mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_hook, out / "hooks" / name)
        record(out / "hooks" / name)
# Cross-tool helper scripts the agy skills call (goal arming, status view,
# the verify runner and the memory tool behind the .project/local/bin shims).
for name in ("praxis-goal.py", "praxis-status.py", "praxis-verify.py", "praxis-memory.py",
             "governance-overrides.py"):
    helper = root / "scripts" / name
    if helper.exists():
        (out / "scripts").mkdir(parents=True, exist_ok=True)
        shutil.copy2(helper, out / "scripts" / name)
        record(out / "scripts" / name)

# Minimal Antigravity manifest at package root.
manifest = out / "plugin.json"
manifest.write_text(json.dumps({
    "$schema": "https://antigravity.google/schemas/v1/plugin.json",
    "name": "praxis",
    "version": json.loads((root / "plugin.json").read_text()).get("version", "0.0.0"),
    "description": (
        "Praxis — skills, agents, workflows and governance for AI-assisted "
        "software delivery: verified task loops, project memory and review gates."
    ),
}, indent=2) + "\n")
record(manifest)

readme = out / "README.md"
readme.write_text(
    "# Praxis Antigravity Plugin\n\n"
    "**GENERATED PACKAGE — DO NOT EDIT. Edit the repository root and rebuild.**\n\n"
    "Generated package for installing Praxis as a Google Antigravity (`agy`) plugin.\n\n"
    "Install into a global `agy`:\n\n"
    "```bash\nagy plugin install ./plugins/praxis-antigravity\n```\n\n"
    "Or let a project auto-discover it via `.agents/plugins/praxis/` "
    "(`./install.sh --tool=antigravity <project>`).\n\n"
    "Source of truth lives at the repository root. Rebuild this package with:\n\n"
    "```bash\nscripts/build-antigravity-plugin.sh\n```\n"
)
record(readme)

marker = out / ".generated-by-praxis-antigravity-build"
marker.write_text("")
record(marker)

# Reconcile: remove any file in OUT this build did not produce.
stale = []
for p in sorted(out.rglob("*"), key=lambda x: len(x.parts), reverse=True):
    if p.is_file():
        if p.suffix == ".pyc" or "__pycache__" in p.parts:
            continue
        if p.relative_to(out).as_posix() not in expected:
            stale.append(p)
failed = []
for p in stale:
    try:
        p.unlink()
    except OSError:
        failed.append(p)
for p in sorted(out.rglob("*"), key=lambda x: len(x.parts), reverse=True):
    if p.is_dir():
        try:
            next(p.iterdir())
        except StopIteration:
            try:
                p.rmdir()
            except OSError:
                pass
if failed:
    sys.stderr.write(
        "ERROR: build-antigravity-plugin cannot remove stale file(s) on this "
        "filesystem; refusing to publish a dirty package. Rebuild on an "
        "unrestricted filesystem (pre-commit/CI does this). Offending files:\n"
        + "\n".join("  " + str(p) for p in failed) + "\n"
    )
    sys.exit(4)
PY

echo "Built Antigravity plugin package: $OUT"
