{{- define "oleafly-server.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "oleafly-server.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "oleafly-server.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "oleafly-server.selectorLabels" -}}
app.kubernetes.io/name: {{ include "oleafly-server.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "oleafly-server.labels" -}}
helm.sh/chart: {{ include "oleafly-server.chart" . }}
{{ include "oleafly-server.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "oleafly-server.image" -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest -}}
{{- else -}}
{{- $tag := .Values.image.tag | default .Chart.AppVersion -}}
{{- printf "%s:%s" .Values.image.repository $tag -}}
{{- end -}}
{{- end -}}

{{- define "oleafly-server.dataClaimName" -}}
{{- if .Values.persistence.existingClaim -}}
{{- .Values.persistence.existingClaim -}}
{{- else -}}
{{- printf "%s-data" (include "oleafly-server.fullname" .) -}}
{{- end -}}
{{- end -}}

{{- define "oleafly-server.validate" -}}
{{- $reserved := list "OLEAFLY_PUBLIC_URL" "OLEAFLY_BIND" "OLEAFLY_DATA_DIR" "OLEAFLY_SERVER_NAME" "OLEAFLY_WEB" "OLEAFLY_BEHIND_PROXY" "OLEAFLY_PROXY_HOPS" "OLEAFLY_TRUSTED_PROXIES" "OLEAFLY_POLL_HOLD_SECONDS" "OLEAFLY_MAX_PROJECT_MB" "OLEAFLY_SNAPSHOT_MEMORY_MB" -}}
{{- range .Values.extraEnv -}}
{{- if has .name $reserved -}}
{{- fail (printf "extraEnv may not override %s; use the matching config value" .name) -}}
{{- end -}}
{{- end -}}
{{- $secretMountNames := dict -}}
{{- range .Values.secretMounts -}}
{{- if eq .name "data" -}}
{{- fail "secretMounts may not use reserved volume name data" -}}
{{- end -}}
{{- if hasKey $secretMountNames .name -}}
{{- fail "secretMounts names must be unique" -}}
{{- end -}}
{{- $_ := set $secretMountNames .name true -}}
{{- end -}}
{{- range $label := list "app.kubernetes.io/name" "app.kubernetes.io/instance" -}}
{{- if hasKey $.Values.podLabels $label -}}
{{- fail (printf "podLabels may not override selector label %s" $label) -}}
{{- end -}}
{{- end -}}
{{- if and (not .Values.persistence.existingClaim) (hasKey .Values.persistence.annotations "helm.sh/resource-policy") -}}
{{- fail "persistence.annotations may not override helm.sh/resource-policy; the chart always keeps its data PVC" -}}
{{- end -}}
{{- end -}}
