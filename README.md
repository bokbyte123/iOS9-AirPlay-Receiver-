# AirReceiver9

Ứng dụng thu AirPlay Mirroring dành cho iPad jailbreak, iOS 9.x, armv7/A5. M1 sửa response discovery `/info`, M2 thêm legacy pairing, M3 thêm FairPlay v3, M4 thêm đường video H.264 từ SETUP tới sample buffer.

## Đã triển khai

- Ứng dụng iPad hiển thị `Đang chờ kết nối` và tên `iPad Screen`.
- Đăng ký `_airplay._tcp` và `_raop._tcp` bằng `DNSServiceRegister`, cùng TXT record tương thích với giá trị dùng trong UxPlay.
- Mở TCP cổng 7000. Request line được giữ protocol version; RTSP request nhận status line `RTSP/1.0`, CSeq echo và `Server: AirTunes/220.68`.
- `/info` trả binary plist bằng `NSPropertyListBinaryFormat_v1_0`. Request có qualifier `txtAirPlay`/`txtRAOP` nhận TXT record dạng binary plist theo handler UxPlay; request thông tin thường nhận `deviceID`, `features`, `model`, `sourceVersion`, `name`, `pk`, `pi`, capability audio/display.
- Ed25519 keypair được sinh một lần, tự kiểm tra chữ ký, lưu tại `/var/mobile/Library/airreceiver_key.bin` với mode `0600`; cùng public key được quảng bá trong cả mDNS TXT record và `/info`.
- Log ghi toàn bộ bytes response `/info` dạng hex. Góc màn hình hiển thị mốc hiện hành và build ID.
- `OPTIONS` trả danh sách method RTSP; request được log cùng `CSeq`, `Content-Type`, `Content-Length`, `Transport`, `Session`, `User-Agent` và stream/session ID (không ghi `Authorization`).
- Legacy `POST /pair-setup` (raw Ed25519 public key) và hai pha `POST /pair-verify` (X25519, Ed25519, SHA-512, AES-CTR) được triển khai theo thứ tự byte/handshake của UxPlay, không dùng SRP hoặc PIN. Pair state nằm trong TCP connection.
- `POST /fp-setup` triển khai hai pha FairPlay v3 theo UxPlay: body 16 byte trả 142 byte, body 164 byte trả 32 byte; `ekey` 72 byte được giải mã bằng mã PlayFair thuần C. Unsupported version/malformed body trả `400` có log, không trả response giả. C code biên dịch với `-fno-objc-arc`; không dùng OpenSSL.
- `SETUP` đọc binary plist, kiểm tra `ekey`/`eiv`, giải mã AES key qua FairPlay, kết hợp legacy X25519 secret như UxPlay, mở TCP mirror data port và trả `dataPort` trong binary plist. Hỗ trợ video stream type `110`; `RECORD` và `TEARDOWN` có xử lý state/session.
- TCP mirror reader đọc đủ header 128-byte và body nhị phân, giới hạn payload, dùng AES-CTR với key/IV SHA-256 theo `streamConnectionID`, nhận SPS/PPS, kiểm tra length-prefixed H.264 NAL và log kích thước/lỗi. Data port nhận lại kết nối sau khi client ngắt.
- `VideoRenderer` tạo `CMVideoFormatDescription` từ SPS/PPS, dựng `CMSampleBuffer` từ AVCC NAL data với PTS chuyển từ timestamp Q32.32, đặt `kCMSampleAttachmentKey_DisplayImmediately` và hiển thị trên `AVSampleBufferDisplayLayer` với AspectFit; format được cập nhật khi SPS/PPS thay đổi.
- SETUP mở UDP timing port và gửi NTP timing probes theo cấu trúc UxPlay. Video đặt `idleTimerDisabled` khi có frame, ẩn status bar khi phát, và trở về màn hình chờ khi stream ngắt/TEARDOWN.
- Parser đọc header tăng dần tới 64 KiB, đọc đủ body nhị phân theo `Content-Length` (tối đa 1 MiB), giữ phần dư cho request tiếp theo trên keep-alive. Header/body bị từ chối có log độ dài và tối đa 64 byte đầu dạng hex.
- HTTP/RTSP request lỗi được ghi nguyên nhân, trả status đúng protocol và không để `NSException` trong xử lý client làm thoát app.
- `/var/mobile/airreceiver.log` lưu log. Chạm ba ngón hoặc nhấn giữ góc trên trái để mở 200 dòng gần nhất; overlay có `Xóa`, `Copy` và cuộn. Nút `Debug` cũ vẫn bật/tắt dòng log gần nhất.
- Màn hình chờ và artifact CI mang build ID commit ngắn. Artifact tên `AirReceiver9-<commit>.deb`.
- Thông số quảng bá chỉnh trong `src/AirPlayConfig.h`. Có khai báo profile features tương thích UxPlay cũ để tiện đổi thủ công.

## Chưa triển khai

- FairPlay v2 chưa hỗ trợ; FairPlay v3 self-test kiểm tra response setup/handshake và trạng thái version, nhưng ekey decrypt chưa có captured vector test và chưa được xác minh với iPhone thật. Chưa có fallback features tự động: thay profile quảng bá không thể sửa handshake chưa có.
- Audio stream type `96` (ALAC/AAC-ELD) chưa hỗ trợ: SETUP trả `501` có log cụ thể thay vì quảng bá cổng giả. AudioToolbox decoder, AudioQueue/AudioUnit và A/V sync chưa có.
- NTP timing session gửi probe nhưng chưa tính offset từ response; PTS chuyển đổi từ client Q32.32 và layer dùng DisplayImmediately. Timing/audio sync chưa được xác minh.
- `UIBackgroundModes`, giữ socket nền, watchdog và LaunchDaemon chưa có. Chạy ứng dụng foreground; iOS có thể suspend khi chuyển nền.
- Chưa xác minh được actual handshake, profile features hoặc video/audio trên iPad/iPhone; CI có self-test client/server pairing nhưng không chứng minh iPhone chấp nhận kết nối.

## Build trên GitHub Actions

Push lên GitHub hoặc chạy workflow **Build AirReceiver9** thủ công. Workflow macOS cài Theos, lấy `iPhoneOS9.3.sdk` (bổ sung linker stub `liblaunch.tbd` bị thiếu từ SDK 10.3; deployment target vẫn iOS 9.0), rồi chạy:

```sh
make package FINALPACKAGE=1
```

Tải artifact có tên chứa commit từ workflow run; bên trong có gói `com.user.airreceiver9` dành cho rootful.

## Cài đặt và kiểm tra trên thiết bị

1. Cài `.deb` bằng Filza hoặc `dpkg -i AirReceiver9.deb` trên iPad jailbreak chạy iOS 9.x armv7.
2. Mở AirReceiver9 và để ứng dụng ở foreground. iPad và iPhone phải cùng mạng Wi-Fi; internet không cần thiết.
3. Mở Trung tâm điều khiển → **Phản chiếu màn hình**. Nếu chọn thiết bị, xem log để xác nhận `AirPlay request: GET /info RTSP/1.0`, `RTSP/1.0 response: 200 OK` và response hex; kiểm tra có `POST /pair-setup` tiếp theo.
4. Trên iPad chạm ba ngón hoặc nhấn giữ góc trên trái để xem log; dùng `Copy` gửi log lỗi hoặc `Xóa` trước khi lặp thử. Log file ở `/var/mobile/airreceiver.log`.

Nếu receiver không xuất hiện, xác nhận cả hai thiết bị cùng Wi-Fi và router không bật client/AP isolation. Khởi chạy lại ứng dụng để đăng ký dịch vụ lại.

## Chưa thực hiện

- Xác thực FairPlay/legacy pairing với iPhone thật; FairPlay v2 chưa hỗ trợ.
- Xác thực `/info` → pair-setup → pair-verify → fp-setup → SETUP/RECORD/TEARDOWN và hình H.264 trên iPhone/iPad thật; FairPlay v2 chưa hỗ trợ.
- Audio ALAC/AAC-ELD, AudioToolbox decode, A/V sync, UIBackgroundModes, watchdog và LaunchDaemon.
- Chưa có thiết bị iOS 9/16.7 trong môi trường Codespaces để xác minh iPhone chấp nhận response `/info`, hoàn tất pairing/FairPlay và nhận hình thực tế.

## Mã nguồn bên thứ ba

- `lib/playfair/` và FairPlay v3 handler được port từ UxPlay (FDH2/UxPlay); xem `LICENSE` và `lib/playfair/LICENSE.md`. FairPlay handler LGPL-2.1-or-later; PlayFair sources GPL-3.0.
- Port này chỉ bật luồng FairPlay v3. FairPlay v2 của UxPlay phụ thuộc OpenSSL và không được đưa vào; body version 2 bị từ chối tường minh.
