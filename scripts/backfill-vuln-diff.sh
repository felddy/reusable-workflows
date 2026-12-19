#!/usr/bin/env bash
# Backfill container-digest and container-vulns sections onto existing
# GitHub releases, using the same rendering logic as
# container-vuln-diff.yml / record-release-digest. The renderers here
# mirror .github/actions/vuln-report and
# .github/actions/patch-release-section — a shell script cannot call
# composite actions, so keep them in sync.
#
# Required env: REPO (owner/name), IMAGE (image name without registry),
# FIRST_TAG (oldest release tag that has SBOM attestations — probe with
# `gh attestation download` before running). Optional: PLATFORM
# (default linux/amd64), BACKFILL_WORKDIR (out/ and cache/ location).
# Needs gh (authenticated, contents:write on REPO), crane, grype, jq.
#
# Dry-run by default: writes each release's would-be sections to
# out/<tag>.md. Pass --apply to PATCH the release bodies (ascending).
# Pass --only <tag> to restrict to a single release.
#
# BEFORE --apply: release-event workflows run from the workflow files at
# each release's TAG, and older tags often fired Build on release edits.
# Check `on.release.types` in build.yml at the oldest window tags and
# disable the target's Build workflow for the duration where needed
# (`gh workflow disable Build -R REPO`, re-enable after).
set -euo pipefail

REPO="${REPO:?set REPO (owner/name of the repository whose releases are patched)}"
IMAGE="${IMAGE:?set IMAGE (container image name without registry)}"
PLATFORM="${PLATFORM:-linux/amd64}"
FIRST_TAG="${FIRST_TAG:?set FIRST_TAG (oldest release tag with SBOM attestations)}"
PRED_SBOM="https://spdx.dev/Document/v2.3"

BASE="${BACKFILL_WORKDIR:-$(cd "$(dirname "$0")" && pwd)}"
OUT="${BASE}/out"
CACHE="${BASE}/cache"
mkdir -p "${OUT}" "${CACHE}"

APPLY=0
ONLY=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --only)
      ONLY="$2"
      shift
      ;;
    *)
      echo "unknown arg: $1" >&2
      exit 2
      ;;
  esac
  shift
done

DIG_START="<!-- container-digest:${IMAGE} -->"
DIG_END="<!-- /container-digest:${IMAGE} -->"
VULN_START="<!-- container-vulns:${IMAGE} -->"
VULN_END="<!-- /container-vulns:${IMAGE} -->"

# ---- renderers (verbatim from container-vuln-diff.yml) ----
summarize() {
  jq '[.matches[] | {
        id: .vulnerability.id,
        severity: (.vulnerability.severity // "Unknown"),
        url: (.vulnerability.dataSource // ""),
        pkg: .artifact.name}]
      | group_by(.id)
      | map({id: .[0].id,
             severity: .[0].severity,
             url: .[0].url,
             pkgs: ([.[].pkg] | unique)})' "$1"
}

render_list() {
  jq -r '
    def rank:
      {"Critical": 0, "High": 1, "Medium": 2,
       "Low": 3, "Negligible": 4}[.severity] // 5;
    def dot:
      {"Critical": "🔴", "High": "🟠", "Medium": "🟡",
       "Low": "🔵", "Negligible": "⚪"}[.severity] // "⚪";
    sort_by([rank, .id]) as $all
    | ($all[0:50][]
       | "- " + dot + " "
         + (if .url != "" then "[" + .id + "](" + .url + ")"
            else .id end)
         + " (" + .severity + ") — " + (.pkgs | join(", "))),
      (if ($all | length) > 50
       then "- …and " + (($all | length) - 50 | tostring) + " more"
       else empty end)' <<< "$1"
}

rollup() {
  jq -r '
    ["Critical", "High", "Medium",
     "Low", "Negligible", "Unknown"] as $order
    | group_by(.severity)
    | map({sev: .[0].severity, n: length})
    | sort_by(.sev as $s | ($order | index($s)) // 99)
    | map("\(.n) \(.sev)")
    | join(" · ")' <<< "$1"
}

# ---- helpers ----
digest_section() { # $1 digest
  printf '%s\n' \
    "${DIG_START}" \
    "**Container image** \`ghcr.io/${IMAGE}\`" \
    "" \
    '```text' \
    "ghcr.io/${IMAGE}@$1" \
    '```' \
    "" \
    "Verify: \`gh attestation verify oci://ghcr.io/${IMAGE}@$1 --repo ${REPO} --signer-repo felddy/reusable-workflows\`" \
    "${DIG_END}"
}

platform_digest() { # $1 index digest
  crane manifest "ghcr.io/${IMAGE}@$1" | jq -r --arg p "${PLATFORM}" '
    .manifests[]?
    | select(.platform.os != null and .platform.os != "unknown")
    | select((.platform.os + "/" + .platform.architecture
        + (if .platform.variant then "/" + .platform.variant else "" end)) == $p)
    | .digest' | head -n1
}

fetch_sbom() { # $1 tag, $2 index digest -> path to sbom, or fail
  local sbom="${CACHE}/sbom-$1.spdx.json" pd tmpdir
  if [[ -s "${sbom}" ]]; then
    echo "${sbom}"
    return 0
  fi
  pd=$(platform_digest "$2")
  [[ -n "${pd}" ]] || return 1
  tmpdir=$(mktemp -d)
  if ! (cd "${tmpdir}" && gh attestation download \
    "oci://ghcr.io/${IMAGE}@${pd}" --repo "${REPO}" \
    --predicate-type "${PRED_SBOM}" > /dev/null 2>&1); then
    rm -rf "${tmpdir}"
    return 1
  fi
  head -n1 "${tmpdir}/${pd}.jsonl" \
    | jq -r '.dsseEnvelope.payload // .payload' | base64 -d \
    | jq '.predicate' > "${sbom}"
  rm -rf "${tmpdir}"
  jq -e '.spdxVersion' "${sbom}" > /dev/null || {
    rm -f "${sbom}"
    return 1
  }
  echo "${sbom}"
}

scan() { # $1 tag, $2 sbom path -> path to grype json
  local out="${CACHE}/scan-$1.json"
  if [[ ! -s "${out}" ]]; then
    grype --only-fixed -o json "sbom:$2" > "${out}" 2> /dev/null
  fi
  echo "${out}"
}

# ---- enumerate releases ascending within the attested window ----
RELEASES=$(gh api --paginate "repos/${REPO}/releases?per_page=100" --jq '.[]' \
  | jq -s --arg first "${FIRST_TAG}" '
      map(select(.draft | not))
      | sort_by(.created_at)
      | (map(.tag_name) | index($first)) as $i
      | if $i == null then error("FIRST_TAG not found") else .[$i:] end
      | map({tag: .tag_name, id: .id, body: (.body // "")})')
COUNT=$(jq 'length' <<< "${RELEASES}")
echo "Releases in window: ${COUNT}"

declare -a TAGS DIGESTS HAS_DIGEST
for i in $(seq 0 $((COUNT - 1))); do
  TAGS[i]=$(jq -r ".[$i].tag" <<< "${RELEASES}")
  body=$(jq -r ".[$i].body" <<< "${RELEASES}")
  d=$(printf '%s' "${body}" | tr -d '\r' \
    | awk -v s="${DIG_START}" -v e="${DIG_END}" '$0==s{f=1;next} $0==e{f=0} f' \
    | grep -oE 'sha256:[0-9a-f]{64}' | head -n1 || true)
  if [[ -n "${d}" ]]; then
    HAS_DIGEST[i]=1
  else
    HAS_DIGEST[i]=0
    d=$(crane digest "ghcr.io/${IMAGE}:${TAGS[i]#v}")
  fi
  DIGESTS[i]="${d}"
  echo "  ${TAGS[i]}  ${d:0:19}…  marker=${HAS_DIGEST[i]}"
done

# ---- build sections and (optionally) apply ----
for i in $(seq 0 $((COUNT - 1))); do
  TAG="${TAGS[i]}"
  [[ -n "${ONLY}" && "${TAG}" != "${ONLY}" ]] && continue

  DIGEST_SEC=""
  if [[ "${HAS_DIGEST[i]}" -eq 0 ]]; then
    DIGEST_SEC=$(digest_section "${DIGESTS[i]}")
  fi

  VULN_SEC=""
  SUMMARY="anchor release (no baseline)"
  if [[ "${i}" -gt 0 ]]; then
    BASE_TAG="${TAGS[i-1]}"
    if cur_sbom=$(fetch_sbom "${TAG}" "${DIGESTS[i]}") \
      && old_sbom=$(fetch_sbom "${BASE_TAG}" "${DIGESTS[i-1]}"); then
      cur_scan=$(scan "${TAG}" "${cur_sbom}")
      old_scan=$(scan "${BASE_TAG}" "${old_sbom}")
      OLD_FINDINGS=$(summarize "${old_scan}")
      NEW_FINDINGS=$(summarize "${cur_scan}")
      REMEDIATED=$(jq -n \
        --argjson old "${OLD_FINDINGS}" --argjson new "${NEW_FINDINGS}" \
        '($new | map(.id)) as $ids
         | $old | map(select(.id as $i | $ids | index($i) | not))')
      INTRODUCED=$(jq -n \
        --argjson old "${OLD_FINDINGS}" --argjson new "${NEW_FINDINGS}" \
        '($old | map(.id)) as $ids
         | $new | map(select(.id as $i | $ids | index($i) | not))')
      R_COUNT=$(jq 'length' <<< "${REMEDIATED}")
      I_COUNT=$(jq 'length' <<< "${INTRODUCED}")
      VULN_SEC=$(
        printf '%s\n' "${VULN_START}" \
          "**Vulnerability changes** \`ghcr.io/${IMAGE}\` — compared with ${BASE_TAG} on \`${PLATFORM}\`, fixable findings only"
        if [[ "${R_COUNT}" -eq 0 && "${I_COUNT}" -eq 0 ]]; then
          printf '%s\n' "" "No change."
        fi
        if [[ "${R_COUNT}" -gt 0 ]]; then
          printf '%s\n' "" \
            "**🟢 Remediated (${R_COUNT})** — $(rollup "${REMEDIATED}")" ""
          render_list "${REMEDIATED}"
        fi
        if [[ "${I_COUNT}" -gt 0 ]]; then
          printf '%s\n' "" \
            "**⚠️ Introduced (${I_COUNT})** — $(rollup "${INTRODUCED}")" ""
          render_list "${INTRODUCED}"
        fi
        printf '%s\n' "${VULN_END}"
      )
      SUMMARY="vs ${BASE_TAG}: ${R_COUNT} remediated, ${I_COUNT} introduced"
    else
      SUMMARY="vs ${BASE_TAG}: SBOM attestation missing — vuln section skipped"
    fi
  fi

  {
    echo "### ${TAG} — ${SUMMARY}"
    echo
    if [[ -n "${DIGEST_SEC}" ]]; then
      echo "--- digest section (will be appended) ---"
      printf '%s\n\n' "${DIGEST_SEC}"
    else
      echo "--- digest section already present ---"
      echo
    fi
    if [[ -n "${VULN_SEC}" ]]; then
      echo "--- vulns section ---"
      printf '%s\n' "${VULN_SEC}"
    fi
  } > "${OUT}/${TAG}.md"
  echo "${TAG}: ${SUMMARY}"

  if [[ "${APPLY}" -eq 1 && (-n "${DIGEST_SEC}" || -n "${VULN_SEC}") ]]; then
    for attempt in 1 2 3; do
      RELEASE_JSON=$(gh api "repos/${REPO}/releases/tags/${TAG}")
      RELEASE_ID=$(jq -r '.id' <<< "${RELEASE_JSON}")
      BODY=$(jq -r '.body // ""' <<< "${RELEASE_JSON}")
      # Replace any previous vulns section; digest section is append-only.
      CLEANED=$(printf '%s\n' "${BODY}" \
        | awk -v s="${VULN_START}" -v e="${VULN_END}" '
            $0 == s {skip=1; next}
            $0 == e {skip=0; next}
            !skip {print}')
      NEW_BODY="${CLEANED}"
      [[ -n "${DIGEST_SEC}" ]] && NEW_BODY="${NEW_BODY}"$'\n\n'"${DIGEST_SEC}"
      [[ -n "${VULN_SEC}" ]] && NEW_BODY="${NEW_BODY}"$'\n\n'"${VULN_SEC}"
      gh api --method PATCH "repos/${REPO}/releases/${RELEASE_ID}" \
        -f body="${NEW_BODY}" > /dev/null
      sleep 2
      CURRENT=$(gh api "repos/${REPO}/releases/${RELEASE_ID}" --jq '.body // ""')
      WANT="${VULN_SEC:-${DIGEST_SEC}}"
      VERIFY_LINE=$(sed -n '2p' <<< "${WANT}")
      if grep -qF "${VERIFY_LINE}" <<< "${CURRENT}"; then
        echo "${TAG}: release notes updated"
        break
      fi
      echo "${TAG}: verify failed (attempt ${attempt}); retrying"
      [[ "${attempt}" -eq 3 ]] && {
        echo "${TAG}: FAILED to update" >&2
        exit 1
      }
    done
    sleep 5
  fi
done
echo "Done. Sections in ${OUT}/"
