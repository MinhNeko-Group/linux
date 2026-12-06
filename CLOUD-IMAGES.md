# Server cloud images AMD64 — Debian và Ubuntu (.img)

Workflow `Build AMD64 server cloud images` tạo bốn file tải trực tiếp:

- `debian-12-server-minhneko-cloud-amd64.img`
- `debian-13-server-minhneko-cloud-amd64.img`
- `ubuntu-22.04-server-minhneko-cloud-amd64.img`
- `ubuntu-24.04-server-minhneko-cloud-amd64.img`

Tất cả file có đuôi **`.img` nhưng định dạng bên trong là QCOW2**, không phải raw disk. Đây là bốn bản server/headless, không có desktop. Ubuntu lấy từ cloud image Ubuntu Server chính thức. Debian không có edition Server riêng; dự án dùng Debian generic cloud không desktop cho vai trò server. Đây là image tùy biến của MinhNeko, không phải release chính thức của Debian hoặc Canonical.

Kernel Linux 6.18 được build từ source trong tag release và cài vào guest trước khi xuất image; không cần Internet ở lần boot đầu để cài kernel. Mỗi disk có dung lượng ảo 20 GiB, nhưng file QCOW2 nén chỉ lưu dữ liệu cần thiết. Image giữ lại kernel của distro để recovery, dùng cloud-init để cấu hình instance và không có mật khẩu chung hay private SSH key. Tên người dùng mặc định là `debian` trên Debian và `ubuntu` trên Ubuntu. Kernel custom không được ký; cần tắt Secure Boot.

## Tải và xác minh

Tải file `*-server-minhneko-cloud-amd64.img` và `SHA256SUMS` từ GitHub Releases. Trong thư mục tải, chạy:

```sh
sha256sum --ignore-missing -c SHA256SUMS
qemu-img info ubuntu-24.04-server-minhneko-cloud-amd64.img
```

Kết quả `qemu-img info` phải ghi `file format: qcow2`. Không dùng `dd` để ghi trực tiếp file này ra ổ cứng như raw image. Nếu cần raw cho một nền tảng khác, phải chuyển đổi bằng `qemu-img convert -f qcow2 -O raw input.img output-raw.img`; output raw có thể rất lớn.

Manifest trong `*-build-evidence.tar.gz` ghi URL, digest của cloud image gốc, SHA commit, kernel package, edition Server và định dạng QCOW2. Checksum upstream được kiểm tra qua HTTPS; quy trình này không tuyên bố đã xác minh chữ ký GPG. SHA256SUMS của release dùng tên file tương đối.

## Khởi chạy QEMU với SSH key của bạn

Cần máy Linux AMD64 có KVM và các gói `qemu-system-x86`, `qemu-utils`, `cloud-image-utils`. Tạo public key của riêng bạn trước, rồi thay dòng `ssh-ed25519 ...` dưới đây bằng nội dung public key, không phải private key:

```yaml
#cloud-config
users:
  - default
ssh_pwauth: false
ssh_authorized_keys:
  - ssh-ed25519 AAAA...YOUR_PUBLIC_KEY
```

Lưu thành `user-data`, rồi chạy:

```sh
printf 'instance-id: my-vm-001\nlocal-hostname: my-vm\n' > meta-data
cloud-localds seed.img user-data meta-data
# Dùng overlay riêng để file đã tải không bị thay đổi.
qemu-img create -f qcow2 -F qcow2 \
  -b "$(realpath ubuntu-24.04-server-minhneko-cloud-amd64.img)" vm.qcow2
qemu-system-x86_64 -machine q35 -accel kvm -cpu host -m 4096 -smp 2 \
  -drive if=virtio,format=qcow2,file=vm.qcow2 \
  -drive if=virtio,format=raw,file=seed.img \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=net0 -nographic
```

Sau khi cloud-init hoàn tất, kết nối `ssh -p 2222 ubuntu@127.0.0.1` hoặc dùng `debian` cho Debian. Chạy `uname -r` trong guest để xác nhận kernel custom. Nếu muốn UEFI, thêm OVMF CODE và bản sao VARS riêng của VM. Không bật Secure Boot. Chỉ mở cổng SSH ra mạng ngoài khi bạn chủ động cấu hình firewall và xác thực phù hợp.

Proxmox/OpenStack và các nền tảng hỗ trợ cloud-init có thể import QCOW2 rồi cung cấp SSH public key, mạng và metadata theo cơ chế của nền tảng. Đuôi `.img` không làm thay đổi format; khi cần chỉ định format thủ công, chọn `qcow2`.

## systemd và systemctl được rebuild

Mỗi image rebuild source package systemd đã có bản vá từ repository chính thức của chính distro đó, không ép bốn distro dùng cùng một bản systemd upstream mới nhất. `systemctl`, udev và các runtime library đang được sử dụng được đóng gói lại nhất quán theo Debian packaging. Dùng cấu hình/feature tích hợp của distro và AMD64 generic, không dùng `-march=native` hoặc tự ý cắt SSH, cloud-init, mạng hay udev.

Tối ưu thận trọng giới hạn journald ở 128 MiB trên disk và 32 MiB trong runtime/tmpfs, bật nén log và giữ thời gian GRUB chờ 1 giây. Quy trình ghi số liệu boot và bộ nhớ PID 1 trong log kiểm thử; không khẳng định nhanh hơn hoặc tốn ít RAM hơn khi chưa có benchmark đối chứng. Không có bug cụ thể được cung cấp, nên các bugfix được hưởng là bản vá sẵn trong source package được chọn, không phải lời cam kết sửa mọi lỗi.

Release có `*-systemd-source.tar.gz` chứa source tương ứng và `*-build-evidence.tar.gz` ghi phiên bản, flags và kết quả build. Build trong libguestfs/chroot không thay thế được toàn bộ upstream test suite. QEMU BIOS/UEFI kiểm thử systemd làm PID 1, phiên bản rebuild, `systemctl` start/restart/stop service, udev, journald, SSH, DHCP/DNS và cloud-init. Các giới hạn hoặc test bị bỏ qua được ghi trong manifest build.

## Build lại

Chạy workflow thủ công trên GitHub Actions với tag mới bắt đầu bằng `cloud-amd64-`. Workflow build package AMD64 một lần rồi build bốn distro song song. Chỉ khi cả bốn image boot-test thành công mới tạo release; không ghi đè release có sẵn. Output cuối phải là `.img` chứa QCOW2 và nhỏ hơn giới hạn 2 GiB mỗi asset của GitHub Releases.

Helper `tools/build-cloud-kernel.sh` dùng LLVM 19, Rust 1.82.0 với `rust-src`, bindgen-cli 0.69.5 và giữ Rust trong cấu hình kernel. Cảnh báo frame-size từ Clang được giữ hiển thị nhưng không làm dừng build; các loại cảnh báo khác vẫn chịu WERROR. Helper `tools/build-cloud-image.sh` yêu cầu builder native AMD64 với libguestfs, QEMU và KVM; nó không cài kernel vào host. Cấu hình `kernel.config` và package được đưa lên release cùng image.

Boot-test dùng overlay bỏ đi, không sửa disk phát hành. Log kiểm thử xác nhận guest chạy `x86_64` và kernel custom ở cả BIOS lẫn UEFI. Kiểm thử này không tương đương chứng nhận trên phần cứng thật, Secure Boot hoặc mọi hypervisor. Nguồn kernel chịu giấy phép GPL-2.0-only; giấy phép user space nằm trong image của từng distro.
