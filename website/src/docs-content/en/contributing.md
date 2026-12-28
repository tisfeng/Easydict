---
title: "Contributing to Easydict"
---

Join the discussion in any language. Our translation bot helps everyone follow along. You can reproduce bugs or test changes without writing code. Before opening a pull request, check [PR invitations](#pr-invitations).

- **Report a problem.** Search existing issues first. Include your app version, steps to reproduce the bug, and relevant logs with personal data removed. For suggestions, describe your use case and expected outcome.
- **Help maintain Easydict.** Join any issue discussion or review a PR without signing up. We [invite maintainers](https://github.com/tisfeng/Easydict/issues/1475) based on sustained contributions and collaboration. We don’t currently accept applications.
- **Get credit.** If we use your suggestion, bug analysis, or code, we’ll list you as a co-author of the relevant commit, even if we don’t merge your original PR.

## PR invitations

[External PRs are temporarily by invitation only](https://github.com/tisfeng/Easydict/issues/1493), including documentation, translations, and drafts. Existing PRs are unaffected. People with write access and long-term contributors or bots approved for direct submissions are exempt.

1. Find or open an issue. Describe your use case, proposed approach, and what you’d like to work on.
2. **Wait for a maintainer’s invitation and the bot’s confirmation before starting.** Agreement, an assignment, or a thumbs-up doesn’t count.
3. Open one PR for the invited work within 30 days of the invitation. Include `Refs #123` or the issue URL under “Related Issues & PRs”. Update the same PR. Review is still required.

The bot closes uninvited PRs and explains why. If you forgot to link the invitation issue, edit the original description. The bot will reopen the PR after verification. Report mistakes on the original PR instead of opening another.

## How we evaluate features

Give a real example in the issue. Tell us who benefits, how often they’d use the feature, and where existing options fall short. No user count is needed.

We prioritize common needs and usually decline features with limited benefits, even simple ones. Consider maintenance costs and the impact on other users. Reuse existing interactions or show controls only when relevant to avoid adding unnecessary settings.

## Build the app

We recommend Xcode 27 on an Apple silicon Mac running macOS Tahoe 26.6 or later. In Xcode 26.6, `actool` fails to compile the app icon.

1. Clone the repository and check out `dev`. Read [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) and the [relevant designs](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/design-docs/README.md). Check the current behavior and call sites.
2. Open `Easydict.xcodeproj` in Xcode. Once Swift Package Manager resolves dependencies from `Package.resolved`, select the `Easydict` scheme and run the app.
3. If you often debug text selection or OCR, run `./BuildTools/setup-team.sh` to set up local Apple Development signing and avoid permission resets on ad hoc rebuilds. It accepts a Team ID, `--adhoc`, or `--uninstall`.

## Before opening a pull request

- **Review the final diff.** Be ready to explain and debug every change, including agent-generated code. Exclude unrelated edits, local configuration, secrets, and user data. Update tests and user docs when behavior changes.
- **Verify actual behavior.** Use the normal entry point to check the target scenario, typical workflow, and key edge cases. Agent reviews, tests, and CI cannot replace hands-on verification. For static changes such as documentation, check relevant links, formatting, or configuration.
- **Record your results.** Describe the environment, steps, and results. Explain what you couldn’t verify and why. Before submitting through an agent, verify the contributor’s identity and complete the [required confirmations](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/submit-pr.md).

## Open a pull request

- Follow the [branch naming conventions](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/.agents/skills/git-commit/references/branch-naming.md). Open the PR from a dedicated task branch, never directly from `dev` or `main`. Target `dev` unless a maintainer specifies otherwise. Keep commits focused and use Angular-style messages.
- Follow the [PR template](https://github.com/tisfeng/Easydict/blob/dev/.github/pull_request_template.md) to describe the purpose, changes, impact, and verification. Where applicable, show real input and results. For existing UI, include side-by-side before and after screenshots.
- **Leave issues open after merge.** Avoid closing keywords such as `Closes`, `Fixes`, and `Resolves` in PR titles, descriptions, and commit messages. Don’t set up automatic closure in the Development sidebar. We label resolved issues `fixed in next release`, then automatically notify participants and close the issues when the change ships in a stable release.

## After submission

Address each comment from Codex and other reviewers. Fix and retest valid issues. If you disagree, share evidence and keep the thread open for discussion. After updates, check CI, conflicts, and open comments. Recheck demos and manual steps before requesting another review.

Review times vary. We prioritize focused, well-tested PRs and may close those with missing verification, serious design flaws, or extensive rework. Maintainers weigh correctness, product direction, compatibility, and maintenance costs before merging.

---

[Localization](/docs/localization/) · [Build and testing](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/build-and-test.md) · [Coding guidelines](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md) · [Agent skills](https://github.com/tisfeng/skills)
