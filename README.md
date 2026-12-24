# OrthoWalk for iPhone

Builds a live orthomosaic of the ground as you walk, for tracing in OpenStreetMap. This is the iOS
version of the [Android app](https://github.com/iandees/orthowalk), and works the same way.

Needs iOS 17. An iPhone with LiDAR (the Pro models) is strongly recommended: without it everything is
assumed to lie flat on the ground, so kerbs, benches and anything else raised will smear.

## Use

1. Tap the pink button and hold the phone out, tilted 30-45° forward of straight down.
2. Walk slowly. The top view tints captured ground (orange = oblique view, green = good view). The
   bottom view is the mosaic itself, heading up; pinch to zoom.
3. Optional: choose a pin type at the bottom left, then tap either view to drop a pin. For distant
   things, step sideways and drag the pin back onto the target in the camera view.
4. **Finish** writes a GeoTIFF (EPSG:3857, 1 cm/px) and pins as GeoJSON. Find them in the Files app
   under On My iPhone > OrthoWalk, or tap **Share files**.
5. **Line up with imagery** shows the map over Esri World Imagery. Drag, twist and pinch until fixed
   things on the ground match, then **Save** to write `-aligned` copies. Loading imagery tells Esri
   the area you are viewing.

## Differences from Android

- **Position source.** Android uses raw GNSS only, to keep positions clean for OSM. iOS has no such
  option: Core Location blends GPS with Wi-Fi and cell positions and doesn't say which it used. The
  app ignores fixes vaguer than 15 m, which drops most that aren't GPS, but that is not a guarantee.
  Lining up with imagery replaces the GPS position altogether.
- **Depth** comes from LiDAR, which reaches about 5 m and weakens in strong sun.
- **Matching photos** at Finish uses `Features.swift` instead of OpenCV. The photos are already laid
  flat at one scale and orientation, so a much simpler matcher finds as many matches as SIFT does.
- The GPU code is Metal instead of OpenGL.

Captures are stored in the same format, so either app's can be reprocessed (see below). They are kept
in `captures/` in the app's folder, and are left out of iCloud backups.

## Build

Open `OrthoWalk.xcodeproj` in Xcode 16 or later, choose your team under Signing & Capabilities, and run
on an iPhone. ARKit does not work in the simulator.

Nearly all the code is in the `OrthoWalkKit` package, and everything outside its `iOS` folder is tested
on the Mac, including the shaders:

    cd OrthoWalkKit
    swift test --parallel

To compile the iOS code too without a phone or the iOS platform installed:

    swift build --triple arm64-apple-ios17.0 --sdk $(xcrun --sdk iphoneos --show-sdk-path) --scratch-path .build/ios

To redo a capture copied from a phone:

    ORTHOWALK_CAPTURE=<capture folder> ORTHOWALK_OUT=<new folder> swift test --filter RedoTests

## License

MIT. See [LICENSE](LICENSE).
