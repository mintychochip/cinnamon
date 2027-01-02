# Speed and memory benchmarks (/measured)

<a id="measured" className="command-anchor" />

Because each Sairen session is an independent process with no shared background server, the kernel shares the executable's pages automatically across sessions.

On this machine, built with `--release=small`, after a live Groq turn that used a tool:

| Metric | sairen | pi | jcode (published) |
| --- | ---: | ---: | ---: |
| Binary | 4,015,392 B static | 165 MB package | — |
| `--help` startup, median | 0.2 ms | 361 ms | — |
| 1 session, PSS | 1.04 MiB | 113 MiB idle | 56.09 MiB |
| Each additional session | 0.48 MiB | — | 0.67 MiB |

Five concurrent Sairen sessions totaled **2.94 MiB PSS**.

<Callout type="info">
This comparison is not like-for-like. jcode's numbers come from its December 2026 five-turn scripted benchmark, and both jcode and pi do far more than Sairen does yet. Sairen's binary size and startup time were remeasured on December 30, 2026; the memory figures come from an earlier, smaller build.
</Callout>

## A/B harness evaluation [#ab-harness-evaluation]

`bench/ab_test.py` compares harness changes across fixed tasks. Correctness acts as a gate; how large, focused, and reviewable each change was is reported alongside it and cannot move the gate. The runner can also compare two builds and export correct pairs for blind review. See [code quality](https://github.com/mintychochip/sairen/blob/main/bench/README.md#code-quality).