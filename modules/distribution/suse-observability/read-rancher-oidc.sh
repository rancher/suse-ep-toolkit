#!/usr/bin/env bash
set -euo pipefail

kubeconfig=$1
deadline=$((SECONDS + 120))

wait_for_field() {
  local field=$1
  local remaining value
  shift

  while (( (remaining = deadline - SECONDS) > 0 )); do
    if ! value=$(kubectl --kubeconfig "$kubeconfig" --request-timeout="${remaining}s" \
      get --ignore-not-found "$@"); then
      printf 'Could not read %s.\n' "$field" >&2
      return 1
    fi
    if [[ -n "$value" ]]; then
      printf '%s' "$value"
      return 0
    fi
    sleep 2
  done

  printf 'Timed out waiting for %s.\n' "$field" >&2
  return 1
}

client_id=$(wait_for_field "status.clientID on OIDCClient oidc-observability" \
  oidcclients.management.cattle.io/oidc-observability -o 'jsonpath={.status.clientID}')
client_secret_base64=$(wait_for_field "client-secret-1 on Secret $client_id in cattle-oidc-client-secrets" \
  "secret/$client_id" -n cattle-oidc-client-secrets -o 'jsonpath={.data.client-secret-1}')

# Keep both values safe to put in JSON. Kubernetes already base64-encodes Secret data.
client_id_base64=$(printf '%s' "$client_id" | base64 | tr -d '\r\n')
printf '{"client_id_base64":"%s","client_secret_base64":"%s"}\n' \
  "$client_id_base64" "$client_secret_base64"
