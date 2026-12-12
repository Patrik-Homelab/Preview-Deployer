#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREVIEW_CTL="${REPO_DIR}/bin/preview-ctl"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

pass() { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [[ "$expected" != "$actual" ]]; then
        fail "${msg}: expected='${expected}', actual='${actual}'"
    fi
}

assert_fails() {
    local msg="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "Expected failure (${msg}), but command succeeded: $*"
    fi
}

# Set up isolated test environment
mkdir -p "${TMP_ROOT}"/{apps,htpasswd,state,previews,nginx-previews,src-web,src-issx}
cp "${REPO_DIR}/examples/apps/web.conf" "${TMP_ROOT}/apps/web.conf"
cp "${REPO_DIR}/examples/apps/web.env.tmpl" "${TMP_ROOT}/apps/web.env.tmpl"
cp "${REPO_DIR}/examples/apps/issx.conf" "${TMP_ROOT}/apps/issx.conf"
cp "${REPO_DIR}/examples/apps/issx.env.tmpl" "${TMP_ROOT}/apps/issx.env.tmpl"
echo 'preview:$2y$05$dummyhash' > "${TMP_ROOT}/htpasswd/issx.htpasswd"
echo "console.log('ok')" > "${TMP_ROOT}/src-web/index.js"
echo "console.log('ok')" > "${TMP_ROOT}/src-issx/index.js"

cat > "${TMP_ROOT}/config.env" <<EOF
PREVIEW_DOMAIN="example.tld"
PORT_START=10000
PORT_END=10001
PREVIEW_TTL_DAYS=14
PNPM_STORE_DIR="${TMP_ROOT}/pnpm-store"
PREVIEWS_ROOT="${TMP_ROOT}/previews"
STATE_DIR="${TMP_ROOT}/state"
APPS_DIR="${TMP_ROOT}/apps"
HTPASSWD_DIR="${TMP_ROOT}/htpasswd"
NGINX_PREVIEWS_DIR="${TMP_ROOT}/nginx-previews"
PREVIEW_USER="$(id -un)"
RUNNER_HOME="${TMP_ROOT}"
EOF

export PREVIEW_CONFIG_FILE="${TMP_ROOT}/config.env"
export PREVIEW_TEST_MODE="1"
export NGINX_SITE_TMPL="${REPO_DIR}/nginx/preview-site.conf.tmpl"

if ! command -v rsync >/dev/null 2>&1; then
    mkdir -p "${TMP_ROOT}/mock-bin"
    cat > "${TMP_ROOT}/mock-bin/rsync" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
args=()
for a in "$@"; do
    case "$a" in
        --exclude) shift_next=1 ;;
        *)
            if [[ "${shift_next:-0}" == "1" ]]; then
                shift_next=0
            elif [[ "$a" != -* ]]; then
                args+=("$a")
            fi
            ;;
    esac
done
src="${args[-2]}"
dst="${args[-1]}"
mkdir -p "$dst"
cp -a "${src}." "$dst/"
MOCK
    chmod +x "${TMP_ROOT}/mock-bin/rsync"
    export PATH="${TMP_ROOT}/mock-bin:${PATH}"
fi

# 1. Input validation tests
assert_fails "path traversal app" "$PREVIEW_CTL" deploy "../evil" 1 "${TMP_ROOT}/src-web"
assert_fails "shell metachar app" "$PREVIEW_CTL" deploy "web;id" 1 "${TMP_ROOT}/src-web"
assert_fails "unknown app"        "$PREVIEW_CTL" deploy "unknown-app" 1 "${TMP_ROOT}/src-web"
assert_fails "non-numeric PR"     "$PREVIEW_CTL" deploy "web" "abc" "${TMP_ROOT}/src-web"
assert_fails "zero PR"            "$PREVIEW_CTL" deploy "web" "0" "${TMP_ROOT}/src-web"
assert_fails "missing source dir" "$PREVIEW_CTL" deploy "web" "1" "${TMP_ROOT}/does-not-exist"
pass "Input validation rejects unsafe app names, PR IDs, and missing paths"

# 2. Deploy first PR -> port 10000
out1="$("$PREVIEW_CTL" deploy web 14 "${TMP_ROOT}/src-web")"
echo "$out1" | grep -q "PREVIEW_URL=https://preview-web-pr-14.example.tld" || fail "Unexpected URL in output: $out1"
echo "$out1" | grep -q "PREVIEW_PORT=10000" || fail "Expected port 10000: $out1"

env_file="${TMP_ROOT}/previews/web-pr-14/.env"
[[ -f "$env_file" ]] || fail "Missing rendered .env at $env_file"
assert_eq "600" "$(stat -c '%a' "$env_file")" ".env permissions"
if grep -q '{{' "$env_file"; then
    fail "Unresolved template placeholders in $env_file"
fi
grep -q "ORIGIN=https://preview-web-pr-14.example.tld" "$env_file" || fail "Missing ORIGIN in .env"
grep -q "PORT=10000" "$env_file" || fail "Missing PORT in .env"
pass "First deploy renders .env (0600), allocates port 10000, and sets preview-web-pr-14.example.tld"

# 3. Redeploy same PR reuses port 10000 & existing credentials
pass_before="$(grep '^DATABASE_PASSWORD=' "$env_file")"
out1_redeploy="$("$PREVIEW_CTL" deploy web 14 "${TMP_ROOT}/src-web")"
echo "$out1_redeploy" | grep -q "PREVIEW_PORT=10000" || fail "Redeploy did not reuse port 10000"
pass_after="$(grep '^DATABASE_PASSWORD=' "$env_file")"
assert_eq "$pass_before" "$pass_after" "DB password preserved on redeploy"
pass "Redeploy reuses port 10000 and preserves DB credentials"

# 4. Deploy second app with Basic Auth -> port 10001
out2="$("$PREVIEW_CTL" deploy issx 42 "${TMP_ROOT}/src-issx")"
echo "$out2" | grep -q "PREVIEW_URL=https://preview-issx-pr-42.example.tld" || fail "Unexpected URL for issx: $out2"
echo "$out2" | grep -q "PREVIEW_PORT=10001" || fail "Expected port 10001: $out2"

nginx_issx="${TMP_ROOT}/nginx-previews/issx-pr-42.conf"
grep -q "auth_basic \"Preview (issx)\";" "$nginx_issx" || fail "Missing Basic Auth in issx nginx conf"
grep -q "proxy_pass http://127.0.0.1:10001;" "$nginx_issx" || fail "Missing proxy_pass in issx nginx conf"
pass "Second deploy allocates port 10001 and enables Basic Auth in Nginx snippet"

# 5. Port exhaustion check
assert_fails "port range exhausted" "$PREVIEW_CTL" deploy web 99 "${TMP_ROOT}/src-web"
pass "Port allocator fails cleanly when range is exhausted"

# 6. List & Status
list_out="$("$PREVIEW_CTL" list)"
echo "$list_out" | grep -q "web-pr-14" || fail "list missing web-pr-14"
"$PREVIEW_CTL" status issx 42 | jq -e '.port == 10001' >/dev/null || fail "status missing port 10001"
pass "list and status report active deployments accurately"

# 7. Destroy releases port and allows new deployment
"$PREVIEW_CTL" destroy web 14 >/dev/null
[[ ! -d "${TMP_ROOT}/previews/web-pr-14" ]] || fail "Preview directory not removed on destroy"
[[ ! -f "${TMP_ROOT}/nginx-previews/web-pr-14.conf" ]] || fail "Nginx snippet not removed on destroy"

out3="$("$PREVIEW_CTL" deploy web 99 "${TMP_ROOT}/src-web")"
echo "$out3" | grep -q "PREVIEW_PORT=10000" || fail "Freed port 10000 was not reused: $out3"
pass "destroy cleans up files/nginx and releases port 10000"

# 8. Reaper destroys only stale deployments
old_ts=$(( $(date -u +%s) - 20 * 86400 ))
tmp_dep="$(mktemp)"
jq --argjson ts "$old_ts" '.["issx-pr-42"].updated_at = $ts' "${TMP_ROOT}/state/deployments.json" > "$tmp_dep"
mv "$tmp_dep" "${TMP_ROOT}/state/deployments.json"

"$PREVIEW_CTL" reap 14 >/dev/null
[[ ! -d "${TMP_ROOT}/previews/issx-pr-42" ]] || fail "Stale deployment issx-pr-42 was not reaped"
[[ -d "${TMP_ROOT}/previews/web-pr-99" ]] || fail "Fresh deployment web-pr-99 was wrongly reaped"
pass "reap destroys stale previews while preserving fresh ones"

# 9. Env validation & protected keys
assert_fails "invalid env key starting with digit" "$PREVIEW_CTL" env set web 99 123BAD val
assert_fails "invalid env key with dash"           "$PREVIEW_CTL" env set web 99 BAD-KEY val
assert_fails "protected key PORT"                  "$PREVIEW_CTL" env set web 99 PORT 9999
assert_fails "protected key DATABASE_URL"          "$PREVIEW_CTL" env set web 99 DATABASE_URL mysql://evil
assert_fails "newline in env value"                "$PREVIEW_CTL" env set web 99 GOOGLE_AI_STUDIO_TOKEN $'line1\nEVIL=1'
pass "env set rejects invalid key names, protected keys, and multiline values"

# 10. Pre-deploy PR env overrides (stdin + inline + special chars + in-place template override)
printf '%s' 'AIzaSy-test_token:123' | "$PREVIEW_CTL" env set web 55 GOOGLE_AI_STUDIO_TOKEN >/dev/null
"$PREVIEW_CTL" env set web 55 GEMINI_API_KEY=real-gemini-key >/dev/null
"$PREVIEW_CTL" env set web 55 SPECIAL_SECRET 'hello $world & friends' >/dev/null
"$PREVIEW_CTL" env set web 55 QUOTE_VAL "it's ok" >/dev/null

override_55="${TMP_ROOT}/state/web-pr-55.env.override"
[[ -f "$override_55" ]] || fail "Missing override file $override_55"
assert_eq "600" "$(stat -c '%a' "$override_55")" "override file permissions"

# List masks by default and reveals with --reveal
list_masked="$("$PREVIEW_CTL" env list web 55)"
echo "$list_masked" | grep -q '^GOOGLE_AI_STUDIO_TOKEN=\*\*\*\*\*\*\*\*$' || fail "env list did not mask value: $list_masked"
list_revealed="$("$PREVIEW_CTL" env list web 55 --reveal)"
echo "$list_revealed" | grep -q '^GOOGLE_AI_STUDIO_TOKEN=AIzaSy-test_token:123$' || fail "env list --reveal missing value: $list_revealed"

# Deploy PR 55 (port 10001) and verify merged .env
"$PREVIEW_CTL" deploy web 55 "${TMP_ROOT}/src-web" >/dev/null
env_55="${TMP_ROOT}/previews/web-pr-55/.env"
assert_eq "600" "$(stat -c '%a' "$env_55")" "merged .env permissions"
grep -q '^GOOGLE_AI_STUDIO_TOKEN=AIzaSy-test_token:123$' "$env_55" || fail "Missing GOOGLE_AI_STUDIO_TOKEN in $env_55"
grep -q '^GEMINI_API_KEY=real-gemini-key$' "$env_55" || fail "GEMINI_API_KEY was not overridden in $env_55"
assert_eq "1" "$(grep -c '^GEMINI_API_KEY=' "$env_55")" "GEMINI_API_KEY must not be duplicated"
grep -q "^SPECIAL_SECRET='hello \$world & friends'$" "$env_55" || fail "SPECIAL_SECRET not safely single-quoted in $env_55"
grep -q '^QUOTE_VAL="it'\''s ok"$' "$env_55" || fail "QUOTE_VAL not safely double-quoted in $env_55"
pass "Pre-deploy PR env overrides merge in-place without duplicates and quote safely"

# 11. Redeploy with --fresh preserves PR overrides; post-deploy set/unset/clear live-updates .env
"$PREVIEW_CTL" deploy web 55 "${TMP_ROOT}/src-web" --fresh >/dev/null
grep -q '^GOOGLE_AI_STUDIO_TOKEN=AIzaSy-test_token:123$' "$env_55" || fail "PR override lost after --fresh deploy"

"$PREVIEW_CTL" env set web 55 GOOGLE_AI_STUDIO_TOKEN=rotated-token >/dev/null
grep -q '^GOOGLE_AI_STUDIO_TOKEN=rotated-token$' "$env_55" || fail "Post-deploy env set did not update .env"
assert_eq "600" "$(stat -c '%a' "$env_55")" ".env permissions after live update"

"$PREVIEW_CTL" env unset web 55 GEMINI_API_KEY >/dev/null
grep -q '^GEMINI_API_KEY=disabled-in-preview$' "$env_55" || fail "env unset did not restore template default"

"$PREVIEW_CTL" env clear web 55 >/dev/null
[[ ! -f "$override_55" ]] || fail "env clear did not remove override file"
if grep -q '^GOOGLE_AI_STUDIO_TOKEN=' "$env_55"; then
    fail "env clear did not remove GOOGLE_AI_STUDIO_TOKEN from .env"
fi
pass "Post-deploy env set/unset/clear live-update .env and --fresh preserves overrides"

# 12. App-wide set-app / unset-app / list-app reload active previews and respect PR overrides
"$PREVIEW_CTL" env set web 55 SHARED_AI_MODEL=pr55-override >/dev/null
"$PREVIEW_CTL" env set-app web SHARED_AI_MODEL=gemini-2.5-flash >/dev/null
assert_eq "640" "$(stat -c '%a' "${TMP_ROOT}/apps/web.env.tmpl")" "app template permissions after set-app"

env_99="${TMP_ROOT}/previews/web-pr-99/.env"
grep -q '^SHARED_AI_MODEL=gemini-2.5-flash$' "$env_99" || fail "set-app did not reload active preview web-pr-99"
grep -q '^SHARED_AI_MODEL=pr55-override$' "$env_55" || fail "set-app clobbered PR-specific override on web-pr-55"

"$PREVIEW_CTL" env list-app web | grep -q '^SHARED_AI_MODEL=\*\*\*\*\*\*\*\*$' || fail "list-app did not mask value"
"$PREVIEW_CTL" env list-app web --reveal | grep -q '^SHARED_AI_MODEL=gemini-2.5-flash$' || fail "list-app --reveal missing value"

"$PREVIEW_CTL" env unset-app web SHARED_AI_MODEL >/dev/null
if grep -q '^SHARED_AI_MODEL=' "$env_99"; then
    fail "unset-app did not remove SHARED_AI_MODEL from web-pr-99"
fi
grep -q '^SHARED_AI_MODEL=pr55-override$' "$env_55" || fail "unset-app removed PR override on web-pr-55"
pass "set-app/unset-app/list-app update template, reload active previews, and preserve PR overrides"

# 13. Destroy cleans up PR env override file
"$PREVIEW_CTL" destroy web 55 >/dev/null
[[ ! -f "$override_55" ]] || fail "destroy did not remove PR override file $override_55"
pass "destroy removes PR env override file"

# 14. Per-app Nginx extra locations (<app>.nginx.tmpl)
cp "${REPO_DIR}/examples/apps/nowplaying.conf" "${TMP_ROOT}/apps/nowplaying.conf"
cp "${REPO_DIR}/examples/apps/nowplaying.env.tmpl" "${TMP_ROOT}/apps/nowplaying.env.tmpl"
cp "${REPO_DIR}/examples/apps/nowplaying.nginx.tmpl" "${TMP_ROOT}/apps/nowplaying.nginx.tmpl"
mkdir -p "${TMP_ROOT}/src-nowplaying"
echo "console.log('ok')" > "${TMP_ROOT}/src-nowplaying/index.js"

"$PREVIEW_CTL" deploy nowplaying 2 "${TMP_ROOT}/src-nowplaying" >/dev/null
nginx_np="${TMP_ROOT}/nginx-previews/nowplaying-pr-2.conf"
grep -Fq 'location ~ ^/api/widget/.+/now-playing$' "$nginx_np" || fail "Missing custom SSE location in $nginx_np"
grep -q 'proxy_pass http://127.0.0.1:10001;' "$nginx_np" || fail "PORT not substituted in custom location in $nginx_np"
grep -q 'proxy_buffering off;' "$nginx_np" || fail "Missing proxy_buffering off in $nginx_np"
if grep -q '{{' "$nginx_np"; then
    fail "Unresolved template placeholders in $nginx_np"
fi
if grep -q '{{' "${TMP_ROOT}/nginx-previews/web-pr-99.conf"; then
    fail "Unresolved template placeholders in web-pr-99.conf"
fi
pass "Per-app <app>.nginx.tmpl injects custom locations and substitutes placeholders"

echo ""
echo "All preview-ctl tests passed!"
