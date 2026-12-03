# AirReceiver9

Ứng dụng thu AirPlay Mirroring dành cho iPad jailbreak, iOS 9.x, armv7/A5. Dự án được chia thành các giai đoạn; hiện repo mới hoàn thành **Giai đoạn 1 (phát tín hiệu)**. Chưa thể chiếu màn hình iPhone ở phiên bản này.

## Giai đoạn 1 hiện có

- Ứng dụng iPad hiển thị `Đang chờ kết nối` và tên `iPad Screen`.
- Đăng ký `_airplay._tcp` và `_raop._tcp` bằng `DNSServiceRegister`, cùng TXT record tương thích với giá trị dùng trong UxPlay.
- Mở HTTP/TCP cổng 7000; `GET /info` và `GET /server-info` trả thông tin plist.
- Các endpoint ghép đôi/FairPlay và lệnh luồng media chưa triển khai, được trả rõ `501 Not Implemented`.
- Nhật ký được ghi vào `/var/mobile/airreceiver.log`. Nút `Debug` bật/tắt dòng log gần nhất trên màn hình.

## Build trên GitHub Actions

Push lên GitHub hoặc chạy workflow **Build AirReceiver9** thủ công. Workflow macOS cài Theos, lấy `iPhoneOS9.3.sdk` (bổ sung linker stub `liblaunch.tbd` bị thiếu từ SDK 10.3; deployment target vẫn iOS 9.0), rồi chạy:

```sh
make package FINALPACKAGE=1
```

Tải artifact `AirReceiver9-deb` từ workflow run; bên trong có gói `com.user.airreceiver9` dành cho rootful.

## Cài đặt và kiểm tra trên thiết bị

1. Cài `.deb` bằng Filza hoặc `dpkg -i AirReceiver9.deb` trên iPad jailbreak chạy iOS 9.x armv7.
2. Mở AirReceiver9 và để ứng dụng ở foreground. iPad và iPhone phải cùng mạng Wi-Fi; internet không cần thiết.
3. Trên iPhone iOS 16.7, mở Trung tâm điều khiển → **Phản chiếu màn hình**. Giai đoạn này chỉ kiểm tra xem `iPad Screen` có xuất hiện hay chưa.
4. Trên iPad, bật `Debug` để xem sự kiện mới nhất. Kiểm tra log đầy đủ tại `/var/mobile/airreceiver.log`.

Nếu receiver không xuất hiện, xác nhận cả hai thiết bị cùng Wi-Fi và router không bật client/AP isolation. Khởi chạy lại ứng dụng để đăng ký dịch vụ lại.

## Chưa thực hiện

- Pair-setup, pair-verify, FairPlay (`/fp-setup`) và xác thực để iPhone bắt đầu gửi hình.
- SETUP/RECORD/TEARDOWN, data port, giải mã luồng H.264, hiển thị video và xử lý audio.
- Chạy nền, watchdog và LaunchDaemon.
- Chưa có thiết bị iOS 9/16.7 trong môi trường Codespaces để xác minh danh sách AirPlay thực tế; build CI chỉ xác nhận biên dịch/đóng gói.
