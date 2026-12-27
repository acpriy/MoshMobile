# MoshMobile

A native iOS datamoshing app built with **SwiftUI** and **VideoToolbox**, inspired by the open-source [SuperMosh](https://github.com/supermosh/supermosh.github.io) web editor.

## Features

- **Studio (Edits-style multi-clip timeline)**
  - Projects home screen with persistent local storage (`Documents/projects.json` + `Documents/Media/`).
  - Horizontal timeline with fixed center playhead, ruler, split at playhead, undo/redo, and duplicate/delete controls.
  - Slide-up **Effects** drawer supporting **Normal (Copy)**, **Glide** (pixel melt), **Stretch** (time smear), **Mosh Cut** (strip I-frames), and **Keep Keys**.
  - **Point Effects** frame scrubber to drop Glide, Stretch, or Mosh Cut markers at exact frames.
  - Supports both videos and photos (photos are encoded into 30 H.264 frames so Glide and Stretch work on them too).
  - Exports standard H.264 `.mp4` files with Save to Photos and Share sheet.
- **Live Mosh Camera**
  - Clean raw camera feed by default (no accidental datamoshing before pressing a button).
  - Hold-to-mosh pads: **Glide**, **Stretch**, **Break** (automatically cuts pauses out of the recording), and **Reset** (restores clean live camera).
  - Records live video + microphone audio to `.mp4`.
  - Front/back camera switch.

## Requirements

- Xcode 16+ (tested on Xcode 27.0)
- iOS 17.0+
- Physical iPhone required for **Live Mosh** camera (Studio works in the iOS Simulator).

## Getting Started

1. Open `MoshMobile.xcodeproj` in Xcode.
2. Select your Signing Team under **Signing & Capabilities** if running on a physical iPhone.
3. Press **Run (`⌘R`)**.

## Credits

Datamoshing logic and workflow inspired by [SuperMosh](https://github.com/supermosh/supermosh.github.io) by Nino Filiu.
