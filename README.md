<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="">
</p>

<h1 align="center">ErgoRDP</h1>

<p align="center">
  A native remote desktop manager for the Mac, for people who keep a long<br>
  list of Windows machines and miss the way RDCMan organises them.
</p>

<p align="center">
  <a href="https://github.com/SuperFastMart/ErgoRDP/releases/latest"><img src="https://img.shields.io/github/v/release/SuperFastMart/ErgoRDP?label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-informational" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-universal-informational" alt="Runs on Apple Silicon and Intel Macs">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/SuperFastMart/ErgoRDP" alt="MIT licence"></a>
</p>

<p align="center">
  <a href="https://github.com/SuperFastMart/ErgoRDP/releases/latest"><b>Download</b></a> ·
  <a href="#install">Install</a> ·
  <a href="#moving-from-rdcman">Moving from RDCMan</a> ·
  <a href="#security">Security</a> ·
  <a href="#build-from-source">Build from source</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/groups-dark.png">
    <img src="docs/groups-light.png" width="800" alt="The ErgoRDP window: a tree of groups and servers on the left, and the selected group's servers on the right with a Connect All button.">
  </picture>
</p>

## What it does

- **One tree for every server.** Groups inside groups, with search. Drag
  servers and groups to where you want them.
- **Credentials set on a folder.** Set an account once on a group and every
  server beneath it signs in with it, unless it sets its own. A key marks
  anything that sets its own.
- **One list of your accounts**, showing where each is set, how many servers
  use it and whether its password is saved.
- **Sessions inside the window.** Click a server and its desktop opens in the
  main window; switch between open sessions from the sidebar.
- **Opens your existing `.rdg` files.** Import the file Remote Desktop
  Connection Manager (RDCMan) saved and carry on. Servers, groups and accounts
  you add are saved back in the same format.
- **Brings your PCs over from Windows App.** Tick the ones you want; their
  groups and accounts come with them.
- **Exports a connection file** to share or back up, without passwords.
- **Connect a whole group at once**, with a guard against account lockouts: a
  password that has not worked yet is tried on one server before the rest.
- **Passwords stay in the macOS Keychain.** They are never written to the
  `.rdg` file.
- **Copy and paste between the Mac and a session.** Text always; files and
  folders too if you switch that on in Settings.
- **Keeps itself up to date**, and checks every update's signature before
  installing it.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/server-dark.png">
    <img src="docs/server-light.png" width="800" alt="A server selected in ErgoRDP, showing that it signs in with an account inherited from the Production group.">
  </picture>
  <br>
  <sub>A server signs in with the account set on the group above it.</sub>
</p>

ErgoRDP is an early release. It is used daily by its author, but expect rough
edges. [Report what breaks.](https://github.com/SuperFastMart/ErgoRDP/issues)

## Install

You need a Mac running macOS 14 (Sonoma) or later. The same download runs on
Apple Silicon and Intel Macs.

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

## Security

ErgoRDP holds the passwords to your servers, so this is what it does with them
and where the limits are.

- **Passwords are kept only in the macOS Keychain.** Never in the `.rdg`
  file, the app's settings or its logs. The Keychain releases them to ErgoRDP's
  signature alone, and the app runs with the hardened runtime so other software
  cannot load itself into ErgoRDP to borrow that signature.
- **It only signs in with Network Level Authentication (NLA).** With the older
  kinds of RDP security the password is simply sent to whatever answers at the
  address. With NLA the server first has to prove it already knows the
  password. A server that does not offer NLA is refused.
- **A changed server certificate stops the connection and asks.** A server's
  certificate is remembered the first time you connect; **Settings ▸ General**
  can make ErgoRDP ask that first time too.
- **A saved password is only used with the connection file you entered it
  for.** If you import a file from someone else that names one of your
  accounts, ErgoRDP asks before using the saved password, and shows the real
  addresses it would be sent to, not just the display names.
- **The clipboard goes to the session in front and nowhere else.** Sessions in
  the background are not told what you copy and cannot change the Mac's
  clipboard. Passwords copied from a password manager are not shared. Files
  are only shared if you switch that on, and the whole thing can be switched
  off.
- **Nothing else on the Mac is shared.** No drives, folders, printers, smart
  cards or microphone are ever redirected to a server.
- **Connection files are treated as untrusted.** Nothing in a `.rdg` or `.rdp` file can
  add options to a connection, and files built to crash or stall a reader are
  refused.
- **Updates are signed.** The app checks the update feed and each download
  against a key built into it before unpacking anything.

What it cannot do for you:

- **A server you sign in to receives your password.** That is how Remote
  Desktop sign-in works once the server has proved itself, so only connect an
  account to servers you would trust with it.
- **ErgoRDP is not signed through Apple.** There is no Apple Developer ID and
  no notarisation, which is why macOS warns on first launch. You are trusting
  this repository's signature instead.
- **Sign-in uses NTLM.** Kerberos and smart cards are not supported, so it will
  not connect where NTLM is switched off.
- **Software already running as you on the Mac** is beyond what any app can
  fully defend against.

Found a problem? Please report it privately: see [SECURITY.md](SECURITY.md).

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

## Moving from Windows App

Choose **File ▸ Import from Windows App…**. ErgoRDP lists the PCs saved in
Windows App on this Mac, with the ones you already have left unticked. Tick
the ones you want and choose where they go: a new connection file that keeps
Windows App's groups, or a group you already have.

macOS keeps apps out of each other's data, so ErgoRDP may first show the
folder Windows App keeps its list in and ask you to click **Allow**. Nothing
in Windows App is changed.

ErgoRDP takes each PC's name, address and port, the account it signs in with,
its gateway, and whether it uses the console session and the clipboard.
Passwords stay locked inside Windows App, so ErgoRDP asks for each account's
password the first time you use it.

`.rdp` files import the same way, whether exported from Windows App
(**Connections ▸ Export to RDP file…**) or saved by the Remote Desktop client
on Windows: choose **Choose RDP Files Instead…** in that list, or drop the
files on the window.

## Organising

Drag a server or group onto a group to move it there, or onto a connection
file to put it at the top of that file. Dragging a server onto another server
puts it in front of that one. Right-click for **Move Up**, **Move Down**,
**Move to** and **Sort by Name**; the same are in the **Arrange** menu.

A group holds either groups or servers, never both, so the files stay
readable by RDCMan. A server moved into another group signs in as that group
does, even if it had an account of its own; it keeps its own only when the
group has none. A group you move keeps the account set on it.

## Accounts

**ErgoRDP ▸ Accounts…** lists every account: where it is set, how many servers
sign in with it, and whether its password is saved. Add an account there
ahead of time, or change or forget a password.

To choose what a group or server signs in as, right-click it and pick from
**Sign In As**, or choose **Set Credentials…** for a new account. On a group,
**Set Credentials…** can also remove the accounts set on individual servers
inside it, so they all follow the group.

## Sharing or backing up your connections

Select a connection file and choose **File ▸ Export Connection File…**. It
saves an `.rdg` file holding the servers, groups and account names, and no
passwords. Import it into ErgoRDP on another Mac, or open it in RDCMan.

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
| `Sources/ErgoRDPCore` | The `.rdg` reader and writer, the `.rdp` and Windows App importers, credential inheritance, Keychain storage, the sign-in guard |
| `Sources/FreeRDPBridge` | C bridge to FreeRDP |
| `Sources/ErgoRDPSession` | Swift wrapper around one remote session |
| `Sources/ErgoRDP` | The app |
| `Sources/ergordp-inspect` | Command-line tool that prints how a `.rdg` or `.rdp` file, or Windows App's list of PCs, is read |

## Not affiliated with Microsoft

ErgoRDP is an independent project. It is not made, endorsed or supported by
Microsoft or Sysinternals, and it contains no code from Remote Desktop
Connection Manager: it was written from scratch, working only from the
documented behaviour of the app and the plain XML of the files it saves.

## Licence

ErgoRDP is released under the [MIT licence](LICENSE). The software built into
it (FreeRDP, OpenSSL and Sparkle) keeps its own licences, listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
