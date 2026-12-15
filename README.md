<p align="center">
  <img src="Resources/AppIcon.png" width="128" alt="">
</p>

<h3 align="center">Magic Mount</h3>

<p align="center">
  Keeps your SMB shares connected, even after sleep or a network change.
</p>

## Install

```sh
brew tap hugsystems/magicmount https://github.com/hugsystems/magicmount
brew trust --cask hugsystems/magicmount/magicmount
brew install --cask magicmount
```

Or download the latest version from [Releases](https://github.com/hugsystems/magicmount/releases/latest). Magic Mount updates itself.

Requires macOS 14 or later.

## How It Works

1. Add a server in Settings. Magic Mount lists its shares.
2. Select the shares you want and enable Auto-Mount.
3. Magic Mount reconnects them whenever your Mac wakes up or the network becomes available again.

Connect to the same server with different accounts, use Active Directory with Kerberos, or manage shares you’ve already mounted in Finder.

Passwords stay in your macOS Keychain. If a server rejects a password, Magic Mount stops retrying to prevent account lockouts.

You can export your configuration to another Mac without including passwords.

## Command Line

Homebrew includes the `magicmount` command. The app must be running.

```sh
magicmount status          # Show servers and shares
magicmount connect nas     # Connect to a server
magicmount connect --all   # Connect all servers
magicmount help            # List all commands
```

## Build

```sh
swift test
Scripts/build-app.sh
open "build/Magic Mount.app"
```

## License

MIT, see [LICENSE](LICENSE).
