#!/usr/bin/env bash
#
# omd-pipeline-webhook.sh
# =======================
# Trigger the OMD Labs image publish (ConSol-Monitoring/omd-labs-systemd-vm-forge)
# from the OMD build/release pipeline, after a package has been published to
# labs.consol.de. It posts a GitHub `repository_dispatch` event that the image
# repo's publish workflow (.github/workflows/publish.yml) listens for.
#
# This script is the CALLER side. It authenticates with an org-owned GitHub App
# installed ONLY on the image repo (NOT a personal token): it mints a short-lived
# app JWT, then a 1-hour installation token, and posts the event with that token.
#
# --------------------------------------------------------------------------
# WEBHOOK PARAMETERS (what publish.yml consumes)
# --------------------------------------------------------------------------
#   Endpoint   : POST https://api.github.com/repos/<owner>/<repo>/dispatches
#   Auth       : Authorization: Bearer <installation token>
#   Body       : { "event_type": "omd-published",
#                  "client_payload": { "omd_version": "<value>" } }
#
#   event_type  : fixed "omd-published" — must match publish.yml's
#                 `on: repository_dispatch: types:` (a dispatch to a repo with
#                 no listener on the DEFAULT branch is dropped).
#
#   omd_version : the EXACT OMD package version that was just published. It
#                 selects the package installed in the image
#                 (omd-<version>-labs-edition) and names the image tag.
#
#     value            repository  image tags written
#     ---------------  ----------  ------------------------------------------
#     5.81.20261126    testing     :5.81.20261126 (write-once), :testing,
#                                  and its aliases :nightly and :latest
#     5.80             stable      :5.80 and :stable
#
#     Only these two shapes are accepted: X.YY and X.YY.YYYYMMDD (digits and
#     dots, a real calendar date). Channel words (master, latest, nightly,
#     testing, stable) and a leading v are rejected: the version string the
#     build pipeline already knows is the contract. The image is built from
#     the commit at the head of the master branch when the run starts.
#
#   os          : optional, rocky or debian. Empty builds both distributions;
#                 otherwise only the named one is built and its tags change.
#                 Body then: "client_payload": { "omd_version": "<value>",
#                                                "os": "<rocky|debian>" }
#
#   HTTP 204   : the event was ACCEPTED. This is NOT a build-success signal —
#                the actual build/publish result shows up in the Actions run
#                (https://github.com/<owner>/<repo>/actions).
#
# --------------------------------------------------------------------------
# CREDENTIALS (org-owned GitHub App — never a personal token)
# --------------------------------------------------------------------------
#   App ID  : env OMD_WEBHOOK_APP_ID  or  --app-id <id>
#   App PEM : env OMD_WEBHOOK_APP_PEM or  --pem <file-or-inline>
#             (a path to the private-key .pem, or the PEM contents inline)
#   (opt.)  installation id: env OMD_WEBHOOK_INSTALLATION_ID or
#             --installation-id <id> — auto-discovered if omitted.
#
# --------------------------------------------------------------------------
# USAGE
# --------------------------------------------------------------------------
#   # publish the testing build that was just produced, both distributions:
#   OMD_WEBHOOK_APP_ID=5772253 OMD_WEBHOOK_APP_PEM=/path/key.pem \
#     ./omd-pipeline-webhook.sh --omd-version 5.81.20261126
#
#   # only the rocky image:
#   ./omd-pipeline-webhook.sh --app-id 5772253 --pem /path/key.pem \
#     --omd-version 5.81.20261126 --os rocky
#
#   # publish a stable release:
#   ./omd-pipeline-webhook.sh --app-id 5772253 --pem /path/key.pem \
#     --omd-version 5.80
#
#   # verify credentials without posting (mints JWT + token, stops):
#   ./omd-pipeline-webhook.sh --app-id 5772253 --pem /path/key.pem --check
#
#   # show what would be sent, without any API calls:
#   ./omd-pipeline-webhook.sh --app-id 5772253 --pem /path/key.pem \
#     --omd-version 5.80 --dry-run
#
# Requires: bash, curl, openssl, python3
#
set -euo pipefail

# ---------- configuration (overridable) -----------------------------------
REPO="${OMD_WEBHOOK_REPO:-ConSol-Monitoring/omd-labs-systemd-vm-forge}"
API="${OMD_WEBHOOK_API:-https://api.github.com}"
EVENT_TYPE="${OMD_WEBHOOK_EVENT:-omd-published}"
APP_ID="${OMD_WEBHOOK_APP_ID:-}"
APP_PEM="${OMD_WEBHOOK_APP_PEM:-}"
INSTALL_ID="${OMD_WEBHOOK_INSTALLATION_ID:-}"
OMD_VERSION="${OMD_WEBHOOK_OMD_VERSION:-}"
OMD_OS="${OMD_WEBHOOK_OS:-}"

CHECK=0
DRY_RUN=0
TMP_FILES=()
cleanup() { rm -f "${TMP_FILES[@]}" 2>/dev/null || true; }
trap cleanup EXIT

usage() {
  cat <<'EOF'
omd-pipeline-webhook.sh — trigger the OMD Labs image publish from the OMD build
pipeline by posting a GitHub repository_dispatch event.

Usage:
  ./omd-pipeline-webhook.sh --omd-version <value> [options]

Credentials (org-owned GitHub App, NOT a personal token):
  --app-id <id>            GitHub App ID            (or env OMD_WEBHOOK_APP_ID)
  --pem <file|inline>      App private key          (or env OMD_WEBHOOK_APP_PEM)
  --installation-id <id>   (optional; auto-discovered if omitted)

Options:
  --omd-version <value>    exact package version: X.YY (stable) or X.YY.YYYYMMDD
                           (testing)   (or env OMD_WEBHOOK_OMD_VERSION)
  --os <rocky|debian>      build only this distribution (default: both)
                           (or env OMD_WEBHOOK_OS)
  --repo <owner/name>      target repo (default ConSol-Monitoring/omd-labs-systemd-vm-forge)
  --event-type <type>      (default omd-published)
  --check                  verify credentials (JWT + installation + token) and stop
  --dry-run                print the plan + payload, no API calls
  -h, --help               this help

omd_version (full table in the file header):
  X.YY.YYYYMMDD (e.g. 5.81.20261126) -> :<version>, :testing, :nightly, :latest
  X.YY          (e.g. 5.80)          -> :<version>, :stable

Requires: bash, curl, openssl, python3
EOF
}

# ---------- argument parsing ----------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --app-id)            APP_ID="$2"; shift 2;;
    --pem)               APP_PEM="$2"; shift 2;;
    --omd-version)       OMD_VERSION="$2"; shift 2;;
    --os)                OMD_OS="$2"; shift 2;;
    --installation-id)   INSTALL_ID="$2"; shift 2;;
    --repo)              REPO="$2"; shift 2;;
    --event-type)        EVENT_TYPE="$2"; shift 2;;
    --check)             CHECK=1; shift;;
    --dry-run)           DRY_RUN=1; shift;;
    -h|--help)           usage; exit 0;;
    *) echo "Unknown argument: $1" >&2; usage; exit 2;;
  esac
done

[ -n "$APP_ID" ]  || { echo "ERROR: APP ID missing (env OMD_WEBHOOK_APP_ID or --app-id)" >&2; exit 2; }
[ -n "$APP_PEM" ] || { echo "ERROR: App PEM missing (env OMD_WEBHOOK_APP_PEM or --pem)" >&2; exit 2; }

# ---------- resolve the PEM (file path or inline) -------------------------
if [ -f "$APP_PEM" ]; then
  PEM_FILE="$APP_PEM"
  [ -r "$PEM_FILE" ] || { echo "ERROR: cannot read PEM file '$PEM_FILE'" >&2; exit 2; }
else
  PEM_FILE="$(mktemp)"; TMP_FILES+=("$PEM_FILE")
  printf '%s\n' "$APP_PEM" > "$PEM_FILE"
fi
# sanity: must be a private key
grep -q 'PRIVATE KEY' "$PEM_FILE" || { echo "ERROR: '$APP_PEM' does not look like a private-key PEM" >&2; exit 2; }

# ---------- validate omd_version and os ------------------------------------
# --check is a pure credentials path and needs neither.
if [ "$CHECK" = 0 ]; then
  [ -n "$OMD_VERSION" ] || { echo "ERROR: OMD_VERSION missing (env OMD_WEBHOOK_OMD_VERSION or --omd-version). Expected the exact package version: X.YY or X.YY.YYYYMMDD (not required with --check)" >&2; exit 2; }
  if [[ ! "$OMD_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]{8})?$ ]]; then
    echo "ERROR: omd_version '$OMD_VERSION' is invalid: send the exact package version, X.YY (stable) or X.YY.YYYYMMDD (testing); channel words and a leading v are not accepted." >&2
    exit 2
  fi
  case "$OMD_OS" in
    ''|rocky|debian) ;;
    *) echo "ERROR: os '$OMD_OS' is invalid: expected rocky, debian or empty (both)." >&2; exit 2;;
  esac
fi

PAYLOAD="{\"event_type\":\"$EVENT_TYPE\",\"client_payload\":{\"omd_version\":\"$OMD_VERSION\"${OMD_OS:+,\"os\":\"$OMD_OS\"}}}"

# ---------- dry-run: print the plan, make no API calls ---------------------
# (--check is handled after the credential steps below; when both flags are
# given, --check wins: it makes the real API calls that --dry-run avoids.)
if [ "$DRY_RUN" = 1 ] && [ "$CHECK" = 0 ]; then
  echo "DRY RUN — no API calls."
  echo "  repo         : $REPO"
  echo "  endpoint     : POST $API/repos/$REPO/dispatches"
  echo "  event_type   : $EVENT_TYPE"
  echo "  omd_version  : $OMD_VERSION"
  echo "  os           : ${OMD_OS:-<both>}"
  echo "  app id       : $APP_ID"
  echo "  installation : ${INSTALL_ID:-<auto-discover>}"
  echo "  payload      : $PAYLOAD"
  exit 0
fi

# ---------- helpers -------------------------------------------------------
b64url() { base64 | tr -d '\n' | tr '+/' '-_' | tr -d '='; }
json_field() { python3 -c "import sys,json;print(json.load(sys.stdin)['$1'])"; }

# ---------- 1) mint the app JWT (RS256, ~5 min) ---------------------------
NOW="$(date +%s)"
HDR=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
PAY=$(printf '{"iss":%s,"iat":%s,"exp":%s,"aud":"github"}' "$APP_ID" "$NOW" "$((NOW+300))" | b64url)
SIG=$(printf '%s.%s' "$HDR" "$PAY" | openssl dgst -sha256 -sign "$PEM_FILE" -binary | b64url)
JWT="${HDR}.${PAY}.${SIG}"
echo "JWT minted (app id $APP_ID, ~300 s lifetime)."

# ---------- 2) installation id (given or discovered) ----------------------
if [ -z "$INSTALL_ID" ]; then
  # discovery via the repo endpoint (GET /app/installations is unreliable for
  # a fresh install — it returned an empty list for a live installation).
  local_inst_file="$(mktemp)"; TMP_FILES+=("$local_inst_file")
  HTTP_CODE="$(curl -s -o "$local_inst_file" -w '%{http_code}' \
    -H "Authorization: Bearer $JWT" -H "Accept: application/vnd.github+json" \
    "$API/repos/$REPO/installation")"
  [ "$HTTP_CODE" = 200 ] || { echo "ERROR: could not discover installation for $REPO (HTTP $HTTP_CODE):" >&2; cat "$local_inst_file" >&2; echo >&2; exit 1; }
  INSTALL_ID="$(json_field id < "$local_inst_file")"
  echo "Discovered installation id $INSTALL_ID for $REPO."
fi

# ---------- 3) mint a 1-hour installation token ---------------------------
TOKEN="$(curl -s -X POST -H "Authorization: Bearer $JWT" -H "Accept: application/vnd.github+json" \
    "$API/app/installations/$INSTALL_ID/access_tokens" | json_field token)"
[ -n "$TOKEN" ] || { echo "ERROR: could not mint an installation access token" >&2; exit 1; }
echo "Installation token minted (~1 h)."

if [ "$CHECK" = 1 ]; then
  echo "CHECK OK — credentials valid, installation found, token minted. Nothing was dispatched."
  exit 0
fi

# ---------- 4) post the repository_dispatch -------------------------------
RESP_FILE="$(mktemp)"; TMP_FILES+=("$RESP_FILE")
HTTP_CODE="$(curl -s -o "$RESP_FILE" -w '%{http_code}' -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "Content-Type: application/json" \
  "$API/repos/$REPO/dispatches" \
  -d "$PAYLOAD")"

case "$HTTP_CODE" in
  204)
    echo "SUCCESS (HTTP 204): dispatch accepted for omd_version='$OMD_VERSION'."
    echo "  The build/publish runs in GitHub Actions (HTTP 204 is NOT a build-success signal):"
    echo "    https://github.com/$REPO/actions"
    ;;
  404)
    echo "ERROR (HTTP 404): the app/installation likely lacks access on $REPO, or no workflow on the DEFAULT branch listens for event_type '$EVENT_TYPE'." >&2
    cat "$RESP_FILE" >&2; echo >&2; exit 1;;
  403)
    echo "ERROR (HTTP 403): the installation token lacks the permission required to dispatch to $REPO (the app needs Contents: write)." >&2
    cat "$RESP_FILE" >&2; echo >&2; exit 1;;
  422)
    echo "ERROR (HTTP 422): validation failed (bad event_type/client_payload, or the endpoint was spammed)." >&2
    cat "$RESP_FILE" >&2; echo >&2; exit 1;;
  *)
    echo "ERROR (HTTP $HTTP_CODE): unexpected response." >&2
    cat "$RESP_FILE" >&2; echo >&2; exit 1;;
esac
