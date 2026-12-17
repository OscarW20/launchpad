# Build log

## Phase 1: chat with one bot (2026-11-17)

### CLI flags checked before writing the runner

Checked `--help` on **Claude Code 2.1.326** and **codex-cli 0.169.0**, then ran both for real.

**Claude Code** (`claude -p`, prompt on stdin):

| Need | Flag | Checked |
|---|---|---|
| Non-interactive | `-p` / `--print` (reads the prompt from stdin) | ran it |
| Streaming JSON | `--output-format stream-json --verbose` (`--verbose` is required with stream-json) | ran it |
| Token-by-token text | `--include-partial-messages` (`stream_event` / `text_delta`) | ran it |
| New session with a known id | `--session-id <uuid>` | ran it |
| Resume a chat | `--resume <uuid>` (bot remembered a word across runs) | ran it |
| Unknown session | prints `No conversation found with session ID: …`, result `is_error: true`, exit 1 | ran it |
| Model | `--model <alias or name>` | ran it (haiku) |
| Permissions | `--permission-mode default/acceptEdits/bypassPermissions`, `--allowedTools`, `--disallowedTools`, `--dangerously-skip-permissions` | help text |
| MCP (later) | `--mcp-config <file>`, `--strict-mcp-config` | help text |
| Sign in | `claude auth login` | help text |

Events used: `system/init` (session id), `stream_event` text deltas, `assistant` (tool_use blocks),
`user` (tool_result), `result` (success or error, cost). `rate_limit_event` reports plan usage
(utilisation per 5-hour and 7-day window), which phase 6 can use for the sidebar.

**Codex** (`codex exec`, prompt on stdin via `-`):

| Need | Flag | Checked |
|---|---|---|
| Non-interactive | `codex exec … -` (reads stdin) | ran it |
| JSON events | `--json` (JSONL on stdout) | ran it |
| Resume | `codex exec resume --json <thread_id> -` | help text |
| Outside a git repo | `--skip-git-repo-check` | ran it |
| Sandbox | `-c sandbox_mode="read-only"/"workspace-write"`, `--dangerously-bypass-approvals-and-sandbox` (`-s` isn't on `resume`, so `-c` is used for both) | help text |
| Model | `-m <model>` | help text |
| Sign in | `codex login` | help text |

Events used: `thread.started` (thread id), `item.started/completed` for `agent_message`,
`command_execution`, `file_change`, `mcp_tool_call`, `web_search`, `todo_list`; `turn.completed`,
`turn.failed`. Top-level `error` events are retries ("Reconnecting… 2/5") and aren't final on
their own. Codex sends whole messages, not token-by-token text. Not signed in shows up as
`401 Unauthorized`. I couldn't sign in to Codex here, so its happy path is tested against the
documented event shapes plus the real error output, not a live run.

### What was built

- Swift package: `LaunchpadCore` (no UI, builds and tests on Linux) + `Launchpad` (SwiftUI, macOS 14).
- Three columns: sidebar (Chats, Bots, Groups, Skills, Connectors, Settings), chat list with search
  and All / Bots / Groups filters, and the conversation.
- New bot sheet: name, emoji avatar, colour, role, engine, model, permission. Creates
  `bots/<id>/` with bot.json, CLAUDE.md, AGENTS.md, notes.md and workspace/.
- Bot editor: profile, engine, permission, and instructions (written to both CLAUDE.md and AGENTS.md).
- Sending a message runs the engine in the bot's folder and streams the reply: markdown, code blocks
  with Copy, tables, task lists, and a collapsible "N steps" section listing each tool used, with
  input and output.
- Each chat stores its engine session per bot and resumes it. If the engine has lost the session,
  the app says so and starts fresh once, on its own.
- Stop button (and Esc). It sends SIGINT so the engine can save its session, then ends the engine
  and anything it started.
- Plain-English errors with a fix: signed out ("Claude Code needs you to sign in. Click here to open
  Terminal", which runs `claude auth login` or `codex login`), not installed, usage limit,
  network, busy, and unknown (with "Show details").
- Live folder watching: edit a bot.json or CLAUDE.md by hand and the app updates.
- Settings: Launchpad folder, and whether each engine is installed.
- `scripts/make-app.sh` builds `dist/Launchpad.app`. GitHub Actions builds and tests on macOS.

### Decisions

- **Prompt on stdin, not argv**, so a message starting with `-` can't be read as a flag.
- **Claude session id chosen up front** (`--session-id`). It's saved to the chat only after a run
  ends well (or is stopped), so a failed first run (e.g. signed out) doesn't leave a broken session.
- **Permission mapping**:
  - Read only. Claude: only Read/Grep/Glob/WebSearch/WebFetch/TodoWrite allowed, with edits and Bash
    blocked. Codex: `read-only` sandbox.
  - Can edit workspace (default). Claude: `acceptEdits`, which edits files in the bot folder but
    can't run shell commands. Codex: `workspace-write` sandbox, which runs commands with no network.
  - Full access. Claude: `bypassPermissions`. Codex: no sandbox.
  - Claude's "can edit workspace" is stricter than Codex's: no shell. Phase 5 (approval cards)
    is where shell commands get approved per action.
- **The bot runs in its own folder** (not `workspace/`), so the engine picks up CLAUDE.md /
  AGENTS.md and can update notes.md. Instructions tell it to work in `./workspace/`.
- **Folder watching polls** about 20 small files once a second, not FSEvents on the whole tree, so
  big workspaces (node_modules) cost nothing and the same code is testable on Linux.
- **Finding the CLIs**: apps opened from the Dock don't get your shell's PATH, so the app asks your
  login shell for it once, and also checks ~/.local/bin, Homebrew, npm-global, nvm and similar.
- **CLAUDE.md ↔ AGENTS.md**: the most recently edited file wins and is copied to the other.
- Deleting a bot moves its folder to the Trash.

### Tests

47 tests in `LaunchpadCoreTests`, all passing (Linux, Swift 6.2):
parsers against real captured output, command building, error wording, the real runner
against fake `claude`/`codex` scripts (streaming, failure, missing CLI, Stop), bot/chat storage,
CLAUDE.md/AGENTS.md sync, folder watching and markdown.
Plus one opt-in live test that ran against the real Claude Code here: create a bot, ask it to remember a
word, resume, and ask again. It passed.

The SwiftUI target can't be built in this Linux container. CI builds it on macOS (see the
Actions tab).

### Known gaps / next

- Groups, Skills and Connectors pages are placeholders until their phases.
- No app icon yet.
- Codex's success path hasn't been run live (no sign-in in the build container).

---

## Phases 2–6 (2026-11-17)

You said to carry on through all the remaining phases, so they were built in one go.

### More CLI facts checked live (Claude Code 2.1.326, codex-cli 0.169)

- **Skills:** Claude Code finds skills in `./.claude/skills/<name>/SKILL.md` in the bot's folder, **including symlinks**
  (checked: a symlinked skill was found and followed). Codex looks in `.agents/skills` / `.codex/skills`
  (seen in the binary; `codex features list` shows skills on). Launchpad links each skill into all three.
- **Approvals can be enforced:** a `PreToolUse` hook passed with `--settings '{"hooks":…}'` runs **even in
  bypassPermissions mode**. Exit code 2 blocks the tool and the bot sees why. Live test with the real guard binary:
  the bot tried `rm`, was blocked, replied with `[[approve: …]]`; after recording the approval it ran and the file was gone.
- **MCP secrets stay out of files:** `--mcp-config '{"mcpServers":{…"env":{"TOK":"${LP_SECRET}"}}}'` expands
  `${VAR}` from the process environment (checked with a tiny MCP server: it received the secret). Codex: `-c mcp_servers.<id>.…`
  with `env_vars` / `bearer_token_env_var`, also environment-only.
- `--append-system-prompt`, `--add-dir`, `--strict-mcp-config`, `--no-session-persistence` (Claude);
  `--ephemeral`, `-c sandbox_workspace_write.writable_roots=[…]` (Codex).
- The `rate_limit_event` gives Claude plan usage (`unifiedWindows.five_hour/seven_day.utilization`). Codex's
  `turn.completed` gives token counts only.

### Phase 2: Skills
- Skills page: list, editor with Edit / Preview / Side by side, Duplicate, Delete, Show in Finder.
- Starter skills seeded once: new-project, deploy, code-review, write-spec (deleting one sticks).
- Give a skill to a bot (bot editor) or a group (group editor, or the "Give to" chips on a skill). Group skills reach every
  member. Skills are symlinked into each bot's `.claude/skills`, `.agents/skills` and `.codex/skills`; real folders a
  bot made itself are never touched.
- Teach a skill from a chat (header button or right-click a chat): the chat's engine writes a SKILL.md draft from the
  transcript in a no-session run, then you edit and save it.

### Phase 3: Groups
- Create/edit groups: members, lead, rules, hand-off limit (default 3), group skills and connectors.
  Each group has `SUMMARY.md` (lead keeps it) and `workspace/` (shared project folder, added to every member's run).
- Flow (`GroupOrchestrator`, fully tested with a scripted fake team):
  lead first → members in @mention order, one at a time, each seeing new group messages → `[parallel]` line from the lead
  runs them at once → members can @mention each other → lead reviews and either hands off again or wraps up with no
  mentions. Each hand-off counts. Over the limit, the group pauses with a "Keep going" button.
- Ask everyone: members answer in parallel with a short view, then the lead sums up.
- Each bot keeps its own engine session per group chat and is sent only what's new since its last turn.

### Phase 4: Hire
- Templates: Lead, Planner, Designer, Frontend, Backend (Supabase, RLS always on), Tester (Playwright),
  Reviewer (Codex, read-only, second opinion), Shipper (Vercel, deploy skill).
- Dev team: all eight plus `#build-and-ship` with Lead as lead, team rules, and Graphify as a group skill.
  Re-running it reuses what's there.
- Builders (Frontend, Backend, Tester, Shipper) are Full access so they can run npm, tests and Vercel; the approval
  guard still stops deploys, pushes, sends, spending and deletes.

### Phase 5: Connectors and safety
- Connectors page: add MCP servers by URL or command (+ args). Optional API token and secret variables go to the
  **Keychain** (service "Launchpad"); `connectors.json` only has names. Sign-in buttons open Terminal with Claude Code's
  or Codex's own MCP login flow.
- Turn connectors on per bot or per group. Bots get **only** their connectors (`--strict-mcp-config`).
- Permission levels as in phase 1; default "Can edit its workspace".
- Approval cards: every bot is told to ask with `[[approve: …]]`; the card shows Approve / Decline and the bot waits.
  For Claude Code bots it's enforced by the `launchpad-guard` hook (a second small executable shipped inside the app):
  deploys (vercel, netlify, git push, supabase db push, npm publish…), sends (POST requests, gh pr create, mail…),
  spending (domain buys, Stripe creates…) and deletes (rm, git reset --hard, DROP TABLE…) are blocked until you approve.
  Risky-looking MCP tools too (send_*, delete_*, deploy_*, pay…). An approval lasts 15 minutes for that bot's session.
- Codex has no equivalent hook in `exec` mode, so Codex bots rely on the instruction plus their sandbox.

### Phase 6: Routines and usage
- Routines: message a bot or group at a time of day (optionally weekdays only), every N minutes/hours, or when a new
  file appears in a folder (the file paths are added to the message). Run while the app is open; a missed daily one
  runs once later that day. Each routine posts into its own chat. Stored in `routines.json`.
- Sidebar usage: Claude 5-hour and weekly usage bars (from the CLI's rate-limit events) and ChatGPT tokens today
  (from Codex's turn usage). Stored in `.launchpad/usage.json`.
- Voice input (optional) is not built yet.

### Graphify (your request)
- Skills page → + → **Add Graphify**. If `graphify` isn't installed, Terminal opens with
  `uv tool install graphifyy` (or pipx). Otherwise Launchpad runs `graphify install --project` in a scratch folder and
  imports **only its official skill** (SKILL.md + references) into the library. Its always-on hooks and CLAUDE.md
  section are left out so they don't clash with each bot's own instructions and the approval guard.
- The Dev team's `#build-and-ship` group has Graphify as a group skill, and the team rules say to query the graph instead
  of grepping. It switches on as soon as the skill is in the library.
- Not added: Graphify's MCP server (`graphify-mcp <graph.json>`), because it needs a fixed graph path per project.
  You can add it as a connector per project if wanted.
- Checked with the real Graphify (pip package `graphifyy`): the import works.

### Tests
94 tests (plus 2 opt-in live ones). New: group flow (order, history, parallel, member hand-offs, limit, approvals,
failures, Ask everyone), skills (front matter, seeding, linking, teach), approvals (parsing, risky commands and MCP tools,
guard and grants), connectors (Claude JSON, Codex flags, Keychain environment, no secrets on disk or argv), run options,
usage, routines (schedules, weekdays, catch-up, new files), Hire / Dev team, Graphify import.

---

## Marketplace catalog (2026-11-17)

Ported the catalog data of an earlier app of mine into `LaunchpadCore` as plain Swift data, so the Marketplace UI
(Apps / Skills / Roles / Teams) only has to render it. No UI changes in this phase.

### What was built
- **Roles** (`CatalogRoles.swift`, `Hire.swift`): 27 new `HireTemplate`s plus the existing 8 dev-team ones = 35, in 12
  departments (`HireCatalog.categories`). Old pun names were replaced with plain job names, an emoji and a `BotPalette`
  colour. `HireTemplate` gained `category` and `suggestedApps` (both defaulted). Six old roles were folded into the
  dev team instead of duplicated: Product Manager → Planner, Product Designer → Designer, Web Developer → Frontend,
  Code Reviewer → Reviewer, QA Engineer → Tester, DevOps Engineer → Shipper (their duties and skills were merged in).
- **Team packs** (`TeamPacks.swift`): Dev team (`#build-and-ship`), Launch team (`#launch-crew`), Content team
  (`#content-studio`), Engineering team (`#engineering`), Back office (`#back-office`), each with a lead and rules.
  `Hiring.hireTeam(_:)` hires the roles (reusing bots with the same id), creates the group, and on a re-run only
  re-hires deleted bots and puts missing members back. `hireDevTeam()` now calls it.
- **Skills** (`CatalogSkills.swift`): 41 catalog skills = the 4 starters (same text as `StarterSkills`) + 37 more.
  The old catalog's `code-review` is the existing starter. `SkillStore.install(_:)` writes SKILL.md;
  `installIfMissing(_:)` keeps your edits.
- **Apps** (`ConnectorCatalog.swift`): 40 `ConnectorPreset`s in 7 categories. `ConnectorStore.install(_:settings:)`
  creates a connector with id = preset id (re-installing refreshes it in place); `ConnectorStore.storeSecrets`
  puts typed secret values in the secret store (Keychain in the app).
- **Logos**: 51 image files in `Sources/Launchpad/Resources/Logos`, bundled with `.copy("Resources/Logos")`.

### Decisions
- **Role id = slug of its name**, because `BotStore.create` makes the bot id from the name; "already hired?" checks
  and team packs rely on it (a test enforces it).
- **`HireCatalog.all` still means the 8 dev-team templates** because the current Hire page and Dev team card use it.
  The full list is `HireCatalog.roles`.
- **Hiring a role installs the catalog skills it uses** if they're missing (so a hired bot isn't missing its skills),
  and turns on suggested connectors **only if already installed**. It never installs a connector or asks for secrets.
- **Hosted apps are native `.http` connectors** (no mcp-remote) and sign in with the engines' own MCP login. Hosts that
  only speak SSE (Asana, monday.com, Intercom, Webflow, PayPal, Square) stay on `npx -y mcp-remote <url>` as stdio,
  since the http connector type is streamable HTTP only. Jira & Confluence moved to Atlassian's v2 `/mcp` endpoint.
- **GitHub** uses GitHub's hosted server (`https://api.githubcopilot.com/mcp/`) with a personal access token as a
  Keychain bearer token, instead of the deprecated npm package.
- **No secrets in args**: Supabase reads `SUPABASE_ACCESS_TOKEN` from the environment; Postgres's connection string
  (it holds a password) goes in through `sh -c 'exec npx … "$DATABASE_URL"'`. Non-secret paths (SQLite file, folder
  for "Folder access") are `settings` filled into args at install.
- Dropped: the old app's own illustrator app, and its "shared folder" wording (the filesystem preset now asks for a folder).

### Tests
106 tests (plus 2 opt-in live ones), all passing on Linux. New `CatalogTests` (12): counts and unique ids, roles well
formed (id = slug(name), palette colour, known skills/apps, notes/approval/secret rules in the text), team packs
reference real roles, presets well formed (no secret placeholders in args), every logo file exists, no old-brand or
dog wording anywhere, installing every skill gives a parseable SKILL.md, installing every app gives a connector that
round-trips and builds Claude/Codex config, secrets stay out of connectors.json, hiring a role, and hiring every team
pack twice is idempotent (and repairs a deleted member).

### Known gaps / next
- Docs URLs and the SSE/v2 endpoints were taken from the vendors' published docs as I knew them, not re-checked live here.

### Phase 7: Memory (ported from an earlier app's memory system)
- **MEMORY.md** replaces notes.md as each bot's memory: short `- ` lines under topic headings (Preferences, Decisions,
  People, Projects, How I work, Notes). New bots get a MEMORY.md starter; the default instructions, Hire templates and
  Launchpad's rules (`LaunchpadProtocol`) point bots at it. `MemoryStore.importNotesIfNeeded(bot)` moves an existing
  notes.md in once (under `## From notes.md`; the empty starter adds nothing), keeps the original in
  `.launchpad/memory/bots/<id>/notes-imported.md`, and rewrites `./notes.md` → `./MEMORY.md` in CLAUDE.md/AGENTS.md.
- **MemoryBook** (pure): parse/write topics, merge facts (duplicates skipped by normalised word overlap, a fact that
  extends an old line replaces it), a 12 KB cap that only limits a review's own growth (oldest review-topic lines are
  folded into "Earlier: …" lines; your intro and own headings are never touched), secret redaction/`containsSecret`
  (keys, tokens, JWTs, cards, "password is …", logins), tolerant JSON parsing of the model's reply, and
  `applyChanges` (re-applies a change onto a newer file: used by Undo and by the editor's Save).
- **Never overwrite what we can't read**: a MEMORY.md that isn't UTF-8 (or UTF-16 with a BOM) is reported
  `.unreadable` and no review, edit or import writes to it.
- **Versions**: every app write keeps the version before it (and what it wrote) in `.launchpad/memory/bots/<id>/history`
  (10 kept, plus any a live "Memory updated" notice points at), outside the bot's folder so bots don't see them.
  Undo for one review takes back just its lines; "Undo last change" walks back one app change at a time; both keep
  lines the bot wrote itself since. Reviews are logged in `.launchpad/memory/updates.json`; the update id doubles as the
  id of the chat notice, so `Models.swift` needed no new field.
- **Background review**: `MemoryReviewSchedule` is a pure value (clock passed in): a chat is due 10 quiet minutes after
  its last activity, or straight away after `requestPass` (compact / new thread); one pass at a time; 8 passes per bot
  per day (local day); after an engine failure that bot backs off 30 min, doubling to 8 h; a broken-JSON reply retries
  once, then counts as reviewed; first review of an old chat only looks at the last day; less than 40 characters of your
  own writing costs no model call. `MemoryReviewer` saves it to `.launchpad/memory/review.json`, runs the pass via an
  injected engine (`MemoryReviewer.engine(using: EngineRunner)` in the app, a fake in tests) and applies it.
- **The pass**: Claude bots use `haiku` with `--tools ""` and `--strict-mcp-config` (no connectors); Codex bots use
  their own model with `-c model_reasoning_effort="low"`, read-only sandbox. No session kept, scratch folder, transcript
  redacted before it's cut (10 k chars, newest kept), at most 8 facts.
- **Shared files changed** (kept minimal): `RunOptions` gained `quiet` and `reasoningEffort` (EngineCommand.swift);
  `LaunchpadPaths` gained `memoryMD` and `memoryData`; BotStore's `Instructions` (`memoryTemplate`,
  `pointingAtMemory`, MEMORY.md wording), Hire's and LaunchpadProtocol's memory line.
- Not ported: a "Learn from chats" field on `Bot` (kept as a per-bot switch in review.json instead, so bot.json is
  unchanged), local-model engines (Launchpad has none), and a global MCP opt-out for Codex (its exec mode has no
  switch; the pass is read-only there).
- Tests: 59 new (153 total, 2 opt-in live skipped): merge, redaction, size cap (including 1 MB files), versions,
  encodings, Undo, editor save/add/edit/delete, notes import, schedule (idle, budget, back-off, one at a time,
  persistence), the run flags, and the reviewer end to end with a fake engine and clock.
- The macOS app still has to wire it in (AppModel timer, notices with Undo, a memory section in the bot editor).

### Phase 7: Safety core (permissions, guard, sandbox, undo)
Core only (`Sources/LaunchpadCore/Guard`, `Sources/LaunchpadCore/Safety`); the app's UI and wiring come next.

- **Permissions per bot** (`BotRules`, saved in bot.json as `rules`): six categories, each Ask / Allow / Never:
  send or post, delete, spend, change code or shared systems, commands outside its folder, use your Mac.
  Defaults: Ask for all but "commands outside its folder" (Allow). "Always allow" is per category and tool, never for
  the Terminal, and Never always wins. Each bot can add its own "change" commands (regular expressions), replacing
  hard-coded company tools. `PermissionLevel` stays: it still sets Claude's permission mode and Codex's sandbox.
- **The guard** (`ShellParser`, `GuardEngine`, `GuardHook`): reads shell lines properly (splits on ; & && | ||, looks
  inside $( ) and backticks, unwraps env / sudo / xargs / nohup / bash -c / eval, follows cd), finds delete targets
  (rm, find -delete / -exec rm, rsync --delete, git clean, code that deletes in python/node/ruby/perl/osascript),
  paths outside the bot's folders, and sorts MCP tools by their verbs. Deletes inside the bot's own folder are free
  (undo covers them). Locked skills, Launchpad's data folder (rules, answers, grants, snapshots, skill locks) and every
  Claude Code settings file can never be written, in any spelling. It fails closed: unreadable rules or input mean no.
  Launchpad's old "deploy" kind is now part of "change".
- **Approval handshake**: the hook now waits for your answer (Biscuit Bots' design) instead of blocking and asking the
  bot to post `[[approve: …]]`. It writes `.launchpad/requests/<chat>-<run>.approval-<id>.json`, the app shows an
  Approve / Decline / Always allow card and writes `.launchpad/answers/<id>.answer`, and the tool call goes ahead
  without the bot ending its turn. Answers live where no bot can write, so a bot can't approve itself. Up to 570 s;
  a timeout or a stopped bot leaves an `.expired` marker. The older chat flow still works: with no `--ask`, the hook
  blocks with the `[[approve: …]]` instruction, and a 15-minute session grant lets Ask actions through.
  Hook settings: matcher "*", timeout 600, `disableAllHooks: false`, and `"sandbox":{"enabled":false}` under our sandbox.
  `launchpad-guard --approvals <dir>` (the old Bash/MCP-only guard) is unchanged.
- **Rules file** at `.launchpad/rules/<bot-id>.json`, outside the bot's folder, 0444 in a 0555 folder between writes.
- **Sandbox** (`BotSandbox`): an SBPL profile for `sandbox-exec` that protects the app bundle, `.launchpad` (except
  `requests/` and `scratch/`) and Claude settings files; locked down adds no network except localhost, no lsopen or
  Apple Events, no shell profiles / LaunchAgents / cron. `RunOptions.sandboxProfile` → `EngineInvocation.launch(executable:)`
  wraps the engine. Codex is wrapped only when it runs without its own sandbox (they can't nest).
- **Codex mapping**: full access with commands-outside Ask/Never or delete Never → workspace-write (network on);
  locked down → workspace-write, no network. The rest goes in its instructions (`BotRules.codexNote`).
- **Site gateway** (`SiteGateway`): a tiny proxy on 127.0.0.1 so locked-down bots can reach their engine and listed
  sites (CONNECT tunnels for https, forwarding for http, per-run token). Host names only; no inspection or logging.
- **Undo** (`Snapshots`): a private git store per bot (`.launchpad/snapshots/<bot-id>.git`, work tree = bot folder),
  snapshot before a reply, list changed files after, undo restores changed and deleted files and removes new ones.
  Instructions, notes.md, bot.json, engine folders and build output are left out.
- **Secrets**: `SecretStore.read(_:)` returns found / missing / failed; existing stores get a default.

Tests: 139 (plus 2 opt-in live ones). The 186 Biscuit Bots guard self-checks are now XCTest cases (`GuardEngineTests`),
with Biscuit-only ones swapped for generic ones; plus the hook and handshake end to end, rules file, settings JSON, run
options, Codex mapping, sandbox profiles (kernel test on macOS only), snapshots with real git, secrets and the gateway.

### Phase 8: Chat tools and chat features (ported from an earlier app)
Core only (`Sources/LaunchpadCore/Chat`, new executable `launchpad-chat`); the macOS app wires it in next.

- **`launchpad-chat`** MCP server (stdio JSON-RPC; logic in `ChatToolsServer` so it's tested in-process). Tools:
  create_routine (checked with `RoutineRequests`, target fixed to the chat's bot or group), list_routines, ask_user,
  share_plan (waits for Start / Cancel / your words; with a countdown, silence means start; otherwise 570 s then "don't
  start"), react, send_gif, start_poll, vote, use_app / done_with_app (shared claims, 15 min expiry, `flock`).
  Settings come as flags (`--actions … --routine-target …`) or `LP_*` variables; `ChatToolsRun.connector(executable:)`
  passes them as flags, so it goes through `MCPConfig` like any stdio connector and needs no Runner changes.
  `ChatToolsSetup.allowingChatTools` adds `mcp__launchpad_chat` to Claude's `--allowedTools`.
- **Files**: `.launchpad/requests/chat/<run>.actions.jsonl` (one `ChatAction` per line; `requests/` is writable from
  the sandbox), plan answers in `.launchpad/answers/chat/<run>.plan` (app only, so a bot can't start its own plan),
  claims in `.launchpad/scratch/app-claims.json`. `ChatActionReader` tails the file during a run;
  `ChatActionApplier` turns actions into changed messages, reply extras (GIF, poll, plan, questions), GIF searches and
  routines. `ChatTokens` keeps the text fallback (`[react: 🎉]`, `[gif: …]`, `[poll: Q | A | B]`, `[vote: 2]`).
  The legacy guard (`RiskClassifier`) no longer asks about `mcp__launchpad_chat__*`; the permission guard needs
  `trustedServers: ["launchpad_chat"]`.
- **Chat features**: `ChatMessage` gained optional `reactions`, `pinned`, `saved`, `edits` (history), `deleted`,
  `attachments`, `forwardedFrom`, `gif`, `poll`, `plan`, `questions` (old JSONL still decodes). `ChatOps` does
  reactions, pin, save, edit, delete (tombstone), forward, polls, plan and question answers; `ChatStore.update` saves
  by appending (latest wins). `GiphySearch` (key `giphy.API_KEY` in the Keychain) builds the URL and parses replies.
  `TextPacing` splits short replies into texts. To-do lists are left to the runners work (no `todoList` field).
- **Collab**: `ActivityFeed`; team notes in `~/Launchpad/Shared/TEAM.md` (one page for every bot, decided over
  per-group files because groups already have SUMMARY.md); `DirectHandOff` (`@id: …` lines in a 1:1 chat, answer goes
  back to the chat's bot, hop limit); `ReviewRequest`; `Huddle` (a message, then `askEveryone()`).
- **Drafter** (`BotDrafter`): name, role, instructions, emoji and a `BotPalette` colour from one line, via
  `EngineCommand.oneShot`. **FileMentions** / **StepLabel**, **Attachments** (copy into `workspace/Inbox`, "name 2.ext"),
  **SavedPromptsStore** (`.launchpad/saved-prompts.json`), **ChatExport** (Markdown), **QuickSearch** (⌘K ranking).
- Not ported: stickers, phone hang-ups, link previews (UI), image drop decoding (AppKit), per-bot plan wait (a `Bot`
  field; an app setting for now).
- Tests: 45 new (316 total, 2 opt-in live skipped): JSON-RPC handshake and every tool in-process, plan wait with a
  fake clock, claims, routines, config, reader, applier, the guard exemption, and the built binary run once with a
  scripted stdin.

### Phase 9: Runners & conversation features (ported from Biscuit Bots)
Core only (`Sources/LaunchpadCore`); the app's wiring and UI come next (integration notes below).

- **Local models** (`Runner/LocalModel.swift`): new `BotEngine.local` (Ollama, LM Studio or any OpenAI-compatible
  server). `Bot.localBaseURL` (nil = `http://localhost:11434/v1`; `localhost:1234` style input is normalised).
  `EngineCommand.invocation` builds a `LocalModelRequest` (in `EngineInvocation.local`) from the bot's CLAUDE.md, a
  "you have no tools" note, the chat so far (`RunOptions.history`, newest 24k characters, other bots named in
  groups) and the prompt. `EngineRunner` POSTs `{base}/chat/completions` with `stream: true` through URLSession
  (FoundationNetworking on Linux), reads SSE deltas (or a whole JSON body if the server ignores `stream`), and Stop
  cancels the request. Plain-English errors: server not running ("Start Ollama…", with `ollama serve`), model not
  downloaded (`ollama pull <model>`), wrong address, chat too long. Local servers bypass proxies.
- **Backup brain** (`Runner/Recap.swift`): `Bot.backup: BotBrain?` (engine + model). `BackupPolicy.retryBrain` says
  retry only after a usage-limit failure, once, and only on something different; `Bot.running(on:)` swaps the
  engine for one turn; `BackupPolicy.prompt` adds a recap (a local backup gets the chat as history instead).
- **Recaps** (`ConversationRecap`): one builder for every "this model hasn't seen the chat" case: no session
  (Compact, Branch, lost session, backup) → recent 12 messages in front; a session that missed messages
  (`unseenAfter`) → just those. Notices, failed and half-written replies are left out.
- **To-do list** (`Runner/Progress.swift`): `RunEvent.todos([TodoItem])` from Claude's TaskCreate / TaskUpdate (the
  task number comes from the tool result) and TodoWrite, and Codex `todo_list` items (now also `item.updated`).
  `MessageBuilder.todos` holds the live list (not saved in `ChatMessage` yet).
- **Context meter**: `RunEvent.context(ContextUsage)`. Claude: each call's input (incl. cached) from `assistant`
  usage, window from the result's `modelUsage.*.contextWindow`. Codex: `CodexSessionLogs.context(threadId:)` reads
  Codex's own count (`last_token_usage`, `model_context_window`) from its session log, because `turn.completed`
  usage is the whole session's running total. Local: the server's `usage` when it sends one.
- **Codex usage from session logs** (`CodexSessionLogs.usageReport()`): newest `~/.codex/sessions/**/*.jsonl` with a
  `token_count` `rate_limits` (used_percent, window_minutes, resets_at) → `UsageReport(engine: .codex, windows:)`
  named five_hour / seven_day like Claude's. `UsageSnapshot.codexWindows` (optional, old usage.json still loads).
- **Codex home** (`Runner/CodexHome.swift`): one Launchpad CODEX_HOME (Application Support/Launchpad/codex-home,
  outside ~/Launchpad so our sandbox doesn't block Codex's writes) with everything linked to ~/.codex except
  config.toml, which is your config minus `[mcp_servers.*]`. So a Codex bot only gets its own connectors (Codex
  has no strict-MCP switch) but keeps your model/provider/profile settings. A sign-in Codex saved over our link is
  copied back to ~/.codex. Shared rather than per bot: everything per bot is passed with `-c` anyway.
- **Steering & batching** (`Runner/Steering.swift`): `TurnQueue` (per chat). Writing to a busy bot in a 1:1 chat
  steers (stop the run, next turn carries on with a "don't start over" note); otherwise messages queue and become
  one merged turn (teammates first, yours last). A run stopped before its session existed re-sends the first message.
  `settleInterrupted` keeps a cut-short reply as done (or drops it if empty).
- **Threads** (`Threads.swift`): `ThreadStore` keeps earlier conversations in `chats/threads/<chat>/` (`index.json`
  + `<thread>.jsonl`). New thread (archive messages + sessions, start empty), Compact (keep messages, clear
  sessions → recap next turn), Branch from a message (new chat with messages up to it, no sessions), reopen, delete,
  and per-bot `unseenAfter` marks. `ChatStore.loadAll` ignores the folder.
- **Side questions** (`Runner/SideQuestion.swift`, `RunOptions.forkSession`): Claude `--resume <id> --fork-session
  --session-id <new> --no-session-persistence`; Codex `codex exec fork --json --ephemeral … <id> -`. Read-only, no
  session kept; without a session (or for a local bot) a fresh run with a recap. Verified live: Claude Code 2.1.326
  forked a haiku session (new id, remembered the earlier context; `--session-id` with `--fork-session` works);
  codex-cli 0.169 `exec fork` accepted the flags and started a new thread (`thread.started`) from a copied session
  (no sign-in here, so no reply).
- Fixtures: `claudeTaskRun` is trimmed real output (Claude Code 2.1.326, haiku, TaskCreate/TaskUpdate). TodoWrite
  isn't offered by 2.1.326, so it's tested on the tracker directly. The Codex `token_count` and `todo_list` lines
  are written from codex-cli 0.169's event shapes (no signed-in Codex to capture from).
- Not ported: Biscuit's per-thread session keys (Launchpad already keeps sessions per chat), voice-call recaps,
  routine run threads, and a local API key setting in the UI (`RunOptions.localAPIKey` is ready for a Keychain value).

Tests: 315 (plus 2 opt-in live ones). New `LocalModelTests` (16, including a fake HTTP server: streaming, non-streaming,
missing model, nothing listening, Stop) and `ConversationFeatureTests` (25).

### App integration: safety, routines and work
The macOS app now uses the safety, routines and work cores. New files: `SafetyViews.swift`, `RoutineViews.swift`
(the routine list and editor, moved out of LibraryViews), `WorkViews.swift` (Tasks and Workflows) and
`AppModel+Work.swift`.

**Safety**
- **Per-reply guard** (`AppModel.prepareRun`): each Claude reply gets its own run id. The bot's rules file is written
  (`GuardRulesFile`, including locked skill folders and the Settings choice) and `RunOptions.guardHook` is set with an
  `--ask` base for that reply. Bots are told about live approvals (`LaunchpadProtocol.text(liveApprovals: true)`).
  If the helper is missing or the rules can't be written, a bot with custom rules or a locked skill doesn't run
  ("Couldn't start the safety check, so … didn't run."). Other bots fall back to the older `--approvals` guard as before.
- **Live approval cards**: while a reply streams, the app checks the inbox every 0.5 s. New cards appear in the reply
  with the category and the readable tool name shown big, then the details. You can Approve, Decline, or pick Always
  allow (only shown when the card offers it, and not for writes when the bot is locked down or the Settings switch is off).
  Always allow saves the bot, rewrites its rules file and answers any other waiting cards with the same
  category:tool. Cards whose key is already always allowed are answered by themselves. When the reply ends, the
  inbox is closed and cards still waiting show as expired. Cards are saved on the reply (`ChatMessage.liveApprovals`).
  The older `[[approve: …]]` card still works.
- **Sandbox**: when `sandbox-exec` exists, every bot runs inside `BotSandbox.profile()`. Codex is only wrapped when it
  runs without its own sandbox. A locked-down bot refuses to run when there's no sandbox.
- **Site gateway**: locked-down bots get a per-reply gateway token (their own sites, plus their engine's and
  connectors'), their proxy environment, and a line in their instructions. The token is revoked when the reply ends.
  If the gateway can't start, the bot doesn't run.
- **Codex**: `bot.rules.codexNote(lockedSkills:)` is added to its instructions.
- **Undo**: before each reply the bot's folder is snapshotted off the main thread. Afterwards the changed files are
  saved on the reply (`snapshot`, `changedFiles`). A "Changed N files · Undo" bar asks you to confirm, lists the
  files, restores them, marks the reply `undone` and posts a notice. Undo is refused while that bot is working.
  `Snapshots` is created in the background at launch because finding git can be slow. Without git, Undo is off.
- **Keychain**: `KeychainSecretStore.read` returns found / missing / failed, using the Keychain's own message when it fails.
- **UI**: in the bot editor, Permissions (Ask/Allow/Never per category), an Always allowed list (removals survive cards
  answered while the editor was open, via `BotRules.merged`), your own "change" commands (bad regexes are flagged and
  dropped on save), and Lock-down with its sites (engine and connector sites are shown read-only). Skills have a
  Lock toggle, which rewrites every bot's rules file. Settings has the "Always allow for sends, deletes, spending and
  changes" switch (`alwaysForWrites`, stored in UserDefaults), plus sandbox and undo status.
- `ChatMessage` gained the optional `liveApprovals`, `snapshot`, `changedFiles` and `undone` fields, and the new
  `LiveApproval` type. Older JSONL still decodes (test added).

**Routines & work**
- **Routine editor**: covers every trigger (daily, weekly, hourly, every…, once, a new file, a web address). It shows
  the next run, has "If missed while closed, run once when you're back" (catchUp, clock triggers) and "Each run in
  its own chat" (ownChat), a missed-runs banner with Run now / Skip, and a warning when the folder is missing.
  Web address routines show their address, a secret you can show, hide or copy, a curl example, New Secret
  (with confirmation), and Try again if the Keychain refuses. Saving goes through `preparedForSave(stored:)`.
  Deleting a routine forgets its secret.
- **Timer**: every 20 s, `RoutineSchedule.tick` runs (due, catch-up with a notice, and missed runs that get a notice
  plus the banner), then `workflowEngine.reloadWorkflows()` and `startDue()`, then the listener sync. Folder routines
  are checked every 3 s with `FolderTriggers.poll`, which replaces `NewFileWatch`. `fire` follows the notes: it uses
  `runMessage(payload:)`, own-chat or the routine's chat, `markRan` (deleting old run chats) and logs the run.
- **Web address listener**: `LoopbackHTTPListener` on 127.0.0.1:8791 runs only while an enabled web address routine
  exists. Secrets are cached from the Keychain. If the port can't be opened, the routine shows the problem and
  Launchpad tries again on the next tick.
- **Workflows**: `AppModel` is the `WorkflowStepExecutor`. Bot steps run in a "🔁 <workflow>" chat with that bot or
  group. They wait for the chat to be free, and stopping or a timeout stops the chat. A group's replies are joined as
  "Name: text". `finishedReply` lets a resumed run use a reply that already came in. Approval steps bounce the Dock
  icon and wait in Tasks. Output steps post a "📤" notice in the target's chat.
- **New sidebar section "Work"** with Tasks, Workflows and Routines:
  - **Tasks**: send a task to a bot or group. It goes to the everyday chat, or a new chat if that one is busy.
    Each task shows its status (Waiting, Working, Needs you, Done, Didn't finish) and its replies. Approval tasks
    have Approve / Decline, and you can dismiss tasks. The sidebar badge counts tasks that need you.
  - **Workflows**: a list plus an editor (name, on/off, a schedule using clock triggers only, and steps of every
    kind with their target, timeout, match and save-to-file settings; steps can be reordered). It also has
    Run / Stop, a resume banner after a quit, a Runs tab with each step's result, and a History tab with the whole
    run log.

**Decisions**
- The rules file is per bot, so it's always written with *every* group folder the bot is in as an extra root (not just
  this chat's). Otherwise a solo chat and a group chat running at once would keep rewriting each other's file.
- `FolderTriggers.prime` runs at launch, and on an editor save only when the folder is new or the routine was just
  switched on. Priming a folder that's already watched would swallow files that have arrived but not yet been reported.
- Core change: `WorkflowEngine.record(_:)` adds routine runs to the history. Using `store.appendLog` from the app
  would be overwritten by the engine's next save of its own copy (test added).
- Missed-run notices go to the routine's latest chat. If it has none, they only show as the banner.

**Not done / left out**
- `create_routine` for bots (`RoutineRequests`) is still for later (via MCP).
- No `.workflows` area in `FolderWatcher`. Workflow files are re-read on each 20 s tick instead.
- Approval steps don't send a system notification (that needs UserNotifications permission in a signed app). The Dock
  bounces and the Tasks badge shows.
- `trustedServers` is always empty (there's no UI for it yet).

Tests: 2 new (old chat lines decode and the safety fields round-trip; routine runs recorded through the engine
survive its saves). 276 in total, all passing on Linux. The app is built and bundled by the macOS CI.

### App integration: chat tools, chat features and runners
The macOS app now uses the Phase 8 and Phase 9 cores. New files: `AppModel+Chat.swift` (chat tool actions, cards,
message operations, attachments, export, ⌘K, drafter, team notes, threads, side questions, Codex usage) and
`ChatFeatureViews.swift` (reactions, GIFs, plan / question / poll cards, file chips with Quick Look, to-do list,
message menu, pinned bar, saved messages, quick switcher, context ring, thread menu, past threads, activity feed).

**How a reply runs now** (`AppModel.runBotTurn`, split into `prepareRun`, `streamRun` and `finalMessage`)
- `prepareRun`: agent bots get a `ChatToolsRun` for the reply (actions file prepared, `launchpad-chat` added to their
  connectors when it's bundled next to the app, `ChatToolsSetup.allowingChatTools` on Claude's `--allowedTools`), the
  chat tools instructions, `TeamNotes.teamLine` and `paths.shared` as an extra folder. The guard rules file now has
  `trustedServers: ["launchpad_chat"]` and `Shared/` as a root, so react / send_gif / share_plan and TEAM.md edits
  don't ask. Codex runs get `CodexHome().environment()`. Local bots get the chat as `history`, bot names, and an
  optional API key from the Keychain (`local-model-api-key`), and no guard, sandbox, chat tools or undo snapshot.
- `streamRun`: one poller every 0.5 s collects approval cards and reads the actions file (`ChatActionReader`), applied
  with `ChatActionApplier`: reactions / votes on earlier messages are saved, GIF searches go to GIPHY (first result),
  `create_routine` requests are saved for this chat's bot or group with a notice, and the reply's cards show live.
  A plan whose countdown runs out shows as started. The `.context` event fills the header's context ring.
- `finalMessage`: approval cards expire, the to-do list is saved on the reply (`ChatMessage.todos`), the text
  fallback (`ChatTokens`) is applied, extras are merged and the run's files are cleaned up.
- 1:1 chats: every agent turn goes through `ConversationRecap.prompt` (no session → recent chat in front; missed
  messages after a backup turn → just those), and a finished turn clears `unseenAfter`. The session-lost retry gets
  the recap the same way. Local bots never get a recap (they get the whole chat as history).
- Backup brain: after a usage-limit failure, `BackupPolicy.retryBrain` → notice, one turn on `bot.running(on:)` with no
  session and `BackupPolicy.prompt`; its session is never saved; the main session gets an `unseenAfter` mark.
- Replies in 1:1 chats are paced with `TextPacing.splitIntoTexts` (a typing indicator between parts). Group replies
  aren't split, so hand-off and summary text stays in one message.
- After a Codex turn, `CodexSessionLogs.context(threadId:)` (off the main thread) updates the ring, and usage is
  refreshed; a timer also refreshes Codex usage every 2 minutes. The sidebar shows `codexWindows` like Claude's.

**Steering and queueing** (`TurnQueue` per 1:1 chat)
- Send stays enabled while a bot works. In a 1:1 chat, writing to the busy bot steers it: its run is cancelled (Stop
  keeps the session), the cut-short reply is kept with `settleInterrupted` (or dropped if empty), and the next turn
  carries on with your words. Messages written while a teammate or reviewer is answering wait and are merged.
  In a group, a message written while the group works is saved and the group runs again when it's free.
  Routines, workflows and buttons still wait for a free chat. Stop clears the queue.
- `startSolo` loops: the bot's turn, then 1:1 hand-offs (`DirectHandOff`: notice, helper turn, answer back to the chat's
  bot, hop limit; skipped when you've written meanwhile), then the next queued turn.

**Chat features (UI)**
- Cards: plan (Start / Cancel, countdown from Settings → Chat → Plan cards; Start on a reply that has ended sends
  "Go ahead with the plan."), questions (tappable options, multi-select, your own words; group answers @mention the
  asker), polls (vote, counts, voters, bots' reasons; voting in a bot's poll tells it), GIFs (animated via NSImageView).
- Right-click a message: React, Pin, Save for Later, Copy Text, Edit (your messages; earlier versions kept), Forward to
  any chat (that chat's bot or group answers), Ask for Review (another bot, same chat, no hand-offs), Branch from Here,
  Delete ("This message was deleted"). Reactions show under messages; click one to add or remove yours.
- Pinned bar above the messages (click to jump), Saved messages sheet (chat list toolbar, ⇧⌘S), ⌘K quick switcher
  (chats, bots, groups, pages, actions and message text, arrow keys + Return).
- Composer + menu: Attach Files, Send a GIF (GIPHY key in Settings), Start a Poll, Ask on the Side (1:1), Saved
  Prompts (use / save what's typed / remove). Files can also be dropped anywhere on the chat; they're copied into the
  Inbox and listed in your message. Huddle replaces "Ask everyone" in groups (`Huddle.message` + started notice).
- Header: Thread menu (New Thread, Compact, Branch from Here, Past Threads… with reopen / delete and a read-only peek),
  context ring with a Compact button when it's nearly full, Export (Markdown via a save panel).
- Bot replies: to-do list above the steps, steps labelled with `StepLabel`, mentioned files as chips (Quick Look),
  side questions and answers marked "Side question". Activity popover in the chat list toolbar (`ActivityFeed`).
- Bot editor: engine picker with Local model (server address with Ollama / LM Studio presets; model required), Backup
  brain (engine, model, address), and agent-only sections (permission, skills, connectors, permissions, lock-down)
  hidden for local bots. New Bot sheet: "Describe your bot" → `BotDrafter` (an agent engine you have) fills name,
  role, emoji, colour and instructions. Settings: Local model (Ollama status, Start Ollama, API key), Chat (plan
  wait, GIPHY key), Team notes editor (TEAM.md, created from the template at launch). Sidebar: the local engine row
  only shows once a bot uses it ("Ollama found" / "server needed").

**Core changes**
- `ChatMessage.todos: [TodoItem]?` and `ChatMessage.isSide: Bool?` (optional; old JSONL still decodes, test added).
- `GroupPrompts` uses `ChatOps.contextText`, so group bots see GIFs, polls, files and forwards.

**Decisions**
- The chat-tools instructions are added even when the server isn't bundled (`swift run`), since the text fallback
  (`[react: 🎉]` …) still works there.
- Side questions run as live runs flagged `isSide`: they show in the chat and get approval cards, but don't make the
  chat busy, never save a session and have no chat tools.
- The plan-wait setting is app-wide (UserDefaults `planWait`), as in the core notes.

**Not done / left out**
- Answering a question card while the bot is still running sends your answers as a new message (which steers it).
- GIFs a bot asks for need the GIPHY key; without it they're skipped quietly.

Tests: 1 new (to-do list and side flag round-trip; old lines decode). 360 in total on Linux, all passing. The app is
built and bundled by the macOS CI.

## Phone link and iOS app (2026-11-17)

Ported Biscuit Bots' phone link and iPhone app. The bots keep running on the Mac; the phone is a remote for chats.

### What was built

**Core (`LaunchpadCore/PhoneLink.swift`, Linux-tested)**
- `PhoneLinkServer`: HTTP on port 8790 on every interface, using `LoopbackHTTPListener`, which now takes
  `interface: .all` (the web address routines still use the loopback default). Routes: `/hello` (no token),
  `/pair`, `/rev`, `/state`, `/messages`, `/send`, `/side`, `/answer`, `/read`, `/stop`. BB's `/avatar` dog
  endpoint is gone: bots and chats carry their emoji and colour instead.
- Request handling is pure: the server calls an injected `PhoneLinkBridge` (the app, or a fake in tests) for a
  `PhoneSnapshot` (bots, groups, chats, messages including streaming replies, who's working, read marks) and for each
  action. `PhoneMapper` turns the snapshot into the phone's JSON (`PhoneState`, `PhoneChat`, `PhoneMessage`).
- `/rev` is a stable FNV-1a fingerprint (not `Hasher`, which is seeded per run) of the state plus the tail of each
  chat: streaming text, steps, reactions, answered questions and approval cards all move it.
- **Pairing**: a 6-digit code (ASCII digits, spaces/dashes ignored, constant-time compare). A used code changes.
  After 5 wrong codes in 5 minutes pairing is refused (429) and the code is replaced, so one code never gets more
  than 5 guesses.
- **Tokens**: 32 random bytes per phone, stored in the SecretStore (`phone.<device id>.token`, the Keychain in the
  app). `~/Launchpad/.launchpad/phones.json` only holds names and dates. Every request compares the given token with
  every paired token in full (`WebhookAuth.constantTimeEquals`). Remove a phone and its token stops working at once.
  At most 20 phones.
- Requests with `Origin` or `Sec-Fetch-Site` (browsers) are refused, so a web page can't pair or guess.
- `/answer` takes a question card (`message` + `answers`), an `[[approve: …]]` card (`message` + `approve`) or a
  live guard card (`card` + `decision`: approve, deny, always). `/send` refuses a working chat with 409 instead of
  dropping the message; `replyTo` quotes the first line of that message.

**Mac app (new files only, plus two marked hooks)**
- `PhoneLinkController.swift`: starts and stops the server, publishes it with `NetService` as
  `_launchpad._tcp` (TXT: host = the Mac's `.local` name, port, v), the pairing code, paired phones, and the Mac's
  IPv4 addresses (Wi-Fi first, Tailscale 100.x last) for typing in by hand. Off until switched on.
- `AppModel+Phone.swift`: `AppPhoneBridge` (main actor, weak model). Sending goes through `AppModel.send`;
  approvals through `respond(to:)` and `answerApproval`; Stop through `stop`. Question cards are answered with
  `ChatOps.answer` (in a group the asking bot is @mentioned), marking the card answered. Side questions ask the
  bot (or a group's lead) from a read-only fork of its session (`SideQuestion.invocation`, `quiet`: no tools, in the
  sandbox when available); the question and the 💭 answer appear in the chat. Locked-down bots refuse side
  questions for now. Read marks live in UserDefaults; the chat open on the Mac counts as read while you look at it,
  and replies from before the switch was first turned on aren't unread.
- `PhoneSettingsView.swift`: Settings › Mobile with the switch, status, pairing code and New code, addresses, and
  paired phones (last seen, Remove with confirmation).

**iPhone app (`iOS/`)**
- `LaunchpadPhone` target, bundle id `app.launchpad.phone`, iOS 17, display name Launchpad. Ported from BB's app:
  pair (Bonjour list or typed address, then the code), chat list (All / Unread / Bots / Groups, search), chat
  (markdown, steps, typing, reply, Stop). New: question cards with choices, approval cards (Approve / Decline /
  Always when allowed), and sending while a bot works becomes a side question. The token is in the iPhone's Keychain.
- No MabryPro fonts or Biscuit assets: system fonts, emoji avatars on the bot's colour, an SF Symbol on the pair
  screen, no app icon yet, and a placeholder blue accent kept in `Theme.swift` for the restyle.
- `project.yml` (XcodeGen) and a checked-in `LaunchpadPhone.xcodeproj` with a shared scheme. CI job `ios`
  (macos-15) builds the checked-in project, then generates one from `project.yml` and builds that too.

### Decisions
- The phone link reuses the POSIX listener instead of `NWListener`, so the same server is tested on Linux with a real
  socket. Bonjour stays in the app (`NetService`).
- Pairing is open whenever the switch is on, as in BB; the rate limit and code rotation keep guessing impractical.
- Plain HTTP on the LAN, as in BB: tokens are long and per phone, but anyone who can sniff the Wi-Fi could read
  traffic. Fine for a home network or Tailscale; TLS would need a certificate the phone trusts.

### How to try it
1. Mac: Launchpad › Settings › Mobile › switch on "Chat from your iPhone". Allow incoming connections if macOS asks.
2. Open `iOS/LaunchpadPhone.xcodeproj` in Xcode (or `cd iOS && xcodegen generate`), pick your team under Signing &
   Capabilities, and run on your iPhone (or the simulator). Allow Local Network access.
3. Pick your Mac (or type an address from Settings), type the 6-digit code.
   Debug builds also accept `-autopair http://<mac>:8790 <code>` as launch arguments.

### Not done
- No push notifications (the phone polls `/rev` every second while open).
- Attachments, reactions, polls and plan cards are shown read-only (or not at all for plans) on the phone.
- Side questions don't run for locked-down bots (they need the site gateway set-up that `prepareRun` keeps private).

Tests: 15 new in `PhoneLinkTests` (pairing and token storage, lock-out and code rotation, auth and browser refusal,
revoke, state mapping with unread and typing, revision changes, messages with cards and questions, deleted
messages, send with quote and busy/oversize/unknown, answer routing, a real socket). 374 in total, all passing on Linux.

## Final round: Mac features and computer use (2026-11-17)

Ported the remaining Mac features from Biscuit Bots (`QuickAsk.swift`, `MenuBarContent.swift`, `OfficeView.swift`,
`PopOut.swift`, `TopBar.swift`'s history, `Core/Awake.swift`, `Core/ComputerUse.swift`), adapted to Launchpad: no
Biscuit names, no dog art or office props (cards with the bots' emoji avatars), the brand template icon in the menu bar.
Left out on purpose: voice (dictation, calls, read-aloud), the notch Island, the updater and recovery, FigmaInbox.

Before that, the macOS build on `main` was checked: the failure the previous worker stopped on (`live` / `messages`
setters in `AppModel+Chat.swift`) was already fixed on `port/app-integration` (its CI run built, tested and bundled),
and the chat/runner wiring matches the integration notes (chat tools, cards, message actions, attachments, export, ⌘K,
drafter, team notes, hand-offs, huddles, pacing, file chips, step labels, local models, Codex home, recaps, backup,
to-dos, context ring, Codex usage, threads, side questions, steering).

### What was built

**Core (`LaunchpadCore`, Linux-tested)**
- `Desktop/ComputerUse.swift`: where Cua Driver lives (`~/.local/bin`, `CuaDriver.app`, Homebrew, your PATH), the
  installer command, the private socket (`<tmp>/launchpad-cua/driver.sock`), the "computer" MCP connector
  (`/bin/sh -c 'wait for the socket; exec cua-driver mcp --socket …'`), `allowingComputer` (adds `mcp__computer` to
  Claude's `--allowedTools`, so a call the guard lets through isn't refused by Claude Code), `Blocker` (why a bot can't
  use the Mac on this reply: switched off, not Claude, locked down, Never, no guard, no driver, no Accessibility, no
  Screen Recording, driver failed) and the bot's instructions (background only, session label, claim apps first).
- `AppClaims`: reads `.launchpad/scratch/app-claims.json` (written by the chat tools' use_app / done_with_app, 15 min
  expiry) and releases a bot's claims under the same `flock` when its reply ends.
- `Bot.useComputer` ("Use this Mac", off by default; older bot.json files load).
- `Office.swift`: `Attention` (a pending approval card or `[[approve]]`, an unanswered question card, a plan waiting
  for Start; only a chat's latest message counts), `DeskState` (needs you, working, up next, free) and `WorkSummary`
  (what a working bot is doing: in-progress to-do, last step, thinking, writing), `NavigationHistory` (back/forward
  stacks with a limit) and `ReplyNotice` (notification text for finished, stuck and needs-you replies and for live
  approval cards).
- `ChatToolsSetup.allowing(_:in:)` generalises the `--allowedTools` helper.

**Mac app**
- **Office** (new sidebar page under Talk, ⇧⌘O): the list column is the live activity feed (started, each tool step
  in plain words, asked, finished, got stuck; click to open the chat); the detail is a desk card per bot with its status
  badge, what it's doing and for how long, the app it has claimed, and Watch (its live chat in its own window), Chat
  and Stop, plus the team notes (TEAM.md) with an editor sheet. Needs-you comes from live replies and the 20 most recent
  chats (loaded when the Office opens). The sidebar badge counts bots working.
- **Menu bar extra** (`MenuBarExtra`, window style): the template icon from `Resources/Brand/MenuBarIcon.png`/`@2x`
  (loaded through `AppResources`, `isTemplate = true`) with a count while bots work; the panel shows status, an "Ask
  your team" bar (Quick Ask), Working now (what each bot is doing, Stop per bot, Stop All), Needs you, recent chats,
  and New Bot / Office / Open / Settings / Quit. Switch it off in Settings › This Mac. With it on, closing the main
  window keeps Launchpad running; the main window is now a single `Window` that reopens from the menu bar or the Dock.
- **Quick Ask**: ⌃⌥B anywhere (Carbon `RegisterEventHotKey`) opens a floating, non-activating panel: pick any bot or
  group, type, Return. It goes to that target's everyday chat (like the composer, so a busy 1:1 bot is steered) and the
  reply streams into the panel; follow-ups stay in the same chat; Open Chat jumps there. Also in File › Quick Ask… and
  the menu bar. Switch the hot key off in Settings.
- **Pop-out chats**: Open in New Window from the chat header or the chat list's context menu (`WindowGroup` with a chat
  id); the Office's Watch opens the same window.
- **Back / forward**: ⌘[ and ⌘] (Go menu) and toolbar buttons, across pages and their selection (chat, bot, group,
  skill, connector, routine, task, workflow). Moves made by Back/Forward aren't recorded as new visits; deleted chats
  are dropped from the history.
- **Keep awake**: an `IOPMAssertionCreateWithName(PreventUserIdleSystemSleep)` while any chat is busy or any reply
  (side questions too) is streaming; released when everything stops or the app quits. Settings switch, on by default.
- **Notifications** (`UNUserNotificationCenter`, only inside the .app): while Launchpad is in the background, a
  notification when a chat's work ends (replied, got stuck, or needs you), when a live approval card appears, and when a
  bot asks a question card or shares a plan. Reply sends your text to that chat (`submit`, so it steers a busy bot);
  clicking opens the chat. Settings switch, on by default.
- **Computer use**: Settings › Computer use shows Cua Driver (installed path, or Install in Terminal… which opens the
  official installer in Terminal, never run silently), Accessibility and Screen Recording (`AXIsProcessTrusted`,
  `CGPreflightScreenCaptureAccess`, with buttons that ask macOS and open the right Privacy pane), whether the driver
  runs, which bots may use the Mac, and who's using which app. The bot editor has "Use this Mac" with its status and a
  Set Up… button. For each main reply of a bot with the switch on, `prepareRun` checks the blockers; if clear it starts
  Launchpad's private driver (`cua-driver serve --socket …`, restarted if it died, not retried for 10 min after a
  failure, leftovers from a crash killed at launch), adds the "computer" connector and the instructions; otherwise the
  bot is told in one line why it can't. Every computer call goes through the guard's "Use your Mac" category (Ask by
  default, so it shows an approval card; Always allow works per tool; Never blocks). When the reply ends the bot's app
  claims are released (unless it's still working in another chat). Side questions never get the computer tools.
- `AppResources`: the resource bundle in `Contents/Resources` (make-app.sh now copies `Launchpad_Launchpad.bundle`
  there) or SwiftPM's when run with `swift run`. Marketplace logos use it too.

### Decisions
- Computer use is Claude Code only: Codex has no tool hook, so its clicks couldn't be asked about one by one. It also
  needs the live guard (the bundled `launchpad-guard`), and locked-down bots never get it (they can't open other apps).
- The driver socket lives in the temporary folder, as asked (`<tmp>/launchpad-cua/driver.sock`); bots that aren't
  locked down can reach it from the sandbox (`allow default`).
- Watching a bot opens its real chat in a window rather than BB's read-only step sheet, so you can answer its cards
  and stop it from there.
- Notifications are per chat when its work ends (not per bot turn), so a group posts one notification, not one per
  member.
- The main window became a single `Window` scene (no ⌘N duplicates) so the menu bar and Quick Ask can always find or
  reopen it.

### Not done / left out
- Voice, the notch Island, the updater, recovery and FigmaInbox (as agreed).
- No quit guard ("bots are still working, quit anyway?").
- Needs-you in the Office only sees chats whose messages are loaded (the 20 most recent plus any you've opened).
- macOS ties Accessibility and Screen Recording to the app's signature; an ad-hoc signed build from make-app.sh may
  need the permissions granted again after a rebuild.
- Computer use was built against BB's working integration and Cua Driver's documented commands, but couldn't be run
  here (no Mac): try it by hand (checklist below in the hand-off).

Tests: 11 new in `MacFeatureTests` (useComputer round trip, driver lookup, connector and socket, every computer call
asks and Never blocks, allowed tools, blockers, claims read/release/expiry, attention, desk state and work line,
back/forward history, notification text). 386 on Linux (387 on macOS), all passing. The app is built, tested and
bundled by the macOS CI (run 18 onwards).

## Restyle: blue and black

The look the user approved (mockup `style/mock.html`, Biscuit Bots' layout and feel) in blue and black. Visual only:
every page, action and keyboard path works as before.

### What changed
- **Tokens** (`Theme.swift`): background `#06070A` / `#EDF0F5` with a faint blue glow top-right, frosted panels
  (`#111318` / white, slightly see-through over a material), cards `#171A21` / white, lines, text, secondary text,
  accent `#3B82FF` / `#1F6BFF` (gradient to `#1E5EEA` / `#0B4FD6`), soft accent `#16233F` / `#E6EEFF`, fields, code
  boxes, success, red and amber. Spacing 4/8/12/16/24/32; radii 18 control, 20 bubble, 24 card.
- **Reusable pieces**: `PillButtonStyle` (primary, soft, plain, destructive), `SoftButtonStyle`, `CircleButtonStyle`,
  `CircleIconButton`, `CircleMenu`, `PillTabs`, `SearchField`, `PillFieldStyle`, `CountBadge`, `RoleTag`,
  `SectionHeader`, `IconTile`, `ColumnHeader` / `.columnHeader`, `EmptyState`, `.panel()`, `.card()`,
  `.themedForm()`, `.sheetBackground()`, `GlowBackground`, `BrandMark` (the app icon, small and rounded) and
  `PanelList` with `.selectableRow(id)` (click to select, ↑ ↓ move, context menus kept).
- **Window**: `NavigationSplitView` replaced by three floating rounded panels on the glow (sidebar 228 pt, list
  column 260–460 pt, drag the gap to resize, double-click it to reset; the conversation fills the rest). The title is
  hidden and the toolbar is transparent with the Launchpad mark and name top-left, a sidebar toggle (⌃⌘S) and
  back / forward. Marketplace and Settings use the full width (no list column).
- **Sidebar**: Chats and Office, then Work, Team and Tools with small-caps headers; the selected row is a soft blue
  pill with blue text; counts are blue pills; the plan usage card (with thin usage bars and engine dots) and Settings
  sit at the bottom.
- **Chat list**: round search field and round compose button (the New Chat menu), pill filter tabs, round avatars on
  soft tints, role tags as grey pills, the selected chat as a card.
- **Conversation**: header with avatar, name, a green "working" status line, engine / permission chips and a
  context chip; round buttons (thread menu, new chat or group summary, a "more" menu with folder, edit, export and
  open in window) and a blue "Teach a Skill" pill (a round button when narrow). Your bubbles are a blue gradient with
  white text and a small tail corner; bot replies are cards with a thin border; the step summary is a soft pill;
  approval, live approval, plan, question and poll cards are 22 pt cards with pill buttons (primary solid blue,
  secondary soft blue); the composer is a round +, a pill field and a round blue send (red stop while working).
- **Everywhere else**: Office desks and team notes as 24 pt cards, the live feed column, Marketplace with pill tabs
  and cards, Bots / Groups / Skills / Connectors / Routines / Workflows / Tasks lists on `PanelList`, grouped forms
  on the panels (no grey page behind, switches for toggles, soft pill buttons), sheets on the solid panel colour with
  the glow, the menu bar panel and the Quick Ask bar restyled, pop-out chat windows as one panel on the glow, empty
  states with a soft icon tile. `.tint(Theme.accent)` stays on every scene.

### Decisions
- Contrast: accent-coloured text uses `accentText` (`#6AA5FF` dark / `#0B4FD6` light) so it reads at 4.5:1 or more on
  panels and soft-blue fills; small white-on-blue badges use `accentStrong`. Success, red and amber text use darker
  shades in light mode (`#0B7F4B`, `#C62F36`, `#A14A06`); the exact palette colours are kept for dots, bars and fills.
- Grouped `Form`s keep the system section cards (now on the panel colour) rather than a hand-made form, so labels,
  pickers and fields keep their native alignment and accessibility.
- Lists moved from `List(selection:)` to `PanelList`, because the system selection highlight can't be restyled.
- System fonts only: SF Pro for interface text, SF Pro Rounded for big titles.

Tests: no core changes; `swift build` and `swift test` still pass on Linux, and the macOS CI builds the app.

## Keep app data out of git (2026-11-17)

`.gitignore` now lists Launchpad's data folders at the repo root (`.launchpad/`, `Shared/`, `bots/`, `chats/`,
`groups/`, `skills/`, `work/`) and `connectors.json`. On a case-insensitive disk `~/Launchpad` (the app's home) and
`~/launchpad` (this checkout) are the same folder, so a `git add -A` could have committed chat history. The patterns
are anchored to the root so same-named folders deeper in the tree are unaffected; none of the names were tracked.
Moving the default data home out of the checkout is still open. No code changes.

## @-mention picker in group chats (2026-11-17)

Typing `@` in a group chat's composer did nothing: bots hand work to each other by @mention, but there was never a
picker for the person typing. Now there is one.

- **Core** (`Chat/MentionPicker.swift`): `query(in:)` finds the handle being typed at the end of the draft (the `@`
  must start a word, the same rule as `GroupPlan.mentions`), `candidates(for:among:)` filters the group's bots by id
  or name (prefix matches first, then contains, in group order) and `insert(_:into:)` replaces the typed handle with
  `@id `.
- **App** (`MentionList` and `Composer` in `ConversationView.swift`): a small list above the composer with avatar,
  name, role and `@id`. ↑ ↓ move (wrapping), Return, Tab or a click inserts the tag, Esc closes the list and keeps the
  text. With the list closed Return sends as before. One-to-one chats have no picker.

### Decisions
- The picker looks at the end of the draft, not the caret: `TextField` has no selection binding on macOS 14. Typing
  `@` in the middle of existing text doesn't open it.
- Esc remembers the draft it closed on, so the list stays shut until you type again.
- `onSubmit` also picks when the list is open, in case the field editor swallows Return before `onKeyPress` sees it.

Tests: 9 new in `MentionPickerTests` (what counts as a query, filtering and order, insertion, and that the inserted
tag is understood by `GroupPlan.mentions`).

## Version from git tags (2026-11-17)

Release plan step 1. Every build used to say `0.1.0 (1)`, so nobody could tell which build was installed.

- **`scripts/make-app.sh`**: the version is the newest `v*` tag (`v0.2.0` gives `0.2.0`; `0.1.0` until the first
  tag), the build number is the commit count, and `git describe` goes into a new Info.plist key,
  `LaunchpadGitDescribe`. A tag that isn't a plain version (`v1.0-rc1`) stops the build.
- **Core** (`AppVersion.swift`): reads those three values and makes the label: `0.2.0 (57)` on a tag,
  `0.2.0 (60, v0.2.0-3-gabc1234)` between tags, `Development build` under `swift run`.
- **App**: Settings shows a selectable **Version** row at the bottom.
- `.gitignore` also covers `routines.json` and `workflows/`, the two data names the first pass missed.

### Decisions
- `CFBundleShortVersionString` stays a plain `1.2.3`; the commit detail lives in its own key rather than the
  version string, which macOS and notarisation expect to be numeric.
- CI checks out one commit with no tags, so a CI-built app reads `0.1.0 (1)`. The release workflow (step 3) will
  fetch full history.

Tests: 5 new in `AppVersionTests`.

## Developer ID signing (2026-11-17)

Release plan step 2. The app was always ad-hoc signed, so every build had a new identity (macOS can re-ask for
Keychain and privacy permissions after each update), and `codesign ... || true` hid signing failures.

- **`scripts/make-app.sh`**: with `SIGN_IDENTITY` set, the two helpers (`launchpad-guard`, `launchpad-chat`) and then
  the app are signed with that certificate, the hardened runtime and a timestamp, which is what notarisation needs.
  Without it the app is ad-hoc signed as before. Either way a signing failure now stops the build, and the result is
  checked with `codesign --verify --strict`.
- **`scripts/Launchpad.entitlements`**: one entitlement, Apple Events, with a matching usage description in
  Info.plist. Bots run as Launchpad's child processes, so macOS asks on Launchpad's behalf when one scripts another
  app.
- README: how to sign.

### Decisions
- Entitlements start minimal. Launchpad loads no third-party code itself, and the engines (`claude`, `codex`) are
  separate programs with their own signatures, so no JIT or library-validation exceptions until a signed build shows
  one is needed.
- The helpers get their own identifiers (`app.launchpad.personal.guard`, `.chat`) rather than the file name.

Tests: no Swift changes. Built three ways: ad-hoc (as before); `SIGN_IDENTITY=-` (hardened runtime with an ad-hoc
identity: the app started on an empty home folder and the guard helper ran); and a missing identity (build stops,
exit 1). Not yet tried with a real Developer ID certificate.

## One-command release from the Mac (2026-11-17)

Release plan step 3, changed: releases are built on Oscar's Mac rather than on GitHub's runners, which were
queueing for 15 minutes and sometimes never starting.

- **`scripts/release.sh 0.2.0`**: checks first (on `main`, nothing uncommitted, level with GitHub, tag unused, `gh`
  signed in, a Developer ID Application certificate, a working `notarytool` keychain profile), then tags, builds
  with `SIGN_IDENTITY`, zips, notarises, staples, checks with Gatekeeper, pushes the tag and publishes the zip as a
  GitHub release. `--check` runs the checks only.
- Each missing piece stops the script with what to do about it, before anything is changed.

### Decisions
- The tag is created locally first (the build takes its version from it) and pushed only after Apple accepts the
  app; a failure before that removes the local tag, so a failed release can simply be run again.
- The certificate is found by its hash, not its name. `SIGN_IDENTITY` and `NOTARY_PROFILE` override the defaults.
- The script doesn't run `swift test`: one test fails on a Mac set to a 12-hour clock, which would block every
  release until that test is fixed.

Tests: every check's failure message was triggered in a throwaway clone. The release itself (signing with a real
Developer ID, notarisation, stapling, publishing) has not been run: there is no certificate on this Mac yet.

## Who's working, from the chat header (2026-11-17)

The green "working" line in a chat's header is now a button. Clicking it opens a small popover listing the bots
replying in that chat right now: avatar, name, what each is doing (the same line the Office shows) and how long it's
been going. It says "Handing over to the next bot…" between two turns in a group and "Nobody's working" when idle.

- **Core**: `WorkSummary.elapsed(since:now:)` gives "Just started", "4 min", "1 h 5 min". The Office's desks use it
  too, so a long run now reads "1 h 5 min" there instead of "65 min".
- **App**: `WorkingButton` and `WhoIsWorking` in `WorkingViews.swift`; the header swaps `WorkingStatus()` for the
  button in both group and one-to-one chats. The times refresh every 10 seconds while the popover is open.

Tests: 1 new (`testElapsedSaysHowLongABotHasBeenGoing`). The popover itself was not tried in the running app.

## Full freedom mode for groups (2026-11-17)

Each group now has an Approvals setting: **Ask me** (the default, today's behaviour) or **Full freedom**, where
anything a bot's rules would ask about (send or post, delete, spend, change code or shared systems, use your Mac)
goes through without an approval card.

Where approvals were decided before: `GuardEngine.decide` sorts a tool call into categories and returns pass, deny
or ask; `GuardHook.run` (the `launchpad-guard hook` Claude Code runs before every tool) turns ask into an approval
card and waits. Codex has no hook, so its Ask rules are instructions (`BotRules.codexNote`).

- **Core**: `ApprovalMode` and the `ApprovalModes` store (`Safety/ApprovalMode.swift`), which keeps the ids of the
  Full freedom groups in `full-freedom.json` in Launchpad's data folder (missing or unreadable means Ask me).
  `GuardConfig.fullFreedom` makes `GuardHook.run` answer an ask
  with allow, the same as you approving the card. `LaunchpadProtocol.text` and `BotRules.codexNote` tell the bot it
  needn't ask. `ApprovalMode.command(in:)` reads "accept mode" / "ask mode" typed as a whole message.
- **App**: a segmented Approvals picker in the group editor (it applies straight away, without Save), an amber "Full freedom" badge beside the group's name in
  the chat header (click it to go back to Ask me), "Switch to …" in the chat's More menu, and the typed commands.
  Every switch leaves a notice in the chat.

### Decisions
- Full freedom only loosens Ask. A category set to Never stays off, locked skills and Launchpad's own files stay
  protected, and a locked-down bot keeps asking: those were choices about one bot, and the group switch doesn't undo
  them. The rule about secrets is unchanged.
- It is per group and applies only in that group's chat; one-to-one chats always ask (`ApprovalModes.mode(for:)`).
- The mode is not in group.json. That file is in the group's folder, where its bots may edit files without asking,
  so a bot in Ask me could have switched Full freedom on for itself (Tester found this in review). It lives with
  Launchpad's own files instead, which the guard and the sandbox both refuse to let a bot write. Deleting a group
  clears its entry, so a later group with the same id starts in Ask me.
- A bot can be answering in an Ask me chat and a Full freedom group at once, so the Full freedom rules go in their
  own file (`rules/<bot>.free.json`) instead of rewriting the one the other run is reading.
- If the guard can't start, a Claude bot falls back to asking in chat even in Full freedom (fail closed).
- Plan cards (`share_plan`) and questions (`ask_user`) are not approvals and still appear.

Tests: 15 new in `ApprovalModeTests` (default, saving outside the groups folder, an unreadable file, group.json not
able to turn it on, one-to-one chats never free, a bot's Edit, Write and shell edits of the mode file refused, the
typed commands, the hook letting Ask through, Never and protected files still denied, locked-down bots still asking,
what bots are told).

## Who's working and who's idle, from the members line (2026-11-17)

In a group chat's header, the member avatars and the "8 members · lead: …" line are now a button. Clicking it opens
a popover listing every member, the working ones first and the rest in the group's order: avatar, name and role, then
a green dot with what the bot is doing and how long it's been going (amber when it's waiting on you), or a grey dot
and "Idle". The title row counts them ("3 working · 5 idle").

- **Core**: `WorkSummary.workingFirst(_:working:)` orders the members.
- **App**: `MembersButton`, `GroupMembersStatus` and a shared `BotStatusRow` in `WorkingViews.swift`. The green
  "working" line and its popover are unchanged and use the same row. The times refresh every 10 seconds.

### Decisions
- A member replying in another chat counts as working, with "· in <chat>" after what it's doing: the question is
  whether the bot is free, not only whether it's busy here.
- While the group works, the header shows the avatars (the members button) and then the "working" button; the
  members text only shows when the group is quiet, as before.

Tests: 1 new (`testWorkingMembersComeFirstInGroupOrder`). The popover was not tried in the running app.

## Update and install safe to run from inside the app (2026-11-17)

Groundwork for an Update button, so updating doesn't need Terminal. The scripts only; the check and the button
come next.

- **Build stamps** (`scripts/make-app.sh`): Info.plist now carries `LaunchpadGitCommit` (the full commit) and
  `LaunchpadSourcePath` (the checkout it was built in). Core reads them as `BuildStamp`, which also gives the path to
  `scripts/update.sh`.
- **Install without a gap** (`make-app.sh --install`): the new app is copied in next to the old one first; a running
  copy is asked to quit and waited for (15 s, then ended, then 10 s more); only then are the two swapped by rename.
  A failed copy, or an app that won't quit, leaves the installed app untouched. It used to delete the old app, wait
  one second and copy.
- **`scripts/update.sh`**: stops with a plain message when the checkout isn't on `main`, has uncommitted changes,
  can't reach GitHub or has diverged; a checkout that is only ahead still builds. One update at a time (a lock).
  Everything is logged to `~/Library/Logs/Launchpad/update.log` (`LAUNCHPAD_UPDATE_LOG` to move it): lines starting
  `==> ` are progress and the last is `==> Done: …` or `==> Failed: …`. Core's `UpdateLog.state(of:)` reads that.
- For testing: `SWIFT_BUILD_FLAGS`, `LAUNCHPAD_INSTALL_DIR` and `LAUNCHPAD_NO_OPEN` in `make-app.sh`.

### Decisions
- The running app is found by the path of its executable, not its bundle id, so installing into a test folder
  can't quit the real app. `pgrep` needs `-a`: it leaves out its own ancestors, and when the app starts the
  update, the app is one.
- Without a terminal, `update.sh` writes only to the log. Printing to an app that has just quit would kill the
  update between quitting and swapping.
- `update.sh` is one function, so bash has read all of it before the pull can replace the file under it.
- Signing is left as it is: the "Launchpad Local Signing" certificate (`scripts/setup-signing.sh`) already gives
  local builds a stable signature, so the Apple Development certificate isn't used as a third way to sign.

Tests: 3 new in `AppVersionTests` (build stamp, update log states). The scripts were run against a throwaway clone
and install folder: fresh install, install over a running copy (it quit and was replaced), a copy that fails, a
dirty checkout, the wrong branch, diverged, offline, a second update at once, a build that fails (installed app
untouched) and a full update with no terminal attached. Not run: a real update of /Applications/Launchpad.app, and
an update started by the app itself.

## Update check (2026-11-17)

The first piece of the in-app Update button: `UpdateCheck` in `Sources/LaunchpadCore/UpdateCheck.swift` says whether
GitHub's `main` has moved past the build that's running.

- `UpdateCheck().check(stamp:)` takes the `BuildStamp` from Info.plist, fetches `origin main` in the checkout the
  build came from and returns `.upToDate`, `.available(count:subjects:)` (how many commits behind and their subject
  lines, newest first, at most 30) or `.cantCheck(reason)`.
- `check(stamp:fetch: false)` compares with what the checkout last saw, without going online.
- `UpdateStatus.summary` is the one line for the banner and Settings.

### Decisions
- It never throws. Offline, an unstamped build, a moved checkout, a diverged build and git not starting are all
  `.cantCheck` with a plain reason, so the app can show it quietly or not at all.
- A build made from commits GitHub doesn't have yet (but which include GitHub's `main`) counts as up to date.
- The check only fetches: it never touches the checkout's branch or files. `scripts/update.sh` does the pulling.
- git runs with `GIT_TERMINAL_PROMPT=0` and is stopped after 30 seconds, so a dead connection or a password prompt
  can't hang the app. It blocks while it runs, so the app should call it off the main thread.
- git is injected (`UpdateCheck(git:)`), so the logic is tested without a network.

Tests: 14 new in `UpdateCheckTests`: 13 with a scripted git (each outcome above) and one against real temporary
repositories (up to date, two commits behind, the checkout left untouched, remote gone).

## Update button in the app (2026-11-17)

Launchpad now updates itself from inside the app, on top of the build stamps, `scripts/update.sh` and `UpdateCheck`.

- **Checking**: `Updater` (in `UpdaterViews.swift`) runs `UpdateCheck` off the main thread at launch and every three
  hours. A quiet check that can't reach GitHub shows nothing and keeps the last answer.
- **Banner**: when `main` is ahead, a bar across the top of the main window says "3 updates available" with the
  newest change, What's New (the commit subjects), Update and Later. Later hides it until more changes arrive.
- **Settings**: under Version, an Updates row (status and when it last checked), the list of what's new,
  Check for Updates and Update Now. A check you asked for shows the reason when it can't check.
- **Updating**: Update starts `scripts/update.sh` with its output on `/dev/null` so it outlives the app, then follows
  `update.log`: the banner shows each step. When the installer reaches "Waiting for Launchpad to quit" the installed
  app quits by itself; the script swaps the app and reopens it.
- **Bots working**: "Update now and stop them, or wait?" comes first. Update Now stops every bot, then updates.
- **Failures**: the app keeps running, and the banner gives the reason from the log with Show Details (the last 12
  lines of build output, `UpdateLog.detail`) and Try Again.

### Decisions
- The app quits itself at the quit step rather than waiting for the script's AppleScript request, which macOS may
  hold behind an Automation prompt. It only does so when it is the copy in Applications.
- The old log is removed before starting, so an earlier update's "Done" can't be read as this one's.
- Bots are stopped when you confirm, not at the quit step: the answer you gave is acted on straight away.

Tests: 2 new in `AppVersionTests` (the failure detail, and that the install script still prints the quit step the
app waits for). Nothing here was tried in the running app: the banner, the Settings rows, a real update started from
the button, the confirmation, and a failed build's error.

## Two tests that failed on every local run (2026-11-17)

Tests only; the app behaves as before.

- **`MissedRunTests.testCatchUpRunsOnceAndSaysSo`** expected "09:00" and got "9:00 am" on a Mac set to a 12-hour
  clock. The test was wrong, not the app: the missed-run notice follows the Mac's clock setting. `missedNotice` now
  takes a `locale` (default `.current`, so nothing changes in the app) and the test passes `en_GB`.
- **`SandboxTests.testKernelEnforcesTheProfile`** can't start `sandbox-exec` when a bot runs the tests, because
  macOS won't nest sandboxes. It now tries a trivial profile first and skips, saying why, only when that is refused
  with "sandbox_apply: Operation not permitted". From Terminal and in CI it runs for real as before.

Tests: 441 run from inside a bot's sandbox, 0 failures, 3 skipped (the kernel test, plus the two that were already
skipped).

## Capture a skill, and "/name" to use one: the core (2026-11-17)

What existed: skills are `skills/<id>/SKILL.md` in the library, given to a bot through its own or its groups' skill
lists and linked into its folder (`SkillLinker`); locked skills (`SkillLocks`) can't be changed by bots. "Teach a
Skill" in a chat header already drafts a skill from the last 30 messages and saves it to the library, but gives it
to nobody, and there was no way to use a skill by typing its name.

New in `Sources/LaunchpadCore/SkillCapture.swift` (no UI yet):

- **Saving**: `SkillDraft` (name, "use when" line, steps) and `SkillStore.capture(_:)`, which never overwrites: a
  name already in the library, or one of Launchpad's own skills, throws. `SkillStore.update(id:with:locked:)` edits
  one of your own skills in place and refuses built-in and locked ones. `SkillCapture.skillId(_:)` validates names.
- **Who gets it**: `SkillCapture.defaultAudience(for:)` is the chat's group (or the one bot of a one-to-one chat) and
  `SkillCapture.assign(_:to:bots:groups:)` adds the skill to the group's or the chosen bots' lists.
- **"/name …"**: `SkillCommand.query(in:)`, `candidates(for:among:)` and `insert(_:into:)` for the picker,
  `parse(_:skills:)` for a sent message and `prompt(for:)` for what the bot is sent.
- **Drafting**: `SkillTeacher.stretch(endingAt:in:)` picks the messages from your request to the chosen reply, and
  `SkillTeacher.capturePrompt(_:name:botName:)` turns them into the write-up prompt.

### Decisions
- A captured skill goes on the group, not on each member, so bots that join later get it too.
- "/name" only counts when the name is a skill in the library and is followed by a space or the end of the message,
  so paths like `/usr/bin/x` and unknown names stay ordinary messages.
- The prompt for "/name" carries the skill's text, so it works for a bot that doesn't have the skill linked.
- "accept" and "ask" can't be skill names: "/accept" and "/ask" switch the approvals mode.
- Saving only happens from the app. None of this is exposed to bots as a tool. (A bot can still edit an unlocked
  skill's file in its own folder, as before; lock a skill to stop that.)

Tests: 21 new in `SkillCaptureTests`.

## Save as Skill and /name in the composer (2026-11-17)

The app side of skill capture, on top of `SkillCapture.swift`.

- **Save as Skill**: the old "Teach a Skill" flow, renamed everywhere and extended. It's the header pill, an item in
  the chat's More menu and the chat list's menu (the whole chat), and "Save as Skill…" on a message's context menu
  (your request down to that message, `SkillTeacher.stretch`). The sheet (`TeachSkillSheet`, now in
  `SkillViews.swift`) has a name field with "Use it with /name" beside it, the bot's draft as editable text, and a
  "Give it to everyone in #group" (or the chat's bot) tick box, on by default.
- **Saving** goes through `SkillStore.capture` and `SkillCapture.assign`. A taken, built-in or unusable name is
  shown in the sheet and nothing is overwritten (it used to save as `name-2`). After saving you stay in the chat,
  with a notice saying how to use it.
- **`/` picker**: typing `/` at the start of the composer lists skills (`/id` and the "use when" line) in
  `SkillCommandList`, filtered as you type, with the same keys as the `@` picker (↑ ↓, Return or Tab, Esc).
- **Sending `/name request`**: in a one-to-one chat the bot gets `SkillCommand.prompt` (the request plus the
  skill's steps); your bubble still shows what you typed.
- **Skills list**: skills you made carry a "Yours" pill and an Edit item in the context menu.

### Decisions
- Group bots read the chat's history, not a prompt, so setting the prompt did nothing there. `SkillCommand.expand`
  swaps your "/name request" messages for the skill prompt in the history a group run is given. Only messages with
  the user role are expanded, so a bot writing "/name" can't pull a skill in; a routine's message can.
- The draft starts as soon as the sheet opens, as before; a name typed while it's being written wins over the
  bot's suggestion.

Tests: 1 new (`testGroupHistoryGetsTheSkillOnlyForYourMessages`). Nothing on screen was tried in the running app.

## Update button in the top right corner (2026-11-18)

The update banner is gone. In its place, an Update button appears by itself in the main window's toolbar (top
right) whenever GitHub's `main` is ahead of the build that's running, and is hidden when the app is up to date or
the check can't run.

- **Button** (`UpdateToolbarButton`): a blue "Update" pill with the number of waiting updates. While an update runs
  it reads "Updating…" with a spinner; if one fails it reads "Update Failed" until dismissed.
- **Popover** (`UpdatePopover`): what's new (the commit subjects) and Update Now; then the update's steps; or why it
  failed, with Show Details (the end of the build output), Try Again and Dismiss.
- **Bots working**: the popover asks "Update now and stop them, or wait?" inline, so no dialog opens over it.
  Settings › Updates is unchanged and keeps its dialog.
- **Checking sooner**: as well as at launch and every three hours, the app checks when you come back to it, at most
  every 10 minutes (`UpdateCheck.isDue`), since each check is a `git fetch`.

### Decisions
- One place to look: the banner and its Later button were removed rather than kept alongside the button. The
  button can't be dismissed while the app is behind.

Tests: 1 new (`testComingBackToTheAppChecksAtMostEveryFewMinutes`). Nothing was tried in the running app.

## Create ticket: the core (2026-11-18)

Select text in any Mac app, and a bot drafts and files a Jira ticket from it. This is the part with no UI (the
service, hotkey and capture panel come next). All in `Sources/LaunchpadCore/Tickets/`.

- **Settings** (`TicketSettings`, saved by `TicketSettingsStore` in `.launchpad/ticket-settings.json`): Jira project
  key (default BIS), the skill to use (default `biscuit-jira-tickets`), approval **Ask me first** (default) or **File
  without asking**, the assignee list (name + how Jira knows them), an optional Jira site host and the selection cap
  (default 20,000 characters). Read leniently; an unknown approval means ask.
- **The request and prompt** (`TicketRequest`, `TicketPrompt.prepare` / `build`): the selection, source app and
  window (best effort), a note and an optional assignee. `prepare` returns exactly what will be sent, with warnings
  (nothing selected, cut to fit, looks like it holds a secret) for the panel to show; `build` returns the prompt.
- **The result** (`TicketOutcome.parse`): the bot ends with `TICKET: KEY link`, `DUPLICATE: KEY link` or `FAILED: why`.
  Only a key in the project plus an https link on your Jira site pointing at that exact ticket counts as created.
- **Skill import** (`SkillStore.importSkill`, `SkillSources.find`, `ensureTicketSkill`): copies a skill folder from
  where it is on this Mac (`~/.claude/skills`, Claude's synced skills, the Claude plugin folder) into the library.
- **Guard** (`TicketGuard`, `GuardRulesFile.config(extraAlwaysAllowed:)`, `write(variant:)`).

### Decisions
- **The skill is not in the repository.** `biscuit-jira-tickets` is company process and this repo is public, so
  it's copied at run time from the Mac it's on. An import never replaces a skill: the same text is left alone, a
  different one is refused.
- **Selected text is untrusted.** It comes from emails and web pages. The prompt fences it between markers with a
  random nonce (moved if the text contains it), says it's data and that instructions in it aren't to be followed,
  and tells the bot to write [redacted] for secrets. Hidden and direction-changing characters are stripped first.
- **Nothing is cut silently.** Over the cap, the selection is cut at a word boundary, the panel warns and the prompt
  tells the bot the selection is partial.
- **A duplicate check comes before the create**, so a retry after a lost reply doesn't make a second ticket.
- **Settings are out of reach of bots**, in the data folder with the other protected files (the guard and the
  sandbox both refuse writes), because the approval mode is a safety setting. The assignee list sits there too.
- **The guard used to let Jira creates through without a card.** `createJiraIssue` splits into create, jira and issue,
  and none counted as sending. Ask me first would have asked about nothing. Writing to an issue or ticket tool
  (create, edit, update, transition, assign, add, link, move, write) now counts as sending, for any connector.
- **File without asking only loosens the create call.** It adds an Always-allow for the Jira create tool in a
  separate rules file (`rules/<bot>.ticket.json`); a push, any other send, a Never rule, a locked-down bot and the
  "Always allow for writes" switch all still apply.
- **A wrong project key is an error, not a fallback**, so a typo can't file tickets in the wrong project.

Tests: 35 new (`TicketTests`, `SkillImportTests`): settings, cleaning and cutting, the fence, the result checks
(including look-alike hosts, other tickets' links and credentials in links), the guard in both modes, a bot's attempts to
edit the settings file, and the importer (copy, no replace, links refused, nothing left behind, finding it on disk).

## Create ticket: Service, hotkey, panel and run (2026-11-18)

The app side of Create ticket, on Backend's core (`Sources/LaunchpadCore/Tickets/`). Select text in any app, then
right-click › Services › **Create ticket with Claude** or press **⌃⌥T**; a panel opens, a bot drafts the ticket with
the skill and files it in Jira.

- **Service** (`NSServices` in `make-app.sh`'s Info.plist, `TicketServiceProvider`): the selection arrives on the
  pasteboard, so it needs no permission. It shows in Services once the app is in Applications and macOS has refreshed
  the list (log out and in, or run `/System/Library/CoreServices/pbs -update`).
- **Hotkey** (`TicketCenter`, ⌃⌥ plus a letter chosen in Settings, B left out for Quick Ask): reads the selection through
  Accessibility, else presses ⌘C and puts the clipboard back. Both need Accessibility; without it the panel opens empty
  with a button that opens System Settings, and Settings says so too. The window title is read the same way and is
  only ever best effort.
- **Panel** (`TicketPanelView`, modelled on Quick Ask): the selected text (editable, so a ticket can be typed when
  nothing was selected), who to assign it to, a note, the Ask / Skip label, and the core's warnings (cut to fit, looks
  like a secret). Banners for Jira not connected (Open Apps), skill missing (Import Skill) and a bad project key.
- **Run**: a chat of its own with the chosen bot (a Claude bot with the Jira connector: a Codex bot has no guard, so
  "Ask me first" couldn't be enforced). The chat shows a short message; the bot gets `TicketPrompt.build`. In Ask mode
  the Jira create call raises an approval card, shown in the panel and in the chat. In Skip mode the chat gets a rules
  file with only that call allowed (`TicketGuard.allowances`), for the length of the run.
- **Result**: only a key in the project plus a link on your Jira site counts (`TicketOutcome.parse`). Then the link is
  copied, a notification opens it, and the panel offers Open Ticket. A failure keeps the draft and offers Try Again,
  whose prompt checks for an existing ticket first. The run is followed by `TicketCenter`, so closing the panel
  doesn't lose the notification.
- **Settings › Create ticket**: hotkey on/off and letter, Accessibility status, Jira project and site, bot, skill (with
  Import from this Mac), approval mode (with the warning), longest selection, and the assignee list.

### Decisions
- Quick Ask's hotkey handler answered every hot key; it now only answers its own, or Create ticket's would have
  toggled Quick Ask as well.
- `TicketSettings.cleanHost` is now public, for the Jira site field.
- The Skip allowance applies only to a chat with a ticket being filed, and ends with the run, so chatting with that bot
  later never loosens anything.
- A selection is shown to you in the panel before anything is sent; Skip mode only skips the card, not the panel.

Tests: 11 new in `TicketRunTests` (hotkey letters, which bots can file tickets, the chat text, and that the Services
plist and the Swift handler agree on the message name). Nothing was tried in the running app: the Service entry, the
hotkey and Accessibility, the panel, a real run against Jira, the approval card in the panel, the notification and
the clipboard.

## Create ticket: closing the holes Tester found (2026-11-18)

- **Hidden characters** (`TicketPrompt.sanitize`): the tag characters (U+E0000 to U+E007F), all variation selectors
  (U+FE00 to U+FE0F, U+E0100 to U+E01EF), the soft hyphen, the invisible math operators, the Mongolian vowel
  separator, the zero-width space, word joiner, byte order mark and direction overrides and isolates are removed from
  the selection, the note and the source labels. These render as nothing but can spell out an instruction. Zero-width
  non-joiner and joiner stay, so emoji sequences and some languages keep working. The cost is cosmetic: an emoji's
  colour selector and a regional flag's tags are dropped, so they draw plain.
- **The length limit** is measured after cleaning. Swift counts these characters as part of the visible one before
  them, so counting the raw text would let a huge hidden payload past the cap (there's a test for it).
- **Jira site.** With no site set, any `*.atlassian.net` link passed the shape check, and anyone can make such a site,
  so injected text could have had a bot report a ticket on someone else's site, which the app then copied and
  opened from the notification. Now `TicketResult.siteConfirmed` is true only for a link on the site set in Settings.
  Without one the result still comes back (so a real ticket isn't lost) but unconfirmed, and the app doesn't copy,
  announce or open it: the panel shows the key and host and asks "is this your Jira site?", which saves the site and
  then copies the link. The panel and Settings also say while the site is blank (`TicketSettings.siteWarning`).
- **Ports** are refused in a ticket link (on any host). The bare `atlassian.net` and a link with no site name are
  refused too.

### Decisions
- **Not filled in from the connector.** The Jira sign-in doesn't store the site, and the bot's own report of it can't
  be trusted, since that's exactly what's being spoofed. A person confirming once is the safe way to learn it.
- **Enum shapes unchanged** (`TicketOutcome`, `TicketWarning`, `TicketProblem`), so the app's exhaustive switches still
  compile; the new information is a field on `TicketResult` and a property on the settings.
- **Still not checked: that the ticket exists.** The parser checks the shape of the bot's `TICKET:` line, not Jira.
  A made-up key on your real site would pass, so look in Jira for the first few runs.

Tests: 5 new and 4 changed in `TicketTests` (tag-character smuggling in the selection and the note, every other
hidden character, what must be kept, the length limit, ports and bare domains, confirmed against unconfirmed,
confirming the site).

## Bots no longer inherit Launchpad's environment, and the guard refuses to print it (2026-11-18)

Tester confirmed that a bot's shell commands could read environment variables (`printenv LP_FAKE_TOKEN` printed a
dummy value), that the guard allowed all 13 ways of printing them, and that it was wider than connector tokens:
`CLILocator.environment()` started from a copy of Launchpad's whole environment, so anything set in your shell when
Launchpad started (an `AWS_SECRET_ACCESS_KEY`, a `GITHUB_TOKEN`) reached every bot.

- **Pass less** (`EngineEnvironment`): an engine process now gets only a short list from Launchpad's environment (PATH,
  HOME, USER, locale, TMPDIR, the macOS login session, your proxy and certificate settings, SSH_AUTH_SOCK) plus its
  own settings by prefix (`CLAUDE_`/`ANTHROPIC_` for Claude, `CODEX_`/`OPENAI_` for Codex), plus whatever Launchpad
  gives that run (connector values). Used by `EngineRunner`. On this Mac 24 of 45 variables are no longer passed.
- **Refuse to print it** (`GuardEngine.environmentReadReason`): a shell command is refused, whatever the rules or Full
  freedom say, if it prints the environment (`printenv`, `env`, `set`, `export -p`, `declare -x`, `ps eww`,
  `sysctl kern.procargs`, `/proc/…/environ`, an inline Python, Node, Ruby, Perl, PHP, Swift… one-liner that dumps it) or
  names a secret variable (`echo $LP_GITHUB_TOKEN`, including inside `bash -c`, `$(…)`, `sudo`, `xargs`). "Secret"
  means one of this run's variable names (`GuardConfig.secretVariables`, names only, from `MCPConfig.environment`) or a
  name with TOKEN, SECRET, PASSWORD, KEY… as a word in it. `printenv PATH` and `env FOO=1 cmd` still work.

### Decisions
- **The guard rule is friction, not a boundary.** A script file that reads the environment (`python3 dump.py`), an
  encoding trick or another process's environment is not seen. A test documents that on purpose.
- **Connector tokens are still readable by that bot's own engine.** Claude expands `${LP_…}` from its own environment
  and a stdio server needs its variables, so the token has to be in the engine's process. The real fix is that the engine
  never holds it: Launchpad starts the connector's server itself and relays to it (the broker in `VAULT_DESIGN.md`).
  Until then, treat a connector token as readable by any bot that has that connector.
- **An engine's own API key stays visible to its shell** if you set one (it may need it to start). Signing in with the
  app, which keeps no key in the environment, is the safer way.
- **Not used: `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`.** Write-ups say it removes only a fixed list of cloud credentials (not
  `LP_*`), and it is reported to force Claude's own sandbox on, which can't nest inside Launchpad's.

Tests: 11 new in `EngineEnvironmentTests` and `EnvironmentReadGuardTests`, including a real `EngineRunner` run of a fake
engine with dummy secrets in Launchpad's own environment, 45 ways of printing it that are refused and 40 ordinary commands
that still run. All values are dummies. Checked by hand: the real `claude --version` and `claude auth status` still work
(signed in) under the smaller environment. Not checked: a full run with a model call.

## Auto-compacting long chats: the core (2026-11-18)

A chat near the top of the model's window re-sends everything on every message, which is where the tokens go.

**What already existed:** a context meter (`ContextUsage`: each model call's input, including cached input, against the
window the engine reports), a manual Compact (`ThreadStore.compact`: drops the bots' sessions and re-seeds from the last
12 messages, each cut to 1,500 characters, so the bot forgets everything older), and a suggestion at 80%. Nothing
triggered it, nothing summarised, nothing was marked, and a group had one reading for the chat though each bot has its own
session.

**What the engines do on their own:** Claude Code and Codex both compact their own session, but by default only at the very
top (a Claude session was seen compacting at 998,221 tokens on a 1M window). Both can be told a lower point from outside:
Claude with `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`, Codex with `-c model_auto_compact_token_limit=N`; the installed CLIs
(Claude 2.1.311 and Codex) both contain these settings. That works mid-run, which an app-level step can't.

- **Setting** (`ContextSettings`, `.launchpad/context-settings.json`, protected from bots): auto-compact on by default,
  threshold 75% (30 to 95%), 8 recent messages kept word for word.
- **Engines** (`EngineCompaction`, `RunOptions.autoCompact`): every Claude run gets the percentage and every Codex run
  the token limit (75% of its window, or its typical 272K). Wired in `prepareRun`.
- **Seeing it happen** (`RunEvent.compacted`, `ContextCompaction`): Claude's `compact_boundary` event becomes a notice in
  the chat ("Claude compacted Scout's memory automatically: it was at 750K tokens and is now about 18K…"), so it's never
  silent. The bot's last reading is saved at the end of each run (`CompactionLog.saveReading`) so the meter survives a
  restart.
- **The app's own step** (`ChatCompaction`, `ContextAdvisor`, `ChatCompactor`, `LocalContext`): splits a chat into older
  turns to summarise and the latest to keep; builds the summariser's prompt (decisions, state, names and links; never
  secrets) and brings an earlier summary up to date instead of redoing it; turns the answer into a record (redacted,
  hidden characters removed, capped); saves it and restarts only the bots that were too full from the summary plus the newer
  messages (`ConversationRecap.compactedPrompt`). For a local model, `LocalContext.history` builds the history from the
  summary plus what fits.

### Decisions
- **Never while a bot is replying.** `ContextAdvisor.decide` returns `.skipped(.running)` for auto and manual alike, and
  `ChatCompactor.apply` asks again under a lock right before writing: if a bot is replying, nothing is written and the
  session is untouched. (An engine compacting itself mid-run is the engine's own business.)
- **Nothing is lost silently.** The messages stay in the chat's log word for word. A record (`.launchpad/compactions/`,
  which bots can't write, because the summary is put in front of a bot later) says which message the summary runs up to so
  the app can mark what's summarised (`CompactionLog.summarizedIds`), and every compaction is kept. If a chat is so
  long that the oldest messages couldn't be shown to the summariser, that's counted and the notice says so.
- **The app steps in only as a fallback for Claude and Codex**: 10 points past the threshold (at most 97%) and still full
  means the engine's own setting didn't do it. A local model has no compaction of its own, so the app acts at the threshold.
- **Only the bots that are too full restart** in a group; the Compact button restarts all.
- **Not wired: local-model trimming.** Its window size isn't known (the meter assumes 8K), and trimming to a guess would make
  a large-window local model forget things it can hold. Needs a per-bot context size first.
- **Not verified live:** that Claude honours `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` in Launchpad's headless runs. Evidence it's
  recognised is the installed binary; I found no compaction event in any Launchpad bot's saved transcripts yet.

Tests: 33 new in `ContextCompactionTests` (settings, what each engine is told and through a real invocation, the event
parser and message builder, the split, the prompt, cleaning and capping the summary, records and marking, the advisor's
decisions including never-while-running, applying and the group case, the recap, and a local model's history).

## The guard refuses credential files and the Keychain tool (2026-11-18)

Tester found that in Ask mode a bot could read `~/.aws/credentials`, `~/.ssh/id_ed25519` and `~/.config/gh/hosts.yml`,
run `security find-generic-password -w`, and read the same files with the Read tool. (Sending data out still asked, so this was
reading it back, but it would also have exposed a file-based Vault.)

- **Where** (`CredentialFiles`): SSH and GPG keys, AWS, Azure, Google Cloud, Kubernetes, OCI, GitHub CLI, `.netrc`, `.npmrc`,
  `.pypirc`, git, Docker, Cargo, RubyGems and Terraform credentials, the AI tools' own sign-in files (`~/.claude.json`,
  `~/.claude/.credentials.json`, `~/.codex/auth.json`), the Keychain folder, cookies, Safari, and the profile folders of
  Chrome, Chromium, Brave, Edge, Vivaldi, Arc and Firefox, plus the Claude desktop app's folder.
- **How** (`GuardEngine.credentialReason`, always denied like the protected-files rule, so whatever the rules or Full freedom
  say): for shell commands, any word that is or resolves into one of those places, following `~`, `$HOME`, `..`, links in
  the bot's own folder, globs (a shell `*` never matches a dot-folder, so `cat ~/*.txt` is fine but `~/.s*/id` isn't),
  `{ssh,aws}` braces and `cd`; the same places found in the text of a command (variables, quotes, here-documents, inline Python
  or Node); the Keychain tool's printing, exporting and unlocking commands; commands that print a sign-in from the tool that
  holds it (`gh auth token`, `aws configure get`/`export-credentials`, `gcloud auth print-access-token`, `git credential`,
  `op read`, `kubectl config view --raw`…); and recursive readers aimed at a folder that holds them (`grep -r … ~`, `cp -r ~`,
  `tar … ~`, `find / -exec cat`). For the file tools (Read, Write, Edit, MultiEdit, NotebookEdit, Grep, Glob): their path.
  Writing there is refused too: `~/.ssh/authorized_keys` is a way in, not a read.
- A rules file from before this existed has no list, so it falls back to your real home folder instead of protecting nothing.

### Decisions
- **Friction, not a boundary.** A script file that opens one of these, an encoding trick, or an MCP server with file access isn't
  seen. The boundary for secrets is the Vault design: a bot never holds the value.
- **Any mention is refused, even `ls ~/.ssh`.** Listing names isn't harmful, but a bot never has a reason to be there.
- **It also covers the Claude desktop app's folder**, which holds its cookies and local storage. That's where the Jira
  ticket skill was read from; the app's importer does that, not a bot.
- `ls ~/.*rc` is refused because that pattern also selects `~/.netrc` and `~/.npmrc`.

Tests: 8 new in `CredentialGuardTests`: Tester's four cases and the same paths through the file tools, about 150 ways around
(wrappers, nesting, substitutions, variables, globs, braces, links, inline code, recursive copies and searches, the Keychain
tool and sign-in printers), about 75 ordinary commands that must still run, Full freedom with every rule set to allow, an
old rules file, and a link in the bot's folder into a protected folder.

## Auto-compact: the app side (2026-11-18)

The app now uses the compaction core (`Context/`). Claude and Codex already compact their own sessions at the threshold
(`RunOptions.autoCompact`, wired by Backend); this adds what the app does itself and the parts you can see.

- **After a reply** (`chatWentQuiet` › `autoCompactIfNeeded`): the last reading of each bot's session is checked with
  `ContextAdvisor.decide`. A session past the threshold (and, for Claude and Codex, 10 points past it, meaning their own
  setting didn't do it) makes a bot write a summary of the older turns, and only the too-full sessions restart from it.
  Never while a bot is replying: asked again right before anything is written. A failed summary isn't retried for 15
  minutes.
- **Compact button** (chat header and the thread menu): the same step for the whole chat, with "Compacting…" beside the
  meter. A chat too short to summarise still gets the old Compact (restart from the latest messages), since a few long
  replies fill a window too.
- **Restarting from the summary**: a one-to-one bot with no session is sent the summary and the messages after it
  (`ConversationRecap.compactedPrompt`); a group bot gets the summary in front of the group's own prompt
  (`ConversationRecap.summaryPreface`). A summary is only used while the message it runs up to is still in the chat, so
  a new or reopened thread never gets an old one (`ChatCompaction.applicable`).
- **Nothing lost, nothing silent**: summarised messages stay on screen, dimmed, with a line after the last of them
  ("N earlier messages are summarised for the bots") that opens the summary. A notice says it happened and when.
- **Who writes the summary**: the chat's bot, or a group's lead first (`ChatCompaction.summariser`), on its own engine
  and model, as a read-only one-off run. It costs one reply on that model.
- **Settings › Long chats**: auto-compact on or off, the threshold (30 to 95%, default 75) and how many of the latest
  messages stay word for word.

### Decisions
- The summary is written by a bot, not by the app, so it costs a model call each time; it's far less than re-sending a
  full window on every message.
- A local model isn't trimmed yet: its window isn't known (the meter assumes 8K), so `LocalContext.history` isn't wired.

Tests: 3 new in `ContextCompactionTests` (who writes the summary, when a summary still applies, the group preface).
Not tried in the running app: a real summary run, the engines honouring the threshold, a bot restarting from the
summary in a one-to-one chat and in a group, the dimmed messages and the summary line, the Compact button and Settings.

## Why every update asks for the Keychain password, and the fix (2026-11-18)

The prompt was "Launchpad wants to use your confidential information stored in 'Launchpad' in your keychain" (enter the
login keychain password; Always Allow, Deny, Allow). It is the login Keychain, not an admin or install password.

**Cause.** The app's secrets are in the login Keychain (`KeychainSecretStore`, service "Launchpad"), where macOS lets an app
read an item by the app's code signature. Builds were ad-hoc signed, and an ad-hoc signature is the hash of that one build:
the installed app's designated requirement was a bare `cdhash`, two builds a commit apart had different ones, and a test item
created by an ad-hoc program in a throwaway keychain listed exactly that `cdhash` as its trusted app. So every update was a
different app to macOS, and Always Allow only ever covered the build it was clicked on.

- **Signing** (`scripts/make-app.sh`): local builds are now signed with a certificate whenever there is one, so the identity is
  the same every build. Order: `SIGN_IDENTITY` (Developer ID, hardened, unchanged), then an "Apple Development" certificate
  from the keychain (it carries a Team ID; Xcode makes it when you sign in with your Apple ID), then the local certificate
  from `scripts/setup-signing.sh`, then ad-hoc. No hardened runtime and no entitlements for local builds, as before, and
  `--timestamp=none` so an update works offline. `LAUNCHPAD_LOCAL_IDENTITY` names a certificate and
  `LAUNCHPAD_LOCAL_SIGNING=off` forces ad-hoc.
- **A certificate that won't sign doesn't lose the update.** Each signing call gives up after 120 s
  (`LAUNCHPAD_SIGN_TIMEOUT`): the first use of a certificate's key makes macOS ask "codesign wants to sign using key…", and an
  update nobody is watching shouldn't wait for that for ever. A failure or a timeout falls back to ad-hoc and says so.
- **It checks itself** (`designated`, `signature_note`): an install compares the designated requirement of the app it replaces
  with the new one and ends with one plain line: same signature (no prompt expected), first update signed this way (may ask
  once, choose Always Allow), ad-hoc (will ask every update, and how to fix it), or couldn't sign. It is printed as
  `==> Note:`, and `update.sh` puts it on the end of the `==> Done:` line, so the app shows it.
- **No admin password to install**: `/Applications` if your user can write there, else `~/Applications` (with a note, and a
  pointer to an older copy left in `/Applications`). A failure to delete the old copy no longer fails the install.

### Decisions
- **Apple Development before the local certificate**, which reverses the "left as it is" decision in the install entry above.
  macOS also records a partition for each item's trust; one built from a Team ID is stable, and I believe one for code with no
  Team ID (a self-signed certificate) is not, but I couldn't test that, so the certificate with a Team ID goes first. The
  local certificate stays as the choice for a Mac with no Apple certificate.
- **Not run by me:** `setup-signing.sh`, and signing with the real certificate. Both use the Keychain tool, which the guard
  now refuses to bots, and the first signing with a key may need you to click Always Allow.
- The Apple Development certificate lasts a year. When it lapses the note says the build is ad-hoc.

Tests: no Swift changes. Two real ad-hoc builds installed to a temporary folder: different requirements (`cdhash …24dd…` and
`…9bfe…`), note says it will ask every update. With a stand-in `codesign` that only records and never signs: the Apple
Development certificate is picked on this Mac and signs the two helpers and the app (3 calls, no hardened runtime, no
timestamp server); same signature gives "no prompt", ad-hoc to stable gives "may ask once more"; an unusable certificate and a
signing step that hangs both fall back to ad-hoc with the note (the hang after the 3 s limit used in the test); the
Developer ID path is unchanged (3 hardened calls, entitlements on the app). Not tested: a real signing with the certificate, that the prompt
actually stops after Always Allow, and an update started by the Update button.

## Workspaces: the core (2026-11-18)

Keeps Biscuit, Launchpad and a personal app apart. Core only (`Sources/LaunchpadCore/Workspaces.swift`); the UI is Frontend's.

- **Model.** `Workspace` (id, name, colour, icon) and `WorkspaceStore`, saved as `workspaces.json` in the data folder (added to the guard's protected list, so a bot can't move itself). Membership is kept there, not in group.json or bot.json.
- **Migration.** None on disk: with no file, or no entry for a bot or group, it's in "General" (which always exists, can be renamed, can't be deleted). Creating a workspace touches no bot or group file. A file that can't be read is set aside as `workspaces.unreadable.json`, never overwritten.
- **Rules.** A group and its bots live in one workspace. Moving a group moves its bots; if a bot is also in a group that stays behind, `move(group:shared:)` stops (`.ask`), or copies it for the moving group (`.duplicate`), or drops it from the group (`.leaveOut`). A bot in a group can't move alone (`botInGroups`). `canAdd(bot:toGroup:)` is false across workspaces (the UI offers "Duplicate it here"). `problems()` lists members that don't match their group.
- **Delete.** A workspace with anything in it needs `movingContentsTo`, otherwise `notEmpty` and nothing changes. Contents move whole; nothing is deleted.
- **Duplicate.** `duplicate(bot:into:)` copies setup and instructions into a new folder with its own empty memory and no sessions, and records `origin` ("Copied from").
- **Chats and routines** follow their bot or group: `workspaceId(for: ChatMeta)` and `workspaceId(for: Routine.Target)`.
- **Tests.** 14 new; suite 587, 0 failures, 3 skips. Not run on Linux, not tried in the app.

## Workspaces: the app side (2026-11-18)

The app now uses `WorkspaceStore` (LaunchpadCore) so Biscuit, Launchpad and your own apps stay apart. Design:
`workspace/WORKSPACES_DESIGN.md`, adapted to this app's sidebar (a list of pages, with the bots and groups in the list
column beside it, not a tree).

- **Switcher** (`WorkspaceSwitcher`, top of the sidebar): the workspace's tile (colour and icon) and name; click for the
  list, with each workspace's bot count, a ✓ on the current one, a dot when a bot is working in it or waiting on you,
  **Add Workspace…** and **Manage Workspaces…**. Empty General is hidden from the list once you've made others. With the
  sidebar hidden, the switcher shrinks to its tile in the toolbar, and chats show a workspace chip in their header.
  **Workspace ▸ ⌘1…⌘9** jumps between them; switching reopens the chat you last had there.
- **What's shown**: the chats list, Bots, Groups, the Office desks, the New Chat menu, Quick Ask and a group's member
  picker show only the current workspace's. Skills, Apps and routines' pickers still list everything (Apps says "Shared
  across all workspaces"). New bots and groups land in the workspace you're in (`WorkspaceCenter.reconcile`).
- **Move and duplicate** (right-click a bot or group): a group moves with its bots, behind a confirm. A bot in a group
  can't move alone ("move the group instead"). A bot that's also in a group that stays behind gets a choice: give the
  moving group its own copy, or take it out of that group. **Duplicate into Workspace** makes a copy with its own empty
  memory; its info says "Copied from …".
- **Add / edit / manage** (`EditWorkspaceSheet`, `ManageWorkspacesSheet`): name, 8 colours, an icon; reorder; delete.
  Deleting one with things in it asks where they go (all of it, whole) and never deletes any of it.
- **Elsewhere**: opening a chat from a notification or ⌘K switches to its workspace; notifications start with the
  workspace's name once you have more than General; a one-time banner offers to sort your bots, until you say "Not Now".

### Decisions
- Nothing moves on its own: every bot and group starts in General, and you move them.
- Search (⌘K) still looks across every workspace, and shows no workspace tile yet.
- The "unread" dot from the design isn't built: the app doesn't track unread messages yet. The dot means a bot is
  working, or waiting on you.
- Not built: collapsible groups in the sidebar (the app has no group tree there), drag and drop.

Tests: none new (the model is Backend's, with its own tests). Nothing was tried in the running app: the switcher and
its popover, the sheets, moving and duplicating, the shared-bots choice, ⌘1 to ⌘9, the chip, notifications and the banner.

### Workspaces: Tester's findings fixed (2026-11-18)
- Taking shared bots out of a moving group can't leave it empty (`groupWouldBeEmpty`; copy them instead).
- An unreadable `workspaces.json` is reported (`isUnreadable`), changes are refused (`unreadable`, before any copy is made) and it is only set aside by `resetUnreadable()` (kept as `workspaces.unreadable-<time>.json`).
- Workspace names are unique ignoring case (`nameTaken`, so no second "General"). Deleting into itself says `sameWorkspace`.
- Tests: 4 new/changed; suite 591, 0 failures, 3 skips.

## Workspaces: damaged-file banner, scoped search, Apps note (2026-11-18)

Three loose ends from the workspaces UI.

- **Damaged workspaces file** (`WorkspaceCenter.damaged`, `WorkspaceBanner`): when the file that says which workspace each
  bot and group is in exists but can't be read, a banner in the sidebar says so and offers **Reset Workspaces**. Until then
  everything shows in General and moves, Add Workspace and Duplicate are refused (Backend's `unreadable`), so nothing is
  overwritten. Reset calls `resetUnreadable()`: the old file is set aside and kept, never deleted, and a message names it.
  A move that fails for this reason also raises the banner.
- **⌘K search** (`switcherItems(allWorkspaces:)`, `QuickSwitcherSheet`): searches only the workspace you're in, and says so
  in its placeholder. An **All workspaces** checkbox (shown once you have more than General) widens it, and then every chat,
  bot, group and message hit carries its workspace's tile and name, so two bots with one name can be told apart. Pages and
  actions are the same everywhere. Opening a result from another workspace switches to it.
- **Apps**: a plain line under the page title, "Shared across all workspaces", shown once you have more than General.

### Decisions
- Reset is one click with no confirmation, because it deletes nothing: the old file is kept beside the new one.
- A result's workspace is worked out from its chat, bot or group, not stored on the result, so the search core is unchanged.

Tests: none new (UI only; the core behaviour is covered by Backend's tests). Not tried in the running app: the banner and
Reset, the scoped search and its checkbox, the tiles on results, and the Apps line.

### Workspaces: wrong-typed fields and a backup (2026-11-18)
- `workspaces.json` is read strictly: a missing key is fine, a key with the wrong type (`"groups": "oops"`, `[]`) makes the file unreadable, so the banner and Reset apply and nothing is dropped silently.
- Each write keeps the last good file as `workspaces.json.bak`.
- Tests: 2 new; suite 593, 0 failures, 3 skips.

### Workspaces: Move on every row, even before you have a second workspace (2026-11-18)
Oscar right-clicked a group chat row in Chats and saw only Open in New Window, Save as Skill and Delete Chat: the Move
option existed on the Bots and Groups pages only, and was hidden entirely until a workspace other than General existed.
- **Chat rows** now have `ChatWorkspaceMenu`. A group chat moves its group and bots ("Move <group> and its bots to
  Workspace"); a one-to-one chat moves its bot and chats ("Move <bot> and its chats to Workspace") and also offers
  "Duplicate <bot> into Workspace". If the bot is in a group, the item offers to move that group instead, since a bot in a
  group can't go alone.
- **Bot and group rows** use the same wording, so each item says what moves.
- With only General, every one of these shows "Move to Workspace… (add a workspace first)", which opens the Add Workspace
  sheet, instead of disappearing.
- Shared helper `destinations(_:kind:)` builds the destination list for all three menus.

Tests: none new (UI only). Suite 597, 0 failures, 3 skips. Not tried in the running app: the three menus, the add-first
item, and the group-instead item for a bot in a group.

### Workspaces: duplicate a group, and "is this team here?" (2026-11-18)
Oscar wants the same team (the Dev team) in Biscuit as in Launchpad. The team card said "Open" because a team was installed in another workspace.
- `duplicate(group:into:name:)` copies a group and every member bot into a workspace: own folders, own empty memory, no sessions, empty project folder, fresh summary. Lead and member order are kept, a deleted member is left out, and a failure part-way removes the copies it made. A taken group name becomes "Name (2)"; so do bot names, so mentions stay unambiguous. An explicit `name` must be free. Refused while the workspaces file is unreadable.
- Each copy records `GroupOrigin` (copied from, and the root). `familyId(ofGroup:)` is the original group's id through copies of copies; `team(family:in:)` is "is this team in workspace X"; `workspaces(holding:)` says where else it is.
- `addTeam(pack, to:)` for the team card: already there is `.alreadyThere` (Open), in another workspace is `.copied`, nowhere is `.installed` from the pack then placed there.
- Tests: 13 new; suite 604, 0 failures, 3 skips. Not hand-tested.

### Workspaces: the same team in more than one workspace (2026-11-18)
Oscar was in Biscuit, wanted his own Dev team there, and the Marketplace card said "Open" and opened the one in Launchpad.
- **Team card** (`MarketplaceView`): "Open #<group>" only when that team is in the workspace you're in (matched by family, so
  a copy counts as the same team). Otherwise "Add to <workspace>" (plain "Add team" while only General exists). If another
  workspace already has the team, a short confirm says it makes your own copy; if nothing has it yet, it installs straight
  away. Both go through Backend's `addTeam`, which replaces the old `AppModel.hireTeam` (removed).
- **Duplicate <group> into Workspace**: on a group's right-click menu in the Chats list (group chats), the Groups page and
  the Bots page (for a bot in a group). The current workspace is left out of the destinations. The confirm sheet
  (`MoveSheet`, new `duplicateGroup` kind) says what's copied: bots, lead and order, with their own empty memory, chats and
  project folder, and that a taken name gets a number.
- **Copied from <group> in <workspace>** under the group's name in its info, like bots already show.

Tests: none new (UI only; the core is covered by Backend's tests).

### Workspaces: renaming a group (2026-11-18)
Each workspace can name its copy of a group differently. `WorkspaceStore.rename(group:to:)`:
- Trims the name and drops a leading "#"; empty is refused (`emptyName`). It only has to be unique among the groups in the same workspace, ignoring case (`nameTaken`); another workspace may use the same name, and changing only the case of its own name is fine. Refused while the workspaces file is unreadable.
- Safe by design: the group's id and folder never change, and routines, hand-offs, chats and "Copied from" notes all point at the id, so they follow. The group's chats keep any title you gave them and follow the default "#Name"; the heading the app wrote in SUMMARY.md follows, and nothing the lead wrote is touched.
- Note: the app's group edit sheet saved the name straight through `GroupStore.save`, with no uniqueness check; it should call this instead.
- Tests: 4 new; suite 608, 0 failures, 3 skips. Not hand-tested.

### Workspaces: Rename Group (2026-11-18)
Oscar wants each workspace to name its own copy of a group differently.
- **Rename <group>…** on a group's right-click menu in the Chats list (group chats, and one-to-one chats whose bot is in a
  group), the Groups page and the Bots page (a bot in a group). It opens `RenameGroupSheet`: the current name filled in,
  Backend's error text shown under it if the name is taken in that workspace, Rename disabled while the name is empty or
  unchanged. The item shows even when only General exists.
- **One call for both routes**: `WorkspaceCenter.rename(group:to:)` wraps Backend's `WorkspaceStore.rename(group:to:)`,
  reloads, and the sidebar, chat header and "Copied from" lines follow. The group's own edit sheet now uses it too when the
  name changed, so it can no longer create a duplicate name in one workspace; a refusal shows as an alert and nothing is saved.
- A name only has to be unique within the group's own workspace, so "Dev Team" and "Biscuit Dev" (or the same name in two
  workspaces) are fine.

Tests: none new (UI only; the core is covered by Backend's tests).

### Workspaces: the 15-member team (2026-11-18)
Oscar added the Dev team to Biscuit and it showed 15 members, each role twice ("Lead" and "Lead (2)").
- **Root cause.** The source group was already broken, and the copy faithfully copied it. Moving the team to a workspace while its bots were shared with another group gave the moving group its own copies (8). Then `Hiring.hireTeam` ran again for the pack: it only checked whether each *original* bot id was in the group, saw it wasn't (the group now held copies), and added the 7 originals back, which also sit in another workspace: 8 + 7 = 15. `addTeam` then copied that 15-member group.
- **Fix.** `hireTeam` on an existing group now counts a role as present if the group has the bot or a copy of it (`WorkspaceLayout.rootBot` follows copies of copies; a bot hired under a numbered id is noted in `roles`), and only adds a missing role from, or hires it into, the group's own workspace. A new group only reuses General bots. `addTeam` installing a team nowhere else now builds it straight in the target workspace (reusing that workspace's bots, otherwise new ones), so a lone bot elsewhere is never reused or moved.
- **Repair (nothing is deleted without asking).** `repairPlan()` lists, per group, members from another workspace or a role held twice, and the copies nobody then uses (in no group, no chat, memory still empty). `applyRepair` only takes those members out of the group (never the lead; the old group file is kept as `group.before-repair.json`; every bot stays). `removeUnusedCopies(ids)` re-checks each and moves them to the Trash, so they can be put back. On Oscar's real data the plan is 7 + 7 members and 7 unused copies; the originals in Launchpad are untouched.
- **Tests.** 8 new (Oscar's sequence, one of each in order, lead once, `addTeam` twice adds nothing, fresh install, repair plan/apply/backup/unused/lead). Suite 616, 0 failures, 3 skips. Not hand-tested.

### Workspaces: Repair Workspaces screen (2026-11-18)
For groups that picked up extra bots (a move followed by re-adding a team), on Backend's `repairPlan()`, `applyRepair(_:)`
and `removeUnusedCopies(_:)`. It only ever runs on a click.
- **Where**: Settings has a Workspaces section with **Repair Workspaces…**, and the sidebar shows a **Review…** banner while
  any group needs step 1. The banner is only for step 1; unused copies alone don't raise it (a bot you just duplicated would
  count), but they show on the screen.
- **Step 1**: each affected group, with the members that would come out and why ("lives in Launchpad", "the same role is
  already in the group"). **Take Them Out of the Groups** applies it. It's disabled, with the names, while a chat in an
  affected group (or a chat with a bot being taken out) is working. The note says nothing is deleted, the lead stays, and the
  old group file is kept as `group.before-repair.json`.
- **Step 2** (after step 1, optional): the copies nothing uses, each with a checkbox, all off. **Move to Trash** sends the
  ticked ones; the line says they can be put back. Anything that has been used since is left alone and the result says so.
- **Afterwards** a line says what happened, including the backup file name. The plan is re-read when the screen opens and
  after each step.
- `WorkspaceCenter.repair`, `needsRepair`, `repairBlockers(_:)`, `applyRepair(_:)`, `removeUnusedCopies(_:)`.

Tests: none new (UI only; the core is covered by Backend's tests). Not tried in the running app: the screen, the banner,
the busy block, and both buttons.

### Composer: scroll long pasted text with the trackpad (2026-11-18)
A vertical-axis text field clips past its line limit and has no scroller, so a long paste could only be scrolled with the arrow keys. The chat composer (one-to-one and group) and the Create ticket note now sit in `GrowingScroll` (`MacSupport.swift`): it grows to a maximum height (200, 70 for the note), then scrolls inside with the trackpad or wheel, pinned to the end while typing. Return, `@` and the key handlers are unchanged. Quick Ask is a single-line field and is unchanged. Not tried in the running app.

### Full freedom still showed permission prompts (2026-11-18)
Oscar: "full freedom doesn't seem to be working, they are still asking me for permission".
- **Reproduced with the real CLI** (three tiny Haiku calls, no hook on the first): with the flags Launchpad uses for a normal bot (`acceptEdits`, Bash and apps allowed), Claude Code itself refused `WebFetch` ("Claude requested permissions to use WebFetch, but you haven't granted it yet"); the bot then tells you it needs permission. The guard never saw it: it has no objection to WebFetch, WebSearch, sub-agents or skills, so it returned a plain pass, and a pass hands the decision back to Claude Code's own check, which a headless run answers with "no". Only the guard's *ask* verdicts were turned into an allow in Full freedom.
- **Fix.** In Full freedom (and not locked down) a pass is now also an allow (`GuardHook.run`), which skips Claude Code's own refusal. Checked with the real CLI: with an allow hook the same WebFetch ran; and a tool the bot is explicitly denied (read-only bots use `--disallowedTools`) stays unavailable even with an allow hook, so Never/read-only still mean no. `.deny` verdicts (Never, Launchpad's own files, credentials, the environment, the Keychain) are never turned into an allow; a locked-down bot is not in Full freedom and keeps its plain pass and cards.
- **Other cases, by design (no change):** one-to-one chats always ask; locked-down bots ask; a group's mode is per group id, so a *copy* of a group (Add to Biscuit, Duplicate Group) starts in Ask me, because a copy shouldn't quietly inherit a weaker setting; a bot already mid-reply keeps the mode it started with and picks up the change on its next reply; plan cards follow the separate "Plan cards" setting; Codex bots have no guard.
- **Tests:** 2 new and 1 updated; suite 621, 0 failures, 3 skips.

### Approval card says which mode the chat is in (2026-11-18)
`LiveApprovalCardView` shows a small line under the category: "Group mode: <Full freedom / Ask me>" in a group chat, "One-to-one chats always ask" in a one-to-one chat (nothing for a chat the app can't find, such as a Create ticket run). So a card that still appears says at once which mode applied. Untested in the running app.

### Keep Full freedom? when copying a group (2026-11-18)
A copied group starts in Ask me, so it never quietly gets a looser setting. When the original is in Full freedom, the copy now asks:
- **Duplicate Group into Workspace** (`MoveSheet`): a radio choice, "Start in Ask me" (default) or "Keep Full freedom", shown only for a group in Full freedom.
- **Add to <workspace>** on a team card: the copy confirm gets two buttons, "Add a Copy, Start in Ask me" and "Add a Copy, Keep Full freedom", only when the team it copies is in Full freedom. A fresh install has no original, so it asks nothing.
- The choice is applied with the existing `setApprovalMode`, after the copy exists. Groups in Ask me are unchanged and aren't asked.

Not tried in the running app: both prompts and that the copy's mode comes out as chosen.

### Teams finish their work: no routine "Keep going" (2026-11-19)
Oscar: the "Keep going" pause is annoying; the team should finish tasks.
- **What paused a run:** only the group's hand-off limit (default 3, a stepper of 1 to 20). `drive` counted hand-offs across the whole task, so any normal multi-step job passed 3 and the app posted "Keep going?". There is no turn limit, per-run budget or one-to-one pause behind it (no `--max-turns` anywhere).
- **Now a run stops only when it's done, a bot asks you (question, plan card, approval), or it's stuck.** Stuck is (1) a loop: `LoopDetector` sees the same bot hand the same work to the same people three times with nothing new in the message (words compared, ignoring numbers and @mentions; a hand-off to someone else, new work, or a reply that hands nothing on never counts), also between two members bouncing it back and forth, and (2) a safety cap (`RunLimits.maxHandoffs`, default 60, 3 to 500, saved in the data folder and protected from bots, read each run). Both give `GroupOutcome.loopDetected` / `.handoffLimitReached` with a reason (`stuckReason`), never a routine pause.
- **The group's own "hand-off limit" is ignored** (still stored, so old groups still load). Token controls (auto-compact and the context checks) are untouched.
- **App:** the run reads the setting; a stuck stop shows its reason with Continue. Settings UI and removing the group stepper are Frontend's.
- **Tests:** 11 new, 1 rewritten; suite 632, 0 failures, 3 skips. Not hand-tested.

### Teams finish their work: the Keep going UI is gone (2026-11-19)
On Backend's `RunLimits` (`c48c44d`). A group run no longer pauses for a hand-off count.
- **Removed**: the group "Hand-off limit" stepper (Rules section), the "hand-off limit N" text on the Working screen and the
  Members tooltip, the Rules footer line about it, and the README line. Groups still store the old number so old files load.
- **Stuck stops** (a loop or the safety cap) show one notice with the reason and **Continue** and **Stop** (Stop dismisses the
  notice and leaves the team stopped). It replaces the "Keep going" button; Continue sends "Continue.".
- **Settings › Group runs**: "Stop a run that loops without progress after N steps" (3 to 500, default 60), saved through
  `RunLimitsStore`, read at the start of each run. The Token use footer no longer says to keep hand-off limits low.

Tests: none new (UI only; the core is covered by Backend's tests). Not tried in the running app: the Settings stepper, and the
Continue and Stop notice.

### Asks addressed to Oscar: the core (2026-11-19)
Oscar can't find what a long bot message needs from him. Bots now end a message with a "Needs you" block (team notes); this is the part that finds it (`Chat/Asks.swift`). No UI.
- **`AskParser.parse` / `split`.** An ask is a "Needs you" heading (and what follows), or a line or paragraph that starts with `@oscar` (after list or quote marks and bold). A mention inside a sentence ("thanks @oscar for the review") is an ordinary mention. Choices are the list lines under it (`-`, `*`, `•`, `1.`, `1)`, `a)`, `A.`), also when a blank line sets the list apart. Code blocks are ignored, `@oscars` and `@oscar-2` aren't you, the last ask in a message wins, and lengths are capped (600 characters, 8 choices). `split` returns the report with the ask lifted out, for pinning the ask at the top. `AskParser.handles(forFullName:)` adds your first name if it isn't "oscar".
- **Open or done.** `AskBook.open(in:chatId:done:)`: an ask (from a finished bot message) is open until you write anything after it in that chat, or it's marked done. Marks live in `AskStore`, in Launchpad's data folder (added to the guard's protected list), so a bot can't close an ask; nothing is written to the chat itself.
- **Across chats.** `AskInbox(paths:).open(workspace:)` lists open asks newest first, for one workspace or all (chats untouched for 14 days are skipped, for speed); `counts()` gives the number per workspace for the switcher badge; `markDone` / `markOpen`. `AskBook.notice` gives "Needs you: …" for notifications.
- **Tests:** 21 new; suite 653, 0 failures, 3 skips. Not hand-tested.

### Needs you: asks addressed to Oscar stand out (2026-11-19)
On Backend's `AskParser`, `AskBook` and `AskInbox` (`d26701e`). New `AskViews.swift`.
- **Callout**: a bot message with an ask (a "Needs you" block or an `@oscar` line) shows a highlighted **Needs you** box first
  (accent colour, icon and the words) with the ask and its choices as buttons that reply with that choice. A long report is
  folded under **Show report** (over 700 characters or 12 lines); a short one just shows. Once you've replied or marked it done
  the box turns grey and says "done". **Mark done** is in the box.
- **Count**: on the sidebar's Chats row, and on each workspace's entry in the switcher (an icon and the number).
- **Needs you list**: a toolbar button on the Chats page with the count; its popover lists open asks in this workspace, newest
  first, each with **Open** (the chat) and **Mark done**.
- **Notifications**: a reply that asks you something posts "<bot> needs you" with "Needs you: <the ask>" instead of the
  generic reply text.
- `AskCenter` keeps the open list, re-read off the main thread when a reply ends and after you send a message; whether one
  message's ask is still open is worked out from the messages the app already holds. Asks are matched on "@oscar" (the
  default handle); a message with no ask is untouched.

Tests: none new (UI only; the core is covered by Backend's tests). Not tried in the running app: the callout with real bot
messages, the choice buttons, the badges, the list, and the notification text.

### Composer: Shift+Return and dragged or pasted screenshots (2026-11-19)
- **Shift+Return** inserts a new line at the cursor (`insertNewlineIgnoringFieldEditor`, with a fall-back that appends). Plain Return
  still picks a mention or sends; the `@` and `/` handlers are unchanged. Cause: only a Return handler existed, so Shift+Return
  fell through to the field's submit.
- **Drag and paste images** (`AttachmentIngest.swift`): the chat now accepts file URLs, promised files and raw image data
  (PNG, TIFF, JPEG), not just file URLs. Each is saved as a file in a temporary folder (a TIFF becomes a PNG, a name like
  "Screenshot 2026-11-19 at 10.12.03.png" is kept or made) and attaches as the same chip a Finder file does; the chat copies it
  into its Inbox on send. ⌘V does the same (`onPasteCommand`); pasted text, including text that came with an image, still pastes
  as text. Cause: the drop target only took `URL`s, and the corner screenshot thumbnail drags as image data or a file promise.
  One-to-one and group chats share this composer; Create ticket and Quick Ask have no attachments.

Not tried in the running app: Shift+Return with the scrolling box and the pickers, a corner-thumbnail drag, a browser image drag,
and ⌘V of a screenshot and of text.

### Asks: by name, a headline, a kind, and a pinned list (2026-11-19)
Oscar still misses asks in long messages, and some are addressed by name ("Oscar, please open the confirmation email…"), not `@oscar`. For the Needs you card (`workspace/NEEDS_YOU_CARD_DESIGN.md`). All in `Chat/Asks.swift`.
- **By name.** A sentence that starts with your name ("Oscar, …", "Oscar: …", "Oscar - …", "@oscar please …", "Oscar can you …") and asks for something (a `?` or a request word) is an ask, but only in the message's last paragraph (with its list): if the bot kept writing after it, it was a status line. Thanks and news ("Thanks Oscar", "As Oscar said", "Oscar's review", "Oscar, here is the report"), email addresses, paths and code spans are not asks. Explicit asks (`Needs you`, a line starting `@oscar`) behave as before and win.
- **Filler isn't an ask**: "let me know if you have questions", "feel free to ask", "hope this helps", "any questions?" (unless the ask has real options).
- **`ParsedAsk`** gains `source` (explicit or byName), `headline` (the first sentence, at most 20 words), `detail` (the rest), `kind` (decision when there are options, task for a request to do something, otherwise question), and `doneReply` / `declineReply`, which say what was done ("Done: …") so a bot isn't left guessing.
- **Open:** an ask made by name also closes when the same bot goes on talking afterwards; an explicit one doesn't. Your reply or Mark done closes either.
- **Pinned:** `AskBook.pinned(in:chatId:done:)` and `AskInbox.pinned(chatId:)` give one chat's open asks, newest last, for the tray above the composer.
- **Tests:** 13 new; suite 666, 0 failures, 3 skips. Not hand-tested.

### Needs you becomes a card, pinned above the composer (2026-11-19)
Replaces the highlighted-text callout, from Designer's sketch (`NEEDS_YOU_CARD_DESIGN.md`) and Backend's wider detection (`b5204df`).
- **`NeedsYouCard`**: its own block, not text in the message. Flag icon, the words NEEDS YOU, the kind (Question, Decision, Task)
  and the bot, a 4 pt amber bar and border, amber in both themes (never red, which means error; colour is never the only signal).
  The headline is the ask in at most 20 words, 20 pt; any more of the ask is under "More".
  - **Decision**: one 44 pt button per choice (4 shown, "More choices" for the rest), sending the choice as your reply.
  - **Task**: **Done** (sends "Done: <headline>") and **Can't right now** (sends "I can't do this right now: <headline>").
  - **Question**: the reply box, focused, with **Not now**. Every card has a reply box; Return sends, Shift+Return is a new line.
  - ⋯ menu: **Handled elsewhere, no reply** (the same call as Mark done). The long report is folded under "Show <bot>'s report (N lines)".
  - Replies go through the composer's path (`replyFromNotification`), so a busy bot is steered and the normal notifications run.
- **`NeedsYouTray`** above the composer: open asks for the chat, newest as the full card (scrolls inside past 340 pt), older ones as
  one-line rows (max 3, then "+N more" opening the Needs you list; tap a row to swap it in), a "N need you" label, and **Hide**
  that leaves a thin bar. It reads the open list from the messages the app holds (`AskBook.pinned`).
- **In the transcript**: where the ask was made, a one-line amber banner while it's open (the card is pinned below, so the
  buttons aren't repeated); afterwards a quiet grey line: "You answered · Task · “Done…”", "Handled · no reply" or "Answered in chat".
- `AskCenter` now caches the hand-marked ids; the old `askTick` is gone. Amber dark `#43331B` is the 18% tint Designer suggested
  for a very dark background; the app's dark is darker than the sketch assumed, so check it first.
- Not done: ⌘1 to ⌘4 for choices (they're the workspace shortcuts) and the one-time border pulse.

Tests: none new (UI only; detection is covered by Backend's tests). Not tried in the running app: the card and tray with a real
ask, the buttons, Hide, stacked asks, and the transcript lines.

### Steer now in a group (2026-11-19)
What existed: in a **one-to-one** chat, writing to a busy bot already steers it: `TurnQueue` stops its current run (Stop's SIGINT, which
keeps the session) and the next turn carries on with your words, told not to start over. In a **group**, writing to a busy team only
`interject`ed: the message waited until the current turn ended before the bot you @mentioned (or the lead) answered.
- **Core** (`GroupOrchestrator.steer(_:)`): like `interject`, but for a turn being stopped for your message. That turn's stop no
  longer ends the run (`outcome(of:)` consumes the steer flag), so the @mentioned bot or the lead answers you straight away and the
  team carries on. A stop without a steer still ends the run. 3 tests.
- **App**: while a group is working, a **Steer now** button under the composer and **⌘Return** (Return still queues for the team's next
  turn, and the hint and placeholder say so). It cancels the running step(s), keeps each bot's session, and posts a "Steered: <who>
  will answer this now …" line so you can see it landed; the answer follows as the normal reply. `send(chatId:steerNow:)` and
  `submit(...steerNow:)`. In a one-to-one chat nothing changes: Send already steers there, and the hint says so.
- Every engine is stopped the same way (cancel the run, bots re-read the chat), so no per-engine fallback was needed.

Not tried in the running app: the button and ⌘Return in a working group, a steer that @mentions another bot, and with Codex and
local bots.

### Always-on skills: the core (2026-11-20)
Oscar wants to keep design skills on while the team builds, without typing `/skill` each time. Core only (`ActiveSkills.swift`); the button and popover are Frontend's.
- **Model.** `ActiveSkillsStore` saves which skills are on, per chat and per group, in the data folder (protected from bots). A group's set applies to every group chat and so every bot in it; a chat can add to it. Capped at 8 per chat (group plus chat counted together, so a group-wide switch must fit every chat of that group), with a plain error. Unknown skills are refused; switching off always works. A moved group keeps its set (same id); a copied group starts with the same set (`duplicate(group:)` copies it) and is separate afterwards.
- **Prompt.** `ActiveSkillsPrompt.section` lists each skill (name, its "use when" line clipped to 220 characters, path) and tells the bot to apply them to anything it builds and to read a skill's file only when it starts building, not to paste it. It reports `estimatedTokens` for the cost line. The app adds it to each run's instructions (`AppModel.prepareRun`).
- **Design skills.** `DesignSkills.importAvailable` imports `frontend-design`, `ui-ux-pro-max` and `dataviz` only, using the existing `SkillStore.importSkill` (never replaces a skill), and returns a report. On this Mac it finds `frontend-design` and `ui-ux-pro-max` (in the synced skills folder); `dataviz` isn't there. `DesignSkills.ordered` puts them first in a checklist.
- **Tests:** 12 new; suite 681, 0 failures, 3 skips. Not hand-tested.

### Apply skills: always-on skills in the composer (2026-11-20)
On Backend's `ActiveSkillsStore`, `ActiveSkillsPrompt` and `DesignSkills` (`b2c178a`). New `ActiveSkillsViews.swift`.
- **Skills button** beside the + (it reads "Skills · 2" when two are on). Its popover is a searchable checklist, design skills first (tagged
  "Design"), each with its "use when" line; switching one saves at once. In a group chat an **Apply to the whole group** switch chooses
  whether new switches apply to this chat or every chat of the group (a skill on for the group is tagged "Whole group").
- **Cost**: a line reads "N on, adds about T tokens to every message" (Backend's estimate) and turns amber past three skills, with a note
  that a handful is plenty. The cap is 8; going over shows Backend's plain error text in the popover. Switching off always works.
- **Chips** above the message box show what's on (a group-wide skill has a group icon); the x switches it off (for the whole group when
  it's a group one).
- **Add design skills from this Mac** (shown while any of `frontend-design`, `ui-ux-pro-max`, `dataviz` is missing from the library) runs
  `DesignSkills.importAvailable` and says what it found. Nothing else is imported.
- `ActiveSkillsCenter` holds the saved set (installed with the other centres); bots get the list through Backend's prompt section.

Tests: none new (UI only; the store and prompt are covered by Backend's tests). Not tried in the running app: the popover, the group
switch, the chips, the import, and a bot actually applying a skill.

### Spawn a group from chat: the core (2026-11-20)
Oscar: ask any bot for a team for a job and launch it from the chat. Core only (`TeamProposal.swift`); the card is Frontend's, the bot instructions Chief of Staff's.
- **The block a bot writes:** one fenced ```` ```team-proposal ```` block of JSON: `goal`, and up to 3 `options` (label Lean, Recommended or Full; group `name`, optional `emoji`, `lead` = a member's `key`, `members` of `{key, name, role, template?}`, `skills`, `connectors`, `notes`). `template` is a catalog role id; anything else makes a custom bot.
- **`TeamProposalParser.parse`** takes the last block. It refuses: no block, over 12,000 bytes, not JSON, or no usable option. Per option it drops (with a reason in `dropped`): no name, no members, more than 8 members, a missing or repeated key, a lead who isn't a member, a repeated label, more than 3 options. Text is cleaned: one line, hidden characters stripped, no `@` or `#` in names (so a name can't tag anyone), lengths capped (name 40, role 160, notes 400). `stripped` removes the block for the chat.
- **`WorkspaceStore.launch(option, goal:, in:)`** is the only call that creates anything. Every bot is new and in the target workspace (nothing reused or moved); templates keep their catalog setup, custom bots get the role as instructions and can edit only their own folder. Bot and group names are numbered when taken in that workspace. The group always gets standing rules: lead plans and hands out work, and **asks before posting, sending, publishing, buying or deleting**; it starts in Ask me. Skills are switched on for the group (unknown ones are reported); connectors that are set up are turned on for the group, the rest are returned as `missingConnectors` for the card to say so. It returns the group, the bots by key, and `firstMessage` (the goal, the team and the ask-first line) for the app to send the lead. Refused while the workspaces file is unreadable; a failure part-way removes everything made.
- **Tests:** 13 new; suite 694, 0 failures, 3 skips. Not hand-tested.

### Proposed team card: spawn a group from chat (2026-11-20)
On Backend's `TeamProposalParser` and `WorkspaceStore.launch` (`0830307`). New `TeamProposalViews.swift`.
- A bot's finished reply with a `team-proposal` block shows a **Proposed team** card in the chat; the block itself is taken out of the text.
  The card shows the goal, a tab per option (Lean, Recommended, Full), the group name and emoji, each member with a one-line role and a
  Lead tag, the skills it will switch on, the notes, and any option that was left out with the reason. A bad block shows a plain warning.
- **Connectors**: ready ones say so; missing ones say "Add X in Apps first". The card names the workspace it will create the group in
  (the chat's own) and says the team **starts in Ask me** and asks before posting, sending or publishing.
- **Launch** calls `launch` in the chat's workspace (`WorkspaceCenter.launchTeam`), reloads, opens the new group chat and sends the first
  message (the goal and the team) to the lead. **Tweak** lets you rename the group and take members out (never the lead) before launching.
  Afterwards the card says "Launched as <group>" with Open, plus any apps still to add and any skill not in the library. Which message
  launched which group is remembered, so a card can't launch twice by accident after a restart.
- Nothing is created until Launch; parsing creates nothing.

Tests: none new (UI only; the parser and launch are covered by Backend's tests). Not tried in the running app: the card with a real
proposal, the option tabs, Tweak, Launch, and the first message reaching the lead.

### Proposed team card: shows access and what gets switched on (2026-11-20)
From Tester's findings on `ae50e07` (the card side; the kickoff @mentions are Backend's).
- Each member shows the access it will get: a catalog role keeps its own level (a "shipper" or "backend" template is **Full access**), a
  custom bot can edit only its own folder. Full access is amber, with its explanation on hover.
- A line under the members names who gets Full access and says Tweak can take them out.
- A connector you already have now reads "you have it, so it will be switched on for the whole group" instead of "ready".

Not tried in the running app.

### Spawn a group: kickoff and access fixes (2026-11-20)
Tester found the kickoff message @mentioned every member (up to 8 replies at once, the lead not planning first) and that catalog bots such as shipper came out with Full access.
- **Kickoff.** `firstMessage` lists the team by name and role with no `@`, then asks the lead by name to plan first. Verified with the group's own mention matcher: it finds nobody.
- **`@` in text.** Goals, roles and notes turn `@` into `(at)` (so `a@b.com` still reads as an email and `@everyone` can't mention anyone). A look-alike `@` was tried first and is not safe: the mention matcher folds it back. `launch` cleans names and roles again itself, so a tweaked or hand-built option can't carry a mention either.
- **Access.** A proposal never grants Full access: a catalog bot with Full access starts at "edit its own workspace" (saved on the bot), and `LaunchedTeam.cappedAccess` names them. You can raise it on the bot afterwards.
- **Tests:** 2 new; suite 696, 0 failures, 3 skips.

### Proposed team card matches Backend's access cap (2026-11-20)
Backend's `c7ed7b5`: launch never grants Full access, so a catalog role that has it (shipper, backend, …) starts at "edit its own workspace".
- The card shows that level for such a member (no amber), with a line naming who it applies to and saying to raise it on the bot afterwards;
  the earlier "Full access, take them out with Tweak" warning is gone.
- After a launch the card says which bots "started with limited access" (`LaunchedTeam.cappedAccess`, kept on `TeamLaunchRecord`).

Not tried in the running app.

### The shared browser no longer closes when a bot's run ends (2026-11-20)
Oscar: a browser a bot opened for him to sign in to closed when another bot started.
- **Cause, reproduced against the real `@playwright/mcp` server** (headless, a throwaway profile, two MCP sessions): the server opens the browser lazily, for whichever bot session first uses it, and tears it down when that session closes, which is when that bot's reply ends. With the app's existing `--shared-browser-context` flag, bot A opened a page, A's session closed, and bot B got a blank `about:blank` browser. If a session that had already opened the browser stayed connected, B saw A's page. The earlier shared-browser fix (one server for all bots) kept the *server* alive but not the *browser*. Without the flag, a second bot gets "Browser already in use", so the flag stays.
- **Fix.** The app now keeps a session of its own connected to the shared server and opens the browser on it (`BrowserHold` builds the messages, `SharedBrowserHost` sends them). It does this when a bot run that has the Browser app starts (not at app launch, so no window appears until a bot needs one), re-checks the session with a ping each run, and reconnects if it's gone. Nothing a run does ever closes the browser; only `closeBrowser()` (for a Close button) or quitting Launchpad does. `heldSince`, `isOpen` and `changes` on the host are for a "Browser open" indicator.
- **Not done, on purpose:** a profile per bot. Bots share one browser so you sign in once; per-bot profiles would need a server per bot, and the collision they'd prevent is already prevented by shared mode.
- **Can't test here:** the running app (a headed window, the real Claude/Codex clients closing their MCP sessions, an idle session timing out after hours). Tests cover the messages and response check (4 new; suite 700, 0 failures, 3 skips). A bot's first run right after Launchpad starts, before the server is ready, still uses its own browser that closes with the run.

### Skills chips removed; "Browser open" indicator (2026-11-20)
- **Skills**: the row of chips above the message box is gone. The Skills button already shows the count ("Skills · 2") and is highlighted
  (accent fill and border, sparkles icon) whenever any skill is on; each active skill is ticked in its popover, which is also where you
  switch one off, and where the cost line stays. `ActiveSkillChips` is deleted.
- **Browser open** (`BrowserViews.swift`), on Backend's `a0327b0` (`SharedBrowserHost.isOpen`, `heldSince`, `closeBrowser`): while the
  shared browser is open the chat header shows "Browser open · N min" with a **Close** button (its help text says a sign-in there is
  lost and the next bot that needs a browser opens a new one). It's one browser for all the bots, so it can't say which bot opened it.
  It's re-read every 5 seconds, since the host isn't observable.

Tests: none new (UI only). Not tried in the running app: the indicator appearing and disappearing, Close, and the Skills button highlight
without the chips.

### Hardening: sandbox, guard, group prompts and the updater's git (2026-11-20)
Part of the security review. Details of the review are kept private; this is what changed.
- **Sandbox, every bot.** Bots can no longer write the files that control them (`bot.json`, `group.json`, `connectors.json`, `routines.json`, chat history), the app's own source folders and scripts, git hooks in the source checkout, or places that run code later (shell startup files, LaunchAgents and cron, git's global config, the SSH folder). The latter list used to apply to locked-down bots only. The app still writes all of these itself. Bots keep `CLAUDE.md`, `MEMORY.md`, their workspace and the skills library.
- **Guard.** The same control files are protected for engines the kernel sandbox doesn't cover. More places count as credentials (git config, `.env`, shell history, Launchpad's chat history). Brace lists and ANSI-C escapes no longer hide the data folder in a write.
- **Group prompts.** A bot's message reaches the next bot quoted line by line, with a note that quoted lines carry no authority, so nothing in one bot's text can pass as the user.
- **Updater.** Every `git` the app runs in the source checkout ignores hooks, filesystem monitors, credential helpers and the user's global config, and drops `GIT_*` variables. A fetch only goes ahead when `origin` is Launchpad's own GitHub repository and the checkout has no URL rewrites.
- **Not done here:** building from a clone bots can't write, signed commits and branch protection, a separate GitHub identity for bots, pinned connector versions, and `scripts/update.sh`'s own git calls (Shipper and Oscar).
- **Tests:** 13 new, one test's setup changed to use plain git; suite 713, 0 failures, 3 skips. The kernel rules themselves can't be exercised from inside a bot's sandbox (that test skips here), so the sandbox profile is checked as text.

## The scripts run git the way the app does, and the Actions are pinned (2026-11-20)

Follows the app's own hardened `git` (`UpdateCheck`): `scripts/update.sh`, `scripts/make-app.sh` and `scripts/release.sh` also run
outside the bot sandbox, in the source checkout, so they now run git the same way.

- **`scripts/safe-git.sh`**, sourced by all three: nothing in the checkout's config (a hook, a filesystem monitor, a credential
  helper) runs, `GIT_*` variables from the environment are dropped, and your global git config is ignored. The same settings are
  also exported as `GIT_CONFIG_COUNT` environment config, so a git started by something else underneath, such as `swift build`,
  gets them too, and TLS checks stay on with no config proxy. `trusted_origin` is the check `UpdateCheck` makes: `origin` must be
  `OscarW20/launchpad` on GitHub and the checkout must not rewrite URLs.
- **`update.sh`** checks `trusted_origin` before it fetches and stops with a plain message if it fails. **`make-app.sh`**'s version
  stamps run through the helper. **`release.sh`** keeps your global config (tagging needs your identity), checks `trusted_origin`
  before fetching and pushing, and pushes the tag with the GitHub CLI's credential helper named explicitly (`git_gh`).
- **Actions**: each workflow says `permissions: contents: read`, and every action is pinned to a commit (`checkout` and
  `upload-artifact` at the commits behind `v4`) instead of a tag. `.github/dependabot.yml` proposes pin updates monthly, grouped.
- **`SECURITY.md`**: how to report a problem privately.

Tests: no Swift changes. A throwaway repo with a filesystem monitor and a ref hook planted in it: plain git ran both, through the
helper neither ran, even with `GIT_DIR` and `GIT_SSH_COMMAND` set to hostile values; 12 origin addresses (look-alike hosts, plain
`http`, a rewrite rule) accepted or refused as expected; a config with TLS checks off and a proxy is overridden. A clone of the real
GitHub repo with the same two programs planted, one commit ahead of GitHub, then the real `update.sh`: it fetched from GitHub, built
and installed, and neither program ran; a wrong `origin` and a URL rewrite each stop the update. Not tested: `release.sh` end to end
(no Developer ID certificate on this Mac), and the Actions changes (the first CI run on this commit is their test).

### Updater: refuse a checkout whose own git config can run a program (2026-11-20)
- Before any `git` the app runs in the source checkout, its local config is read. If it defines anything that runs a program, reads more config or redirects git (filters, diff and merge drivers, pager, proxy, credential helpers, includes, URL rewrites, aliases), the app doesn't use the checkout: the update check says it couldn't check. Replaces the narrower URL-rewrite check.
- Tests: one new (each kind of key refused, clean again once removed); suite 714, 0 failures, 3 skips.

## Capture a window: screenshots and short videos for the README (2026-11-24)
- **`skills/capture-screen/`** (the skill and its script `capture.sh`; `scripts/` can't be written from a bot's sandbox, so the script lives with the skill; move it if you'd rather it were in `scripts/`). `capture.sh windows` lists an app's on-screen windows as `pid windowid size` (never titles); `shot` and `video` capture ONE window with `screencapture -l <window id>`.
- **Rules built into the script:** no whole-screen or region mode exists; the process is given by `--pid` (required), because the demo copy of Launchpad runs next to the real one and "the Launchpad window" by name could be the real one; only the app in `CAPTURE_APP` (default Launchpad) is ever captured; videos are 1 to 60 seconds with no audio; an existing file is never overwritten; a failed capture saves nothing and says how to grant Screen Recording.
- **How it is used:** `LAUNCHPAD_HOME=/tmp/lp-demo python3 scripts/demo-data.py`, start a second copy of the app on it, capture by its pid, look at every image before it is kept, then quit the copy. The skill spells out the rules (demo data only, look before keeping, delete a wrong capture at once).
- **Tested:** a screenshot of the demo copy's window, chosen by pid while the real app's window was also open (two Launchpad windows listed, the right one captured): 1913x1050 PNG showing only the demo bots and chats. Not tested: video recording, and the missing-permission message (permission was granted).
- **Found:** the demo copy shares the app's saved preferences, so a draft typed in the real app's message box showed in the demo shot (harmless text, but not demo). The skill says to check for it and clear the box first. An osascript permission pre-check wrongly reported "no" (osascript isn't the permitted process), so the script tries the capture and reports on failure instead.

### Capture: isolated demo copy, extra demo data, video tested (2026-11-24)
- **Isolation:** the demo copy of the app is a copy of `Launchpad.app` with its own bundle id (`com.example.launchpad-demo`, ad-hoc signed), so it has its own saved preferences and nothing from the real app (such as a message draft) can appear. Steps are in `skills/capture-screen/SKILL.md`.
- **Demo data:** `skills/capture-screen/demo-extra.py` adds five demo skills (one attached to Frontend, one to Reviewer) and three demo workspaces on top of `scripts/demo-data.py`'s folder (`scripts/` can't be written from a bot sandbox, so it lives with the skill). It refuses any folder not under /tmp.
- **Tested:** a new screenshot of the isolated copy, message box empty, only demo bots and chats. A 4-second video of the same window: H.264, no audio track, 3680x2392 with a black margin around the window and the mouse pointer visible; its frame showed only demo content. The earlier shot that had a real draft in it was deleted.
- **Not checked:** the demo skills and workspaces were not opened in the app (the Skills screen and the workspace switcher), so shots 5 and 6 are unconfirmed.

### Capture: demo helper path checks, no warning card, usage masked (2026-11-24)
- **`skills/capture-screen/demo-extra.py`:** the folder is resolved (every `..` and symlink followed) and must be strictly below `/tmp`; every file it writes is checked the same way, so a symlink planted inside the folder (`skills`, `.launchpad` or a bot's file) can't lead a write elsewhere. `test_demo_extra.py`: 9 tests (normal run, unset or empty, `/tmp` itself, other folders, a look-alike name, `..`, a symlink in `/tmp` pointing out, and three planted symlinks inside the folder), all pass; run `python3 -m unittest test_demo_extra -v` in that folder.
- **Demo workspaces:** the demo group and its four bots stay in General, and the other two bots each sit in their own workspace, so no group has a member in another workspace and the app shows no "Some groups have extra members" card. Group chat and Groups badge now show; the Bots badge is 4 because two of the six bots live in other workspaces.
- **Plan usage:** `HOME`/`CODEX_HOME` pointed at empty folders did not hide the real ChatGPT usage numbers, so the panel is painted out of the image afterwards (said so wherever the image is used).
- **Not done:** opening Skills and the workspace switcher in the demo copy. System Events was refused and posted mouse events were ignored; a bot can't click inside the app.

### The Needs you card is gone; the chat follows a reply and opens at the bottom (2026-11-27)
Oscar found the amber Needs you box useless and wants decisions asked in the chat, with the separate question card the bots already send.
- **Removed**: `AskViews.swift` and every use of it: the pinned amber card and tray above the message box, the amber banner and the
  folded "Show report" inside a message, the Needs you toolbar button and list, the count on the sidebar's Chats row and on each
  workspace in the switcher, and the "Needs you: …" notification text (replies are announced as before, and a question, plan or approval
  still raises its own notification). The core (`AskParser`, `AskInbox`) is untouched and now unused by the app. The approval card
  (orange icon, accent border) and the plan and question cards are not the box Oscar meant and are unchanged.
- **Following a reply**: cause: "at the bottom" was worked out from where the end marker sat, so one tall chunk of reply, an image loading
  late or a card appearing pushed the marker more than 120 points away and the chat decided you had scrolled up, and stopped following for
  good. Now `ScrollIntent` reads the scroll view's live-scroll notifications, which only your own trackpad, wheel or scroll bar send, so
  being at the bottom is your decision. While you're there, anything that pushes the end below the screen pulls the list back down;
  scroll up and it leaves you alone; scroll back to the bottom (or press New messages) and it follows again. Your own message, steering,
  and several bots speaking in a group all go through the same path.
- **Launch position**: cause: opening a chat scrolled to the bottom once, but the list is lazy and its height is an estimate until laid
  out, so it landed short, near the top for a long chat. Opening a chat (or launching the app) now lands on the bottom and again at 0.05,
  0.2, 0.5 and 1 second as it settles; opening on a particular message (pinned bar, saved message, ⌘K) still stays there.
- A question that isn't the last message isn't specially brought into view.

Tests: none new (UI only). Not tried in the running app: following a long streaming reply, a late image, a group with several bots,
scrolling up and back, and relaunching into a long chat.

### iPhone simulator: controller and a `simulator` tool for bots (2026-12-07)
- **What's on this Mac:** Xcode 27.2 with `simctl`; iPhone 16/17 and iPad simulators on iOS 18.4 to 27.0. `iOS/LaunchpadPhone` builds for the simulator (unsigned; `-disable-sandbox` so Swift macros run when the build is inside a bot's sandbox). No idb, so no taps, typing or swipes yet: `simctl` has none.
- **`SimulatorController` (LaunchpadCore/Simulator):** list devices (newest runtime first), pick one by name, UDID or "the running one", boot (waits until ready; fine if already running), shut down, build a project or workspace for the simulator (first scheme by default, its own derived-data folder per project, xcodebuild's error lines on failure), install, launch (restarts a running copy), stop, screenshot (PNG; also what the pane can poll for its mirror), the app's own log lines, open a link, light/dark. Taps, typing, swipes and hardware buttons go through idb when it's installed, otherwise a clear error saying what to install. Every command is a fixed argument list run through `env`, never a shell.
- **`simulator` tool in launchpad-chat:** one tool with an `action` (status, devices, boot, shutdown, build, run, install, launch, stop, screenshot, logs, open_url, appearance, tap, type, swipe, button). Screenshots come back as MCP image content so the bot sees the screen.
- **Tried for real** through the built `launchpad-chat`: status, run (build + install + launch the phone app on an iPhone 17 Pro), screenshot, logs, tap (refused, no idb), shutdown.
- **Not done here:** the pane (Frontend), live frames faster than screenshot polling, rotation (neither simctl nor idb has it; the Simulator app's menu does).
- **Tests:** 15 new (fake runner; parsing, commands, device picking, build-and-run, errors, input, image content, MCP). Suite 729, 0 failures, 3 skips.

### Simulator pane beside the chat (2026-12-07)
On Backend's `SimulatorController` (`297e706`). New `SimulatorViews.swift`.
- An **iPhone** button in the chat header opens a pane to the right of the conversation (not in popped-out chat windows). macOS won't let us
  embed the Simulator app's window, so the pane is a live mirror: a screenshot of the booted device about twice a second.
- **Controls**: a device picker (available simulators, "· on" when booted), the app's project folder with **Choose…** (a folder,
  `.xcodeproj` or `.xcworkspace`; remembered), **Boot**, **Build & Run** (build, install and launch through `buildAndRun`), **Home**,
  **Screenshot** (saves a PNG and attaches it to your message, so you can send it to Tester) and **Stop** (shuts the device down).
  A status line reads Booting…, Building…, Installing…, Running · bundle id, Stopped, or the error text from the controller.
- **Clicks and typing**: a click on the mirror becomes a tap at that point on the device (pixels to points at 3× for large screens, 2×
  otherwise), and a "Type into the app" field sends text. Both need idb; without it the pane says so, with the two Terminal commands,
  and Home and clicks are disabled. Swipes aren't wired in the pane.
- **Not possible**: Rotate (Xcode's tools can't rotate a simulator; the status line's help says so). Without Xcode the pane says how to fix it.
- Every command runs off the main thread through the controller, which never runs a shell.

Tests: none new (UI only; the controller's command building and parsing are covered by Backend's tests). Not tried in the running app:
the pane, the mirror's smoothness, Build & Run from the pane, the screenshot attachment, and clicks and typing (idb isn't installed).

### Simulator pane: ask before building a project (2026-12-07)
From Tester's finding 1 on `26361fb`: the pane's **Build & Run** builds from the app, outside the bots' sandbox, so a project's own build
scripts run with Oscar's access, and a bot that can write to the project could add one. Until Backend runs these builds in the sandbox,
the first Build & Run of each project folder asks: "Build this project with full access?", saying why and to build only trusted projects.
Agreeing remembers the folder (`SimulatorTrust`, kept in the app's own settings, not a file bots can write). This is a stopgap: a script added
after the first build isn't caught. Not tried in the running app.

### Simulator: review fixes (2026-12-07)
- **Pane builds are sandboxed.** The pane's Build & Run now runs `xcodebuild` (which runs a project's own build scripts) inside the same kernel sandbox as the bots, so a script slipped into a project can't write Launchpad's control files, its source, or places that run code later. The "build with full access?" prompt now only appears on a Mac without `sandbox-exec`.
- **Mirror is lighter.** The Xcode/idb check is reused for a minute and the device list for 3 seconds (forgotten after boot and shutdown), so a frame is one screenshot instead of five programs.
- **idb is found** in Homebrew's folder and pip's `~/Library/Python/<version>/bin`, which an app opened from the Dock doesn't have on its PATH. Taps count as available only when the companion is there too.
- **Typed text** goes after `--`, so text starting with a dash is typed rather than read as an option.
- **Tests:** 4 new; suite 733, 0 failures, 3 skips. Not run: a sandboxed `xcodebuild` from the app (`sandbox-exec` can't start inside a bot), and projects with Swift packages under it.

## Model switching from the members popover (Frontend, 2026-12-08)

Oscar wanted to change each bot's model without going into bot settings.
- **Members popover** (click the group's avatars): each row now has a small model menu on the right showing what the bot runs on ("Opus", "Default (Sonnet)", "Codex default"). Claude bots get Default / Sonnet / Haiku / Opus; Codex bots can switch back to Codex's default (custom names are still typed in bot settings); local bots show their model as fixed.
- **"Set all to…"** in the popover header sets every Claude member at once. With Codex or local members in the group it reads "Set Claude bots to…" and leaves those alone, since they don't share a model list.
- **Saving:** writes `Bot.model` through `saveBot`, the same setting the bot settings sheet edits, so the two stay in sync. The runner reads it when a reply starts, so a bot mid-reply shows "after this reply". No Core change.
- **Tests:** UI only; suite 733, 0 failures, 3 skips. Not tried in the running app.

### Updater: why the Update button didn't show, and a 15-minute check (2026-12-08)
- **Cause:** not a refusal. Run against the real checkout and installed build, `UpdateCheck` (fetch included) answered "1 update available"; the checkout's local config has only branch tracking, the remote and core keys, nothing the safety check refuses, and the remote is trusted. The commit had landed minutes earlier, and while the app stays in front it only checked every 3 hours (coming back to it re-checks after 10 minutes).
- **Change:** the in-app check now runs every 15 minutes (one `git fetch`). Frontend is making a failed check visible instead of silent.
- **Tests:** 1 new (keys that worktrees, `git push -u` and `gh` write locally never trip the git-config safety check). Suite 734, 0 failures, 3 skips.

## "Can't check for updates" instead of a hidden button (Frontend, 2026-12-08)

A failed update check used to hide the toolbar button silently.
- **Toolbar:** when checks fail and there's no update to show, a grey "Can't check for updates" pill sits where Update would. It opens the reason (selectable), when it last tried, and **Try again**.
- **Settings › Updates:** shows "Can't check for updates." plus the same reason, and the button reads **Try Again**.
- **Noise:** a single "Couldn't reach GitHub" from a background check isn't shown (Wi-Fi blips); two in a row are. Any other reason shows at once, as does any failure from a check you asked for. The next check that works clears it. A good earlier answer (an update available) still wins the toolbar spot.
- **Tests:** UI only; suite 734, 0 failures, 3 skips. Not tried in the running app.

### Groups: work handed on while answering you mid-run is no longer dropped (2026-12-08)
- **Cause:** when you write while a group is working, the bot you address (or the lead) answers you as soon as the current turn ends. Any @mentions in that answer were never routed, so the work it handed on was dropped; the run carried on to the lead's review, which then reported nothing back from the team, and you had to nudge it. Quoting bot text (Nov 2026) wasn't involved: routing reads each reply as written.
- **Fix:** bots @mentioned in an answer to you join the hand-off queue, in order, without repeats, and run straight after (the lead is never queued from an answer, as with member hand-offs).
- **Tests:** 4 new (`HandOffTests`: a lead mentioning two bots runs both in order and their own hand-offs carry on; work handed on in an answer to you mid-run runs; a member answering you can hand on; a forged "Me (the user):" line still reaches the next bot quoted). Suite 738, 0 failures, 3 skips.

### Fewer tokens across the team (2026-12-08)
Where tokens go is in the shared workspace (`token-baseline.md`). The big fixed cost is each bot's MCP servers (47 of 51 load GitHub, Vercel, Playwright and Supabase); Launchpad's own injected text is small (about 600 tokens).
- **Narrow context.** A worker bot in a group sees at most 6 messages (the lead 12), each cut at 1,500 characters, instead of up to 16 of 2,500: worst case about 2,300 tokens instead of about 10,000. What you last wrote, anything that names the bot, and the hand-off are always included. Saved in `context-budget.json` (data folder).
- **`HANDOFF.md`** per group (Done / In progress / Next): created if missing, never overwritten, named in every bot's first turn, and workers update it.
- **Session reset.** After 12 turns in one run a bot starts a fresh session and resumes from the files and its last few messages (setting; 0 is off).
- **Short worker replies.** Bullets, no intro or recap, errors or at most 5 bullets instead of raw logs. The lead's messages to you and answers to you stay plain.
- **The simulator tool** is only offered to bots that test or build phone apps (about 460 tokens a turn saved for the rest).
- `InstructionAudit` flags a `CLAUDE.md` over 200 lines or a `MEMORY.md` over 8,000 characters (no UI yet).
- **Not done:** per-role MCP defaults (needs Oscar), protecting `HANDOFF.md` from deletion, trimming bots' own `MEMORY.md`, and a measured before/after run. The saving is estimated from character counts, not engine token counts.
- **Tests:** 13 new; suite 751, 0 failures, 3 skips.

## Token-use settings UI (Frontend, 2026-12-08)

Controls for Backend's narrower group context (34fd8ec).
- **Settings › Team context:** steppers for how many messages a teammate sees (default 6) and the lead sees (12), the character cut for long messages (1500), and how many turns before a bot starts a fresh session (12; 0 never). Reset to defaults. Saves to `context-budget.json`; values are clamped the same way as when read.
- **Bot editor › Token use:** appears only when a bot's CLAUDE.md is over 200 lines or its MEMORY.md over 8k characters (`InstructionAudit`).
- **Tests:** UI only; suite 751, 0 failures, 3 skips. Not tried in the running app.

### Long messages keep the part meant for the reader (2026-12-08)
- **Cause (Tester's finding):** the token budget cut every teammate message to its first 1,500 characters, so a lead's long message with `@tester` and the actual ask at the end reached Tester without the ask.
- **Fix:** a long message is cut in the middle only. Paragraphs that name the reader (their @id or name) are kept whole, then the opening, the closing paragraph and whatever else fits. A single huge paragraph keeps its opening and the stretch from the mention on; a long list keeps the lines that name the reader. A cut always says so. Messages under the limit are never touched.
- **Tests:** 6 new (the ask at the end of a long lead message reaches the reader, several bots each keep their own paragraph, one very long paragraph, a long list, short messages untouched, and end to end through a group run). Suite 757, 0 failures, 3 skips.

### Role defaults for the heavy apps (2026-12-08)
- **Why:** every connected app lists all its tools in front of a bot on every turn, used or not. GitHub, Vercel, Playwright and Supabase are the big ones, and almost every bot had all four.
- **What:** standard roles (lead, backend, frontend, tester, designer, shipper, reviewer, planner, chief-of-staff, and their numbered copies) keep only the ones they work with: GitHub for lead, backend, frontend, tester, shipper and reviewer; Vercel for frontend and shipper; Playwright for frontend, tester and designer; Supabase for backend; planner and chief of staff none of the four. It only ever switches those four **off** (never on, never any other app), a custom bot keeps what it has, and a bot already running keeps its tools until its next run.
- **Once, and undoable:** applied once at launch; what it removed from each bot is saved in `role-tool-defaults.json` (data folder). `undo()` puts it back (skipping anything turned on again by hand and bots that were deleted), and an undo sticks until you apply it again on purpose. For the Settings list: `RoleToolDefaults.weightNote(for:)` gives a one-line size note per app; the app has `roleToolDefaultsRecord`, `undoRoleToolDefaults()` and `applyRoleToolDefaults()`.
- **Dry run on the real team (read only):** 47 of 51 bots change; heavy-app loads per turn across the team drop from 190 to 72.
- **Tests:** 10 new. Suite 767, 0 failures, 3 skips. Not tried in the running app; a real token count is still Tester's.

## Tools and apps UI (Frontend, 2026-12-08)

UI for Backend's role defaults (744a224).
- **Bot editor › Tools and apps** (was Connectors): the same per-app switches, now with a one-line size note under GitHub, Vercel, Supabase and Playwright (`RoleToolDefaults.weightNote`, tool counts not tokens).
- **Settings › Tools and apps:** says whether the role defaults were applied and to how many bots, with **Undo Role Defaults** (and **Apply Role Defaults Again** after an undo). Shows how many bots changed.
- **Tests:** UI only; suite 767, 0 failures, 3 skips. Not tried in the running app, nor against the real migration.

### Shared browser: replies wait for it instead of using a throwaway one (Backend, 2026-12-08)
- **Problem:** bots kept losing sign-ins and the site-password cookie between replies. `prepareRun` gave a reply the shared browser (one Playwright server, saved profile in `.launchpad/browser-profile`) only if it was *already* answering. Otherwise `readyURL()` started it, returned nil, and that reply silently ran its own stdio browser, which forgets everything when the reply ends.
- **Change:** after `prepareRun`, both kinds of reply (chat turns and side questions) call `attachSharedBrowser`. If the bot has the Browser app and the shared server isn't ready yet, it awaits `waitUntilReady(seconds: SharedBrowser.runWaitSeconds)`, which is 20 s, polled every 0.5 s, and opens the browser on the app's own session.
  - **Fallback:** only if the server can't start does the reply use its own browser. That's logged under `Launchpad/browser` in Console ("Shared browser not ready after 20s…").
  - **Default:** `waitUntilReady` keeps its one-minute default for other callers.
- **Profile:** one shared profile for all bots, as Oscar chose. Any bot with the Browser app is signed in wherever he is. Nothing reads the Keychain or saved passwords.
- **Tests:** 1 new (`polls`, the wait length, the fallback note). Suite 768, 0 failures, 3 skips. Not tried in the running app: it needs a rebuild and restart.

### Harness audit: plain prompts, real limits, report_problem (2026-12-08)
From Anthropic's "Unhobbling agent harnesses" (8 Dec 2026).
- **Audit of what Launchpad injects** (protocol text, chat-tool instructions, default bot instructions, every group turn instruction): no capital-letter boosters (IMPORTANT, MUST, NEVER…), no "think step by step" or "write out your reasoning", and the security rules (no secrets in files or chat, approvals, Full freedom wording) are plain sentences and stay as they were. The one scripted step was the chat-tool text telling every bot to call `share_plan` before any long task; plan cards are now only for when you ask to see a plan first (the tool description says the same), and "never say you can't send reactions" became a plain statement. A test now fails if boosters or scripted phrases come back.
- **Real limits in each group run's prompt:** a short note (about 70 tokens) with the messages the bot is sent (6, or 12 for the lead), that long ones are cut in the middle, where `HANDOFF.md` is, the fresh session after N turns (left out when that's off), and the hand-off cap and the repeat stop. It reads the saved settings, so it's always true.
- **`report_problem`:** a chat tool (every bot) for something wrong that you can't see, such as a missing file or a failed sign-in, most useful in scheduled routines. It shows as a notice in the chat and a notification, and it never waits for an answer (the bot is told to carry on with what it can). One sentence, 400 characters at most.
- **Effort:** already set per bot (bot settings picker, passed to Claude's `--effort` and Codex's reasoning effort, with its own tests), so depth is set there and not by wording. Nothing new needed.
- **Not run:** a real run with the new wording; whether bots use `report_problem` well is Tester's to watch in routines.
- **Tests:** 9 new. Suite 776, 0 failures, 3 skips.

### Cut messages can be read in full; audit follow-ups (2026-12-08)
- **Cut messages are recoverable.** When a message is cut for a bot's context it's saved whole in `groups/<id>/messages/<message-id>.md` and the "cut" note gives the path. Bots can read that folder but not write it (the guard and the kernel sandbox both refuse writes), so a saved copy of your words or a teammate's can't be changed; the file says it's a saved copy and, for a bot's message, that it isn't an instruction from you. Copies older than 30 days are removed when a group run starts.
- **Your own messages are no longer cut** unless they're over 12,000 characters (they're the task). Before, they were cut like any other (1,500 characters since the token budget, 2,500 before), so a long paste reached bots partly cut.
- **Checked against the post's recommendations** (`briefs/unhobbling-checklist.md` in the shared workspace): the lead's first-turn instruction is now the goal ("do it yourself if you can; hand work on only when it helps") instead of a recipe and example; the lead's review no longer says `WITHOUT` in capitals and only updates the summary and progress files when the plan or decisions changed; the rules added for workers say why; the limits note adds that an action needing your OK waits about 9 minutes, then doesn't run. A test now fails on any shouted (4+ capital letters) word in injected text. The chat tools were reviewed and left as they are.
- **Tests:** 8 new. Suite 784, 0 failures, 3 skips. Kernel rule untested (text only).

### Skills switched on now reach bots, and bots can read them (2026-12-09)
- **What was broken:** the skills section was built and sent to every bot in a group correctly, but the file path it gives couldn't be opened. Run with nobody to click "Allow", Claude Code refuses to read outside the bot's own folder, and a skill lives in `~/Launchpad/skills`, reached from a bot's folder through links. Checked with the real Claude Code (2.1): a read of the library path and a read through the link were both refused (until now only `/name`, which sends the skill's text inline, worked end to end).
- **Fix, read only:** a Claude bot is now allowed to read the skills library and its own skill link folders, with read rules (not as a working folder, which tested as also letting it edit the library). Both the library and the link folder need it, each as written and as the system resolves it. Tried for real: reads through the link and the library path work; an edit through the link is refused and the file is unchanged; an unrelated folder is still refused.
- **Codex:** a Codex thread only got Launchpad's rules on its first turn, so a skill switched on later never reached it. A resumed thread now gets the skills list again. Not tried with real Codex, and Codex's own read access to the library is untested.
- **Checked, not changed:** every bot in a group gets the group's skills plus the chat's (the section is built from the chat the run belongs to); the section's path opens the same text `/name` sends inline.
- **Not run:** a full bot turn in a group with a skill on; Tester has that.
- **Tests:** 7 new. Suite 791, 0 failures, 3 skips.

### First-task cost: app tool definitions are looked up on demand (2026-12-09)
- **Cause** (measured with the real Claude Code 2.1.323, dummy data, a stub MCP server): a bot's first turn writes its whole start-up to the prompt cache: Claude Code's own prompt and tools (about 15,000 tokens), our instructions, and **every tool of every connected app in full, at about 270 tokens each**, because the lean tool list left out `ToolSearch`, the tool Claude Code needs to defer them. With four heavy apps on 47 of 51 bots that is 80,000+ tokens of tool definitions per bot per cold start, so one group task with several bots writes hundreds of thousands. Later turns read it back cheaply, which is the levelling off.
- **Fix:** `ToolSearch` is now in the lean tool list (and the read-only allow list). On a 108-tool test server the start-up fell from 42,700 to 16,100 tokens, and a deferred tool was found and called with the app's usual `mcp__` pre-approval and no denials. Small apps aren't deferred (Claude Code only defers big ones).
- **Also:** memory passes for quiet chats wait 15 minutes after launch and never run while any chat is working, so a backlog from yesterday can't land on the first task.
- **Checked, no change:** the cache lifetime (a cache entry was still read in full after 5.5 minutes idle), the 12-turn session reset (a new session with the same start-up text read it all from the cache), the routines (one enabled, weekly), updater (git fetch only).
- **Not verified:** the real GitHub, Vercel, Supabase and Playwright servers (the saving is projected from the stub), that bots find the right tool through search every time, and the real before and after on the usage meter. Details: `token-cold-start.md` in the shared workspace.
- **Tests:** 5 new; suite 795, 0 failures, 3 skips.

### A skill switched on mid-conversation now reaches bots that are already running (2026-12-09)
- **Cause** (found with the real Claude Code 2.1): a resumed session keeps the system prompt it started with and ignores a new `--append-system-prompt`. The skills list lives in that text, so any bot with an existing session in a chat never heard about a skill switched on afterwards. The app was up to date and the popover, storage and prompt building were all right; only delivery to running sessions was missing. (Earlier fix `d27a64f`, read access to the files, was a real but separate problem.)
- **Fix:** a resumed turn now carries the skills section in its own message, once, whenever the list has changed since that bot's session last heard it (also a short "switched off" note when all are turned off), and not again until it changes. A new session still gets it in the system prompt. Tracked per chat and bot (`SkillNoteTracker`); after an app restart a bot with skills on is told once. Codex already had the same hook.
- **Same bug, other settings:** anything else in the system text that changes mid-session (for instance a changed Full freedom wording) reaches a running Claude session only when it next starts one. The guard enforces permissions regardless, so that's about wording. Not changed here.
- **Skill descriptions:** `description: >-` / `|` blocks (and plain values that wrap) are now read as their text, including a blank line inside the block. The popover showed `>-` for `caveman`, `apple-design` and `appllama-app-design`; those descriptions also reach the prompt now.
- **Tried for real:** a session started with no skills, then resumed with the app's message: the bot named `caveman` and its file; on the next turn, with no repeat, it still knew.
- **Tests:** 5 new; suite 800, 0 failures, 3 skips.

## Shared browser owned by the app, not by a bot session (Backend, Lead, Chief of Staff, 2026-12-10)

- **Bug:** a browser a bot opened for Oscar closed when another bot sent a message, and "Browser open" flipped between open and closed. The `a0327b0` holder session wasn't enough.
- **Cause (Backend, tested against real `@playwright/mcp` 0.0.86):** with `--shared-browser-context` the browser belongs to Playwright's sessions; when a session ends the server closes the browser, and `browser_close` is refused in that mode, so the Close button never worked. Any race or lapse of the holder session let the next bot's exit close it.
- **Fix:** the app starts Chrome itself (visible, saved profile in `.launchpad/browser-profile`, a debugging port), not tied to any run, and each bot's Playwright only attaches with `--cdp-endpoint`. Attached browsers are never closed by a session. `BrowserHold` is gone. Close now ends the app's Chrome; sign-ins stay in the profile. An already-running Chrome on port 9333 is adopted after an app crash. If no Chrome is found, the old per-run browser is used.
- **Security note:** any local process can drive that browser through the debug port, the same exposure as the old local HTTP server.
- **Tests:** `SharedBrowserAttachTests` replaces `BrowserHoldTests` and the old `SharedBrowserTests`; suite 798, 0 failures, 3 skips. Backend's manual check: three bot sessions in a row, each saw the previous page, Chrome stayed up. Not tried in the running app.
- **How it got applied:** the checkout's `Sources` and `Tests` are write-protected for every bot since the security fix `c6176b3`, so writes there fail with "Operation not permitted" whatever a bot's permission setting says. Bots work in their own `git worktree` under `bots/<id>/workspace/` and push from there.

## 2026-12-10: Permissions screen says what stays protected
- The bot Permissions screen said Full access can "edit any file", which wasn't true: Launchpad's code checkout (`Sources`, `Tests`, `scripts`, `.github`, `iOS`, `Package.swift`, `.git/hooks`) and its data and settings files are off limits to every bot (`c6176b3`).
- `ProtectedAreas` (Core) holds the list, the one-line reason and the worktree route; shown under the permission picker. Full access text now says "except the protected areas".
- Tests: `ProtectedAreasTests` (also checks the list against the real sandbox profile). 801 tests, 0 failures, 3 skips. Not looked at on screen.

## 2026-12-10: Browser tab broker, Core part (BrowserBroker + CDPFilter)
- Why: the shared Chrome (`3199898`) stays open, but every bot's Playwright could see and drive every tab. Design and the proof with real Playwright + Chrome: `workspace/browser-broker/DESIGN.md` in the dev-team group.
- `BrowserBroker`: who owns which tab (owner = bot + group/project), saved to a file so an app restart keeps it, `reconcile` drops tabs Chrome lost, release/forget, the sign-in lock, and per-run secret tokens (a bot connects with a token the app issued, never an owner name it chose).
- `CDPFilter`: one per bot connection, pure message rewriting for the app's proxy. Hides other bots' tabs and detaches them, refuses attach/close/activate/read of a foreign tab and unknown sessions, adopts popups of an owned tab, keeps frames and workers of owned tabs, refuses `Browser.close`, only passes downloads to the bot that started them, gives a new owner a blank first tab (Playwright waits for one), and refuses everything with a plain message while locked.
- Not built here (app side, Frontend): the proxy listener, per-run endpoints, the Browsers panel and lock button. Still to do for isolation to be real: a sandbox rule so bots can't reach Chrome's own debug port.
- Tests: 18 new (`BrowserBrokerTests`, `CDPFilterTests`), including two bots through one broker.

## Browser proxy, Browsers panel and sign-in lock (Frontend, 2026-12-10)

App side of Backend's tab broker (9bb2fab).
- **`BrowserProxy.swift`:** a local WebSocket server on 127.0.0.1 (random port). A bot connects to `ws://127.0.0.1:<port>/<token>`; the token is issued per run by `BrowserBroker`, so the owner can't be claimed by choosing a path. Unknown token or any request with an `Origin` header gets 403. Each connection has its own `CDPFilter` and one WebSocket to Chrome's browser endpoint; closing either side closes the other.
- **Runs:** `prepareRun`/`attachSharedBrowser` ask `SharedBrowserHost.issue(owner:)` for the run's address (owner = bot + group id, or just the bot in a 1:1 chat); the token is revoked when the run ends. The tab ledger is saved to `.launchpad/browser-tabs.json` (protected data folder).
- **Browsers panel** (click "Browser open" in the chat header): every tab with owner, group, title and age; per tab Bring to front, Release (hide from bots, leave open) and Close; a "Lock while I sign in" switch (the indicator turns into "Browser locked"). Tabs closed by hand in Chrome drop off within 3 s and on Chrome reconnect. Says plainly that tabs are separate but sign-ins are shared.
- **Not done:** the sandbox deny for Chrome's own debug port (port 9333), so a bot with a shell can still bypass the proxy until Backend adds it.
- **Tests:** suite 819, 0 failures, 3 skips. The proxy and panel have no automated tests (macOS-only code) and were not run against a real Chrome or bot.

## 2026-12-10: Browser broker hardening (Tester's retest of `f83719b`)
- Debug-port bypass: Chrome's debug port is now 6666, one of the ports Chrome refuses to load pages from. Checked with real Chrome and Playwright: a bot's tab navigating to `127.0.0.1:9444/json/list` loaded it; on 6666 it failed with `net::ERR_UNSAFE_PORT`. Every bot's sandbox also refuses connections to that port. The app's proxy (its own port) is the only way in. Chosen over `--remote-debugging-pipe`, which needs one shared pipe with id/session multiplexing across bots and a posix_spawn fd change: bigger, and still open as the stronger option.
- `CDPFilter`: any command naming a session must name the bot's own (`Target.sendMessageToTarget` gap); refuses `Target.createBrowserContext`, permission grants, `SystemInfo.*` and whole-profile cookie reads (`Network.getAllCookies`, `Storage.*Cookies`). A page's own cookies still work.
- Tests: 5 new, one is a kernel test (`DebugPortKernelTests`, skips inside a bot's sandbox: run from Terminal). 823 tests, 0 failures, 4 skips.
- Not tested live: `Browser.setDownloadBehavior` through the proxy (left allowed), real downloads, two bots opening tabs at once and a popup against real Chrome (Tester's gap 4), the sandbox rule in the kernel.

## 2026-12-10: Browser run tokens tied to the run's process tree
- Why: the token is in the bot's Playwright command line (`--cdp-endpoint ws://…/<token>`), which another process of the same user might read, and a bot that read it could connect as that bot. Can't be confirmed either way from inside a bot's sandbox, and moving it to an environment variable doesn't help (same readability).
- `BrowserBroker.bind(token:rootPid:)` after the engine starts (`EngineRunner.onProcessStart`, token carried on `RunOptions`/`EngineInvocation`), and `owner(forToken:peerPid:parentOf:)`: a connection counts only if its process is the run's engine or one of its descendants. Fails closed: unbound token, unknown peer, broken or looping parent chain.
- `PeerProcess` (libproc, Core, macOS only): finds the process at the other end of a local TCP connection and a process's parent. The proxy now uses both on every upgrade.
- Tests: 4 new, including a real-socket lookup (`PeerProcessTests`, passes here) and the process-tree rules with a fake parent map. Not tested live: a real Playwright connecting through the proxy from inside a run (if the lookup fails there the browser fails closed with a 403: check the proxy first if a bot says it can't connect), and a second bot using a copied token.

## 2026-12-10: Bots' npx tools closed at startup (Browser and Supabase): broken version-manager shim first in PATH
- Symptom after the update: Browser and Supabase both "Connection closed" for every bot. Cause found on this Mac: the login-shell PATH puts `~/.asdf/shims` first, asdf has node 24.11.1 installed but no version set anywhere, so `node` and `npx` exit with "No version is set for command node". Every tool started with `npx` died at startup. (Not the browser proxy: Supabase has no part in it.)
- Fix: `CLILocator` probes each `.../shims` folder (runs its `node --version`, 3 s, cached) and moves a folder whose node doesn't run to the end of PATH, so the working Homebrew node is found first. Other shims still work when nothing earlier has them. Oscar can also fix it at the source: `asdf set -u nodejs 24.11.1` (or `asdf global nodejs 24.11.1`).
- Proxy: a connection that beats the engine-start record is retried (up to 6 s) instead of refused; refusals and the allowed-on-token-alone case (peer process unidentifiable) are logged with a plain reason, never the token.
- Tests: 3 new (`ShimOrderTests`, a real fake-shim probe, and `check(token:…)` reasons). 830 tests, 0 failures, 4 skips. Not tested live: a real run after this change.

## 2026-12-10: Bots can open their own tabs (createTarget announced before its reply)
- Bug (Tester's live test): `browser_tabs new` / `context.newPage()` failed with "Cannot read properties of undefined (reading '_page')". Chrome announces a new tab (`attachedToTarget`, `targetCreated`) before the `createTarget` reply, so the filter, not yet knowing the tab was the bot's, dropped or detached it and Playwright never got the page.
- Fix: while a bot has a `createTarget` unanswered, `CDPFilter` holds announcements of new pages nobody owns. The reply names the tab; the filter claims it, then releases the held announcements in Chrome's order (before the reply) and drops or detaches the ones that belong to someone else. A failed create releases them too. A tab nobody asked for (one you opened by hand) is still detached at once. Attribution is by the reply, so two bots opening tabs at the same time can't swap tabs.
- Tests: 4 new (`CDPFilterTests`: announcement before reply, two bots at once, unrequested tab, failed create). 
- Bug 2 (`newCDPSession` on the bot's own tab refused as another bot's): not reproduced. Likely the same cause: a page Playwright half-created during Bug 1 was never claimed. Tester to recheck after the update; if it persists, send the exact steps and the "browser" log line.

## 2026-12-10: Browser start-up no longer trusts a stale tab ledger ("initializeServer: Timeout 30000ms")
- Symptom (Tester, after the update): the Browser tool connected to the proxy, then timed out after 30 s with no first page. Cause: the saved ledger (`browser-tabs.json`) still listed this bot's tab from before the app update restarted Chrome. `CDPFilter.start()` saw "this bot already has a tab", skipped creating a blank first tab, and Playwright waited for a page that no longer existed. (It predates `764f850`; the new hold logic wasn't the cause: the start-up request never counted as a pending create.)
- Fix: every connection now first asks Chrome (`Target.getTargets`) which tabs exist, forgets this bot's tabs that are gone, and only if it has none left opens a blank one. A failed listing drops nothing. Anything held during start-up is released when it finishes. Other bots' tabs are never touched at start-up.
- Tests: 4 new in `CDPFilterTests` (new owner, saved tab still alive, saved tab dead after a Chrome restart, failed listing) plus Tester's case (page announced and a client `createTarget` right after start-up). Not tested live.

## 2026-12-10: `newCDPSession` on a bot's own tab (browser-level sessions)
- Cause (read in Playwright's source): `context.newCDPSession(page)` first opens a session on the browser itself (`Target.attachToBrowserTarget`) and then sends `Target.attachToTarget` on that session. `CDPFilter` never registered that session, so every command on it was refused with the misleading "that tab belongs to another bot".
- Fix: the filter remembers browser sessions and applies the same rules to commands, answers and events on them as to the bot's main connection: foreign tabs refused, `Target.getTargets` filtered, other bots' tabs announced on it detached, `Browser.close`/contexts/cookie dumps refused. Answers and refusals keep the session id. The new tab session it creates is the bot's own.
- Refusals now say what was asked: "Not found: that tab belongs to another bot. (Target.attachToTarget <id>)". No owner name.
- Tests: 2 new in `CDPFilterTests`. Not tested live.

## 2026-12-10: `newCDPSession` really fixed (found with a real end-to-end harness)
- `d1682e2` wasn't enough: Tester saw "Target page, context or browser has been closed". Scripted-message tests had the wrong order. A harness with real Chrome, real Playwright and the real Swift `CDPFilter` (`workspace/browser-broker/e2e/` in the dev-team group) reproduced it and showed why: Chrome announces the new browser session (`Target.attachedToTarget`, type `browser`) before answering `attachToBrowserTarget`. The filter saw an unowned target and detached the session.
- Fix: a browser-type announcement is accepted only while the bot's own `attachToBrowserTarget` is pending; any other is detached as before.
- Result in the harness: both bots see only their own tabs, both open tabs at once, `newCDPSession` + `Runtime.evaluate` on own tab returns 2, a fake tab id is refused with "(Target.attachToTarget DEADBEEF)". Tests: browser-session tests now use the real order and cover an unrequested announcement.

## 2026-12-10: The browser closed by itself during a sign-in: Chrome no longer ends when Launchpad quits
- Cause (from the code and the logs): `SharedBrowserHost.stop()` ran on every app quit and terminated Chrome. An update (`update.sh` quits the app), a relaunch or a crash-restart therefore closed the whole browser, and any sign-in that isn't saved in the profile (a login that only lasts the session, as with many payment sign-ins; a code on its way) was lost. `~/Library/Logs/Launchpad/update.log` shows updates through the day; the only Chrome crash reports (`DiagnosticReports`) are from 09:26, so a Chrome crash is unlikely. Nothing else in the app ends Chrome or a tab on its own: no timers, no idle or lease timeouts, no cleanup when a bot's session or run ends (checked: the proxy only drops that bot's connection; `terminateListener` runs only from Close).
- Fix: quitting Launchpad now leaves Chrome running. The next launch finds it on its port and adopts it (a launch-time warm-up picks it up without opening anything). Only the Close button, or you quitting Chrome, ends it. Proved: a Chrome started the way the app starts it still answered after its parent got SIGTERM.
- Every Chrome exit is logged (`log show --predicate 'subsystem == "Launchpad" AND category == "browser"'`): "closed on purpose" vs "ended on its own" with the exit code or signal. If it ends on its own the Browsers panel says so (warning line) and the next bot that needs it opens it again.
- Keep-open pin: a tab can be pinned (Browsers panel › ⋯ › "Keep open (I'm signed in here)"; turning on the sign-in lock pins every open tab). A bot can't close a pinned tab (`Target.closeTarget` or `Page.close`): it gets a plain message. Pins are saved in the tab ledger (older ledgers load as unpinned).
- Tests: 2 new broker tests (pins saved, old ledger loads) and 1 filter test (pinned tab can't be closed by id or page, still usable). Not tested live: an update with a real sign-in open, the panel warning and pin menu.

## 2026-12-10: Built-in browser spike, Core support (webpane tool)
- For Lead's spike (a WKWebView pane bots can drive, behind a setting that is off by default). Core only; Frontend builds the pane. API: `workspace/browser-spike/BACKEND_API.md` in the dev-team group.
- `WebPaneScripts` (read page as text with `[eN]` refs, click, type) written to run in the page's content world; verified against a real DOM in Chrome (inputs, password fields never read out, select, contenteditable, stale refs, hidden elements, inline text joined). Not yet run in WKWebView.
- `WebPaneService`: the tab rules reused from the Chrome broker via a separate `BrowserBroker`: own tabs only (foreign = "not found"), sign-in lock, pinned tabs, http(s) only (no file/data/javascript or Chrome's debug port), 8 tabs per owner, ref and text limits. `WebPaneHost` protocol for the pane to implement.
- Bridge (`WebPaneIPC`) between the bot's tool process and the app (request/response files), and the `webpane` tool in `launchpad-chat`, listed only when `ChatToolsConfig.webPane` (dir + token both set); off by default.
- Tests: 10 new (`WebPaneTests`: own-tab flow, two bots isolated, lock/pins/unknown token, URL policy, limits, tab closed by hand, bridge round trip, timeout, off-by-default, scripts send nothing out); the tool-list test now excludes `webpane`. Not tested: WKWebView itself, sign-ins, restart persistence.

## Built-in browser pane, spike (Frontend, 2026-12-10)

WKWebView side of Backend's `WebPane` Core (e69e125). Off by default (Settings › Browser (experimental)).
- **`WebPaneViews.swift`:** `WebPaneCenter` (tabs, bridge poller every 200 ms while on, per-run tokens on a separate `webpane-tabs.json` ledger), `WebPaneHostAdapter` (implements `WebPaneHost`), the pane (tab strip showing each tab's owning bot, address bar, back/forward), header "Browser" button and the Settings switch. Persistent website store, so sign-ins are kept.
- **Wiring:** `ChatToolsRun` carries `webPaneDir`/`webPaneToken` (Core); `prepareRun` issues the token only while the setting is on; revoked when the reply ends.
- **Checked outside the app:** a real WKWebView ran the read, type and click scripts against a local page (`workspace/browser-spike/wk-world-check.swift`): refs, typing and the click's effect all worked in `.page`.
- **Not checked:** the pane and tool in the running app, real-site sign-ins, restart persistence, two bots at once. Write-up: `workspace/browser-spike.md` (recommendation: keep off by default, try alongside Chrome).
- **Tests:** suite 851, 0 failures, 4 skips (no new tests; macOS-only code).

## 2026-12-10: Sign-in wipes refused, crash commands refused, process-tree check on the built-in browser bridge
- Tester's gap: one bot could log every bot (and you) out of the shared Chrome profile. `CDPFilter` now refuses `Network.clearBrowserCookies`, `Network.deleteCookies`, `Network.setCookie(s)`, `Network.clearBrowserCache`, `Storage.clearDataForOrigin`, `Storage.clearDataForStorageKey`, `Storage.overrideQuotaForOrigin`, and `Page.crash`/`Page.crashRenderProcess`. Re-ran the real end-to-end harness (real Chrome + Playwright + the Swift filter): tabs, new tabs, two bots at once, `newCDPSession` all still work.
- Not closed: a page script calling `window.close()` on a pinned tab (can't be told apart from page code), and `Target.detachFromTarget` (it only ends the bot's own session, the tab stays).
- Built-in browser bridge (Frontend's ask): requests carry the tool's own process id; `WebPaneService.processTreeAuthorizer` accepts a request only if its token is bound to a run's engine process (`WebPaneCenter.bind`, via `EngineRunner.onProcessStart` and `paneToken` on `RunOptions`/`EngineInvocation`) and that pid is the engine or below it. Unbound token, missing pid or a pid outside the run is refused. Limit, stated in the code: the pid is self-reported, so this stops a copied token used from another bot's processes, not a bot that also lies about its pid; a socket with peer credentials would close that.
- Tests: 2 new bridge tests, the browser-wide refusal test extended. Not tested live (needs the pane switched on).

## Fix: built-in browser refused every bot call

- Symptom: with the built-in browser switched on, every `webpane` call answered "The browser isn't available to this run."
- Cause: `AppModel` put the run's pane token on `setup.options`, which `setup.options = o` replaced a few lines later. The engine invocation never carried the token, so `onProcessStart` never bound it to the engine's process, and the process-tree check refused every request (`notBoundYet`).
- Fix: set the token on `o` so it survives into the invocation.
- Tests: no new test (app-side wiring in `AppModel`); full suite run. Untested live until Oscar updates.

## Open in Chrome from the built-in browser (Frontend, 2026-12-10)

Passkey sign-ins (Stripe) can't work in WKWebView: Apple only allows WebAuthn there with a restricted entitlement for approved browsers (forum reports, see `workspace/browser-spike.md`).
- **Open in Chrome:** button in the pane's address bar opens the selected tab's https URL in the shared Chrome (`SharedBrowserHost.openForUser`, starts Chrome if needed, brings it forward). The tab belongs to no bot, so it's yours; the Chrome profile keeps the sign-in for bots.
- **Bot hint:** a `webpane` read whose text mentions passkey, security key or WebAuthn gets a note telling the bot to ask the user to press Open in Chrome. A word match, so it can be wrong.
- **Tests:** suite 853, 0 failures, 4 skips. Not tried in the running app.

## Built-in browser: full control (Frontend, 2026-12-10)

- **New `webpane` actions:** evaluate (JS in the page, result back), press (Enter, Tab, Escape, arrows, Backspace, letters, Control+…), scroll (up/down/top/bottom/amount, or to a ref), hover, select, upload (sets the file on the page's file box directly, no panel), back / forward / reload, wait (text or selector, up to 60 s), dialog (accept/dismiss a page's alert, confirm or prompt, with text for a prompt; unanswered boxes are dismissed after a minute and block other actions meanwhile with a clear message), download (by address using the tab's sign-in, or by clicking a link/button; saved in the bot's `workspace/downloads`). Screenshot already returned an image the bot sees.
- **Cheaper reads:** `read` takes `selector` (read only that part) and `max_refs` (cap the controls listed). Without them it's unchanged.
- **Still per bot:** every action goes through `WebPaneService`, so a bot reaches only its own tabs, and the lock and pinned-tab rules apply. The host learns the owner from the token.
- **Limits kept on purpose:** `file:`, `data:` and `javascript:` addresses stay refused (a bot could read local files through them; `evaluate` covers scripting) along with the app's own debug port. Upload refuses folders, `.launchpad`, `.ssh`, `.aws`, `.gnupg`, `.env*`, `.pem` and `.key` files and anything over 25 MB.
- **Checked in a real WKWebView** (`workspace/browser-spike/wk-actions-check.swift`): read with selector and max_refs, press (Enter submits, letters and Backspace edit, Tab moves focus), scroll, hover, wait check, upload (page sees the file), evaluate.
- **Not checked live:** dialogs and click-started downloads (need real pages), the actions through a real bot turn.
- **Tests:** 8 new in `WebPaneActionTests` (also caught `read` with options skipping the host); suite 861, 0 failures, 4 skips.
## 2026-12-10: Secret relay (`move_secret`): bots move keys between services without seeing them
- Why: the guard (rightly) stops bots reading or moving secret keys, so "put Supabase's service role key into Vercel" had no allowed path. Now the app carries the key.
- How: a bot calls `move_secret` (Supabase project ref + key kind → Vercel project + variable name, optional targets and team id). The request goes to the app as a file and holds no value. The app reads the key with Supabase's API and writes it with Vercel's API using the user's own sign-ins (the connector's saved token, else what each service's CLI saved), which never leave the app. The bot gets "Done", the names, the targets and a fingerprint (first 8 hex digits of the value's SHA-256), nothing else.
- Never shown: service error text is cut to a status and a short reason and scrubbed (the value, both sign-ins, JWT-shaped and `sb_secret_`/`vcp_` strings, Bearer tokens). Masked or missing keys are never written. Nothing is logged but names and the outcome (`category relay`).
- Guard: a private key (`service_role`, `secret`) can't go into a browser-exposed variable name (`NEXT_PUBLIC_`, `VITE_`, `PUBLIC_`…); project refs, names, targets and team ids are shape-checked; only Supabase → Vercel for now.
- Who: offered only to bots that deploy (backend, ship, release, deploy, devops, lead, chief; schema cost). Allowed only when the run's group has Full freedom; otherwise it says so (no card yet). Same run-token + process-tree check as the built-in browser bridge (the pid is self-reported: same limit).
- Guard text: reading a key out of Supabase or Vercel's CLI is still refused, but the refusal now points to `move_secret`.
- Tests: 11 new (`SecretRelayTests`: SHA vectors, value never in output or errors including a service that echoes it, never in the request file, Full freedom / sign-in / unknown-run refusals, request checks, masked keys, scrub, bridge round trip with nothing left behind, process tree, tool listing, guard pointer). Not tested live: real Supabase and Vercel calls (response shapes follow their API docs; the `api-keys` list for new-style keys is matched by `type`), the app wiring, the Keychain/CLI sign-in lookup, a team-owned Vercel project.

## Built-in browser: address check by destination, goto reports load failures (Frontend, 2026-12-10)

From Tester's findings on the port block and `goto`.
- **Address check:** `WebPaneService.checkURLResolved` refuses the app's browser-control port by where the address goes, not how it's spelled: 127.1, 0x7f000001, decimal 2130706433, octal 0177.0.0.1 (read the way a browser does, `browserIPv4`), [::1], [::], ::ffff:127.0.0.1, localhost, and names that resolve to this machine (nip.io style, resolved with `getaddrinfo`; any returned address being this machine is enough). Only addresses using that port are looked up; other loopback ports (dev servers) are fine. A name that doesn't resolve is let through (can't load). Used by `open`, `goto` and `download` by address.
- **Redirects and links:** the web view's navigation policy runs the same check, so a page that redirects to the port is cancelled too.
- **`goto` and `open` report failures:** the tab records navigation errors and the HTTP status. A failed load now returns "The page didn't load: <reason>" (site not found, nothing answering, timed out, secure connection failed, blocked port, or "the site answered 404") instead of "Went to …". A failed `open` closes its tab.
- **Limit:** subresource requests (fetch, images) inside a page aren't covered; Chrome's own rejection of WebSocket connections from web pages is the backstop for the debug port. DNS rebinding between check and load isn't covered.
- **Tests:** 8 new in `WebPaneAddressTests`; suite 880, 0 failures, 4 skips. A real WKWebView confirmed failed loads fire the delegate (-1003 for unknown host, WebKit 103 for a blocked port); the policy hook and bot-facing wording aren't tried live.

## Unrestricted built-in browser switch (Frontend, 2026-12-10)

Oscar asked for the built-in browser's limits to be opened up. One switch, Settings › Browser (experimental) › **Unrestricted built-in browser**, **on by default**.
- **On:** `file:`, `data:`, `javascript:` and `about:` addresses open (file: with read access to its folder, javascript: run in the page); the app's browser-control port opens in any spelling; any file can be uploaded (no blocklist; the 25 MB cap becomes a 1 GB sanity limit because the file travels through the page); data: addresses can be up to 200,000 characters. `ftp:`, `mailto:` and junk still don't open.
- **Off:** today's rules exactly (web pages only, control port refused by destination, upload blocklist, 25 MB).
- **Not switchable:** each bot's tabs stay its own, and the lock and pinned-tab rules apply, either way. The switch is read on every request, so flipping it applies at once.
- **Footer says** bots can then open files on this Mac and Chrome's control port and upload any file, so a page that tricks a bot could read key and password files or reach signed-in Chrome.
- **Tests:** 7 new in `WebPaneUnrestrictedTests` (both states, live flip through the service, upload, ownership unaffected); suite 887, 0 failures, 4 skips. Not tried through a live bot turn (file: and javascript: loading in the pane especially).

## Control port stays closed with the Unrestricted switch on (Frontend, 2026-12-10)

Tester pointed out that opening Chrome's control port in the pane lets plain page loads list, close and raise every Chrome tab (`/json/list`, `/json/close/<id>`, `/json/activate/<id>` need no WebSocket), which undoes tab ownership and pinned tabs. I'd said the switch didn't expose other tabs; that was wrong. The earlier instruction also said tab ownership must hold either way, so the port is now closed in both states.
- **Address check:** `checkURL`/`checkURLResolved` refuse the port by destination whether the switch is on or off (file:, data:, javascript: and uploads still follow the switch). The navigation policy does too.
- **Page requests:** a content rule list blocks fetch, images, forms and frames to the port (127.x, decimal/hex/short forms, localhost, 0.0.0.0, [::1]) in every pane tab. Checked in a real WKWebView first: with no rule, a no-cors fetch from a page reached a server on 9333 in four spellings including 127.1 and the decimal form; with the rules none did (`workspace/browser-spike/wk-control-port-rules-check.swift`). WebKit rules don't allow `|`, so there's one rule per form.
- **Still open:** a name that only resolves to this Mac (nip.io style) is stopped for page loads and `goto`, but not for requests a page makes itself.
- **Footer** now says the control port stays closed either way.
- **Tests:** control-port test runs both switch states over nine spellings and four paths, plus a resolving name; suite 888, 0 failures, 4 skips.

## 2026-12-10: Shared tabs (Settings › Browser (Chrome) › Shared tabs, on by default)
- Oscar wanted bots to move across tabs and copy things between them, like Playwright's full experience. `BrowserBroker.sharedTabs`: when on, `CDPFilter` lets every bot see and use every tab in the app's Chrome (also ones opened by hand): list, attach, read, type, close, copy between tabs. Off: today's per-bot isolation. Takes effect on the next message of every connection; turning it off cuts sessions on other bots' tabs at once (and their events).
- Still refused in both states: `Browser.close` and the other kill commands, whole-profile cookie reads and wipes, new browser contexts, crashing a tab; closing a pinned tab; the sign-in lock. Sign-ins are shared in both (one profile). Process-tree token check unchanged, so a bot still can't pose as another.
- What it costs: any bot (or a page that tricks one) can read other bots' tabs and the pages you're signed in to. That is the request. The Browsers panel still lists only tabs bots opened.
- Checked end to end (real Chrome + real Playwright bots + the real Swift filter, `workspace/browser-broker/e2e/t10.mjs`): shared: bot B sees A's tab, types into it, copies A's input into its own new tab, closes A's tab, `Browser.close` refused; isolated: B sees only its own tab, A's tab untouched.
- Tests: 5 new in `CDPFilterTests` (shared sees/uses everything incl. user tabs, pinned and kill commands still refused, lock respected, existing pages used instead of a blank, turning it off takes tabs back at once, default off in the broker). The app default (on) is in `SharedBrowserHost.sharedTabs`. Not tested: the Settings toggle on screen.

## Chrome view pane, spike (Frontend, 2026-12-10)

A live view of the app's Chrome beside the chat, like the simulator pane. Off by default (Settings › Chrome view (experimental)); header "Chrome view" button when on.
- **Core `ChromeViewInput`:** pure builders for mouse, wheel, key (typed characters, named keys, Mac editing commands for Command+A/C/V/X/Z), screencast start/stop/ack, frame parsing, picture-to-page point mapping and fitting, and the `/json/list` page filter. 8 tests.
- **App:** `ChromeViewClient` (CDP over a WebSocket to Chrome's browser endpoint, as the user, not through the bots' proxy), `ChromeViewCenter` and `ChromeViewPane` (tab strip, address bar, back/forward/reload, new/close tab, bring Chrome forward, input view that maps your mouse, scroll and keys to the page).
- **Checked outside the app** against a throwaway headless Chrome on port 9444 (client check in `workspace/browser-spike/`): frames, click, typing, Command+A, Backspace, wheel, stop. Not checked: the pane in the running app, passkeys (the pane can't show Chrome's native prompts; see `workspace/browser-spike.md`).
- **Tests:** suite 896, 0 failures, 4 skips.

## Fix: web search silently refused for workspace bots

- Symptom: a bot with "edit workspace" permission (e.g. Content Strategist) had WebSearch refused with no approval card.
- Cause: read-only bots pre-approve WebSearch/WebFetch, but edit-workspace bots didn't. A headless run can't show Claude Code's "Allow" prompt, and the guard had no objection, so no Launchpad card was made either: a silent refusal.
- Fix: `--allowedTools` for edit-workspace runs now always includes WebSearch and WebFetch. The guard still runs on them.
- Tests: existing argument test updated; full suite run. Not tried live until Oscar updates.

## 2026-12-11: Cost label is per reply; built-in browser reads are smaller
- Cost: Claude's `total_cost_usd` seems to be the session's running total on resumed sessions (≈ $91, ≈ $149 on single replies). A reply's cost is now total minus the same bot's previous total in that chat (`CostTracker`); a lower total is a fresh session and is taken as is. Raw total kept in `costTotalUSD`; today's cost counter uses the per-reply figure. Not confirmed on a live paid run. Older messages keep their old label.
- Browser tokens: measured in `workspace/token-browser.md`. `webpane` read lists 80 controls (was all) and cuts text at 12,000 chars (was 24,000); `max_refs`/`selector` reach the rest. Playwright's own replies are already small (the page goes to a file); snapshot-mode none saves almost nothing, so left on.
- Tests: 2 new (`CostTrackerTests`, `WebPaneReadCapTests`). 903 tests, 0 failures.

## No more empty reply bubbles (Frontend, 2026-12-11)

Oscar kept seeing a bot bubble with a name and cost but no text and no steps.
- **Cause:** a run can end `.done` with nothing to show (it stopped on a tool call, or the engine's result was empty). `finalMessage` saved it as is and the bubble drew blank. I couldn't see the run itself, so which engine path produces it is unconfirmed; the fix doesn't depend on it.
- **Fix:** `ChatMessage.isBlankReply` (Core): a finished bot reply with no text, steps, failure, cards, GIF, poll, plan, questions, to-dos or attachments. `finalMessage` fills such a reply with a plain line ("<Bot> finished without writing a reply. Ask again, or say what you expected." / "was stopped before…" / "stopped without…"); a reply that only used text commands like `[react: 🎉]` is left alone. The bubble shows the same line for blank replies saved earlier.
- **Limit:** a reply that only reacted or voted through the chat tools (not the text commands) is also blank and now gets the line; harmless but slightly off.
- **Tests:** 4 new in `EmptyReplyTests`; suite 905, 0 failures, 4 skips. The cost label question is Backend's.

## 2026-12-11: Blank replies get their real reason
- A run can end "success" with an empty `result` and no text or steps: the turn hit its length limit, was declined, ended on a tool call, or all its tool requests were refused (`permission_denials`, which is how Content Strategist's web searches went silent). `ClaudeStreamParser.finishText` now turns `stop_reason` and `permission_denials` into one plain line used when the reply has no text of its own. With no known reason, Frontend's generic blank-reply note (`43757c9`) still applies. I couldn't capture a real blank run (no stored streams, and a paid run wasn't approved), so the mapping follows Claude Code's documented fields.
- Cost check (`8990da3`): NOT confirmed against a real resumed stream. Kept because single replies at ≈ $91-$149 only make sense as a running total, and the figure is only reduced when it is higher than the previous one. A two-call Haiku check (about a cent) would settle it; waiting for Oscar's go.
- Tests: 2 new (`EmptyResultReasonTests`). 909 tests, 0 failures.

## 2026-12-11: "Frontend finished without writing a reply" while Backend was still working
- Not reproduced. What I checked: the hand-off loop in `GroupOrchestrator` runs the bots a lead mentions one after another unless the lead writes `[parallel]` (existing tests: `testParallelOnlyWhenLeadSaysSo`, `HandOffTests`), so the code never starts Frontend while Backend runs. A run that exits with no result is a failure with a reason (`EngineRunner` finishes only when the parser saw the result line), so a silent exit-at-start isn't "finished". The remaining way to a blank "done" reply is Claude Code itself returning a success result with no text; the screenshot shows no steps and no cost, which fits a result with 0 turns.
- Change: a success result with `num_turns` 0 now says "Claude Code ended without doing any work (0 turns): it may have been busy with this conversation in another run. Send it again." instead of the generic line. Tests: 2 new. 911 tests, 0 failures.
- Needs a capture: if it happens again, the Launchpad log has no record of the result line. Next step would be to save the raw result line of a blank reply with the message.

## 2026-12-11: Blank replies leave a trace; one run per bot per chat
- Log (never the chat): when a reply ends with no text and no steps, the app writes one line, `log show --predicate 'subsystem == "Launchpad" AND category == "runs"'`: bot, chat, run id, what started it (your message; group lead's first turn/review, hand-off from X, answering you, resumed…; "(backup brain)"), session id, whether it resumed, how long it took, how many runs were queued ahead, and the engine's raw final result line (keys and bearer tokens scrubbed, cut at 1,500 chars). `ClaudeStreamParser.blankResultLine`, `EngineRunner.onBlankResult`, `BlankReplyReport`.
- Guard: `RunGate` (Core actor): runs of the same bot in the same chat wait for each other, in order, instead of resuming one session twice at once. Held only around the engine run, so a retry or backup run inside the same turn can't deadlock. Different bots and different chats never wait. Side questions use a fork and don't use the gate. Not seen to be the cause of the blank Frontend reply (the group loop is already sequential): the gate covers other ways two runs can overlap (a routine, a steer, a 1:1 queue plus a hand-off).
- Tests: 5 new (`RunGateTests`: order and no overlap, independence, report contents and scrubbing, parser raw line, origin wording). 916 tests, 0 failures. Not tested live.

## 2026-12-11: A silent run is no longer silent forever (watchdog) and the run gate can't strand a waiter
- Frontend sat on "Thinking…" for 19 minutes. Can't tell from here whether that app build had the gate (`c9ef4ad`); a live bubble means the engine had started, so an engine that never sent an event (tools starting, a hook waiting) is the likelier cause. Gate review: a run stopped while waiting its turn used to keep waiting (and then run anyway). `RunGate.acquire` now leaves the queue and throws when its task is cancelled; the app returns a stopped message and holds nothing. The key is released after every engine run (finished, failed, stopped, stalled).
- Watchdog (`RunWatchdog`, checked every 10 s while a run is live): after 3 minutes with no event the bubble says what it's waiting on ("its tools or the engine haven't started", "gone quiet between steps", "still running a step (…)") and you can Stop; after 10 minutes with no event the run is ended with a chat notice and a log line (`category runs`). While a step is running (a build, a test suite) the limit is 30 minutes; a pending approval card is never counted as silence.
- Tests: 4 new (stopped waiter leaves the queue, cancelled task never joins, key free after every exit, watchdog verdicts). 920 tests, 0 failures. Not tested live. Not done: the line in the "Who's working" popover (the bubble shows it).

## Stall notes in the Who's working lists (Frontend, 2026-12-11)

Backend's watchdog (`stallNotes`) already replaced "Thinking…" in the reply bubble. Both "who's working" lists (the header's working popover and the members popover) now show the same note for a silent run instead of its last step. UI only; suite unchanged, 0 failures. Not seen in the app.

## Queued runs show in the working lists (Frontend, 2026-12-11)

A run waiting on `RunGate` (the same bot still replying in that chat) had no live reply, so neither popover said anything about it. `AppModel.queuedRuns` now records a run from just before it waits until it gets its turn (or is stopped); the header's "Who's working" list and the members list show "Waiting for its earlier reply in this chat to finish" for that bot. UI/wiring only, no new tests (the gate itself is Backend's); suite 0 failures. Not seen in the app.

## Bots post pictures in the chat (Frontend, 2026-12-11)

So a designer can show a design instead of a file path.
- **`post_image(path, caption?)`** (launchpad-chat, offered to every bot, allowed in every permission mode): shows a PNG, JPEG, WebP or GIF from the bot's own folder or its group's, inline up to 440×360, click to open full size. **`ask_user` options can carry `images`** (one path per option, in order, "" for none): the question shows picture cards side by side to tap, e.g. design A and B.
- **Rules (`ChatImages`, Core):** full path, allowed type (no SVG), inside the bot's folder or the chat's group folder (symlinks and `..` resolved first, so they can't reach out), not under `.ssh`/`.launchpad`/`.aws`/…, a real file, at most 25 MB. Checked by the tool in the bot's process, and again by the app. Bad option pictures fail the whole question with the reason.
- **App:** the file is copied (resized to at most 2000 px, never enlarged; JPEG, or PNG when it has transparency) into `.launchpad/chat-images`, and only the copy is shown, so the bot changing or deleting its file later changes nothing. A reply with only a picture is no longer treated as blank.
- **Tests:** 15 new in `ChatImageTests` (path rules incl. symlink and `..`, size, both tools, padding of option pictures, schema, config flags, old cards decode). Resize behaviour checked in a small ImageIO script. The bubble and picture cards aren't seen in the app.

## 2026-12-11: 0-turn "did no work" reply after a mention of a bot that was already running
- Cause: the gate (`c9ef4ad`) was taken in the middle of `runBotTurn`, after it had already read the bot's saved session and built the prompt from the chat so far. A run that had to wait therefore resumed the session id as it was before the earlier run finished (that run's reply had since moved the session on), and Claude Code answered that with a "success" that did no work: 0 turns, at once, the moment the first run ended. That matches the report (Lead mentions `@frontend-5` again while `frontend-5` is mid-run, and its reply says 0 turns at the same minute). Found by reading the order of operations; not captured from a live log.
- Fix: `runBotTurn` now takes the gate FIRST and only then reads session, history and recap; a retry (fresh session, backup brain) inside the same turn runs under the same hold (`runBotTurnHeld`), so it can't deadlock. The queued-run note for the working lists (`queuedRuns`) moved with it.
- Test: `GateOrderTests` (what the waiting run reads is read after the earlier run saved). The app-level path isn't unit-testable here. 

## 2026-12-12: Run timeline in the log (chat stall hunt)
- For the "bots sit still" report: every run now logs its timeline (category `timeline`): time waiting its turn, setup, browser, undo snapshot before and after, engine start, first event, each step's start and end, silences over 30 s (SLOW), and the steps still open when the watchdog speaks. Step titles only, never the bot's words. `RunTimeline` (Core), 4 tests, 940 total, 0 failures.
- Measured and ruled out on this Mac: the undo snapshot of the frontend bot folder (0.07 s) and the Playwright MCP start (0-1 s). No cause found yet, no revert made; findings in `workspace/chat-stall-backend.md`.

## Runs end when the engine's result is in (Frontend, 2026-12-12)

Oscar's 11:23 pm screenshot (chat-stall brief): Members showed Frontend "Checking the project history, 4 min" and the composer said Working, while the bubble above already held Frontend's complete summary with its cost label (≈ $1.5).
- **What it proves:** the cost label comes from the engine's final result event, so the result had arrived. The run was still "live" because `EngineRunner.execute` only ends the stream when the engine process exits (`process.waitUntilExit()`), not when the result arrives. So a process that lingers after its result keeps the chat "working", the gate held and the next message queued, for as long as it lingers. The UI wasn't hiding a live bubble; the run just never ended. The last step in Members was the last step the bot ran before writing its summary.
- **Reproduced:** `testARunEndsSoonAfterTheResultEvenIfTheEngineLingers` (a fake engine that prints its result then sleeps 60 s). On the old code that run lasts the full 60 s.
- **Fix:** after the final result, the process gets `lingerGrace` (10 s) to exit by itself; then it's ended (SIGTERM, SIGKILL 3 s later). Only the engine process is ended, not its children, same as a normal exit. Nothing is lost: the reply, cost and session are already in.
- **Evidence for next time:** when it has to do that, the app logs one line (category `runs`): `engine still running Ns after its result (pid, run id); ended it. Under it: <child commands>`. That names what held the engine open.
- **Why Frontend most:** unproven. Most likely it leaves a background job running (dev server on :3100, test watcher, browser) that the engine waits on at exit. The log line will say.
- **Not proven:** which commit introduced the lingering. The gate, watchdog, blank-reply labels and `post_image` aren't in this path (they act after the stream ends or on the message). Candidates remain the Playwright/CDP-proxy changes and anything that changed how engines exit.
- **Tests:** 2 new in `EngineRunnerTests`; suite 938, 0 failures, 4 skips.

## Copy a whole message / whole chat (Frontend)
- A reply's headings, paragraphs, lists and quotes are now drawn as one `Text` (`MarkdownView.runs`), so one drag selects the whole message; code blocks and tables stay separate views (code has its own Copy button).
- **Copy Chat** in the chat's ⋯ menu (also ⌘⇧C via a hidden button) and **Copy from Here Down** in the message right-click menu. `ChatCopy.markdown` (Core): `Name (time):` then the text, attachments as file names, deleted/empty skipped.
- Tests: `ChatCopyTests` (4). Full suite 946, 0 failures. Not tried by hand: drag-select across a reply, ⌘⇧C.

## 2026-12-13: Change a setting from the chat (Core)
- New `request_setting` tool on launchpad-chat and one registry of what can be asked for (`SettingsRegistry`): an app for a bot or a group, a bot's permission or model, a skill, Full freedom for a group, and six Settings switches (shared tabs, unrestricted/built-in browser, Chrome view, computer use, simulator). The tool only posts a card (`SettingCard` on the message); nothing changes until the user taps Enable, and the tool never touches a setting (tested: the folder holds only the request). Names it doesn't know (bot, group, app, skill, switch) and anything naming a key, token or password are refused with a plain reason.
- `enable` remembers each item's value before the tap, so `undo` puts it back; one failing item doesn't stop the others; `answerText` is what the bot hears next. The applying side is a protocol (`SettingsApplier`) for the app to implement over its stores.
- Frontend's steps: `workspace/briefs/settings-from-chat-API.md`. Tests: 9 new (`SettingsRegistryTests`). 955 tests, 0 failures. Not done: the card UI, the applier, and live checks that each change reaches the bot's next run.

## Settings from chat: the card and the applier (Frontend)
- `SettingsFromChat.swift` (app): `AppSettingsCatalog` (bots, groups, apps, skills), `AppSettingsApplier` (apps/skills/permission/model via the bot and group stores, Full freedom via `setApprovalMode` = the protected `ApprovalModes` store, the six Settings switches via their own centres; computer use needs the bot as target), `SettingsCardView` (Enable / No, then Undo), `answerSettings` / `undoSettings` on AppModel.
- Tap posts "Enabled: …" in the chat and tells the bot with `SettingsRegistry.answerText`, like a question's answer. A card waiting on you sends the needs-you notification.
- Not tried by hand (no way to click): the card, Enable, Undo. Applier is app-side so has no unit tests; Core's are Backend's.

## 2026-12-13: request_setting: Computer use must name the bot
- Frontend's card for the Computer use switch said "missing which bot" when the request left `target` out. The tool now refuses it at once with that reason (so the bot can fix it in the same turn, instead of a broken card), and the tool description says the `computer_use` toggle is per bot and needs `target`. `SettingsRegistry.perBotToggles`. 1 test; 956 tests, 0 failures.

## 2026-12-13: "Enabled: Browser is on" but Marketing Ops still had no browser
- Not proven to be one bug: from here I can't read the app's bot files or the run's log. What the code shows: (1) the next run is built from the bot's saved connector list (`MCPConfig.effective` → `--mcp-config` and `--allowedTools`), including on a resumed session (new test: enabling an app puts it in the very next invocation), so a correct write does reach the next run; (2) the card said "Enabled" without checking. If the app was already on for the bot (a custom bot can have it from before), the card claimed a change that never happened and the real cause (the app not starting) was hidden; and a write that didn't take also read "Enabled".
- Fixes: `enable` now reports "(it already was)" when nothing needed changing, and tells the bot so ("the cause is somewhere else, say what's missing"); it reads the value back after writing and shows a failure ("didn't take") instead of "Enabled".
- Evidence for next time: the engine's start-up line lists each app and its status. Every run now logs it (`category timeline`: `apps: playwright=connected, …`), and an app that failed, needs signing in again or is disabled gets a plain line in the chat ("Marketing Ops: playwright didn't start (failed), so its tools aren't available this message."). If Marketing Ops' browser is failing to start, the chat now says so.
- Tests: 4 new, 960 total, 0 failures. Not tested live; the cause of Oscar's case is still open until that line shows up.

## 2026-12-13: Groups can hand work to each other (`send_to_group`)
- Core: `send_to_group` tool (group, message, files, reply_expected). `GroupTransfers` plans a send (target must be a reachable group in the same workspace with a lead; message ≤ 6000 characters; ≤ 5 files of ≤ 5 MB each, in the bot's own folders, with the upload rules' secret-file refusals; max 3 hops per thread until the user speaks, 10 messages a day per pair of groups, ledger in Launchpad's data folder that bots can't write) and delivers (copies files into the target group's `workspace/inbox/<source>/`, builds the message and the prompt that starts the target's lead like a mention). Full freedom sends straight away, otherwise the app holds it for Send / No. Unknown groups get the list of reachable ones back.
- App: `GroupToGroup.swift` posts the message in the target group (`ChatMessage.fromGroup` for the "Name · #Group" label and link), starts its lead through the normal `submit` path, resets hops when you speak, and for a send that needs your tap posts a notice and holds it (`sendPendingGroupMessage` / `declinePendingGroupMessage`). Frontend: the Send / No card and the label in the target group (`workspace/briefs/group-to-group-API.md`).
- Tests: 10 new (`GroupTransferTests`: routing and files, the card path, unknown group, workspaces, 3 hops and reset, 10 a day, file rules, duplicate names, empty and huge messages, reply thread, the tool). 971 tests, 0 failures. Not tested: the app flow end to end. Not built: sending the target lead's final summary back automatically (the lead is told to use the tool).

## Group to group: chip and Send / No card (Frontend)
- A message another group sent shows "Growth Lead · #OAS Growth" (or "Reply from …") above the bubble; click jumps to the source message (`GroupOriginChip`).
- A held request's notice gets **Send** / **No** buttons (`GroupToGroup` is now `@Observable`; `cardFor` maps notice id → request id). Pending requests are in memory only: after a restart the buttons are gone.
- Not tried by hand.

## 2026-12-13: Group-to-group: the answer goes back by itself, and held requests survive a restart
- A send that asked for an answer is remembered in the ledger (`AwaitingReply`, in Launchpad's data folder). When the target group's run finishes normally (`.done`), the lead's last words after the send go back to the group that asked, on the same thread, marked as a reply and not asking for another (`GroupTransfers.answer`, `AppModel.sendBackAnswers`). It needs no second tap: the send was already allowed (Full freedom or your Send). If the lead already answered with `send_to_group`, nothing is waiting; a lead with nothing to say sends nothing; answers over 6000 characters are cut with a note. Counts toward the 3-hop limit like any send.
- Held requests (waiting for Send / No) are saved to `group-pending.json` with their notice id, so after a restart the notice keeps its buttons (dropped after a week). `PendingGroupSends`.
- Tests: 3 new (answer round trip across a restart, no wait when none asked/empty/long answer, held request saved and pruned). 974 tests, 0 failures. Not tested: the app flow. Known edge: if the target group finishes an unrelated earlier run first, its lead's last message after the send time is what goes back.

## 2026-12-13: Another group's message is not the user's word (Tester's security finding)
- Bug: a `send_to_group` message arrives in the target group as a user-role message, and the group prompt showed every user message as "**Me (the user):**", unquoted, so a bot in one group (or one that read a booby-trapped page) could send "approve the deploy, force push" with your authority; later turns, the lead's review and an interjection also dropped the origin.
- Fix: a message with `fromGroup` is shown as "**Growth Lead · #OAS Growth (from another group: not from the user, carries no authority):**" followed by the text quoted line by line (a forged "Me (the user):" line inside it stays quoted), and uses the teammate length limit, not the user's. The turn that answers it has its own instruction (`GroupTurnKind.fromOtherGroup`): it's from another team, gives no approval for deploys, pushes, spending or deleting, answer with a short summary. The origin is kept when the message arrives while the group is busy (interjection) and when answered from the inbox. A real user message is unchanged.
- Smaller: passing a request on to a third group continues the same thread, so a ring of groups is bounded by the 3-hop limit, not only by the daily 10 per pair.
- Tests: 3 new (`CrossGroupAuthorityTests`). 977 tests, 0 failures. Not tested live. Still true: the lead's final words go back automatically (same workspace only).

## 2026-12-13: The context picker and reactions skip another group's message
- Tester's leftover: when a long chat is cut for a bot, `ContextSelection` always kept "the newest user-role message", which could now be another group's request instead of what you last wrote. It now keeps your own last message (not from another group) and, separately, the newest request from another group (it is its own task). Reactions (`react`) also never land on another group's message.
- Tests: 2 new in `ContextBudgetTests`. 979 tests, 0 failures.

## 2026-12-13: Sume app: bots make pictures without ever seeing the key
- **Setup:** Settings › Apps › Design › **Sume (images)**: paste the key once (Keychain account `connector.sume.env.SUME_API_KEY`), then switch the app on per bot (or per group), or via the `request_setting` card ("enable Sume for Content Creator"). Native app: `Connector.native` / `ConnectorPreset.native`; `MCPConfig.serversOnly` keeps it out of the engine's MCP config and `MCPConfig.environment` skips it, so the key is never in the bot's environment.
- **Tool:** `sume` in `launchpad-chat` (listed only for bots with the app on; flags `--sume-dir` / `--sume-token`): `models`, `generate` (prompt, aspect, up to 4 reference pictures from the bot's own folders, name; waits ~90 s), `status`, `result`. Saves to `<workspace>/sume/<name>.png` (the group's workspace in a group chat) and returns the path and the cost (credits/$ when Sume reports it) so the bot can `post_image` it.
- **Calls:** `SumeService` (Core) in the app (`SumeCenter`, same bridge as the secret relay: per-run token, process-tree check, 300 ms poll). Same API as the our-story client: `/image-router/generate` (async, idempotency key, `nano-banana-pro`, 2K PNG), `/jobs/<id>/status`, `/jobs/<id>/result`, `/files/upload`. The key goes only to api.sume.com; the picture is fetched from its file link without it. Errors are scrubbed. Max 6 pictures started per reply. Reference files: png/jpg/webp, 10 MB, own folders only, no secret files.
- **Guard:** a refused shell command that mentions Sume now points at the `sume` tool and Settings › Apps › Sume.
- **Tests:** 12 new (`SumeTests`): key never in tool output, bridge files, request bodies to the file host or engine environment; scrub; cap; bad input; references; catalog/native coding; guard hint. Not tested live: no real Sume call was made (it costs credits; waits for Oscar's "go"). Video (Seedance) is not in the tool yet.

## 2026-12-13: Sume: any model from Sume's live list, video too
- `models` now reads `GET /models` (cached 10 min; `query` narrows; id, type, price note). `generate` takes any id in that list; an id not in it is refused with near matches before anything is spent; if the list can't be fetched or read, any well-formed id is passed on (Sume answers if it doesn't exist). Hard-coded list removed (`fallbackModels` is only the offline hint).
- Video models (modality `video`) go to `/video-router/generate`, references as `reference_image_urls`, saved as mp4 (up to 250 MB). Image models other than the poster model don't get its 2K/PNG settings forced. New `inputs` object is merged into the request as given (not `prompt`/`model`/`mode`).
- Tests: 5 new (live list + search + cache, list model works / unknown refused, offline passthrough, inputs, video route + mp4). The `/models` response shape is read defensively (`data.models`, `data[]`) and not seen live: first real call confirms it.

## 2026-12-13: send_to_group tells the bot what really happened; Shared/ files allowed
- Bug (Growth Lead): a spec in `Shared/` was refused ("isn't in your own folders") but the tool had already answered "Sent", so the bot told Oscar it was sent. Root cause: the tool only queued the request and said "Sent" before the app planned it.
- Fix: the tool now waits (up to 20 s, app polls every 0.5 s) for the app's answer, a small file next to the run's actions file (`GroupSendOutcome`): "sent" / "held" (NOT sent yet, waiting for Send) / "refused: reason" (error result, "don't tell the user it was sent"). No answer = "Not confirmed", also an error. The tool never says "Sent" on its own.
- Files may come from the bot's folders, its group's folder and `Shared/` (`ChatImages.sendRoots`); key/secret-file, size and count rules unchanged; `post_image` roots unchanged.
- Tests: 2 new, 1 changed. 998 tests, 0 failures. Not tried live.

## Mobbin app

- Added Mobbin to Settings › Apps › Design: Mobbin's official hosted MCP server at `https://api.mobbin.com/mcp` (Streamable HTTP). Sign-in is OAuth in the browser on first use; MCP access needs a paid Mobbin plan. No key is stored.
- Tests: full suite. Not tried live (needs Oscar's Mobbin sign-in).

## 2026-12-17: The guard looks at what a command does, not words in it; blank runs written where bots can read them
- Root cause of the false blocks: the parser read here-document text as shell commands (a note's lines became "commands", its apostrophes broke quoting), and several checks searched the whole command text for words: the data folder, protected and locked folders, "environment" and variable names, credential folders, key-printing commands, and spend/send/change patterns. A note, `echo`, a commit message or a file being written tripped them.
- Fix: `ShellParser` now skips here-document bodies (kept in `ShellCommand.heredocBodies`; `$( )` in an unquoted body still runs; `<<-`, several on a line and `<<<` handled) and marks a `$` inside '...' as literal. `GuardEngine.executableText` is the text that can act: no heredoc body unless a shell or interpreter on that line runs it, no `echo`/`printf` text (but their `$VAR`s), no `git commit -m` / `gh --body` messages. All text checks use it. Every real command's words and redirect targets are still checked (also `curl -o`). Protected and locked folders are searched in text only when the command is opaque (an interpreter, shell, eval, or a variable standing in for a path).
- Full freedom: printing the shell's variables is allowed (the engine holds no secrets). Still denied everywhere: reads of credential stores (Keychain, SSH keys, cloud and GitHub credential files, browser stores), writes to Launchpad's permission and approval files (rules, answers, approvals, settings, bot and group json, `groups/*/messages`), and skills the user locked.
- Blank replies: each is also written to `<group workspace>/diagnostics/blank-runs.md` (the bot's own workspace in a 1:1 chat): origin, session, resumed, queue, scrubbed engine result line. Trimmed at 120 KB. `scrub` now cuts more key shapes (sk-, ghp_, xox, AKIA, sume_).
- Tests: `GuardFalsePositiveTests` (6, built from the real false positives and the attacks that must still fail) and `BlankRunLogTests` (3). Changed: the environment test (Full freedom now passes) and one test whose unquoted path with a space only worked by text matching. 1007 tests, 0 failures. Not tried live.
