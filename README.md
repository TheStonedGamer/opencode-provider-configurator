# OpenCode Provider Configurator

A small WinForms GUI (PowerShell) for managing custom providers in
[OpenCode](https://github.com/sst/opencode)'s `opencode.jsonc` config file
without disturbing its comments.

## Why

`opencode.jsonc` is JSON-with-comments. Round-tripping it through
`ConvertFrom-Json` / `ConvertTo-Json` strips every comment in the file. This
tool instead does a targeted text splice: it locates the object boundaries
it needs with a small JSONC-aware scanner (strings and `//` / `/* */`
comments are skipped correctly) and only inserts/removes the exact text for
the entries you're changing.

## Features

- List, add, and remove custom providers.
- Fetch a provider's live model list (`GET {baseURL}/models`, OpenAI-compatible)
  and add selected models to its `"models"` entry with one click — either
  while creating a new provider or for a provider already in the config.
- Every write is validated (comments/trailing-commas stripped, then parsed
  as JSON) before it touches disk.
- The previous file is always backed up (`<file>.bak.<timestamp>`) before
  any write.

## Usage

```powershell
powershell -File opencode-provider-manager.ps1
```

The tool defaults to `%USERPROFILE%\.config\opencode\opencode.jsonc` and
falls back to a file picker (`Browse...`) if that path doesn't exist.

Requires Windows PowerShell 5.1+ (WinForms).
