# Linux 6.18 — Debian và Ubuntu Server cloud images AMD64 (.img)

Repository này chứa snapshot mã nguồn Linux upstream `v6.18` (commit `7d0a66e4bb9081d75c82ec4957c50034cb0ea449`) và `.config` dành cho máy PC/server phổ thông dùng **AMD64/x86_64**. Workflow `Build AMD64 server cloud images` build kernel custom và bốn image riêng cho Debian 12 Server, Debian 13 Server, Ubuntu Server 22.04 và Ubuntu Server 24.04. File tải trực tiếp có đuôi `.img`, định dạng QCOW2 bên trong, không có desktop.

Đây là bốn image riêng biệt, không phải phép ghép các hệ điều hành. Xem [CLOUD-IMAGES.md](CLOUD-IMAGES.md) để build, tải release, xác minh checksum và cấu hình SSH bằng cloud-init. Workflow chỉ phát hành khi cả bốn image vượt qua boot-test QEMU/KVM BIOS và UEFI. Helper Ubuntu 24.04 thử nghiệm cũ bên dưới vẫn được giữ, nhưng không dùng cho release bốn distro.

## Cấu hình kernel

`.config` được tạo từ `x86_64_defconfig` và tinh gọn theo hướng dùng module cho nhiều thành phần phần cứng/phần mềm tùy chọn, nhưng vẫn giữ hỗ trợ rộng cho distro:

- Boot/initramfs, UEFI, ACPI và PCI
- ext4, VFAT; Btrfs, XFS, F2FS, OverlayFS và NFS dưới dạng module
- NVMe, SATA/AHCI, SCSI, VirtIO, Intel E1000e, Intel Wi-Fi và đồ họa Intel/AMD
- Kernel modules, namespaces, cgroups, seccomp và BPF cho workload/container phổ biến
- Rust trong kernel được bật

Không dùng `localmodconfig` theo thiết bị sandbox vì như vậy sẽ loại nhầm driver cần cho các máy đích khác. Tối ưu theo một máy cụ thể cần biết mainboard/CPU, GPU, Wi-Fi, storage và thiết bị ngoại vi.

## Build kernel package AMD64

Cần có toolchain kernel theo hướng dẫn build của Linux, cùng các gói Debian packaging. Trên Ubuntu, cài các gói hỗ trợ trước:

```sh
sudo apt update
sudo apt install debhelper rsync libdw-dev libelf-dev libssl-dev bc bison flex kmod fakeroot
```

Sau đó chạy helper:

```sh
./tools/build-kernel-deb.sh
```

Script build `bindeb-pkg` từ `.config`, tạo package AMD64 đặt cạnh thư mục source. Ubuntu 24.04 không cung cấp riêng `debhelper-compat (= 12)`, phiên bản mà metadata upstream sinh ra yêu cầu; helper bỏ qua riêng cổng kiểm tra phiên bản dependency của `dpkg-buildpackage`, không bỏ qua các dependency cần thiết ở lệnh cài đặt phía trên. Có thể đổi số luồng bằng `JOBS=4` và version package bằng `KDEB_PKGVERSION=...`.

## Helper Ubuntu 24.04 QEMU thử nghiệm cũ

Cần có `qemu-utils`, `libguestfs-tools`, `curl`, `sha256sum` và `openssh-client`. Đưa đường dẫn package kernel vừa tạo làm đối số:

```sh
./tools/build-ubuntu-qemu-image.sh ../linux-image-<version>_amd64.deb
```

Script tải cloud image Ubuntu Server 24.04 AMD64 từ thư mục release chính thức, xác minh SHA-256 và tạo một bản qcow2 riêng 20 GiB. Vì builder có thể chạy trên máy ARM64, guest tự cài kernel package và VirtIO initramfs modules trong lần boot đầu; sau đó cần reboot guest để vào kernel custom. Script không sửa cloud image gốc hay kernel của máy host. Image, checksum và SSH key thử nghiệm được đặt ngoài Git trong `../dist-ubuntu-24.04-amd64/`; không commit disk image hoặc private key.

Trên máy Linux AMD64 có KVM, chạy image bằng QEMU (đổi đường dẫn nếu đặt image ở nơi khác):

```sh
qemu-system-x86_64 \
  -machine q35 -accel kvm -cpu host -m 4G -smp 2 \
  -drive if=virtio,format=qcow2,file=../dist-ubuntu-24.04-amd64/ubuntu-24.04-custom-kernel-amd64.qcow2 \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -device e1000,netdev=net0 \
  -bios /usr/share/OVMF/OVMF_CODE_4M.fd -serial mon:stdio
```

Trong lần boot đầu, guest cần Internet để chạy first-boot script, cài kernel `.deb` và tạo tài khoản SSH. Chờ hoàn tất rồi khởi động lại guest để kernel custom được chọn. Để kết nối SSH, dùng khóa private `ubuntu-24.04-qemu-key` do script tạo riêng cho VM:

```sh
ssh -i ../dist-ubuntu-24.04-amd64/ubuntu-24.04-qemu-key -p 2222 ubuntu@127.0.0.1
```

Nếu máy không hỗ trợ KVM, bỏ `-accel kvm -cpu host` và thay bằng `-accel tcg -cpu max`; chạy bằng TCG chậm hơn đáng kể. Nên xác nhận guest chạy `uname -r` đúng phiên bản kernel mong muốn trước khi nghĩ đến cài trên máy thật. Secure Boot trong VM cần được cấu hình ký kernel/module riêng; image thử nghiệm được nhắm tới chế độ Secure Boot tắt.

## Kết quả kiểm thử và giới hạn

Cross-build trước đó hoàn tất cho `bzImage` và modules bằng C lẫn Rust trong sandbox AArch64 với cross-toolchain AMD64. Việc tạo package hoặc qcow2 không tự chứng minh kernel boot được. Chỉ sau khi boot-test guest thành công mới ghi nhận kiểm thử QEMU; vẫn chưa tương đương kiểm thử trên phần cứng AMD64 thật. Giữ kernel Ubuntu gốc trong máy host và có phương án recovery trước khi cài kernel custom lên máy thật.

Mã nguồn kernel tuân theo `GPL-2.0-only`; xem `COPYING` và header của từng file. Ubuntu cloud image tải từ [thư mục release Noble chính thức](https://cloud-images.ubuntu.com/releases/noble/release/).
