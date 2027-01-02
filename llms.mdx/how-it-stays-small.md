# Why Sairen is fast (/how-it-stays-small)

<a id="how-it-stays-small" className="command-anchor" />

Sairen stays small by avoiding background daemons, thread pools, and unnecessary work per turn. Instead, it keeps state in flat, bounded buffers and pushes concurrency into short-lived child processes.

## Incremental request buffer [#incremental-request-buffer]

For direct HTTP providers, Sairen holds the serialized conversation in a growing buffer. On an ordinary turn it appends only the new messages and finishes the request without reserializing the whole history. That stable prefix also lets providers reuse cached input. Compaction and model switches can rebuild the history; `/new` starts over.

## Single-threaded execution [#single-threaded-execution]

Sairen itself is single-threaded — parallel jobs run in child processes instead. By default, `execute` retains the last 50 KiB of command output, and a scratch arena holding one reply and its tool results is reset after every round trip.

## Background `/undo` snapshots [#background-undo-snapshots]

`/undo` needs to know the state of files before and after each turn. A child process takes those snapshots using a private Git index seeded from yours, so on a 10,000-file repository the first snapshot takes about 65 ms and subsequent ones take 12 to 20 ms.

Snapshots run in parallel with the prompt and the model request:

- A turn's first tool call waits for the pre-turn snapshot (which must start after the prompt).
- A `!command` waits for the snapshot after the last turn.
- Either waits at most 10 seconds; past that limit, `/undo` simply skips that turn.

By the time a model finishes replying, usually only a few milliseconds remain until the filesystem clock tick advances — which is what distinguishes saved pre-turn files from what the tool writes.

## Signal-safe cancellation and crash recovery [#signal-safe-cancellation-and-crash-recovery]

Because the standard library retries reads interrupted by a signal, pressing `Esc` or `Ctrl-C` during a turn shuts down the live socket and kills the running command's process group directly from the signal handler.

History is then repaired so the next prompt stays valid: partial replies are marked interrupted, and calls that never ran still receive results. If Sairen itself crashes, it restores the terminal state before printing the panic message or writing a core dump.