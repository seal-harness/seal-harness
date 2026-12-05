/**
 * The "guessed" marking, clear button, and the live region that says what
 * changed. Extracted from the page so every control marks a guess the same way.
 */

/** The marker's id, so a marked control can point `aria-describedby` at it. */
export function guessMarkId(field: string): string {
  return `guessmark-${field}`
}

/**
 * The marker and its clear button, as a sibling of the control it belongs to.
 *
 * It is deliberately NOT inside a `<label>`: a `<button>` inside a `<label>` is
 * invalid content and clicking it would activate the labelled control. Callers
 * that had a `<label className="chip">` therefore wrap in a `<span className="chip">`
 * and put the `<label>` inside, beside this.
 *
 * `marked` is false whenever the feature is on but this field holds no guess. The
 * slot stays in the DOM then — `visibility: hidden` and `pointer-events: none`,
 * never `display: none` or `hidden`, which would reserve no width and leave the
 * button in the tab order. That fixes tab order (a button appearing mid-composer
 * can steal the stop somebody was heading for) and keeps the layout still. With
 * the feature off the caller renders nothing at all, so the page is byte-identical
 * to before.
 */
export function GuessMark({ field, marked, onClear }: {
  field: string
  marked: boolean
  onClear: () => void
}) {
  const id = guessMarkId(field)
  return (
    <span id={id} className={marked ? 'guessmark guessed' : 'guessmark'}>
      <span className="muted">guessed</span>
      <button
        type="button"
        // The accessible name contains the visible text, so a voice user can say
        // what they see (WCAG 2.5.3).
        aria-label={`Clear the guessed ${field}`}
        // The slot is always in the DOM to reserve its width, but an unmarked one
        // must not be reachable at all: not tabbable and not exposed to assistive
        // technology, or a screen reader would read a "Clear" button for a field
        // holding no guess. `aria-hidden` on the slot plus `tabIndex` here is what
        // makes the reserved slot invisible to every consumer.
        tabIndex={marked ? 0 : -1}
        aria-hidden={!marked}
        onClick={onClear}
      >
        ✕
      </button>
    </span>
  )
}

/**
 * What changed, announced once per settle and only for values that actually
 * changed. Rendered unconditionally so a screen reader keeps one live region
 * rather than a new one per guess.
 */
export function GuessAnnouncer({ message, standing, onClearAll }: {
  message: string
  /** Whether any guess still stands — the standing hint's own condition. */
  standing: boolean
  onClearAll?: () => void
}) {
  return (
    // Rendered unconditionally: one live region for the page's lifetime, so an
    // announcement is never made by a node that has just appeared. `aria-live`
    // carries the field-specific sentence; the standing hint and the clear-all
    // button are what come and go with the last guess.
    <div className="guessrow" aria-live="polite">
      <span className="t-meta muted">
        {standing ? `Guessed from your message and the sessions you have run.${message !== '' ? ` ${message}` : ''}` : message}
      </span>
      {standing && onClearAll !== undefined ? (
        <button type="button" className="linkish" onClick={onClearAll}>Clear all guesses</button>
      ) : null}
    </div>
  )
}
