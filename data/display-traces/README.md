# Display engine traces

Our own measurements from the laptop: display register values and changes during boot and during
hibernate resumes, taken by the diagnostic code in the NVIDIA patch. File names start with the
test cycle (`79a` = cycle hibsess79a in the lab notebook).

| Files | What they are |
|---|---|
| `*-disptrace.txt` | every change of 37 display registers for 8 s after the RM resume. Good resumes: 79a, 82a, 83a. Hung resumes: 80a, 84a, 85a, 86a |
| `*-widetrace.txt` | the same over all display register blocks |
| `*-replaywatch.txt` | which replayed RPC changed which head register. 87a is the run that exposed the cause of the hang (two modeset transactions replayed without their core updates); 88a to 91a are with the skip list |
| `boot*-trace.txt` | the same trace during a normal boot, when the driver takes the display over from UEFI (never hangs): the reference for "what a correct take-over looks like" |
| `76a-*`, `77a-*`, `78a-*`, `disp-good-fresh.txt`, `disp-bad-75a-*`, `85a-stuck-*` | full register block dumps at fixed points of good and stuck resumes |
| `rr.py`, `mr.py`, `wr.py` | the register read/write helpers (BAR0 through sysfs, root only) |

Register names used in the report are guesses based on the nouveau source for older chips; the
addresses and values are facts. How to read the stuck state is explained in section 5 of
[docs/REVERSE-ENGINEERING.md](../../docs/REVERSE-ENGINEERING.md).
