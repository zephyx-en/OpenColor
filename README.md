# OpenColor

A small macOS color picker that lives in your menu bar. Pick any color on your screen, or hold a real object
against your MacBook and measure its color with the light sensor. The camera stays off.

<img width="1280" height="640" alt="cover-1280x640 (2)" src="https://github.com/user-attachments/assets/56e6107e-0d86-472d-89d7-9130a515af34" />


## Download

[Download SOURCE-DOWNLOAD.zip](https://github.com/zephyx-en/OpenColor/archive/refs/heads/main.zip)

This ZIP contains the source project. To build OpenColor, unzip it and follow the installation steps below.

## Features

- Live screen inspector: a magnifier and color codes follow your pointer, click to save
  (macOS 14 or later, needs Screen Recording permission; a basic eyedropper works without it)
- Measure physical objects with the light sensor
- Copy as HEX, RGB, HSL, HSB, CMYK, OKLCH, SwiftUI, UIKit or AppKit
- A menu bar panel that wears your current color, with one-click formats and a strip of recent colors
- Saved colors, kept on your Mac
- A heads-up when a new release is out
- A short first-launch introduction for permission and calibration
- White calibration, required once before measuring objects
- Animated start window and Liquid Glass icon

## Install

There exists one of two methods. 

1. 
```sh
git clone https://github.com/zephyx-en/OpenColor.git
cd OpenColor
sh make-app.sh
```

This builds the app on your Mac and puts it in Applications. 

2.
You could also use another method after downloading the source file. You type "sh " (leave a space left over on purpose) and dragging make-app.sh after sh. Here is what it should look like:

```
sh /Users/yourname/Downloads/OpenColor-main/make-app.sh
```
This builds the app and puts it into your application folder. This is the method I used when downloading the finished OpenColor v1 version.

## Update

In the folder you cloned:

```sh
git pull
sh make-app.sh
```
You could also update it via the app.
macOS will ask for Screen Recording permission again after a rebuild. If you downloaded a ZIP instead, get the new one from [Releases](https://github.com/zephyx-en/OpenColor/releases) and run `sh make-app.sh` in it.

## Requirements

- MacBook with True Tone (MacBook Pro 2018 or later, MacBook Air 2019 or later), lid open at launch
- macOS 12 or later
- Apple's Command Line Tools. Xcode 26 or later for the Liquid Glass icon

## Good to know

- OpenColor checks GitHub once a day for a new release. It sends none of your colors or screen content.
- The inspector takes one still of your screen while you pick. It stays in memory and is never saved or sent.
- Measuring reads the sensor through private, undocumented Apple APIs, so a macOS update could break it.
- The app can't be distributed on the Mac App Store.
- Measured colors are estimates. Shiny, curved or very dark objects read poorly. Screen picking is exact to the pixel, converted to sRGB.
- This app is NOT notarized or signed by Apple for the current moment.

## Credits

OpenColor is based on [nocamera](https://github.com/os6/nocamera) by [Cody Collier](https://github.com/os6), used under the MIT license. The light-sensor measuring method and the measuring screen come from his work. OpenColor adds the app bundle, start window, menu bar, screen picker, color formats, saved colors, calibration flow, live inspector and a new icon. 

## How it was made

I came up with OpenColor's direction, made the design decisions and tested it on my MacBook.
Much of the code was written with Claude, Anthropic's AI, building on Cody Collier's nocamera.  

## License

MIT. See [LICENSE](LICENSE).
