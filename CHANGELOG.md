# Changelog

## M8 — Freeze recovery, audio telemetry and complete logs

- Add complete-log Copy and an Important/All overlay selector; promote audio, stats, SPS, IDR and watchdog diagnostics into Important.
- Parse SPS with an independently tested H.264 syntax parser; log full SPS/PPS hex on parse failure while leaving decode unaffected. Apply new codec parameter sets to the next frame regardless of timestamps.
- Track per-second IDR count/interval/age, needs-IDR wait, and audio RTP/decode/enqueue/underrun/drop counters. Watchdog flushes/rebuilds format after video input continues but no frame is enqueued for two seconds.
- Remove indefinite wait-for-IDR recovery. Hide stale P frames with `DoNotDisplay`, retain reference frames while catching up, flush only above 30 queued frames, and resume without waiting for an IDR. Recovery waits have a 1.5-second timeout.
- Increase AAC/ALAC AudioQueue buffers to 16, prebuffer 120 ms before playback, reuse AES-CBC cryptor and buffers, apply RTSP volume, and log first/no RTP packet evidence.
- Return 200 with CSeq/keep-alive for unknown GET/POST including `/audioMode`; verify the package and build markers on CI.
- The device's exact 17-byte SPS hex was not present in the supplied overlay log or repository. Full hex logging is added; test vectors cover Baseline and High@4.1 parsing but are not claimed as captured device bytes.

## M7 — Low-latency mirror pipeline and telemetry

- Record one-second input/output FPS, video kbps, SPS WxH/profile/level, receive-to-enqueue average/max latency, pending queue, overload drops, main-thread stall and `/feedback` gap in the screen overlay and log.
- Give each RTSP peer its own serial high-QoS queue; separate mirror reader, bounded reusable packet pool, ordered user-interactive AES/NAL decoder and `AVSampleBufferDisplayLayer` readiness queue. Batch log file writes once per second off media/control paths.
- Bound renderer backlog to three frames, drop stale reference chains until IDR, preserve the displayed image while waiting, set sample dependencies, and recover failed layers from the latest SPS/PPS.
- Advertise display profiles A (1024x768), B (1280x720) and C (1920x1080), each at 30 FPS; two-finger long press cycles and persists the profile for the next `/info`/connection. UxPlay builds these fields from its configured display size, so the values are hints; the SPS log is the proof of the size actually sent by a client.
- Add RTSP `TCP_NODELAY`, 1 MiB requested mirror `SO_RCVBUF`, and optional AspectFill control; AspectFit remains the default.
- Keep successful packet/frame processing off the log path, emit the first-frame UI transition once, preallocate reusable receive buffers at 64 KiB, and report the display profile captured for the active connection.
- The preceding real-device build `21a22b0` displayed video (`pkts=1051`, `dec=993`, `enq=992`, layer `Rendering`). M7 needs a new device run to establish A/B/C compliance and real FPS/latency; CI validates compilation and package contents only.

## M6 — Mirror AES-CTR calibration and video diagnostics

- Đối chiếu UxPlay `crypto.c`/`mirror_buffer.c`: `sha_init()` thực thi SHA-512 dù một comment gọi là SHA-256; khóa mirror được trộn `ekey[16] || ecdh_secret[32]`, sau đó dẫn xuất AES-CTR key/IV từ nhãn `AirPlayStreamKey/IV<streamConnectionID>` và lấy 16 byte đầu.
- Thêm hiệu chuẩn 3 packet video đầu giữa các tổ hợp SHA-512/SHA-256 và có/không có `ecdh_secret`; CTR context giữ liên tục qua packet. Ghi biến thể được chọn hoặc hex 32 byte đầu của packet gốc và mọi plaintext ứng viên nếu không có AVCC hợp lệ.
- Ghi metadata từng packet trong 40 packet đầu; thêm thống kê mỗi giây về packet/decode/NAL/enqueue/layer, OSStatus CoreMedia, error/status của `AVSampleBufferDisplayLayer`, cùng dòng thống kê nhỏ trên màn hình.
- Chuyển mọi thao tác layer lên main queue, đặt frame theo bounds, giữ IDR khi layer chưa sẵn sàng, bỏ P frame cũ, đặt DisplayImmediately/NotSync và chỉ ẩn màn hình chờ sau khi sample được enqueue. TEARDOWN/disconnect flush và hiện lại màn hình chờ.
- Lỗi khởi tạo audio chỉ bỏ audio stream và ghi log, không chủ động dừng mirror/video hoặc đóng kết nối RTSP.
- Build label `M6 | build <id>`. Chưa có thiết bị thật để xác nhận candidate nào hợp lệ hoặc layer chuyển sang `Rendering`; CI kiểm tra build/package và marker diagnostics, không chứng minh video được giải mã thực tế.

## M5 — RTSP state and idle connection handling

- Sửa nguyên nhân thiết bị thật đóng kết nối: `RECORD` luôn trả `RTSP/1.0 200 OK`, echo CSeq và gửi `Audio-Latency: 11025`, không phụ thuộc SETUP streams.
- Session `SETUP` không có streams vẫn được chấp nhận; trả `timingPort` thực và `eventPort` trên TCP listener 7000. Hỗ trợ `GET_PARAMETER`, `SET_PARAMETER`, `FLUSH`, `POST /feedback`, `POST /command` và `POST /event`; request chưa hỗ trợ log body hex và trả 501 giữ keep-alive.
- Idle TCP channels tiếp tục chờ theo blocking receive timeout mà không busy-loop hoặc log EAGAIN; log peer close cùng request/response gần nhất và thời gian.
- Overlay chỉ hiển thị tối đa 200 dòng quan trọng; log chi tiết vẫn được giữ nguyên trong file. Ghi log tên stream type 110, packet mirror đầu tiên và lần đầu frame được enqueue lên `AVSampleBufferDisplayLayer`. Màn hình chờ ghi `M5 | build <id>`.
- Bằng chứng thiết bị từ build `ca2e093`: handshake tới RECORD, nhưng server trả 455 và iPhone đóng socket. M5 sửa đúng response 455; streams/media của bản M5 vẫn cần xác minh trên iPad/iPhone thật.

## DIAG — DNS-SD /info and socket lifecycle diagnostics

- Đối chiếu `raop_handler_info` cùng DNS-SD TXT builders của UxPlay; thêm AirPlay TXT `pw=false`, RAOP TXT `rhd=5.6.0.0` và `sv=false`, sửa `deviceid` sang chữ thường.
- Sắp xếp/caching TXT bytes; log raw hex và từng key/value cho service/port trước DNSServiceRegister; so byte-for-byte TXT AirPlay với `txtAirPlay` trong `/info`.
- Log mọi TCP accept (peer IP/port), recv/send (byte count/errno), response byte totals và lý do server đóng. Giữ socket sau response `/info` tối thiểu 60 giây nếu peer không đóng.
- Thiết bị thật trước DIAG chỉ gửi GET `/info` và chưa gửi `POST /pair-setup`; M2–M4 chưa được xác minh trên iPhone/iPad, không coi là hoạt động thực tế.

## 0.1.0 - Giai đoạn 1

- Tạo ứng dụng Theos rootful cho iPad armv7, iOS 9.0+.
- Quảng bá dịch vụ `_airplay._tcp` và `_raop._tcp` trên cổng 7000 bằng `DNSServiceRegister`.
- Mở TCP listener, trả thông tin plist cho `GET /info` và ghi nhật ký vào `/var/mobile/airreceiver.log`.
- Thêm màn hình chờ, nút bật/tắt nhãn debug và workflow build `.deb` trên macOS.
- Ban đầu pairing, FairPlay, SETUP và truyền media chưa được triển khai; các mốc tiếp theo triển khai dần các giao thức này.

## Giai đoạn 2–4 — diagnostics / partial

- Thêm log overlay cảm ứng ba ngón/nhấn giữ góc, giới hạn hiển thị 200 dòng, `Xóa`, `Copy`.
- Ghi request/header chính, response status và nguyên nhân request lỗi; phân biệt status line RTSP/HTTP, đọc header tối đa 64 KiB, body nhị phân tối đa 1 MiB, hỗ trợ nhiều request keep-alive và log hex khi từ chối request.
- Thêm build ID ở màn hình chờ và artifact mang commit ngắn; thêm `AirPlayConfig.h` cho các TXT record chính.
- FairPlay, H.264 receive/decode/display, audio, background mode và watchdog được triển khai từng phần ở các mốc sau; chưa xác minh bằng thiết bị thật.

## M1 — `/info` response and persistent identity

- Giữ protocol version từ request line và trả RTSP status line, CSeq, `Server: AirTunes/220.68`, `Content-Type` và body length đồng nhất cho response.
- Trả binary plist; đọc qualifier request để trả `txtAirPlay`/`txtRAOP` TXT bytes theo logic `raop_handler_info` của UxPlay; thông tin thường có identity, feature bitmask, audio capabilities và display.
- Vendor TweetNaCl public-domain implementation; tạo và tái dùng Ed25519 identity ở `/var/mobile/Library/airreceiver_key.bin`. Cùng public key được dùng trong TXT records và `/info`; log full `/info` response bytes.
- Mốc hiển thị `M1` cùng build ID. Cần xác minh trên iPhone thật rằng `GET /info` được chấp nhận và xuất hiện request `POST /pair-setup`; CI chỉ xác nhận build/package và nội dung binary.
- CI chuyển sang runner `macos-15-intel` sau khi `macos-latest` (ARM64) hết thời gian chờ trước khi khởi chạy job.
- Chuẩn hóa SDK device cho linker iOS hiện đại: bỏ các slice i386/x86_64 của Simulator và khai báo ba hàm C chuẩn `memcmp`/`memcpy`/`memset` còn thiếu trong umbrella `libSystem` stub (runtime vẫn cung cấp qua libSystem).

## M2 — Legacy pair-setup and pair-verify

- `POST /pair-setup` chấp nhận body Ed25519 32-byte và trả public key receiver dạng raw 32-byte, không dùng SRP/PIN.
- `POST /pair-verify` triển khai hai pha X25519, chữ ký Ed25519, SHA-512 key derivation và AES-CTR với counter continuation tương thích UxPlay.
- Pairing state tồn tại trong một TCP connection; request malformed trả `400`, chữ ký sai trả `470`, lỗi crypto trả `500`, đều có CSeq/protocol status line và log nguyên nhân.
- Bổ sung self-test trên CI mô phỏng client-side pairing và xác minh chữ ký cả hai chiều. Không thay thế kiểm tra iPhone thật; FairPlay vẫn chưa có.
- Màn hình chờ hiển thị `M2` cùng build ID.

## M3 — FairPlay v3

- Vendor PlayFair C sources từ UxPlay, giữ license/attribution, bỏ phụ thuộc OpenSSL và biên dịch phần C với `-fno-objc-arc`.
- Triển khai `/fp-setup` v3: pha 1 nhận 16 byte/trả 142 byte; pha 2 nhận 164 byte/trả 32 byte; wrapper giải mã `ekey` 72 byte thành khóa 16 byte để dùng ở SETUP.
- Request sai hoặc version chưa hỗ trợ trả `400` và log nguyên nhân; endpoint `/fp-setup` không còn trả `501`.
- Thêm CI self-test cho bốn mode pha 1, định dạng phản hồi pha 2 và từ chối version 2. Chưa có vector thực để xác minh kết quả giải mã `ekey`, và chưa xác minh với thiết bị Apple thật.
- Màn hình chờ hiển thị `M3` cùng build ID.

## M4 — SETUP/RECORD và H.264 video path

- Đọc SETUP binary plist, xác thực ekey/eiv, giải mã FairPlay key, áp dụng SHA-512 trên `aeskey[16] || ecdh_secret[32]` khi Pair-Verify đã hoàn tất, rồi trả port trong plist. M6 sửa ghi chú SHA-256 ban đầu sau khi đối chiếu `sha_init()` của UxPlay.
- Mở TCP mirror listener, nhận packet 128-byte header + payload theo framing UxPlay (payload size little-endian, NTP timestamp big-endian), dẫn xuất AES-CTR key/IV từ `streamConnectionID`, giới hạn kích thước, log packet/NAL và parse SPS/PPS.
- Tạo `CMVideoFormatDescription`/`CMSampleBuffer` từ SPS/PPS và AVCC NAL units; hiển thị bằng `AVSampleBufferDisplayLayer` AspectFit, xử lý thay đổi format, disconnect/reconnect và TEARDOWN.
- Thêm UDP timing port và NTP probes; offset chưa được tính từ phản hồi, sample dùng DisplayImmediately.
- `SETUP` type 96 hỗ trợ ALAC (`ct=2`) và AAC-ELD (`ct=8`): mở data/control UDP sockets, giải mã payload AES-CBC, chuyển codec frame thành PCM bằng `AudioConverter`, phát qua `AudioQueue`.
- Thêm `UIBackgroundModes=audio` và Playback audio session. Audio retransmission/reordering, mapping RTP/NTP timestamp để đồng bộ A/V, watchdog và LaunchDaemon chưa hoàn chỉnh.
- `RECORD` chấp nhận sau khi có media stream. Màn hình chờ hiển thị `M4` cùng build ID. Build/package CI không thay thế test AirPlay trên thiết bị thật; FairPlay ekey, video/audio decode và nền chưa được xác minh trên iPhone/iPad.
