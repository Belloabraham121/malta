#!/usr/bin/env bash
# Malta local check. Every phase gate runs this. Use --ci for 10,000 fuzz runs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTRACTS="$ROOT/contracts"
PROFILE="default"
[[ "${1:-}" == "--ci" ]] && PROFILE="ci"

step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
fail() { printf '\033[31mFAIL: %s\033[0m\n' "$1"; exit 1; }

step "Private files are not tracked"
cd "$ROOT"
if git ls-files --error-unmatch docs >/dev/null 2>&1; then fail "docs/ is tracked by git"; fi
git check-ignore -q docs/ || fail "docs/ is not git-ignored"
git check-ignore -q .env || fail ".env is not git-ignored"
if git ls-files | grep -E '(^|/)\.env($|\.)' | grep -v '\.env\.example$' >/dev/null; then fail ".env file is tracked"; fi

has_src() { find "$CONTRACTS/src" -name '*.sol' 2>/dev/null | grep -q .; }

step "Banned patterns in contracts/src"
if has_src; then
  BANNED='tx\.origin|block\.timestamp *%|blockhash\(|\.transfer\(|selfdestruct|delegatecall'
  if grep -rnE "$BANNED" "$CONTRACTS/src" --include='*.sol'; then fail "banned pattern found (see above)"; fi
fi
echo "ok"

cd "$CONTRACTS"
step "forge fmt --check"
forge fmt --check

step "forge build"
if has_src; then forge build --sizes; else forge build; fi

step "forge test (profile: $PROFILE)"
FOUNDRY_PROFILE="$PROFILE" forge test

step "solhint"
cd "$ROOT"
if has_src; then npx --no-install solhint --max-warnings 0 'contracts/src/**/*.sol' || fail "solhint (src)"; fi
npx --no-install solhint --config .solhint.test.json --max-warnings 0 'contracts/test/**/*.sol' 'contracts/script/**/*.sol' \
  || fail "solhint (test, script)"

step "slither"
cd "$CONTRACTS"
if has_src; then
  slither . --config-file slither.config.json || fail "slither found medium or high issues"
else
  echo "skipped: no contracts in src/ yet"
fi

step "aderyn"
if command -v aderyn >/dev/null; then
  if has_src; then
    aderyn . --src src --output "$ROOT/.malta/aderyn-report.md" >/dev/null
    if grep -qE '^# High Issues' "$ROOT/.malta/aderyn-report.md"; then fail "aderyn found high issues (.malta/aderyn-report.md)"; fi
    echo "ok (report: .malta/aderyn-report.md)"
  else
    echo "skipped: no contracts in src/ yet"
  fi
else
  echo "WARN: aderyn not installed; skipped"
fi

step "TypeScript: ABIs up to date"
cd "$ROOT"
if [[ -d packages/sdk/src/generated ]]; then
  # Slither rebuilds without test contracts; rebuild so the router artifacts exist.
  (cd "$CONTRACTS" && forge build >/dev/null)
  node scripts/gen-abis.mjs >/dev/null
  git diff --quiet -- packages/sdk/src/generated || fail "packages/sdk/src/generated is stale: commit the regenerated ABIs"
fi

step "TypeScript: typecheck"
npx --no-install tsc -p tsconfig.json || fail "tsc"

step "TypeScript: tests (fork tests too when --ci or MALTA_FORK_TESTS=1)"
if [[ "$PROFILE" == "ci" ]]; then export MALTA_FORK_TESTS=1 MALTA_LIVE_LLM=1; fi
npx --no-install vitest run || fail "vitest"

printf '\n\033[32mAll checks passed.\033[0m\n'
