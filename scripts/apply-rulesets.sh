#!/usr/bin/env bash
# Apply the GitHub rulesets of rulesets/ to the repositories of rulesets/repositories.json.
# In check mode, the script reads the live rulesets and reports drift. It sends no write request.
# The script never sends a DELETE request.
# Usage: scripts/apply-rulesets.sh [--check] [--repo <name>]
# Exit codes: 0 = all correct, 1 = drift, conflict, or failed call, 2 = usage error or missing tool.
# The jq programs are in single quotes on purpose.
# shellcheck disable=SC2016
set -euo pipefail

# Use only shell builtins until the tool check is done. The unit tests rely on this.
usage() {
  echo "Usage: $0 [--check] [--repo <name>]" >&2
  exit 2
}

check=0
only=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) check=1 ;;
    --repo)
      [ "$#" -ge 2 ] || usage
      only=$2
      shift
      ;;
    *) usage ;;
  esac
  shift
done

for tool in gh jq; do
  if ! command -v "$tool" > /dev/null 2>&1; then
    echo "ERROR: the tool $tool is not on PATH" >&2
    exit 2
  fi
done

# The GitHub Actions app. A required check must come from this app.
actions_app_id=15368

root=${BASH_SOURCE[0]%/*}/..
config=$root/rulesets/repositories.json
branch_file=$root/rulesets/base-branch.json
tag_file=$root/rulesets/release-tags.json
tab=$'\t'

# Read a value as raw text. The tr call removes the carriage returns of a Windows jq.
jr() {
  jq -r "$@" | tr -d '\r'
}

for file in "$config" "$branch_file" "$tag_file"; do
  if [ ! -f "$file" ]; then
    echo "ERROR: the file $file does not exist" >&2
    exit 2
  fi
done

# Check repositories.json.
problem=$(jr '
  if (.owner // "") == "" then "the owner has no value"
  elif ((.repositories // []) | length) == 0 then "the repository list is empty"
  elif ([.repositories[].name] | map(. // "") | any(. == "")) then "a repository has no name"
  elif ([.repositories[].name] | length) != ([.repositories[].name] | unique | length) then "a repository name is not unique"
  elif ([.repositories[] | select(((.required_checks // []) | length) == 0) | .name] | length) > 0 then
    "the repository " + ([.repositories[] | select(((.required_checks // []) | length) == 0) | .name][0]) + " has no required checks"
  else empty end
' "$config")
if [ -n "$problem" ]; then
  echo "ERROR: repositories.json: $problem" >&2
  exit 2
fi

owner=$(jr '.owner' "$config")

if [ -n "$only" ]; then
  known=$(jr --arg n "$only" '[.repositories[] | select(.name == $n)] | length' "$config")
  if [ "$known" -eq 0 ]; then
    echo "ERROR: the repository $only is not in repositories.json" >&2
    exit 2
  fi
fi

failed=0

# The desired body of a ruleset for a repository. $1 = kind, $2 = repository.
desired_body() {
  local kind=$1 repo=$2
  if [ "$kind" = branch ]; then
    jq -c --arg repo "$repo" --argjson app "$actions_app_id" --slurpfile cfg "$config" '
      ($cfg[0].repositories[] | select(.name == $repo) | .required_checks) as $checks
      | .rules |= map(
          if .type == "required_status_checks"
          then .parameters.required_status_checks = [$checks[] | {context: ., integration_id: $app}]
          else . end)' "$branch_file"
  else
    jq -c '.' "$tag_file"
  fi
}

# Compare a live ruleset with the desired body. Prints the names of the fields that differ.
drift_fields() {
  local live=$1 want=$2
  jq -n -r --argjson live "$live" --argjson want "$want" '
    def refs: {include: ((.include // []) | sort), exclude: ((.exclude // []) | sort)};
    def keep($keys): with_entries(select(.key as $k | any($keys[]; . == $k)));
    def sortchecks:
      if has("required_status_checks") then .required_status_checks |= sort_by(.context) else . end;
    def sortarrays: map_values(if type == "array" then sort else . end);
    def params($keys): ((.parameters // {}) | keep($keys) | sortarrays | sortchecks);
    ($want.rules) as $wr
    | ($live.rules // []) as $lr
    | [
        (["name", "target", "enforcement"][] as $k | select($live[$k] != $want[$k]) | $k),
        (select(($live.bypass_actors // []) != ($want.bypass_actors // [])) | "bypass_actors"),
        (select((($live.conditions.ref_name // {}) | refs) != ($want.conditions.ref_name | refs)) | "conditions"),
        ((($wr + $lr) | map(.type) | unique)[] as $t
          | ($wr | map(select(.type == $t)) | first) as $w
          | ($lr | map(select(.type == $t)) | first) as $l
          | select(
              ($w == null) or ($l == null)
              or (($l | params(($w.parameters // {}) | keys)) != ($w | params(($w.parameters // {}) | keys)))
            )
          | "rules." + $t)
      ] | join(" ")' | tr -d '\r'
}

# Process one ruleset of one repository. $1 = kind (branch or tag), $2 = repository.
# Returns 1 if the ruleset has an error or drift.
process_ruleset() {
  local kind=$1 repo=$2 file name target include want list id="" old_name="" live fields
  local api="repos/$owner/$repo/rulesets"
  if [ "$kind" = branch ]; then file=$branch_file; else file=$tag_file; fi
  name=$(jr '.name' "$file")
  target=$(jr '.target' "$file")
  include=$(jr '.conditions.ref_name.include[0]' "$file")
  want=$(desired_body "$kind" "$repo")

  if ! list=$(gh api --paginate "$api" | jq -s 'add // []'); then
    echo "ERROR $repo $name: cannot list the rulesets" >&2
    return 1
  fi

  local same
  same=$(jr --arg n "$name" '[.[] | select(.name == $n)] | length' <<< "$list")
  if [ "$same" -gt 1 ]; then
    echo "ERROR $repo $name: $same rulesets have this name. Resolve this by hand. The script changes none." >&2
    return 1
  fi
  id=$(jr --arg n "$name" '[.[] | select(.name == $n)][0].id // empty' <<< "$list")

  local matches=() others=() partial=() cand_id cand_name cand
  if [ -z "$id" ]; then
    # The list has no conditions. Read each unmanaged ruleset with the same target.
    while IFS="$tab" read -r cand_id cand_name; do
      [ -n "$cand_id" ] || continue
      if ! cand=$(gh api "$api/$cand_id"); then
        echo "ERROR $repo $name: cannot read the ruleset $cand_id" >&2
        return 1
      fi
      if [ "$(jr --arg inc "$include" '(.conditions.ref_name.include // []) == [$inc] and ((.conditions.ref_name.exclude // []) | length) == 0' <<< "$cand")" = true ]; then
        matches+=("$cand_id$tab$cand_name")
      elif [ "$(jr --arg inc "$include" '[(.conditions.ref_name.include // [])[] | select(. == $inc)] | length' <<< "$cand")" -gt 0 ]; then
        partial+=("\"$cand_name\" (id $cand_id)")
      else
        others+=("$cand_name")
      fi
    done < <(jr --arg t "$target" '.[] | select(.target == $t) | [.id, .name] | @tsv' <<< "$list")

    if [ "${#partial[@]}" -gt 0 ]; then
      echo "ERROR $repo $name: the unmanaged ruleset ${partial[*]} has the condition $include with other patterns or an exclude list. Resolve this by hand. The script adopts none." >&2
      return 1
    fi
    if [ "${#matches[@]}" -gt 1 ]; then
      local names=""
      for cand in "${matches[@]}"; do names="$names \"${cand#*"$tab"}\" (id ${cand%%"$tab"*})"; done
      echo "ERROR $repo $name: more than one unmanaged ruleset has the condition $include:$names. Resolve this by hand. The script adopts none." >&2
      return 1
    fi
    if [ "${#matches[@]}" -eq 1 ]; then
      id=${matches[0]%%"$tab"*}
      old_name=${matches[0]#*"$tab"}
    fi
  else
    # Collect the other rulesets with the same target, for the warnings.
    while IFS= read -r cand_name; do
      [ -n "$cand_name" ] || continue
      others+=("$cand_name")
    done < <(jr --arg t "$target" --arg n "$name" '.[] | select(.target == $t and .name != $n) | .name' <<< "$list")
  fi

  local other
  for other in ${others[@]+"${others[@]}"}; do
    echo "WARNING $repo: the unmanaged ruleset \"$other\" is not changed" >&2
  done

  if [ "$check" -eq 1 ]; then
    if [ -z "$id" ]; then
      echo "DRIFT $repo $name missing"
      return 1
    fi
    if ! live=$(gh api "$api/$id"); then
      echo "ERROR $repo $name: cannot read the ruleset $id" >&2
      return 1
    fi
    fields=$(drift_fields "$live" "$want")
    if [ -n "$fields" ]; then
      echo "DRIFT $repo $name $fields"
      return 1
    fi
    echo "OK $repo $name"
    return 0
  fi

  if [ -n "$id" ]; then
    if ! printf '%s' "$want" | gh api --method PUT "$api/$id" --input - > /dev/null; then
      echo "ERROR $repo $name: the update of the ruleset $id failed" >&2
      return 1
    fi
    if [ -n "$old_name" ]; then
      echo "ADOPTED $old_name $repo $name"
    else
      echo "UPDATED $repo $name"
    fi
  else
    if ! printf '%s' "$want" | gh api --method POST "$api" --input - > /dev/null; then
      echo "ERROR $repo $name: the creation of the ruleset failed" >&2
      return 1
    fi
    echo "CREATED $repo $name"
  fi
}

while IFS= read -r repo; do
  if [ -n "$only" ] && [ "$repo" != "$only" ]; then
    continue
  fi
  for kind in branch tag; do
    if ! process_ruleset "$kind" "$repo"; then
      failed=1
    fi
  done
done < <(jr '.repositories[].name' "$config")

exit "$failed"
