# Changelog

## 0.1.0 - Giai đoạn 1

- Tạo ứng dụng Theos rootful cho iPad armv7, iOS 9.0+.
- Quảng bá dịch vụ `_airplay._tcp` và `_raop._tcp` trên cổng 7000 bằng `DNSServiceRegister`.
- Mở TCP listener, trả thông tin plist cho `GET /info` và ghi nhật ký vào `/var/mobile/airreceiver.log`.
- Thêm màn hình chờ, nút bật/tắt nhãn debug và workflow build `.deb` trên macOS.
- Pairing, FairPlay, SETUP và truyền media chưa được triển khai; các yêu cầu này được báo `501 Not Implemented`.

## Giai đoạn 2–4 — diagnostics / partial

- Thêm log overlay cảm ứng ba ngón/nhấn giữ góc, giới hạn hiển thị 200 dòng, `Xóa`, `Copy`.
- Ghi request/header chính, response status và nguyên nhân request lỗi; phân biệt status line RTSP/HTTP, đọc header tối đa 64 KiB, body nhị phân tối đa 1 MiB, hỗ trợ nhiều request keep-alive và log hex khi từ chối request.
- Thêm build ID ở màn hình chờ và artifact mang commit ngắn; thêm `AirPlayConfig.h` cho các TXT record chính.
- Pairing, FairPlay, H.264 receive/decode/display, audio, background mode và watchdog vẫn chưa được triển khai. Không coi các giai đoạn này là hoàn tất.
