cask "splatter" do
  version "0.2.0"
  sha256 "008ace0adc891ba961bce315bcdca5f59f4321c29150b6e1bef88df76167020a"

  url "https://github.com/ChiefAnthony/splatter/releases/download/v#{version}/Splatter-#{version}-macos-arm64.tar.gz"
  name "Splatter"
  desc "Native macOS launcher written in Blood with Psychoscript plugins and OpenCode AI"
  homepage "https://github.com/ChiefAnthony/splatter"

  depends_on macos: :sequoia
  depends_on arch: :arm64

  app "Splatter.app"
  binary "#{appdir}/Splatter.app/Contents/MacOS/splatter"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/Splatter.app"],
                   sudo: false
  end

  zap trash: [
    "~/.config/splatter",
    "~/.local/share/splatter",
  ]
end
