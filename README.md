# SileoJailed

A fork of [Sileo](https://github.com/Sileo/Sileo) that opens as a normal jailed
iOS app. It keeps Sileo's repository browser and package UI, and replaces the
old jailbreak-only injection path with L1ght's universal kernel layer and
TaskRop RemoteCall tweak engine.

## What this fork adds

- **No jailbreak required to open.** Built in sandboxed/jailed mode, with
  sources/lists/cache stored in the app container. Repositories can be browsed
  and searched without a bootstrap; package installation is intentionally
  disabled in the jailed build.
- **Universal kernel access.** Terminus ANE KRW on iOS/iPadOS 27.0–27.2.1
  (24A/24B, all arm64e devices in the window) and DarkSword/Lara on iOS
  17.0–18.7.1 and 26.0–26.0.1.
- **Jailed tweaks via RemoteCall.** A new **Tweaks** tab (replacing Sileo's
  News tab) hosts the ported Cyanide/Lara tweaks and L1ght originals:
  DarkSword Home Screen patches, Layout Extras, SBCustomizer, SpringBoard
  Materials, Grid App Switcher, Floating Dock, Locked App Previews, Auto-Close
  Switcher Cards, StatBar, NSBar, NiceBar Lite, Gravity Lite, Powercuff, Drag
  Coefficient, Silent Automations, Respring, plus Cylinder Reborn and Dock 3D.
- **Universal RemoteCall support.** Bundled 1507-entry device/build offsets
  table for iOS 27, profile VA geometry (39/42-bit T1SZ + kernel VA ranges),
  exact-build/version fail-closed profile matching, live offset preflight
  before any SpringBoard thread is armed, and lifecycle gating/activation
  settle handling to avoid background runningboardd deadlocks.

## Build

CI (`.github/workflows/build.yml`) builds an unsigned arm64e IPA on macOS
using XcodeGen and uploads `SileoJailed-unsigned-ipa`.

```sh
xcodegen generate
xcodebuild -project SileoJailed.xcodeproj -scheme Sileo -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  ARCHS=arm64e ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

## Credits and licenses

Sileo (MIT) © Sileo Team. The jailed kernel/tweak layer is derived from L1ght,
which credits Cyanide/Lara tweak research, Terminus, FilzaJailed27, FlagFlipper,
and the original L1ght Cylinder Reborn/Dock 3D work. See `LICENSE`,
`LICENSE-L1ght`, and `THIRD_PARTY_NOTICES-L1ght.md`.
