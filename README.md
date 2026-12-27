# Headroom

A small background program for macOS that keeps the Mac from running out of memory, and restarts it once a week with your terminals, Claude Code sessions and dev servers put back where they were.

```console
$ headroom
Memory        normal. 17.2 GB in all, 433 MB of it holding compressed data, 841 MB on disk
Lost by macOS 0 MB since the last restart, growing 16 MB a day

Using the most
  531 MB    Claude Code
  380 MB    Preview
  142 MB    node and 2 more
  115 MB    Dock
  100 MB    Spotlight
  75 MB     python and 1 more
  73 MB     python and 1 more
  66 MB     Ghostty

Next restart: Monday, 4 January at 4:30 AM, if nothing is going on
```

I wrote it for a 16 GB MacBook Air that runs several coding agents at once. After 40 days without a restart, abandoned dev servers and test browsers had piled up, and macOS itself had lost 2 GB. No app can manage memory better than macOS does, but one can watch what's allowed to keep running. Headroom uses about 14 MB to do that.

## What it does

Every hour it stops processes nobody owns any more: dev servers and scripts whose session is gone, `tail -f` on a deleted file, leftover test browsers, AI model servers that have been idle for 30 minutes. Anything started from an open terminal, a running Claude session, an app or launchd is left alone.

When memory gets tight it says so and names what's using the most. If memory is about to run out and one job holds a quarter of it or more, that job is paused, not killed. You then choose to continue it, stop it or leave it paused. From the log on its first day:

```text
16:43:13 Paused python: python (7 processes, 5.9 GB) was about to use up the memory. Nothing in it is lost.
16:43:18 answer: resume
```

Once a week, at night, it restarts the Mac and puts everything back. It also saves what's open every 10 minutes, so after a crash it offers to reopen your sessions.

## Install

You need macOS 15 or later and Xcode. Terminals are only reopened in [Ghostty](https://ghostty.org).

```sh
bin/install       # builds it, starts it, and adds the headroom command to ~/.local/bin
headroom setup    # asks for the two permissions it needs and checks automatic login
headroom wifi     # only if your Wi-Fi has a login page
```

Restarting by itself needs automatic login, so anyone who switches the Mac on gets in. macOS doesn't offer automatic login while FileVault is on.

`bin/install remove` takes it off again. The app isn't signed with a developer account, so macOS asks for the two permissions again after every reinstall.

## Commands

```text
headroom                  what is using the memory, and when the next restart is
headroom clean --dry-run  what it would stop, and what it leaves alone
headroom clean            stop those now
headroom resume           continue a paused job
headroom stop             end a paused job
headroom restart          what would hold up a restart right now
headroom restart --now    restart and bring everything back
headroom restore          what the last snapshot holds, with a command for each session
headroom restore --now    reopen it
```

The log is `~/Library/Logs/headroom.log`.

## The weekly restart

You start the first one yourself with `headroom restart --now`. Once that has brought every Claude session back, Headroom restarts by itself every 7 days between 4:30 and 6:30, or sooner if macOS has lost more than 4 GB.

```mermaid
flowchart LR
    A[Nothing going on] --> B[5 minute warning]
    B --> C[Save what's open]
    C --> D[Restart]
    D --> E[Apps and servers]
    E --> F[Wi-Fi login]
    F --> G[Terminals and Claude sessions]
```

It waits while you're using the Mac, something is rendering or building, a download is running, a call or film keeps the screen on, a terminal has an editor open, or the battery is under 40% and not charging. It also waits for Claude to finish, but only until 6:00. After that a working session is interrupted and told to carry on. If the Mac is asleep all night, it tries the next night.

Afterwards each terminal reopens in its folder. Splits come back too, but at even sizes. A Claude session that was working is told that the Mac was restarted and which of its background commands stopped. One that was waiting for you just waits.

Claude Code asks whether to trust the home folder on every start and never saves the answer. For sessions that were already open there, Headroom answers yes again.

The first real restart, on 27 December 2026, took two minutes:

```text
17:26:12 restarting with 2 Claude sessions, 0 apps, 3 servers
17:27:08 watching
17:28:14 Almost everything is back: 2 Claude sessions, 0 apps and 2 of 3 servers.
```

The missing server had been started as `bun`, which is only on the `PATH` set in `.zshrc`, and Headroom doesn't read that file. Reopening apps hasn't been through a real restart yet, because none were open. The Wi-Fi login has only been tested against a copy of the login page.

## What can't come back

- the inside of an editor or an SSH connection
- unsaved work in an app that doesn't save by itself. The app refuses to quit, and the restart is called off
- environment variables you typed by hand before starting a server
- a server started by a short name that only `.zshrc` knows about, like the one above

## The memory macOS loses

On macOS 26, about 1 KB of kernel memory is lost each time one `#!` script starts another, and only a restart gives it back. On macOS 26.5.2, 1,400 runs of a script that starts a second one left 1,571 blocks of 1 KB behind. Starting the second one through `/bin/sh` left 6. It sounds like nothing, but agents and build tools do it all day: here it reached 2 GB in 40 days.

Headroom counts those blocks every hour with `zprint`. To see the number yourself:

```sh
zprint | awk '$1 == "data.kalloc.1024" { print $7 }'
```

## Settings

`~/.config/headroom/config.json`. Every setting is optional, and these are the defaults:

```json
{
  "automaticRestart": true,
  "restartEveryDays": 7,
  "restartFrom": "04:30",
  "restartUntil": "06:30",
  "leakLimitGB": 4,
  "wifiHosts": ["phc.prontonetworks.com"]
}
```

`wifiHosts` is the login page of the Wi-Fi I use, so change it to yours. The password stays in the login keychain and is only ever sent to those hosts. That page is plain HTTP, so this is no safer than typing the password in yourself. After two wrong attempts it stops trying, so the account doesn't get locked.

## Tests

```sh
swift test
```

34 tests. They pause and resume a real process tree, and sign in to a fake Wi-Fi login page that redirects in three different ways.
