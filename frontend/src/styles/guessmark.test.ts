import { readFileSync } from 'node:fs'

/**
 * A guess's marker must cost nothing when it is not shown. The marker sits after
 * each picker's chevron, so a slot that reserved its width would leave a gap to
 * the right of every unguessed dropdown — the dropdowns would not line up with
 * the rest of the composer, and the space would look like a missing control.
 *
 * So the rule is asserted here rather than through a render: jsdom does no
 * layout, so a computed-width test would pass whatever the CSS said. This reads
 * the stylesheet, as `tokens.test.ts` does, and pins the two declarations that
 * together decide it: an unguessed marker is `display: none` (no box, no gap, no
 * tab stop), and a guessed one is shown.
 */
const css = readFileSync('src/styles/app.css', 'utf8')

/** The declarations of the rule whose selector is exactly `selector`. */
function rule(selector: string): Map<string, string> {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  const body = css.match(new RegExp(`${escaped}\\s*\\{([^}]*)\\}`))?.[1] ?? ''
  return new Map([...body.matchAll(/([a-z-]+):([^;]+);/g)].map((m) => [m[1]!, m[2]!.replace(/\s+/g, ' ').trim()]))
}

describe('a guessed field\'s marker', () => {
  it('takes no space at all while the field holds no guess', () => {
    const unguessed = rule('.seal .guessmark')
    expect(unguessed.get('display')).toBe('none')
    // The two properties that "reserve the slot" would need are exactly what must
    // NOT be here: either would leave a gap where nothing is shown.
    expect(unguessed.has('visibility')).toBe(false)
    expect(unguessed.has('width')).toBe(false)
  })

  it('is laid out as soon as the field holds a guess', () => {
    const guessed = rule('.seal .guessmark.guessed')
    expect(guessed.get('display')).toContain('inline-flex')
    // Visible again, and reachable: the clear button must be tabbable when marked.
    expect(guessed.has('visibility')).toBe(false)
  })
})
