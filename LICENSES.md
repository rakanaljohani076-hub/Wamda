# Open-source licenses — ومضة | Wamda

Wamda's remux player is built on **AetherEngine**, pinned to the exact tag
**7.86.0**: https://github.com/superuser404notfound/AetherEngine/releases/tag/7.86.0

Per AetherEngine's licensing guide
(https://github.com/superuser404notfound/AetherEngine/blob/7.86.0/docs/licensing.md):

| Component | License | How it reaches the app | Obligation |
|---|---|---|---|
| AetherEngine | LGPL-3.0 with App Store / DRM exception | Statically linked via SwiftPM | Point to the exact tag built against (above); publish any changes to the engine itself under LGPL. Wamda does not modify the engine. |
| FFmpeg (libavcodec, libavformat, libavutil, libswresample, libswscale, libavfilter) | LGPL-2.1-or-later | Dynamic frameworks (`AetherLib*`) from [FFmpegBuild](https://github.com/superuser404notfound/FFmpegBuild) | Keep them dynamically embedded in `Wamda.app/Frameworks/` (do not merge into the app binary); ship license texts; link the build's source. |
| dav1d | BSD-2-Clause | Inside FFmpegBuild frameworks | Notice |
| zimg | WTFPL | Inside FFmpegBuild frameworks | Notice |
| libzvbi | LGPL-2.0-or-later (its `ure.c` MIT) | Inside FFmpegBuild frameworks | License text |
| libdovi (`dolby_vision` crate from dovi_tool) | MIT (dual MIT OR Apache-2.0, used as MIT), Copyright (c) quietvoid and contributors | Static library via [LibDovi](https://github.com/superuser404notfound/LibDovi) | Copyright notice (this file + in-app About section) |
| Anime4K (line-art scaler kernels) | MIT, Copyright (c) 2019–2021 bloc97 | Compiled into AetherEngine | Copyright notice (this file + in-app About section) |

Not included: LibTrueHD / DTS:X height rendering and the Dolby Vision
dual-layer composer are **not** enabled (their package traits are off), so
no LibTrueHD Apache-2.0 `NOTICE` obligation applies to this build. If those
traits are ever enabled, revisit this file first — they may also need
third-party patent licences, which are the integrator's responsibility.

FFmpegBuild's `LICENSES/` folder is the canonical set of license texts to
reproduce: https://github.com/superuser404notfound/FFmpegBuild/tree/main/LICENSES

This is a personal, sideloaded build (unsigned IPA signed by the owner with
Signulous), not an App Store distribution; the attributions above are kept
regardless.

## Readex Pro font

Bundled app font (Light/Regular/Medium/SemiBold/Bold), from Google Fonts.
Copyright 2018 The Readex Pro Project Authors, licensed under the SIL
Open Font License 1.1; full text in `Assets/Fonts/OFL.txt` (also copied
into the app bundle as `ReadexPro-OFL.txt`).

## Intro sting

"Horror Cinematic Logo (Version 2)" by AleXZavesa, from Pixabay
(https://pixabay.com/sound-effects/film-special-effects-horror-cinematic-logo-version-2-500075/),
free for use under the Pixabay Content License.
