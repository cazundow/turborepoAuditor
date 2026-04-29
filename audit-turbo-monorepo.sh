#!/usr/bin/env bash
# audit-turbo-monorepo.sh
# Diagnostic audit for a React + Turborepo monorepo.
# Runs read-only checks and writes results to ./audit-report-<timestamp>/.
#
# Usage:
#   ./audit-turbo-monorepo.sh [path-to-repo]
#   (defaults to current directory)
#
# Exit codes:
#   0  audit completed (findings may still exist — see report)
#   1  fatal error (not a repo, missing turbo.json, etc.)

set -uo pipefail

# ---------- setup ----------------------------------------------------------

REPO_PATH="${1:-.}"
REPO_PATH="$(cd "$REPO_PATH" 2>/dev/null && pwd)" || {
  echo "ERROR: '$1' is not a valid directory." >&2
  exit 1
}

cd "$REPO_PATH"

if [[ ! -f "turbo.json" ]]; then
  echo "ERROR: no turbo.json found at $REPO_PATH — is this a Turborepo?" >&2
  exit 1
fi

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$REPO_PATH/audit-report-$TS"
mkdir -p "$OUT"

# colors (only if stdout is a TTY)
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_BLUE=$'\033[34m'
else
  C_RESET=''; C_BOLD=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_BLUE=''
fi

log()  { printf "%s[audit]%s %s\n" "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf "  %s✓%s %s\n" "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf "  %s!%s %s\n" "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf "  %s✗%s %s\n" "$C_RED" "$C_RESET" "$*"; }

# Run a command, tee stdout+stderr to a file, never abort the script.
run() {
  local file="$1"; shift
  local label="$1"; shift
  log "$label"
  {
    printf "# %s\n# cmd: %s\n# cwd: %s\n# date: %s\n\n" \
      "$label" "$*" "$REPO_PATH" "$(date)"
    "$@" 2>&1
    printf "\n# exit: %d\n" "$?"
  } >"$OUT/$file"
}

# ---------- detect package manager -----------------------------------------

PM=""
if   [[ -f "pnpm-lock.yaml" ]]; then PM="pnpm"
elif [[ -f "yarn.lock"      ]]; then PM="yarn"
elif [[ -f "package-lock.json" ]]; then PM="npm"
elif [[ -f "bun.lockb"      ]]; then PM="bun"
else
  warn "no lockfile detected — defaulting to npm"
  PM="npm"
fi
log "package manager: $C_BOLD$PM$C_RESET"

have() { command -v "$1" >/dev/null 2>&1; }

# ---------- 1. repo shape --------------------------------------------------

log "1. repo shape"
{
  echo "# tree (depth 3, excluding noise)"
  if have eza; then
    eza --tree --level=3 --git-ignore -I 'node_modules|.next|dist|.turbo|coverage'
  elif have tree; then
    tree -L 3 -I 'node_modules|.next|dist|.turbo|coverage'
  else
    find . -maxdepth 3 \
      -not -path '*/node_modules/*' \
      -not -path '*/.next/*' \
      -not -path '*/dist/*' \
      -not -path '*/.turbo/*' \
      -not -path '*/.git/*' | sort
  fi
} >"$OUT/01-tree.txt" 2>&1
ok "wrote 01-tree.txt"

# enumerate workspaces
{
  echo "# workspaces declared in package.json / pnpm-workspace.yaml"
  if [[ -f "pnpm-workspace.yaml" ]]; then
    cat pnpm-workspace.yaml
  fi
  echo
  echo "# package.json workspaces field"
  node -e "try{const p=require('./package.json');console.log(JSON.stringify(p.workspaces||null,null,2))}catch(e){console.log('(no package.json)')}" 2>/dev/null
  echo
  echo "# discovered workspace package.json files"
  find apps packages -maxdepth 3 -name package.json -not -path '*/node_modules/*' 2>/dev/null | sort
} >"$OUT/02-workspaces.txt"
ok "wrote 02-workspaces.txt"

# ---------- 2. turbo.json analysis -----------------------------------------

log "2. turbo.json"
cp turbo.json "$OUT/03-turbo.json"

# Heuristic lint of turbo.json — looks for common issues.
node - <<'NODE' >"$OUT/04-turbo-lint.txt" 2>&1
const fs = require('fs');
let cfg;
try { cfg = JSON.parse(fs.readFileSync('turbo.json','utf8')); }
catch(e){ console.log('Could not parse turbo.json:', e.message); process.exit(0); }

// turbo v1 used `pipeline`, v2 uses `tasks`
const tasks = cfg.tasks || cfg.pipeline || {};
const isV2  = !!cfg.tasks;
console.log(`# turbo schema: ${isV2 ? 'v2 (tasks)' : 'v1 (pipeline)'}`);
console.log(`# task count: ${Object.keys(tasks).length}`);
console.log();

const findings = [];
for (const [name, t] of Object.entries(tasks)) {
  const f = [];
  if (name === 'build' && !(t.dependsOn||[]).includes('^build')) {
    f.push('build does not depend on ^build — upstream packages may not build first');
  }
  if (t.cache !== false && (!t.outputs || t.outputs.length === 0)
      && !['lint','typecheck','test'].includes(name)) {
    f.push('no `outputs` declared — task output will not be cached');
  }
  if (name === 'dev' && t.cache !== false) {
    f.push('dev task should set `cache: false`');
  }
  if (name === 'build' && t.cache === false) {
    f.push('build has `cache: false` — caching disabled');
  }
  if (f.length) findings.push([name, f]);
}

console.log('## task findings');
if (!findings.length) console.log('  none');
for (const [name, fs_] of findings) {
  console.log(`  ${name}:`);
  fs_.forEach(x => console.log(`    - ${x}`));
}
console.log();

const globalEnv = cfg.globalEnv || [];
const globalDeps = cfg.globalDependencies || [];
console.log('## globalEnv:', JSON.stringify(globalEnv));
console.log('## globalDependencies:', JSON.stringify(globalDeps));
if (!globalEnv.length) {
  console.log('  ! no globalEnv declared — env vars used in build will not bust the cache');
}
NODE
ok "wrote 04-turbo-lint.txt"

# task graph (works on both v1 and v2)
if have turbo; then
  run "05-build-graph.json" "turbo build graph (dry-run)" turbo run build --dry=json
elif have npx; then
  run "05-build-graph.json" "turbo build graph (via npx)" npx --no-install turbo run build --dry=json
else
  echo "turbo CLI not available" >"$OUT/05-build-graph.json"
  warn "turbo CLI missing — skipped graph dump"
fi

# ---------- 3. cache effectiveness (optional, slow) ------------------------

if [[ "${RUN_BUILD:-0}" == "1" ]]; then
  log "3. cache check (RUN_BUILD=1)"
  case "$PM" in
    pnpm) run "06-build-cold.txt" "cold build" pnpm turbo run build --force ;;
    yarn) run "06-build-cold.txt" "cold build" yarn turbo run build --force ;;
    npm)  run "06-build-cold.txt" "cold build" npx turbo run build --force ;;
    bun)  run "06-build-cold.txt" "cold build" bunx turbo run build --force ;;
  esac
  case "$PM" in
    pnpm) run "07-build-warm.txt" "warm build (should be fully cached)" pnpm turbo run build ;;
    yarn) run "07-build-warm.txt" "warm build (should be fully cached)" yarn turbo run build ;;
    npm)  run "07-build-warm.txt" "warm build (should be fully cached)" npx turbo run build ;;
    bun)  run "07-build-warm.txt" "warm build (should be fully cached)" bunx turbo run build ;;
  esac
else
  log "3. cache check skipped (set RUN_BUILD=1 to enable)"
fi

# ---------- 4. dependency hygiene ------------------------------------------

log "4. dependencies"

case "$PM" in
  pnpm)
    run "10-outdated.txt"   "pnpm outdated -r"  pnpm outdated -r
    run "11-audit.txt"      "pnpm audit"        pnpm audit --prod
    run "12-why-react.txt"  "pnpm why react"    pnpm why react -r
    ;;
  yarn)
    run "10-outdated.txt"   "yarn outdated"     yarn outdated
    run "11-audit.txt"      "yarn npm audit"    yarn npm audit --recursive
    run "12-why-react.txt"  "yarn why react"    yarn why react
    ;;
  npm)
    run "10-outdated.txt"   "npm outdated"      npm outdated --workspaces
    run "11-audit.txt"      "npm audit"         npm audit --workspaces
    run "12-why-react.txt"  "npm ls react"      npm ls react --workspaces
    ;;
  bun)
    run "10-outdated.txt"   "bun outdated"      bun outdated
    run "12-why-react.txt"  "bun pm ls react"   bun pm ls
    ;;
esac

# manypkg / sherif — check version consistency across workspaces
if have npx; then
  run "13-manypkg.txt" "manypkg check (version drift across workspaces)" \
    npx --yes @manypkg/cli@latest check
  run "14-sherif.txt"  "sherif (monorepo dependency consistency)" \
    npx --yes sherif@latest
fi

# ---------- 5. internal boundaries -----------------------------------------

log "5. internal package boundaries"

if have npx; then
  run "20-circular.txt" "madge — circular imports" \
    npx --yes madge --circular --extensions ts,tsx,js,jsx \
      $(ls -d apps packages 2>/dev/null)
fi

# Detect apps importing from each other (apps should be leaves).
{
  echo "# cross-app imports (apps importing from sibling apps — usually a smell)"
  if [[ -d apps ]]; then
    for app in apps/*/; do
      [[ -d "$app/src" || -d "$app" ]] || continue
      grep -RHn --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' \
        -E "from ['\"]\\.\\./\\.\\./apps/" "$app" 2>/dev/null
    done
  fi
  echo
  echo "# packages reaching into apps (definite smell)"
  if [[ -d packages ]]; then
    grep -RHn --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' \
      -E "from ['\"]\\.\\./\\.\\./apps/" packages/ 2>/dev/null
  fi
} >"$OUT/21-boundary-violations.txt"
ok "wrote 21-boundary-violations.txt"

# ---------- 6. React / TS health ------------------------------------------

log "6. typecheck & lint"

# typecheck via turbo if such a task exists, else fall back to tsc
if grep -qE '"typecheck"' turbo.json 2>/dev/null; then
  case "$PM" in
    pnpm) run "30-typecheck.txt" "turbo run typecheck" pnpm turbo run typecheck ;;
    yarn) run "30-typecheck.txt" "turbo run typecheck" yarn turbo run typecheck ;;
    npm)  run "30-typecheck.txt" "turbo run typecheck" npx turbo run typecheck ;;
    bun)  run "30-typecheck.txt" "turbo run typecheck" bunx turbo run typecheck ;;
  esac
else
  warn "no typecheck task in turbo.json — consider adding one"
  echo "no typecheck task defined in turbo.json" >"$OUT/30-typecheck.txt"
fi

if grep -qE '"lint"' turbo.json 2>/dev/null; then
  case "$PM" in
    pnpm) run "31-lint.txt" "turbo run lint" pnpm turbo run lint ;;
    yarn) run "31-lint.txt" "turbo run lint" yarn turbo run lint ;;
    npm)  run "31-lint.txt" "turbo run lint" npx turbo run lint ;;
    bun)  run "31-lint.txt" "turbo run lint" bunx turbo run lint ;;
  esac
fi

# ---------- 7. CI/CD ------------------------------------------------------

log "7. CI workflows"
{
  echo "# .github/workflows files"
  if [[ -d .github/workflows ]]; then
    ls -la .github/workflows
    echo
    for f in .github/workflows/*.yml .github/workflows/*.yaml; do
      [[ -f "$f" ]] || continue
      echo "--- $f ---"
      cat "$f"
      echo
    done
  else
    echo "(no .github/workflows directory)"
  fi
  echo
  echo "# heuristics"
  grep -RHn --include='*.yml' --include='*.yaml' -E 'turbo run|--filter|TURBO_TOKEN|frozen-lockfile' .github 2>/dev/null \
    || echo "no matches found"
} >"$OUT/40-ci.txt"
ok "wrote 40-ci.txt"

# ---------- 8. secrets scan -----------------------------------------------

log "8. secrets scan"
if have gitleaks; then
  run "50-gitleaks.txt" "gitleaks detect" gitleaks detect --no-banner --redact -v
elif have trufflehog; then
  run "50-trufflehog.txt" "trufflehog filesystem" trufflehog filesystem .
else
  warn "neither gitleaks nor trufflehog installed — skipping secrets scan"
  echo "install gitleaks (brew install gitleaks) or trufflehog to enable" >"$OUT/50-secrets.txt"
fi

# committed .env files (always a finding)
{
  echo "# committed env files (anything other than .env.example is a problem)"
  git ls-files 2>/dev/null | grep -E '(^|/)\.env' || echo "(none)"
} >"$OUT/51-env-files.txt"

# ---------- 9. summary ----------------------------------------------------

log "9. building summary"

SUMMARY="$OUT/00-SUMMARY.md"
{
  echo "# Turborepo Audit — $(basename "$REPO_PATH")"
  echo
  echo "_Generated $(date) by audit-turbo-monorepo.sh_"
  echo
  echo "- Repo: \`$REPO_PATH\`"
  echo "- Package manager: \`$PM\`"
  echo "- Turbo version: \`$(turbo --version 2>/dev/null || echo 'not on PATH')\`"
  echo "- Node version: \`$(node --version 2>/dev/null || echo 'n/a')\`"
  echo
  echo "## Files in this report"
  ls -1 "$OUT" | grep -v '^00-SUMMARY.md$' | sed 's/^/- /'
  echo
  echo "## Quick findings"
  echo
  echo "### turbo.json"
  sed -n '/## task findings/,/## globalEnv/p' "$OUT/04-turbo-lint.txt" | sed 's/^/    /'
  echo
  echo "### Boundary violations"
  if [[ -s "$OUT/21-boundary-violations.txt" ]] \
      && grep -qE '\.tsx?:' "$OUT/21-boundary-violations.txt"; then
    echo "Cross-app or package→app imports detected — see 21-boundary-violations.txt"
  else
    echo "None detected."
  fi
  echo
  echo "### React versions"
  if [[ -f "$OUT/12-why-react.txt" ]]; then
    grep -E '^\s*react@' "$OUT/12-why-react.txt" | sort -u | sed 's/^/    /' \
      || echo "    (see 12-why-react.txt)"
  fi
  echo
  echo "### Committed .env files"
  cat "$OUT/51-env-files.txt" | sed 's/^/    /'
  echo
  echo "## Next steps"
  echo
  echo "1. Re-run with \`RUN_BUILD=1\` to validate cache hit rate."
  echo "2. Open each numbered report file and triage findings into blocker / high / medium / nit."
  echo "3. Add missing \`outputs\` and \`env\` declarations to turbo.json first — highest leverage."
} >"$SUMMARY"

ok "wrote $SUMMARY"
log "done. report: $C_BOLD$OUT$C_RESET"
