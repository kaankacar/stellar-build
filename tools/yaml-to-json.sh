#!/usr/bin/env bash
# yaml-to-json.sh — convert lumenloop/stellar-ecosystem-db to JSON catalogs
#
# Reads the export described in the source repo's SCHEMA.md:
#   projects/<slug>.yaml   one file per listed project
#   contracts/<slug>.yaml  Soroban contracts per project
#
# Writes under skills/data/lumenloop/ (field guide: skills/data/lumenloop/README.md):
#   projects.json           every project, exactly as exported (new shape)
#   funding/registry.json   one row per funding entry (SCF + SDF programs)
#   scf/rounds.json         { round_label: { project_count, projects: [...] } }
#   audits/registry.json    one row per audit report
#   tokens/registry.json    one row per token
#   contracts/registry.json one row per Soroban contract
#   relations/edges.json    one row per project relation (both directions)
#   meta.json               source commit, build time, counts
#
# The converter validates every file against the schema it knows. An unknown
# key, a missing required key or an unknown relation stops the build, so a
# schema change upstream can't silently produce empty catalogs again.
#
# Uses uv to provide PyYAML if not already installed.
# Override the source checkout with ECODB_DIR=/path/to/stellar-ecosystem-db.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ECODB_DIR="${ECODB_DIR:-$REPO_ROOT/sources/stellar-ecosystem-db}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/skills/data/lumenloop}"

if [ ! -d "$ECODB_DIR/projects" ]; then
  echo "✗ Source YAMLs not found at $ECODB_DIR/projects"
  echo "  Run: ./tools/bootstrap-sources.sh"
  echo "  Or set ECODB_DIR=/path/to/stellar-ecosystem-db"
  exit 1
fi

SOURCE_COMMIT=""
if git -C "$ECODB_DIR" rev-parse HEAD >/dev/null 2>&1; then
  SOURCE_COMMIT="$(git -C "$ECODB_DIR" rev-parse HEAD)"
fi

echo "→ Converting $ECODB_DIR${SOURCE_COMMIT:+ @ ${SOURCE_COMMIT:0:7}}"
echo "→ Output:    $OUT_DIR"

# Use system Python if PyYAML is available; otherwise fall back to uv.
if python3 -c "import yaml" 2>/dev/null; then
  PY_CMD=(python3 -I)
elif command -v uv >/dev/null 2>&1; then
  PY_CMD=(uv run --quiet --with pyyaml python3 -I)
else
  echo "✗ Need PyYAML. Install: pip install pyyaml  OR  brew install uv"
  exit 1
fi

"${PY_CMD[@]}" - "$ECODB_DIR" "$OUT_DIR" "$SOURCE_COMMIT" <<'PYEOF'
import datetime, glob, json, os, sys
from pathlib import Path

import yaml

src, out, commit = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]

# --- Schema (mirror of SCHEMA.md in lumenloop/stellar-ecosystem-db) ---------
PROJECT_KEYS = {
    "slug", "name", "also_known_as", "type", "category", "tags", "status",
    "based_in", "regions", "description", "tagline", "page", "logo", "links",
    "tokens", "audits", "funding", "parts", "related",
}
PROJECT_REQUIRED = {"slug", "name", "status", "page"}
STATUSES = {"operating", "paused", "shut_down", "acquired", "became_another", "unknown"}
LINK_KINDS = {
    "website", "x", "github", "discord", "telegram", "reddit", "medium",
    "youtube", "linkedin", "farcaster", "docs", "blog", "other", "instagram",
    "tiktok", "linktree",
}
FUNDING_KEYS = {"program", "rounds", "date", "amount_usd", "link"}
AUDIT_KEYS = {"auditor", "date", "url"}
TOKEN_KEYS = {"code", "issuer"}
PART_KEYS = {"slug", "name", "kind", "status", "tagline", "parent_part", "links"}
PART_KINDS = {"product", "service", "program", "team", "initiative", "event_series"}
RELATED_KEYS = {"project", "relation", "part", "project_part"}
RELATIONS = {
    "part_of", "has_part", "operated_by", "operates", "built_on",
    "foundation_for", "uses", "used_by", "integrates_with", "fork_of",
    "has_fork", "partner_of", "affiliated_with",
}
CONTRACT_FILE_KEYS = {"project", "contracts"}
CONTRACT_KEYS = {"address", "label"}

errors = []

def err(where, msg):
    errors.append(f"{where}: {msg}")

def check_keys(where, obj, allowed, required=()):
    if not isinstance(obj, dict):
        err(where, f"expected a mapping, got {type(obj).__name__}")
        return False
    unknown = set(obj) - allowed
    if unknown:
        err(where, f"unknown keys {sorted(unknown)}")
    missing = set(required) - set(obj)
    if missing:
        err(where, f"missing keys {sorted(missing)}")
    return True

def load(path):
    with open(path) as f:
        return yaml.safe_load(f)

# --- Projects ---------------------------------------------------------------
projects = []
for path in sorted(glob.glob(str(src / "projects" / "*.yaml"))):
    where = f"projects/{Path(path).name}"
    try:
        p = load(path)
    except Exception as e:  # noqa: BLE001
        err(where, f"YAML error: {e}")
        continue
    if not check_keys(where, p, PROJECT_KEYS, PROJECT_REQUIRED):
        continue
    if p.get("slug") != Path(path).stem:
        err(where, f"slug {p.get('slug')!r} does not match the file name")
    if p.get("status") not in STATUSES:
        err(where, f"unknown status {p.get('status')!r}")
    check_keys(f"{where} links", p.get("links", {}), LINK_KINDS)
    for i, f in enumerate(p.get("funding", [])):
        check_keys(f"{where} funding[{i}]", f, FUNDING_KEYS, {"program", "amount_usd"})
    for i, a in enumerate(p.get("audits", [])):
        check_keys(f"{where} audits[{i}]", a, AUDIT_KEYS)
    for i, t in enumerate(p.get("tokens", [])):
        check_keys(f"{where} tokens[{i}]", t, TOKEN_KEYS, TOKEN_KEYS)
    for i, part in enumerate(p.get("parts", [])):
        if check_keys(f"{where} parts[{i}]", part, PART_KEYS, {"slug", "name", "kind"}):
            if part.get("kind") not in PART_KINDS:
                err(f"{where} parts[{i}]", f"unknown kind {part.get('kind')!r}")
    for i, r in enumerate(p.get("related", [])):
        if check_keys(f"{where} related[{i}]", r, RELATED_KEYS, {"project", "relation"}):
            if r.get("relation") not in RELATIONS:
                err(f"{where} related[{i}]", f"unknown relation {r.get('relation')!r}")
    projects.append(p)

by_slug = {p["slug"]: p for p in projects if "slug" in p}

# --- Contracts --------------------------------------------------------------
contracts = []
for path in sorted(glob.glob(str(src / "contracts" / "*.yaml"))):
    where = f"contracts/{Path(path).name}"
    try:
        c = load(path)
    except Exception as e:  # noqa: BLE001
        err(where, f"YAML error: {e}")
        continue
    if not check_keys(where, c, CONTRACT_FILE_KEYS, CONTRACT_FILE_KEYS):
        continue
    slug = c["project"]
    if slug not in by_slug:
        err(where, f"project {slug!r} is not in projects/")
        continue
    for i, k in enumerate(c["contracts"]):
        if check_keys(f"{where} contracts[{i}]", k, CONTRACT_KEYS, {"address"}):
            contracts.append({"project_slug": slug, "project_name": by_slug[slug]["name"], **k})

# --- Sanity: a healthy export has projects and SCF funding ------------------
scf_entries = [f for p in projects for f in p.get("funding", []) if isinstance(f, dict) and f.get("program") == "SCF"]
if not projects:
    err("projects/", "no project files found")
if projects and not scf_entries:
    err("funding", "no SCF funding entries found: the schema may have changed")

if errors:
    print(f"✗ {len(errors)} schema problem(s). Update tools/yaml-to-json.sh to the new SCHEMA.md:", file=sys.stderr)
    for e in errors[:25]:
        print(f"  - {e}", file=sys.stderr)
    if len(errors) > 25:
        print(f"  … and {len(errors) - 25} more", file=sys.stderr)
    sys.exit(1)

# --- Derived catalogs -------------------------------------------------------
def ref(p):
    return {"project_slug": p["slug"], "project_name": p["name"]}

funding, audits, tokens, edges = [], [], [], []
rounds = {}
for p in projects:
    for f in p.get("funding", []):
        funding.append({**ref(p), "category": p.get("category"), "status": p["status"], **f})
        if f["program"] == "SCF":
            for r in f.get("rounds", []):
                bucket = rounds.setdefault(r, {"project_count": 0, "projects": []})
                bucket["project_count"] += 1
                bucket["projects"].append({
                    "slug": p["slug"],
                    "name": p["name"],
                    "category": p.get("category"),
                    "status": p["status"],
                    # The project's SCF total across all its rounds. The export
                    # has no per-round amount: use the Lumen Loop API for that.
                    "scf_total_usd": f.get("amount_usd"),
                })
    for a in p.get("audits", []):
        audits.append({**ref(p), **a})
    for t in p.get("tokens", []):
        tokens.append({**ref(p), **t})
    for r in p.get("related", []):
        edge = {"from": p["slug"], "relation": r["relation"], "to": r["project"]}
        if "part" in r:
            edge["from_part"] = r["part"]
        if "project_part" in r:
            edge["to_part"] = r["project_part"]
        edges.append(edge)

def write(rel, data):
    path = out / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f, separators=(",", ":"), ensure_ascii=False)

write("projects.json", projects)
write("funding/registry.json", funding)
write("scf/rounds.json", dict(sorted(rounds.items())))
write("audits/registry.json", audits)
write("tokens/registry.json", tokens)
write("contracts/registry.json", contracts)
write("relations/edges.json", edges)

counts = {
    "projects": len(projects),
    "scf_funded_projects": sum(1 for p in projects if any(f["program"] == "SCF" for f in p.get("funding", []))),
    "funding_entries": len(funding),
    "scf_rounds": len(rounds),
    "audits": len(audits),
    "tokens": len(tokens),
    "contracts": len(contracts),
    "relation_edges": len(edges),
}
meta = {
    "source": "https://github.com/lumenloop/stellar-ecosystem-db",
    "source_commit": commit or None,
    "schema": "https://github.com/lumenloop/stellar-ecosystem-db/blob/main/SCHEMA.md",
    "built_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "live_api": "https://api.lumenloop.com/v1",
    "counts": counts,
}
with open(out / "meta.json", "w") as f:
    json.dump(meta, f, indent=2)
    f.write("\n")

for k, v in counts.items():
    print(f"✓ {v} {k.replace('_', ' ')}")
PYEOF
