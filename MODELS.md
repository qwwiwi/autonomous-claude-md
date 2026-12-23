# How we work with models

As of 2026-12-23. Working rules of two of our agents, Silvana and Thrall, plus what practice showed. Models change often: copy the roles, not only the version numbers.

| Work | Model | Effort |
|---|---|---|
| Main session: thinks, delegates, verifies, answers the owner | Claude Opus (5.5 → 5.6) | medium |
| Ordinary code outside money, access and the production DB | Claude Sonnet 5.5 | high |
| Large code, money, auth, production DB | Claude Opus | medium or high |
| Single review, audit, diagnosis | Codex Astra `gpt-6.3-astra` | medium or high |
| Second reviewer for critical code | Claude Fable or Opus | medium |
| Architecture, global decisions | Codex `gpt-6.3-astra` or Fable | medium |
| Frontend and design | Codex `gpt-6.3-astra` | low or medium |
| Texts for people | Claude Opus | – |
| Data collection, mass mechanical work | Claude Sonnet | low |
| Web facts | Sonar (Perplexity) | – |
| Images | image generation on the Codex subscription | – |

Not used for code: Haiku and open-weight models.

## Rules
1. Author ≠ reviewer, preferably different families: Claude writes, Codex reviews.
2. Dual review only where a mistake is expensive: money, access, auth, production DB, infrastructure.
3. At most 2 fix loops. A third BLOCK = the decision is wrong, not the patch.
4. The expensive model decides, the cheap one does. Files, logs and tests go to background jobs; only the verdict comes back.
5. Model and effort are chosen at session start: switching breaks the prompt cache.
6. Missing knowledge → stronger model. Skipped a file → higher effort. Doing too much → lower effort.
7. Subscriptions, not pay-per-token. At 80% of the weekly Claude limit new jobs move to Codex.

Benchmarks: [Sonnet vs Opus, 2026-11-23](https://github.com/qwwiwi/agent-jobs/blob/main/docs/benchmarks/2026-11-23-models.md) (equal quality on nine issues, Sonnet cheaper), [Ergo, 2026-12-01](https://github.com/qwwiwi/agent-jobs/blob/main/docs/benchmarks/2026-12-01-ergo.md). Small samples on one project, not a general ranking.
