# Use Apple Translate in Easydict

Add or enable Apple Translate in Settings → Services, then choose how to translate.

- **macOS 15 or later** supports offline translation or a Shortcut.
- **macOS 13/14** requires the Shortcut.

## macOS 15 and later: offline translation

1. Select Apple Translate in the service list.
2. Enable Apple Offline Translation in its settings. Use the **manage downloaded languages** link
   in the description to open translation language settings and download the languages you need.
3. Test with a source and target language supported by the system.

Apple offline translation is disabled by default. Language coverage and downloaded language packs
are managed by the current macOS version. The system may ask for a language download or return an
error if a pack is missing. If offline translation fails, Easydict does not automatically switch to the Shortcut.

### Keep using other services when macOS asks you to download a language

To translate without downloading a language pack, open **Settings → Services**. If you see a
window picker above the service list, choose the type of window that showed the prompt. Turn off
the switch next to **Apple Translate** and leave another translation service enabled. Run the
query again in the window that showed the prompt. Each window type has its own service switches.

When the required languages are installed, you can turn the service back on for that window.
To use the Shortcut instead, install it using the steps below. Select **Apple Translate** in the
service list and turn off **Apple Offline Translation** in its settings. Then turn the switch
next to **Apple Translate** back on for that window.

## Use the Shortcut

On macOS 13/14 or when offline translation is off, open
[Easydict-Translate-V1.2.0](https://www.icloud.com/shortcuts/776f8a1d8e43471885e8a505eb9a9deb)
with Safari:

1. Choose Get Shortcut.
2. Allow Safari to open the Shortcuts app.
3. Choose Add Shortcut.
4. Confirm that its name is `Easydict-Translate-V1.2.0`.

Do not rename the Shortcut or change its actions. Easydict invokes it by its expected name. On the
first run, macOS may ask for Automation permission to let Easydict control Shortcuts; allow it.

## Troubleshooting

- **The Shortcut cannot be found**: verify the exact name `Easydict-Translate-V1.2.0` and run it
  once in the Shortcuts app.
- **Offline translation returns no result**: verify that you use macOS 15+, enabled the Easydict
  setting, and downloaded the required languages.
- **The call is denied**: check Easydict under System Settings → Privacy & Security → Automation.
- **A language is unavailable**: Apple controls the system language coverage; use another Easydict
  service when necessary.
