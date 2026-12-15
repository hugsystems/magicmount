cask "magicmount" do
  version "1.1.0"
  sha256 "1079ef09cfe02915b16b1176a5cb40f6d2365f0fa8800d159e9d6d4c4e819a6a"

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
