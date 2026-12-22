---
id: 0128
title: PostgreSQL 19 is a supported, CI-gated major, shipped as a no-SQL patch release
date: 2026-11-17
status: Accepted
summary: PostgreSQL 17, 18 and 19 are all supported and CI-gated (19 ahead of GA, from apt's 19 component and a source-built 19rc2 hardening/asan leg), and the 1.0.1 release that adds it decouples the release version (META.json, .pgx-build.yml) from the SQL default_version, which stays 1.0.
---

# 0128. PostgreSQL 19 is a supported, CI-gated major, shipped as a no-SQL patch release

## Context

The PGDG packagers asked for a PostgreSQL 19-compatible release (pgx-bm25 issue 2) ahead of
19.0 GA, so that the PGDG packages for 19 could ship the extension. The code already built
and passed on PG19: the header-level changes it needed were tracked under issue #236, and a
19rc2 run was green. CI, however, kept 19 outside the gate:

- `build-and-test` carried 19 as an `include`-only `experimental` leg read by
  `continue-on-error`, so it could not fail a run (ADR 0098's 2026-10-05 addendum).
- `hardening` (cassert + UBSan, ADR 0008) and `asan` (ADR 0090) had no PG19 leg at all. That
  was recorded as residual D28 of the #309 review: a pre-release can assert on its own bugs.

A release that claims PG19 support cannot ship from a pipeline in which nothing on 19 can go
red. And the cassert leg is exactly where 19 has already paid off: #244's buffer re-lock
assert was PG19-only and was caught only by a hand-built cassert PG19.

The release itself changes no SQL. ADR 0052's packaging check derived every manifest version
from the control file's `default_version`: META.json had to be the padded `1.0.0`, and
`.pgx-build.yml` had to equal `1.0`. So the only way to cut 1.0.1 under that rule was to bump
`default_version`, which, with the 1.0 install script frozen (ADR 0009's 2026-10-06 addendum),
means shipping a `bm25_native--1.0--1.0.1.sql` update script with nothing in it.

## Decision

**PostgreSQL 17, 18 and 19 are the supported majors, and every one of them gates CI.**

- `build-and-test` is a plain `pg: [17, 18, 19]` matrix: no `experimental` key, no
  `continue-on-error`, no job-name suffix. Until 19.0 lands in apt.postgresql.org's `main`, the
  19 leg installs the newest pre-release from apt's numbered `19` component (the trailing
  component on the apt source line, a no-op for 17/18). That component is dropped once 19.0 is
  in `main`.
- `hardening` and `asan` each gain a source-built cassert `19rc2` leg beside 17.11 and 18.6,
  bumped to `19.0` at GA. `pg_ver` only feeds the tarball URL, the unpacked directory name and
  the cache key, all of which follow the release's own spelling, so the dotless `19rc2` needs
  no special case.
- A red 19 leg is a release blocker. If a pre-release leg asserts or fails on the server's own
  bug, that is reported upstream; it is not worked around in the extension and the leg is not
  demoted to non-gating.

This retires residual D28 (ADR 0008, ADR 0090).

**The release version and the extension's SQL version are decoupled for a release that ships
no SQL.**

- `bm25_native.control`'s `default_version` stays `1.0`. META.json's `version` (and
  `provides.version`, which must equal it) is an `X.Y.N` release of `default_version` `X.Y`;
  1.0.1 is the first such release.
- `.pgx-build.yml`'s `version` equals META.json's release version, not `default_version`. The
  PGX/PGDG packages are labelled from it, so 1.0.1 packages are labelled 1.0.1, not 1.0.
- A no-SQL patch release has no update script. Released scripts stay
  frozen (ADR 0009); a release that does change SQL still bumps `default_version` and ships an
  update script.
- `test/check_packaging_identity.py` enforces this: META.json's leading parts must equal
  `default_version` (a three-part `default_version` leaves no patch slot and must match
  exactly), and `.pgx-build.yml` must carry META.json's exact string. A 1.0 -> 1.1 bump that
  forgets the manifests still fails the gate. This amends the derivation ADR 0052 recorded.

## Alternatives considered

- **Keep 19 non-gating until GA.** The posture through the betas (issue #236), on the grounds
  that a pre-release can fail for its own bugs. Rejected: the 1.0.1 release claims 19 support,
  so a green pipeline must mean 19 works, and #244's PG19-only assert shows that the cassert
  leg finds real defects there rather than noise. The pre-release's own bugs are handled by
  reporting them, not by hiding the leg.
- **Bump `default_version` to 1.0.1 with an empty update script.** Keeps ADR 0052's single
  derived version. Rejected: every existing install would need an `ALTER EXTENSION ... UPDATE`
  that changes nothing, and the empty script would become one more released, frozen,
  sha256-pinned file to carry forever, all for no SQL change.

## Consequences

- PG19 regressions now fail CI on every leg that matters: build/regression/TAP, cassert +
  UBSan, and ASan. The PG19 header-level differences (dropped transitive includes, removed
  macros; listed in ARCHITECTURE.md's CI notes) mean a file that compiles clean on 17/18 can
  still turn the 19 leg red.
- Two pieces of GA follow-up are committed to: bump the hardening/asan `19rc2` legs to `19.0`,
  and drop the apt `19` component from build-and-test once 19.0 is in `main`. Until then, apt
  takes the newest 19 package unpinned, so build-and-test can move to a later candidate before
  the source-built legs' pinned `pg_ver` is bumped to match.
- A pre-release bug in the server can block a merge until it is reported and fixed or
  understood. That cost is accepted as the price of claiming support before GA.
- A release is no longer a "two-file edit minimum" (ADR 0052) in every case: a no-SQL patch
  release edits META.json and `.pgx-build.yml` but not the control file. A release that ships
  SQL still bumps `default_version`, the manifests, and adds an update script.
- `pg_virtualenv` in build-and-test is pinned to the leg's major (`-v ${{ matrix.pg }}`). Runner
  images can preinstall a PostgreSQL major (ubuntu-26.04 ships 18), and `pg_virtualenv`
  defaults to the newest major installed, so without the pin the 17 leg ran an 18 cluster
  against an extension built for 17. Every other job already selects its binaries by explicit
  `PATH`/`PG_CONFIG`.
- Landed in PRs #360 (PG19 gating, META.json 1.0.1), #361 (`pg_virtualenv -v`) and #362
  (`.pgx-build.yml` version tied to META.json). CI run 44148867806 on 221099f was green on all
  15 jobs, including hardening and asan on 19rc2.

## Addendum (2026-11-23)

The two GA follow-ups are done. PostgreSQL 19.0 is released and published in
apt.postgresql.org's `main` component (the numbered `19` component is now empty).
PR #365 moves the hardening/asan legs from `19rc2` to `19.0` and drops the `19` apt
component from build-and-test, so every major installs from `main`. CI run 45232466089
was green on all 15 jobs; build-and-test (19) installed `19.0-2.pgdg26.04+1`, and
hardening and asan ran on `19.0`.

"Gating" in this record means a red 19 leg turns the CI run red. As of this date `main`
has no branch protection or required status checks, so a red run does not mechanically
block a merge.

## Addendum (2026-12-22)

ADR 0135 supersedes this record's rule that the release version is an `X.Y.N` patch release
of `default_version` `X.Y`: a change that requires a `REINDEX` is at least a minor bump,
and the release version is any `1.x.y` release of the SQL major at or above
`default_version`. The rest of this record stands: `default_version` stays put when no SQL
ships, and `.pgx-build.yml` carries META.json's version. Release 1.1.0 is the first under the
new rule. ADR 0052's 2026-11-17 addendum restates the superseded rule; it has its own pointer.
