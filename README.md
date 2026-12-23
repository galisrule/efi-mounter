# EFI Mounter

A small macOS menu-bar app that mounts the hidden EFI partition of a drive, so you can open it in Finder and edit your OpenCore or Clover `config.plist`, kexts and drivers.

Runs on macOS 12 or newer, on Intel and Apple silicon Macs (one universal app).

**Download:** see the [install page](https://galisrule.github.io/efi-mounter/) for the download button, the checksum and the install steps.

## What it does

- Left-click the menu-bar icon for a panel that lists every drive with an EFI partition, with the systems on it and a **Mount** button. Double-click a drive to mount and open it.
- Right-click the icon for **Refresh Disks**, **Preferences** and **Exit**.
- Opens the mounted EFI in a new Finder window and can open `config.plist` for you, with notifications.
- Settings: launch at login, light or dark mode, which disks to show (internal, external, removable, disk images), disk space bars, SMART health, a global hotkey (Command, Option, E) and auto-mount of the EFI for external disks you choose.
- Administrator access: the normal macOS password window, or optionally a password saved in your own login Keychain.
- Mounts and unmounts only. It never formats or erases a drive.

## Install

**Easiest:** download the zip from the install page, drag `EFI Mounter.app` to Applications, and allow it once in System Settings, Privacy & Security, **Open Anyway** (the app is not notarized by Apple). `READ-ME-FIRST.txt` has the steps.

**Build it yourself** (no macOS warning, because the app is built on your own Mac):

1. Install Apple's Command Line Tools if you do not have them: `xcode-select --install`
2. Clone this repository and run:

   ```sh
   sh build.sh
   ```

   This builds the app for Intel and Apple silicon, signs it ad hoc for your Mac, and installs it to `~/Applications/EFI Mounter.app`. An older copy is moved aside, never deleted.

To make a zip for other people instead of installing, run `sh build.sh --release`. It puts the zip on your Desktop.

You also need Python 3 on the Mac (python.org, Homebrew, or the Command Line Tools one). The mount helper is a short Python script, `efimount`.

## How mounting works

`efimount` only touches partitions whose type is EFI. It mounts them with `/sbin/mount -t msdos` at `/Volumes/EFI`, with a 60 second limit. On some macOS 26 and 27 setups, Apple's FSKit msdos extension claims the partition first and mounting reports "Resource busy". The app has a switch, **msdos extension off (EFI fix)**, that removes that extension from the enabled list and locks the list. Restart the Mac after using it. Most Macs do not need it.

## Safety

The files inside an EFI partition decide whether a Mac can start up. Copy your EFI folder somewhere safe before you edit it.

The app does not send your password anywhere. If you choose to save it in the Keychain, it is stored only in your own login Keychain and passed to `sudo` through standard input, never on a command line.

## Status

Tested on an Intel Mac running macOS 27. The Apple silicon half is built in but has had less testing. Please open an issue if something looks wrong.

## Licence

Copyright (c) galisrule. All rights reserved. The source is published so you can read it and build the app for your own use. Ask before you copy, change or redistribute it.
