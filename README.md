# AirReceiver9

Ứng dụng thu AirPlay Mirroring dành cho iPad jailbreak, iOS 9.x, armv7/A5. Giai đoạn 1 phát tín hiệu đã build xanh. Bản hiện tại có thêm chẩn đoán cho lỗi kết nối, nhưng **chưa nhận được phiên AirPlay để chiếu hình hoặc phát âm thanh**.

## Đã triển khai

- Ứng dụng iPad hiển thị `Đang chờ kết nối` và tên `iPad Screen`.
- Đăng ký `_airplay._tcp` và `_raop._tcp` bằng `DNSServiceRegister`, cùng TXT record tương thích với giá trị dùng trong UxPlay.
- Mở HTTP/TCP cổng 7000; `GET /info` và `GET /server-info` trả thông tin plist.
- `OPTIONS` trả danh sách method RTSP; request được log cùng `CSeq`, `Content-Type`, `Content-Length`, `Transport`, `Session`, `User-Agent` và stream/session ID (không ghi `Authorization`).
- Parser đọc header tăng dần tới 64 KiB, đọc đủ body nhị phân theo `Content-Length` (tối đa 1 MiB), giữ phần dư cho request tiếp theo trên keep-alive. Header/body bị từ chối có log độ dài và tối đa 64 byte đầu dạng hex.
- HTTP/RTSP request lỗi được ghi nguyên nhân, trả status đúng protocol và không để `NSException` trong xử lý client làm thoát app.
- `/var/mobile/airreceiver.log` lưu log. Chạm ba ngón hoặc nhấn giữ góc trên trái để mở 200 dòng gần nhất; overlay có `Xóa`, `Copy` và cuộn. Nút `Debug` cũ vẫn bật/tắt dòng log gần nhất.
- Màn hình chờ và artifact CI mang build ID commit ngắn. Artifact tên `AirReceiver9-<commit>.deb`.
- Thông số quảng bá chỉnh trong `src/AirPlayConfig.h`. Có khai báo profile features tương thích UxPlay cũ để tiện đổi thủ công.

## Chưa triển khai — không thể bắt đầu chiếu

- `POST /pair-setup` và `/pair-verify` cần Ed25519/X25519, xác thực chữ ký và quản lý transient session; chưa triển khai.
- `POST /fp-setup` cần FairPlay v2/v3; hiện trả `501 Not Implemented`. Không tạo khóa/mã hóa giả và chưa có fallback features tự động: thay profile quảng bá không thể sửa handshake chưa có.
- `SETUP`, `RECORD`, data socket và giải mã/display H.264 chưa có. Vì vậy không có log kích thước NAL, SPS/PPS hay decode error từ luồng thực.
- Audio ALAC/AAC-ELD, đồng bộ audio/video, UIBackgroundModes, watchdog và LaunchDaemon chưa có. Chạy ứng dụng foreground; iOS có thể suspend khi chuyển nền.
- Chưa xác minh được actual handshake, profile features hoặc video/audio trên iPad/iPhone; build xanh chỉ chứng minh compile/package, không chứng minh iPhone chấp nhận kết nối.

## Build trên GitHub Actions

Push lên GitHub hoặc chạy workflow **Build AirReceiver9** thủ công. Workflow macOS cài Theos, lấy `iPhoneOS9.3.sdk` (bổ sung linker stub `liblaunch.tbd` bị thiếu từ SDK 10.3; deployment target vẫn iOS 9.0), rồi chạy:

```sh
make package FINALPACKAGE=1
```

Tải artifact có tên chứa commit từ workflow run; bên trong có gói `com.user.airreceiver9` dành cho rootful.

## Cài đặt và kiểm tra trên thiết bị

1. Cài `.deb` bằng Filza hoặc `dpkg -i AirReceiver9.deb` trên iPad jailbreak chạy iOS 9.x armv7.
2. Mở AirReceiver9 và để ứng dụng ở foreground. iPad và iPhone phải cùng mạng Wi-Fi; internet không cần thiết.
3. Mở Trung tâm điều khiển → **Phản chiếu màn hình**. iPhone hiện có thể thấy `iPad Screen` nhưng kết nối sẽ thất bại vì pairing/FairPlay chưa được cài đặt.
4. Trên iPad chạm ba ngón hoặc nhấn giữ góc trên trái để xem log; dùng `Copy` gửi log lỗi hoặc `Xóa` trước khi lặp thử. Log file ở `/var/mobile/airreceiver.log`.

Nếu receiver không xuất hiện, xác nhận cả hai thiết bị cùng Wi-Fi và router không bật client/AP isolation. Khởi chạy lại ứng dụng để đăng ký dịch vụ lại.

## Chưa thực hiện

- Pair-setup, pair-verify, FairPlay (`/fp-setup`) và xác thực để iPhone bắt đầu gửi hình.
- SETUP/RECORD/TEARDOWN, data port, giải mã luồng H.264, hiển thị video và xử lý audio.
- Chạy nền, watchdog và LaunchDaemon.
- Chưa có thiết bị iOS 9/16.7 trong môi trường Codespaces để xác minh danh sách AirPlay thực tế; build CI chỉ xác nhận biên dịch/đóng gói.
