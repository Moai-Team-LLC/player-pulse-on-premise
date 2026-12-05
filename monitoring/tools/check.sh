#!/usr/bin/env bash
# Checks the monitoring files. For CI and maintainers only: it needs jq and python3 with PyYAML, and it never ships to
# run on a client's host. Run it from anywhere:  bash monitoring/tools/check.sh
#
#   1. rules.generated.yaml equals what gen-grafana-rules.py writes from alerts/rules.yml (not stale, not hand-edited);
#   2. every dashboard is valid JSON with a unique uid and title;
#   3. every YAML file in monitoring/ parses, and the Grafana provisioning files have apiVersion 1;
#   4. no dashboard query or alert rule uses a metric that METRICS.md does not list;
#   5. plugins.lock lines have four fields and a sha256.
#
# Exit 0 = all good. On a failure it says what is wrong and the command to run; nothing is changed on disk.
# PYTHON=<path> picks the interpreter that has PyYAML (CI uses a venv).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
py="${PYTHON:-python3}"
failed=0

fail() {
  echo "FAIL: $*" >&2
  failed=1
}

for tool in jq "$py"; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "FAIL: $tool is not installed. Install it and run this again." >&2
    exit 1
  }
done
"$py" -c 'import yaml' 2>/dev/null || {
  echo "FAIL: $py has no PyYAML. Run: python3 -m venv /tmp/pp-venv && /tmp/pp-venv/bin/pip install pyyaml, then PYTHON=/tmp/pp-venv/bin/python bash monitoring/tools/check.sh" >&2
  exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. generated rules
generated="$root/grafana/provisioning/alerting/rules.generated.yaml"
"$py" "$root/tools/gen-grafana-rules.py" "$root/alerts/rules.yml" "$tmp/rules.generated.yaml"
if diff -u "$generated" "$tmp/rules.generated.yaml" >"$tmp/rules.diff"; then
  echo "OK rules.generated.yaml matches alerts/rules.yml"
else
  head -n 30 "$tmp/rules.diff" >&2
  fail "rules.generated.yaml is not what alerts/rules.yml generates. Edit alerts/rules.yml only, then run: python3 monitoring/tools/gen-grafana-rules.py"
fi

# 2. dashboards
dash_n=0
for f in "$root"/grafana/dashboards/*.json; do
  [ -e "$f" ] || break
  if ! jq -e '(.uid | type == "string" and length > 0) and (.title | type == "string" and length > 0) and (.panels | type == "array")' "$f" >/dev/null 2>&1; then
    fail "$f is not a dashboard (valid JSON with uid, title and panels)"
    continue
  fi
  dash_n=$((dash_n + 1))
done
if [ "$dash_n" -eq 0 ]; then
  fail "no dashboards in monitoring/grafana/dashboards"
else
  dup="$(jq -r '.uid' "$root"/grafana/dashboards/*.json | sort | uniq -d)"
  [ -z "$dup" ] || fail "dashboard uid used twice: $dup"
  dup="$(jq -r '.title' "$root"/grafana/dashboards/*.json | sort | uniq -d)"
  [ -z "$dup" ] || fail "dashboard title used twice: $dup"
  echo "OK $dash_n dashboards parse"
fi

# 3. YAML files
yaml_n=0
while IFS= read -r f; do
  if "$py" - "$f" <<'PY' 2>"$tmp/yaml.err"; then
import sys
import yaml

path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    doc = yaml.safe_load(fh)
if doc is None:
    sys.exit("empty file")
if "/grafana/provisioning/" in path and doc.get("apiVersion") != 1:
    sys.exit("Grafana provisioning file without apiVersion: 1")
PY
    yaml_n=$((yaml_n + 1))
  else
    fail "$f: $(cat "$tmp/yaml.err")"
  fi
done < <(find "$root" -type f \( -name '*.yml' -o -name '*.yaml' \) -not -path "$root/grafana/plugins/*" | sort)
echo "OK $yaml_n YAML files parse"

# 4. metric names
if [ ! -f "$root/METRICS.md" ]; then
  fail "monitoring/METRICS.md is missing"
else
  # shellcheck disable=SC2016  # the backticks are literal: METRICS.md writes names in code spans
  grep -oE '`[a-zA-Z_:][a-zA-Z0-9_:]*`' "$root/METRICS.md" | tr -d '`' | sort -u >"$tmp/known"
  {
    jq -r '.. | objects | (.expr?, .definition?) | strings' "$root"/grafana/dashboards/*.json
    "$py" - "$root/alerts/rules.yml" <<'PY'
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as fh:
    for group in yaml.safe_load(fh)["groups"]:
        for rule in group["rules"]:
            print(rule["expr"])
PY
  } |
    sed -E 's/"[^"]*"//g' |
    grep -oE '[a-zA-Z_:][a-zA-Z0-9_:]*' |
    grep -E '^(up|pp_.*|go_.*|process_.*|node_.*|pg_.*)$' |
    sort -u >"$tmp/used"
  missing="$(comm -23 "$tmp/used" "$tmp/known" | tr '\n' ' ')"
  if [ -n "$missing" ]; then
    fail "used in a dashboard or rule but not listed in monitoring/METRICS.md: $missing. Add them there (with their labels) or remove the query."
  else
    echo "OK $(wc -l <"$tmp/used" | tr -d ' ') metric names are all in METRICS.md"
  fi
fi

# 5. plugins.lock
plug_n=0
while read -r id version url sum extra; do
  case "${id:-}" in '' | '#'*) continue ;; esac
  if [ -z "${version:-}" ] || [ -z "${url:-}" ] || [ -z "${sum:-}" ] || [ -n "${extra:-}" ] || ! [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || [[ "$url" != https://* ]]; then
    fail "plugins.lock: '$id' needs: <id> <version> <https zip URL> <sha256>"
    continue
  fi
  plug_n=$((plug_n + 1))
done <"$root/plugins.lock"
[ "$plug_n" -gt 0 ] || fail "plugins.lock lists no plugin"
echo "OK plugins.lock: $plug_n plugin"

if [ "$failed" -ne 0 ]; then
  echo "monitoring check FAILED" >&2
  exit 1
fi
echo "monitoring check OK"
