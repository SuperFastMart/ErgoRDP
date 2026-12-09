# ErgoRDP

A native remote desktop manager for Apple Silicon Macs, for people who keep a
long list of Windows machines and miss the way Remote Desktop Connection
Manager (RDCMan) organises them.

- **One tree for every server.** Groups inside groups, with search.
- **Credentials set on a folder.** Set an account once on a group and every
  server beneath it signs in with it, unless it sets its own.
- **Sessions inside the window.** Click a server and its desktop opens in the
  main window; switch between open sessions from the sidebar.
- **Opens your existing `.rdg` files.** Import the file RDCMan saved and carry
  on. Servers, groups and accounts you add are saved back in the same format.
- **Connect a whole group at once**, with a guard against account lockouts: a
  password that has not worked yet is tried on one server before the rest.
- **Passwords stay in the macOS Keychain.** They are never written to the
  `.rdg` file.
- **Copy and paste between the Mac and a session.** Text always; files and
  folders too if you switch that on in Settings.

ErgoRDP is an early release. It is used daily by its author, but expect rough
edges.

## Install

You need an Apple Silicon Mac (Intel Macs are not supported) running macOS 14
or later.

1. Download the newest `ErgoRDP-x.y.z.dmg` from
   [Releases](https://github.com/SuperFastMart/ErgoRDP/releases).
2. Open it and drag **ErgoRDP** onto **Applications**.
3. Open ErgoRDP. The first time, macOS stops it with a message that Apple could
   not verify the app. That is expected: ErgoRDP is not signed with a paid Apple
   developer certificate. To allow it, open **System Settings ▸ Privacy &
   Security**, scroll down to the message about ErgoRDP, and click
   **Open Anyway**. You only do this once.

Nothing else needs installing; the remote desktop engine is built in.

### Or install from Terminal, without the warning

```sh
curl -fsSL https://raw.githubusercontent.com/SuperFastMart/ErgoRDP/main/install.sh | sh
```

This downloads the newest version, checks that it carries the ErgoRDP project's
signature, and puts it in Applications. macOS only shows the "could not verify"
warning for apps downloaded with a web browser, so a copy installed this way
opens normally. You are trusting this repository in place of Apple's check;
[read the script](install.sh) first if you like.

After that ErgoRDP keeps itself up to date. It checks for a new version once a
day and offers to install it; **Settings ▸ General** has switches to stop the
checks or to install updates without asking, and **ErgoRDP ▸ Check for
Updates…** checks straight away. Every update is verified against a signature
before it is installed.

## Build from source

You need the Xcode command-line tools (`xcode-select --install`) and
[Homebrew](https://brew.sh)'s cmake:

```sh
brew install cmake
git clone https://github.com/SuperFastMart/ErgoRDP.git
cd ErgoRDP
./scripts/build-app.sh      # makes build/ErgoRDP.app
open build/ErgoRDP.app
```

The first build downloads the FreeRDP and OpenSSL source code, checks it
against known checksums, and compiles both into the app. That takes a few
minutes once. `./scripts/test.sh` runs the unit tests.

A copy built this way does not update itself, and is signed ad-hoc, so macOS
asks for permission to read each saved password again after every rebuild. Run
`./scripts/setup-signing.sh` once to create a local signing certificate and
those prompts stop.

## Moving from RDCMan

Copy your `.rdg` file to the Mac and open it with **File ▸ Import…**. ErgoRDP
reads the tree, the display names, and which account each group and server
uses.

Passwords do not come across. RDCMan encrypts them so that only your Windows
user profile can read them, so ErgoRDP asks for each account's password the
first time you use it and then keeps it in your Keychain.

## Keyboard

Inside a session, ⌘ acts as Ctrl for the usual shortcuts (⌘C, ⌘V, ⌘A, …), and
tapping ⌘ on its own opens the Start menu. ⌘Q, ⌘W, ⌘H, ⌘M, ⌘, and ⌘Tab keep
their Mac meaning. **Ctrl+Alt+Del** has a button above the session.

## How it works

ErgoRDP is written in Swift (SwiftUI and AppKit). The remote desktop protocol
is handled by [FreeRDP](https://www.freerdp.com), built into the app and
reached through a small C bridge in `Sources/FreeRDPBridge`. Updates are
handled by [Sparkle](https://sparkle-project.org).

| Folder | What it holds |
| --- | --- |
| `Sources/ErgoRDPCore` | The `.rdg` reader and writer, credential inheritance, Keychain storage, the sign-in guard |
| `Sources/FreeRDPBridge` | C bridge to FreeRDP |
| `Sources/ErgoRDPSession` | Swift wrapper around one remote session |
| `Sources/ErgoRDP` | The app |
| `Sources/ergordp-inspect` | Command-line tool that prints how a `.rdg` file is read |

## Not affiliated with Microsoft

ErgoRDP is an independent project. It is not made, endorsed or supported by
Microsoft or Sysinternals, and it contains no code from Remote Desktop
Connection Manager: it was written from scratch, working only from the
documented behaviour of the app and the plain XML of the files it saves.

## Licence

ErgoRDP is released under the [MIT licence](LICENSE). The software built into
it (FreeRDP, OpenSSL and Sparkle) keeps its own licences, listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
