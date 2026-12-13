# CmdRack Layered AppIcon Source Plates (macOS 26/27 Icon Composer)

This directory contains the `1024×1024` Display P3, unmasked source layers prepared for Apple **Icon Composer** (bundled with Xcode 26/27) to generate a native Liquid Glass `AppIcon.icon` bundle supporting **Default**, **Dark**, **Clear**, and **Tinted** macOS Dock / Finder / Spotlight appearances.

> [!NOTE]
> `App/Resources/AppIconLayers` is excluded from `CmdRack.app` bundle resources in `project.yml`. The existing `App/Resources/Assets.xcassets/AppIcon.appiconset` remains active until `AppIcon.icon` is exported and enabled.

## Layer Stack (Bottom → Top)

1. **`01-background-plate.png`** — Full-bleed `1024×1024` royal-blue to deep-navy vertical gradient with **no squircle mask and no drop shadow** (macOS Icon Composer applies the exact continuous squircle mask and specular rim automatically).
2. **`02-glass-rack.png`** — Transparent `1024×1024` canvas containing the centered translucent rack chassis, top terminal bay, and dual engine trays. Recommended for **Glass** / translucent depth treatment in Icon Composer.
3. **`03-foreground-symbols.png`** — Transparent `1024×1024` canvas containing the pure-white `>_` terminal chevron/underscore, Homebrew amber status indicators, and vfox cyan status indicators. Recommended as the top specular foreground layer.

## Importing into Icon Composer

1. Open **Xcode → Open Developer Tool → Icon Composer** and create a new macOS icon document.
2. Import the three PNG files in order (`01-background-plate.png` as Background, `02-glass-rack.png` as middle Glass layer, `03-foreground-symbols.png` as top Foreground layer).
3. Preview and fine-tune across all four system appearance modes: **Default**, **Dark**, **Clear**, and **Tinted**, as well as `16×16` / `32×32` small-scale legibility.
4. Ensure **XcodeGen `2.45.1` or later** is installed (`xcodegen --version`) so `.icon` packages are recognized automatically as icon bundles (older versions such as `2.45.0` require configuring the `.icon` file type explicitly in `project.yml`).
5. Save the compiled bundle to `App/Resources/AppIcon.icon`, remove the legacy `App/Resources/Assets.xcassets/AppIcon.appiconset` (keeping `ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon` in `project.yml`), and run `xcodegen generate`.
