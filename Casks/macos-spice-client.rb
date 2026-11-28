# Homebrew cask for MacOS Spice Client. On a stable release the workflow updates `version`,
# `sha256` and the fork-release-status marker below. `scripts/check-cask.sh` asserts that the
# url/homepage still point at this repository before a release is published or this file is
# rewritten.
#
#   brew tap TUTARI-LATAM/macos-spice-client https://github.com/TUTARI-LATAM/macos-spice-client
#   brew install --cask macos-spice-client
#
# fork-release-status: pending — no published release yet; version/sha256 are placeholders.
cask "macos-spice-client" do
  version "0.0.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/TUTARI-LATAM/macos-spice-client/releases/download/#{version}/MacOS-Spice-Client-#{version}.dmg"
  name "MacOS Spice Client"
  desc "Native SPICE remote display client for Proxmox VE and QEMU virtual machines"
  homepage "https://github.com/TUTARI-LATAM/macos-spice-client"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :tahoe

  app "MacOS Spice Client.app"

  # The app is ad-hoc signed and not notarized. The download quarantine is deliberately
  # kept, so Gatekeeper still asks before the first launch (System Settings › Privacy &
  # Security › Open Anyway).
  caveats <<~EOS
    #{token} is ad-hoc signed and not notarized by Apple. On first launch macOS blocks it:
    open System Settings › Privacy & Security and click "Open Anyway".
  EOS

  # TODO(fork-identity): these paths follow PRODUCT_BUNDLE_IDENTIFIER, which still is
  # com.pawelwiecaszek.spiceclient in this task. Update them together with the bundle ID
  # (docs/PROXMOX.md §5) so `brew uninstall --zap` keeps removing this app's data.
  zap trash: [
    "~/Library/Application Scripts/com.pawelwiecaszek.spiceclient",
    "~/Library/Containers/com.pawelwiecaszek.spiceclient",
  ]
end
