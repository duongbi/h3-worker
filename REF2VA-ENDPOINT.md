# Endpoint thứ hai: MiniMax-H3 ref2va (Reference → Video)

Mục đích: phim nhiều cảnh (`POST /users/story-next` của Vistora) đưa **ảnh gốc của nhân vật**
thẳng vào model video để giữ mặt, và ghim khung hình đầu đã vẽ sẵn vào frame 0 để giữ bố cục.

Endpoint này dùng **cùng image h3-worker** và **cùng network volume** với endpoint fl2va. Handler
không gắn với model nào: server gửi workflow nào thì worker chạy workflow đó. Thứ cần thêm:

- 2 file trên volume: diffusion ref2va (21GB) và LoRA turbo ref2v (2GB). Text encoder và VAE dùng chung.
- ComfyUI trong image phải đủ mới để có node `MiniMaxH3ReferenceToVideo` và `MiniMaxH3AddGuide`.
- 1 endpoint Serverless mới, và biến `RUNPOD_REF2VA_ENDPOINT_ID` ở server.

Tách endpoint riêng thay vì dùng chung một endpoint: mỗi worker chỉ giữ 1 model 21GB trong VRAM.
Nếu đổi qua lại giữa fl2va và ref2va trên cùng worker, mỗi lần đổi phải nạp lại model từ volume
(chậm), và job của user thường cũng chậm theo.

---

## 1. Build image có ComfyUI mới, KHÔNG đụng endpoint đang chạy

Mã nguồn ComfyUI master ngày 14/12/2026 (SHA `30764800f2e3f7459de852f2e9230c7beae1b386`)
đã có đủ node. Chưa chắc image đang chạy đã có, vì image đó build từ `master` của lúc trước.

GitHub → Actions → **Build & Deploy h3-worker** → **Run workflow**:

| Ô | Giá trị |
|---|---|
| `deploy` | **TẮT** (false). Bật thì workflow PATCH template hiện tại, tức là đổi luôn image của endpoint fl2va đang phục vụ user. |
| `torch_channel` | Giữ như lần build đang chạy production |
| `comfyui_version` | `30764800f2e3f7459de852f2e9230c7beae1b386` |

Ghi lại tag image theo SHA commit mà job in ra (ví dụ `ghcr.io/<user>/h3-worker:sha-xxxxxxx`).

Image mới này chỉ gắn cho endpoint ref2va. Endpoint fl2va giữ image cũ cho tới khi bạn đã chạy
thử fl2va trên image mới (gen-i2v, gen-theme) mà ra video bình thường.

## 2. Thêm model vào volume

Pod tạm, **cùng datacenter**, gắn **đúng volume** đang dùng cho endpoint fl2va (mount `/workspace`):

```bash
git clone https://github.com/<user>/h3-worker.git && cd h3-worker
VOLUME_ROOT=/workspace bash scripts/volume-add-ref2va.sh
# muốn có thêm LoRA 4 bước để so tốc độ:
VOLUME_ROOT=/workspace PROFILE=bench bash scripts/volume-add-ref2va.sh
```

Script kiểm tra còn trống ít nhất 24GB. Thiếu thì tăng dung lượng volume trong **Storage** trước.
Xong thì **xóa Pod tạm**.

## 3. Tạo template + endpoint

1. **Templates → New Template**: sao chép template fl2va hiện tại, chỉ đổi **Container Image** sang tag ở bước 1.
   Giữ nguyên toàn bộ Environment Variables (R2_*, COMFY_MAX_WAIT_SEC…).
2. **Serverless → New Endpoint**:
   - Template: template vừa tạo.
   - **Network Volume: đúng volume ở bước 2** (cùng DC).
   - GPU: như endpoint fl2va (RTX 5090 32GB). ref2va fp8 cùng kích thước với fl2va fp8.
   - Execution timeout: như endpoint fl2va (server gửi `executionTimeout` theo `RUNPOD_EXECUTION_TIMEOUT_MS`).
   - Max workers: 1–2 lúc đầu. Min/active workers: 0 nếu chấp nhận khởi động lạnh, 1 nếu muốn nhanh (tốn tiền GPU chờ).
   - Bật FlashBoot nếu endpoint fl2va đang bật.
3. Ghi lại **Endpoint ID**.

## 4. Server Vistora

```bash
# 4.1 Database: thêm cột Request.runpod_endpoint (INSTANT, không khóa bảng lâu)
mysql -u <user> -p vistora_story_maker < prisma/alter-2026-12-14-add-runpod-endpoint.sql
#     và nếu chưa chạy:
mysql -u <user> -p vistora_story_maker < prisma/alter-2026-12-14-add-story-scene.sql
```

```ini
# 4.2 .env
RUNPOD_REF2VA_ENDPOINT_ID=<endpoint id ở bước 3>
STORY_VIDEO_MODEL=ref2va          # fl2va = tắt R2V, quay về khung đầu + MiniMaxH3ImageToVideo
# Tùy chọn (đã có mặc định):
# R2V_UNET=minimax_h3_ref2va_pruned_fp8_scaled.safetensors
# R2V_LORA=minimax_h3_ref2v_turbo_8step_v1.1_768p_comfyui_bf16.safetensors   # để trống = không LoRA
# R2V_STEPS=8                      # không LoRA thì 20
# R2V_REF_IMAGE_SIZE=match         # max = giữ mặt tốt hơn nhưng chậm gấp mấy lần
```

```bash
# 4.3
npx prisma generate
pm2 restart <app vistora>
```

## 5. Chạy thử

1. Gọi `POST /users/story-next` cho một theme có nhân vật (ví dụ theme 126).
2. Log server phải có dòng `request ... → runpod ... · R2V · 5s (124f) · ... · N ref + 1 guide · turbo@1`.
   Response có `"video_model": "ref2va"`.
3. Trên RunPod, job phải chạy ở **endpoint ref2va**, không phải endpoint fl2va.
4. Lỗi thường gặp:
   - `Node 'MiniMaxH3ReferenceToVideo' not found` / `MiniMaxH3AddGuide not found`: template ref2va vẫn dùng image cũ (bước 1, 3.1).
   - `value not in list: unet_name` / `lora_name`: thiếu file trên volume, hoặc endpoint gắn nhầm volume (bước 2, 3.2).
   - Video treo `IN_QUEUE` rồi bị hoàn credit: kiểm tra đã chạy SQL 4.1 và `prisma generate` chưa (poller cần cột `runpod_endpoint` để hỏi đúng endpoint).

## Tắt nhanh nếu có sự cố

Đặt `STORY_VIDEO_MODEL=fl2va` (hoặc xóa `RUNPOD_REF2VA_ENDPOINT_ID`) rồi `pm2 restart`. Phim nhiều cảnh
quay về đường fl2va ngay. Video R2V đang chạy dở vẫn được poller và webhook xử lý bình thường, vì
endpoint của từng job đã lưu trong `Request.runpod_endpoint`. Muốn poller hỏi được các job đó thì giữ
`RUNPOD_REF2VA_ENDPOINT_ID` cho tới khi chúng chạy xong.
