#!/usr/bin/env bash
#
# Gathers the deterministic half of the weekly Renovate digest.
#
# Run by the Hermes agent's `renovate-digest` cron job. Everything printed here
# is injected into the agent's prompt; the agent then does the judgement half
# (reading release notes, classifying risk) per docs/renovate-digest.md, which
# this script prints so the procedure stays versioned and reviewable rather than
# living in an unreviewed prompt on the agent host.
#
# The split matters: enumerating pull requests, diffing them against last week
# and computing ages are all things a shell does exactly right every time and a
# model does approximately. Only what needs judgement reaches the model.
#
# State lives outside the repo. Each run records the pull requests it reported
# so the next one only has to describe what actually changed; without it, week
# two re-reports the same twenty pull requests and the digest stops being read.
# The next state is staged to *.pending and promoted by the agent via --commit
# only after the report is delivered, so a dead run never consumes the delta.
# Set RENOVATE_DIGEST_NO_STATE=1 to dry-run without consuming the delta.
#
# Reads the repo but never touches its working tree: the clone is shared with
# interactive agent sessions and may sit on a branch mid-change, so this fetches
# and reads blobs out of origin/main instead of switching or pulling.

set -euo pipefail

REPO_SLUG="${RENOVATE_DIGEST_REPO:-minchingtonak/k3s-homelab}"
REPO_DIR="${RENOVATE_DIGEST_REPO_DIR:-/workspace/k3s-homelab}"
STATE_FILE="${RENOVATE_DIGEST_STATE:-${HERMES_HOME:-${HOME}/.hermes}/state/renovate-digest.json}"
PENDING_FILE="${RENOVATE_DIGEST_PENDING:-${STATE_FILE}.pending}"
PROCEDURE="${RENOVATE_DIGEST_PROCEDURE:-docs/renovate-digest.md}"

# Promotion mode: the agent calls this after the report is delivered. Kept in
# this script so staging and promotion share one definition of the state shape.
# Unknown or missing operand fails the command, not the whole run.
if [ "${1:-}" = "--commit" ]; then
  [ -f "${PENDING_FILE}" ] || { printf 'renovate-digest: nothing to commit\n' >&2; exit 1; }
  jq -e '.prs | type == "object"' "${PENDING_FILE}" >/dev/null 2>&1 \
    || { printf 'renovate-digest: pending state is not valid\n' >&2; exit 1; }
  mkdir -p "$(dirname "${STATE_FILE}")"
  mv "${PENDING_FILE}" "${STATE_FILE}"
  printf 'renovate-digest: state committed (%s pull requests)\n' "$(jq -r '.prs | length' "${STATE_FILE}")"
  exit 0
fi

# Renovate embeds full release notes in the pull request body, which is most of
# the research done for free — but a few projects dump an entire changelog.
# Measured over 35 open pull requests: median body 2.5KB, but a long tail up to
# 36KB. Capping each body is what makes covering all of them affordable; capping
# the *count* instead would spend the whole budget on the three noisiest.
BODY_LIMIT="${RENOVATE_DIGEST_BODY_LIMIT:-6000}"

# Total characters of pull request body per run. The goal is to cover every open
# pull request in one digest, and at the cap above 35 of them come to ~128KB, so
# this is headroom rather than a limit that normally binds.
#
# It exists as a backstop: if the queue ever balloons, the overflow is listed by
# title and deliberately NOT recorded in the state file, so it returns with a
# full body on a later run instead of being dropped. Security-labelled pull
# requests are ordered first, then oldest, so the overflow is always the least
# urgent end of the queue.
TOTAL_BUDGET="${RENOVATE_DIGEST_TOTAL_BUDGET:-200000}"

die() {
  printf 'renovate-digest: %s\n' "$*" >&2
  exit 1
}

for tool in gh jq git; do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} not found on PATH"
done

[ -d "${REPO_DIR}/.git" ] || die "no git repo at ${REPO_DIR}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Fetch rather than pull. Failing here is worth stopping for: a stale
# origin/main means printing last week's procedure as though it were current.
git -C "${REPO_DIR}" fetch --quiet origin main \
  || die "git fetch origin main failed"

# Read the procedure out of origin/main, not the working tree, so what the
# agent follows is always what was reviewed and merged. RENOVATE_DIGEST_LOCAL=1
# reads the working copy instead — for testing an edit before it lands, and
# deliberately not the default, since falling back to it silently is how the
# agent ends up following an uncommitted draft.
if [ "${RENOVATE_DIGEST_LOCAL:-0}" = "1" ]; then
  cp "${REPO_DIR}/${PROCEDURE}" "${WORK}/procedure.md" \
    || die "could not read ${REPO_DIR}/${PROCEDURE}"
else
  git -C "${REPO_DIR}" show "origin/main:${PROCEDURE}" >"${WORK}/procedure.md" \
    || die "could not read ${PROCEDURE} from origin/main"
fi

gh pr list -R "${REPO_SLUG}" --author app/renovate --state open --limit 100 \
  --json number,title,url,createdAt,labels,body >"${WORK}/open.json" \
  || die "gh pr list failed"

if [ -f "${STATE_FILE}" ] && jq -e . "${STATE_FILE}" >/dev/null 2>&1; then
  cp "${STATE_FILE}" "${WORK}/state.json"
else
  printf '{"prs":{}}' >"${WORK}/state.json"
fi

# A pending file here means the previous run staged a state and died before
# committing it. Report that plainly — it is the one hint the agent gets that
# last week's digest may not have been delivered — then overwrite it below.
STALE_PENDING="no"
if [ -f "${PENDING_FILE}" ]; then
  STALE_PENDING="yes: staged $(stat -c %y "${PENDING_FILE}" 2>/dev/null | cut -d' ' -f1), never committed"
fi

# Keyed on title, not on updatedAt. A Renovate pull request keeps its number
# when a newer upstream version lands and rewrites the title, so a title change
# is exactly "this is a different upgrade now" — while updatedAt also moves for
# comments and rebases, which would resurface unchanged entries every week.
jq -n \
  --slurpfile open "${WORK}/open.json" \
  --slurpfile state "${WORK}/state.json" \
  --arg body_limit "${BODY_LIMIT}" \
  --arg total_budget "${TOTAL_BUDGET}" \
  --arg stale_pending "${STALE_PENDING}" \
  --rawfile procedure "${WORK}/procedure.md" \
  --arg procedure_path "${PROCEDURE}" \
  --arg repo "${REPO_SLUG}" '
  ($open[0]) as $prs
  | ($state[0].prs // {}) as $seen
  | ($body_limit | tonumber) as $limit
  | ($total_budget | tonumber) as $budget
  | (now | todate) as $ts
  | def age: ((now - (.createdAt | fromdateiso8601)) / 86400 | floor);
    def clip: if (. | length) > $limit
      then (.[0:$limit] + "\n\n[…body truncated at \($limit) characters]")
      else . end;
    # Renovate appends a Configuration block of schedule/rebase boilerplate to
    # every body. It is identical across pull requests and carries no signal.
    def trim_footer: split("\n---\n\n### Configuration")[0];
    def is_security: (.labels | map(.name) | index("security")) != null;

  # Keyed on title, not on updatedAt. A Renovate pull request keeps its number
  # when a newer upstream version lands and rewrites the title, so a title
  # change is exactly "this is a different upgrade now" — while updatedAt also
  # moves for comments and rebases, resurfacing unchanged entries every week.
  ($prs | map(select($seen[.number | tostring] != .title))
        | sort_by([(if is_security then 0 else 1 end), .createdAt])) as $fresh
  | ($prs | map(select($seen[.number | tostring] == .title))) as $carried
  # Fill the budget in priority order rather than taking a fixed count, so a
  # single 36KB changelog costs only the characters it uses instead of crowding
  # out everything behind it. NOTE: no apostrophes in this jq program — it is
  # inside a single-quoted shell string, and one ends the quoting silently.
  | (reduce $fresh[] as $pr ({spent: 0, inc: [], def: []};
      ($pr.body | trim_footer | clip | length) as $len
      | if (.spent + $len) <= $budget
        then {spent: (.spent + $len), inc: (.inc + [$pr]), def: .def}
        else {spent: .spent, inc: .inc, def: (.def + [$pr])} end)) as $split
  | ($split.inc) as $included
  | ($split.def) as $deferred
  | ($deferred | map(.number | tostring)) as $deferred_ids
  | ($seen | keys | map(select(. as $n | ($prs | map(.number | tostring) | index($n)) == null))) as $gone

  | {
      report: ([
        "===== RENOVATE DIGEST INPUT =====",
        "generated: \($ts)",
        "repo: \($repo)",
        "open renovate pull requests: \($prs | length)",
        (if ($seen | length) == 0
          then "state: first run — every pull request below is new"
          else "state: \($seen | length) tracked from the previous digest" end),
        (if $stale_pending == "no" then empty
          else "note: the previous run staged state but never committed it — its digest likely failed; this run re-reports that delta" end),
        "",
        "--- PROCEDURE (\($procedure_path) @ origin/main) ---",
        $procedure,
        "",
        "--- CLOSED OR MERGED SINCE THE LAST DIGEST (\($gone | length)) ---",
        (if ($gone | length) == 0 then "(none)"
          else [$gone[] | "#\(.)  \($seen[.])"] end),
        "",
        "budget: \($split.spent) of \($budget) characters used by \($included | length) bodies",
        "",
        "--- NEW OR CHANGED SINCE THE LAST DIGEST (\($fresh | length)) ---",
        (if ($fresh | length) == 0 then "(none — report this plainly, do not pad)"
          else [$included[] | [
            "<<<PR \(.number)>>>",
            "title: \(.title)",
            "url: \(.url)",
            "age: \(age)d",
            "labels: \(if (.labels | length) == 0 then "none" else (.labels | map(.name) | join(", ")) end)",
            "body:",
            (.body | trim_footer | clip),
            "<<<END PR \(.number)>>>",
            ""]] end),
        "",
        # Deferred entries are NOT recorded in state, so they arrive with full
        # bodies on a later run. The backlog drains instead of being silently
        # swallowed — but the agent must say they went unreviewed, hence
        # printing them rather than dropping them.
        "--- NEW, BUT DEFERRED TO A LATER RUN FOR PROMPT BUDGET (\($deferred | length)) ---",
        (if ($deferred | length) == 0 then "(none)"
          else [
            "These were NOT reviewed this run. Report the count and say so.",
            ($deferred[] | "#\(.number)  \(age)d  \(.title)")] end),
        "",
        "--- CARRIED OVER, UNCHANGED SINCE THE LAST DIGEST (\($carried | length)) ---",
        (if ($carried | length) == 0 then "(none)"
          else [$carried[] | "#\(.number)  \(age)d  \(.title)"] end),
        "",
        "===== END INPUT ====="
      ] | flatten | join("\n")),

      state: {
        generated_at: $ts,
        prs: ($prs
          | map(select(. as $pr | ($deferred_ids | index($pr.number | tostring)) == null))
          | map({key: (.number | tostring), value: .title})
          | from_entries)
      }
    }
  ' >"${WORK}/result.json"

jq -r '.report' "${WORK}/result.json"

if [ "${RENOVATE_DIGEST_NO_STATE:-0}" = "1" ]; then
  printf '\n[state not written: RENOVATE_DIGEST_NO_STATE=1]\n'
  exit 0
fi

# Stage, never write: the agent promotes this file via --commit once the
# report is delivered. A run that dies anywhere before that leaves the
# committed state untouched, so the next run re-reports the delta instead of
# silently swallowing it.
mkdir -p "$(dirname "${PENDING_FILE}")"
jq '.state' "${WORK}/result.json" >"${WORK}/next-state.json"
mv "${WORK}/next-state.json" "${PENDING_FILE}"
printf '\n[state staged to %s — run scripts/renovate/renovate-digest.sh --commit after the report is delivered]\n' "${PENDING_FILE}"
