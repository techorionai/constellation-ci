#!/usr/bin/env bash
# Unit tests of scripts/apply-rulesets.sh. The tests put testdata/rulesets/fake-gh first on PATH
# as "gh". The fake records each call and returns the stored response of the test case.
# The tests use the real jq. They make the test cases in a temporary folder.
# Usage: scripts/test-apply-rulesets.sh
set -euo pipefail
# shellcheck disable=SC2016 # The jq programs are in single quotes on purpose.

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
script=$root/scripts/apply-rulesets.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

command -v jq > /dev/null 2>&1 || { echo "ERROR: jq is not on PATH" >&2; exit 2; }
real_path=$PATH
bin=$work/bin
mkdir -p "$bin"
cp "$root/testdata/rulesets/fake-gh" "$bin/gh"
chmod +x "$bin/gh"

tab=$'\t'
failures=0
total=0
out=""
code=0
log=""

pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1: $2"
  failures=$((failures + 1))
}

# Run the script in a test case. $1 = test ID, $2 = case folder, then the arguments of the script.
run() {
  local id=$1 casedir=$2
  shift 2
  total=$((total + 1))
  log=$work/$id.log
  : > "$log"
  code=0
  out=$(FAKE_GH_LOG=$log FAKE_GH_CASE=$casedir PATH="$bin:$real_path" bash "$script" "$@" 2>&1) || code=$?
}

# Assertions. Each one takes the test ID first.
expect_code() { [ "$code" -eq "$2" ] || fail "$1" "exit code $code, expected $2. Output: $out"; }
expect_out() { grep -qF -- "$2" <<< "$out" || fail "$1" "output has no '$2'. Output: $out"; }
expect_no_out() { ! grep -qF -- "$2" <<< "$out" || fail "$1" "output has '$2'. Output: $out"; }
count_calls() { grep -c -E "^$2${tab}" "$log" || true; }
expect_calls() {
  local n
  n=$(count_calls "$1" "$2")
  [ "$n" -eq "$3" ] || fail "$1" "$n calls of $2, expected $3. Log: $(cat "$log")"
}
# The request body of the call that matches a method and a path.
body_of() { awk -F'\t' -v m="$1" -v p="$2" '$1 == m && $2 == p { print $3 }' "$log"; }
expect_jq() { # id, json, filter: the filter must give true
  [ "$(jq -r "$3" <<< "$2" | tr -d '\r')" = true ] || fail "$1" "the filter '$3' is not true for $2"
}

audit_checks='["go / lint","go / unit","go / integration","go / vulncheck","image / resolve","image / build"]'

# The live version of a managed ruleset: an id, extra API fields, and a different key order.
live_branch() { # id
  jq -c --argjson id "$1" --argjson checks "$audit_checks" '
    .rules |= (map(if .type == "required_status_checks"
        then .parameters.required_status_checks = ([$checks[] | {context: ., integration_id: 15368}] | reverse)
        else . end) | reverse)
    | . + {id: $id, source: "techorionai/constellation-audit", source_type: "Repository",
           node_id: "x", created_at: "2026-01-01", updated_at: "2026-01-02", _links: {self: {href: "x"}},
           current_user_can_bypass: "never"}
    | .rules |= map(. + {ruleset_source: "x", ruleset_id: $id})' "$root/rulesets/base-branch.json"
}
live_tag() { # id
  jq -c --argjson id "$1" '. + {id: $id, source: "x", _links: {}} | .rules |= reverse' "$root/rulesets/release-tags.json"
}
list_entry() { # id, name, target
  jq -n -c --argjson id "$1" --arg name "$2" --arg target "$3" \
    '{id: $id, name: $name, target: $target, source_type: "Repository", source: "x", enforcement: "active", _links: {}}'
}
put_case() { # case folder, repository folder, file name, content
  mkdir -p "$1/$2"
  printf '%s\n' "$4" > "$1/$2/$3"
}
# The list responses have the same shape as the live list response: no conditions and no rules.
list_of() { jq -s -c '.' ; }

# U1. Apply mode. The repository has no rulesets.
c=$work/u1
put_case "$c" default list.json '[]'
run U1 "$c" --repo constellation-audit
expect_code U1 0
expect_calls U1 POST 2
expect_calls U1 PUT 0
expect_out U1 "CREATED constellation-audit constellation-base-branch"
expect_out U1 "CREATED constellation-audit constellation-release-tags"
branch=$(body_of POST repos/techorionai/constellation-audit/rulesets | head -n 1)
tag=$(body_of POST repos/techorionai/constellation-audit/rulesets | tail -n 1)
expect_jq U1 "$branch" '.name == "constellation-base-branch" and .enforcement == "active" and .bypass_actors == []'
expect_jq U1 "$branch" '[.rules[].type] | sort == ["deletion","non_fast_forward","pull_request","required_status_checks"]'
expect_jq U1 "$branch" '.rules[] | select(.type == "pull_request") | .parameters | .allowed_merge_methods == ["merge"] and .required_approving_review_count == 0 and .require_extra_approval_for_unattributed_changes == false and .required_reviewers == [] and .required_review_thread_resolution == false'
expect_jq U1 "$branch" '.rules[] | select(.type == "required_status_checks") | .parameters | .strict_required_status_checks_policy == false and ([.required_status_checks[].integration_id] | unique == [15368]) and ([.required_status_checks[].context] == '"$audit_checks"')'
expect_jq U1 "$tag" '.target == "tag" and .conditions.ref_name.include == ["refs/tags/v*"] and ([.rules[].type] | sort == ["deletion","non_fast_forward","update"])'
# A run for all repositories makes 2 POST calls for each of the 13 repositories.
run U1 "$c"
expect_code U1 0
expect_calls U1 POST 26

# U2. Apply mode. Both managed rulesets exist.
c=$work/u2
put_case "$c" default list.json "$( { list_entry 11 constellation-base-branch branch; list_entry 12 constellation-release-tags tag; } | list_of)"
run U2 "$c" --repo constellation-audit
expect_code U2 0
expect_calls U2 PUT 2
expect_calls U2 POST 0
expect_out U2 "UPDATED constellation-audit constellation-base-branch"
expect_out U2 "UPDATED constellation-audit constellation-release-tags"
expect_jq U2 "$(body_of PUT repos/techorionai/constellation-audit/rulesets/11)" '.name == "constellation-base-branch"'
expect_jq U2 "$(body_of PUT repos/techorionai/constellation-audit/rulesets/12)" '.name == "constellation-release-tags"'

# U3. Apply mode. Two unmanaged rulesets on the default branch and on the release tags.
c=$work/u3
put_case "$c" default list.json "$( { list_entry 21 main branch; list_entry 22 "Restrict updates and Restrict deletions" tag; } | list_of)"
put_case "$c" default get-21.json '{"id":21,"name":"main","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[]}'
put_case "$c" default get-22.json '{"id":22,"name":"Restrict updates and Restrict deletions","target":"tag","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[]}'
run U3 "$c" --repo constellation-audit
expect_code U3 0
expect_calls U3 GET 4
grep -qE "^GET${tab}repos/techorionai/constellation-audit/rulesets/21${tab}" "$log" || fail U3 "no GET of ruleset 21"
grep -qE "^GET${tab}repos/techorionai/constellation-audit/rulesets/22${tab}" "$log" || fail U3 "no GET of ruleset 22"
expect_calls U3 PUT 2
expect_calls U3 POST 0
expect_calls U3 DELETE 0
expect_jq U3 "$(body_of PUT repos/techorionai/constellation-audit/rulesets/21)" '.name == "constellation-base-branch"'
expect_jq U3 "$(body_of PUT repos/techorionai/constellation-audit/rulesets/22)" '.name == "constellation-release-tags"'
expect_out U3 "ADOPTED main"
expect_out U3 "ADOPTED Restrict updates and Restrict deletions"

# U4. Apply mode. An unrelated unmanaged ruleset exists.
c=$work/u4
put_case "$c" default list.json "$( list_entry 31 "Release branches" branch | list_of)"
put_case "$c" default get-31.json '{"id":31,"name":"Release branches","target":"branch","conditions":{"ref_name":{"include":["refs/heads/release/*"],"exclude":[]}},"rules":[]}'
run U4 "$c" --repo constellation-audit
expect_code U4 0
expect_out U4 'WARNING constellation-audit: the unmanaged ruleset "Release branches" is not changed'
expect_calls U4 POST 2
expect_calls U4 PUT 0
expect_calls U4 DELETE 0

# U5. Check mode. The live rulesets are equal to the desired bodies, with extra fields and other order.
c=$work/u5
put_case "$c" default list.json "$( { list_entry 11 constellation-base-branch branch; list_entry 12 constellation-release-tags tag; } | list_of)"
put_case "$c" default get-11.json "$(live_branch 11)"
put_case "$c" default get-12.json "$(live_tag 12)"
run U5 "$c" --check --repo constellation-audit
expect_code U5 0
expect_out U5 "OK constellation-audit constellation-base-branch"
expect_out U5 "OK constellation-audit constellation-release-tags"
expect_calls U5 POST 0
expect_calls U5 PUT 0
expect_calls U5 DELETE 0

# U6. Check mode. The live branch ruleset has drift in many fields.
c=$work/u6
put_case "$c" default list.json "$( { list_entry 11 constellation-base-branch branch; list_entry 12 constellation-release-tags tag; } | list_of)"
put_case "$c" default get-11.json "$(live_branch 11 | jq -c '
  .bypass_actors = [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}]
  | .rules |= map(
      if .type == "required_status_checks" then
        .parameters.strict_required_status_checks_policy = true
        | .parameters.required_status_checks |= .[1:]
      elif .type == "pull_request" then
        .parameters.require_extra_approval_for_unattributed_changes = true
        | .parameters.required_reviewers = [{reviewer: {id: 1, type: "Team"}, file_patterns: ["*"], minimum_approvals: 1}]
      else . end)')"
put_case "$c" default get-12.json "$(live_tag 12)"
run U6 "$c" --check --repo constellation-audit
expect_code U6 1
expect_out U6 "DRIFT constellation-audit constellation-base-branch"
expect_out U6 "bypass_actors"
expect_out U6 "rules.pull_request"
expect_out U6 "rules.required_status_checks"
expect_out U6 "OK constellation-audit constellation-release-tags"
expect_calls U6 POST 0
expect_calls U6 PUT 0
# A drift in a single parameter is found.
put_case "$c" default get-11.json "$(live_branch 11 | jq -c '.rules |= map(if .type == "required_status_checks" then .parameters.strict_required_status_checks_policy = true else . end)')"
run U6 "$c" --check --repo constellation-audit
expect_code U6 1
expect_out U6 "DRIFT constellation-audit constellation-base-branch rules.required_status_checks"
expect_no_out U6 "bypass_actors"

# U7. Check mode. No managed ruleset and nothing to adopt.
c=$work/u7
put_case "$c" default list.json '[]'
run U7 "$c" --check --repo constellation-audit
expect_code U7 1
expect_out U7 "DRIFT constellation-audit constellation-base-branch missing"
expect_out U7 "DRIFT constellation-audit constellation-release-tags missing"
expect_calls U7 POST 0
expect_calls U7 PUT 0
expect_calls U7 DELETE 0

# U8. The option --repo.
run U8 "$work/u1" --repo constellation-audit
expect_code U8 0
if grep -E "^[A-Z]+${tab}repos/techorionai/" "$log" | grep -vqF 'repos/techorionai/constellation-audit/'; then
  fail U8 "a call is for another repository"
fi
run U8 "$work/u1" --repo unknown-repo
expect_code U8 2
expect_out U8 "unknown-repo"
[ ! -s "$log" ] || fail U8 "gh was called for an unknown repository"

# U9. A tool is missing, and an unknown option. The shell builtins find the tool, so PATH has no other command.
empty=$work/empty
mkdir -p "$empty"
total=$((total + 1))
log=$work/U9.log
: > "$log"
code=0
out=$(FAKE_GH_LOG=$log FAKE_GH_CASE=$work/u1 PATH="$empty" "$BASH" "$script" 2>&1) || code=$?
expect_code U9 2
expect_out U9 "gh"
code=0
out=$(FAKE_GH_LOG=$log FAKE_GH_CASE=$work/u1 PATH="$bin" "$BASH" "$script" 2>&1) || code=$?
expect_code U9 2
expect_out U9 "jq"
[ ! -s "$log" ] || fail U9 "gh was called with a missing tool"
run U9 "$work/u1" --unknown
expect_code U9 2
expect_out U9 "Usage"
run U9 "$work/u1" --repo
expect_code U9 2

# U10. A bad repositories.json. The test runs a copy of the script in a temporary tree.
check_config() { # id, jq filter that changes the file, expected text
  local tree=$work/tree-$1
  rm -rf "$tree"
  mkdir -p "$tree/scripts" "$tree/rulesets"
  cp "$script" "$tree/scripts/"
  cp "$root"/rulesets/base-branch.json "$root"/rulesets/release-tags.json "$tree/rulesets/"
  jq -c "$2" "$root/rulesets/repositories.json" > "$tree/rulesets/repositories.json"
  total=$((total + 1))
  log=$work/$1.log
  : > "$log"
  code=0
  out=$(FAKE_GH_LOG=$log FAKE_GH_CASE=$work/u1 PATH="$bin:$real_path" bash "$tree/scripts/apply-rulesets.sh" 2>&1) || code=$?
  expect_code "$1" 2
  expect_out "$1" "$3"
  [ ! -s "$log" ] || fail "$1" "gh was called"
}
check_config U10 '.owner = ""' "owner"
check_config U10 '.repositories += [.repositories[0]]' "not unique"
check_config U10 '.repositories[0].required_checks = []' "no required checks"

# U11. HTTP 403 for the first repository. The script continues with the next repository.
c=$work/u11
put_case "$c" default list.json '[]'
mkdir -p "$c/constellation-audit"
: > "$c/constellation-audit/fail"
run U11 "$c"
expect_code U11 1
expect_out U11 "ERROR constellation-audit"
expect_out U11 "CREATED constellation-backup constellation-base-branch"
expect_calls U11 DELETE 0
for f in "$work"/*.log; do
  if grep -qE "^DELETE${tab}" "$f"; then fail U11 "a DELETE call in $f"; fi
done

# U13. Apply mode. Two unmanaged branch rulesets on the default branch, and no managed ruleset.
c=$work/u13
put_case "$c" default list.json "$( { list_entry 41 main branch; list_entry 42 "Other main" branch; } | list_of)"
put_case "$c" default get-41.json '{"id":41,"name":"main","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[]}'
put_case "$c" default get-42.json '{"id":42,"name":"Other main","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"rules":[]}'
run U13 "$c" --repo constellation-audit
expect_code U13 1
expect_out U13 "ERROR constellation-audit constellation-base-branch"
expect_out U13 '"main" (id 41)'
expect_out U13 '"Other main" (id 42)'
expect_calls U13 PUT 0
expect_calls U13 POST 1
expect_out U13 "CREATED constellation-audit constellation-release-tags"

# U14. Apply mode. An unmanaged ruleset has the managed pattern and other patterns. The script adopts none.
c=$work/u14
put_case "$c" default list.json "$( list_entry 51 legacy branch | list_of)"
put_case "$c" default get-51.json '{"id":51,"name":"legacy","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH","refs/heads/release/*"],"exclude":[]}},"rules":[]}'
run U14 "$c" --repo constellation-audit
expect_code U14 1
expect_out U14 '"legacy" (id 51)'
expect_no_out U14 "ADOPTED"
expect_calls U14 PUT 0
expect_calls U14 DELETE 0
# An unmanaged ruleset with the managed pattern and an exclude list is not adopted either.
put_case "$c" default get-51.json '{"id":51,"name":"legacy","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":["refs/heads/x"]}},"rules":[]}'
run U14 "$c" --repo constellation-audit
expect_code U14 1
expect_no_out U14 "ADOPTED"
expect_calls U14 PUT 0

# U15. Two rulesets have the managed name. The script writes nothing for this ruleset and exits with 1.
c=$work/u15
put_case "$c" default list.json "$( { list_entry 61 constellation-base-branch branch; list_entry 62 constellation-base-branch branch; } | list_of)"
run U15 "$c" --check --repo constellation-audit
expect_code U15 1
expect_out U15 "2 rulesets have this name"
run U15 "$c" --repo constellation-audit
expect_code U15 1
expect_out U15 "2 rulesets have this name"
expect_calls U15 PUT 0

# U16. Check mode. The live arrays are in another order than the desired arrays.
c=$work/u16
put_case "$c" default list.json "$( { list_entry 11 constellation-base-branch branch; list_entry 12 constellation-release-tags tag; } | list_of)"
tmp_want=$work/u16-base.json
jq -c '.rules |= map(if .type == "pull_request" then .parameters.allowed_merge_methods = ["merge","squash"] else . end)' "$root/rulesets/base-branch.json" > "$tmp_want"
tree=$work/tree-u16
mkdir -p "$tree/scripts" "$tree/rulesets"
cp "$script" "$tree/scripts/"
cp "$tmp_want" "$tree/rulesets/base-branch.json"
cp "$root"/rulesets/release-tags.json "$root"/rulesets/repositories.json "$tree/rulesets/"
put_case "$c" default get-11.json "$(live_branch 11 | jq -c '.rules |= map(if .type == "pull_request" then .parameters.allowed_merge_methods = ["squash","merge"] else . end)')"
put_case "$c" default get-12.json "$(live_tag 12)"
total=$((total + 1))
log=$work/U16.log
: > "$log"
code=0
out=$(FAKE_GH_LOG=$log FAKE_GH_CASE=$c PATH="$bin:$real_path" bash "$tree/scripts/apply-rulesets.sh" --check --repo constellation-audit 2>&1) || code=$?
expect_code U16 0
expect_out U16 "OK constellation-audit constellation-base-branch"
expect_calls U16 PUT 0

echo "Tests: $total, failures: $failures"
[ "$failures" -eq 0 ]
