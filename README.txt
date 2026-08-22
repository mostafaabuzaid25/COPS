COPS 10-SECOND PRE-LOGIN BOOT

Behavior
--------
1. User opens COPS.
2. The normal login form is initially hidden.
3. The COPS red/blue server mark animates for exactly 10 seconds.
4. A countdown shows:
      Preparing secure login · 10s
      ...
      Preparing secure login · 1s
5. The boot mark fades out.
6. The existing login card fades in and the password field receives focus.
7. Authentication logic is unchanged.

Important
---------
This is a frontend presentation delay only.
Do NOT use Sys.sleep(10) in Shiny/R. Blocking the server for 10 seconds would
delay other sessions and is unnecessary.

The existing server-side password verification and role authorization remain
the source of truth. The delay does not grant access and does not weaken auth.

Files modified
--------------
- app.R
- www/styles.css

Apply
-----
From the repository root:

    git apply cops_prelogin_10s.patch

Then restart/reload the Shiny application.

To validate:
- open a fresh private/incognito browser session
- confirm no password field is visible for the first 10 seconds
- confirm the animated red/blue server mark remains visible during countdown
- confirm login box appears after 10 seconds
- confirm password input automatically receives focus
- confirm Enter still submits login
- confirm failed/successful login behavior is unchanged
