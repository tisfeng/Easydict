---
title: "Help translate Easydict"
---

Easydict uses Xcode string catalogs for its interface text. Follow the [build instructions](/docs/contributing/#build-the-app) to set up Xcode and run the project from the `dev` branch.

## Add a language

1. Open `Easydict/App/Localizable.xcstrings` in Xcode and click `+` to add your language. If it is missing, choose `More Languages` at the bottom of the menu.
2. Translate the interface text. Add the same language to `Easydict/App/InfoPlist.xcstrings` and translate the app metadata and permission descriptions.

## Preview your translations

1. Click Easydict in the Xcode toolbar and choose `Edit Scheme…`.
2. Go to `Run → Options` and select your language under `App Language`.
3. Close the settings window and press `⌘R` to check your translations in Easydict.

## Submit your translations

Push your changes to GitHub and [open a pull request](https://docs.github.com/en/pull-requests) targeting `dev`.

## Additional Resources

- [Localization - Apple Developer](https://developer.apple.com/documentation/Xcode/localization)
- [Localizing and varying text with a string catalog - Apple Developer](https://developer.apple.com/documentation/xcode/localizing-and-varying-text-with-a-string-catalog)
- [Discover String Catalogs - WWDC23 Videos](https://developer.apple.com/videos/play/wwdc2023/10155)
- [Apple Localization Glossaries](https://applelocalization.com)
- [Sample Pull Request for Easydict](https://github.com/tisfeng/Easydict/pull/668)
