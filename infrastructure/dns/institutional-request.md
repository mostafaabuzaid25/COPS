# DNS change request — institutional DNS (Option B)

Submit to the DNS authority that owns `cops.case.edu`
(`hpc-idm1t`/`hpc-idm2t` administrators). Replace `〈…〉` with allocated
addresses before sending. **Submit only after Stage-2 approval.**

---

Subject: A/CNAME records for COPS infrastructure (PKI/CA endpoint)

Please create the following records. Purpose: internal certificate
authority endpoint and its supporting hosts for the COPS platform. All
targets are internal management-network addresses.

| Name | Type | Value | TTL | Notes |
| --- | --- | --- | --- | --- |
| ca.cops.case.edu | A | 〈VIP_CA〉 | 120 | load-balanced ACME/CA endpoint |
| ca01.cops.case.edu | A | 〈CA01_IP〉 | 300 | CA node 1 |
| ca02.cops.case.edu | A | 〈CA02_IP〉 | 300 | CA node 2 |
| pki-db01.cops.case.edu | A | 〈DB01_IP〉 | 300 | CA database member |
| pki-db02.cops.case.edu | A | 〈DB02_IP〉 | 300 | CA database member |
| pki-db03.cops.case.edu | A | 〈DB03_IP〉 | 300 | CA database member |
| pki-lb01.cops.case.edu | A | 〈LB01_IP〉 | 300 | CA load balancer |
| pki-lb02.cops.case.edu | A | 〈LB02_IP〉 | 300 | CA load balancer |

We are **not** requesting any change to the existing `cops.case.edu`
CNAME → `cops.UTECH.CWRU.Edu` or to the `case.edu` zone.

Optional follow-up (only if Option A is chosen later): delegation of a
child zone (e.g. `infra.cops.case.edu`) with NS records to
`dns01`/`dns02` — separate request, not part of this one.
