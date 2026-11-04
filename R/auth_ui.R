# =============================================================================
# auth_ui.R — Shiny UI pieces for the new COPS auth system
# =============================================================================

#' Hidden session-token input and localStorage reader/writer.
#' Placed outside the login overlay so the browser can send a stored token
#' before the login UI is rendered.
cops_auth_token_ui <- function() {
  tagList(
    div(style = "display:none;", textInput("cops_session_token", "", value = "")),
    tags$script(HTML("
      (function() {
        var setToken = function(t, force) {
          // Use an explicit sentinel for an empty localStorage result. The
          // hidden input also starts empty, so another empty string can be
          // coalesced and leave the server waiting for its fallback timer.
          var value = t || '__COPS_NO_SESSION__';
          if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
            // Normal priority dedups against the last-sent value — safe for
            // the sessioninitialized fallback where the token usually already
            // rode the init message.  Handlers pass force to re-fire on
            // identical values (e.g. re-login with the same token).
            if (force) Shiny.setInputValue('cops_session_token', value, {priority: 'event'});
            else Shiny.setInputValue('cops_session_token', value);
          } else {
            $('#cops_session_token').val(value).trigger('input');
          }
        };
        Shiny.addCustomMessageHandler('cops_auth_token', function(message) {
          if (message && message.token) {
            localStorage.setItem('cops_session_token', message.token);
            setToken(message.token, true);
          }
        });
        Shiny.addCustomMessageHandler('cops_auth_clear', function(message) {
          localStorage.removeItem('cops_session_token');
          setToken('', true);
        });
        // Full page reload (e.g. after the setup wizard completes so the
        // login flow starts cleanly).  Relative-safe: reload() reuses the
        // current origin + path, including reverse-proxy base paths.
        Shiny.addCustomMessageHandler('cops_reload', function(message) {
          window.location.reload();
        });
        // Full-page navigation (CAS login initiation) and URL cleanup after
        // a CAS callback (strips the ?ticket= parameter so service tickets
        // never persist in history, referers, or copied links).
        Shiny.addCustomMessageHandler('cops_redirect', function(message) {
          if (message && message.url) window.location.href = message.url;
        });
        Shiny.addCustomMessageHandler('cops_clean_url', function(message) {
          try {
            var url = window.location.pathname + window.location.hash;
            window.history.replaceState({}, document.title, url);
          } catch (e) {}
        });
        var setLoginSubmitState = function(pending) {
          var button = document.getElementById('cops_login_btn');
          if (!button) return;
          if (!button.dataset.copsIdleLabel) {
            button.dataset.copsIdleLabel = button.textContent || 'Sign In';
          }
          button.disabled = !!pending;
          button.setAttribute('aria-disabled', pending ? 'true' : 'false');
          button.classList.toggle('cops-login-submit-pending', !!pending);
          button.textContent = pending ? 'Signing In…' : button.dataset.copsIdleLabel;
        };
        $(document)
          .off('click.copsLoginSubmit', '#cops_login_btn')
          .on('click.copsLoginSubmit', '#cops_login_btn', function() {
            // Let Shiny's delegated click handler receive this event before the
            // button becomes disabled, then block duplicate submissions.
            window.setTimeout(function() { setLoginSubmitState(true); }, 0);
          });
        Shiny.addCustomMessageHandler('cops_login_submit_state', function(message) {
          setLoginSubmitState(!!(message && message.pending));
        });
        (function() {
          var t = '';
          try { t = localStorage.getItem('cops_session_token') || ''; } catch (e) {}
          // Fast path: write the token into the hidden input's DOM value
          // before Shiny binds inputs, so it rides the websocket init message
          // instead of a second round trip after shiny:sessioninitialized.
          // The sessioninitialized call below stays as a fallback — deduped
          // so it is a no-op when the value already arrived with init.
          var el = document.getElementById('cops_session_token');
          if (el) el.value = t || '__COPS_NO_SESSION__';
          if (typeof Shiny !== 'undefined') {
            $(document).one('shiny:sessioninitialized', function() { setToken(t); });
          } else {
            setToken(t);
          }
        })();
      })();
    "))
  )
}

#' Fail-closed authentication startup screen.
#'
#' Schema/key initialization happens once when the Shiny process starts.  If
#' that boundary fails, do not expose a half-working login form whose handlers
#' would fail differently (or appear stuck) on every click.
cops_auth_unavailable_ui <- function() {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                             cops_asset_version("www/brand/logos/svg/cops-mark-light.svg")),
               class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "COPS temporarily unavailable"),
      div(class = "cops-login-sub",
          "Authentication could not initialize. No login or password action was accepted."),
      div(class = "cops-login-form",
        div(class = "cops-login-error", role = "alert",
            "Ask an administrator to check the COPS service and authentication database."),
        tags$a(href = "/documentation/", target = "_blank",
               rel = "noopener noreferrer", class = "cops-login-public-docs",
               "Open public documentation")
      )
    )
  )
}

#' Local-principal (root recovery) credential form. Shared by the CAS login
#' page's emergency section and the local-provider page.
cops_local_login_form <- function(prefill_username = "") {
  tagList(
    textInput("cops_login_username", "Username", value = prefill_username,
              placeholder = "root"),
    passwordInput("cops_login_password", "Password", placeholder = "COPS password"),
    cops_action_button("cops_login_btn", "Sign In", class = "btn btn-primary btn-block"),
    uiOutput("cops_login_error")
  )
}

#' Login page UI — provider-aware.
#' CAS mode: the primary action is CWRU single sign-on; a collapsed section
#' offers the root recovery credential only. Local mode: root recovery is
#' the only channel. Ordinary users never see password enrollment or reset
#' links in either mode — the server-side handlers independently enforce
#' the same restriction.
cops_login_ui <- function(prefill_username = "", provider = cops_auth_provider()) {
  prefill_username <- cops_validate_username(prefill_username)
  if (is.null(prefill_username)) prefill_username <- ""
  docs_link <- tags$a(href = "/documentation/", target = "_blank",
                      rel = "noopener noreferrer", class = "cops-login-public-docs",
                      "Public documentation")

  if (identical(provider, "cas")) {
    div(class = "cops-login-overlay",
      div(class = "cops-login-card",
        tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                               cops_asset_version("www/brand/logos/svg/cops-mark-light.svg")),
                 class = "cops-login-logo", alt = "COPS"),
        div(class = "cops-login-title", "COPS"),
        div(class = "cops-login-sub", "Sign in with your CWRU network ID"),
        div(class = "cops-login-form",
          cops_action_button("cops_cas_login_btn", "Sign In with CWRU CAS",
                       class = "btn btn-primary btn-block"),
          uiOutput("cops_login_error"),
          br(),
          docs_link,
          tags$details(class = "cops-login-emergency", style = "margin-top:18px;",
            tags$summary(style = "cursor:pointer; color:var(--cops-text-dim); font-size:12px;",
                         "Emergency root recovery"),
            div(style = "margin-top:12px;",
              p(style = "color:var(--cops-text-dim); font-size:12px; margin:0 0 10px;",
                "Local password sign-in is restricted to the COPS root principal."),
              cops_local_login_form(prefill_username)
            )
          )
        )
      )
    )
  } else {
    div(class = "cops-login-overlay",
      div(class = "cops-login-card",
        tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                               cops_asset_version("www/brand/logos/svg/cops-mark-light.svg")),
                 class = "cops-login-logo", alt = "COPS"),
        div(class = "cops-login-title", "COPS"),
        div(class = "cops-login-sub", "Local recovery mode — root sign-in only"),
        div(class = "cops-login-form",
          p(style = "color:var(--cops-text-dim); font-size:13px; margin:0 0 12px;",
            "Ordinary user accounts are preserved but cannot sign in while local mode is active."),
          cops_local_login_form(prefill_username),
          br(),
          docs_link
        )
      )
    )
  }
}

#' First-time password request UI.
cops_first_time_password_ui <- function() {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "First-time password setup"),
      div(class = "cops-login-sub", "Enter your Linux username. Approved users receive a temporary password by institutional email; new requests are sent for administrator review."),
      textInput("cops_enroll_username", "Username", placeholder = "Linux username"),
      cops_action_button("cops_enroll_request", "Email Temporary Password", class = "btn btn-primary btn-block"),
      uiOutput("cops_enroll_status"),
      br(),
      actionLink("cops_back_to_login", "Back to sign in")
    )
  )
}

#' Password reset request UI.
cops_reset_ui <- function() {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Reset password"),
      div(class = "cops-login-sub", "Request a temporary password sent to your institutional email."),
      textInput("cops_reset_username", "Username", placeholder = "Linux username"),
      cops_action_button("cops_reset_request", "Email Temporary Password", class = "btn btn-primary btn-block"),
      uiOutput("cops_reset_status"),
      br(),
      actionLink("cops_back_to_login3", "Back to sign in")
    )
  )
}

#' Mandatory password-change UI reached only after a valid temporary password.
cops_password_change_ui <- function(username = "") {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Create a new password"),
      div(class = "cops-login-sub",
          paste0("Temporary password accepted for ", username,
                 ". Choose at least 15 characters. A session starts only after this change.")),
      passwordInput("cops_password_new", "New Password", placeholder = "At least 15 characters"),
      passwordInput("cops_password_confirm", "Confirm New Password", placeholder = "Re-enter new password"),
      uiOutput("cops_password_confirm_msg"),
      cops_action_button("cops_password_change_submit", "Save Password and Sign In",
                   class = "btn btn-primary btn-block"),
      uiOutput("cops_password_change_status"),
      br(),
      actionLink("cops_password_change_cancel", "Cancel and return to sign in")
    )
  )
}

#' Admin "Users & Access" page.
cops_user_access_ui <- function() {
  cops_config_workspace(
    "Users & Access",
    "Manage COPS access state, application capabilities, and HTTPS trust delivery without modifying Linux accounts or groups.",
    icon_name = "users-cog",
    eyebrow = "Identity administration",
    badges = tagList(
      cops_config_badge("Linux accounts remain read-only", "user-shield", "good"),
      cops_config_badge("Capability-based access", "key", "info")
    ),
    class = "cops-config-users",
    cops_config_panel(
      "Access directory",
      subtitle = "Invite a Linux user, or search current access records.",
      icon_name = "address-book",
      div(class = "cops-config-control-grid cops-config-user-controls",
        textInput("auth_add_user", "Linux username", value = "",
                  placeholder = "Type a Linux username"),
        div(class = "cops-config-control-actions",
          cops_action_button("auth_user_add", "Add / Invite", icon = icon("user-plus"),
                       class = "btn btn-sm btn-primary")
        ),
        textInput("auth_user_search", "Search existing users", value = "",
                  placeholder = "Username"),
        selectInput("auth_user_filter_state", "Access state",
                    choices = c("All states" = "all", "Pending" = "PENDING",
                                "Allowed" = "ALLOWED", "Banned" = "BANNED")),
        div(class = "cops-config-control-actions is-end",
          cops_action_button("auth_user_refresh", "Refresh", icon = icon("sync"),
                       class = "btn btn-sm btn-default")
        )
      ),
      div(class = "cops-config-datatable", DT::DTOutput("auth_user_table"))
    ),
    cops_config_panel(
      "Selected user",
      subtitle = "Review identity evidence, active sessions, and extra COPS capabilities before applying changes.",
      icon_name = "user-check",
      div(class = "cops-config-selection", uiOutput("auth_user_detail"))
    )
  )
}

#' Authentication configuration summary page.
cops_user_permissions_ui <- function() {
  div(class = "cops-auth-admin",
    h3("COPS User Permissions"),
    p(class = "cops-muted", "Grant COPS capabilities to a user without changing their Linux group membership."),
    div(class = "cops-ds-form",
      div(class = "cops-ds-form-row",
        div(class = "cops-ds-form-col",
          textInput("perm_user_name", "Username", value = "", width = "300px",
                    placeholder = "Existing Linux username"),
          uiOutput("perm_user_name_msg")
        ),
        div(class = "cops-ds-form-col",
          uiOutput("perm_user_effective")
        )
      ),
      div(class = "cops-ds-form-row",
        div(class = "cops-ds-form-col",
          selectizeInput("perm_capabilities", "Extra COPS capabilities",
                         choices = NULL, multiple = TRUE,
                         options = list(placeholder = "Search capabilities..."),
                         width = "100%")
        )
      ),
      textInput("perm_reason", "Reason", value = "", width = "100%",
                placeholder = "Why are these permissions being granted?"),
      div(class = "cops-ds-flex-row",
        cops_action_button("perm_grant", "Grant / Update", icon = icon("save"),
                     class = "cops-ds-btn cops-ds-btn-primary"),
        cops_action_button("perm_clear", "Clear Extra Permissions", icon = icon("eraser"),
                     class = "cops-ds-btn cops-ds-btn-outline-danger")
      )
    ),
    hr(),
    h4("Current Application Grants"),
    cops_toolbar(label = "Grant filters", bordered = FALSE,
      textInput("perm_search", "Search grants", value = "", width = "220px",
                placeholder = "username or capability")
    ),
    DT::DTOutput("perm_user_table")
  )
}

cops_auth_config_ui <- function() {
  cops_config_workspace(
    "Authentication & Audit",
    "Inspect the active identity boundary, session authorization context, mail discovery, and sign-in audit evidence.",
    icon_name = "fingerprint",
    eyebrow = "Access control posture",
    badges = tagList(
      cops_config_badge("Linux / SSSD", "linux", "info"),
      cops_config_badge("Password protected", "key", "good"),
      cops_config_badge("Read-only identity source", "lock", "neutral")
    ),
    class = "cops-config-auth",
    div(class = "cops-config-summary-grid",
      cops_config_panel("Authentication status",
        subtitle = "Current session identity and effective authorization.",
        icon_name = "id-badge", uiOutput("auth_status_summary")),
      cops_config_panel("Mail discovery",
        subtitle = "Read-only delivery transport detected on this host.",
        icon_name = "mail-bulk", uiOutput("auth_mail_summary"))
    ),
    cops_config_panel(
      "Authentication audit",
      subtitle = "Filter recent security events by Linux username or event type.",
      icon_name = "clipboard-list",
      div(class = "cops-config-filterbar", uiOutput("auth_audit_filters")),
      div(class = "cops-config-datatable", DT::DTOutput("auth_audit_table"))
    )
  )
}

#' Admin "Invitations" page.
cops_invitations_ui <- function() {
  div(class = "cops-auth-admin",
    h3("Invitations"),
    div(class = "cops-ds-form",
      selectInput("invite_type", "Type", choices = c("user", "group")),
      textInput("invite_target", "Target", value = "", width = "300px",
                placeholder = "Linux username or group name"),
      uiOutput("invite_target_msg"),
      conditionalPanel("input.invite_type === 'group'",
        selectInput("invite_role", "Role hint", choices = c("viewer", "operator", "admin")),
        numericInput("invite_max_uses", "Max uses", value = 10, min = 1, step = 1),
        numericInput("invite_expiry_minutes", "Expiry minutes", value = 60, min = 5, step = 5)
      ),
      textInput("invite_reason", "Reason", value = "", width = "100%",
                placeholder = "Why is this invitation being created?"),
      div(class = "cops-ds-flex-row",
        cops_action_button("invite_create", "Create Invitation",
                     class = "cops-ds-btn cops-ds-btn-primary")
      )
    ),
    uiOutput("invite_code_display"),
    hr(),
    cops_toolbar(label = "Invitation actions", bordered = FALSE,
      cops_action_button("invite_revoke", "Revoke Selected",
                   class = "btn btn-sm btn-warning")
    ),
    DT::DTOutput("invitations_table")
  )
}
