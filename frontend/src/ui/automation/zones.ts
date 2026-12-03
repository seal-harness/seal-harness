/** The time zone names this browser knows, for the time zone list. */
export function browserZones(): string[] {
  const intl = Intl as unknown as { supportedValuesOf?: (key: 'timeZone') => string[] }
  try { return intl.supportedValuesOf?.('timeZone') ?? [] } catch { return [] }
}

/** The options of a list: the known values, with the current value kept even when unknown. */
export function withCurrent(values: readonly string[], current: string): string[] {
  return current && !values.includes(current) ? [current, ...values] : [...values]
}
