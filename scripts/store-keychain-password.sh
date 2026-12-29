#!/bin/bash
# Password arrives on stdin; argv contains only the account name (and optional server app path).
set -euo pipefail
if [ $# -lt 1 ] || [ $# -gt 2 ] || [ -z "${1:-}" ]; then
    echo "Usage: $0 <account> [server-app-path]" >&2
    exit 2
fi
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TASK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macrdp-keychain.XXXXXX")"
trap 'rm -rf -- "$TASK_DIR"' EXIT
cat > "$TASK_DIR/main.swift" <<'SWIFT'
import Foundation
import Security

guard (2...3).contains(CommandLine.arguments.count), !CommandLine.arguments[1].isEmpty else {
    fputs("Usage: store-keychain-password.sh <account> [server-app-path]\n", stderr)
    exit(2)
}
var data = Data()
let maxBytes = 4096
while data.count <= maxBytes {
    let chunk = FileHandle.standardInput.availableData
    if chunk.isEmpty { break }
    data.append(chunk)
    if data.count > maxBytes {
        fputs("Password exceeds maximum length (\(maxBytes) bytes)\n", stderr)
        exit(2)
    }
}
if data.last == 0x0A {
    data.removeLast()
    if data.last == 0x0D {
        data.removeLast()
    }
}
guard let password = String(data: data, encoding: .utf8), !password.isEmpty else {
    fputs("Password must be non-empty UTF-8 on stdin\n", stderr)
    exit(2)
}
let serverPath = CommandLine.arguments.count == 3 ? CommandLine.arguments[2] : nil
let status = PasswordKeychain.save(
    account: CommandLine.arguments[1],
    password: password,
    serverAppPath: serverPath,
    replaceACL: true,
    includeSelfInACL: false
)
if status != errSecSuccess {
    fputs("Keychain write failed (status \(status))\n", stderr)
    exit(1)
}
SWIFT
swiftc "$PROJECT_DIR/gui/Sources/ControllerCore/PasswordKeychain.swift" "$TASK_DIR/main.swift" \
    -framework Security -o "$TASK_DIR/store-password"
if [ $# -ge 2 ]; then
    "$TASK_DIR/store-password" "$1" "$2"
else
    "$TASK_DIR/store-password" "$1"
fi
