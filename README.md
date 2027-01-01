# Wall Radar

An iPhone app that looks for signs of movement in the next room and keeps a log of them. It answers two questions: "Did something move
behind this wall?" and "When did I last hear or see my pet?" Turkish and English, iOS 26 or later. No account, no server, and no sound or
picture is recorded. Inside the app the name is Duvar, Turkish for "wall".

![Live reading, room scan, log and tools](docs/overview.png)

The pictures are from the built-in demo, which runs on made-up data and says so on every screen.

It was built with an AI-directed workflow: I set the goal, the honesty rules and the review process, and directed coding agents through
implementation, an audit of every screen and a test for each confirmed finding.

Status: working prototype. The logic is tested against simulated signals. It has not been proven on real walls yet.

## What it cannot do

- A phone cannot see through a wall. It measures signs that come from the other side: vibration, sound, and Bluetooth signals that waver.
- It does not notice somebody who keeps still, and it never says that a home is empty.
- Not every wall carries steps. The wall check finds out for one spot. Until it is passed, silence there does not count as "Quiet".
- Without a camera it cannot tell a person from a pet. It knows a pet only by its meow or bark.
- Guard mode is not a certified alarm. It tells no other phone, and it stops when the app is closed or the battery is empty.
- Detection numbers come from simulated signals. They still have to be checked on real walls with a real phone.

## The ways to measure

| Way | Uses | Good for |
|---|---|---|
| Lean on wall | accelerometer, microphone | steps, knocks, meows and barks next door |
| Radio | signal strength of chosen Bluetooth devices | movement between the phone and a device; indirect and slow |
| Second phone | camera of an old iPhone in the room, over the home network | people, cats and dogs, with their place |
| X-ray | LiDAR and camera | drawing a room that was scanned earlier over the wall; not live |
| Sonar | speaker and microphone, tones of 17 to 19 kHz | movement in the same room or through an open door; most adults do not hear the tones, cats and dogs do |

Fusion puts them together into one reading: Movement, Quiet, Not sure or No reading. The demo runs on made-up data and is always labelled.

![What a reading is based on, wall sensor, guard mode and alert](docs/overview-2.png)

## Structure

- `App/`: the shell. `Model/AppModel.swift` holds everything together, `Model/GuardController.swift` runs guard mode, `Views/` has the three tabs (Live, Log, Tools).
- `Packages/RadarKit`: shared contracts, fusion, log, pets, wall checks, motion and audio access, languages, demo story.
- `Packages/Contact`, `Radio`, `Link`, `Xray`, `Sonar`: one way each. `*Core` is pure logic and runs on the Mac, `*UI` has the hardware and the screens.
- `Tests/`: app tests, for the simulator.
- `docs/screens`: pictures of the screens in English (`demo-` for the demo).

Every text is written in both languages in one place: `L("tr", "en")` when it is shown now, `Phrase("tr", "en")` when it is stored.

## Build and test

Needs Xcode with the iOS 26 SDK or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). The Xcode project is generated and not in git.

```sh
xcodegen
xcodebuild -project WallRadar.xcodeproj -scheme WallRadar -destination 'generic/platform=iOS Simulator' build
xcrun simctl privacy <simulator> revoke microphone com.example.wallradar     # with the app installed, see below
xcodebuild -project WallRadar.xcodeproj -scheme WallRadar -destination 'platform=iOS Simulator,name=<simulator>' test
cd Packages/Contact && swift test -Xswiftc -O     # the same in each package; -O because the signal tests are slow without it
```

The app tests start the real wall sensor. Without microphone access they cannot listen to the room through the Mac, and no question stays on the screen;
with access most of them skip themselves.

The simulator has no motion sensor, LiDAR or Bluetooth, so nothing can be measured there. Use the demo.
While the Mac's screen is locked, four Xray tests that read saved scans fail (`storeReplacesBothFilesTogether` and three about drafts), because of file protection.
They pass in the simulator: `xcodebuild -scheme Xray-Package -destination 'platform=iOS Simulator,name=<simulator>' test`. `ContactUITests` and `XrayUITests` run only there.

## Install on a phone

Set your own team in `project.yml` (`DEVELOPMENT_TEAM`) and change the `com.example` bundle id. Connect an unlocked iPhone, sign in to Xcode with an Apple account, then:

```sh
tools/device.sh                  # the only connected iPhone
tools/device.sh <name or udid>   # a certain one
LAUNCH=1 tools/device.sh         # open the app afterwards
```

## Launch arguments

For pictures and trying things out:

- `-demo`: start the demo. `-demoTime <seconds>`: start its story at that second.
- `-language tr` or `-language en`: for this launch only.
- `-screen <name>`: open a screen, for example `contact`, `diary` or `guard`. All names are in `App/Model/LaunchOptions.swift`.

```sh
xcrun simctl launch booted com.example.wallradar -demo -demoTime 40 -language en -screen home
```

## License

All rights reserved. The source is published for review only.
