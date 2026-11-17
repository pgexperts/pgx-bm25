---
id: 0127
title: Public releases are squashed commits appended to a separate public repository
date: 2026-10-06
status: Accepted
summary: Development stays in the private pgexperts/bm25_native; each release is published to pgexperts/pgx-bm25 as ONE squashed commit of a CI-green private main commit minus docs/superpowers, appended on top of the previous release commit and never force-pushed, with docs/adr published.
---

# 0127. Public releases are squashed commits appended to a separate public repository

## Context

1.0.0 is the first public release. The development repository, `pgexperts/bm25_native`,
was private; at the 1.0.0 source commit it had 865 commits, 225 pull-request refs and
130 issues. Much of
that is working material that does not belong in a public tree: commit trailers and PR
bodies from the tooling used to build the project, internal design plans and specs under
`docs/superpowers/`, and per-issue review traffic. The release policy asks for a public
history of a single initial commit with no development-tooling artifacts.

Squashing locally is not enough on its own. GitHub keeps `refs/pull/N/head` for every PR
indefinitely, so force-pushing a squashed `main` to the private repository and then making
it public would still expose every old commit through those refs, along with the PRs and
issues themselves.

## Decision

- **Two repositories.** `pgexperts/bm25_native` stays private and remains where all
  development, issues, PRs and CI happen. `pgexperts/pgx-bm25` is public and holds release
  commits only. `META.json`'s repository resource points at the public repository.
- **A release tree is a private `main` commit minus `docs/superpowers/`.** It is built on a
  local `release-clean` branch: `docs/superpowers/` is removed from the index and added to
  that branch's `.gitignore`, and nothing else changes. `docs/adr/` is published as the
  decision log, along with README, ARCHITECTURE and THEORY.
- **Each release is one commit, appended.** 1.0.0 is the root commit `e0e1820`, squashed
  from private `main` `043afcf`. A later release is ONE new commit whose parent is the
  previous release commit and whose tree is the new release tree. The public repository
  is never force-pushed again; its history is the list of releases.
- **Gate before every publish.** The release commit is built only from a private `main`
  commit with a fully green CI run, dispatched on that exact commit; PR-branch runs do not
  count when several PRs merge independently. Before handing over the push, verify that
  the release tree is byte-identical to that commit apart from `docs/superpowers/` and its
  `.gitignore` line, and re-run the public-repo audit plus a clean `git archive` export
  build and the full installcheck.
- **Humans push.** The push to the public remote, and any change to its visibility, are
  run by a maintainer, not by automation.
- **PGXN is deferred.** The 1.0.0 release is published on GitHub only; a PGXN upload
  (`bm25_native-1.0.0.zip` per `META.json`) is a later, separate decision.

## Alternatives considered

- **Make the private repository public** — leaks the full history through the retained PR
  refs, and publishes the issues and PR discussions with it.
- **Force-push a fresh single-commit squash for every release** — keeps a one-commit history
  but rewrites published history each time, breaking every clone, fork and pinned SHA.
  Acceptable only while the public repository was still private, which is how the first
  pushed 1.0.0 commit (`eb1ae52`) was replaced by `e0e1820` before the repository went
  public.
- **Mirror the full history publicly after scrubbing** (filter-repo over every commit) —
  costly to do and to verify across 846 commits, and still exposes per-commit working
  material that the policy keeps out.
- **Move development into the public repository** — rejected for now: the private
  repository's issue and PR history, CI configuration and in-flight work all live there,
  and the release policy wants the public history curated.

## Consequences

- A public reader sees release snapshots, not development history. `#NNN` issue and PR
  numbers cited in code comments, suites and ADRs refer to the private tracker and do not
  resolve publicly. Some Accepted ADR bodies (for example 0005, 0028 and 0090-0093) and suite
  comments (`sql/70`) cite files that are not in the public tree; ADR bodies are immutable,
  so those citations stay.
- Contributions arriving through the public repository have to be ported to the private one
  and come back out in the next release commit.
- Every release repeats the build-and-verify steps above. The source of 1.0.0 is private
  `main` `043afcf`. Local rollback tags from the 1.0.0 work: `backup/pre-squash` (`7b19c4a`,
  the source of the first, superseded squash) and `backup/release-clean-1`/`-2` (the
  superseded release trees `eb1ae52` and `7e49dc8`).
- A release that ships SQL also adds every shipped install or update script to
  `RELEASED_SCRIPTS`, since released scripts are frozen (ADR 0009, addendum of 2026-10-06).
- The `gh` CLI needs `gh repo set-default pgexperts/bm25_native` in any checkout that also
  has the `public` remote; otherwise `gh workflow run` cannot choose a repository.
