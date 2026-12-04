import { lazy, Suspense } from 'react'

const PRE = { margin: 0, padding: '12px 16px', lineHeight: '20px', background: 'var(--sunken)', borderRadius: 8, overflow: 'auto', whiteSpace: 'pre' } as const

// The colours, and the highlighter behind them, load only when a file is shown.
const CodeView = lazy(() => import('./CodeView'))

/**
 * A file's text, shown as written, in colour where its language is known.
 * The one place a file's text is drawn (plain text, Markdown source,
 * laid-out JSON). Until the colours load it is the plain text.
 */
export function TextView({ text, path }: { text: string; path: string }) {
  const name = path.slice(path.lastIndexOf('/') + 1)
  const label = `Text of ${name}`
  const plain = <pre className="mono" style={PRE} tabIndex={0} aria-label={label}>{text}</pre>
  return <Suspense fallback={plain}><CodeView text={text} path={path} label={label} style={PRE} /></Suspense>
}
