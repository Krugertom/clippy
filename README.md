```
 ██████╗██╗     ██╗██████╗ ██████╗ ██╗   ██╗
██╔════╝██║     ██║██╔══██╗██╔══██╗╚██╗ ██╔╝
██║     ██║     ██║██████╔╝██████╔╝ ╚████╔╝
██║     ██║     ██║██╔═══╝ ██╔═══╝   ╚██╔╝
╚██████╗███████╗██║██║     ██║        ██║
 ╚═════╝╚══════╝╚═╝╚═╝     ╚═╝        ╚═╝
```

a little clipboard manager for your Mac.

hit **⌘1** and a glass bar slides up from the bottom of your screen with everything you've copied — text, links, images, files. click a card and it's pasted right where your cursor was. that's pretty much it.

some other nice things it does:

- make colored tags and save clips to them — tagged stuff sticks around forever
- search everything, just start typing (↩ pastes the top hit, ↓ jumps to the cards)
- shift-click cards to copy several at once, drag cards straight into other apps
- right-click a card to open a link, show a file in Finder, tag it or delete it
- old clips clean themselves up (you pick how long they live)
- pause capturing from the menu bar when you're copying something private (password managers are skipped automatically)
- pick a different shortcut in settings if ⌘1 is taken
- light mode, dark mode, whatever your Mac is doing
- lives quietly in your menu bar, starts on login

## install

```bash
./build.sh install
```

done. press ⌘1.

## the one permission

pasting for you means Clippy has to press ⌘V on your behalf, and macOS wants your OK for that (Accessibility). Clippy never nags: if it isn't allowed yet you get a small **Enable Paste** pill in the bar — click it, flip the switch in System Settings, once. copying always works without it.

the build signs the app with a stable identity, so that switch stays on when you rebuild.

## keys

| | |
|---|---|
| ⌘1 | open / close |
| ← → | move between cards |
| ↩ or ⌘C | paste the selected card |
| ⌘X | paste it and remove it from history |
| ⌘⌫ | delete the selected card |
| esc | back out |

## under the hood

- idle cost is one integer comparison four times a second; nothing else runs
- images are hashed, transcoded and thumbnailed off the main thread and stored as files; huge text goes to disk too, only a preview stays in memory
- no UI exists until you first open the bar, and the window, glass and thumbnails are torn down again after it has been closed for 90 seconds
- history is written atomically with a backup — a damaged file is set aside, never overwritten
- `./build.sh test` runs the self-test and a randomized soak run against a private pasteboard and a temp folder (your clipboard and history aren't touched)
- opening Clippy.app while it's running shows the bar; `Clippy.app/Contents/MacOS/Clippy --toggle` toggles it from a script or launcher

---

built with SwiftUI + Liquid Glass on macOS 26.
