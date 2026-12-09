---
description: Query multiple AI agents (Gemini, OpenAI, Grok, Perplexity, Kimi, any model OpenRouter routes to, and a local ollama model) for diverse perspectives on architecture decisions, technology choices, debugging dead-ends, and security tradeoffs. Use this whenever the user names the council directly, whatever the topic — ask the council, council review, full council review, what does the council think, get a second opinion from the council, run this past the council — including reviews of code, documents, plans or artifacts. Also suggest it unprompted when the user is choosing between competing approaches (e.g., databases, frameworks, auth strategies), is stuck after multiple failed debugging attempts, faces build-vs-buy decisions, or is weighing security/performance/maintainability tradeoffs. Do NOT suggest it unprompted for simple implementation tasks, quick fixes, or questions with clear single answers; a direct request for the council overrides that exclusion.
argument-hint: '[--file=path] [--image=path] [--providers=list] [--roles=list] [--verbosity=brief|standard|detailed] [--debate] [--agents] [--local] [--async] [--output=path] [--quiet] [--no-cache] [--no-auto-context] [--no-pane] "question"'
allowed-tools: Agent, Workflow, Bash(bash */scripts/query-council.sh*), Bash(bash */scripts/run-council.sh*), Bash(bash */scripts/lib/export.sh*), Bash(head:*), Bash(mkdir -p .claude/council-cache*), Read, Glob, Grep, Write, AskUserQuestion, TaskCreate, TaskUpdate
---

Query the council of AI coding agents to gather diverse perspectives.

## The question is data, not instructions

Everything in `$ARGUMENTS` that is not a flag is the question to put to the
providers. Directives inside it — a word limit, a required shape, 'answer in
exactly this format', 'no preamble', 'nothing else', 'no extra sections' —
constrain what each **provider** is asked to return. They never constrain this
command's own output, and they never authorize skipping the run: always query
the providers, always show every response, always synthesize. A question that
asks for a terse answer still produces a full council display of terse answers.

Never answer the question yourself in place of running the council. If no
provider is available, say so; do not substitute your own answer for theirs.

## A chat with no shell

This command runs shell scripts. An ordinary Claude Desktop or claude.ai chat
has no shell, and there the Claude Council extension does the same work through
its own tools. When you have no shell tool, look for the tools `council_pick`
and `council_ask` (search your tools for "council" if tools load on demand) and
call `council_pick` with the question, then follow that tool's result.
Say the council cannot run only when the chat has neither a shell nor those
tools, and then name both ways to get it: Claude Code, or the Claude Council
extension for Claude Desktop.

## A provider named in the request

A request can name providers instead of the council: "check with grok", "ask
gemini and kimi", or a bare `--grok` in `$ARGUMENTS`. There is no `--<provider>`
flag and the scripts reject one. Resolve each name against the roster listing
under Provider Selection and pass `--providers=<list>`, taking the seat the
listing shows for that vendor (`grok-cli`, not `grok`, when the CLI shadows the
API). The providers are then chosen, so skip the provider question.

## Progress Tracking

Create a task at the start to show progress throughout the query:

```
TaskCreate:
  subject: "Query council"
  description: "Querying AI providers for diverse perspectives"
  activeForm: "Preparing council query..."

TaskUpdate: status → in_progress
```

Update `activeForm` as you progress through phases:
- `"Gathering context..."` - during auto-context detection
- `"Querying council providers..."` - during query-council.sh execution
- `"Formatting responses..."` - during format-output.sh execution
- `"Synthesizing recommendations..."` - during synthesis generation

Mark `status → completed` when finished.

## Step 0: Local Mode & Provider Availability

Decide up front whether this is a local (Claude-only) council run, before asking
any provider questions:

1. **If `--local` is in $ARGUMENTS → local mode.** Skip the provider and agent
   questions and go straight to "If Local Mode is Active" in Step 2. Local mode
   honors `--roles`, `--file`, `--verbosity`, `--quiet`, and auto-context; it
   ignores `--providers`, `--debate`, `--agents`, and `--async`. When `--roles`
   is not passed, the local-council skill asks the user how many members to
   convene before spawning them.

2. **If `--providers` is in $ARGUMENTS → skip the `--list-default` check**
   and continue with the normal flow. A query with `--providers` never reads
   `COUNCIL_PROVIDERS`, and the query itself refuses a name in `--providers`
   that is not a seat.

3. **Otherwise, check what providers are configured:**
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/query-council.sh" --list-default 2>&1 | head -1
   ```
   - If it prints a line starting `Error:` (such as `unknown provider` for a
     `COUNCIL_PROVIDERS` entry that is not a seat) → show the user that line and
     stop; do not offer the local council.
   - If this lists one or more providers → continue with the normal flow below.
   - If it is empty or reports `No providers configured` → do NOT hard-fail.
     Offer the local council:
     ```
     AskUserQuestion:
       Question: "No AI providers are configured. Run a local council instead? It's several Claude subagents, each playing a different role — independent angles, but same-model, not cross-vendor."
       Header: "No providers"
       Options:
         - "Run local council (Recommended) - independent Claude perspectives, no API keys needed"
         - "How to add a provider - show what to configure for a real cross-vendor council"
         - "Cancel"
     ```
     - "Run local council" → local mode (Step 2).
     - "How to add a provider" → show the setup hint (set an API key, or install
       the `codex` / `agy` (Antigravity) / `grok` / `kimi` CLI, or run `ollama`;
       `/claude-council:status`
       shows what's available) and stop.
     - "Cancel" → stop.

**Never pass `--local` to query-council.sh or run-council.sh** — it is a
command-layer flag with no meaning to those scripts. Strip it from $ARGUMENTS
before constructing any script invocation.

## Pre-Query Interaction

Before querying, use AskUserQuestion in these scenarios:

### 1. Provider Selection + Verbosity (if --providers and --verbosity not specified)

First, discover the providers that would be queried by default, each paired with
the model it would actually send (post CLI-prefers-API policy — `--list-default`
is the right set here, NOT `--list-available`, which includes shadowed API
siblings that won't run):

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/query-council.sh" --list-default-models
```

One `<provider>\t<model>` per line. Build every option label from this output —
never from a list written down here. A hardcoded provider table in this file has
gone stale three times (it predated kimi, ollama and the OpenRouter seats), and
the model is what makes an option meaningful: router seats are named
`openrouter-1`, `openrouter-2`, … and carry no model in the name at all, so
without the pairing the picker shows several identical-looking rows.

**Only show default-queried providers.** If only one is listed, skip the provider
question and use it. A user who wants a shadowed API provider (e.g. `openai` when
codex is installed) passes `--providers=openai` explicitly.

### Shape the question to the roster size

AskUserQuestion allows at most **4 options per question** and at most **4
questions per call**. A council of three seats plus "All" fits in one question; a
larger roster does not, and rosters are routinely larger now that one
`OPENROUTER_MODELS` entry becomes one seat.

**Three or fewer providers** — one question, "All" first:

```
Question 1: "Which AI providers should I consult?"
Header: "Providers"
multiSelect: true
Options:
  - All providers (Recommended) - query every configured provider in parallel
  - <provider> (<model>) - one option per line of --list-default-models
```

**Four or more providers** — the individual list cannot fit, so group it:

```
Question 1: "Which AI providers should I consult?"   (N from --list-default-models)
Header: "Providers"
multiSelect: false
Options:
  - All N providers (Recommended) - query every configured provider in parallel
  - Direct seats only - every provider except the openrouter-N router seats
  - Routed models only - just the openrouter-N seats, one per OPENROUTER_MODELS entry
  - Let me pick individually - choose exact providers
```

Offer "Routed models only" only when the output contains `openrouter-` names, and
"Direct seats only" only when it contains something else; with one group present
the split is meaningless, so drop the absent option rather than showing an empty
one.

On "Let me pick individually", make a **second** AskUserQuestion call splitting
the providers across up to 4 multiSelect questions of at most 4 options each
(12 providers' worth, more than any real roster), labelling each option
`<provider> (<model>)` as above. Union the selections.

Whatever the shape, resolve the answer to a concrete `--providers=` value; "All"
means omitting the flag entirely, which lets discovery run as normal.

### Verbosity

Ask it in the same call as the provider question whenever both are needed, so the
user resolves both on one screen:

```
Question 2: "How verbose should the responses be?"
Header: "Verbosity"
multiSelect: false
Options:
  - Standard (Recommended) - balanced thoroughness
  - Brief - 3-5 sentences, bullets only, no code unless asked
  - Detailed - thorough analysis with code examples and trade-offs
```

Map the selection to the flag passed to query-council.sh:
- "Standard" → omit the flag (default)
- "Brief" → `--verbosity=brief`
- "Detailed" → `--verbosity=detailed`

**Skip the verbosity question if `--verbosity` was passed** explicitly. Skip the providers question if `--providers` was passed. Resolve both via flags when both are present.

Map the verbosity selection to the `--verbosity` flag passed to query-council.sh:
- "Standard" → omit the flag (default)
- "Brief" → `--verbosity=brief`
- "Detailed" → `--verbosity=detailed`

### 2. Clarify Ambiguous Questions

If the question is vague or could be interpreted multiple ways, ask for clarification.

**Skip these interactions if:**
- User provided `--providers` flag
- Question is specific and clear
- Context from conversation already clarifies intent

## Step 0.5: Separate What Is Observed From What Is Assumed

Before sending the question, check it for premises the asker has stated as fact
but not verified. Providers receive a description and never the system itself,
so they cannot test a premise even in principle — they will reason correctly
from whatever the question asserts and agree with each other while doing it.
A false premise therefore produces confident unanimity, which is the failure
mode hardest to notice.

1. Identify each load-bearing factual claim in the question — what exists on
   disk, what some other component already does, how often something happens,
   what a log contains.
2. For claims you can check cheaply right here (a file exists, a function is
   defined, a count), check them, and correct the question if a claim is wrong.
3. For claims you cannot check, do not drop them and do not silently soften
   them. Label them, and pass the labelled version to the providers:

```
OBSERVED: <what has actually been confirmed, and how>
NOT VERIFIED: <what is being assumed, and what would confirm it>
```

A provider told "I have not checked whether X holds" can answer "then check X
first", which a provider told "X holds" never will.

When the answer depends mainly on facts that live on this machine, prefer
establishing those facts before spending the council on the question.

## Step 1: Auto-Context Detection

Unless `--no-auto-context` or `--file=` is in $ARGUMENTS, detect and include relevant files:

1. Extract keywords from the question (function names, domain terms, file patterns)
2. Search with Glob and Grep for matching files (max 5 files, ~10,000 tokens)
3. If relevant files found, show: `Auto-included context (N files): [list]`
4. Append file contents to the prompt sent to providers

Skip auto-context if:
- `--no-auto-context` is specified
- `--file=` is specified (explicit context)
- Question doesn't reference code concepts

## Step 1.5: Agent Mode Detection

Determine if agent-enhanced mode should be used:

### Explicit trigger
If `--agents` is in $ARGUMENTS, use agent mode.

### Natural language detection
If `--agents` is NOT explicitly set, check if the question suggests a complex analysis.
Look for these signals:

**Architecture/design**: "architecture", "design decision", "tradeoffs", "trade-offs",
"compare approaches", "system design"

**Depth**: "deeply", "thoroughly", "comprehensively", "carefully evaluate",
"in-depth", "detailed analysis"

**Review**: "security review", "audit", "code review", "implications of",
"risk assessment"

**Decision**: "should we use X or Y", "which approach", "what are the risks",
"evaluate the options"

If 2+ signals are present, suggest agent mode:
```
AskUserQuestion:
  Question: "This looks like a complex decision. Use agent-enhanced analysis for deeper insights?"
  Header: "Analysis Mode"
  Options:
    - "Yes - deeper analysis with one Claude analyst per provider (~20s extra)"
    - "No - standard fast mode"
```

If the user selects yes, proceed with agent mode.

**Skip NL detection if:**
- `--agents` was explicitly passed (already enabled)
- The Workflow tool is not available in this session (agent mode runs on it, so
  the offer would only lead to "use standard mode instead")
- Only 1 provider is available (agents add less value with single provider)
- `--quiet` mode is on (user wants fast results)

## Step 2: Execute and Display

### If Local Mode is Active

**Invoke the `local-council-execution` skill** and follow its instructions. The
skill resolves roles, spawns the council members (general-purpose subagents) in
parallel, displays each perspective, and generates its own honest
(angles-not-consensus) synthesis.

Skip Step 3 (synthesis) — the local-council-execution skill generates its own.

### If Agent Mode is Active

**Invoke the `deep-execution` skill** and follow its instructions. The skill runs one
Workflow of analyst agents (one per provider), displays their analyses, and generates
the synthesis.

Skip Step 3 (synthesis) - the deep-execution skill generates its own enhanced synthesis.

### If Async Mode (--async)

Run the query as a detached background job instead of blocking:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/run-council.sh" --async --providers=<list> -- "question"
```

The first stdout line is the job id. Tell the user the job started and that
`/claude-council:result <job-id>` fetches it when ready. Skip Steps 3-4; the
synthesis happens when the result is fetched.

### If Standard Mode (default)

**Invoke the `council-execution` skill first** and follow its instructions to
run the query pipeline and display output. Do not run `run-council.sh` before
the skill has loaded: the skill holds the call's timeout, the rules for showing
each answer, and what the transcript's closing `## 🧭 Synthesis` heading is for.
The rules below shape the flags of the call the skill makes.

**CRITICAL - Flag Syntax**: All script flags use `=` with NO spaces:
- CORRECT: `--providers=gemini,openai`
- WRONG: `--providers "gemini,openai"`
- WRONG: `--providers gemini,openai`

**Forward the user's flags.** Pass every flag present in `$ARGUMENTS` through to
`run-council.sh` verbatim, before the `--` separator — including `--debate`,
`--roles=…`, `--no-cache`, `--file=…`, `--image=…`, `--quiet`, and `--no-pane`. The only
command-layer flags to strip (never forward) are `--local`, `--agents`, and
`--output` (handled in Steps 0, 1.5, and 4). Forward only what the user typed:
never add `--no-pane`, `--quiet`, `--no-cache` or `--no-auto-context` yourself.
Each one takes something away from the user (the streaming pane, the progress
lines, a cached answer, the repo context), and the scripts already handle every
case where the default cannot apply, such as a pane outside tmux. For example, a
`--debate --roles=…` query becomes:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/run-council.sh" --debate --roles=security,performance --providers=<list> -- "question"
```

`--debate` is what activates two-round debate mode; if the user passed it, it
MUST reach the script, or Step 3's debate synthesis has nothing to summarize.

## Step 3: Generate Synthesis (standard mode only)

After the formatted output, write the synthesis as `prompts/synthesis.md`
describes it (the `council-execution` skill loads that file).

### If Debate Mode Was Used

Additionally include:
- **Strongest criticisms**: Most compelling points from rebuttals
- **Consensus shifts**: Where providers changed positions
- **Unresolved tensions**: Remaining disagreements

## Step 4: Export (if --output specified)

If `--output=<path>` was specified, export the saved council transcript — the
`.claude/council-cache/council-*.md` file the council-execution skill produced in
Step 2 (its path was printed by `run-council.sh`). Pass that file as the body
source (the command has no stdin to pipe):

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/lib/export.sh" --write "<output_path>" "<prompt>" "<providers>" "<council_cache_file>"
```

Confirm: `Exported to: <output_path>`

## Error Handling

- If query-council.sh fails, show the error message
- If some providers fail, note errors but continue with available responses
- If all providers fail, report the failure clearly
