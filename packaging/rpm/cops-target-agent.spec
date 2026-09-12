# cops-target-agent — COPS Target Agent (node-side telemetry + identity +
# controlled lifecycle).  One RPM for compute/login/controller/vm-guest/
# hypervisor/generic profiles; the profile is chosen by `cops-agent setup`
# or /etc/cops-agent/agent.yml.
#
# Build:
#   rpmbuild -ba packaging/rpm/cops-target-agent.spec
# Publish (management host):
#   bin/cops-repo-publish RPMS/noarch/cops-target-agent-*.rpm
# or through the API: POST /api/v1/releases/publish {"path": ".../x.rpm"}

Name:           cops-target-agent
Version:        1.1.0
Release:        0.dev6%{?dist}
Summary:        COPS Target Agent — telemetry, identity and lifecycle agent
License:        Proprietary
URL:            https://copmgmt/cops-repo
BuildArch:      noarch

Requires:       python3 >= 3.6
Requires:       openssl
Requires:       systemd
Requires(pre):  shadow-utils

# The unprivileged runtime account.  nologin, locked, no SSH keys, no sudo.
# %sysusers_requires_compat comes from systemd-rpm-macros (EL9/Fedora); on
# EL8 `Requires: systemd` above already pulls in systemd-sysusers.
%{?sysusers_requires_compat}

Source0:        cops-agent-%{version}.tar.gz

# Shebang mangling: on EL8 rpmbuild rewrites "#!/usr/bin/env python3" to the
# build host's %__python3 (platform-python).  Point it at the distro-stable
# interpreter path so the package installs on EL8 and EL9 alike.
%global __python3 /usr/bin/python3

%description
The COPS Target Agent is the managed endpoint for the COPS operations
platform.  It exposes the /api/v1 telemetry and identity surface on port
3835, heartbeats to COPS management, and performs a fixed set of privileged
operations (agent.update / host.reboot / host.shutdown) through cops-privd,
a root Unix-socket broker that never accepts arbitrary commands.

%prep
%setup -q -n cops-agent-%{version}

%build
# Pure Python — byte-compile for the platform interpreter.
%{__python3} -m compileall -q agent/cops_agent || true

%install
rm -rf %{buildroot}
# Agent package + launchers.
mkdir -p %{buildroot}/usr/lib/cops-agent
cp -a agent/cops_agent %{buildroot}/usr/lib/cops-agent/
mkdir -p %{buildroot}/%{_bindir}
install -m 0755 bin/cops-agent  %{buildroot}/%{_bindir}/cops-agent
install -m 0755 bin/cops-privd  %{buildroot}/%{_bindir}/cops-privd
# Exporter compatibility shim (transitional).
install -m 0755 bin/cops-exporter %{buildroot}/%{_bindir}/cops-exporter
# systemd units.
mkdir -p %{buildroot}/%{_unitdir}
install -m 0644 packaging/rpm/systemd/cops-agent.service \
    %{buildroot}/%{_unitdir}/cops-agent.service
install -m 0644 packaging/rpm/systemd/cops-privd.service \
    %{buildroot}/%{_unitdir}/cops-privd.service
# sysusers + tmpfiles.
mkdir -p %{buildroot}/%{_sysusersdir} %{buildroot}/%{_tmpfilesdir}
install -m 0644 packaging/rpm/sysusers.d/cops-agent.conf \
    %{buildroot}/%{_sysusersdir}/cops-agent.conf
install -m 0644 packaging/rpm/tmpfiles.d/cops-agent.conf \
    %{buildroot}/%{_tmpfilesdir}/cops-agent.conf
# Configuration skeleton (site overrides preserved by %config(noreplace)).
mkdir -p %{buildroot}/%{_sysconfdir}/cops-agent
install -m 0640 packaging/rpm/agent.yml %{buildroot}/%{_sysconfdir}/cops-agent/agent.yml
# Version marker — agent_version() reports this so installed_version in the
# registry always matches the package, not a hardcoded fallback.
mkdir -p %{buildroot}/usr/share/cops-agent
echo "%{version}" > %{buildroot}/usr/share/cops-agent/VERSION
# State dirs.
mkdir -p %{buildroot}/%{_sharedstatedir}/cops-agent
# Do not ship byte-compiled files: .pyc artifacts would pin the package to the
# build host's interpreter (e.g. /usr/libexec/platform-python on EL8) and are
# regenerated on first run on the target.
find %{buildroot}/usr/lib/cops-agent -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || :

# NOTE: keep scriptlets free of rpm-macro names and backticks — both expand
# or execute even inside comments (a `%sysusers_create_package` mention and a
# `cops-agent setup` backtick once ran the interactive setup at install time).

%pre
systemd-sysusers %{_sysusersdir}/cops-agent.conf >/dev/null 2>&1 || :

%post
systemd-sysusers %{_sysusersdir}/cops-agent.conf >/dev/null 2>&1 || :
systemd-tmpfiles --create cops-agent.conf >/dev/null 2>&1 || :
systemctl daemon-reload >/dev/null 2>&1 || :
if [ $1 -eq 1 ]; then
    systemctl --no-reload preset cops-agent.service cops-privd.service >/dev/null 2>&1 || :
fi
systemctl start cops-privd.service >/dev/null 2>&1 || :

%preun
if [ $1 -eq 0 ]; then
    systemctl --no-reload disable --now cops-agent.service cops-privd.service >/dev/null 2>&1 || :
fi

%postun
if [ $1 -ge 1 ]; then
    systemctl daemon-reload >/dev/null 2>&1 || :
    systemctl try-restart cops-agent.service cops-privd.service >/dev/null 2>&1 || :
fi

%files
/usr/lib/cops-agent/cops_agent
%{_bindir}/cops-agent
%{_bindir}/cops-privd
%{_bindir}/cops-exporter
%{_unitdir}/cops-agent.service
%{_unitdir}/cops-privd.service
%{_sysusersdir}/cops-agent.conf
%{_tmpfilesdir}/cops-agent.conf
%config(noreplace) %attr(0640,root,cops-agent) %{_sysconfdir}/cops-agent/agent.yml
%dir %attr(0750,cops-agent,cops-agent) %{_sharedstatedir}/cops-agent
/usr/share/cops-agent/VERSION

%changelog
* Fri Sep 12 2026 COPS Team <ops@copmgmt> - 1.0.1-1
- Enrollment hardening: TLS verification on by default (--insecure is an
  explicit opt-in), cops-agent yum repo written at setup, daemon heartbeat
  health fix, bounded desired-state updates.

* Fri Sep 12 2026 COPS Team <ops@copmgmt> - 1.0.0-1
- Initial cops-target-agent packaging: cops-agent + cops-privd, profiles,
  identity/heartbeat endpoints, enrollment hooks, exporter compat wrapper.
