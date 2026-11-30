// ABOUTME: Hooks module that draws a council run's progress and answers in a Claude Code pane
// ABOUTME: Polls the watch dir run-council.sh writes when COUNCIL_MOD_PANE_DIR is exported
import { atom, read, update } from 'claude-code'
import type { Elements, EngineInterface, Register, RenderChildren, Timer } from 'claude-code'
import {
  applyAnswer, avoidList, promptBand, checkLine, CONFIG_FILE, decide, onCadence, FRESH_SESSION, mergeMemory, parseConfig, parseMemory, parseRunResult, pressed, settle, STORE_KEY, tellClaudeDraft, typedPast,
  addedTokens, bumped, COMMAND as HEADS_UP_COMMAND, COUNTS_KEY, TOKENS_KEY, parseTokens, headsUpCommand, INTRO_KEY as HEADS_UP_INTRO_KEY, introTail, parseCounts, headsUpStatus, statusText, withEnabled, type Counts, type HeadsUpStatus,
  seatsFromDiscovery, seatOptions, seatFromAnswer, everyFromAnswer, SCOPE, SCOPE_QUESTION, SEAT_QUESTION, EVERY_QUESTION, EVERY_LABELS, receiptLine, modelFile, type HeadsUpConfig, modelOptions, modelFromAnswer, effortOptions, effortFromAnswer, MODEL_QUESTION, EFFORT_QUESTION, type SeatPick,
  tagMark, toastLine, type Answer, type BandView, type Memory, type RunResult,
  EMPTY_MEMORY, acknowledgePause, countedAs, pausedLine, storedSession,
} from './heads-up'
import type { Note, Paused, Session } from '../types'
import { decideHost, HOST_LABELS, HOST_QUESTION, HOST_STORE_KEY, hostFrom, hostRowLabel, isCouncilRun, paneCommand, type HostSetting, type PaneHost } from './host'
import { abandonedNotice, FINISH_NOTICE_MS, finishNotice, jobOutcome, noticeIsLive, reopenReply, runPid, wakePrompt, type FinishNotice, progressBand } from './notices'
import { paneOptions, type PaneOptions } from './options'
import { storedValues, type StoredValue, type StoredVariable } from './stored-variables'
import { parseRetryOffer, retrySection, type RetryOffer, type RetrySection } from './retry'
import { readText, readView, type Files } from './snapshot'
import { askableSeats, type Askable, choiceRequest, confirmOutcome, confirmQuestion, councilArgs, councilResult, KEEP_LABEL, missingChoices, seatsFromList, SEND_LABEL, TOOL_DESCRIPTION, TOOL_NAME, TOOL_SCHEMA } from './tool'
import { extractSynthesis } from './synthesis'
import { fitTables } from './tables'
import { ACTION_COLUMNS, isMoving, markdownBlocks, paneSections, queryingSince, seatFolds, seatsToCancel, unseenRun, type RunView, type Section } from './view'
import { COLOR, FILL } from './theme'
import { barParts } from './bar'
import { parseCatalog } from './catalog'

const PANE_ID = 'council'
const REOPEN_COMMAND = 'council-pane'
const RUN_TIMEOUT_MS = 600_000
const POLL_MS = 500
// Ten frames a second: the band's and the live seats' sweeps and clocks.
const FRAME_MS = 100
// The worker records its result seconds after .done; a worker killed outright
// leaves its record at running, so the wait for it ends.
const WAKE_WAIT_MS = 120_000
// How often a run still going is asked whether its process is alive.
const PID_CHECK_MS = 5_000
// The store keys a specialists feature once kept; its records are removed at
// session start until none is left, then this list can go.
const SPECIALIST_STORE_KEYS = ['specialist-runs', 'specialists-latest', 'specialists-intro-shown']
// Every colour comes from theme.ts; DESIGN.md says which one serves what.
// A section header's mark: open shows its text, closed only the header.
const OPEN_MARK = '\u25be'
const CLOSED_MARK = '\u25b8'
// A seat row's first cell, in the vendor's colour: identity without a fill.
const EDGE_MARK = '\u258c'
// The council's mark at the head of every band, before its name.
const BAND_MARK = '\u25c6'

// A button's label as the claude-bloodhounds and workhorses mods write theirs.
const capitalized = (word: string) => word.charAt(0).toUpperCase() + word.slice(1)

// A bar in its colour on a grey track, as the workhorses band draws its own.
function barText(ui: Pick<Elements['terminal'], 'Text'>, drawn: string, color: string) {
  return (
    <ui.Text>
      {barParts(drawn).map((part, at) => <ui.Text key={`bar:${at}`} color={part.track ? COLOR.rule : color}>{part.text}</ui.Text>)}
    </ui.Text>
  )
}

// A button in Claude Code's blue, as the claude-bloodhounds mod draws its own.
// The terminal draws it plain, its brackets in the blue with the label;
// another surface draws its own button. It has no hotkey, since a plain
// Button draws its key before the label: a click presses it, or Enter once
// ctrl+x tab and Tab have brought the focus to it (Alex, 2026-11-30).
function actionButton(
  ui: Pick<Elements['terminal'], 'Button' | 'Text'>,
  surface: string,
  { key, label, onPress }: { key: string; label: string; onPress: () => void },
) {
  if (surface !== 'terminal') return <ui.Button key={key} label={label} onPress={onPress} />
  return (
    <ui.Button key={key} label={label} plain onPress={onPress}>
      <ui.Text color={COLOR.action}>{`[ ${label} ]`}</ui.Text>
    </ui.Button>
  )
}
// The heads-up runner forks and returns its pid; anything slower is a fault.
const HEADS_UP_LAUNCH_MS = 10_000
// A seat question reads the provider scripts and a config file or two.
const SEAT_INFO_MS = 15_000

// The heads-up side-check's session state is the host's (its contract is
// types/index.d.ts), so a hot reload keeps a check in flight and a note on
// screen; the band reads it while drawing.
const HEADS_UP = { plugin: 'claude-council', key: 'headsUp' } as const
const headsUp = atom(HEADS_UP, FRESH_SESSION)

// The heads-up session, every field present however it was stored. Read while
// a ui.render hook draws, it subscribes the drawing to the session's changes.
async function readSession($: EngineInterface): Promise<Session> {
  return storedSession(await read($, headsUp))
}

// Writes CHANGE of the heads-up session, read with every field present, and
// resolves what it wrote.
async function updateSession($: EngineInterface, change: (s: Session) => Session): Promise<Session> {
  return storedSession(await update($, headsUp, s => change(storedSession(s))))
}

type PaneState = {
  root: string
  runDir?: string
  view?: RunView
  drawn: string
  isPolling: boolean
  shown: Set<string>
  lastError: string
  pidCheckedAtMs: number
  // When the heads-up check's worker was last asked whether it is alive.
  headsUpCheckedAtMs: number
  // The heads-up's own poll, from a launch until the check settles and its failure notice is gone.
  headsUpTimer?: Timer
  isPollingHeadsUp: boolean
  // The last config problem logged, so a broken file is reported once.
  headsUpProblem: string
  // The last heads-up failure logged (see logFailure).
  lastFailure: string
  // The intro tail on the prompt hint; '' once typed past, turned on, or never due.
  headsUpTip: string
  // A model request is in flight: a command's text reply waits for the turn, a toast does not.
  turnInFlight: boolean
  // The last check that found nothing, on the prompt hint until a keystroke or the next check.
  headsUpReceipt: string
  // The last skipped check logged; the same reason on the next cadence point is not logged again.
  headsUpSkipped: string
  // The last check that failed, drawn in red above the prompt for a while; the transcript keeps the reason.
  headsUpFailure?: FinishNotice
  // The note whose Turn off was pressed once; the second press turns the check off for this project.
  headsUpTurnOffArmed: string
  pendingWake?: { prompt: string; jobFile: string; untilMs: number }
  retry?: { offer: RetryOffer; seenAtMs: number }
  retryShown?: RetrySection
  synthesis?: string
  finished?: FinishNotice
  frame: number
  nowMs: number
  queryingSinceMs: Record<string, number>
  // The sections the person closed, by their fold; each run starts with all open.
  closed: Set<string>
  // When the pane picked the live run up; the progress band's clock.
  runStartedMs?: number
  // True once the live run was told its pane is on screen.
  saidShown?: boolean
  // Each section's Markdown blocks, for the text they were cut from: a frame
  // redraws the tree, not the markdown.
  fitted: Map<string, { text: string; blocks: string[] }>
  // Each answer as rewritten for the pane's width (wide tables as records),
  // for the width it was rewritten at: a resize starts it over.
  tableFit: { columns: number; byText: Map<string, string> }
}

// The engine refuses $.fs passed as a value, so the snapshot reader gets the
// three calls it needs spelled out.
function files($: EngineInterface): Files {
  return {
    exists: path => $.fs.exists(path),
    read: path => $.fs.read(path),
    list: dir => $.fs.list(dir),
  }
}

// The model and effort lists come from Codex itself; a failure is kept as the
// catalog's error, never an empty list.
async function readCatalog($: EngineInterface) {
  const run = await $.process.run(['codex', 'debug', 'models'], { timeoutMs: 15_000 })
    .catch((err: unknown) => ({ exitCode: 127, stdout: '', stderr: String(err) }))
  return parseCatalog(run)
}

// The engine's own dialogs: scope, seat, cadence, then the seat's model and,
// for codex, its effort. The file is
// written first; "every project" then sets the /config row, which reloads
// this module, so the status that follows may not print.
// The setup dialog's outcome: a reply to print, or the file written and
// whether the /config row for every project still has to be switched on. The
// hook makes that settings call itself: the directory reads a config.set only
// when it sits in the hook with its own engine and a fixed key.
type SetupOutcome = { readonly text: string } | { readonly turnRowOn: boolean }

async function setupHeadsUp($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<SetupOutcome> {
  const ask = (question: string, options: string[]) => $.ui.ask(question, { header: 'Heads-up', options }).catch(() => undefined)
  const closed = { text: 'Setup closed; nothing changed.' }
  const scope = await ask(SCOPE_QUESTION, [SCOPE.project, SCOPE.all, SCOPE.off])
  if (scope === undefined) return closed
  const file = await headsUpFile($)
  if (scope === SCOPE.off) {
    await $.fs.write(file.path, withEnabled(file.text, false))
    return { turnRowOn: false }
  }
  if (scope !== SCOPE.project && scope !== SCOPE.all) return { text: `Setup closed: ${JSON.stringify(scope)} is not one of the choices; nothing changed.` }
  // The council's own discovery, so the seats offered are the ones this machine can run.
  const discovered = await seatInfo($, 'discover')
  if (discovered.exitCode !== 0) return { text: `Setup closed: seat discovery exited ${discovered.exitCode}: ${discovered.stderr.trim()}; nothing changed.` }
  const seatAnswer = await ask(SEAT_QUESTION, seatOptions(seatsFromDiscovery(discovered.stdout)))
  if (seatAnswer === undefined) return closed
  const everyAnswer = await ask(EVERY_QUESTION, [...EVERY_LABELS])
  if (everyAnswer === undefined) return closed
  const chosen = seatFromAnswer(seatAnswer)
  if ('why' in chosen) return { text: `Setup closed: ${chosen.why}; nothing changed.` }
  const { seat } = chosen
  const unknown = await notASeat($, seat)
  if (unknown !== undefined) return { text: `Setup closed: ${unknown}; nothing changed.` }
  const every = everyFromAnswer(everyAnswer)
  if ('why' in every) return { text: `Setup closed: ${every.why}; nothing changed.` }
  // The seat's model; codex also takes an effort, from its own catalog.
  const lookup = await seatInfo($, 'model', seat)
  if (lookup.exitCode !== 0) return { text: `Setup closed: reading ${seat}'s model exited ${lookup.exitCode}: ${lookup.stderr.trim()}; nothing changed.` }
  const current = lookup.stdout.trim()
  const catalog = seat === 'codex' ? await readCatalog($) : undefined
  const slugs = catalog !== undefined && 'models' in catalog ? catalog.models.filter(m => m.listed).map(m => m.slug) : undefined
  const modelAnswer = await ask(MODEL_QUESTION(seat), modelOptions(current, slugs))
  if (modelAnswer === undefined) return closed
  const model = modelFromAnswer(modelAnswer)
  let pick: SeatPick = model === undefined ? {} : { model }
  if (seat === 'codex' && catalog !== undefined && 'models' in catalog) {
    const entry = catalog.models.find(m => m.slug === (model ?? current))
    const effortAnswer = await ask(EFFORT_QUESTION, effortOptions(entry?.efforts ?? [], entry?.defaultEffort ?? ''))
    if (effortAnswer === undefined) return closed
    const effort = effortFromAnswer(effortAnswer)
    if ('why' in effort) return { text: `Setup closed: ${effort.why}; nothing changed.` }
    if (effort.effort !== undefined) pick = { ...pick, effort: effort.effort }
  }
  // "Keep <current>" with no effort is no pick at all: the file's own model
  // stays, and withEnabled drops it only when the seat changed.
  await $.fs.write(file.path, withEnabled(file.text, scope === SCOPE.project ? true : undefined, seat, every.every, Object.keys(pick).length === 0 ? undefined : pick))
  state.headsUpTip = ''
  return { turnRowOn: scope === SCOPE.all && !settings.headsUp }
}

// What /heads-up status prints, from the project file as it stands.
async function readHeadsUpStatus($: EngineInterface, rowOn: boolean): Promise<HeadsUpStatus> {
  const { text } = await headsUpFile($)
  return headsUpStatus(parseConfig(text, rowOn), rowOn, text, parseCounts(await $.store.get(COUNTS_KEY)), parseTokens(await $.store.get(TOKENS_KEY)), (await readSession($)).paused)
}

// The status as the command's reply; mid-turn the reply waits for the turn to
// end, so a toast carries its one-line form at once.
async function headsUpReply($: EngineInterface, state: PaneState, rowOn: boolean): Promise<string> {
  const status = await readHeadsUpStatus($, rowOn)
  if (state.turnInFlight) $.ui.toast(toastLine(status), { timeoutMs: 8000 })
  return statusText(status)
}

// Once per install, while the check is off: the store flag is shared by every session.
async function introduceHeadsUp($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<void> {
  const intro = introTail({ shown: (await $.store.get(HEADS_UP_INTRO_KEY)) === true, enabled: (await readHeadsUpConfig($, state, settings)).enabled })
  if (intro.tail !== undefined) {
    state.headsUpTip = intro.tail
    $.ui.invalidate('ui.render')
  }
  if (intro.markShown) await $.store.set(HEADS_UP_INTRO_KEY, true)
}

// Submits the wake prompt once the job's record says completed. A job that
// failed, or whose record never settles, wakes nobody: the prompt would send
// the model to fetch a result that is not there.
async function wakeWhenFetchable($: EngineInterface, state: PaneState): Promise<void> {
  const pending = state.pendingWake
  if (!pending) return
  const outcome = jobOutcome(await readText(files($), pending.jobFile))
  if (outcome === 'running' && (await $.clock.now()) < pending.untilMs) return
  state.pendingWake = undefined
  if (outcome === 'completed') await $.prompt.submit({ text: pending.prompt })
  else $.ui.log(`council job record ${pending.jobFile} did not complete (${outcome}); no wake prompt sent`)
}

// .done comes from the run's EXIT trap, which a SIGKILL skips. A run whose
// process is gone and that left no .done will never write one; without this
// the pane would follow it for the rest of the session and see no later run.
// lastCheck: which clock throttles the check, so the council run and the
// heads-up worker are each asked at the pid cadence.
async function runHasDied($: EngineInterface, state: PaneState, runDir: string, now: number, lastCheck: 'pidCheckedAtMs' | 'headsUpCheckedAtMs' = 'pidCheckedAtMs'): Promise<boolean> {
  if (now - state[lastCheck] < PID_CHECK_MS) return false
  state[lastCheck] = now
  const pid = runPid(await readText(files($), `${runDir}/pid`))
  if (!pid) return false
  const alive = await $.process.run(['kill', '-0', pid])
  if (alive.exitCode === 0) return false
  // The trap writes .done and then the process goes: look once more, so a run
  // that ended normally between the two reads is not called dead.
  return !(await $.fs.exists(`${runDir}/.done`))
}

async function poll($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<void> {
  // Temp cleaners remove the root under a long session; runs find it again
  // only if it exists, so it is put back rather than reported.
  if (!(await $.fs.exists(state.root))) {
    await $.fs.write(`${state.root}/.keep`, '')
    state.runDir = undefined
    return
  }
  const now = await $.clock.now()
  state.nowMs = now
  if (state.finished && !noticeIsLive(state.finished, now)) {
    state.finished = undefined
    $.ui.invalidate('ui.render')
  }
  if (state.pendingWake) await wakeWhenFetchable($, state)
  if (!state.runDir) {
    const name = unseenRun(await $.fs.list(state.root), state.shown)
    if (!name) return
    state.shown.add(name)
    state.runDir = `${state.root}/${name}`
    state.synthesis = undefined
    state.finished = undefined
    state.queryingSinceMs = {}
    state.closed = new Set()
    state.runStartedMs = now
    state.fitted.clear()
    state.saidShown = false
    await $.ui.open({ id: PANE_ID, title: 'Council' })
  }
  const runDir = state.runDir
  await sayShown($, state, runDir)
  state.view = await readView(files($), runDir)
  state.queryingSinceMs = queryingSince(state.queryingSinceMs, state.view.providers, now)
  state.view.queryingSinceMs = state.queryingSinceMs
  if (state.synthesis) state.view.synthesis = state.synthesis
  // The run waits on its offer for a window of seconds; the offer file going
  // away (accepted, declined or expired) withdraws the buttons.
  const offer = parseRetryOffer(await readText(files($), `${runDir}/retry-offer`))
  if (!offer) state.retry = undefined
  else if (!state.retry) state.retry = { offer, seenAtMs: now }
  state.retryShown = state.retry ? retrySection(state.retry.offer, state.retry.seenAtMs, now) : undefined
  const text = JSON.stringify([state.view, state.retryShown])
  if (text !== state.drawn) {
    state.drawn = text
    $.ui.invalidate('ui.render')
  }
  const hasDied = !state.view.isDone && (await runHasDied($, state, runDir, now))
  // A dead run is drawn as over: the clocks stop and the summary leads.
  if (hasDied) state.view = { ...state.view, isDone: true }
  // The run is over once .done lands: its dir is removed so the next run is
  // picked up, and the pane keeps the last view until the person closes it.
  if (state.view.isDone) {
    // A toast is one unstyled line for four seconds, easy to miss under a
    // streaming reply; the band holds the notice where the offer was.
    // The run's dir is visible before the run writes its job files, so they
    // are read now, when they are certain to be there.
    const jobId = (await readText(files($), `${runDir}/job-id`)).trim()
    const notice = hasDied ? abandonedNotice(state.view, jobId) : finishNotice(state.view, jobId)
    state.finished = { text: notice, untilMs: now + FINISH_NOTICE_MS, isFailure: hasDied }
    $.ui.invalidate('ui.render')
    // .done lands before the worker records where the result is, so the wake
    // waits for the job record to say the result can be fetched.
    const wake = settings.wakesOnAsyncDone && !hasDied ? wakePrompt(jobId) : undefined
    const jobFile = (await readText(files($), `${runDir}/job-file`)).trim()
    if (wake && jobFile) state.pendingWake = { prompt: wake, jobFile, untilMs: now + WAKE_WAIT_MS }
    await $.process.run(['rm', '-rf', runDir])
    state.runDir = undefined
    state.retry = undefined
    state.retryShown = undefined
  }
}

// Tells the run its answers can be read in the pane, by the `shown` file the
// run looks for before it lets the chat skip them. An open pane can wait
// undrawn (a narrow terminal, no surface attached) or sit behind another tab,
// so the engine's record is asked on each poll until it says drawn.
async function sayShown($: EngineInterface, state: PaneState, runDir: string): Promise<void> {
  if (state.saidShown) return
  const isDrawn = (await $.ui.panes()).some(pane => pane.id === PANE_ID && pane.isPlaced && pane.isShown)
  if (!isDrawn) return
  await $.fs.write(`${runDir}/shown`, '')
  state.saidShown = true
}

// Advances the band's and the live seats' sweeps and the clock the elapsed
// times read, only while the run is moving; an idle pane costs no redraws.
async function animate($: EngineInterface, state: PaneState): Promise<void> {
  const view = state.view
  if (!view || !isMoving(view)) return
  state.frame += 1
  state.nowMs = await $.clock.now()
  $.ui.invalidate('ui.render')
}

// Settles where this run's pane goes, asking once when the setting says ask
// and nothing is remembered. A dismissed dialog or a headless run stores
// nothing and the pane is drawn here, so the question comes back.
async function paneHost($: EngineInterface, setting: HostSetting): Promise<PaneHost> {
  const remembered = hostFrom(await $.store.get(HOST_STORE_KEY))
  const decided = decideHost({ setting, remembered, isInTmux: Boolean(await $.env.get('TMUX')) })
  if (decided !== 'ask') return decided
  let asked: PaneHost | undefined
  try {
    asked = hostFrom(await $.ui.ask(HOST_QUESTION, { header: 'Council pane', options: [HOST_LABELS.mod, HOST_LABELS.tmux] }))
  } catch {
    asked = undefined
  }
  if (asked) await $.store.set(HOST_STORE_KEY, asked)
  return asked ?? 'mod'
}

// Points the next run at this mod's pane or away from it; a Bash child reads
// the variable when it starts, so this runs just before one does.
// The watch root and the two timers start with the first council run, not the
// session: a session that never convenes the council pays no polling and
// leaves no directory behind.
async function watchRoot($: EngineInterface): Promise<string> {
  const tmp = ((await $.env.get('TMPDIR')) ?? '/tmp').replace(/\/+$/, '')
  return `${tmp}/council-mod.${await $.session.id()}`
}

async function startWatching($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<void> {
  if (state.root) return
  state.root = await watchRoot($)
  await $.fs.write(`${state.root}/.keep`, '')
  $.clock.every(FRAME_MS, () => { void animate($, state) })
  $.clock.every(POLL_MS, () => { void pollOnce($, state, settings) })
}

async function aimRun($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<void> {
  await startWatching($, state, settings)
  const host = await paneHost($, settings.host)
  await $.env.set('COUNCIL_MOD_PANE_DIR', host === 'mod' ? state.root : undefined)
}

// The engine accepts only a literal variable name, so each write is spelled
// out; a variable added to stored-variables.ts without a case fails to compile.
function setVariable($: EngineInterface, variable: StoredVariable, value: string): ReturnType<EngineInterface['env']['set']> {
  switch (variable) {
    case 'GEMINI_API_KEY': return $.env.set('GEMINI_API_KEY', value)
    case 'OPENAI_API_KEY': return $.env.set('OPENAI_API_KEY', value)
    case 'XAI_API_KEY': return $.env.set('XAI_API_KEY', value)
    case 'PERPLEXITY_API_KEY': return $.env.set('PERPLEXITY_API_KEY', value)
    case 'KIMI_API_KEY': return $.env.set('KIMI_API_KEY', value)
    case 'OPENROUTER_API_KEY': return $.env.set('OPENROUTER_API_KEY', value)
    case 'OPENROUTER_MODELS': return $.env.set('OPENROUTER_MODELS', value)
  }
}

// Set in this process, so every Bash command, hook and script started after
// inherits the stored value in place of the shell's; nothing is written to disk.
// A value that fails is logged and the rest still go on; the engine's text is
// not known to leave the value out, so the value is cut from it.
async function applyStoredValues($: EngineInterface, stored: readonly StoredValue[]): Promise<void> {
  for (const { variable, value } of stored) {
    try {
      const { deny } = await setVariable($, variable, value)
      if (deny) $.ui.log(`stored ${variable} not applied: ${deny.replaceAll(value, '<value>')}`)
    } catch (error) {
      $.ui.log(`stored ${variable} not applied: ${String(error).replaceAll(value, '<value>')}`)
    }
  }
}

// Logs a line once per distinct text: a condition that persists across polls or
// steps is told once, and told again when it changes or returns after clearing.
function logOnChange($: EngineInterface, state: PaneState, key: 'lastFailure' | 'lastError' | 'headsUpProblem' | 'headsUpSkipped', line: string): void {
  if (line !== '' && line !== state[key]) $.ui.log(line)
  state[key] = line
}

// A heads-up background failure is logged once per distinct message, never dropped.
async function logFailure($: EngineInterface, state: PaneState, work: () => Promise<void>): Promise<void> {
  try {
    await work()
    state.lastFailure = ''
  } catch (error) {
    logOnChange($, state, 'lastFailure', `heads-up: ${String(error)}`)
  }
}

async function pollOnce($: EngineInterface, state: PaneState, settings: PaneOptions): Promise<void> {
  if (state.isPolling) return
  state.isPolling = true
  try {
    await poll($, state, settings)
    state.lastError = ''
  } catch (error) {
    // The poll repeats twice a second: a failure that persists is logged once.
    logOnChange($, state, 'lastError', String(error))
  } finally {
    state.isPolling = false
  }
}

// Every session shares the heads-up memory: a write merges the lists with
// what another session wrote meanwhile and keeps this session's counters.
async function loadMemory($: EngineInterface): Promise<Memory> {
  return parseMemory(await $.store.get(STORE_KEY))
}

async function saveMemory($: EngineInterface, ours: Memory): Promise<void> {
  await $.store.set(STORE_KEY, mergeMemory(await loadMemory($), ours))
}

async function recordAnswer($: EngineInterface, topic: string, answer: Answer): Promise<void> {
  await saveMemory($, applyAnswer(await loadMemory($), topic, answer))
  await count($, answer === 'typed-past' ? 'typedPast' : answer === 'turn-off' ? 'turnOff' : answer)
}

// Read, add one, write: a count, never a lock (see Counts).
async function count($: EngineInterface, ...keys: (keyof Counts)[]): Promise<void> {
  await $.store.set(COUNTS_KEY, bumped(parseCounts(await $.store.get(COUNTS_KEY)), ...keys))
}

// Read, add the check's tokens, write: never a lock (see Tokens).
async function tallyTokens($: EngineInterface, result: RunResult): Promise<void> {
  await $.store.set(TOKENS_KEY, addedTokens(parseTokens(await $.store.get(TOKENS_KEY)), result))
}

// A finished check, launched or not: its outcome counted and its tokens added.
// The two touch different store keys, so neither waits on the other.
async function recordCheck($: EngineInterface, outcome: keyof Counts, result: RunResult): Promise<void> {
  await Promise.all([count($, outcome), tallyTokens($, result)])
}

// The runner's seat questions, answered by its shipped script with fixed
// subcommands, so the mod never hands bash an inline script.
function seatInfo($: EngineInterface, ...args: ['discover'] | ['model' | 'allowlisted', string]) {
  return $.process.run(['bash', `${$.plugin.root}/scripts/seat-info.sh`, ...args], { timeoutMs: SEAT_INFO_MS })
}

// The runner's own allowlist (a providers/<seat>.sh exists) decides what a
// seat is, so no second list lives here; the refusal names the real ones.
// Exit 1 is the refusal; any other failure is the check's own and says so.
async function notASeat($: EngineInterface, seat: string): Promise<string | undefined> {
  const ok = await seatInfo($, 'allowlisted', seat)
  if (ok.exitCode === 0) return undefined
  if (ok.exitCode !== 1) return `checking ${JSON.stringify(seat)} exited ${ok.exitCode}: ${ok.stderr.trim()}`
  return `${JSON.stringify(seat)} is not a council seat; one of ${(await providerScripts($)).join(', ')}`
}

// The runner's registry: one providers/<name>.sh per provider it can run.
async function providerScripts($: EngineInterface): Promise<string[]> {
  return (await $.fs.list(`${$.plugin.root}/scripts/providers`)).map(entry => entry.name).filter(name => name.endsWith('.sh')).map(name => name.slice(0, -3)).sort()
}

// The project file is the consent and the only switch; it is read at each
// step, so turning it on or off needs no reload. A broken file is logged once.
async function headsUpFile($: EngineInterface): Promise<{ path: string; text: string | undefined }> {
  const path = `${await $.session.cwd()}/${CONFIG_FILE}`
  return { path, text: (await $.fs.exists(path)) ? await $.fs.read(path) : undefined }
}

async function readHeadsUpConfig($: EngineInterface, state: PaneState, settings: PaneOptions) {
  const config = parseConfig((await headsUpFile($)).text, settings.headsUp)
  logOnChange($, state, 'headsUpProblem', config.enabled ? '' : config.problem ?? '')
  return config
}

// Writes the avoid list and forks the runner, which returns once its worker
// is detached; an exit that is not 0 leaves nothing behind and is reported.
async function launchHeadsUp($: EngineInterface, config: Extract<HeadsUpConfig, { enabled: true }>, runDir: string, avoidFile: string): Promise<void> {
  const args = ['--run-dir', runDir, '--session', await $.session.id(), '--seat', config.seat, '--avoid-file', avoidFile]
  const pick = modelFile(config)
  if (pick !== '') {
    await $.fs.write(`${runDir}/model.json`, pick)
    args.push('--model', `${runDir}/model.json`)
  }
  const run = await $.process.run(['bash', `${$.plugin.root}/scripts/heads-up.sh`, ...args], { timeoutMs: HEADS_UP_LAUNCH_MS })
  if (run.exitCode === 0) return
  await $.process.run(['rm', '-rf', runDir])
  throw new Error(`heads-up.sh exited ${run.exitCode}: ${run.stderr.trim()}`)
}

// One main-loop step: decide, write the session when it changed, and launch
// on a cadence point. The session says checking before the fork, so a step
// that lands while the runner starts cannot launch a second check.
async function stepHeadsUp($: EngineInterface, state: PaneState, settings: PaneOptions, step: { turnId: string; index: number }): Promise<void> {
  const config = await readHeadsUpConfig($, state, settings)
  // decide skips these two before reading anything else, so most steps cost
  // one file read and nothing more.
  if (!config.enabled || !onCadence(config.every, step.index)) return
  const memory = await loadMemory($)
  const now = await $.clock.now()
  const held = await $.state.get(HEADS_UP)
  const current = storedSession(held.value ?? FRESH_SESSION)
  const decision = decide(config, current, memory, step, now)
  if (decision.kind === 'skip' && decision.why === 'backoff') await saveMemory($, decision.memory)
  if (decision.kind !== 'launch') return
  const runDir = `${await watchRoot($)}/heads-up/${decision.checkId}`
  // The run dir exists before the session says `checking`: a poll that lands
  // in between would otherwise read a dir that is not there yet as a run
  // that vanished, and idle the session under the launch.
  const avoidFile = `${runDir}/avoid.txt`
  await $.fs.write(avoidFile, avoidList(memory))
  const session: Session = { ...current, phase: { kind: 'checking', turnId: step.turnId, checkId: decision.checkId, runDir, startedMs: now, resumes: current.resumes } }
  // A press or a poll wrote in between: this step's reading is stale, and
  // the next step decides again on the new session.
  const written = await $.state.set(HEADS_UP, session, { ifVersion: held.version })
  if (!written.isSet) {
    await $.process.run(['rm', '-rf', runDir])
    return
  }
  watchHeadsUp($, state)
  try {
    await launchHeadsUp($, config, runDir, avoidFile)
  } catch (error) {
    await updateSession($, s => (s.phase.kind === 'checking' && s.phase.checkId === decision.checkId ? { ...s, phase: { kind: 'idle' } } : s))
    // A check that never started is a failed check to the person: red above the prompt, counted as one, and logged by the caller.
    state.headsUpFailure = { text: `heads-up: failed · ${String(error)}`, untilMs: now + FINISH_NOTICE_MS, isFailure: true }
    $.ui.invalidate('ui.render')
    await recordCheck($, 'failed', { kind: 'failed', payloadBytes: 0, seats: [] })
    throw error
  }
}

// The heads-up check polls on its own timer, so a check starts none of the
// council's: started at a launch, and again at session.start when a reload
// finds a check in flight. It stops once nothing is checking and no failure
// notice is left to expire.
function watchHeadsUp($: EngineInterface, state: PaneState): void {
  if (state.headsUpTimer) return
  state.headsUpTimer = $.clock.every(POLL_MS, () => { void logFailure($, state, () => headsUpTick($, state)) })
}

async function headsUpTick($: EngineInterface, state: PaneState): Promise<void> {
  if (state.isPollingHeadsUp) return
  state.isPollingHeadsUp = true
  try {
    const now = await $.clock.now()
    if (state.headsUpFailure && !noticeIsLive(state.headsUpFailure, now)) {
      state.headsUpFailure = undefined
      $.ui.invalidate('ui.render')
    }
    const phase = (await readSession($)).phase
    if (phase.kind === 'checking') await pollHeadsUp($, state, phase, now)
    else if (!state.headsUpFailure) {
      state.headsUpTimer?.cancel()
      state.headsUpTimer = undefined
    }
  } finally {
    state.isPollingHeadsUp = false
  }
}

// A result once .done lands, or a failure when the worker or its dir is gone
// without one. Every check's dir is removed.
async function pollHeadsUp($: EngineInterface, state: PaneState, phase: Extract<Session['phase'], { kind: 'checking' }>, now: number): Promise<void> {
  const { runDir, checkId } = phase
  const lost = (detail: string): RunResult => ({ kind: 'failed', payloadBytes: 0, seats: [{ seat: 'runner', outcome: 'error', elapsedMs: now - phase.startedMs, detail }] })
  let result: RunResult
  if (await $.fs.exists(`${runDir}/.done`)) result = parseRunResult(checkId, await readText(files($), `${runDir}/result.json`))
  else if (!(await $.fs.exists(runDir))) result = lost(`its run dir ${runDir} is gone`)
  else if (await runHasDied($, state, runDir, now, 'headsUpCheckedAtMs')) result = lost('heads-up.sh stopped without writing a result')
  else return
  // settle reads memory only to spot a repeated note.
  const memory = result.kind === 'note' ? await loadMemory($) : EMPTY_MEMORY
  const settled = await updateSession($, s => (s.phase.kind === 'checking' && s.phase.checkId === checkId ? settle(s, memory, result) : s))
  if (result.kind === 'failed') {
    $.ui.log(checkLine(result))
    state.headsUpFailure = { text: checkLine(result), untilMs: now + FINISH_NOTICE_MS, isFailure: true }
    $.ui.invalidate('ui.render')
  }
  if (result.kind === 'none') {
    state.headsUpReceipt = receiptLine(result)
    $.ui.invalidate('ui.render')
  }
  // Told once, here: the pause stops every later check, and its row reads
  // the session. A check launched before /heads-up on paused nothing, so it says nothing.
  if ((result.kind === 'quota' || result.kind === 'refused') && settled.paused !== null) {
    $.ui.log(checkLine(result))
    $.ui.invalidate('ui.render')
  }
  // Nobody to warn is not a fault: one log line per reason, no band, no outcome counted.
  logOnChange($, state, 'headsUpSkipped', result.kind === 'skipped' ? checkLine(result) : '')
  const drawn = settled.phase.kind === 'showing' && settled.phase.note.id === checkId
  const counted = countedAs(result, drawn)
  if (counted !== null) await recordCheck($, counted, result)
  await $.process.run(['rm', '-rf', runDir])
}

// A press on the band: the session moves, and the shown topic is recorded.
// Tell Claude puts a draft in the prompt box, as the builtin does, so the
// person sees what Claude will get and sends it themselves; nothing is hidden
// and nothing is sent. A box that cannot take it (a dialog up, headless) is
// reported once, since the note is gone by then.
async function pressHeadsUp($: EngineInterface, answer: Exclude<Answer, 'typed-past'>): Promise<void> {
  const shown: { note?: Note } = {}
  await updateSession($, s => {
    shown.note = s.phase.kind === 'showing' ? s.phase.note : undefined
    return pressed(s, answer)
  })
  if (shown.note === undefined) return
  await recordAnswer($, shown.note.topic, answer)
  if (answer === 'turn-off') {
    const file = await headsUpFile($)
    await $.fs.write(file.path, withEnabled(file.text, false))
    $.ui.log(`heads-up: off for this project (${CONFIG_FILE}); /${HEADS_UP_COMMAND} on turns it back on`)
    return
  }
  if (answer !== 'tell') return
  const filled = await $.prompt.fill({ text: tellClaudeDraft(shown.note), mode: 'replace' })
  if (!filled.isFilled) throw new Error(`the prompt box did not take the note: ${tellClaudeDraft(shown.note)}`)
}

// The person's own prompt while a note shows: it is typed past.
async function personSubmitted($: EngineInterface): Promise<void> {
  const seen: { topic?: string } = {}
  await updateSession($, s => {
    seen.topic = s.phase.kind === 'showing' ? s.phase.note.topic : undefined
    return typedPast(s)
  })
  if (seen.topic !== undefined) await recordAnswer($, seen.topic, 'typed-past')
}

// The pause row's Dismiss: the row goes, the session stays paused.
function dismissPause($: EngineInterface, state: PaneState): void {
  void logFailure($, state, async () => {
    await updateSession($, acknowledgePause)
  })
}

// Turn off takes two presses, as the builtin's Disable does: the first arms it
// for this note, any other press disarms it.
function headsUpPresses($: EngineInterface, state: PaneState, noteId: string): Record<Exclude<Answer, 'typed-past'>, () => void> {
  const press = (answer: Exclude<Answer, 'typed-past'>) => () => {
    state.headsUpTurnOffArmed = ''
    void logFailure($, state, () => pressHeadsUp($, answer))
  }
  const turnOff = () => {
    if (state.headsUpTurnOffArmed === noteId) return press('turn-off')()
    state.headsUpTurnOffArmed = noteId
    $.ui.invalidate('ui.render')
  }
  return { learn: press('learn'), tell: press('tell'), knew: press('knew'), understood: press('understood'), dismiss: press('dismiss'), 'turn-off': turnOff }
}

// The note, in the shape of Claude Code's own heads-up: the mark in the
// council colour, the tag bold, the sentence plain and wrapped under its
// first word, then the choices drawn plain (`1: Learn more`, as a survey's row) with
// the seat line dimmed after them. A narrow pane cuts the seat line, never a choice.
function headsUpRow(
  ui: Pick<Elements['terminal'], 'Box' | 'Button' | 'Text'>,
  band: BandView,
  press: Record<Exclude<Answer, 'typed-past'>, () => void>,
  turnOffArmed: boolean,
) {
  const { more } = band
  const turnOff = <ui.Button key="heads-up:turn-off" hotkey="3" label={turnOffArmed ? 'Press again to turn off' : 'Turn off'} plain dimColor onPress={press['turn-off']} />
  // Collapsed: Learn more, Knew this already, Dismiss. Expanded: Understood, Tell Claude, Close.
  const [first, second, last] = more === null
    ? [
        <ui.Button key="heads-up:learn" hotkey="1" label="Learn more" plain onPress={press.learn} />,
        <ui.Button key="heads-up:knew" hotkey="2" label="Knew this already" plain onPress={press.knew} />,
        <ui.Button key="heads-up:dismiss" hotkey="0" label="Dismiss" plain role="dismiss" onPress={press.dismiss} />,
      ]
    : [
        <ui.Button key="heads-up:understood" hotkey="1" label="Understood" plain onPress={press.understood} />,
        <ui.Button key="heads-up:tell" hotkey="2" label="Tell Claude" plain onPress={press.tell} />,
        <ui.Button key="heads-up:close" hotkey="0" label="Close" plain role="dismiss" onPress={press.dismiss} />,
      ]
  return (
    <ui.Box key="heads-up" flexDirection="column" marginTop={1}>
      <ui.Box flexDirection="row">
        <ui.Box flexShrink={0}><ui.Text bold color={COLOR.onFill} backgroundColor={FILL.orange}>{` ${tagMark(band.tag)} `}</ui.Text><ui.Text>{' '}</ui.Text></ui.Box>
        <ui.Box flexGrow={1} flexShrink={1} flexDirection="column">
          <ui.Text wrap="wrap"><ui.Text bold>{band.tag}</ui.Text>{` \u00b7 ${band.headline}`}</ui.Text>
          {more !== null && (
            <ui.Box flexDirection="column" marginTop={1} marginBottom={1}>
              {more.title !== '' && <ui.Text bold wrap="wrap">{more.title}</ui.Text>}
              {more.points.map((point, at) => (
                <ui.Text key={`heads-up:point:${at}`} wrap="wrap" bold={at === more.points.length - 1}>{`- ${point}`}</ui.Text>
              ))}
            </ui.Box>
          )}
          <ui.Box flexDirection="row">
            <ui.Box flexShrink={0} flexDirection="row">
              {first}
              <ui.Text>{'   '}</ui.Text>
              {second}
              <ui.Text>{'   '}</ui.Text>
              {turnOff}
              <ui.Text>{'   '}</ui.Text>
              {last}
            </ui.Box>
            <ui.Box flexShrink={1}>
              <ui.Text color={COLOR.hint} wrap="truncate-end">{`      ${band.meta}`}</ui.Text>
            </ui.Box>
          </ui.Box>
        </ui.Box>
      </ui.Box>
    </ui.Box>
  )
}

// The pause on one row: only the mark is red, the words plain as the note's
// sentence is, since a whole bold red line was heavy to read (Alex, 2026-11-12).
// A narrow pane cuts the seat's words, never the choice.
function pausedRow(ui: Pick<Elements['terminal'], 'Box' | 'Button' | 'Text'>, paused: Paused, dismiss: () => void) {
  return (
    <ui.Box key="heads-up-paused" flexDirection="row" gap={1} marginTop={1}>
      {bandLabel(ui)}
      <ui.Box flexShrink={1}>
        <ui.Text wrap="truncate-end"><ui.Text color={COLOR.danger}>{'\u2717'}</ui.Text>{` ${pausedLine(paused)}`}</ui.Text>
      </ui.Box>
      <ui.Box flexShrink={0}>
        <ui.Text>{'   '}</ui.Text>
        <ui.Button key="heads-up-paused:dismiss" hotkey="0" label="Dismiss" plain role="dismiss" onPress={dismiss} />
      </ui.Box>
    </ui.Box>
  )
}

// A band's first cells, as the claude-bloodhounds and workhorses bands open
// theirs: the council's mark and name in Claude's orange, then a grey rule.
// Plain text, so it draws alike in every terminal.
function bandLabel(ui: Pick<Elements['terminal'], 'Box' | 'Text'>) {
  return (
    <ui.Box key="label" flexDirection="row" flexShrink={0} gap={1}>
      <ui.Text bold color={COLOR.accent}>{`${BAND_MARK} council`}</ui.Text>
      <ui.Text color={COLOR.rule}>{'\u2502'}</ui.Text>
    </ui.Box>
  )
}

// A row's press is a marker query-council.sh polls for while it waits on its
// seats: cancel/<seat> ends a seat that is out, and the row reads cancelling
// until the run logs it; retry/<seat> re-queries a seat the run offers in
// retriable/, and the row reads retrying until the run relaunches it.
function pressSeat($: EngineInterface, state: PaneState, press: 'cancel' | 'retry', name: string): void {
  const runDir = state.runDir
  if (!runDir) return
  void $.fs.write(`${runDir}/${press}/${name}`, '').catch((err: unknown) => $.ui.log(`${press} ${name}: ${String(err)}`))
}

// One marker per seat; the run cancels them one by one, as it would rows
// pressed in turn. A press reads the seats again, since one may have
// answered since the band or the pane was drawn.
function cancelAll($: EngineInterface, state: PaneState): void {
  if (state.view) for (const name of seatsToCancel(state.view)) pressSeat($, state, 'cancel', name)
}

// A section header's press: close it if open, open it if closed.
function toggleSection($: EngineInterface, state: PaneState, fold: string): void {
  if (!state.closed.delete(fold)) state.closed.add(fold)
  $.ui.invalidate('ui.render')
}

function retryPresses($: EngineInterface, runDir: string) {
  return {
    accept: () => { void $.process.run(['mv', '-f', `${runDir}/retry-offer`, `${runDir}/.retry`]) },
    skip: () => { void $.fs.write(`${runDir}/.retry-declined`, '') },
  }
}

// The band while a run is live: the sweep, the clock and the latest event,
// then the buttons that apply now and Open pane, last on the row.
function progressRow(
  ui: Pick<Elements['terminal'], 'Box' | 'Button' | 'Text'>,
  surface: string,
  progress: { bar: string; clock?: string; event: string },
  buttons: RenderChildren[],
  openPane: () => void,
) {
  return (
    <ui.Box key="progress" flexDirection="row" gap={1} marginTop={1}>
      {/* Only the event gives way when narrow. */}
      {bandLabel(ui)}
      <ui.Box flexShrink={0}>
        <ui.Text>
          <ui.Text color={COLOR.accent}>{'\u25cf'}</ui.Text>
          {' running '}
          {barText(ui, progress.bar, COLOR.accent)}
          {progress.clock ? <ui.Text dimColor>{` ${progress.clock}`}</ui.Text> : null}
        </ui.Text>
      </ui.Box>
      <ui.Box flexGrow={1} flexShrink={1}>
        <ui.Text color={COLOR.hint} wrap="truncate-end">{`\u00b7 ${progress.event}`}</ui.Text>
      </ui.Box>
      <ui.Box flexShrink={0} flexDirection="row" gap={1}>
        {buttons}
        {actionButton(ui, surface, { key: 'progress:open', label: 'Open pane', onPress: openPane })}
      </ui.Box>
    </ui.Box>
  )
}

// The offer alone, where no progress band carries it (a desktop pane): its
// notice, the seconds left and its two buttons, last on the row. A click presses
// one at any time, or Enter once ctrl+x tab and Tab have brought the focus to it.
function retryRow(
  ui: Pick<Elements['terminal'], 'Box' | 'Button' | 'Text'>,
  surface: string,
  offer: RetrySection,
  press: { accept: () => void; skip: () => void },
) {
  return (
    <ui.Box key="retry" flexDirection="row" gap={1} marginTop={1}>
      {/* Only the notice gives way when narrow; the buttons stand last, as on every band. */}
      {bandLabel(ui)}
      <ui.Box flexShrink={1}>
        <ui.Text wrap="truncate-end"><ui.Text color={COLOR.danger}>{'\u2717'}</ui.Text>{` ${offer.notice}`}</ui.Text>
      </ui.Box>
      <ui.Box flexShrink={0}>
        <ui.Text dimColor>{`${offer.remaining}s`}</ui.Text>
      </ui.Box>
      <ui.Box flexShrink={0} flexDirection="row" gap={1}>
        {actionButton(ui, surface, { key: 'retry:accept', label: 'Retry', onPress: press.accept })}
        {actionButton(ui, surface, { key: 'retry:skip', label: 'Skip', onPress: press.skip })}
      </ui.Box>
    </ui.Box>
  )
}

export const register: Register = (on, options) => {
  const settings = paneOptions(options)
  const stored = storedValues(options)
  const state: PaneState = { root: '', drawn: '', isPolling: false, shown: new Set(), lastError: '', pidCheckedAtMs: 0, headsUpCheckedAtMs: 0, isPollingHeadsUp: false, headsUpProblem: '', lastFailure: '', headsUpTip: '',
    turnInFlight: false, headsUpReceipt: '', headsUpSkipped: '', headsUpTurnOffArmed: '', frame: 0, nowMs: 0, queryingSinceMs: {}, closed: new Set(), fitted: new Map(), tableFit: { columns: 0, byText: new Map() } }

  on('session.start', async ($, e, next) => {
    await applyStoredValues($, stored)
    await $.command.register({ name: REOPEN_COMMAND, description: 'Reopen the council pane, or forget where it was told to open', argumentHint: '[ask]', immediate: true })
    await $.command.register({ name: HEADS_UP_COMMAND, description: 'Heads-up side-check: set it up in a few questions, switch it on for this project naming the seat, or off, or show its state and counts', argumentHint: '[setup | on [seat] | off | status]', immediate: true })
    if (settings.offersTool) await $.tool.register({ name: TOOL_NAME, description: TOOL_DESCRIPTION, inputSchema: TOOL_SCHEMA })
    void logFailure($, state, () => introduceHeadsUp($, state, settings))
    // A reload drops the heads-up timer; a check still in flight needs it back.
    if ((await readSession($)).phase.kind === 'checking') watchHeadsUp($, state)
    // Nothing after depends on these, so the request is not held up for them.
    void Promise.all(SPECIALIST_STORE_KEYS.map(key => $.store.delete(key))).catch((err: unknown) => $.ui.log(`store cleanup: ${String(err)}`))
    return next(e)
  })

  // The synthesis is written into the reply after the run ends; nothing on disk
  // holds it, so it is lifted from the main loop's final message.
  on('turn.complete', async ($, e, next) => {
    // Cleared first, so a later hook that throws cannot leave it set.
    if (e.agentId === undefined) state.turnInFlight = false
    const result = await next(e)
    const view = state.view
    const synthesis = e.agentId === undefined && view && !state.synthesis ? extractSynthesis(e.answer) : undefined
    if (view && synthesis) {
      state.synthesis = synthesis
      state.view = { ...view, synthesis }
      // The answers close so the synthesis reads near the top; each opens again on a press.
      state.closed = new Set(seatFolds(paneSections(state.view)))
      state.drawn = JSON.stringify([state.view, state.retryShown])
      $.ui.invalidate('ui.render')
    }
    return result
  })

  // The heads-up check rides the main loop's steps. The request goes first and
  // is never held up: the check's own work runs beside it.
  on('turn.step', async function* ($, e, next) {
    const response = next(e)
    if (e.agentId === undefined) {
      state.turnInFlight = true
      const step = { turnId: e.turnId, index: e.index }
      void logFailure($, state, () => stepHeadsUp($, state, settings, step))
    }
    return yield* response
  })

  // Only the person's own prompt types past a note; a plugin's submit or a
  // notification does not.
  on('prompt.submit', async ($, e, next) => {
    if (e.origin.kind === 'composer' || e.origin.kind === 'bridge') await logFailure($, state, () => personSubmitted($))
    return next(e)
  })

  on('tool.call', { tool: 'Bash' }, async ($, e, next) => {
    if (isCouncilRun(e.command)) await aimRun($, state, settings)
    return next(e)
  })

  // The settings row says ask while an answer is remembered; its label says which.
  on('config.describe', async ($, e, next) => {
    const row = await next(e)
    if (!e.key.endsWith('.pane_host')) return row
    return { ...row, label: hostRowLabel(row.label, settings.host, hostFrom(await $.store.get(HOST_STORE_KEY))) }
  })

  // The generated types list the tools connected when they were written, so a
  // tool registered at run time is matched by pattern.
  on('tool.call', { tool: /^mcp__claude-council__ask$/ }, async ($, e) => {
    // `e` is flat: the tool's input fields sit beside `tool` and `tool_use_id`.
    // Its declared type is the union of the listed tools, none of them this one.
    const input = e as unknown as Record<string, unknown>
    const script = `${$.plugin.root}/scripts/run-council.sh`
    if (!(await $.fs.exists(script))) return { deny: `council script not found at ${script}` }
    // The seats a default query runs, as /claude-council:ask offers them.
    const listed = await $.process.run(['bash', `${$.plugin.root}/scripts/query-council.sh`, '--list-default-models'], { timeoutMs: SEAT_INFO_MS })
    if (listed.exitCode !== 0) return { result: `Listing the council seats exited ${listed.exitCode}: ${listed.stderr.trim()}. Nothing was sent.`, isError: true }
    const seats = seatsFromList(listed.stdout)
    const defaults = seats.map(seat => seat.name)
    let askable: Askable = { found: defaults, namedOnly: [] }
    if (input.providers !== undefined) {
      const discovered = await seatInfo($, 'discover')
      if (discovered.exitCode !== 0) return { result: `Listing the council seats exited ${discovered.exitCode}: ${discovered.stderr.trim()}. Nothing was sent.`, isError: true }
      askable = askableSeats(defaults, discovered.stdout.split(/\s+/).filter(name => name !== ''), await providerScripts($))
    }
    // Refused before any question, so the user never answers for a call that cannot send.
    const parsed = councilArgs(input, askable)
    if ('deny' in parsed) return { deny: parsed.deny }
    const missing = missingChoices(input)
    if (missing.length > 0 || parsed.seats === undefined) {
      // A call that named its seats needs none listed: only its verbosity is asked.
      if (seats.length === 0 && missing.includes('seats')) return { result: 'No council seat is available on this machine, so nothing was sent. /claude-council:status shows each provider.', isError: true }
      return { result: choiceRequest(seats, missing) }
    }
    // The question goes to third-party providers, so the user confirms every
    // call; this gate holds even where the tool itself needs no permission.
    let answer: string | undefined
    try {
      answer = await $.ui.ask(confirmQuestion(String(input.question), parsed.seats, String(input.verbosity)), { header: 'Council', options: [SEND_LABEL, KEEP_LABEL] })
    } catch {
      answer = undefined
    }
    const outcome = confirmOutcome(answer)
    if ('deny' in outcome) return { deny: outcome.deny }
    if ('reply' in outcome) return { result: outcome.reply }
    await aimRun($, state, settings)
    const run = await $.process.run(['bash', script, ...parsed.args], { timeoutMs: RUN_TIMEOUT_MS })
    const saved = run.stdout.trim().split('\n').pop() ?? ''
    if (run.exitCode !== 0 || !saved) return { result: run.stderr || 'council run failed', isError: true }
    return { result: councilResult(await $.fs.read(saved)) }
  })

  on('command.run', { command: HEADS_UP_COMMAND }, async ($, e) => {
    const command = headsUpCommand(e.args)
    if (command.action === 'unknown') return { text: `${command.why}. Usage: /${HEADS_UP_COMMAND} [on [seat] | off | setup | status]; one seat, a provider name such as codex, gemini or grok-cli.` }
    if (command.action === 'setup') {
      const outcome = await setupHeadsUp($, state, settings)
      if ('text' in outcome) return outcome
      if (outcome.turnRowOn) {
        const written = await $.config.set({ key: 'claude-council.heads_up', value: true })
        if (written.deny) return { text: `The file is written, but the /config row was refused: ${written.deny}` }
        return { text: await headsUpReply($, state, true) }
      }
    } else if (command.action !== 'status') {
      const unknown = command.action === 'on' && command.seat !== undefined ? await notASeat($, command.seat) : undefined
      if (unknown !== undefined) return { text: `${unknown}; nothing changed.` }
      const file = await headsUpFile($)
      await $.fs.write(file.path, withEnabled(file.text, command.action === 'on', command.action === 'on' ? command.seat : undefined))
      // On is the one way to resume a session the seat's credits paused; off leaves the pause.
      if (command.action === 'on') {
        await updateSession($, s => ({ ...s, paused: null, resumes: s.resumes + 1 }))
      }
      state.headsUpTip = ''
    }
    return { text: await headsUpReply($, state, settings.headsUp) }
  })

  on('command.run', { command: REOPEN_COMMAND }, async ($, e) => {
    const command = paneCommand(e.args)
    if (command.action === 'forget') {
      await $.store.delete(HOST_STORE_KEY)
      return { text: 'Forgotten. With the setting on ask, the next council run inside tmux asks where to open its pane.' }
    }
    if (command.action === 'unknown') return { text: 'Usage: /council-pane [ask]. Choose the pane in /config, row "Pane opens in".' }
    if (state.view) await $.ui.open({ id: PANE_ID, title: 'Council' })
    return { text: reopenReply(state.view !== undefined) }
  })

  // The intro rides the dim hint under the prompt while it is empty; the
  // first typed character retires it for good.
  on('ui.render', { component: 'PromptHint' }, async ($, e, next) => {
    const tail = state.headsUpTip !== '' ? state.headsUpTip : state.headsUpReceipt
    if (tail === '') return next(e)
    if (e.props.isDraft) {
      state.headsUpTip = ''
      state.headsUpReceipt = ''
      return next(e)
    }
    return next({ ...e, props: { ...e.props, tail } })
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    // The band sits on the prompt, so the offer stays in view however far the
    // pane has scrolled; a survey owns the band while it runs.
    const retry = state.retryShown
    const runDir = state.runDir
    if (e.props.hasSurvey) return next(e)
    const finished = state.finished
    if (finished && !retry) {
      const ui = $.ui.resolve(e)
      return (
        <ui.Box key="finished" flexDirection="row" gap={1} marginTop={1}>
          {bandLabel(ui)}
          {/* Only the notice gives way when narrow, so the buttons stay on the line. */}
          <ui.Box flexShrink={1}>
            <ui.Text wrap="truncate-end">
              {finished.isFailure ? <ui.Text color={COLOR.danger}>{'\u2717'}</ui.Text> : <ui.Text color={COLOR.success}>{'\u2713'}</ui.Text>}
              {` ${finished.text}`}
            </ui.Text>
          </ui.Box>
          <ui.Box flexShrink={0}>
            {actionButton(ui, e.surface, { key: 'finished:open', label: 'Open pane', onPress: () => { void $.ui.open({ id: PANE_ID, title: 'Council' }) } })}
          </ui.Box>
          {/* Dismiss stands last, a column further off, so a press meant for Open pane does not hide the notice. */}
          <ui.Box flexShrink={0} marginLeft={1}>
            {actionButton(ui, e.surface, {
              key: 'finished:dismiss',
              label: 'Dismiss',
              onPress: () => {
                state.finished = undefined
                $.ui.invalidate('ui.render')
              },
            })}
          </ui.Box>
        </ui.Box>
      )
    }
    if (retry && runDir) {
      // The offer joins the progress band: the failure and the seconds left
      // become its event, and Retry and Skip stand where Cancel all would.
      const press = retryPresses($, runDir)
      const progress = state.view ? progressBand({ ...state.view, latest: `${retry.notice} \u00b7 ${retry.remaining}s` }, state.runStartedMs, state.nowMs, state.frame) : undefined
      if (!progress) return retryRow($.ui.resolve(e), e.surface, retry, press)
      const ui = $.ui.resolve(e)
      return progressRow(ui, e.surface, progress, [
        actionButton(ui, e.surface, { key: 'retry:accept', label: 'Retry', onPress: press.accept }),
        actionButton(ui, e.surface, { key: 'retry:skip', label: 'Skip', onPress: press.skip }),
      ], () => { void $.ui.open({ id: PANE_ID, title: 'Council' }) })
    }
    const failure = state.headsUpFailure
    if (failure) {
      const ui = $.ui.resolve(e)
      return (
        <ui.Box key="heads-up-failure" flexDirection="row" gap={1} marginTop={1}>
          {bandLabel(ui)}
          <ui.Box flexShrink={1}>
            <ui.Text wrap="truncate-end"><ui.Text color={COLOR.danger}>{'\u2717'}</ui.Text>{` ${failure.text}`}</ui.Text>
          </ui.Box>
          {actionButton(ui, e.surface, {
            key: 'heads-up-failure:dismiss',
            label: 'Dismiss',
            onPress: () => {
              state.headsUpFailure = undefined
              $.ui.invalidate('ui.render')
            },
          })}
        </ui.Box>
      )
    }
    // A note is one row and time-sensitive: the progress band waits for its
    // answer. Reading the session here subscribes the band to its changes.
    const session = await readSession($)
    const view = state.view
    const progress = view ? progressBand(view, state.runStartedMs, state.nowMs, state.frame) : undefined
    const shown = promptBand(session, progress !== undefined)
    if (shown.kind === 'paused') return pausedRow($.ui.resolve(e), shown.paused, () => dismissPause($, state))
    if (shown.kind === 'note') return headsUpRow($.ui.resolve(e), shown.band, headsUpPresses($, state, shown.band.id), state.headsUpTurnOffArmed === shown.band.id)
    if (!view || !progress) return next(e)
    const ui = $.ui.resolve(e)
    const cancel = seatsToCancel(view).length > 0
      ? [actionButton(ui, e.surface, { key: 'progress:cancel', label: 'Cancel all', onPress: () => cancelAll($, state) })]
      : []
    return progressRow(ui, e.surface, progress, cancel, () => { void $.ui.open({ id: PANE_ID, title: 'Council' }) })
  })

  on('ui.render', { component: 'Pane' }, ($, e, next) => {
    if (e.requestId !== PANE_ID || !state.view) return next(e)
    const ui = $.ui.resolve(e)
    const { Box, Button, Markdown, Text } = ui
    const columns = e.props.bodyColumns
    // Answers are rewritten for this width before the pane's text budget is
    // counted, which only a render can do: it alone knows the width. The
    // rewrites of the last frame are reused while the width holds, and only
    // the ones this frame asked for are kept.
    const lastFits = state.tableFit.columns === columns ? state.tableFit.byText : new Map<string, string>()
    const fits = new Map<string, string>()
    const fitText = (text: string) => {
      const fitted = lastFits.get(text) ?? fitTables(text, columns)
      fits.set(text, fitted)
      return fitted
    }
    const sections = paneSections(state.view, { ...settings, nowMs: state.nowMs, frame: state.frame, fitText, closed: state.closed, columns })
    state.tableFit = { columns, byText: fits }
    const fit = (sectionKey: string, text: string) => {
      const kept = state.fitted.get(sectionKey)
      if (kept && kept.text === text) return kept.blocks
      const blocks = markdownBlocks(text)
      state.fitted.set(sectionKey, { text, blocks })
      return blocks
    }
    // A closable section's header: a press opens or closes it, and its text leads with the mark.
    const toggle = (section: { fold: string }, children: RenderChildren) => (
      <Button key={`toggle:${section.fold}`} plain onPress={() => toggleSection($, state, section.fold)}>{children}</Button>
    )
    const mark = (open: boolean) => (open ? OPEN_MARK : CLOSED_MARK)
    // Folding closes the sections that have text now, so an answer that lands
    // later still arrives open; expanding opens them all.
    const foldAll = ({ label, folds }: { label: 'fold' | 'expand'; folds: string[] }) => {
      state.closed = label === 'fold' ? new Set([...state.closed, ...folds]) : new Set()
      $.ui.invalidate('ui.render')
    }
    // The pane opens on one line: a finished run's summary, and at the right
    // edge the controls that apply now, as the workhorses pane opens on its
    // report's age and its buttons. The rest follows under ruled headings.
    const summary = sections.find((section): section is Extract<Section, { kind: 'summary' }> => section.kind === 'summary')
    const controls = sections.find((section): section is Extract<Section, { kind: 'controls' }> => section.kind === 'controls')
    const fold = controls?.fold
    const top = summary === undefined && fold === undefined && !controls?.cancelAll ? null : (
      <Box key="controls" flexDirection="row" width={columns}>
        <Box flexGrow={1} flexShrink={1}>
          {summary ? <Text bold wrap="truncate-end">{summary.text}</Text> : null}
        </Box>
        <Box flexShrink={0} flexDirection="row" gap={1}>
          {fold && actionButton(ui, e.surface, { key: 'controls:fold', label: capitalized(fold.label), onPress: () => foldAll(fold) })}
          {controls?.cancelAll && actionButton(ui, e.surface, { key: 'controls:cancel', label: 'Cancel all', onPress: () => cancelAll($, state) })}
        </Box>
      </Box>
    )
    // The seats' heading stands before the first seat row.
    type Drawn = Exclude<Section, { kind: 'summary' | 'controls' }> | { kind: 'seats-heading' }
    const rest = sections.filter((section): section is Exclude<Section, { kind: 'summary' | 'controls' }> => section.kind !== 'summary' && section.kind !== 'controls')
    const firstSeat = rest.findIndex(section => section.kind === 'seat')
    const drawn: Drawn[] = firstSeat === -1 ? rest : [...rest.slice(0, firstSeat), { kind: 'seats-heading' }, ...rest.slice(firstSeat)]
    // A title in Claude's orange, then a grey rule to the pane's edge, as the
    // claude-bloodhounds pane heads its tables. A page draws the title alone,
    // since a row of cells would wrap there. The first thing drawn needs no
    // blank line above it.
    const heading = (key: string, title: string, isFirst: boolean, folded?: Extract<Section, { kind: 'synthesis' }>) => {
      const titled = folded ? `${mark(folded.open)} ${title}` : title
      const label = <Text bold color={COLOR.accent}>{titled}</Text>
      return (
        <Box key={key} flexDirection="row" gap={1} width={columns} marginTop={isFirst ? 0 : 1}>
          <Box flexShrink={0}>{folded ? toggle(folded, label) : label}</Box>
          {e.surface !== 'terminal' ? null : (
            <Box flexShrink={1}>
              <Text color={COLOR.rule} wrap="truncate-end">{'\u2500'.repeat(Math.max(0, columns - titled.length - 1))}</Text>
            </Box>
          )}
        </Box>
      )
    }
    const draw = (section: Drawn, index: number) => {
      const key = `section-${index}`
      switch (section.kind) {
        case 'note':
          return <Text key={key} dimColor>{section.text}</Text>
        case 'seat': {
          const action = section.action
          // The row arrives fitted to the pane's width (seatRowFit): the bar
          // has given way first and then the model, cut to its cells, and a
          // bar or a note with no room is not drawn, so the row asks the
          // surface to shrink nothing. The model's cell takes the slack, so the bar, the
          // time and the action sit in the same columns on every row. An
          // open seat's row is drawn as a folded one is: its button reads
          // `fold` and its answer follows.
          const ink = { model: { color: COLOR.hint }, dim: { dimColor: true }, state: { color: section.stateColor } }
          // A hairline sets an open seat's row apart from the answer under it.
          // A terminal draws one from cells; a page's own rule spans the pane
          // whatever its font, where a row of cells would wrap.
          const answerFollows = drawn[index + 1]?.kind === 'body' || drawn[index + 1]?.kind === 'reason'
          return (
            <Box key={section.key} flexDirection="column" width={columns}>
            <Box flexDirection="row" width={columns}>
              <Box flexShrink={0}>
                <Text>
                  <Text color={section.vendor}>{EDGE_MARK}</Text>
                  <Text bold>{` ${section.name}  `}</Text>
                </Text>
              </Box>
              <Box flexDirection="row" flexGrow={1} flexShrink={1}>
                <Box flexShrink={1}>
                  <Text {...ink.model} wrap="truncate-end">{section.model}</Text>
                </Box>
                {section.note === '' ? null : (
                  <Box flexShrink={0}>
                    <Text>
                      {section.model === '' ? null : <Text {...ink.dim}>{' \u00b7 '}</Text>}
                      <Text {...ink.state}>{section.note}</Text>
                    </Text>
                  </Box>
                )}
              </Box>
              <Box flexShrink={0}>
                <Text>
                  {section.bar === '' ? null : <Text>{'  '}{barText(ui, section.bar, section.stateColor)}</Text>}
                  <Text {...ink.dim}>{`  ${section.time}`}</Text>
                </Text>
              </Box>
              <Box flexShrink={0} width={ACTION_COLUMNS} paddingLeft={2}>
                {action ? (
                  actionButton(ui, e.surface, {
                    key: `${action.press}:${action.seat}`,
                    label: capitalized(action.press),
                    onPress: () => (action.press === 'cancel' || action.press === 'retry' ? pressSeat($, state, action.press, action.seat) : toggleSection($, state, section.fold)),
                  })
                ) : null}
              </Box>
            </Box>
            {!answerFollows ? null : e.surface === 'terminal' ? <Text color={COLOR.hint} dimColor>{'─'.repeat(columns)}</Text> : <Markdown text="---" />}
            </Box>
          )
        }
        case 'seats-heading':
          return heading(key, 'Seats', top === null && index === 0)
        case 'synthesis':
          return (
            <Box key={section.key} flexDirection="column">
              {heading(`${section.key}:heading`, 'Synthesis', top === null && index === 0, section)}
              {section.open && fit(key, section.text).map((block, part) => (
                <Markdown key={`${key}-${part}`} text={block} />
              ))}
            </Box>
          )
        case 'body':
          // The text arrives fitted to the pane's width and within its budget.
          // The seat's hairline stands where a blank line would. A blank
          // line follows when another seat row does; a heading brings its own.
          return (
            <Box key={key} flexDirection="column" marginBottom={drawn[index + 1]?.kind === 'seat' ? 1 : 0}>
              {fit(key, section.text).map((block, part) => (
                <Markdown key={`${key}-${part}`} text={block} />
              ))}
            </Box>
          )
        case 'reason':
          return (
            <Box key={key}>
              <Text color={COLOR.muted}>{section.text}</Text>
            </Box>
          )
      }
    }
    const retry = state.retryShown
    const runDir = state.runDir
    return (
      <Box flexDirection="column">
        {e.surface !== 'terminal' && retry && runDir ? [retryRow($.ui.resolve(e), e.surface, retry, retryPresses($, runDir))] : []}
        {top === null ? null : <Box key="top" flexDirection="column" marginBottom={drawn.length > 0 ? 1 : 0}>{top}</Box>}
        {drawn.map(draw)}
      </Box>
    )
  })
}
