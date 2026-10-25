# Mission Control Pro network and virtualization verification

> Historical implementation evidence: the frontend and Inventory fix are now on main. See [the approved verification and deployment follow-up](mission-control-pro-deployment.md) for current source, test results, remaining limits and activation status. Counts and approval statements below describe the earlier run.

The Network/VM gap checks pass **174/174 assertions**: **76/76** in the real fixture Shiny application, **67/67** against the actual network JavaScript, and **31/31** against the actual R VM-list renderer and repository styles. These are focused checks, separate from the complete application regression report.

## Verified fixes

The first Network Topology visit could remain at “Loading network topology…” even though the discovery read model was ready. The lazy script and Shiny renderUI could arrive in either order, and Shiny value events could precede asynchronous frame insertion. The client now binds the current DOM, observes only the existing network_body output for a new frame, and reuses the existing model/request handlers. Unrelated DOM mutations do not rebuild the graph or request a duplicate model. A replacement frame restores the cached model.

At 390px, the VM list retained its six DOM columns but the final OS column was clipped outside its wrapper. The drawer table wrapper now scrolls horizontally. The real R renderer regression proves that a native horizontal wheel reaches the OS column and that every original column, value and status KPI remains.

Only `www/network-topology.js` and `www/node-drawer.css` changed for these two fixes. Network read models, API routes, operation observers, VM services, permissions, profile classification, collection and VM lifecycle logic are unchanged by this work.

## Source-to-UI evidence

| Surface | Source and event path | Preserved fields and behavior | Actual evidence |
| --- | --- | --- | --- |
| Network initial flow | R/network_ui.R and R/app_server.R → cops:flow-model → www/network-topology.js | Existing model fingerprint, source counts, domains, subnet labels, findings and status | First entry renders without manual replay in both themes |
| Progressive graph | Subnet button → cops_network_flow_expand → cops:flow-nodes | Hardware group, cluster, hostname, interface, address and interface count | Native pointer expansion, Space/Enter cluster toggles and node activation |
| Network node drawer | cops_network_flow_node_target + node_click → existing drawer | Selected hostname, matching virt0 interface and NIC detail | Opens directly on Topology with the matching NIC callout |
| VM board | R/vm_ui.R → existing agent fleet virt_json | Ordinary operational profiles, host grouping, Standalone grouping, guest type, agent state and FQDN | Management-profile host and CPU / Cluster Login guests in both themes |
| VM guest identity | R/agent_ui.R cops_vm_guest_card | Type, full UUID and hypervisor; explicit “Not discovered” for the unbound guest | Both full UUIDs retained; actual identity cards fit at 390px |
| Host VM inventory | Load VMs → unchanged cops_svc_vm_list → existing /api/v1/vms → cops_vms_body | VM, State, vCPU, Memory, Guest agent, OS; VMs / Running / Stopped / Other | Three source rows; KPI values 3 / 1 / 1 / 1; OS reachable at 390px |

## Fixture isolation

The shared UI seed is unchanged by this work. The separate `tests/ui/mission-control-virtualization-seed.R` checks the development-instance flag, exact /tmp/cops-ui-verify workspace and all relevant registry, collection, config, auth and audit paths before writing.

It adds one management-profile hypervisor and two guests with CPU and Cluster Login profiles. Virtualization identity remains separate discovery evidence in virt_json. The network records use the reserved 198.18.10.0/24 range. The driver starts a read-only mock agent on loopback at an ephemeral port and routes only these fixture assets to it. Both observed agent requests are GET /api/v1/vms. No VM lifecycle or production operation executes.

The standalone R-renderer test clears inherited COPS settings, pins private temporary paths and runs the fixture guard before loading UI helpers. It does not call a backend.

## Browser results and artifacts

| Check | Current | Unchanged baseline |
| --- | --- | --- |
| Real Shiny Network/VM click paths | 76/76 PASS | Initial loading failure and later column-clipping failures retained as diagnostic evidence |
| Network bundle ordering and remount regression | 67/67 PASS | 43/67; 24 expected hydration/remount failures |
| Actual R VM-table renderer and native scrolling | 31/31 PASS | 29/31; the final column is unreachable at 390px in both themes |
| Related maintained R suites | test-agent-ui.R PASS; test-network-flow.R PASS | Existing contracts retained |

The actual application captures cover both themes at 1920×1080, 1440×900, 768px and 390px for the expanded graph and VM board. Guest and host detail captures include 1440px and 390px. The graph has a separate 125% layout-zoom capture, alongside its native Zoom in and Fit controls. This layout zoom uses CSS zoom; it is not a claim of testing every browser zoom setting.

Browser console/page errors: zero. Page/body horizontal overflow: zero in every captured state. Both Playwright traces and complete DOM/value evidence are retained.

- Full results, source hashes, 50 screenshots and two traces: `tests/ui/results/mission-control-network-vms/`.
- Actual-script results: `tests/ui/results/mission-control-network-ready/{after,baseline}/`.
- Real R-renderer results: `tests/ui/results/mission-control-vm-table/{after,baseline}/`.
- Initial loading, intermediate fixture diagnostics and the stronger 74/76 column-clipping run remain in their separate archived result directories.
- Terminal commands and output are also in `/var/log/cops/session.log`.

Representative captures: [light guest identity](../tests/ui/results/mission-control-network-vms/light/VM-guest-agent-390-identity-card.png), [dark guest identity](../tests/ui/results/mission-control-network-vms/dark/VM-guest-agent-390-identity-card.png), [dark expanded graph](../tests/ui/results/mission-control-network-vms/dark/network-expanded-390-flow.png), [light VM final columns](../tests/ui/results/mission-control-network-vms/light/VM-host-list-390-final-columns.png).

## Reproduction and limits

Run `node tests/test-mission-control-network-ready.js` and `node tests/test-mission-control-vm-table.js`. Passing the immutable baseline directory as the first argument produces the baseline failures. Run `bin/cops-ui-verify --driver mission-control-network-vms.js` with COPS_AGENT_PORT set to an unused ephemeral loopback port; the driver rejects the normal agent port.

Live hypervisor connectivity, VM start/shutdown/stop/reset, live infrastructure operations, and every role/capability combination remain unexecuted by this focused driver. It uses the existing authorized root fixture session. Restricted-role evidence is documented separately. This report does not replace the software-wide regression and remaining-gap accounting.
