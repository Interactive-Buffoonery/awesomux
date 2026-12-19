# 0044 — Pull request identity and refresh

- **Status:** Proposed
- **Date:** 2026-12-18
- **Deciders:** Sarah

## Context

A worktree can point at a fork, a private GitHub server or a repository that
two accounts can read. A branch name alone cannot identify a pull request or
the account that should act on it. Independent path bar and document lookups
also multiply traffic when several windows show the same work.

## Decision

Settings owns a versioned, machine-local list of connections. Match the
remote to an exact host and an unambiguous account. The GitHub CLI owns
credentials. Use a single credential for identity validation and the action it
authorizes. Never evaluate shell aliases, retry on a different connection or
attach a credential to a redirect. If the identity changes, hide private data
until the connection is verified again.

One process-wide coordinator shares in-flight reads and accounts for requests
across windows. Share limits by host and account, but keep cached responses
separate by connection, credential, repository, resource and revision.
Honor provider pauses across launches. Stop automatic refresh when a reader
is hidden or idle. Local Git comparisons work offline.

A pull request tab restores from a versioned identity and view state. Fetch
its contents after verification. Keep provider text, credentials, drafts and
pending actions out of the session snapshot and diagnostics. Render remote
content locally without loading third-party resources.

Only an explicit submission may change a pull request. Recheck the target,
actor and permissions. Bind reviews to a published commit and require the
server to enforce the confirmed head for merge and queue requests. Reconcile
an uncertain result before offering another attempt. A queued request stays
pending until the provider reports the result.

## Consequences

Two views can share a read without giving one account access to another
account's data. A stale view can show its age, but cannot authorize a write.
Ambiguous remotes require a choice in Settings. Unsupported actions open the
provider page at the user's request. Unsent drafts need a discard decision
on close and cannot be recovered after a crash.
