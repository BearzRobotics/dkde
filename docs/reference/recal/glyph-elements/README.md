# Glyph elements, cropped and transparent

The 13 Photoshop screenshots in `../18339-.../iii/` cut to the 900x900 canvas (Photoshop at
100% zoom, so one screen pixel is one canvas pixel) with the painted checkerboard turned
into real transparency. Each file is black ink with an alpha channel: the alpha is
recovered as `1 - pixel / checker colour` (the checker is 8 px squares of white and grey 204),
so the anti-aliased edges are kept.

Each picture shows one Photoshop group (all of its layers visible at once). The two Day 13
screenshots are the same, so only one is kept.

They are the same shapes as the per-layer exports in `../18339-.../i/` (which are already
transparent) and as the committed font `data/fonts/RosquinGlyphs.ttf`: a rebuild from them
reproduces the font (`scripts/build-rosquin-font.py`). They are here for when the author sends
changed elements: crop and de-checker the new screenshots the same way.
