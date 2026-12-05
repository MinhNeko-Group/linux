# Linux v6.18 — MinhNeko-Group build config

This repository contains the Linux kernel source snapshot at tag `v6.18` (upstream commit `7d0a66e4bb9081d75c82ec4957c50034cb0ea449`) and the `.config` used for an AArch64 build in the Manus sandbox.

## Build target and verification

- Architecture: AArch64 (`arm64`), generic kernel configuration based on `defconfig`
- Configuration: `.config` (Rust support enabled)
- Toolchain used for the successful build: Clang/LLVM 18, Rust 1.82.0, bindgen 0.69.5
- Verified targets: `Image` and `modules`

Typical build command, after installing the kernel build dependencies and a compatible Rust toolchain:

```sh
RUSTUP_TOOLCHAIN=1.82.0 make LLVM=1 -j"$(nproc)" Image modules
```

The generated kernel image and modules are not committed; they are build artifacts and are specific to the build environment.

## Important compatibility warning

This configuration was generated for a generic AArch64 sandbox, not for a specific phone, board, server, or other physical machine. A successful compile does not prove that the kernel can boot or that its drivers match another device. Do not install or boot it on a device unless you have verified its SoC, device tree, boot chain, storage, and recovery procedure; a mismatched kernel can make a device unbootable.

Linux kernel source is licensed under `GPL-2.0-only`; see `COPYING` and individual source-file headers.
