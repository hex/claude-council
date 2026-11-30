# Council pane design

How the mod looks, and why. Every colour lives in `hooks/theme.ts`, and no other file holds a colour value, apart from the vendor colours the council's config supplies.

## Principles

- The council speaks inside Claude Code, so it borrows Claude's orange and the engine's own theme instead of bringing a palette of its own.
- It looks like the other mods beside it. The claude-bloodhounds and workhorses mods set the shape: a band opens with its mark and name in the mod's colour and a grey `│`, at the prompt's left edge, and a pane heads its parts with a title in the mod's colour and a grey rule to its edge.
- Colour carries meaning, and each meaning has one colour, with one exception: Claude Code's blue (`suggestion`) marks both a cached seat and a button, since the claude-bloodhounds mod draws its buttons in it (Alex, 2026-11-30). A cached seat also says `cached` in words. Text or a glyph always says the same thing, so no state depends on colour alone.
- Text a person reads meets 4.5:1 on a light and on a dark theme, with three exceptions: `info` is 4.4:1 on light, and the engine has no blue that does better; the heads-up note's seat line, a seat row's model and the band's event use `hint` at 2.2:1 by choice, so they recede; and the band's `◆ council` label and the pane's headings use `accent` at 3.2:1 on light, as the other mods draw theirs in their own colour. Glyphs and lines meet 3:1.
- A screen fits the terminal. A pane taller than the terminal hands the keyboard back to the prompt, so text stays short. A text a person needs to read wraps and is shown whole.
- A folded section costs one line. A blank line is spent only around an open body. An open seat's row is drawn as a folded one is, with no fill: its name is bold, its provider's `▌` edge says whose it is, and its button reads `fold`.

## Colour

Most colours are engine theme keys. The engine resolves each one for the theme the person chose (light, dark, their colour-blind variants and the ANSI ones), so contrast holds without the mod knowing the theme. Contrast figures below are for the light and dark themes of Claude Code 2.1.282, against white and against `rgb(30,30,30)`.

| Token | Theme key | Light | Dark | Used for |
|---|---|---|---|---|
| `accent` | `claude` | 3.2 | 5.3 | The band's `◆ council` label and the pane's headings; live: the `●` glyph, the sweeps; a seat that fell back. Never body text |
| `success` | `success` | 5.3 | 6.8 | A complete provider, a finished run |
| `danger` | `error` | 6.7 | 6.1 | Failed, errors |
| `info` | `suggestion` | 4.4 | 8.9 | A cached provider |
| `action` | `suggestion` | 4.4 | 8.9 | Every bracketed button, its brackets and label, as the claude-bloodhounds mod draws its own |
| `muted` | `inactive` | 5.7 | 5.9 | Secondary text that must stay readable; a seat the reader cancelled |
| `hint` | `subtle` | 2.2 | 2.1 | The heads-up note's seat line, a seat row's model and the band's event: a deliberate exception to 4.5:1, chosen so they recede |
| `rule` | `subtle` | 2.2 | 2.1 | The `│` after the band's label and the `─` rule beside a heading: lines, held to 3:1 by choice no more than the other mods' |

Plain `dimColor` serves secondary text that is fine to fade: counts, times and hints.

### Fixed colours, and why

- **Fills under white letters** (`FILL`): the heads-up badge. A theme key would turn light on a dark theme and lose the white letters, so these stay fixed.
  - `orange` `rgb(215,119,87)`, Claude's orange, the one fill: the heads-up note's `!` or `?`. White on it is 3.1:1, a deliberate exception to 4.5:1 (Alex, 2026-10-23: the deeper brown is not used anywhere).
- **Data colours** tell things apart without meaning anything, and a theme has too few hues for that.
  - Vendor colours come from the council's config and draw the `▌` edge at the start of each seat row. Their contrast is the vendor palette's, not checked here.

## Type

- No uppercase labels. Bold in `accent` marks the council's own words: the `◆ council` label at the head of a band and the pane's headings (`Seats`, `Synthesis`).
- Bold marks an identity: a provider's name in its own case (`openai`), the heads-up tag.
- Button labels start with a capital (`[ Open pane ]`, `[ Cancel ]`), as the other mods write theirs.
- Dim marks metadata: counts, labels, hints, times, model names.

## Glyphs

Each glyph has one meaning.

| Glyph | Meaning |
|---|---|
| `◆` | The council, in `accent`: the first cell of every band but the heads-up note |
| `│` | The end of a band's label, in `rule` |
| `─` | A heading's rule to the pane's edge, in `rule`; a hairline under an open seat's row, in `hint` |
| `●` | Live, in `accent`: the live band's state |
| `✓` | Done, in `success`: the finished band's state |
| `✗` | Failed, in `danger`, the words after it plain: the failed, retry, heads-up failure and paused bands |
| `▌` | A seat's vendor, in the vendor colour, at the start of its row |
| `▾` `▸` | A fold, open and closed: the synthesis header |
| ` ! ` ` ? ` | A heads-up note: `!` for this session's work, `?` for a concept to know; one ASCII letter on the `orange` fill, so every terminal draws it one cell wide |
| `█` `▏`…`▉` `░` | A block bar over a `░` track in `rule`, as the workhorses band draws its own (Alex, 2026-11-30): a live seat's `████` block sweeps it left to right and enters again at the left; `█` and the eighth blocks fill a share (a settled seat full); a failed seat's `██` stub sits at the left; a cancelled seat's track is bare |

## Components

- **Button**: `[ Label ]` in `action`, its label capitalized, drawn as a plain engine Button with the bracketed text as its child, as the claude-bloodhounds mod draws its own. It has no hotkey: a plain Button draws its key before the label, and a letter that answers only after ctrl+x tab read as broken (Alex, 2026-10-23), so a click presses it, or Enter once ctrl+x tab and Tab reach it (Alex, 2026-11-30). A desktop page draws its own button. The heads-up note's and the pause row's choices are not these: they keep Claude Code's survey shape, `1: Learn more`, whose digits work from an empty prompt.

- **Band label**: `◆ council` in bold `accent`, then a `│` in `rule`, at column 0, as the claude-bloodhounds band opens `◉ bloodhounds │` and the workhorses band `↗ workhorses │`. The state follows it as a glyph in the state's colour and plain words (`✓ finished: …`, `✗ kimi failed`); a live run's band opens on its bar instead (Alex, 2026-11-30). Plain text on the terminal's own background, so it draws alike everywhere.
- **Seat row**: one line per seat for the whole run: the `▌` edge, the seat's name in bold padded to the longest, the model in `hint`, lighter than the name (a cached or fallen-back seat adds `· cached` or `· fell back` in the state's colour), a 14-cell bar in the state's colour, which gives way first when narrow, down to 5 cells on every row, before the model is cut to end in `…`, and is not drawn at all, on any row, once the pane has no room for those 5 beside the widest note; the name, the time and the button are never cut, and the note gives way last, whole and never cut, with any model left on its row, on a row too narrow for it (a sweep while live, each row's out of step with the one above so they do not move in step; full once answered; a stub on an error; a bare track once cancelled), the time dim (running while live, final once settled), and at the right edge a fixed column with a bracketed button for what the row's key does now: `[ Cancel ]`, `[ Retry ]`, `[ Open ]` or `[ Fold ]`. No glyph or word names the state: the bar's shape and colour do. The row is the seat's fold header, and its answer or error text hangs under it when open, below a hairline; an open seat's row is drawn as a folded one is, its button reading `[ Fold ]`. No seat appears twice.
- **Controls**: the pane's first line, as the workhorses pane opens on its report's age and its buttons: a finished run's summary (`4 of 5 answered · 1 error · 14.2s`) at the left, and at the right edge the buttons that apply now and no others: Fold (with two or more sections to fold and one open) or Expand (with every one closed), Cancel all while a seat can be cancelled. A blank line follows it; a live run with no button that applies draws no such line. The engine draws the pane's own close mark.
- **Heading**: a title in bold `accent`, then a `─` rule in `rule` to the pane's edge, as the claude-bloodhounds pane heads its tables: `Seats` before the first seat row, `▾ Synthesis` or `▸ Synthesis` over the synthesis, which a press folds. A blank line stands above a heading unless the heading comes first. A desktop page draws the title alone, since a row of cells would wrap there.
- **Pane order**: the controls, then for a live run its seats, each open answer under its row, then the synthesis. A finished run with `collapse_when_done` on shows the synthesis open and the seats folded below it, and with it off the live order.
- **Band**: one line above the prompt, one band at a time. While a council run is live: the label, an 8-cell bar in `accent` filled by the share of providers finished, so it shows progress rather than looping, the clock dim, then `· N of M done · <latest event>` in `hint`, `[ Cancel all ]` while a seat is querying, `[ Open pane ]`.  A Dismiss stands last, a column further off, so a press meant for the button before it does not hide the band. The retry offer joins it rather than replacing it: the failure and the seconds until the run retries on its own become the event (`2 of 3 done · kimi failed · retry in 42s`), and `[ Retry ]` `[ Skip ]` stand where `[ Cancel all ]` would (Alex, 2026-11-30). The finished notice and a heads-up note take the line before it. Every band starts at column 0, where the other mods' bands do (Alex, 2026-11-30); the heads-up note keeps its Claude Code shape, its ` ! ` badge in place of the label.

## Known limits

- **A narrow seat row loses its parts by two rules.** The bar, one width on every row, shortens from 14 cells to 5 before any model is cut, and is drawn only while those 5 fit beside the widest note on any row; without it the rows share the cells it held. Each row then cuts its own model to what is left beside its note, and drops the note whole, with the model, only when the note alone does not fit. With a 12-letter name, a 4-character time and a `fell back` seat the bar needs 50 columns and the note 43, so from 34 to 42 that row shows its name, time and button and nothing of its state. Under the 34 that the name, the time and the button take, the row runs past the pane's edge.
- **Widths count UTF-16 code units, not terminal cells.** A model id in wide characters (CJK) takes two cells a character and is counted as one, so its row can run past the pane's edge.
- **A council run is read from the command's words, not by a shell parser.** The command is split into words and segments with quotes honored, and a segment counts as a run when it reads `NAME=value` words, runners with their options, bash, then the script. A heredoc body is read as commands, and so is the rest of a comment after a `;` in it, so `bash <path>/run-council.sh` there opens the pane though nothing runs the script. A run goes unseen when bash carries an option (`bash -x <script>`), when it follows a shell keyword or a wrapper the list does not hold (`then`, `!`, `{`, `sudo`, `xargs`), when a redirection comes before bash, when the script is run without bash or through a variable, in backquotes, inside `bash -c "…"`, or behind an option whose value the runner table does not list (`env -S`, `time -o`). The table holds the value-taking options of `timeout`, `env`, `nice` and `exec` only.
- **The council tool's named-only seats are listed in the mod.** `claude-cli`, `copilot-cli` and `opencode` are named in `hooks/tool.ts` because discovery never lists them. A named-only seat added to the runner is refused by the tool until it is added there. The tool also cannot tell whether a named-only seat is logged in; the run reports that.
