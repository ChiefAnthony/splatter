cask "splatter" do
  version "0.1.0"
  sha256 "1af8e96340b8918808247d3d634445ed283f429d1d3b44626623b35935122d62"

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
