{{/*
Common labels
*/}}
{{- define "kubevirt.labels" -}}
k0rdent.mirantis.com/managed: "true"
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Job that waits for a CRD, then applies one resource. Used for resources whose CRD only
exists once the operator is running.
Takes: root, job (Job name), crd, weight, manifest (dict).
*/}}
{{- define "kubevirt.applyJob" -}}
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ .job }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "kubevirt.labels" .root | nindent 4 }}
  annotations:
    helm.sh/hook: post-install,post-upgrade
    helm.sh/hook-weight: {{ .weight | quote }}
    helm.sh/hook-delete-policy: before-hook-creation,hook-succeeded
spec:
  template:
    spec:
      serviceAccountName: kubevirt-resource-creator
      restartPolicy: OnFailure
      containers:
        - name: kubectl
          image: alpine/k8s:1.32.3
          command:
            - /bin/bash
            - -c
            - |
              set -e
              echo "Waiting for CRD {{ .crd }}..."
              for i in {1..60}; do
                if kubectl get crd {{ .crd }} >/dev/null 2>&1; then
                  # Retried: the admission webhook may not be serving yet.
                  if cat <<'EOF' | kubectl apply -f -
              {{- toYaml .manifest | nindent 14 }}
              EOF
                  then
                    exit 0
                  fi
                fi
                echo "Attempt $i: {{ .manifest.kind }} not applied, waiting 10s..."
                sleep 10
              done
              echo "Timeout applying {{ .manifest.kind }} {{ .manifest.metadata.name }}"
              exit 1
{{- end }}
