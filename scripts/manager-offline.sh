#!/usr/bin/env bash
# =============================================================================
#  ComfyUI-Manager: tắt tải registry lúc khởi động.
#
#  Triệu chứng nếu không có: hàng trăm dòng "FETCH ComfyRegistry Data: n/176"
#  mỗi lần boot, kéo dài ~3 phút 10 GPU trả tiền, và treo hẳn nếu api.comfy.org
#  chậm. Trên Serverless đó là 3 phút cold start cho MỖI worker lạnh.
#
#  `/start.sh` của base image CÓ đặt offline, nhưng ghi vào đường dẫn CŨ
#  `user/default/ComfyUI-Manager/config.ini`. ComfyUI 0.33.0 của ta lại đọc
#  `user/__manager/config.ini` (System User API, từ 0.3.76+) — chính ComfyUI in
#  đường dẫn đó ra lúc khởi động. Nên offline chưa bao giờ ăn. Ghi vào CẢ HAI
#  cho chắc, bất kể phiên bản.
#
#  network_mode chỉ đọc được từ config.ini — không có env var, không có cờ CLI.
#  Workflow của ta chỉ dùng node core nên không cần Manager online bao giờ.
#  Cần cài node qua Manager thì đặt COMFY_MANAGER_NETWORK_MODE=public.
#
#  VÌ SAO LÀ FILE RIÊNG (07/09/2026): đoạn này từng nằm trong `pod-start.sh`,
#  nên CHỈ chế độ Pod được hưởng. Đường Serverless — đúng cái đường trả giá
#  đắt nhất cho cold start — không bao giờ chạy tới nó. Giờ `h3-entrypoint.sh`
#  gọi nó trước khi rẽ nhánh, nên cả hai chế độ cùng ăn.
#
#  Script này CỐ Ý không `set -e`: đặt được thì tốt, không đặt được thì chỉ
#  chậm chứ không sai. Đừng để nó chặn container khởi động.
# =============================================================================

MANAGER_MODE="${COMFY_MANAGER_NETWORK_MODE:-offline}"

python - "$MANAGER_MODE" <<'PY' || echo "[manager-offline] ⚠ không đặt được network_mode (bỏ qua)" >&2
import configparser, os, sys
mode = sys.argv[1]
for path in ("/comfyui/user/__manager/config.ini",
             "/comfyui/user/default/ComfyUI-Manager/config.ini"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    cp = configparser.ConfigParser()
    cp.read(path)                       # file chưa có thì đọc rỗng, không lỗi
    if not cp.has_section("default"):
        cp.add_section("default")
    cp.set("default", "network_mode", mode)
    with open(path, "w") as f:
        cp.write(f)
    print(f"[manager-offline] network_mode={mode} → {path}", flush=True)
PY
