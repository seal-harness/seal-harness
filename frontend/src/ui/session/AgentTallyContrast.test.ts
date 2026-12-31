import { readFileSync } from 'node:fs'
import { join } from 'node:path'

/**
 * The Sub-agents tally's contrast, measured on the SHIPPED stylesheet.
 *
 * Done-when 11 asks that every state be legible in both themes at the design
 * system's ratios: 4.5:1 for body text, 3:1 for large text and for non-text
 * parts that carry meaning. The mockups' own contrast checker is not evidence
 * for the app — it measures the mockups — so this reads `seal.css` itself and
 * fails if a token drifts below the line.
 *
 * The dots are decorative (`aria-hidden`), and the number beside each one is
 * drawn in `--text`, so the ratio that decides legibility is the number's. The
 * dots are still checked at the non-text ratio, because a dot is how a sighted
 * person finds the counter at a glance.
 */

type Theme = { name: string; tokens: Record<string, string> }

/**
 * The tokens a theme defines, read from its own rule block.
 *
 * Scoped by SELECTOR, not by looking for a token's value: several tokens repeat
 * across the two themes, and searching for `--surface:#FFFFFF` would land in
 * whichever block happened to contain that literal — which is how a version of
 * this test measured the dark theme twice and passed on a broken light token.
 */
function tokensOf(css: string, selector: string): Record<string, string> {
  const at = css.indexOf(selector)
  if (at < 0) throw new Error(`no rule for ${selector} in seal.css`)
  const open = css.indexOf('{', at)
  const close = css.indexOf('}', open)
  const block = css.slice(open, close)
  const out: Record<string, string> = {}
  for (const m of block.matchAll(/--([a-z0-9-]+)\s*:\s*(#[0-9A-Fa-f]{6})/g)) out[m[1]!] = m[2]!
  return out
}

const luminance = (hex: string): number => {
  const h = hex.replace('#', '')
  const channels = [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16) / 255)
  const lin = channels.map((c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4))
  return 0.2126 * lin[0]! + 0.7152 * lin[1]! + 0.0722 * lin[2]!
}

const ratio = (a: string, b: string): number => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x)
  return (hi! + 0.05) / (lo! + 0.05)
}

describe('the sub-agent tally is legible in both themes', () => {
  const css = readFileSync(join(process.cwd(), 'src/styles/seal.css'), 'utf8')
  const themes: Theme[] = [
    { name: 'light', tokens: tokensOf(css, '.seal-light') },
    { name: 'dark', tokens: tokensOf(css, '.seal-dark') },
  ]

  it('finds the tokens it measures', () => {
    for (const t of themes) {
      for (const k of ['surface', 'text', 'acc', 'ok', 'bad', 'warn']) {
        expect(t.tokens[k], `${t.name} --${k}`).toBeTruthy()
      }
    }
  })

  for (const { name, tokens } of themes) {
    it(`draws each counter's dot at 3:1 against the surface (${name})`, () => {
      for (const k of ['acc', 'ok', 'bad', 'warn']) {
        const r = ratio(tokens[k]!, tokens.surface!)
        expect(r, `${name} --${k} on --surface is ${r.toFixed(2)}:1`).toBeGreaterThanOrEqual(3)
      }
    })

    it(`draws the counter's number at 4.5:1 (${name})`, () => {
      const r = ratio(tokens.text!, tokens.surface!)
      expect(r, `${name} --text on --surface is ${r.toFixed(2)}:1`).toBeGreaterThanOrEqual(4.5)
    })
  }
})
