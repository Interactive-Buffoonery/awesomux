# Bundled third-party licenses

`script/build_and_run.sh` copies this directory to
`awesoMux.app/Contents/Resources/Licenses` and verifies the required files are
present on every build.

The files below are canonical copies from the pinned source revisions recorded
in `.gitmodules` and `Package.resolved`, or from the versioned upstream release
named in the table:

| Component | Pinned revision | Bundled files |
| --- | --- | --- |
| Sparkle | 2.10.0 | `Sparkle/LICENSE` |
| Ghostty | `fb07af147429e51840db5b46f44d1df8b2b25364` | `Ghostty/LICENSE` |
| iTerm2 Color Schemes (bundled by Ghostty) | `mbadolato/iTerm2-Color-Schemes` release `release-20261123-150633-c7fd7a8` | `iTerm2ColorSchemes/LICENSE` |
| zmx / amx | `7cd051c357db3af03d358fe769918e2930d9bd58` | `zmx/LICENSE` |
| Hack Nerd Font Mono | `ryanoasis/nerd-fonts` 3.4.0 (self-reported by the bundled TTFs) | `HackNerdFontMono/LICENSE.md` |
| OpenMono Nerd | `anomalyco/openmono` 1.001 | `OpenMonoNerd/OFL.txt` and `OpenMonoNerd/licenses/` |
| Geist Sans | `vercel/geist-font` 1.700 (self-reported by the bundled TTFs) | `Geist/OFL.txt` |
| Selenized | `jan-warchol/selenized` v1.0 | `Selenized/LICENSE` |
| swift-toml | `106f2af6c9a1d045c3109afdcbda7a860e8697a1` | `swift-toml/LICENSE.md` |
| swift-markdown | `25cb61d3482054b09ae76ca4f281b1bfe7fe5a43` | `swift-markdown/LICENSE.txt`, `swift-markdown/NOTICE.txt` |
| swift-cmark | `08ddb528923cc1a6527e02b7a1aee9e516ca749a` | `swift-cmark/COPYING` |
| FreeType | 2.13.2 (`N-V-__8AAKLKpwC4H27Ps_0iL3bPkQb-z6ZVSrB-x_3EEkub`) | `FreeType/LICENSE.TXT`, `FreeType/FTL.TXT`, `FreeType/GPLv2.TXT` |
| libpng | 1.6.43 (`N-V-__8AAJrvXQCqAT8Mg9o_tk6m0yf5Fz-gCNEOKLyTSerD`) | `libpng/LICENSE` |
| zlib | 1.3.1 (`N-V-__8AAB0eQwD-0MdOEBmz7intriBReIsIDNlukNVoNu6o`) | `zlib/LICENSE` |
| Oniguruma | 6.9.9 (`N-V-__8AAHjwMQDBXnLq3Q2QhaivE0kE2aD138vtX2Bq1g7c`) | `Oniguruma/COPYING` |
| GNU gettext libintl | 0.24 (`N-V-__8AADcZkgn4cMhTUpIz6mShCKyqqB-NBtf_S2bHaTC-`) | `GNU-gettext/COPYING.LIB` |
| Dear Bindings | v0.17 / `2b12a29197ec944cd364031a9776cde814546d52` | `DearBindings/LICENSE.txt` |
| Dear ImGui | 1.92.5-docking / `3912b3d9a9c1b3f17431aebafd86d2f40ee6e59c` | `DearImGui/LICENSE.txt` |
| sentry-native | 0.7.8 (`N-V-__8AAPlZGwBEa-gxrcypGBZ2R8Bse4JYSfo_ul8i2jlG`) | `sentry-native/LICENSE` |
| MPack | 1.0 (vendored by sentry-native 0.7.8) | `MPack/LICENSE` |
| stb_image | 2.28 (vendored by the Ghostty pin above) | `stb-image/LICENSE` |
| stb_image_resize | 0.97 (vendored by the Ghostty pin above) | `stb-image-resize/LICENSE` |
| Google Breakpad | `b99f444ba5f6b98cac261cbb391d8766b34a5918` | `Breakpad/LICENSE` |
| simdutf | 9.0.0 / `ca7acbcea967b5dcbab490066e99e3a6e6925539` | `simdutf/LICENSE-MIT`, `simdutf/LICENSE-APACHE`, `simdutf/NOTICE-BSD3` |
| Highway | 1.2.0 / `66486a10623fa0d72fe91260f96c892e41aceb06` | `Highway/LICENSE`, `Highway/LICENSE-BSD3` |
| glslang | 14.2.0 (`N-V-__8AABzkUgISeKGgXAzgtutgJsZc0-kkeqBBscJgMkvy`) | `glslang/LICENSE.txt` |
| SPIRV-Cross | 13.1.1 (`N-V-__8AANb6pwD7O1WG6L5nvD_rNMvnSc9Cpg1ijSlTYywv`) | `SPIRV-Cross/LICENSE`, `SPIRV-Cross/KhronosFreeUse.txt` |
| Wuffs | `7411f488fe2e2c205c3d3b3d28638b7356522930` (`N-V-__8AAP5JWgCGP_AD0teWpa4krRvE9VPZzvviGdbmN4jI`) | `Wuffs/LICENSE`, `Wuffs/LICENSE-APACHE`, `Wuffs/LICENSE-MIT` |
| z2d | 0.13.2 / `8787d71bac42d9aab00428ccb37a4fd453418761` | `z2d/COPYING`, `z2d/LICENSE`, `z2d/SOURCE.txt` |
| uucode | `1fb73433bba5d93366c57f23ff2e9d7939746500` | `uucode/LICENSE.md`, `uucode/LICENSE_unicode`, `uucode/LICENSE_Bjoern_Hoehrmann`, `uucode/SOURCE.txt` |
| Zig compiler runtime | Compatible 0.17.x toolchain (exact artifact version stamped at build time; license matches 0.17.0) | `Zig/LICENSE` |

When a dependency pin changes, refresh its corresponding files from that exact
revision in the same change. The font rows record the release version or the
version reported by the bundled TTF name tables.

The two submodule rows are checked against the committed gitlinks by
`AboutWindowInfoTests`, which also verifies each bundled license text is byte-identical to the file at that revision. Both had drifted: neither row had been updated since the initial open-source seed, seven Ghostty bumps earlier. Note that the Ghostty SHA recorded before that fix was never a committed gitlink of this repository at all — it named an upstream source revision, so this column now means the submodule pin specifically.

The GhosttyKit rows are different from ordinary source dependencies: each is
present in the statically linked ReleaseFast archive at the recorded Ghostty
pin. `script/ghostty-third-party-components.tsv` records the audit provenance,
a representative archive member for every component, and a digest of the full
sorted member inventory. `script/check_ghostty_third_party_licenses.sh` makes a
Ghostty pin or archive-composition change fail until that binary audit and these
license copies are refreshed. Dependencies declared by Ghostty but absent from
the macOS archive are intentionally not listed here.

### Refreshing the GhosttyKit audit

After changing the Ghostty pin, build its ReleaseFast artifact and confirm the
artifact stamps name the expected source and toolchain:

```sh
./script/check_ghostty_license_pins.sh
AWESOMUX_GHOSTTY_OPTIMIZE=ReleaseFast \
  AWESOMUX_GHOSTTY_REQUIRE_PIN_MATCH=1 \
  ./script/ensure_ghostty_artifacts.sh
head -n 1 .build/ghostty/.built-from-sha .build/ghostty/.built-zig-version
```

Generate the complete sorted inventory without deduplicating same-named
objects, then update the count and digest in the manifest:

```sh
LIB=.build/ghostty/GhosttyKit.xcframework/macos-arm64/libghostty-fat.a
members_file="$(mktemp -t awesomux-ghostty-members)"
xcrun ar t "$LIB" | LC_ALL=C sort > "$members_file"
wc -l "$members_file"
shasum -a 256 "$members_file"
```

Do not update only the digest. Review every added or removed member, map it to
the producing archive and Ghostty's exact pinned package source, and refresh
the component row, license copies, bundle staging, About actions, and notices
together. Finish with `./script/check_ghostty_third_party_licenses.sh` before
the full preflight.

The z2d row covers Zig rasterization code compiled into `ghostty_zcu.o`. Its
MPL-2.0 terms and upstream notices are bundled unchanged. `z2d/SOURCE.txt` links
the exact unmodified source and archive used by this pin.

The ReleaseFast archive at the Ghostty pin above was rebuilt with Zig 0.17.1.
Its 277 members match the inventory recorded in the manifest. Bundled notices
were checked against the pinned package sources and compiler license. This
records archive contents and licensing; it does not establish runtime behavior.
