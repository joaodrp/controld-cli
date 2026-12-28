#!/usr/bin/env bash
#
# Fetch the official Control D OpenAPI spec from their published documentation.
#
# Control D does not offer the spec as a download. However, every rendered
# API reference page embeds its reduced OpenAPI schema in its page payload
# under `data.api.schema`. We fetch all endpoint pages and merge them into a
# single deterministic OpenAPI document.
#
# As a correctness check we assert that shared top-level metadata (`openapi`,
# `info`, `servers`, `security`) is byte-identical across all pages, that each
# page contains its declared operation, and that any overlapping operations,
# tags, or components agree across pages.
#
# The Control D API is explicitly unversioned ("breaking changes can be
# introduced without warning"), so re-run this periodically and diff the result.
#
# Usage: ./scripts/fetch-spec.sh [--allow-removals] [output-path]

set -euo pipefail

ALLOW_REMOVALS=0
if [ "${1:-}" = "--allow-removals" ]; then
  ALLOW_REMOVALS=1
  shift
fi

BASE="https://docs.controld.com/controld/api-next/v2/branches/1.0"
VENDORED="docs/reference/controld-openapi.json"
OUT="${1:-$VENDORED}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Fetching reference sidebar"
curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 "$BASE/sidebar?page_type=reference" -o "$TMP/sidebar.json"

python3 - "$TMP/sidebar.json" > "$TMP/slugs.txt" <<'PY'
import json, re, sys
data = json.load(open(sys.argv[1]))
slugs = []
def walk(nodes):
    for n in nodes:
        if n.get("type") == "endpoint":
            slug = n["slug"]
            # Slugs land in curl URLs and -o file paths; a hostile sidebar must
            # not be able to smuggle "../" or separators into either.
            if not re.fullmatch(r"[A-Za-z0-9_-]+", slug):
                sys.exit(f"FAIL: refusing suspicious slug {slug!r} from sidebar")
            slugs.append(slug)
        for key in ("pages", "children"):
            if n.get(key):
                walk(n[key])
walk(data if isinstance(data, list) else data.get("data", []))
print("\n".join(slugs))
PY

count=$(wc -l < "$TMP/slugs.txt")
echo "==> Found $count endpoint pages"

echo "==> Fetching all endpoint pages"
mkdir -p "$TMP/pages"
xargs -P 8 -I{} curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 "$BASE/reference/{}" -o "$TMP/pages/{}.json" < "$TMP/slugs.txt"

echo "==> Merging and cross-verifying embedded schemas"
python3 - "$TMP/pages" "$OUT" "$VENDORED" "$ALLOW_REMOVALS" <<'PY'
import glob, hashlib, json, os, sys

pages_dir, out_path, vendored_path, allow_removals = (
    sys.argv[1],
    sys.argv[2],
    sys.argv[3],
    sys.argv[4] == "1",
)
page_files = sorted(glob.glob(os.path.join(pages_dir, "*.json")))
if not page_files:
    sys.exit("FAIL: no endpoint pages fetched")

HTTP_METHODS = ("get", "post", "put", "delete", "patch", "head", "options", "trace")

def canonical(obj):
    return json.dumps(obj, sort_keys=True)

headers_by_hash, headers = {}, {}
declared_ops = {}
merged_paths = {}
merged_components = {}
merged_tags = {}

for path in page_files:
    name = os.path.basename(path)
    api = json.load(open(path))["data"]["api"]
    schema = api["schema"]

    declared_path = api.get("path")
    declared_method = (api.get("method") or "").lower()
    if not declared_path or declared_method not in HTTP_METHODS:
        sys.exit(
            f"FAIL: {name} invalid declared operation "
            f"{declared_method!r} {declared_path!r}"
        )
    op_key = (declared_path, declared_method)
    if op_key in declared_ops:
        sys.exit(
            f"FAIL: duplicate declared operation {declared_method.upper()} "
            f"{declared_path} in {name} (already declared by {declared_ops[op_key]})"
        )
    declared_ops[op_key] = name
    if declared_method not in schema.get("paths", {}).get(declared_path, {}):
        sys.exit(
            f"FAIL: {name} schema does not contain declared "
            f"{declared_method.upper()} {declared_path}"
        )

    hdr = {k: v for k, v in schema.items() if k not in ("paths", "components", "tags")}
    hdr_digest = hashlib.sha256(canonical(hdr).encode()).hexdigest()
    headers_by_hash.setdefault(hdr_digest, []).append(name)
    headers[hdr_digest] = hdr

    for p, path_item in schema.get("paths", {}).items():
        slot = merged_paths.setdefault(p, {})
        for k, val in path_item.items():
            if k in slot and canonical(slot[k]) != canonical(val):
                sys.exit(f"FAIL: conflicting definition for {k} {p} in {name}")
            slot[k] = val

    for section, items in schema.get("components", {}).items():
        sec_slot = merged_components.setdefault(section, {})
        for comp_name, comp_val in items.items():
            if comp_name in sec_slot and canonical(sec_slot[comp_name]) != canonical(comp_val):
                sys.exit(
                    f"FAIL: conflicting component {section}.{comp_name} in {name}"
                )
            sec_slot[comp_name] = comp_val

    for tag in schema.get("tags", []):
        tname = tag["name"]
        if tname in merged_tags and canonical(merged_tags[tname]) != canonical(tag):
            sys.exit(f"FAIL: conflicting tag {tname!r} in {name}")
        merged_tags[tname] = tag

if len(headers_by_hash) != 1:
    print(
        f"FAIL: pages disagree on shared metadata — {len(headers_by_hash)} distinct headers:",
        file=sys.stderr,
    )
    for digest, pages in headers_by_hash.items():
        print(f"  {digest[:16]}: {len(pages)} pages e.g. {pages[:3]}", file=sys.stderr)
    sys.exit(1)

merged_ops = {
    (p, m)
    for p, item in merged_paths.items()
    for m in item
    if m in HTTP_METHODS
}
undeclared = sorted(merged_ops - set(declared_ops))
if undeclared:
    sample = ", ".join(f"{m.upper()} {p}" for p, m in undeclared[:3])
    sys.exit(
        f"FAIL: {len(undeclared)} merged operation(s) have no declaring endpoint page "
        f"(e.g. {sample})"
    )

if os.path.exists(vendored_path) and not allow_removals:
    existing = json.load(open(vendored_path))
    existing_ops = {
        (p, m)
        for p, item in existing.get("paths", {}).items()
        for m in item
        if m in HTTP_METHODS
    }
    removed = sorted(existing_ops - merged_ops)
    if removed:
        sample = ", ".join(f"{m.upper()} {p}" for p, m in removed[:3])
        sys.exit(
            f"FAIL: {len(removed)} existing operation(s) missing from fetched pages "
            f"(e.g. {sample}); re-run with --allow-removals if intentional"
        )

hdr = next(iter(headers.values()))
sorted_paths = {
    p: {k: merged_paths[p][k] for k in sorted(merged_paths[p])}
    for p in sorted(merged_paths)
}
sorted_components = {
    sec: {k: merged_components[sec][k] for k in sorted(merged_components[sec])}
    for sec in sorted(merged_components)
}
sorted_tags = [merged_tags[k] for k in sorted(merged_tags)]

spec = {}
for key in ("openapi", "info", "tags", "paths", "components", "servers", "security"):
    if key == "tags":
        spec["tags"] = sorted_tags
    elif key == "paths":
        spec["paths"] = sorted_paths
    elif key == "components":
        spec["components"] = sorted_components
    elif key in hdr:
        spec[key] = hdr[key]
for key in sorted(hdr):
    if key not in spec:
        spec[key] = hdr[key]

digest = hashlib.sha256(json.dumps(spec, sort_keys=True).encode()).hexdigest()
ops = len(merged_ops)

os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
rendered = json.dumps(spec, indent=2) + "\n"
try:
    with open(out_path) as fh:
        unchanged = fh.read() == rendered
except OSError:
    unchanged = False
with open(out_path, "w") as fh:
    fh.write(rendered)

print(f"    merged {len(page_files)} pages cleanly (sha256 {digest[:16]})")
print(f"    {len(spec['paths'])} paths, {ops} operations")
if unchanged:
    print(f"==> Unchanged (matches {out_path})")
else:
    print(f"==> Updated {out_path}")
PY
