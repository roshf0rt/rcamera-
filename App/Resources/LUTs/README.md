# Bundled LUTs

Xcode copies this directory as a folder. User imports take precedence over bundled files.

| File suffix | Input |
|---|---|
| `.lut` | Photo |
| `.video.lut` | SDR video |
| `.applelog.lut` | Apple Log |
| `.applelog2.lut` | Apple Log 2 |

Photo and SDR video can share a table. JaneSu ships both Log versions. Other looks use a gamut conversion for Apple Log 2. ARRI mixes the two print tables using Crossover.

The 28 video looks come from the RCamera resources in commit `c5e08bf`. The app uses binary RGBA8 tables to avoid parsing text during capture. To rebuild an imported table, run `swift run -c release luttool convert input.cube output.lut`. For sources supplied only in Log, use `swift run -c release luttool sdr input.applelog.cube output.video.lut` on the original cube. This converts SDR to the expected Log input without recovering highlights clipped during capture.

Run `swift run -c release luttool profile *.video.lut` for the colour samples used on the cards.
