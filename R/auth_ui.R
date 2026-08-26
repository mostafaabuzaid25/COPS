# =============================================================================
# auth_ui.R — Shiny UI pieces for the new COPS auth system
# =============================================================================

#' Login page UI.
cops_login_ui <- function() {
  div(class = "cops-login-overlay",
    div(
      id = "cops_login_boot",
      class = "cops-login-boot",
      div(class = "cops-login-brand-mark",
          div(class = "cops-login-rack-rail"),
          div(class = "cops-login-server cops-login-server-red",
              div(class = "cops-login-server-fill"),
              span(class = "cops-login-slot"), span(class = "cops-login-led")),
          div(class = "cops-login-server cops-login-server-blue",
              div(class = "cops-login-server-fill"),
              span(class = "cops-login-slot"), span(class = "cops-login-led"))
      ),
      div(class = "cops-login-boot-title", "COPS"),
      div(class = "cops-login-boot-sub", "Cluster Operations Platform & Services"),
      div(id = "cops_login_boot_status", class = "cops-login-boot-status",
          "Preparing secure login \u00b7 10s"),
      div(class = "cops-login-boot-progress",
          div(id = "cops_login_boot_bar", class = "cops-login-boot-progress-bar"))
    ),
    div(class = "cops-login-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "cops-login-logo", alt = "COPS"),
      div(class = "cops-login-title", "COPS"),
      div(class = "cops-login-sub", "Sign in with your Linux username and authenticator"),
      div(class = "cops-login-form",
        textInput("cops_login_username", "Username", placeholder = "Linux username"),
        textInput("cops_login_totp", "Authenticator Code", placeholder = "6-digit code"),
        actionButton("cops_login_btn", "Sign In", class = "btn btn-primary btn-block"),
        div(style = "display:none;", textInput("cops_session_token", "", value = "")),
        uiOutput("cops_login_error"),
        br(),
        actionLink("cops_enroll_start", "Request access"),
        br(),
        actionLink("cops_reset_start", "Lost authenticator? Reset")
      ),
      hr(),
      h4("Redeem invitation"),
      div(class = "cops-login-form",
        textInput("cops_invite_username", "Username", placeholder = "Linux username"),
        textInput("cops_invite_code", "Invitation code", placeholder = "XXXX-XXXX-XXXX-XXXX"),
        actionButton("cops_invite_redeem", "Redeem", class = "btn btn-primary btn-block"),
        uiOutput("cops_invite_result")
      )
    ),
    # localStorage reader / writer
    tags$script(HTML("
      Shiny.addCustomMessageHandler('cops_auth_token', function(message) {
        if (message && message.token) {
          localStorage.setItem('cops_session_token', message.token);
          $('#cops_session_token').val(message.token).trigger('input');
        }
      });
      Shiny.addCustomMessageHandler('cops_auth_clear', function(message) {
        localStorage.removeItem('cops_session_token');
        $('#cops_session_token').val('').trigger('input');
      });
      (function() {
        var t = localStorage.getItem('cops_session_token');
        if (t) {
          $('#cops_session_token').val(t).trigger('input');
        }
      })();
    ")),
    # 10-second branded pre-login boot screen
    tags$script(HTML(r"---(
      (function() {
        if (window.__copsPreloaderShown) return;
        window.__copsPreloaderShown = true;

        var overlay = document.querySelector('.cops-login-overlay');
        if (!overlay) return;

        var boot = document.getElementById('cops_login_boot');
        var card = overlay.querySelector('.cops-login-card');
        var status = document.getElementById('cops_login_boot_status');
        var bar = document.getElementById('cops_login_boot_bar');
        var seconds = 10;

        if (!boot || !card) return;
        card.classList.add('cops-login-card-delayed');

        var step = 100 / seconds;
        var timer = window.setInterval(function() {
          seconds -= 1;
          if (seconds > 0) {
            if (status) status.textContent = 'Preparing secure login \u00b7 ' + seconds + 's';
            if (bar) bar.style.width = ((10 - seconds) * step) + '%';
            return;
          }
          window.clearInterval(timer);
          if (status) status.textContent = 'Secure login ready';
          if (bar) bar.style.width = '100%';
          boot.classList.add('cops-login-boot-done');
          card.classList.remove('cops-login-card-delayed');
          card.classList.add('cops-login-card-ready');
          window.setTimeout(function() {
            boot.setAttribute('aria-hidden', 'true');
            var u = document.getElementById('cops_login_username');
            if (u) u.focus();
          }, 320);
        }, 1000);
      })();
    )---"))
  )
}

#' Enrollment request UI (step 1: username, email confirmation).
cops_enroll_ui <- function() {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Request access"),
      div(class = "cops-login-sub", "Enter your Linux username. If already approved, an enrollment code will be sent to your email."),
      textInput("cops_enroll_username", "Username", placeholder = "Linux username"),
      actionButton("cops_enroll_request", "Send Code", class = "btn btn-primary btn-block"),
      uiOutput("cops_enroll_status"),
      br(),
      actionLink("cops_back_to_login", "Back to sign in")
    )
  )
}

#' Enrollment verify + QR UI (step 2: code, secret, QR).
cops_enroll_setup_ui <- function(secret = "", qr_svg = "") {
  div(class = "cops-login-overlay",
    div(class = "cops-login-card",
      div(class = "cops-login-title", "Scan QR code"),
      p("Open your authenticator app and scan this code."),
      HTML(qr_svg),
      p("Or enter this secret manually: ", strong(secret)),
      textInput("cops_enroll_token", "Enrollment Code", placeholder = "From your email"),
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
  div(class = "cops-login-overlay",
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
  div(class = "cops-login-overlay",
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
  div(class = "cops-auth-admin",
    h3("Users & Access"),
    p(class = "cops-muted",
      "Manage COPS access, application permissions, and enrollment invitations. Linux accounts and groups are never modified from this panel."),

    # Section: User directory -------------------------------------------------
    h4("User Directory"),
    div(class = "cops-toolbar",
      textInput("auth_user_search", "Search", placeholder = "username prefix", width = "180px"),
      actionButton("auth_user_search_btn", "Search", class = "btn btn-sm"),
      actionButton("auth_user_refresh", "Refresh", class = "btn btn-sm")
    ),
    DT::DTOutput("auth_user_table"),
    hr(),
    h4("Selected User"),
    uiOutput("auth_user_detail"),

    hr(),
    # Section: COPS application permissions -----------------------------------
    h4("COPS Application Permissions"),
    p(class = "cops-muted",
      "Grant COPS capabilities to an existing Linux user. This changes COPS authorization only and does not modify Linux groups or passwords."),
    div(class = "cops-ds-form",
      div(class = "cops-ds-form-row",
        div(class = "cops-ds-form-col",
          selectizeInput("perm_user_name", "Linux user",
                         choices = NULL,
                         options = list(placeholder = "Choose a Linux user...", create = FALSE),
                         width = "300px")
        ),
        div(class = "cops-ds-form-col",
          uiOutput("perm_user_effective")
        )
      ),
      div(class = "cops-ds-form-row",
        div(class = "cops-ds-form-col",
          selectizeInput("perm_capabilities", "Extra COPS capabilities",
                         choices = NULL, multiple = TRUE,
                         options = list(placeholder = "Search capabilities...", create = FALSE),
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
    DT::DTOutput("perm_user_table"),

    hr(),
    # Section: Invitations ----------------------------------------------------
    h4("Enrollment Invitations"),
    p(class = "cops-muted",
      "Invite an existing Linux user or group to enroll in COPS."),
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
  div(class = "cops-auth-admin",
    h3("Authentication"),
    fluidRow(
      column(6,
        h4("Status"),
        uiOutput("auth_status_summary")
      ),
      column(6,
        h4("Mail"),
        uiOutput("auth_mail_summary")
      )
    ),
    hr(),
    h4("Audit Log"),
    uiOutput("auth_audit_filters"),
    DT::DTOutput("auth_audit_table")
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
