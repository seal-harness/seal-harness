// Positive control: the report dialog's ordinary imports and reads are legal -
// only the capture routes are closed. No `// expect:` marks: this file must lint
// completely clean, and an unexpected error would fail the self-test.
import type { BugReport } from './report'

export const headline = (r: BugReport) => r.text
export const page = () => window.location.pathname
