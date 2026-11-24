# Launchpad

A native macOS chat app for your personal AI team. You message bots like colleagues, or put them in a group
and let a lead hand out the work. Each bot runs on **Claude Code** (your Claude plan), **Codex** (your ChatGPT plan)
or a **local model** (Ollama, LM Studio), in its own folder on your Mac.

Personal use only. No backend: everything lives in `~/Launchpad/`, and secrets live in the macOS Keychain.

![Launchpad with a bot chat open and the team list on the left](docs/shots/01-home.png)

## What it does


- **Talk to a bot** like a colleague: streaming replies, a collapsible list of the steps it took, Stop, and plain-English errors.
- **Put bots in a group.** The lead replies first and hands work out by @mention. Members go one at a time (or in
  parallel when the lead says so). A team keeps going until the task is done or a bot asks you something; only a loop
  or the safety cap (Settings > Group runs) stops it, with a reason. A **Huddle** gets a quick view from each member.
- **Bots ask before they act.** Approval cards appear before a bot deploys, sends, spends or deletes.

## Run it

Needs macOS 14+, Xcode 16 or later (or its command-line tools), and at least one of:

- Claude Code: `claude` on your PATH, signed in (`claude auth login`)
- Codex: `codex` on your PATH, signed in (`codex login`)

```bash
git clone https://github.com/OscarW20/launchpad.git
```

```bash
cd launchpad && swift run Launchpad
```

Or install it into your Applications folder (builds `Launchpad.app` and replaces any older copy):

```bash
./scripts/make-app.sh --install
```

To update later (pull, build, reinstall):

```bash
~/launchpad/scripts/update.sh
```

The update only replaces the installed app once the new one has built, and stops with a message if the checkout
has uncommitted changes or has diverged from GitHub. Progress goes to `~/Library/Logs/Launchpad/update.log`.

Or just build `dist/Launchpad.app` and open it:

```bash
./scripts/make-app.sh --open
```

**Why macOS keeps asking for your Keychain password after an update.** Your connector tokens and secrets live in the
login Keychain, and macOS decides whether an app may read them by the app's code signature. An ad-hoc signature is just
the hash of that one build, so every update looks like a different app and the Keychain asks again, even if you chose
Always Allow last time. Builds are therefore signed with a certificate whenever there is one: your "Apple Development"
certificate (Xcode makes it when you sign in with your Apple ID), else the local one from `scripts/setup-signing.sh`.
The first update signed this way may ask once more (choose Always Allow, once per saved secret); after that the
signature is the same every time. Every update ends with a line saying whether macOS should ask again (it is in
`~/Library/Logs/Launchpad/update.log` and shown by the app). With no certificate at all the build is ad-hoc signed and
the line says so. `LAUNCHPAD_LOCAL_SIGNING=off` forces ad-hoc.

Installing never needs an admin password: Launchpad goes into `/Applications` if your user can write there, else
`~/Applications`.

To sign with a Developer ID certificate from your keychain instead (hardened runtime, ready to notarise), name the
certificate:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/make-app.sh
```

To publish a release (tag, build, sign, notarise and upload the zip to GitHub releases) from your Mac:

```bash
./scripts/release.sh 0.2.0 --check   # is this Mac ready? Changes nothing
./scripts/release.sh 0.2.0
```

The one-off setup (certificate and notarisation login) is described at the top of `scripts/release.sh`.

Run the tests:

```bash
swift test
```

The live tests talk to the real CLIs and use your plan, so they're opt-in:

```bash
LAUNCHPAD_LIVE_TESTS=1 swift test --filter LiveEngineTests
```

## Bots are folders

```
~/Launchpad/
  bots/<bot-id>/
    bot.json        name, emoji, colour, role, engine, model, permission, connectors, skills
    CLAUDE.md       instructions (Claude Code reads this)
    AGENTS.md       the same instructions (Codex reads this), kept in sync
    MEMORY.md       the bot's long-term memory, by topic (an old notes.md is imported once)
    workspace/      where it does its work
  groups/<group-id>/
    group.json      name, members, lead, rules, hand-off limit, skills, connectors
    SUMMARY.md      decisions, owners, open issues (kept by the lead)
    workspace/      the group's shared project folder
  skills/<skill-id>/SKILL.md
  workspaces.json         which workspace each bot and group is in (General when absent)
  chats/<chat-id>.json    title, members, engine session per bot
  chats/<chat-id>.jsonl   message history
  chats/threads/<chat-id>/  earlier threads of that chat (index.json, <thread-id>.jsonl)
  connectors.json         MCP servers (no secrets: those are in your Keychain)
  routines.json           scheduled and folder-triggered messages
  Shared/TEAM.md          team notes every bot reads
```

The app watches these files, so you (or any agent) can add or edit a bot by hand and it shows up
straight away. If `CLAUDE.md` and `AGENTS.md` differ, the one edited most recently wins.

Set `LAUNCHPAD_HOME` to use a different folder (handy for trying things out).

## Features


### Your team
- **Bots** you create, **Hire** from the catalog (Lead, Planner, Designer, Frontend, Backend, Tester, Reviewer,
  Shipper and more), or start the whole **Dev team** with a `#build-and-ship` group in one click. "Describe your bot"
  drafts a new bot from one line.
- **Spawn a group from chat:** ask any bot for a team for a job and it proposes Lean, Recommended or Full options on a
  card. Pick one, tweak it and launch. A proposal never grants Full access.
- **Workspaces** keep projects apart (for example work and personal). A switcher sits at the top of the sidebar
  (⌘1 to ⌘9). Move chats, groups and bots between workspaces, duplicate a team into another, and repair a damaged
  workspaces file from Settings.
- **Shared team notes** (`Shared/TEAM.md`, editable in Settings) that every bot reads, and bots that ask a teammate
  for help in a 1:1 chat.


### Skills, apps and memory
- **Skills** library (Graphify one click away), given to bots or whole groups, plus **Teach a skill** from any chat.
  **Always-on skills** can be switched on per chat or group from the composer's Skills button, with a token estimate.
- **Connectors** (MCP servers) per bot or group, with secrets in the Keychain. A shared **browser** the bots can open
  and keep open while you watch.
- **Marketplace** of roles, team packs, skills and app presets with logos (`CatalogRoles.swift`, `TeamPacks.swift`,
  `CatalogSkills.swift`, `ConnectorCatalog.swift`).
- **Memory:** each bot keeps `MEMORY.md` by topic. When a chat goes quiet a cheap no-tools pass files lasting facts
  (secrets redacted, size capped, daily limit per bot), and every change can be undone.

### In the chat
- **Needs you:** when a bot's message asks you something (a "Needs you" block or a line starting `@oscar`), it shows
  as a highlighted card pinned above the composer, with buttons for its choices. A count and list cover every chat.
- **Chat tools** through the bundled `launchpad-chat` MCP server: bots react, send GIFs, run polls, ask tappable
  questions, share a plan with Start and Cancel before long tasks, and set up routines.
- **Messages:** right-click to react, pin, save, edit, delete, forward, ask another bot for a review or branch from it.
  Drop or paste files and screenshots on a chat; Shift+Return for a new line; export a chat to Markdown;
  ⌘K jumps anywhere; saved prompts sit in the composer's + menu.
- **Long chats:** a context ring in the header, threads (New thread, Compact, Branch from here, past threads),
  auto-compacting, side questions that fork the session, a live to-do list, a backup engine when a plan's limit is hit,
  and **Steer now** to redirect a busy bot (or a working group) mid-step by writing to it.
- **Routines** on a schedule or when a file appears, and plan **usage** in the sidebar.

### Safety
- **Per-bot permissions** (Ask, Allow or Never for send, delete, spend, change, commands outside its folder, use your
  Mac), a guard that really reads shell commands, locked skills, the macOS sandbox with an optional lock-down, undo for
  a bot's file changes, and a guard that refuses credential files and the Keychain tool.
- **Approvals:** for Claude Code bots this is enforced by a hook, not just requested. **Full freedom** is a per-group
  setting where anything a bot's rules would ask about goes through without a card. Anything set to **Never**, locked skills,
  Launchpad's own files and locked-down bots are still held back or still ask. The chat header shows when it is on, and 1:1 chats always ask.
- See [SECURITY.md](SECURITY.md).

### On your Mac and your phone
- **Office:** every bot's desk with live status, an activity feed, and watch a bot work. A **menu bar** icon shows who
  is working and who needs you. **Quick Ask** on ⌃⌥B from any app, chats in their **own windows**, back and forward
  with ⌘[ and ⌘], the Mac kept **awake** while bots work, and notifications you can reply to.
- **Create ticket:** select text in any Mac app, press ⌃⌥T (or right-click > Services), and a bot drafts and files a
  Jira ticket from it. It asks first by default. (It needs a ticket skill copied from your own Mac; see BUILD_LOG.md.)
- **iPhone app** (`iOS/`): pair your phone in Settings > Mobile to chat with your bots, answer questions and approval
  cards, and stop work. The bots keep running on the Mac.
- **Computer use** (optional): turn on "Use this Mac" for a Claude Code bot and it can click and type in your apps in
  the background through [Cua Driver](https://github.com/trycua/cua). Each action asks you first unless that bot's "Use your Mac" permission is set to Allow (or its group is in Full freedom), and bots claim an
  app so two never drive the same one.
- **Screenshots and short videos of one window** for docs: the `capture-screen` skill. It captures a single window by
  process id, never the whole screen, and is meant for demo data only. Screenshots are tested; video recording has
  had one short silent test and needs cropping before use.

## Try it


## Code layout

- `Sources/LaunchpadCore`: everything that isn't UI, and it builds and tests on Linux too. Bot, chat and workspace
  storage, the folder watcher, the engine runner (`Runner/`), stream parsers for both CLIs, plain-English errors,
  markdown blocks, asks, team proposals, tickets, and `Guard/` and `Safety/` (the shell parser, rules engine, hook,
  approval handshake, permissions, sandbox profile, snapshots for undo).
- `Sources/Launchpad`: the SwiftUI app (macOS only). `Resources/Logos` holds the app logos (Simple Icons, CC0, plus a
  few vendor icons).
- `Sources/launchpad-guard`: the approval hook Claude Code runs before shell commands and MCP tools.
- `iOS/`: the iPhone app.
- `Tests/LaunchpadCoreTests`: runner, parser, storage and markdown tests. Parser fixtures are real CLI output.
- `scripts/`: build, install, update, release, signing and the demo-data generator for screenshots.

See [BUILD_LOG.md](BUILD_LOG.md) for what's built, decisions made, and what's next.
