# Xcode Build & Test

Use the CoreBar to build a project, run tests, and open the results on the paired Mac. Deckhand also provides controls for launching and capturing an existing macOS app build.

## Set up the companion

1. Install a full copy of Xcode on the Mac and open it once to finish setup. Deckhand uses the selected Xcode installation, or tries `/Applications/Xcode.app` when Command Line Tools are selected.
2. In Deckhand, pair your CoreBar and enable its debug bridge. Open **Apps → Xcode Build & Test** and click **Install**. If Deckhand says this build has no copy of the app, see the [companion build instructions](../android/DeckhandMonitor/README.md#xcode-build--test).
3. In the same Apps panel, choose an `.xcodeproj` or `.xcworkspace`. Enter the **Scheme** and **Destination**. For a Mac app, use `platform=macOS`. For a simulator, use the `xcodebuild` destination for the installed simulator.
4. If tests use a separate scheme, enter it under **Test scheme**. An empty field uses the build scheme. Use a shared scheme for test-plan discovery. Only configure projects you trust, since Xcode builds can execute project scripts.
5. Open **Xcode Build & Test** on the bar with Deckhand running on the Mac. To put the shortcut on the Deckhand page, turn on **Show on Deckhand page** in Apps and publish from **CoreBar**.

## Build and run tests

| Control | What it does |
| --- | --- |
| **Build** | Builds the configured scheme on the Mac. |
| **Tests** | A short tap runs your selected plan or test. If nothing is selected, it opens **Choose Tests**. A long press opens the picker. |
| **Run Tests** | Runs the selection shown in the picker. |
| **Run All Tests** | Runs all enabled tests across the configured test scheme’s discovered plans for the current destination. Deckhand runs the plans in order and continues after failures. A scheme without explicit plans uses its default test action. |
| **Cancel** | Interrupts the current build or test. In a multi-plan run it also skips any plans that haven’t started. |
| **Open Result** | Opens the latest build log or Xcode result on the Mac. After a multi-plan run it opens the folder with a log and any result bundle for each plan. Results are temporary. |
| **Jump to Error** | Opens the diagnostic source location in Xcode when the log includes one. |
| **Projects** | Switches among recently used project, scheme, and destination combinations. |

In **Choose Tests**, tap a plan to select the whole plan. Hold a plan to list its enabled individual tests. Tap an individual test to select it, then use **Run Tests** or close the picker and short-tap **Tests**. The selection appears below the destination. If an individual selection is unavailable after restarting Deckhand, hold its plan again to refresh the list.

The status panel shows the date and time a build or test run finished, alongside its duration.

If plans are missing, check that you entered the test scheme rather than an app-only scheme. Deckhand discovers plans from the shared scheme file in the selected project or workspace. For a workspace with a scheme stored in a member project, try selecting that project if it can build and test independently. **Run All Tests** respects Xcode’s enabled tests and the configured destination.

## Run and capture a Mac app

- **Run** opens an existing macOS app build. Start with **Build** if Deckhand cannot find an already built app.
- **Stop** and **Relaunch** control the running instance of the selected build. A successful Run or Relaunch shows **Run executed** and the app’s launch date and time.
- **Screenshot** saves the visible app window to `~/Pictures/Deckhand Screenshots`. Enable **Copy screenshots to clipboard** in the Mac app’s Xcode settings to also copy the PNG. If macOS denies capture, grant the Deckhand build access under **System Settings → Privacy & Security → Screen & System Audio Recording**, then reopen Deckhand.
