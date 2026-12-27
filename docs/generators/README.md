# Generated docs

## `PPKG-Manual.pdf`

Every command ppkg has, on both surfaces — what it is for, how it fits the
manifest/lock/vendor model, its arguments and options, and worked examples with
real transcripts.

**Nothing in it is written from memory.** The two files here are a pair:

| File | Does |
|---|---|
| `probe_ppkg.py` | runs the real binary — `ppkg list`, then `ppkg help <command>` for every command it names — parses each screen, runs a set of examples in a throwaway fixture, writes `ppkg_data.json` |
| `build_ppkg.py` | renders that JSON to LaTeX and runs `lualatex` three times |

So every description, argument, option and note in the reference is text the
binary printed, and every transcript is a command that actually ran, with the
exit status it returned. Rename a flag and the manual changes; drop one and it
disappears from the manual, rather than leaving a stale claim in it.

```bash
cd modules/hkm-ppkg
zig build                       # the probe reads zig-out/bin/ppkg
cd docs/generators
python3 probe_ppkg.py           # → ppkg_data.json
python3 build_ppkg.py           # → PPKG_MANUAL.pdf
cp PPKG_MANUAL.pdf ../PPKG-Manual.pdf
```

Requires `lualatex` with `listings`, `tcolorbox`, `tocloft`, `longtable`,
`array`, `needspace`, `fontspec`, plus DejaVu Sans and DejaVu Sans Mono.

### Three traps this generator already walks around

- **`$PWD`, not `getcwd()`.** ppkg resolves "this project" from the `PWD`
  environment variable. `subprocess.run(cwd=…)` changes the working directory
  without changing `PWD`, so the probe sets `PWD` itself. Without that, every
  example silently probes the directory the script was launched from.
- **Packagist is switched off in the fixture.** The examples must not depend on
  what packagist served the day the manual was built, so the fixture's copy of
  `composer.json` gets `{"packagist.org": false}` and only its two `path`
  repositories can answer. A bare `update` otherwise reaches the network and
  hangs.
- **A missing font is silent.** `fontspec` substitutes and carries on, so the
  PDF still appears with every listing set in a proportional face. `build_ppkg.py`
  treats `fontspec Error` in the log as fatal for that reason — checking that a
  PDF was produced is not enough.

### Adding an example

Add a `record(...)` call in `collect_examples()` — a title, the argument list, the
fixture directory, and one sentence of why it is worth showing. It must run
offline; anything that reaches the network cannot be recorded reproducibly and
belongs in the reference as a usage line instead.
