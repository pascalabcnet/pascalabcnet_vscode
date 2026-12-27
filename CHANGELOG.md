# Change Log

All notable changes to the PascalABC.NET extension are documented in this file.

## Unreleased

### Added

- AI full-line completion: an opt-in local model (llama.cpp + PascalABC.NET-tuned model) suggests the continuation of the current line or block as inline ghost text, accepted with `Tab`; inference stays on the machine. The feature is shipped as an LSP server plugin (`FullLineCompletionLspPlugin.dll` with its tree-sitter native runtime) bundled into the VSIX and deployed to `%LOCALAPPDATA%\PascalABC.NET\LspPlugins\FullLineCompletion`, loaded by the language server through `--plugins-dir`; the plugin starts and stops llama-server itself.
- Full-line completion lifecycle commands (**enable/disable**, **install components**, **update components**, **remove components**, **status and diagnostics**) and settings `pascalabc.fullLineCompletion.enabled` (default `false`) and `pascalabc.fullLineCompletion.device` (default `auto`); the setting is the single source of truth for both the checkbox and the commands.
- Component installer (bundled `FullLineCompletionSetup`) downloads llama.cpp (discrete GPU, integrated GPU or CPU build) and the pinned model into `%LOCALAPPDATA%\PascalABC.NET\llama.cpp` with a progress bar and a modal confirmation; a startup toast offers installation with **Install / Later / Do not ask again**, and the extension offers to update the model when a new recommended revision is published.
- Inline suggestions are registered only when the feature is enabled and the plugin is installed; the suggestion range returned by the server is honored (with an empty-range fallback at the cursor), README instructions cover the feature, and built-in Copilot inline and next-edit defaults are disabled for `pascalabc` so they do not compete with the plugin.
- The plugin is deployed before the language server starts and re-deployed when the extension updates (verified against `.bundle-manifest.json`); while components are being downloaded the language server starts without the plugin so IntelliSense stays available; the plugin build ref is pinned in `scripts/fullline-plugin.ref` (v0.0.2), and the VSIX build clones the plugin repository automatically when no local checkout is supplied.
- Removing the components stops the language server and llama-server first, then deletes the runtime, the model and only our `LspPlugins/FullLineCompletion` folder; the `vscode:uninstall` hook removes them when the extension is uninstalled.
- Localized the extension interface through `vscode.l10n` and manifest nls files: English strings are the default and Russian is bundled; the UI language follows the VS Code display language.
- Added the `pascalabc.language` setting (`auto`/`ru`/`en`, default `auto`) for the language of compiler diagnostics and IntelliSense, independent of the VS Code display language; `auto` follows the system locale (Russian for CIS locales, English otherwise).
- Compiler requests now carry the selected language; the language server receives it through `--documentation-language`.

## 0.6.1

- Updated the bundled PascalABC.NET backend to 4.2.0.3983.
- New PascalABC.NET files use two-space indentation by default.

## 0.6.0 — Unified Backend, Navigation and NuGet — 2026-11-04

### Changed

- Output distinguishes source compilation from PCU reading using actual compiler events for both targets, including unsaved module snapshots.
- Enabled controller progress events for both compiler targets, with a delayed 600 ms status indicator and cleanup on success, errors and controller shutdown.
- Both compiler targets now receive current snapshots of open Pascal files, including unsaved neighbouring module edits; the main program's existing save workflow is retained.
- Removed external source/runtime overrides: builds use only the pinned PascalABC.NET submodule, and both compiler targets and LSP run only from the extension bundle.
- Replaced the unused Tooling/transitive compiler chain with one direct PascalABC.NET submodule shared by both targets.
- Framework compiler, standard units and controller/worker build from the same pinned PascalABC.NET checkout as .NET 10; neither target uses Tooling.
- Added NuGet package search, version selection, editable `$package` directives, explicit language-server restore, progress, cancellation and a restore-required status item.
- Enabled navigation from the unified language server, including read-only Pascal metadata documents for CLR symbols. Source definition and implementation use the standard VS Code commands.
- Routine navigation now selects the routine name instead of the declaration keyword, so implementation navigation can be repeated from an opened declaration.
- CLR metadata tabs show declaring-type names such as `System.Object.pas`, retaining the full server hash in the virtual URI.
- VSIX packaging imports the unified .NET 10 kit built from the pinned submodule, including LSP and standard PCUs, and verifies the exact runtime file set and SHA-256 hashes.
- Replaced the controller-to-worker NetMQ transport with JSON Lines over redirected standard input/output.
- Removed the bundled NetMQ, AsyncIO, and NaCl transport dependencies.
- Updated the packaged compiler worker name to `PABCCompilerWorker`.

### Documentation

- Documented macOS support for the .NET 10 compiler, IntelliSense, and integrated terminal execution.
- Updated the source build instructions for the direct PascalABC.NET submodule. Windows and ALT Linux workflows were checked; on Linux, desktop shortcuts may intercept Ctrl+F12, so Go to Implementations remains available through the Command Palette.

## 0.5.0 — Multitarget Branding and Transparency

### Changed

- Renamed the Marketplace identity to **Multitarget PascalABC.NET**.
- Updated the extension branding and logo.
- Clarified the Marketplace description and attribution to the PascalABC.NET Team.
- Documented the bundled compiler, language server, controller, worker, local IPC, process execution, compiler targets, and source build procedure.
- Improved PascalABC.NET highlighting in light and dark editor themes.
- Removed unnecessary `ExecutionPolicy Bypass` flags from the Windows build commands.
- Compilation artifacts are stored in the extension's shared output directory instead of beside Pascal source files; programs still use the source directory as their working directory.

### Added

- A command for opening the compilation output directory from VS Code.

## 0.4.0 — IntelliSense Documentation

### Added

- Parameter metadata and documentation in LSP signature help.
- Pascal source documentation in semantic completion items.
- Linux support for the .NET 10 compiler, IntelliSense, and integrated terminal execution.

### Changed

- The language server now uses Russian documentation for PascalABC.NET standard routines.
- The language server is now a portable framework-dependent .NET 10 process shared by Windows and Linux.
- Linux automatically uses the .NET 10 compiler target; .NET Framework remains Windows-only.
- Updated the pinned PascalABC.NET tooling backend and compiler sources.

### Fixed

- IntelliSense startup on Linux when loading .NET assembly documentation.
- Signature help for modern extension methods such as `AsSpan`.
- IntelliSense resolution for .NET 10 system types, including generic types such as `PriorityQueue`.
- Removed the redundant generic error popup when compiler diagnostics already identify the problem.

## 0.3.0 — Semantic IntelliSense

### Added

- Semantic completion after `.`, hover information, and signature help through the PascalABC.NET language server.
- A self-contained Windows x64 language server bundled with the extension.
- Reproducible scripts for publishing the pinned tooling backend and packaging it in the VSIX.

### Changed

- PascalABC.NET tooling is now pinned as a Git submodule and owns the nested PascalABC.NET compiler source submodule.
- The extension communicates with IntelliSense through the standard Language Server Protocol over stdio.
- Member completion lists show properties and fields before methods.
- Language snippets are context-aware and are not offered after member-access dots.

### Removed

- The temporary hard-coded TypeScript completion list; all IntelliSense completion now comes from the semantic language server.

### Fixed

- Language server initialization with current VS Code releases by using an LSP client protocol version compatible with the pinned tooling backend.
- Signature help for global standard routines such as `Print` by bundling the compatible PascalABC.NET standard library with the language server.
- Static .NET 10 type completion such as `DateTime.`; completion no longer fails with LSP error `-32000`.
- Completion for modern .NET 10 array extension methods such as `AsSpan`.

## 0.2.0 — Dual Compiler Targets

### Added

- Selectable .NET Framework 4.7.2 and .NET 10 compiler targets.
- Independent compiler assemblies, standard PCU modules, and language resources for each target.
- Status bar compiler selector with the current target highlighted.
- .NET 10 program execution through `dotnet` in the integrated terminal.
- Multi-targeted C# implementations of `PABCCompilerController` and `ZMQServerPas`.

### Changed

- Updated the bundled PascalABC.NET compiler sources through the pinned Git submodule.
- Improved compiler runtime validation and reproducible runtime packaging.
- Improved compiler error visibility in the PascalABC.NET output channel.

### Fixed

- Compilation and execution of files with spaces and non-ASCII characters in their paths.
- Compilation of existing local files opened through non-`file` editor URI schemes.
- Compiler target selection now initially highlights the active target.
- Runtime processes are detected correctly for both native executables and `dotnet` hosts.

## 0.1.0 — Preview

Initial public preview.

> The bundled Windows compiler runtime is built from the PascalABC.NET sources pinned as a Git submodule. Standard PCU modules are rebuilt with the same compiler build.

### Added

- PascalABC.NET syntax highlighting, language configuration, and snippets.
- Completion for commonly used standard functions and collection types.
- Compilation of the current PascalABC.NET file with editor diagnostics.
- Compile and Run command with console input in the integrated terminal.
- Commands for creating, opening, and saving PascalABC.NET files.
- Commands for showing compiler output and restarting the compiler process.
- Reproducible scripts for preparing the compiler runtime and building the VSIX package.
