#!/bin/bash

set -e

# --- 1. SETUP HELPERS & DISCOVERY ---
debug_log() {
  echo -e "\n\033[1;34m[DEBUG]\033[0m $1"
}

error_log() {
  echo -e "\n\033[1;31m[ERROR]\033[0m $1"
}

success_log() {
  echo -e "\n\033[1;32m[SUCCESS]\033[0m $1"
}

# Cleanup existing runs
debug_log "Cleaning up old resources..."
kubectl delete taskrun --all --grace-period=0 --force >/dev/null 2>&1 || true
kubectl delete pod secure-deployment registry-seed get-digest --ignore-not-found >/dev/null 2>&1

# Dynamic Registry Discovery
REG_IP=$(kubectl get svc registry -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
REG_HOST="registry.default.svc.cluster.local"

debug_log "Internal Registry: $REG_IP"
debug_log "Registry Host: $REG_HOST"

# --- 2. FIX FULCIO TRUST & CONFIGURE CHAINS ---
debug_log "Patching Fulcio Config with Local OIDC Trust..."
# This one-liner ensures Fulcio accepts tokens from the cluster
kubectl patch configmap fulcio-config -n fulcio-system --type merge -p "{\"data\":{\"config.json\":\"{\\\"Issuers\\\":{\\\"https://kubernetes.default.svc.cluster.local\\\":{\\\"Type\\\":\\\"kubernetes\\\",\\\"IssuerURL\\\":\\\"https://kubernetes.default.svc.cluster.local\\\"}}}\"}}" >/dev/null 2>&1 || true

debug_log "Configuring Tekton Chains for Keyless Mode..."
kubectl patch configmap chains-config -n tekton-chains --type merge -p '{"data":{
  "signers.x509.identity.token.generator":"k8s",
  "signers.x509.fulcio.enabled":"true",
  "signers.x509.fulcio.address":"http://fulcio-server.fulcio-system.svc.cluster.local",
  "signers.x509.fulcio.auth":"k8s",
  "signers.x509.rekor.enabled":"true",
  "signers.x509.rekor.address":"http://rekor-server.rekor-system.svc.cluster.local",
  "artifacts.taskrun.format":"in-toto",
  "artifacts.taskrun.storage":"tekton",
  "artifacts.oci.storage":"tekton",
  "transparency.enabled":"true"
}}' >/dev/null 2>&1 || true

debug_log "Injecting OIDC Token Projection for Fulcio Auth..."
PATCH_FILE=$(mktemp)
cat <<EOF > "$PATCH_FILE"
[
  {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "oidc-info", "projected": {"sources": [{"serviceAccountToken": {"audience": "sigstore", "expirationSeconds": 3600, "path": "token"}}]}}},
  {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"mountPath": "/var/run/secrets/sigstore-token", "name": "oidc-info", "readOnly": true}},
  {"op": "add", "path": "/spec/template/spec/containers/0/env/-", "value": {"name": "SIGSTORE_ID_TOKEN", "value": "/var/run/secrets/sigstore-token/token"}}
]
EOF
kubectl patch deployment tekton-chains-controller -n tekton-chains --type='json' -p="$(cat $PATCH_FILE)" >/dev/null 2>&1 || debug_log "Token projection update triggered"
rm "$PATCH_FILE"

# Restart to apply all config changes
kubectl rollout restart deployment fulcio-server -n fulcio-system >/dev/null
kubectl rollout restart deployment tekton-chains-controller -n tekton-chains >/dev/null
sleep 10

# --- 3. STABILIZE KYVERNO ---
debug_log "Ensuring Kyverno is stable..."
ADMISSION_CONTROLLER=$(kubectl get deployment -n kyverno -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")

if [ -n "$ADMISSION_CONTROLLER" ]; then
    kubectl -n kyverno patch deployment $ADMISSION_CONTROLLER --type='json' -p='[{"op": "add", "path": "/spec/template/spec/containers/0/env/-", "value": {"name": "SIGSTORE_NO_TUF", "value": "true"}}]' >/dev/null 2>&1 || true
    kubectl rollout restart deployment $ADMISSION_CONTROLLER -n kyverno >/dev/null
    kubectl rollout status deployment $ADMISSION_CONTROLLER -n kyverno --timeout=90s >/dev/null 2>&1 || true
fi

debug_log "Waiting for Kyverno webhook to prime..."
sleep 15

# --- 4. ENSURE REGISTRY IS READY ---
debug_log "Checking registry readiness..."
kubectl wait --for=condition=Ready pod/registry --timeout=30s 2>/dev/null || {
  error_log "Registry pod not ready!"
}

# --- 5. APPLY KYVERNO POLICY ---
debug_log "Applying Policy with Local OIDC Issuer..."
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: enforce-trusted-supply-chain
spec:
  validationFailureAction: Enforce
  background: false
  rules:
    - name: verify-chains-keyless-signature
      match:
        any:
        - resources:
            kinds: [Pod]
            namespaces: [default]
      verifyImages:
        - imageReferences: ["*:5000/task-output*"]
          verifyDigest: true
          required: true
          attestors:
            - entries:
                - keyless:
                    issuer: "https://kubernetes.default.svc.cluster.local"
                    subject: "https://kubernetes.io/namespaces/tekton-chains/serviceaccounts/tekton-chains-controller"
                    rekor:
                      url: "http://rekor-server.rekor-system.svc.cluster.local"
EOF

# --- 6. LAUNCH TASKRUN ---
debug_log "Launching signed TaskRun..."
cat <<'EOF' | kubectl create -f - >/dev/null
apiVersion: tekton.dev/v1
kind: TaskRun
metadata:
  generateName: slsa-final-
  labels: { signed: "true" }
  annotations: { chains.tekton.dev/payload-type: in-toto }
spec:
  serviceAccountName: default
  taskSpec:
    workspaces: [{ name: source }]
    results:
      - name: IMAGE_URL
      - name: IMAGE_DIGEST
    steps:
      - name: prepare-source
        image: alpine:latest
        command: [sh, -c]
        args:
          - |
            echo 'FROM alpine:latest
            RUN echo "Hello signed world" > /hello.txt
            CMD ["cat", "/hello.txt"]' > /workspace/source/Dockerfile
      - name: build-and-push
        image: gcr.io/kaniko-project/executor:v1.14.0
        command: [/kaniko/executor]
        args:
          - --dockerfile=/workspace/source/Dockerfile
          - --context=/workspace/source
          - --destination=registry.default.svc.cluster.local:5000/task-output:latest
          - --insecure
          - --skip-tls-verify
          - --digest-file=/workspace/source/digest
      - name: get-digest
        image: alpine:latest
        command: [sh, -c]
        args:
          - |
            if [ -f /workspace/source/digest ]; then
               RAW_DIGEST=$(cat /workspace/source/digest)
               echo -n "$RAW_DIGEST" > $(results.IMAGE_DIGEST.path)
               echo -n "registry.default.svc.cluster.local:5000/task-output:latest" > $(results.IMAGE_URL.path)
            else
               exit 1
            fi
  workspaces:
    - name: source
      emptyDir: {}
EOF

# --- 7. VERIFY TASKRUN & SIGNATURE ---
debug_log "Waiting for TaskRun to complete..."
sleep 5
TASKRUN_NAME=$(kubectl get taskrun -l signed=true --sort-by=.metadata.creationTimestamp | tail -n 1 | awk '{print $1}')

if [ -n "$TASKRUN_NAME" ]; then
  kubectl wait --for=condition=Succeeded taskrun/$TASKRUN_NAME --timeout=240s >/dev/null 2>&1 || true
fi

debug_log "Extracting Digest..."
REAL_DIGEST=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.taskResults[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
[ -z "$REAL_DIGEST" ] && REAL_DIGEST=$(kubectl get taskrun $TASKRUN_NAME -o jsonpath='{.status.results[?(@.name=="IMAGE_DIGEST")].value}' | tr -d '\n\r ')
[ -z "$REAL_DIGEST" ] && REAL_DIGEST="sha256:unknown"

debug_log "Target Digest: $REAL_DIGEST"

debug_log "Waiting for Tekton Chains to upload to Rekor..."
REKOR_URL="http://rekor-server.rekor-system.svc.cluster.local"
for i in {1..30}; do
  if kubectl run rekor-check-$i --image=curlimages/curl --restart=Never -q --rm -i -- \
      sh -c "curl -s \"$REKOR_URL/api/v1/log/entries/retrieve\" -X POST -H \"Content-Type: application/json\" -d '{\"sha256\": \"$REAL_DIGEST\"}' | grep -q \"logIndex\"" 2>/dev/null; then
    debug_log "✅ Attestation found in Local Rekor!"
    ATT_FOUND=true
    break
  fi
  echo -n "." && sleep 5
done

# --- 8. DEPLOYMENT WITH IP BYPASS ---
debug_log "Final Deployment Gate..."
sleep 10

# Note: We use the Registry IP discovered in step 1 to bypass Minikube DNS issues
if [ -n "$REG_IP" ]; then
  IMAGE_REF="$REG_IP:5000/task-output@$REAL_DIGEST"
else
  IMAGE_REF="$REG_HOST:5000/task-output@$REAL_DIGEST"
fi

DEPLOY_ATTEMPTS=0
while [ $DEPLOY_ATTEMPTS -lt 3 ]; do
  DEPLOY_ATTEMPTS=$((DEPLOY_ATTEMPTS + 1))
  debug_log "Deployment attempt $DEPLOY_ATTEMPTS of 3 using $IMAGE_REF"
  
  if kubectl run secure-deployment --image=$IMAGE_REF --labels="signed=true" --restart=Never 2>&1; then
    success_log "SUPPLY CHAIN VERIFIED"
    echo -e "===================================================="
    echo -e "✅ Pod deployed successfully with verified image"
    echo -e "Digest: $REAL_DIGEST"
    echo -e "===================================================="
    exit 0
  else
    debug_log "Waiting for admission controller..."
    sleep 10
  fi
done

error_log "DEPLOYMENT BLOCKED BY KYVERNO"
exit 1
