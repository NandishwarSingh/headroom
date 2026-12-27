# Headroom

Keeps my 16 GB MacBook Air from running out of memory, and restarts it once a week without me losing my place.

macOS manages memory itself and no app can replace that. What an app can do is watch what's allowed to stay running. Headroom is one small background program (about 26 MB) that does five things:

- **Cleans up.** Every hour it stops processes nobody owns any more: dev servers and scripts whose session is gone, `tail -f` on deleted files, leftover test browsers, idle AI model servers. Anything started from an open terminal, a live Claude session, an app or launchd is left alone.
- **Warns.** When memory gets tight it names what's using the most.
- **Pauses a runaway.** When memory is about to run out and one job holds a quarter of it, that job is paused, not killed, and you choose what happens next.
- **Tracks the kernel leak.** macOS loses about 1 KB each time a `#!` script is run directly and only a restart gives it back. Here that was 2 GB in 40 days.
- **Restarts and puts everything back.** Terminals with their windows, tabs and splits, Claude Code sessions, apps, servers and the Wi-Fi login page.

## Install

Needs macOS 15 and Xcode.

    bin/install
    headroom setup
    headroom wifi

`bin/install remove` undoes it. Every reinstall changes the program's signature, so macOS asks for the two permissions again.

## Use

    headroom                  what is using the memory, and when the next restart is
    headroom clean --dry-run  what it would stop, and what it leaves alone
    headroom restart          what would hold up a restart right now
    headroom restart --now    restart and bring everything back
    headroom restore          what the last snapshot holds, with a command for each session
    headroom resume | stop    continue or end a paused job

The log is `~/Library/Logs/headroom.log`.

## Restarting

The first restart is always started by hand. Once it has brought every Claude session back, Headroom restarts by itself every 7 days between 4:30 and 6:30, or sooner if the leak passes 4 GB.

The Mac has to be awake at that time, or the restart moves to the next night. It waits while you're using it, something is rendering or building, a download is running, a call or film keeps the screen on, a terminal has an editor open, or the battery is low. It also waits for Claude to finish, but only until 6:00: after that a working session is interrupted and told to carry on.

Afterwards each terminal reopens in its folder. A Claude session that was working gets a message saying the Mac was restarted, which of its background commands stopped, and to carry on. One that was waiting for you just waits. Claude Code asks whether to trust the home folder on every start and never saves the answer, so for sessions that were already open there Headroom answers yes again.

What can't come back: the inside of an editor or an SSH connection, unsaved work in an app that doesn't autosave (it will refuse to quit, and the restart is called off), and environment variables typed by hand before starting a server.

## Settings

`~/.config/headroom/config.json`, all optional:

    {
      "automaticRestart": true,
      "restartEveryDays": 7,
      "restartFrom": "04:30",
      "restartUntil": "06:30",
      "leakLimitGB": 4,
      "wifiHosts": ["phc.prontonetworks.com"]
    }

The Wi-Fi password is in the login keychain and is only ever sent to `wifiHosts`. That login page is plain HTTP, so it's no safer than typing it in yourself.

Automatic login has to be on, which means anyone who switches the Mac on gets in.

## Test

    swift test
