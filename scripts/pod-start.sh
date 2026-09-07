#!/usr/bin/env bash
# =============================================================================
#  Khởi động h3-worker ở chế độ POD (thay cho /start.sh của Serverless).
#
#  Dùng CHÍNH image ghcr.io/duongbi/h3-worker đang chạy trên Serverless — chỉ
#  đổi lệnh khởi động. Không build image riêng cho Pod: hai image sẽ lệch nhau
#  sau vài tuần và mọi số đo so sánh giữa Pod với Serverless thành vô nghĩa.
#
#  Đặt ở RunPod → Pod → Container Start Command:
#      bash -c "curl -fsSL <raw-url>/pod-start.sh -o /pod-start.sh && bash /pod-start.sh"
#  hoặc COPY sẵn vào image rồi chỉ cần:  bash /pod-start.sh
# =============================================================================
set -euo pipefail

log() { echo "[pod-start] $*"; }

# ---- Volume ---------------------------------------------------------------
# extra_model_paths.yaml trong image trỏ cứng vào /runpod-volume/ComfyUI/models.
# Trên Pod, RunPod mount network volume theo "Volume Mount Path" bạn khai trong
# form tạo Pod — mặc định là /workspace. Nếu bạn để mặc định thì tạo symlink,
# đỡ phải sửa image.
if [ ! -d /runpod-volume ] && [ -d /workspace/ComfyUI/models ]; then
    log "Không thấy /runpod-volume nhưng /workspace có models → tạo symlink."
    ln -sfn /workspace /runpod-volume
fi

if [ ! -d /runpod-volume/ComfyUI/models/diffusion_models ]; then
    log "!! /runpod-volume/ComfyUI/models/diffusion_models KHÔNG tồn tại."
    log "!! Network volume chưa gắn, hoặc Volume Mount Path sai."
    log "!! Nội dung /runpod-volume:"; ls -la /runpod-volume 2>/dev/null || true
    log "!! Nội dung /workspace:";     ls -la /workspace     2>/dev/null || true
    exit 1
fi
log "Weights: $(ls -1 /runpod-volume/ComfyUI/models/diffusion_models/*.safetensors 2>/dev/null | wc -l) file."

# ---- Biến bắt buộc --------------------------------------------------------
# Thiếu biến R2 thì job vẫn sampling xong 5 phút rồi mới chết lúc upload —
# đúng cái bẫy đã dính trên Serverless. Chặn ngay từ lúc khởi động.
missing=()
for v in R2_BUCKET R2_ENDPOINT_URL R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY; do
    [ -n "${!v:-}" ] || missing+=("$v")
done
if [ ${#missing[@]} -gt 0 ]; then
    log "!! Thiếu biến môi trường: ${missing[*]}"
    log "!! Đặt ở RunPod → Pod → Edit → Environment Variables."
    exit 1
fi
[ -n "${POD_API_KEY:-}" ] || log "⚠ POD_API_KEY trống — cổng proxy của Pod là công khai."

# ---- Driver của máy vs bản build của torch --------------------------------
# torch cu130 đòi driver Linux >= 580.65.06. Máy RunPod còn r570/r575 sẽ chết
# với "The NVIDIA driver on your system is too old (found version 12080)".
# Thông báo đó chỉ sai đường ("liên hệ RunPod support") — thực ra chỉ là bốc
# trúng máy cũ. In rõ ở đây để khỏi mất một vòng debug. Đã dính 22/08/2026.
DRV="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 || true)"
TORCH_CUDA="$(python -c 'import torch;print(torch.version.cuda or "")' 2>/dev/null || true)"
log "driver=${DRV:-không đọc được} · torch build cho CUDA ${TORCH_CUDA:-?}"

case "$TORCH_CUDA" in
  13*)
    DRV_MAJOR="${DRV%%.*}"
    if [ -n "$DRV_MAJOR" ] && [ "$DRV_MAJOR" -lt 580 ] 2>/dev/null; then
        log "!! KHÔNG TƯƠNG THÍCH: torch build cho CUDA 13 nhưng driver $DRV < 580.65.06."
        log "!! Máy này không chạy được image cu130. KHÔNG phải máy hỏng, đừng báo support."
        log "!!"
        log "!! Sửa cách 1 (nên làm): xoá Pod, deploy lại, mở Filters ở trang deploy và"
        log "!!   chọn CUDA Versions = 13.0. Serverless của bạn vẫn chạy cu130 bình thường"
        log "!!   nên DC này CÓ máy đủ driver — lần này chỉ là bốc trúng máy cũ."
        log "!! Sửa cách 2 (khi DC hết máy CUDA 13.0): build ảnh dự phòng cu128 ở"
        log "!!   GitHub → Actions → Build & Deploy h3-worker → Run workflow →"
        log "!!   torch_channel = cu128, rồi dùng image tag <sha>-cu128. CHẬM HƠN cu130."
        exit 1
    fi
    ;;
esac

# ---- ComfyUI-Manager: tắt tải registry lúc khởi động ----------------------
# Đã tách sang /manager-offline.sh để đường Serverless cũng được hưởng —
# h3-entrypoint.sh gọi nó trước khi rẽ nhánh. Giữ lời gọi ở đây để
# `bash /pod-start.sh` chạy tay (không qua entrypoint) vẫn đúng.
# Chạy hai lần vô hại: script ghi đè cùng một giá trị.
# Cố ý dùng `if` chứ không phải `[ ... ] && ...`: dưới `set -e`, một danh sách
# `&&` thất bại ở vế trái làm THOÁT cả script. File thiếu thì đáng lẽ chỉ
# chậm, hoá ra lại giết container trước khi in được lý do.
if [ -f /manager-offline.sh ]; then bash /manager-offline.sh || true; fi

# ---- ComfyUI --------------------------------------------------------------
# --highvram: Pod sống lâu, giữ weights thường trú là mục đích chính của việc
#   đổi sang Pod. Card 32GB không đủ chỗ thì BỎ cờ này (aimdo tự xoay), card
#   96GB thì bật để không stream lại gì giữa các job.
COMFY_ARGS="${COMFY_ARGS:---listen 0.0.0.0 --port 8188}"
if [ "${COMFY_SAGE_ATTENTION:-0}" = "1" ]; then
    COMFY_ARGS="$COMFY_ARGS --use-sage-attention"
    log "SageAttention: BẬT"
fi

export COMFY_HOST="${COMFY_HOST:-127.0.0.1:8188}"

start_comfy() {
    log "ComfyUI: python -u /comfyui/main.py $COMFY_ARGS"
    # shellcheck disable=SC2086
    python -u /comfyui/main.py $COMFY_ARGS &
    COMFY_PID=$!
    log "ComfyUI PID=$COMFY_PID"
}

# `kill -0` báo "còn sống" cả với tiến trình đã chết nhưng chưa được reap
# (zombie) — đúng trạng thái một tiến trình vừa bị OOM killer giết rơi vào
# trong khoảnh khắc trước khi cha nó gọi wait(). Nên đọc thẳng /proc.
alive() {
    grep -qs '^State:[[:space:]]*[^Z]' "/proc/$1/status"
}

start_comfy

log "pod_server trên cổng ${POD_PORT:-8000}"
python -u /pod_server.py &
SERVER_PID=$!

trap 'kill "$COMFY_PID" "$SERVER_PID" 2>/dev/null || true' EXIT INT TERM

# ---- Watchdog -------------------------------------------------------------
# VÌ SAO CÓ (27/08/2026):
#
# Bản cũ chạy `python -u /pod_server.py` ở foreground và đặt
# `trap 'kill $COMFY_PID' EXIT`. Comment cạnh cái trap đó mô tả CHÍNH XÁC lỗi
# đáng sợ nhất — "ComfyUI chết mà pod_server còn sống thì Pod trông vẫn khoẻ
# trong khi mọi job đều hỏng" — nhưng đoạn code lại canh NGƯỢC CHIỀU: nó giết
# ComfyUI khi pod_server thoát, còn chiều kia thì bỏ trống.
#
# Và đúng chiều bỏ trống là chiều đã xảy ra. 16:09 ngày 27/08/2026 OOM killer
# chọn ComfyUI vì nó là tiến trình lớn nhất. Container không hề restart.
# pod_server sống tiếp, `/ping` vẫn trả 200, và mọi job sau đó chết với
# "[Errno 111] Connection refused".
#
# Giờ thì canh cả hai chiều.
COMFY_MAX_RESTARTS="${COMFY_MAX_RESTARTS:-10}"
restarts=0

while true; do
    sleep 10

    # pod_server chết → kéo cả Pod xuống để RunPod restart container.
    # Không có pod_server thì Pod không còn cổng nào để nhận job: giữ nó sống
    # chỉ để ComfyUI chạy không là đốt tiền GPU.
    if ! alive "$SERVER_PID"; then
        log "!! pod_server đã thoát → dừng Pod (RunPod sẽ restart container)."
        wait "$SERVER_PID" 2>/dev/null || true
        exit 1
    fi

    # ComfyUI chết → bật lại. Đây là ca OOM killer.
    if ! alive "$COMFY_PID"; then
        wait "$COMFY_PID" 2>/dev/null || true
        restarts=$((restarts + 1))
        log "!! ComfyUI (PID $COMFY_PID) đã chết — lần $restarts/$COMFY_MAX_RESTARTS."
        log "!! Nghi phạm số một là OOM killer. Xác nhận bằng:"
        log "!!   dmesg -T 2>/dev/null | grep -i 'killed process' | tail -5"
        log "!!   cat /sys/fs/cgroup/memory/memory.max_usage_in_bytes"

        if [ "$restarts" -gt "$COMFY_MAX_RESTARTS" ]; then
            log "!! Quá $COMFY_MAX_RESTARTS lần — dừng hẳn."
            log "!! Bật lại mãi chỉ che mất một lỗi thật. Đọc log phía trên."
            exit 1
        fi

        log "!! Bật lại ComfyUI. Trong lúc nạp weights, pod_server trả 503 cho"
        log "!! /ping và /run — backend rơi về Serverless, không job nào lọt vào hố."
        start_comfy
    fi
done
