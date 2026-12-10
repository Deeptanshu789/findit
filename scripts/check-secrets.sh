#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# FindIt Secret Scanner
# Scans staged files (--staged) or all tracked/untracked non-ignored files
# for forbidden credential filenames and secret patterns.
# ==============================================================================

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

MODE="all"
if [[ "${1:-}" == "--staged" ]]; then
  MODE="staged"
fi

if [[ "$MODE" == "staged" ]]; then
  mapfile -t FILES < <(git diff --cached --name-only --diff-filter=ACMR)
else
  mapfile -t FILES < <(git ls-files --cached --others --exclude-standard)
fi

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "check-secrets: no files to scan."
  exit 0
fi

FORBIDDEN_NAME_REGEX='(^|/)\.env(\.[^/]+)?$|(^|/)google-services\.json$|(^|/)GoogleService-Info\.plist$|service[-_]?account.*\.json$|serviceAccount.*\.json$|firebase-adminsdk.*\.json$|(^|/)credentials\.json$|client_secret.*\.json$|\.(pem|key|p12|pfx|jks|keystore)$|(^|/)(local|keystore|signing|secrets)\.properties$|(^|/)app_config\.json$|\.local\.json$'
ALLOWED_NAME_REGEX='(^|/)\.env\.(example|template)$'

SECRET_CONTENT_PATTERNS=(
  '-----BEGIN ([A-Z0-9 ]+ )?PRIVATE KEY-----'
  '"type"[[:space:]]*:[[:space:]]*"service_account"'
  '"private_key_id"[[:space:]]*:'
  'AIza[0-9A-Za-z_-]{35}'
  'AKIA[0-9A-Z]{16}'
  'gh[pousr]_[A-Za-z0-9]{20,}'
  'github_pat_[A-Za-z0-9_]{20,}'
  'sb_secret_[A-Za-z0-9_-]{20,}'
  'sbp_[A-Za-z0-9]{20,}'
  'SUPABASE_SERVICE_ROLE_KEY[[:space:]]*=[[:space:]]*["'\'']?[A-Za-z0-9._-]{20,}'
  'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
  'postgres(ql)?://[^:/[:space:]]+:[^@/[:space:]]{4,}@'
)

FAILED=0

for file in "${FILES[@]}"; do
  [[ -f "$file" ]] || continue

  # Skip the scanner script itself and template env examples for content checks
  if [[ "$file" == "scripts/check-secrets.sh" ]]; then
    continue
  fi

  if [[ "$file" =~ $FORBIDDEN_NAME_REGEX ]] && [[ ! "$file" =~ $ALLOWED_NAME_REGEX ]]; then
    echo "ERROR: Forbidden sensitive file detected: $file" >&2
    FAILED=1
  fi

  # Skip binary files during regex scanning
  if ! grep -Iq . "$file" 2>/dev/null; then
    continue
  fi

  if [[ "$file" =~ $ALLOWED_NAME_REGEX ]]; then
    continue
  fi

  for pattern in "${SECRET_CONTENT_PATTERNS[@]}"; do
    if grep -En "$pattern" "$file" >/dev/null 2>&1; then
      echo "ERROR: Potential secret matching pattern [$pattern] found in: $file" >&2
      grep -En "$pattern" "$file" >&2 || true
      FAILED=1
    fi
  done
done

if [[ "$FAILED" -ne 0 ]]; then
  echo "check-secrets: FAILED. Remove sensitive files or secrets before committing." >&2
  exit 1
fi

echo "check-secrets: OK (${#FILES[@]} file(s) scanned, no secrets detected)."
