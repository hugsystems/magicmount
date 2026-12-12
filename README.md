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

## How It Works

1. Add a server in Settings. Magic Mount lists its shares.
2. Pick the shares you want and turn on Auto-Mount for the ones that should connect by themselves.
3. That's it. Magic Mount reconnects them whenever they drop.

Passwords stay in your keychain. If a server rejects a password, Magic Mount stops trying, so your account doesn't get locked.

To set up another Mac, use Export… in Settings. The file holds servers and settings, never passwords.

## Command Line

Homebrew adds the `magicmount` command. The app has to be running.

```sh
magicmount status          # servers, shares and their state
magicmount connect nas     # or: connect --all
magicmount help            # all commands
```

## Build

```sh
swift test
Scripts/build-app.sh
open "build/Magic Mount.app"
```

## License

MIT, see [LICENSE](LICENSE).
