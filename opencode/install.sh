#!/usr/bin/env bash
#
# install.sh - Install OpenCode configuration
#
# Symlinks CLAUDE.md from carrybag-lite/claude/ into ~/.config/opencode/AGENTS.md,
# links plugin-installed Claude Code skills into ~/.config/opencode/skills/, and
# merges a single provider config — described entirely by environment variables —
# into the global OpenCode config (~/.config/opencode/opencode.json). There are
# no hardcoded providers: the id, label, endpoint, API key, model list, and
# plugin list all come from the environment, so a fresh run reproduces whatever
# the machine's .env.local describes.
#
# Provider configuration (all optional unless marked required):
#   OPENCODE_PROVIDER_ID      provider id, the JSON key under "providers" (REQUIRED)
#   OPENCODE_PROVIDER_LABEL   human-readable label; the provider "name" is
#                            "<label> (<host:port>)". Defaults to OPENCODE_PROVIDER_ID.
#   OPENCODE_ENDPOINT         provider base URL. Defaults to the LOCAL_ENDPOINT /
#                            OLLAMA_HOST / ~/.config/ollama_host chain, then localhost:11434.
#   OPENCODE_API_KEY           written into settings.apiKey; the key is omitted when unset.
#   OPENCODE_MODELS            space-separated model allowlist. When unset, every model
#                            the endpoint serves is written.
#   OPENCODE_PLUGINS            space-separated plugin package names → "plugins" array;
#                            the key is omitted when unset.
#   OPENCODE_LOCAL_MODEL       preferred default model, used for the agent/command
#                            frontmatter "model:" line.
#   OPENCODE_CONTEXT_LIMIT     per-model context window (tokens); an explicit value beats
#                            a preserved limit.context and the built-in default (131072).
#   OPENCODE_OUTPUT_LIMIT      per-model output window (tokens); default 32768.
#
# The generated config carries no top-level "model" key: each model's "name" is the
# bare model id, and OpenCode picks the default itself.
#
# .env.local (gitignored) is sourced before the limit defaults so it can override
# them (Issue #92).
#
# Parallel architecture (Issue #32): Claude Code owns ~/.claude/ (settings.json,
# hooks, marketplace, statusline). OpenCode owns ~/.config/opencode/ (provider
# config, agents, commands, MCP, skills). Both share CLAUDE.md → AGENTS.md and
# ~/.claude/skills/. OpenCode does not read or modify Claude Code's config, and
# vice versa.
#
# Backs up any existing file before replacing it; running twice is idempotent.
# Keys the script does not manage are preserved, as are hand-edited limit.context
# values (an explicit OPENCODE_CONTEXT_LIMIT wins); comments are stripped before
# parsing.
#
# Author: Alister Lewis-Bowen <alister@lewis-bowen.org>
# Version: 4.0.0
# Date: 2026-12-31
# License: MIT
#
# Usage: ./opencode/install.sh
#   OPENCODE_PROVIDER_ID=<id> OPENCODE_ENDPOINT=<url> ./opencode/install.sh
#   OPENCODE_MODELS="<m1 m2>" ./opencode/install.sh        # restrict the model list
#   HINDSIGHT_URL=<url> ./opencode/install.sh               # enable Hindsight MCP
#
# Dependencies: bash 4.0+, curl, jq, md5 (or shasum); optional: pfb
#
# Exit codes:
#   0 - Success
#   1 - Source file, curl or jq not found
#   2 - Existing OpenCode config could not be parsed

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(realpath "$SCRIPT_DIR" 2>/dev/null || printf '%s' "$SCRIPT_DIR")"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
OPENCODE_DIR="$HOME/.config/opencode"
CLAUDE_PLUGIN_CACHE="$HOME/.claude/plugins/cache"
SOURCE="$REPO_DIR/claude/CLAUDE.md"
AGENTS_DIR="$OPENCODE_DIR/agents"
COMMANDS_DIR="$OPENCODE_DIR/commands"
CONFIG_JSON="$OPENCODE_DIR/opencode.json"
AGENTS_LINK="$OPENCODE_DIR/AGENTS.md"
OLLAMA_HOST_FILE="$HOME/.config/ollama_host"

# Source machine-specific overrides from .env.local (gitignored) *before* the
# limit defaults below, so a .env.local value of OPENCODE_CONTEXT_LIMIT /
# OPENCODE_OUTPUT_LIMIT overrides the built-in default (Issue #92). Also sets
# HINDSIGHT_MCP_URL_DEFAULT for bootstrap_mcp() below.
_env_file="$(dirname "$(dirname "${BASH_SOURCE[0]}")")/.env.local"
if [[ -r "$_env_file" ]]; then
    # shellcheck source=/dev/null
    source "$_env_file"
fi

CONTEXT_LIMIT="${OPENCODE_CONTEXT_LIMIT:-131072}"
OUTPUT_LIMIT="${OPENCODE_OUTPUT_LIMIT:-32768}"
CURL_TIMEOUT=5

# The provider is not hardcoded: id, label, endpoint, API key, model list, and
# plugin list all come from the environment. These globals are stashed after one
# probe so the agent/command bootstrap and the config write reuse them instead of
# querying the server twice.
PROVIDER_JSON="{}" # the built provider block for ~/.config/opencode/opencode.json
RESOLVED_MODEL=""  # "provider/model" picked for the agent/command frontmatter
# The current opencode.json, read lazily once and shared by build_provider() and the
# model pick so a run parses the file a single time.
EXISTING_CONFIG=""

type pfb >/dev/null 2>&1 || pfb() { echo "$2"; }

backup_if_exists() {
    local file="$1" backup
    if [[ -f "$file" && ! -L "$file" ]]; then
        backup="${file}.backup.$(date +"%Y%m%d%H%M%S")"
        pfb info "  Backing up existing $(basename "$file") to $(basename "$backup")"
        mv "$file" "$backup"
    fi
}

normalize_endpoint() {
    local url="${1%/}"
    [[ "$url" == http://* || "$url" == https://* ]] || url="http://$url"
    [[ "$url" == */v1 ]] || url="$url/v1"
    printf '%s' "$url"
}

# Resolve the provider endpoint, in order of precedence:
#   OPENCODE_ENDPOINT, LOCAL_ENDPOINT, OLLAMA_HOST, ~/.config/ollama_host,
#   then localhost:11434. The result is normalised to a "<scheme>://<host:port>/v1" URL.
# @return 0
resolve_endpoint() {
    local raw
    if [[ -n "${OPENCODE_ENDPOINT:-}" ]]; then
        raw="$OPENCODE_ENDPOINT"
    elif [[ -n "${LOCAL_ENDPOINT:-}" ]]; then
        raw="$LOCAL_ENDPOINT"
    elif [[ -n "${OLLAMA_HOST:-}" ]]; then
        raw="$OLLAMA_HOST"
    elif [[ -r "$OLLAMA_HOST_FILE" && -s "$OLLAMA_HOST_FILE" ]]; then
        raw="$(<"$OLLAMA_HOST_FILE")"
    else
        raw="localhost:11434"
    fi
    normalize_endpoint "$raw"
}

list_models() {
    curl -s --max-time "$CURL_TIMEOUT" "$1/models" 2>/dev/null \
        | jq -r '.data[]?.id // empty' 2>/dev/null || true
}

model_context_length() {
    curl -s --max-time "$CURL_TIMEOUT" "${1%/v1}/api/show" -d "{\"model\":\"$2\"}" 2>/dev/null \
        | jq -r '.model_info | to_entries[] | select(.key | endswith(".context_length")) | .value' 2>/dev/null \
        | head -1 || true
}

# Build the provider block for opencode.json from the environment and the models the
# endpoint serves. Positional args: <endpoint> <provider_id> <label> [model...]. The
# provider "name" is "<label> (<host:port>)"; each model's "name" is its bare id.
# settings.apiKey is written only when OPENCODE_API_KEY is set.
# @return 0
build_provider() {
    local endpoint="$1" provider_id="$2" label="$3" host models="{}" model arch context existing prev
    shift 3
    host="${endpoint#http://}"; host="${host#https://}"; host="${host%/v1}"
    existing="$(existing_config)"
    for model in "$@"; do
        context="$CONTEXT_LIMIT"
        # A hand-edited limit.context survives a rerun; an explicit
        # OPENCODE_CONTEXT_LIMIT (environment or .env.local) wins over it (Issue #92).
        if [[ -z "${OPENCODE_CONTEXT_LIMIT:-}" ]]; then
            prev="$(jq -r --arg id "$provider_id" --arg m "$model" \
                '(.providers[$id]?.models[$m]?.limit.context? // empty) | tostring' <<<"$existing" 2>/dev/null || true)"
            if [[ "$prev" =~ ^[0-9]+$ ]]; then
                context="$prev"
            fi
        fi
        arch="$(model_context_length "$endpoint" "$model")"
        if [[ "$arch" =~ ^[0-9]+$ && "$arch" -lt "$context" ]]; then
            context="$arch"
        fi
        models="$(jq -n --argjson m "$models" --arg id "$model" \
            --argjson ctx "$context" --argjson out "$OUTPUT_LIMIT" \
            '$m + { ($id): { name: $id, limit: { context: $ctx, output: $out } } }')"
    done
    local display="$label ($host)"
    jq -n --arg name "$display" --arg url "$endpoint" --arg key "${OPENCODE_API_KEY:-}" \
        --argjson models "$models" '{
        package: "@opencode/ai/providers/openai-compatible",
        name: $name,
        settings: ({ baseURL: $url } + (if $key != "" then { apiKey: $key } else {} end)),
        models: $models
    }'
}

# Pick the model named in the agent/command frontmatter "model:" line. An explicit
# OPENCODE_LOCAL_MODEL wins when the endpoint (or the OPENCODE_MODELS allowlist) serves
# it; otherwise the first model in the list is used. There is no top-level "model" key
# in the generated config, so this only steers the frontmatter.
# @param $1  existing config (unused; kept for a stable signature)
# @return 0
pick_default_model() {
    local models=("$@")
    if [[ ${#models[@]} -eq 0 ]]; then
        printf ''
        return 0
    fi
    if [[ -n "${OPENCODE_LOCAL_MODEL:-}" ]] && printf '%s\n' "${models[@]}" | grep -qxF -- "$OPENCODE_LOCAL_MODEL"; then
        printf '%s' "$OPENCODE_LOCAL_MODEL"
        return 0
    fi
    printf '%s' "${models[0]}"
}

# Build the final opencode.json. Positional args: <existing> <providers>. Merges the
# managed provider object into the existing config, preserves every key the script does
# not manage, and folds in legacy V1 keys before removing them. The generated config
# has no top-level "model" key (OpenCode picks the default itself) and writes the
# "plugins" array from OPENCODE_PLUGINS, omitting the key when it is empty.
# @return 0
build_config() {
    local existing="$1" providers="$2" plugins_json
    plugins_json="$(jq -n --arg p "${OPENCODE_PLUGINS:-}" \
        '$p | split(" ") | map(select(length > 0))')"
    jq --argjson provs "${providers:-"{}"}" --argjson plugins "$plugins_json" '
        (.providers // {}) as $base
        | (.provider // {}) as $legacy
        | del(.provider, .autoupdate, .enabled_providers, .model, .plugins)
        | . + { "$schema": "https://opencode.ai/config.json", update: "disable", share: "disabled" }
        | .providers = ($base + $legacy + $provs)
        | (if ($plugins | length) > 0 then .plugins = $plugins else . end)' <<<"$existing"
}

# Probe the configured endpoint once, build the single provider block, and pick the
# model named in the agent/command frontmatter. The provider id, label, endpoint, API
# key, model allowlist, and plugin list all come from the environment. Results are
# stashed in the globals declared near the top so the agent/command bootstrap and the
# config write reuse them without a second probe. There is no top-level "model" key in
# the generated config.
# @return 0
resolve_provider() {
    local endpoint models=() model line provider_id label w provider_block
    local -a want=() kept=()

    provider_id="${OPENCODE_PROVIDER_ID:-}"
    if [[ -z "$provider_id" ]]; then
        pfb error "OPENCODE_PROVIDER_ID is required. Set it (for example in .env.local) and rerun." >&2
        exit 1
    fi
    label="${OPENCODE_PROVIDER_LABEL:-$provider_id}"

    endpoint="$(resolve_endpoint)"
    while IFS= read -r line; do
        [[ -n "$line" ]] && models+=("$line")
    done < <(list_models "$endpoint")

    # Restrict the model list to the OPENCODE_MODELS allowlist, when set. When it is
    # unset, every model the endpoint serves is written.
    if [[ -n "${OPENCODE_MODELS:-}" ]]; then
        read -ra want <<< "$OPENCODE_MODELS"
        for model in "${models[@]}"; do
            for w in "${want[@]}"; do
                [[ "$model" == "$w" ]] && { kept+=("$model"); break; }
            done
        done
        models=("${kept[@]}")
    fi

    PROVIDER_JSON="{}"
    RESOLVED_MODEL=""
    if [[ ${#models[@]} -gt 0 ]]; then
        provider_block="$(build_provider "$endpoint" "$provider_id" "$label" "${models[@]}")"
        PROVIDER_JSON="$(jq -n --arg id "$provider_id" --argjson block "$provider_block" '{($id): $block}')"
        RESOLVED_MODEL="$provider_id/$(pick_default_model "${models[@]}")"
    else
        pfb warn "  No models at $endpoint; writing baseline without a provider." >&2
        pfb warn "  Check OPENCODE_ENDPOINT and OPENCODE_MODELS, then rerun." >&2
    fi
}

target_config() {
    printf '%s' "$CONFIG_JSON"
}

read_existing() {
    local file="$1"
    [[ -f "$file" ]] || { printf '{}'; return 0; }
    # Strip whole-line // comments, collapse to single line, fix trailing commas
    # before } and ] so jq can parse the result.
    sed -E 's#^[[:space:]]*//.*$##' "$file" | tr '\n' ' ' | sed 's/, *}/}/g; s/, *\]/]/g' | jq -e 'if type == "object" then . else error("not an object") end' 2>/dev/null
}

existing_config() {
    # The current opencode.json, parsed once per run; {} when absent or unparseable.
    # An unparseable file is still caught in write_config(), which exits 2.
    if [[ -z "$EXISTING_CONFIG" ]]; then
        EXISTING_CONFIG="$(read_existing "$(target_config)" || true)"
        [[ -n "$EXISTING_CONFIG" ]] || EXISTING_CONFIG="{}"
    fi
    printf '%s' "$EXISTING_CONFIG"
}

link_plugin_skills() {
    local skills_dest="$OPENCODE_DIR/skills" skills_dir skill skill_name dest linked=0
    mkdir -p "$skills_dest"

    # The Claude plugin cache can hold more than one version of a plugin after
    # an update. A symlink left pointing at a since-removed version dangles, so
    # prune any destination that no longer resolves before re-linking. Only
    # symlinks are pruned — a real directory a user added is left untouched.
    for dest in "$skills_dest"/*; do
        [[ -L "$dest" && ! -e "$dest" ]] || continue
        rm -f "$dest"
        pfb warn "  Pruned dead skill link: $(basename "$dest")"
    done

    if [[ -d "$CLAUDE_PLUGIN_CACHE" ]]; then
        # Cache layout: <org>/<plugin>/<version>/skills/<skill>. Sort the skill
        # roots and skip any whose skill directory is gone, so the final
        # `ln -sfn` keeps a deterministic live target and a removed version can
        # never dangle a destination.
        while IFS= read -r -d '' skills_dir; do
            for skill in "$skills_dir"/*/; do
                [[ -e "$skill" ]] || continue
                skill_name="$(basename "$skill")"
                dest="$skills_dest/$skill_name"
                [[ -e "$dest" && ! -L "$dest" ]] && { pfb warn "  Skipping non-symlink: $skill_name"; continue; }
                ln -sfn "$skill" "$dest"
                pfb success "  Linked skill: $skill_name"
                (( linked++ )) || true
            done
        done < <(find "$CLAUDE_PLUGIN_CACHE" -mindepth 4 -maxdepth 4 -type d -name "skills" -print0 2>/dev/null | sort -z)
    fi
    [[ $linked -gt 0 ]] || pfb info "  No plugin skills found in $CLAUDE_PLUGIN_CACHE"
    return 0
}

# ── Phase 2: agents, commands, MCP ──────────────────────────────────────────
# Standard agents (advisor, reviewer, ux-tester) + 4 slash commands are
# bootstrapped here. Custom agents and skills live in their own repos
# (e.g. over-50s-health, claude-workflow-skills) with their own
# opencode/ directory; bootstrap there is separate.

# The agent/command definitions live in this repo (agents/*.md, commands/*.md)
# and are the single source of truth; the installer reads them, resolves the
# {{DEFAULT_MODEL}} sentinel, and writes the result into ~/.config/opencode/.

bootstrap_agents() {
    # Creates the 3 standard agents. Custom agents and skills live in their own
    # repos (over-50s-health, claude-workflow-skills, etc.) — each plugin owns
    # its OpenCode port under an opencode/ dir in that repo. Bootstrap for those
    # is run manually; install.sh only ships the shared defaults.
    # Phase 2: refresh the standard agent files on every run (Carrybag-owned;
    # backup-then-overwrite, see bootstrap_agent).
    local agent
    for agent in advisor reviewer ux-tester; do
        bootstrap_agent "$agent"
    done
}

bootstrap_agent() {
    local name="$1" src content
    src="$SCRIPT_DIR/agents/${name}.md"
    if [[ ! -r "$src" ]]; then
        pfb error "Agent source not found: $src" >&2
        return 1
    fi
    # Substitute the default-model sentinel with the model resolved by
    # resolve_provider, so each agent follows the machine's default. When no
    # model was resolved, drop the line so the frontmatter stays valid. A `#`
    # delimiter avoids the `/` in "provider/model"; sed is used rather than
    # parameter expansion so the `}}` in the sentinel does not mis-parse.
    if [[ -n "$RESOLVED_MODEL" ]]; then
        content="$(sed "s#{{DEFAULT_MODEL}}#${RESOLVED_MODEL}#g" "$src")"
    else
        content="$(sed '/{{DEFAULT_MODEL}}/d' "$src")"
    fi
    local file="$AGENTS_DIR/${name}.md"
    mkdir -p "$AGENTS_DIR"

    # Carrybag owns these agents and refreshes them on every run, so an update to
    # this script reaches an already-installed agent instead of being skipped. A
    # symlink is dropped (never followed), an already-current file is left alone
    # to avoid churn, and a file with a genuine difference is backed up first.
    [[ -L "$file" ]] && rm -f "$file"
    local tmp
    tmp="$(mktemp)" || return 1
    printf '%s\n' "$content" > "$tmp"
    if [[ -f "$file" ]] && cmp -s "$tmp" "$file"; then
        rm -f "$tmp"
        pfb info "  Agent up to date: $name"
        return 0
    fi
    [[ -f "$file" ]] && backup_if_exists "$file"
    mv "$tmp" "$file"
    pfb success "  Wrote agent: $name"
    return 0
}

bootstrap_commands() {
    # Phase 2: refresh the standard command files on every run (Carrybag-owned;
    # backup-then-overwrite, see bootstrap_command). Each body is an OpenCode
    # template: its backticks and $1 are literal content, expanded when the
    # command runs, never by the installer.
    local cmd
    for cmd in review triage status commit-msg; do
        bootstrap_command "$cmd"
    done
}

bootstrap_command() {
    local name="$1" src content
    src="$SCRIPT_DIR/commands/${name}.md"
    if [[ ! -r "$src" ]]; then
        pfb error "Command source not found: $src" >&2
        return 1
    fi
    # Substitute the default-model sentinel with the resolved model, mirroring
    # bootstrap_agent; drop the line when no model was resolved.
    if [[ -n "$RESOLVED_MODEL" ]]; then
        content="$(sed "s#{{DEFAULT_MODEL}}#${RESOLVED_MODEL}#g" "$src")"
    else
        content="$(sed '/{{DEFAULT_MODEL}}/d' "$src")"
    fi
    local file="$COMMANDS_DIR/${name}.md"
    mkdir -p "$COMMANDS_DIR"

    # Carrybag owns these commands and refreshes them on every run, mirroring
    # bootstrap_agent: drop a symlink, skip an already-current file to avoid
    # churn, and back up any genuine difference before overwriting.
    [[ -L "$file" ]] && rm -f "$file"
    local tmp
    tmp="$(mktemp)" || return 1
    printf '%s\n' "$content" > "$tmp"
    if [[ -f "$file" ]] && cmp -s "$tmp" "$file"; then
        rm -f "$tmp"
        pfb info "  Command up to date: $name"
        return 0
    fi
    [[ -f "$file" ]] && backup_if_exists "$file"
    mv "$tmp" "$file"
    pfb success "  Wrote command: $name"
    return 0
}

bootstrap_mcp() {
    # Hindsight is machine-specific (Studio URL + API key). Bootstrap reads the key
    # from either the env var or ~/.hindsight/api_key, never committed (see
    # register-hindsight-mcp.sh, which does the same for Claude Code).
    local key
    if [[ -n "${HINDSIGHT_API_KEY:-}" ]]; then
        key="$HINDSIGHT_API_KEY"
    elif [[ -r ~/.hindsight/api_key && -s ~/.hindsight/api_key ]]; then
        key="$(head -1 ~/.hindsight/api_key)"
        key="$(sed -n 's/^HINDSIGHT_API_TENANT_API_KEY=//p;' <<<"$key")"
        key="$(printf '%s' "$key" | tr -d '[:space:]')"
    else
        return 0
    fi
    [[ -z "$key" ]] && return 0

    local existing has_mcp
    existing="$(read_existing "$CONFIG_JSON")"
    has_mcp=$(jq -r 'has("mcp") and (.mcp | has("servers") and (.servers | has("hindsight")))' <<<"$existing")
    if [[ "$has_mcp" == "true" ]]; then
        return 0
    fi

    local mcp_url
    mcp_url="${HINDSIGHT_MCP_URL_DEFAULT:-http://192.168.1.63:8888/mcp/health/}"

    local mcp_block
    mcp_block=$(jq -n --arg url "$mcp_url" '{
        mcp: {
            servers: {
                hindsight: {
                    type: "remote",
                    url: $url,
                    oauth: false,
                    headers: {
                        "Authorization": "Bearer {env:HINDSIGHT_API_KEY}"
                    }
                }
            }
        }
    }')

    local new
    new=$(jq --argjson mcp "$mcp_block" '. + $mcp' <<<"$existing")

    backup_if_exists "$CONFIG_JSON"
    printf '%s\n' "$new" > "$CONFIG_JSON"
    pfb success "  Wrote OpenCode Hindsight MCP server"
}

write_config() {
    local target existing new
    target="$(target_config)"
    if ! existing="$(read_existing "$target")"; then
        pfb error "Cannot parse $target as JSON. Whole-line // comments are fine; inline comments and trailing commas are not. Fix it or move it aside, then rerun."
        return 2
    fi

    new="$(build_config "$existing" "$PROVIDER_JSON")"
    if [[ -f "$target" && "$(cat "$target")" == "$new" ]]; then
        pfb info "  $(basename "$target") already up to date"
        return 0
    fi
    backup_if_exists "$target"
    printf '%s\n' "$new" > "$target"
    if [[ -n "$RESOLVED_MODEL" ]]; then
        pfb success "  Wrote $(basename "$target") (model: $RESOLVED_MODEL)"
        pfb info "  Change the model with OPENCODE_LOCAL_MODEL, or /models inside opencode"
    else
        pfb success "  Wrote $(basename "$target") (baseline, no models)"
    fi
}

main() {
    pfb heading "Installing OpenCode configuration" "🤖"
    echo

    if [[ ! -f "$SOURCE" ]]; then
        pfb error "Source not found: $SOURCE"
        exit 1
    fi
    local tool
    for tool in curl jq; do
        if ! type "$tool" >/dev/null 2>&1; then
            pfb error "$tool is required to write opencode.json. Install it (brew install $tool / apt install $tool) and rerun."
            exit 1
        fi
    done

    mkdir -p "$OPENCODE_DIR"

    # -- symlink AGENTS.md --
    backup_if_exists "$AGENTS_LINK"
    ln -sfn "$SOURCE" "$AGENTS_LINK"
    pfb success "  Linked AGENTS.md"

    # -- resolve the provider (probes the configured endpoint once) --
    # Done before the agents/commands so their {{DEFAULT_MODEL}} sentinel resolves.
    resolve_provider

    # -- Phase 2: agents --
    bootstrap_agents

    # -- Phase 2: commands --
    bootstrap_commands

    # -- Phase 2: MCP (optional) --
    bootstrap_mcp

    # -- link plugin skills --
    link_plugin_skills

    # -- baseline provider config --
    write_config || exit $?

    echo
    pfb success "OpenCode configuration installed!"
    pfb info "  Config location: $OPENCODE_DIR"
    pfb info "  AGENTS.md location: $AGENTS_LINK"
    pfb info "  Source location: $SOURCE"
    pfb info "  Agents: $(find "$AGENTS_DIR" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
    pfb info "  Commands: $(find "$COMMANDS_DIR" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
}

# Run the script if it is being executed directly
[ "${BASH_SOURCE[0]}" -ef "$0" ] && main "$@"
