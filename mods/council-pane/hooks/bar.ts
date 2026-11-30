// ABOUTME: The block bar the pane and the band draw, as the workhorses band draws its own: a block that
// ABOUTME: sweeps a shaded track while a seat has no share to show, or a fill of the share in eighths of a cell

export const BAR_CELLS = 14
// The bars in the bands above the prompt: the progress sweep and the retry countdown.
export const BAND_CELLS = 8

export type BarFill = { kind: 'sweep'; frame: number } | { kind: 'share'; filled: number; total: number } | { kind: 'stub' } | { kind: 'empty' }

const TRACK = '\u2591'
const FILLED = '\u2588'
const SWEEP = FILLED.repeat(4)
const STUB = FILLED.repeat(2)
// A cell's left part, `eighths` (1 to 7) of it filled: U+258F is one eighth, U+2589 seven.
const partCell = (eighths: number): string => (eighths === 0 ? '' : String.fromCharCode(0x2590 - eighths))

// Draws `block` with its first cell at `start`, clipped to the track.
function placed(block: string, start: number, cells: number): string {
  return Array.from({ length: cells }, (_, cell) => block[cell - start] ?? TRACK).join('')
}

// The sweep slides fully off the right edge before it enters again at the
// left, so one cell of it always shows and it never sits at both ends at once.
export function bar(fill: BarFill, cells = BAR_CELLS): string {
  switch (fill.kind) {
    case 'sweep': {
      const trim = Math.max(0, Math.floor((SWEEP.length - cells) / 2))
      const block = SWEEP.slice(trim, trim + Math.min(cells, SWEEP.length))
      const period = cells + block.length - 1
      return placed(block, (fill.frame % period) - (block.length - 1), cells)
    }
    case 'share': {
      // Rounded down, so the bar reads full only when every part is done.
      const eighths = fill.total > 0 ? Math.floor((Math.min(fill.filled, fill.total) / fill.total) * cells * 8) : 0
      const whole = Math.floor(eighths / 8)
      const part = partCell(eighths % 8)
      return FILLED.repeat(whole) + part + TRACK.repeat(cells - whole - part.length)
    }
    case 'stub':
      return placed(STUB.slice(0, cells), 0, cells)
    case 'empty':
      return TRACK.repeat(cells)
  }
}

// A drawn bar cut into its runs of fill and of track, left to right, so the
// track can take a colour of its own.
export function barParts(drawn: string): { text: string; track: boolean }[] {
  return (drawn.match(new RegExp(`${TRACK}+|[^${TRACK}]+`, 'g')) ?? []).map(text => ({ text, track: text[0] === TRACK }))
}
