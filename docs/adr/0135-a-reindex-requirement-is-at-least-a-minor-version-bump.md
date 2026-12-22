---
id: 0135
title: A change that forces existing indexes to be rebuilt is at least a minor version bump, and the packaging gate enforces it
date: 2026-12-22
status: Accepted
summary: The release version (META.json, .pgx-build.yml) is any 1.x.y release of the SQL major at or above default_version, and test/check_packaging_identity.py fails when BM25_ANALYZER_REVISION, BM25_CJK_REVISION or BM25_OLDEST_READABLE is above what the newest release shipped while the version's minor is not above that release's; this supersedes ADR 0128's X.Y.N rule.
---

# 0135. A change that forces existing indexes to be rebuilt is at least a minor version bump, and the packaging gate enforces it

## Context

ADR 0128 decoupled the release version from the SQL `default_version` for the no-SQL 1.0.1
release, and fixed the release version to an `X.Y.N` patch release of `default_version`
`X.Y` (restated in ADR 0052's 2026-11-17 addendum). The next release changes no SQL either
(`bm25_native--1.0.sql` is unchanged, so `default_version` stays `1.0`), but it moves the
analyzer revision from 6 to 7 (ADR 0130), so every existing index is refused until it is
rebuilt, and it adds disk formats v9 and v10 (ADRs 0131-0133). Under ADR 0128's rule it could
only be labelled 1.0.2: a patch number on a release that requires a `REINDEX` of every index.

Nothing tied the release number to that kind of change. A patch release is read by operators
as safe to apply without a maintenance step, and the revision constants that force a rebuild
live in C files no packaging review looks at.

## Decision

- **Any change that requires a `REINDEX` of an existing index is at least a minor version
  bump.** This supersedes ADR 0128's `X.Y.N` rule for the release version; the rest of ADR
  0128 (PostgreSQL 19 support, `default_version` staying put when no SQL ships,
  `.pgx-build.yml` carrying META.json's version) stands.
- **The release version is any release of the SQL major**: META.json's `version` is a
  three-part semver with the same major as `default_version` and not older than
  `default_version` padded to three parts. `provides.version` and `.pgx-build.yml` still
  equal it. So 1.1.0 is valid over `default_version` `1.0`, and a `default_version` bump
  that forgets META.json still fails.
- **The gate enforces the rule from source.** `test/check_packaging_identity.py` carries
  `RELEASED_VERSIONS`, one row per public release with the value each REINDEX trigger had in
  that release's own source (read with `git show <tag>:src/...`: 1.0.0 and 1.0.1 shipped
  analyzer revision 6, no cjk tokenizer, oldest readable format 5). It reads the current values
  from `src/` and fails when any is above the newest release's while META.json's (major,
  minor) is not above that release's. It also fails when META.json is older than the newest
  release. The triggers are:
  - `BM25_ANALYZER_REVISION` (fingerprint component 5): a bump moves every index's analyzer
    fingerprint, so every index is refused until rebuilt.
  - `BM25_CJK_REVISION` (fingerprint component 8, present only on `tokenizer = 'cjk'`
    indexes): a bump forces a rebuild of cjk indexes. A release that shipped no cjk tokenizer
    records none, and nothing is compared against it.
  - `BM25_OLDEST_READABLE`: raising it drops a format reader, and an index stamped older is
    refused with a `REINDEX` hint.
- **A row is added at release time**, in the release commit, beside `RELEASED_SCRIPTS` (ADR
  0127), and an existing row is never edited. The 1.1.0 release adds its row (analyzer
  revision 7, cjk revision 3, oldest readable 5).

## Alternatives considered

- **Keep ADR 0128's `X.Y.N` rule and label the release 1.0.2.** Passes the gate unchanged, but
  ships a release that requires a rebuild of every index under a patch number.
- **Bump `default_version` to 1.1 with an empty update script.** ADR 0128 rejected this: the
  SQL version would no longer describe the catalog, and an empty script is a frozen artifact
  with nothing in it.
- **Loosen the gate to "not older than `default_version`" with no trigger check.** Allows
  1.1.0, but leaves the rule to review, which is how the trigger constants in `src/` escaped
  any connection to the version in the first place.
- **Read the triggers from git tags at check time.** Needs the tags in the checkout (CI's
  shallow clone has none) and a git binary in a gate that is deliberately stdlib-only; a
  committed table is reviewable and works in an exported tree.

## Consequences

- A commit that bumps a trigger fails the packaging gate until META.json and `.pgx-build.yml`
  move to a new minor in the same change, so `main` carries the next release's version from
  that commit on, not from the release commit.
- Not covered: a fingerprint change that rides no revision bump (a new unconditional
  component, an edited probe word list, a change to how an existing component is derived).
  The fingerprint's own contract is that such a change rides an analyzer revision bump, and
  `t/038_standard_fingerprint_pin.pl` pins the literal `standard` fingerprints per major, so
  it fails CI there. A change to analyzer OUTPUT that skips the bump is the analyzer's defect,
  not something this gate can see.
- `min_read_version` floors are not triggers: they refuse a downgrade, not an upgrade.
- A release version that runs ahead by mistake (2.0.0 for 1.1.0) is refused only by the
  same-major rule; a needless minor bump is a review question.
- A forgotten `RELEASED_VERSIONS` row weakens the gate silently until the next release:
  later bumps are compared with an older release. The release checklist (ARCHITECTURE.md,
  "Publishing a release") names the row.
