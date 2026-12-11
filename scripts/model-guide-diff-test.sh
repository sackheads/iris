#!/usr/bin/env bash
# Tests scripts/model-guide-diff.py (#1696 slice 2) on a fixture guide and fixture sources, then
# checks it still finds every table in the real ones. Exits non-zero on the first wrong answer.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tool="$here/model-guide-diff.py"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

src="$tmp/root/Sources/IrisKit"
mkdir -p "$src"
cat > "$src/ConfigManager.swift" <<'EOF'
        self.geminiModelEasy = resolveModel(key: "GEMINI_MODEL_EASY", provider: "Gemini", migrated: oldEasy, fallback: "gem-easy")
        self.geminiModelMedium = resolveModel(key: "GEMINI_MODEL_MEDIUM", provider: "Gemini", migrated: oldMedium, fallback: "gem-mid")
        self.geminiModelHard = resolveModel(key: "GEMINI_MODEL_HARD", provider: "Gemini", migrated: oldHard, fallback: "gem-hard")
        self.anthropicModelEasy = resolveModel(key: "ANTHROPIC_MODEL_EASY", provider: "Anthropic", migrated: oldEasy, fallback: "claude-small-20250101")
        self.anthropicModelMedium = resolveModel(key: "ANTHROPIC_MODEL_MEDIUM", provider: "Anthropic", migrated: oldMedium, fallback: "claude-mid")
        self.anthropicModelHard = resolveModel(key: "ANTHROPIC_MODEL_HARD", provider: "Anthropic", migrated: oldHard, fallback: "claude-big")
        self.openaiModelEasy = resolveModel(key: "OPENAI_MODEL_EASY", provider: "OpenAI", migrated: oldEasy, fallback: "gpt-easy")
        self.openaiModelMedium = resolveModel(key: "OPENAI_MODEL_MEDIUM", provider: "OpenAI", migrated: oldMedium, fallback: "gpt-mid")
        self.openaiModelHard = resolveModel(key: "OPENAI_MODEL_HARD", provider: "OpenAI", migrated: oldHard, fallback: "gpt-hard")
EOF
cat > "$src/AnthropicCapabilities.swift" <<'EOF'
    static let bindingBetaModels: Set<String> = ["claude-caps"]
EOF
cat > "$src/AnthropicClient.swift" <<'EOF'
    static let maxTokensByModel: [String: Int] = [
        "claude-max": 32_000,
    ]
EOF
cat > "$src/CloudModels.swift" <<'EOF'
    static let rows: [Row] = [
        Row(provider: .gemini, id: "gem-cloud", bench: .primary),
        Row(provider: .openai, id: "gpt-renamed-old"),
    ]
EOF
cat > "$src/ModelCatalog.swift" <<'EOF'
    static let knownVertexClaudeModels: [String] = [
        "claude-vertex-20250505",
    ]
EOF
cat > "$src/ModelPriceSnapshot.swift" <<'EOF'
    static let rows: String = """
        deepseek|ds-priced|1e-06|2e-06||
        """
EOF

# g: an established entry updated recently unless a date is given.
g() { # key confidence cost domains-json execution-json [updated] [provisional-json] [qualitative-json]
    printf '"%s": {"confidence": "%s", "traits": {"cost_tier": "%s"}, "domains": %s, "execution": %s, "updated_at": "%sT00:00:00Z", "provisional_domains": %s, "qualitative_domains": %s}' \
        "$1" "$2" "$3" "$4" "$5" "${6:-2026-12-01}" "${7:-[]}" "${8:-[]}"
}
{
    echo '{"schema_version": 1, "generated_at": "2026-12-11T06:41:49Z",'
    echo ' "aliases": {"anthropic/claude-vertex-dated": "anthropic/claude-vertex", "openai/gpt-renamed-old": "openai/gpt-renamed"},'
    echo ' "models": {'
    g google/gem-easy established '$$' '{"fast_grunt": "C"}' '{"tool_use": "C"}'; echo ,
    g google/gem-cheaper-better established '$' '{"fast_grunt": "B"}' '{"tool_use": "C"}'; echo ,
    g google/gem-dearer-better established '$$$' '{"fast_grunt": "S"}' '{"tool_use": "S"}'; echo ,
    g google/gem-equal established '$$' '{"fast_grunt": "C"}' '{"tool_use": "C"}'; echo ,
    g google/gem-mixed established '$$' '{"fast_grunt": "S"}' '{}'; echo ,
    g google/gem-thin provisional '$' '{"fast_grunt": "S"}' '{"tool_use": "S"}'; echo ,
    g google/gem-mid established '$$' '{"software_eng": "B"}' '{}'; echo ,
    g google/gem-hard established '$$' '{"software_eng": "B"}' '{}'; echo ,
    g google/gem-cloud established '$$' '{}' '{}'; echo ,
    g google/gem-new established '$$' '{"software_eng": "A"}' '{}'; echo ,
    g google/gem-stale established '$$' '{"software_eng": "A"}' '{}' 2025-01-01; echo ,
    g anthropic/claude-small established '$' '{"fast_grunt": "B"}' '{}'; echo ,
    g anthropic/claude-mid established '$$' '{}' '{}'; echo ,
    # The hard tier's model, with a thin long-task grade (#1699, planner): an axis thin or missing on
    # either side is skipped. claude-longer only beats it on a thin grade, claude-qual only on a
    # qualitative one, claude-lowerfirm has a firm C against its thin B (dev-1), claude-worse is firmly
    # worse on one axis; claude-solid is firmly better on sw and equal on term.
    g anthropic/claude-big established '$$$' '{"software_eng": "A", "terminal_ops": "A"}' '{"long_horizon": "B"}' "" '["long_horizon"]'; echo ,
    g anthropic/claude-longer established '$$$' '{"software_eng": "A", "terminal_ops": "A"}' '{"long_horizon": "S"}' "" '["long_horizon"]'; echo ,
    g anthropic/claude-qual established '$$$' '{"software_eng": "S", "terminal_ops": "A"}' '{"long_horizon": "S"}' "" '["long_horizon"]' '["software_eng"]'; echo ,
    g anthropic/claude-lowerfirm established '$$$' '{"software_eng": "A", "terminal_ops": "A"}' '{"long_horizon": "C"}'; echo ,
    g anthropic/claude-worse established '$$$' '{"software_eng": "S", "terminal_ops": "B"}' '{"long_horizon": "S"}'; echo ,
    g anthropic/claude-solid established '$$$' '{"software_eng": "S", "terminal_ops": "A"}' '{"long_horizon": "A"}'; echo ,
    g anthropic/claude-caps established '$$' '{}' '{}'; echo ,
    g anthropic/claude-max established '$$' '{}' '{}'; echo ,
    g anthropic/claude-vertex established '$$' '{}' '{}'; echo ,
    g openai/gpt-easy established '$' '{}' '{}'; echo ,
    g openai/gpt-mid established '$' '{}' '{}'; echo ,
    g openai/gpt-hard established '$' '{}' '{}'; echo ,
    g openai/gpt-renamed established '$' '{}' '{}'; echo ,
    g deepseek/ds-priced established '$' '{}' '{}'; echo ,
    g deepseek/ds-new established '$' '{}' '{}'; echo ,
    g mistral/elsewhere established '$' '{}' '{}'
    echo '}}'
} > "$tmp/guide.json"

run() { python3 -I "$tool" --input "$tmp/guide.json" --root "$tmp/root" --today 2026-12-11 --json "$@" > "$tmp/out.json" 2> "$tmp/err"; }
q() { python3 -I -c "import json,sys; r=json.load(open(sys.argv[1])); print($1)" "$tmp/out.json"; }

run || bad "the fixture run exits 0"
unknown="$(q '" ".join(u["model"] for u in r["unknown"])')"
[[ "$unknown" == "anthropic/claude-longer anthropic/claude-lowerfirm anthropic/claude-qual anthropic/claude-solid anthropic/claude-worse deepseek/ds-new google/gem-cheaper-better google/gem-dearer-better google/gem-equal google/gem-mixed google/gem-new" ]] \
    && ok "(a) lists only recent established entries of supported vendors no table names, through dates and aliases" \
    || bad "(a) got: $unknown"
easy="$(q '" ".join(c["model"] for b in r["better"] if b["provider"]=="gemini" and b["tier"]=="easy" for c in b["candidates"])')"
[[ "$easy" == "google/gem-cheaper-better google/gem-mixed" ]] \
    && ok "(b) offers a same-or-cheaper established model better on a firm axis; dearer, equal and provisional ones aren't; a missing axis is skipped" \
    || bad "(b) gemini easy got: $easy"
hard="$(q '" ".join(c["model"] for b in r["better"] if b["provider"]=="anthropic" and b["tier"]=="hard" for c in b["candidates"])')"
[[ "$hard" == "anthropic/claude-solid" ]] \
    && ok "(b) an axis thin or qualitative on either side is skipped: it neither wins nor loses; a firm worse grade disqualifies" \
    || bad "(b) anthropic hard got: $hard"
why="$(q '[c for b in r["better"] if b["provider"]=="anthropic" and b["tier"]=="hard" for c in b["candidates"]][0]' | tr -d "'")"
[[ "$why" == *"compared: [sw, term]"*"skipped: [long (thin)]"* ]] && ok "(b) a line says which axes it compared and which it skipped" || bad "(b) compared/skipped got: $why"
small="$(q '[b.get("note") for b in r["better"] if b["provider"]=="anthropic" and b["tier"]=="easy"][0]')"
[[ "$small" == "None" ]] && ok "a dated Claude tier model maps to the guide's undated id" || bad "claude-small-20250101 got note: $small"

run --include-provisional || bad "the --include-provisional run exits 0"
easy="$(q '" ".join(c["model"] for b in r["better"] if b["provider"]=="gemini" and b["tier"]=="easy" for c in b["candidates"])')"
[[ "$easy" == "google/gem-cheaper-better google/gem-mixed google/gem-thin" ]] && ok "--include-provisional adds provisional entries" || bad "provisional got: $easy"

python3 -I "$tool" --input "$tmp/guide.json" --root "$tmp/root" --today 2026-12-11 > "$tmp/out.txt" 2>&1
grep -q "^(a) Unknown to Iris" "$tmp/out.txt" && grep -q "^(b) Better for a tier" "$tmp/out.txt" \
    && grep -q "recommendation only" "$tmp/out.txt" && ok "the text report has both lists and says it's a recommendation" \
    || { bad "text report"; cat "$tmp/out.txt"; }

mv "$src/ModelCatalog.swift" "$tmp/moved.swift"
run; got=$?
[[ "$got" == 3 ]] && grep -q "knownVertexClaudeModels\|ModelCatalog" "$tmp/err" && ok "a table it can't find is exit 3, named" \
    || { bad "missing table: exit $got"; cat "$tmp/err"; }
mv "$tmp/moved.swift" "$src/ModelCatalog.swift"

echo '{"schema_version": 2, "models": {}}' > "$tmp/v2.json"
python3 -I "$tool" --input "$tmp/v2.json" --root "$tmp/root" > /dev/null 2>&1 && bad "schema 2 is refused" || ok "schema 2 is refused"

python3 -I "$tool" --input "$tmp/guide.json" --today 2026-12-11 > /dev/null 2> "$tmp/err" \
    && ok "it finds every table in this repo's sources" || { bad "this repo's sources"; cat "$tmp/err"; }

exit $fail
