// Bake an rpath to the Xcode Swift runtime into the final binary.
//
// The `screencapturekit` crate's own build.rs emits the same rpath flags,
// but `cargo:rustc-link-arg` is scoped to the emitting package only — so a
// lib crate's flags never reach a downstream binary's link command. We have
// to re-emit them here, where the package being linked IS the binary.
//
// Symptom if you drop this: `dyld: Library not loaded: @rpath/libswift_Concurrency.dylib`.

use std::path::Path;
use std::process::Command;

fn emit_app_version() {
    println!("cargo:rerun-if-changed=VERSION");
    println!("cargo:rerun-if-env-changed=MACRDP_VERSION");

    if Path::new(".git/HEAD").exists() {
        println!("cargo:rerun-if-changed=.git/HEAD");
        if let Ok(head) = std::fs::read_to_string(".git/HEAD") {
            if let Some(ref_path) = head.trim().strip_prefix("ref: ") {
                let full_ref = Path::new(".git").join(ref_path);
                if full_ref.exists() {
                    println!("cargo:rerun-if-changed={}", full_ref.display());
                }
            }
        }
        if Path::new(".git/packed-refs").exists() {
            println!("cargo:rerun-if-changed=.git/packed-refs");
        }
    }

    let base = std::fs::read_to_string("VERSION")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("CARGO_PKG_VERSION").ok())
        .unwrap_or_else(|| "0.0.0".to_string());

    let from_env = std::env::var("MACRDP_VERSION")
        .ok()
        .map(|v| v.trim().strip_prefix('v').unwrap_or(v.trim()).to_string())
        .filter(|raw| {
            !raw.is_empty()
                && raw.chars().next().is_some_and(|c| c.is_ascii_digit())
                && raw.contains('.')
                && raw
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
        });

    let display_version = if let Some(v) = from_env {
        v
    } else {
        let exact_tag = Command::new("git")
            .args(["describe", "--tags", "--exact-match", "HEAD"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string());

        if exact_tag.as_deref() == Some(base.as_str())
            || exact_tag.as_deref() == Some(format!("v{base}").as_str())
        {
            base
        } else {
            let sha = Command::new("git")
                .args(["rev-parse", "--short=7", "HEAD"])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty());
            match sha {
                Some(sha) => format!("{base}+{sha}"),
                None => base,
            }
        }
    };

    println!("cargo:rustc-env=MACRDP_APP_VERSION={display_version}");
}

fn main() {
    emit_app_version();
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    // Compile the USB-redirection Obj-C shim (Phase-1b UserHCI spike) and link
    // the public IOUSBHost framework. macOS-only; the module's non-macOS stub
    // never references the extern, so Linux CI builds without any of this.
    println!("cargo:rerun-if-changed=src/usb_redirect/usb_spike.m");
    cc::Build::new()
        .file("src/usb_redirect/usb_spike.m")
        .flag("-fobjc-arc")
        .compile("macrdp_usb_spike");
    println!("cargo:rustc-link-lib=framework=IOUSBHost");
    println!("cargo:rustc-link-lib=framework=Foundation");

    println!("cargo:rerun-if-changed=src/audio_tap.m");
    cc::Build::new()
        .file("src/audio_tap.m")
        .flag("-fobjc-arc")
        .compile("macrdp_audio_tap");
    println!("cargo:rustc-link-lib=framework=CoreAudio");
    println!("cargo:rustc-link-lib=framework=Security");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");

    // /usr/lib/swift holds most of Swift's stdlib on modern macOS — cheap to
    // include even though libswift_Concurrency.dylib lives only in the Xcode
    // toolchain on this version of macOS.
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");

    let xcode_dev_dir = match Command::new("xcode-select").arg("-p").output() {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout).trim().to_string(),
        _ => {
            println!(
                "cargo:warning=xcode-select -p failed; macrdp may not load at runtime. \
                 Install full Xcode (not just Command Line Tools)."
            );
            return;
        }
    };

    // Both the old swift-5.5 layout and the unversioned `swift/` layout — Xcode
    // versions differ on which exists. Adding both rpaths is harmless if one
    // is absent; the dynamic linker just skips missing entries.
    for slice in ["swift-5.5", "swift"] {
        let path =
            format!("{xcode_dev_dir}/Toolchains/XcodeDefault.xctoolchain/usr/lib/{slice}/macosx");
        println!("cargo:rustc-link-arg=-Wl,-rpath,{path}");
    }
}
