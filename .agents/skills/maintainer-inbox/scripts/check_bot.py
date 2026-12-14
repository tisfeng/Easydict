"""Verify GitHub App credentials without posting a comment or printing secrets."""
import comment_bot
import inbox


def main():
    token = comment_bot.installation_token(inbox.api, inbox.ROOT)
    repo = inbox.api("repos/" + inbox.REPO, bearer=token)
    if repo["full_name"] != inbox.REPO:
        raise ValueError("Unexpected repository")
    print(f"{comment_bot.SLUG}: {inbox.REPO} installation verified, issues=write")


if __name__ == "__main__":
    main()
