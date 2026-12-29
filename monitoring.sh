#!/usr/bin/env bash
# add-monitoring.sh: adds Prometheus metrics to the API and the kube-prometheus-stack
# (Prometheus, Alertmanager, Grafana) to the deploy. Run from the top of the FinApp repo
# on a new branch. Safe to run twice: each edit checks whether it was already done.
set -euo pipefail
[ -f app/api/main.go ] && [ -f scripts/deploy.sh ] || { echo "Run this from the top of the FinApp repo"; exit 1; }
mkdir -p k8s/monitoring

cat > app/api/metrics.go <<'EOF_FINAPP'
package main

import (
	"errors"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// metricsAddr is a separate port: the ALB only routes to 8080, so /metrics is never public.
const metricsAddr = ":9102"

var (
	httpRequests = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "finapp_http_requests_total",
		Help: "HTTP requests handled by the API, by route, method and status code.",
	}, []string{"route", "method", "code"})

	httpDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "finapp_http_request_duration_seconds",
		Help:    "HTTP request latency of the API, by route and method.",
		Buckets: []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5},
	}, []string{"route", "method"})
)

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.code = code
	s.ResponseWriter.WriteHeader(code)
}

// instrument counts requests and records latency. The route label is the matched
// ServeMux pattern (for example /api/transactions/{id}), so IDs never create new series.
func instrument(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		h.ServeHTTP(rec, r)

		route := r.Pattern // set by ServeMux, e.g. "GET /api/summary"
		if i := strings.IndexByte(route, ' '); i >= 0 {
			route = route[i+1:]
		}
		if route == "" {
			route = "unmatched"
		}
		httpRequests.WithLabelValues(route, r.Method, strconv.Itoa(rec.code)).Inc()
		httpDuration.WithLabelValues(route, r.Method).Observe(time.Since(start).Seconds())
	})
}

// serveMetrics exposes Prometheus metrics (plus Go runtime and process metrics) on metricsAddr.
func serveMetrics() {
	mux := http.NewServeMux()
	mux.Handle("GET /metrics", promhttp.Handler())
	srv := &http.Server{Addr: metricsAddr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	slog.Info("metrics listening", "addr", metricsAddr)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		slog.Error("metrics server stopped", "error", err)
	}
}
EOF_FINAPP
cat > k8s/monitoring/values.yaml <<'EOF_FINAPP'
# kube-prometheus-stack values for FinApp: Prometheus, Alertmanager, Grafana,
# kube-state-metrics and node-exporter, sized for 2 x t3.small nodes.
# Nothing here is exposed to the internet: reach the UIs with kubectl port-forward.
# Storage is emptyDir (no EBS CSI driver in the cluster), so metrics reset when a pod moves.

fullnameOverride: kps

# EKS hides the control plane, so these targets can never be scraped. Disabling them
# avoids permanent "TargetDown" alerts.
kubeControllerManager: { enabled: false }
kubeScheduler: { enabled: false }
kubeEtcd: { enabled: false }
kubeProxy: { enabled: false }

defaultRules:
  rules:
    etcd: false
    kubeControllerManager: false
    kubeSchedulerAlerting: false
    kubeSchedulerRecording: false
    kubeProxy: false

prometheusOperator:
  resources:
    requests: { cpu: 50m, memory: 64Mi }
    limits: { memory: 160Mi }

prometheus:
  prometheusSpec:
    retention: 2d
    retentionSize: 1GB
    scrapeInterval: 30s
    evaluationInterval: 30s
    # Pick up every ServiceMonitor / PrometheusRule in the cluster, not only ones
    # labelled with this Helm release.
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    resources:
      requests: { cpu: 100m, memory: 256Mi }
      limits: { memory: 768Mi }

alertmanager:
  alertmanagerSpec:
    resources:
      requests: { cpu: 10m, memory: 32Mi }
      limits: { memory: 64Mi }
    # WEBHOOKS (to be defined later): create a Kubernetes secret, list it here,
    # and Alertmanager mounts it at /etc/alertmanager/secrets/<name>/<key>.
    #   kubectl -n monitoring create secret generic alert-webhook --from-literal=url='https://...'
    # secrets: [alert-webhook]
  config:
    global:
      resolve_timeout: 5m
    route:
      receiver: "null"                 # everything goes nowhere until a webhook is defined
      group_by: [alertname, namespace]
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 4h
      routes:
      - receiver: "null"
        matchers: ['alertname = "Watchdog"']   # always-firing heartbeat, ignore it
      # When the webhook exists, route FinApp alerts to it:
      # - receiver: webhook
      #   matchers: ['namespace = "finapp"']
    receivers:
    - name: "null"
    # - name: webhook
    #   webhook_configs:
    #   - url_file: /etc/alertmanager/secrets/alert-webhook/url
    #     send_resolved: true
    # Slack instead of a generic webhook:
    # - name: webhook
    #   slack_configs:
    #   - api_url_file: /etc/alertmanager/secrets/alert-webhook/url
    #     channel: "#finapp-alerts"
    #     send_resolved: true

grafana:
  fullnameOverride: grafana
  # The admin password is generated by the chart and kept in the "grafana" secret.
  persistence: { enabled: false }
  resources:
    requests: { cpu: 50m, memory: 128Mi }
    limits: { memory: 256Mi }
  sidecar:
    dashboards:
      enabled: true
      label: grafana_dashboard       # ConfigMaps with this label become dashboards
    resources:
      requests: { cpu: 5m, memory: 48Mi }
      limits: { memory: 96Mi }

kube-state-metrics:
  fullnameOverride: kube-state-metrics
  resources:
    requests: { cpu: 10m, memory: 32Mi }
    limits: { memory: 96Mi }

prometheus-node-exporter:
  fullnameOverride: node-exporter
  resources:
    requests: { cpu: 10m, memory: 16Mi }
    limits: { memory: 48Mi }
EOF_FINAPP
cat > k8s/monitoring/finapp-monitoring.yaml <<'EOF_FINAPP'
# What Prometheus scrapes in FinApp, and when it should alert.
# Applied by scripts/deploy.sh after the kube-prometheus-stack chart (which installs the CRDs).
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: finance-api
  namespace: monitoring
spec:
  namespaceSelector:
    matchNames: [finapp]
  selector:
    matchLabels: { app: finance-api }
  endpoints:
  - port: metrics
    path: /metrics
    interval: 30s
---
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: finapp-alerts
  namespace: monitoring
spec:
  groups:
  - name: finapp.rules
    rules:
    - alert: FinAppApiDown
      expr: sum(up{namespace="finapp", job="finance-api"}) == 0 or absent(up{namespace="finapp", job="finance-api"})
      for: 2m
      labels: { severity: critical, namespace: finapp }
      annotations:
        summary: FinApp API has no healthy scrape targets
        description: No finance-api pod has answered Prometheus for 2 minutes.

    - alert: FinAppHighErrorRate
      expr: |
        sum(rate(finapp_http_requests_total{code=~"5.."}[5m]))
          / clamp_min(sum(rate(finapp_http_requests_total[5m])), 0.001) > 0.05
      for: 5m
      labels: { severity: warning, namespace: finapp }
      annotations:
        summary: More than 5% of API requests fail
        description: '{{ $value | humanizePercentage }} of API requests returned 5xx over the last 5 minutes.'

    - alert: FinAppHighLatency
      expr: |
        histogram_quantile(0.95,
          sum by (le) (rate(finapp_http_request_duration_seconds_bucket[5m]))) > 0.5
      for: 10m
      labels: { severity: warning, namespace: finapp }
      annotations:
        summary: API p95 latency above 500 ms
        description: 'p95 latency is {{ $value | humanizeDuration }}.'

    - alert: FinAppPodRestarting
      expr: increase(kube_pod_container_status_restarts_total{namespace="finapp"}[15m]) > 2
      labels: { severity: warning, namespace: finapp }
      annotations:
        summary: '{{ $labels.pod }} restarted more than twice in 15 minutes'

    - alert: FinAppReplicasMissing
      expr: |
        kube_deployment_status_replicas_available{namespace="finapp"}
          < kube_deployment_spec_replicas{namespace="finapp"}
      for: 5m
      labels: { severity: warning, namespace: finapp }
      annotations:
        summary: '{{ $labels.deployment }} has fewer available replicas than desired'
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: finapp-dashboard
  namespace: monitoring
  labels: { grafana_dashboard: "1" }
data:
  finapp.json: |
    {
      "title": "FinApp API",
      "uid": "finapp-api",
      "timezone": "browser",
      "refresh": "30s",
      "time": { "from": "now-1h", "to": "now" },
      "schemaVersion": 39,
      "panels": [
        {
          "type": "timeseries", "title": "Requests per second by route",
          "gridPos": { "x": 0, "y": 0, "w": 12, "h": 8 },
          "targets": [{ "expr": "sum by (route) (rate(finapp_http_requests_total[5m]))", "legendFormat": "{{route}}" }]
        },
        {
          "type": "timeseries", "title": "Error rate (5xx share)",
          "gridPos": { "x": 12, "y": 0, "w": 12, "h": 8 },
          "fieldConfig": { "defaults": { "unit": "percentunit" } },
          "targets": [{ "expr": "sum(rate(finapp_http_requests_total{code=~\"5..\"}[5m])) / clamp_min(sum(rate(finapp_http_requests_total[5m])), 0.001)", "legendFormat": "5xx" }]
        },
        {
          "type": "timeseries", "title": "Latency p50 / p95",
          "gridPos": { "x": 0, "y": 8, "w": 12, "h": 8 },
          "fieldConfig": { "defaults": { "unit": "s" } },
          "targets": [
            { "expr": "histogram_quantile(0.5, sum by (le) (rate(finapp_http_request_duration_seconds_bucket[5m])))", "legendFormat": "p50" },
            { "expr": "histogram_quantile(0.95, sum by (le) (rate(finapp_http_request_duration_seconds_bucket[5m])))", "legendFormat": "p95" }
          ]
        },
        {
          "type": "timeseries", "title": "Pod restarts (15m) and memory",
          "gridPos": { "x": 12, "y": 8, "w": 12, "h": 8 },
          "targets": [
            { "expr": "sum by (pod) (increase(kube_pod_container_status_restarts_total{namespace=\"finapp\"}[15m]))", "legendFormat": "restarts {{pod}}" },
            { "expr": "sum by (pod) (container_memory_working_set_bytes{namespace=\"finapp\", container!=\"\"}) / 1048576", "legendFormat": "MiB {{pod}}" }
          ]
        }
      ]
    }
EOF_FINAPP
echo "✓ new files: app/api/metrics.go, k8s/monitoring/values.yaml, k8s/monitoring/finapp-monitoring.yaml"

# main.go: wrap the router with metrics and start the metrics server
grep -q 'secure(instrument(mux))' app/api/main.go || \
  perl -pi -e 's/Handler: secure\(mux\),/Handler: secure(instrument(mux)),/' app/api/main.go
grep -q 'go serveMetrics()' app/api/main.go || \
  perl -pi -e 's/^(\tslog\.Info\("listening", "addr", srv\.Addr\)\n)/\tgo serveMetrics()\n$1/' app/api/main.go
grep -q 'secure(instrument(mux))' app/api/main.go && grep -q 'go serveMetrics()' app/api/main.go \
  && echo "✓ app/api/main.go" || { echo "✗ could not edit app/api/main.go"; exit 1; }

# Dockerfile: document the metrics port
grep -q 'EXPOSE 8080 9102' app/api/Dockerfile || perl -pi -e 's/^EXPOSE 8080$/EXPOSE 8080 9102/' app/api/Dockerfile
echo "✓ app/api/Dockerfile"

# app.yaml: named ports, metrics port, service label, NetworkPolicy for Prometheus
if ! grep -q 'name: metrics, containerPort: 9102' k8s/base/app.yaml; then
  perl -0pi -e 's/(        image: IMAGE_API\n)        ports: \[\{ containerPort: 8080 \}\]\n/$1        ports:\n        - { name: http, containerPort: 8080 }\n        - { name: metrics, containerPort: 9102 }   # Prometheus only; the ALB never routes here\n/' k8s/base/app.yaml
  perl -0pi -e 's/(  name: finance-api\n  namespace: finapp\n)(  annotations:\n    alb\.ingress\.kubernetes\.io\/healthcheck-path: \/api\/healthz\nspec:\n  selector: \{ app: finance-api \}\n)  ports: \[\{ port: 80, targetPort: 8080 \}\]\n/$1  labels: { app: finance-api }      # the ServiceMonitor finds the service by this label\n$2  ports:\n  - { name: http, port: 80, targetPort: 8080 }\n  - { name: metrics, port: 9102, targetPort: 9102 }\n/' k8s/base/app.yaml
fi
if ! grep -q 'name: allow-prometheus' k8s/base/app.yaml; then
  cat >> k8s/base/app.yaml <<'EOF_FINAPP'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-prometheus
  namespace: finapp
spec:
  podSelector:
    matchLabels: { app: finance-api }
  policyTypes: [Ingress]
  ingress:
  - from:
    - namespaceSelector:
        matchLabels: { kubernetes.io/metadata.name: monitoring }
    ports: [{ port: 9102, protocol: TCP }]
EOF_FINAPP
fi
grep -q 'name: metrics, containerPort: 9102' k8s/base/app.yaml && grep -q 'name: metrics, port: 9102' k8s/base/app.yaml \
  && grep -q 'labels: { app: finance-api }      #' k8s/base/app.yaml \
  && echo "✓ k8s/base/app.yaml" || { echo "✗ could not edit k8s/base/app.yaml"; exit 1; }

# deploy.sh: install the monitoring stack after the load balancer controller
if ! grep -q 'kube-prometheus-stack' scripts/deploy.sh; then
  perl -0pi -e 's/(# 4\. Namespace and non-secret config)/# 3b. Monitoring: Prometheus, Alertmanager, Grafana (cluster-internal only).\n#     Set MONITORING=false to skip it, e.g. for a quick redeploy.\nif [ "\${MONITORING:-true}" = "true" ]; then\n  helm repo add prometheus-community https:\/\/prometheus-community.github.io\/helm-charts >\/dev\/null 2>&1 || true\n  helm repo update >\/dev\/null\n  helm upgrade --install monitoring prometheus-community\/kube-prometheus-stack \\\n    --namespace monitoring --create-namespace \\\n    -f k8s\/monitoring\/values.yaml \\\n    --wait --timeout 10m\n  kubectl apply -f k8s\/monitoring\/finapp-monitoring.yaml\nfi\n\n$1/' scripts/deploy.sh
fi
grep -q 'kube-prometheus-stack' scripts/deploy.sh && bash -n scripts/deploy.sh \
  && echo "✓ scripts/deploy.sh" || { echo "✗ could not edit scripts/deploy.sh"; exit 1; }

echo
echo "Next: cd app/api && go get github.com/prometheus/client_golang@latest && go mod tidy && go build ./... && cd ../.."
