# AirReceiver9

Ứng dụng thu AirPlay Mirroring dành cho iPad jailbreak, iOS 9.x, armv7/A5. Build `21a22b0` đã hiển thị video trên iPad mini 1: overlay ghi `pkts 1051 | dec 993 | enq 992 | layer Rendering`. M7 tách reader/decode/enqueue khỏi RTSP/UI, thêm đo hiệu năng, giới hạn frame backlog và profile display A/B/C; M7 chưa được xác minh trên thiết bị thật.

## Đã triển khai

- Ứng dụng iPad hiển thị `Đang chờ kết nối` và tên `iPad Screen`.
- Đăng ký `_airplay._tcp` và `_raop._tcp` bằng `DNSServiceRegister`; TXT record dùng các key/value mặc định UxPlay, ghi hex và giải mã từng key trước khi register.
- Mở TCP cổng 7000. Request line được giữ protocol version; RTSP request nhận status line `RTSP/1.0`, CSeq echo và `Server: AirTunes/220.68`.
- `/info` trả binary plist bằng `NSPropertyListBinaryFormat_v1_0`. Request có qualifier `txtAirPlay`/`txtRAOP` nhận TXT record dạng binary plist theo handler UxPlay; request thông tin thường nhận `deviceID`, `features`, `model`, `sourceVersion`, `name`, `pk`, `pi`, capability audio/display.
- Ed25519 keypair được sinh một lần, tự kiểm tra chữ ký, lưu tại `/var/mobile/Library/airreceiver_key.bin` với mode `0600`; cùng public key được quảng bá trong cả mDNS TXT record và `/info`.
- Log ghi toàn bộ bytes response `/info` dạng hex. Góc màn hình hiển thị mốc hiện hành và build ID.
- `OPTIONS` trả danh sách method RTSP. `GET_PARAMETER`, `SET_PARAMETER`, `FLUSH`, `TEARDOWN`, `POST /feedback`, `POST /command` và `POST /event` được chấp nhận; method/path chưa hỗ trợ trả `501` mà vẫn giữ keep-alive. Request được log cùng `CSeq`, `Content-Type`, `Content-Length`, `Transport`, `Session`, `User-Agent` và stream/session ID (không ghi `Authorization`).
- Legacy `POST /pair-setup` (raw Ed25519 public key) và hai pha `POST /pair-verify` (X25519, Ed25519, SHA-512, AES-CTR) được triển khai theo thứ tự byte/handshake của UxPlay, không dùng SRP hoặc PIN. Pair state nằm trong TCP connection.
- `POST /fp-setup` triển khai hai pha FairPlay v3 theo UxPlay: body 16 byte trả 142 byte, body 164 byte trả 32 byte; `ekey` 72 byte được giải mã bằng mã PlayFair thuần C. Unsupported version/malformed body trả `400` có log, không trả response giả. C code biên dịch với `-fno-objc-arc`; không dùng OpenSSL.
- `SETUP` đọc binary plist, kiểm tra `ekey`/`eiv`, giải mã AES key qua FairPlay, kết hợp legacy X25519 secret như UxPlay, mở TCP mirror data port và trả `dataPort` trong binary plist. Session SETUP không có streams vẫn trả `timingPort` và `eventPort` trên listener TCP 7000; type `110` mở mirror và type `96` thiết lập audio. `RECORD` luôn trả `200 OK` và `Audio-Latency: 11025`, độc lập với thứ tự hoặc sự hiện diện streams.
- M7 chạy mỗi RTSP peer trên serial queue riêng; mirror receive dùng buffer pool có giới hạn, giải mã AES/NAL tuần tự trên queue ưu tiên cao và enqueue qua `requestMediaDataWhenReady` trên queue riêng. Renderer giữ backlog tối đa ba frame, bỏ reference chain tới IDR khi quá tải và ghi log xuống file theo lô mỗi giây.
- Overlay M7 cập nhật mỗi giây input/output FPS, kbps, WxH/profile/level SPS thực tế, latency nhận-đến-enqueue trung bình/cao nhất, queue/drop, main-thread stall và khoảng cách `/feedback`. Hai ngón giữ một giây trên thanh stats hoặc log overlay đổi profile A 1024x768, B 1280x720, C 1920x1080 (30 FPS), lưu cho kết nối sau. UxPlay quảng bá các trường display từ cấu hình receiver; client có thể bỏ qua hint, nên log SPS mới xác nhận độ phân giải gửi thực tế.
- TCP mirror reader đọc đủ header 128-byte và body nhị phân, giới hạn payload, hiệu chuẩn 3 packet video giữa các biến thể SHA-512/SHA-256 có/không trộn `ecdh_secret`, rồi giữ AES-CTR context liên tục giữa các packet. Theo mã UxPlay, `sha_init()` thực tế dùng SHA-512: `SHA-512(ekey[16] || ecdh_secret[32])`, lấy 16 byte đầu; sau đó hash `AirPlayStreamKey<streamConnectionID> || aeskey[16]` và `AirPlayStreamIV<streamConnectionID> || aeskey[16]`, cũng lấy 16 byte đầu. Ghi rõ biến thể được chọn trong log; nếu không có AVCC hợp lệ thì log 32 byte đầu của dữ liệu gốc và từng kết quả.
- `VideoRenderer` tạo `CMVideoFormatDescription` từ SPS/PPS, dựng `CMSampleBuffer` từ AVCC NAL data với PTS chuyển từ timestamp Q32.32 và enqueue trên queue readiness riêng. IDR không gắn NotSync; P-frame gắn NotSync/DependsOnOthers. AspectFit mặc định, AspectFill bật được từ log overlay; log OSStatus khi đổi format hoặc khi CoreMedia/layer lỗi, không ghi log thành công cho từng frame.
- Audio SETUP type `96` cho `ct=2` (ALAC) và `ct=8` (AAC-ELD) mở data/control UDP port, giải mã AES-CBC từng gói theo UxPlay, giải mã PCM bằng `AudioConverter` với codec cookie tương ứng, rồi phát qua `AudioQueue`. RTP sequence/timestamp và codec frame lỗi được log; duplicate AAC timestamps bị loại bỏ. Lỗi khởi tạo audio được log và không chủ động dừng mirror/video hoặc đóng RTSP socket.
- SETUP mở UDP timing port và gửi NTP timing probes theo cấu trúc UxPlay. Video đặt `idleTimerDisabled` khi có frame, ẩn status bar khi phát, và trở về màn hình chờ khi stream ngắt/TEARDOWN.
- `UIBackgroundModes` bật audio background mode; audio session dùng category Playback khi AudioToolbox receiver chạy. Điều này không đảm bảo listener tiếp tục hoạt động sau khi media dừng.
- Parser đọc header tăng dần tới 64 KiB, đọc đủ body nhị phân theo `Content-Length` (tối đa 1 MiB), giữ phần dư cho request tiếp theo trên keep-alive. Header/body bị từ chối có log độ dài và tối đa 64 byte đầu dạng hex.
- HTTP/RTSP request lỗi được ghi nguyên nhân, trả status đúng protocol và không để `NSException` trong xử lý client làm thoát app.
- `/var/mobile/airreceiver.log` lưu toàn bộ log. Chạm ba ngón hoặc nhấn giữ góc trên trái để mở tối đa 200 dòng quan trọng gần nhất (request/status, handshake, lỗi và disconnect); overlay có `Xóa`, `Copy` và cuộn. Nút `Debug` cũ vẫn bật/tắt dòng log gần nhất.
- Màn hình chờ và artifact CI mang build ID commit ngắn. Màn hình chờ hiện `M7 | build <id>`; artifact tên `AirReceiver9-<commit>.deb`.
- Mốc chẩn đoán `M5`: mỗi TCP accept log peer IP/port kể cả chưa có request; log các lần recv có dữ liệu, peer close, send và lỗi thật. Timeout socket không busy-loop/log spam và idle connection được giữ mở cho tới khi peer đóng. Khi peer đóng, log method cuối cùng, response trước đó và thời gian giữa response với disconnect.
- Khi có media, log packet mirror đầu tiên, SPS/PPS khi đổi, calibration candidate và thống kê một giây; không log từng packet/frame thành công. Log được giữ trong ring buffer RAM và ghi theo lô vào `/var/mobile/airreceiver.log` trên queue nền.
- Thông số quảng bá chỉnh trong `src/AirPlayConfig.h`. Có khai báo profile features tương thích UxPlay cũ để tiện đổi thủ công.

## Chưa triển khai

- FairPlay v2 chưa hỗ trợ; FairPlay v3 self-test kiểm tra response setup/handshake và trạng thái version, nhưng ekey decrypt chưa có captured vector test và chưa được xác minh với iPhone thật. Chưa có fallback features tự động: thay profile quảng bá không thể sửa handshake chưa có.
- Audio RTP resend/reordering chưa triển khai; control port chỉ drain/log packet. AudioQueue phát theo thứ tự nhận, không map RTP/NTP timestamps lên audio clock, nên A/V sync chưa hoàn chỉnh.
- NTP timing session gửi probe nhưng chưa tính offset từ response; video dùng PTS chuyển đổi từ client Q32.32 và `DisplayImmediately`. Timing/A/V sync chưa được xác minh.
- Background mode chỉ khai báo `audio` và bật audio Playback session khi receiver chạy; chưa có watchdog, LaunchDaemon hoặc bảo đảm socket còn sống sau khi dừng media. Chưa xác minh hành vi nền trên iOS 9.
- M7 chưa được cài/xác minh trên thiết bị thật. Bản trước `21a22b0` đã hiển thị video trên iPad mini 1, nhưng chưa có log A/B/C hoặc số đo FPS/latency thực; cần thử từng profile trên iPhone để xác nhận client có tuân theo hint `/info` hay không.

## Đối chiếu DNS-SD và `/info` với UxPlay

Tham chiếu mã nguồn: `FDH2/UxPlay/lib/raop_handlers.h` (`raop_handler_info`), `lib/dnssdint.h` (các giá trị mặc định) và `lib/mdnsd/dnssd_mdnsd.c` (TXT thật được dựng). UxPlay `raop_handler_info` khi GET có `Content-Type: application/x-apple-binary-plist` và qualifier `txtAirPlay` chỉ trả dictionary có đúng một key `txtAirPlay`; value là chuỗi byte của toàn bộ TXT record AirPlay. Ứng dụng làm tương tự và log `MATCH (byte-for-byte)` hoặc key đầu tiên khác. Thứ tự TXT được sắp xếp và record được cache để payload `/info` trùng chính xác byte với record đem register.

| Service/key | UxPlay mặc định | AirReceiver9 |
|---|---|---|
| `_airplay._tcp` service name / port | `iPad Screen` / 7000 | `iPad Screen` / 7000 |
| `deviceid` | MAC, chữ thường, có dấu `:` | MAC giả ổn định, chữ thường, có dấu `:` |
| `features` | `0x5A7FFEE6,0x0` (bit 27 legacy pairing bật) | `src/AirPlayConfig.h`: `0x5A7FFEE6,0x0` |
| `pw` | `false` (pin_pw mặc định 0) | `false` |
| `flags` | `0x4` trong TXT builder (`AIRPLAY_FLAGS` macro `0x84` không được builder dùng) | `0x4` |
| `model` | `AppleTV3,2` | `AppleTV3,2` |
| `pk` | Ed25519 public key dạng hex | Ed25519 public key persistent, cùng key `/info` |
| `pi` | `2e388006-13ba-4041-9a67-25dd4a43d536` | Cùng UUID |
| `srcvers` | `220.68` | `220.68` |
| `vv` | `2` | `2` |
| `_raop._tcp` service name / port | `<MAC-UPPERCASE>@iPad Screen` / 7000 | Cùng format / 7000 |
| `txtvers`, `ch`, `cn`, `da` | `1`, `2`, `0,1,2,3`, `true` | Khớp |
| `et`, `vv`, `ft` | `0,3,5`, `2`, `0x5A7FFEE6,0x0` | Khớp |
| `am`, `md`, `rhd` | `AppleTV3,2`, `0,1,2`, `5.6.0.0` | Khớp |
| `pw`, `sr`, `ss`, `sv` | `false`, `44100`, `16`, `false` | Khớp |
| `tp`, `sf`, `vs`, `vn`, `pk` | `UDP`, `0x4`, `220.68`, `65537`, Ed25519 key hex | Khớp |

Log DIAG trước khi register in service name/port, TXT raw hex và từng `key=value`. Bảng này phản ánh giá trị mặc định; `deviceid` và `pk` là giá trị riêng của lần cài đặt. Bằng chứng trên iPhone cho thấy qualifier `txtAirPlay` nhận đúng một-key plist 206-byte, nhưng chưa chứng minh client chấp nhận service/response: cần log DIAG mới để thấy byte TXT quảng bá, kết quả so sánh và liệu iPhone đóng socket hay tiếp tục kết nối.

## Build trên GitHub Actions

Push lên GitHub hoặc chạy workflow **Build AirReceiver9** thủ công. Workflow macOS cài Theos, lấy `iPhoneOS9.3.sdk` (bổ sung linker stub `liblaunch.tbd` bị thiếu từ SDK 10.3; deployment target vẫn iOS 9.0), rồi chạy:

```sh
make package FINALPACKAGE=1
```

Tải artifact có tên chứa commit từ workflow run; bên trong có gói `com.user.airreceiver9` dành cho rootful.

## Cài đặt và kiểm tra trên thiết bị

1. Cài `.deb` bằng Filza hoặc `dpkg -i AirReceiver9.deb` trên iPad jailbreak chạy iOS 9.x armv7.
2. Mở AirReceiver9 và để ứng dụng ở foreground. iPad và iPhone phải cùng mạng Wi-Fi; internet không cần thiết.
3. Mở Trung tâm điều khiển → **Phản chiếu màn hình**. Overlay log xác nhận `DNS-SD TXT`, `AirPlay TXT vs /info txtAirPlay: MATCH`, `Socket accept`, `GET /info`, `send: ...`, rồi kiểm tra có `POST /pair-setup` hay `recv=0`/ngắt trước đó.
4. Trên iPad chạm ba ngón hoặc nhấn giữ góc trên trái để xem log; dùng `Copy` gửi log lỗi hoặc `Xóa` trước khi lặp thử. Log file ở `/var/mobile/airreceiver.log`.

Nếu receiver không xuất hiện, xác nhận cả hai thiết bị cùng Wi-Fi và router không bật client/AP isolation. Khởi chạy lại ứng dụng để đăng ký dịch vụ lại.

## Chưa thực hiện

- Xác thực `/info` → pair-setup → pair-verify → fp-setup → SETUP/RECORD/TEARDOWN và hình H.264 trên iPhone/iPad thật. Bằng chứng hiện tại chỉ có GET `/info`, chưa thấy pair-setup; do đó không xem M2–M4 là đã hoạt động trên thiết bị. FairPlay v2 chưa hỗ trợ.
- AudioToolbox ALAC/AAC-ELD decode/output, AES-CBC packet handling, A/V sync, audio background playback, video and audio UDP paths trên iOS thật; watchdog và LaunchDaemon.
- Chưa có thiết bị iOS 9/16.7 trong môi trường Codespaces để xác minh iPhone chấp nhận response `/info`, hoàn tất pairing/FairPlay và nhận hình thực tế.

## Mã nguồn bên thứ ba

- `lib/playfair/` và FairPlay v3 handler được port từ UxPlay (FDH2/UxPlay); xem `LICENSE` và `lib/playfair/LICENSE.md`. FairPlay handler LGPL-2.1-or-later; PlayFair sources GPL-3.0.
- Port này chỉ bật luồng FairPlay v3. FairPlay v2 của UxPlay phụ thuộc OpenSSL và không được đưa vào; body version 2 bị từ chối tường minh.
