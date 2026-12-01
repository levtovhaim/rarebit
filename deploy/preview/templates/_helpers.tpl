{{/* The preview's host: the origin without its scheme and port. The namespace must be pr-<number>, and the
     host must start with pr-<number>., so one preview can never take another's name or address. */}}
{{- define "preview.host" -}}
{{- $want := printf "pr-%s" .Values.number -}}
{{- if ne .Release.Namespace $want -}}
{{- fail (printf "a preview renders into its own namespace %s, not %q" $want .Release.Namespace) -}}
{{- end -}}
{{- $host := regexReplaceAll ":[0-9]+$" (regexReplaceAll "^https?://" .Values.origin "") "" -}}
{{- if not (hasPrefix (printf "%s." $want) $host) -}}
{{- fail (printf "the origin's host %q isn't %s.<preview domain>" $host $want) -}}
{{- end -}}
{{- $host -}}
{{- end -}}

{{- define "preview.labels" -}}
app.kubernetes.io/part-of: rarebit
app.kubernetes.io/managed-by: {{ .Release.Service }}
rarebit/preview: {{ .Values.number | quote }}
owner: haimlevtov # the platform's owner (.github/CODEOWNERS on deploy/)
{{- end -}}
