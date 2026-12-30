---
name: delphi-performance
description: Find out where a Delphi program on Windows spends its time, with the sampling and timing profilers of the delphi-debugger MCP server. Use it when a Delphi application, screen, report, import or routine is slow, when CPU use is high for no visible reason, when two versions have to be compared for speed, or before and after an optimization. Measure before changing code.
---

# Finding why a Delphi program is slow

Measure first. A guess about a slow program is usually wrong, and an
optimization without a measurement before and after proves nothing.

When the repository has its own skill or instructions about slowness or about
running its programs, follow them first: this skill is the general mechanics.

Prepare the project as the `delphi-debug` skill says (`describe_project`,
`configure_debug_build` when options are missing, `build_project`): without line
numbers a profile cannot name lines.

## Which measurement

| Question | Mode |
|---|---|
| Where does the time go? (start here) | `sampling` |
| How many times is it called, how long does a call take? | `timing` |
| Which line of this routine? | `sampling`, then `profile_annotate_source`; exact: `timing` with `level: "line"` |

Sampling costs almost nothing and covers the whole program. Timing slows down
what it measures: restrict it with `include` (`unit:`, `class:`, `routine:`) to
what sampling pointed at. One collection at a time.

## Two ways to collect

- **A program that runs and ends**: `profile_run` with `project` and `mode`.
  `run: "running"` means that it goes on: call `profile_wait`.
  `durationSeconds` ends a program that does not end by itself.
- **One operation of an interactive application**: `launch_project` (or attach),
  bring the application to the point just before the slow operation, then
  `profile_start`, let the operation run, `profile_stop`. Ask the user to do the
  clicks and to say when it is done. Measuring only the operation keeps startup
  and idle time out of the result.

## Reading a sampling result

1. `profile_hotspots`: the routines with most samples. `exclusive` is time in
   the routine itself, `inclusive` with what it calls.
2. `profile_callers` of a hot routine that is not the program's own (RTL,
   string handling, a component library). The cause is in the caller.
3. `profile_tree` from the root to see how the time divides.
4. `profile_annotate_source` for the lines.

Counts are samples, not milliseconds or calls. **The `_cpu` columns count only
ticks in which the thread ran.** Much time and little CPU means that the thread
waited: a database query, the network, a lock, `Sleep`. No change to the Pascal
code makes a query faster: follow the callers to the statement that waits, and
look at how many times it is executed and at the query itself.

## Reading a timing result

`profile_timings`: calls, total, self, average, maximum. Very many calls with a
small average point at the caller's loop: often the same query or calculation
repeated for each row. Few calls with a large self time point at the routine
itself. Times contain the cost of measuring, which weighs most on very short
routines: compare them with each other, not with a stopwatch.

## Before proposing a change

- Say how much of the total the change can save. A routine with 3 % of the time
  is worth 3 % at most.
- Measure again after the change, same input, same build configuration, and
  report both numbers. `name` on the collection makes the two sessions easy to
  find in `profile_sessions`.
- The Debug configuration is not optimized: proportions hold for most programs,
  tight arithmetic loops gain in Release. Say which build was measured.
