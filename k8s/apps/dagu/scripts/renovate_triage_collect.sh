#!/usr/bin/env bash
# Collect open Renovate PRs from the allowlisted repositories as small Dagu metadata objects.
set -euo pipefail

REGISTRY="${RENOVATE_TRIAGE_REGISTRY:-/dagu/dags/renovate-triage-repositories.json}"
TARGET_REPO="${RENOVATE_TRIAGE_REPO:-}"
TARGET_PR="${TARGET_PR:-}"
[[ "$TARGET_PR" != 0 ]] || TARGET_PR=""
# Preserve the original single-PR invocation while requiring an explicit repo for HaC/PaC.
if [[ -n "$TARGET_PR" && -z "$TARGET_REPO" ]]; then
  TARGET_REPO="minchingtonak/k3s-homelab"
fi
FORCE="${FORCE:-false}"
MAX_PRS="${MAX_PRS:-100}"
# Bump when docs/renovate-triage*.md, the deterministic floor, or cache semantics change.
POLICY_VERSION=3
NON_MERGE_CACHE_TTL="${NON_MERGE_CACHE_TTL:-604800}"
WORK="${DAG_RUN_WORK_DIR:-$PWD}"
ARTIFACTS="${DAG_RUN_ARTIFACTS_DIR:-${WORK}/artifacts}"

mkdir -p "$WORK" "$ARTIFACTS"

fail() {
  printf 'renovate-triage collect: %s\n' "$*" >&2
  exit 1
}

[[ -n "${GH_TOKEN:-}" && "$GH_TOKEN" != FIXME* ]] || fail 'GH_TOKEN is missing or still a placeholder'
[[ "$MAX_PRS" =~ ^[0-9]+$ ]] || fail 'MAX_PRS must be an integer'
((MAX_PRS >= 1)) || fail 'MAX_PRS must be at least 1'
[[ "$NON_MERGE_CACHE_TTL" =~ ^[0-9]+$ ]] || fail 'NON_MERGE_CACHE_TTL must be an integer'
if [[ -n "$TARGET_PR" ]]; then
  [[ "$TARGET_PR" =~ ^[0-9]+$ ]] || fail 'TARGET_PR must be a PR number'
fi
jq -e '
  (.repositories | type == "array" and length > 0) and
  ([.repositories[].repo] | unique | length) == (.repositories | length) and
  all(.repositories[];
    (.repo | type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) and
    (.base | type == "string" and test("^[A-Za-z0-9_.-]+$")) and
    (.profile == "k3s" or .profile == "hac" or .profile == "pac") and
    (.service_account == "renovate-triage" or .service_account == "renovate-triage-repo-only")
  )
' "$REGISTRY" >/dev/null || fail 'repository registry is invalid'

if [[ -n "$TARGET_REPO" ]]; then
  jq -c --arg repo "$TARGET_REPO" '[.repositories[] | select(.repo == $repo)]' "$REGISTRY" >"$WORK/repositories.json"
  [[ "$(jq -r 'length' "$WORK/repositories.json")" == 1 ]] || fail "repository is not allowlisted: ${TARGET_REPO}"
else
  jq -c '.repositories' "$REGISTRY" >"$WORK/repositories.json"
fi

api() {
  local path="$1"
  curl --fail --silent --show-error --retry 3 --retry-all-errors \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com${path}"
}

actor="$(api /user | jq -er '.login')" || fail 'could not identify the GitHub token owner'

: >"$WORK/inventory.ndjson"
: >"$WORK/queue.ndjson"
: >"$WORK/cached.ndjson"
matched_target=false

while IFS= read -r repository; do
  repo="$(jq -r '.repo' <<<"$repository")"
  profile="$(jq -r '.profile' <<<"$repository")"
  repo_slug="${repo//\//-}"
  api "/repos/${repo}/pulls?state=open&sort=created&direction=asc&per_page=100" >"$WORK/open-${repo_slug}.json"
  jq -e 'type == "array"' "$WORK/open-${repo_slug}.json" >/dev/null || fail "open PR response was not an array for ${repo}"

  while IFS= read -r pr; do
    number="$(jq -r '.number' <<<"$pr")"
    jq -cn --arg repo "$repo" --argjson pr "$pr" '{repo: $repo, number: $pr.number}' >>"$WORK/inventory.ndjson"
    if [[ -n "$TARGET_PR" && "$number" != "$TARGET_PR" ]]; then
      continue
    fi
    matched_target=true

    api "/repos/${repo}/pulls/${number}/files?per_page=100" >"$WORK/files-${repo_slug}-${number}.json"
    api "/repos/${repo}/issues/${number}/comments?per_page=100" >"$WORK/comments-${repo_slug}-${number}.json"

    # Only a current-policy marker from this GitHub identity at the same PR/head skips triage.
    marker="$(jq -c --arg actor "$actor" --argjson policy_version "$POLICY_VERSION" '
      def unblock_kind_ok:
        . == "repo-change" or . == "upstream" or . == "live-state" or
        . == "decision" or . == "not-worth";
      def valid:
        .schema_version == 2 and
        (.policy_version == $policy_version) and
        (.evaluated_at | type == "number" and . > 0) and
        (.pr | type == "number") and
        (.head_sha | type == "string" and test("^[0-9a-f]{40}$")) and
        (.verdict == "merge-now" or .verdict == "read-first" or .verdict == "hold") and
        (if .verdict == "hold" then
           (.unblock_kind | type) == "string" and
           (.unblock_kind | unblock_kind_ok) and
           (.unblock_detail | type) == "string" and
           (.unblock_detail | length) > 0 and
           (.unblock_detail | length) <= 400
         else true end);
      [.[] | select(.user.login == $actor) | .body
        | capture("^<!-- renovate-triage:(?<data>[A-Za-z0-9+/=]+) -->")?
        | .data | @base64d | fromjson? | select(valid)] | last // empty
    ' "$WORK/comments-${repo_slug}-${number}.json")"

    floor="$(jq -r --argjson pr "$pr" --arg profile "$profile" '
      def digest_line:
        test("^[+-][[:space:]]*image:[[:space:]]*[^@[:space:]]+:[^@[:space:]]+@sha256:[0-9a-f]{64}[[:space:]]*$");
      def digest_key:
        sub("^[+-][[:space:]]*"; "")
        | sub("[[:space:]]*$"; "")
        | sub("@sha256:[0-9a-f]{64}$"; "");
      def digest_only_patch:
        (.patch // "") as $patch
        | ($patch | type == "string")
          and ([ $patch | split("\n")[] | select(test("^[+-]")) ] as $changed
            | ($changed | length) > 0
              and all($changed[]; digest_line)
              and ([ $changed[] | select(startswith("-")) | digest_key ] | sort)
                == ([ $changed[] | select(startswith("+")) | digest_key ] | sort));
      ($pr.labels | map(.name)) as $labels
      | [.[] .filename] as $files
      | (($labels | index("type/digest")) != null) as $digest_label
      | ($digest_label and ($files | length) > 0 and all(.[];
          digest_only_patch and
          (if $profile == "k3s" then
             (.filename | startswith("k8s/apps/"))
           elif ($profile == "hac" or $profile == "pac") then
             (.filename | test("^stacks/[^/]+/compose[.]yaml$"))
             and (.filename | startswith("stacks/doco-cd/") | not)
           else false end)
        )) as $same_tag_digest
      | if (($labels | index("do-not-merge")) != null or ($labels | index("hold")) != null) then "hold"
        elif (($labels | index("type/major")) != null) then "read-first"
        elif (($pr.title | startswith("chore(deps): update stateful:")) and ($same_tag_digest | not)) then "read-first"
        elif ($files | length) == 100 then "read-first"
        elif $profile == "k3s" and ($same_tag_digest | not) and any($files[];
          startswith("k8s/infrastructure/") or startswith("k8s/clusters/") or
          startswith("ansible/") or startswith("k8s/apps/dagu/") or
          startswith("k8s/apps/apprise/")) then "read-first"
        elif $profile == "hac" and ($same_tag_digest | not) and any($files[];
          . == "Pulumi.yaml" or . == "Pulumi.homelab.yaml" or . == "index.ts" or
          . == "package.json" or . == "pnpm-lock.yaml" or . == "pnpm-workspace.yaml" or
          . == "tsconfig.json" or . == "renovate.json5" or . == ".doco-cd.yml" or
          startswith("pulumi/") or startswith("scripts/") or
          startswith("src/") or startswith("libs/") or startswith("provisioners/") or
          startswith("sdks/") or startswith("hosts/admin/") or startswith("hosts/backup/") or
          startswith("hosts/ci/") or startswith("hosts/lxc/") or startswith("hosts/pve/") or
          startswith("stacks/doco-cd/") or startswith("stacks/traefik/") or
          startswith("stacks/pocket-id/") or startswith("stacks/syncthing/") or
          startswith("stacks/forgejo-runner/") or
          startswith("hosts/stacks/traefik/") or startswith("hosts/stacks/pocket-id/") or
          startswith("hosts/stacks/syncthing/") or startswith("hosts/stacks/forgejo-runner/") or
          startswith("hosts/stacks/hermes/") or startswith(".github/workflows/")) then "read-first"
        elif $profile == "pac" and ($same_tag_digest | not) and any($files[];
          . == "Pulumi.yaml" or . == "Pulumi.prod.yaml" or . == ".doco-cd.yml" or
          . == "package.json" or . == "pnpm-lock.yaml" or . == "pnpm-workspace.yaml" or
          . == "tsconfig.json" or . == "renovate.json5" or
          startswith("pulumi/") or startswith("sdks/") or startswith(".github/workflows/") or
          startswith("stacks/doco-cd/") or startswith("stacks/pangolin/") or
          startswith("stacks/traefik/")) then "read-first"
        elif $profile == "k3s" and ($files | length) > 0 and all($files[];
          startswith("k8s/apps/") or startswith("docker/") or
          startswith(".github/") or startswith(".renovate/") or
          startswith(".githooks/") or startswith("scripts/checks/") or
          startswith("docs/") or
          . == "renovate.json5" or . == "aqua.yaml" or . == "Makefile" or
          . == "dprint.json" or . == "scripts/lint-k8s.py" or
          . == "AGENTS.md" or . == "CLAUDE.md" or . == "README.md") then "merge-now"
        elif $profile == "hac" and ($files | length) > 0 and all($files[];
          (startswith("stacks/") and endswith("compose.yaml")) or
          (startswith("hosts/stacks/") and endswith("compose.hbs.yaml")) or
          startswith("docs/") or startswith(".husky/") or
          . == "README.md" or . == ".prettierignore" or . == "eslint.config.mjs") then "merge-now"
        elif $profile == "pac" and ($files | length) > 0 and all($files[];
          (startswith("stacks/") and endswith("compose.yaml")) or
          startswith("docs/") or . == "README.md" or . == ".yamllint.yaml") then "merge-now"
        else "read-first" end
    ' "$WORK/files-${repo_slug}-${number}.json")" || fail "could not classify paths for ${repo}#${number}"

    item="$(jq -cn --argjson pr "$pr" --arg floor "$floor" --argjson repository "$repository" --argjson policy_version "$POLICY_VERSION" '{
      repo: $repository.repo,
      base: $repository.base,
      profile: $repository.profile,
      service_account: $repository.service_account,
      number: $pr.number,
      head_sha: $pr.head.sha,
      title: $pr.title,
      url: $pr.html_url,
      created_at: $pr.created_at,
      floor: $floor,
      security: (($pr.labels | map(.name) | index("security")) != null),
      policy_version: $policy_version
    }')"

    if [[ "$FORCE" != "true" && -n "$marker" ]]; then
      cached_sha="$(jq -r '.head_sha' <<<"$marker")"
      cached_number="$(jq -r '.pr' <<<"$marker")"
      if [[ "$cached_sha" == "$(jq -r '.head.sha' <<<"$pr")" && "$cached_number" == "$number" ]]; then
        # Cache only when the verdict still honors the current floor and, for
        # non-merge-now verdicts, is fresh enough to retry.
        cache_ok="$(jq -rn --argjson marker "$marker" --arg floor "$floor" \
          --argjson now "$(date +%s)" --argjson ttl "$NON_MERGE_CACHE_TTL" '
          def rank: if . == "merge-now" then 0 elif . == "read-first" then 1 else 2 end;
          if (($marker.verdict | rank) >= ($floor | rank)) and
             ($marker.verdict == "merge-now" or (($now - $marker.evaluated_at) <= $ttl))
          then "true" else "false" end
        ')"
        if [[ "$cache_ok" == "true" ]]; then
          jq -cn --argjson item "$item" --argjson marker "$marker" \
            '{item: $item, verdict: $marker.verdict}' >>"$WORK/cached.ndjson"
          continue
        fi
      fi
    fi
    printf '%s\n' "$item" >>"$WORK/queue.ndjson"
  done < <(jq -c '.[] | select(.user.login == "renovate[bot]" and (.draft | not))' "$WORK/open-${repo_slug}.json")
done < <(jq -c '.[]' "$WORK/repositories.json")

if [[ -n "$TARGET_PR" && "$matched_target" != true ]]; then
  fail "open, non-draft Renovate PR ${TARGET_REPO}#${TARGET_PR} was not found"
fi

jq -s 'sort_by([(if .security then 0 else 1 end), .created_at, .repo, .number])' \
  "$WORK/queue.ndjson" >"$WORK/queue-all.json"
jq -c ".[:${MAX_PRS}]" "$WORK/queue-all.json" >"$WORK/items.json"
jq -c ".[${MAX_PRS}:]" "$WORK/queue-all.json" >"$WORK/deferred.json"
cp "$WORK/items.json" "$WORK/triage-items.json"

jq -n \
  --slurpfile repositories "$WORK/repositories.json" \
  --slurpfile inventory "$WORK/inventory.ndjson" \
  --slurpfile items "$WORK/items.json" \
  --slurpfile cached "$WORK/cached.ndjson" \
  --slurpfile deferred "$WORK/deferred.json" \
  '{
    generated_at: (now | todate),
    repositories: [$repositories[0][] | .repo as $repo | {
      repo: $repo,
      open_renovate_prs: ([$inventory[] | select(.repo == $repo)] | length),
      queued: ([$items[0][] | select(.repo == $repo)] | length),
      cached: ([$cached[] | select(.item.repo == $repo)] | length),
      deferred: ([$deferred[0][] | select(.repo == $repo)] | length)
    }],
    open_renovate_prs: ($inventory | length),
    queued: $items[0],
    cached: $cached,
    deferred: $deferred[0]
  }' >"$ARTIFACTS/collection.json"

{
  printf 'items<<ITEMS\n'
  cat "$WORK/items.json"
  printf '\nITEMS\n'
  jq -r '"count=\(length)"' "$WORK/items.json"
  printf 'total=%s\n' "$(wc -l <"$WORK/inventory.ndjson")"
  printf 'cached=%s\n' "$(wc -l <"$WORK/cached.ndjson")"
  jq -r '"deferred=\(length)"' "$WORK/deferred.json"
} >>"$DAGU_OUTPUT_FILE"

jq -r '"queued=\(length)"' "$WORK/items.json"
