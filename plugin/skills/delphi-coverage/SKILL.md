---
name: delphi-coverage
description: Measure which lines of a Delphi program its tests or a run of it execute, with the delphi-debugger MCP server. Use it when somebody asks for the code coverage of a Delphi project, which code has no tests, whether a change is tested, which lines ran during an operation, or before writing tests for existing Delphi code (DUnit, DUnitX, or any program that exercises the code).
---

# Code coverage of a Delphi project

It is **line** coverage: a covered line ran at least once. It does not say that
both branches of a condition ran, nor that a test checked the result. Say so when
the number is reported.

When the repository has its own instructions about building or running its
tests, follow them first: this skill is the general mechanics.

Prepare the projects as the `delphi-debug` skill says (`describe_project`,
`configure_debug_build` when options are missing, `build_project`). No special
build is needed: the lines are found through the debug information.

## The tests of a project

1. **Fix what 100 % means.** `coverage_reference` with `name` and `project` (the
   `.dproj` under test) or `binaries`, and `sourceRoot` (the folder of the code
   under test). Without a reference the percentage is of the lines that the test
   program happens to contain: a unit that no test uses is not in it, and the
   number looks better than it is.
2. **Run each test program**: `profile_run` with its `project`,
   `mode: "coverage"`, the same `sourceRoot` and `appendTo: <sessionId>`. The
   answer comes within `waitSeconds`; on `run: "running"` call `profile_wait`.
   Pass in `args` whatever keeps a test runner from waiting for a key at its end
   (DUnitX: `--exitbehavior:Continue`).
3. **`coverage_summary`**: per unit, most uncovered lines first. `by: "class"` or
   `"routine"` for more detail.
4. **`coverage_uncovered`** for the units that matter: the line ranges that did
   not run. `profile_annotate_source` shows them in the source.

Check that the tests passed. The coverage of a run that stopped half way is the
coverage of half a run: `run: "stopped"` or an unexpected exit code says so.

## The lines of one operation

`launch_project`, reach the point before the operation, `profile_start` with
`mode: "coverage"`, do the operation, `profile_stop`, then `coverage_summary` and
`profile_annotate_source`. It answers "which code runs when I press this button"
better than reading does.

## A change

`profile_archive` before it, run again after it, `coverage_diff` with the
archive: what the change gained and lost.

## Deciding what to test next

Do not chase the percentage. From the uncovered ranges choose the code whose
failure would hurt: calculations, money, dates, data written to a database, error
handling. Leave out generated code, form layout and plain getters, with
`exclude`, and say what was left out. After writing a test, measure again and
show that the lines it was written for now run.

Hits are exact counts. `N+` means at least N, on the few lines that cannot be
counted cheaply; `exactCounts: true` counts them too.
