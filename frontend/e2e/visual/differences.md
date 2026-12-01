# Differences from the design

<!-- Written by e2e/visual/report.ts after every full `npm run test:visual`.
     Edit the explanations in e2e/visual/notes.ts, not here. -->

Every difference the visual scenes find between the new app and the design's
references, with its likely cause. **The owner approves or rejects them scene
by scene;** a scene with no approval in `approved.json` only reports. Once
approved, a scene fails as soon as its screenshot changes at all.

Last full run: Linux, chromium 156.0.8078.4. 17 scenes, 17 not approved yet. Every pixel counts; nothing is masked and there is no tolerance.

## Scenes

| Scene | Differing pixels | Share | Gate | Screenshot SHA-256 |
|---|---:|---:|---|---|
| AutoSchedules.dark | 93,037 of 1,296,000 | 7.2% | reported: dark scene, not approved yet | `5bc641cb9c95` |
| AutoSchedules.light | 92,694 of 1,296,000 | 7.2% | reported: not approved yet | `c1f733ac08d0` |
| OnbSignIn.dark | 34,001 of 912,000 | 3.7% | reported: dark scene, not approved yet | `98867842506d` |
| OnbSignIn.light | 33,975 of 912,000 | 3.7% | reported: not approved yet | `6ceec505e24c` |
| SetNarrowEditor.dark | 281,949 of 540,000 | 52.2% | reported: dark scene, not approved yet | `04f7bc7d8bed` |
| SetNarrowEditor.light | 281,669 of 540,000 | 52.2% | reported: not approved yet | `43078b18cbee` |
| SetNarrowList.dark | 210,194 of 540,000 | 38.9% | reported: dark scene, not approved yet | `c924a8bd146e` |
| SetNarrowList.light | 210,168 of 540,000 | 38.9% | reported: not approved yet | `77855f1eab39` |
| SetSkills.dark | 68,614 of 1,296,000 | 5.3% | reported: dark scene, not approved yet | `061856520d65` |
| SetSkills.light | 68,242 of 1,296,000 | 5.3% | reported: not approved yet | `e9a831145f0b` |
| WorkFirstSession.dark | 18,507 of 1,296,000 | 1.4% | reported: dark scene, not approved yet | `251d2af1b55f` |
| WorkFirstSession.light | 18,314 of 1,296,000 | 1.4% | reported: not approved yet | `4e6b6771f2fd` |
| WorkNarrow.dark | 226,442 of 720,000 | 31.5% | reported: dark scene, not approved yet | `00d80b6a39e7` |
| WorkNarrow.light | 225,130 of 720,000 | 31.3% | reported: not approved yet | `0e287bb9d9d9` |
| WorkNarrowList.light | 181,577 of 720,000 | 25.2% | reported: not approved yet | `9b6e55526ffe` |
| WorkSession.dark | 245,903 of 1,296,000 | 19.0% | reported: dark scene, not approved yet | `6bd3e71df8a6` |
| WorkSession.light | 229,826 of 1,296,000 | 17.7% | reported: not approved yet | `8637783664d4` |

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

Scenes: WorkSession.light, WorkSession.dark, WorkFirstSession.light, WorkFirstSession.dark, SetSkills.light, SetSkills.dark, AutoSchedules.light, AutoSchedules.dark, WorkNarrow.light, WorkNarrow.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, WorkNarrowList.light.

1. **Top bar: "Problems" and its count left out.** The app shows Problems only once the server offers it, and the example data doesn't yet.
2. **Top bar: "Report a problem" button left out.** Postponed by the owner.

## The session list

Where the list is drawn: the wide screens, and the narrow list opened from the top bar.

Scenes: WorkSession.light, WorkSession.dark, SetSkills.light, SetSkills.dark, AutoSchedules.light, AutoSchedules.dark, WorkNarrowList.light.

3. **Rows show one sub-line.** Seal has no step text ("Waiting for your answer", "Reading files", "Provider rate limit", "Replied, 3 unread"), so that line is left out. Rows keep the design's fixed height, so a blank line remains.
4. **The sub-line says "Web app · seal-harness", not "You · seal-harness".** Seal only knows a signed-in browser started the session, not who.
5. **The failed nightly check says "Web app", not "Schedule: nightly".** The example session has no channel, and Seal doesn't mark sessions a schedule started.
6. **No unread dot on "Telegram pairing flow".** The app has unread dots, but the example data has no newest-entry time to compare with, so every row reads as seen.

## WorkSession (a session waiting for an answer)

Scenes: WorkSession.light, WorkSession.dark.

7. **The steps summary ("23 steps, 1 failed, 6 min 12 s") left out.** The page shows messages only; tool steps aren't drawn yet. Everything below it moves up.
8. **Page head: "Started in the web app", not "Started by you".** Same reason as the session list's sub-line.
9. **Page head: "Stop this turn" shown and "Fork" left out.** While a question waits, Seal reports the turn as still running, so the app offers Stop. Fork isn't built.
10. **Question card: no "asked 2 min ago", and "Yes, update it" isn't drawn as the main button.** The app shows every choice alike.
11. **"Send answer" is disabled until something is typed.** The design draws it enabled with an empty box.
12. **Message box: no agent and model pickers; "Attach files" and "Send" instead of "Queue message", with "Answer the question above first. This box does not answer it."** Changing agent or model per message and the waiting-message queue aren't built; a message sent while a turn runs is refused.
13. **Status bar (context use, last turn length, "Waiting for you since 14:15") left out.** Seal doesn't send context use or turn timing to the page yet. The message box moves down.

## WorkFirstSession (no sessions yet)

Scenes: WorkFirstSession.light, WorkFirstSession.dark.

14. **Agent and model pickers say "Default (seal-coder)" and "Default", not "seal-coder" and "gemma4:31b".** Nothing chosen means the server's defaults, and the app says so instead of naming them.
15. **No "Repository" picker; "Attach files" added.** Choosing a repository to clone at start isn't built.
16. **The hints say "Agent and model come from setup unless you choose others here." and "Ctrl Enter also starts it." only.** No choice is remembered for the next session, and nothing is cloned.
17. **"Start session" is disabled until something is typed.** The design draws it enabled with an empty box.

## SetSkills

Scenes: SetSkills.light, SetSkills.dark.

18. **Settings menu: "Standing approvals" and the "System / Setup check" group left out.** Those pages aren't built.
19. **Skills without a group have no "General" heading, and the other group is shown as "release".** Seal stores groups as lowercase names and has no name for "no group".
20. **Group is a read-only field showing "No group", not a menu; no group pill in the editor head.** The gateway can't change a skill's group, and this skill has none.
21. **"Saved 13:40" left out and "Save changes" is disabled until something changes.** The page doesn't show when a skill was last saved in an earlier visit.
22. **The hint says the name and group can't be changed here, instead of "Loaded in 3 sessions this week".** Seal doesn't count skill loads.

## AutoSchedules

Scenes: AutoSchedules.light, AutoSchedules.dark.

23. **Times are in the browser's time zone.** The scenes run in UTC, as the references do, so "Last run" and "Next run" read 02:00 where the design (in Berlin time) reads 03:00; the figures box says "Times are in this browser's time zone."
24. **The schedule hint doesn't end with "Next run: tomorrow 03:00".** The next run is shown in the figures box only.
25. **Two hints added: "Up to 4,000 characters. It can't start with /." and "Switches the schedule on or off at once."** They move the rest of the form down, so the figures box is cut off at the bottom of the scrolling form.
26. **"Last run" doesn't say "failed".** The failures count is shown beside it instead.
27. **"See all runs" and "Run now" left out.** Run history and running a schedule on demand aren't built.
28. **"Save changes" is disabled until something changes.** As on SetSkills.

## OnbSignIn

Scenes: OnbSignIn.light, OnbSignIn.dark.

29. **"Technical details" disclosure added below the passkey address.** It explains how sign-in works.
30. **Help links ("How passkey access works", "Troubleshooting") left out of the side column.** There are no help pages to link to yet.

## Narrow windows

Scenes: WorkNarrow.light, WorkNarrow.dark, SetNarrowList.light, SetNarrowList.dark, SetNarrowEditor.light, SetNarrowEditor.dark, WorkNarrowList.light.

31. **The narrow session scenes show the waiting session of WorkSession, not the design's working one with waiting messages.** The queue isn't built, so the example data of WorkSession is reused; the page head, transcript and message box differ for the reasons above.
32. **The top bar's second line holds the menu and "Jump to" only, and at 600 px there is no third line.** Problems and "Report a problem" are left out (see every app screen), so everything below moves up 40 px.
33. **Agents are read only.** The list shows the one example agent, with its provider as Seal names it ("ollama"), and no "New agent" or "Unsaved"; the editor step shows the read-only form (Name, Display name, Provider and Model as text, "All tools", no instructions in the example agent), without Save, Revert, Delete or the unsaved note.
34. **The "Settings area" menu stays above the editor step.** The design shows only the way back to the list there.

## Dark theme (*.dark scenes)

The same scenes with the system set to dark, against dark references derived from the light screens (not approved as a design yet). Their differences are the light scene's, item for item; none is particular to dark. They only report until approved.

## Bugs

Differences that look like styling mistakes in the new app rather than intended changes. Reported here only; no product code was changed.

Scenes: AutoSchedules.light, AutoSchedules.dark.

- **Menus (`select`): the chosen value is drawn 1 px lower than in the design.** The box, padding, font and colour are the same in both (seen on the schedule's Time zone and Agent menus). Cause not found yet.
