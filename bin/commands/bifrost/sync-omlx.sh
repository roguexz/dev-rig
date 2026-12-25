# ldx-bifrost module: sync-omlx: oMLX model/provider discovery and merge.
# Sourced by bin/commands/ldx-bifrost; shared constants and helpers live in
# bin/commands/bifrost/common.sh. Not executable on its own.

# ---------------------------------------------------------------------------
# sync-omlx
# ---------------------------------------------------------------------------

sync_omlx_models() {
    require_command "kubectl"
    require_command "jq"

    local dry_run=false
    for arg in "$@"; do
        case "$arg" in
            --dry-run) dry_run=true ;;
            *) fatal "Unknown option for sync-omlx: $arg" ;;
        esac
    done

    local namespace="$NAMESPACE"
    local settings_file="${HOME}/.omlx/settings.json"

    if [ ! -f "$settings_file" ]; then
        fatal "omlx settings file not found at: $settings_file"
    fi

    if ! get_providers_fragment >/dev/null && ! kubectl get deployment bifrost -n "$namespace" >/dev/null 2>&1; then
        fatal "Bifrost is not installed. Run 'install' first."
    fi

    local omlx_port omlx_api_key omlx_skip_verify
    omlx_port=$(jq -r '.server.port // 5033' "$settings_file")
    omlx_api_key=$(jq -r '.auth.api_key // ""' "$settings_file")
    omlx_skip_verify=$(jq -r '.auth.skip_api_key_verification // false' "$settings_file")

    local omlx_base="http://localhost:${omlx_port}"
    log_info "omlx server: ${omlx_base} (skip_api_key_verification=${omlx_skip_verify})"

    # --- Fetch omlx models ---
    log_info "Fetching models from omlx..."
    local omlx_models_raw
    if [ "$omlx_skip_verify" = "true" ]; then
        omlx_models_raw=$(curl -sS "${omlx_base}/v1/models" 2>&1) || fatal "Failed to fetch models from omlx at ${omlx_base}/v1/models: ${omlx_models_raw}"
    else
        omlx_models_raw=$(curl -sS -H "Authorization: Bearer ${omlx_api_key}" "${omlx_base}/v1/models" 2>&1) || fatal "Failed to fetch models from omlx at ${omlx_base}/v1/models: ${omlx_models_raw}"
    fi

    if [ -z "$omlx_models_raw" ]; then
        fatal "Failed to fetch models from omlx at ${omlx_base}/v1/models (empty response)"
    fi

    # Extract model IDs. Helper/non-LLM models are dropped by name; decision
    # models (model_type "decision": clef-flash, openjev, d3, ...) answer
    # /v1/systemone and /v1/decisions, not chat, so they are collected
    # separately and synced as their own provider below, never into the chat
    # model list.
    local omlx_models=() omlx_decision_models=()
    while IFS=$'\t' read -r model_id model_type; do
        case "$model_id" in
            MarkItDown|nomicai-modernbert) continue ;;
        esac
        if [ "$model_type" = "decision" ]; then
            [ -n "$model_id" ] && omlx_decision_models+=("$model_id")
            continue
        fi
        [ -n "$model_id" ] && omlx_models+=("$model_id")
    done < <(echo "$omlx_models_raw" | jq -r '.data[] | [.id, .model_type] | @tsv')

    if [ ${#omlx_models[@]} -eq 0 ]; then
        fatal "No omlx models found at ${omlx_base}/v1/models"
    fi
    log_info "Found ${#omlx_models[@]} omlx chat models, ${#omlx_decision_models[@]} decision models"

    # The key's models field is this explicit list, not ["*"]: Bifrost filters
    # the provider's /v1/models listing by it, so decision models and helpers
    # stay out of the list clients see. Trade-off: new oMLX models need a
    # re-sync before they are routable.
    local omlx_models_json='[]' omlx_decision_models_json='[]'
    [ ${#omlx_models[@]} -gt 0 ] && omlx_models_json=$(printf '%s\n' "${omlx_models[@]}" | jq -R . | jq -sc .)
    [ ${#omlx_decision_models[@]} -gt 0 ] && omlx_decision_models_json=$(printf '%s\n' "${omlx_decision_models[@]}" | jq -R . | jq -sc .)

    # --- Generate the providers.omlx fragment ---
    # The gateway reaches omlx on the host via host.docker.internal (Rancher
    # Desktop resolves it to the macOS host for pods). omlx is OpenAI-compatible
    # so we configure it as a custom provider with base_provider_type: "openai".
    #
    # In Bifrost, models are referenced as "provider/model" (e.g. "omlx/qwen-blend")
    # for routing. The OpenCode harness configures them with the "bifrost-" config
    # key prefix (e.g. "bifrost/bifrost-qwen-blend") to distinguish them from
    # direct omlx models, while the wire id sent to Bifrost stays "omlx/<model-id>".
    # base_url must not include /v1; Bifrost appends the path itself.
    # This provider is chat-only; decision models get their own provider below.
    local omlx_upstream="http://host.docker.internal:${omlx_port}"

    # Build the providers fragment. The key's models field carries the filtered
    # discovery list (see above); oMLX model IDs are used as-is on the wire.
    local providers_fragment
    if [ "$omlx_skip_verify" = "true" ] || [ -z "$omlx_api_key" ]; then
        # No API key needed.
        providers_fragment=$(jq -n \
            --arg base_url "$omlx_upstream" \
            --argjson omlx_models "$omlx_models_json" \
            '{
              "omlx": {
                "custom_provider_config": {
                  "base_provider_type": "openai",
                  "allowed_requests": {
                    "chat_completion": true,
                    "chat_completion_stream": true,
                    "list_models": true
                  }
                },
                "network_config": {
                  "base_url": $base_url,
                  "insecure_skip_verify": false,
                  "allow_private_network": true,
                  "retry_backoff_initial": 500,
                  "retry_backoff_max": 5000
                },
                "keys": [
                  {
                    "name": "omlx-primary",
                    "value": "",
                    "models": $omlx_models,
                    "weight": 1.0
                  }
                ]
              }
            }')
    else
        # API key needed; reference it from the runtime Secret.
        providers_fragment=$(jq -n \
            --arg base_url "$omlx_upstream" \
            --argjson omlx_models "$omlx_models_json" \
            '{
              "omlx": {
                "custom_provider_config": {
                  "base_provider_type": "openai",
                  "allowed_requests": {
                    "chat_completion": true,
                    "chat_completion_stream": true,
                    "list_models": true
                  }
                },
                "network_config": {
                  "base_url": $base_url,
                  "insecure_skip_verify": false,
                  "allow_private_network": true,
                  "retry_backoff_initial": 500,
                  "retry_backoff_max": 5000
                },
                "keys": [
                  {
                    "name": "omlx-primary",
                    "value": "env.OMLX_API_KEY",
                    "models": $omlx_models,
                    "weight": 1.0
                  }
                ]
              }
            }')
    fi

    # --- Generate the providers.omlx-decisions fragment (when decision models exist) ---
    # Decision models route through their own provider on the "typesafe" base so
    # they never appear in the chat model listing: Bifrost filters /v1/models by
    # the key's models list, and list_models is off here. The typesafe base
    # forwards /v1/decisions, /openai/v1/decisions and /typesafe/v1/systemone to
    # oMLX's decisions endpoints, translating shapes per route. External name is
    # "omlx-decisions/<model-id>", matching the "provider/<model-id>" convention
    # used by the chat provider.
    local decisions_fragment='null'
    if [ ${#omlx_decision_models[@]} -gt 0 ]; then
        local decisions_key_value='""'
        if [ "$omlx_skip_verify" != "true" ] && [ -n "$omlx_api_key" ]; then
            decisions_key_value='"env.OMLX_API_KEY"'
        fi
        decisions_fragment=$(jq -n \
            --arg base_url "$omlx_upstream" \
            --argjson omlx_decision_models "$omlx_decision_models_json" \
            --argjson key_value "$decisions_key_value" \
            '{
              "omlx-decisions": {
                "custom_provider_config": {
                  "base_provider_type": "typesafe",
                  "allowed_requests": {
                    "decisions": true,
                    "list_models": false
                  }
                },
                "network_config": {
                  "base_url": $base_url,
                  "insecure_skip_verify": false,
                  "allow_private_network": true,
                  "retry_backoff_initial": 500,
                  "retry_backoff_max": 5000
                },
                "keys": [
                  {
                    "name": "omlx-decisions-primary",
                    "value": $key_value,
                    "models": $omlx_decision_models,
                    "weight": 1.0
                  }
                ]
              }
            }')
    fi

    if [ "$decisions_fragment" != "null" ]; then
        providers_fragment=$(jq -n --argjson a "$providers_fragment" --argjson b "$decisions_fragment" '$a + $b')
    fi

    if [ "$dry_run" = true ]; then
        log_info "Dry run - generated config would be:"
        printf '%s\n' "$providers_fragment" | jq .
        return 0
    fi

    # --- Store the oMLX API key (if any) in the shared runtime Secret ---
    if [ "$omlx_skip_verify" != "true" ] && [ -n "$omlx_api_key" ]; then
        put_secret "OMLX_API_KEY=${omlx_api_key}"
    fi

    # LLM routes always enforce virtual client keys; make sure one exists so
    # the rendered config carries the vk.
    ensure_api_key

    log_info "Writing oMLX provider config to ConfigMap ${BIFROST_PROVIDERS_CM}..."
    kubectl create configmap "$BIFROST_PROVIDERS_CM" -n "$namespace" \
        --from-literal=providers.json="$providers_fragment" \
        --dry-run=client -o yaml | kubectl apply -f -

    apply_config

    log_info "Restarting Bifrost to pick up the new provider config..."
    rollout_bifrost

    log_info "Sync complete. oMLX is now configured as provider 'omlx' (models referenced as 'omlx/<model-id>')."
    if [ "$decisions_fragment" != "null" ]; then
        log_info "Decision models are provider 'omlx-decisions' (referenced as 'omlx-decisions/<model-id>')."
    fi
}
