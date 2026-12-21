import { expect, test, type Page } from '@playwright/test'
import { statusSettled } from './status'

/**
 * "Same facts in every view": what a person sees about one session, read
 * from a page as plain data, and a check that a live page, the same page
 * after a reload and a second tab opened on the session all show the same.
 *
 * Only what is drawn is read, never the app's own state, so two views that
 * disagree are caught however the app got there.
 */

/** One row of the transcript. */
export type RowFacts = {
  /** Who the row says wrote it ("You", the agent's name, "Seal"). */
  author: string
  /** The rest of the row's heading: time, model, tokens. */
  meta: string[]
  /** The row's text, whitespace folded. A reply still being written reads `<being written>` plus its start. */
  text: string
  /** The reply is still being written. */
  writing: boolean
}

export type SessionFacts = {
  title: string
  /** The pill beside the title, or null when there is none. */
  pill: string | null
  /** Where the session came from, as the page head says it. */
  origin: string
  /** The page head's buttons, with `(off)` after a disabled one. */
  headButtons: string[]
  /** Short notes the page head shows (a refused Stop, a failed archive). */
  headNotes: string[]
  /** The group the session's row is listed under in the session list, and the row's icon. */
  list: { group: string | null; icon: string | null }
  /** What the transcript area shows: its rows, or the empty / loading / failed note. */
  transcript: { state: 'rows' | 'empty' | 'loading' | 'failed'; rows: RowFacts[] }
  /** The line above the transcript (missed updates). */
  topLine: string | null
  /** The working line under the transcript ("… is working"). */
  workingLine: string | null
  /** Notices on the page (archived, disconnected), question and approval cards. */
  notices: string[]
  cards: { kind: string; head: string; buttons: string[] }[]
  /** The line under the message box, or null when there is none. */
  statusBar: string | null
  /** The message box. */
  box: {
    enabled: boolean
    placeholder: string
    /** The note beside Send: how to send, or why nothing can be sent. */
    note: string
    sendEnabled: boolean
    /** The text in the box: kept per browser tab, so a second tab legitimately has none. */
    draft: string
  }
  /** The top bar's status words: the connection state, or the server's summary. */
  connection: string
}

const fold = (s: string | null | undefined): string => (s ?? '').replace(/\s+/g, ' ').trim()

/** Reads what the session page shows about the session `id`. */
export async function readFacts(page: Page, id: string): Promise<SessionFacts> {
  return page.evaluate((sessionId) => {
    const fold = (s: string | null | undefined): string => (s ?? '').replace(/\s+/g, ' ').trim()
    const main = document.querySelector('main[aria-label="Session"]')
    const head = main?.querySelector('.page-head')
    const pill = head?.querySelector('.pill')
    // The title's own button is the title, read below; the chat channel's Copy belongs to the tab, not the state.
    // The detail control (1 of 3 …) is this tab's own reading preference, like the reading place:
    // it says nothing about the session, and reading it here made every view disagree with every
    // other by three buttons. Selected by its role and name, not a class, so a restyle cannot
    // silently put the buttons back into the facts.
    const headButtons = Array.from(head?.querySelectorAll('button') ?? []).filter((b) => !b.closest('h1, .chat-address, [role="group"][aria-label="Detail, less to more"]')).map((b) => {
      // The Files button carries "open" while the panel is open: that is this tab's own layout.
      const name = fold(b.childNodes.length ? Array.from(b.childNodes).filter((n) => !(n instanceof Element && n.classList.contains('t-meta'))).map((n) => n.textContent).join('') : b.textContent)
      return b.disabled ? `${name} (off)` : name
    })
    const headNotes = Array.from(head?.querySelectorAll('[role="status"]') ?? []).map((n) => fold(n.textContent))

    // The session list: the row's group is the last group heading before it.
    const rail = document.querySelector('nav[aria-label="Sessions"]')
    let group: string | null = null
    let icon: string | null = null
    // The row is a WRAPPER div with two anchors to the same place, so query the
    // wrapper and read the href from its a.srow-main. The group walk must then
    // start from the wrapper: the anchor is the wrapper's FIRST child, so
    // previousElementSibling on it is null and the group would be lost.
    const row = rail?.querySelector(`div.srow[data-session-id="${CSS.escape(sessionId)}"]`)
    if (row) {
      icon = row.querySelector('.srow-icon[role="img"]')?.getAttribute('aria-label') ?? null
      let el: Element | null = row.previousElementSibling
      while (el && !el.classList.contains('rail-group')) el = el.previousElementSibling
      group = el ? fold(el.querySelector('span')?.textContent) : null
    }

    const section = main?.querySelector('section.transcript')
    // Who wrote a row, from its accessible name when it has one: a message of the reader's own
    // no longer carries a "You" line (the name is plain from where it stands), so the name the
    // row already gives assistive technology is the one fact both kinds of row share.
    const authorOf = (a: Element): string => {
      const named = /^Message from (.+)$/.exec(a.getAttribute('aria-label') ?? '')
      if (named) return fold(named[1])
      return fold(a.querySelector('.msg-meta > *')?.textContent)
    }
    const rows = Array.from(section?.querySelectorAll('article.msg') ?? []).map((a) => {
      const meta = Array.from(a.querySelector('.msg-meta')?.children ?? []).map((c) => fold(c.textContent))
      const writing = a.querySelector('[aria-busy="true"]') !== null
      const body = fold(Array.from(a.children).filter((c) => !c.classList.contains('msg-meta') && !c.classList.contains('msg-foot')).map((c) => (c as HTMLElement).innerText).join('\n'))
      // A reply being written differs from moment to moment; its start is enough.
      const text = writing ? `<being written> ${body.slice(0, 40)}` : body
      return { author: authorOf(a), meta: meta.slice(1), text, writing }
    })
    const state: 'rows' | 'empty' | 'loading' | 'failed' =
      section?.getAttribute('aria-busy') === 'true' ? 'loading'
      : section?.querySelector('.fail[role="alert"]') ? 'failed'
      : section?.querySelector('.empty') ? 'empty'
      : 'rows'

    const working = Array.from(main?.querySelectorAll('.result.is-working') ?? []).find((n) => !section?.contains(n))
    const composer = main?.querySelector('.composer')
    const textarea = composer?.querySelector('textarea')
    const send = Array.from(composer?.querySelectorAll('button') ?? []).find((b) => /^(Send|Sending)$/.test(fold(b.textContent)))
    const note = composer?.querySelector('.composer-bar > .push')
    const statusBar = main?.querySelector('.statusbar')
    return {
      title: fold(head?.querySelector('h1')?.textContent),
      pill: pill ? fold(pill.textContent) : null,
      origin: fold(head?.querySelector(':scope > .t-meta.nowrap')?.textContent),
      headButtons,
      headNotes,
      list: { group, icon },
      transcript: { state, rows: state === 'rows' ? rows : [] },
      // The line above the transcript, whether it is the transient status or the top of the session.
      topLine: (() => {
        const line = main?.querySelector('.topline, .sessionstart')
        return line ? fold(line.textContent) : null
      })(),
      workingLine: working ? fold(working.textContent) : null,
      notices: Array.from(main?.querySelectorAll('.notice') ?? []).map((n) => fold(n.querySelector('.t-label')?.textContent ?? n.textContent)),
      cards: Array.from(main?.querySelectorAll('.dock .ask') ?? []).map((c) => ({
        kind: c.getAttribute('aria-label') ?? '',
        head: fold(c.textContent).slice(0, 200),
        buttons: Array.from(c.querySelectorAll('button')).map((b) => fold(b.textContent)),
      })),
      // A running clock ([data-clock]) differs from moment to moment; it is left out.
      statusBar: statusBar ? fold(Array.from(statusBar.children).filter((c) => !c.hasAttribute('data-clock')).map((c) => c.textContent).join(' ')) : null,
      box: {
        enabled: textarea ? !textarea.disabled : false,
        placeholder: textarea?.getAttribute('placeholder') ?? '',
        note: fold(note?.textContent),
        sendEnabled: send ? !send.disabled : false,
        draft: textarea?.value ?? '',
      },
      // Once the summary is known the status is one icon: its words are its label, not text.
      connection: fold((() => {
        const el = document.querySelector('.topbar .health')
        if (!el) return null
        const named = /^Status: (.*)$/.exec(el.getAttribute('aria-label') ?? '')
        return named ? named[1] : el.textContent
      })()),
    }
  }, id)
}

/**
 * Facts that legitimately differ between two views, by name:
 * - `draft`: the message box text is kept per browser tab (sessionStorage), so a
 *   second tab or another tab's page starts empty. Send's enabled state follows
 *   the draft, so it is compared only when the drafts are the same.
 * Everything else must match.
 */
export type Allowed = 'draft'

/** The facts with the allowed differences taken out, ready to compare. */
export function comparable(f: SessionFacts, other: SessionFacts, allow: readonly Allowed[] = ['draft']): Omit<SessionFacts, 'box'> & { box: Partial<SessionFacts['box']> } {
  const box: Partial<SessionFacts['box']> = { ...f.box }
  if (allow.includes('draft')) {
    delete box.draft
    if (f.box.draft !== other.box.draft) delete box.sendEnabled
  }
  return { ...f, box }
}

/** The facts that differ between two reads, as `field: a ≠ b` lines (empty when they agree). */
export function differences(a: SessionFacts, b: SessionFacts, allow: readonly Allowed[] = ['draft']): string[] {
  const x = comparable(a, b, allow) as Record<string, unknown>
  const y = comparable(b, a, allow) as Record<string, unknown>
  const out: string[] = []
  const walk = (path: string, p: unknown, q: unknown) => {
    if (JSON.stringify(p) === JSON.stringify(q)) return
    if (p && q && typeof p === 'object' && typeof q === 'object' && !Array.isArray(p) && !Array.isArray(q)) {
      for (const k of new Set([...Object.keys(p), ...Object.keys(q)])) walk(path ? `${path}.${k}` : k, (p as Record<string, unknown>)[k], (q as Record<string, unknown>)[k])
      return
    }
    out.push(`${path}: ${JSON.stringify(p)} ≠ ${JSON.stringify(q)}`)
  }
  walk('', x, y)
  return out
}

/**
 * The session page has drawn what it knows: title, list and transcript loaded.
 *
 * The transcript wait is 15s, not Playwright's 5s default. `DEFAULT_DEADLINE_MS`
 * (core/api/client.ts) lets the app itself wait 15s for a transcript before it
 * gives up, so a page still legitimately loading at 6s is not "settled but
 * slow" — it is a page the helper gave up on, and the caller then interacts
 * with a transcript that has not rendered. CI has served this fetch in 18s
 * under load, which is what made click-a-late-message tests flake.
 */
export async function settled(page: Page): Promise<void> {
  const main = page.locator('main[aria-label="Session"]')
  await expect(main).toBeVisible()
  await expect(main.locator('section.transcript')).not.toHaveAttribute('aria-busy', 'true', { timeout: 15_000 })
  await expect(page.locator('nav[aria-label="Sessions"] .srow, nav[aria-label="Sessions"] .hint').first()).toBeVisible()
  await statusSettled(page, 15_000)
}

/** The session-list row mark that goes with the page head's pill (null: not in an open group). */
export function markForPill(pill: string | null): string | null {
  if (pill === null) return 'Idle'
  if (pill.startsWith('Archived')) return null
  if (pill.startsWith('Waiting for you')) return 'Needs you'
  if (pill.startsWith('Working') || pill.startsWith('Stopping')) return 'Working'
  if (pill.startsWith('Failed')) return 'Failed'
  return `<a mark for "${pill}">`
}

/**
 * Waits until the session list marks the session's row as the page head
 * shows it, and fails when that takes longer than `timeout`
 * (the head and the list follow the same frames, so they should agree at
 * once). Returns how long it took, in milliseconds.
 */
export async function expectListFollowsHead(page: Page, id: string, timeout = 1_000): Promise<number> {
  const start = Date.now()
  await expect.poll(async () => {
    const f = await readFacts(page, id)
    const wanted = markForPill(f.pill)
    return f.list.icon === wanted ? 'agree' : `head ${JSON.stringify(f.pill)} wants ${JSON.stringify(wanted)}, list shows ${JSON.stringify(f.list.icon)}`
  }, { message: 'the session list shows the state the page head shows', timeout, intervals: [25] }).toBe('agree')
  const took = Date.now() - start
  test.info().annotations.push({ type: 'list lag', description: `${took} ms` })
  return took
}

/** Opens the session in a page (the new app). */
export async function openSession(page: Page, id: string): Promise<void> {
  await page.goto(`/sessions/${id}`)
  await settled(page)
}

/**
 * Waits until `other` shows the same facts as `reference` (a page, or a read of
 * one), and fails with the fields that still differ.
 */
export async function expectAgree(reference: Page | (() => Promise<SessionFacts>), other: Page, id: string, opts: {
  label?: string; allow?: readonly Allowed[]; timeout?: number
} = {}): Promise<void> {
  const read = typeof reference === 'function' ? reference : () => readFacts(reference, id)
  await expect.poll(async () => differences(await read(), await readFacts(other, id), opts.allow ?? ['draft']), {
    message: `${opts.label ?? 'The other view'} shows different facts than the live page`,
    timeout: opts.timeout ?? 15_000,
  }).toEqual([])
}

/**
 * Compares what the live page shows with what the same page shows after a
 * reload and with what a second tab (same signed-in state) shows. Each view
 * is given time to catch up; the check fails with the fields that still
 * differ. `views` names the views compared: by default both.
 *
 * `expected` is checked on the live page first, giving it time to settle
 * (a part of the page that never catches up fails here, naming the part),
 * and then on every other view once it agrees with the live page.
 *
 * The live page is read again on every attempt, so a state that moves on
 * (a turn ending) is compared as it is at that moment, never against a stale read.
 */
export async function expectSameFacts(live: Page, id: string, opts: {
  allow?: readonly Allowed[]
  /** Checked on every view's facts once they agree: the facts a person must see in this state. */
  expected?: (f: SessionFacts) => void
  views?: readonly ('reload' | 'second-tab')[]
  timeout?: number
} = {}): Promise<SessionFacts> {
  const allow = opts.allow ?? ['draft']
  const timeout = opts.timeout ?? 15_000
  await settled(live)
  await expectListFollowsHead(live, id)
  let before = await readFacts(live, id)
  if (opts.expected) {
    const check = opts.expected
    await expect(async () => { before = await readFacts(live, id); check(before) }, 'the live page shows the facts of this state').toPass({ timeout })
  }

  const agree = async (other: Page, label: string, reference: () => Promise<SessionFacts>) => {
    await expectAgree(reference, other, id, { label, allow, timeout })
    opts.expected?.(await readFacts(other, id))
  }

  const views = opts.views ?? ['reload', 'second-tab']
  // The second tab first: the live page is still the one that saw everything happen.
  if (views.includes('second-tab')) {
    const second = await live.context().newPage()
    try {
      await openSession(second, id)
      await agree(second, 'A second tab', () => readFacts(live, id))
    } finally {
      await second.close()
    }
  }
  if (views.includes('reload')) {
    // A reload replaces the live page, so compare against what it showed just before.
    const shown = await readFacts(live, id)
    await live.reload()
    await settled(live)
    await agree(live, 'The page after a reload', async () => shown)
  }
  return before
}

export { fold }

/**
 * Every row of the transcript as `author: text`, scrolling from the end to
 * the start (only rows near the view are on the page). Each look must
 * overlap the rows already seen, so the looks join into the whole list;
 * null when they do not (the rows changed while being read), to read again.
 */
export async function allRows(page: Page): Promise<string[] | null> {
  const scroller = page.locator('section.transcript')
  type Seen = { key: string; row: string }
  let all: Seen[] = []
  for (let look = 0; look < 400; look++) {
    const rows: Seen[] = await page.locator('section.transcript article').evaluateAll((els) => els.map((el) => {
      const fold = (s: string | null | undefined): string => (s ?? '').replace(/\s+/g, ' ').trim()
      const named = /^Message from (.+)$/.exec(el.getAttribute('aria-label') ?? '')
      const author = named ? fold(named[1]) : fold(el.querySelector('.msg-meta > *')?.textContent)
      const body = fold(Array.from(el.children).filter((c) => !c.classList.contains('msg-meta') && !c.classList.contains('msg-foot')).map((c) => (c as HTMLElement).innerText).join('\n'))
      return { key: el.getAttribute('data-scroll-key') ?? '', row: `${author}: ${body}` }
    }))
    if (all.length === 0) all = rows
    else {
      const join = rows.findIndex((r) => r.key === all[0]!.key)
      // The rows changed under the reader (still catching up): no whole list this time.
      if (join < 0) return null
      all = [...rows.slice(0, join), ...all]
    }
    const top = await scroller.evaluate((el) => el.scrollTop)
    if (top <= 0) break
    await scroller.evaluate((el) => { el.scrollTop = Math.max(0, el.scrollTop - el.clientHeight / 2) })
    await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))))
  }
  // Back to the end, where the page follows new rows.
  await scroller.evaluate((el) => { el.scrollTop = el.scrollHeight })
  return all.map((r) => r.row)
}
