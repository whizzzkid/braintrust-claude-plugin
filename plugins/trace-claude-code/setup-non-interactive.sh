#!/bin/bash
###
# Non-interactive setup script for Braintrust Claude Code tracing
# For CI pipelines, Docker containers, and headless environments
#
# Required environment variables:
#   BRAINTRUST_API_KEY      - Braintrust API key (starts with 'sk-')
#   BRAINTRUST_CC_PROJECT   - Braintrust project name for traces
#
# Optional environment variables:
#   BRAINTRUST_CC_DEBUG     - Enable debug logging (true/1/yes → enabled, default: false)
#   BRAINTRUST_APP_URL      - Braintrust app URL (default: https://www.braintrust.dev)
#   BRAINTRUST_ORG_NAME     - Filter to a specific org
###

set -e

echo "Braintrust Claude Code Tracing Setup (non-interactive)"
echo "======================================================="

# Get the directory where this script lives
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$SCRIPT_DIR/hooks"

# Verify hooks exist and are executable
for hook in common.sh session_start.sh user_prompt_submit.sh post_tool_use.sh stop_hook.sh session_end.sh; do
    if [ ! -f "$HOOKS_DIR/$hook" ]; then
        echo "Error: Missing hook script: $HOOKS_DIR/$hook"
        exit 1
    fi
    if [ ! -x "$HOOKS_DIR/$hook" ]; then
        echo "Error: Hook script is not executable: $HOOKS_DIR/$hook"
        echo "   Fix with: chmod +x $HOOKS_DIR/$hook"
        exit 1
    fi
done

# Check for required tools
for cmd in jq curl uuidgen; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: $cmd is required but not installed"
        if [[ "$OSTYPE" == "darwin"* ]]; then
            if [ "$cmd" = "uuidgen" ]; then
                echo "   uuidgen should be pre-installed on macOS"
            else
                echo "   Install with: brew install $cmd"
            fi
        else
            if [ "$cmd" = "uuidgen" ]; then
                echo "   Install with: sudo apt-get install uuid-runtime"
            else
                echo "   Install with: sudo apt-get install $cmd"
            fi
        fi
        exit 1
    fi
done

# Validate required environment variables
if [ -z "$BRAINTRUST_API_KEY" ]; then
    echo "Error: BRAINTRUST_API_KEY environment variable is required"
    exit 1
fi

if [ -z "$BRAINTRUST_CC_PROJECT" ]; then
    echo "Error: BRAINTRUST_CC_PROJECT environment variable is required"
    exit 1
fi

# Validate API key format
if [[ ! "$BRAINTRUST_API_KEY" =~ ^sk- ]]; then
    echo "Warning: API key doesn't start with 'sk-'. Continuing anyway..."
fi

# Normalize debug flag
DEBUG_LOWER=$(echo "$BRAINTRUST_CC_DEBUG" | tr '[:upper:]' '[:lower:]')
if [[ "$DEBUG_LOWER" =~ ^(true|1|yes)$ ]]; then
    DEBUG_VALUE="true"
else
    DEBUG_VALUE="false"
fi

PROJECT_NAME="$BRAINTRUST_CC_PROJECT"

# Create .claude directory if needed
mkdir -p .claude

# Build environment config
ENV_CONFIG=$(jq -n \
    --arg key "$BRAINTRUST_API_KEY" \
    --arg proj "$PROJECT_NAME" \
    --arg debug "$DEBUG_VALUE" \
    '{
        "TRACE_TO_BRAINTRUST": "true",
        "BRAINTRUST_API_KEY": $key,
        "BRAINTRUST_CC_PROJECT": $proj,
        "BRAINTRUST_CC_DEBUG": $debug
    }')

# Build hooks config from hooks.json with resolved plugin root path
PLUGIN_ROOT="$HOME/.claude/plugins/marketplaces/braintrust-claude-plugin/plugins/trace-claude-code"
HOOKS_JSON="$HOOKS_DIR/hooks.json"

if [ ! -f "$HOOKS_JSON" ]; then
    echo "Error: Missing hooks configuration: $HOOKS_JSON"
    exit 1
fi

# Read hooks.json and replace ${CLAUDE_PLUGIN_ROOT} with the actual path
HOOKS_CONFIG=$(jq --arg root "$PLUGIN_ROOT" \
    '.hooks | to_entries | map(
        .value |= map(
            .hooks |= map(
                if .command then .command |= gsub("\\$\\{CLAUDE_PLUGIN_ROOT\\}"; $root) else . end
            )
        )
    ) | from_entries' "$HOOKS_JSON")

# Check if settings.local.json exists
SETTINGS_FILE=".claude/settings.local.json"
if [ -f "$SETTINGS_FILE" ]; then
    echo "Found existing $SETTINGS_FILE, merging..."

    # Read existing settings and merge env + hooks
    EXISTING=$(cat "$SETTINGS_FILE")

    UPDATED=$(echo "$EXISTING" | jq \
        --argjson env "$ENV_CONFIG" \
        --argjson hooks "$HOOKS_CONFIG" \
        '.env = (.env // {}) + $env | .hooks = (.hooks // {}) + $hooks')

    echo "$UPDATED" > "$SETTINGS_FILE"
else
    # Create new settings file
    jq -n \
        --argjson env "$ENV_CONFIG" \
        --argjson hooks "$HOOKS_CONFIG" \
        '{env: $env, hooks: $hooks}' > "$SETTINGS_FILE"
fi

echo "Configuration saved to: $SETTINGS_FILE"
echo "  Project: $PROJECT_NAME"
echo "  Debug:   $DEBUG_VALUE"

# Test API connection and discover API URL
echo "Testing API connection..."

# Discover API URL via login endpoint
APP_URL="${BRAINTRUST_APP_URL:-https://www.braintrust.dev}"
LOGIN_RESPONSE=$(curl -sf -X POST -H "Authorization: Bearer $BRAINTRUST_API_KEY" "$APP_URL/api/apikey/login" 2>/dev/null) || true

ORG_NAME="${BRAINTRUST_ORG_NAME:-}"
if [ -n "$ORG_NAME" ]; then
    # Filter by org name if specified
    API_URL=$(echo "$LOGIN_RESPONSE" | jq -r --arg name "$ORG_NAME" \
        '.org_info[] | select(.name == $name) | .api_url // empty' 2>/dev/null | head -1)
else
    # Use first org
    API_URL=$(echo "$LOGIN_RESPONSE" | jq -r '.org_info[0].api_url // empty' 2>/dev/null)
fi

if [ -z "$API_URL" ]; then
    # Fall back to default if login didn't return an API URL
    API_URL="https://api.braintrust.dev"
fi

echo "  Using API URL: $API_URL"

RESPONSE=$(curl -s -w "\n%{http_code}" -X GET \
    -H "Authorization: Bearer $BRAINTRUST_API_KEY" \
    "$API_URL/v1/project?project_name=$(echo "$PROJECT_NAME" | jq -sRr @uri)" 2>&1)

HTTP_CODE=$(echo "$RESPONSE" | tail -n1)

if [ "$HTTP_CODE" = "200" ]; then
    echo "API connection successful - project exists"
elif [ "$HTTP_CODE" = "404" ]; then
    echo "API connection successful - project will be created on first trace"
else
    echo "API connection issue (HTTP $HTTP_CODE)"
    echo "   Check your API key and try again"
    exit 1
fi

echo "Setup complete."
