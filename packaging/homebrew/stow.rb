# Homebrew cask for Stow — a TEMPLATE. scripts/render-cask.sh fills @VERSION@ and @SHA256@ from a
# GitHub release's DMG (see packaging/homebrew/README.md). Do not hand-edit version or checksum.
cask "stow" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/@REPOSITORY@/releases/download/v#{version}/Stow-#{version}.dmg"
  name "Stow"
  desc "Archive utility to browse, preview, extract and pack 30+ formats"
  homepage "@HOMEPAGE@"

  livecheck do
    url :url
    strategy :github_latest
  end

  # Stow updates itself with Sparkle (#35), so `brew upgrade` leaves it to the app.
  auto_updates true
  depends_on macos: :tahoe

  app "Stow.app"

  # Stow 0.1.16–0.1.19 kept the Tray in a menu-bar helper that ran on after Stow quit (#393).
  # Stow no longer has it (#440), but one an update left running, and its containers, may remain.
  uninstall quit: [
    "app.stow.Stow",
    "app.stow.Stow.TrayAgent",
  ]

  zap trash: [
    "~/Library/Application Scripts/app.stow.Stow",
    "~/Library/Application Scripts/app.stow.Stow.Engine",
    "~/Library/Application Scripts/app.stow.Stow.FinderSync",
    "~/Library/Application Scripts/app.stow.Stow.QuickLook",
    "~/Library/Application Scripts/app.stow.Stow.TrayAgent",
    "~/Library/Containers/app.stow.Stow",
    "~/Library/Containers/app.stow.Stow.Engine",
    "~/Library/Containers/app.stow.Stow.FinderSync",
    "~/Library/Containers/app.stow.Stow.QuickLook",
    "~/Library/Containers/app.stow.Stow.TrayAgent",
    "~/Library/Group Containers/YNQ2233752.app.stow.Stow",
  ]
end
