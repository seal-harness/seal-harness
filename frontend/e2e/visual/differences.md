# Differences from the design

Every difference the visual scenes find between the new app and the design's
references, with its likely cause. **This is a proposal for the owner to approve
or reject, item by item.** Nothing here is approved yet. The checks report;
they don't block.

Run with `npm run test:visual` in `frontend/`, inside the Nix shell. It builds
the app, draws each scene from example data at the design's size, and writes
`test-results/visual-report/index.html` and `report.md`: for each scene, the
number of differing pixels, the boxes around them, and the expected, actual and
difference images. Every pixel counts. Nothing is masked and there is no
tolerance.

Last run: Linux x86-64, Chromium 156.0.8078.4, light theme.

| Scene | Differing pixels (of the screen) |
|---|---:|
| WorkSession.light | 273,884 of 1,296,000 (21.1%) |
| WorkFirstSession.light | 186,013 of 1,296,000 (14.4%) |
| SetSkills.light | 156,566 of 1,296,000 (12.1%) |
| AutoSchedules.light | 117,952 of 1,296,000 (9.1%) |
| OnbSignIn.light | 36,378 of 912,000 (4.0%) |

Most of each count is content moving up or down because something above it was
left out or added. The parts that are drawn the same (the logo and menu, the
messages, the question card, the settings and schedule forms, the sign-in
column) match pixel for pixel once they are in the same place.

## On every app screen

1. **Top bar: "Problems" and its count left out.** The new app has no Problems page yet.
2. **Top bar: "Report a problem" button left out.** Postponed by the owner.
3. **Top bar: the health button says "Connected", not "All systems ready".** It reports the live stream only; Seal has no overall health check behind it yet. Because the two buttons before it are narrower or missing, "Jump to" sits 200 px further right.
4. **Session list: "New session" button left out.** Starting a session from the list isn't built yet; every row below moves up 40 px.
5. **Session list: rows show one sub-line.** Seal has no step text ("Waiting for your answer", "Reading files", "Replied, 3 unread"), so the second line is left out. Rows keep the design's fixed 68 px height, so a blank line remains.
6. **Session list: the sub-line says "Web app · seal-harness", not "You · seal-harness".** Seal only knows a signed-in browser started the session, not who.
7. **Session list: no "Failed" group.** Seal doesn't report a session's last turn as failed in its list, so "Nightly dependency check" is listed under Idle (which then has 4).
8. **Session list: no unread dot.** Seal doesn't count unread replies.

## WorkSession (a session waiting for an answer)

9. **The steps summary ("23 steps, 1 failed, 6 min 12 s") left out.** The page shows messages only; tool steps aren't drawn yet. Everything below it moves up 40 px.
10. **Page head: "Started in the web app", not "Started by you".** Same reason as item 6.
11. **Page head: "Stop this turn" shown; "Fork" and "Archive" left out.** While a question waits, Seal reports the turn as still running, so the app offers Stop. Fork and Archive aren't built.
12. **"Send answer" is disabled until something is typed.** The design draws it enabled with an empty box.
13. **Message box: no agent and model pickers, and "Send" instead of "Queue message" with its explanation.** Changing agent or model per message and the waiting-message queue aren't built.
14. **Status bar (context use, last turn length, "Waiting for you since 14:15") left out.** Seal doesn't send context use or turn timing to the page yet. The message box moves down 32 px.

## WorkFirstSession (no sessions yet)

15. **The start page is empty.** The "What should the agent do?" form (agent, model and repository, Start session) isn't built yet; only the empty session list is drawn.

## SetSkills

16. **Settings menu: "Standing approvals" and the "System / Setup check" group left out.** Those pages aren't built.
17. **Skills without a group have no "General" heading, and the other group is shown as "release".** Seal stores groups as lowercase names and has no name for "no group".
18. **Group is a read-only field showing "No group", not a menu; no group pill in the editor head.** The gateway can't change a skill's group, and this skill has none.
19. **"Saved 13:40" left out and "Save changes" is disabled until something changes.** The page doesn't show when a skill was last saved in an earlier visit.
20. **The hint says the name and group can't be changed here, instead of "Loaded in 3 sessions this week".** Seal doesn't count skill loads.

## AutoSchedules

21. **Times are in the browser's time zone.** The scenes run in UTC, as the references do, so "Last run" and "Next run" read 02:00 where the design (in Berlin time) reads 03:00.
22. **The schedule hint doesn't end with "Next run: tomorrow 03:00".** The next run is shown in the figures box only.
23. **Two hints added: "Up to 4,000 characters. It can't start with /." and "Switches the schedule on or off at once."** They move the rest of the form down 56 px, so the figures box is cut off at the bottom of the scrolling form.
24. **"Last run" doesn't say "failed".** The failures count is shown beside it instead.
25. **"See all runs" and "Run now" left out.** Run history and running a schedule on demand aren't built.
26. **"Save changes" is disabled until something changes.** As item 19.

## OnbSignIn

27. **"Technical details" disclosure added below the passkey address.** It explains how sign-in works.
28. **Help links ("How passkey access works", "Troubleshooting") left out of the side column.** There are no help pages to link to yet.

## Narrow windows (WorkNarrow, WorkNarrowList, SetNarrowList, SetNarrowEditor)

29. **The narrow session scenes show the waiting session of WorkSession, not the design's working one with waiting messages.** The queue isn't built, so the example data of WorkSession is reused; the page head, transcript and message box differ for the reasons above.
30. **At 600 px the top bar has two lines, not three.** Without "Report a problem" (item 2) the second line holds the menu and "Jump to", so everything below moves up 40 px.
31. **Agents are read only, so the editor step shows the read-only agent form,** without Save, Revert, Delete or the unsaved note; the list shows the one example agent and no "New agent" button.

## Dark theme (*.dark scenes)

The same scenes with the system set to dark, against the dark references derived from the light screens
(not yet approved). Their differences are the light scene's, item for item; no difference is particular to dark.

## Bugs

Differences that look like styling mistakes in the new app rather than
intended changes. They are reported here only; no product code was changed.

- **Setup and sign-in side column: the logo is 32 × 32, the design's is 40 × 40.** `Frame` in `src/ui/setup/parts.tsx` uses the top bar's `Logo`, which is always 32 px, so "Seal Harness" and its subtitle also sit 8 px too far left.
- **Schedule list: the tick in the "On" pill is 12 px, the design's is 10 px.** `ScheduleStatePill` uses `<Check />` at its default size, while the failures pill passes `size={10}`. The pill is 2 px wider and its left edge doesn't line up with "Off".
- **Skill editor: the Name field shows the full id "user/commit-message".** The list and the editor head show "commit-message", as the design does everywhere.
- **Skill editor: the Instructions box has 14 rows; the design's has 10.** The hint below it moves down 96 px.
- **Menus (`select`): the chosen value is drawn 1 px lower than in the design.** The box, padding, font and colour are the same in both (seen on the schedule's Time zone and Agent menus). Cause not found yet.
