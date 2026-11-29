# Email password recovery

Use the existing login and recovery screens. The login screen must expose recovery in both password and code modes. Detect an entered email before falling back to the selected backend's account type.

## Implementation

- [x] `AIGlass/LoginView.swift`: share the login-mode action row, keeping the existing layout, type size and 44-point recovery target.
- [x] `AIGlass/ForgotPasswordView.swift`: send email codes through public `AuthService.sendEmailCode(email:)`; submit through `AuthService.forgetEmailPassword(email:code:password:)`.
- [x] `AIGlass/Network/AuthService.swift`: add unauthenticated `POST login/forget_email_pwd` with exactly `email`, `code`, `password` in multipart form data.
- [x] `AIGlass/Network/APIClient.swift`: add text-only multipart POST support, reuse existing response/error handling, set `Accept-Language` through `AppRequestHeaders`, redact password and code in logs.
- [x] `Tests/PasswordRecoveryRequestTests.swift`: extend existing routing tests for public email code/reset, exact fields, multipart encoding, unchanged authenticated email changes, and no leaked Authorization after authenticated calls.

## Verification

- Review the final diff and run `git diff --check`.
- Run local Swift parsing and request-routing checks where supported. Do not start cloud verification.
- Native test command for the next requested package build: `bash Tests/run-password-recovery-request-tests.sh`.
- iOS UI rendering and real email delivery/reset remain unverified on this Windows host; do not change a real user's password during verification.

## Review focus

Empty email fields must open recovery using the selected backend; typed email takes priority. Code and password login must both expose recovery. Forgot-password requests must not use `user/*` endpoints or an existing token. Existing phone recovery and signed-in email changes retain their own routes. Preserve the unrelated OTA working-tree edit.

## Local verification result

All five changed Swift files parsed without syntax errors using tree-sitter-swift. Source checks confirmed the documented reset route/fields, public code request, no reset token, shared language headers, redacted code/password, and login navigation wiring. The shared JSON POST response/error block matches HEAD byte-for-byte after the logged-body variable rename. `git diff --check` passed.

Native Swift tests, iOS rendering, email delivery and live reset were not run. This Windows host has no Swift/iOS toolchain; no cloud job was started. Build remains 188.
