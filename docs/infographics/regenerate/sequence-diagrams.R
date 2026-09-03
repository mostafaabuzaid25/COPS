#!/usr/bin/env Rscript
# Generate docs/infographics/sequence-*.svg from the Mermaid sequence blocks
# documented in docs/*.md.  Pure base R; no packages required.

args <- commandArgs(trailingOnly = FALSE)
file_arg <- grep('--file=', args, value = TRUE)
if (length(file_arg) > 0) {
  script_path <- sub('^--file=', '', file_arg)
  out_dir <- file.path(dirname(dirname(dirname(script_path))), 'infographics')
} else {
  out_dir <- file.path(getwd(), 'docs', 'infographics')
}
if (Sys.getenv('COPS_INF_OUT_DIR') != '') out_dir <- Sys.getenv('COPS_INF_OUT_DIR')
if (!dir.exists(out_dir)) dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

# Shared base-R helpers -------------------------------------------------------

draw_participant <- function(x, y, label, w = 18, h = 7,
                             fill = '#f2f2f2', border = '#333333') {
  rect(x - w/2, y - h/2, x + w/2, y + h/2,
       col = fill, border = border, lwd = 1)
  lines <- as.character(label)
  y_off <- (length(lines) - 1) * 1.2
  for (i in seq_along(lines)) {
    text(x, y + y_off/2 - (i - 1) * 2.4, lines[i],
         cex = 0.75, font = 1, adj = c(0.5, 0.5))
  }
}

draw_lifeline <- function(x, y_top, y_bottom = 5) {
  segments(x, y_top, x, y_bottom, lty = 'dashed', col = '#555555', lwd = 0.8)
}

draw_message <- function(x1, x2, y, label, return_arrow = FALSE, self = FALSE) {
  if (self) {
    x_off <- 4
    y_drop <- 3.5
    segments(x1, y, x1 + x_off, y, col = '#333333', lwd = 0.8)
    segments(x1 + x_off, y, x1 + x_off, y - y_drop, col = '#333333', lwd = 0.8)
    arrows(x1 + x_off, y - y_drop, x1, y - y_drop,
           code = 2, length = 0.08, col = '#333333', lwd = 0.8)
    text(x1 + x_off + 1.5, y - y_drop/2, label,
         cex = 0.65, adj = c(0, 0.5), col = '#333333')
  } else {
    lty <- if (return_arrow) 'dashed' else 'solid'
    arrows(x1, y, x2, y, code = 2, length = 0.08,
           lty = lty, col = '#333333', lwd = 0.8)
    text((x1 + x2) / 2, y + 1.5, label,
         cex = 0.65, adj = c(0.5, 0), col = '#333333')
  }
}

draw_note <- function(x, y, text, w = 24, h = 5) {
  lines <- as.character(text)
  h <- max(h, length(lines) * 2.2 + 1)
  rect(x - w/2, y - h/2, x + w/2, y + h/2,
       col = '#fff8dc', border = '#777777', lwd = 0.8)
  total <- (length(lines) - 1) * 2.0
  for (i in seq_along(lines)) {
    text(x, y + total/2 - (i - 1) * 2.0, lines[i],
         cex = 0.65, adj = c(0.5, 0.5), col = '#333333')
  }
  segments(x + w/2 - 2, y + h/2, x + w/2, y + h/2 - 2,
           col = '#777777', lwd = 0.6)
}

draw_block <- function(x_left, x_right, y_top, y_bottom, label, lty = 'dotted') {
  rect(x_left, y_bottom, x_right, y_top,
       border = '#777777', lty = lty, lwd = 1)
  text(x_left + 0.8, y_top - 1.0, label,
       cex = 0.6, adj = c(0, 1), col = '#555555')
}

start_svg <- function(file, width_in, height_in, W, H) {
  svg(file, width = width_in, height = height_in)
  par(mai = c(0, 0, 0, 0))
  plot.new()
  plot.window(xlim = c(0, W), ylim = c(0, H), xaxs = 'i', yaxs = 'i')
}

finish_svg <- function(out, title) {
  dev.off()
  svg_lines <- readLines(out)
  idx <- grep('^<svg ', svg_lines)
  if (length(idx) > 0) {
    svg_lines <- append(svg_lines, paste0('<title>', title, '</title>'), after = idx[1])
    writeLines(svg_lines, out)
  }
  message('Wrote ', out)
}

# Diagram-specific generators -------------------------------------------------

draw_data_flow <- function() {
  out <- file.path(out_dir, 'sequence-data-flow.svg')
  W <- 150
  H <- 110
  start_svg(out, 12, 10, W, H)
  parts <- list(
    R  = list(x = 12,  label = c('Refresh', 'Daemon')),
    I  = list(x = 30,  label = c('Node Collector', '(IPMI + SSH)')),
    L  = list(x = 48,  label = c('Slurm', 'Collector')),
    M  = list(x = 66,  label = c('Merge', 'Engine')),
    C  = list(x = 84,  label = c('Cache', '(all.json)')),
    Sh = list(x = 102, label = c('Shiny', 'Frontend')),
    N  = list(x = 120, label = c('Notification', 'Worker')),
    P  = list(x = 138, label = c('Report', 'Worker'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 100
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 14)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 90
  draw_message(px['R'], px['I'], y, 'Start node collection (346 BMCs)')
  y <- y - 5
  draw_message(px['R'], px['L'], y, 'Start Slurm collection (per cluster)')
  y <- y - 5
  par_top <- y + 2
  par_bottom <- y - 13
  draw_block(min(px['I'], px['L']) - 4, max(px['I'], px['L']) + 4, par_top, par_bottom, 'par Parallel')
  y2 <- par_top - 4
  draw_message(px['I'], px['I'], y2, 'bounded run-id fan-out -> bin/cops-collect-one-node', self = TRUE)
  y2 <- y2 - 6
  draw_message(px['L'], px['L'], y2, 'ssh head-node; sinfo/scontrol/squeue', self = TRUE)
  y <- par_bottom - 4
  draw_message(px['I'], px['M'], y, 'IPMI + SSH results (power, SDR, SEL, FRU, OS telemetry)', return_arrow = TRUE)
  y <- y - 5
  alt_top <- y + 2
  alt_bottom <- y - 6
  draw_block(px['I'] - 9, px['I'] + 9, alt_top, alt_bottom, 'alt node worker missing', lty = 'dashed')
  draw_message(px['I'], px['I'], y - 1, 'write current failed records; generation = partial', self = TRUE)
  y <- alt_bottom - 4
  draw_message(px['L'], px['M'], y, 'Slurm results (state, jobs, GRES)', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['M'], px['M'], y, 'Classify power state and merge per source', self = TRUE)
  y <- y - 5
  draw_message(px['M'], px['M'], y, 'Atomic publish with independent source state/timestamps', self = TRUE)
  y <- y - 5
  draw_message(px['M'], px['C'], y, 'Write per-node + combined JSON')
  y <- y - 5
  draw_message(px['Sh'], px['C'], y, 'Poll cache (1s, mtime+hash check)')
  y <- y - 5
  draw_message(px['C'], px['Sh'], y, 'Snapshot (only if changed)', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['Sh'], px['Sh'], y, 'Re-render rack view + tables', self = TRUE)
  y <- y - 5
  draw_message(px['C'], px['N'], y, 'Evaluate transitions and batch rule activity', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['C'], px['P'], y, 'Regenerate cached HTML/PDF on request', return_arrow = TRUE)
  y <- y - 7
  draw_note(px['Sh'], y, c('Node drawer does NOT re-render', '(snapshot-based)'), w = 28, h = 5)
  finish_svg(out, 'Full collection sequence')
}

draw_ssh_terminal <- function() {
  out <- file.path(out_dir, 'sequence-ssh-terminal.svg')
  W <- 100
  H <- 95
  start_svg(out, 12, 9, W, H)
  parts <- list(
    U = list(x = 15, label = c('Authorized', 'User')),
    S = list(x = 40, label = c('Shiny', 'Server')),
    T = list(x = 65, label = c('tmux', '(cops-ssh-{node})')),
    N = list(x = 85, label = c('Compute', 'Node'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 87
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 14)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 80
  draw_message(px['U'], px['S'], y, 'Click "Open SSH Terminal"')
  y <- y - 5
  draw_message(px['S'], px['S'], y, 'validate bearer owner + ssh:interactive', self = TRUE)
  y <- y - 4
  draw_message(px['S'], px['S'], y, 'bind console grant to auth session', self = TRUE)
  y <- y - 4
  draw_message(px['S'], px['S'], y, 'Resolve node Slurm name', self = TRUE)
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux new-session "ssh -tt cpu-node-01"')
  y <- y - 5
  draw_message(px['T'], px['N'], y, 'SSH connect (local from <COPS_MGMT>)')
  y <- y - 5
  draw_message(px['N'], px['T'], y, 'Shell prompt', return_arrow = TRUE)
  y <- y - 5
  loop_top <- y + 2
  loop_bottom <- y - 16
  draw_block(px['S'] - 5, px['U'] + 5, loop_top, loop_bottom, 'loop Every 500ms', lty = 'dashed')
  y2 <- loop_top - 4
  draw_message(px['S'], px['S'], y2, 'recheck ssh:interactive', self = TRUE)
  y2 <- y2 - 5
  draw_message(px['S'], px['T'], y2, 'tmux capture-pane')
  y2 <- y2 - 5
  draw_message(px['T'], px['S'], y2, 'Terminal output', return_arrow = TRUE)
  y2 <- y2 - 5
  draw_message(px['S'], px['U'], y2, 'sendCustomMessage("ssh_update")', return_arrow = TRUE)
  y <- loop_bottom - 4
  draw_message(px['U'], px['S'], y, 'Type command + Enter')
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux send-keys -l')
  y <- y - 5
  draw_message(px['T'], px['N'], y, 'Shell input')
  y <- y - 5
  draw_message(px['N'], px['T'], y, 'Shell output', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['U'], px['S'], y, 'Click "Disconnect"')
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux kill-session')
  y <- y - 5
  draw_note((px['T'] + px['N']) / 2, y,
            c('SSH connection terminated', 'tmux session destroyed'), w = 28, h = 5)
  finish_svg(out, 'SSH terminal connection sequence')
}

draw_drawer_open <- function() {
  out <- file.path(out_dir, 'sequence-drawer-open.svg')
  W <- 90
  H <- 70
  start_svg(out, 11, 7, W, H)
  parts <- list(
    U = list(x = 15, label = c('User')),
    B = list(x = 35, label = c('Browser')),
    S = list(x = 58, label = c('Shiny', 'Server')),
    C = list(x = 80, label = c('Cache'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 62
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 14)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 55
  draw_message(px['U'], px['B'], y, 'Click rack slot')
  y <- y - 5
  draw_message(px['B'], px['S'], y, 'setInputValue("node_click", node)')
  y <- y - 5
  draw_message(px['S'], px['C'], y, 'view_data() — read cache')
  y <- y - 5
  draw_message(px['C'], px['S'], y, 'Node snapshot', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['S'], px['S'], y, 'isolate({ current_node, node_data, sel_data })', self = TRUE)
  y <- y - 5
  draw_message(px['S'], px['B'], y, 'showModal(uiOutput("node_drawer_live"))')
  y <- y - 5
  draw_message(px['S'], px['B'], y, 'renderUI -> cops_node_drawer(snapshot)')
  y <- y - 5
  draw_message(px['B'], px['U'], y, 'Drawer rendered (stable)')
  y <- y - 6
  draw_note((px['S'] + px['B']) / 2, y,
            c('No re-render on cache poll', 'Snapshot captured at click time'), w = 30, h = 5)
  finish_svg(out, 'Drawer open sequence')
}

draw_power_control <- function() {
  out <- file.path(out_dir, 'sequence-power-control.svg')
  W <- 110
  H <- 90
  start_svg(out, 12, 8, W, H)
  parts <- list(
    U = list(x = 15,  label = c('User')),
    S = list(x = 35,  label = c('Shiny', 'Server')),
    G = list(x = 58,  label = c('Exact capability +', 'live interlock')),
    I = list(x = 80,  label = c('IPMI', '(via OOB)')),
    A = list(x = 100, label = c('Audit Log'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 82
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 15)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 75
  draw_message(px['U'], px['S'], y, 'Click "Power OFF"')
  y <- y - 5
  draw_message(px['S'], px['G'], y, 'validate bearer owner + bmc:power')
  y <- y - 5
  draw_message(px['S'], px['G'], y, 'read LIVE; require fresh DRAINED + 0 jobs')
  y <- y - 5
  alt_top <- y + 2
  alt_bottom <- y - 47
  draw_block(px['S'] - 4, px['A'] + 4, alt_top, alt_bottom, 'alt Evidence is trusted', lty = 'dashed')
  y <- alt_top - 4
  draw_message(px['G'], px['S'], y, 'actor/target/evidence-bound confirmation', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['U'], px['S'], y, 'Confirm')
  y <- y - 5
  draw_message(px['S'], px['S'], y, 'consume confirmation (one shot)', self = TRUE)
  y <- y - 5
  draw_message(px['S'], px['G'], y, 'reread LIVE and compare evidence hash')
  y <- y - 5
  draw_message(px['G'], px['S'], y, 'Authorized immediately before execution', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['S'], px['I'], y, 'cops_ipmi_power(node, "off", evidence_id)')
  y <- y - 5
  draw_message(px['I'], px['S'], y, 'Result', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['S'], px['A'], y, 'Log power_off, node, result')
  y <- y - 5
  draw_message(px['S'], px['U'], y, 'Action output', return_arrow = TRUE)
  y <- y - 5
  text(px['S'] - 3, y + 1, 'else Evidence missing, stale, changed, or unsafe',
       cex = 0.6, adj = c(0, 1), col = '#555555')
  y <- y - 3
  draw_message(px['G'], px['S'], y, 'fail closed; no IPMI invocation', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['S'], px['A'], y, 'Log denial reason')
  finish_svg(out, 'Power control sequence (with drain interlock)')
}

draw_ipmi_collection <- function() {
  out <- file.path(out_dir, 'sequence-ipmi-collection.svg')
  W <- 80
  H <- 70
  start_svg(out, 11, 7, W, H)
  parts <- list(
    K = list(x = 20, label = c('<COPS_MGMT>')),
    B = list(x = 45, label = c('BMC / iDRAC')),
    C = list(x = 70, label = c('Cache'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 62
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 16)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 55
  draw_message(px['K'], px['K'], y, 'Read <COPS_BMC_CREDS_FILE> (root-only)', self = TRUE)
  y <- y - 5
  draw_message(px['K'], px['K'], y, 'Export IPMI_PASSWORD', self = TRUE)
  y <- y - 5
  par_top <- y + 2
  par_bottom <- y - 20
  draw_block(px['K'] - 4, px['B'] + 4, par_top, par_bottom, 'par Parallel (24 workers)', lty = 'dotted')
  y2 <- par_top - 4
  draw_message(px['K'], px['B'], y2, 'ipmitool -I lanplus -E chassis power status')
  y2 <- y2 - 4.5
  draw_message(px['K'], px['B'], y2, 'ipmitool -I lanplus -E sdr list')
  y2 <- y2 - 4.5
  draw_message(px['K'], px['B'], y2, 'ipmitool -I lanplus -E sel elist last 50')
  y2 <- y2 - 4.5
  draw_message(px['K'], px['B'], y2, 'ipmitool -I lanplus -E fru')
  y <- par_bottom - 4
  draw_message(px['B'], px['K'], y, 'Power / SDR / SEL / FRU data', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['K'], px['C'], y, 'Write to collection/ipmi/<node>.json')
  y <- y - 5
  draw_message(px['K'], px['K'], y, 'cops_merge_collection()', self = TRUE)
  y <- y - 5
  draw_message(px['K'], px['C'], y, 'Write merged snapshot')
  finish_svg(out, 'IPMI collection sequence')
}

draw_sol_console <- function() {
  out <- file.path(out_dir, 'sequence-sol-console.svg')
  W <- 110
  H <- 95
  start_svg(out, 12, 9, W, H)
  parts <- list(
    U = list(x = 15, label = c('User', '(Admin)')),
    S = list(x = 35, label = c('Shiny', 'Server')),
    T = list(x = 55, label = c('tmux', '(cops-sol-{node})')),
    H = list(x = 75, label = c('<COPS_MGMT>', '(local)')),
    B = list(x = 95, label = c('BMC'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 87
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 14)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 80
  draw_message(px['U'], px['S'], y, 'Click "Open Console"')
  y <- y - 5
  draw_message(px['S'], px['S'], y, 'cops_guard(admin)', self = TRUE)
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux new-session (if not exists)')
  y <- y - 5
  draw_message(px['T'], px['H'], y, 'local ipmitool on <COPS_MGMT>')
  y <- y - 5
  draw_message(px['H'], px['H'], y, 'Export IPMI_PASSWORD', self = TRUE)
  y <- y - 5
  draw_message(px['H'], px['B'], y, 'ipmitool -I lanplus -E sol deactivate')
  y <- y - 5
  draw_message(px['H'], px['B'], y, 'ipmitool -I lanplus -E sol activate')
  y <- y - 5
  draw_message(px['B'], px['H'], y, 'SOL stream', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['H'], px['T'], y, 'PTY data', return_arrow = TRUE)
  y <- y - 5
  loop_top <- y + 2
  loop_bottom <- y - 13
  draw_block(px['S'] - 4, px['U'] + 4, loop_top, loop_bottom, 'loop Every 500ms', lty = 'dashed')
  y2 <- loop_top - 4
  draw_message(px['S'], px['T'], y2, 'tmux capture-pane')
  y2 <- y2 - 5
  draw_message(px['T'], px['S'], y2, 'Captured text', return_arrow = TRUE)
  y2 <- y2 - 5
  draw_message(px['S'], px['U'], y2, 'sendCustomMessage("sol_update")', return_arrow = TRUE)
  y <- loop_bottom - 4
  draw_message(px['U'], px['S'], y, 'Type text + Enter')
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux send-keys -l')
  y <- y - 5
  draw_message(px['T'], px['H'], y, 'PTY input')
  y <- y - 5
  draw_message(px['H'], px['B'], y, 'SOL input')
  y <- y - 5
  draw_message(px['U'], px['S'], y, 'Click "Disconnect"')
  y <- y - 5
  draw_message(px['S'], px['T'], y, 'tmux kill-session')
  y <- y - 5
  draw_message(px['T'], px['H'], y, 'ipmitool exits')
  y <- y - 5
  draw_message(px['H'], px['B'], y, 'ipmitool sol deactivate')
  finish_svg(out, 'SOL console sequence')
}

draw_gpu_collection <- function() {
  out <- file.path(out_dir, 'sequence-gpu-collection.svg')
  W <- 90
  H <- 75
  start_svg(out, 11, 7, W, H)
  parts <- list(
    M = list(x = 15, label = c('Merge', 'Engine')),
    S = list(x = 38, label = c('SSH', 'Collector')),
    N = list(x = 60, label = c('Compute Node', '(GPU)')),
    C = list(x = 80, label = c('Cache'))
  )
  px <- vapply(parts, function(p) p$x, numeric(1))
  yp <- 67
  for (p in parts) {
    draw_participant(p$x, yp, p$label, w = 14)
    draw_lifeline(p$x, yp - 3.5)
  }
  y <- 60
  draw_message(px['M'], px['M'], y, 'Check Slurm GRES for GPU expectation', self = TRUE)
  y <- y - 5
  alt_top <- y + 2
  alt_bottom <- y - 30
  draw_block(px['M'] - 4, px['N'] + 4, alt_top, alt_bottom, 'alt GRES indicates GPUs', lty = 'dashed')
  y <- alt_top - 4
  draw_message(px['M'], px['S'], y, 'Include node in SSH target set')
  y <- y - 5
  draw_message(px['S'], px['N'], y, 'ssh (single session, base64 probe)')
  y <- y - 5
  draw_message(px['N'], px['N'], y, 'nvidia-smi --query-gpu=...', self = TRUE)
  y <- y - 5
  draw_message(px['N'], px['S'], y, 'Per-GPU metrics (16 fields)', return_arrow = TRUE)
  y <- y - 5
  draw_message(px['S'], px['C'], y, 'Write to collection/ssh/<node>.json')
  y <- y - 6
  text(px['M'] - 3, y + 1, 'else No GPUs (CPU node)',
       cex = 0.6, adj = c(0, 1), col = '#555555')
  y <- y - 3
  draw_message(px['M'], px['C'], y, 'gpu.status = "not_applicable"')
  y <- y - 4
  draw_note(px['C'], y,
            c('Renders "CPU NODE" in UI', 'GPU absence is NOT an error'), w = 26, h = 5)
  y <- alt_bottom - 4
  draw_message(px['M'], px['C'], y, 'Merge GPU data into node record')
  finish_svg(out, 'GPU data collection sequence')
}

# Generate all SVGs ------------------------------------------------------------

draw_data_flow()
draw_ssh_terminal()
draw_drawer_open()
draw_power_control()
draw_ipmi_collection()
draw_sol_console()
draw_gpu_collection()
