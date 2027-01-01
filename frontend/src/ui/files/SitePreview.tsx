import { useEffect, useRef } from 'react'
import { useLayout } from '../shell/layout'
import { WarnTriangle } from '../kit/icons'

/**
 * The site preview in the file pane: a header naming the site's root with
 * **Done**, and the site itself in an iframe.
 *
 * The `sandbox` attribute is the load-bearing half of the "nothing runs"
 * promise. A response CSP binds the document it is delivered with; the
 * attribute binds the browsing context and survives navigation. With
 * `allow-same-origin` and no `allow-scripts` the page can load its own
 * stylesheet and images (an opaque origin would get 401s from the gateway's
 * own asset routes) and still cannot run the site's script. Removing a
 * sandbox flag needs script, so the page cannot escape it.
 *
 * No Back, no history plumbing: there is no script in the frame to report a
 * navigation, and the pane is not a browser.
 */
export function SitePreview({ root, url, warning, onDone }: {
  root: string
  url: string
  /** The folder's sensitive-files warning, when it carries one. */
  warning?: string | null
  onDone: () => void
}) {
  const { slim } = useLayout()
  const head = useRef<HTMLHeadingElement | null>(null)
  // The pane just swapped: put the person on the thing that replaced it.
  useEffect(() => { head.current?.focus() }, [])
  return (
    <section className="editor site-preview-editor" aria-label={`Site preview ${root}`}>
      <div className="page-head site-preview-head">
        <h2 className="t-head wrap" tabIndex={-1} ref={head}>{root}</h2>
        <span className="row push" style={{ gap: 8 }}>
          <button type="button" className="btn btn-sm" onClick={onDone}>Done</button>
        </span>
      </div>
      <div className="editor-body site-preview">
        {warning ? (
          // In a narrow window the folder column is hidden, so this copy is
          // the only one and must be announced; in a wide one both are on
          // screen, so this one is hidden from AT and the column's stays the
          // announced one — one warning, said once.
          slim
            ? <div className="files-warning" role="status"><WarnTriangle /><span>{warning}</span></div>
            : <div className="files-warning" aria-hidden="true"><WarnTriangle /><span>{warning}</span></div>
        ) : null}
        <iframe
          className="site-frame"
          title={`Preview of ${root}`}
          sandbox="allow-same-origin"
          src={url}
        />
      </div>
    </section>
  )
}

/**
 * The pane's answer for a folder whose listing is complete and has no
 * index.html: the requirement's two lines, and no frame at all. Reuses the
 * pane-text pattern (an empty editor's card), not a new component.
 */
export function SitePreviewNoIndex({ root, onDone }: { root: string; onDone: () => void }) {
  const head = useRef<HTMLHeadingElement | null>(null)
  useEffect(() => { head.current?.focus() }, [])
  return (
    <section className="editor" aria-label={`Site preview ${root}`}>
      <div className="page-head site-preview-head">
        <h2 className="t-head wrap" tabIndex={-1} ref={head}>{root}</h2>
        <span className="row push" style={{ gap: 8 }}>
          <button type="button" className="btn btn-sm" onClick={onDone}>Done</button>
        </span>
      </div>
      <div className="editor-body">
        <div className="empty" style={{ alignItems: 'flex-start', padding: 24 }}>
          <span className="t-label">No index.html in {root}.</span>
          <span className="muted">Choose the folder that holds the site and press Preview site.</span>
        </div>
      </div>
    </section>
  )
}
