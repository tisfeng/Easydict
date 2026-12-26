---
title: "Contributing to Easydict"
---

## How to contribute

Everyone can open issues, join discussions, and review pull requests in the language they’re most comfortable with. Our translation bot helps us understand each other. If you want to submit a pull request, read about [PR invitations](#pr-invitations) first.

## Report a problem

Search existing issues first. For bugs, include your version, steps to reproduce the problem, and relevant logs. Remove personal information before sharing logs. For suggestions, describe when you would use the feature and what you expect it to do.

## Help maintain Easydict

Pick an issue or pull request that interests you. You can help users, reproduce bugs, discuss feature requests, review code, or test changes. Many of these tasks require no coding. You can start without signing up or waiting for an assignment.

The team invites people to become maintainers based on their ongoing contributions and how we work together. We don’t currently accept applications. [Learn how to get involved](https://github.com/tisfeng/Easydict/issues/1475).

## Contributions and credit

A detailed issue is a valuable contribution. Steps that reproduce a bug, a real use case, or a promising solution can help even if you’re unfamiliar with the code.

**If we use your suggestion, we can credit you as a co-author of the relevant commit.** You don’t need to have opened the issue or pull request, or written any code.

For example, you might propose a fix in someone else’s issue or suggest a more natural translation while reviewing a pull request. You can also receive credit if you share details that help us track down and fix a bug.

Sometimes a different implementation fits the existing design better. We’ll explain why and what comes next. If we use your substantive contribution, we’ll offer credit even if the original pull request isn’t merged.

Credit is optional. Let us know in the discussion if you’d prefer to opt out or use a particular public name. We can use your GitHub `noreply` address so you can keep your personal email private.

## PR invitations

With many pull requests awaiting review, [external PRs are temporarily by invitation only](https://github.com/tisfeng/Easydict/issues/1493). This includes documentation, translations, and drafts. Existing PRs are unaffected. People with write access and long-term contributors or bots approved for direct submissions are exempt.

1. Find or open an issue. Describe the use case, your proposed approach, and what you’d like to work on. You can offer to help on someone else’s issue.
2. Wait for a maintainer to invite you and for the bot to confirm before you start. Agreement on a feature, an assignment, or a thumbs-up doesn’t count as an invitation.
3. Open one PR within 30 days of the invitation and include the issue number under “Related Issues & PRs” in the template. The invitation covers only that work. Keep updates in the same PR. All PRs still require review before merging.

The bot closes uninvited PRs and explains why. If you were invited but forgot the issue number, add it to the original PR description. The bot will reopen the PR after verification. If you think there’s been a mistake, comment on the original PR instead of opening another one.

## How we evaluate features

Before development, describe who would benefit, how often they would use the feature, and where existing options fall short. A real example is enough. You don’t need to estimate user numbers.

We prioritize common needs. Even a simple feature for a small audience can affect other users and add maintenance work. We usually decline changes with limited benefits. Try to reuse existing interactions or show controls only where they’re useful. Each new setting adds another choice for users.

## Code contributions

If you’re new to the project or the technology involved, a detailed issue is enough. When you’re invited to submit a PR, follow these guidelines.

- Discuss the goal and approach before coding. Read [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) and the relevant module designs.
- Be prepared to explain each change, debug independently, verify the behavior, and address feedback.
- Keep changes focused. Leave out unrelated edits, local configuration, secrets, and user data.
- We may close pull requests that lack verification, have significant design flaws, add unnecessary complexity, or require extensive rework.

## Working with a coding agent

Contributors are responsible for understanding and verifying the resulting code, matching the project's architecture and requirements, and removing unsupported assumptions or unrelated changes.

### Skills

Shared skills such as `review`, `review-pr`, `submit-pr`, `git-commit`, and `worktree-rebase-merge` are maintained in [tisfeng/skills](https://github.com/tisfeng/skills). See the upstream documentation for what each skill does and how to install and use it. Project-specific rules for Easydict still come from [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md).

## Build the app

Easydict uses Swift Package Manager. We recommend Xcode 27 on an Apple silicon Mac running macOS Tahoe 26.6 or later. In Xcode 26.6, `actool` fails when compiling the app icon.

1. Clone the repository and check out `dev`.
2. Open `Easydict.xcodeproj` in Xcode. Wait for dependencies to resolve using the project’s `Package.resolved`, then select the `Easydict` scheme and build and run.
3. If you often debug text selection or OCR, use local Apple Development signing to avoid permission resets after ad hoc builds. Run `./BuildTools/setup-team.sh` with an optional Team ID, `--adhoc`, or `--uninstall`.

Check the current behavior, call sites, and architectural boundaries before editing.

## Open a pull request

- When submitting through an agent, verify the contributor’s identity and complete the [required confirmations](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/submit-pr.md).
- Use `dev` as the default base unless a maintainer specifies another branch. Open the pull request from a dedicated task branch, not directly from `dev` or `main`. This applies to the pull request source branch only; local commits are not restricted.
- Follow the [branch naming conventions](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/.agents/skills/git-commit/references/branch-naming.md). Use Angular-style commit messages and keep each commit focused.
- Describe the purpose, main changes, scope, and verification. Attach screenshots or recordings for UI changes, and update relevant tests and user docs when behavior changes.

### Linking and closing issues

Use `Refs #123` or an issue URL under “Related Issues & PRs”. Avoid closing keywords such as `Closes`, `Fixes`, or `Resolves` in the PR title, description, and all commit messages. Don’t set up automatic closure in the Development sidebar.

**Leave the issue open after the PR merges.** We’ll label resolved issues `fixed in next release`. Once a stable release includes the change, we’ll automatically notify participants and close the issue.

## Before opening a pull request

For agent-assisted changes, review the final diff carefully before opening the pull request and run the verification in real usage scenarios. At a minimum, cover the reported problem or target scenario, the normal workflow, and the affected edge cases. Agent reviews, automated tests, and CI do not replace real-scenario verification.

State the verification environment, steps, results, and anything you did not verify in the pull request. For documentation-only or other static changes, checking the affected links, formatting, or configuration is enough. Do not describe builds or tests you did not run as passing.

## Review after opening a pull request

Easydict enables Codex Automatic reviews for GitHub pull requests. Once a pull request enters review, Codex reviews it against the applicable [AGENTS.md](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md) rules; you can also request a review with [`@codex review`](https://learn.chatgpt.com/docs/third-party/github).

Triage each comment from Codex and other reviewers:

- Fix valid issues and verify the fix again.
- Do not blindly follow comments that are inaccurate or inapplicable; reply with the reason and provide code, tests, or runtime evidence.
- Continue the discussion when there is disagreement. Do not resolve a thread just to clear the status.
- After updating the code, check CI, conflicts, and remaining comments to make sure no valid review issue is left unanswered or unaddressed.

Automated review is an extra quality check. It does not replace contributor review, tests, branch protection, or the maintainer's final judgment.

## Review timing and priorities

There are few active maintainers and many pull requests waiting for review, so manual review can take a while and no fixed turnaround is promised. While waiting, keep the review moving: inspect the diff yourself, resolve CI failures and conflicts, reply to review comments, and add verification evidence. When you are ready, briefly summarize the progress and ask for another review.

Focused, well-evidenced pull requests are usually handled first, for example:

- A clear fix for a reproducible bug, or a specific, well-explained problem.
- A focused diff with clear code that follows the existing architecture and coding guidelines.
- Automated tests or reliable real-world verification results, with CI passing.
- All review comments addressed, with no valid open question left unanswered or unaddressed.

Being prioritized does not guarantee a merge. Maintainers still make the final decision based on correctness, product direction, compatibility, and maintenance cost.

## More resources

- [Localization guide](/docs/localization/)
- [Product and technical design](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/design-docs/README.md)
- [Build and testing](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/build-and-test.md)
- [Coding guidelines](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md)
- [Agent instructions](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/AGENTS.md)
