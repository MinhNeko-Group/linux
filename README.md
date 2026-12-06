# Linux 6.18 — AMD64 cho Debian/Ubuntu

Repository chứa snapshot mã nguồn Linux upstream `v6.18` (commit `7d0a66e4bb9081d75c82ec4957c50034cb0ea449`) cùng `.config` dành cho máy PC/server phổ thông dùng **AMD64/x86_64**.

## Hệ điều hành mục tiêu

Cấu hình hướng tới user space x86_64 của:

- Debian 12 (Bookworm) và Debian 13 (Trixie)
- Ubuntu 22.04 LTS (Jammy) và Ubuntu 24.04 LTS (Noble)

Đây là cấu hình kernel chung, không gắn với một model bo mạch hoặc máy cụ thể. Tương thích user space không đồng nghĩa mọi thiết bị phần cứng đều có driver phù hợp.

## Cấu hình

`.config` được tạo từ `x86_64_defconfig` và tinh gọn theo hướng dùng module cho nhiều thành phần phần cứng/phần mềm tùy chọn, nhưng vẫn giữ hỗ trợ rộng cho distro:

- Boot/initramfs, UEFI, ACPI và PCI
- ext4, VFAT; Btrfs, XFS, F2FS, OverlayFS và NFS dưới dạng module
- NVMe, SATA/AHCI, SCSI, VirtIO, Intel E1000e, Intel Wi-Fi và đồ họa Intel/AMD
- Kernel modules, namespaces, cgroups, seccomp và BPF cho workload/container phổ biến
- Rust trong kernel được bật

Không dùng `localmodconfig` theo thiết bị sandbox vì như vậy sẽ loại nhầm driver cần cho các máy đích khác. Tối ưu theo một máy cụ thể cần biết mainboard/CPU, GPU, Wi-Fi, storage và thiết bị ngoại vi.

## Cross-build đã kiểm chứng

Build được thực hiện trong sandbox AArch64 bằng cross-toolchain x86_64, Clang/LLVM 18, Rust 1.82.0, `rust-src` và bindgen 0.69.5. Các mục tiêu `bzImage` và `modules` hoàn tất; ELF được xác nhận là x86-64.

```sh
RUSTUP_TOOLCHAIN=1.82.0 \
PATH="/usr/local/cargo/bin:$PATH" \
make ARCH=x86_64 CROSS_COMPILE=x86_64-linux-gnu- LLVM=1 -j"$(nproc)" bzImage modules
```

Ảnh kernel và modules đã build không được commit vào repository.

## Giới hạn và cảnh báo

Cross-build thành công chỉ xác nhận quá trình biên dịch; **chưa xác nhận boot hoặc kiểm thử trên Debian/Ubuntu thật hay phần cứng AMD64 cụ thể**. Trước khi cài kernel lên máy, cần kiểm tra driver, initramfs, firmware, cấu hình bootloader và có phương án khôi phục. Không thay kernel đang chạy nếu chưa có console/recovery phù hợp.

Mã nguồn kernel tuân theo `GPL-2.0-only`; xem `COPYING` và header của từng file.
