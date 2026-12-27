# Connect a Claude subscription

1. Sign in to Paid as an account owner or admin.
2. Open **Operations → Runner Logins → Claude Code** and name the credential.
3. Click **Start Login**. The button and progress indicator show that sign-in is
   starting; the page continues automatically when ready.
4. Click **Open Claude sign-in**. Use **Copy URL** if you need another browser.
5. Complete Claude's sign-in in that tab, then enter the returned code in Paid.
   Keep authorization codes and tokens out of chat, issues, and logs.
6. Paid shows confirmation progress, then returns to Credentials or the page
   where you started. A success message means the managed credential was saved.

The existing Claude subscription runner automatically selects an active managed
credential from the project's account. No API key or host-login copy is needed.
Use **Test Runner** to verify that execution reports **managed** authentication;
a working host login alone does not prove this path.

If sign-in fails or expires, use **Start a new login**. Old URLs and authorization
codes belong to their original live session. Interrupted sessions need a fresh
login after a web-process restart.

See the [acceptance record](../experiments/subscription-runner-acceptance-2026-11-29.md)
for the completed browser walkthrough and remaining execution checks.
