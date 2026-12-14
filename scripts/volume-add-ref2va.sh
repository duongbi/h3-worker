#!/usr/bin/env bash
# =============================================================================
#  Thêm MiniMax-H3 ref2va (Reference → Audio-Video) vào network volume ĐANG CÓ.
#
#  ref2va dùng CHUNG text encoder (qwen3vl nvfp4) và VAE (video fp16 + audio fp32)
#  với fl2va — chỉ cần thêm file diffusion + LoRA turbo. Endpoint ref2va dùng
#  ĐÚNG Docker image h3-worker hiện tại (handler không gắn với model nào: server
#  gửi workflow nào thì chạy workflow đó), chỉ khác workflow + endpoint.
#
#  CHẠY Ở ĐÂU: Pod tạm gắn volume đang dùng cho endpoint fl2va, mount /workspace.
#      VOLUME_ROOT=/workspace bash volume-add-ref2va.sh
#      VOLUME_ROOT=/workspace PROFILE=bench bash volume-add-ref2va.sh   # thêm LoRA 4 bước để so
#
#  Cần trống ~24GB (core) / ~26GB (bench). Volume thiếu chỗ thì tăng size volume
#  trong RunPod Storage trước (tăng được, không giảm được).
# =============================================================================
set -euo pipefail

VOLUME_ROOT="${VOLUME_ROOT:-/workspace}"
MODELS="${VOLUME_ROOT}/ComfyUI/models"
PROFILE="${PROFILE:-core}"

log()  { echo -e "\n\033[1m==> $*\033[0m"; }
warn() { echo "⚠  $*" >&2; }
die()  { echo "✗  $*" >&2; exit 1; }

[ -d "$MODELS" ] || die "Không thấy $MODELS. Đây có đúng volume đang chạy fl2va không? (chạy volume-setup.sh trước)"

case "$PROFILE" in
    core)  NEED_GB=24 ;;
    bench) NEED_GB=26 ;;
    *)     die "PROFILE phải là core | bench (đang là '$PROFILE')" ;;
esac
FREE_GB="$(df -BG --output=avail "$VOLUME_ROOT" | tail -1 | tr -dc '0-9')"
log "Volume $VOLUME_ROOT còn ${FREE_GB}GB trống · PROFILE=$PROFILE cần ~${NEED_GB}GB"
[ "${FREE_GB:-0}" -ge "$NEED_GB" ] || die "Không đủ chỗ. Tăng dung lượng volume trong RunPod → Storage rồi chạy lại."

command -v hf >/dev/null 2>&1 || pip install -q -U "huggingface_hub[cli]"
pip install -q -U hf_transfer 2>/dev/null && export HF_HUB_ENABLE_HF_TRANSFER=1 || \
    warn "không cài được hf_transfer — tải chậm hơn nhưng vẫn chạy"
mkdir -p "$MODELS/diffusion_models" "$MODELS/loras"

# Cùng quy tắc --local-dir với volume-setup.sh (bẫy 17/08):
#   Comfy-Org/MiniMax-H3 giữ thư mục con → --local-dir = $MODELS
#   lightx2v/Minimax-h3-Turbo để file ở gốc → --local-dir = $MODELS/loras
grab() {
    local repo="$1" dest="$2"; shift 2
    local args=()
    for f in "$@"; do args+=(--include "$f"); done
    hf download "$repo" "${args[@]}" --local-dir "$dest"
    rm -rf "$dest/.cache" "${HF_HOME:-$HOME/.cache/huggingface}/hub" 2>/dev/null || true
}

log "[1] Diffusion ref2va pruned fp8_scaled (21GB) — cùng định dạng với fl2va đang chạy ổn"
grab Comfy-Org/MiniMax-H3 "$MODELS" \
     "diffusion_models/minimax_h3_ref2va_pruned_fp8_scaled.safetensors"

log "[2] Turbo LoRA ref2v 8 bước v1.1 768p (2.0GB) — mặc định của server (R2V_LORA)"
grab lightx2v/Minimax-h3-Turbo "$MODELS/loras" \
     "minimax_h3_ref2v_turbo_8step_v1.1_768p_comfyui_bf16.safetensors"

if [ "$PROFILE" = "bench" ]; then
    log "[3] Turbo LoRA ref2v 4 bước v1.0 768p (2.0GB) — để so tốc độ/chất lượng"
    grab lightx2v/Minimax-h3-Turbo "$MODELS/loras" \
         "minimax_h3_ref2v_turbo_4step_v1.0_768p_comfyui_bf16.safetensors"
fi

log "Kiểm tra"
fails=0
verify() {
    local rel="$1" min_mb="$2" path="$MODELS/$1"
    if [ ! -f "$path" ]; then echo "  ✗ THIẾU  $rel"; fails=$((fails+1)); return; fi
    local mb; mb=$(( $(stat -c %s "$path") / 1024 / 1024 ))
    if [ "$mb" -lt "$min_mb" ]; then echo "  ✗ CỤT    $rel — ${mb}MB (<${min_mb}MB)"; fails=$((fails+1))
    else printf "  ✓ %6sMB  %s\n" "$mb" "$rel"; fi
}
verify "diffusion_models/minimax_h3_ref2va_pruned_fp8_scaled.safetensors"     19000
verify "loras/minimax_h3_ref2v_turbo_8step_v1.1_768p_comfyui_bf16.safetensors" 1700
[ "$PROFILE" = "bench" ] && verify "loras/minimax_h3_ref2v_turbo_4step_v1.0_768p_comfyui_bf16.safetensors" 1700
# File DÙNG CHUNG với fl2va — phải có sẵn từ volume-setup.sh
verify "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" 13000
verify "vae/minimax_h3_video_vae_fp16.safetensors"                   4000
verify "vae/minimax_h3_audio_vae_fp32.safetensors"                    450

log "Thư mục lồng sai (phải KHÔNG có dòng nào)"
find "$MODELS" -mindepth 3 -name '*.safetensors' -printf '  ✗ %p\n' | tee /tmp/nested.txt
[ -s /tmp/nested.txt ] && fails=$((fails+1)) || echo "  ✓ không có"
df -h "$VOLUME_ROOT" | tail -1

[ "$fails" -eq 0 ] || die "$fails mục hỏng. Chạy lại — hf download chỉ tải phần còn thiếu."
cat <<'EOF'

✓ Volume đã có ref2va. Tiếp theo: xem REF2VA-ENDPOINT.md (tạo endpoint thứ hai,
  cùng image, cùng volume) rồi điền RUNPOD_REF2VA_ENDPOINT_ID vào .env của server.
EOF
