#!/usr/bin/env python3
"""Compares Prime Radiant's model guide with Iris's hand-kept model lists (#1696 slice 2).

    python3 -I scripts/model-guide-diff.py                  # fetch the live guide, print the report
    python3 -I scripts/model-guide-diff.py --input FILE     # use a local copy of capabilities.json
    python3 -I scripts/model-guide-diff.py --json           # the same report as JSON

A dev-time script, standard library only: not CI, not the app. Its output is a recommendation. The
planner turns it into issues, and a change to a default still goes to Brian. It reads, never writes.

It prints two lists:

(a) Unknown to Iris: models in the guide's active cohort, from the vendors Iris supports (anthropic,
    google, openai, deepseek), that none of Iris's tables names. The active cohort is the guide's
    `established` entries updated in the last `--since-days` days (180 by default).
(b) Better for a tier: for each fallback tier model in `ConfigManager`, same-vendor models the guide
    grades at least as high on every one of that tier's axes and higher on one, at the same or a
    lower cost tier. Only axes both models grade firmly count: an axis either one doesn't grade, or
    grades on thin evidence (it's in the entry's `provisional_domains` or `qualitative_domains`,
    marked `?`), is skipped, neither helping nor hurting. Each line names the axes it compared and the
    ones it skipped, so the reader sees how thin the evidence is. Only `established` entries are
    offered, unless `--include-provisional`.

The tables it reads: ConfigManager's fallback tier models, AnthropicCapabilities,
AnthropicClient.maxTokensByModel, CloudModels.rows, ModelCatalog.knownVertexClaudeModels and
ModelPriceSnapshot. An id maps to the guide as the app's grade line does (#1696 slice 1): the
family's vendor, a Claude id's date dropped (`-YYYYMMDD` or Vertex's `@YYYYMMDD`), then the guide's
aliases. A table this script can no longer find in the sources is an error (exit 3), so a moved
table can't make every model look unknown.
"""
import argparse
import datetime
import json
import pathlib
import re
import sys
import urllib.request

SOURCE = "https://primeradiant.com/model-capabilities/capabilities.json"
MAX_BYTES = 4 * 1024 * 1024
VENDORS = {"anthropic": "anthropic", "gemini": "google", "google": "google", "openai": "openai", "deepseek": "deepseek"}
GRADES = {"S": 3, "A": 2, "B": 1, "C": 0}
COSTS = {"$": 1, "$$": 2, "$$$": 3, "$$$$": 4}
# The axes each tier is judged on: the easy tier does quick jobs in tool loops, the medium tier is
# the primary agent on code and the shell, the hard tier runs long subagents and evaluations.
TIER_AXES = {
    "easy": ["fast_grunt", "tool_use"],
    "medium": ["software_eng", "terminal_ops", "tool_use"],
    "hard": ["software_eng", "terminal_ops", "long_horizon"],
}
SHORT = {"software_eng": "sw", "terminal_ops": "term", "tool_use": "tools", "long_horizon": "long", "fast_grunt": "grunt"}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_args, **_kwargs):
        return None


USER_AGENT = "iris-model-guide-diff (+https://github.com/sackheads/iris)"


def fetch(url):
    if not url.startswith("https://"):
        sys.exit(f"model-guide-diff: {url} isn't https")
    opener = urllib.request.build_opener(NoRedirect)
    # The guide's host refuses urllib's default User-Agent (403); say who we are instead.
    opener.addheaders = [("User-Agent", USER_AGENT)]
    try:
        with opener.open(url, timeout=30) as response:
            if response.status != 200:
                sys.exit(f"model-guide-diff: {url} answered HTTP {response.status}")
            data = response.read(MAX_BYTES + 1)
    except (OSError, ValueError) as e:  # URLError, a refused redirect (HTTPError), a timeout
        sys.exit(f"model-guide-diff: couldn't fetch {url}: {e}")
    if len(data) > MAX_BYTES:
        sys.exit(f"model-guide-diff: {url} is over {MAX_BYTES} bytes")
    return data


def strip_date(model):
    """Drops a Claude id's date, as AnthropicClient.maxTokensKey does: `-YYYYMMDD` or `@YYYYMMDD`."""
    model = model.strip()
    if "@" in model:
        return model.split("@", 1)[0]
    head, _, tail = model.rpartition("-")
    return head if head and len(tail) == 8 and tail.isdigit() else model


def guide_key(vendor, model, aliases):
    model = strip_date(model) if vendor == "anthropic" else model.strip()
    key = f"{vendor}/{model}"
    return aliases.get(key, key)


def read(root, rel):
    path = root / rel
    try:
        return path.read_text()
    except OSError as e:
        raise LookupError(f"can't read {rel} ({e.strerror})") from e


def block(text, start, rel):
    """The text from `start` to the first line that closes it with `]`."""
    i = text.find(start)
    if i < 0:
        raise LookupError(f"{start!r} not found in {rel}")
    j = text.find("\n    ]", i)
    return text[i:j if j >= 0 else len(text)]


def iris_tables(root):
    """Each table's (family, model) pairs, and the fallback tier models. Raises LookupError for a table it can't find."""
    tables = {}
    rel = "Sources/IrisKit/ConfigManager.swift"
    tiers = {}
    for provider, tier, model in re.findall(r'resolveModel\(key: "(GEMINI|ANTHROPIC|OPENAI)_MODEL_(EASY|MEDIUM|HARD)".*?fallback: "([^"]+)"\)', read(root, rel)):
        family = provider.lower()
        tiers[(family, tier.lower())] = model
    if len(tiers) != 9:
        raise LookupError(f"found {len(tiers)} of the 9 fallback tier models in {rel}")
    tables["ConfigManager fallback tiers"] = {(f, m) for (f, _), m in tiers.items()}

    rel = "Sources/IrisKit/AnthropicCapabilities.swift"
    found = set(re.findall(r'"(claude-[a-z0-9.\-]+)"', read(root, rel)))
    if not found:
        raise LookupError(f"no Claude ids in {rel}")
    tables["AnthropicCapabilities"] = {("anthropic", m) for m in found}

    rel = "Sources/IrisKit/AnthropicClient.swift"
    found = set(re.findall(r'"(claude-[a-z0-9.\-]+)":', block(read(root, rel), "static let maxTokensByModel", rel)))
    if not found:
        raise LookupError(f"no maxTokensByModel rows in {rel}")
    tables["AnthropicClient.maxTokensByModel"] = {("anthropic", m) for m in found}

    rel = "Sources/IrisKit/CloudModels.swift"
    found = set(re.findall(r'Row\(provider: \.(gemini|anthropic|openai), id: "([^"]+)"', block(read(root, rel), "static let rows: [Row]", rel)))
    if not found:
        raise LookupError(f"no CloudModels.rows in {rel}")
    tables["CloudModels.rows"] = found

    rel = "Sources/IrisKit/ModelCatalog.swift"
    found = set(re.findall(r'"(claude-[a-z0-9.\-]+)"', block(read(root, rel), "static let knownVertexClaudeModels", rel)))
    if not found:
        raise LookupError(f"no knownVertexClaudeModels in {rel}")
    tables["ModelCatalog.knownVertexClaudeModels"] = {("anthropic", m) for m in found}

    rel = "Sources/IrisKit/ModelPriceSnapshot.swift"
    found = set(re.findall(r'^\s+(anthropic|gemini|openai|deepseek)\|([^|\s]+)\|', read(root, rel), re.M))
    if not found:
        raise LookupError(f"no rows in {rel}")
    tables["ModelPriceSnapshot"] = found
    return tables, tiers


def thin(entry, axis):
    """Whether the guide grades `axis` on thin evidence (provisional) or by judgement (qualitative)."""
    return axis in (entry.get("provisional_domains") or []) or axis in (entry.get("qualitative_domains") or [])


def grade(entry, axis):
    """The axis's firm grade, "thin" or "missing"."""
    g = (entry.get("domains") or {}).get(axis) or (entry.get("execution") or {}).get(axis)
    if str(g) not in GRADES:
        return "missing"
    return "thin" if thin(entry, axis) else GRADES[str(g)]


def compare(current, other, axes):
    """Whether `other` is better than `current` over the axes both grade firmly (at least as good on
    each, better on one), and which axes were compared and which skipped. An axis thin or missing on
    either side is skipped: it neither helps nor hurts."""
    compared, skipped, better = [], [], False
    for axis in axes:
        mine, theirs = grade(current, axis), grade(other, axis)
        if isinstance(mine, str) or isinstance(theirs, str):
            reason = "thin" if "thin" in (mine, theirs) else "missing"
            skipped.append(f"{SHORT[axis]} ({reason})")
            continue
        if theirs < mine:
            return False, compared, skipped
        better = better or theirs > mine
        compared.append(SHORT[axis])
    return better, compared, skipped


def cost(entry):
    return COSTS.get(str((entry.get("traits") or {}).get("cost_tier")))


def line(entry, axes):
    parts = [f"{SHORT[a]} {(entry.get('domains') or {}).get(a) or (entry.get('execution') or {}).get(a) or '-'}"
             + ("?" if thin(entry, a) else "") for a in axes]
    tier = (entry.get("traits") or {}).get("cost_tier")
    return " · ".join(parts + ([tier] if tier else []))


def report(guide, tables, tiers, today, since_days, include_provisional=False):
    models, aliases = guide["models"], guide.get("aliases") or {}
    known = set()
    for pairs in tables.values():
        for family, model in pairs:
            known.add(guide_key(VENDORS[family], model, aliases))
    cutoff = today - datetime.timedelta(days=since_days)
    unknown = []
    for key in sorted(models):
        vendor = key.split("/", 1)[0]
        entry = models[key]
        if vendor not in VENDORS.values() or entry.get("confidence") != "established":
            continue
        try:
            updated = datetime.date.fromisoformat(str(entry.get("updated_at", ""))[:10])
        except ValueError:
            continue
        if updated < cutoff or aliases.get(key, key) in known:
            continue
        unknown.append({"model": key, "updated": updated.isoformat(), "grades": line(entry, list(SHORT))})

    better = []
    for (family, tier), model in sorted(tiers.items()):
        vendor = VENDORS[family]
        key = guide_key(vendor, model, aliases)
        current = models.get(key)
        row = {"provider": family, "tier": tier, "model": model, "axes": TIER_AXES[tier], "candidates": []}
        if current is None:
            row["note"] = "not in the guide"
            better.append(row)
            continue
        row["grades"] = line(current, TIER_AXES[tier])
        for other in sorted(models):
            if other == key or not other.startswith(vendor + "/"):
                continue
            entry = models[other]
            if entry.get("confidence") != "established" and not include_provisional:
                continue
            wins, compared, skipped = compare(current, entry, TIER_AXES[tier])
            if not wins:
                continue
            if cost(entry) is None or cost(current) is None or cost(entry) > cost(current):
                continue
            row["candidates"].append({"model": other, "grades": line(entry, TIER_AXES[tier]),
                                      "confidence": entry.get("confidence"), "compared": compared, "skipped": skipped})
        better.append(row)
    return {"generated_at": guide.get("generated_at"), "since_days": since_days, "unknown": unknown, "better": better}


def text(r):
    out = [f"Prime Radiant's model guide, compiled {r['generated_at']}. A recommendation only: defaults change only with Brian's decision.", ""]
    out.append(f"(a) Unknown to Iris: established in the guide, updated in the last {r['since_days']} days, in none of Iris's tables ({len(r['unknown'])})")
    out += [f"  {u['model']}  {u['grades']}  (updated {u['updated']})" for u in r["unknown"]] or ["  none"]
    out += ["", "(b) Better for a tier: same vendor, same or lower cost tier, at least as good on every axis both grade firmly and better on one"]
    for b in r["better"]:
        head = f"  {b['provider']} {b['tier']}: {b['model']}"
        if "note" in b:
            out.append(f"{head} ({b['note']})")
            continue
        out.append(f"{head}  {b['grades']}")
        out += [f"    -> {c['model']}  {c['grades']}" + ("" if c["confidence"] == "established" else f"  ({c['confidence']})")
                + f"  [compared: {', '.join(c['compared'])}" + (f"; skipped: {', '.join(c['skipped'])}" if c["skipped"] else "") + "]"
                for c in b["candidates"]] or ["    none"]
    return "\n".join(out)


def main(argv=None):
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    parser.add_argument("--input", help="a local copy of capabilities.json instead of fetching")
    parser.add_argument("--root", default=str(pathlib.Path(__file__).resolve().parent.parent), help="the repo root")
    parser.add_argument("--since-days", type=int, default=180)
    parser.add_argument("--today", help="YYYY-MM-DD, for a repeatable run")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--include-provisional", action="store_true",
                        help="also offer models the guide grades on thin evidence in (b)")
    args = parser.parse_args(argv)

    data = pathlib.Path(args.input).read_bytes() if args.input else fetch(SOURCE)
    try:
        guide = json.loads(data)
    except ValueError:
        sys.exit("model-guide-diff: the guide isn't JSON")
    if guide.get("schema_version") != 1 or not isinstance(guide.get("models"), dict):
        sys.exit("model-guide-diff: the guide isn't schema 1 with models")
    try:
        tables, tiers = iris_tables(pathlib.Path(args.root))
    except LookupError as e:
        print(f"model-guide-diff: {e}; the script needs updating to where that table is now", file=sys.stderr)
        return 3
    today = datetime.date.fromisoformat(args.today) if args.today else datetime.date.today()
    r = report(guide, tables, tiers, today, args.since_days, args.include_provisional)
    print(json.dumps(r, indent=2) if args.json else text(r))
    return 0


if __name__ == "__main__":
    sys.exit(main())
