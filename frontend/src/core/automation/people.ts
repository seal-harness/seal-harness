// Checks for the people a channel lets write. The gateway stores only the
// sender ids, so names are not asked for.

export type Checked = { ok: true; value: string } | { ok: false; problem: string }

/** A Telegram user id: digits only. */
export function checkTelegramId(text: string, listed: readonly string[]): Checked {
  const t = text.trim()
  if (!t) return { ok: false, problem: 'Enter their Telegram ID.' }
  if (!/^\d+$/.test(t)) return { ok: false, problem: 'A Telegram ID is digits only, such as 100000001.' }
  if (t.length > 20) return { ok: false, problem: `A Telegram ID has at most 20 digits, and this has ${t.length}.` }
  if (listed.includes(t)) return { ok: false, problem: 'This person is already on the list.' }
  return { ok: true, value: t }
}

/**
 * A phone number in international form, written as + and digits. Spaces,
 * dashes, dots and brackets are dropped, and a leading 00 counts as +. Only
 * the length is checked here, not each country's own rules.
 */
export function checkPhone(text: string, listed: readonly string[] = []): Checked {
  const t = text.trim().replace(/[\s().-]/g, '').replace(/^00/, '+')
  if (!t) return { ok: false, problem: 'Enter the phone number.' }
  if (!t.startsWith('+')) return { ok: false, problem: 'Start with + and the country code, such as +44 7700 900188.' }
  const digits = t.slice(1)
  if (!/^\d+$/.test(digits)) return { ok: false, problem: 'Use only digits after the +. Spaces and dashes are fine.' }
  if (digits.length < 8) return { ok: false, problem: `Too short for a number with its country code. It needs at least 8 digits after the +, and this has ${digits.length}.` }
  if (digits.length > 15) return { ok: false, problem: `Too long. A phone number has at most 15 digits after the +, and this has ${digits.length}.` }
  if (listed.includes(t)) return { ok: false, problem: 'This number is already on the list.' }
  return { ok: true, value: t }
}
