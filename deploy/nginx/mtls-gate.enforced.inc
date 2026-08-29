# MTLS_MODE=enforced: the request never reaches Shiny without a certificate
# validated by the Device CA and its current CRL.
if ($ssl_client_verify != SUCCESS) { return 496; }
