# Gen1 OTA and AI recording synchronization

**Goal:** Handle transient Gen1 shutdown during Wi-Fi provisioning and let the recording page follow hardware-initiated recording.

**Reference:** Latest Android source provided on 2026-12-10, `OtaUpgradeManager.java` and `BleForegroundService.kt`.

## Gen1 firmware

- [x] Permit a Gen1 transient shutdown at firmware session entry while retaining bound-device, battery, import and capture gates.
- [x] Wait for standby before provisioning or retrying when shutdown is reported. Bound the wait and validate connection ownership and cancellation. Keep the existing explicit provisioning-success and user-confirmation requirement before issuing OTA.
- [x] Extend the existing firmware-session regression cases for transient and persistent shutdown.

## AI recording

- [x] Decode the Gen2 `airecordst` recording-state notification and publish confirmed status and start time independently of whether the recording screen is open.
- [x] Synchronize the recording screen from the published state. Send the existing stop command for hardware-started recording. Keep Gen1 PCM saving and stop cleanup intact.
- [x] Ensure pending commands have a bounded confirmation wait and that an older file count does not stop an active recording.
- [x] Verify source syntax, event routing and diff locally. Native regression tests could not execute because `xcrun` is unavailable on Windows. Native compilation and hardware scenarios remain pending until a requested build.
