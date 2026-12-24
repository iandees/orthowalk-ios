# TestFlight text

What goes in App Store Connect under TestFlight.

## Beta app description

OrthoWalk builds a live aerial-style map of the ground as you walk, for tracing in OpenStreetMap. Hold
your iPhone tilted forward, walk slowly, and watch the mosaic fill in. Drop pins on things you want to
map, then export a GeoTIFF and GeoJSON.

This is an early beta that has had little testing on real phones. An iPhone with LiDAR (the Pro models)
is strongly recommended.

## What to test

- Does the map come out the right way round, with north where it should be, and not mirrored?
- Are flat things sharp, or smeared and doubled?
- Do pins land where you tapped, and can you drag them?
- After Finish, can you find and share the GeoTIFF and pins?
- Does "Line up with imagery" work, and how far off was your position?

Please send screenshots and say which iPhone you used.

## Review notes

No account or sign-in is needed. The app needs a physical iPhone and works best outdoors, for a GPS
fix. Allow camera and location access, tap the pink button, hold the phone tilted 30-45 degrees
forward of straight down and walk a few metres, then tap Finish. "Line up with imagery" loads Esri
World Imagery tiles.

## Other fields

- Privacy policy URL: https://github.com/iandees/orthowalk-ios/blob/main/PRIVACY.md
- Marketing URL: https://github.com/iandees/orthowalk-ios
- Sign-in required: no
