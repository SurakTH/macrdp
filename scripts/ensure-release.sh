#!/bin/bash

# Shared launcher helper. Build only when the release binary is missing or
# older than Rust/native sources or Cargo configuration. This keeps the simple
# `./start.sh` workflow while avoiding a cargo invocation on every launch.
ensure_macrdp_release() {
  local project_dir="$1"
  local binary="$project_dir/target/release/macrdp"
  local rebuild=0
  local reason=""

  if [[ "${MACRDP_SKIP_AUTO_BUILD:-0}" == "1" ]]; then
    if [[ ! -x "$binary" ]]; then
      echo "macrdp: release binary is missing and MACRDP_SKIP_AUTO_BUILD=1" >&2
      return 1
    fi
    return 0
  fi

  if [[ ! -x "$binary" ]]; then
    rebuild=1
    reason="release binary is missing"
  else
    local manifest
    for manifest in \
      "$project_dir/Cargo.toml" \
      "$project_dir/Cargo.lock" \
      "$project_dir/VERSION" \
      "$project_dir/build.rs" \
      "$project_dir/rust-toolchain.toml"; do
      if [[ -e "$manifest" && "$manifest" -nt "$binary" ]]; then
        rebuild=1
        reason="$(basename "$manifest") changed"
        break
      fi
    done

    if (( ! rebuild )); then
      local source
      while IFS= read -r -d '' source; do
        if [[ "$source" -nt "$binary" ]]; then
          rebuild=1
          reason="source code changed"
          break
        fi
      done < <(
        find "$project_dir/src" "$project_dir/vendor" \
          -type f \( -name '*.rs' -o -name '*.m' -o -name '*.c' -o -name '*.h' -o -name 'Cargo.toml' -o -name 'Cargo.lock' \) \
          -print0
      )
    fi
  fi

  if (( rebuild )); then
    if ! command -v cargo >/dev/null 2>&1; then
      echo "macrdp: Rust/Cargo is required to rebuild ($reason)" >&2
      return 1
    fi
    echo "macrdp: $reason; building optimized release..."
    if ! (cd "$project_dir" && cargo build --release); then
      echo "macrdp: release build failed; refusing to start an outdated binary" >&2
      return 1
    fi
    if command -v codesign >/dev/null 2>&1; then
      # Apply a consistent ad-hoc signature for this build. Full TCC grant
      # persistence across rebuilds requires a persistent signing certificate
      # (Developer ID or local "macrdp-dev" via packaging/make-app.sh).
      if ! codesign -s - --force "$binary"; then
        echo "macrdp: release code signing failed" >&2
        return 1
      fi
    fi
  fi

  if [[ ! -x "$binary" ]]; then
    echo "macrdp: build completed but $binary was not created" >&2
    return 1
  fi
}

# Resolve default --bind argument for preset launchers unless the caller already
# supplied --bind / --bind=.... Defaults to loopback (127.0.0.1:3390) to match
# macrdp's secure-by-default CLI; pass `--bind 0.0.0.0:3390` or set
# `MACRDP_BIND=0.0.0.0:3390` to listen on the LAN.
resolve_macrdp_bind_args() {
  MACRDP_BIND_ARGS=()
  local has_bind=0
  local has_allow_ip=0
  local resolved_bind="${MACRDP_BIND:-127.0.0.1:3390}"
  local arg
  local prev=""
  for arg in "$@"; do
    if [[ "$prev" == "--bind" ]]; then
      resolved_bind="$arg"
      prev=""
      continue
    fi
    case "$arg" in
      --bind)
        has_bind=1
        prev="--bind"
        ;;
      --bind=*)
        has_bind=1
        resolved_bind="${arg#--bind=}"
        ;;
      --allow-ip|--allow-ip=*)
        has_allow_ip=1
        ;;
    esac
  done
  if (( ! has_bind )); then
    MACRDP_BIND_ARGS=(--bind "$resolved_bind")
  fi
  if [[ "$resolved_bind" == 0.0.0.0:* || "$resolved_bind" == "[::]:"* || "$resolved_bind" == ":::"* ]] && (( ! has_allow_ip )); then
    echo "macrdp: binding to all interfaces ($resolved_bind) without --allow-ip; restrict to LAN/VPN or pass --allow-ip" >&2
  fi
}
