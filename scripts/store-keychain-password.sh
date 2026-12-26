#!/bin/bash
# Password arrives on stdin; argv contains only the account name.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TASK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macrdp-keychain.XXXXXX")"
trap 'rm -rf -- "$TASK_DIR"' EXIT
cat > "$TASK_DIR/main.swift" <<'SWIFT'
import Foundation
import Security
let input = FileHandle.standardInput.readDataToEndOfFile()
guard (2...3).contains(CommandLine.arguments.count),
      let password = String(data: input, encoding: .utf8), !password.isEmpty else {
    exit(2)
}
let serverPath = CommandLine.arguments.count == 3 ? CommandLine.arguments[2] : nil
let status = PasswordKeychain.save(
    account: CommandLine.arguments[1],
    password: password,
    serverAppPath: serverPath,
    replaceACL: true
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
