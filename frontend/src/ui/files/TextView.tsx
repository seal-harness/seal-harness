const PRE = { margin: 0, padding: '12px 16px', lineHeight: '20px', background: 'var(--sunken)', borderRadius: 8, overflow: 'auto', whiteSpace: 'pre' } as const

/**
 * A file's text, shown as written. The one place a file's text is drawn
 * (plain text, Markdown source, laid-out JSON), so a code view can take
 * its place later without the page changing.
 */
export function TextView({ text, path }: { text: string; path: string }) {
  const name = path.slice(path.lastIndexOf('/') + 1)
  return <pre className="mono" style={PRE} tabIndex={0} aria-label={`Text of ${name}`}>{text}</pre>
}
