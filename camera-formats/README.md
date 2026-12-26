# iPhone camera formats

What each iPhone's cameras can really record, as iOS reports it: every camera (each lens, the
multi-lens cameras, front and depth cameras) and every `AVCaptureDevice.Format`, unfiltered.

Apple doesn't publish this. Its [compatibility table](https://developer.apple.com/library/archive/documentation/DeviceInformation/Reference/iOSDeviceCompatibility/Cameras/Cameras.html)
stopped years ago, and Apple's advice is "nothing beats on-device testing". So if you write a camera
app, you either own every iPhone or you guess. This repo collects dumps from real phones so you
don't have to.

**Start with [INDEX.md](INDEX.md)**: one row per camera per phone.

## Why it matters: an example

On an iPhone 13 the multi-lens back camera (`builtInDualWideCamera`, the one that zooms smoothly
from 0.5× to 1×) records at most **4K 30 and HD 60**. Its main lens alone (`builtInWideAngleCamera`)
records **4K 60 and HD 240**. An app that only asks the multi-lens camera never offers 4K 60 or
slow motion on that phone. On an iPhone 17 Pro the same gap is at 4K 120. Both are in the data.

## Files

```
data/<model identifier>/ios-<version>.json   one dump per phone and iOS version
INDEX.md                                     summary table
tools/CameraFormatDump.swift                 the code that makes a dump (AVFoundation only)
```

Each dump (`schema: iphone-camera-formats/1`):

| Field | Meaning |
|---|---|
| `device.model_identifier` | e.g. `iPhone14,5`; `model_name` (e.g. `iPhone 13`) when known |
| `device.system` | iOS version |
| `cameras[]` | `device_type` (Swift name, e.g. `builtInTripleCamera`), `position`, `virtual`, `constituents` and `switch_over_zoom_factors` for multi-lens cameras, zoom range, `lens_aperture`, torch, flash |
| `cameras[].formats[]` | `width`, `height`, `pixel_format` (FourCC, `420v` 8-bit, `x420` 10-bit, …), `fps_ranges`, `color_spaces` (`sRGB`, `P3_D65`, `HLG_BT2020`, `AppleLog`, `AppleLog2`), `video_hdr`, `binned`, `fov`, zoom limits, `iso`, `exposure_seconds`, `autofocus`, `max_photo_dimensions`, photo quality, `stabilization` modes, `multicam`, `center_stage`, depth formats |

The array order of `formats` is the order iOS lists them (`device.formats`).

No personal data: no phone name, serial number or UDID, only the model identifier and iOS version.

## Add your phone

1. Add [`tools/CameraFormatDump.swift`](tools/CameraFormatDump.swift) to any iOS app (it only uses AVFoundation).
2. Run on the phone:
   ```swift
   let json = try JSONSerialization.data(withJSONObject: CameraFormatDump.make(appVersion: "MyApp 1.0"),
                                         options: [.prettyPrinted, .sortedKeys])
   ```
3. Open a pull request adding it as `data/<model identifier>/ios-<version>.json` (add `"model_name"` under `device` if you like). Or open an issue with the file attached.

Phones and iOS versions not yet here are the most useful. The same phone on a new iOS version is
useful too: formats do change between releases.

## Where the dumps come from

They come from real phones, from the hardware test runs of the camera app we're building. Every
run saves a fresh dump, so new phones and iOS versions get added as we test on them.

## Licence

[CC0 1.0](LICENSE): public domain. Use the data and the code for anything, no attribution needed.
