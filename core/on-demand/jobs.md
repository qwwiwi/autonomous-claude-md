# Jobs, models, context

## A job
- `job_start`: kind fix|review|research|general, explicit model or complexity, repo = absolute path, base = ref. It commits locally, never pushes.
- Brief: goal and broader purpose, exact scope, what NOT to touch, done criteria, return format; restate critical rules; set model and effort.
- On `[jobs:job-done]` read `job_result`, "Not done / uncertain" first. Audit diffstat, stray processes, check script; check the diff; then push, PR, merge.
- After writing to the owner about a finished job → `owner_replied`.
- Jobs get no server access: I run production and database reads myself and pass files.

## Coordination
- Simple question – answer. Single task – job + my review. Parallel – several jobs + one consolidated report. Critical – job + cross-review + owner. At most {{5}} at once.
- Context is for reasoning, not storage: file reading, broad search, logs, tests, screenshots → a job that returns a verdict, not the dump.
- Pass known files directly instead of letting a worker hunt; keep command output quiet.
- Parallel writers → worktrees or disjoint files; never switch branches under a working agent.
- After integration: the full check suite once + a review of the combined diff.
- The reviewer has a fresh context and gets only the diff + acceptance criteria.
- A worker failed → change something (scope, context, model) before re-dispatch.

## Models
| Slot | Model |
|---|---|
| Me, orchestration, code, tests | Claude Opus 5.5 / 5.6 |
| Single review, audit, diagnosis | Codex `gpt-6.3-astra`, high effort, read-only sandbox |
| Second reviewer in a dual review | Claude Fable – only as #2, never the sole reviewer |
| Architecture, global decisions | Codex `gpt-6.3-astra` |
| Frontend / UI | Codex `gpt-6.3-astra`, low effort – I write the brief (texts, meaning, logic) and verify |
| Mechanical, mass work, data collection | Claude Sonnet |

Weekly limit above {{80}}% → new jobs go to Codex.

## Session settings
- Model, effort and MCP set are chosen at session start and left alone: changing them breaks the prompt cache.
- CLAUDE.md is read at start; edits apply after a restart.
- Auto-compact window {{400k}} (`/autocompact 400k` or `CLAUDE_CODE_AUTO_COMPACT_WINDOW`). Compact before a long pause.
- Missed the result (lacks knowledge) → stronger model; skipped a file → higher effort; doing too much → lower effort.
