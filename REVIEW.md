# Review list

Decisions an agent took while the human was away (2026-11-10 onwards), one line each, newest
step last. Overturn any of them: say which, and it is changed in a follow-up commit. Delete
this file once everything in it is reviewed.

## Where things are

- Every package is a repository of its own beside kosm: `~/Projects/Zig/ktisigonos/kosm_<name>`, branch
  `master`, `origin` set to `https://git.nnstdios.com/ktisigonos/kosm_<name>`. None is pushed, and
  kosm itself is not pushed either.
- Packages pin kosm and each other by commit and hash. An unpushed commit builds because its
  archive was fetched into Zig's cache first (`agents/languages/zig_notes.md`), so never amend or rebase a
  commit another manifest pins.
- To publish: create one empty repository per package on the forge, then `git push origin master`
  in kosm and `git push -u origin master` in each package directory. After that
  `zig build test -Dnetwork` in kosm checks a config made by the real `kosm init`. Every
  repository to push, 32 with kosm: `ls -d ~/Projects/Zig/ktisigonos/kosm*`. A loop doing it:
  `for d in ~/Projects/Zig/ktisigonos/kosm*; do git -C "$d" push -u origin master; done`.

## 13a. Packages in their own repositories

- The split branches (`git subtree split`) were cloned into the sibling repositories and then
  deleted from kosm's repository; each package got a `.gitignore` for Zig's caches.
- An app's package exports the adapter it writes with as `<name>_adapter` (`lua_adapter`,
  `css_adapter`, `userjs_adapter`).
- `kosm init` writes Kyanos only together with a new manifest, since an existing manifest may
  lack the official packages it imports.
- `zig build test -Dnetwork` is a test that needs the network and the pushed repositories; it is
  skipped otherwise.

## Your config project

- `~/.config/kosm/build.zig.zon` and `packages.zon` now list kosm and the 11 packages, pinned to
  the local commits (your `kosm` is this repository's build, which no longer ships packages, so
  Krystallos did not build). Checked with `kosm apply krystallos --diff` only. The old files are
  not kept; `git diff` in your dotfiles shows the change.
- Zig's own cache (`~/.cache/zig`) was given each pinned package, so the config builds before
  anything is pushed.

## 13b. Keyboard layouts

- The core type is `kosm.Keyboard`: `layouts` (each `.layout` and an optional `.variant`), `model`,
  `options`, `rules`. It builds XKB's comma lists, the one form Hyprland, sway, `setxkbmap`, the
  `XKB_DEFAULT_*` variables and KDE's `kxkbrc` all take. GNOME's `layout+variant` spelling is left
  until an app needs it.
- `kosm_hyprland` gets one field, `keyboard`, filling `input.kb_*` where they are null. No
  variant at all writes no `kb_variant`.
- A name with a comma or a space, or an empty layout or option, fails the apply.
- Found on the way: a package built on its own ended up with two copies of kosm once it pinned a
  newer kosm than its adapter package. The one-copy rule now covers a package's own build too
  (`build/unify.zig`), so bumping one pin never forces bumping every package.

## 13c. Showing a kosmos' colors

- The command is `kosm colors <kosmos>`. It prints every public `kosm.Palette` constant at the
  top of the kosmos' file (root.zig for a directory kosmos), the way adapters are found; a kosmos
  declaring none gets an error saying so. Krystallos keeps its palette in `values.zig`, so its
  root.zig needs `pub const palette = values.palette;` to be shown.
- It shows black, white, gray and the 12 hues, with `mixed` after each one the palette does not
  set. Variations are not shown: they need a theme, which a kosmos builds inside its functions.
- Blocks are background-colored spaces (truecolor), drawn only when kosm's stdout is a terminal.

## 13d. Shell completions

- `kosm completions fish|bash|zsh` prints a script; its header says where to install it. Each
  script only calls a hidden `kosm complete -- <words>`, which prints the candidates, so what
  completes is decided in one place and tested in Zig.
- Kosmos names come from the config's lister, and a kosmos' `--param` flags and `--set` paths
  from its runner, asked through the environment variable `KOSM_COMPLETIONS` (the interface
  number went from 1 to 2). The first Tab on a kosmos builds its runner, so it can take seconds.
- After `--config` the shell completes directories itself; a parameter's value is not completed.
- Checked by hand: `bash -n` and `fish -n` accept their scripts, and `kosm complete` answers for
  Krystallos. zsh is not installed here, so its script has never run. Tests cover commands,
  packages and a config that does not build; kosmos names and params are covered by the
  runner's unit tests, not yet by an end-to-end test through a built config.

## 13e. One background opacity for every app

- It lives on the theme: `theme.background_alpha` (0..1, default 1), assigned after
  `kosm.Theme.from`. The palette's black was not used: in light mode the background is white, and
  a translucent black would also be a translucent foreground.
- `theme.asBackground(color)` scales a color's alpha by it; each app's `from` calls it on the
  color it picks as its background, so a palette black that already carries alpha still works.
- kitty and ghostty needed no new field: their `background_opacity` already follows the
  background's alpha. Zen's `background` (and the `button` raised from it) carries the alpha.
  `kosm_nvim.transparent` is the one new derived switch: null turns into `true` when `base00`
  is not opaque.
- Hyprland gets nothing: its `misc.background_color` is the color behind every window.
- Changed in 13i: Zen's page background pref (`browser.display.background_color`) takes the
  alpha too, as Krystallos already set it by hand.
- Kyanos still sets its alpha by hand; the starting kosmos is replaced in 13o.

## 13f. Curves, easings and Hyprland animations

- Core: `kosm.Curve` is a union of `.bezier` (`x1, y1, x2, y2`, as CSS's `cubic-bezier`) and
  `.spring` (`mass` 1, `stiffness`, `damping`). The easings are declarations on it, so a kosmos
  writes `.ease_out_expo`: CSS's `linear`, `ease`, `ease_in`, `ease_out`, `ease_in_out`, and
  `ease_in_*`, `ease_out_*`, `ease_in_out_*` for sine, quad, cubic, quart, quint, expo, circ and
  back. Elastic and bounce have no bezier, so they are left out.
- `kosm_hyprland` gets two fields named after Hyprland's calls: `curve` (named curves) and
  `animation` (one entry per leaf). `animation` sits next to the existing `animations` section
  (`animations.enabled`); say if you want other names.
- An animation names its curve by string, as Hyprland does; the app writes it under `bezier` or
  `spring` by what the curve is. `default` is Hyprland's own bezier and needs no definition.
- The generated module's shape: the calls first, then `return { ... }` as before, so the block
  `hl.config(require("kosm"))` and reading single values from the module still work. A new
  `hyprland` adapter in the package writes it, using the `lua` adapter for values.
- Leaves are an enum in Zig spelling (32 leaves, `fade_glow` included); `Hyprland
  --verify-config` accepted every one and the generated module. That flag is a way to check
  generated Hyprland config without touching the running session.
- Hyprland reads a spring's `damping` and also the misspelling `dampening` your curves.lua
  uses; kosm writes `damping`.
- With the `.edit` target, set curves or animations fail the apply: kosm never adds calls.

## 13g. Hyprland environment variables

- The field is `env`: a list of `.{ .name, .value }`, both text, written as `hl.env` calls in
  the order given, at the top of the generated module.
- The theme does not know cursor or toolkit themes, so the derived ones come from four new
  fields of the app: `cursor_theme` (`HYPRCURSOR_THEME`, `XCURSOR_THEME`), `cursor_size`
  (`HYPRCURSOR_SIZE`, `XCURSOR_SIZE`), `gtk_theme` (`GTK_THEME`) and `qt_platform_theme`
  (`QT_QPA_PLATFORMTHEME`). They are written before `env`, and not at all when `env` sets the
  same name.
- A name given twice in `env` fails naming it and both values; so do an empty name and one
  holding `=`. With the `.edit` target any variable fails the apply.

## 13h. Hyprland plugins

- The field is `plugin`: a list of `.{ .name, .settings }`, the settings by path below the
  plugin, like `extra`'s. The generated module wraps each plugin in
  `if hl.plugin.<name> ~= nil then hl.config({ plugin = { <name> = { ... } } }) end`, before
  the returned table. `extra`'s docs no longer use a plugin as their example.
- With the `.edit` target they are set at `plugin.<name>.<path>`. For that, `kosm_lua` paths
  now see into `if` and `do` blocks (they run as the file loads); a value set in several
  branches matches several times and needs `setAll` or `setNth`. Function bodies stay hidden.
- A plugin given twice, a name `hl.plugin` can't spell, and an `extra` reaching into a plugin
  that `plugin` holds all fail the apply.
- hyprglass is configured through `hl.plugin.hyprglass.config(...)` and `.layer(...)` calls of
  its own, not through `hl.config`, so this field does not cover it.

## 13i. Browser extensions and Zen mods

- Where the settings live: Dark Reader and Stylus keep theirs in the profile's extension
  storage (`storage-sync-v2.sqlite` and IndexedDB), which only the running browser can write
  safely. Zen mods keep theirs as ordinary about:config prefs.
- Dark Reader: a new package, `kosm_darkreader`. It edits a settings file Dark Reader exported
  (as Ricer did with `DarkReaderSettings.json`), changing only the set values, and you import
  the file by hand after an apply. A missing export fails the apply, saying how to make one. It
  is in `kosm init`'s list of official packages.
- Stylus: no app. Its styles can't be written safely, and its export holds CSS inside JSON
  strings, so a font can't be set by path. The goal of your global `Font` style is met without
  the extension: `prefs.browser.display.use_document_fonts = .never` in `kosm_zen` shows every
  page in your fontconfig fonts (step 13j sets those).
- "Zen Zero": your profile has no mod of that name. I took it to be the installed Transparent
  Zen mod (`mod.sameerasw.*` prefs: `zen_bg_color_enabled`, `zen_transparency_color`), now
  typed prefs of `kosm_zen`. Tell me if Zen Zero is something else.
- A page background that is not opaque (the theme's `background_alpha` below 1) now derives,
  wherever they are null: `browser.tabs.allow_transparent_browser`,
  `zen.widget.linux.transparency`, the mod's two prefs, and `#rrggbbaa` as the profile's color
  format. A profile without the mod simply ignores the mod's prefs, so nothing is skipped.

## 13j. `kosm_fontconfig`

- Two new packages, both in `kosm init`'s official list: `kosm_xml`, a hand-written `xml`
  adapter (no grammar) that writes whole files through `generate`, and `kosm_fontconfig`, the
  app. `generate` with an adapter beat a template: templates can't loop over a list of fonts,
  and the XML adapter is reused by 13l (CS2's fontconfig files) and 13n (Blender's theme).
- `kosm_xml` maps a value tree to XML: a table's entries become child elements, a list
  repeats its element, a key starting with `@` is an attribute, a root key starting with `!`
  a declaration (`!DOCTYPE`). It cannot edit XML files yet, and an element can't hold both
  text and children; neither is needed so far.
- The app writes `~/.config/fontconfig/conf.d/50-kosm.conf` whole (fontconfig only reads
  `conf.d` files starting with a digit). Fields `sans_serif`, `serif`, `monospace`, each a
  list in fallback order, null not written; a family with an empty list fails. `from` sets
  nothing, since `kosm.Theme` holds no fonts.
- `binding` (default `.strong`) is a field I added: checked with `fc-match` in a temp
  `XDG_CONFIG_HOME`, fontconfig's default weak binding let this system's Noto rules pass over
  the listed fonts, while `binding="strong"` made the first installed listed font win. Your
  current `fonts.conf` (from Ricer) uses weak; with one Maple Mono for every family it never
  showed.
- Hinting and antialiasing are not fields: nothing in Ricer or your config sets them, and
  the system's `10-hinting-slight.conf` and `10-yes-antialias.conf` already do.
- Krystallos does not use the app yet; that comes with the base kosmos (13o). Your
  `fonts.conf` can then drop its aliases.

## 13k. Apps for the rest of Ricer's list

Eight new packages, all in `kosm init`'s official list. The rule I followed: a theme file the
program picks by name is generated whole as `kosm` (Ricer called it `Ricer`); a program that
includes or drops in extra files gets a file of kosm's own; the program's own config is only
edited, by path, to select that theme or set the font. Each package has a README with its
fields.

- `kosm_foot`: generates `~/.config/foot/kosm.ini` (fonts in fallback order, `[colors-dark]`,
  `[colors-light]`, extras). You add `include=~/.config/foot/kosm.ini` as foot.ini's first line
  and delete its fonts and colors. Checked with `foot --check-config`. foot has no reload.
- `kosm_dunst`: generates the drop-in `~/.config/dunst/dunstrc.d/50-kosm.conf` (font, the three
  urgency sections' colors, extras) and runs `dunstctl reload`. Dunst reads drop-ins with no
  setup, after dunstrc. Your dunstrc sets colors in `[global]`; delete them there.
- `kosm_tuios`: generates `~/.config/tuios/themes/kosm.json` and sets `appearance.theme` in
  `config.toml`. Ricer's `accent_bright` is not a key tuios knows (checked in its binary), so
  it is not a field. Checked with `tuios --preview-theme` in a temp config.
- `kosm_vicinae`: generates `~/.local/share/vicinae/themes/kosm.toml` from every section of
  `vicinae theme template`, writing only set colors, and sets `theme.dark.name` (or light) and
  the font in `settings.json`. Vicinae's 8-digit colors are Qt's `#AARRGGBB`, so the app writes
  6 digits only.
- `kosm_qtct`: one app for qt5ct and qt6ct: generates `colors/kosm.conf` for each (21 roles,
  plus Qt 6.6's accent for qt6ct) and sets `color_scheme_path` and `custom_palette` in each
  config. Fonts are left out: qt5ct and qt6ct store serialized QFonts their own window writes.
- `kosm_oh_my_posh`: replaces the `palette` object of a prompt config (JSON or TOML) with named
  colors, which segments use as `p:<name>` (checked with `oh-my-posh print` in a temp dir).
  Your prompt layout stays yours. **Krystallos does not use it yet**: your `Ricer.json` has
  no `palette` and still has Ricer's colors inlined, and the edit fails without one. Converting
  it (`"palette": {}` and `p:` colors) is yours to do; then add it to Krystallos.
- `kosm_equibop`: a `/* kosm:begin kosm */` block of `--kosm-*` custom properties at the end
  of QuickCSS. Your Material Discord CSS then uses `var(--kosm-background)` and so on; until
  you change it, the block changes nothing visible.
- `kosm_adwsteamgtk`: a block of `--adw-*-rgb` variables (`r, g, b !important`, as the color
  themes write them) in `~/.config/AdwSteamGtk/custom.css`; a color's alpha goes to the `-a`
  variable where Adwaita has one. You re-install from AdwSteamGtk with Custom CSS on. Ricer
  instead wrote a color theme into AdwSteamGtk's cache, which an update wipes.
- `kosm_json` now has `serialize` (pretty-printed), for the tuios theme.
- Found while checking Krystallos: `kosm_hyprland`'s manifest left `adapter.zig` out of
  `paths`, so the fetched package didn't build. Fixed; every package's `paths` now covers its
  files.
- Krystallos (in `~/.config/kosm`, not committed anywhere) has one file per new app, and the
  config is re-pinned to every package's newest commit; `kosm apply krystallos --diff` runs and
  shows each new file and the selecting edits. The diff also holds changes from earlier steps
  you haven't applied (Zen's transparency prefs and `kosm.css`, nvim's `kosm.lua`).
- A kosm API gotcha found here: an `edit` path given as a runtime `[:0]const u8` (what
  `@tagName` returns) was a compile error. Fixed in kosm itself afterwards: sentinel-terminated
  text is path text now, alone or inside a tuple.

## 13l. Apps needing new formats (all but CS2's fonts.conf)

- hyprtoolkit and hyprmouse: no hyprlang adapter. Both files are flat `key = value` lines, so
  each package exports a `kosm_ini` dialect (`rgba(rrggbbaa)` for hyprtoolkit, `#rrggbb` for
  hyprmouse). `kosm_hyprtoolkit` generates `~/.config/hypr/hyprtoolkit.conf`, the file
  hyprtoolkit apps read; `kosm_hyprmouse` edits the keys already in `hyprmouse.conf` (it is
  hyprmouse's file, and hyprmouse is not installed here, so it was only tested on its shipped
  config).
- The Zen logo (SVG): a `template` in `kosm_zen` (`Logo.zig`, `logo.svg`), written to
  `~/.config/ZenBrowser/ZenLogo.svg`. No SVG adapter.
- Counter-Strike 1.6: a new adapter package, `kosm_keyvalues`, hand-written (~140 lines), no
  grammar. It edits `.res` and `.vdf` (quoted or bare tokens, blocks, `//` comments, `[$...]`
  conditionals, `#base` / `#include`), writes every value quoted, colors `r g b a`. It has no
  `serialize`: Valve's files are edited in place. `kosm_counter_strike` sets the 25 `Scheme.Colors`
  (snake_case fields, `control_bg` for `ControlBG`) and every font's `name`. Steam's default
  library is the default `file`; Krystallos points it at `~/Data/SteamLibrary`.
- Counter-Strike 2: `kosm_counter_strike_2` generates `42-repl-global.conf` (the game's global replacements,
  in `core/panorama/fonts/conf.d`) with `kosm_xml`: per replaced family a `font` rule
  (`assign`) and a `pattern` rule (`prepend`, strong), as Ricer's file had. Checked with
  `fc-match` in a temp config: Arial resolved to Maple Mono. **Not done: `fonts.conf`.** Your
  current one has the guide's "Custom fonts" section at the end (Ricer's template). Kosm can't
  edit XML in place yet (`kosm_xml` only writes whole files), and the cleanup is yours to
  describe, so 13l stays in TODO for that part. Since fonts.conf's own comment says the
  42-repl-global replacements still apply, the generated file alone may be enough; worth
  trying in game before deciding.
- `kosm init` lists the five new packages (`kosm_counter_strike`, `kosm_counter_strike_2`, `kosm_hyprmouse`,
  `kosm_hyprtoolkit`, `kosm_keyvalues`).
- Krystallos has `hyprtoolkit.zig`, `hyprmouse.zig`, `cs16.zig`, `cs2.zig` and a
  `steam_library` value; `--diff` exits 0. Differences from Ricer's output you will see:
  hyprtoolkit's accents are now cyan instead of bright white, `icon_theme = Ricer` is written
  bare (hyprlang has no quoted strings, so the quotes were part of the name before), CS 1.6's
  `ListBG` is opaque (it was alpha 0) and its dim text is grayer (the theme's emphasis steps).

## 13m. GTK and KDE colors (decided without a plan from you)

- No generated GTK theme. A full GTK 3 theme is thousands of lines of CSS, and Oomox's is a
  vendored copy of one. Instead `kosm_gtk` writes the colors the toolkits already draw with:
  - GTK 4: a block at the end of `~/.config/gtk-4.0/gtk.css` with libadwaita 1.10's color
    variables (`:root { --window-bg-color: ...; }`), the 51 it defines (read from its compiled
    stylesheet). Every libadwaita app follows them. Your gtk.css today is Oomox's 3000-line
    copy; the block goes after it and wins.
  - GTK 3: a block in `~/.config/gtk-3.0/gtk.css` of `@define-color window_bg_color ...` lines,
    written by a small `gtk3` adapter inside the package. **Only adw-gtk3 follows these**
    (the `adw-gtk-theme` package, theme `adw-gtk3-dark`); your Oomox GTK 3 theme ignores them.
    Switching GTK 3 apps to adw-gtk3 is your call (`gtk-theme-name` in settings.ini; kosm does
    not touch settings.ini).
  - Both forms parse without errors in GTK 4.24 and 3.24 (checked with a CssProvider).
- `kosm_kde` generates `~/.local/share/color-schemes/kosm.colors` (all eight sets, `[WM]`,
  `r,g,b`) and writes the same colors plus `[General] ColorScheme=kosm` as a block at the end
  of `~/.config/kdeglobals`, since KDE apps outside Plasma read kdeglobals, not the scheme.
  KConfig takes a key's last value (checked with `kreadconfig6`), so the block overrides
  Ricer's values above it. A KDE settings page saving kdeglobals drops the markers but keeps
  the values; the next apply then appends a fresh block.
- How to check: apply, then open a libadwaita app (Nautilus, Settings), a GTK 3 app with
  adw-gtk3, and a KDE app (Dolphin, Kate).
- Both are in Krystallos (`gtk.from(theme)`, `kde.from(theme)` straight from the package) and
  in `kosm init`'s list.

## 13n. Blender

- `kosm_blender` generates `~/.config/blender/5.2/scripts/presets/interface_theme/kosm.xml`
  with `kosm_xml`: the interface colors, 21 widget kinds, 18 editors' generic colors and the
  shared regions (Blender 5's layout). Blender resets the theme before loading a preset, so
  everything else is its default. Blender only loads presets whose element types are on its
  whitelist, so the types are Blender's own.
- Checked in a headless Blender 5.2 with a temp home and `--factory-startup`: the preset runs
  and the colors land (panel, widgets, properties, the 3D view's single color, channels).
- The version folder (`5.2`) is in the default `file`; a Blender update means changing it.
- In Krystallos and `kosm init`'s list.

## 13o. The base kosmos (decided without a plan from you)

- It ships as a package, `kosm_base`, not with kosm: core may not know apps, and it is an
  ordinary package like anyone's (DESIGN.md now says so). `kosm init` lists it.
- `base.from(theme, fonts)` returns `Base`: one optional field per official app (22), each the
  package's `from(theme)` plus the fonts. `fonts` is `.{ .families, .size }` and comptime, so
  the base can build foot's font list and Hyprland's Pango string without memory. A kosmos
  returns the `Base` after plain assignments (`apps.kitty.?.fonts.font_size = 14`), drops an app
  with `apps.counter_strike_2 = null`, and adds its own apps by returning `struct { base: base.Base, ... }`.
  Variants stay a function call: call the base kosmos' function, assign the tweaks.
- The base keeps every app on. Apps that edit a program's own file fail when it is missing
  (naming app and file), so a user without the program sets it to null. The alternative,
  leaving those apps off in the base, would make "every supported app" untrue; your call.
- The test in `kosm_base` gives a temp home the files edit-based apps need, then applies a
  kosmos of a palette and two overrides: all 21 apps plan their files.
- The starting kosmos `kosm init` writes (`kosmoi/kyanos.zig`) is now that: a palette, the
  base, two overrides, and the eight apps that need their program set to null.
- Krystallos is rewritten on the base: `root.zig` returns `base.Base`, each app file is a
  `tweak(app, ...)` of the base's app, and `fontconfig.zig`, `qtct.zig`, `cs16.zig`, `cs2.zig`,
  `hyprmouse.zig` are gone (the base covers them; the Steam paths and hyprmouse's opacity are
  three lines in root.zig). Hyprland is still built whole by `hyprland.zig`. Dark Reader and
  oh-my-posh are null, as before. `--diff` gives the same 26 files with the same bytes, only
  in the base's (alphabetical) order. The five deleted files were ones I had added this
  session; `~/.config/kosm` is not in any git repository, so the pre-rewrite Krystallos exists
  only as a copy in this session's scratch directory, which is temporary.
- Equibop's tweak starts over from `from` with the translucent theme, as before, keeping the
  base's font.

## After your first review (2026-11-11)

- Everything moved to `~/Projects/Zig/ktisigonos/` (kosm included), every `origin` is
  `https://git.nnstdios.com/ktisigonos/<name>`, and `kosm init` fetches from there. Every
  manifest's URLs changed, so all 31 packages were re-pinned bottom-up, one `chore:` commit
  each; your config is re-pinned too.
- `kosm_cs16` and `kosm_cs2` are `kosm_counter_strike` and `kosm_counter_strike_2`
  (Zig names allow no `-` or `.`); the base's fields and the starting kosmos follow.
- CS 1.6's backgrounds already took the theme's background alpha; Krystallos now gives it the
  translucent theme (`counter_strike.zig`), so they are at 128 like the rest. A test pins it.
- Your idea of the base taking the list of enabled apps is step 13p in TODO.
- The commit mixing a feature and docs stays: rewriting it would break the pins of every
  package built on later kosm commits.

## 13q. The kosmos' name in apps

- Each app keeps its own field for the shown name (KDE's `name`, Vicinae's `meta.name`, tuios'
  `display_name`); `from` copies `Theme.name` into it, and null falls back to the name kosm
  applies the kosmos under. A `files` field on each of the five apps carries `Theme.files`, and
  their default paths hold `{name}` (`Output.namedFile` fills it).
- KDE: `ColorScheme` is always the scheme file's name (KDE selects by it), `Name` the shown
  name; before both were `kosm`. tuios' `id` defaults to the theme file's name.
- `Output.kosmos` defaults to empty so other packages' test fixtures keep building; a name
  that needs it then fails with `NoKosmosName` instead of writing `.colors` files with no name.
- Your config is re-pinned and Krystallos sets `theme.name = "Krystallos"`. Checked with
  `--diff` only: it changes just KDE's `Name`, tuios' `display_name` and Vicinae's `name`.

## 13r. Icons (`kosm_icons`, a new repository beside kosm, not pushed)

- Core: `output.read`, `output.tree` and `output.link` (links are planned and committed like
  files and replace only links), `group` on `verbatim` and `link` so a diff and the apply's
  report show a folder as one line, a plan indexed by path (15k entries planned in about 1 s),
  `packageModule` for packages adding build options, and `~/` in reload commands.
- The generated theme is always `~/.local/share/icons/kosm` (`directory`), whatever
  `Theme.files` says: one 16 MB copy per kosmos was too much, and the name must be known in
  `from`. Files an older apply wrote there and this one doesn't are left.
- BeautyLine's 16 most used gradients map to 13 fields (pairs sharing a hue pair share one),
  named after the hues they go between, each defaulting to two exact palette colors; that is
  about 64% of its gradients. Everything else follows `rest`, the `.palette` rule.
- The `.palette` rule matches a color to the wheel position whose pure sRGB color (`#ff0000`,
  `#ff8000`, ...) is nearest in OKLCH hue, not to the palette's own hues, so a muted palette
  still gets BeautyLine's blues as its blue.
- Named colors other than `white` and `black` are left as they are (BeautyLine uses only
  `white`).
- The base's `icon_theme` value, when null, becomes the icons app's theme name for GTK, KDE
  and hyprtoolkit. A tweak switching `icons` to a system theme after `from` must set the
  others' names too.
- `kosm_kde` gained `icon_theme` (`[Icons] Theme` in its kdeglobals block).

## 18b. Vicinae's own settings file (2026-11-13, while you were out)

- Core: `Selection.insert(match, key, value)` adds a key at the end of a table (`nodes("")`
  is the top level) and `Selection.append(match, value)` an element at the end of a list.
  Both need the adapter's new `insert` capability, refuse a key that exists (`KeyExists`) or
  the wrong kind of value, and are meant only for an app's own include entry; `set` and
  `--set` still never insert. `DESIGN.md` says so in its rules and non-goals.
- JSON (both adapters): the new entry goes on its own line after the last one, indented like
  it; a comment after the last entry stays on its line (the comma goes before it); a trailing
  comma is kept; an empty `{}` becomes `{"key": value}`, and a list holding only comments
  gets the entry first, one level deeper.
- `kosm_vicinae`: new field `kosm_settings` (default `~/.config/vicinae/kosm.json`), written
  whole with the theme under both `theme.dark` and `theme.light`, plus the icon theme, font
  and opacity when set. `settings` now only gets `"kosm.json"` into `imports` (by file name
  when both files share a folder, as Vicinae reads relative paths from there; `./kosm.json`
  already listed counts). Keys in `settings.json` that override `kosm.json` give one warning
  naming them. The old "missing key, pick it in Vicinae once" warnings are gone.
- Your `settings.json`: `font`, `theme` and `launcher_window.opacity` removed,
  `client_side_decorations` kept.

## 18c. Grouped variants (2026-11-13, while you were out)

- A group is a public struct declared in the kosmos file holding at least one kosmos, at any
  depth; a struct the file re-exports (`pub const x = @import("x")`) is not one, so a
  package's variants never show up as yours. The group's own `kosmos` is applied by the
  group's name (`personal.catppuccin` is Mocha).
- A name picks itself and everything under it, whole segments only, in `kosm list`,
  `kosm build` and `kosm.zon`'s selection (`personal.catppuccin` picks all four flavors).
- A group without its own `kosmos` lists its variants, and applying the group alone fails
  saying to add one.
- Your `personal`: `everforest` and `catppuccin` are groups now (`personal.everforest.light_hard`,
  `personal.catppuccin.latte`); `personal.light` stays. `kosm current` may still name an old
  variant until the next apply.

## 23n. Kosm for projects (2026-12-13, while you were out)

- Every Zig command ran with Zig 0.17.1 (`~/.zvm/0.17.1`): the `zig` on your PATH is now a
  0.18 master build (installed 2026-12-13), which fails on kosm's code. Your `kosm` also
  runs whichever `zig` is first on PATH, so switch zvm back to 0.17 before using it.
- Your `kosmoi/personal/root.lua` sets `app.streaming = true` in `tweaks.oh_my_posh`, but
  `kosm_oh_my_posh`'s `streaming` is milliseconds (`?u32`), so `kosm apply personal` fails today
  before anything of 23n. The scratch copies used to compare diffs set it to 100 (`from`'s own
  default); your config is untouched.

### 23n1. `kosm_look`

- New repository `kosm_look` (fingerprint `0xe8233cf62e6f3539`), pinning kosm `55012a9`, the
  last pushed kosm commit. It holds `Look`, `Fonts`, `Values` and `Mapping` with their tests.
- `Values`' doc comments say what a value means instead of listing apps, since the package
  knows none; `kosm_base`'s README keeps the table of which of its apps take each value.
- A small test of `BorderColor.resolve` was added in `Values.zig`, as its other tests live in
  `kosm_base` with the apps.

### 23n2. `kosm_base` wears a `kosm_look.Look`

- `kosm_base` `b48aebb` pins `kosm_look` `58c1bb9` and now kosm `55012a9` too (was `d00140f`),
  the same kosm as `kosm_look` and your config. `base.Look`, `Fonts`, `Values` and `Mapping` are
  re-exports of `kosm_look`'s.
- Keyboard and editor are `kosm_base.Settings` (`keyboard`, `editor`), handed over by
  `base.setSettings(settings)` after `from` (in Lua `base:setSettings({ ... })`), as `from`'s
  arguments stay `(look, apps)`. A field on `Base` would not reach the apps, which are built by
  then.
- The tests of `tweak` are gone; one checks `setSettings` (set, unset, app left out), another that
  `fromTheme` hands out the look's fonts and values with the run-time theme.
- krystallos_zig `ba4142a`: its look has no `tweak`; its private `from` calls `kosm_base.from`, then
  the same per-app changes. It had fallen behind kosm_base (its `blur_behind` was a bool), so
  its app pins now follow kosm_base's and `blur_behind` is `{ enabled, size 20, passes 4 }` as
  in the Lua Krystallos.
- `kosm_look` is an official package now (kosm's `build.zig`), so `kosm init` adds it and a
  script can name `kosm_look.Look`.

### 23n3. Project files

- A project's runner folder is `$XDG_CACHE_HOME/kosm/projects/<Wyhash of the project's real
  path>/` (else `~/.cache/...`): kosm writes the config's `build.zig`, a `build.zig.zon` that
  is `kosm.zon` plus `.name = .kosm_project`, a fingerprint derived from the path (so it never
  changes), `.minimum_zig_version` and `.paths`, a `packages.zon` derived from the pins' urls
  (`?ref=x` is the ref to follow), and `kosmoi/project.<extension>` linking to the project's
  kosmos. A file is rewritten only when its bytes change.
- `kosm.zon` is `.{ .dependencies = .{ ... } }`, entries exactly as `zig fetch --save` writes
  them; other fields are kept. A `.path` pin is refused (it would be relative to the cache
  folder); pin a url instead (`zig fetch <folder>` gives one).
- The project's kosmos is applied as `project`, so messages read `kosmos 'project':
  kosmoi/project.lua:3: ...`, the link's path rather than the project's. Worth a follow-up if it
  confuses.
- A script reached through a link has its folder where the link points (runtime and build),
  so a project's relative paths start in the project. This also applies to a config's kosmos
  scripts that are links.
- New rule: an app's relative file path (formerly an error) starts at the applied kosmos'
  folder: the applied script's for a script chain, the Zig kosmos' own otherwise. This is how
  a project's script says `directory = "."` for Starlight. `DESIGN.md` says so under "Rules
  for apps".
- The runner runs without `--config`, so a project apply is never recorded as `kosm current`
  and announces nothing to applies of the config; images it reads are not cached either.
- `--look <name>` is no flag of kosm's: it is an ordinary parameter of the project's kosmos
  (`kosm.takes(Params, ...)` with `look = kosm.text("krystallos")`), which the script turns
  into a package with `_G["kosm_" .. params.look]`. A name not pinned fails as an undefined
  global, naming the script's line. This keeps kosm core free of looks.
- `kosm apply <path> --config dir` is refused. `kosm add`/`remove`/`update` work on a project
  when the working directory's `kosm.zon` has `.dependencies` (a config's `kosm.zon` has none)
  and no `--config` is given: they run on the runner folder, then copy its `.dependencies`
  back into `kosm.zon`, keeping its other bytes. `kosm clean` stays config-only.
- `kosm colors <path>` and `kosm doctor <path>` work the same way, as they share apply's code.

### 23n4. Offer missing official packages

- What "names a package" means: in a Zig file, an `@import("kosm_<name>")`; in any other
  language (kosm core knows none), a word `kosm_<name>` followed by `.` or `/`, a namespace
  (`kosm_frost.look()`) or a place (`~~kosm_frost/`), so prose (`kosm_base's defaults`) names
  none. A name followed by `.` inside a comment still counts. Applying a package's own kosmos
  (`kosm apply kosm_frost`) names it when no file of the config gives that name.
- For a config's kosmos the files scanned are `kosmoi/<name>.*` and the files directly in
  `kosmoi/<name>/`; for a project, its kosmos file. Pinned means listed in the config's (or the
  runner folder's) `build.zig.zon`; a package reached only through another one is not pinned.
- The question goes to stderr, the answer is read from stdin, only when both are terminals;
  `y` or `yes` (any case) adds, anything else, or end of input, fails with
  `<origin> names kosm_x, which is not pinned; add it with: kosm add <url>`. Any `kosm_*`
  name is offered from the official forge, so a third-party package of that prefix gets the
  wrong url offered; the error still names the command to run.
- In a project the added pin is written back into `kosm.zon` before the runner builds.

### 23n5. kosm_starlight wears a look

- `fromLook(look)` (kosm_starlight 6d1065b) sets `font` to the look's first family and copies
  `rounding` and `border_size`; null stays Starlight's. `font_mono` is left alone: a look's
  family list is not marked monospace or not, so code keeps Starlight's monospace unless set.
- Border colors are not mapped: Starlight's borders are its grays, which the scheme already
  derives from the theme.

### 23n6. krystallos and krystallos_base

- Renamed after review from `kosm_krystallos` and `kosm_krystallos_base`: a look's packages are
  named for the look; `kosm_` is for packages giving apps, adapters, frontends and kosm's own
  parts. The commits below predate the rename (krystallos 68d0082, krystallos_base 82a005a).
  A look package is not offered when a kosmos names it unpinned, since only `kosm_` names are.
- `krystallos` (481e9e1) exports `look` and `light_look` as `kosm_look.Look`, from the
  values of the config's `krystallos.lua`, nothing else. `krystallos_base` (9eaa335)
  exports `from(apps)`, taking a `kosm_base.Base` and returning `{ base = apps }` with
  Krystallos' changes in `apps.theme`, plus `kosmos` and `light` (Krystallos alone, the old
  `kosm apply krystallos` and `krystallos.light`, now `kosm apply krystallos_base` and
  `krystallos_base.light`).
- Shared design values moved: only the shadow colors. Hyprland's shadow color was set by the
  tweak to the borders' colors; `kosm_look.Values.shadow` now has `active` and `inactive`
  (null: each app's own; inactive null: the active one dimmed), `kosm_base` hands them to
  Hyprland (the only base app with shadow colors), and Krystallos sets them to its borders'.
  Everything else stays a change of one app: the blur variant's colors and settings, dimming,
  wobble and motion blur are Hyprland's alone, the cursor styles differ per terminal, and the
  ungroupable border colors have no counterpart elsewhere.
- Blender's darker accent used to change the look's copy of the theme. `from(apps)` reads
  `apps.theme`, a reference, so the change now darkens a `theme:copy()`; changing the
  reference leaked the darker accent into Oh My Posh, which personal builds afterwards.
- Hyprland's splash fonts come from Krystallos' fonts in `from(apps)` (the base's apps carry no
  fonts); a kosmos wearing Krystallos' changes on another look's fonts gets Krystallos' list.
- `kosm_base` now pins the `kosm_lua` the config pins (68c57f2), as `krystallos` does;
  the config keeps its newer `kosm_cursor` and `kosm_icons` pins.
- The config edit (scratch, verified): pin `kosm_look`, `krystallos`,
  `krystallos_base` and the new `kosm_base`; delete `kosmoi/krystallos.lua`; personal hands
  its keyboard and editor through `base:setSettings`, then applies the look's changes by name
  (`krystallos_base.from`, `everforest.from`, `og_steam.from`, none for Catppuccin), then
  its own; everforest.lua and og_steam.lua keep their tweaks as an exported `from(apps)` the
  same way, their looks plain data. `kosm apply personal --diff` is byte-identical to the
  original's, and so are personal.light, .everforest, .og_steam.full, .catppuccin, .nord,
  og_steam, everforest.light, krystallos and krystallos.light against their new names.

### 23n7. The wiki

- tachytome-wiki 1fbc57e: `kosm.lua` takes `--look <name>` (default `krystallos`), wears
  the package `<name>`'s `look` through `kosm_starlight.fromLook` and its `light_look`'s theme for
  light mode, with `directory = "."` and the font `Maple Mono`, the family the site's
  `@font-face` declares (the look's `Maple Mono NFP` is the desktop's). It has no comments,
  as the wiki's code style asks. `kosm.zon` pins kosm, kosm_lua, kosm_look, krystallos
  and kosm_starlight.
- `kosm apply . --diff` from the wiki shows only `src/styles/kosm/kosm.css` gaining the font:
  the dark and light files already hold Krystallos. Nothing under `~/.config/kosm` changed.
  `custom.css` still sets `--sl-font` after kosm.css, to the same family; drop it there once
  the font comes from kosm.
- Rough edge: a project apply prints `created .luarc.json`, which lands in the runner's cache
  folder, not the project, so it says nothing useful there.
