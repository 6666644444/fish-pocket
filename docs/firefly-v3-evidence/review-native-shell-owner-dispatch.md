# Native shell command ownership during approval

## A replacement conversation cannot inherit an earlier shell approval

V3 §17 area 14, baseline `99fb547`. Traced native shell commands through the caller's async context, the pinned DSH tool selection, pre-execute approval, and around-dispatch. A valid caller was checked before entering the executor, but no check joined the original shell caller with the live registry at dispatch. The baseline Calendar fixture held the old command during pre-execute, replaced the Agent with a new object under the same ID and released approval; the old command still executed successfully.

The shell's exact nested native call ID now travels through the existing async context. At the iOS native dispatch hook, the existing caller check revalidates the captured Agent against the registry before dispatch proceeds. The updated Calendar and Browser fixtures with the real pinned executor both deny the old command without invoking its body, and allow the replacement Agent's new command exactly once. Existing native card, foreground screenshot, stable tool menu, scoped denial and DSH skill discovery/withdrawal tests also ran. The hook is limited to the marked shell call; ordinary model tools retain their existing dispatch path.

Windows Node 24.20.0: targeted 50 passed, 0 failed, 2 skipped; full engine with staged chat plugins 714 passed, 0 failed, 38 skipped. This proves the shown approval boundary only. It does not cancel Swift work already started, establish OS permission behavior, or verify a registry replacement after this hook while some later extension is awaiting its own dispatch decision. iOS skill approval and withdrawal remain unverified on device.
