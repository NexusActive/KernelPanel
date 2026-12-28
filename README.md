# FFVN Kernel-Level Instrumentation Project

Target: `com.garena.ffvn` (Free Fire Vietnam)  
Extracted from: `ffvn.ipa` — Version `1.135.1` (Build `2019121493`), `UnityFramework` ARM64 (`LC_ENCRYPTION_INFO_64 cryptid = 0`)

## Architecture

- **Kernel Memory Transport (`src/kernel_mem.c`)**: Attaches to `FreeFireVN` via Mach `task_for_pid` / kernel `tfp0` task port, walks `dyld_all_image_infos` to resolve the runtime ASLR slide of `UnityFramework`, and performs bounded `mach_vm_read_overwrite` / `mach_vm_write` operations.
- **Entity & Coordinate Reader (`src/entity_loop.c`, `src/math_w2s.c`)**: Reads `COW.GamePlay.Player`, `COW.GamePlay.FollowCamera`, and `UnityEngine.Transform` structures using exact IL2CPP offsets from `ffvn.ipa` (`v1.135.1`), projecting 3D head/hip world coordinates to 2D screen space.
- **ESP Overlay (`src/esp_overlay.mm`)**: Non-intrusive `UIWindow` passthrough overlay (`userInteractionEnabled = NO`) rendering 2D bounding boxes, head indicators, health bars, distance, and bot/player tags at 60 FPS.
- **Aimbot Controller (`src/aim_ctrl.c`)**: FOV-filtered, bone-selectable (Head/Hip) targeting with exponential smoothing and angular-velocity clamping.
- **Anti-Ban & Integrity Guard (`src/integrity_guard.c`)**:
  - Read-only external observation by default (zero `.text` code patching).
  - Rate-limited, velocity-clamped aim updates to stay within human input envelopes.
  - Telemetry/crash-report suppression (`COW.BugReport` / `DataDomeSDK` guard) and clean `mach_port_deallocate` teardown.

## Build (iOS ARM64 / Xcode SDK)

```sh
make
```

## Updating Offsets

Offsets in `include/offsets.h` are extracted from `Payload/FreeFireVN.app/Frameworks/UnityFramework.framework/UnityFramework` and `Payload/FreeFireVN.app/Data/Managed/Metadata/global-metadata.dat` (IL2CPP v31). When `CFBundleShortVersionString` changes, re-run the IL2CPP metadata parser against the new `ffvn.ipa` and update `include/offsets.h`.
