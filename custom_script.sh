#!/bin/bash

# Set COMFYUI_CUSTOM_NODES_LIST in RunPod to override this default. It accepts
# the same JSON payload as POST /api/install_custom_node, or an HTTP/HTTPS URL
# to a JSON file containing that payload. See example_custom_nodes.json for
# a copyable example.
DEFAULT_COMFYUI_CUSTOM_NODES_LIST='{
  "urls": [
    "https://github.com/pollockjj/ComfyUI-MultiGPU.git",
    "https://github.com/molbal/ComfyUI-GGUF.git",
    "https://github.com/kijai/ComfyUI-KJNodes.git",
    "https://github.com/Fannovel16/comfyui_controlnet_aux.git",
    "https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git",
    "https://github.com/rgthree/rgthree-comfy.git",
    "https://github.com/crystian/ComfyUI-Crystools.git",
    "https://github.com/kijai/ComfyUI-WanVideoWrapper.git",
    "https://github.com/pythongosssss/ComfyUI-Custom-Scripts.git",
    "https://github.com/WASasquatch/was-node-suite-comfyui.git",
    "https://github.com/1038lab/ComfyUI-QwenVL.git",
    "https://github.com/kijai/ComfyUI-MelBandRoFormer.git",
    "https://github.com/ClownsharkBatwing/RES4LYF.git",
    "https://github.com/kijai/ComfyUI-SolAttn_triton.git",
    "https://github.com/vjumpkung/comfyui-infinitetalk-native-sampler.git",
    "https://github.com/vjumpkung/comfyui-vjumpkung-runpod-template-resource-manager.git",
    "https://github.com/kijai/ComfyUI-WanAnimatePreprocess.git",
    "https://github.com/vjumpkung/comfyui-wan-animate-2-loop-sampler.git",
    "https://github.com/vjumpkung/comfyui-scail-2-loop-sampler.git",
    "https://github.com/kijai/ComfyUI-MemoryVisualization.git",
    "https://github.com/PlagueKind/ComfyUI-PlagueKind-Nodes.git",
    "https://github.com/matlowai/ComfyUI-MAINodes.git",
    "https://github.com/ethanfel/ComfyUI-MiniMaxH3-Context-Loop.git",
    "https://github.com/Smirnov75/ComfyUI-mxToolkit.git",
    "https://github.com/LBH-123-AI/Comfyui_Minimax_h3_latent_Upscaler.git"
  ]
}'
export COMFYUI_CUSTOM_NODES_LIST="${COMFYUI_CUSTOM_NODES_LIST:-$DEFAULT_COMFYUI_CUSTOM_NODES_LIST}"

# Custom nodes are installed by a background job on the Resource Manager API.
# Set CUSTOM_NODES_INSTALL_TIMEOUT (seconds, default 3600) to change how long
# this script waits for that job to finish before giving up.
# Override this when the Resource Manager API is hosted elsewhere.
export RESOURCE_MANAGER_API_URL="${RESOURCE_MANAGER_API_URL:-http://localhost:8000}"

update_model_path() {
    curl -s \
        https://raw.githubusercontent.com/vjumpkung/vjump-runpod-notebooks-and-script/refs/heads/main/extra_model_paths.yaml \
        >/notebooks/ComfyUI/extra_model_paths.yaml
}

make_directory() {
    mkdir -p /notebooks/my-runpod-volume/models/{ultralytics_segm,ultralytics_bbox,detection}
    mkdir -p /notebooks/ComfyUI/user/default/workflows/
}

update_comfyui() {
    WORKSPACE="/notebooks/ComfyUI"
    echo "Updating ComfyUI" 
    cd "$WORKSPACE"
    git fetch 
    git pull --ff-only
    uv pip install -r requirements.txt 
    cd "$WORKSPACE/custom_nodes/ComfyUI-Manager" &&
        git fetch -q &&
        git pull -q &&
        uv pip install -q -r requirements.txt &&
        cd "$WORKSPACE"
    echo "Update ComfyUI Completed"
}

install_custom_nodes() {
    local API_ENDPOINT="${RESOURCE_MANAGER_API_URL%/}/api/install_custom_node"
    local CUSTOM_NODES_JSON="$COMFYUI_CUSTOM_NODES_LIST"
    local ATTEMPT
    local RESPONSE
    local JOB_ID

    case "$CUSTOM_NODES_JSON" in
        http://* | https://*)
            echo "Downloading custom node list..."
            if ! CUSTOM_NODES_JSON="$(curl --silent --show-error --fail --location \
                --url "$CUSTOM_NODES_JSON")"; then
                echo "Error: Could not download COMFYUI_CUSTOM_NODES_LIST JSON."
                return 1
            fi
            ;;
    esac

    if ! printf '%s\n' "$CUSTOM_NODES_JSON" | python3 -m json.tool >/dev/null 2>&1; then
        echo "Error: COMFYUI_CUSTOM_NODES_LIST must contain valid JSON or point to a valid JSON file."
        return 1
    fi

    echo ""
    echo "Waiting for Resource Manager API at $RESOURCE_MANAGER_API_URL..."

    for ATTEMPT in {1..30}; do
        if curl --silent --fail --output /dev/null \
            "${RESOURCE_MANAGER_API_URL%/}/api/checkcuda"; then
            break
        fi

        if [ "$ATTEMPT" -eq 30 ]; then
            echo "Error: Resource Manager API did not become ready after 60 seconds."
            return 1
        fi

        sleep 2
    done

    echo "Installing custom nodes through $API_ENDPOINT..."
    if ! RESPONSE="$(curl --silent --show-error --fail-with-body \
        --request POST \
        --header "Content-Type: application/json" \
        --data "$CUSTOM_NODES_JSON" \
        "$API_ENDPOINT")"; then
        echo "Error: Custom node installation request failed."
        if [ -n "$RESPONSE" ]; then
            if ! printf '%s\n' "$RESPONSE" | python3 -m json.tool 2>/dev/null; then
                printf '%s\n' "$RESPONSE"
            fi
        fi
        return 1
    fi

    JOB_ID="$(printf '%s\n' "$RESPONSE" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("job_id") or "")' 2>/dev/null)"

    if [ -n "$JOB_ID" ]; then
        echo "Custom node installation queued as job $JOB_ID. Waiting for it to finish..."
        if ! RESPONSE="$(python3 -c '
import json
import sys
import time
import urllib.error
import urllib.request

url = sys.argv[1]
deadline = time.monotonic() + float(sys.argv[2])
final_item_statuses = ("installed", "already_installed", "failed")
final_job_statuses = ("completed", "partial", "failed")
reported = set()
failures = 0
last_error = ""

while True:
    job = None
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            job = json.load(response)
        if (
            not isinstance(job, dict)
            or not isinstance(job.get("status"), str)
            or not isinstance(job.get("results"), list)
        ):
            raise ValueError("Unexpected job response.")
    except urllib.error.HTTPError as error:
        job = None
        if error.code == 404:
            sys.stderr.write("Error: the installation job was not found.\n")
            sys.exit(1)
        failures += 1
        last_error = "HTTP {}".format(error.code)
    except (OSError, ValueError) as error:
        job = None
        failures += 1
        last_error = str(error)

    if job is not None:
        failures = 0
        results = job["results"]
        for position, item in enumerate(results):
            if (
                isinstance(item, dict)
                and item.get("status") in final_item_statuses
                and position not in reported
            ):
                reported.add(position)
                sys.stderr.write(
                    "[{}/{}] {}: {}\n".format(
                        len(reported),
                        len(results),
                        item.get("repository") or item.get("url"),
                        item["status"],
                    )
                )
                sys.stderr.flush()
        if job["status"] in final_job_statuses:
            json.dump(job, sys.stdout)
            sys.exit(0)

    if failures >= 20:
        sys.stderr.write(
            "Error: lost contact with the API ({}).\n".format(last_error)
        )
        sys.exit(1)
    if time.monotonic() >= deadline:
        sys.stderr.write("Error: timed out waiting for the installation job.\n")
        sys.exit(1)
    time.sleep(3)
' "${API_ENDPOINT}/${JOB_ID}" "${CUSTOM_NODES_INSTALL_TIMEOUT:-3600}")"; then
            echo "Error: Custom node installation did not finish."
            return 1
        fi
    fi

    if ! printf '%s\n' "$RESPONSE" | python3 -c '
import json
import sys

from rich.console import Console
from rich.table import Table
from rich.text import Text

response = json.load(sys.stdin)
if (
    not isinstance(response, dict)
    or not isinstance(response["status"], str)
    or not isinstance(response["message"], str)
    or not isinstance(response["results"], list)
):
    sys.exit(1)
for item in response["results"]:
    if (
        not isinstance(item, dict)
        or not isinstance(item["url"], str)
        or not isinstance(item["repository"], (str, type(None)))
        or not isinstance(item["status"], str)
        or not isinstance(item["dependency_method"], (str, type(None)))
        or not isinstance(item["message"], str)
    ):
        sys.exit(1)

colors = {
    "queued": "dim",
    "installing": "yellow",
    "running": "yellow",
    "completed": "green",
    "installed": "green",
    "already_installed": "cyan",
    "partial": "yellow",
    "failed": "red",
}
console = Console(force_terminal=True, color_system="standard")
table = Table()
for column in ("Repository", "Status", "Dependencies", "Message"):
    table.add_column(column, overflow="fold")
for item in response["results"]:
    table.add_row(
        Text(item["repository"] or item["url"]),
        Text(item["status"], style=colors.get(item["status"], "")),
        Text(item["dependency_method"] or "-"),
        Text(item["message"]),
    )
summary = Text(
    response["status"].upper() + ": " + response["message"],
    style=("bold " + colors.get(response["status"], "")).strip(),
)
with console.capture() as capture:
    console.print(table)
    console.print(summary)
sys.stdout.write(capture.get())
' 2>/dev/null; then
        printf '%s\n' "$RESPONSE"
    fi
    echo "Custom node installation finished."
    return 0
}

install_additional_program() {
    # Download and install via wget
    set -o pipefail
    wget -qO- cli.runpod.net | bash >/dev/null || {
        printf 'Error: Failed to install runpodctl.\n' >&2
    }

    bash -c '
        set -e
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install openssh-server -y
        mkdir -p ~/.ssh
        cd $_
        chmod 700 ~/.ssh
        echo "$PUBLIC_KEY" >> authorized_keys
        chmod 700 authorized_keys
        service ssh start
    ' >/dev/null || {
        printf 'Error: Failed to start SSH server.\n' >&2
    }
}

install_additional() {
    uv pip install flatbuffers numpy packaging protobuf sympy coloredlogs onnx
    CUDA_VER=$(python -c "import torch; print(torch.version.cuda.replace('.', ''))" 2>/dev/null)
    if [ "$CUDA_VER" = "130" ]; then
        echo "."
    elif [ "$CUDA_VER" = "128" ]; then
        uv pip install \
            https://github.com/JamePeng/llama-cpp-python/releases/download/v0.3.34-cu128-Basic-linux-20260331/llama_cpp_python-0.3.34+cu128.basic-cp312-cp312-linux_x86_64.whl
        uv pip install flash_attn_3 \
            --find-links https://windreamer.github.io/flash-attention3-wheels/cu128_torch291
        uv pip install flash-attn==2.8.3
        uv pip install --pre \
            --index-url https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/ \
            onnxruntime-gpu==1.24.0.dev20260127002
    elif [ "$CUDA_VER" = "124" ]; then
        uv pip install \
            https://github.com/JamePeng/llama-cpp-python/releases/download/v0.3.34-cu124-Basic-linux-20260331/llama_cpp_python-0.3.34+cu124.basic-cp312-cp312-linux_x86_64.whl
        uv pip install flash-attn==2.8.3
        uv pip install --pre \
            --index-url https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/ \
            onnxruntime-gpu==1.24.0.dev20260127002
    else
        echo "Unsupported or unknown CUDA version: $CUDA_VER"
    fi

    # test additional scripts
    python3 -c "import importlib.util
[
    print(f'{n}: ' + (getattr(importlib.import_module(m), '__version__', 'installed') if importlib.util.find_spec(m) else 'NOT installed'))
    for n, m in [
        ('sageattention', 'sageattention'),
        ('flash-attn v2', 'flash_attn'),
        ('flash-attn v3', 'flash_attn_3'),
        ('llama-cpp-python', 'llama_cpp'),
    ]
]"
}

download_bunker_model() {
    local NODE_DIR="/notebooks/ComfyUI/custom_nodes/BUNNY_H3_Conditioning_Bridge"
    local MODEL_URL="https://huggingface.co/JOKER141/BUNNY_H3_Conditioning_Bridge/resolve/main/BUNNY_H3_ActionLogic_Bridge_V2.safetensors"

    if [ "$BUNKER" != "1" ]; then
        return 0
    fi

    if [ ! -d "$NODE_DIR" ]; then
        echo "Skipping BUNNY_H3 model download: $NODE_DIR not found."
        return 0
    fi

    mkdir -p "$NODE_DIR/models"
    echo "Downloading BUNNY_H3_ActionLogic_Bridge_V2.safetensors..."
    curl --silent --show-error --fail --location \
        --output "$NODE_DIR/models/BUNNY_H3_ActionLogic_Bridge_V2.safetensors" \
        "$MODEL_URL" || echo "Error: Failed to download BUNNY_H3_ActionLogic_Bridge_V2.safetensors."
}

install_additional_program &
make_directory
update_model_path
update_comfyui
install_additional
install_custom_nodes
download_bunker_model
