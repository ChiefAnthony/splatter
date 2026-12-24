cask "splatter" do
  version "0.1.0"
  sha256 "7030bfbfab9dae4e0ccff609f28b35a520f4fbd2ca02d1bd95e310366644c59f"

  url "https://github.com/ChiefAnthony/splatter/releases/download/v#{version}/Splatter-#{version}-macos-arm64.tar.gz"
  name "Splatter"
  desc "Native macOS launcher written in Blood with Psychoscript plugins and OpenCode AI"
  homepage "https://github.com/ChiefAnthony/splatter"

  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Splatter.app"
  binary "#{appdir}/Splatter.app/Contents/MacOS/splatter"

  caveats <<~EOS
    Splatter is currently ad-hoc signed. If macOS Gatekeeper blocks the first launch, run:
      xattr -dr com.apple.quarantine "#{appdir}/Splatter.app"
    Or install with:
      brew install --cask --no-quarantine ChiefAnthony/splatter/splatter
  EOS

  zap trash: [
    "~/.config/splatter",
    "~/.local/share/splatter",
  ]
end
