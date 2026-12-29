#!/usr/bin/env bats
# Unit tests for scripts/build_context: the service and link inputs it hands to
# OpenTofu. np is stubbed; nothing reaches GCP or nullplatform.

bats_require_minimum_version 1.5.0

setup() {
  export SCRIPT="$BATS_TEST_DIRNAME/../scripts/build_context"
  export SERVICE_PATH="$BATS_TEST_DIRNAME/.."
  export VALUES="$BATS_TEST_TMPDIR/values.yaml"
  printf 'project_id: "acme-project"\nlocation: "us-east1"\ntfstate_bucket: "acme-tfstate"\n' > "$VALUES"
  np() { echo '{"results":[]}'; }
  export -f np
  export SERVICE='{"id":"3f887d63-bed5-4dbb-a522-861c854cfd6d","slug":"Monthly Reports","attributes":{}}'
}

# Runs build_context with $CONTEXT and prints the tofu variables it exported.
tofu_vars() {
  bash -c 'source "$SCRIPT" >/dev/null && echo "$TOFU_VARIABLES"'
}
link_prefix() {
  bash -c 'source "$SCRIPT" >/dev/null && echo "prefix=[$LINK_PATH_PREFIX]"'
}

service_context() { export CONTEXT="{\"type\":\"create\",\"service\":$SERVICE,\"parameters\":$1}"; }
link_context() {
  export ACTION_SOURCE=link
  export CONTEXT="{\"type\":\"create\",\"service\":$SERVICE,\"link\":{\"id\":\"l-1\",\"entity_nrn\":\"organization=1:account=2:namespace=3:application=123\",\"dimensions\":{\"environment\":\"development\"},\"attributes\":$1},\"parameters\":$1}"
}

@test "service: the bucket is named after the service slug" {
  service_context '{}'
  run tofu_vars
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .bucket_name)" = "np-gcs-monthly-reports-3f887d63" ]
}

@test "service: public access prevention defaults to enforced" {
  service_context '{}'
  run tofu_vars
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .public_access_prevention)" = "enforced" ]
}

@test "service: public access prevention can defer to the policy (inherited)" {
  service_context '{"public_access_prevention":"inherited"}'
  run tofu_vars
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .public_access_prevention)" = "inherited" ]
}

@test "service: an unknown public access prevention value fails" {
  service_context '{"public_access_prevention":"public"}'
  run tofu_vars
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid public_access_prevention"* ]]
}

@test "link: no path_prefix means the whole bucket" {
  link_context '{"access_level":"read"}'
  run --separate-stderr link_prefix
  [ "$status" -eq 0 ]
  [ "$output" = "prefix=[]" ]
}

@test "link: a path_prefix is passed on" {
  link_context '{"access_level":"read-write","path_prefix":"uploads/"}'
  run --separate-stderr link_prefix
  [ "$status" -eq 0 ]
  [ "$output" = "prefix=[uploads/]" ]
}

@test "link: a path_prefix with a quote is refused (it goes into an IAM condition)" {
  link_context "{\"path_prefix\":\"up')||true||('\"}"
  run link_prefix
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid path_prefix"* ]]
}

@test "link: a path_prefix starting with / or containing .. is refused" {
  for p in "/uploads/" "a/../b"; do
    link_context "{\"path_prefix\":\"$p\"}"
    run link_prefix
    [ "$status" -ne 0 ]
  done
}

@test "link: a path_prefix longer than 512 characters is refused" {
  link_context "{\"path_prefix\":\"$(printf 'a%.0s' $(seq 1 513))\"}"
  run link_prefix
  [ "$status" -ne 0 ]
}

# --- link: identities per scope ---------------------------------------------
# np stub: scope list from MOCK_SCOPES, scope read from MOCK_SCOPE, service read
# from MOCK_SERVICES (an object keyed by service id).

np_scopes_stub() {
  np() {
    case "$1 $2" in
      "scope list") echo "${MOCK_SCOPES:-[]}" ;;
      "scope read") echo "${MOCK_SCOPE:-{\}}" ;;
      "service read")
        local id="${4:-}"
        echo "${MOCK_SERVICES:-{\}}" | jq -c --arg id "$id" '.[$id] // {"attributes":{}}' ;;
      *) echo '{"results":[]}' ;;
    esac
  }
  export -f np
}

identities() {
  bash -c 'source "$SCRIPT" >/dev/null && jq -nc --argjson w "$WORKLOAD_IDENTITIES" "{w: \$w}"'
}

scope_link_context() { # <scope id>
  export ACTION_SOURCE=link
  export CONTEXT="{\"type\":\"create\",\"service\":$SERVICE,\"link\":{\"id\":\"l-2\",\"entity_nrn\":\"organization=1:account=2:namespace=3:application=123:scope=$1\",\"attributes\":{}},\"parameters\":{}}"
}

@test "link to dimensions: each matching scope with its own identity is granted" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}},
                       {"id":12,"status":"active","instance_id":"svc-12","dimensions":{"environment":"Development","country":"ar"}},
                       {"id":13,"status":"active","instance_id":"svc-13","dimensions":{"environment":"production"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-11"}}},
                         "svc-12":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-12"}}},
                         "svc-13":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-13"}}}}'
  link_context '{}'
  run identities
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -c '[.w[].service_account]')" = '["np-scope-11","np-scope-12"]' ]
}

@test "link to dimensions: deleted and deleting scopes are left out" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"deleting","instance_id":"svc-11","dimensions":{"environment":"development"}},
                       {"id":12,"status":"active","instance_id":"svc-12","dimensions":{"environment":"development"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-11"}}},
                         "svc-12":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-12"}}}}'
  link_context '{}'
  run identities
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -c '[.w[].service_account]')" = '["np-scope-12"]' ]
}

@test "link to dimensions: a scope that has published no identity is left out with a warning" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}},
                       {"id":12,"status":"active","instance_id":"svc-12","dimensions":{"environment":"development"}},
                       {"id":14,"status":"active","dimensions":{"environment":"development"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-11"}}}}'
  link_context '{}'
  run bash -c 'source "$SCRIPT" 2>&1 >/dev/null; jq -nc --argjson w "$WORKLOAD_IDENTITIES" "{w: \$w}"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"scope(s) 12 14 of link"* ]]
  [ "$(echo "$output" | tail -1 | jq -c '[.w[].service_account]')" = '["np-scope-11"]' ]
}

@test "link to dimensions: scopes sharing an identity are granted it once" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}},
                       {"id":12,"status":"active","instance_id":"svc-12","dimensions":{"environment":"development"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"apps","name":"np-123-development"}}},
                         "svc-12":{"attributes":{"scope_identity":{"namespace":"apps","name":"np-123-development"}}}}'
  link_context '{}'
  run identities
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -c .w)" = '[{"namespace":"apps","service_account":"np-123-development"}]' ]
}

@test "link to dimensions: with no scope yet nothing is granted and the link warns" {
  np_scopes_stub
  export MOCK_SCOPES='[]'
  link_context '{}'
  run bash -c 'source "$SCRIPT" 2>&1 >/dev/null; jq -nc --argjson w "$WORKLOAD_IDENTITIES" "{w: \$w}"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"covers no scope with an identity yet"* ]]
  [ "$(echo "$output" | tail -1 | jq -c .w)" = '[]' ]
}

@test "link to a scope: only that scope is granted, whatever its environment" {
  np_scopes_stub
  export MOCK_SCOPE='{"id":21,"application_id":123,"status":"active","instance_id":"svc-21","dimensions":{"environment":"production"}}'
  export MOCK_SERVICES='{"svc-21":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-21"}}}}'
  scope_link_context 21
  run identities
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -c .w)" = '[{"namespace":"nullplatform","service_account":"np-scope-21"}]' ]
}

@test "link to a scope of another application is refused" {
  np_scopes_stub
  export MOCK_SCOPE='{"id":21,"application_id":999,"status":"active","instance_id":"svc-21","dimensions":{"environment":"production"}}'
  export MOCK_SERVICES='{"svc-21":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"np-scope-21"}}}}'
  scope_link_context 21
  run identities
  [ "$status" -ne 0 ]
  [[ "$output" == *"belongs to application '999', not 123"* ]]
}

@test "link: a scope_identity that is not a Kubernetes name is refused" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"nullplatform","name":"Not A Name"}}}}'
  link_context '{}'
  run identities
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not a Kubernetes service account"* ]]
}

@test "link: a scope_identity in a system namespace is refused" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}}]'
  export MOCK_SERVICES='{"svc-11":{"attributes":{"scope_identity":{"namespace":"kube-system","name":"np-scope-11"}}}}'
  link_context '{}'
  run identities
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to grant a system namespace"* ]]
}

@test "link: a scope_identity named for another scope or application is refused" {
  np_scopes_stub
  export MOCK_SCOPES='[{"id":11,"status":"active","instance_id":"svc-11","dimensions":{"environment":"development"}}]'
  for name in np-scope-99 np-456-development orders-runtime; do
    export MOCK_SERVICES="{\"svc-11\":{\"attributes\":{\"scope_identity\":{\"namespace\":\"nullplatform\",\"name\":\"$name\"}}}}"
    link_context '{}'
    run identities
    [ "$status" -ne 0 ]
    [[ "$output" == *"refusing to grant it"* ]]
  done
}

@test "link: an unlink resolves no identity" {
  np_scopes_stub
  export ACTION_SOURCE=link
  export CONTEXT="{\"type\":\"delete\",\"service\":$SERVICE,\"link\":{\"id\":\"l-3\",\"entity_nrn\":\"organization=1:account=2:namespace=3:application=123\",\"dimensions\":{\"environment\":\"development\"},\"attributes\":{}},\"parameters\":{}}"
  run identities
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -c .w)" = '[]' ]
}
