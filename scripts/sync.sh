#!/usr/bin/env bash
set -euo pipefail

# Publishes packages.json in the versions[] schema (issue machbase/neo#1369).
#
# packages.json is a NON-DESTRUCTIVE version-history accumulator: each package keeps
# a `versions: [{version, minServer, maxServer?, neoDependencies?, released_at}]` list
# (maxServer / neoDependencies: issue machbase/neo#1587). This script reads the
# existing packages.json, refreshes repo metadata, and PREPENDS only newly-released
# versions — existing rows (and their hand-curated / previously auto-filled minServer
# values) are carried forward verbatim, so daily syncs never wipe minServer data.
#
# The top-level `version`/`released_at` mirror versions[0] (latest) for backward
# compatibility with clients that predate the versions[] schema.
#
# Two files are published, distinguished by the `experiment` gate (machbase/neo#1438):
#
#   packages.json      non-experiment packages ONLY — the catalog neo-web reads when
#                      the server is not in experiment mode.
#   packages-all.json  Every package, each carrying its `experiment` flag — the
#                      catalog neo-web reads when the server runs in experiment mode
#                      (machbase/neo#1584). neo-web v8.5.10, v8.5.11 and v8.7.0 read it
#                      whatever the mode and filter it themselves.
#
# Non-experiment packages therefore appear in BOTH files, and every neo-web reads
# exactly ONE of them, so no client ever reconciles two independently-cached
# responses (splitting the data across two files would let a package in transition
# appear in both or neither for up to the 5 minute raw.githubusercontent max-age).
#
# Leaving an entry out of packages.json is the only mechanism that actually hides
# it: a client renders whatever the file it fetches contains, so a flag it ignores
# cannot hide anything.
#
# packages-all.json is also the ONLY place an experiment package's versions[] history
# (and its carried-forward entry while the repo is unreachable) is kept: the
# accumulator below reads it first. See the README section "packages-all.json".
#
# Both files are ALWAYS written, empty ones as `[]` — older neo-web treats a non-ok
# fetch as an error and empties the whole catalog, and newer neo-web loses every hub
# card.

PACKAGES_YAML="${PACKAGES_YAML:-packages.yaml}"
OUTPUT_JSON="${OUTPUT_JSON:-packages.json}"
# The experiment-mode catalog (every package) — see the header.
ALL_JSON="${ALL_JSON:-packages-all.json}"
GH_API="${GH_API:-https://api.github.com}"

# Expanded as ${AUTH_HEADER[@]+"${AUTH_HEADER[@]}"} at every call site: bash before
# 4.4 treats an empty array under `set -u` as unbound, so a plain "${AUTH_HEADER[@]}"
# aborts every request when GITHUB_TOKEN is absent. CI always has the token and runs
# bash 5, but an unauthenticated local run (README "로컬") is on whatever bash the
# machine ships — macOS still ships 3.2.
AUTH_HEADER=()
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  AUTH_HEADER=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
fi

# Returns the HTTP status of an authenticated Contents API probe, retrying while
# the answer is neither 200 nor 404. Probing raw.githubusercontent.com instead
# would be anonymous and IP-rate-limited: a 429 there is indistinguishable from a
# 404 under `curl -f`, which is how a throttled run once blanked every icon.
probe_status() {
  local url="$1" code attempt
  for attempt in 1 2 3; do
    code=$(curl -sSL -o /dev/null -w '%{http_code}' ${AUTH_HEADER[@]+"${AUTH_HEADER[@]}"} \
      -H "Accept: application/vnd.github+json" "$url" || echo 000)
    case "$code" in
      200|404) break ;;
    esac
    if [[ $attempt -lt 3 ]]; then sleep $((attempt * 2)); fi
  done
  echo "$code"
}

# Reads one JSON object from GitHub into GH_BODY, and what the answer was into GH_CODE:
#   200  GH_BODY is the object
#   404  GitHub says there is none
#   *    it could not be read: no answer, an error, or a body that is not a JSON object,
#        still so after the retries
# "There is none" and "could not be read" have to stay apart, because a version row is
# written once and carried forward for good: a failed read recorded as "declares nothing"
# publishes a version whose requirements the App Store will never learn of. Always
# returns 0; a non-zero return would be fatal under `set -e` and stop publication for
# every other package.
gh_read() {
  local url="$1" accept="${2:-application/vnd.github+json}" out attempt
  for attempt in 1 2 3; do
    out=$(curl -sSL -w '\n%{http_code}' ${AUTH_HEADER[@]+"${AUTH_HEADER[@]}"} \
      -H "Accept: $accept" "$url") || out=$'\n000'
    GH_CODE="${out##*$'\n'}"
    GH_BODY="${out%$'\n'*}"
    if [[ "$GH_CODE" == "200" ]] && ! jq -es 'length == 1 and (.[0] | type) == "object"' <<<"$GH_BODY" >/dev/null 2>&1; then
      GH_CODE="200, not a JSON object"
    fi
    case "$GH_CODE" in
      200|404) return 0 ;;
    esac
    if [[ $attempt -lt 3 ]]; then sleep $((attempt * 2)); fi
  done
}

# Existing accumulator (empty array on first run). packages-all.json is the superset
# and is read first so its rows win the `.[0]` lookups below; packages.json is read
# as a fallback so the very first run after this split still inherits the version
# history that only exists in the legacy file. A package flipping `experiment` keeps
# its versions[] and icon either way — it is the same accumulator on both sides.
# It is also why packages-all.json cannot simply be deleted: see the header.
existing="[]"
for prev_file in "$ALL_JSON" "$OUTPUT_JSON"; do
  [[ -f "$prev_file" ]] || continue
  existing=$(echo "$existing" | jq --slurpfile prev "$prev_file" '. + ($prev[0] // [])')
done

count=$(yq '.packages | length' "$PACKAGES_YAML")
results="[]"
all_results="[]"
# Packages that could not be read in full this run. Non-empty ⇒ exit 2 at the end,
# which the workflow turns into a red job AFTER publishing (see sync.yml).
skipped=()

for ((i=0; i<count; i++)); do
  name=$(yq -r ".packages[$i].name" "$PACKAGES_YAML")
  org=$(yq -r ".packages[$i].organization" "$PACKAGES_YAML")
  repo=$(yq -r ".packages[$i].repo" "$PACKAGES_YAML")
  icon_override=$(yq -r ".packages[$i].icon // \"\"" "$PACKAGES_YAML")
  docs_path=$(yq -r ".packages[$i].docs // \"\"" "$PACKAGES_YAML")
  # Catalog visibility gate (issue machbase/neo#1438). Package-scoped, not per
  # version — the version axis is versions[].minServer. packages.yaml is the ONLY
  # source of truth: this file is regenerated wholesale below, so a hand-edit in
  # packages.json is silently dropped on the next sync. Value validity is enforced
  # in CI before this script runs; the guard here only keeps a non-boolean from
  # ever reaching `--argjson`.
  experiment=$(yq -r ".packages[$i].experiment // false" "$PACKAGES_YAML")
  [[ "$experiment" == "true" ]] || experiment="false"

  # What the package is (machbase/neo#1587): `neoTypes`, an array of `app` (opened on
  # its own) and `library` (used by other packages through neoDependencies). Normally
  # read from the latest release's package.json below; a packages.yaml `neoTypes`
  # wins, for a package whose package.json does not declare it (yet).
  types_override=$(yq -o=json -I=0 ".packages[$i].neoTypes // null" "$PACKAGES_YAML")

  echo "Syncing: $org/$repo (name: $name)"

  # ---- read ------------------------------------------------------------------
  # Everything an entry is made of is read before any of it is used. `unread` names the
  # first thing that could not be.
  unread=""
  repo_json=""
  version=""
  released_at=""
  present="false"
  pkg_json="{}"
  prev_versions=$(echo "$existing" | jq --arg name "$name" \
    '(map(select(.name == $name)) | .[0].versions) // []')

  gh_read "$GH_API/repos/$org/$repo"
  if [[ "$GH_CODE" == "200" ]]; then
    repo_json="$GH_BODY"
  else
    unread="repository (HTTP $GH_CODE)"
  fi

  if [[ -z "$unread" ]]; then
    gh_read "$GH_API/repos/$org/$repo/releases/latest"
    case "$GH_CODE" in
      200)
        version=$(jq -r '.tag_name // ""' <<<"$GH_BODY")
        released_at=$(jq -r '.published_at // ""' <<<"$GH_BODY")
        ;;
      404) ;; # no release yet
      *) unread="latest release (HTTP $GH_CODE)" ;;
    esac
  fi

  if [[ -z "$unread" && -n "$version" ]]; then
    present=$(echo "$prev_versions" | jq --arg v "$version" 'any(.[]; .version == $v)')
    # package.json at the release TAG (not the default branch): what a new version row
    # and `neoTypes` are filled from. Not needed when the row exists and the yaml says
    # the types.
    if [[ "$present" != "true" || "$types_override" == "null" ]]; then
      # (the tag is encoded: a bare `+` in a query is a space, and GitHub then says 404)
      tag_ref=$(jq -rn --arg v "$version" '$v | @uri')
      gh_read "$GH_API/repos/$org/$repo/contents/package.json?ref=$tag_ref" "application/vnd.github.raw+json"
      case "$GH_CODE" in
        200) pkg_json="$GH_BODY" ;;
        404) ;; # the release has no package.json: it declares nothing
        *) unread="package.json of $version (HTTP $GH_CODE)" ;;
      esac
    fi
  fi

  # A package that cannot be read in full — its repository is private now, deleted or
  # renamed, or a GitHub failure outlived the retries on any of the reads above — must
  # not take the run down with it, and must not be published from the part that was
  # read. Publish the last known entry unchanged and move on; the next run reads again.
  #
  # There is deliberately no attempt to tell those cases apart. A 404 on the repository
  # (private / gone) and a 5xx (GitHub is unwell) lead to the same action here, because
  # the hub NEVER removes an entry on its own: taking a package out of the catalog is an
  # explicit `packages.yaml` edit. That leaves nothing for a status-code check to
  # decide, and it is why no drop heuristic, streak counter, or separate history
  # store is needed to keep versions[] safe — the entry is simply never dropped.
  #
  # The cost is that a private package keeps a broken card (icon/docs/release assets
  # all 404) until someone edits the yaml. The `exit 2` below is what makes sure
  # someone does.
  if [[ -n "$unread" ]]; then
    skipped+=("$name: $unread")
    # An entry without a version has nothing to carry forward, and only an experiment
    # package may be listed without one (see the validator): not published yet, either way.
    prev_entry=$(echo "$existing" | jq --arg name "$name" --argjson e "$experiment" \
      '(map(select(.name == $name)) | .[0]) // null | if $e or ((.versions // []) | length) > 0 then . else null end')

    if [[ "$prev_entry" == "null" ]]; then
      echo "  ! could not read $unread, and never published — omitting $name from this run"
      continue
    fi

    # `experiment` is re-read from packages.yaml rather than inherited from the old
    # entry: the yaml stays the gate's source of truth even when the repo is dark,
    # so flipping the flag still takes effect on an unreachable package.
    prev_entry=$(echo "$prev_entry" | jq --argjson e "$experiment" '.experiment = $e')
    # the yaml override takes effect on a dark repo too, like `experiment`
    if [[ "$types_override" != "null" ]]; then
      prev_entry=$(echo "$prev_entry" | jq --argjson t "$types_override" '.neoTypes = $t')
    fi
    all_results=$(echo "$all_results" | jq --argjson e "$prev_entry" '. + [$e]')
    if [[ "$experiment" != "true" ]]; then
      results=$(echo "$results" | jq --argjson e "$prev_entry" '. + [$e]')
    fi
    echo "  ! could not read $unread — carrying previous entry forward unchanged"
    continue
  fi

  default_branch=$(echo "$repo_json" | jq -r '.default_branch')
  full_name=$(echo "$repo_json" | jq -r '.full_name')

  prev_icon=$(echo "$existing" | jq -r --arg name "$name" \
    '(map(select(.name == $name)) | .[0].icon) // ""')

  if [[ -n "$icon_override" ]]; then
    icon_url="$icon_override"
  else
    icon_url=""
    icon_unknown="false"
    for ext in svg png; do
      code=$(probe_status "$GH_API/repos/$org/$repo/contents/icon.${ext}?ref=${default_branch}")
      if [[ "$code" == "200" ]]; then
        icon_url="https://raw.githubusercontent.com/${full_name}/${default_branch}/icon.${ext}"
        break
      fi
      if [[ "$code" != "404" ]]; then
        icon_unknown="true"
        echo "  ! icon.${ext} probe inconclusive (HTTP $code)"
      fi
    done

    # Only an authoritative 404 on every candidate may clear the icon. If any probe
    # was inconclusive the last known-good value wins, so a transient failure can
    # never regress a published icon.
    if [[ "$icon_unknown" == "true" && -n "$prev_icon" ]]; then
      icon_url="$prev_icon"
      echo "  = icon probe inconclusive, keeping previous: $icon_url"
    fi
  fi

  docs_url=""
  if [[ -n "$docs_path" ]]; then
    docs_rel="${docs_path#${repo}/}"
    docs_url="https://raw.githubusercontent.com/${full_name}/${default_branch}/${docs_rel}"
  fi

  homepage_url=$(echo "$repo_json" | jq -r '.homepage // ""')

  # ---- versions[] non-destructive merge --------------------------------------
  if [[ -n "$version" && "$present" != "true" ]]; then
    # New release: auto-fill minServer from package.json. It declares none → left blank
    # for manual backfill; the validator flags it (gate 3a/3c).
    #
    # The server ceiling and the package dependencies come from the same file
    # (machbase/neo#1587): `maxServerVersion` → maxServer, `neoDependencies` as is.
    # Both are optional and only written when present, so the App Store can decide
    # BEFORE downloading anything. Like minServer they are read once, when the
    # version first appears; older rows are carried forward as they are.
    min_server=$(jq -r '.minServerVersion // ""' <<<"$pkg_json")
    max_server=$(jq -r '.maxServerVersion // ""' <<<"$pkg_json")
    neo_deps=$(jq -c '.neoDependencies // null' <<<"$pkg_json")
    new_row=$(jq -n --arg v "$version" --arg m "$min_server" --arg x "$max_server" --argjson d "$neo_deps" --arg r "$released_at" \
      '{version: $v, minServer: $m}
       + (if $x == "" then {} else {maxServer: $x} end)
       + (if $d == null or $d == {} then {} else {neoDependencies: $d} end)
       + {released_at: (if $r == "" then null else $r end)}')
    versions=$(echo "$prev_versions" | jq --argjson new "$new_row" '[$new] + .')
    echo "  + new version $version (minServer: ${min_server:-<empty — backfill needed>}${max_server:+, maxServer: $max_server}$([[ "$neo_deps" != "null" ]] && echo ", neoDependencies: $neo_deps"))"
  else
    versions="$prev_versions"
  fi

  # neoTypes — package-level, so unlike the version rows it is refreshed on EVERY sync
  # (like the description): the yaml override, else the latest release's package.json.
  # It declares none → no field; the App Store files the package under "Unspecified".
  neo_types="$types_override"
  [[ "$neo_types" != "null" ]] || neo_types=$(jq -c '.neoTypes // null' <<<"$pkg_json")
  [[ "$neo_types" != "null" ]] && echo "  neoTypes: $neo_types"

  # Top-level mirror = latest (versions[0]).
  top_version=$(echo "$versions" | jq -r '.[0].version // ""')
  top_released=$(echo "$versions" | jq -r '.[0].released_at // ""')

  entry=$(jq -n \
    --arg name "$name" \
    --arg org "$org" \
    --arg repo "$repo" \
    --arg icon "$icon_url" \
    --arg docs "$docs_url" \
    --arg homepage "$homepage_url" \
    --arg version "$top_version" \
    --arg released_at "$top_released" \
    --argjson versions "$versions" \
    --argjson experiment "$experiment" \
    --argjson types "$neo_types" \
    --argjson r "$repo_json" \
    '{
      name: $name,
      description: ($r.description // ""),
      version: (if $version == "" then null else $version end),
      icon: (if $icon == "" then null else $icon end),
      docs: (if $docs == "" then null else $docs end),
      homepage: (if $homepage == "" then null else $homepage end),
      experiment: $experiment,
      github: {
        organization: $org,
        repo: $repo,
        full_name: $r.full_name,
        html_url: $r.html_url,
        default_branch: $r.default_branch,
        language: $r.language,
        license: ($r.license.spdx_id // null),
        stargazers_count: $r.stargazers_count,
        forks_count: $r.forks_count
      },
      released_at: (if $released_at == "" then null else $released_at end),
      versions: $versions
    } + (if $types == null then {} else {neoTypes: $types} end)')

  # Every package goes into the experiment-aware view. Only non-experiment ones are
  # also written to packages.json — an experiment package must never land there,
  # because that is the file every neo-web except v8.5.10 ~ v8.7.0 renders unconditionally.
  all_results=$(echo "$all_results" | jq --argjson e "$entry" '. + [$e]')
  if [[ "$experiment" != "true" ]]; then
    results=$(echo "$results" | jq --argjson e "$entry" '. + [$e]')
  fi
done

echo "$results" | jq '.' > "$OUTPUT_JSON"
echo "$all_results" | jq '.' > "$ALL_JSON"
echo "Wrote $OUTPUT_JSON ($(echo "$results" | jq 'length') packages, catalog)"
echo "Wrote $ALL_JSON ($(echo "$all_results" | jq 'length') packages, $(echo "$all_results" | jq '[.[] | select(.experiment)] | length') experiment; the experiment-mode catalog)"

if [[ ${#skipped[@]} -gt 0 ]]; then
  echo
  echo "WARNING ${#skipped[@]} package(s) could not be read:"
  printf '  %s\n' "${skipped[@]}"
  echo "  Their previous entries were republished unchanged, so the catalog is intact; a"
  echo "  new release of theirs is not in it yet. The next sync reads them again. If this"
  echo "  repeats, restore public access or fix the file, or remove the package from"
  echo "  $PACKAGES_YAML — the hub does not drop an entry on its own."
  exit 2
fi
