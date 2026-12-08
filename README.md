# Linux 6.18 — kernel AMD64/QEMU và Debian, Ubuntu Server cloud images (.img)

Repository này chứa snapshot mã nguồn Linux upstream `v6.18` (commit `7d0a66e4bb9081d75c82ec4957c50034cb0ea449`) và `.config` nhắm tới **AMD64/x86_64 guest trên QEMU**. Kernel upstream chủ yếu viết bằng C, được build bằng Clang/LLVM; `CONFIG_RUST=y` giữ khả năng build các thành phần kernel viết bằng Rust, nhưng không tự chuyển mã C sang Rust hay tự chứng minh tăng tốc. Workflow `Build AMD64 server cloud images` build kernel custom và bốn image riêng cho Debian 12 Server, Debian 13 Server, Ubuntu Server 22.04 và Ubuntu Server 24.04. File tải trực tiếp có đuôi `.img`, định dạng QCOW2 bên trong, không có desktop.

Đây là bốn image riêng biệt, không phải phép ghép các hệ điều hành. Xem [CLOUD-IMAGES.md](CLOUD-IMAGES.md) để build, tải release, xác minh checksum và cấu hình SSH bằng cloud-init. Workflow chỉ phát hành khi cả bốn image vượt qua boot-test QEMU/KVM BIOS và UEFI. Helper Ubuntu 24.04 thử nghiệm cũ bên dưới vẫn được giữ, nhưng không dùng cho release bốn distro.

## Cấu hình kernel

`.config` dựa trên `x86_64_defconfig`, giữ hỗ trợ distro rộng để thuận tiện recovery, đồng thời giữ các driver built-in cần thiết để boot cloud guest QEMU:

- Boot/initramfs, UEFI, ACPI và PCI
- ext4, VFAT; Btrfs, XFS, F2FS, OverlayFS và NFS dưới dạng module
- NVMe, SATA/AHCI, SCSI, VirtIO, Intel E1000e, Intel Wi-Fi và đồ họa Intel/AMD
- Kernel modules, namespaces, cgroups, seccomp và BPF cho workload/container phổ biến
- Clang `-O2` và Rust trong kernel được bật; Clang ThinLTO hiện là thử nghiệm cần benchmark, chưa có số đo chứng minh tăng hiệu năng
- DWARF/debug symbols, debugfs, ftrace và SLUB/debug instrumentation không cần thiết được tắt; `DEBUG_WX` được giữ như kiểm tra bảo mật một lần lúc boot

Không dùng `localmodconfig` theo thiết bị sandbox vì như vậy sẽ loại nhầm driver cần cho các máy đích khác. Tối ưu theo một máy cụ thể cần biết mainboard/CPU, GPU, Wi-Fi, storage và thiết bị ngoại vi.

### Image tối giản QEMU dưới 100 MB

Các cloud images Debian/Ubuntu Server đầy đủ vẫn là sản phẩm riêng và không đặt mục tiêu tổng RAM dưới 100 MB. Ubuntu 24.04 công bố 1 GB RAM tối thiểu cho cloud images ([yêu cầu tài nguyên](https://ubuntu.com/server/docs/reference/installation/system-requirements/)). Thay vào đó, workflow thủ công `Build minimal QEMU image under 100 MB RAM` tạo QCOW2 BIOS bootable với Debian 13 `minbase` và kernel 6.18. Image cài `git`, `curl`, `wget`, `sudo`, `openssh-server`, `systemd`, `qemu-guest-agent`, `procps`, `htop` và `bash`; lệnh `systemctl` thuộc package `systemd`, còn `top` thuộc `procps`. `systemd-sysv` được thêm để khởi động bằng systemd. SSH server có trong image nhưng bị disable mặc định; root account bị khóa và không tạo credential hoặc SSH key. QEMU guest agent được nối qua virtio-serial; NIC không gắn mặc định. Workflow boot-test bằng QEMU với `-m 90M` ([định cỡ RAM guest](https://www.qemu.org/docs/master/system/invocation.html)), tương đương khoảng 94.4 MB thập phân, và kiểm tra `MemTotal` của guest trước khi báo thành công. Artifact này chỉ nằm trong GitHub Actions, không thay đổi quy tắc release chỉ phát hành bốn cloud image `.img`.

Trong [workflow run 47955855645](https://github.com/MinhNeko-Group/linux/actions/runs/47955855645) (2026-12-08), kernel được xác nhận trong guest bằng `uname -r` là `6.18.0-qemu` và Debian minbase boot tới userspace ở cả TCG lẫn KVM. Với `-m 90M`, `/proc/meminfo` ghi `MemTotal=59172 KiB` (TCG, 60.59 MB thập phân) và `60184 KiB` (KVM, 61.63 MB); cả hai phép đo đều dưới 100 MB. Image QCOW2 v3 có virtual size 2 GiB, không có backing file và vượt qua `qemu-img check`.

Thời gian từ lúc khởi chạy QEMU tới userspace marker trong run đó là 16,506 ms (TCG) và 3,845 ms (KVM); đây là một lần chạy CI cho mỗi accelerator, không phải benchmark ứng dụng tổng quát. Kết quả boot-time này cho thấy TCG chậm khoảng 4.29 lần so với KVM trên runner được thử, nên không có cơ sở để nói TCG mượt hoặc nhanh ngang KVM. RSS đỉnh của tiến trình QEMU trên host lần lượt là 502,328 KiB (TCG) và 136,148 KiB (KVM); RSS host khác với RAM guest và không nằm trong mục tiêu `MemTotal` dưới 100 MB. TCG là JIT mô phỏng CPU bằng phần mềm, còn KVM là accelerator phần cứng; kernel guest không thể biến TCG thành KVM ([QEMU TCG](https://www.qemu.org/docs/master/glossary.html), [MTTCG](https://www.qemu.org/docs/master/devel/multi-thread-tcg.html)).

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

Cross-build trước đó hoàn tất cho `bzImage` và modules bằng C lẫn Rust trong sandbox AArch64 với cross-toolchain AMD64. Việc tạo package hoặc qcow2 không tự chứng minh kernel boot được. Chỉ sau khi boot-test guest thành công mới ghi nhận kiểm thử QEMU; vẫn chưa tương đương kiểm thử trên phần cứng AMD64 thật. Chưa có benchmark xác nhận ThinLTO giảm RAM hoặc tăng tốc TCG. Giữ kernel Ubuntu gốc trong máy host và có phương án recovery trước khi cài kernel custom lên máy thật.

Mã nguồn kernel tuân theo `GPL-2.0-only`; xem `COPYING` và header của từng file. Ubuntu cloud image tải từ [thư mục release Noble chính thức](https://cloud-images.ubuntu.com/releases/noble/release/).
