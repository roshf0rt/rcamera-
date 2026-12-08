# RWater: autofocus, glass ports and LiDAR

Checked 2026-12-08. Goal: continuous automatic focus through a housing, with manual focus only as an explicit fallback.

## What the sources establish

- Apple's [Focus API catalogue](https://developer.apple.com/documentation/avfoundation/capture-device-focus) documents continuous autofocus, autofocus range restriction, focus points, and locking the lens position. It does not document a control for turning off LiDAR-assisted autofocus.
- [`isVirtualDevice`](https://developer.apple.com/documentation/avfoundation/avcapturedevice/isvirtualdevice) identifies a camera assembled from multiple physical devices. Selecting a physical wide camera prevents virtual-camera lens handover; this property does **not** establish that the camera's autofocus stops using LiDAR.
- Apple's [LiDAR depth capture sample](https://developer.apple.com/documentation/avfoundation/capturing-depth-using-the-lidar-camera) describes requesting depth streams and photo depth data. Not requesting these streams does not prove that the system's internal autofocus ignores LiDAR.
- [Gadget Hacks, 2024](https://apple.gadgethacks.com/how-to/youre-using-lidar-your-iphone-and-ipad-and-you-dont-even-know-0385523/) describes LiDAR autofocus problems around glass, windows and water. This is a secondary explanation, not a controlled housing test.
- [Michael L. Weasner's optical test](https://www.weasner.com/co/articles/iPhone_LiDAR.html), first published in 2021 and updated in 2023 for an iPhone 15 Pro Max, documents LiDAR light reflected from telescope eyepiece glass into the camera. An opaque cover removed those reflections. This is direct evidence of optical blocking, **not** a test of underwater autofocus, laser power-down, or iOS rejecting all covered-sensor distance readings.

## What cannot be promised

Covering the sensor blocks the optical path if the material is opaque at the sensor's infrared wavelength. It is not a documented software off switch. It does not prove that iOS powers down the laser or that every phone/iOS/housing combination will switch cleanly to image-based autofocus. A material that looks black in visible light is not necessarily opaque in near infrared. Cover only the LiDAR window, leaving camera lenses and flash unobstructed.

An underwater housing also introduces refraction, reflections and possible condensation. Low scene contrast or turbidity can cause autofocus trouble independently of LiDAR. Covering the sensor cannot fix all these causes.

## RWater behaviour

- Continuous autofocus is selected explicitly when a camera/format is configured, unless the user requested manual focus or an AE/AF lock. Normal capture uses the virtual multi-lens camera for native handoffs; a capability gap or manual focus selects a physical camera. Neither path establishes a LiDAR-off state.
- A manually selected lens position is retained in the controller and restored before queued capture is allowed; releasing the AE/AF lock respects that preference.
- Autofocus has no near/far range restriction by default. Camera selection and disabled face-driven focus are not labelled as LiDAR deactivation.
- RWater does not call private depth/zoom switches. No code change here claims to disable the LiDAR hardware.

## Device check still required

Compare autofocus with and without an infrared-opaque LiDAR cover in the actual housing, under the same lighting and at near and far subject distances, in both photo and video modes. Success means repeatably acquiring and tracking the intended subject through the port. It does not mean the sensor has electrically switched off. iPhone model, iOS version, housing and port matter; none was established from a physical test in this workspace.
