# blink-cmp-spell-german.nvim
Nuspell based spell source for `blink cmp` made to be usable, which native nvim implementation (at least at the time of creating this) isn't.

So, this is the solution that I came up with.
It uses like native cpp Nuspell lib, and then FFI calls it from lua.

So, it can technically do any language, but German is the primary use case, because its unbearably slow with the blink-cmp-spell implementation. 

## Installation

### With lazy.nvim
```lua
-- under plugins/blink.lua

local config = {
    sources = {
        providers = {
            german = {
                name = "german",
                module = "blink-cmp-nuspell",
                async = true,
                min_keyword_length = 2,
                opts = {
                    dictionary = "de_DE", -- This is the language parameter
                    max_completions = 8,
                    max_suggestions = 8,
                    personal_dictionary = "auto", -- Neovim's &spellfile / user .add
                    max_keyword_bytes = 96, -- to avoid parsing too much
                    cache_size = 256, -- to not blow up memory
                },
            },
            -- you can optionally do more stuff like this here:
            english = {
                name = "english",
                module = "blink-cmp-nuspell",
                async = true, -- other parameters optionally as well
                opts = {
                    dictionary = "en_US"
                }
            }
        },
    },
}

return {
    "saghen/blink.cmp",
    version = "*",
    dependencies = {
        "saghen/blink.lib",
        {
            "VectorZeroAI/blink-cmp-spell-german.nvim",
            build = "make",
        },
    },
    opts = config,
    opts_extend = { "sources.default", "sources.providers" },
}
```
### For other plugin managers

I don't use those so I don't know, but you may contribute that.

## Features

1. Supports basically any dictionary through Nuspell.
2. Supports the neovim's .spl.add files.
3. Supports the compound words and continues suggesting through compound words (tested for German)

### Anti features

Is only a blink source and not a complete spelling re-implementation. Thus follows everything besides blink completion still relies on nvim native spelling..

## Requirements

- Neovim 0.12+ (for the current Blink release), with LuaJIT and libuv.
- C++17 compiler and Make.
- Nuspell development headers and library.
- ICU development headers and libraries.
- A Hunspell-compatible German dictionary (`de_DE.aff` and `de_DE.dic`).

### Arch Linux

```sh
sudo pacman -S --needed base-devel pkgconf nuspell hunspell-de
```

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


## Benchmark against blink-cmp-spell
```sh
PLUGIN_ROOT="$PWD" nvim --headless -u NONE -l scripts/benchmark.lua
```

Optional other variables:
```sh
BENCHMARK_WORD=Strasse \
BENCHMARK_REPETITIONS=100 \
VIM_SPELLLANG=de \
PLUGIN_ROOT="$PWD" \
nvim --headless -u NONE -l scripts/benchmark.lua
```

### Results

**Mine is way way faster.**
Other then that you can always run stuff yourself and test and stuff.

## AI USAGE

I did AI generate the whole thing, but I also use it myself, thus I know that it works. Feel free to open any issues on any actual bugs, I will fix them. Plus its really simple thing, and I wrote this text myself.
