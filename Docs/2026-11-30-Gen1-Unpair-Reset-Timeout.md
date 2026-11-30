# First-generation unpairing waits for unsupported factory reset

The November 30 logs are from app 1.1.7 (188), device L1 0272 / G5K612611800272. Both fresh userinfo (`device_type=1`) and the connected BLE transport identify Gen1. This is a different failure from the older Gen2 cloud-unbind timeout.

The four requests at 09:49:17, 09:50:46, 09:51:21 and 09:51:57 successfully refresh `user/userinfo`, then send Gen1 command 0x08 (`AA 02 03 08 00 00 E0 57`). No reset response is recorded; each wait expires after 30 seconds. The log contains zero requests to `user/unbind_device`. Other BLE responses, including battery, still arrive. The recording shows the reset instructions and timeout rather than an HTTP error.

The supplied Android source explicitly skips reset for Gen1 in `GlassesSettingActivity.startUnbindWithFactoryReset`: its comment says Gen1 does not support factory reset and the branch goes directly to `performUnbind`. iOS had incorrectly required the Gen2 reset-confirmation flow for all known generations.

Changes:

- The shared coordinator, used by settings and account deletion, skips reset for a confirmed, connected Gen1 target and continues with account unbinding after fresh binding validation. Unknown connected generations remain blocked; Gen2 still requires a successful reset acknowledgement.
- A persisted optional `factoryResetNotRequired` field distinguishes this supported Gen1 route from a successful reset or user-confirmed offline force removal. It permits an explicit retry after cloud failure/disconnection without returning to the unsupported reset flow. Old recovery records still decode with the field absent.
- The BLE reset-before-unpair method now accepts Gen2 only as an additional guard. The standalone factory-reset implementation and packet parser remain unchanged.
- The settings confirmation for Gen1 explains that unpairing removes account binding and does not automatically erase saved media. New diagnostics distinguish the Gen1 skip from a confirmed reset.
- Regression coverage exercises the real coordinator method with simulated BLE/account IO: first Gen1 unbind, failed POST plus disconnected retry, reconciliation when the server already removed the binding, Gen2 success/failure/retry, unknown generation, failed preflight and explicit offline force removal. Store tests cover the Gen1 flag and old records.

Verification stays local. Swift source/fixture parsing, Python generation and Bash syntax/source contracts are checked; native Swift tests, app compilation and physical-device/server behavior are not executed on this Windows host. The native cases are wired into the existing packaging check for the next user-requested build. Version/build remain 1.1.7 (188); no cloud task, live reset or live unbinding request is made.
