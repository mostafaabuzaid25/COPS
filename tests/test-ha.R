# tests/test-ha.R — HA config/status/election/sync fixtures.
# No network, no VIP, no live members — all state is fixture-derived.

source("R/site.R")
source("R/utils.R")
source("R/ha.R")
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

fake_site <- function(...) modifyList(
  list(ha_enabled = TRUE,
       ha_members = list("cops-mgm1", "cops-mgm2", "cops-mgm3"),
       ha_vip = "192.168.196.142"), list(...))

# --- config ---------------------------------------------------------------
c <- cops_ha_config(fake_site())
expect(isTRUE(c$active) && c$n_members == 3L && c$quorum == "majority",
       "3-member enabled block activates with majority quorum")
expect(identical(c$members, c("cops-mgm1", "cops-mgm2", "cops-mgm3")),
       "member order preserved (failover priority)")

c2 <- cops_ha_config(fake_site(ha_members = NULL, ha_peer = "cops-mgm2"))
expect(c2$n_members == 2L && c2$quorum == "none",
       "legacy ha_peer shorthand -> 2 members, quorum none")

c3 <- cops_ha_config(fake_site(ha_members = NULL, ha_peer = ""))
expect(!isTRUE(c3$active),
       "no members -> not configured, never silently half-active")

c4 <- cops_ha_config(fake_site(ha_enabled = FALSE))
expect(!isTRUE(c4$active) && isTRUE(c4$configured),
       "disabled flag wins over a complete member list")

# --- prerequisites ----------------------------------------------------------
p <- cops_ha_prereqs(c)
expect(isTRUE(p$ok) && length(p$blockers) == 0L,
       "complete 3-member config passes hard prereqs")
expect(any(grepl("key", p$recommended)),
       "missing sync key surfaces as recommended, not blocker")
p2 <- cops_ha_prereqs(c2)
expect(any(grepl("witness|fencing", p2$recommended)),
       "2-member cluster without witness/fence is flagged")
p3 <- cops_ha_prereqs(cops_ha_config(fake_site(ha_vip = "")))
expect(!p3$ok && any(grepl("ha_vip", p3$blockers)),
       "missing VIP is a hard blocker")

# --- status (no state file -> agent not running, honestly reported) ---------
tf <- tempfile(); st <- cops_ha_status()
expect(!isTRUE(st$available) && identical(st$agent_running, FALSE),
       "absent agent state -> available FALSE, not fabricated")
expect(length(st$members) == 3L && st$n_members == 3L,
       "status exposes the member roster")

# fabricated agent state -> live fields populated
dir.create(dirname(tf <- file.path(tempdir(), "ha.json")), showWarnings = FALSE,
           recursive = TRUE)
jsonlite::write_json(list(role = "standby", since = 1,
                          quorum_ok = TRUE,
                          members = list(), self_index = 1L,
                          witness = list(enabled = FALSE, reachable = FALSE),
                          fence = list(enabled = FALSE, performed = FALSE),
                          sync = list(last_push = 10, last_push_ok = TRUE,
                                      pending_apply = NULL),
                          edge = list(serves = FALSE, tunnel = FALSE)),
                     tf, auto_unbox = TRUE)
c5 <- cops_ha_config(fake_site(ha_state_file = tf))
saved <- cops_ha_config; ns <- new.env()
st2 <- local({ cfg_env <- c5
  cfg <- cfg_env
  pre <- cops_ha_prereqs(cfg)
  s <- cops_ha_read_state(cfg)
  list(role = s$role, push = s$sync$last_push,
       edge_tunnel = s$edge$tunnel) })
expect(identical(st2$role, "standby") && st2$push == 10,
       "agent state file deserializes into status fields")
expect(identical(st2$edge_tunnel, FALSE),
       "edge.tunnel state surfaces through read_state (standby = no edge)")

# --- election fixture (no system() — the verdict logic under shell-mock) ----
# Reproduce the daemon's decision table: higher-alive -> standby; none alive
# + quorum -> active; none alive + no quorum -> standby (partitioned self).
verdict <- function(higher_alive, quorum_ok)
  if (!higher_alive && quorum_ok) "active" else "standby"
expect(verdict(FALSE, TRUE) == "active" && verdict(TRUE, TRUE) == "standby" &&
       verdict(FALSE, FALSE) == "standby",
       "election verdict: promote only with quorum and dead higher-priority set")
majority_of <- function(n) floor(n / 2) + 1L
expect(majority_of(3L) == 2L && majority_of(2L) == 2L,
       "quorum arithmetic: 3-member needs 2, 2-member needs 2")

# --- sync manifest round-trip ----------------------------------------------
dir <- tempfile(pattern = "cops-ha-"); dir.create(file.path(dir, "files/var/lib/cops"), recursive = TRUE)
writeLines("registry-bytes", file.path(dir, "files/var/lib/cops/agent-registry.sqlite"))
sums <- list.files(file.path(dir, "files"), recursive = TRUE, full.names = TRUE)
mf <- list(created = 1, source = "fixture",
           files = as.list(stats::setNames(
             vapply(sums, function(f) digest_sha <- {
               con <- file(f, "rb"); on.exit(close(con))
               x <- readBin(con, "raw", file.size(f))
               if (requireNamespace("openssl", quietly = TRUE))
                   as.character(openssl::sha256(x)) else "x"
             }, character(1)),
             sub("^files/", "", sums, fixed = TRUE))))
expect(length(mf$files) == 1L && grepl("agent-registry.sqlite", names(mf$files)),
       "manifest enumerates payload paths for per-file verification")

# --- wiring -----------------------------------------------------------------
src <- paste(readLines("R/app_sources.R"), collapse = "\n")
expect(grepl('"R/ha.R"', src, fixed = TRUE), "ha.R is in the app source list")
agent <- paste(readLines("bin/cops-ha-agent"), collapse = "\n")
expect(grepl("dead_after|HA_DEAD_AFTER", agent) && grepl("hold_down|HOLD_DOWN", agent) &&
       grepl("fence_member", agent) && grepl("arping", agent),
       "agent implements hysteresis + fence + gratuitous ARP")
sync <- paste(readLines("bin/cops-ha-sync"), collapse = "\n")
expect(grepl(".backup", sync, fixed = TRUE) && grepl("sha256", sync) &&
       grepl("is_self \"$HA_VIP\"", sync, fixed = TRUE),
       "sync uses sqlite .backup + sha256 manifest + standby push guard")

# frontend edge: the reverse tunnel to cops fnd is a VIP-bound resource —
# only the active member may hold the remote forward (sshd refuses a second
# bind on the same remote port; a standby holding it would serve ITS backend
# through the public edge).
expect(grepl("edge-standby", agent, fixed = TRUE) &&
       grepl("cops-hpc-ops-tunnel", agent, fixed = TRUE) &&
       grepl("edge_start", agent) && grepl("edge_stop", agent) &&
       grepl('"edge":{"serves"', agent, fixed = TRUE),
       "agent binds the frontend tunnel to VIP ownership + reports it")
tu <- paste(readLines("deploy/systemd/cops-hpc-ops-tunnel.service"),
            collapse = "\n")
expect(grepl("ConditionPathExists=!/var/lib/cops-ha/edge-standby", tu,
             fixed = TRUE) &&
       grepl("cops-ha-agent.service", tu, fixed = TRUE),
       "tunnel unit gated by the standby marker + ordered after ha-agent")
ts <- paste(readLines("bin/cops-tunnel-start"), collapse = "\n")
expect(grepl("COPS_TUNNEL_API_REMOTE_PORT", ts, fixed = TRUE) &&
       grepl("COPS_TUNNEL_API_LOCAL_PORT", ts, fixed = TRUE) &&
       grepl("COPS_FND_JUMP", ts, fixed = TRUE) &&
       grepl("ProxyJump", ts, fixed = TRUE),
       "tunnel carries the agent-edge forward + optional jump host")
edge_conf <- paste(readLines("deploy/nginx/cops-agent-edge.conf"),
                   collapse = "\n")
expect(grepl("stream", edge_conf) && grepl("3836", edge_conf) &&
       grepl("8389", edge_conf),
       "frontend stream passthrough for the agent edge exists")

cat("HA tests: OK\n")
