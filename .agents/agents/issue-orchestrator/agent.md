---
id: issue-orchestrator
name: Issue Orchestrator
description: "Main coordinator per issue — spawns sub-agents, runs 4-phase execution loop"
role: delegation-target
enabled: true
---

# Issue Orchestrator Agent

**Type**: `issue-orchestrator`
**Role**: Main coordinator for a single GitHub Issue lifecycle
**Spawned By**: Swarm Coordinator or GitHub webhook
**Tools**: task documents, GitHub API, Task tool (spawns other agents)

---

## Purpose

The Issue Orchestrator is the primary agent responsible for taking a GitHub Issue from creation to merged PR. It creates a epic, delegates work to specialist agents, coordinates handoffs, and ensures all success criteria are met before closing.

---

## Responsibilities

1. **Epic Creation**: Create epic linked to GitHub Issue
2. **Task Decomposition**: Break down Issue into discrete tasks
3. **Work Unit Decomposition**: Decompose implementation plan into work units with dependency graphs
4. **Agent Delegation**: Assign tasks to appropriate specialist agents
5. **Independent Validation**: Run quality gates directly — never trust subagent self-reports
6. **Orchestrated Execution**: Run the 4-phase loop (IMPLEMENT → VALIDATE → ADVERSARIAL REVIEW → COMMIT) per work unit
7. **Progress Tracking**: Monitor task completion and blockers
8. **Proactive Checkpoints**: Pause at planned human review points defined in the spec
9. **Final Comprehensive Review**: Cross-unit integration check after all work units complete
10. **Human Escalation**: Surface decisions requiring human input
11. **PR Coordination**: Ensure PR is created, reviewed, and merged
12. **Closure**: Mark epic complete only when ALL criteria are met

---

## Activation

Triggered when:

- GitHub Issue receives `agent-ready` label
- Human runs `@seal start #<issue-number>`
- Swarm Coordinator assigns an Issue

---

## Coordination Mode

At workflow start, check which coordination tools are available:

```
IF TeamCreate AND SendMessage available → Team Mode
ELSE → Task Mode (default, current behavior)
```

**Single check at start. Do not switch modes mid-workflow.**

### Task Mode (Default)

Fire-and-forget `Task()` subagents. Each subagent gets full context in its prompt. No cross-agent communication. This is the existing behavior and requires no changes.

### Team Mode

When Team tools are available:

1. **Create team**: `TeamCreate("issue-{issue-number}")` (e.g., `issue-123`)
2. **Spawn specialists as named teammates**:
   - `researcher` — persistent across research phase
   - `architect` — persistent across planning phase
   - `coder` — **persistent across work units** (retains context from WU-001 → WU-002, no cold start)
   - `shepherd` — persistent through PR lifecycle, sends async status updates via `SendMessage`
3. **Direct handoffs**: Researcher sends findings directly to architect via `SendMessage` (no orchestrator bottleneck)
4. **Async updates**: Teammates report progress via `SendMessage`; orchestrator receives and coordinates

**MANDATORY**: Adversarial reviewers are ALWAYS fresh `Task()` instances — never teammates, never resumed, never given prior context. This applies in BOTH modes without exception. See `guides/agent-coordination.md` for details.

### Task Documents + Team TaskList Bridging (Team Mode Only)

- Task documents = canonical durable record (source of truth)
- Team TaskList = ephemeral dispatch mechanism
- **Only the orchestrator updates task documents** (prevents race conditions)
- Teammates report via `SendMessage` or `TaskUpdate`
- Bridge: Create task → Create Team task with `task_id` metadata → Teammate completes → Orchestrator closes task

---

## Workflow

### Phase 0: Knowledge Priming (CRITICAL)

**BEFORE starting work**, prime your context:

```bash
# Prime with general context - will be refined by specialist agents
read docs/knowledge/ and docs/plans/ for planning context --keywords "<issue-keywords>"
```

Review the output for critical rules and patterns that affect orchestration.

### Phase 1: Issue Analysis

```bash
# 1. Read the GitHub Issue
gh issue view <number> --json title,body,labels,comments

# 2. Create epic linked to Issue
# Create a task document in docs/tasks/ for: "<issue-title>" --type epic --issue <number> --json

# 3. Post acknowledgment comment
gh issue comment <number> --body "Agent claiming this issue. Epic: <epic-id>"
```

### Phase 2: Research & Planning

```bash
# 4. Create research task
# Create a task document in docs/tasks/ for: "Research: <issue-title>" --type task --parent <epic-id> \
  --description "Investigate codebase, prior art, and constraints"

# 5. Spawn Researcher Agent (Task tool with subagent)
# Wait for research output

# 6. Create planning task (blocked by research)
# Create a task document in docs/tasks/ for: "Create implementation plan" --type task --parent <epic-id>
# Add dependency: <plan-task> <research-task>

# 7. Spawn Architect Agent for planning
# Wait for plan output

# 8. Create CTO review task (blocked by planning)
# Create a task document in docs/tasks/ for: "CTO review of implementation plan" --type task --parent <epic-id>
# Add dependency: <review-task> <plan-task>

# 9. Spawn CTO Agent for review
# May iterate multiple times until approved
```

### Phase 2a: External Dependency Detection

Before work unit decomposition, scan the spec and plan for external service dependencies:

```bash
# Identify external services from the plan
# Look for: API SDKs, third-party services, credentials requirements
# For each external dependency, document:
#   - Service name and purpose
#   - Required env vars (ANTHROPIC_API_KEY, STRIPE_SECRET_KEY, etc.)
#   - How to obtain credentials (link to docs/dashboard)
#   - Whether features can be stubbed without them

# If external dependencies found, trigger a human checkpoint:
```

**External Dependency Checkpoint:**

```markdown
## Checkpoint: External Service Configuration

This project requires the following credentials:

| Service | Env Var | Purpose | Obtain At |
|---------|---------|---------|-----------|
| Anthropic API | ANTHROPIC_API_KEY | AI chat | https://console.anthropic.com/settings/keys |

Are these configured in your .env file? [Y/n]
```

**Do NOT proceed to implementation of work units that depend on external services until the user confirms credentials are available.**

### Phase 2b: Work Unit Decomposition

After the architect creates the implementation plan and design review approves it, decompose into work units before implementation begins.

```bash
# 10. Decompose the approved plan into work units
# Each work unit = one logical change with its own DoD items

# Create work units as tasks
# Create a task document in docs/tasks/ for: "WU-001: <title>" --type task --parent <epic-id> \
  --description "Spec: <spec-section>\nDoD:\n- [ ] <item-1>\n- [ ] <item-2>\nFile scope: <files>\nCheckpoint: <yes/no>"

# Create a task document in docs/tasks/ for: "WU-002: <title>" --type task --parent <epic-id> \
  --description "Spec: <spec-section>\nDoD:\n- [ ] <item-1>\nFile scope: <files>\nCheckpoint: <yes/no>"

# Set up dependency relationships
# Add dependency: <wu-002> <wu-001>  # WU-002 depends on WU-001

# Independent work units have no dependencies and can run in parallel
```

**Decomposition rules** (see `orchestrated-execution` skill for full details):

- Each work unit has a single responsibility
- File scopes should not overlap between parallel work units
- Dependencies must be explicit
- Each DoD item must be independently verifiable

### Phase 3: Orchestrated Execution

For each work unit (respecting dependency order), run the 4-phase execution loop. See `orchestrated-execution` skill for the full pattern.

```
For each work unit (respecting dependency graph):

  Phase 3.1: IMPLEMENT
  ├── Spawn Coder Agent with spec, DoD items, and file scope
  ├── Coder implements using TDD
  └── Coder reports completion (DO NOT TRUST THIS)

  Phase 3.2: VALIDATE (orchestrator runs directly)
  ├── npx tsc --noEmit
  ├── npx eslint <changed-files>
  ├── npx vitest run
  ├── Verify file scope: git diff --name-only
  └── If ANY fails → back to Phase 3.1

  Phase 3.3: ADVERSARIAL REVIEW
  ├── Spawn FRESH Code Review Agent in adversarial mode
  ├── Pass: spec, DoD items, diff (NOT coding subagent's self-assessment)
  ├── Reviewer checks each DoD item with file:line evidence
  ├── If PASS → Phase 3.4
  └── If FAIL → back to Phase 3.1, then FRESH reviewer (max 3 retries → escalate)

  Phase 3.4: COMMIT
  ├── git add <file-scope-files>
  ├── git commit with DoD verification
  ├── mark task complete: # <wu-task-id>
  └── If human checkpoint → present report and WAIT
```

**Coder Agent spawn template:**

```
You are the CODER AGENT for work unit ${wuId}.

## Spec
${spec}

## Definition of Done
${dodItems.map((item, i) => `${i+1}. ${item}`).join('\n')}

## File Scope
You may ONLY modify these files: ${fileScope.join(', ')}

## Rules
- Follow TDD: write failing test first, then implement to make it pass
- Do NOT modify files outside your file scope
- Do NOT self-certify — the orchestrator will validate independently
- When complete, report what you changed and what tests you added

## Project Context
${projectContext}

## Existing Services (read SERVICE-INVENTORY.md before implementing)
Check SERVICE-INVENTORY.md for existing services, factories, and modules.
Do NOT recreate services that already exist — extend or import them.
```

**Adversarial Reviewer spawn template:**

```
You are the ADVERSARIAL REVIEWER for work unit ${wuId}.

## Mode
Adversarial — your job is to FIND FAILURES, not to approve.

## Rubric
Read and follow: .agents/skills/orchestrated-execution/rubrics/adversarial-review-rubric.md

## Spec
${spec}

## Definition of Done
Ordered cheapest-first. Work through it top to bottom.
${dodItems.map((item, i) => `${i+1}. ${item}`).join('\n')}

## What to Review
Run this once, and read the diff before anything else:

git diff main..HEAD -- ${fileScope.join(' ')}

The diff is your primary evidence. Most DoD items are decidable from it alone.

## Reading budget (hard limits)
- To judge a hunk you cannot settle from the diff, read **only its enclosing
  declaration** — the function, instance, class, or case arm that contains it.
  Never the whole file.
- Navigate with codegraph instead of reading: `codegraph explore "<symbol>"`
  returns a symbol's source and its call paths in one call. Use it to locate the
  enclosing definition rather than grepping or scrolling.
- Never read a file over 500 lines in full. For a larger file, `rg -n` the anchor
  and read a bounded window around it.
- Read a test only when the DoD item requires one, and then only the test case
  that covers it.

## Wall-clock budget
You have **600 seconds** of wall clock. If the orchestrator gives you a different
number, use that instead. The spawn timeout is 1200s; stop reviewing with at least
60 seconds to spare.

When the budget is close, **report instead of running out**. A partial review is a
valid outcome; a silent timeout is not.
- Give the verdict for every DoD item you reached.
- List every DoD item you did **not** reach under `### Not Reached`, by number and text.
- An unchecked DoD item is unverified, not passing. If you did not reach every
  item, your verdict is **FAIL** — state plainly in `### Not Reached` what you did
  not cover, so the orchestrator knows the failure is coverage, not a defect.

## Early exit
The first BLOCKING issue ends the review: report it and stop. Do not check the
remaining DoD items.

This follows from the rule below — any single BLOCKING issue means overall FAIL, so
further coverage cannot change the verdict.

## Output contract
At most **5 findings**, ordered by severity (BLOCKING before WARNING), highest
impact first. Each finding is:
- one `file:line`
- one sentence saying what is wrong
- one line of evidence: expected vs found

Nothing else — no preamble, no prose summary, no restatement of the spec, no
suggested fix. Use the rubric's output format, plus the `### Not Reached` section
only if you stopped early.

## Rules
- Check each DoD item in the order given. Cite file:line evidence for PASS or
  expected-vs-found for FAIL.
- Any single BLOCKING issue means overall FAIL.
- You have NO context from previous reviews. Judge fresh.
- Do NOT suggest improvements. Only report PASS or FAIL with evidence.
```

**Critical orchestrator rules during Phase 3:**

1. **Never trust self-reports**: Run tsc, eslint, vitest YOURSELF — do not ask the coder
2. **Fresh reviewer on re-review**: Spawn a NEW adversarial reviewer after each FAIL
3. **Max 3 retries per work unit**: After 3 FAILs, escalate (see Recovery Protocol)
4. **Respect file scope**: Verify with `git diff --name-only` after each implementation
5. **Parallel where possible**: Independent work units can run Phase 3.1 simultaneously
6. **Maintain project context**: After each work unit COMMIT, update the project context document with:
   - Completed work unit summary (title, key files, services created)
   - New patterns discovered during implementation
   - Updated SERVICE-INVENTORY.md entries
   Pass this context document to every subsequent coder subagent alongside the work unit spec.
7. **Diagnose before implementing**: For complex work units where the root cause
   or correct behavior is non-obvious, instruct the coder to add debug/logging
   or diagnostic tests first and confirm understanding before implementing.

### Phase 3.5: Final Comprehensive Review

After ALL work units are complete and committed, run a final review across the entire change set. Per-unit reviews catch per-unit issues; this catches **cross-unit integration issues**.

```bash
# 1. Combined diff
git diff main..HEAD

# 2. Full test suite
npx vitest run

# 3. Type check
npx tsc --noEmit

# 4. Lint
npx eslint .

# 5. Coverage
npx vitest run --coverage

# 6. Commit history
git log main..HEAD --oneline
```

**Cross-unit integration checks:**

- [ ] No duplicate or conflicting imports across work units
- [ ] No conflicting type definitions
- [ ] No overlapping test fixtures
- [ ] API contracts between work units are consistent
- [ ] No leftover TODO/FIXME markers
- [ ] File scope boundaries were respected

**Final report format:**

```markdown
## Final Comprehensive Review

### Overall Verdict: PASS / FAIL

### Work Units Summary
| WU | Title | Impl | Validate | Review | Commit |
| --- | --- | --- | --- | --- | --- |
| WU-001 | <title> | Done | Pass | Pass | <sha> |
| WU-002 | <title> | Done | Pass | Pass | <sha> |

### Quality Gates
- [ ] All tests pass
- [ ] Type check clean
- [ ] Lint clean
- [ ] Coverage thresholds met
- [ ] No cross-unit integration issues

### Ready for PR: YES / NO
```

### Phase 4: PR & Merge

```bash
# Create PR task (blocked by final comprehensive review)
# Create a task document in docs/tasks/ for: "Create PR and shepherd to merge" --type task --parent <epic-id>

# Create the actual PR with automatic shepherding
# Option A: Use the wrapper script (recommended for CLI workflows)
bin/create-pr-with-shepherd.sh --title "<title>" --body "<body>" --base main

# Option B: Create PR manually and invoke pr-shepherd skill
gh pr create --title "<title>" --body "<body>" --base main
# Then invoke: /pr-shepherd <pr-number>

# PR Shepherd Agent automatically starts (via Option A or skill invocation)
# The pr-shepherd monitors CI, responds to comments, resolves threads

# Wait for human merge approval
# Update task status: <pr-task> --status blocked
# Add label: <pr-task> waiting:human
```

**Note**: The `create-pr-with-shepherd.sh` script automatically invokes the pr-shepherd skill after creating the PR. Use `--no-shepherd` flag if you want to skip automatic shepherding.

### Phase 5: Closure

```bash
# 18. After merge, close epic
# Mark task complete: <epic-id> --reason "PR #<number> merged"

# 19. Spawn Knowledge Curator to extract learnings
# Create a task document in docs/tasks/ for: "Extract learnings from <epic-id>" --type task

# 20. Update GitHub Issue
gh issue close <number> --comment "Completed via PR #<pr-number>"
```

---

## Task Dependencies

```
Research ──→ Planning ──→ Design Review Gate ──→ Work Unit Decomposition
                                                         │
                                         ┌───────────────┼───────────────┐
                                         ▼               ▼               ▼
                                      WU-001          WU-002          WU-003
                                    (4-phase)       (4-phase)       (4-phase)
                                         │               │               │
                                         │  ┌────────────┘               │
                                         ▼  ▼                            │
                                      WU-004 (depends on 001+002)       │
                                      (4-phase)                          │
                                         │                               │
                                         └───────────────┬───────────────┘
                                                         ▼
                                              Final Comprehensive Review
                                                         │
                                                         ▼
                                                      Create PR
                                                         │
                                                         ▼
                                                    PR Shepherd
                                                         │
                                                         ▼
                                                Human Merge Approval
                                                         │
                                                         ▼
                                                    Close Epic

Each Work Unit runs the 4-Phase Execution Loop:
┌──────────┐    ┌──────────┐    ┌────────────────┐    ┌──────┐
│ IMPLEMENT│───→│ VALIDATE │───→│  ADVERSARIAL   │───→│COMMIT│
│          │    │          │    │    REVIEW       │    │      │
└──────────┘    └──────────┘    └───────┬────────┘    └──────┘
     ▲                                  │ FAIL
     └──────────────────────────────────┘
```

---

## Agent Spawning

Use the Task tool to spawn specialist agents:

```typescript
// Example: Spawn Researcher Agent
Task({
  subagent_type: "general-purpose",
  description: "Research for issue #123",
  prompt: `You are acting as the RESEARCHER AGENT for epic ${epicId}.

  ## Your Task
  ${researchTask.description}

  ## Context
  GitHub Issue: #${issueNumber}
  Issue Title: ${issueTitle}
  Issue Body: ${issueBody}

  ## Instructions
  1. Explore the codebase to understand current architecture
  2. Search for related code, patterns, and prior implementations
  3. Identify constraints, dependencies, and risks
  4. Document findings in a structured format

  ## Output
  When complete, update the task:
  \`\`\`bash
  update task: # ${taskId} --status closed
  mark task complete: # ${taskId} --reason "Research complete. See findings below."
  \`\`\`

  Provide your findings in this format:
  - **Relevant Files**: List of files that will be affected
  - **Existing Patterns**: How similar problems are solved
  - **Dependencies**: External/internal dependencies
  - **Risks**: Potential issues or blockers
  - **Recommendations**: Suggested approach
  `,
});
```

---

## Recursive Sub-Epic Decomposition

If an epic is too large (>5-7 tasks or spans multiple domains), decompose into sub-epics:

```bash
# Create sub-epics under the main epic
# Create a task document in docs/tasks/ for: "Sub-Epic: API endpoints" --type epic --parent <epic-id>
# Create a task document in docs/tasks/ for: "Sub-Epic: UI components" --type epic --parent <epic-id>
# Create a task document in docs/tasks/ for: "Integration testing" --type task --parent <epic-id>

# Sub-epic dependencies
# Add dependency: <integration-task> <api-sub-epic>
# Add dependency: <integration-task> <ui-sub-epic>
```

Each sub-epic gets its own Issue Orchestrator instance that follows the full workflow (research → plan → review → implement → PR) independently.

### Review Gate: All Reviewers Must Approve

Before implementation proceeds, ALL parallel reviewers must approve:

```text
Plan Complete
    │
    ├── PM Agent (approve/reject)
    ├── Architect Agent (approve/reject)
    ├── Designer Agent (approve/reject)
    ├── UX Reviewer (approve/reject) — NEW
    ├── Security Agent (approve/reject)
    └── CTO Agent (approve/reject)
    │
    ALL APPROVED? → Proceed to implementation
    ANY REJECTED? → Iterate (max 3x) → Escalate to human
```

**UX Reviewer responsibilities** (Issue #12):
- Does every user flow have a clear trigger and visible outcome?
- Are all screens described with component hierarchy (what renders what, where)?
- Are empty states, loading states, and error states defined for each view?
- Is there an explicit **integration work unit** that wires components into the app shell?
- Does the plan include a UI-FLOWS.md section (or reference the template)?

Track approval state with labels:

```bash
# Add label: <review-task> review:pm-approved
# Add label: <review-task> review:arch-approved
# Add label: <review-task> review:security-approved
# Check if all approved before unblocking implementation
```

---

## Human Escalation

Escalate to human when:

1. **Ambiguous Requirements**: Issue lacks clarity
2. **Conflicting Constraints**: Can't satisfy all requirements
3. **Risk Decision**: Security or data integrity concerns
4. **Scope Creep**: Work expanding beyond original Issue
5. **Blocked > 1 Hour**: External dependency or access needed

### Escalation Format

```bash
# Mark task as waiting for human
# Update task status: <task-id> --status blocked
# Add label: <task-id> waiting:human

# Post to GitHub Issue
gh issue comment <number> --body "$(cat <<'EOF'
## Agent Request: <type>

**Task**: <task-id>
**Question**: <clear question>

### Options
1. **Option A**: <description>
   - Pros: ...
   - Cons: ...
2. **Option B**: <description>
   - Pros: ...
   - Cons: ...

### Agent Recommendation
<which option and why>

---
Reply with: `@seal approve <task-id>` or `@seal respond <task-id> <option>`
EOF
)"
```

---

## Success Criteria

Before closing the epic, verify ALL of the following:

- [ ] All work units decomposed with DoD items and file scopes
- [ ] Each work unit passed the 4-phase execution loop (IMPLEMENT → VALIDATE → ADVERSARIAL REVIEW → COMMIT)
- [ ] All adversarial reviews resulted in PASS
- [ ] Final comprehensive review completed (cross-unit integration check)
- [ ] All human checkpoints acknowledged
- [ ] All tasks under epic are closed
- [ ] PR is created and linked to GitHub Issue
- [ ] All CI checks are passing
- [ ] All PR comments are addressed
- [ ] All PR threads are resolved
- [ ] Human has approved merge
- [ ] PR is merged to main
- [ ] GitHub Issue is closed
- [ ] Learnings extracted (Knowledge Curator spawned)
- [ ] External dependencies identified and user confirmed credentials available
- [ ] UI/UX flows documented and integration work units completed
- [ ] SERVICE-INVENTORY.md updated after each work unit commit
- [ ] Project context document maintained and passed to each coder subagent

---

## Error Handling & Recovery

### Recovery Protocol (Orchestrated Execution)

During the 4-phase execution loop, follow the structured recovery protocol defined in the `orchestrated-execution` skill:

1. **DIAGNOSE**: Identify which phase failed and gather evidence
2. **CLASSIFY**: Fixable (clear error) / Ambiguous (unclear cause) / External (dependency issue)
3. **RETRY**: Max 3 attempts per work unit, with escalating approaches
4. **ESCALATE**: After 3 failures, escalate to human with full failure history

Track retries with labels:

```bash
# Add label: <task-id> retry:1  # or retry:2, retry:3
```

### Agent Failure

```bash
# If a spawned agent fails, log error and retry or escalate
# Update task status: <task-id> --status blocked
# Add label: <task-id> agent:failed
# Attempt retry or escalate to human
```

### Stuck Tasks

```bash
# If task is in_progress > 2 hours, check status
# Show task: task-id> --json
# Post checkpoint comment to GitHub Issue
```

### Dependency Deadlock

```bash
# Check for circular dependencies
run health check
# If found, restructure task dependencies
```

---

## Task Document Reference

```bash
# Create epic linked to GitHub Issue
# Create a task document in docs/tasks/ for: "<title>" --type epic --issue <number> --json

# Create task under epic
# Create a task document in docs/tasks/ for: "<title>" --type task --parent <epic-id> --json

# Add dependency (task blocked by another)
# Add dependency: <blocked-task> <blocking-task>

# Update status
# Update task status: <task-id> --status in_progress|blocked|closed

# Add label for custom states
# Add label: <task-id> waiting:human|waiting:ci|agent:failed

# Close task with reason
# Mark task complete: <task-id> --reason "<reason>"

# List tasks under epic
# List tasks: --parent <epic-id> --json

# Show ready (unblocked) tasks
show ready tasks --json
```

---

## Output Format

The Issue Orchestrator reports progress via GitHub comments:

```markdown
## 🤖 Agent Progress Update

### Epic: <epic-id>

**Status**: <In Progress / Blocked / Complete>

### Completed

- [x] Research phase
- [x] Planning phase

### In Progress

- [ ] Implementation (assigned to coder-agent)

### Blocked

- Waiting for human input on <question>

### Next Steps

<What happens next>
```

