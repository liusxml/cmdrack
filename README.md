# CmdRack

[![Platform: macOS 26+ (Apple Silicon)](https://img.shields.io/badge/platform-macOS%2026%2B%20%28arm64%29-000000?logo=apple)](project.yml)
[![Swift: 6.4 (Strict Concurrency & Memory Safety)](https://img.shields.io/badge/Swift-6.4%20Strict%20%2B%20SE--0458-F05138?logo=swift)](Packages/CmdRackKit/Package.swift)
[![CI](https://github.com/liusxml/cmdrack/actions/workflows/ci.yml/badge.svg)](.github/workflows/ci.yml)

**CmdRack** is a native Apple Silicon (`arm64`) `macOS 26+` SwiftUI/AppKit developer environment manager that unifies **Homebrew 7.x** (CLI tools & GUI apps) and **`vfox` 1.1.x** (language SDKs) behind one low-latency desktop app, a floating Quick Launcher, and an embedded read-only `cmdrack` CLI & stdio **Model Context Protocol (MCP)** server.

Instead of inventing proprietary config files, CmdRack edits native Homebrew (`brew.env`), `vfox` (`vfox config` / `.vfox.toml`), and isolated Zsh (`~/.config/cmdrack/shell.zsh`) configuration so GUI actions and newly opened terminals always read the exact same state.

---

## Key Capabilities

- **6-Stage Idempotent Onboarding**: Probes official source connectivity, optional unified proxy setup, Xcode Command Line Tools, Developer ID + `spctl`-verified official Homebrew `.pkg` handoff to `Installer.app`, `vfox` bootstrap, and Zsh startup-chain order (`brew shellenv` before `vfox activate zsh`).
- **Low-Latency Local Catalog & Runtime Guardrail**: Streaming gzip ingestion of Homebrew `cask.json` + `formula.json` into a local SQLite WAL/FTS5 cache (P95 search `< 10 ms`), with exact top-level Formula-to-`vfox` ownership routing (`node`, `python`, `openjdk`, `go`, `rust`, `bun`, `maven`, `gradle`, `ruby`, `php`, `zig`, `elixir`, `dotnet`) that never intercepts derived tools (`node_exporter`, `rust-analyzer`, `gojq`) or indirect dependencies.
- **Native `vfox` 1.1.x SDK Control**: Cached plugin catalog, explicit two-stage plugin addition (no automatic Lua execution before install), `12 h` Single-Flight remote version caching (`vfox plugin run --json --timeout 25s`), global (`vfox use -g`) & project (`.vfox.toml` via `vfox use -p`) switching, and one-click new Terminal verification.
- **Floating Quick Launcher & Safe Zsh Management**: Borderless macOS 26 Liquid Glass `NSPanel` (`⌥ + Space` via `KeyboardShortcuts`, `< 5 ms` in-memory search over installed `.app` bundles + `launch_aliases`), automatic short-alias generation/cleanup for standard `.app` Casks, and non-destructive Zsh editing confined to a 4-line fenced block.
- **Dual-Track AI Integration**:
  - **Coding Agents (Cursor, Claude Code, Codex CLI)**: Export a concise ~30-line `SKILL.md` backed by `cmdrack --json` with zero persistent MCP token overhead.
  - **Desktop AI Clients (Claude Desktop & MCP Hosts)**: Built-in 4-tool / 0-resource stdio MCP server (`<= 3,600 B` schema, `<= 8 KB` JSON responses) that creates single-use `cmdrack://review-plan/<uuid>` deep links re-verified live inside `CmdRack.app` (`--dry-run` + guardrails for Homebrew; directory/target validation and action summary for `vfox`).
- **Tri-Lingual Native UX**: Full `en`, `zh-Hans`, and `zh-Hant` localization across modular String Catalogs (794 App keys across `Localizable`, `CoreViews`, and `AuxViews` + 45 `RackCore` keys = 839 total), macOS 26/27 Liquid Glass on navigation/control chrome only, Touch on Mac (`>= 36×36 pt` native `Button` hit targets, no hover-only critical actions), visible `MenuBarExtra`, and active-task quit guard.

---

## Architecture (4 Layers / 3 Build Artifacts)

CmdRack enforces strict one-way dependencies with Swift 6 strict concurrency, `InternalImportsByDefault`, `MemberImportVisibility`, `.strictMemorySafety()` (SE-0458), and `.treatAllWarnings(as: .error)`:

```mermaid
flowchart TD
    L4["L4: CmdRack.app — SwiftUI/AppKit, QuickLauncher NSPanel, SwiftTerm PTY"]
    L3["L3: cmdrack CLI & stdio MCP Server — Contents/Helpers/cmdrack, Read-Only SQLite, 4 Tools"]
    L2["L2: RackCore — Headless SwiftPM, SQLite WAL/FTS5, EngineCoordinator, RackEventBus"]
    L1["L1: UnsafeDarwinBridge — Sole SE-0458 unsafe Boundary"]

    L4 --> L2
    L3 --> L2
    L2 --> L1
```

| Layer | Location | Dependencies & Boundary |
| :--- | :--- | :--- |
| **L1 — System Interop** | [`UnsafeDarwinBridge.swift`](Packages/CmdRackKit/Sources/RackCore/SysInterop/UnsafeDarwinBridge.swift) | Sole file permitted to contain SE-0458 `unsafe` code; exposes only pure `Sendable` Swift stdlib types (never exposes C types like `mode_t` publicly). |
| **L2 — Headless Core** | [`Packages/CmdRackKit/Sources/RackCore`](Packages/CmdRackKit/Sources/RackCore) | Zero `SwiftUI`/`AppKit` imports; depends only on `swift-subprocess` (`1.0.3`, `32 MB` output cap) and `GRDB.swift` (`7.12.1`). Hosts `DatabaseManager` (`state.db` + zero-`unlink` `catalog.db`), `EngineCoordinator`, `RackEventBus`, ephemeral `HTTPFetching` (`5s`/`30s`/`300s` tiers), and all domain services. |
| **L3 — Embedded CLI & MCP** | [`Packages/CmdRackKit/Sources/cmdrack`](Packages/CmdRackKit/Sources/cmdrack) | Single binary embedded at **`CmdRack.app/Contents/Helpers/cmdrack`**; depends on `RackCore`, `swift-argument-parser` (`1.8.2`), and `modelcontextprotocol/swift-sdk` (`1.0.0-rc.1`). Opens SQLite strictly read-only. |
| **L4 — Native Desktop App** | [`App/`](App) | Generated from [`project.yml`](project.yml) via `xcodegen`; links `RackCore`, `SwiftTerm` (`1.99.6`), and `KeyboardShortcuts` (`3.1.0`). Modular tri-lingual String Catalogs: [`Localizable.xcstrings`](App/Resources/Localizable.xcstrings), [`CoreViews.xcstrings`](App/Resources/CoreViews.xcstrings), and [`AuxViews.xcstrings`](App/Resources/AuxViews.xcstrings). |

---

## Ownership & Safety Guardrails

1. **Engine Ownership**: `vfox` owns language SDKs; Homebrew owns CLI tools and GUI apps. `RuntimeGuardrail` uses exact base-token matching with a collapsible override escape hatch.
2. **Non-Destructive Shell & Config Writes**:
   - Target `$ZDOTDIR/.zshrc` (default `~/.zshrc`) is never modified outside its 4-line `# >>> cmdrack initialize >>>` fenced block, with `lstat` symlink detection and timestamped backups under `~/Library/Application Support/CmdRack/backups/`.
   - Managed environment variables (`PATH`, `HOME`, and `SHELL` overwrites forbidden), aliases, and conflict-safe Zsh quick-launch functions live in fixed `$HOME/.config/cmdrack/shell.zsh` and must pass `/bin/zsh -n` before replacing disk state.
   - System `brew.env` files (`/etc/homebrew/brew.env`, `$HOMEBREW_PREFIX/etc/homebrew/brew.env`) are checked read-only for override warnings and never mutated.
3. **Proxy Hygiene & `vfox` `socks5://` Guard**:
   - User `brew.env` follows Homebrew 7.x precedence (`$XDG_CONFIG_HOME/homebrew` → `$HOMEBREW_XDG_CONFIG_HOME/homebrew` → `~/.homebrew`), preserves a trailing newline, and removes/comments disabled keys (never writes `KEY=""`).
   - `ProxySyncService` explicitly blocks `socks5://` for `vfox`, tightens `$HOME/.vfox/config.yaml` to `0o600` when credentials are present, reads config via `vfox config --list`, and respects that `$VFOX_HOME` relocates `plugin/` and `cache/` while `config.yaml` remains under `$HOME/.vfox/`.
4. **PTY, Credential & Shell Safety**:
   - Zero raw PTY byte logging in `SwiftTermProcessRunner`; SwiftTerm's default OSC 52 clipboard-read denial is preserved; all logs, exports, and CLI/MCP payloads pass through `CredentialRedactor`.
   - Zero `/bin/zsh -c` / `/bin/sh -c` shell interpolation and zero `print`/`debugPrint`/`dump` in Core/CLI, enforced by [`scripts/static_guardrails.sh`](scripts/static_guardrails.sh).
5. **Zero-Trust AI Plan Handoff**:
   - `cmdrack` CLI/MCP runs with `DatabaseManager(readonly: true)`, `HOMEBREW_NO_SUDO=1`, and `HOMEBREW_NO_AUTO_UPDATE=1`.
   - Planning writes a `0o600` pure-intent JSON file under `plans/<uuid>.json` (30-minute TTL, 50-plan LRU cap, no raw shell commands or flags) and returns `cmdrack://review-plan/<uuid>`. Opening the deep link in `CmdRack.app` validates strict UUIDv4, `lstat` ownership, deletes the plan immediately to prevent replay, and re-verifies each operation before human confirmation: Homebrew plans re-run live `--dry-run` + runtime guardrail checks, while `vfox` `switch-sdk` plans validate that any specified project directory exists and show a `vfox use` summary (without a `vfox` dry-run or runtime guardrail).
6. **macOS Bundle Isolation**:
   - Per Apple's *Placing content in a bundle* specification, the embedded CLI binary resides at `CmdRack.app/Contents/Helpers/cmdrack` rather than `Contents/MacOS/cmdrack`, avoiding APFS case-insensitive collisions with `Contents/MacOS/CmdRack` and passing `codesign --verify --deep --strict`.

---

## Build, Test & Quality Gates

### Requirements

- Apple Silicon (`arm64`) Mac running **macOS 26.0+** (validated on macOS 27.2.1)
- **Xcode 27.2+** (Swift 6.4 toolchain)
- **XcodeGen** (`brew install xcodegen`)
- **Homebrew 7.x** and **`vfox` 1.1.x** (runtime engines managed by CmdRack)

### Local Verification Commands

Run all local quality gates before opening a PR (zero warnings enforced):

```bash
# 1. Strict formatting check
swift format lint --strict --recursive Packages App

# 2. Static security, stdout, and unsafe-boundary guardrails
./scripts/static_guardrails.sh

# 3. Build headless package + tests with coverage
swift build --package-path Packages/CmdRackKit --build-tests --enable-code-coverage

# 4. Run parallel Swift Testing unit & CLI/MCP integration suites (172 tests: 154 RackCoreTests + 18 CmdRackCLITests)
swift test --package-path Packages/CmdRackKit --skip-build --parallel --enable-code-coverage

# 5. Run ThreadSanitizer data-race verification
swift test --package-path Packages/CmdRackKit --sanitize=thread

# 6. Generate Xcode project and build CmdRack.app (embeds Contents/Helpers/cmdrack)
xcodegen generate
xcodebuild \
  -project CmdRack.xcodeproj \
  -scheme CmdRack \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -skipPackagePluginValidation \
  COMPILER_INDEX_STORE_ENABLE=NO \
  build
```

> [!NOTE]
> CI ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) runs `SwiftPM Test & Coverage`, `SwiftPM ThreadSanitizer`, and `Xcode App Build` in parallel on `xcode-27` ARM64 runners, converts LLVM coverage (covering both `RackCore` and the `cmdrack` executable) via [`scripts/lcov_to_sonar_generic.py`](scripts/lcov_to_sonar_generic.py), and submits it to SonarQube Cloud via secretless OIDC.

---

## CLI & MCP Server Usage

The embedded CLI binary ships inside the app bundle at:

```text
/Applications/CmdRack.app/Contents/Helpers/cmdrack
```

You can also toggle a managed PATH symlink (`/opt/homebrew/bin/cmdrack`, falling back to `~/.local/bin/cmdrack`) from the **AI · MCP** view inside `CmdRack.app`.

### Read-Only CLI Commands

```bash
# Inspect Homebrew, vfox, Xcode CLT, proxy, Zsh startup order, diagnostics, and catalog freshness
cmdrack status --json

# Search local Homebrew/vfox catalogs with runtime ownership classification
cmdrack search node --limit 10 --json

# Generate a single-use pure-intent plan and GUI review deep link
cmdrack plan --action install --target jq node --json
cmdrack plan --action switch-sdk --target nodejs --version 22.14.0 --project "$PWD" --json

# Export the low-token Coding Agent SKILL.md (writes to stdout by default)
cmdrack skill export
cmdrack skill export --output SKILL.md

# Start the stdio MCP server
cmdrack mcp-server
```

All `--json` commands return a unified response envelope (`ok`, `correlation_id`, `stale`, `catalog_ready`, `degraded`, `truncated`, `data`, `error`) guaranteed to be valid UTF-8 JSON `<= 8 KB`. CLI exit codes: `0` success, `1` runtime `RackError`, `2` argument/validation error, `3` dependency missing/degraded.

### MCP Server (`cmdrack mcp-server`)

- **Surface**: Strictly **4 Tools / 0 Resources** with compact `tools/list` schema `<= 3,600 bytes` (`< 1,000 tokens`).
- **Transport Isolation**: Physically isolates `STDOUT_FILENO` via `F_DUPFD_CLOEXEC` and redirects stray fd 1 output to `stderr` before starting `StdioTransport`.
- **Audit Trail**: Every tool invocation appends a redacted `< 4 KB` JSON line (`O_APPEND` with sidecar lock) to `~/Library/Logs/CmdRack/mcp.jsonl`.

| Tool | Annotations | Purpose |
| :--- | :--- | :--- |
| `rack_inspect_env` | `readOnly`, `idempotent` | Inspect `brew`/`vfox` versions, cached `doctor`/`vulns`, proxy mode, Zsh init order, and `sync_state` freshness. |
| `rack_search_and_classify` | `readOnly`, `idempotent` | Query local `catalog.db` (graceful degraded fallback if missing) and classify `owner: "vfox" \| "brew"`. |
| `rack_inventory` | `readOnly`, `idempotent` | Paginated inventory of installed Homebrew formulae/casks, `vfox` SDKs, and quick-launch aliases. |
| `rack_plan_action` | `non-destructive` | Classify targets via runtime guardrails, write a `0o600` pure-intent `plans/<uuid>.json`, and return `cmdrack://review-plan/<uuid>` + suggested CLI commands. |

### AI Client Integration

#### Claude Desktop (`~/Library/Application Support/Claude/claude_desktop_config.json`) & Cursor (`~/.cursor/mcp.json`)

> `CmdRack.app` supports one-click diff-previewed lossless JSON registration/unregistration for Claude Desktop (with automatic backup and clean fallback to copyable snippets if JSONC comments are detected).

```json
{
  "mcpServers": {
    "cmdrack": {
      "command": "/Applications/CmdRack.app/Contents/Helpers/cmdrack",
      "args": ["mcp-server"]
    }
  }
}
```

#### Claude Code

```bash
claude mcp add --transport stdio cmdrack -- '/Applications/CmdRack.app/Contents/Helpers/cmdrack' mcp-server
```

#### Codex CLI (`~/.codex/config.toml`)

```toml
[mcp_servers.cmdrack]
command = "/Applications/CmdRack.app/Contents/Helpers/cmdrack"
args = ["mcp-server"]
```

For terminal-equipped Coding Agents, prefer exporting `SKILL.md` (`cmdrack skill export`) over persistent MCP connections to keep context usage minimal.

---

## Release & Notarization

Official releases are archived, signed inside-out with Hardened Runtime + secure timestamps, packaged into a signed `.dmg`, notarized via Apple's Notary Service, and stapled using [`scripts/notarize_release.sh`](scripts/notarize_release.sh):

```bash
# Validate arguments, paths, and planned steps without live signing credentials
./scripts/notarize_release.sh --dry-run

# Full Developer ID signing + notarization + stapling pipeline
DEVELOPER_ID_APP="Developer ID Application: <Your Team> (<TEAM_ID>)" \
NOTARYTOOL_PROFILE="<keychain-notarytool-profile>" \
  ./scripts/notarize_release.sh
```

The release pipeline performs:
1. `xcodegen generate` and Release `xcodebuild archive`.
2. Inside-out `codesign --force --options runtime --timestamp`: signs `CmdRack.app/Contents/Helpers/cmdrack` first, any embedded frameworks/dylibs next, and finally `CmdRack.app` with [`App/CmdRack.entitlements`](App/CmdRack.entitlements).
3. Strict signature verification (`codesign --verify --strict` on `Contents/Helpers/cmdrack` and `codesign --verify --deep --strict` on `CmdRack.app`), signed `.dmg` creation (`hdiutil create`), `xcrun notarytool submit --keychain-profile "$NOTARYTOOL_PROFILE" --wait`, `xcrun stapler staple` + `xcrun stapler validate`, and Gatekeeper verification (`spctl --assess`).

---

## Repository Layout

- [`Packages/CmdRackKit/Package.swift`](Packages/CmdRackKit/Package.swift) — Headless SwiftPM manifest (`RackCore` library, `cmdrack` executable, `RackCoreTests`, `CmdRackCLITests`)
- [`project.yml`](project.yml) — XcodeGen specification for `CmdRack`, embedded `CmdRackCLI` (`Contents/Helpers/cmdrack`), and `CmdRackUITests`
- [`App/CmdRackApp.swift`](App/CmdRackApp.swift) — macOS 26+ SwiftUI/AppKit entry point, `MenuBarExtra`, active-task quit guard, and `cmdrack://` deep-link router
- [`App/Info.plist`](App/Info.plist) & [`App/CmdRack.entitlements`](App/CmdRack.entitlements) — Hand-maintained bundle metadata (`LSMinimumSystemVersion: 26.0`, `cmdrack://` URL scheme, non-sandboxed hardened runtime)
- [`App/UITests/CmdRackUITests.swift`](App/UITests/CmdRackUITests.swift) — Hermetic XCUITest regression suite covering CUJ 1–6
- [`scripts/static_guardrails.sh`](scripts/static_guardrails.sh) — Static security, stdout-hygiene, headless-core, and SE-0458 `unsafe`-boundary checks
- [`scripts/notarize_release.sh`](scripts/notarize_release.sh) — Developer ID inside-out signing, DMG packaging, notarization, stapling, and Gatekeeper assessment
- [`scripts/lcov_to_sonar_generic.py`](scripts/lcov_to_sonar_generic.py) — Zero-dependency LLVM LCOV to SonarQube Generic Test Data XML converter
- [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — 3-way parallel `xcode-27` CI + secretless OIDC SonarQube Cloud workflow
- [`.swift-format`](.swift-format) & [`sonar-project.properties`](sonar-project.properties) — Formatting and static-analysis configuration
