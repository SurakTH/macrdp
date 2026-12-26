# รายงานการตรวจสอบและแก้ไขความปลอดภัย (S' MacRDP)

โครงการ: S' MacRDP `0.10.9.8` · อัปเดต: 2026-12-27

รายงานเดิมวันที่ 2026-08-25 และ 2026-10-07 ตรวจสอบโค้ดรุ่น `0.9.6` และเพิ่ม regression tests การอัปเดตนี้สรุปสถานะการแยกตัวตนจาก upstream, การคัด backport security fixes จาก `clintcan/macrdp` (`v0.12.0` – `v0.19.2`), และสถานะ dependency advisories ใน `deny.toml`

## 1. การแก้ไขเดิมที่มีอยู่ใน S' MacRDP (ตั้งแต่ `v0.9.6.1`)

| ประเด็น | สถานะ |
|---|---|
| Drive label `.` / `..` หลุดจาก mount root | sanitize ชื่อจุดล้วน, ตรวจ single normal path component, ปฏิเสธ parent symlink/owner หรือ permissions ที่ไม่ปลอดภัย |
| Disconnect ระหว่าง mount | cancellation และ lock ร่วมกัน; unmount ก่อน publish หากถูกยกเลิก; mount subprocess มี deadline |
| VideoToolbox failure ทำให้ slot ค้าง | คืน slot และขอ IDR ทุก picture ที่รับเข้า encoder |
| Password อยู่ใน argv ของ GUI | เขียนผ่าน Security.framework พร้อม ACL ให้ `/usr/bin/security` |
| Smart-card TCP IPC ไม่มี authentication | เปลี่ยนเป็น Unix socket + kernel peer UID check (อนุญาตเฉพาะ root / `_ctkd`), จำกัด 8 sessions, timeout ครบ |
| Legacy log อยู่ใน `/tmp` ชื่อคงที่ | ย้ายไป `~/Library/Logs` และสร้าง plist ด้วย XML-aware serialization |
| Local IPC (`stats`, `macrdphud`, `macrdpshield`) บน loopback TCP `40243–40245` (`v0.10.9.8`) | ย้ายเป็น `0600` `AF_UNIX` socket ใน `0700` dir + ตรวจ kernel `getpeereid`/`peer_cred` UID, `SO_NOSIGPIPE`, bounded frame/item caps, และ parent-death cleanup |
| Keychain ACL & Secret Handling (`v0.10.9.8`) | อ่าน Keychain ตรงด้วย `SecItemCopyMatching` + `kSecUseAuthenticationUIFail` ลง `Zeroizing`, `memset_s` ใน Controller; ใช้ Hybrid ACL (strict ไม่มี `/usr/bin/security` สำหรับ Developer ID, คง fallback ให้ ad-hoc/Homebrew upgrade ไม่ล็อกผู้ใช้) |
| Remote Clipboard / RDPDR / TLS / CoreAudio HAL / IFD / Installers (`v0.10.9.8`) | ติด `com.apple.quarantine` + `O_NOFOLLOW`/size/count caps ให้ไฟล์จาก client, ปิด path traversal & LRU-bound `FsCache` ใน RDPDR/NFS, fail-closed TLS ACL check, console-user shm check + ARM64 seqlock atomics ใน CoreAudio HAL, FFI `catch_unwind` + APDU caps ใน IFD, และ `osascript on run argv` + regex validation ใน installer |

## 2. การแยกตัวตนจาก upstream (`clintcan/macrdp`)

เพื่อให้ติดตั้ง **S' MacRDP** คู่กับ **macrdp** ของ upstream บนเครื่องเดียวกันได้อย่างปลอดภัย (Clean start):

- App bundles: `S MacRDP.app` และ `S MacRDP Controller.app` (Display name: `S' MacRDP`, `S' MacRDP Controller`)
- Bundle ID / LaunchAgent: `io.github.surakth.macrdp` และ `io.github.surakth.macrdp.controller`
- Config / TLS / Presets: `~/Library/Application Support/s-macrdp/`
- Logs: `~/Library/Logs/s-macrdp.log`, `~/Library/Logs/s-macrdp.err.log`, `~/Library/Logs/s-macrdp-audit.log`
- Keychain service: `"s-macrdp"` (แยก ACL และ credential ออกจาก `"macrdp"`)
- Optional system-wide drivers (`macrdp-mic.driver`, `ifd-macrdp.bundle`, `/macrdp_mic_ring`, camera extension) ยังใช้ path เดิม

## 3. Upstream Security Triage (`clintcan/macrdp` `v0.12.0` – `v0.19.2`)

ตรวจแบบ read-only (`git fetch upstream --tags`, ไม่มีการ merge) เพื่อคัด backport เฉพาะรายการที่กระทบ S' MacRDP และทำได้สะอาดโดยไม่ชนกับ IronRDP pin หรือ H.265/HEVC420:

| รุ่น / อ้างอิง | รายละเอียด | สถานะ | ไฟล์ / เหตุผล |
|---|---|---|---|
| `v0.12.0` #311 (`6767e53`) | Authenticated connections ไม่กิน quota rate-limit 10 ครั้ง/นาที | **Backported** | `src/auth_guard.rs` (`Outcome::Authenticated` + regression test) |
| `v0.16.0` GHSA-hj29-c88f-pgxc (`cfaf804`) | RDPEUDP: เปิดการเชื่อมต่อเมื่อ peer ACK ISN เท่านั้น, จำกัด reorder buffer ตาม receive window, และ exponential backoff | **Backported** | `vendor/macrdp-rdpeudp/src/state.rs` (+ 5 regression tests) |
| `v0.19.2` #395 (`4eae972`) | อัปเกรด `picky-asn1-der` เป็น `0.5.9` แก้ SPNEGO NTLM decoder bounds/size-limit/wipe | **Backported** | `Cargo.lock` (`0.5.6 -> 0.5.9`) |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Drive label `..` mountpoint escape | **Already mitigated** | แก้ไปแล้วใน S' MacRDP ตั้งแต่ `v0.9.6.1` |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Smart-card bridge peer authentication | **Already mitigated** | เปลี่ยนเป็น Unix socket + peer UID check แล้วใน `src/scard_ipc.rs` |
| `v0.19.1` #400 (`9d14cf5`) | Relay socket loopback exemption | **N/A** | S' MacRDP ไม่มี `--relay-socket` (เพิ่มใน upstream `v0.17.0`) |
| `v0.12.0` #307, #308 (`9f85168`) | Takeover negotiation slot cap (8 newcomers) และ UDP SYN+ACK size cap ใน `ironrdp-server` | **Deferred** | อยู่ใน `clintcan/IronRDP` fork (`ironrdp-server/src/mt/listener.rs`); ต้อง bump IronRDP pin และ port `vendor/ironrdp-egfx` |
| `v0.16.0` GHSA-hj29-c88f-pgxc | Login lockout Driven by `on_authenticated_from` hook | **Deferred** | ต้องใช้ `clintcan/IronRDP` fork divergence 38 (ต้อง bump IronRDP pin) |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Local channels isolation อื่นๆ (NFS secret export/handle key, HUD/shield private socketpair, stats Unix socket, mic logged-in user check, Gatekeeper quarantine xattr) | **Deferred** | แตะสถาปัตยกรรมหลายส่วน + helpers; ควรวางแผนแยกเป็นรอบ hardening ถัดไปและทดสอบสดกับ Windows App |

## 4. สถานะ Dependency Advisories (`deny.toml`)

- อัปเดตแล้วใน `v0.10.9.4`: `serde_json 1.0.157` (`RUSTSEC-2026-0649`, `0650`, `0659`), `pin-project-lite 0.2.19` (yanked `0.2.17`), `url 2.5.9` (`RUSTSEC-2026-0592`)
- อัปเดตเพิ่มเติมในรอบนี้: `picky-asn1-der 0.5.9` (SPNEGO NTLM decoder bounds/size-limit/wipe)
- รายการที่ยัง ignore พร้อมเหตุผลใน `deny.toml`:
  - `RUSTSEC-2023-0071` (`rsa` Marvin Attack — ไม่มี upstream fix; ต้องใช้งานผ่าน VPN/trusted LAN เท่านั้น)
  - `RUSTSEC-2026-0620` (`curve25519-dalek 5.0.0-rc.1` — กระทบเฉพาะ nightly x86_64 กับ `--cfg curve25519_dalek_backend="unstable_avx512"`; S' MacRDP build บน stable Rust สำหรับ Apple Silicon จึงไม่ compile backend ที่เปราะบาง)

## 5. ขอบเขตและข้อจำกัดที่ยังมีอยู่

- PAM ตรวจรหัสผ่านตอน startup; CredSSP ใช้ credential จาก Keychain (`s-macrdp`) — หากเปลี่ยนรหัสผ่าน macOS ต้องอัปเดตใน Controller และ restart server
- `Zeroizing<String>` ล้างเฉพาะ allocation ที่มันเป็นเจ้าของ สำเนาใน IronRDP ยังไม่รับประกันการล้างทั้งหมด
- CI ของ S' MacRDP เพิ่มการรัน unit tests ของ `vendor/ironrdp-egfx` (57 เคส รวม HEVC420), `ifd-handler` (4 เคส), และ `scripts/test-homebrew-cask.sh` เพื่อให้ครอบคลุมโค้ดของ fork ทุก push/PR
- แนะนำให้เชื่อมต่อผ่าน trusted LAN หรือ VPN เท่านั้น และไม่เปิดพอร์ต 3390 ออก public internet
