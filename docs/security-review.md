# รายงานการตรวจสอบและแก้ไขความปลอดภัย (S' MacRDP)

โครงการ: S' MacRDP `0.10.9.9` (Security Hardening Pass) · อัปเดต: 2026-12-29

รายงานเดิมวันที่ 2026-08-25 และ 2026-10-07 ตรวจสอบโค้ดรุ่น `0.9.6` และเพิ่ม regression tests การอัปเดตนี้สรุปสถานะการแยกตัวตนจาก upstream, การคัด backport security fixes จาก `clintcan/macrdp` (`v0.12.0` – `v0.19.2`), การปิดช่องโหว่จากการตรวจเต็มระบบรอบ `0.10.9.9+`, และสถานะ dependency advisories ใน `deny.toml`

## 1. การแก้ไขที่มีอยู่ใน S' MacRDP

| ประเด็น | สถานะ |
|---|---|
| Drive label `.` / `..` หลุดจาก mount root | sanitize ชื่อจุดล้วน, ตรวจ single normal path component, ปฏิเสธ parent symlink/owner หรือ permissions ที่ไม่ปลอดภัย |
| Disconnect ระหว่าง mount | cancellation และ lock ร่วมกัน; unmount ก่อน publish หากถูกยกเลิก; mount subprocess มี deadline |
| VideoToolbox failure ทำให้ slot ค้าง | คืน slot และขอ IDR ทุก picture ที่รับเข้า encoder |
| Password อยู่ใน argv ของ GUI | เขียนผ่าน Security.framework (Controller) และ stdin helper (`scripts/store-keychain-password.sh`) ไม่ส่งรหัสผ่านผ่าน argv |
| Smart-card TCP IPC ไม่มี authentication | เปลี่ยนเป็น Unix socket + kernel peer UID check (อนุญาตเฉพาะ root / `_ctkd`), จำกัด 8 sessions, timeout ครบ, รองรับ `IFD_RESET` (`SCARD_RESET_CARD`), ตรวจ null buffer ก่อนส่ง APDU และ align APDU limit `65546` |
| Legacy log อยู่ใน `/tmp` ชื่อคงที่ | ย้ายไป `~/Library/Logs`, เปิดด้วย `O_NOFOLLOW`, และสร้าง plist แบบ atomic + XML-aware serialization |
| Local IPC (`stats`, `macrdphud`, `macrdpshield`) บน loopback TCP `40243–40245` | ย้ายเป็น `0600` `AF_UNIX` socket ใน `0700` dir + `umask(0o177)` + ตรวจ `lstat` `S_IFSOCK` + kernel `getpeereid`/`peer_cred` UID, `SO_NOSIGPIPE`, bounded frame/item caps, `EINTR` retry, และ `kqueue(EVFILT_PROC)` parent-death cleanup + watchdog shutdown cleanup |
| Keychain ACL & Secret Handling | อ่าน Keychain ตรงด้วย `SecItemCopyMatching` + `kSecUseAuthenticationUIFail` ลง `Zeroizing`, ตรวจ keychain unlock status และ Developer ID code signature validity (`SecCodeCheckValidity` + Team ID) ก่อนอนุญาต fallback `/usr/bin/security`, จำกัด timeout 5 วินาที + fixed-size `Zeroizing` buffer, เพิ่ม emergency rollback ใน `PasswordKeychain.save` เมื่อ `replaceACL` พัง และแยก ACL ชั่วคราวของ `store-keychain-password.sh` |
| Auth Guard & Permission Logging | บั๊กเก็ต IPv6 rate-limit/lockout ที่ `/64` (คง `/128` สำหรับ `ALLOW_IP` และ audit log), ใช้ `BoundedPeerSet` FIFO eviction, และติดแท็ก `permission_process=<pid>` เพื่อไม่ให้ Controller อ่านสถานะ TCC ของ PID เก่าผิดพลาด |
| Remote Clipboard & File Promise Quarantine | ติด `com.apple.quarantine` แบบ fail-closed (`MacRDP` agent) ทั้งไฟล์และ directory, 128-bit CSPRNG `0700` temp dir, case-insensitive path dedup, aggregate 8 GiB budget, bounded `NSOperationQueue(4)`, แก้ Rust UB (`AtomicU64`) + `catch_unwind` ใน Obj-C FFI callbacks |
| RDPDR / NFSv3 Local Isolation | 128-bit CSPRNG export name, 128-bit keyed SipHash-2-4 MAC filehandles (constant-time verify), mode `0700`/`0600`, validate remote directory entry names + cap `32768`, แก้ `readdir` pagination loop และ recursive cache invalidation |
| RDPEUDP / EGFX Protocol Hardening | ปิด `ConnState::Listen`/`SynSent` data bypass (GHSA-hj29-c88f-pgxc), กัน duplicate `SYN` ทับ `peer_isn`, cap `out_queue` `4 MiB`, คำนวณ `Datagram::encode` buffer ตามขนาดจริง (`AckVectorHeader`), และ validate EGFX `CapabilitiesAdvertise` ก่อน reset active surfaces |
| CoreAudio / Audio Tap / Camera / USB / AX FFI | แก้ 3-byte heap OOB ใน `audio_tap.m` + `seq_cst`, แก้ C11 atomic aliasing UB (`_Atomic uint32_t magic`) + active-reader UAF guard ใน `macrdp_mic.c`, persistent camera decode worker + frame/size caps + fork camera UUID, default-deny USB class policy + pre-controller descriptor validation + bounded URB tasks + `wTotalLength` bounds check ใน `usb_spike.m`, และตรวจ `CFGetTypeID` ทุกจุดของ AX/CGVirtualDisplay |
| Privileged Installers, Launchers & CI | ปิด `/tmp` TOCTOU ใน `install-audio-plugin.sh` และ `install-ifd-handler.sh` ด้วย tar + SHA-256 + `codesign --verify --deep --strict` ใน root-owned `0700` dir, ส่ง numeric `SERVER_UID` ผ่าน `osascript` argv, ปรับ `start*.sh` เป็น loopback `127.0.0.1:3390` โดยค่าเริ่มต้น, เพิ่ม `ifd-handler` ใน `security.yml`, เพิ่ม `clippy`/C lint/Swift helpers ใน `ci.yml`, และเพิ่ม tag validation + prerelease/anti-downgrade guard ใน `release.yml` |

## 2. การแยกตัวตนจาก upstream (`clintcan/macrdp`)

เพื่อให้ติดตั้ง **S' MacRDP** คู่กับ **macrdp** ของ upstream บนเครื่องเดียวกันได้อย่างปลอดภัย (Clean start):

- App bundles: `S MacRDP.app` และ `S MacRDP Controller.app` (Display name: `S' MacRDP`, `S' MacRDP Controller`)
- Bundle ID / LaunchAgent: `io.github.surakth.macrdp`, `io.github.surakth.macrdp.controller`, `io.github.surakth.macrdp.mic`, และ `io.github.surakth.macrdp.ifd`
- Config / TLS / Presets: `~/Library/Application Support/s-macrdp/` (`0700` dir, `0600` config/key/auth-status)
- Logs: `~/Library/Logs/s-macrdp.log`, `~/Library/Logs/s-macrdp.err.log`, `~/Library/Logs/s-macrdp-audit.log`
- Keychain service: `"s-macrdp"` (แยก ACL และ credential ออกจาก `"macrdp"`)
- Camera Extension UUID: `9A4E2C1D-7B3F-4E8A-9C12-5D6E7F8A9B0C` (รองรับ legacy UUID เป็น fallback)
- Optional system-wide HAL/IFD install paths (`/Library/Audio/Plug-Ins/HAL/macrdp-mic.driver`, `/usr/local/libexec/SmartCardServices/drivers/ifd-macrdp.bundle`, `/macrdp_mic_ring`) ยังใช้ path มาตรฐานเดิม

## 3. Upstream Security Triage (`clintcan/macrdp` `v0.12.0` – `v0.19.2`)

ตรวจแบบ read-only (`git fetch upstream --tags`, ไม่มีการ merge) เพื่อคัด backport เฉพาะรายการที่กระทบ S' MacRDP และทำได้สะอาดโดยไม่ชนกับ IronRDP pin หรือ H.265/HEVC420:

| รุ่น / อ้างอิง | รายละเอียด | สถานะ | ไฟล์ / เหตุผล |
|---|---|---|---|
| `v0.12.0` #311 (`6767e53`) | Authenticated connections ไม่กิน quota rate-limit 10 ครั้ง/นาที | **Backported** | `src/auth_guard.rs` (`Outcome::Authenticated` + `BoundedPeerSet` FIFO eviction + regression tests) |
| `v0.16.0` GHSA-hj29-c88f-pgxc (`cfaf804`) | RDPEUDP: เปิดการเชื่อมต่อเมื่อ peer ACK ISN เท่านั้น, ปิด data bypass ใน `Listen`/`SynSent`, จำกัด reorder/out-queue buffer, และ exponential backoff | **Backported & Hardened** | `vendor/macrdp-rdpeudp/src/state.rs`, `datagram.rs` (+ regression tests) |
| `v0.19.2` #395 (`4eae972`) | อัปเกรด `picky-asn1-der` เป็น `0.5.9` แก้ SPNEGO NTLM decoder bounds/size-limit/wipe | **Backported** | `Cargo.lock` (`0.5.6 -> 0.5.9`) |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Drive label `..` mountpoint escape | **Mitigated** | แก้ไปแล้วใน S' MacRDP ตั้งแต่ `v0.9.6.1` |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Smart-card bridge peer authentication | **Mitigated** | เปลี่ยนเป็น Unix socket + peer UID check แล้วใน `src/scard_ipc.rs` และ `ifd-handler/src/lib.rs` |
| `v0.16.0` GHSA-cq74-q9j5-33c7 | Local channels isolation (NFS secret export/MAC handle key, HUD/shield/stats `0600` `AF_UNIX`, mic console-user check, Gatekeeper quarantine xattr) | **Implemented** | แก้ครบใน `src/rdpdr/surface.rs`, `src/stats.rs`, `gui/Sources/macrdp{hud,shield}/main.swift`, `audioplugin/macrdp_mic.c`, `src/file_promise*.rs` (เหลือเฉพาะ upstream `nfsserve 0.11.0` limitation ด้าน `MOUNTPROC3_EXPORT`/RPC fragment cap — ดู §5) |
| `v0.19.1` #400 (`9d14cf5`) | Relay socket loopback exemption | **N/A** | S' MacRDP ไม่มี `--relay-socket` (เพิ่มใน upstream `v0.17.0`) |
| `v0.12.0` #307, #308 (`9f85168`) | Takeover negotiation slot cap (8 newcomers) และ UDP SYN+ACK size cap ใน `ironrdp-server` | **Deferred (IronRDP pin)** | อยู่ใน `clintcan/IronRDP` fork (`ironrdp-server/src/mt/listener.rs`); ต้อง bump IronRDP pin และ port `vendor/ironrdp-egfx` |
| `v0.16.0` GHSA-hj29-c88f-pgxc | Login lockout driven by `on_authenticated_from` hook | **Deferred (IronRDP pin)** | ต้องใช้ `clintcan/IronRDP` fork divergence 38 (ต้อง bump IronRDP pin) |

## 4. สถานะ Dependency Advisories (`deny.toml`)

- อัปเดตแล้วใน `v0.10.9.4`: `serde_json 1.0.157` (`RUSTSEC-2026-0649`, `0650`, `0659`), `pin-project-lite 0.2.19` (yanked `0.2.17`), `url 2.5.9` (`RUSTSEC-2026-0592`)
- อัปเดตเพิ่มเติมใน `v0.10.9.8`: `picky-asn1-der 0.5.9` (SPNEGO NTLM decoder bounds/size-limit/wipe)
- `security.yml` ตรวจ `cargo-deny` ครบทั้ง 3 lockfiles (`Cargo.lock`, `vendor/macrdp-rdpeudp/Cargo.lock`, `ifd-handler/Cargo.lock`) และ `scripts/check-ironrdp-pin.sh` ตรวจ IronRDP git pin ครบทุก `Cargo.lock` ที่ tracked
- รายการที่ยัง ignore พร้อมเหตุผลใน `deny.toml`:
  - `RUSTSEC-2023-0071` (`rsa` Marvin Attack — ไม่มี upstream fix; ต้องใช้งานผ่าน VPN/trusted LAN เท่านั้น)
  - `RUSTSEC-2026-0620` (`curve25519-dalek 5.0.0-rc.1` — กระทบเฉพาะ nightly x86_64 กับ `--cfg curve25519_dalek_backend="unstable_avx512"`; S' MacRDP build บน stable Rust สำหรับ Apple Silicon จึงไม่ compile backend ที่เปราะบาง)

## 5. ขอบเขตและข้อจำกัดที่ยังมีอยู่

- **PAM / Keychain lifecycle:** PAM ตรวจรหัสผ่านตอน startup; CredSSP ใช้ credential จาก Keychain (`s-macrdp`) — หากเปลี่ยนรหัสผ่าน macOS ต้องอัปเดตใน Controller และ restart server
- **Memory zeroization boundaries:** `Zeroizing<String>` ล้างเฉพาะ allocation ที่มันเป็นเจ้าของ สำเนาภายใน IronRDP และ `Swift.String` ใน Controller (ARC/COW managed) ไม่สามารถรับประกันการล้างทุก copy ใน heap ได้ 100%
- **Upstream `nfsserve 0.11.0` (ข้อจำกัดบนเครื่อง multi-user):** แม้ `src/rdpdr/surface.rs` จะใช้ 128-bit CSPRNG export name, mode `0700`/`0600` และ 128-bit keyed SipHash-2-4 filehandles แล้ว แต่ crate `nfsserve 0.11.0` ยังตอบ `MOUNTPROC3_EXPORT` โดยไม่ยืนยันตัวตน, ยอมรับ `AUTH_NULL` บน `MOUNTPROC3_MNT` (และชื่อ export ของ mount ยังปรากฏในตาราง kernel mount ของ macOS ระหว่างที่ `/sbin/mount_nfs` ทำงาน), รวมถึงยังไม่จำกัดขนาด RPC fragment ใน `rpcwire.rs` แม้ listener จะผูกเฉพาะ `127.0.0.1` (loopback) บนเครื่อง macOS แบบ multi-user ที่มี local user ที่ไม่ไว้ใจ จึงไม่ควรเปิดใช้งาน Drive Redirection (RDPDR)
- **External IronRDP pin (`fd3798d`):** `on_authenticated_from` hook (GHSA-hj29-c88f-pgxc login lockout), `#307`/`#308` takeover/UDP caps, `emt::try_peek_pdu_len` error propagation, และการ evict peer ทันทีใน `ironrdp-server/src/mt/listener.rs` เมื่อ `RdpeudpState::is_closed()` เป็น `true` (รวมถึงกรณี reconnect จาก `(ip, port)` เดิม) จะทำได้เมื่อ bump `clintcan/IronRDP` pin ในรอบอัปเกรด IronRDP 0.14
- **Network posture:** แนะนำให้เชื่อมต่อผ่าน trusted LAN หรือ VPN เท่านั้น และไม่เปิดพอร์ต 3390 ออก public internet (ตัวรัน CLI `start*.sh` และ `macrdp` ผูก `127.0.0.1:3390` เป็นค่าเริ่มต้น)
