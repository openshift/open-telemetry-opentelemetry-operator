#!/bin/bash
# This script creates a CA and a server certificate for the gateway collector. The gateway gets
# the server certificate and key in a Secret, the senders in the tenant namespaces get the CA
# certificate in a ConfigMap. It uses no OpenShift API, so it works on any Kubernetes cluster.
# It needs the openssl command.
set -euo pipefail

GATEWAY_SERVICE="chainsaw-k8sauth-gw-collector"
TENANT_NAMESPACES=(chainsaw-k8sauth-team-a chainsaw-k8sauth-team-b chainsaw-k8sauth-team-c)

CERT_DIR=$(mktemp -d)
trap 'rm -rf -- "${CERT_DIR:?}"' EXIT

# Runs openssl and shows its output only when it fails.
run_openssl() {
  if ! openssl "$@" > "$CERT_DIR/openssl.log" 2>&1; then
    cat "$CERT_DIR/openssl.log"
    echo "openssl $1 failed."
    exit 1
  fi
}

# The extensions are set here and not left to the openssl configuration of the machine, which
# differs between OpenSSL and LibreSSL.
cat > "$CERT_DIR/ca.cnf" <<CNF
[ req ]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[ dn ]
CN = chainsaw-k8sauth-authz-ca
[ v3_ca ]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
CNF

cat > "$CERT_DIR/server.cnf" <<CNF
[ req ]
distinguished_name = dn
prompt = no
[ dn ]
CN = $GATEWAY_SERVICE
CNF

cat > "$CERT_DIR/server.ext" <<EXT
basicConstraints = CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:$GATEWAY_SERVICE, DNS:$GATEWAY_SERVICE.$NAMESPACE, DNS:$GATEWAY_SERVICE.$NAMESPACE.svc, DNS:$GATEWAY_SERVICE.$NAMESPACE.svc.cluster.local
EXT

# Both keys are ECDSA P-256. They are made with ecparam, which OpenSSL and LibreSSL both have.
run_openssl ecparam -name prime256v1 -genkey -noout -out "$CERT_DIR/ca.key"
run_openssl req -x509 -new -sha256 -days 30 -config "$CERT_DIR/ca.cnf" \
  -key "$CERT_DIR/ca.key" -out "$CERT_DIR/ca.crt"
run_openssl ecparam -name prime256v1 -genkey -noout -out "$CERT_DIR/server.key"
run_openssl req -new -sha256 -config "$CERT_DIR/server.cnf" \
  -key "$CERT_DIR/server.key" -out "$CERT_DIR/server.csr"
run_openssl x509 -req -sha256 -days 30 \
  -in "$CERT_DIR/server.csr" -CA "$CERT_DIR/ca.crt" -CAkey "$CERT_DIR/ca.key" -CAcreateserial \
  -extfile "$CERT_DIR/server.ext" -out "$CERT_DIR/server.crt"
run_openssl verify -CAfile "$CERT_DIR/ca.crt" "$CERT_DIR/server.crt"

kubectl -n "$NAMESPACE" create secret generic chainsaw-k8sauth-server-cert \
  --from-file=server.crt="$CERT_DIR/server.crt" \
  --from-file=server.key="$CERT_DIR/server.key" \
  --dry-run=client -o yaml | kubectl apply -f -

for tenant in "${TENANT_NAMESPACES[@]}"; do
  kubectl -n "$tenant" create configmap chainsaw-k8sauth-ca \
    --from-file=ca.crt="$CERT_DIR/ca.crt" \
    --dry-run=client -o yaml | kubectl apply -f -
done

echo "Created the server certificate Secret in $NAMESPACE and the CA ConfigMap in the tenant namespaces."
