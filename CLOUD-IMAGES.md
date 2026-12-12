# Cloud images AMD64 — Debian và Ubuntu (.img)

Workflow GitHub Actions **Building kernel and cloud images** tạo bốn image server/headless:

- `debian-12-server-minhneko-cloud-amd64.img`
- `debian-13-server-minhneko-cloud-amd64.img`
- `ubuntu-22.04-server-minhneko-cloud-amd64.img`
- `ubuntu-24.04-server-minhneko-cloud-amd64.img`

Tên file kết thúc bằng `.img`, nhưng nội dung là QCOW2. Debian dùng generic cloud image không desktop; Ubuntu dùng cloud image Server chính thức. Đây là image MinhNeko tùy biến từ image upstream, không phải bản phát hành chính thức của Debian hay Canonical.

## Giữ cấu hình upstream

Mỗi lần build tải image mới nhất từ máy chủ chính thức Ubuntu/Debian và kiểm tra checksum do upstream công bố qua HTTPS. Image được giữ nguyên về partition layout, userspace, package set, default users, SSH, cloud-init, systemd, machine-id và các SSH key/config có sẵn. Workflow không thay SSH/root/password policy, không thêm/xoá SSH key, không làm sạch machine-id, không rebuild systemd, không nâng cấp toàn bộ distro và không gỡ package tùy tiện.

Thay đổi chủ đích trong image là cài kernel AMD64 tùy biến và dọn cache/package-list tạm do bước cài đặt tạo ra. Trình quản lý gói có thể cài các dependency mà kernel package yêu cầu. Self-test chỉ kiểm tra trạng thái; chạy boot-test trên QCOW2 overlay dùng một lần, không thay đổi image gốc. Người dùng tự cấu hình từng VM theo nhu cầu, giống cách làm với image upstream.

## Kernel, Rust và QEMU TCG

Kernel 7.3.0 được build từ tag phát hành cuối cùng `v7.3` của `torvalds/linux`, dùng C làm ngôn ngữ chủ đạo, LLVM/Clang `-O2`, ThinLTO thử nghiệm và Rust support. TUN/TAP (`CONFIG_TUN=y`) được bật; self-test tạo rồi xóa cả tun và tap interface. Timer kernel chọn 100 Hz để giảm periodic interrupt overhead; các module tải được nén Zstandard để giảm dung lượng package. Nếu cấu hình đầu vào bật `CONFIG_IWLWIFI_DEVICE_TRACING`, script giữ tùy chọn mạng đó và event-tracing core cần thiết; function tracer, block-I/O tracing và tracefs automount vẫn tắt. Guard giữ mọi network symbol còn được Kconfig v7.3 định nghĩa; các symbol legacy mà upstream không còn khai báo được ghi trong kernel metadata và manifest từng image. Hiện tại gồm `CONFIG_MDIO_BUS`, `CONFIG_NET_VENDOR_ALTEON`, `CONFIG_NET_VENDOR_FUJITSU`, `CONFIG_NET_VENDOR_NETERION`, `CONFIG_NET_VENDOR_PACKET_ENGINES` và `CONFIG_TCP_SIGPOOL`: `CONFIG_PHYLIB=y` vẫn build MDIO bus, `CONFIG_TCP_MD5SIG=y` vẫn được giữ, còn các nhóm vendor cũ không có driver con nào bật. Khi `EXPERT` tắt, Kconfig v7.3 mặc định giữ `CONFIG_DEBUG_BUGVERBOSE=y`, `CONFIG_DEBUG_MEMORY_INIT=y` và `CONFIG_SLUB_DEBUG=y`; script ghi nhận các ngoại lệ này thay vì bật `EXPERT`, vì chế độ đó làm thay đổi nhiều mặc định khác. `CONFIG_SLUB_DEBUG_ON` vẫn tắt nên runtime SLUB debugging không được bật. Một module PHY Asix viết bằng Rust (`ax88796b_rust.ko`) được build ở dạng module tùy chọn; nó chỉ hữu ích với phần cứng Asix tương ứng và không được nạp trên QEMU thông thường. Secure Boot không được hỗ trợ vì kernel chưa ký.

Mỗi image được thử boot bằng QEMU/KVM BIOS, QEMU/KVM UEFI và QEMU TCG BIOS. TCG test dùng `-accel tcg,thread=multi -cpu max`; đây là cấu hình chạy QEMU, không phải tùy chọn có thể đóng gói hoàn toàn vào disk image. Hiệu năng TCG thực tế còn phụ thuộc phiên bản QEMU, CPU host, số vCPU và workload; workflow không tuyên bố một mức tăng tốc nếu chưa có benchmark đối chứng.

Ví dụ tạo seed ISO, image overlay và chạy TCG; user-data do người quản trị cung cấp được giữ nguyên, không có SSH policy hoặc key mặc định được pipeline thêm vào:

```sh
cat > user-data <<'EOF'
#cloud-config
# Add per-instance configuration here if desired.
EOF
printf 'instance-id: minhneko-vm-001\nlocal-hostname: minhneko-vm\n' > meta-data
bash tools/create-qemu-seed-iso.sh seed.iso user-data meta-data
qemu-img create -f qcow2 -F qcow2 -b "$(realpath ubuntu-24.04-server-minhneko-cloud-amd64.img)" vm.qcow2
qemu-system-x86_64 -machine q35 -accel tcg,thread=multi -cpu max -m 2048 -smp 2 \
  -drive if=virtio,format=qcow2,file=vm.qcow2 \
  -drive file=seed.iso,media=cdrom,readonly=on \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=net0 -nographic
```

Dùng `-accel kvm -cpu host` thay cho TCG nếu host có KVM và ưu tiên tốc độ. Secure Boot cần tắt.

## Guest RAM và kernel resident memory

Workflow ghi `MemAvailable` của guest cùng một phép đo kernel-memory proxy từ `/proc/meminfo`: `Slab + KernelStack + PageTables + SecPageTables + Percpu + VmallocUsed` (chỉ cộng các trường có trên kernel). Mỗi image phải boot-test với proxy không vượt quá 100 MiB. Đây là chỉ số thực nghiệm có định nghĩa cụ thể, không đồng nhất với RSS của một process hay toàn bộ mọi loại kernel allocation; nó phụ thuộc image, dịch vụ, cấu hình VM và thời điểm lấy mẫu. Vì vậy không xem đây là bảo đảm rằng kernel luôn dùng dưới 100 MiB trong mọi workload.

Image giữ nguyên dịch vụ/package của upstream để bảo toàn hành vi cloud distro; không tắt bừa cloud-init, SSH, mạng, udev hay systemd chỉ để giảm RAM. Số liệu guest được lưu trong artifact và manifest để theo dõi.

## Kiểm tra và release

Chạy thủ công workflow **Building kernel and cloud images** trên GitHub Actions. Matrix build đủ Debian 12/13 và Ubuntu 22.04/24.04; release chỉ được tạo khi cả bốn image qua build và boot-test. Input `release_tag` phải bắt đầu bằng `cloud-amd64-` và là duy nhất. Tên release dùng số thứ tự tăng theo các release đã xuất bản; run thất bại không làm tăng số:

`MinhNeko Cloud Images | Version 2` (release thành công kế tiếp sau Version 1; các lần sau tăng tuần tự)

Mỗi release gồm bốn `.img`, bốn manifest và `SHA256SUMS`. Kiểm tra checksum như sau:

```sh
sha256sum --ignore-missing -c SHA256SUMS
qemu-img info ubuntu-24.04-server-minhneko-cloud-amd64.img
```

`qemu-img info` phải ghi `file format: qcow2`. Không ghi file `.img` này trực tiếp ra ổ đĩa như raw; nếu nền tảng yêu cầu raw thì chuyển đổi bằng `qemu-img convert -f qcow2 -O raw input.img output-raw.img`. Manifest ghi URL/checksum upstream, kernel, loại thay đổi, test và dung lượng virtual disk.
