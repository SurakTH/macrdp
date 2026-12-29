//! Generic USB redirection (MS-RDPEUSB): present a client's redirected USB device
//! locally on macOS.
//!
//! macrdp is the RDP server / presenting side: the physical USB device lives on
//! the client (which runs `urbdrc`), and the server drives it and presents it
//! locally. The macOS presenting mechanism is a user-space virtual USB host
//! controller via the public `IOUSBHost.framework` class
//! `IOUSBHostControllerInterface`, which requires the (granted) entitlement
//! `com.apple.developer.usb.host-controller-interface`.
//!
//! Phase 1b proved the controller instantiates in a signed+provisioned build.
//! Phase 2 drove the full UserHCI command protocol to present a HARDCODED device.
//! Phase 3 makes it REAL and client-sourced: [`MacUsb`] installs the vendored
//! `UrbdrcServer`, and on `ADD_DEVICE` [`drive_device`] -> [`imp::present_device`]
//! creates a UserHCI controller and answers the kernel's EP0 GET_DESCRIPTOR
//! transfers by driving the device's `UsbHandle` — so the descriptors come from
//! the client over the wire and the client's device enumerates in `ioreg -p
//! IOUSB` with its real VID/PID/strings. Phase 3.2 makes it USABLE, not just
//! enumerable: `select_client_config` sends a `SelectConfiguration` URB to open the
//! device's pipes, and [`imp::present_device`] then forwards bulk transfers on those
//! pipes ([`UsbHandle::bulk_transfer_in`]/`bulk_transfer_out`) both directions — so
//! the macOS mass-storage driver's SCSI (CBW/data/CSW over the bulk endpoints) rides
//! the client's real drive. **Verified end-to-end on a real Linux FreeRDP client**
//! (UTM-QEMU Ubuntu + a USB-2.0 hub, claimable mass-storage interface): a
//! client-redirected flash drive (ESD310C, VID 0x2174/PID 0x2100) **mounts on the
//! Mac and stays mounted** (1300+ steady bulk transfers, no resets/timeouts). Two
//! correctness fixes were load-bearing for that: (1) the same physical device is
//! deduped on its stable hardware identity (see [`PRESENTED_DEVICES`]) because the
//! client announces it twice with differing instance ids — presenting both duels
//! two virtual drives over one device (SCSI timeouts); (2) a completion that races a
//! device reset (which destroys+recreates the endpoint) is dropped on the Obj-C side
//! by endpoint-object identity, not just liveness — see `usb_spike.m`. EP0
//! **control-OUT** requests the local kernel issues (a mass-storage Bulk-Only Reset /
//! Clear-Feature(HALT), needed for SCSI error recovery) are forwarded to the real
//! device too, via [`UsbHandle::control_transfer_out`]; the standard requests the
//! host controller / SelectConfiguration already own
//! (SET_ADDRESS/CONFIGURATION/INTERFACE) stay a local ACK. EP0 **control-IN** is
//! generic too: a standard device-recipient `GET_DESCRIPTOR` rides the dedicated
//! descriptor URB (the verified enumeration path), and everything else — class/vendor
//! INs like mass-storage `Get Max LUN`, interface-directed ones like a HID
//! report-descriptor read — forwards via [`UsbHandle::control_transfer_in`] with the
//! raw SETUP preserved. Both directions translate the SETUP packet into the specific
//! **typed** URB function real Windows uses (`URB_FUNCTION_CLASS_INTERFACE`,
//! `GET_DESCRIPTOR_FROM_INTERFACE`, …) rather than the generic
//! `URB_FUNCTION_CONTROL_TRANSFER_EX`, which mstsc rejects with 0x80070057 (FreeRDP
//! accepts either) — see the vendored server's `setup_to_typed_urb`. Transfers are
//! serviced **concurrently** (one task each): the ObjC ring walk serializes per
//! endpoint, and cross-endpoint independence is what keeps a long-outstanding
//! transfer (an idle interrupt-IN, a wedged bulk) from blocking EP0 — notably the
//! reset that recovers the wedge. Every transfer await races `closed()` so a
//! disconnect mid-transfer tears down instead of wedging. Remaining 3.2 work:
//! retract/hot-unplug, true multi-device. All Obj-C /
//! IOUSBHost SPI touches are quarantined
//! in `usb_spike.m` (the maintenance boundary), built + linked by `build.rs` on
//! macOS; the standalone `--usb-spike` path still presents the hardcoded synthetic
//! device through the same async completion machinery.

use std::collections::HashSet;
use std::sync::{Arc, LazyLock, Mutex};

use ironrdp_server::{
    ServerEvent, ServerEventSender, UrbdrcServer, UrbdrcServerFactory, UsbDeviceCallback, UsbHandle,
};
use tokio::sync::mpsc;
use tracing::{info, warn};

/// macrdp's server-direction USB-redirection factory (`--enable-usb-redirection`).
///
/// Installs the vendored `UrbdrcServer` DVC processor (advertises `URBDRC`, drives
/// the MS-RDPEUSB init handshake, opens a per-device DVC per `ADD_DEVICE`), and —
/// via [`device_callback`](UrbdrcServerFactory::device_callback) — receives a
/// [`UsbHandle`] onto each announced device. [`drive_device`] is the presenting-
/// side driver: it dedups the device (one controller per physical device), fetches
/// and logs the real descriptor over the handle, then creates the macOS UserHCI
/// controller (`usb_spike.m`) for it and answers the kernel's EP0 transfers by
/// driving that same handle.
///
/// This factory + `drive_device` are cross-platform (pure protocol/dedup policy);
/// every macOS-only touch (the UserHCI controller) is confined to the `imp`
/// submodule below.
pub struct MacUsb {
    sender: Option<mpsc::UnboundedSender<ServerEvent>>,
}

impl MacUsb {
    pub fn new() -> Self {
        Self { sender: None }
    }
}

impl Default for MacUsb {
    fn default() -> Self {
        Self::new()
    }
}

impl ServerEventSender for MacUsb {
    fn set_sender(&mut self, sender: mpsc::UnboundedSender<ServerEvent>) {
        self.sender = Some(sender);
    }
}

impl UrbdrcServerFactory for MacUsb {
    fn build_processor(&self) -> UrbdrcServer {
        UrbdrcServer::with_sender(self.sender.clone())
    }

    fn device_callback(&self) -> Option<UsbDeviceCallback> {
        Some(Arc::new(drive_device))
    }
}

/// Physical devices with a live presenting controller, keyed by the device's
/// stable hardware identity (VID:PID:bcdDevice), so we present each device exactly
/// once. A client can announce ONE physical device on more than one `URBDRC`
/// channel — e.g. FreeRDP announces the same drive twice with instance ids that
/// differ by a byte (`…d31` / `…d32`), and a reset re-announces it. Deduping on the
/// *client's instance id* fails there (the ids differ), so each announce would spin
/// up its own UserHCI controller for the SAME device — two virtual drives then duel
/// over the single client device (conflicting SCSI, 10 s timeouts, failed mount),
/// observed live. Keying on the descriptor identity collapses that to one. An entry
/// is removed when its controller tears down, so a genuine reset re-presents.
///
/// Limitation (multi-device is a deferred milestone): two *different* drives of the
/// identical model+revision share a key and only one presents. Distinguishing them
/// needs the iSerialNumber string — added when true multi-device lands.
/// Hard cap on simultaneously presented virtual USB controllers so a client
/// cannot spawn unbounded UserHCI controllers.
const MAX_USB_CONTROLLERS: usize = 4;

/// Maximum time to wait for a redirected USB device's initial descriptor fetch.
const USB_DESCRIPTOR_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

static PRESENTED_DEVICES: LazyLock<Mutex<HashSet<String>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ClaimOutcome {
    Claimed,
    Duplicate,
    CapReached,
}

/// Claim the presenting slot for hardware-identity `key`.
fn claim_device(key: &str) -> ClaimOutcome {
    let mut set = PRESENTED_DEVICES.lock().unwrap_or_else(|e| e.into_inner());
    if set.contains(key) {
        return ClaimOutcome::Duplicate;
    }
    if set.len() >= MAX_USB_CONTROLLERS {
        return ClaimOutcome::CapReached;
    }
    set.insert(key.to_owned());
    ClaimOutcome::Claimed
}

/// Release the presenting slot for `key` (its controller went away).
fn release_device(key: &str) {
    PRESENTED_DEVICES
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(key);
}

/// USB descriptor / class policy helpers — enforce a default-deny filter on
/// high-risk kernel USB classes (HID keyboard/mouse bypassing macOS synthetic
/// input/TCC boundaries, CDC/network interfaces enabling local route injection,
/// hubs, wireless controllers, and vendor-specific classes) unless explicitly
/// allowed via `MACRDP_USB_ALLOW_ALL_CLASSES=1` or `MACRDP_USB_ALLOW_CLASSES`.
const USB_DESC_TYPE_INTERFACE: u8 = 0x04;
const USB_CLASS_CDC: u8 = 0x02;
const USB_CLASS_HID: u8 = 0x03;
const USB_CLASS_HUB: u8 = 0x09;
const USB_CLASS_CDC_DATA: u8 = 0x0A;
const USB_CLASS_WIRELESS: u8 = 0xE0;
const USB_CLASS_VENDOR: u8 = 0xFF;

fn parse_allowed_usb_classes(raw: Option<&str>) -> HashSet<u8> {
    let mut set = HashSet::new();
    let Some(raw) = raw else { return set };
    for tok in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let parsed = if let Some(hex) = tok.strip_prefix("0x").or_else(|| tok.strip_prefix("0X")) {
            u8::from_str_radix(hex, 16).ok()
        } else {
            tok.parse::<u8>().ok()
        };
        if let Some(code) = parsed {
            set.insert(code);
        }
    }
    set
}

fn is_restricted_usb_class(class: u8) -> bool {
    matches!(
        class,
        USB_CLASS_CDC
            | USB_CLASS_HID
            | USB_CLASS_HUB
            | USB_CLASS_CDC_DATA
            | USB_CLASS_WIRELESS
            | USB_CLASS_VENDOR
    )
}

/// Extract every `bInterfaceClass` present in a raw USB Configuration
/// Descriptor bundle, validating descriptor lengths to stay strictly in bounds.
fn extract_interface_classes(config_desc: &[u8]) -> Result<Vec<u8>, String> {
    if config_desc.len() < 9 || config_desc[0] < 9 || config_desc[1] != 0x02 {
        return Err("malformed configuration descriptor".to_owned());
    }
    let declared_total = u16::from_le_bytes([config_desc[2], config_desc[3]]) as usize;
    let limit = declared_total.min(config_desc.len());
    let mut classes = Vec::new();
    let mut off = 0usize;
    while off + 2 <= limit {
        let blen = config_desc[off] as usize;
        let btype = config_desc[off + 1];
        if blen < 2 || off + blen > limit {
            return Err("truncated descriptor inside configuration bundle".to_owned());
        }
        if btype == USB_DESC_TYPE_INTERFACE {
            if blen < 9 {
                return Err("short interface descriptor".to_owned());
            }
            classes.push(config_desc[off + 5]);
        }
        off += blen;
    }
    Ok(classes)
}

fn check_usb_class_policy_with(
    device_class: u8,
    config_desc: &[u8],
    allow_all: bool,
    explicit_allow: &HashSet<u8>,
) -> Result<(), String> {
    if allow_all {
        return Ok(());
    }
    if device_class != 0
        && is_restricted_usb_class(device_class)
        && !explicit_allow.contains(&device_class)
    {
        return Err(format!(
            "USB device class {device_class:#04x} is blocked by default \
             (set MACRDP_USB_ALLOW_CLASSES={device_class:#04x} or MACRDP_USB_ALLOW_ALL_CLASSES=1 to opt in)"
        ));
    }
    let iface_classes = extract_interface_classes(config_desc)?;
    for cls in iface_classes {
        if is_restricted_usb_class(cls) && !explicit_allow.contains(&cls) {
            return Err(format!(
                "USB interface class {cls:#04x} is blocked by default \
                 (set MACRDP_USB_ALLOW_CLASSES={cls:#04x} or MACRDP_USB_ALLOW_ALL_CLASSES=1 to opt in)"
            ));
        }
    }
    Ok(())
}

fn check_usb_class_policy(device_class: u8, config_desc: &[u8]) -> Result<(), String> {
    let allow_all = std::env::var("MACRDP_USB_ALLOW_ALL_CLASSES")
        .ok()
        .is_some_and(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes"));
    let explicit =
        parse_allowed_usb_classes(std::env::var("MACRDP_USB_ALLOW_CLASSES").ok().as_deref());
    check_usb_class_policy_with(device_class, config_desc, allow_all, &explicit)
}

/// Presenting-side driver for one redirected USB device, called (with a
/// [`UsbHandle`] onto it) when the client announces it. Fetches the device
/// descriptor first (proving the transfer path cross-platform) and dedups on its
/// hardware identity so one physical device gets one controller (see
/// [`PRESENTED_DEVICES`]), then hands the handle to [`imp::present_device`] — which
/// on the entitled macOS build inspects & caches descriptors, enforces the
/// device/interface class policy, creates a UserHCI controller, and answers the
/// kernel's EP0 transfers by driving this same handle.
fn drive_device(handle: UsbHandle) {
    tokio::spawn(async move {
        // Fetch the descriptor BEFORE claiming: the dedup key is the device's stable
        // hardware identity, which only the descriptor carries (the client's instance
        // id varies per announce — see PRESENTED_DEVICES). Bounded with a timeout so
        // a stalling peer cannot leak tasks.
        let desc =
            match tokio::time::timeout(USB_DESCRIPTOR_TIMEOUT, handle.device_descriptor()).await {
                Ok(Ok(d)) => d,
                Ok(Err(e)) => {
                    warn!(error = %e, "USB redirection: device-descriptor fetch failed");
                    return;
                }
                Err(_) => {
                    warn!(
                        timeout = ?USB_DESCRIPTOR_TIMEOUT,
                        "USB redirection: device-descriptor fetch timed out"
                    );
                    return;
                }
            };
        let key = format!(
            "{:04x}:{:04x}:{:04x}",
            desc.vendor_id, desc.product_id, desc.device_release
        );
        match claim_device(&key) {
            ClaimOutcome::Claimed => {}
            ClaimOutcome::Duplicate => {
                info!(
                    identity = %key,
                    instance_id = %handle.device_instance_id(),
                    "USB redirection: device already presented (another announce of the same hardware) — skipping duplicate"
                );
                return;
            }
            ClaimOutcome::CapReached => {
                warn!(
                    identity = %key,
                    instance_id = %handle.device_instance_id(),
                    cap = MAX_USB_CONTROLLERS,
                    "USB redirection: simultaneous controller cap reached — ignoring additional device"
                );
                return;
            }
        }
        info!(
            vid = format_args!("{:#06x}", desc.vendor_id),
            pid = format_args!("{:#06x}", desc.product_id),
            usb_version = format_args!("{:#06x}", desc.usb_version),
            device_class = desc.device_class,
            "USB redirection: device descriptor received (transfer round-trip GO)"
        );
        imp::present_device(handle, desc.device_class).await;
        release_device(&key);
        info!(identity = %key, "USB redirection: presentation ended — dedup slot released");
    });
}

#[cfg(target_os = "macos")]
mod imp {
    use std::collections::{HashMap, HashSet};
    use std::os::raw::{c_int, c_void};

    use ironrdp_server::{UsbHandle, UsbPipe};
    use tracing::{info, warn};

    // ---- USB standard-request constants ----
    const USB_REQ_GET_DESCRIPTOR: u8 = 0x06;
    const USB_DESCRIPTOR_TYPE_DEVICE: u8 = 1;
    const USB_DESCRIPTOR_TYPE_CONFIGURATION: u8 = 2;
    const USB_DESCRIPTOR_TYPE_OTHER_SPEED_CONFIG: u8 = 7;
    const MAX_USB_CONFIGURATIONS: u8 = 8;
    const MAX_CONFIG_DESCRIPTOR_BYTES: usize = 4096;
    const MAX_QUEUED_TRANSFERS: usize = 256;
    const MAX_CONCURRENT_TRANSFERS: usize = 64;
    /// bmRequestType of a standard, device-recipient, device-to-host request —
    /// the exact shape of a standard `GET_DESCRIPTOR`. Class/vendor or
    /// interface/endpoint-directed INs (Get Max LUN `0xa1`, HID report-descriptor
    /// reads `0x81`) don't match and go through the generic control-IN forward.
    const USB_BMREQ_STANDARD_DEVICE_IN: u8 = 0x80;
    const STATUS_OK: i32 = 0;
    const STATUS_STALL: i32 = 1;

    /// ObjC -> Rust: the kernel wants an EP0 control-IN data stage serviced.
    /// Non-blocking — copies `setup8` and pushes it to the device driver loop.
    type ControlInFn = extern "C" fn(ctx: *mut c_void, token: u64, setup8: *const u8, max_len: u32);

    /// ObjC -> Rust: the kernel wants an EP0 control-**OUT** (host->device) request
    /// forwarded to the real device — e.g. a mass-storage reset / Clear-Feature.
    /// `setup8` is the 8-byte SETUP; `out_data`/`out_len` is any payload (empty for
    /// the no-data requests, the common case). Non-blocking.
    type ControlOutFn = extern "C" fn(
        ctx: *mut c_void,
        token: u64,
        setup8: *const u8,
        out_data: *const u8,
        out_len: u32,
    );

    /// ObjC -> Rust: the kernel wants a bulk/interrupt transfer on `endpoint_address`
    /// serviced. `is_in` != 0 is a device->host read of `out_len` bytes; else it's a
    /// host->device write of the `out_len` bytes at `out_data`. Non-blocking.
    type BulkFn = extern "C" fn(
        ctx: *mut c_void,
        token: u64,
        endpoint_address: u32,
        is_in: c_int,
        out_data: *const u8,
        out_len: u32,
    );

    unsafe extern "C" {
        fn macrdp_usb_spike_run() -> c_int;
        fn macrdp_usb_controller_create(
            control_cb: ControlInFn,
            control_out_cb: ControlOutFn,
            bulk_cb: BulkFn,
            ctx: *mut c_void,
            err: *mut c_int,
        ) -> *mut c_void;
        fn macrdp_usb_controller_destroy(handle: *mut c_void);
        // Completes a previously-raised control-IN OR bulk transfer. `bytes`/`len`
        // are the IN data to copy into the transfer buffer; for an OUT transfer pass
        // `bytes = NULL` and `len` = bytes accepted (reported as the transfer length).
        fn macrdp_usb_complete_transfer(
            handle: *mut c_void,
            token: u64,
            bytes: *const u8,
            len: u32,
            status: i32,
        );
    }

    /// Run the Phase-2 spike: instantiate `IOUSBHostControllerInterface` and
    /// drive the UserHCI command/doorbell protocol to enumerate a hardcoded
    /// synthetic USB device (through the async completion path). Returns a
    /// process exit code — 0 = controller created + enumeration loop ran (check
    /// `ioreg -p IOUSB` for the device and the `[usb2]` logs), non-zero = init
    /// failed. Must run inside the signed+provisioned app bundle or the managed
    /// entitlement isn't honored.
    pub fn run_spike() -> i32 {
        unsafe { macrdp_usb_spike_run() as i32 }
    }

    /// A transfer the kernel raised, to service via the client and complete by
    /// `token`. EP0 control-IN reads a descriptor; bulk moves data on an endpoint.
    enum TransferReq {
        ControlIn {
            token: u64,
            setup: [u8; 8],
            max_len: u32,
        },
        ControlOut {
            token: u64,
            setup: [u8; 8],
            data: Vec<u8>,
        },
        Bulk {
            token: u64,
            endpoint_address: u8,
            is_in: bool,
            /// IN: bytes to read. OUT: `data.len()` (the write length).
            length: u32,
            /// OUT payload (empty for IN).
            data: Vec<u8>,
        },
    }

    /// The ctx handed to the C callbacks: a bounded channel into the driver
    /// loop plus an atomic controller pointer so a `try_send` overflow can
    /// immediately complete the kernel transfer with `STATUS_STALL` instead of
    /// leaking `token` in `usb_spike.m`'s `tokenMap`/`prefetchReads`.
    struct CallbackCtx {
        tx: tokio::sync::mpsc::Sender<TransferReq>,
        controller: std::sync::Arc<std::sync::atomic::AtomicPtr<c_void>>,
    }

    /// Immediately stall a transfer dropped due to channel backpressure so the
    /// Obj-C `tokenMap`/`prefetchReads` tables do not leak the kernel token.
    ///
    /// SAFETY invariant (paired with `usb_spike.m`): every C callback runs
    /// synchronously on `MacrdpUsbController.interfaceQueue` (serial), and
    /// `macrdp_usb_controller_destroy` runs `dispatch_sync(interfaceQueue, ...)`
    /// inside `[c stop]` before releasing the controller or allowing
    /// `ControllerHandle::drop` to free `CallbackCtx`. Therefore a non-null
    /// `raw` loaded here remains valid for the duration of this call.
    fn stall_dropped_transfer(ctx: &CallbackCtx, token: u64) {
        let raw = ctx.controller.load(std::sync::atomic::Ordering::Acquire);
        if !raw.is_null() {
            unsafe {
                macrdp_usb_complete_transfer(raw, token, std::ptr::null(), 0, STATUS_STALL);
            }
        }
    }

    extern "C" fn control_in_cb(ctx: *mut c_void, token: u64, setup8: *const u8, max_len: u32) {
        // SAFETY: `ctx` is the leaked CallbackCtx from present_device; `setup8`
        // points at 8 readable bytes (the ObjC side's stack SETUP packet).
        let ctx = unsafe { &*(ctx as *const CallbackCtx) };
        let mut setup = [0u8; 8];
        unsafe { std::ptr::copy_nonoverlapping(setup8, setup.as_mut_ptr(), 8) };
        if ctx
            .tx
            .try_send(TransferReq::ControlIn {
                token,
                setup,
                max_len,
            })
            .is_err()
        {
            stall_dropped_transfer(ctx, token);
        }
    }

    extern "C" fn control_out_cb(
        ctx: *mut c_void,
        token: u64,
        setup8: *const u8,
        out_data: *const u8,
        out_len: u32,
    ) {
        // SAFETY: `ctx` is the leaked CallbackCtx; `setup8` points at 8 readable
        // bytes; for a payload request `out_data` points at `out_len` readable bytes.
        let ctx = unsafe { &*(ctx as *const CallbackCtx) };
        let mut setup = [0u8; 8];
        unsafe { std::ptr::copy_nonoverlapping(setup8, setup.as_mut_ptr(), 8) };
        let data = if !out_data.is_null() && out_len > 0 {
            unsafe { std::slice::from_raw_parts(out_data, out_len as usize).to_vec() }
        } else {
            Vec::new()
        };
        if ctx
            .tx
            .try_send(TransferReq::ControlOut { token, setup, data })
            .is_err()
        {
            stall_dropped_transfer(ctx, token);
        }
    }

    extern "C" fn bulk_cb(
        ctx: *mut c_void,
        token: u64,
        endpoint_address: u32,
        is_in: c_int,
        out_data: *const u8,
        out_len: u32,
    ) {
        // SAFETY: `ctx` is the leaked CallbackCtx; for an OUT transfer `out_data`
        // points at `out_len` readable bytes (the ObjC side's transfer buffer).
        let ctx = unsafe { &*(ctx as *const CallbackCtx) };
        let is_in = is_in != 0;
        let data = if !is_in && !out_data.is_null() && out_len > 0 {
            unsafe { std::slice::from_raw_parts(out_data, out_len as usize).to_vec() }
        } else {
            Vec::new()
        };
        if ctx
            .tx
            .try_send(TransferReq::Bulk {
                token,
                endpoint_address: endpoint_address as u8,
                is_in,
                length: out_len,
                data,
            })
            .is_err()
        {
            stall_dropped_transfer(ctx, token);
        }
    }

    /// Owns the opaque UserHCI controller handle; `destroy` on drop. Only the
    /// thread-safe C functions (which `dispatch_async` onto the controller's
    /// serial queue) are called through it, so it is safe to move AND share across
    /// tokio threads: concurrent `complete_*` calls just enqueue blocks on the one
    /// serial queue (Send for the move into tasks, Sync for `Arc` sharing between
    /// them; `destroy` needs `&mut`/drop, so it can't race the shared calls).
    struct ControllerHandle {
        raw: *mut c_void,
        ctx: *mut CallbackCtx,
        cb_controller: std::sync::Arc<std::sync::atomic::AtomicPtr<c_void>>,
    }
    unsafe impl Send for ControllerHandle {}
    unsafe impl Sync for ControllerHandle {}
    impl ControllerHandle {
        /// Complete an IN transfer (control-IN or bulk-IN): `bytes` are clamped
        /// to `max_len` before crossing FFI so an oversized client URB cannot
        /// trigger redundant multi-MB copies or u32 truncation.
        fn complete_in(&self, token: u64, bytes: &[u8], max_len: u32, status: i32) {
            let clamped = &bytes[..bytes.len().min(max_len as usize)];
            let len = u32::try_from(clamped.len()).unwrap_or(u32::MAX);
            unsafe { macrdp_usb_complete_transfer(self.raw, token, clamped.as_ptr(), len, status) };
        }

        /// Complete an OUT transfer: no data to copy back; `moved` is the number of
        /// bytes the device accepted (reported as the transfer length).
        fn complete_out(&self, token: u64, moved: u32, status: i32) {
            unsafe {
                macrdp_usb_complete_transfer(self.raw, token, std::ptr::null(), moved, status)
            };
        }
    }
    impl Drop for ControllerHandle {
        fn drop(&mut self) {
            self.cb_controller
                .store(std::ptr::null_mut(), std::sync::atomic::Ordering::Release);
            let raw = self.raw;
            let ctx = self.ctx;
            self.raw = std::ptr::null_mut();
            self.ctx = std::ptr::null_mut();
            if raw.is_null() {
                if !ctx.is_null() {
                    unsafe { drop(Box::from_raw(ctx)) };
                }
                return;
            }
            // Offload `macrdp_usb_controller_destroy` (`dispatch_sync` + `[iface destroy]`)
            // when dropped on a Tokio async worker so we never stall the reactor.
            // `[c stop]` synchronously drains `interfaceQueue` and nulls `cbCtx`
            // before `macrdp_usb_controller_destroy` returns, making it safe to
            // reclaim `CallbackCtx` immediately afterward.
            if let Ok(rt) = tokio::runtime::Handle::try_current() {
                let raw_addr = raw as usize;
                let ctx_addr = ctx as usize;
                rt.spawn_blocking(move || unsafe {
                    macrdp_usb_controller_destroy(raw_addr as *mut c_void);
                    if ctx_addr != 0 {
                        drop(Box::from_raw(ctx_addr as *mut CallbackCtx));
                    }
                });
            } else {
                unsafe {
                    macrdp_usb_controller_destroy(raw);
                    if !ctx.is_null() {
                        drop(Box::from_raw(ctx));
                    }
                }
            }
        }
    }

    /// Present the client's device locally: first fetch + validate raw Device
    /// and Configuration descriptors against the USB class security policy
    /// (BEFORE creating any kernel UserHCI controller), then create the
    /// controller and service bounded transfers while serving cached validated
    /// descriptors for EP0 enumeration so a client cannot swap descriptors.
    pub async fn present_device(handle: UsbHandle, device_class: u8) {
        // Fetch raw Device Descriptor + full Configuration Descriptor + pipes
        // BEFORE instantiating `IOUSBHostControllerInterface` so blocked classes
        // or stalling peers never touch the macOS kernel USB stack.
        let cached_dev_desc = match tokio::time::timeout(
            super::USB_DESCRIPTOR_TIMEOUT,
            handle.get_descriptor(USB_DESCRIPTOR_TYPE_DEVICE, 0, 0, 18),
        )
        .await
        {
            Ok(Ok(bytes)) if bytes.len() >= 18 => bytes,
            Ok(Ok(bytes)) => {
                warn!(
                    len = bytes.len(),
                    "USB redirection: short raw device descriptor — refusing to present"
                );
                return;
            }
            Ok(Err(e)) => {
                warn!(error = %e, "USB redirection: raw device-descriptor fetch failed — refusing to present");
                return;
            }
            Err(_) => {
                warn!(
                    "USB redirection: raw device-descriptor fetch timed out — refusing to present"
                );
                return;
            }
        };

        let num_configs = cached_dev_desc[17];
        if !(1..=MAX_USB_CONFIGURATIONS).contains(&num_configs) {
            warn!(
                num_configs,
                "USB redirection: invalid bNumConfigurations (expected 1..={MAX_USB_CONFIGURATIONS}) — refusing to present"
            );
            return;
        }

        // Fetch and validate EVERY configuration descriptor advertised by
        // `bNumConfigurations` BEFORE instantiating UserHCI so a hostile client
        // cannot hide a blocked HID/CDC interface in Configuration 1+.
        let mut cached_cfgs: Vec<Vec<u8>> = Vec::with_capacity(usize::from(num_configs));
        for cfg_idx in 0..num_configs {
            let cfg_desc = match fetch_client_config_descriptor(&handle, cfg_idx).await {
                Ok(bytes) => bytes,
                Err(e) => {
                    warn!(cfg_idx, error = %e, "USB redirection: configuration descriptor fetch failed — refusing to present");
                    return;
                }
            };
            if let Err(reason) = super::check_usb_class_policy(device_class, &cfg_desc) {
                warn!(cfg_idx, reason = %reason, "USB redirection: blocked device by USB class policy");
                return;
            }
            if let Err(reason) = super::check_usb_class_policy(cached_dev_desc[4], &cfg_desc) {
                warn!(cfg_idx, reason = %reason, "USB redirection: blocked device by raw descriptor class policy");
                return;
            }
            cached_cfgs.push(cfg_desc);
        }

        // Active endpoint redirection currently binds Configuration 0 (matching
        // `usb_spike.m`'s local `SET_CONFIGURATION` ACK), while all advertised
        // configurations are validated and cached above for safe EP0 enumeration.
        let pipes_res = select_client_config(&handle, &cached_cfgs[0]).await;

        let (tx, mut rx) = tokio::sync::mpsc::channel::<TransferReq>(MAX_QUEUED_TRANSFERS);
        let cb_controller =
            std::sync::Arc::new(std::sync::atomic::AtomicPtr::new(std::ptr::null_mut()));
        let ctx = Box::into_raw(Box::new(CallbackCtx {
            tx,
            controller: std::sync::Arc::clone(&cb_controller),
        }));
        let mut err: c_int = 0;
        let raw = unsafe {
            macrdp_usb_controller_create(
                control_in_cb,
                control_out_cb,
                bulk_cb,
                ctx as *mut c_void,
                &mut err,
            )
        };
        if raw.is_null() {
            unsafe { drop(Box::from_raw(ctx)) };
            warn!(err, "USB redirection: UserHCI controller unavailable (needs the entitled build) — not presenting");
            return;
        }
        cb_controller.store(raw, std::sync::atomic::Ordering::Release);
        let controller = std::sync::Arc::new(ControllerHandle {
            raw,
            ctx,
            cb_controller,
        });
        info!("USB redirection: UserHCI controller created — presenting the client's device (watch `ioreg -p IOUSB`)");

        let mut pipe_map: HashMap<u8, u32> = HashMap::new();
        let mut interrupt_eps: HashSet<u8> = HashSet::new();
        match pipes_res {
            Ok(pipes) => {
                for p in &pipes {
                    info!(
                        endpoint = format_args!("{:#04x}", p.endpoint_address),
                        pipe_handle = p.pipe_handle,
                        bulk = p.is_bulk,
                        "USB redirection: endpoint pipe opened"
                    );
                    pipe_map.insert(p.endpoint_address, p.pipe_handle);
                    if !p.is_bulk {
                        interrupt_eps.insert(p.endpoint_address);
                    }
                }
                info!(
                    count = pipes.len(),
                    "USB redirection: SelectConfiguration succeeded — pipes ready for bulk"
                );
            }
            Err(e) => {
                warn!(error = %e, "USB redirection: SelectConfiguration failed (bulk transfers unavailable)")
            }
        }

        let cached_dev_desc = std::sync::Arc::new(cached_dev_desc);
        let cached_cfgs = std::sync::Arc::new(cached_cfgs);
        let in_flight = std::sync::Arc::new(tokio::sync::Semaphore::new(MAX_CONCURRENT_TRANSFERS));

        loop {
            let req = tokio::select! {
                maybe = rx.recv() => match maybe {
                    Some(req) => req,
                    None => break,
                },
                () = handle.closed() => {
                    info!("USB redirection: device channel closed (disconnect) — destroying UserHCI controller");
                    break;
                }
            };
            let Ok(permit) = std::sync::Arc::clone(&in_flight).try_acquire_owned() else {
                warn!("USB redirection: max concurrent transfer cap reached — stalling transfer");
                match req {
                    TransferReq::ControlIn { token, .. } => {
                        controller.complete_in(token, &[], 0, STATUS_STALL);
                    }
                    TransferReq::ControlOut { token, .. } => {
                        controller.complete_out(token, 0, STATUS_STALL);
                    }
                    TransferReq::Bulk { token, is_in, .. } => {
                        if is_in {
                            controller.complete_in(token, &[], 0, STATUS_STALL);
                        } else {
                            controller.complete_out(token, 0, STATUS_STALL);
                        }
                    }
                }
                continue;
            };
            match req {
                TransferReq::ControlIn {
                    token,
                    setup,
                    max_len,
                } => {
                    let handle = handle.clone();
                    let controller = std::sync::Arc::clone(&controller);
                    let cached_dev_desc = std::sync::Arc::clone(&cached_dev_desc);
                    let cached_cfgs = std::sync::Arc::clone(&cached_cfgs);
                    tokio::spawn(async move {
                        let _permit = permit;
                        // Serve our pre-validated Device and Configuration
                        // descriptors strictly from cache, and stall any
                        // out-of-range Configuration or OTHER_SPEED_CONFIGURATION
                        // request so a hostile client cannot swap or smuggle
                        // unvalidated interface classes after policy inspection.
                        if setup[0] == USB_BMREQ_STANDARD_DEVICE_IN
                            && setup[1] == USB_REQ_GET_DESCRIPTOR
                        {
                            let desc_type = setup[3];
                            let desc_idx = setup[2];
                            if desc_type == USB_DESCRIPTOR_TYPE_DEVICE {
                                if desc_idx == 0 {
                                    controller.complete_in(
                                        token,
                                        &cached_dev_desc,
                                        max_len,
                                        STATUS_OK,
                                    );
                                } else {
                                    controller.complete_in(token, &[], 0, STATUS_STALL);
                                }
                                return;
                            }
                            if desc_type == USB_DESCRIPTOR_TYPE_CONFIGURATION {
                                if let Some(cfg) = cached_cfgs.get(usize::from(desc_idx)) {
                                    controller.complete_in(token, cfg, max_len, STATUS_OK);
                                } else {
                                    controller.complete_in(token, &[], 0, STATUS_STALL);
                                }
                                return;
                            }
                            if desc_type == USB_DESCRIPTOR_TYPE_OTHER_SPEED_CONFIG {
                                controller.complete_in(token, &[], 0, STATUS_STALL);
                                return;
                            }
                        }
                        let result = if setup[0] == USB_BMREQ_STANDARD_DEVICE_IN
                            && setup[1] == USB_REQ_GET_DESCRIPTOR
                        {
                            let lang_id = u16::from_le_bytes([setup[4], setup[5]]);
                            handle
                                .get_descriptor(setup[3], setup[2], lang_id, max_len)
                                .await
                        } else {
                            handle.control_transfer_in(setup, max_len).await
                        };
                        match result {
                            Ok(bytes) => controller.complete_in(token, &bytes, max_len, STATUS_OK),
                            Err(e) => {
                                warn!(
                                    error = %e,
                                    token,
                                    bmreq = format_args!("{:#04x}", setup[0]),
                                    breq = format_args!("{:#04x}", setup[1]),
                                    wvalue = format_args!("{:#06x}", u16::from_le_bytes([setup[2], setup[3]])),
                                    windex = format_args!("{:#06x}", u16::from_le_bytes([setup[4], setup[5]])),
                                    "USB redirection: control-IN forward failed — stalling"
                                );
                                controller.complete_in(token, &[], 0, STATUS_STALL);
                            }
                        }
                    });
                }
                TransferReq::ControlOut { token, setup, data } => {
                    let handle = handle.clone();
                    let controller = std::sync::Arc::clone(&controller);
                    tokio::spawn(async move {
                        let _permit = permit;
                        match handle.control_transfer_out(setup, data).await {
                            Ok(()) => controller.complete_out(token, 0, STATUS_OK),
                            Err(e) => {
                                warn!(
                                    error = %e,
                                    token,
                                    bmreq = format_args!("{:#04x}", setup[0]),
                                    breq = format_args!("{:#04x}", setup[1]),
                                    wvalue = format_args!("{:#06x}", u16::from_le_bytes([setup[2], setup[3]])),
                                    windex = format_args!("{:#06x}", u16::from_le_bytes([setup[4], setup[5]])),
                                    "USB redirection: control-OUT forward failed — stalling"
                                );
                                controller.complete_out(token, 0, STATUS_STALL);
                            }
                        }
                    });
                }
                TransferReq::Bulk {
                    token,
                    endpoint_address,
                    is_in,
                    length,
                    data,
                } => {
                    let Some(&pipe) = pipe_map.get(&endpoint_address) else {
                        warn!(
                            endpoint = format_args!("{:#04x}", endpoint_address),
                            "USB redirection: bulk transfer on an unmapped endpoint — stalling"
                        );
                        controller.complete_out(token, 0, STATUS_STALL);
                        continue;
                    };
                    let is_interrupt = interrupt_eps.contains(&endpoint_address);
                    let handle = handle.clone();
                    let controller = std::sync::Arc::clone(&controller);
                    tokio::spawn(async move {
                        let _permit = permit;
                        if is_in {
                            match handle.bulk_transfer_in(pipe, length).await {
                                Ok(bytes) => {
                                    controller.complete_in(token, &bytes, length, STATUS_OK)
                                }
                                Err(e) => {
                                    let fatal = e.to_string().contains("channel closed");
                                    if is_interrupt && !fatal {
                                        info!(error = %e, endpoint = format_args!("{:#04x}", endpoint_address), "USB redirection: interrupt-IN transient failure — completing as an empty poll to keep the pipe alive");
                                        controller.complete_in(token, &[], 0, STATUS_OK);
                                    } else {
                                        warn!(error = %e, endpoint = format_args!("{:#04x}", endpoint_address), requested = length, "USB redirection: bulk IN failed — stalling");
                                        controller.complete_in(token, &[], 0, STATUS_STALL);
                                    }
                                }
                            }
                        } else {
                            let n = data.len() as u32;
                            match handle.bulk_transfer_out(pipe, data).await {
                                Ok(_) => controller.complete_out(token, n, STATUS_OK),
                                Err(e) => {
                                    warn!(error = %e, endpoint = format_args!("{:#04x}", endpoint_address), "USB redirection: bulk OUT failed — stalling");
                                    controller.complete_out(token, 0, STATUS_STALL);
                                }
                            }
                        }
                    });
                }
            }
        }
        drop(controller);
    }

    /// Fetch a single full configuration descriptor by index (both steps bounded
    /// by `USB_DESCRIPTOR_TIMEOUT` and capped at `MAX_CONFIG_DESCRIPTOR_BYTES`).
    async fn fetch_client_config_descriptor(
        handle: &UsbHandle,
        cfg_idx: u8,
    ) -> anyhow::Result<Vec<u8>> {
        info!(
            cfg_idx,
            "USB redirection: fetching configuration-descriptor header"
        );
        let hdr = tokio::time::timeout(
            super::USB_DESCRIPTOR_TIMEOUT,
            handle.get_descriptor(USB_DESCRIPTOR_TYPE_CONFIGURATION, cfg_idx, 0, 9),
        )
        .await
        .map_err(|_| anyhow::anyhow!("configuration-descriptor header fetch timed out"))??;
        if hdr.len() < 4 {
            anyhow::bail!(
                "short configuration-descriptor header ({} bytes)",
                hdr.len()
            );
        }
        let total_len = usize::from(u16::from_le_bytes([hdr[2], hdr[3]]));
        if !(9..=MAX_CONFIG_DESCRIPTOR_BYTES).contains(&total_len) {
            anyhow::bail!(
                "configuration descriptor total_len {total_len} out of bounds (9..={MAX_CONFIG_DESCRIPTOR_BYTES})"
            );
        }
        info!(
            cfg_idx,
            total_len, "USB redirection: fetching full configuration descriptor"
        );
        let full = tokio::time::timeout(
            super::USB_DESCRIPTOR_TIMEOUT,
            handle.get_descriptor(
                USB_DESCRIPTOR_TYPE_CONFIGURATION,
                cfg_idx,
                0,
                total_len as u32,
            ),
        )
        .await
        .map_err(|_| anyhow::anyhow!("full configuration-descriptor fetch timed out"))??;
        if full.len() < total_len || full.len() > MAX_CONFIG_DESCRIPTOR_BYTES {
            anyhow::bail!(
                "configuration descriptor length {} mismatches header wTotalLength {total_len} (max {MAX_CONFIG_DESCRIPTOR_BYTES})",
                full.len()
            );
        }
        let full_total_len = usize::from(u16::from_le_bytes([full[2], full[3]]));
        if full_total_len != total_len {
            anyhow::bail!(
                "configuration descriptor wTotalLength changed between header ({total_len}) and full fetch ({full_total_len})"
            );
        }
        Ok(full)
    }

    async fn select_client_config(
        handle: &UsbHandle,
        cfg_desc: &[u8],
    ) -> anyhow::Result<Vec<UsbPipe>> {
        info!(
            bytes = cfg_desc.len(),
            "USB redirection: sending SelectConfiguration"
        );
        match tokio::time::timeout(
            std::time::Duration::from_secs(5),
            handle.select_configuration(cfg_desc),
        )
        .await
        {
            Ok(result) => result,
            Err(_) => Err(anyhow::anyhow!(
                "SelectConfiguration timed out — client did not complete it (interface claimable?)"
            )),
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod imp {
    use ironrdp_server::UsbHandle;

    pub fn run_spike() -> i32 {
        eprintln!("--usb-spike is macOS-only");
        1
    }

    pub async fn present_device(_handle: UsbHandle, _device_class: u8) {
        // USB presenting is macOS-only (IOUSBHost UserHCI); no-op elsewhere.
    }
}

pub use imp::run_spike;

#[cfg(test)]
mod tests {
    use super::{claim_device, release_device, ClaimOutcome};

    // The dedup registry is a process-wide static shared across tests, so each
    // test uses its own unique hardware-identity keys to stay ordering-independent.

    #[test]
    fn claims_once_then_releases() {
        let id = "2174:2100:0100-claims-once";
        assert_eq!(claim_device(id), ClaimOutcome::Claimed, "first claim wins");
        assert_eq!(
            claim_device(id),
            ClaimOutcome::Duplicate,
            "second announce of the same hardware is skipped"
        );
        release_device(id);
        assert_eq!(
            claim_device(id),
            ClaimOutcome::Claimed,
            "claimable again after its controller released (genuine reset re-add)"
        );
        release_device(id);
    }

    #[test]
    fn distinct_devices_are_independent() {
        let a = "2174:2100:0100-distinct-a";
        let b = "0781:5583:0010-distinct-b";
        assert_eq!(claim_device(a), ClaimOutcome::Claimed);
        assert_eq!(
            claim_device(b),
            ClaimOutcome::Claimed,
            "a different device presents independently"
        );
        release_device(a);
        release_device(b);
    }

    #[test]
    fn usb_class_policy_blocks_hid_cdc_hub_and_vendor_by_default() {
        use super::{check_usb_class_policy_with, parse_allowed_usb_classes};
        let mk_cfg = |iface_class: u8| -> Vec<u8> {
            vec![
                0x09,
                0x02,
                0x12,
                0x00,
                0x01,
                0x01,
                0x00,
                0x80,
                0x32,
                0x09,
                0x04,
                0x00,
                0x00,
                0x00,
                iface_class,
                0x00,
                0x00,
                0x00,
            ]
        };
        let empty = parse_allowed_usb_classes(None);
        // Mass storage (0x08) and SmartCard (0x0B) allowed by default.
        assert!(check_usb_class_policy_with(0x00, &mk_cfg(0x08), false, &empty).is_ok());
        assert!(check_usb_class_policy_with(0x00, &mk_cfg(0x0B), false, &empty).is_ok());
        // HID (0x03), CDC (0x02), Hub (0x09), Vendor (0xFF) blocked by default.
        assert!(check_usb_class_policy_with(0x00, &mk_cfg(0x03), false, &empty).is_err());
        assert!(check_usb_class_policy_with(0x00, &mk_cfg(0x02), false, &empty).is_err());
        assert!(check_usb_class_policy_with(0x09, &mk_cfg(0x09), false, &empty).is_err());
        assert!(check_usb_class_policy_with(0xFF, &mk_cfg(0xFF), false, &empty).is_err());
        // Explicit allowlist and allow_all override work.
        let allow_hid = parse_allowed_usb_classes(Some("0x03"));
        assert!(check_usb_class_policy_with(0x00, &mk_cfg(0x03), false, &allow_hid).is_ok());
        assert!(check_usb_class_policy_with(0xFF, &mk_cfg(0xFF), true, &empty).is_ok());
    }
}
