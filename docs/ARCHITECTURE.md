# Architecture

## System Overview

```
                           USER REQUEST
                                |
                                v
                    +------------------------+
                    |   /claude-council:ask  |
                    |     (commands/ask.md)  |
                    +------------------------+
                                |
                                v
+------------------------------------------------------------------------+
|                        query-council.sh                                 |
|------------------------------------------------------------------------|
|  1. Parse Arguments (--providers, --roles, --debate, --file, etc.)     |
|  2. Discover Available Providers (API key OR CLI binary on PATH)       |
|  3. Apply CLI-prefers-API policy (codex shadows openai, etc.)          |
|  4. Resolve Roles (expand presets, assign to providers)                |
|  5. Build Context (--file content, auto-context detection)             |
+------------------------------------------------------------------------+
                                |
                                v
                    +------------------------+
                    |     ROUND 1: Query     |
                    +------------------------+
                                |
        +-------+-------+-------+-------+-------+-------+
        |       |       |       |       |       |       |
        v       v       v       v       v       v       v
   +--------+ +-----+ +------+ +-----+ +------+ +-----------+ +---------+
   | gemini | |open | | grok | |perp | | kimi | |  codex    | | anti-   |
   |  .sh   | | .sh | |  .sh | |.sh  | |  .sh | |   .sh     | |grav .sh |
   +--------+ +-----+ +------+ +-----+ +------+ +-----------+ +---------+
   (API)      (API)   (API)    (API)   (API)    (CLI)         (CLI)

         +------------+ +----------+ +----------+ +------------+ +----------+
         | openrouter | | grok-cli | | kimi-cli | | cursor-cli | |  ollama  |
         |    .sh     | |   .sh    | |   .sh    | |    .sh     | |   .sh    |
         +------------+ +----------+ +----------+ +------------+ +----------+
         (API, router)  (CLI)        (CLI)        (CLI)          (local)
        |               |               |               |
        |    +----------+----------+----------+        |
        +--->|      lib/cache.sh   |<---------+--------+
             | (check/store cache) |
             +---------------------+
                      |
        +-------------+-------------+
        |             |             |
        v             v             v
   [CACHE HIT]   [CACHE MISS]   [ERROR]
        |             |             |
        |             v             |
        |      +-------------+      |
        |      | lib/retry.sh|      |
        |      | (exp backoff|      |
        |      |  429/5xx)   |      |
        |      +-------------+      |
        |             |             |
        +------+------+------+------+
               |
               v
    +---------------------+
    | Collect R1 Results  |
    | {provider: {status, |
    |   response, cached, |
    |   role, model}}     |
    +---------------------+
               |
               +------ [if --debate] ------+
               |                           |
               v                           v
    +-------------------+       +------------------------+
    | Output R1 Results |       |   ROUND 2: Rebuttals   |
    +-------------------+       +------------------------+
                                           |
                        +------------------+------------------+
                        |                  |                  |
                        v                  v                  v
                  +-----------+      +-----------+      +-----------+
                  | Provider A|      | Provider B|      | Provider C|
                  | sees B,C  |      | sees A,C  |      | sees A,B  |
                  | responses |      | responses |      | responses |
                  +-----------+      +-----------+      +-----------+
                        |                  |                  |
                        +--------+---------+--------+---------+
                                 |
                                 v
                      +---------------------+
                      | Collect R2 Results  |
                      +---------------------+
                                 |
               +-----------------+
               |
               v
    +---------------------+
    |   Build JSON Output |
    |---------------------|
    | {                   |
    |   metadata: {...},  |
    |   round1: {...},    |
    |   round2: {...}     |  <-- only if debate
    | }                   |
    +---------------------+
               |
               v
    +---------------------+
    | format-output.sh    |
    | (terminal display)  |
    +---------------------+
               |
               v
    +---------------------+
    | lib/export.sh       |  <-- if --output
    | (markdown file)     |
    +---------------------+
```

## Component Details

### Provider Scripts (`scripts/providers/*.sh`)

Each provider follows a consistent interface:

```
INPUT:  --prompt-file <path>  the prompt; the orchestrator always uses this so a
                              large prompt stays off the argv (see ARG_MAX below)
        --image-file <path>   base64 image, passed only to vision-capable providers
        --image-mime <type>   the image's MIME type (pairs with --image-file)
        $1                    a literal prompt, for direct/manual invocation
OUTPUT: stdout = AI response text
EXIT:   0 = success, non-zero = failure (error to stderr)
        3 = the requested model is unavailable for this key/region — the
            orchestrator's model-fallback wrapper retries with a fallback
            model instead of surfacing the error (see Model Fallback below)
ENV:    scrubbed by provider_env_scrub (lib/providers.sh) in the subshell
        that execs the script: base, proxy/CA and Windows variables,
        COUNCIL_*, CLAUDE_PLUGIN_*, the provider's vendor prefixes and
        exact names (claude-cli
        keeps CLAUDE_CODE_OAUTH_TOKEN and CLAUDE_CONFIG_DIR; copilot-cli keeps
        COPILOT_GITHUB_TOKEN and COPILOT_HOME, not GH_TOKEN or GITHUB_TOKEN;
        opencode keeps OPENCODE_MODEL, OPENCODE_CONFIG and OPENCODE_CONFIG_DIR,
        no other OPENCODE_* name and no vendor key), and COUNCIL_PASS_ENV
        names stay; every other exported variable is unset. The
        CLAUDE_PLUGIN_OPTION_* variables a hook gets (every stored option,
        API keys included) are unset whichever prefix covers them, unless
        COUNCIL_PASS_ENV names one. Nothing goes on an env -i argv, where
        ps would show a key.
```

Two flavors share the interface:

- **API providers** (`gemini`, `openai`, `grok`, `perplexity`, `kimi`,
  `openrouter`), gated on `{PROVIDER}_API_KEY`, talk to vendor APIs over HTTPS,
  charge per call. `openrouter` is a router rather than a vendor: it forwards to
  whichever upstream serves the id in `OPENROUTER_MODEL`, so its answer travels
  one hop further than the others' and its vendor is a runtime fact, not a
  static one. It is also the one script that can seat more than once: with
  `OPENROUTER_MODELS` set it is discovered as `openrouter-1..N`, one seat per
  listed model. The council's unit of identity is the seat — one header, one
  model label, one cache key, one role — so N models is N seats rather than one
  seat that varies. There is no `openrouter-N.sh`: `provider_script_path` routes
  every numbered seat back to the one script, and the orchestrator exports
  `COUNCIL_SEAT` so that script can resolve its own model instead of the
  default. `--list-default-models` reports the default set with each name paired
  to its model, which is the only way a caller outside the library can label a
  numbered seat — the name alone does not say which model it carries. Without that the three seats would post one model behind three
  headers each claiming a different one.
- **CLI providers** (`codex`, `antigravity`, `grok-cli`, `kimi-cli`, `cursor-cli`), gated on the
  binary being on `PATH`, use the user's existing CLI subscription auth, no per-call
  cost. When both an API and CLI sibling exist (codex+openai, antigravity+gemini,
  grok-cli+grok, kimi-cli+kimi), the orchestrator prefers the CLI by default; explicit
  `--providers` wins over the policy. If a CLI provider fails at query time, the
  council retries through its API sibling (when that key is set and the sibling
  is not already a selected provider) and marks the slot as a fallback: `fallback`
  names the sibling and `fallback_reason` holds the CLI's error text.
  `format-output.sh` prints the reason under the "fell back to … API" header in
  both rounds, and the pane row's state is `fallback` with the model shown as
  `<model> via <sibling> API`. A CLI that times out or fails reports one line,
  `Error from <cli> CLI: …`, built by `cli_failure_message` (lib/cli-stderr.sh):
  the timeout, or the last 500 bytes of the CLI's stderr with colour codes
  removed. `codex` gets its prompt as its whole stdin, so a
  stdin the caller left open never reaches it. `cursor-cli` has no sibling: the council has no Cursor API
  seat, so its failure is final. It is gated on `cursor-agent`, not the `agent`
  name the installer links beside it, because the grok CLI ships an `agent` too.
- **`claude-cli`** runs Claude Code itself (`claude -p`) on the user's claude.ai
  login. Discovery never seats it, unlike every other CLI provider: `claude` is
  on `PATH` for every user of this plugin, so it joins only when named in
  `--providers` or `COUNCIL_PROVIDERS`. It runs with `--safe-mode --setting-sources "" --tools ""
  --no-session-persistence`, so no CLAUDE.md, settings file, plugin, hook or MCP
  server reaches it; admin policy and an organisation's server-side instructions
  still do. Its scrubbed environment keeps `CLAUDE_CLI_*`,
  `CLAUDE_CODE_OAUTH_TOKEN` and `CLAUDE_CONFIG_DIR` and drops `ANTHROPIC_API_KEY`,
  and `check-status.sh` probes `claude auth status` under that same environment.
  `get_model` reports `CLAUDE_CLI_MODEL` or `default`, never the model in
  `settings.json`, which the seat does not load. It has no API sibling, and the
  synthesis prompt counts its agreement as one voice, since Claude writes the
  synthesis too.
- **`copilot-cli`** runs the GitHub Copilot CLI (`copilot`) on the user's Copilot
  plan, with the prompt on stdin. Discovery never seats it either: each question
  spends a premium request, so it joins only when named. It runs with
  `--no-custom-instructions --disable-builtin-mcps --available-tools=none
  --no-auto-update`; an allowlist naming no real tool is what leaves the model
  with none, since an empty one reads as no allowlist. MCP servers in the user's
  `mcp-config.json` still start without reaching the model, and each run lands
  in the CLI's session history; no flag stops either. Its scrubbed environment
  keeps `COPILOT_CLI_*`, `COPILOT_GITHUB_TOKEN`, `COPILOT_HOME`, `GH_CONFIG_DIR`
  and the `GH_HOST`/`COPILOT_GH_HOST` pair by name, so
  `GH_TOKEN`, `GITHUB_TOKEN` and `COPILOT_ALLOW_ALL` (which would load the
  working directory's hooks) never reach it. A
  `gh` login still works, since copilot runs `gh` from `PATH`. `check-status.sh`
  checks only that the binary runs: copilot has no auth status command, and a
  prompt would spend a premium request. `get_model` reports `COPILOT_CLI_MODEL`
  or `default`, never the `settings.json` model, which a headless run did not
  use. It has no API sibling.
- **`opencode`** runs the OpenCode CLI (`opencode run --standalone --format
  json`) on whichever provider the user logged it in to, with the prompt on
  stdin. Discovery never seats it: each question bills that provider, so it
  joins only when named. `--standalone` gives the run a private server rather
  than the user's background service, which holds the environment and config
  it started with. An empty `OPENCODE_CONFIG_DIR`, with `OPENCODE_CONFIG`
  unset, keeps the user's global config, plugins and MCP servers out,
  `OPENCODE_CONFIG_PROJECT_DISABLE=1` (the name the CLI reads, so an inherited
  `0` would win) and `OPENCODE_DISABLE_PROJECT_CONFIG=1` (the name the CLI's docs
  give) keep the working directory's `opencode.json` and `AGENTS.md`
  out, all set by `opencode_blind_env`, which the status probe shares, and an
  inline `OPENCODE_CONFIG_CONTENT` leaves the model no tool it can use: it
  denies every permission but `read`, which it sets to ask. OpenCode's free
  models answer a request without the read tool with `Free usage limit
  reached`. A read outside the working directory fails on the denied
  `external_directory` permission, and one inside it on the ask, which a
  headless run rejects; the seat never passes `--auto`, which would approve
  it. The CLI saves every run in its session history and no flag stops
  that, so the exit trap deletes the run's session with `opencode session
  delete --standalone`; a delete that fails leaves it. A provider error exits 1 with stderr
  empty and arrives as an `error` event on stdout, which is what the seat
  reports. Its scrubbed environment keeps `OPENCODE_MODEL`, `OPENCODE_CONFIG`
  and `OPENCODE_CONFIG_DIR`, which `get_model` reads, and drops every other
  `OPENCODE_*` name and every vendor key, so it runs on the logins
  `opencode auth login` stores under `XDG_DATA_HOME/opencode`. `check-status.sh` probes `opencode auth
  list --standalone` under that environment, the same empty config dir and
  project-disable pair, with `OPENCODE_CONFIG` and `OPENCODE_CONFIG_CONTENT`
  unset, and reads `No authenticated
  integrations` as logged out. The empty config dir hides the user's model
  too, so `get_model` reads it before the seat swaps the dir in, and the seat
  passes it as `-m`: `OPENCODE_MODEL`, else `.model` from an `OPENCODE_CONFIG`
  file, else from `opencode.json` or `opencode.jsonc` in `OPENCODE_CONFIG_DIR`
  or `${XDG_CONFIG_HOME:-~/.config}/opencode`, else `default` and no `-m`.
  It has no API sibling.
- **`ollama`**, also gated on the binary being on `PATH`, but local and keyless:
  it shadows nothing, has no API sibling, and costs nothing per call.

**Seat isolation.** A CLI seat answers the prompt every other seat gets, so
none of the user's own agent setup may ride along: skills, plugins, hooks, MCP
servers, rules files, or the instruction files of the project the user asked
from. Each provider script sets this up itself, after the orchestrator's
environment scrub, so it binds the council run and the heads-up check alike.
The shared mechanics live in `lib/seat-isolation.sh`:
- Both seat directories live under `${TMPDIR:-/tmp}/claude-council-<uid>`,
  named by the numeric user id (bash's `$UID`, which Git Bash has too). On a `/tmp`
  shared between users, a fixed name would go to whoever ran a seat first, and
  every other user's seats would fail the ownership check.
- Every CLI seat runs from `${TMPDIR:-/tmp}/claude-council-<uid>/seat`, an empty
  directory outside any repository. It stays one fixed directory, not one per run,
  because cursor's `--trust`, grok's trusted folders, kimi's workspace list,
  agy's projects and copilot's trust list each record state per directory.
  The directory keeps a project's config files (`AGENTS.md`, `CLAUDE.md`,
  `CLAUDE.local.md`, `.cursor/mcp.json` and the like) from loading. It does not
  limit what a seat can read: codex's read-only sandbox, for one, lets its
  shell, image viewer and image editor open any file by absolute path, which is
  why the codex seat and the heads-up check switch those tools off, web search
  with them (`CODEX_TOOLS_OFF` in `lib/codex-home.sh`). A codex login kept in
  the system keyring runs the seat under the user's own `CODEX_HOME`, so the
  tools above stay off but the MCP servers, plugins and apps in the user's
  config load, and one of those can still read files or reach the web. A seat
  enters the directory with `seat_enter_scratch`, one line in each provider
  script. `seat_make_root`, which both `seat_enter_scratch`
  and `seat_home` call to create the per-user root, refuses a `TMPDIR` whose
  physical path has a `.git` directory or file in the root or any directory
  above it, before it creates the root: opencode takes the whole repository as the
  seat's project there, so its `external_directory` deny no longer covers the
  repository, and a read permission the user saved for that project would
  lift the seat's `read` ask.
- That directory is mode 500 and must stay empty. Every seat of every run
  shares it, and antigravity keeps live file tools (its `--sandbox` limits only
  the terminal), so an `AGENTS.md`, `CLAUDE.md` or `.mcp.json` a prompt talked
  one seat into writing there would load into later runs of the others. Real
  runs of grok (`--cwd`), kimi, agy (`--sandbox`) and codex (`exec -s read-only`)
  from a mode-500 directory each answered and wrote nothing there. No real run
  of cursor, copilot, claude or opencode has checked that yet. Every temp,
  spill and prompt file a provider script makes is an absolute path under
  `TMPDIR` or the run directory, never the working one. On entry the seat
  refuses a non-empty directory with an error naming it, before touching its
  mode, so the user can look at what got in and delete it. The seat sets an
  empty one with another mode to 500. Concurrent seats converge it to the same mode
  and none widens it while another runs. Mode 500 stops a plain write, not a
  seat running as the same user that runs `chmod u+w` first. The next seat to
  enter then refuses with "is not empty", so a file planted across runs is
  caught, but a seat already running when it lands is not protected. Git Bash mounts without POSIX modes,
  so on Windows the mode is not expected to stop a write (unmeasured); there
  the emptiness check catches a planted file when the next seat starts.
- A seat whose CLI finds the user's config through `HOME` runs under a home of
  its own, `${TMPDIR:-/tmp}/claude-council-<uid>/seat-home/<seat>`, also stable. It
  holds only links to where that CLI keeps its login; the CLI's caches and state
  stay there between runs. The seat links to the user's real home and never writes it.
  That home stays writable, because the CLIs write their caches and state
  there, so a file a prompt talks a seat into writing in its own home can
  persist into that same seat's later runs. Other seats don't load it. Before
  isolation the same seat wrote into the user's real home, so this reach is no
  wider than before.
- The seat creates the per-user directory and the homes with mode 700. A symlink at any of these paths, or a directory another
  user owns (a shared `/tmp` on Linux), stops the seat with an error naming
  the path. The seat keeps a link that already points right and replaces a wrong
  one; a real file or directory where a link goes is an error. Concurrent council
  runs build the same home safely.
- A seat under a home of its own would fall back to its CLI's built-in model,
  so where that model lives in the real home (cursor, antigravity) the script
  reads it first, through `get_model`, and passes it as the model flag only
  when the user's config names one or the `*_MODEL` override is set.
- On Windows (`uname -s` reads `MINGW*`, `MSYS*` or `CYGWIN*`) the seats keep the
  user's home: the native CLIs resolve it from `USERPROFILE`, so a `HOME` swap
  would change nothing, and `seat_home` hands back that home without making
  one. The scratch directory still applies.

Per seat:

| Seat | Runs under | No longer loads | Still loads |
|---|---|---|---|
| `cursor-cli` | A home holding `Library/Keychains` (macOS, where the login is a keychain item) or `.config/cursor` from `${XDG_CONFIG_HOME:-~/.config}` (Linux, the login file; read from the CLI's bundle, not run on Linux) | Skills from `~/.cursor`, `~/.claude` (plugins too), `~/.codex`, `~/.grok` and `~/.agents`; hooks from `~/.cursor/hooks.json` and Claude's `settings.json`; `~/.cursor/mcp.json`; the project's `.cursor` rules and MCP servers, `AGENTS.md`, `CLAUDE.md`, `CLAUDE.local.md` | Team commands from the Cursor dashboard (read from the CLI's bundle, not seen in a run) |
| `grok-cli` | A home holding `Library/Keychains` on macOS (grok signed in through it with no `auth.json`) and `.docker/run` when `~/.docker/run` exists (Docker Desktop points `/var/run/docker.sock` into it, and the read-only sandbox refuses to start on a socket link it cannot resolve); `GROK_HOME` on the user's `~/.grok`, `GROK_MEMORY=0`, `--cwd` the scratch directory | Claude plugins (their hooks, MCP servers and agents), `~/.agents` skills, cross-session memory, the project's `CLAUDE.md` and `AGENTS.md`; the `GROK_{CLAUDE,CURSOR}_*_ENABLED=0` variables already drop Claude's and Cursor's own hooks, rules, skills and MCP servers | `~/.grok`: its config, and the hooks in `~/.grok/hooks`. `GROK_CONFIG` only overlays a few tables (models, features, toolset) on that config, and grok 1.0.62 lists a `hooks` overlay as "set but ignored", so no setting drops them. The model comes from that config, so the seat passes no `-m` |
| `antigravity` | A home holding `Library/Keychains` on macOS; the user's home on Linux, where agy keeps its login in the OS keyring or in a file nobody has located yet | (macOS) `~/.gemini` rules, skills, MCP servers (`agy mcp list` lists none), plugins and saved conversations; everywhere, the project's `GEMINI.md`, `AGENTS.md` and `.agents` skills | (Linux) everything under `~/.gemini` |
| `opencode` | An empty home, `XDG_DATA_HOME` on the real one (`~/.local/share` when unset), where the login and session history live | The `~/.claude` and `~/.agents` config roots, with their skills, agents and `CLAUDE.md`, which the empty config dir leaves in | Nothing of the user's beyond the login |
| `codex` | A `CODEX_HOME` of its own per run (`lib/codex-home.sh`), removed with the run: the user's model and effort, a link to their `auth.json`, plugins, apps, hooks, memories and skills instructions off | Everything in `~/.codex` beyond those, and the project's `AGENTS.md` and skills | The login. A custom `model_provider` or a `profile`, or no login at all, stops the seat with the reason, as in the heads-up check. A login in the system keyring (`cli_auth_credentials_store` `keyring` or `auto` and no `auth.json`, `keyring_store` in `lib/codex-home.sh`) cannot follow: codex 0.164.0 names the keyring entry after a hash of the `CODEX_HOME` path. An exported `OPENAI_API_KEY` does not change that, since in the seat's own home the key would sign codex in, on API billing, in place of that login. A `CODEX_API_KEY` is another matter: codex 0.164.0's `codex exec` reads it ahead of any stored login (`load_auth` with `enable_codex_api_key_env`), so it bills the key under the user's own home too, as it does for their own `codex exec`. That seat runs under the user's own codex home, as before isolation, and prints a `note: codex: login is in the system keyring ...` line on stderr, which the council shows above the answer and the stop-gate drops. The heads-up check refuses that case and pauses the session, as the Heads-up side-check section says |
| `claude-cli` | The user's home, `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1` | The git status block and commit and PR instructions a repository would add | Admin policy and an organisation's server-side instructions, as before |
| `kimi-cli` | The user's home, and a `KIMI_CODE_HOME` of its own per run, removed with the run, holding links to the user's `config.toml`, `credentials`, `device_id` and `region` (from `KIMI_CODE_HOME` when set, else `~/.kimi-code`); on Windows, where a link can come out as a copy and strand a refreshed token, the user's kimi home | A project's `.mcp.json` servers (its agent file already keeps `AGENTS.md`, skills and the directory listing out); the session kimi saves for every run, prompt included, under its home (kimi 2.9.0 has no command to delete one), except on Windows | The hooks in `~/.kimi-code/config.toml`, which also holds the login |
| `copilot-cli` | The user's home | The project's skills, hooks and `.github` files | Skills under `~/.copilot` and `~/.agents`, and servers in the user's `mcp-config.json` (started, never handed to the model) |

Environment-based configuration:
- `{PROVIDER}_API_KEY` - Required authentication for API providers
- `{PROVIDER}_MODEL` - Model override (also applies to CLI providers via
  `CODEX_MODEL` / `ANTIGRAVITY_MODEL` / `GROK_CLI_MODEL` / `KIMI_CLI_MODEL` / `CURSOR_CLI_MODEL` /
  `CLAUDE_CLI_MODEL` / `COPILOT_CLI_MODEL` / `OPENCODE_MODEL`)
- `COUNCIL_MAX_TOKENS` - Response length limit (API providers only; `ollama`
  raises its own base to 4096)
- `COUNCIL_DEBUG` - Enable verbose logging

### Vision / Image Input (`--image`)

A single image can be attached with `--image=path` (png/jpg/jpeg/webp/gif,
≤10 MB). `query-council.sh` validates it once at the edge, base64-encodes it to a
temp file, and folds only its SHA-256 into the cache key (`COUNCIL_IMAGE_HASH`) —
the bytes never enter the prompt string.

Per-provider disposition when an image is attached:
- **gemini, openai, grok, perplexity, kimi** (vision-capable) receive the image —
  gemini as an `inlineData` part, openai as `input_image` (Responses API) or
  `image_url` (Chat Completions), grok as an OpenAI-compatible `image_url`
  data-URI on its `/chat/completions` endpoint, perplexity as an `input_image`
  part on the Agent API's `/v1/agent`.
- **codex, antigravity, grok-cli, kimi-cli** (CLI, cannot accept an image) route
  to their vision API sibling — codex→openai, antigravity→gemini, grok-cli→grok,
  kimi-cli→kimi — with the image. The route is taken only when the sibling is
  itself vision-capable, its key is set and it is not already a selected
  provider; otherwise the CLI answers text-only, prefixed with
  `(answered without the image)`. **cursor-cli**, **claude-cli**,
  **copilot-cli** and **opencode** have no sibling and answer text-only.
- **openrouter** accepts an image on its curated default, which is
  vision-capable. An `OPENROUTER_MODEL` override names one of hundreds of routed
  models whose modalities are not knowable from here, so it is treated as
  text-only until `OPENROUTER_VISION=1` says otherwise.
- **kimi** reads images on its default model. `kimi.sh` has always built the
  OpenAI-shaped `image_url` payload; only the capability table said otherwise,
  which routed images away from a provider that could read them. `kimi-k2` and
  its variants are text-only while `k2.5` and later are not, so a `KIMI_MODEL`
  override opts in with `KIMI_VISION=1`.
- **ollama** answers text-only, prefixed with `(answered without the image)`.

Privacy invariant: only the image's SHA-256 keys the cache. The base64 lives
solely in a temp file passed to providers; it is never written to cache entries
or the saved `council-*.md` transcripts.

### Cache Layer (`scripts/lib/cache.sh`)

```
Cache Key = SHA256("provider:model:verbosity:max_tokens:image_sha256:prompt")
  (verbosity, token cap, and any attached-image hash all bust the cache, so a
   --verbosity or --image change re-queries instead of reusing a stale answer)

cache_get(key) -> response | empty
cache_set(key, provider, model, prompt, response)
cache_clear()

Storage: $COUNCIL_CACHE_DIR/{key}.json
TTL: $COUNCIL_CACHE_TTL seconds (default 3600)
```

### Cancelling a seat (`scripts/query-council.sh`, `mods/council-pane`)

While round 1's seats are out (the first pass and the retry), `await_seats`
polls them in 0.2 s ticks (bash 3.2 has no `wait -n`) and looks for
`cancel/<provider>` in the pane's watch dir, which the mod pane writes when
its cancel button is pressed (its band's cancel all writes one per querying
seat); with no pane the seats are waited on. On a
marker, the seat's whole process tree (`process_tree`, lib/deadline.sh) is
listed once and sent TERM in one `kill`, parent first, so neither a CLI's own
retry nor the API-sibling fallback can start, and KILL five seconds later for
whatever trapped or ignored it; the slot becomes an error reading `cancelled
from the pane` (its role kept), the seat's error file is removed, a
`cancelled` status line is logged, and only then is the marker removed, so
the pane draws the seat as cancelling (a bare grey track) meanwhile. A press that finds the
seat's slot already on disk, whatever it says, is spent: the seat's work is
done. Round 1 removes its seats' markers before launching, so a press that
landed after the round collected is spent too. A cancelled seat is not
offered for retry, sits out round 2 and gets no rebuttal block from
`format-output.sh`; round 2 logs no pane rows, so it has no cancel and is
waited on. The result JSON and the synthesis see it as an error like any
other.

### Retrying a seat from its row

The same loop looks for `retry/<provider>`, which the mod pane writes when
the `retry` button on a seat's error row is pressed. A seat that ended in an
error of its own keeps its place in the loop with no job, and the run names
it in `retriable/`, so the pane offers the button only while a press can be
honoured; the name goes at the relaunch, and every parked seat's name goes
when the loop returns. The launch is the one `launch_seat` the round and the
band's retry use, so the seat gets exactly the query it failed, with its
role, and it spends any marker from before. `launch_seat` records every
launch (`LAUNCHES`): a seat launched twice has had its one retry, from its
row or from the band, so it is neither parked again nor offered by the band.
The pane draws a pressed seat as `retrying` while its name is in both
folders, and a plain error row again once the run withdrew the offer. The
loop only runs while some seat is live, so a press that lands once the last
seat has ended is not honoured: the band's offer covers that case.

### Retry Logic (`scripts/lib/retry.sh`)

```
curl_with_retry():
  - Retries on: 429 (rate limit), 5xx (server error)
  - Fails fast on: timeout, other 4xx (client error)
  - Backoff: exponential (1s, 2s, 4s...)
  - Max retries: $COUNCIL_MAX_RETRIES (default 3)

curl_secret_config(header...):
  - writes the auth header(s) to a mode-600 temp file and echoes its path
  - callers pass it via `curl --config <file>` so API keys never ride the
    process argv (ps-visible) or a URL query string
```

### Model Fallback (`scripts/lib/retry.sh`, `scripts/lib/model_fallback.sh`)

```
is_model_unavailable_error(body):        # retry.sh
  - true only for a 403/404, or a 400 whose message names the model
  - excludes 401/429/5xx: no other model fixes those
  - reads .http_status, stamped onto every >=400 body by ensure_error_body
    (handles xAI's bare-string .error as well as the usual .error.message)

model_fallback_for(provider) -> model    # model_fallback.sh
  - one verified fallback per API provider (openai, grok, gemini, perplexity,
    kimi, and the single openrouter seat)
  - empty for CLI providers, which degrade to their API sibling instead, for
    ollama, whose models are whatever is installed locally, and for numbered
    openrouter-N seats, which run exactly the model their roster entry names

model_unavailable_cached/remember(provider, model, key_hash):
  - TTL-cached "unavailable" verdict, scoped to provider + preferred model + key
  - written only once the fallback model has actually answered
  - independent of the response cache; tunable via COUNCIL_AVAILABILITY_TTL
```

`query-council.sh`'s `run_provider_with_model_fallback` wraps a provider
script: a preferred-model exit 3 (see Provider Scripts below), or a cached
verdict, retries once with the fallback. The substitution is reported on the
response header, on stderr, and folded into the synthesis prompt.

### The Empty Answer (every API provider, plus cursor-cli, claude-cli, copilot-cli, opencode, kimi-cli and ollama)

A provider that returns no visible text is an error even when HTTP says the
call succeeded, so each of these seats asks whether the answer holds any
character that is not whitespace rather than testing `-z`: the council would otherwise cache a model that answers with
a single space and weigh it in the synthesis like any other vote.

This case never reaches the machinery above. `ensure_error_body` stamps a message
and `.http_status` onto every body of 400 or worse, and `retry_error_body`
covers timeout and network, so an empty answer that reaches the error branch
with no top-level `.error` arrived as a 2xx. Three unrelated failures look
identical there, and each seat names them from its own response shape rather
than printing one word for all three:

```
gemini.sh:      .promptFeedback.blockReason  -> "prompt blocked (X)"
                .candidates[0].finishReason  -> "empty response (finishReason: X,
                                                 thoughts tokens: N/M)"

openrouter.sh:  .choices[0].error            -> "provider error (502): ..."
                                                (a mid-generation upstream
                                                failure; OpenRouter answers 200
                                                and puts the error on the choice)
                .choices[0].finish_reason    -> "empty response (finish_reason: X,
                                                 native: Y, reasoning tokens: N/M,
                                                 reasoning chars: K)"
```

`reasoning chars` counts an answer the upstream left in `.message.reasoning`
instead of `.content`; `finish_reason: length` with reasoning tokens near the
completion total means the model spent `max_tokens` thinking, which the
separate `reasoning.max_tokens` budget exists to prevent. Under `COUNCIL_DEBUG`,
`openrouter.sh` also dumps the raw body on this branch as the catch-all for a
shape not listed here.

Every `.error` read branches on `(.error | type)` before indexing. A bare-string
`.error` (xAI at the top level, some upstreams on the choice) raises in jq
rather than yielding null, `//` does not catch a raise, and jq's postfix `?`
binds only to the term before it, so `.error?.message` still raises. Under
`set -eo pipefail` that kills the script before it prints anything at all.

### Role System (`scripts/lib/roles.sh`)

```
config/roles.json defines:
  - Individual roles (security, performance, etc.)
  - Role presets (balanced, security-focused, etc.)

Role injection prepends instructions to prompt:
  "As a [ROLE], focus on [CONCERNS]..."

Assignment: a bare --roles list is positional (role[i] -> provider[i] in
discovery order); provider=role pairs bind by name. The two forms cannot mix,
and a pair naming an absent provider, or one provider twice, is refused.
```

### Prompt Templates (`scripts/lib/prompts.sh`, `prompts/*.md`)

```
load_prompt_template(name):  reads prompts/<name>.md
interpolate_template(t, KEY=VALUE...): fills {{KEY}} slots
  - unfilled slots collapse to empty
Templates: role-injection, synthesis (calibration rules),
           stop-review-gate (ALLOW:/BLOCK: first-line contract)
```

### Job Store (`scripts/lib/jobs.sh`)

```
State dir: $COUNCIL_JOBS_DIR, else
           $CLAUDE_PLUGIN_DATA/jobs/<cwd-hash>, else tmp
Per job:   <id>.json (status, pid, outfile, timestamps) + <id>.log
Lifecycle: queued -> running -> completed | failed | cancelled
  - run-council.sh --async re-execs itself detached as --job-worker=<id>
  - worker exit trap converts crashes to failed
  - --result echoes the outfile path (exit 2 while in flight)
  - --cancel marks cancelled first, then kills the process tree
  - jobs_prune drops oldest terminal jobs beyond COUNCIL_MAX_JOBS
```

### Output Contract (`schemas/`, `scripts/validate-analysis.sh`)

```
schemas/agent-analysis.schema.json is the deep-execution analyst's
reply contract. The workflow that runs the analysts enforces it as
their structured output: a reply that does not match is sent back
to the analyst, and one that never arrives is absent from the
result, never silently dropped. validate-analysis.sh mirrors the
schema executably with jq, listing every violation; the bats suite
keeps the two in sync.
```

### Heads-up side-check (`scripts/heads-up.sh`, `mods/council-pane/hooks/heads-up.ts`)

```
Opt-in via .claude/council-heads-up.json, read by the mod at each
turn.step of the main loop. heads-up.ts decides (cadence from the
step's index in its turn, backoff, one note per turn); pane.tsx forks
heads-up.sh --run-dir --session --seat --avoid-file [--model], which
returns its worker's pid at once. The worker: session-transcript.sh ->
transcript-digest.sh --tool-results (a Write or Edit slot carries
the text it wrote under a heading naming the file; window: the last N prompts,
typed or submitted by cs/cs-rotate, only typed ones shown; a
transcript with none is kind skipped: nobody
to warn, no seat asked, nothing leaves the machine) ->
prompts/heads-up.md ->
the one seat (codex: codex exec --output-schema with CODEX_TOOLS_OFF, from the run dir,
under a CODEX_HOME there holding the model, the effort and a link
to the user's auth.json when there is one, gated on turn.completed; others: providers/<seat>.sh, first-line NONE or
NOTE:, TAG:, TOPIC:, TITLE: and POINT: lines) -> result.json
{kind: note|none|quota|refused|skipped|failed, ...} (temp name, mv)
-> .done. A codex setup no check can run under (codex_refusal in
lib/codex-home.sh) is refused before codex starts.
The pane polls .done, settles $.state (claude-council.headsUp),
draws the band; quota and refused pause the session with the seat's
words until /heads-up on or a new session, a check launched before
that /heads-up on excepted, and refused counts under failed; a skipped check is logged once per reason, draws
nothing and counts no outcome; the checks shown by /heads-up status
are the outcomes added up, never stored. Each seat outcome may carry
usage {input, cached, output, reasoning}, from codex's turn.completed
or the COUNCIL_USAGE_FILE a provider writes (lib/usage.sh); the
totals live in $.store under heads-up-tokens. Seen/known topics
live in $.store under heads-up.
Seat names pass provider_allowlisted (lib/providers.sh), the one
list, derived from providers/<name>.sh; the stop gate uses it too.
```

### Stop Gate (`hooks/hooks.json`, `scripts/stop-review-gate.sh`)

```
Stop hook, opt-in via .claude/council-stop-gate.json.
Reviews `git diff HEAD` through one provider using the
stop-review-gate prompt; blocks only on first-line BLOCK:.
Loop guards: stop_hook_active check + per-session block
counter capped at max_iterations. Reviewer failure => allow.
max_iterations, the counter and COUNCIL_TIMEOUT pass only as
plain digits (whole_number); any other value => allow.
```

### Claude Desktop extension (`extension/`)

A Claude Desktop chat has no shell and no keys, so the plugin's scripts cannot
run there. `/claude-council:ask` still loads in such a chat: finding no shell,
it hands the question to the extension's `council_pick` tool when the
extension is installed. The extension is a local stdio MCP server that Desktop
starts with its built-in Node.js, plain CommonJS with no dependencies, which
runs the same scripts the plugin does.

- `server/index.js` reads newline-delimited JSON-RPC from stdin and answers on
  stdout. Every tool result, error message and log line passes through one
  function that replaces each key value with `[key removed]`; the envelope,
  tool names, schemas and panel pages are the server's own and pass
  untouched, so a key that happens to occur in them cannot corrupt the
  protocol. A key field holding under 8 characters counts as no key. It exits
  when stdin closes, on SIGTERM or SIGINT, or on an error it did not handle
  (a write to an output Desktop closed among them), stopping any council run first,
  and a `notifications/cancelled` stops the run of the call it names. It reads
  input by the byte and drops a line over 1 MiB before holding it whole.
- `server/council.js` holds the provider table (form field, model variable,
  title), reads the keys once at start, keeps the saved model choices, builds
  each run's environment and runs the scripts. A run's environment starts from
  a short list of the server's own variables (`PATH`, `HOME`, the locale, the
  `XDG_*` directories, proxy and certificate settings, and `COUNCIL_*` without
  `COUNCIL_PASS_ENV`), then adds the keys from the form and the saved models.
  Nothing else is inherited, so a key a shell exported before it started
  Desktop reaches no seat. Each script runs in a process group of
  its own, so stopping it reaches the providers and CLIs under it: SIGTERM to
  the group, then SIGKILL two seconds later, since a CLI can ignore SIGTERM
  and outlive the bash that started it. A run that passes its time limit or
  writes more than any answers need is stopped the same way. A question
  runs `query-council.sh`, whose JSON keeps each seat's answer and error
  apart, then pipes that JSON through `format-output.sh` for the text. Two
  questions asked together run side by side, as two plugin runs can. The
  defaults the panel shows come from `get_model` run under the same
  environment as a run with nothing chosen, so the two cannot disagree. The
  picker's seat rows come from `query-council.sh --list-default-models` under
  that same environment, which starts no agent.
- `server/models.js` asks each keyed provider for its model list and parses the
  answer. The parsing is pure, so `tests/extension-models.bats` checks it
  against recorded and documented answers.
- `server/settings.html`, `server/answers.html` and `server/pick.html` are
  the three panels, MCP App pages served as `ui://council/settings/<hash>`,
  `ui://council/answers/<hash>` and `ui://council/pick/<hash>` with mimeType
  `text/html;profile=mcp-app`. Desktop draws one for each tool whose
  `_meta.ui.resourceUri` names it: `council_settings`, `council_ask` and
  `council_pick`. Each page carries `@include` lines that `index.js` replaces
  with `panel-style.css` (colour tokens, card layout, switches),
  `panel-host.js` (the `postMessage` connection, the host's capabilities,
  theme and size reports), `panel-page.js` (element building and the status
  line), for the settings panel and the picker, `model-list.js` and
  `model-list.css` (a provider's models under a filter box) and, for the two
  pages that show answers, `markdown.js`, `seat-cards.js` and
  `seat-cards.css`, which draw a `council_ask` result as one card per seat. The pages have no network access: the settings panel
  loads and saves through two app-only tools, the answers panel draws the
  `structuredContent` of the `council_ask` result Desktop hands it, and the
  picker runs its question through the app-only `council_pick_ask`, whose
  function is `council_ask`'s own. The picker's model buttons load and save
  through the settings panel's two tools; a save from the picker names one
  seat, and the server changes that seat in the choices as saved at that
  moment, so the page never sends, and cannot drop, the rest. The `visibility: ["app"]` hint on those
  tools is the host's to enforce: the server cannot tell a call from a panel
  from one by the model, so each validates every value as if the model had
  sent it.
- Choosing the seats and verbosity before a question happens in the picker.
  The two descriptions split the questions: `council_ask` when the user named
  the seats or a verbosity or said to just ask everyone, running at once,
  and `council_pick` for every other question. `council_pick` opens the
  picker, which runs the question and shows the answers itself,
  while the model waits in `council_result` for the run.
- The picker's answers reach the model only as a tool result. Measured in
  Claude Desktop: `ui/update-model-context` answers `{}` and delivers nothing
  to the model, with a content array or with `structuredContent`. `ui/message`
  (its content must be an array; a single object is refused with "Invalid
  params") neither posts a message nor starts a turn: Desktop puts the text
  in the chat's message box as an unsent draft under a warning about
  malicious content, and the user presses Enter. With text already in the
  box, Desktop asks "Replace current text?" and the request stays pending
  until the user answers, possibly for good. A panel's `tools/call` to an
  app-only tool runs with no approval prompt. The server keeps each
  `council_pick_ask` run in which a seat answered as a file in the state
  directory's `held/` (mode 0600, keys removed), under a random 6-hex-digit
  id (the last 5 runs), and returns the id to the panel. A file, not memory:
  Desktop starts the extension twice, one copy for the panels' calls and one
  for the model's, so the copy that ran the question is not the one
  `council_result` reaches. The panel's `ui/message` names only the id, "Synthesise the
  council's answers (run <id>).", and the model-visible `council_result`
  returns that run's text exactly as `council_ask` would have. The
  descriptions of `council_pick` and `council_result`, and `council_pick`'s
  result, tell the model to call it when the user asks for a run's synthesis.
- That message is the fallback. Desktop draws a panel only once its tool's
  result has arrived, and keeps it clickable while the model's next tool call
  is pending, so `council_pick` returns at once with a run id and tells the
  model to call `council_result` with it in the same turn. That call waits:
  the picker's record under `picks/` in the state directory is claimed by the
  first Ask (a rename, so only one Ask gets it), the ask writes the run's
  outcome there however the run ends, and the waiter, polling, returns it
  with a closing line asking for a synthesis rather than a repeat of the
  answers, which a small model otherwise gives. The waiter keeps a marker
  touched as it waits; the ask reads the markers after writing the outcome
  and answers the panel `awaited`, and a waiter that gives up removes its
  marker before it looks for the outcome a last time, so a waiter the ask
  counted that is still running finds the run. Counted is not delivered: a
  waiter whose call was just cancelled, or whose server is exiting, finds it
  and has its reply dropped, and one that died less than 2 seconds before is
  counted too, so for that run the panel drafts no message. Closing that
  window would take an acknowledgement from the waiter after its reply, and
  even a reply written to stdout does not prove Desktop handed it to the
  model, so the server does not try. A marker untouched for 2 seconds is a
  dead waiter's. The wait ends `answerWithinMs` after the picker opened, the bound
  the panel already puts on a run, so choosing and the run share it; then the
  panel drafts the message. The state directory, not memory, carries all of
  it, since the panel's calls and the model's land in different copies of the
  server. On exit the server aborts its waiting calls and gives a picker's
  ask a second to write its outcome.
- Desktop caches a panel page by its `ui://` address across an extension
  reinstall or upgrade, and only a full restart fetches it again. Each
  address ends in the first 12 hex digits of the SHA-256 of the page
  as served (after its `@include` lines are filled in), computed when the
  server starts, so a changed page has a new address.
- `server/markdown.js` reads the subset of markdown the answers panel draws
  into plain data (blocks of styled runs). The page builds every DOM node from
  that data with `textContent`, so a model's answer can never become markup.
  `tests/extension-markdown.bats` runs it in node.
- `server/marks.js` holds the vendor marks the three panels draw, 16 pixels
  square, beside a seat's name: the picker's rows and waiting cards, the
  answer cards, and the settings cards. `seatMark` maps a seat name and its
  model id to a mark. A CLI seat shares its vendor's mark, and an OpenRouter
  seat shows the mark of its model's maker, the part of the id before the
  slash with any leading `~` dropped, or OpenRouter's own when the maker has
  none here. A seat with no mark gets an empty box of the same size, so the
  names stay in line. The page builds each mark with `createElementNS` from
  the path data in this file; `tests/extension-marks.bats` runs the mapping in
  node.

#### Vendor marks

The marks are their owners' trademarks, shown only to identify the service or
model a seat runs. The package carries that statement and the licence of
the path data in `server/THIRD-PARTY-NOTICES.md`. The path data and colours come unmodified from
[simple-icons](https://simpleicons.org) 16.37.0
(`https://unpkg.com/simple-icons@16.37.0/icons/<slug>.svg`), whose data is
CC0-1.0 (https://unpkg.com/simple-icons@16.37.0/LICENSE.md, trademark notes in
https://unpkg.com/simple-icons@16.37.0/DISCLAIMER.md); the colour is
simple-icons' hex value, not checked against each vendor's own page. A black
mark (simple-icons' `000000`, or Anthropic's `191919`) takes the text
colour, so it stays visible in the dark theme.

| Mark (`<slug>`) | Shown for | Colour | Source simple-icons cites | Usage terms |
|---|---|---|---|---|
| Google Gemini (`googlegemini`) | `gemini`, `antigravity` | `#8E75B2` | https://gemini.google.com | CC0-1.0 data |
| Perplexity (`perplexity`) | `perplexity`, maker `perplexity/` | `#1FB8CD` | https://www.perplexity.ai | CC0-1.0 data |
| Kimi (`kimi`) | `kimi`, `kimi-cli` | text colour | https://moonshotai.github.io/Branding-Guide | https://moonshotai.github.io/Branding-Guide |
| Moonshot AI (`moonshotai`) | maker `moonshotai/` | text colour | https://www.moonshot.cn | CC0-1.0 data |
| Cursor (`cursor`) | `cursor-cli` | text colour | https://cursor.com/brand | CC0-1.0 data |
| GitHub Copilot (`githubcopilot`) | `copilot-cli` | text colour | https://primer.style/foundations/icons/copilot-24 | MIT (GitHub Primer), not CC0 |
| OpenCode (`opencode`) | `opencode` | text colour | https://github.com/anomalyco/opencode/blob/1251a870cb384543c150c4a72fb101b55eec971b/packages/identity/mark.svg | CC0-1.0 data |
| Claude (`claude`) | `claude-cli` | `#D97757` | https://claude.ai | CC0-1.0 data |
| Anthropic (`anthropic`) | maker `anthropic/` | text colour | https://www.anthropic.com | CC0-1.0 data |
| Ollama (`ollama`) | `ollama` | text colour | https://github.com/ollama/ollama/issues/2152#issuecomment-1905286922 | CC0-1.0 data |
| OpenRouter (`openrouter`) | `openrouter-N` and `openrouter` with any other maker | `#94A3B8` | https://openrouter.ai | CC0-1.0 data |
| DeepSeek (`deepseek`) | maker `deepseek/` | `#5786FE` | https://www.deepseek.com | CC0-1.0 data |
| Meta (`meta`) | makers `meta/`, `meta-llama/` | `#0467DF` | https://www.meta.com | https://www.facebook.com/brand/resources/meta/company-brand |
| Google (`google`) | maker `google/` | `#4285F4` | https://partnermarketinghub.withgoogle.com | https://about.google/brand-resource-center/brand-elements/ |
| Mistral AI (`mistralai`) | maker `mistralai/` | `#FA520F` | https://chat.mistral.ai | CC0-1.0 data |
| QWen (`qwen`) | maker `qwen/` | `#6950EF` | https://qwen.ai | CC0-1.0 data |

simple-icons 16.37.0 carries no OpenAI or xAI mark. Those two come unmodified
from [LobeHub Icons](https://github.com/lobehub/lobe-icons)
(`https://unpkg.com/@lobehub/icons-static-svg@1.102.0/icons/<slug>.svg`, MIT),
and are drawn with the even-odd fill rule their files name.

| Mark (`<slug>`) | Shown for | Colour | Usage terms |
|---|---|---|---|
| OpenAI (`openai`) | `openai`, `codex`, maker `openai/` | text colour | MIT (LobeHub Icons) |
| Grok (`grok`) | `grok`, `grok-cli`, maker `x-ai/` | text colour | MIT (LobeHub Icons) |

Packed, the scripts sit under `plugin/` beside `server/`; in a checkout the
server finds them one directory up. `extension/build.sh` builds the package.

## Data Flow

### Standard Query

```
User -> parse args -> discover providers -> check cache
                                               |
                    +-----------+--------------+
                    |           |
               [HIT]         [MISS]
                 |              |
                 |         query API -> store cache
                 |              |
                 +------+-------+
                        |
                    format output -> display
```

### Debate Mode

```
User -> Round 1 (parallel queries)
             |
        collect responses
             |
        Round 2 (each sees others' R1)
             |
        collect rebuttals
             |
        combined output with debate insights
```

### Agent-Enhanced Mode (--agents)

```
User -> ask.md detects --agents flag (or NL trigger)
             |
        one Workflow: N analyst agents in parallel
        (schema-enforced structured output, resumable)
             |
    +--------+--------+--------+--------+
    |        |        |        |        |
    v        v        v        v        v
 Analyst: Analyst: Analyst: Analyst:  ...
 Gemini   OpenAI   Grok     Perplexity
    |        |        |        |
    | Each analyst independently:
    | 1. Runs provider curl script
    | 2. Evaluates response quality
    | 3. Retries with reformulated prompt if poor
    | 4. Asks follow-up questions for depth
    | 5. Returns structured analysis:
    |    - Key recommendations
    |    - Confidence level
    |    - Unique perspective
    |    - Blind spots
    |        |        |        |
    +--------+--------+--------+
             |
        orchestrator collects all analyses
             |
        enhanced synthesis:
        - confidence-weighted consensus
        - cross-provider blind spot analysis
        - divergence with context
             |
        save to council-cache
```

Key difference from standard mode: the analysts do meaningful analytical
work beyond the API call, pre-digesting each response before synthesis. The
Workflow returns validated objects, so no analysis passes through the
orchestrator's context as text to be pasted and checked; a killed run resumes
with the finished analysts served from cache.

### Local Council Mode (--local / no providers)

```
User -> ask.md (--local, or accepts the offer when no providers found)
             |
        skill asks how many members (unless --roles given); local_council_roles
        resolves that many from a diverse order (default 4, up to 8)
             |
        spawn one general-purpose subagent per role (background, blind to each other)
        (Agent fan-out, not a Workflow: members return display-verbatim markdown
         with nothing to enforce, and this is the no-keys path, so it keeps
         the smaller tool requirement)
             |
    +--------+--------+--------+
    |        |        |        |
    v        v        v        v
 Member:  Member:  Member:  Member:
 devil    simplicity security scalability
    |        |        |        |
    | Each member (Claude, general-purpose subagent):
    | - Answers the role-injected question on its own
    | - Returns Position / Key points / Risks & blind spots / Confidence
    |        |        |
    +--------+--------+
             |
        orchestrator collects all perspectives
             |
        honest synthesis (angles, NOT consensus):
        - shared starting points to pressure-test
        - genuine tensions between roles
        - cross-member blind spots
             |
        save to council-cache
```

Key difference from agent mode: members do **not** call any provider — each one
*is* the answerer (Claude under a role). Because they share a model, the
synthesis is framed around independent angles and blind-spot coverage, never as
cross-vendor consensus. This is the zero-provider fallback so the plugin is
usable on a Claude subscription alone.

## File Structure

```
claude-council/
├── .claude-plugin/
│   └── plugin.json              # Plugin manifest
├── .github/
│   ├── FUNDING.yml              # The GitHub Sponsors button
│   ├── dependabot.yml           # Weekly bumps for the pinned GitHub Actions
│   └── workflows/
│       ├── announce-release.yml # On a published release, starts the private marketplace's sync so claude.ai picks it up
│       ├── release-extension.yml # On a published release, builds the Desktop extension from its tag and attaches it
│       ├── stale.yml            # Closes idle issues and PRs
│       └── tests.yml            # bats on ubuntu, macos and 4 windows shards; shellcheck blocks a merge
├── agents/
│   └── council-advisor.md       # Proactive suggestions
├── assets/
│   ├── banner.svg               # Plugin name and description
│   ├── council-run.svg          # Captured run inside Claude Code
│   ├── desktop-code-tab.png     # The council in Claude Desktop's Code tab, shown in the README
│   ├── heads-up.svg             # Captured note and unsent draft
│   ├── tmux-pane.svg            # Captured streaming tmux pane
│   ├── capture/                 # Capture scripts, converter, raw frames, provenance
│   └── icon.png                 # 512x512 listing icon, named by plugin.json's icon
├── commands/
│   ├── advise.md                # /advise — put this conversation to the council
│   ├── ask.md                   # Main /ask command
│   ├── result.md                # /result — fetch/list/cancel background jobs
│   └── status.md                # /status command
├── config/
│   └── roles.json               # Role definitions
├── docs/
│   ├── ARCHITECTURE.md          # This file
│   ├── REFERENCE.md             # Every flag, provider, variable, default and limit
│   └── USAGE.md                 # Each workflow, with examples
├── evals/                       # `claude plugin eval` cases: prompt.md + graders/ per case
│   ├── .gitignore               # Keeps eval run output (results/) out of the repo
│   └── _shared/                 # Grader text the cases link to, file by file
├── extension/                   # Claude Desktop extension (.mcpb), macOS and Linux
│   ├── build.sh                 # Packs HEAD into dist/council-<version>.mcpb with mcpb 2.1.2
│   ├── manifest.json            # Name, key fields, tools, privacy policies, platforms
│   └── server/
│       ├── index.js             # stdio JSON-RPC, tool table, panels, key redaction of tool output
│       ├── council.js           # Providers, keys, saved choices, script runs
│       ├── models.js            # Live model lists and their parsing
│       ├── settings.html        # Settings panel drawn in the chat (MCP App)
│       ├── answers.html         # One card per seat under a council_ask call (MCP App)
│       ├── pick.html            # Choose seats and verbosity, ask, hand the answers to Claude
│       ├── panel-style.css      # Colour tokens, card layout and switches every panel inlines
│       ├── panel-host.js        # Every panel's connection to Desktop
│       ├── panel-page.js        # Element building and the status line every panel uses
│       ├── seat-cards.js        # A council_ask result as one card per seat
│       ├── seat-cards.css       # The seat cards' look
│       ├── markdown.js          # The markdown subset the seat cards draw, as data
│       ├── marks.js             # The vendor mark drawn beside each seat's name
│       ├── model-list.js        # A provider's models under a filter box, in settings and the picker
│       ├── model-list.css       # The model list's look
│       └── THIRD-PARTY-NOTICES.md  # The marks' trademark statement and LobeHub's licence
├── hooks/
│   └── hooks.json               # Stop hook registration (stop gate) and the council-pane module
├── mods/
│   └── council-pane/            # Experimental Claude Code mod: the pane drawn inside Claude Code
│       ├── README.md            # Settings, watch-dir files, limits, the council tool, the heads-up
│       ├── DESIGN.md            # Colour and layout rules; every colour lives in hooks/theme.ts
│       ├── HEADS-UP.md          # The heads-up side-check's design and its implementation record
│       ├── types/index.d.ts     # The $.state contract plugin.json names under "types"
│       ├── tsconfig.json        # Type check against the locally generated plugin types
│       ├── hooks/               # pane.tsx wires the engine; the other modules are pure
│       └── tests/               # bun tests for the pure modules
├── prompts/
│   ├── role-injection.md        # {{VAR}} template for role-wrapped prompts
│   ├── synthesis.md             # Synthesis structure + calibration rules
│   ├── stop-review-gate.md      # Stop-gate reviewer contract
│   ├── heads-up.md              # Side-check prompt: one finding or NONE, {{AVOID}} and {{DIGEST}} slots
│   └── kimi-cli-agent.md        # No-tools agent definition passed to the kimi CLI
├── schemas/
│   └── agent-analysis.schema.json  # Deep-execution analyst reply contract
├── scripts/
│   ├── query-council.sh         # Main orchestrator
│   ├── run-council.sh           # Query + format pipeline, sync and --async
│   ├── format-output.sh         # Terminal formatter
│   ├── check-status.sh          # Provider health check
│   ├── stop-review-gate.sh      # Opt-in Stop hook reviewer
│   ├── heads-up.sh              # Detached side-check runner: digest, one seat, result.json
│   ├── heads-up.schema.json     # Codex answer contract for the side-check, passed as --output-schema
│   ├── seat-info.sh             # The pane's seat questions: discover, a seat's model, allowlisted
│   ├── session-transcript.sh    # Conversation id to transcript path, refusing ambiguity
│   ├── transcript-digest.sh     # Session JSONL to a markdown digest for /advise and the side-check
│   ├── validate-analysis.sh     # Executable mirror of the agent-analysis schema (test suite)
│   ├── release.sh               # Version bump and tagging
│   ├── dev/
│   │   └── demo-pane.sh         # Visual test harness for the streaming pane
│   ├── providers/
│   │   ├── gemini.sh            # API
│   │   ├── openai.sh            # API
│   │   ├── grok.sh              # API
│   │   ├── perplexity.sh        # API
│   │   ├── kimi.sh              # API (Moonshot)
│   │   ├── openrouter.sh        # API (router; any model on openrouter.ai)
│   │   ├── codex.sh             # CLI (subscription auth, shadows openai)
│   │   ├── antigravity.sh       # CLI (subscription auth, shadows gemini)
│   │   ├── grok-cli.sh          # CLI (subscription auth, shadows grok)
│   │   ├── kimi-cli.sh          # CLI (subscription auth, shadows kimi)
│   │   ├── cursor-cli.sh        # CLI (subscription auth, no API sibling)
│   │   ├── claude-cli.sh        # CLI (Claude subscription, seated only when named)
│   │   ├── copilot-cli.sh       # CLI (Copilot plan, seated only when named)
│   │   ├── opencode.sh          # CLI (the user's own provider login, seated only when named)
│   │   └── ollama.sh            # Local (no key, no sibling)
│   └── lib/
│       ├── cache.sh             # Caching utilities
│       ├── cli-stderr.sh        # The error line a CLI provider reports on a timeout or failure (the end of its stderr, colour codes removed)
│       ├── clock.sh             # Millisecond clock shared by the scripts that time a seat or a run
│       ├── count.sh             # whole_number: 1 to 18 plain digits, read base-10, checked before a value from a file or the environment reaches arithmetic; whole_number_setting, require_count
│       ├── codex-home.sh        # The CODEX_HOME a codex seat runs under, for the council seat and the heads-up check
│       ├── deadline.sh          # Wall-clock bound for a command (no GNU timeout on macOS or Git Bash) + process-tree signalling
│       ├── display.sh           # Streaming tmux pane + iTerm2 lifecycle
│       ├── export.sh            # Markdown export
│       ├── hash.sh              # Portable SHA-256 helper (shasum / sha256sum)
│       ├── jobs.sh              # Background job store
│       ├── keys.sh              # API key resolution (XAI_API_KEY ↔ GROK_API_KEY); a key stored in plugin config is already exported by then, set by the mod
│       ├── model_fallback.sh    # Fallback model per provider + TTL-cached unavailable verdicts
│       ├── pane-watcher.sh      # Runs in the tmux pane: streams status + rendered responses, re-renders them all on resize, offers a retry of failed providers
│       ├── prompts.sh           # Template loading + {{VAR}} interpolation
│       ├── providers.sh         # Discovery, CLI-prefers-API policy, seat-name parsing (codex-cli → codex, duplicates dropped), the unknown-name check, vendor display, model resolution from each CLI's own config
│       ├── render.pl            # Dependency-free markdown renderer (perl fallback)
│       ├── render.py            # Council-tuned Rich markdown renderer
│       ├── retry.sh             # Retry with backoff + off-argv secret config
│       ├── roles.sh             # Role management
│       ├── seat-isolation.sh    # The scratch working directory and the home of its own each CLI seat runs under
│       ├── tokens.sh            # Reasoning-model token-cap bumping
│       ├── usage.sh             # emit_usage: a seat call's tokens, {input, cached, output, reasoning}, to COUNCIL_USAGE_FILE
│       └── verbosity.sh         # Shared system prompt, inline-answer guard, verbosity directives
├── skills/
│   ├── council-execution/
│   │   └── SKILL.md             # Standard query execution
│   ├── deep-execution/
│   │   ├── SKILL.md             # Agent-enhanced execution (--agents)
│   │   └── agent-prompt-template.md  # Analyst prompt: query, judge, follow up, structured analysis
│   ├── local-council-execution/
│   │   ├── SKILL.md             # Local Claude-only council (--local / no providers)
│   │   └── agent-prompt-template.md  # Council-member prompt template
│   └── provider-integration/
│       ├── SKILL.md             # Adding providers guide
│       └── api-patterns.md      # API integration patterns
├── tests/
│   ├── run_tests.sh             # Test runner
│   ├── shards/                  # Which bats files each Windows CI shard runs
│   ├── test_helper.bash         # Shared test utilities
│   ├── e2e/                     # Run by hand, not by run_tests.sh; each script has a recorded passing run
│   │   ├── codex-file-reads-e2e.sh  # The codex seat against the real, logged-in codex: canary files outside its directory and a web request, its tools on and then off
│   │   ├── codex-file-reads-e2e.expected.txt
│   │   ├── extension-e2e.sh     # The Desktop extension's server against the real provider APIs, with the keys in your environment
│   │   ├── heads-up-e2e.sh      # The heads-up side-check in a real Claude Code, driven through tmux, with the fake codex as the seat
│   │   ├── heads-up-e2e.expected.txt
│   │   ├── heads-up-codex-e2e.sh  # One real check against the logged-in codex on a session you name; sends that session off the machine
│   │   ├── stored-keys-e2e.sh   # Keys and the OpenRouter roster stored in the plugin's config reach a Bash-tool command in a real claude -p session, over a shell export
│   │   ├── stored-keys-e2e.expected.txt
│   ├── fixtures/
│   │   ├── extension/           # Model-list responses for the extension's tests, one per provider
│   │   ├── extension-fence.js   # Loaded into the extension's server under test: records and refuses every outbound request and listening socket
│   │   ├── fake-clis.bash       # Fake codex/agy/grok/kimi/cursor-agent/claude/copilot/opencode/ollama binaries on PATH
│   │   ├── mcp-client.js        # Drives the extension's server over stdio with a list of requests
│   │   └── status-fakes.bash    # Recording curl + jq for the check-status tests
│   ├── agent-analysis.bats
│   ├── argmax.bats              # ARG_MAX marshalling round-trip guards
│   ├── cache.bats
│   ├── check-status.bats
│   ├── check-status-probe.bats  # The probes themselves: endpoints, --max-time, keys off the argv
│   ├── cli-providers.bats       # CLI providers (codex, antigravity, grok-cli, kimi-cli, cursor-cli, claude-cli, copilot-cli, opencode, ollama)
│   ├── count.bats               # whole_number: only plain digits reach arithmetic
│   ├── deadline.bats            # run_with_deadline: stdin passthrough, own status, 143 at the deadline
│   ├── display.bats
│   ├── export.bats
│   ├── extension.bats           # The Desktop extension's server, driven over stdio
│   ├── extension-build.bats     # extension/build.sh in a clone
│   ├── extension-markdown.bats  # The answers panel's Markdown reader
│   ├── extension-marks.bats     # Which vendor mark each seat shows
│   ├── extension-models.bats    # The panels' model lists
│   ├── fake-clis.bats
│   ├── format-output.bats
│   ├── heads-up.bats            # heads-up.sh with the fake CLIs: one seat, result.json, deadlines, refusals before the fork
│   ├── image.bats               # Vision / --image routing + privacy guards
│   ├── jobs.bats
│   ├── keys.bats
│   ├── model_fallback.bats      # Classifier, fallback pairs, verdict cache, gated real-API test
│   ├── pane-watcher.bats
│   ├── prompts.bats
│   ├── providers.bats           # API provider payloads + secret hygiene
│   ├── release.bats
│   ├── retry.bats
│   ├── roles.bats
│   ├── router-seats.bats        # OPENROUTER_MODELS -> openrouter-1..N, one script, many seats
│   ├── seat-info.bats           # The pane's seat questions: discover, model, allowlisted exit codes, usage
│   ├── session-transcript.bats  # Session id to transcript path
│   ├── shards.bats              # Every bats file is named in a Windows shard list
│   ├── stop-gate.bats
│   ├── theme.bats
│   ├── tmpdir.bats              # Temp files honour TMPDIR
│   ├── tokens.bats
│   ├── transcript-digest.bats   # Session JSONL to the markdown digest /advise sends
│   ├── verbosity.bats
│   └── query-council.bats
├── .gitattributes
├── .gitignore
├── .shellcheckrc               # Points shellcheck at the sourced libs
├── CHANGELOG.md
├── LICENSE
├── README.md
├── SECURITY.md
├── TESTING.md
└── tsconfig.json               # Extends the generated plugin types' tsconfig under .claude-plugin/types
```

## Configuration Reference

| Variable | Default | Description |
|----------|---------|-------------|
| `GEMINI_API_KEY` | - | Google AI Studio key |
| `GEMINI_THINKING_BUDGET` | - | Cap on Gemini's internal reasoning tokens (`thinkingConfig.thinkingBudget`); unset, the model decides. Keeps room for the visible answer when reasoning would consume the whole `maxOutputTokens` and return an empty 200 |
| `OPENAI_API_KEY` | - | OpenAI API key |
| `XAI_API_KEY` | - | xAI API key (preferred) |
| `GROK_API_KEY` | - | xAI API key (legacy alias; `XAI_API_KEY` wins if both set) |
| `PERPLEXITY_API_KEY` | - | Perplexity API key |
| `OPENROUTER_API_KEY` | - | OpenRouter API key |
| `KIMI_API_KEY` | - | Moonshot/Kimi API key; the only var that makes `kimi` discoverable |
| `MOONSHOT_API_KEY` | - | Read as a fallback by `kimi.sh`, but does not satisfy discovery |
| `{PROVIDER}_MODEL` | varies | Model override (API providers) |
| `CODEX_MODEL` | (unset) | Model passed to `codex exec -m`, only when set (else the codex CLI's own configured model) |
| `ANTIGRAVITY_MODEL` | (unset) | Model passed to `agy --model` (else the model selected in the Antigravity app, read from the real home's settings and passed the same way; with neither, no `--model`) |
| `GROK_CLI_MODEL` | (unset) | Model passed to `grok -m`, only when set (else the grok CLI's own default) |
| `KIMI_CLI_MODEL` | (unset) | Model passed to `kimi -m`, only when set (else the kimi CLI's own configured model) |
| `CURSOR_CLI_MODEL` | (unset) | Model passed to `cursor-agent --model` (else the model picked in the CLI, read from the real home's `cli-config.json` and passed the same way; with neither, no `--model`, since a free plan rejects every named model). The CLI writes the passed model as its picked model into the `.cursor/cli-config.json` of the home it runs under, which is the seat's own on macOS and Linux and the user's on Windows, even when the plan rejects it (a run showed the write in the user's home; that it goes to the seat's home under the swapped `HOME` is an inference, not seen in a run) |
| `CLAUDE_CLI_MODEL` | (unset) | Model passed to `claude --model`, only when set (else the account's default model; the seat does not read `settings.json`) |
| `COPILOT_CLI_MODEL` | (unset) | Model passed to `copilot --model`, only when set (else the CLI's automatic pick, which can change per question; a plan can reject every named model) |
| `OPENCODE_MODEL` | (unset) | `provider/model` passed to `opencode run -m` (else the `model` from the user's `opencode.json`; with neither, no `-m` and the CLI's built-in default) |
| `OPENROUTER_MODEL` | `anthropic/claude-fable-5.2` | Any id from openrouter.ai/models (single seat) |
| `OPENROUTER_MODELS` | (unset) | Comma-separated ids; each becomes a seat `openrouter-N`, replacing the single seat. The council-pane mod sets it from a non-blank `openrouter_models` option at `session.start`, over a shell export |
| `OPENROUTER_<N>_MODEL` | (unset) | Overrides roster seat N's entry, as `<PROVIDER>_MODEL` does for any provider; the exit-3 degrade path sets it so a roster entry never resends the model that just failed |
| `COUNCIL_SEAT` | (set by the orchestrator) | Which seat a provider script is running as; only the router reads it |
| `OPENROUTER_REASONING_TOKENS` | 8000 | Thinking budget sent as `reasoning.max_tokens` on every routed request; `0` sends none and the model decides. Bounds the thinking alone, where `max_tokens` bounds thinking plus answer: a routed model that would think for 20k tokens on a long prompt otherwise outlasts `COUNCIL_TIMEOUT`. Effort-only upstreams map the number to an effort level; adaptive models ignore it |
| `OPENROUTER_VISION` | (unset) | Set to `1` to declare an `OPENROUTER_MODEL` override image-capable |
| `KIMI_VISION` | (unset) | Set to `1` to declare a `KIMI_MODEL` override image-capable |
| `COUNCIL_AGENT_MODEL` | `sonnet` | Model the `--agents` ANALYSTS run on (`sonnet`/`opus`/`haiku`/`fable`); not a provider model |
| `OLLAMA_MODEL` | (unset) | Local model id; when unset, whichever model `ollama list` shows first |
| `OLLAMA_HOST` | http://localhost:11434 | Ollama server, following Ollama's own convention |
| `COUNCIL_PROVIDERS` | (unset) | Comma-separated roster queried by default, ahead of discovery; `--providers` still wins per call. `parse_provider_list` maps `codex-cli` to `codex` and drops repeats for both; `reject_unknown_providers` fails the query and the `--list-*` views on a name with no script and no API sibling, before any seat starts |
| `COUNCIL_ARGV_LIMIT` | 24000 | Prompt length past which `antigravity` writes the question to a file and points `agy` at it, and `kimi-cli` moves the question into a per-run copy of its no-tools agent file (kimi's system prompt), since Windows caps a command line at 32k and Linux one argument at 128 KiB |
| `COUNCIL_MAX_TOKENS` | 2048 | Max response tokens (`ollama` uses a 4096 base) |
| `COUNCIL_MAX_RETRIES` | 3 | Retry attempts |
| `COUNCIL_RETRY_DELAY` | 1 | Initial retry delay (s) |
| `COUNCIL_TIMEOUT` | 300 | Per-request timeout for API providers (s); set explicitly it also overrides the CLI bound |
| `COUNCIL_CLI_TIMEOUT` | 1200 | Bound for a CLI provider run (s). Higher because CLI providers get one attempt while API providers retry, so a shared value would be `COUNCIL_MAX_RETRIES + 1` times stricter for a CLI |
| `COUNCIL_CACHE_DIR` | .claude/council-cache | Cache location |
| `COUNCIL_CACHE_TTL` | 3600 | Cache lifetime (s) |
| `COUNCIL_AVAILABILITY_TTL` | 86400 | Model-unavailable verdict cache lifetime (s); `0` re-checks every query |
| `COUNCIL_JOBS_DIR` | per-workspace under `$CLAUDE_PLUGIN_DATA` | Background job state location |
| `COUNCIL_MAX_JOBS` | 20 | Terminal-status jobs kept before pruning |
| `COUNCIL_PROMPTS_DIR` | prompts/ | Prompt template location |
| `COUNCIL_USAGE_FILE` | - | A file a provider writes the tokens its call used to, as `{input, cached, output, reasoning}`, when the vendor reported them. The heads-up runner sets it per check; nothing else does |
| `COUNCIL_PASS_ENV` | - | Comma-separated variable names every provider receives on top of its scrubbed environment (see `provider_env_scrub`) |
| `COUNCIL_DEBUG` | - | Enable debug output |
| `COUNCIL_NO_PANE` | - | Set to `1` to disable the streaming tmux pane globally |
| `COUNCIL_MOD_PANE_DIR` | - | An existing directory a run writes its watch dir into, opening no tmux pane. Only the council-pane mod sets it; `COUNCIL_NO_PANE` still wins |
| `/config` rows `pane_host`, `collapse_when_done`, `wake_on_async_done`, `council_tool`, `heads_up`, `openrouter_models` | ask, on, off, on, off, empty | The council-pane mod's settings, read from the plugin's `userConfig`; `mods/council-pane/README.md` describes each. `openrouter_models` sits in `mods/council-pane/hooks/stored-variables.ts` beside the keys below, and the mod sets it as `OPENROUTER_MODELS` the same way |
| `/plugin configure` fields `gemini_api_key`, `openai_api_key`, `xai_api_key`, `perplexity_api_key`, `kimi_api_key`, `openrouter_api_key` | unset | Provider API keys in Claude Code's secure storage (`sensitive` in `userConfig`, so no `/config` row). `mods/council-pane/hooks/stored-variables.ts` maps each to its variable, and at `session.start`, before anything else, the mod sets it with `$.env.set` in Claude Code's own process, over a shell export. The mod writes no key to a file; `lib/retry.sh` still writes a seat's auth header to a mode-600 temp file per request, as for an exported key. Only where the mod loads; `tests/e2e/stored-keys-e2e.sh` checks it in a real session |
| `COUNCIL_HEADS_UP_SEAT_SECONDS` | 60 | The heads-up seat's deadline per check (s) |
| `COUNCIL_HEADS_UP_TURNS` | 5 | Prompts (typed, or submitted by cs/cs-rotate) the heads-up digest window covers, from the Nth-last to the end |
| `COUNCIL_HEADS_UP_RESULTS` | 8 | Tool results inside that window the heads-up digest carries, 2000 characters each; a Write or Edit slot carries the text it wrote |
| `COUNCIL_RENDERER` | auto | `perl` forces the built-in perl renderer; otherwise the pane prefers Rich when a Rich-capable Python exists (python3 with a modern rich, else `uv run --no-project --with rich`), with perl as the fallback |
| `COUNCIL_RICH_PROBE_TIMEOUT` | 10 | Seconds before the pane-open uv probe for Rich is abandoned (guards against a cold uv cache on a dead network stalling pane opening) |
| `COUNCIL_THEME` | auto-detected | Force pane render palette (emphasis + muted text): `light` / `dark` (else OSC 11 query; `COLORFGBG` only asserts `light`, never `dark` since it goes stale; otherwise attribute-only emphasis that inherits the foreground, and muted text keeps faint/bright-black) |
| `COUNCIL_AUTO_CLOSE` | - | Set to `1` to auto-close the pane on completion (skip the keypress wait); used by tests/demos |
| `COUNCIL_RETRY_WAIT` | 45 | Seconds the pane's offer to retry failed providers stays open; the run waits for the answer and retries when none comes, unless the mod's pane was never drawn. `0` disables the offer; `--async` workers default to `0` |
| `COUNCIL_ATTENTION_THRESHOLD` | 2000 | iTerm2 dock-bounce threshold in ms (only triggers if total elapsed >= this) |
| `COUNCIL_VERBOSITY` | standard | Response style: `brief` / `standard` / `detailed` (prepended to all providers' system prompts) |
| `OPENAI_REASONING_EFFORT` | medium | Reasoning model effort |
| `PERPLEXITY_RECENCY` | - | Search recency filter |

`COUNCIL_MAX_TOKENS`, `COUNCIL_MAX_RETRIES`, `COUNCIL_RETRY_DELAY`, `COUNCIL_CACHE_TTL`, `COUNCIL_AVAILABILITY_TTL`, `COUNCIL_MAX_JOBS` and `COUNCIL_ATTENTION_THRESHOLD` take a whole number: 1 to 18 digits and nothing else, read in base 10. An empty one takes the default. Each reaches bash arithmetic, which evaluates a value as an expression, so `whole_number_setting` (`lib/count.sh`) checks it before any arithmetic reads it, and any other value stops the run, the seat or the `--async` launch with an error naming the setting. Most libraries check theirs when they load; `jobs_prune` and the start of `--async` check `COUNCIL_MAX_JOBS`, so the stop gate, `--jobs`, `--result` and `--cancel` never read it. The stop gate allows the stop on such a `COUNCIL_TIMEOUT`.
