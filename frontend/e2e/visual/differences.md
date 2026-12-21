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
| AutoScheduleHelper.light | 614,079 of 1,296,000 | 47.4% | reported: not approved yet | `f7a9971ac44a` |
| AutoSchedules.dark | 737,487 of 1,296,000 | 56.9% | reported: dark scene, not approved yet | `bb50d90d8f84` |
| AutoSchedules.light | 736,389 of 1,296,000 | 56.8% | reported: not approved yet | `a2a83fbe92df` |
| Onb2VaultCannotOpen.light | 255,032 of 912,000 | 28.0% | reported: not approved yet | `d6eecbc290ef` |
| Onb2VaultNeedsAge.light | 48,611 of 912,000 | 5.3% | reported: not approved yet | `2950f1173b4c` |
| Onb2VaultYubiKey.light | 300,805 of 912,000 | 33.0% | reported: not approved yet | `4b3c7e425e0c` |
| Onb4Connected.light | 236,046 of 912,000 | 25.9% | reported: not approved yet | `64e78447387c` |
| Onb4ConnectedDetails.light | 335,204 of 912,000 | 36.8% | reported: not approved yet | `74b42307b34f` |
| Onb4KeyRejected.light | 237,800 of 912,000 | 26.1% | reported: not approved yet | `74b73c3ebfd6` |
| Onb4RateLimited.light | 263,339 of 912,000 | 28.9% | reported: not approved yet | `6474ee18891e` |
| Onb4Unreachable.light | 243,194 of 912,000 | 26.7% | reported: not approved yet | `96e7d1a24336` |
| Onb4VaultLocked.light | 251,321 of 912,000 | 27.6% | reported: not approved yet | `0355b83e8bfa` |
| OnbDoneCheckFailed.light | 177,187 of 912,000 | 19.4% | reported: not approved yet | `ee53210c4394` |
| OnbSignIn.dark | 50,404 of 912,000 | 5.5% | reported: dark scene, not approved yet | `f74830dcc523` |
| OnbSignIn.light | 50,294 of 912,000 | 5.5% | reported: not approved yet | `03c53202d679` |
| SetNarrowEditor.dark | 294,872 of 540,000 | 54.6% | reported: dark scene, not approved yet | `43c24d3da7eb` |
| SetNarrowEditor.light | 294,395 of 540,000 | 54.5% | reported: not approved yet | `e5296cc123f7` |
| SetNarrowList.dark | 220,269 of 540,000 | 40.8% | reported: dark scene, not approved yet | `1ac2556b21fc` |
| SetNarrowList.light | 220,180 of 540,000 | 40.8% | reported: not approved yet | `7ef11326e3f5` |
| SetSkills.dark | 655,974 of 1,296,000 | 50.6% | reported: dark scene, not approved yet | `1171bd1c23ff` |
| SetSkills.light | 654,574 of 1,296,000 | 50.5% | reported: not approved yet | `0f30244b42dc` |
| WorkFirstSession.dark | 114,111 of 1,296,000 | 8.8% | reported: dark scene, not approved yet | `118ea78919e4` |
| WorkFirstSession.light | 113,918 of 1,296,000 | 8.8% | reported: not approved yet | `2b7ab91921ce` |
| WorkFork.light | 181,510 of 1,296,000 | 14.0% | reported: not approved yet | `42a4e1f87ba6` |
| WorkNarrow.dark | 263,597 of 720,000 | 36.6% | reported: dark scene, not approved yet | `1dc78e210244` |
| WorkNarrow.light | 262,005 of 720,000 | 36.4% | reported: not approved yet | `d0549e290809` |
| WorkNarrowList.light | 209,603 of 720,000 | 29.1% | reported: not approved yet | `e3d403f0b1e9` |
| WorkSession.dark | 248,311 of 1,296,000 | 19.2% | reported: dark scene, not approved yet | `ef276487b3c5` |
| WorkSession.light | 245,396 of 1,296,000 | 18.9% | reported: not approved yet | `6ac96c31bfcd` |
| WorkSessionFailed.light | 295,862 of 1,296,000 | 22.8% | reported: not approved yet | `01e62c22227a` |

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
3. **Top bar: the status icon at the far right has no equivalent in the design.** The design has no such control; Seal draws one 32 px icon for what it can see of its own parts, with the words in its tooltip and label.
4. **Top bar menu: "Sessions, Files, Settings", not "Sessions, Automation, Settings".** Files has its own page; Schedules and Channels moved into the Settings menu.

## Settings and automation screens

Scenes: SetSkills.light, SetSkills.dark, AutoSchedules.light, AutoSchedules.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, AutoScheduleHelper.light.

5. **No session list beside the page, and no "Session list" button in a narrow window.** The list is shown only beside the start, session and fork pages, so the settings list and editor start at the left edge.
6. **The Settings menu has an "Automation" group with Schedules and Channels; on the schedule screens it replaces the design's own Automation menu, and "Settings" is the active top bar item.**

## The session list

Where the list is drawn: the wide screens, and the narrow list opened from the top bar.

Scenes: WorkSession.light, WorkSession.dark, WorkNarrowList.light, WorkSessionFailed.light, WorkFork.light.

7. **Rows show one sub-line.** Seal has no step text ("Waiting for your answer", "Reading files", "Provider rate limit", "Replied, 3 unread"), so that line is left out, and rows are two lines high, denser than the design's three, with section headings set apart by a rule.
8. **The sub-line says "Web · seal-harness", not "You · seal-harness".** Seal only knows a signed-in browser started the session, not who.
9. **The failed nightly check says "Web", not "Schedule: nightly".** The example session has no channel, and Seal doesn't mark sessions a schedule started.
10. **No unread dot on "Telegram pairing flow".** The app has unread dots, but the example data has no newest-entry time to compare with, so every row reads as seen.

## WorkSession (a session waiting for an answer)

Scenes: WorkSession.light, WorkSession.dark.

11. **The steps summary ("23 steps, 1 failed, 6 min 12 s") left out.** The page shows messages only; tool steps aren't drawn yet. Everything below it moves up.
12. **Page head: "Started in the web app", not "Started by you".** Same reason as the session list's sub-line.
13. **Page head: "Stop this turn" shown and "Fork" left out.** While a question waits, Seal reports the turn as still running, so the app offers Stop. Fork is offered at each reply that ends a turn, and only when the server lists it; the example data doesn't.
14. **Question card: no "asked 2 min ago", and "Yes, update it" isn't drawn as the main button.** The app shows every choice alike.
15. **"Send answer" is disabled until something is typed.** The design draws it enabled with an empty box.
16. **The question card's header has a fold control, which the design has no equivalent of.** The card sits above the message box, outside the scrolling transcript, so a long question leaves very little to read; folding it down to the header gives that room back. Folded, the header carries the question itself, and the card opens unfolded — the design's state is the default.
17. **Message box: no agent and model pickers; "Attach files" and "Send" instead of "Queue message", with "Answer the question above first. This box does not answer it."** Changing agent or model per message and the waiting-message queue aren't built; a message sent while a turn runs is refused.
18. **Status bar (context use, last turn length, "Waiting for you since 14:15") left out.** Seal doesn't send context use or turn timing to the page yet. The message box moves down.

## WorkSessionFailed (the last turn failed)

Scenes: WorkSessionFailed.light.

19. **The failure card says "Turn failed — the provider refused the request: too many requests", with one sentence under it.** Seal sends a fixed headline for each cause, not the provider's own words; "What to try" and "Technical details" aren't built, so the card is shorter.
20. **"Send again" instead of "Put message back in the box", and no "Copy report".** Send again only fills the box; it asks before replacing a draft rather than keeping it untouched. This app has no report for a failed turn.
21. **The person's message says "You 03:00", not "Schedule: nightly 03:00 sent automatically"; no steps row; no "Also listed under Problems" line.** The example data has no schedule channel or tool steps, and this app has no Problems page.

## WorkFork (a fork not started yet)

Scenes: WorkFork.light.

22. **Page head: the "Draft, not started" pill has no icon, and the agent is shown without the repository ("seal-coder", not "seal-coder · seal-harness").**
23. **The copied messages have no "copied, read-only" mark; the reply shows its token count, and the steps row ("23 steps") is left out.** Message rows are drawn as on the session page, and the example data has no tool steps; the whole reply is shown, so the divider sits lower.
24. **Message box: no agent and model pickers.** A fork keeps the original session's agent and model.
25. **Status bar: no copied context size.** Seal doesn't send context use to the page yet; only the number of copied messages is shown.

## WorkFirstSession (no sessions yet)

Scenes: WorkFirstSession.light, WorkFirstSession.dark.

26. **Agent and model pickers say "Default (seal-coder)" and "Default", not "seal-coder" and "gemma4:31b".** Nothing chosen means the server's defaults, and the app says so instead of naming them.
27. **Repository comes first, before the agent and model pickers; "Attach files" added, so the bar wraps.** The repository is the first choice: one that is picked brings its own agent, so the Agent picker then goes away.
28. **"Add Seal Harness front matter" and "Use a one-off agent file" (a file, or a pasted definition) added under the message box.** The design offered both when a session was set up.
29. **The first hint says "Agent and model come from setup unless you choose others here."** No choice is remembered for the next session.
30. **"Start session" is disabled until something is typed.** The design draws it enabled with an empty box.

## SetSkills

Scenes: SetSkills.light, SetSkills.dark.

31. **Settings menu: "Standing approvals" and the "System / Setup check" group left out.** Those pages aren't built.
32. **Skills without a group have no "General" heading, and the other group is shown as "release".** Seal stores groups as lowercase names and has no name for "no group".
33. **Group is a read-only field showing "No group", not a menu; no group pill in the editor head.** The gateway can't change a skill's group, and this skill has none.
34. **"Saved 13:40" left out and "Save changes" is disabled until something changes.** The page doesn't show when a skill was last saved in an earlier visit.
35. **The hint says the name and group can't be changed here, instead of "Loaded in 3 sessions this week".** Seal doesn't count skill loads.

## AutoSchedules

Scenes: AutoSchedules.light, AutoSchedules.dark.

36. **Times are in the browser's time zone.** The scenes run in UTC, as the references do, so "Last run" and "Next run" read 02:00 where the design (in Berlin time) reads 03:00; the figures box says "Times are in this browser's time zone."
37. **Two hints added: "Up to 4,000 characters. It can't start with /." and "Switches the schedule on or off at once."** They move the rest of the form down, so the figures box is cut off at the bottom of the scrolling form.
38. **"Last run" doesn't say "failed".** The failures count is shown beside it instead.
39. **"Save changes" is disabled until something changes.** As on SetSkills.
40. **"See all runs" and "Run now" left out.** Run history and running a schedule on demand aren't built.
41. **The schedule hint doesn't end with "Next run: tomorrow 03:00".** The next run is shown in the figures box only.

## AutoScheduleHelper

The schedule helper opened on nightly. Behind the dialog the page is AutoSchedules, with its differences.

Scenes: AutoScheduleHelper.light.

42. **No "Next three runs".** The next run is shown in the figures box only.
43. **The time zone reads "Europe/Berlin", not "Europe/Berlin (this server)".** The page doesn't know the server's own time zone.

## OnbSignIn

Scenes: OnbSignIn.light, OnbSignIn.dark.

44. **"Technical details" disclosure added below the passkey address.** It explains how sign-in works.
45. **Help links ("How passkey access works", "Troubleshooting") left out of the side column.** There are no help pages to link to yet.

## Setup

Each failure scene is caused by the gateway's answer to the person's own click, and shows its screen only for its own code.

Scenes: Onb2VaultNeedsAge.light, Onb2VaultCannotOpen.light, Onb2VaultYubiKey.light, Onb4KeyRejected.light, Onb4Unreachable.light, Onb4RateLimited.light, Onb4VaultLocked.light, Onb4Connected.light, Onb4ConnectedDetails.light, OnbDoneCheckFailed.light.

46. **Choosing a provider and entering its key are one page here, where the design has two (its page 3 and page 4).** So every Onb4 scene shows the whole provider list above the key field and its result, and the rail reads "Step 3 of 4" where the design is on its page 4.
47. **The final check has a Repository row the design has no page for**, so it counts five checks, not four, and a first run that skips the optional step shows "None yet" there.
48. **Help links ("Help for this step", "When you need them") left out of the side column.** There are no help pages to link to yet.
49. **The vault step has no Back button in its footer**, and the finished vault step says "Vault open", not "Local key · age1qx…7k2m": the setup state carries no recipient.
50. **Technical details name the cause, not an HTTP status or provider address** ("the key was not accepted", "got no answer in time"). The provider test answers with a cause code only; no provider text reaches the page.
51. **Key rejected and Could not reach: no links to ollama.com, its status page or "Troubleshooting provider keys".** Seal has no such pages, and a provider's own pages aren't linked from setup yet.
52. **Could not reach: the details don't say "after 10 s".** The provider test has no time limit of its own yet.
53. **Throttling: no countdown ("Available in 30 seconds").** Seal doesn't pass on how long the provider asked to wait, so "Test again" is a normal button with advice to wait. The notice never says the key works.
54. **No YubiKey answered: the page isn't scrolled**, so the card sits lower than in the design.
55. **Connected: no "Change model" button, and the details list facts (response time, models listed, key checked), not requests.** No list of requests, as decided.
56. **The final check words its rows and the sentence under them differently** ("3 of 5 checks passed", "Passkey registered for this address"), and has no "Change model" button.

## Narrow windows

Scenes: WorkNarrow.light, WorkNarrow.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, WorkNarrowList.light.

57. **The narrow session scenes show the waiting session of WorkSession, not the design's working one with waiting messages.** The queue isn't built, so the example data of WorkSession is reused; the page head, transcript and message box differ for the reasons above.
58. **The top bar's second line holds the menu only, and at 600 px there is no third line.** Problems and "Report a problem" are left out (see every app screen), so everything below moves up 40 px.
59. **Agents are read only.** The list shows the one example agent, with its provider as Seal names it ("ollama"), and no "New agent" or "Unsaved"; the editor step shows the read-only form (Name, Display name, Provider and Model as text, "All tools", no instructions in the example agent), without Save, Revert, Delete or the unsaved note.
60. **The "Settings area" menu stays above the editor step.** The design shows only the way back to the list there.

## Dark theme (*.dark scenes)

The same scenes with the system set to dark, against dark references derived from the light screens (not approved as a design yet). Their differences are the light scene's, item for item; none is particular to dark. They only report until approved.

## Bugs

Differences that look like styling mistakes in the new app rather than intended changes. Reported here only; no product code was changed.

Scenes: AutoSchedules.light, AutoSchedules.dark.

- **Menus (`select`): the chosen value is drawn 1 px lower than in the design.** The box, padding, font and colour are the same in both (seen on the schedule's Time zone and Agent menus). Cause not found yet.
