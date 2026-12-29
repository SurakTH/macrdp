cask "s-macrdp" do
  version "0.10.9.10"
  sha256 "55f09a573a410f9f391d8010cb2bca8240d6359d08018458e4bbc77bafe15faa"

  url "https://github.com/SurakTH/macrdp/releases/download/v0.10.9.10/s-macrdp-v0.10.9.10-aarch64-apple-darwin.dmg"
  name "S' MacRDP"
  desc "Native RDP server for macOS with experimental H.265 (HEVC) and performance presets"
  homepage "https://github.com/SurakTH/macrdp"

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "S MacRDP.app"
  app "S MacRDP Controller.app"

  uninstall launchctl: "io.github.surakth.macrdp"

  zap trash: [
    "~/Library/Application Support/s-macrdp",
    "~/Library/LaunchAgents/io.github.surakth.macrdp.plist",
    "~/Library/Logs/s-macrdp-audit.log*",
    "~/Library/Logs/s-macrdp.err.log",
    "~/Library/Logs/s-macrdp.log*",
  ]

  caveats <<~EOS
    S' MacRDP community CI builds are ad-hoc signed (not Apple notarized).
    On first launch, if macOS Gatekeeper asks to confirm opening the apps,
    right-click S MacRDP.app and S MacRDP Controller.app in /Applications
    and choose Open (or allow them in System Settings -> Privacy & Security).

    Grant Screen & System Audio Recording and Accessibility permissions to
    S MacRDP.app in System Settings -> Privacy & Security, then restart the
    server from S' MacRDP Controller.

    Side-by-side coexistence: S' MacRDP uses separate app bundles, config
    (~/Library/Application Support/s-macrdp), logs, and Keychain service
    ("s-macrdp") from upstream macrdp. Both default to port 3390; change
    the port in the Controller if you want to run both at the same time.
  EOS
end
