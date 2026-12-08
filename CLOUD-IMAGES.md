# Cloud images AMD64 — Debian và Ubuntu (.img)

Workflow GitHub Actions **Building kernel and cloud images** tạo bốn image server/headless:

- `debian-12-server-minhneko-cloud-amd64.img`
- `debian-13-server-minhneko-cloud-amd64.img`
- `ubuntu-22.04-server-minhneko-cloud-amd64.img`
- `ubuntu-24.04-server-minhneko-cloud-amd64.img`

Tên file kết thúc bằng `.img`, nhưng nội dung là QCOW2. Debian dùng generic cloud image không desktop; Ubuntu dùng cloud image Server chính thức. Đây là image MinhNeko tùy biến từ image upstream, không phải bản phát hành chính thức của Debian hay Canonical.

## Giữ userspace upstream

Mỗi lần build tải image mới nhất từ máy chủ chính thức Ubuntu/Debian và kiểm tra checksum do upstream công bố qua HTTPS. Quy trình giữ nguyên userspace, package set, default users và systemd của image nguồn; không rebuild systemd, không nâng cấp toàn bộ distro, không gỡ package tùy tiện, không thay partition layout hay dung lượng virtual disk. Thay đổi trong image giới hạn ở cài kernel AMD64 tùy biến, bật SSH/cloud-init policy, dọn cache build và làm sạch machine-id/SSH host keys để từng clone tạo identity riêng.

Kernel 6.18 được build từ Linux source trong repository, dùng C làm ngôn ngữ chủ đạo, LLVM/Clang `-O2`, ThinLTO thử nghiệm và Rust support. Một module PHY Asix viết bằng Rust (`ax88796b_rust.ko`) được build ở dạng module tùy chọn; nó chỉ hữu ích với phần cứng Asix tương ứng và không được nạp trên QEMU thông thường. Secure Boot không được hỗ trợ vì kernel chưa ký.

Mỗi image được thử boot bằng QEMU/KVM BIOS, QEMU/KVM UEFI và QEMU TCG BIOS. TCG test dùng `-accel tcg,thread=multi -cpu max`; đây là cấu hình chạy QEMU, không phải tùy chọn có thể đóng gói hoàn toàn vào disk image. Hiệu năng TCG thực tế còn phụ thuộc phiên bản QEMU, CPU host, số vCPU và workload; workflow không tuyên bố một mức tăng tốc nếu chưa có benchmark đối chứng.

## SSH, key và mật khẩu theo từng VM

SSH server được enable sẵn và policy cho phép password authentication cùng root SSH policy. Image công khai **không chứa SSH key, mật khẩu hay password hash dùng chung**. Root password của image nguồn vẫn giữ nguyên trạng thái mặc định của upstream; khi tạo từng VM, người dùng tự cấp SSH key và mật khẩu riêng qua cloud-init/metadata. Cấu hình cloud-init có thể mở root cho đúng VM đó. Không mở một image công khai với mật khẩu rỗng.

Ví dụ `user-data` NoCloud cho root SSH bằng key và password (thay placeholders bằng key/password riêng, mạnh cho từng VM):

```yaml
#cloud-config
ssh_pwauth: true
disable_root: false
users:
  - default
  - name: root
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - ssh-ed25519 AAAA...YOUR_PUBLIC_KEY
chpasswd:
  expire: false
  users:
    - name: root
      password: "YOUR_UNIQUE_INSTANCE_PASSWORD"
      type: text
```

Cloud-init nhận password trong user-data khi khởi tạo máy và hệ điều hành tự lưu verifier/hash trong `/etc/shadow` của **VM đó**. Không có cách sử dụng SSH password mà hệ điều hành hoàn toàn không lưu verifier/hash; điểm khác biệt là không có hash/mật khẩu cố định được bake vào image hay release. Bảo vệ seed ISO/user-data vì nó chứa thông tin nhạy cảm. Với key cho user mặc định, có thể dùng `ssh_authorized_keys` ở cấp cao nhất thay vì khối user `root`.

Ví dụ tạo seed ISO, image overlay và chạy TCG:

```sh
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

Image giữ nguyên dịch vụ/package của upstream để bảo toàn hành vi cloud distro; không tắt bừa cloud-init, SSH, mạng, udev hay systemd chỉ để giảm RAM. Số liệu guest được lưu trong artifact và manifest để theo dõi trước khi đưa ra kết luận tối ưu hóa.

## Kiểm tra và release

Chạy thủ công workflow **Building kernel and cloud images** trên GitHub Actions. Matrix build đủ Debian 12/13 và Ubuntu 22.04/24.04; release chỉ được tạo khi cả bốn image qua build và boot-test. Input `release_tag` phải bắt đầu bằng `cloud-amd64-`; phần suffix trở thành version trong tên release, ví dụ:

`MinhNeko Cloud Images | Version 6.18-qemu-20261208`

Mỗi release gồm bốn `.img`, bốn manifest và `SHA256SUMS`. Kiểm tra checksum như sau:

```sh
sha256sum --ignore-missing -c SHA256SUMS
qemu-img info ubuntu-24.04-server-minhneko-cloud-amd64.img
```

`qemu-img info` phải ghi `file format: qcow2`. Không ghi file `.img` này trực tiếp ra ổ đĩa như raw; nếu nền tảng yêu cầu raw thì chuyển đổi bằng `qemu-img convert -f qcow2 -O raw input.img output-raw.img`. Manifest ghi URL/checksum upstream, kernel, loại thay đổi, test và dung lượng virtual disk.
