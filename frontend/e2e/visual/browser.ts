/**
 * The browser settings every screenshot here is taken with: the design's
 * references and the app's scenes alike. They must stay identical, or the
 * two kinds of picture can't be compared pixel for pixel.
 */

/** Overflowing scroll areas are painted as their own layer; partial
 *  re-painting can change smoothed corner pixels by one level between runs. */
export const LAUNCH_ARGS = ['--disable-partial-raster']

export const CONTEXT = {
  deviceScaleFactor: 1,
  reducedMotion: 'reduce' as const,
  locale: 'en-GB',
  timezoneId: 'UTC',
}
