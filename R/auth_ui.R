# =============================================================================
# auth_ui.R — Shiny UI pieces for the new COPS auth system
# =============================================================================

#' Login page UI.
ksl_login_ui <- function() {
  div(class = "ksl-login-overlay",
    div(
      id = "ksl_login_boot",
      class = "ksl-login-boot",
      div(class = "ksl-login-brand-mark",
          div(class = "ksl-login-rack-rail"),
          div(class = "ksl-login-server ksl-login-server-red",
              div(class = "ksl-login-server-fill"),
              span(class = "ksl-login-slot"), span(class = "ksl-login-led")),
          div(class = "ksl-login-server ksl-login-server-blue",
              div(class = "ksl-login-server-fill"),
              span(class = "ksl-login-slot"), span(class = "ksl-login-led"))
      ),
      div(class = "ksl-login-boot-title", "COPS"),
      div(class = "ksl-login-boot-sub", "Cluster Operations Platform & Services"),
      div(id = "ksl_login_boot_status", class = "ksl-login-boot-status",
<<<<<<< HEAD
          "Preparing secure login \u00b7 10s"),
=======
          "Loading secure authentication..."),
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
      div(class = "ksl-login-boot-progress",
          div(id = "ksl_login_boot_bar", class = "ksl-login-boot-progress-bar"))
    ),
    div(class = "ksl-login-card",
      tags$img(src = "brand/logos/svg/cops-mark-light.svg", class = "ksl-login-logo", alt = "COPS"),
      div(class = "ksl-login-title", "COPS"),
      div(class = "ksl-login-sub", "Sign in with your Linux username and authenticator"),
      div(class = "ksl-login-form",
        textInput("ksl_login_username", "Username", placeholder = "Linux username"),
        textInput("ksl_login_totp", "Authenticator Code", placeholder = "6-digit code"),
        actionButton("ksl_login_btn", "Sign In", class = "btn btn-primary btn-block"),
<<<<<<< HEAD
        div(style = "display:none;", textInput("ksl_session_token", "", value = "")),
=======
        hidden(textInput("ksl_session_token", "", value = "")),
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
        uiOutput("ksl_login_error"),
        br(),
        actionLink("ksl_enroll_start", "First time? Set up authenticator"),
        br(),
        actionLink("ksl_reset_start", "Lost authenticator? Reset")
      )
    ),
    # localStorage reader / writer
    tags$script(HTML("
      Shiny.addCustomMessageHandler('ksl_auth_token', function(message) {
        if (message && message.token) {
          localStorage.setItem('cops_session_token', message.token);
          $('#ksl_session_token').val(message.token).trigger('input');
        }
      });
      Shiny.addCustomMessageHandler('ksl_auth_clear', function(message) {
        localStorage.removeItem('cops_session_token');
        $('#ksl_session_token').val('').trigger('input');
      });
      (function() {
        var t = localStorage.getItem('cops_session_token');
        if (t) {
          $('#ksl_session_token').val(t).trigger('input');
        }
      })();
<<<<<<< HEAD
    ")),
    # 10-second branded pre-login boot screen
    tags$script(HTML(r"---(
      (function() {
        if (window.__copsPreloaderShown) return;
        window.__copsPreloaderShown = true;

        var overlay = document.querySelector('.ksl-login-overlay');
        if (!overlay) return;

        var boot = document.getElementById('ksl_login_boot');
        var card = overlay.querySelector('.ksl-login-card');
        var status = document.getElementById('ksl_login_boot_status');
        var bar = document.getElementById('ksl_login_boot_bar');
        var seconds = 10;

        if (!boot || !card) return;
        card.classList.add('ksl-login-card-delayed');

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
          boot.classList.add('ksl-login-boot-done');
          card.classList.remove('ksl-login-card-delayed');
          card.classList.add('ksl-login-card-ready');
          window.setTimeout(function() {
            boot.setAttribute('aria-hidden', 'true');
            var u = document.getElementById('ksl_login_username');
            if (u) u.focus();
          }, 320);
        }, 1000);
      })();
    )---"))
=======
    "))
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Enrollment request UI (step 1: username, email confirmation).
ksl_enroll_ui <- function() {
<<<<<<< HEAD
  div(class = "ksl-login-overlay",
    div(class = "ksl-login-card",
      div(class = "ksl-login-title", "Set up authenticator"),
      div(class = "ksl-login-sub", "Request an enrollment code sent to your Case email."),
      textInput("ksl_enroll_username", "Username", placeholder = "Linux username"),
      actionButton("ksl_enroll_request", "Send Code", class = "btn btn-primary btn-block"),
      uiOutput("ksl_enroll_status"),
      br(),
      actionLink("ksl_back_to_login", "Back to sign in")
    )
=======
  div(class = "ksl-login-card",
    div(class = "ksl-login-title", "Set up authenticator"),
    div(class = "ksl-login-sub", "Request an enrollment code sent to your Case email."),
    textInput("ksl_enroll_username", "Username", placeholder = "Linux username"),
    actionButton("ksl_enroll_request", "Send Code", class = "btn btn-primary btn-block"),
    uiOutput("ksl_enroll_status"),
    br(),
    actionLink("ksl_back_to_login", "Back to sign in")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Enrollment verify + QR UI (step 2: code, secret, QR).
ksl_enroll_setup_ui <- function(secret = "", qr_svg = "") {
<<<<<<< HEAD
  div(class = "ksl-login-overlay",
    div(class = "ksl-login-card",
      div(class = "ksl-login-title", "Scan QR code"),
      p("Open your authenticator app and scan this code."),
      HTML(qr_svg),
      p("Or enter this secret manually: ", strong(secret)),
      textInput("ksl_enroll_token", "Enrollment Code", placeholder = "From your email"),
      textInput("ksl_enroll_verify", "Authenticator Code", placeholder = "6-digit code"),
      actionButton("ksl_enroll_confirm", "Complete Setup", class = "btn btn-primary btn-block"),
      uiOutput("ksl_enroll_setup_status"),
      br(),
      actionLink("ksl_back_to_login2", "Back to sign in")
    )
=======
  div(class = "ksl-login-card",
    div(class = "ksl-login-title", "Scan QR code"),
    p("Open your authenticator app and scan this code."),
    HTML(qr_svg),
    p("Or enter this secret manually: ", strong(secret)),
    textInput("ksl_enroll_token", "Enrollment Code", placeholder = "From your email"),
    textInput("ksl_enroll_verify", "Authenticator Code", placeholder = "6-digit code"),
    actionButton("ksl_enroll_confirm", "Complete Setup", class = "btn btn-primary btn-block"),
    uiOutput("ksl_enroll_setup_status"),
    br(),
    actionLink("ksl_back_to_login2", "Back to sign in")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Reset flow UI.
ksl_reset_ui <- function() {
<<<<<<< HEAD
  div(class = "ksl-login-overlay",
    div(class = "ksl-login-card",
      div(class = "ksl-login-title", "Reset authenticator"),
      div(class = "ksl-login-sub", "Request a reset code sent to your Case email."),
      textInput("ksl_reset_username", "Username", placeholder = "Linux username"),
      actionButton("ksl_reset_request", "Send Reset Code", class = "btn btn-primary btn-block"),
      uiOutput("ksl_reset_status"),
      br(),
      actionLink("ksl_back_to_login3", "Back to sign in")
    )
=======
  div(class = "ksl-login-card",
    div(class = "ksl-login-title", "Reset authenticator"),
    div(class = "ksl-login-sub", "Request a reset code sent to your Case email."),
    textInput("ksl_reset_username", "Username", placeholder = "Linux username"),
    actionButton("ksl_reset_request", "Send Reset Code", class = "btn btn-primary btn-block"),
    uiOutput("ksl_reset_status"),
    br(),
    actionLink("ksl_back_to_login3", "Back to sign in")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Reset setup UI.
ksl_reset_setup_ui <- function(secret = "", qr_svg = "") {
<<<<<<< HEAD
  div(class = "ksl-login-overlay",
    div(class = "ksl-login-card",
      div(class = "ksl-login-title", "Set up new authenticator"),
      p("Scan this QR with your new authenticator app."),
      HTML(qr_svg),
      p("Or enter this secret manually: ", strong(secret)),
      textInput("ksl_reset_token", "Reset Code", placeholder = "From your email"),
      textInput("ksl_reset_verify", "New Authenticator Code", placeholder = "6-digit code"),
      actionButton("ksl_reset_confirm", "Complete Reset", class = "btn btn-primary btn-block"),
      uiOutput("ksl_reset_setup_status"),
      br(),
      actionLink("ksl_back_to_login4", "Back to sign in")
    )
=======
  div(class = "ksl-login-card",
    div(class = "ksl-login-title", "Set up new authenticator"),
    p("Scan this QR with your new authenticator app."),
    HTML(qr_svg),
    p("Or enter this secret manually: ", strong(secret)),
    textInput("ksl_reset_token", "Reset Code", placeholder = "From your email"),
    textInput("ksl_reset_verify", "New Authenticator Code", placeholder = "6-digit code"),
    actionButton("ksl_reset_confirm", "Complete Reset", class = "btn btn-primary btn-block"),
    uiOutput("ksl_reset_setup_status"),
    br(),
    actionLink("ksl_back_to_login4", "Back to sign in")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Admin "Users & Access" page.
ksl_user_access_ui <- function() {
  div(class = "ksl-auth-admin",
    h3("Users & Access"),
    div(class = "ksl-toolbar",
      textInput("auth_user_search", "Search", placeholder = "username prefix", width = "180px"),
      actionButton("auth_user_search_btn", "Search", class = "btn btn-sm"),
      actionButton("auth_user_refresh", "Refresh", class = "btn btn-sm")
    ),
    DT::DTOutput("auth_user_table"),
    hr(),
    h4("Selected User"),
    uiOutput("auth_user_detail")
  )
}

#' Authentication configuration summary page.
ksl_auth_config_ui <- function() {
  div(class = "ksl-auth-admin",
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
