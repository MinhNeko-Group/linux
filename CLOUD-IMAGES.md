# Cloud images AMD64 — Debian và Ubuntu

Workflow `Build AMD64 cloud images` tạo bốn disk QCOW2: Debian 12, Debian 13, Ubuntu 22.04 và Ubuntu 24.04. Đây là image tùy biến của MinhNeko, không phải release chính thức của Debian hoặc Canonical. Kernel Linux 6.18 được build từ source trong tag release và cài vào guest trước khi xuất image; không cần Internet ở lần boot đầu để cài kernel.

Mỗi disk có dung lượng ảo 20 GiB. Image giữ lại kernel của distro để recovery, dùng cloud-init để cấu hình instance và không có mật khẩu chung hay private SSH key. Tên người dùng mặc định là `debian` trên Debian và `ubuntu` trên Ubuntu. Kernel custom không được ký; cần tắt Secure Boot.

## Tải và xác minh

Tải file `*-minhneko-cloud-amd64.qcow2` và `SHA256SUMS` từ GitHub Releases. Trong thư mục tải, chạy:

```sh
sha256sum --ignore-missing -c SHA256SUMS
qemu-img info ubuntu-24.04-minhneko-cloud-amd64.qcow2
```

Manifest trong `*-build-evidence.tar.gz` ghi URL, digest của cloud image gốc, SHA commit và kernel package. Checksum upstream được kiểm tra qua HTTPS; quy trình này không tuyên bố đã xác minh chữ ký GPG. SHA256SUMS của release dùng tên file tương đối.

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
  -b "$(realpath ubuntu-24.04-minhneko-cloud-amd64.qcow2)" vm.qcow2
qemu-system-x86_64 -machine q35 -accel kvm -cpu host -m 4096 -smp 2 \
  -drive if=virtio,format=qcow2,file=vm.qcow2 \
  -drive if=virtio,format=raw,file=seed.img \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=net0 -nographic
```

Sau khi cloud-init hoàn tất, kết nối `ssh -p 2222 ubuntu@127.0.0.1` hoặc dùng `debian` cho Debian. Chạy `uname -r` trong guest để xác nhận kernel custom. Nếu muốn UEFI, thêm OVMF CODE và bản sao VARS riêng của VM. Không bật Secure Boot. Chỉ mở cổng SSH ra mạng ngoài khi bạn chủ động cấu hình firewall và xác thực phù hợp.

Proxmox/OpenStack và các nền tảng hỗ trợ cloud-init có thể import QCOW2 rồi cung cấp SSH public key, mạng và metadata theo cơ chế của nền tảng. Không import seed test từ một máy khác.

## Build lại

Chạy workflow thủ công trên GitHub Actions với tag mới bắt đầu bằng `cloud-amd64-`. Workflow build package AMD64 một lần rồi build bốn distro song song. Chỉ khi cả bốn image boot-test thành công mới tạo release; không ghi đè release có sẵn.

Helper `tools/build-cloud-kernel.sh` dùng LLVM 19, Rust 1.82.0 với `rust-src`, bindgen-cli 0.69.5 và giữ Rust trong cấu hình kernel. Helper `tools/build-cloud-image.sh` yêu cầu builder native AMD64 với libguestfs, QEMU và KVM; nó không cài kernel vào host. Cấu hình `kernel.config` và package được đưa lên release cùng image.

Boot-test dùng overlay bỏ đi, không sửa disk phát hành. Log kiểm thử xác nhận guest chạy `x86_64` và kernel custom ở cả BIOS lẫn UEFI. Kiểm thử này không tương đương chứng nhận trên phần cứng thật, Secure Boot hoặc mọi hypervisor. Nguồn kernel chịu giấy phép GPL-2.0-only; giấy phép user space nằm trong image của từng distro.
