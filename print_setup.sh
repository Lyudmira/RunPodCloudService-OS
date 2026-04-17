#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  deps/RunPodCloudService-OS/print_setup.sh [options]

Print the GitHub/GHCR/RunPod configuration blocks needed by this repo.
The script does not write files unless you copy-paste the printed commands.

Options:
  --tag TAG                 Snapshot tag to print (default: latest)
  --repo OCI_REPO           Override GHCR repo (default: ghcr.io/<user>/runpod-ai-env)
  --workspace-dir DIR       Override workspace dir (default: /workspace)
  --github-token TOKEN      Use this GitHub token instead of gh auth token
  --runpod-api-key KEY      Include this RunPod API key in the printed output
  --require-runpod-key      Exit if no RunPod API key is available
  -h, --help                Show this help
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

shell_quote() {
  printf '%q' "$1"
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

contains_scope() {
  local haystack="$1"
  local needle="$2"
  case " $haystack " in
    *" $needle "*) return 0 ;;
    *) return 1 ;;
  esac
}

read_runpod_api_key_from_config() {
  local config_path="${HOME}/.runpod/config.toml"
  [[ -f "$config_path" ]] || return 0

  sed -nE 's/^[[:space:]]*api_key[[:space:]]*=[[:space:]]*"([^"]+)".*$/\1/p' "$config_path" | head -1
}

fetch_github_scopes() {
  local token="$1"
  command -v curl >/dev/null 2>&1 || return 0
  curl -fsSI \
    -H "Authorization: token ${token}" \
    https://api.github.com/user 2>/dev/null \
    | tr -d '\r' \
    | sed -nE 's/^x-oauth-scopes:[[:space:]]*(.*)$/\1/ip' \
    | tail -1
}

TAG="latest"
OCI_REPO=""
WORKSPACE_DIR_ARG=""
GITHUB_TOKEN_ARG=""
RUNPOD_API_KEY_ARG=""
REQUIRE_RUNPOD_KEY="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TAG="${2:-}"
      shift 2
      ;;
    --repo)
      OCI_REPO="${2:-}"
      shift 2
      ;;
    --workspace-dir)
      WORKSPACE_DIR_ARG="${2:-}"
      shift 2
      ;;
    --github-token)
      GITHUB_TOKEN_ARG="${2:-}"
      shift 2
      ;;
    --runpod-api-key)
      RUNPOD_API_KEY_ARG="${2:-}"
      shift 2
      ;;
    --require-runpod-key)
      REQUIRE_RUNPOD_KEY="1"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

need_cmd gh

GITHUB_USER_VALUE="${GITHUB_USER:-}"
if [[ -z "$GITHUB_USER_VALUE" ]]; then
  GITHUB_USER_VALUE="$(gh api user -q .login 2>/dev/null || true)"
fi
GITHUB_USER_VALUE="$(trim "$GITHUB_USER_VALUE")"

TOKEN_SOURCE=""
GITHUB_TOKEN_VALUE="${GITHUB_TOKEN_ARG:-${GITHUB_TOKEN:-}}"
if [[ -n "$GITHUB_TOKEN_VALUE" ]]; then
  TOKEN_SOURCE="shell"
fi
if [[ -z "$GITHUB_TOKEN_VALUE" ]]; then
  GITHUB_TOKEN_VALUE="$(gh auth token 2>/dev/null || true)"
  [[ -n "$GITHUB_TOKEN_VALUE" ]] && TOKEN_SOURCE="gh"
fi
GITHUB_TOKEN_VALUE="$(trim "$GITHUB_TOKEN_VALUE")"

if [[ -z "$GITHUB_USER_VALUE" || -z "$GITHUB_TOKEN_VALUE" ]]; then
  cat >&2 <<'EOF'
Unable to resolve GITHUB_USER / GITHUB_TOKEN from the current shell or gh auth.

Run these first:
  gh auth login
  gh auth refresh -h github.com -s read:packages,write:packages,delete:packages
EOF
  exit 1
fi

GHCR_AI_REPO_VALUE="${GHCR_AI_REPO:-${OCI_REPO:-ghcr.io/${GITHUB_USER_VALUE}/runpod-ai-env}}"
AI_ENV_TAG_VALUE="${AI_ENV_TAG:-$TAG}"
WORKSPACE_DIR_VALUE="${WORKSPACE_DIR:-${WORKSPACE_DIR_ARG:-/workspace}}"
CONDA_ENVS_DIRS_VALUE="${CONDA_ENVS_DIRS:-${WORKSPACE_DIR_VALUE}/miniconda3/envs ${WORKSPACE_DIR_VALUE}/conda/envs ${WORKSPACE_DIR_VALUE}/.conda/envs}"
RUN_ROOTS_VALUE="${RUN_ROOTS:-runs outputs wandb}"
WEIGHT_ROOTS_VALUE="${WEIGHT_ROOTS:-checkpoints}"
RESTORE_BASE_VALUE="${RESTORE_BASE:-1}"
RESTORE_CONDA_ENVS_VALUE="${RESTORE_CONDA_ENVS:-1}"
RESTORE_RUNS_VALUE="${RESTORE_RUNS:-0}"
RESTORE_WEIGHTS_VALUE="${RESTORE_WEIGHTS:-0}"
RESTORE_CONDA_TAGS_VALUE="${RESTORE_CONDA_TAGS:-}"
RESTORE_RUN_TAGS_VALUE="${RESTORE_RUN_TAGS:-}"
RESTORE_WEIGHT_TAGS_VALUE="${RESTORE_WEIGHT_TAGS:-}"

RUNPOD_API_KEY_VALUE="${RUNPOD_API_KEY_ARG:-${RUNPOD_API_KEY:-}}"
if [[ -z "$RUNPOD_API_KEY_VALUE" ]]; then
  RUNPOD_API_KEY_VALUE="$(read_runpod_api_key_from_config || true)"
fi
RUNPOD_API_KEY_VALUE="$(trim "$RUNPOD_API_KEY_VALUE")"

if [[ "$REQUIRE_RUNPOD_KEY" == "1" && -z "$RUNPOD_API_KEY_VALUE" ]]; then
  cat >&2 <<'EOF'
RunPod API key was not found in:
  - --runpod-api-key
  - RUNPOD_API_KEY
  - ~/.runpod/config.toml

Run one of these first:
  runpodctl doctor
  export RUNPOD_API_KEY=...
EOF
  exit 1
fi

TOKEN_KIND="unknown"
case "$GITHUB_TOKEN_VALUE" in
  ghp_*) TOKEN_KIND="classic-pat" ;;
  github_pat_*) TOKEN_KIND="fine-grained-pat" ;;
  gho_*) TOKEN_KIND="gh-oauth-token" ;;
esac

GITHUB_SCOPES="$(fetch_github_scopes "$GITHUB_TOKEN_VALUE" || true)"
MISSING_SCOPES=()
if [[ -n "$GITHUB_SCOPES" ]]; then
  contains_scope "$GITHUB_SCOPES" "read:packages" || MISSING_SCOPES+=("read:packages")
  contains_scope "$GITHUB_SCOPES" "write:packages" || MISSING_SCOPES+=("write:packages")
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_PATH="${SCRIPT_DIR}/.env"

cat <<EOF
WARNING: this output contains secrets and will print them in plaintext.

Resolved values
  repo:          ${GHCR_AI_REPO_VALUE}
  tag:           ${AI_ENV_TAG_VALUE}
  workspace:     ${WORKSPACE_DIR_VALUE}
  github user:   ${GITHUB_USER_VALUE}
  token source:  ${TOKEN_SOURCE:-unknown}
  token kind:    ${TOKEN_KIND}
  runpod key:    $( [[ -n "$RUNPOD_API_KEY_VALUE" ]] && printf 'present' || printf 'not found' )
  env file path: ${ENV_PATH}
EOF

if [[ -n "$GITHUB_SCOPES" ]]; then
  echo "  gh token scopes:${GITHUB_SCOPES:+ ${GITHUB_SCOPES}}"
else
  echo "  gh token scopes: unavailable (skipped or network/API check failed)"
fi

if (( ${#MISSING_SCOPES[@]} > 0 )); then
  echo
  echo "WARNING: current gh token appears to be missing scopes: ${MISSING_SCOPES[*]}"
  echo "Run:"
  echo "  gh auth refresh -h github.com -s read:packages,write:packages,delete:packages"
fi

if [[ "$TOKEN_KIND" == "gh-oauth-token" ]]; then
  cat <<'EOF'

WARNING: current token looks like a GitHub CLI OAuth token (prefix `gho_`).
That token is often not sufficient for GHCR push/pull with oras.
Use a manually created GitHub PAT instead.

Recommended:
  1. GitHub -> Settings -> Developer settings -> Personal access tokens -> Tokens (classic)
  2. Create a token with: read:packages, write:packages, delete:packages
  3. Re-run this script with:
     export GITHUB_TOKEN=YOUR_CLASSIC_PAT
     bash deps/RunPodCloudService-OS/print_setup.sh
EOF
fi

cat <<EOF

# 1. Export into the current shell
export GITHUB_USER=$(shell_quote "$GITHUB_USER_VALUE")
export GITHUB_TOKEN=$(shell_quote "$GITHUB_TOKEN_VALUE")
export GHCR_AI_REPO=$(shell_quote "$GHCR_AI_REPO_VALUE")
export AI_ENV_TAG=$(shell_quote "$AI_ENV_TAG_VALUE")
export WORKSPACE_DIR=$(shell_quote "$WORKSPACE_DIR_VALUE")
export CONDA_ENVS_DIRS=$(shell_quote "$CONDA_ENVS_DIRS_VALUE")
export RUN_ROOTS=$(shell_quote "$RUN_ROOTS_VALUE")
export WEIGHT_ROOTS=$(shell_quote "$WEIGHT_ROOTS_VALUE")
export RESTORE_BASE=$(shell_quote "$RESTORE_BASE_VALUE")
export RESTORE_CONDA_ENVS=$(shell_quote "$RESTORE_CONDA_ENVS_VALUE")
export RESTORE_RUNS=$(shell_quote "$RESTORE_RUNS_VALUE")
export RESTORE_WEIGHTS=$(shell_quote "$RESTORE_WEIGHTS_VALUE")
export RESTORE_CONDA_TAGS=$(shell_quote "$RESTORE_CONDA_TAGS_VALUE")
export RESTORE_RUN_TAGS=$(shell_quote "$RESTORE_RUN_TAGS_VALUE")
export RESTORE_WEIGHT_TAGS=$(shell_quote "$RESTORE_WEIGHT_TAGS_VALUE")
EOF

if [[ -n "$RUNPOD_API_KEY_VALUE" ]]; then
  echo "export RUNPOD_API_KEY=$(shell_quote "$RUNPOD_API_KEY_VALUE")"
else
  echo "# export RUNPOD_API_KEY=...  # needed for switch_pod.sh if runpodctl is not already logged in"
fi

cat <<EOF

# 2. Write deps/RunPodCloudService-OS/.env
cat > $(shell_quote "$ENV_PATH") <<'EOF_ENV'
GITHUB_USER=$(shell_quote "$GITHUB_USER_VALUE")
GITHUB_TOKEN=$(shell_quote "$GITHUB_TOKEN_VALUE")
GHCR_AI_REPO=$(shell_quote "$GHCR_AI_REPO_VALUE")
WORKSPACE_DIR=$(shell_quote "$WORKSPACE_DIR_VALUE")
AI_ENV_TAG=$(shell_quote "$AI_ENV_TAG_VALUE")
CONDA_ENVS_DIRS=$(shell_quote "$CONDA_ENVS_DIRS_VALUE")
RUN_ROOTS=$(shell_quote "$RUN_ROOTS_VALUE")
WEIGHT_ROOTS=$(shell_quote "$WEIGHT_ROOTS_VALUE")
RESTORE_BASE=$(shell_quote "$RESTORE_BASE_VALUE")
RESTORE_CONDA_ENVS=$(shell_quote "$RESTORE_CONDA_ENVS_VALUE")
RESTORE_RUNS=$(shell_quote "$RESTORE_RUNS_VALUE")
RESTORE_WEIGHTS=$(shell_quote "$RESTORE_WEIGHTS_VALUE")
RESTORE_CONDA_TAGS=$(shell_quote "$RESTORE_CONDA_TAGS_VALUE")
RESTORE_RUN_TAGS=$(shell_quote "$RESTORE_RUN_TAGS_VALUE")
RESTORE_WEIGHT_TAGS=$(shell_quote "$RESTORE_WEIGHT_TAGS_VALUE")
R2_ACCOUNT_ID=
R2_ACCESS_KEY_ID=
R2_SECRET_ACCESS_KEY=
R2_BUCKET=
R2_CKPT_PREFIX=checkpoints
R2_DATA_PREFIX=datasets
EOF_ENV

# 3. RunPod pod Environment Variables
GITHUB_USER=${GITHUB_USER_VALUE}
GITHUB_TOKEN=${GITHUB_TOKEN_VALUE}
GHCR_AI_REPO=${GHCR_AI_REPO_VALUE}
AI_ENV_TAG=${AI_ENV_TAG_VALUE}
WORKSPACE_DIR=${WORKSPACE_DIR_VALUE}
RESTORE_BASE=${RESTORE_BASE_VALUE}
RESTORE_CONDA_ENVS=${RESTORE_CONDA_ENVS_VALUE}
RESTORE_RUNS=${RESTORE_RUNS_VALUE}
RESTORE_WEIGHTS=${RESTORE_WEIGHTS_VALUE}
RESTORE_CONDA_TAGS=${RESTORE_CONDA_TAGS_VALUE}
RESTORE_RUN_TAGS=${RESTORE_RUN_TAGS_VALUE}
RESTORE_WEIGHT_TAGS=${RESTORE_WEIGHT_TAGS_VALUE}
EOF

if [[ -n "$RUNPOD_API_KEY_VALUE" ]]; then
  echo "RUNPOD_API_KEY=${RUNPOD_API_KEY_VALUE}"
else
  echo "# RUNPOD_API_KEY=...  # not needed inside the pod unless you want terminal pod management there"
fi

cat <<EOF

# 4. Verification
gh auth status
gh auth refresh -h github.com -s read:packages,write:packages,delete:packages
echo "\$GITHUB_TOKEN" | oras login ghcr.io -u "\$GITHUB_USER" --password-stdin
runpodctl doctor

# 5. Run the workflow
bash $(shell_quote "${SCRIPT_DIR}/pack.sh") --tag $(shell_quote "$AI_ENV_TAG_VALUE")
bash $(shell_quote "${SCRIPT_DIR}/onstart.sh")
bash $(shell_quote "${SCRIPT_DIR}/switch_pod.sh") --yes
EOF
