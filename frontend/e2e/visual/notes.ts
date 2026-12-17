/**
 * What each difference between the app and the design is, and why: the
 * hand-written half of differences.md (report.ts writes the file and fills
 * in the scenes and pixel counts from the run). Keep an item only while the
 * difference is still there; the report images show it.
 */
export type NoteSection = {
  title: string
  /** The scenes the items apply to. */
  scenes: string[]
  intro?: string
  items: string[]
  /** Bugs are listed, not numbered with the differences to approve. */
  numbered?: boolean
}

const both = (...names: string[]) => names.flatMap((n) => [`${n}.light`, `${n}.dark`])
const WIDE = [...both('WorkSession', 'WorkFirstSession', 'SetSkills', 'AutoSchedules'), 'WorkSessionFailed.light', 'WorkFork.light', 'AutoScheduleHelper.light']
const NARROW = [...both('WorkNarrow', 'SetNarrowList', 'SetNarrowEditor'), 'WorkNarrowList.light']
const WITH_LIST = [...both('WorkSession'), 'WorkNarrowList.light', 'WorkSessionFailed.light', 'WorkFork.light']
const SETTINGS = [...both('SetSkills', 'AutoSchedules', 'SetNarrowList', 'SetNarrowEditor'), 'AutoScheduleHelper.light']

export const NOTES: NoteSection[] = [
  {
    title: 'On every app screen',
    scenes: [...WIDE, ...NARROW],
    items: [
      '**Top bar: "Problems" and its count left out.** This app has no Problems page.',
      '**Top bar: "Report a problem" button left out.** Postponed by the owner.',
      '**Top bar: the status icon at the far right has no equivalent in the design.** The design has no such control; Seal draws one 32 px icon for what it can see of its own parts, with the words in its tooltip and label.',
      '**Top bar menu: "Sessions, Files, Settings", not "Sessions, Automation, Settings".** Files has its own page; Schedules and Channels moved into the Settings menu.',
    ],
  },
  {
    title: 'Settings and automation screens',
    scenes: SETTINGS,
    items: [
      '**No session list beside the page, and no "Session list" button in a narrow window.** The list is shown only beside the start, session and fork pages, so the settings list and editor start at the left edge.',
      '**The Settings menu has an "Automation" group with Schedules and Channels; on the schedule screens it replaces the design\'s own Automation menu, and "Settings" is the active top bar item.**',
    ],
  },
  {
    title: 'The session list',
    scenes: WITH_LIST,
    intro: 'Where the list is drawn: the wide screens, and the narrow list opened from the top bar.',
    items: [
      '**Rows show one sub-line.** Seal has no step text ("Waiting for your answer", "Reading files", "Provider rate limit", "Replied, 3 unread"), so that line is left out, and rows are two lines high, denser than the design\'s three, with section headings set apart by a rule.',
      '**The sub-line says "Web · seal-harness", not "You · seal-harness".** Seal only knows a signed-in browser started the session, not who.',
      '**The failed nightly check says "Web", not "Schedule: nightly".** The example session has no channel, and Seal doesn\'t mark sessions a schedule started.',
      '**No unread dot on "Telegram pairing flow".** The app has unread dots, but the example data has no newest-entry time to compare with, so every row reads as seen.',
    ],
  },
  {
    title: 'WorkSession (a session waiting for an answer)',
    scenes: both('WorkSession'),
    items: [
      '**The steps summary ("23 steps, 1 failed, 6 min 12 s") left out.** The page shows messages only; tool steps aren\'t drawn yet. Everything below it moves up.',
      '**Page head: "Started in the web app", not "Started by you".** Same reason as the session list\'s sub-line.',
      '**Page head: "Stop this turn" shown and "Fork" left out.** While a question waits, Seal reports the turn as still running, so the app offers Stop. Fork is offered at each reply that ends a turn, and only when the server lists it; the example data doesn\'t.',
      '**Question card: no "asked 2 min ago", and "Yes, update it" isn\'t drawn as the main button.** The app shows every choice alike.',
      '**"Send answer" is disabled until something is typed.** The design draws it enabled with an empty box.',
      '**The question card\'s header has a fold control, which the design has no equivalent of.** The card sits above the message box, outside the scrolling transcript, so a long question leaves very little to read; folding it down to the header gives that room back. Folded, the header carries the question itself, and the card opens unfolded — the design\'s state is the default.',
      '**Message box: no agent and model pickers; "Attach files" and "Send" instead of "Queue message", with "Answer the question above first. This box does not answer it."** Changing agent or model per message and the waiting-message queue aren\'t built; a message sent while a turn runs is refused.',
      '**Status bar (context use, last turn length, "Waiting for you since 14:15") left out.** Seal doesn\'t send context use or turn timing to the page yet. The message box moves down.',
    ],
  },
  {
    title: 'WorkSessionFailed (the last turn failed)',
    scenes: ['WorkSessionFailed.light'],
    items: [
      '**The failure card says "Turn failed — the provider refused the request: too many requests", with one sentence under it.** Seal sends a fixed headline for each cause, not the provider\'s own words; "What to try" and "Technical details" aren\'t built, so the card is shorter.',
      '**"Send again" instead of "Put message back in the box", and no "Copy report".** Send again only fills the box; it asks before replacing a draft rather than keeping it untouched. This app has no report for a failed turn.',
      '**The person\'s message says "You 03:00", not "Schedule: nightly 03:00 sent automatically"; no steps row; no "Also listed under Problems" line.** The example data has no schedule channel or tool steps, and this app has no Problems page.',
    ],
  },
  {
    title: 'WorkFork (a fork not started yet)',
    scenes: ['WorkFork.light'],
    items: [
      '**Page head: the "Draft, not started" pill has no icon, and the agent is shown without the repository ("seal-coder", not "seal-coder · seal-harness").**',
      '**The copied messages have no "copied, read-only" mark; the reply shows its token count, and the steps row ("23 steps") is left out.** Message rows are drawn as on the session page, and the example data has no tool steps; the whole reply is shown, so the divider sits lower.',
      '**Message box: no agent and model pickers.** A fork keeps the original session\'s agent and model.',
      '**Status bar: no copied context size.** Seal doesn\'t send context use to the page yet; only the number of copied messages is shown.',
    ],
  },
  {
    title: 'WorkFirstSession (no sessions yet)',
    scenes: both('WorkFirstSession'),
    items: [
      '**Agent and model pickers say "Default (seal-coder)" and "Default", not "seal-coder" and "gemma4:31b".** Nothing chosen means the server\'s defaults, and the app says so instead of naming them.',
      '**Repository comes first, before the agent and model pickers; "Attach files" added, so the bar wraps.** The repository is the first choice: one that is picked brings its own agent, so the Agent picker then goes away.',
      '**"Add Seal Harness front matter" and "Use a one-off agent file" (a file, or a pasted definition) added under the message box.** The design offered both when a session was set up.',
      '**The first hint says "Agent and model come from setup unless you choose others here."** No choice is remembered for the next session.',
      '**"Start session" is disabled until something is typed.** The design draws it enabled with an empty box.',
    ],
  },
  {
    title: 'SetSkills',
    scenes: both('SetSkills'),
    items: [
      '**Settings menu: "Standing approvals" and the "System / Setup check" group left out.** Those pages aren\'t built.',
      '**Skills without a group have no "General" heading, and the other group is shown as "release".** Seal stores groups as lowercase names and has no name for "no group".',
      '**Group is a read-only field showing "No group", not a menu; no group pill in the editor head.** The gateway can\'t change a skill\'s group, and this skill has none.',
      '**"Saved 13:40" left out and "Save changes" is disabled until something changes.** The page doesn\'t show when a skill was last saved in an earlier visit.',
      '**The hint says the name and group can\'t be changed here, instead of "Loaded in 3 sessions this week".** Seal doesn\'t count skill loads.',
    ],
  },
  {
    title: 'AutoSchedules',
    scenes: both('AutoSchedules'),
    items: [
      '**Times are in the browser\'s time zone.** The scenes run in UTC, as the references do, so "Last run" and "Next run" read 02:00 where the design (in Berlin time) reads 03:00; the figures box says "Times are in this browser\'s time zone."',
      '**Two hints added: "Up to 4,000 characters. It can\'t start with /." and "Switches the schedule on or off at once."** They move the rest of the form down, so the figures box is cut off at the bottom of the scrolling form.',
      '**"Last run" doesn\'t say "failed".** The failures count is shown beside it instead.',
      '**"Save changes" is disabled until something changes.** As on SetSkills.',
      '**"See all runs" and "Run now" left out.** Run history and running a schedule on demand aren\'t built.',
      '**The schedule hint doesn\'t end with "Next run: tomorrow 03:00".** The next run is shown in the figures box only.',
    ],
  },
  {
    title: 'AutoScheduleHelper',
    scenes: ['AutoScheduleHelper.light'],
    intro: 'The schedule helper opened on nightly. Behind the dialog the page is AutoSchedules, with its differences.',
    items: [
      '**No "Next three runs".** The next run is shown in the figures box only.',
      '**The time zone reads "Europe/Berlin", not "Europe/Berlin (this server)".** The page doesn\'t know the server\'s own time zone.',
    ],
  },
  {
    title: 'OnbSignIn',
    scenes: both('OnbSignIn'),
    items: [
      '**"Technical details" disclosure added below the passkey address.** It explains how sign-in works.',
      '**Help links ("How passkey access works", "Troubleshooting") left out of the side column.** There are no help pages to link to yet.',
    ],
  },
  {
    title: 'Setup',
    scenes: ['Onb2VaultNeedsAge', 'Onb2VaultCannotOpen', 'Onb2VaultYubiKey', 'Onb4KeyRejected', 'Onb4Unreachable', 'Onb4RateLimited', 'Onb4VaultLocked', 'Onb4Connected', 'Onb4ConnectedDetails', 'OnbDoneCheckFailed'].map((n) => `${n}.light`),
    intro: 'Each failure scene is caused by the gateway\'s answer to the person\'s own click, and shows its screen only for its own code.',
    items: [
      '**Choosing a provider and entering its key are one page here, where the design has two (its page 3 and page 4).** So every Onb4 scene shows the whole provider list above the key field and its result, and the rail reads "Step 3 of 4" where the design is on its page 4.',
      '**The final check has a Repository row the design has no page for**, so it counts five checks, not four, and a first run that skips the optional step shows "None yet" there.',
      '**Help links ("Help for this step", "When you need them") left out of the side column.** There are no help pages to link to yet.',
      '**The vault step has no Back button in its footer**, and the finished vault step says "Vault open", not "Local key · age1qx…7k2m": the setup state carries no recipient.',
      '**Technical details name the cause, not an HTTP status or provider address** ("the key was not accepted", "got no answer in time"). The provider test answers with a cause code only; no provider text reaches the page.',
      '**Key rejected and Could not reach: no links to ollama.com, its status page or "Troubleshooting provider keys".** Seal has no such pages, and a provider\'s own pages aren\'t linked from setup yet.',
      '**Could not reach: the details don\'t say "after 10 s".** The provider test has no time limit of its own yet.',
      '**Throttling: no countdown ("Available in 30 seconds").** Seal doesn\'t pass on how long the provider asked to wait, so "Test again" is a normal button with advice to wait. The notice never says the key works.',
      '**No YubiKey answered: the page isn\'t scrolled**, so the card sits lower than in the design.',
      '**Connected: no "Change model" button, and the details list facts (response time, models listed, key checked), not requests.** No list of requests, as decided.',
      '**The final check words its rows and the sentence under them differently** ("3 of 5 checks passed", "Passkey registered for this address"), and has no "Change model" button.',
    ],
  },
  {
    title: 'Narrow windows',
    scenes: NARROW,
    items: [
      '**The narrow session scenes show the waiting session of WorkSession, not the design\'s working one with waiting messages.** The queue isn\'t built, so the example data of WorkSession is reused; the page head, transcript and message box differ for the reasons above.',
      '**The top bar\'s second line holds the menu only, and at 600 px there is no third line.** Problems and "Report a problem" are left out (see every app screen), so everything below moves up 40 px.',
      '**Agents are read only.** The list shows the one example agent, with its provider as Seal names it ("ollama"), and no "New agent" or "Unsaved"; the editor step shows the read-only form (Name, Display name, Provider and Model as text, "All tools", no instructions in the example agent), without Save, Revert, Delete or the unsaved note.',
      '**The "Settings area" menu stays above the editor step.** The design shows only the way back to the list there.',
    ],
  },
  {
    title: 'Dark theme (*.dark scenes)',
    scenes: [],
    intro: 'The same scenes with the system set to dark, against dark references derived from the light screens (not approved as a design yet). Their differences are the light scene\'s, item for item; none is particular to dark. They only report until approved.',
    items: [],
  },
  {
    title: 'Bugs',
    scenes: both('AutoSchedules'),
    intro: 'Differences that look like styling mistakes in the new app rather than intended changes. Reported here only; no product code was changed.',
    numbered: false,
    items: [
      '**Menus (`select`): the chosen value is drawn 1 px lower than in the design.** The box, padding, font and colour are the same in both (seen on the schedule\'s Time zone and Agent menus). Cause not found yet.',
    ],
  },
]
