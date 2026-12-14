# Security

## Reporting a problem

Please do not open a public issue for a security problem. Report it privately:
on the repository's **Security** tab choose **Report a vulnerability**
([direct link](https://github.com/SuperFastMart/ErgoRDP/security/advisories/new)).

Say what you found, how to reproduce it, and which version you were using
(**ErgoRDP ▸ About ErgoRDP**). You will get a reply there. This is a spare-time
project, so please allow a few days.

## Which versions get fixes

Only the newest release. The app updates itself, so the fix for a problem is a
new release.

## What counts

ErgoRDP is meant to hold up against:

- a hostile or compromised server you connect to;
- someone able to intercept or alter the network connection;
- a connection (`.rdg` or `.rdp`) file written to do harm;
- a tampered update or download;
- other software on the Mac trying to read saved passwords through ErgoRDP.

Anything that lets one of those read a saved password, run code, read or
change files on the Mac, or reach a server you did not choose to connect to is
in scope. So is anything in this repository that leaks private information.

Problems in FreeRDP, OpenSSL or Sparkle themselves are best reported to those
projects, but do say if a newer version of one would fix something for
ErgoRDP's users.

The README's [Security section](README.md#security) describes what the app
does and the limits it does not claim to cover.
