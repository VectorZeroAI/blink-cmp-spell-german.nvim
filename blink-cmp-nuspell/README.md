# blink-cmp-nuspell

A small asynchronous [blink.cmp](https://github.com/Saghen/blink.cmp) source using the native [Nuspell](https://github.com/nuspell/nuspell) C++ library and Hunspell-compatible dictionaries. German `de_DE` is the default.

It returns three kinds of completion items:

1. **Spelling corrections** from `Nuspell::Dictionary::suggest()` when the current token is misspelled.
2. **Dictionary prefix completions** from lexical entries in the selected Hunspell `.dic` file.
3. **Personal prefix completions** and spelling overrides from Neovim/Vim's editable text `*.add` spellfiles.

It does not provide grammar checking, sentence completion, snippets, definitions, or any unrelated completion types.

## Neovim personal spellfiles (`.add`)

The source reads Neovim/Vim's editable text spellfile (`*.add`), not its generated binary `*.add.spl` file. Neovim compiles the text list into a versioned binary spell file; `.spl` is not a generic gzip word list. Reading the source `.add` avoids reverse-engineering the compiled format and adds no work to individual completion requests.

With the default `personal_dictionary = 'auto'`, the source:

1. Reads the current buffer's comma-separated `&spellfile` paths when set.
2. Otherwise derives Neovim's default user spellfile under `stdpath('data')/site/spell/`, using the first `&spelllang` language and `&encoding`. When `spelllang` is empty, it falls back to the configured Nuspell dictionary's language stem.
3. Watches the containing directories and reloads the personal word index when a `.add` file changes. The worker keeps the parsed data in memory; no `.add` file is opened on each keystroke.

This means words added with Neovim's `zg` or `:spellgood` are picked up automatically. `zw`/`:spellwrong` entries marked with `/!` override a normal dictionary match and are not offered as completions. `/=` keep-case entries are matched case-sensitively; `/?` rare words remain accepted. `/encoding=` is decoded with ICU. The current implementation does not filter numeric `/regions` flags by the active `spelllang` region; ordinary `zg` additions are unscoped and work as expected.

Two commands are installed:

- `:NuspellAddWord [word]` adds the argument, or the word under the cursor, to Neovim's persistent personal spellfile and reloads the worker. If Neovim cannot run `:spellgood` (for example, because `spelllang` is empty), it falls back to appending to the first configured `.add` text file.
- `:NuspellReloadPersonal` forces a reload after manually editing a personal file.

You can disable this integration with `personal_dictionary = false`, or set one or more explicit text files. Do not point it at a compiled `.spl` file.

## Design

- Nuspell and the dictionary are loaded once in a persistent native worker process.
- Neovim communicates with the worker over a persistent libuv pipe. No process is spawned per keystroke.
- Dictionary loading, `spell()`, and `suggest()` happen outside Neovim's UI thread.
- `suggest()` is **not called for correctly spelled words**.
- Prefix lookup uses an in-memory ICU Unicode-normalized and case-folded sorted index, with binary search: `O(log N + K)` for a prefix with `K` returned entries.
- The worker maintains a bounded LRU result cache; the Lua source has a small bounded FIFO response cache.
- Neovim personal `.add` files are parsed once at startup and reloaded after filesystem changes or explicit reload requests. File I/O and indexing stay in the worker.
- Results are sent asynchronously using Blink's source callback API. Cancelled requests are not delivered to Blink.
- The source does not depend on `'set spell'` or `vim.fn.spellsuggest()`.

This prioritizes editor responsiveness. It does not claim that raw Nuspell correction latency is always lower than Neovim's built-in spell engine; run the included benchmark on your machine.

## Dictionary completion coverage

The prefix index includes the lexical words explicitly listed in the `.dic` file. It handles the file's declared `SET` encoding, UTF-8 BOM, CRLF, escaped slashes, flag suffixes, and tab-separated morphology fields.

The index does **not** expand every Hunspell affix rule into every possible inflected form or compound. Nuspell itself still uses those rules to validate words and produce spelling corrections. To get inflected forms in prefix completions, provide a separately generated full-form word list in a future extension; do not assume the `.dic` headword index is a complete enumeration of German morphology.

Prefix candidates are deterministic and alphabetical after Unicode case folding. Nuspell's spelling corrections retain Nuspell's own suggestion order. The standard Hunspell `.dic` format does not provide reliable word-frequency ranking, so this source does not invent one.

## Requirements

- Neovim 0.12+ (for the current Blink release), with LuaJIT and libuv.
- `blink.cmp` v1.x installed. The configuration example pins `version = '1.*'`; Blink v2 has breaking changes to account for separately.
- C++17 compiler and Make.
- Nuspell development headers and library.
- ICU development headers and libraries.
- A Hunspell-compatible German dictionary (`de_DE.aff` and `de_DE.dic`).

### Arch Linux

```sh
sudo pacman -S --needed base-devel pkgconf nuspell hunspell-de
```

`nuspell` supplies the library, headers, and `pkg-config` metadata. `hunspell-de` supplies German dictionaries.

## Build

From the plugin checkout:

```sh
make
```

This produces `build/blink-cmp-nuspell`.

If Nuspell is installed in a non-standard location, override the build variables:

```sh
make NUSPELL_CFLAGS='-I/opt/nuspell/include' \
     NUSPELL_LIBS='-L/opt/nuspell/lib -lnuspell' \
     ICU_LIBS='-licuuc -licudata'
```

The worker links dynamically against Nuspell and ICU. Ensure the dynamic loader can find those libraries when Neovim starts.

## lazy.nvim configuration

Add the plugin as a dependency of Blink and build it with `make`:

```lua
{
    'saghen/blink.cmp',
    version = '1.*', -- This source targets Blink's stable v1 custom-source API.
    dependencies = {
        {
            'YOUR_GITHUB_USER/blink-cmp-nuspell',
            build = 'make',
        },
    },
    opts = {
        sources = {
            default = { 'lsp', 'path', 'snippets', 'buffer', 'nuspell' },
            providers = {
                nuspell = {
                    name = 'Nuspell',
                    module = 'blink-cmp-nuspell',
                    async = true,
                    min_keyword_length = 2,
                    opts = {
                        dictionary = 'de_DE',
                        max_completions = 24,
                        max_suggestions = 8,
                        personal_dictionary = 'auto', -- Neovim's &spellfile / user .add
                        min_keyword_length = 2,
                        max_keyword_bytes = 96,
                        cache_size = 256,
                    },
                },
            },
        },
    },
}
```

Replace `YOUR_GITHUB_USER` with the repository location. If the repository is installed locally, use your local plugin path instead.

### Options

| Option | Default | Description |
|---|---:|---|
| `dictionary` | `de_DE` | Dictionary stem, e.g. `de_DE` or `de_DE_frami`. May also be a path to an `.aff` file or its stem. |
| `dictionary_aff` | `nil` | Explicit path to a `.aff` file. |
| `dictionary_dirs` | `{}` | Additional dictionary search directories. Nuspell's platform defaults are also searched. |
| `personal_dictionary` | `'auto'` | Auto-discover Neovim `&spellfile` / default `.add`, `false` to disable, or a path/list of UTF-8 or `/encoding=` text word lists. |
| `helper` | plugin `build/` path | Explicit path to the worker executable. `BLINK_CMP_NUSPELL_HELPER` is also supported. |
| `max_completions` | `24` | Maximum prefix-completion results (0–200). |
| `max_suggestions` | `8` | Maximum Nuspell spelling corrections (0–50). |
| `min_keyword_length` | `2` | Minimum Unicode character count before querying. |
| `max_keyword_bytes` | `96` | Maximum UTF-8 bytes accepted for one token. |
| `cache_size` | `256` | Lua and worker cache capacity. Set to `0` to disable both caches. |
| `startup_timeout_ms` | `30000` | Maximum time allowed for Nuspell and the dictionary index to load (1000–300000 ms). |
| `enable_in_context` | always true | Optional predicate receiving Blink's context. |

Example with a custom dictionary directory:

```lua
opts = {
    dictionary = 'de_DE',
    dictionary_dirs = { vim.fn.expand('~/dicts/hunspell') },
}
```

Example with FRAMI:

```lua
opts = { dictionary = 'de_DE_frami' }
```

Or select a dictionary file directly:

```lua
opts = { dictionary_aff = '/path/to/de_DE.aff' }
```

## Behaviour

- Correctly spelled words do not receive typo suggestions, but can still receive dictionary and personal prefix completions.
- Misspelled words receive Nuspell corrections first, followed by matching personal words and dictionary headwords.
- A good personal word is accepted even if it is absent from the Hunspell dictionary. A bad personal word overrides a normal dictionary match.
- All returned items use the original token as `filterText`. The worker has already performed Unicode-aware prefix matching, so Blink's later fuzzy filter does not reject matches such as `Strass` → `Straße`.
- Prefix matching is Unicode NFC-normalized and case-folded with ICU. German `ß` and `ss` therefore compare case-insensitively for lookup. The displayed completion retains the dictionary's original spelling.
- The source is independent of Neovim's `'spell'` option and `vim.fn.spellsuggest()`.
- The worker starts once per source instance and loads both Nuspell and the word index before signalling readiness.
- On `VimLeavePre`, the source closes its pipes and terminates the worker.

## Tests

The repository includes tests that do not require Nuspell itself:

```sh
make test
```

They compile the Unicode `.dic` index and a mock Nuspell worker, then test the worker protocol, correction/prefix ordering, that valid words skip `suggest()`, Unicode case folding, declared dictionary encodings, escaped/leading slashes, morphology-field parsing, and empty-dictionary rejection. When a Lua runtime is installed, they also exercise the Lua source's worker protocol, cancellation, caching, and completion-item mapping with a stubbed libuv worker.

To build the real Nuspell worker:

```sh
make
```

The real Nuspell integration must be tested against the Nuspell version and German dictionary installed on the target machine. This build environment does not bundle Nuspell headers or a German dictionary, so a real Nuspell link/run test cannot be performed here.

## Benchmark against Neovim's spell engine

Run this from a Neovim environment where Blink is installed and the German Vim spell file is available:

```sh
PLUGIN_ROOT="$PWD" nvim --headless -u NONE -l scripts/benchmark.lua
```

Optional environment variables:

```sh
BENCHMARK_WORD=Strasse \
BENCHMARK_REPETITIONS=100 \
VIM_SPELLLANG=de \
PLUGIN_ROOT="$PWD" \
nvim --headless -u NONE -l scripts/benchmark.lua
```

The benchmark disables both plugin caches, warms both paths, and measures the full Nuspell worker round trip (IPC + callback) against `vim.fn.spellsuggest()`. It reports median, p95, minimum, mean, and maximum. It excludes worker startup from the steady-state samples. Make sure Neovim has the selected Vim spell dictionary installed; an empty result from an uninstalled dictionary makes the comparison meaningless.

## Troubleshooting

- **Worker not found:** run `make` in the plugin directory, or set `helper` / `BLINK_CMP_NUSPELL_HELPER` to the executable path.
- **Dictionary not found:** install the German Hunspell dictionary, run `nuspell -D`, or set `dictionary_aff` / `dictionary_dirs`.
- **No prefix completions:** check that the `.dic` file exists beside the `.aff` file and contains entries with the selected prefix.
- **No personal words:** check `:set spellfile? spelllang? encoding?`, make sure the source `.add` file exists, then run `:NuspellReloadPersonal`. The compiled `.add.spl` is not read directly.
- **No spelling corrections:** test the same typo with `nuspell -d de_DE`; valid words intentionally do not receive corrections.
- **Slow first completion:** the worker loads the dictionary and builds its prefix index once at startup. Subsequent requests reuse both.

## Licensing

For code license see LICENSE file.
Nuspell is a separate LGPL-3.0-or-later dependency and is neither bundled nor modified here. German dictionary files have their own licensing terms; review those before redistributing them.
