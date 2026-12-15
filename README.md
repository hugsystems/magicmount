<p align="center">
  <img src="Resources/AppIcon.png" width="128" alt="">
</p>

<h3 align="center">Magic Mount</h3>

<p align="center">
  Keeps your SMB shares connected, even after sleep or a network change.
</p>

## Multiple accounts on one server

Add the same address once per user. Each profile has its own share selection and auto-mount settings. macOS can mount the same share twice, for example as `Media` and `Media-1`. Check the account in the menu rather than relying on the suffix. Finder volumes stay external until you adopt them.

Exports with multiple profiles for one address use format 3. Include user names to preserve account distinctions when importing. Passwords are never exported.

For a server with several profiles, use `magicmount disconnect 'nas#anna'` or copy the `server#UUID` shown by `magicmount status`. A bare address works only when it identifies a single profile.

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

Passwords stay in your keychain. Magic Mount pauses automatic sign-in after a password rejection.

For Active Directory, enter the sign-in name your organization accepts, such as `alex@example.com`. If the ticket names another account or realm, Magic Mount shows that name under **Signed in as** and keeps your original sign-in for renewal. An email alias alone may not be a valid sign-in. Use the file server’s full DNS name. In Users, select AD Domain and enter `ad.example.com` for DNS discovery, or Domain Controller for a specific host. Leave the field blank to use the sign-in suffix and macOS discovery. The controller and the confirmed ticket identity stay on this Mac. Exports with AD users require configuration format 2.

**External Shares** lists SMB volumes that Magic Mount does not currently manage, including Finder mounts. macOS does not always report the user. Choose a matching account or take over the mount without a saved account. After restarting the app, a volume that stayed mounted must be confirmed again. Losing the network does not force a disconnect.

To set up another Mac, use Export… in Settings. The file holds servers and settings, never passwords.

## Command Line

Homebrew adds the `magicmount` command. The app has to be running.

```sh
magicmount status          # servers, shares and their state
magicmount connect nas     # or: connect --all
magicmount ticket status alex@example.com
magicmount ticket request alex@example.com
magicmount external list
magicmount external adopt /Volumes/Media --user alex@example.com
magicmount help            # all commands
```

Use `magicmount user add alex@example.com --ad --dc dc.ad.example.com --auto-renew on` with the password on standard input. Use `--domain ad.example.com` instead of `--dc` for discovery in that domain. Omit both for automatic discovery, or reset with `--dc auto`. Use `user edit` to change the settings. A failed connection or timeout returns a nonzero exit status.

## Build

```sh
swift test
Scripts/build-app.sh
open "build/Magic Mount.app"
```

Pull requests and pushes to main run the tests and an ad hoc build. Merging a pull request into `main` tests the merged commit and publishes a signed, notarized release. The first automatic release from 1.0.x is 1.1.0. Subsequent merges increment the patch version. Closing without merging or pushing directly does not publish a release. The cask job verifies the published assets before updating Homebrew. To choose a higher version manually, run Release on `main`.

For an interactive updater test, run `python3 Scripts/test_sparkle.py` after building. Choose Install Update, then Install and Relaunch in Sparkle Test. It uses a temporary app, a local feed and its own signing key.

## License

MIT, see [LICENSE](LICENSE).
