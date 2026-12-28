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

In your issue, describe what you’re trying to do and where the current workflow falls short. For example, “I compare dozens of English passages with their translations every day. I’d like to copy both together.”

We prioritize recurring problems that affect many users. We first look for ways to improve existing interactions. For a new button or setting, we weigh the benefit against the impact on other users and the cost of maintenance.

## Build the app

[Build from source](https://github.com/tisfeng/Easydict/blob/dev/docs/agents/build-and-test.md#build-from-source) · [Project guidelines](https://github.com/tisfeng/Easydict/blob/dev/AGENTS.md) · [Design docs](https://github.com/tisfeng/Easydict/blob/dev/docs/design-docs/README.md)

## Before opening a pull request

Make sure you understand every change, including agent-generated code. Test the target scenario, normal workflow, and key edge cases through the usual user interface. For documentation changes, check links and formatting.

- **Manually.** Open a PR from a dedicated branch. The default target is `dev`. Use the [PR template](https://github.com/tisfeng/Easydict/blob/dev/.github/pull_request_template.md) to describe your changes and verification results.
- **With an agent.** Complete the [required confirmations](https://github.com/tisfeng/Easydict/blob/dev/docs/agents/submit-pr.md) before using [`submit-pr`](https://github.com/tisfeng/Easydict/blob/dev/.agents/skills/submit-pr/SKILL.md) to create or update a PR.

Follow up on review comments and retest fixes. Leave the issue open after merge. It closes automatically when the change ships in a stable release.

---

[Localization](/docs/localization/) · [Coding guidelines](https://github.com/tisfeng/Easydict/blob/93d8984f4f626001cba37ccfa9f890de0189e80f/docs/agents/coding-guidelines.md) · [Agent skills](https://github.com/tisfeng/skills)
