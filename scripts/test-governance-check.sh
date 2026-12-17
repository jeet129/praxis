#!/usr/bin/env bash
# Tests for the governance drift warning (praxis_project.py governance-check,
# praxis-memory governance, stale project-local agents, agy session start).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PP="$ROOT/hooks/praxis_project.py"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
check(){ if eval "$2"; then ok; else bad "$1"; fi; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# A fake plugin root with its own governance, so the test controls the defaults.
PL="$TMP/plugin"; mkdir -p "$PL/governance" "$PL/hooks" "$PL/scripts" "$PL/agents"
cp "$PP" "$PL/hooks/"; cp "$ROOT/scripts/praxis-memory.py" "$ROOT/scripts/governance-overrides.py" "$PL/scripts/"
echo '{"name":"praxis","version":"1.0.0"}' > "$PL/plugin.json"
cat > "$PL/governance/model-routing.yaml" <<'Y'
tiers:
  deep:
    model: opus
  light:
    model: haiku
Y
echo "---\nname: reviewer\n---" > "$PL/agents/reviewer.md"

P="$TMP/proj"; mkdir -p "$P/.project/governance"
cp "$PL/governance/model-routing.yaml" "$P/.project/governance/"
gc(){ python3 "$PL/hooks/praxis_project.py" governance-check "$P" --plugin-root "$PL" --format "${1:-text}"; }

# 1. identical copies: silent, and the review is recorded automatically
check "identical is silent" '[[ -z "$(gc)" ]]'
check "identical auto-acks" '[[ -f "$P/.project/local/governance-baseline/ack.json" ]]'

# 2. plugin update adds a key and changes a default
cat > "$PL/governance/model-routing.yaml" <<'Y'
tiers:
  deep:
    model: opus
    effort: high
  light:
    model: sonnet
Y
echo '{"name":"praxis","version":"1.1.0"}' > "$PL/plugin.json"
OUT="$(gc)"
check "update warns" '[[ "$OUT" == *"governance review needed"* ]]'
check "names version" '[[ "$OUT" == *"1.1.0"* && "$OUT" == *"1.0.0"* ]]'
check "counts new key" '[[ "$OUT" == *"1 new setting"* ]]'
check "counts changed default" '[[ "$OUT" == *"1 default(s) the plugin changed"* ]]'
check "has fix steps" '[[ "$OUT" == *"How to fix"* ]]'
check "step: report cmd" '[[ "$OUT" == *"1. See every difference"* ]]'
check "step: adopt changed" '[[ "$OUT" == *"--adopt changed"* ]]'
check "step: apply" '[[ "$OUT" == *"--apply"* && "$OUT" == *"keeps every value you set"* ]]'
check "step: commit" '[[ "$OUT" == *"Commit .project/governance/"* ]]'
J="$(gc claude)"
check "claude format is systemMessage json" 'python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert \"governance review\" in d[\"systemMessage\"]" "$J"'
check "warns again next session" '[[ -n "$(gc)" ]]'

# 3. report command lists details
R="$(python3 "$PL/scripts/praxis-memory.py" --project-dir "$P" governance 2>&1)"
check "report shows added key" '[[ "$R" == *"tiers.deep.effort"* ]]'
check "report flags moved default" '[[ "$R" == *"plugin changed this default: tiers.light.model"* ]]'
check "report says pending" '[[ "$R" == *"REVIEW PENDING"* ]]'
check "report per-key fix" '[[ "$R" == *"fix: \`"*"--adopt tiers.light.model"* ]]'
check "report ends with steps" '[[ "$R" == *"How to fix"* ]]'

# 4. --ack keeps the copy and silences the warning
cp "$P/.project/governance/model-routing.yaml" "$TMP/before.yaml"
python3 "$PL/scripts/praxis-memory.py" --project-dir "$P" governance --ack >/dev/null 2>&1
check "ack keeps copy" 'cmp -s "$TMP/before.yaml" "$P/.project/governance/model-routing.yaml"'
check "ack silences" '[[ -z "$(gc)" ]]'

# 5. another plugin change re-opens the review; --apply merges and keeps values
printf 'run:\n  max_slices: 4\n' >> "$PL/governance/model-routing.yaml"
check "new change re-warns" '[[ -n "$(gc)" ]]'
python3 "$PL/scripts/praxis-memory.py" --project-dir "$P" governance --apply >/dev/null 2>&1
Y2="$(cat "$P/.project/governance/model-routing.yaml")"
check "apply adds new keys" '[[ "$Y2" == *"max_slices"* && "$Y2" == *"effort"* ]]'
check "apply keeps project value" '[[ "$Y2" == *"haiku"* ]]'
check "apply writes backup" 'ls "$P/.project/governance/" | grep -q "model-routing.yaml.bak-"'
check "apply silences" '[[ -z "$(gc)" ]]'

# 6. stale project-local agents (Claude Code only)
mkdir -p "$P/.claude/agents"; echo "# my own reviewer" > "$P/.claude/agents/reviewer.md"; echo x > "$P/.claude/agents/backend.md"
check "project's own agent with a Praxis name is not flagged" '[[ "$(gc)" != *"project-local Praxis agent"* ]]'
printf -- "---\nname: reviewer\ncapability_tier: standard\nmodel: sonnet\n---\nbody\n" > "$P/.claude/agents/reviewer.md"
OUT="$(gc)"
check "stale agent warned" '[[ "$OUT" == *"1 project-local Praxis agent"* ]]'
check "stale agent fix step" '[[ "$OUT" == *"setup-claude-agents.sh"* && "$OUT" == *"delete those files"* ]]'
python3 -c "import sys; sys.path.insert(0,'$PL/hooks'); import praxis_project as pp; pp.write_agents_marker('$P','$PL')"
check "marker silences" '[[ -z "$(gc)" ]]'
echo "# edit" >> "$P/.project/governance/model-routing.yaml"
check "routing change re-flags agents" '[[ "$(gc)" == *"project-local Praxis agent"* ]]'
python3 -c "import sys; sys.path.insert(0,'$PL/hooks'); import praxis_project as pp; pp.write_agents_marker('$P','$PL')"
echo '{"name":"praxis","version":"1.2.0"}' > "$PL/plugin.json"
check "version change re-flags agents" '[[ "$(gc)" == *"project-local Praxis agent"* ]]'
check "agy skips agent check" 'python3 -c "import sys; sys.path.insert(0,\"$PL/hooks\"); import praxis_project as pp; assert pp.governance_check(\"$P\",\"$PL\",check_agents=False)[\"stale_agents\"]==[]"'

# 7b. --adopt: take the plugin's value for one key, or every changed default
P3="$TMP/proj3"; mkdir -p "$P3/.project/governance"
printf 'tiers:\n  deep:\n    model: opus   # keep me\n  light:\n    model: sonnet\n' > "$PL/governance/model-routing.yaml"
printf 'tiers:\n  deep:\n    model: opus\n  light:\n    model: haiku\n' > "$P3/.project/governance/model-routing.yaml"
mkdir -p "$P3/.project/local/governance-baseline"
printf 'tiers:\n  deep:\n    model: opus\n  light:\n    model: haiku\n' > "$P3/.project/local/governance-baseline/model-routing.yaml"
check "moved default detected" '[[ "$(python3 "$PL/hooks/praxis_project.py" governance-check "$P3" --plugin-root "$PL")" == *"1 default(s) the plugin changed"* ]]'
A="$(python3 "$PL/scripts/praxis-memory.py" --project-dir "$P3" governance --adopt changed --ack 2>&1)"
check "adopt changed reports" '[[ "$A" == *"tiers.light.model: haiku -> sonnet"* ]]'
check "adopt changed writes" 'grep -q "model: sonnet" "$P3/.project/governance/model-routing.yaml"'
check "adopt writes backup" 'ls "$P3/.project/governance/" | grep -q "bak-"'
printf 'tiers:\n  deep:\n    model: gpt  # tuned\n' > "$P3/.project/governance/model-routing.yaml"
python3 "$PL/scripts/praxis-memory.py" --project-dir "$P3" governance --adopt tiers.deep.model >/dev/null 2>&1
check "adopt one key keeps comment" 'grep -q "model: opus  # tuned" "$P3/.project/governance/model-routing.yaml"'
printf 'tiers:\n  deep:\n    model: opus\nold:\n  key: 1\n' > "$P3/.project/governance/model-routing.yaml"
python3 "$PL/scripts/praxis-memory.py" --project-dir "$P3" governance --apply >/dev/null 2>&1
check "apply removes obsolete key" '! grep -q "old:" "$P3/.project/governance/model-routing.yaml"'

# 7. no .project: silent; no plugin root: silent
check "no project silent" '[[ -z "$(python3 "$PP" governance-check "$TMP/none" --plugin-root "$PL")" ]]'
check "no plugin root silent" '[[ -z "$(python3 "$PP" governance-check "$P")" ]]'

# 8. hooks.json wires a user-visible SessionStart handler
check "hooks.json handler" 'grep -q "governance-check" "$ROOT/hooks/hooks.json"'
check "session-start banner" 'grep -q "governance-check" "$ROOT/hooks/session-start.sh"'
check "agy errorMessage" 'grep -q "errorMessage" "$ROOT/antigravity-plugin-assets/hooks/session-start-agy.py"'

echo "governance-check tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
