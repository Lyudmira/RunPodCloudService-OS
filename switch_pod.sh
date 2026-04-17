#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  deps/RunPodCloudService-OS/switch_pod.sh [options]

Switch from an existing RunPod Pod to a new GPU Pod from the terminal.

Default GPU:
  NVIDIA RTX A5000              Used when --gpu-id is omitted

Optional:
  --gpu-id GPU_NAME             GPU type for the new Pod, e.g. "NVIDIA RTX A4500"

Optional:
  --network-volume-id VOL_ID    Reattach your persistent /workspace volume
                                If omitted, the script auto-detects from the
                                old Pod or from your account when unambiguous

Pod source selection:
  --old-pod-id POD_ID           Explicitly choose which existing Pod to replace
  --old-pod-name NAME           Find the old Pod by exact name

New Pod config:
  --template-id TEMPLATE_ID     Create from template; auto-detected from old Pod if omitted
  --image IMAGE                 Create from Docker image if no template is used; auto-detected if omitted
  --name NAME                   Name for the new Pod; auto-derived from old Pod if omitted
  --cloud-type TYPE             SECURE or COMMUNITY (default: SECURE)
  --data-center-ids IDS         Comma-separated data center ids
  --ports PORTS                 e.g. "22/tcp,8888/http"
  --container-disk-in-gb N      Default: 20
  --volume-in-gb N              Extra volume disk size for non-network-volume Pods

Behavior:
  --delete-old-first            Terminate old Pod before creating the new one
  --keep-old                    Do not delete the old Pod after the new one is created
  --yes                         Skip the confirmation prompt
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

confirm() {
  local prompt="$1"
  if [[ "${ASSUME_YES}" == "1" ]]; then
    return 0
  fi
  read -r -p "$prompt [y/N] " reply
  [[ "$reply" == "y" || "$reply" == "Y" ]]
}

GPU_ID="NVIDIA RTX A5000"
NETWORK_VOLUME_ID=""
OLD_POD_ID=""
OLD_POD_NAME=""
TEMPLATE_ID=""
IMAGE=""
NAME=""
CLOUD_TYPE="SECURE"
DATA_CENTER_IDS=""
PORTS=""
CONTAINER_DISK_IN_GB="20"
VOLUME_IN_GB=""
DELETE_OLD_FIRST="0"
KEEP_OLD="0"
ASSUME_YES="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --gpu-id) GPU_ID="${2:-}"; shift 2 ;;
    --network-volume-id) NETWORK_VOLUME_ID="${2:-}"; shift 2 ;;
    --old-pod-id) OLD_POD_ID="${2:-}"; shift 2 ;;
    --old-pod-name) OLD_POD_NAME="${2:-}"; shift 2 ;;
    --template-id) TEMPLATE_ID="${2:-}"; shift 2 ;;
    --image) IMAGE="${2:-}"; shift 2 ;;
    --name) NAME="${2:-}"; shift 2 ;;
    --cloud-type) CLOUD_TYPE="${2:-}"; shift 2 ;;
    --data-center-ids) DATA_CENTER_IDS="${2:-}"; shift 2 ;;
    --ports) PORTS="${2:-}"; shift 2 ;;
    --container-disk-in-gb) CONTAINER_DISK_IN_GB="${2:-}"; shift 2 ;;
    --volume-in-gb) VOLUME_IN_GB="${2:-}"; shift 2 ;;
    --delete-old-first) DELETE_OLD_FIRST="1"; shift ;;
    --keep-old) KEEP_OLD="1"; shift ;;
    --yes) ASSUME_YES="1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

need_cmd runpodctl
need_cmd python3

if [[ -z "${RUNPOD_API_KEY:-}" && ! -f "${HOME}/.runpod/config.toml" ]]; then
  echo "Run runpodctl doctor or export RUNPOD_API_KEY before using this script." >&2
  exit 1
fi

GPU_LIST_JSON="$(runpodctl gpu list -o json)"
GPU_MATCH="$(
  python3 - "$GPU_LIST_JSON" "$GPU_ID" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])
target = sys.argv[2]

for item in payload:
    if not isinstance(item, dict):
        continue
    if item.get("gpuId") == target:
        print("available" if item.get("available") else "unavailable")
        raise SystemExit(0)

print("missing")
PY
)"

case "$GPU_MATCH" in
  available) ;;
  unavailable)
    echo "Requested GPU is currently unavailable on RunPod: $GPU_ID" >&2
    exit 1
    ;;
  missing)
    echo "Requested GPU was not found in RunPod's current GPU list: $GPU_ID" >&2
    exit 1
    ;;
  *)
    echo "Failed to validate GPU availability for: $GPU_ID" >&2
    exit 1
    ;;
esac

PODS_JSON="$(runpodctl pod list --all -o json)"

if [[ -z "$OLD_POD_ID" ]]; then
  OLD_POD_ID="$(
    python3 - "$PODS_JSON" "$OLD_POD_NAME" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])
target_name = sys.argv[2]

pods = payload.get("pods") if isinstance(payload, dict) else payload
if not isinstance(pods, list):
    print("")
    raise SystemExit(0)

def pod_id(p):
    return p.get("id") or p.get("podId") or p.get("_id") or ""

def pod_name(p):
    return p.get("name") or p.get("podName") or ""

def pod_status(p):
    return (p.get("desiredStatus") or p.get("status") or "").upper()

def pod_compute(p):
    return (p.get("computeType") or p.get("type") or "").upper()

filtered = [p for p in pods if pod_id(p)]
if target_name:
    filtered = [p for p in filtered if pod_name(p) == target_name]
else:
    filtered = [p for p in filtered if pod_compute(p) == "CPU" and pod_status(p) in {"RUNNING", "CREATED", "STARTING"}]

if len(filtered) == 1:
    print(pod_id(filtered[0]))
else:
    print("")
PY
  )"
fi

if [[ -z "$OLD_POD_ID" && "$KEEP_OLD" != "1" ]]; then
  echo "Could not uniquely determine the old Pod. Pass --old-pod-id or --old-pod-name." >&2
  exit 1
fi

if [[ -z "$NETWORK_VOLUME_ID" && -n "$OLD_POD_ID" ]]; then
  OLD_POD_JSON="$(runpodctl pod get "$OLD_POD_ID" --include-network-volume -o json)"
  NETWORK_VOLUME_ID="$(
    python3 - "$OLD_POD_JSON" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])

def search(obj):
    if isinstance(obj, dict):
        network_volume = obj.get("networkVolume")
        if isinstance(network_volume, dict):
            for key in ("id", "networkVolumeId", "_id"):
                value = network_volume.get(key)
                if isinstance(value, str) and value:
                    return value
        for key in ("networkVolumeId", "network_volume_id"):
            value = obj.get(key)
            if isinstance(value, str) and value:
                return value
        for value in obj.values():
            found = search(value)
            if found:
                return found
    elif isinstance(obj, list):
        for item in obj:
            found = search(item)
            if found:
                return found
    return ""

print(search(payload))
PY
  )"
fi

if [[ -z "${OLD_POD_JSON:-}" && -n "$OLD_POD_ID" ]]; then
  OLD_POD_JSON="$(runpodctl pod get "$OLD_POD_ID" --include-network-volume -o json)"
fi

if [[ -z "$NETWORK_VOLUME_ID" ]]; then
  VOLUMES_JSON="$(runpodctl network-volume list -o json)"
  NETWORK_VOLUME_ID="$(
    python3 - "$VOLUMES_JSON" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])
volumes = payload.get("networkVolumes") if isinstance(payload, dict) else payload
if not isinstance(volumes, list):
    print("")
    raise SystemExit(0)

ids = []
for volume in volumes:
    if not isinstance(volume, dict):
        continue
    value = volume.get("id") or volume.get("networkVolumeId") or volume.get("_id")
    if isinstance(value, str) and value:
        ids.append(value)

print(ids[0] if len(ids) == 1 else "")
PY
  )"
fi

AUTO_FIELDS="$(
  python3 - "$OLD_POD_JSON" <<'PY'
import json
import re
import sys

payload = json.loads(sys.argv[1])

def walk(obj):
    if isinstance(obj, dict):
        yield obj
        for value in obj.values():
            yield from walk(value)
    elif isinstance(obj, list):
        for item in obj:
            yield from walk(item)

def first_value(keys):
    for obj in walk(payload):
        if not isinstance(obj, dict):
            continue
        for key in keys:
            value = obj.get(key)
            if isinstance(value, str) and value:
                return value
    return ""

old_name = first_value(("name", "podName"))
template_id = first_value(("templateId", "template_id"))
image = first_value(("imageName", "image", "dockerImage"))

new_name = old_name
if new_name:
    if re.search(r'cpu', new_name, re.IGNORECASE):
        new_name = re.sub(r'cpu', 'gpu', new_name, count=1, flags=re.IGNORECASE)
    else:
        new_name = f"{new_name}-gpu"

print(template_id)
print(image)
print(new_name)
PY
)"

AUTO_TEMPLATE_ID="$(printf '%s\n' "$AUTO_FIELDS" | sed -n '1p')"
AUTO_IMAGE="$(printf '%s\n' "$AUTO_FIELDS" | sed -n '2p')"
AUTO_NAME="$(printf '%s\n' "$AUTO_FIELDS" | sed -n '3p')"

if [[ -z "$TEMPLATE_ID" && -n "$AUTO_TEMPLATE_ID" ]]; then
  TEMPLATE_ID="$AUTO_TEMPLATE_ID"
fi

if [[ -z "$IMAGE" && -z "$TEMPLATE_ID" && -n "$AUTO_IMAGE" ]]; then
  IMAGE="$AUTO_IMAGE"
fi

if [[ -z "$NAME" && -n "$AUTO_NAME" ]]; then
  NAME="$AUTO_NAME"
fi

if [[ -z "$TEMPLATE_ID" && -z "$IMAGE" ]]; then
  echo "Could not auto-detect template-id or image from the old Pod. Pass --template-id or --image." >&2
  exit 1
fi

CREATE_CMD=(runpodctl pod create --gpu-id "$GPU_ID" --cloud-type "$CLOUD_TYPE" --container-disk-in-gb "$CONTAINER_DISK_IN_GB" -o json)

if [[ -n "$TEMPLATE_ID" ]]; then
  CREATE_CMD+=(--template-id "$TEMPLATE_ID")
else
  CREATE_CMD+=(--image "$IMAGE")
fi

if [[ -n "$NAME" ]]; then
  CREATE_CMD+=(--name "$NAME")
fi

if [[ -n "$NETWORK_VOLUME_ID" ]]; then
  CREATE_CMD+=(--network-volume-id "$NETWORK_VOLUME_ID")
fi

if [[ -n "$DATA_CENTER_IDS" ]]; then
  CREATE_CMD+=(--data-center-ids "$DATA_CENTER_IDS")
fi

if [[ -n "$PORTS" ]]; then
  CREATE_CMD+=(--ports "$PORTS")
fi

if [[ -n "$VOLUME_IN_GB" ]]; then
  CREATE_CMD+=(--volume-in-gb "$VOLUME_IN_GB")
fi

echo "Old Pod ID: ${OLD_POD_ID:-<none>}"
echo "New GPU: $GPU_ID"
echo "New name: ${NAME:-<auto-disabled>}"
echo "Template ID: ${TEMPLATE_ID:-<none>}"
echo "Image: ${IMAGE:-<none>}"
echo "Network volume: ${NETWORK_VOLUME_ID:-<none>}"
echo "Cloud type: $CLOUD_TYPE"

if [[ -z "$NETWORK_VOLUME_ID" ]]; then
  echo "Warning: could not auto-detect a unique network volume. Pass --network-volume-id explicitly if you want /workspace to carry over." >&2
fi

if ! confirm "Proceed with RunPod switch?"; then
  echo "Cancelled."
  exit 1
fi

if [[ "$DELETE_OLD_FIRST" == "1" && -n "$OLD_POD_ID" ]]; then
  echo "Deleting old Pod first: $OLD_POD_ID"
  runpodctl pod delete "$OLD_POD_ID"
fi

echo "Creating new GPU Pod..."
CREATE_OUTPUT="$("${CREATE_CMD[@]}")"
echo "$CREATE_OUTPUT"

NEW_POD_ID="$(
  python3 - "$CREATE_OUTPUT" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])

def find_id(obj):
    if isinstance(obj, dict):
        for key in ("id", "podId", "_id"):
            value = obj.get(key)
            if isinstance(value, str) and value:
                return value
        for value in obj.values():
            found = find_id(value)
            if found:
                return found
    elif isinstance(obj, list):
        for item in obj:
            found = find_id(item)
            if found:
                return found
    return ""

print(find_id(payload))
PY
)"

if [[ -z "$NEW_POD_ID" ]]; then
  echo "New Pod was created, but the script could not parse the Pod ID from the CLI response." >&2
  exit 1
fi

echo "New Pod ID: $NEW_POD_ID"
echo "Inspect status with: runpodctl pod get $NEW_POD_ID"

if [[ "$DELETE_OLD_FIRST" != "1" && "$KEEP_OLD" != "1" && -n "$OLD_POD_ID" ]]; then
  if confirm "New Pod created. Delete old Pod $OLD_POD_ID now?"; then
    runpodctl pod delete "$OLD_POD_ID"
  else
    echo "Old Pod kept: $OLD_POD_ID"
  fi
fi
