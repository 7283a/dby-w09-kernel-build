# dby-w09-kernel-build

GitHub Actions build for Huawei MatePad 11 (DBY-W09) 4.19.157 kernel with
SukiSU Nova v3.0.0 + SUSFS v2.4.0.

Sources (all public):
- https://github.com/Sun-Yunxi/SukiSU-on-DBY-W09  (kernel tree, patches, config)
- https://github.com/SukiSU-Nova/SukiSU-Nova  (v3.0.0, kernel-side source)
- AOSP clang r377782c prebuilt + LineageOS aarch64-linux-android-4.9 gcc

Run the `build-dby-w09` workflow (workflow_dispatch) to produce the kernel
Image. Artifacts: Image, .config, prepare.log, build.log.

No secrets, no personal data.
