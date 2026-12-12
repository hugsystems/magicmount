cask "magicmount" do
  version "1.0.0"
  sha256 "fbfb6dcd6cab6124896214936a3664e85e2e692a670992309ecf21b7b4e94505"

  url "https://github.com/hugsystems/magicmount/releases/download/v#{version}/MagicMount-#{version}.zip"
  name "Magic Mount"
  desc "Menu bar app that keeps SMB shares connected"
  homepage "https://github.com/hugsystems/magicmount"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  app "Magic Mount.app"
  binary "#{appdir}/Magic Mount.app/Contents/MacOS/MagicMount", target: "magicmount"

  uninstall quit: "systems.hug.magicmount"

  zap trash: [
    "~/Library/Application Support/Magic Mount",
    "~/Library/Caches/systems.hug.magicmount",
    "~/Library/HTTPStorages/systems.hug.magicmount",
    "~/Library/Preferences/systems.hug.magicmount.plist",
  ]
end
