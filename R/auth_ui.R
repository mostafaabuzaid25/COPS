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
        var setToken = function(t) {
          if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
            Shiny.setInputValue('cops_session_token', t || '', {priority: 'event'});
          } else {
            $('#cops_session_token').val(t || '').trigger('input');
          }
        };
        Shiny.addCustomMessageHandler('cops_auth_token', function(message) {
          if (message && message.token) {
            localStorage.setItem('cops_session_token', message.token);
            setToken(message.token);
          }
        });
        Shiny.addCustomMessageHandler('cops_auth_clear', function(message) {
          localStorage.removeItem('cops_session_token');
          setToken('');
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
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                             as.integer(file.info("www/brand/logos/svg/cops-mark-light.svg")$mtime)),
               class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "COPS temporarily unavailable"),
      div(class = "cops-login-sub",
          "Authentication could not initialize. No login or enrollment action was accepted."),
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

#' Login page UI.
#' The optional username is a display convenience only; it never changes
#' authentication or authorization requirements.
cops_login_ui <- function(prefill_username = "") {
  prefill_username <- cops_validate_username(prefill_username)
  if (is.null(prefill_username)) prefill_username <- ""
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                             as.integer(file.info("www/brand/logos/svg/cops-mark-light.svg")$mtime)),
               class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "COPS"),
      div(class = "cops-login-sub", "Sign in with your Linux username and authenticator"),
      div(class = "cops-login-form",
        textInput("cops_login_username", "Username", value = prefill_username,
                  placeholder = "Linux username"),
        textInput("cops_login_totp", "Authenticator Code", placeholder = "6-digit code"),
        actionButton("cops_login_btn", "Sign In", class = "btn btn-primary btn-block"),
        uiOutput("cops_login_error"),
        br(),
        tags$a(href = "/documentation/", target = "_blank",
               rel = "noopener noreferrer", class = "cops-login-public-docs",
               "Public documentation"),
        br(),
        actionLink("cops_https_ca_start", "Get HTTPS root CA"),
        br(),
        actionLink("cops_enroll_start", "First-time authenticator setup"),
        br(),
        actionLink("cops_reset_start", "Lost authenticator? Reset")
      )
    )
  )
}

#' Self-service delivery of the public HTTPS root CA. The response is generic
#' so this page cannot be used to enumerate Linux or COPS accounts.
cops_https_ca_ui <- function() {
  info <- cops_https_root_ca_info()
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=",
                             as.integer(file.info("www/brand/logos/svg/cops-mark-light.svg")$mtime)),
               class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "HTTPS root CA"),
      div(class = "cops-login-sub",
          paste(
            "Optional browser trust setup. Allowed users can receive the public COPS root CA",
            "at their institutional email address; this does not unlock or authorize sign-in."
          )),
      div(class = "cops-login-form",
        textInput("cops_https_ca_username", "Linux username",
                  placeholder = "Linux username"),
        actionButton("cops_https_ca_send", "Email Root CA",
                     class = "btn btn-primary btn-block"),
        if (isTRUE(info$available)) {
          p(class = "cops-muted", style = "overflow-wrap:anywhere; margin-top:12px;",
            strong("SHA-256: "), info$fingerprint)
        } else NULL,
        uiOutput("cops_https_ca_status"),
        br(),
        actionLink("cops_back_to_login_ca", "Back to sign in")
      )
    )
  )
}

#' Enrollment request UI (step 1: username, email confirmation).
cops_enroll_ui <- function() {
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Request access"),
      div(class = "cops-login-sub", "Enter your Linux username. If already approved, you can complete authenticator setup immediately. Otherwise an administrator will review your request."),
      textInput("cops_enroll_username", "Username", placeholder = "Linux username"),
      actionButton("cops_enroll_request", "Request access", class = "btn btn-primary btn-block"),
      uiOutput("cops_enroll_status"),
      br(),
      actionLink("cops_back_to_login", "Back to sign in")
    )
  )
}

#' Enrollment verify + QR UI (step 2: code, secret, QR).
cops_enroll_setup_ui <- function(secret = "", qr_svg = "") {
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Scan QR code"),
      p("Open your authenticator app and scan this code."),
      HTML(qr_svg),
      p("Or enter this secret manually: ", strong(secret)),
      p("Your enrollment request is approved. Enter the 6-digit code from your authenticator app."),
      div(style = "display:none;",
        textInput("cops_enroll_token", "Enrollment Code", value = "", placeholder = "")
      ),
      textInput("cops_enroll_verify", "Authenticator Code", placeholder = "6-digit code"),
      actionButton("cops_enroll_confirm", "Complete Setup", class = "btn btn-primary btn-block"),
      uiOutput("cops_enroll_setup_status"),
      br(),
      actionLink("cops_back_to_login2", "Back to sign in")
    )
  )
}

#' Reset flow UI.
cops_reset_ui <- function() {
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Reset authenticator"),
      div(class = "cops-login-sub", "Request a reset code sent to your institutional email."),
      textInput("cops_reset_username", "Username", placeholder = "Linux username"),
      actionButton("cops_reset_request", "Send Reset Code", class = "btn btn-primary btn-block"),
      uiOutput("cops_reset_status"),
      br(),
      actionLink("cops_back_to_login3", "Back to sign in")
    )
  )
}

#' Reset setup UI.
cops_reset_setup_ui <- function(secret = "", qr_svg = "") {
  div(class = "cops-login-overlay", style = "background:#ffffff;",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Set up new authenticator"),
      p("Scan this QR with your new authenticator app."),
      HTML(qr_svg),
      p("Or enter this secret manually: ", strong(secret)),
      textInput("cops_reset_token", "Reset Code", placeholder = "From your email"),
      textInput("cops_reset_verify", "New Authenticator Code", placeholder = "6-digit code"),
      actionButton("cops_reset_confirm", "Complete Reset", class = "btn btn-primary btn-block"),
      uiOutput("cops_reset_setup_status"),
      br(),
      actionLink("cops_back_to_login4", "Back to sign in")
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
      subtitle = "Invite a Linux user, search current access records, or distribute the public HTTPS root CA.",
      icon_name = "address-book",
      div(class = "cops-config-control-grid cops-config-user-controls",
        textInput("auth_add_user", "Linux username", value = "",
                  placeholder = "Type a Linux username"),
        div(class = "cops-config-control-actions",
          actionButton("auth_user_add", "Add / Invite", icon = icon("user-plus"),
                       class = "btn btn-sm btn-primary"),
          actionButton("auth_ca_send_all", "Email HTTPS CA", icon = icon("envelope"),
                       class = "btn btn-sm btn-default")
        ),
        textInput("auth_user_search", "Search existing users", value = "",
                  placeholder = "Username"),
        selectInput("auth_user_filter_state", "Access state",
                    choices = c("All states" = "all", "Pending" = "PENDING",
                                "Allowed" = "ALLOWED", "Banned" = "BANNED")),
        div(class = "cops-config-control-actions is-end",
          actionButton("auth_user_refresh", "Refresh", icon = icon("sync"),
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
                    placeholder = "Existing Linux username")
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
        actionButton("perm_grant", "Grant / Update", icon = icon("save"),
                     class = "cops-ds-btn cops-ds-btn-primary"),
        actionButton("perm_clear", "Clear Extra Permissions", icon = icon("eraser"),
                     class = "cops-ds-btn cops-ds-btn-outline-danger")
      )
    ),
    hr(),
    h4("Current Application Grants"),
    div(class = "cops-toolbar",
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
      cops_config_badge("TOTP protected", "mobile-alt", "good"),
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
      selectInput("invite_role", "Role hint", choices = c("viewer", "operator", "admin")),
      numericInput("invite_max_uses", "Max uses (group only)", value = 10, min = 1, step = 1),
      numericInput("invite_expiry_minutes", "Expiry minutes", value = 60, min = 5, step = 5),
      textInput("invite_reason", "Reason", value = "", width = "100%",
                placeholder = "Why is this invitation being created?"),
      div(class = "cops-ds-flex-row",
        actionButton("invite_create", "Create Invitation",
                     class = "cops-ds-btn cops-ds-btn-primary")
      )
    ),
    uiOutput("invite_code_display"),
    hr(),
    div(class = "cops-toolbar",
      actionButton("invite_revoke", "Revoke Selected",
                   class = "btn btn-sm btn-warning")
    ),
    DT::DTOutput("invitations_table")
  )
}
