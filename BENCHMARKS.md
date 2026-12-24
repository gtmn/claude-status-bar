# Benchmarks

What the app costs while Claude Code works, and how fast the icon reacts, over the fork's releases. Measured on
2026-12-24 on a MacBook Air (M3, 8 cores, macOS 27.2) with one display. CPU is a share of **one** core.

| Version | What changed |
|---|---|
| 0.4.5.4 | Before: the app redrew the icon for every frame and read the transcripts of all sessions. |
| 0.4.5.5 | macOS plays the icon's frames; transcripts of sessions that hooks cover aren't read. |
| 0.4.5.6 | macOS tells the app about session changes instead of a look every 0.4 s; cheaper file checks. |
| 0.4.5.7 | Without hooks: only the added lines of a transcript are read. |

## CPU, side by side

All three ran at the same time under the same simulated load: 25 hook sessions, "mark" style, all icons visible.

| | 0.4.5.4 | 0.4.5.5 | 0.4.5.6 |
|---|---|---|---|
| 10 of 25 working, icon only (2 x 20 s) | 21.2%, 21.7% | 1.6%, 1.6% | **0.60%, 0.65%** |
| All 25 resting (15 s) | 3.0% | 1.2% | **0.13%** |
| 10 of 25 working, with text and clock (15 s) | 28.3% | 3.3% | **2.2%** |

With text and clock, what's left is mostly the menu bar item's redraw each second.

## CPU without hooks (transcript fallback)

0.4.5.6 and 0.4.5.7, side by side under one load: 25 sessions, once covered by hooks, once by the fallback only.
Default settings. Load average 13-16.

| | 0.4.5.6 | 0.4.5.7 |
|---|---|---|
| Fallback, 10 of 25 working (2 x 15 s) | 14.4%, 12.5% | **0.66%, 0.87%** |
| Fallback, all resting (2 x 20 s) | 0.12%, 0.16% | 0.15%, 0.18% |
| Hooks, 10 of 25 working (2 x 15 s) | 1.8%, 2.2% | 1.8%, 2.1% |
| Hooks, all resting (2 x 20 s) | 0.06%, 0.07% | 0.06%, 0.07% |

0.4.5.6 read up to 512 KB of a transcript again on every change; now only the added lines are read. The hook rows
differ only by chance. Resting was measured with the kernel's exact counter (`proc_pid_rusage`): `ps` counts in steps
of 0.01 s, too coarse for it.

## CPU, real sessions

The installed app, just before and after each upgrade. The load differs between rows, so compare within a row.

| Sessions (working / all, at the start) | Before | After |
|---|---|---|
| 4 / 18 before, 6 / 25 after | 0.4.5.4: 17.5% (20 s) | 0.4.5.5: 2.8% (30 s and 40 s) |
| 5 / 22 | 0.4.5.5: 2.1% (20 s) | 0.4.5.6: **0.39%, 0.29%** (2 x 20 s) |

## Time until the icon reacts

Average (slowest) in the same side-by-side setup, 5 tries each, 4 for Esc.

| | 0.4.5.4 | 0.4.5.5 | 0.4.5.6 |
|---|---|---|---|
| Work starts | 134 ms (338) | 215 ms (368) | **44 ms (55)** |
| Permission needed | 303 ms (381) | 223 ms (301) | **55 ms (56)** |
| Work ends | 121 ms (213) | 201 ms (390) | **55 ms (56)** |
| Esc pressed | 331 ms (379) | 252 ms (299) | 1106 ms (1878) |

- 0.4.5.4 and 0.4.5.5 both look every 0.4 s, so the differences between those two are chance.
- Esc got slower on purpose: no hook reports it, so it waits for the check every 2 s (at most about 2.4 s). The same goes
  for a session whose process ends without a word.

## How it was measured

- Each version was built with its own bundle id and ran in a throwaway home (`HOME` and `CFFIXED_USER_HOME`; the app's
  folders come from `NSHomeDirectory()`, which ignores `HOME`).
- A script played the hooks: every 0.2 s it added a line to a random working session's transcript (about 700 KB each), and
  every second time it also replaced that session's state file (temp file, then rename).
- CPU: the process's CPU time from `ps -o time`, before and after, divided by the time in between.
- Reaction: the test builds logged a time whenever the icon's state changed; compared with the time of the write.

## Limits

- One Mac, short runs, few tries. Other programs kept it busy (load average 19-61 in the side-by-side runs, higher in the
  last live one). The versions side by side shared those conditions; the live before and after did not.
- During the 0.4.5.6 live run the icon was hidden behind the menu bar's `«`.
- With several displays the app still draws each frame itself: about 7% of a core when that was forced on one display
  (0.4.5.5). A real second display wasn't measured.
