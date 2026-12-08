# Native SketchUp 2017 field harness

Runs one exact, extracted release RBZ inside a dedicated SketchUp 2017 process,
imports a PDF with the Auto preset (all pages), saves a native SKP, and reopens
it in a second fresh process to confirm every page group survived.

Files:

- `launch.py` starts SketchUp with `-RubyStartup native.rb`, dismisses the
  welcome window, and disables normal plugins for the run (restored after).
- `native.rb` loads only the extracted RBZ in `./runtime`, refuses a mixed or
  wrong-version runtime, imports, saves and writes JSONL receipts.
- `run_versioned.py` checks `./runtime` against `runtime-manifest.json`
  (every archive member SHA-256 plus the RBZ SHA-256), then runs import and
  reopen. `status.py` prints the live page and memory of the running import.
- `test_startup_reentry.rb` and `test_checkpoint_skip.rb` are plain-Ruby
  controls: `ruby test_startup_reentry.rb success|failure|deferred` and
  `ruby test_checkpoint_skip.rb`.

Set `BC_EXPECTED_VERSION` (default `3.7.188`) to the RBZ version under test.
Field drawings, extracted runtimes and results are private and are not
committed; keep output off C: (for example `D:\BlueCollar-Test-Results\SketchUp`).

## Fixes in this version

1. **Startup re-entry.** SketchUp 2017 can dispatch the one-shot startup
   timer again while the importer pumps the Windows message queue
   (`ImportRunControl#windows_peek`). The second dispatch re-ran the harness
   mid-import, found the importer already loaded, raised
   `isolated process unexpectedly loaded normal importer`, and quit SketchUp
   around page 10. The timer now claims the invocation before any host call.
2. **Checkpoint copies.** SketchUp 2017 refuses `Model#save_copy` on a model
   that has never been saved, so every retained-page checkpoint logged
   `Model must be saved before copying.` The harness now records a skip for
   an unsaved model and copies only once the model has a path.
3. The expected version is configurable, and the optional field-drawing hooks
   load only when present.
