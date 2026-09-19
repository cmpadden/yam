---
name: generate-changelog
description: Generate a Keep a Changelog release section by reviewing commits merged to main since the most recent version tag. Use when preparing a yam release or updating CHANGELOG.md.
license: MIT
compatibility: Requires git and gh authenticated for the repository.
---

# Generate Changelog

Generate and write a concise, user-facing release section from work that reached `main` since the previous version release. The skill updates `CHANGELOG.md`, but must not create tags, GitHub releases, commits, or pull requests unless the user separately asks.

## Inputs

The optional user argument is the target version, for example:

```text
/skill:generate-changelog 0.0.1
```

If omitted, read the version from `build.zig.zon` and state that it was inferred. Ask for clarification only if no version can be determined.

Use the current UTC date in `YYYY-MM-DD` form unless the user supplies a release date.

## Establish the release range

1. Fetch the current main branch and tags without changing the working tree:

   ```sh
   git fetch origin main --tags
   ```

2. Use `origin/main` when it exists; otherwise use local `main`.
3. Find the newest reachable semantic version tag matching `v[0-9]*`:

   ```sh
   git tag --merged <main-ref> --sort=-v:refname --list 'v[0-9]*'
   ```

4. If a prior tag exists, review `<tag>..<main-ref>`. If no tag exists, this is the initial release: review the full reachable history from the root commit through `<main-ref>`.
5. Report the selected base tag/range before presenting the draft.

Do not treat an unmerged branch, a tag not reachable from main, or a commit date as the release baseline.

## Review, do not mechanically transcribe

Collect evidence from both the mainline history and underlying implementation:

```sh
git log --first-parent --format='%H%x09%s' <range>
git log --no-merges --format='%H%x09%s' <range>
git diff --stat <range>
```

For material changes, inspect the commit diff and related PR metadata with `gh pr view` or `gh pr list` when available. Merge commits, benchmarks, refactors, test-only changes, and dependency mechanics are not automatically changelog entries.

Write for Yam users, not contributors:

- Combine related implementation commits into one entry.
- Describe behavior and commands, not source files or commit hashes.
- Include breaking changes, migration requirements, security implications, and known limitations explicitly.
- Omit internal-only work unless it changes reliability, performance, compatibility, or supported platforms.
- Never invent support, compatibility, or recovery guarantees.

For example, say snapshots recreate fresh panes rather than claiming arbitrary process restoration.

## Required output format

Return Markdown in Keep a Changelog format:

```markdown
## [<version>] - <YYYY-MM-DD>

### Added
- ...

### Changed
- ...

### Fixed
- ...
```

Use only non-empty sections from this set: `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`, `Security`.

For an initial release, include a short opening sentence after the version heading identifying it as Yam's initial experimental release, then categorize all user-visible capabilities. Do not use an `Unreleased` heading in generated output; that is maintained in `CHANGELOG.md` around the generated section.

After the section, include a short **Review notes** list containing:

- the examined git range;
- any user-facing uncertainty that needs confirmation;
- important deliberately deferred functionality.

## Write `CHANGELOG.md`

After generating and presenting the release section:

1. Read the complete existing `CHANGELOG.md`, if it exists.
2. If it does not exist, create it with:

   ```markdown
   # Changelog

   All notable changes to this project will be documented in this file.

   The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

   ## [Unreleased]
   ```

3. Refuse to write if a heading for the target version already exists; report that duplicate rather than producing two release entries.
4. Preserve the heading, introduction, links, and `Unreleased` section.
5. Insert the generated version section directly below `Unreleased`.
6. Do not rewrite prior release entries.
7. Show the diff and identify the release range used.

A user may ask for a draft-only run; in that case, present the section but do not modify the file.
