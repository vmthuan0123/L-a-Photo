# AutoColor Nội Bộ (iOS SwiftUI + Tự động build `.ipa`)

Dự án iOS chỉnh màu ảnh nội bộ chạy hoàn toàn trên thiết bị (Core Image), gồm:
- Chỉnh phơi sáng, tương phản, cân bằng trắng (nhiệt độ/tint), bão hòa, vibrance, vùng sáng/tối, làm mịn da.
- Preset chân dung có sẵn và nhập trực tiếp file **LUT `.cube`** hoặc **Lightroom `.xmp`**.
- Giữ ảnh để so sánh trước/sau.
- Chọn nhiều ảnh và áp dụng/xuất JPEG hàng loạt vào thư viện Photos.

## Cách lấy file `.ipa` miễn phí (không cần máy Mac)
1. Giải nén file `.zip` này và tải toàn bộ các file/thư mục bên trong (bao gồm cả thư mục ẩn `.github`) lên một **repository mới trên GitHub** (có thể để Private).
2. Vào tab **Actions** trên GitHub → chọn workflow **Build Unsigned IPA** → bấm **Run workflow** (hoặc chờ tự chạy ngay sau khi push).
3. Sau khoảng 3–5 phút khi build xong (dấu tích xanh), mở lần chạy đó và tải mục **AutoColorInternal-IPA** ở phần **Artifacts** để nhận file `AutoColorInternal-unsigned.ipa`.

## Cách cài file `.ipa` lên iPhone/iPad
- **Có máy tính Windows/Mac:** Dùng **Sideloadly** hoặc **AltStore** (cắm cáp, đăng nhập Apple ID để ký và cài trực tiếp).
- **Cài trực tiếp trên iPhone (nếu bạn có chứng chỉ ký nội bộ/p12):** Dùng **ESign** hoặc **Feather** để ký file `AutoColorInternal-unsigned.ipa` và cài trực tiếp.
