# AnyVolume

A small macOS volume control for outputs where the normal volume slider is greyed out, such as many monitors.

AnyVolume picks a method for the current output:

| Output | Method |
|---|---|
| Has a macOS volume control | The normal macOS volume |
| Monitor that accepts DDC/CI commands (Apple silicon only) | The monitor's own volume, over the display cable |
| Anything else | **Use Software Volume**, which makes the sound quieter before it is sent out |

## Shortcuts

| Keys | Action |
|---|---|
| ⌃⌥⌘↑ | Louder |
| ⌃⌥⌘↓ | Quieter |
| ⌃⌥⌘M | Mute or unmute |

To use the keyboard's own volume keys with a monitor, choose **Outputs & Options… → Turn On Volume Keys…** and allow AnyVolume under Accessibility.

## Requirements

- macOS 13 or later, Apple silicon or Intel
- Software Volume needs macOS 14.2 or later and the audio recording permission. Sound is processed in memory and never saved or sent anywhere.

## Build

Needs Xcode.

```sh
./build.sh
```

This creates `AnyVolume.app`, signed only for local use. It is not notarized, so on another Mac you have to allow it in **System Settings → Privacy & Security → Open Anyway**. macOS may ask for permissions again after each rebuild.

## Command line

```sh
AnyVolume.app/Contents/MacOS/AnyVolume --status
AnyVolume.app/Contents/MacOS/AnyVolume --set 30
AnyVolume.app/Contents/MacOS/AnyVolume --set 30 --device "DELL S3225QC"
```

## Known limits

- Tested on one Mac mini (M4) with a Dell S3225QC. The Intel version builds but has not been run on an Intel Mac.
- Some TVs, docks, adapters and HDMI connections block monitor commands. Use Software Volume there.
- With two identical monitors, AnyVolume can't tell them apart and won't send commands to either.
- Monitor control uses private macOS calls, so a macOS update could break it.

## License

[MIT](LICENSE)
