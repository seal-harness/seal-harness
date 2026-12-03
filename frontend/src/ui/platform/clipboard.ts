/**
 * Copy text; false when the browser refused. The Clipboard API is missing on
 * plain http (a Seal on the local network) and can be refused by policy, so
 * an off-screen text box and `execCommand('copy')` stand in for it then.
 */
export async function copyText(text: string): Promise<boolean> {
  if (navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text)
      return true
    } catch {
      // Refused: the older way below may still work.
    }
  }
  return copyByCommand(text)
}

/** The older way: select the text in a hidden text box and ask the browser to copy; the box is always removed. */
function copyByCommand(text: string): boolean {
  const box = document.createElement('textarea')
  box.value = text
  box.setAttribute('readonly', '')
  Object.assign(box.style, { position: 'fixed', top: '0', left: '0', opacity: '0', pointerEvents: 'none' })
  document.body.appendChild(box)
  box.select()
  let ok = false
  try {
    ok = document.execCommand('copy')
  } catch {
    ok = false
  }
  box.remove()
  return ok
}
