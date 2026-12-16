"""Verify GitHub App credentials without posting a comment or printing secrets."""
import comment_bot
import inbox


def main():
    for kind, permission in comment_bot.COMMENT_PERMISSIONS.items():
        token = comment_bot.installation_token(inbox.api, inbox.ROOT, kind)
        repo = inbox.api("repos/" + inbox.REPO, bearer=token)
        if repo["full_name"] != inbox.REPO:
            raise ValueError("Unexpected repository")
        print(f"{comment_bot.SLUG}: {inbox.REPO} installation verified, {permission}=write")


if __name__ == "__main__":
    main()
