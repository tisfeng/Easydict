using terms from application "Mail"
    on perform mail action with messages incoming for rule matchedRule
        set supportDir to (POSIX path of (path to home folder)) & "Library/Application Support/Easydict-Maintainer/"
        set projectAccount to paragraph 1 of (read (POSIX file (supportDir & "mail-account")) as «class utf8»)
        set runner to "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin /usr/bin/python3 " & quoted form of (supportDir & "inbox.py")
        set errorLog to quoted form of (supportDir & "mail-errors.log")
        set queued to false
        repeat with msg in incoming
            tell application "Mail"
                set addresses to email addresses of account of mailbox of msg
                set delivery to message id of msg
                set sourceAddress to sender of msg
                set topic to subject of msg
            end tell
            if projectAccount is in addresses and delivery is not missing value then
                try
                    do shell script runner & " mail-event -- " & quoted form of delivery & " " & quoted form of sourceAddress & " " & quoted form of topic
                    set queued to true
                on error errorText
                    do shell script "umask 077; /bin/echo " & quoted form of ((current date as text) & " mail-event: " & errorText) & " >>" & errorLog
                end try
            end if
        end repeat
        if queued then
            do shell script "umask 077; " & runner & " mail-drain </dev/null >/dev/null 2>>" & errorLog & " &"
        end if
    end perform mail action with messages
end using terms from
