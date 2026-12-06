"""``cops-agent`` command-line entry point.

Subcommands:
    serve       run the agent HTTP/mTLS API (default)
    setup       interactive or non-interactive profile+enrollment bootstrap
    identity    print the discovered identity JSON (diagnostic)
    heartbeat   send a single heartbeat to the management server
    version     print agent version/build
"""

import argparse
import io
import json
import sys
import threading

from . import SCHEMA_VERSION, __version__
from .config import AgentConfig, PROFILES, PROFILE_ALIASES
from .scheduler import Scheduler


def _harden_stdio():
    """Make stdout/stderr immune to locale encoding crashes.

    Fleet shells (xdsh/pdsh/cron) commonly run ``LC_ALL=C`` — on Python 3.6
    that leaves ``sys.stdout`` as ASCII strict, so a single non-ASCII
    character in a ``print`` raises ``UnicodeEncodeError`` and kills the
    command with exit 1 (seen in production on the enrollment-reuse path).
    Re-wrap the binary buffers as UTF-8 ``errors=replace`` so no message
    can ever crash the CLI.  Skips streams without a ``.buffer`` (StringIO
    under test harnesses) and streams already UTF-8.
    """
    for name in ("stdout", "stderr"):
        stream = getattr(sys, name, None)
        buf = getattr(stream, "buffer", None)
        if buf is None:
            continue
        enc = (getattr(stream, "encoding", "") or "").lower()
        if enc in ("utf-8", "utf8"):
            continue
        try:
            if name == "stderr":
                setattr(sys, name, io.TextIOWrapper(
                    buf, encoding="utf-8", errors="replace",
                    write_through=True))
            else:
                setattr(sys, name, io.TextIOWrapper(
                    buf, encoding="utf-8", errors="replace",
                    line_buffering=getattr(stream, "line_buffering", True)))
        except Exception:
            pass


def _register_collectors(cfg, scheduler):
    """Wire profile collectors into the scheduler cache."""
    from .collectors import system as system_mod
    from .collectors import slurm as slurm_mod
    from .collectors import identity as identity_mod
    from .collectors import user_activity as ua_mod
    from .collectors import virt as virt_mod

    scheduler.register("cpu", system_mod.api_cpu, "fast")
    scheduler.register("memory", system_mod.api_memory, "fast")
    scheduler.register("network", system_mod.api_network, "fast")
    scheduler.register("utilization", system_mod.api_utilization, "fast")
    scheduler.register("storage", system_mod.api_storage, "medium")
    scheduler.register("processes", system_mod.api_processes, "medium")
    scheduler.register("users", system_mod.api_users, "medium")
    scheduler.register("services",
                       lambda: system_mod.api_services(None), "medium")
    scheduler.register("inventory", system_mod.api_inventory, "slow")
    scheduler.register("identity",
                       lambda: identity_mod.collect_identity(cfg), "identity")
    if cfg.collector_enabled("slurm_controller"):
        scheduler.register(
            "slurm_identity_map",
            lambda: (slurm_mod.api_slurm_identity_map() or {}).get("data"),
            "slurm")
    if cfg.collector_enabled("user_activity"):
        scheduler.register("user_activity",
                           lambda: ua_mod.collect_user_activity(cfg), "medium")
    if cfg.collector_enabled("virt_host"):
        scheduler.register("vms",
                           lambda: (virt_mod.api_vms(cfg) or {}).get("data"),
                           "medium")


def cmd_serve(args):
    from .server import build_server
    from .heartbeat import HeartbeatLoop
    from .updater import updater_available

    cfg = AgentConfig(path=args.config)
    if args.port:
        cfg.port = args.port
    if args.address:
        cfg.address = args.address
    if args.profile:
        # CLI boundary normalization — legacy tokens resolve to their
        # canonical key before they reach the effective profile.
        cfg.profile = PROFILE_ALIASES.get(args.profile, args.profile)
        # CLI override = operator lock for this process.
        cfg.configured_profile = cfg.profile
        cfg.profile_mode = "locked"
        cfg.profile_source = "operator_lock"

    # BMC account provisioning — one-shot per node.  Runs in a daemon
    # thread: when the account record already exists (acked or still
    # riding the beat) this costs a single file stat and skips — a plain
    # service restart must not rotate the BMC password; when no record
    # exists (fresh install on a node with an IPMI driver, or an update
    # landing this lane) the in-band ipmi-config commit runs once in the
    # background.  Never blocks service start.
    try:
        from .bmc_provision import has_account, provision
        if not has_account(cfg):
            # Journal-visible lifecycle: the thread is daemon — a second
            # restart mid-scan kills it silently.  A "starting" line with
            # no outcome in the journal is that signature.
            def _prov():
                try:
                    sys.stderr.write(
                        "cops-agent: bmc provision attempt starting\n")
                    rec = provision(cfg)
                    sys.stderr.write(
                        "cops-agent: bmc provision %s\n"
                        % ("succeeded" if rec else "failed"))
                except Exception as e:
                    sys.stderr.write(
                        "cops-agent: bmc provision died: %s: %s\n"
                        % (type(e).__name__, e))
            threading.Thread(target=_prov, daemon=True).start()
        else:
            # VNC companion lane — a record provisioned before VNC
            # support landed gets one in-band attempt (the recorded
            # result, success or unsupported, stops further retries).
            from .vnc_provision import needs_vnc, provision_vnc
            if needs_vnc(cfg):
                threading.Thread(target=provision_vnc, args=(cfg,),
                                 daemon=True).start()
    except Exception:
        pass

    # Bundled lldpd — F4 topology evidence needs a neighbor table on every
    # node and fleet package managers are unreachable.  Stages the vendored
    # binaries + spawns the receive-only daemon unless an operator-owned
    # client/daemon already answers.  Daemon thread: never delays serve.
    try:
        from .lldpd_ensure import ensure as _ensure_lldpd
        threading.Thread(target=_ensure_lldpd, daemon=True).start()
    except Exception:
        pass

    scheduler = Scheduler()
    _register_collectors(cfg, scheduler)
    server = build_server(cfg, scheduler)
    state = server.agent_state

    hb = None
    tp = None
    if cfg.server:
        from .actions import _canonical_body  # noqa: F401

        def _profile_check():
            """Reconcile the effective profile every beat; live-
            reconfigure the collector set when it changed (no restart)."""
            try:
                if cfg.refresh_profile():
                    scheduler.reconfigure(
                        lambda s: _register_collectors(cfg, s))
                    sys.stderr.write(
                        "cops-agent: profile reconciled %s -> %s "
                        "(auto)\n" % (cfg.profile_previous, cfg.profile))
            except Exception as e:
                sys.stderr.write("cops-agent: profile check failed: %s\n"
                                 % e)

        hb = HeartbeatLoop(
            cfg,
            lambda: state.identity(
                max_age=max(600, int(cfg.heartbeat_sec) * 2)),
            lambda: state.health(),
            desired_state_fn=lambda d: _apply_desired_state(cfg, state, d),
            profile_check_fn=_profile_check)
        hb.start()

        # Opt-in telemetry push — supplements the pull sweep (which stays
        # authoritative).  Only runs when both sides opted in: the node
        # flag here, and COPS_AGENT_TELEMETRY_PUSH on the edge.
        if getattr(cfg, "telemetry_push", False):
            from .telemetry_push import TelemetryPushLoop
            tp = TelemetryPushLoop(
                cfg,
                lambda: state.identity(
                    max_age=max(600, int(cfg.heartbeat_sec) * 2)))
            tp.start()

    scheduler.start()
    sys.stderr.write(
        "cops-agent listening on %s:%d (profile=%s version=%s updater=%s)\n"
        % (cfg.address, cfg.port, cfg.profile, cfg.version,
           updater_available(cfg)))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        sys.stderr.write("Shutting down\n")
    finally:
        scheduler.stop()
        if hb:
            hb.stop()
        if tp:
            tp.stop()
    return 0


def _apply_desired_state(cfg, state, desired):
    """Desired-state update — converges on the SAME authenticated update flow.

    The heartbeat reply's desired agent_version triggers the identical
    cops-updater path a direct dispatch would use.  A desired ``profile``
    that differs from the current effective profile converges the same
    way — as a CLEAN REPROVISION (uninstall + state purge + reinstall +
    ``setup <profile>``), so an operator assignment landing while the
    node was unreachable still applies on its next check-in.  Only
    applied when the agent has management-channel credentials (token or
    mTLS).
    """
    want = (desired or {}).get("agent_version")
    want_prof = str((desired or {}).get("profile") or "").strip()
    if want_prof:
        want_prof = PROFILE_ALIASES.get(want_prof, want_prof)
    ver_pending = want and str(want) != str(cfg.version)
    cur_prof = str(getattr(cfg, "profile", "") or "")
    # `auto` means unassign: pending while the node holds any effective
    # profile; a node already running unassigned is converged.
    if want_prof == "auto":
        prof_pending = bool(cur_prof and cur_prof != "auto")
    else:
        prof_pending = want_prof and want_prof != cur_prof
    if not ver_pending and not prof_pending:
        return
    if not (cfg.has_mtls() or cfg.token):
        return
    from .updater import updater_available, job_status, update_agent
    if not updater_available(cfg):
        return
    # Deterministic request_id — the updater tracks one job per desired
    # state, so the heartbeat can gate re-dispatch on job state instead
    # of retrying a failing update every tick.  A profile change gets its
    # own rid space so a completed version job never masks it.
    ver = str(want) if ver_pending else str(cfg.version)
    if ver == "latest":
        ver = str(cfg.version)
    request_id = ("desired-%s-p%s" % (ver, want_prof)) if prof_pending \
        else "desired-%s" % ver
    try:
        st = job_status(cfg, request_id, timeout=10)
        job = ((st or {}).get("data") or {}).get("job") or {}
        jstate = job.get("state")
        if jstate in ("queued", "running", "success"):
            return
        if jstate == "failed":
            import time as _t
            if _t.time() - float(job.get("updated_at") or 0) < 300:
                return
    except Exception:
        pass
    try:
        update_agent(cfg, request_id, desired_version=ver, timeout=30,
                     clean=prof_pending, profile=want_prof)
        sys.stderr.write("cops-agent: desired-state %s accepted "
                         "(%s)\n" %
                         ("reprovision to profile %s" % want_prof
                          if prof_pending else "update to %s" % want,
                          request_id))
    except Exception as e:
        sys.stderr.write("cops-agent: desired-state update failed: %s\n" % e)


def cmd_identity(args):
    cfg = AgentConfig(path=args.config)
    if args.profile:
        cfg.profile = PROFILE_ALIASES.get(args.profile, args.profile)
    from .collectors.identity import collect_identity
    print(json.dumps(collect_identity(cfg), indent=2, sort_keys=True))
    return 0


def cmd_heartbeat(args):
    cfg = AgentConfig(path=args.config)
    if args.server:
        cfg.server = args.server.rstrip("/")
    if not cfg.server:
        sys.stderr.write("no server configured (set --server or "
                         "server: in agent.yml)\n")
        return 2
    from .collectors.identity import collect_identity
    from .heartbeat import post_heartbeat
    reply = post_heartbeat(cfg,
                           lambda: collect_identity(cfg),
                           lambda: {"status": "ok"})
    print(json.dumps(reply if reply is not None else
                     {"ok": False, "error": "no reply"}, indent=2))
    return 0 if reply else 1


def main(argv=None):
    _harden_stdio()
    parser = argparse.ArgumentParser(prog="cops-agent",
                                   description="COPS Target Agent")
    parser.add_argument("--config", help="agent.yml path")
    sub = parser.add_subparsers(dest="cmd")

    _profile_choices = list(PROFILES) + list(PROFILE_ALIASES)

    p = sub.add_parser("serve", help="run the agent API")
    p.add_argument("--port", type=int, help="listen port (default 3835)")
    p.add_argument("--address", help="listen address")
    p.add_argument("--profile", choices=_profile_choices,
                   help="override profile")
    p.add_argument("--config", help="agent.yml path")

    p = sub.add_parser("setup", help="profile + enrollment bootstrap")
    p.add_argument("role", nargs="?",
                   choices=_profile_choices + ["auto"],
                   help="node role: cpu, gpu, smp, management, "
                        "cluster-head, cluster-login, storage, oob, dtn, "
                        "or 'auto' — unassigned, runs generic collectors "
                        "until the operator assigns a role (default)")
    p.add_argument("--profile", choices=_profile_choices)
    p.add_argument("--lock", action="store_true",
                   help="explicitly lock the chosen profile — the only "
                        "way an operator pins a profile on the node "
                        "(automatic installs never create a lock)")
    p.add_argument("--key", help="repo key (package-index access only — "
                                 "NOT enrollment authority); also read "
                                 "from /etc/cops-agent/repo.key or "
                                 "COPS_REPO_KEY")
    p.add_argument("--server")
    p.add_argument("--ca-cert",
                   help="CA certificate to verify the enrollment server "
                        "with (installed as ca.crt; fetch it from "
                        "GET /api/v1/agents/ca and verify its SHA-256 "
                        "fingerprint against Agent Management).  Required "
                        "for private-CA servers — there is no insecure "
                        "opt-out.")
    p.add_argument("--enrollment-token")
    p.add_argument("--non-interactive", action="store_true")
    p.add_argument("--config", help="agent.yml path")
    p.add_argument("--agent-id-file")
    p.add_argument("--version")

    p = sub.add_parser("identity", help="print discovered identity JSON")
    p.add_argument("--profile", choices=_profile_choices)
    p.add_argument("--config")

    p = sub.add_parser("heartbeat", help="send a single heartbeat")
    p.add_argument("--server")
    p.add_argument("--config")

    p = sub.add_parser(
        "profile-reconcile",
        help="resolve + print the effective profile JSON "
             "(configured assignment wins, else hardware detection, "
             "else persisted effective; consumed by the staged "
             "updater's PROFILE_RECONCILING stage and the installer)")
    p.add_argument("--config")

    p = sub.add_parser(
        "profile-detect",
        help="print the full hardware-detection report JSON "
             "(detected profile, confidence, evidence)")
    p.add_argument("--config")

    p = sub.add_parser(
        "bmc-provision",
        help="provision the dedicated in-band BMC account via FreeIPMI "
             "(best-effort; prints the account JSON or null)")
    p.add_argument("--config")

    p = sub.add_parser(
        "vnc-provision",
        help="provision the BMC VNC server in-band via racadm "
             "(best-effort; prints the vnc block or null)")
    p.add_argument("--config")

    p = sub.add_parser(
        "ssh-access",
        help="print the SSH certificate-exchange request block and "
             "applied state (diagnostic)")
    p.add_argument("--config")

    sub.add_parser("version", help="print version")

    sub.add_parser("units", help="(re)write the systemd unit files")

    args = parser.parse_args(argv)
    cmd = args.cmd or "serve"
    if cmd == "serve":
        return cmd_serve(args)
    if cmd == "setup":
        from .enroll import cmd_setup
        return cmd_setup(args)
    if cmd == "identity":
        return cmd_identity(args)
    if cmd == "heartbeat":
        return cmd_heartbeat(args)
    if cmd == "profile-reconcile":
        cfg = AgentConfig(path=args.config)
        print(json.dumps({
            "profile_mode": cfg.profile_mode,
            "effective_profile": cfg.profile,
            "configured_profile": cfg.configured_profile,
            "detected_profile": getattr(cfg, "detected_profile", ""),
            "detector_schema": getattr(cfg, "detector_schema", 0),
            "previous_profile": cfg.profile_previous,
            "profile_source": cfg.profile_source,
        }, indent=2, sort_keys=True))
        return 0
    if cmd == "profile-detect":
        try:
            from .profile_detect import profile_report
        except Exception as e:
            sys.stderr.write("profile-detect: detector unavailable: %s\n" % e)
            return 1
        try:
            cfg = AgentConfig(path=args.config)
        except Exception:
            cfg = None
        print(json.dumps(profile_report(cfg=cfg), indent=2,
                         sort_keys=True, default=str))
        return 0
    if cmd == "bmc-provision":
        from .bmc_provision import provision
        cfg = AgentConfig(path=args.config)
        rec = provision(cfg)
        if rec is not None:
            # The password must not reach stdout/journal — it travels the
            # mTLS heartbeat only.
            rec = {k: v for k, v in rec.items() if k != "password"}
            if isinstance(rec.get("vnc"), dict):
                rec["vnc"] = {k: v for k, v in rec["vnc"].items()
                              if k != "password"}
        print(json.dumps(rec))
        return 0
    if cmd == "vnc-provision":
        from .vnc_provision import provision_vnc
        cfg = AgentConfig(path=args.config)
        vnc = provision_vnc(cfg)
        if isinstance(vnc, dict):
            vnc = {k: v for k, v in vnc.items() if k != "password"}
        print(json.dumps(vnc))
        return 0
    if cmd == "ssh-access":
        from .ssh_access import applied_serial, host_public_keys
        cfg = AgentConfig(path=args.config)
        print(json.dumps({
            "applied_serial": applied_serial(cfg),
            "host_keys": host_public_keys()}, indent=2, sort_keys=True))
        return 0
    if cmd == "version":
        print("cops-agent %s (api v1, schema %s)" % (__version__,
                                                   SCHEMA_VERSION))
        return 0
    if cmd == "units":
        from .units import ensure_units
        written = ensure_units()
        for path in written:
            print("wrote %s" % path)
        if not written:
            print("units already current")
        return 0
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
