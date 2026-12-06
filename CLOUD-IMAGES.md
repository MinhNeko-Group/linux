# Server cloud images AMD64 — Debian và Ubuntu (.img)

Workflow `Build AMD64 server cloud images` tạo bốn file tải trực tiếp:

- `debian-12-server-minhneko-cloud-amd64.img`
- `debian-13-server-minhneko-cloud-amd64.img`
- `ubuntu-22.04-server-minhneko-cloud-amd64.img`
- `ubuntu-24.04-server-minhneko-cloud-amd64.img`

Tất cả file có đuôi **`.img` nhưng định dạng bên trong là QCOW2**, không phải raw disk. Đây là bốn bản server/headless, không có desktop. Ubuntu lấy từ cloud image Ubuntu Server chính thức. Debian không có edition Server riêng; dự án dùng Debian generic cloud không desktop cho vai trò server. Đây là image tùy biến của MinhNeko, không phải release chính thức của Debian hoặc Canonical. Bản cập nhật kernel QEMU được phát hành với tag mới `cloud-amd64-6.18-qemu-20261207`; release cũ `cloud-amd64-6.18-20261206` được giữ nguyên.

Đây là cloud images dành cho **QEMU/KVM**. Kernel Linux 6.18 được build từ source trong tag release; trong guest, `uname -r` hiển thị `6.18.0-qemu` và `uname -a` có dạng `Linux <hostname> 6.18.0-qemu ...`. Kernel được cài vào guest trước khi xuất image; không cần Internet ở lần boot đầu để cài kernel. Mỗi disk có dung lượng ảo 20 GiB, nhưng file QCOW2 nén chỉ lưu dữ liệu cần thiết. Image giữ lại kernel distro để recovery, dùng cloud-init để cấu hình instance và không có mật khẩu chung hay private SSH key. Tên người dùng mặc định là `debian` trên Debian và `ubuntu` trên Ubuntu. Kernel custom không được ký; cần tắt Secure Boot.

Gói kernel custom sửa thiếu hỗ trợ mount SquashFS nén XZ và bật SquashFS XATTR. Xem `Kernel-package-version` trong manifest để biết revision của package. Bước chuẩn bị cloud cuối bảo đảm `/etc/machine-id` rỗng trước khi clone; SSH host keys được sinh riêng cho từng instance. Đây là các sửa lỗi cụ thể, không phải tuyên bố sửa mọi lỗi hay tăng tốc đã đo được.

## Tải và xác minh

Tải file `*-server-minhneko-cloud-amd64.img` và `SHA256SUMS` từ GitHub Releases. Trong thư mục tải, chạy:

```sh
sha256sum --ignore-missing -c SHA256SUMS
qemu-img info ubuntu-24.04-server-minhneko-cloud-amd64.img
```

Kết quả `qemu-img info` phải ghi `file format: qcow2`. Không dùng `dd` để ghi trực tiếp file này ra ổ cứng như raw image. Nếu cần raw cho một nền tảng khác, phải chuyển đổi bằng `qemu-img convert -f qcow2 -O raw input.img output-raw.img`; output raw có thể rất lớn.

Manifest trong `*-build-evidence.tar.gz` ghi URL, digest của cloud image gốc, SHA commit, kernel package và version, trạng thái cloud identity, edition Server và định dạng QCOW2. Với image refresh, `manifest.txt` mô tả lần refresh hiện tại; `previous-image-manifest.txt` giữ nguyên provenance của image trước đó, còn `kernel-refresh.log` ghi bước cập nhật kernel/cloud preparation. Manifest systemd, log build trong `minhneko-systemd-build` và `customize.log` thuộc lần build distro/systemd gốc được giữ lại, không đổi tên provenance cũ thành một lần rebuild systemd mới. Source archive tương ứng vẫn được phát hành. Checksum upstream được kiểm tra qua HTTPS; quy trình này không tuyên bố đã xác minh chữ ký GPG. SHA256SUMS của release dùng tên file tương đối.

## Tạo seed ISO và khởi chạy QEMU

Cần máy Linux AMD64 có KVM và các gói `qemu-system-x86`, `qemu-utils`, `cloud-image-utils`, `genisoimage`. Tạo public key của riêng bạn trước, rồi thay dòng `ssh-ed25519 ...` dưới đây bằng nội dung public key, không phải private key:

```yaml
#cloud-config
users:
  - default
ssh_pwauth: false
ssh_authorized_keys:
  - ssh-ed25519 AAAA...YOUR_PUBLIC_KEY
```

Lưu YAML này thành `user-data`. Tạo `meta-data` với `instance-id` **riêng cho mỗi VM**; cloud-init dùng giá trị này để nhận biết lần boot đầu. Ví dụ:

```sh
printf 'instance-id: my-vm-001\nlocal-hostname: my-vm\n' > meta-data
bash tools/create-qemu-seed-iso.sh seed.iso user-data meta-data
# Dùng overlay riêng để file đã tải không bị thay đổi.
qemu-img create -f qcow2 -F qcow2 \
  -b "$(realpath ubuntu-24.04-server-minhneko-cloud-amd64.img)" vm.qcow2
qemu-system-x86_64 -machine q35 -accel kvm -cpu host -m 4096 -smp 2 \
  -drive if=virtio,format=qcow2,file=vm.qcow2 \
  -drive file=seed.iso,media=cdrom,readonly=on \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=net0 -nographic
```

Seed ISO là cấu hình **riêng cho mỗi instance**, không phải asset chung trong release: nó có hostname/instance-id, user-data và SSH public key do bạn chọn. Không đưa private SSH key vào ISO. ISO dùng NoCloud với volume label `CIDATA`. Muốn thêm network config, viết file `network-config` theo cloud-init network config v1/v2 rồi truyền tham số thứ tư: `bash tools/create-qemu-seed-iso.sh seed.iso user-data meta-data network-config`. Nếu bạn tải riêng script đính kèm release, chạy `bash create-qemu-seed-iso.sh ...` thay cho đường dẫn `tools/`.

Sau khi cloud-init hoàn tất, kết nối `ssh -p 2222 ubuntu@127.0.0.1` hoặc dùng `debian` cho Debian. Chạy `uname -r` trong guest để xác nhận `6.18.0-qemu`. Nếu muốn UEFI, thêm OVMF CODE và bản sao VARS riêng của VM. Không bật Secure Boot. Chỉ mở cổng SSH ra mạng ngoài khi bạn chủ động cấu hình firewall và xác thực phù hợp.

Proxmox/OpenStack và các nền tảng hỗ trợ cloud-init có thể import QCOW2 rồi cung cấp SSH public key, mạng và metadata theo cơ chế của nền tảng. Đuôi `.img` không làm thay đổi format; khi cần chỉ định format thủ công, chọn `qcow2`.

## systemd và systemctl được rebuild

Lần build image mới rebuild source package systemd đã có bản vá từ repository chính thức của chính distro đó, theo phiên bản được chọn tại lần build gốc; không ép bốn distro dùng cùng một bản systemd upstream mới nhất. Khi refresh một image thành công, workflow giữ nguyên distro/systemd đã build cùng source archive và bằng chứng gốc, không rebuild source systemd. `systemctl`, udev và các runtime library đang được sử dụng được đóng gói lại nhất quán theo Debian packaging. Dùng cấu hình/feature tích hợp của distro và AMD64 generic, không dùng `-march=native` hoặc tự ý cắt SSH, cloud-init, mạng hay udev.

Tối ưu thận trọng giới hạn journald ở 128 MiB trên disk và 32 MiB trong runtime/tmpfs, bật nén log và giữ thời gian GRUB chờ 1 giây. Quy trình ghi số liệu boot và bộ nhớ PID 1 trong log kiểm thử; không khẳng định nhanh hơn hoặc tốn ít RAM hơn khi chưa có benchmark đối chứng. Với systemd, các bugfix được hưởng là bản vá sẵn trong source package được chọn, không phải lời cam kết sửa mọi lỗi; hai sửa lỗi kernel/cloud identity nêu trên là phạm vi riêng.

Release có `*-systemd-source.tar.gz` chứa source tương ứng và `*-build-evidence.tar.gz` ghi phiên bản, flags và kết quả build gốc cùng kết quả boot mới. Build trong libguestfs/chroot không thay thế được toàn bộ upstream test suite. QEMU BIOS/UEFI kiểm thử systemd làm PID 1, phiên bản rebuild, `systemctl` start/restart/stop service, udev, journald, SSH, DHCP/DNS và cloud-init. Cả hai firmware mode còn phải mount được SquashFS nén XZ với marker `MINHNEKO_SQUASHFS_XZ_OK=1`. Các giới hạn hoặc test bị bỏ qua được ghi trong manifest build.

## Build lại

Chạy workflow thủ công trên GitHub Actions với tag mới bắt đầu bằng `cloud-amd64-`. Workflow build package AMD64 một lần rồi build hoặc refresh bốn distro song song. Chỉ khi cả bốn image boot-test mới thành công mới tạo release; không ghi đè release có sẵn. Output cuối phải là `.img` chứa QCOW2 và nhỏ hơn giới hạn 2 GiB mỗi asset của GitHub Releases.

Input tùy chọn `kernel_run_id` chỉ reuse kernel artifact khi source kernel và helper build khớp với commit hiện tại; kiểm tra an toàn source không bị bỏ qua. Để trống input này khi cần build kernel package mới. Input tùy chọn `image_run_id` áp dụng cho mọi distro, thay cho `debian_image_run_id`: workflow kiểm tra run ID chỉ chứa chữ số và kết luận của đúng job `images (<distro>)`. Chỉ job `success` được chọn để reuse; job thất bại hoặc không có sẽ build image mới, không dùng disk/diagnostics chưa hoàn tất.

Artifact thành công được tải vào `reused-cloud/<distro>` và kiểm tra checksum, QCOW2 không có backing file, source archive systemd, manifest build systemd thành công, cùng marker kernel `6.18.0-qemu`, systemd và dịch vụ của cả BIOS/UEFI trước khi dùng. Workflow luôn cài native build/test tools và gọi `tools/build-cloud-image.sh`; với image reuse, nó truyền `REUSE_IMAGE_DIR` để helper giữ bằng chứng cũ, cài kernel package mới, chuẩn bị cloud identity, retest BIOS/UEFI và tạo lại manifest/checksum cuối. Log boot cũ chỉ là điều kiện chấp nhận artifact gốc, không thay thế kết quả retest mới.

### Provenance của đợt refresh sau run `47659008181`

Run `47659008181` không tạo release: Debian 12/13 và Ubuntu 24.04 thành công, nhưng Ubuntu 22.04 không mount được SquashFS nén XZ và chỉ có diagnostics, không có `.img`. Provenance gốc cần giữ riêng với lần refresh:

| Distro | Lần build distro/systemd gốc | Xử lý từ run `47659008181` |
| --- | --- | --- |
| Debian 12 | `47655376523` | Reuse artifact thành công rồi refresh và retest |
| Debian 13 | `47655376523` | Reuse artifact thành công rồi refresh và retest |
| Ubuntu 24.04 | Build mới trong `47659008181` | Reuse artifact thành công rồi refresh và retest |
| Ubuntu 22.04 | Không có image thành công trong `47659008181` | Build mới, gồm rebuild systemd |

Kernel cũ của run `47659008181` được reuse từ `47649862042`. Các disk thành công cũ vẫn bị `virt-customize` điền lại machine-id ở bước cuối; vì vậy không xem trạng thái `success` cũ là bằng chứng cloud identity đã sửa. Đợt refresh dùng `image_run_id=47659008181`, để `kernel_run_id` trống để build kernel package revision 2 có XZ/XATTR, giữ cùng uname `6.18.0-minhneko-cloud`, và chỉ phát hành sau kiểm tra mới. `previous-image-manifest.txt`, bằng chứng systemd gốc và source archive giữ nguyên nguồn gốc cũ; manifest/kernel-refresh log và boot logs mới mô tả lần refresh, không tuyên bố systemd đã được rebuild lại ở ba distro reuse.

Helper `tools/build-cloud-kernel.sh` dùng LLVM 19, Rust 1.82.0 với `rust-src`, bindgen-cli 0.69.5 và giữ Rust trong cấu hình kernel. Cảnh báo frame-size từ Clang được giữ hiển thị nhưng không làm dừng build; các loại cảnh báo khác vẫn chịu WERROR. Helper `tools/build-cloud-image.sh` yêu cầu builder native AMD64 với libguestfs, QEMU và KVM; nó không cài kernel vào host. Cấu hình `kernel.config` và package được đưa lên release cùng image.

Boot-test dùng overlay bỏ đi, không sửa disk phát hành. Log kiểm thử xác nhận guest chạy `x86_64` và kernel custom ở cả BIOS lẫn UEFI. Kiểm thử này không tương đương chứng nhận trên phần cứng thật, Secure Boot hoặc mọi hypervisor. Nguồn kernel chịu giấy phép GPL-2.0-only; giấy phép user space nằm trong image của từng distro.
