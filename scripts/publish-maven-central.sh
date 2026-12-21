#!/usr/bin/env bash
# Uploads a staged Maven bundle to the Sonatype Central Portal Publisher API
# and waits for the deployment to finish. The publish job of
# .github/workflows/release-android.yml runs it (android/README.md#publishing);
# scripts/test_publish_maven_central.py exercises it against a local stub.
#
# Usage: publish-maven-central.sh BUNDLE_ZIP NAME
#
# Required environment:
#   CENTRAL_PORTAL_TOKEN_USER      the Central Portal user token username
#   CENTRAL_PORTAL_TOKEN_PASSWORD  its password
# Optional environment (the tests set them):
#   CENTRAL_PORTAL_API     API base, default
#                          https://central.sonatype.com/api/v1/publisher
#   CENTRAL_POLL_ATTEMPTS  status polls, default 80
#   CENTRAL_POLL_INTERVAL  seconds between polls, default 15
#
# The deployment id is printed as "Deployment id: ..." so the job log always
# carries it, and the timeout error repeats it: with publishingType=AUTOMATIC a
# deployment Central has accepted can finish publishing after the script stops,
# so a timeout is not a failed publish (android/README.md#publishing, "If a
# publish fails").
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: publish-maven-central.sh BUNDLE_ZIP NAME" >&2
  exit 2
fi
bundle="$1"
name="$2"
if [ ! -f "$bundle" ]; then
  echo "publish-maven-central: no such bundle: $bundle" >&2
  exit 2
fi

: "${CENTRAL_PORTAL_TOKEN_USER:?CENTRAL_PORTAL_TOKEN_USER is not set}"
: "${CENTRAL_PORTAL_TOKEN_PASSWORD:?CENTRAL_PORTAL_TOKEN_PASSWORD is not set}"

api="${CENTRAL_PORTAL_API:-https://central.sonatype.com/api/v1/publisher}"
attempts="${CENTRAL_POLL_ATTEMPTS:-80}"
interval="${CENTRAL_POLL_INTERVAL:-15}"

token="$(printf '%s:%s' "$CENTRAL_PORTAL_TOKEN_USER" "$CENTRAL_PORTAL_TOKEN_PASSWORD" | base64 | tr -d '\n')"

# publishingType=AUTOMATIC: Central publishes the deployment once its
# validation passes, without further interaction.
deployment_id="$(curl --fail-with-body --silent --show-error \
  --request POST \
  --header "Authorization: Bearer $token" \
  --form "bundle=@$bundle;type=application/octet-stream" \
  "$api/upload?name=$name&publishingType=AUTOMATIC")"
echo "Deployment id: $deployment_id"

# The status endpoint requires POST (it answers GET with 405), so the poll
# carries --request POST. Validation usually takes a few minutes; the default
# allows 20.
status=""
for _ in $(seq 1 "$attempts"); do
  status="$(curl --fail-with-body --silent --show-error \
    --request POST \
    --header "Authorization: Bearer $token" \
    "$api/status?id=$deployment_id")"
  state="$(printf '%s' "$status" | jq -r '.deploymentState')"
  case "$state" in
    PUBLISHED)
      echo "Published to Maven Central"
      exit 0
      ;;
    FAILED)
      echo "::error::The deployment $deployment_id failed: $status" >&2
      exit 1
      ;;
  esac
  sleep "$interval"
done
echo "::error::The deployment $deployment_id did not finish within the polling window (last status: $status). With publishingType=AUTOMATIC it may still publish: check it on the Central Portal before rerunning the workflow (android/README.md#publishing)." >&2
exit 1
