# Icon source

`sidetone/AppIcon.icon` is the Icon Composer package the app target compiles. Its
two layers are vector SVGs:

- `Assets/Background.svg`: the navy field (#151F2F), full canvas.
- `Assets/Waveform.svg`: seven rounded bars (#007FFE, 52 units wide) whose centres
  and lengths were measured from the original artwork, on the same 1254-unit canvas.

`Electric Blue Waveform Icon.png` and `icon.json.original` are the original raster
artwork and Icon Composer settings, kept for reference. They are not in the app.
The rebuilt icon renders within 0.33/255 mean absolute difference of the original
at 256 px (no pixel differs by more than 24/255).
