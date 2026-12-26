# Differences from the design

<!-- Written by e2e/visual/report.ts after every full `npm run test:visual`.
     Edit the explanations in e2e/visual/notes.ts, not here. -->

Every difference the visual scenes find between the new app and the design's
references, with its likely cause. **The owner approves or rejects them scene
by scene;** a scene with no approval in `approved.json` only reports. Once
approved, a scene fails as soon as its screenshot changes at all.

Last full run: Linux, chromium 156.0.8078.4. 30 scenes, 30 not approved yet. Every pixel counts; nothing is masked and there is no tolerance.

## Scenes

| Scene | Differing pixels | Share | Gate | Screenshot SHA-256 |
|---|---:|---:|---|---|
| AutoScheduleHelper.light | 616,039 of 1,296,000 | 47.5% | reported: not approved yet | `1b1175af451f` |
| AutoSchedules.dark | 739,458 of 1,296,000 | 57.1% | reported: dark scene, not approved yet | `f040b7927f42` |
| AutoSchedules.light | 738,349 of 1,296,000 | 57.0% | reported: not approved yet | `a51567add617` |
| Onb2VaultCannotOpen.light | 256,511 of 912,000 | 28.1% | reported: not approved yet | `85bf5bd95556` |
| Onb2VaultNeedsAge.light | 50,090 of 912,000 | 5.5% | reported: not approved yet | `5629f03850fe` |
| Onb2VaultYubiKey.light | 302,219 of 912,000 | 33.1% | reported: not approved yet | `b142c688d6b1` |
| Onb4Connected.light | 238,356 of 912,000 | 26.1% | reported: not approved yet | `008d5102774d` |
| Onb4ConnectedDetails.light | 339,332 of 912,000 | 37.2% | reported: not approved yet | `0ef8e0506d48` |
| Onb4KeyRejected.light | 239,290 of 912,000 | 26.2% | reported: not approved yet | `059921897a6e` |
| Onb4RateLimited.light | 265,780 of 912,000 | 29.1% | reported: not approved yet | `b32845358c62` |
| Onb4Unreachable.light | 244,684 of 912,000 | 26.8% | reported: not approved yet | `ae7c6ee7b7b1` |
| Onb4VaultLocked.light | 252,811 of 912,000 | 27.7% | reported: not approved yet | `357cf5c11ecc` |
| OnbDoneCheckFailed.light | 156,144 of 912,000 | 17.1% | reported: not approved yet | `26a6e7ba022b` |
| OnbSignIn.dark | 50,404 of 912,000 | 5.5% | reported: dark scene, not approved yet | `f74830dcc523` |
| OnbSignIn.light | 50,294 of 912,000 | 5.5% | reported: not approved yet | `03c53202d679` |
| SetNarrowEditor.dark | 294,225 of 540,000 | 54.5% | reported: dark scene, not approved yet | `62956a6abbfd` |
| SetNarrowEditor.light | 293,752 of 540,000 | 54.4% | reported: not approved yet | `6e366cec1227` |
| SetNarrowList.dark | 219,622 of 540,000 | 40.7% | reported: dark scene, not approved yet | `0894f10325f5` |
| SetNarrowList.light | 219,537 of 540,000 | 40.7% | reported: not approved yet | `e25a8a60555b` |
| SetSkills.dark | 657,955 of 1,296,000 | 50.8% | reported: dark scene, not approved yet | `12dca59abb37` |
| SetSkills.light | 656,544 of 1,296,000 | 50.7% | reported: not approved yet | `fc5986effef6` |
| WorkFirstSession.dark | 116,151 of 1,296,000 | 9.0% | reported: dark scene, not approved yet | `920f090d886b` |
| WorkFirstSession.light | 115,946 of 1,296,000 | 8.9% | reported: not approved yet | `065cb56829a8` |
| WorkFork.light | 183,480 of 1,296,000 | 14.2% | reported: not approved yet | `e13b4825a8b1` |
| WorkNarrow.dark | 263,067 of 720,000 | 36.5% | reported: dark scene, not approved yet | `8c6f28941e04` |
| WorkNarrow.light | 261,482 of 720,000 | 36.3% | reported: not approved yet | `e1292e1ed352` |
| WorkNarrowList.light | 209,080 of 720,000 | 29.0% | reported: not approved yet | `0a9e88c3956e` |
| WorkSession.dark | 250,292 of 1,296,000 | 19.3% | reported: dark scene, not approved yet | `ee887fe60585` |
| WorkSession.light | 247,366 of 1,296,000 | 19.1% | reported: not approved yet | `13e2681f1cbe` |
| WorkSessionFailed.light | 297,832 of 1,296,000 | 23.0% | reported: not approved yet | `6bf7f8783bb5` |

## How to approve a scene

In `frontend/`, inside the Nix shell:

1. `npm run test:visual`, then open `test-results/visual-report/index.html`
   and look at the scene's expected, actual and difference images, with its
   explanations below.
2. `npm run visual:approve -- <scene> --by "<your name>" --why "<reason>"`,
   and type `yes`. It records the SHA-256 of the actual screenshot in
   `e2e/visual/approved.json` with your name, the date and the reason.
3. Commit `approved.json`. To reject a difference, leave the scene unapproved
   and open an issue for the fix.

## On every app screen

Scenes: WorkSession.light, WorkSession.dark, WorkFirstSession.light, WorkFirstSession.dark, SetSkills.light, SetSkills.dark, AutoSchedules.light, AutoSchedules.dark, WorkSessionFailed.light, WorkFork.light, AutoScheduleHelper.light, WorkNarrow.light, WorkNarrow.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, WorkNarrowList.light.

1. **Top bar: "Problems" and its count left out.** This app has no Problems page.
2. **Top bar: "Report a problem" button left out.** Postponed by the owner.
3. **Top bar menu: "Sessions, Files, Settings", not "Sessions, Automation, Settings".** Files has its own page; Schedules and Channels moved into the Settings menu.

## Settings and automation screens

Scenes: SetSkills.light, SetSkills.dark, AutoSchedules.light, AutoSchedules.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, AutoScheduleHelper.light.

4. **No session list beside the page, and no "Session list" button in a narrow window.** The list is shown only beside the start, session and fork pages, so the settings list and editor start at the left edge.
5. **The Settings menu has an "Automation" group with Schedules and Channels; on the schedule screens it replaces the design's own Automation menu, and "Settings" is the active top bar item.**

## The session list

Where the list is drawn: the wide screens, and the narrow list opened from the top bar.

Scenes: WorkSession.light, WorkSession.dark, WorkNarrowList.light, WorkSessionFailed.light, WorkFork.light.

6. **Rows show one sub-line.** Seal has no step text ("Waiting for your answer", "Reading files", "Provider rate limit", "Replied, 3 unread"), so that line is left out, and rows are two lines high, denser than the design's three, with section headings set apart by a rule.
7. **The sub-line says "Web · seal-harness", not "You · seal-harness".** Seal only knows a signed-in browser started the session, not who.
8. **The failed nightly check says "Web", not "Schedule: nightly".** The example session has no channel, and Seal doesn't mark sessions a schedule started.
9. **No unread dot on "Telegram pairing flow".** The app has unread dots, but the example data has no newest-entry time to compare with, so every row reads as seen.

## WorkSession (a session waiting for an answer)

Scenes: WorkSession.light, WorkSession.dark.

10. **The steps summary ("23 steps, 1 failed, 6 min 12 s") left out.** The page shows messages only; tool steps aren't drawn yet. Everything below it moves up.
11. **Page head: "Started in the web app", not "Started by you".** Same reason as the session list's sub-line.
12. **Page head: "Stop this turn" shown and "Fork" left out.** While a question waits, Seal reports the turn as still running, so the app offers Stop. Fork is offered at each reply that ends a turn, and only when the server lists it; the example data doesn't.
13. **Question card: no "asked 2 min ago", and "Yes, update it" isn't drawn as the main button.** The app shows every choice alike.
14. **"Send answer" is disabled until something is typed.** The design draws it enabled with an empty box.
15. **The question card's header has a fold control, which the design has no equivalent of.** The card sits above the message box, outside the scrolling transcript, so a long question leaves very little to read; folding it down to the header gives that room back. Folded, the header carries the question itself, and the card opens unfolded — the design's state is the default.
16. **Message box: no agent and model pickers; "Attach files" and "Send" instead of "Queue message", with "Answer the question above first. This box does not answer it."** Changing agent or model per message and the waiting-message queue aren't built; a message sent while a turn runs is refused.
17. **Status bar (context use, last turn length, "Waiting for you since 14:15") left out.** Seal doesn't send context use or turn timing to the page yet. The message box moves down.

## WorkSessionFailed (the last turn failed)

Scenes: WorkSessionFailed.light.

18. **The failure card says "Turn failed — the provider refused the request: too many requests", with one sentence under it.** Seal sends a fixed headline for each cause, not the provider's own words; "What to try" and "Technical details" aren't built, so the card is shorter.
19. **"Send again" instead of "Put message back in the box", and no "Copy report".** Send again only fills the box; it asks before replacing a draft rather than keeping it untouched. This app has no report for a failed turn.
20. **The person's message says "You 03:00", not "Schedule: nightly 03:00 sent automatically"; no steps row; no "Also listed under Problems" line.** The example data has no schedule channel or tool steps, and this app has no Problems page.

## WorkFork (a fork not started yet)

Scenes: WorkFork.light.

21. **Page head: the "Draft, not started" pill has no icon, and the agent is shown without the repository ("seal-coder", not "seal-coder · seal-harness").**
22. **The copied messages have no "copied, read-only" mark; the reply shows its token count, and the steps row ("23 steps") is left out.** Message rows are drawn as on the session page, and the example data has no tool steps; the whole reply is shown, so the divider sits lower.
23. **Message box: no agent and model pickers.** A fork keeps the original session's agent and model.
24. **Status bar: no copied context size.** Seal doesn't send context use to the page yet; only the number of copied messages is shown.

## WorkFirstSession (no sessions yet)

Scenes: WorkFirstSession.light, WorkFirstSession.dark.

25. **Agent and model pickers say "Default (seal-coder)" and "Default", not "seal-coder" and "gemma4:31b".** Nothing chosen means the server's defaults, and the app says so instead of naming them.
26. **Repository comes first, before the agent and model pickers; "Attach files" added, so the bar wraps.** The repository is the first choice: one that is picked brings its own agent, so the Agent picker then goes away.
27. **"Add Seal Harness front matter" and "Use a one-off agent file" (a file, or a pasted definition) added under the message box.** The design offered both when a session was set up.
28. **The first hint says "Agent and model come from setup unless you choose others here."** No choice is remembered for the next session.
29. **"Start session" is disabled until something is typed.** The design draws it enabled with an empty box.

## SetSkills

Scenes: SetSkills.light, SetSkills.dark.

30. **Settings menu: "Standing approvals" and the "System / Setup check" group left out.** Those pages aren't built.
31. **Skills without a group have no "General" heading, and the other group is shown as "release".** Seal stores groups as lowercase names and has no name for "no group".
32. **Group is a read-only field showing "No group", not a menu; no group pill in the editor head.** The gateway can't change a skill's group, and this skill has none.
33. **"Saved 13:40" left out and "Save changes" is disabled until something changes.** The page doesn't show when a skill was last saved in an earlier visit.
34. **The hint says the name and group can't be changed here, instead of "Loaded in 3 sessions this week".** Seal doesn't count skill loads.

## AutoSchedules

Scenes: AutoSchedules.light, AutoSchedules.dark.

35. **Times are in the browser's time zone.** The scenes run in UTC, as the references do, so "Last run" and "Next run" read 02:00 where the design (in Berlin time) reads 03:00; the figures box says "Times are in this browser's time zone."
36. **Two hints added: "Up to 4,000 characters. It can't start with /." and "Switches the schedule on or off at once."** They move the rest of the form down, so the figures box is cut off at the bottom of the scrolling form.
37. **"Last run" doesn't say "failed".** The failures count is shown beside it instead.
38. **"Save changes" is disabled until something changes.** As on SetSkills.
39. **"See all runs" and "Run now" left out.** Run history and running a schedule on demand aren't built.
40. **The schedule hint doesn't end with "Next run: tomorrow 03:00".** The next run is shown in the figures box only.

## AutoScheduleHelper

The schedule helper opened on nightly. Behind the dialog the page is AutoSchedules, with its differences.

Scenes: AutoScheduleHelper.light.

41. **No "Next three runs".** The next run is shown in the figures box only.
42. **The time zone reads "Europe/Berlin", not "Europe/Berlin (this server)".** The page doesn't know the server's own time zone.

## OnbSignIn

Scenes: OnbSignIn.light, OnbSignIn.dark.

43. **"Technical details" disclosure added below the passkey address.** It explains how sign-in works.
44. **Help links ("How passkey access works", "Troubleshooting") left out of the side column.** There are no help pages to link to yet.

## Setup

Each failure scene is caused by the gateway's answer to the person's own click, and shows its screen only for its own code.

Scenes: Onb2VaultNeedsAge.light, Onb2VaultCannotOpen.light, Onb2VaultYubiKey.light, Onb4KeyRejected.light, Onb4Unreachable.light, Onb4RateLimited.light, Onb4VaultLocked.light, Onb4Connected.light, Onb4ConnectedDetails.light, OnbDoneCheckFailed.light.

45. **Choosing a provider and entering its key are one page here, where the design has two (its page 3 and page 4).** So every Onb4 scene shows the whole provider list above the key field and its result, and the rail reads "Step 3 of 5" where the design is on its page 4.
46. **The final check has a Machines row and a Repository row the design has no page for**: the optional machine step is step 4 of 5 and the design's pages end at the final check, so no scene draws it. The check counts six rows, not four, and a first run that skips the optional steps shows "None yet" in each.
47. **Help links ("Help for this step", "When you need them") left out of the side column.** There are no help pages to link to yet.
48. **The vault step has no Back button in its footer**, and the finished vault step says "Vault open", not "Local key · age1qx…7k2m": the setup state carries no recipient.
49. **Technical details name the cause, not an HTTP status or provider address** ("the key was not accepted", "got no answer in time"). The provider test answers with a cause code only; no provider text reaches the page.
50. **Key rejected and Could not reach: no links to ollama.com, its status page or "Troubleshooting provider keys".** Seal has no such pages, and a provider's own pages aren't linked from setup yet.
51. **Could not reach: the details don't say "after 10 s".** The provider test has no time limit of its own yet.
52. **Throttling: no countdown ("Available in 30 seconds").** Seal doesn't pass on how long the provider asked to wait, so "Test again" is a normal button with advice to wait. The notice never says the key works.
53. **No YubiKey answered: the page isn't scrolled**, so the card sits lower than in the design.
54. **Connected: no "Change model" button, and the details list facts (response time, models listed, key checked), not requests.** No list of requests, as decided.
55. **The final check words its rows and the sentence under them differently** ("3 of 6 checks passed", "Passkey registered for this address"), and has no "Change model" button.

## Narrow windows

Scenes: WorkNarrow.light, WorkNarrow.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, WorkNarrowList.light.

56. **The narrow session scenes show the waiting session of WorkSession, not the design's working one with waiting messages.** The queue isn't built, so the example data of WorkSession is reused; the page head, transcript and message box differ for the reasons above.
57. **The top bar's second line holds the menu only, and at 600 px there is no third line.** Problems and "Report a problem" are left out (see every app screen), so everything below moves up 40 px.
58. **Agents are read only.** The list shows the one example agent, with its provider as Seal names it ("ollama"), and no "New agent" or "Unsaved"; the editor step shows the read-only form (Name, Display name, Provider and Model as text, "All tools", no instructions in the example agent), without Save, Revert, Delete or the unsaved note.
59. **The "Settings area" menu stays above the editor step.** The design shows only the way back to the list there.

## Dark theme (*.dark scenes)

The same scenes with the system set to dark, against dark references derived from the light screens (not approved as a design yet). Their differences are the light scene's, item for item; none is particular to dark. They only report until approved.

## Bugs

Differences that look like styling mistakes in the new app rather than intended changes. Reported here only; no product code was changed.

Scenes: AutoSchedules.light, AutoSchedules.dark.

- **Menus (`select`): the chosen value is drawn 1 px lower than in the design.** The box, padding, font and colour are the same in both (seen on the schedule's Time zone and Agent menus). Cause not found yet.
