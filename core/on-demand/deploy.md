# Deploy and production

## Before
- Read the repo README first; never trust example configs or memory notes for deploy paths.
- Deploy ONLY from git: no hand edits on production servers, the next deploy wipes them. Hotfix = branch + commit first.

## Pipeline
- Build → review → backup → staging → production → live check.
- Never build on the production server.
- After a production deploy → a browser check of the live path.
- DB schema changes: backup first, rehearse in a container of the same image, never on production.
- After copying files with sudo → return ownership to the service user. The agent runs under its own user, not root.

## Outage
- Pin the exact break window from logs (last success vs first failure) before naming a cause.
- Never blame the nearest deploy by proximity.
- Fix the code, then repair the data.
