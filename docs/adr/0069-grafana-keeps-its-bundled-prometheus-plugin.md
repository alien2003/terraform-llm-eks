# 0069. Grafana keeps its bundled Prometheus plugin, and a render checks for data first

Date: 2026-12-09

## Status

Accepted. Changes `values/kube-prometheus-stack.yaml` (Grafana settings and memory), `scripts/screenshot.sh`
(a data check before every render) and `test/suite.sh` (a Grafana case).

## Context

Window 2, attempt 4 (2026-12-09) rendered both project dashboards to valid PNGs with every panel in an
error state. Prometheus had every series; the benchmark numbers came from its API instead. Grafana said:

```text
GET /api/datasources/uid/prometheus/health
{"statusCode":404,"messageId":"plugin.notRegistered","message":"Plugin not registered"}
logger=context ... level=error msg="Could not find plugin definition for data source" datasource_type=prometheus
```

Reproduced in kind with the pinned chart (kube-prometheus-stack 90.0.0, Grafana 13.2.1, image
`grafana:13.2.1-distroless`) and the project's values. Grafana's log, in order:

```text
logger=plugins.registration      msg="Plugin registered" pluginId=prometheus
logger=plugin.backgroundinstaller msg="Installing plugin" pluginId=prometheus version=
logger=plugin.installer          msg="Updating plugin" pluginId=prometheus from=13.1.7 to=13.3.2
logger=plugin.prometheus         msg="plugin process exited" plugin=/usr/share/grafana/data/plugins-bundled/prometheus/...
logger=plugin.backgroundinstaller msg="Failed to install plugin" pluginId=prometheus
  error="unlinkat /usr/share/grafana/data/plugins-bundled/prometheus: read-only file system"
```

Grafana 13 treats the Prometheus datasource as a preinstalled plugin and, by default, updates preinstalled
plugins from grafana.com at start-up (`preinstall_auto_update`, default `true`). The update stops the
bundled copy first and then cannot remove its directory, because the chart runs Grafana with a read-only
root filesystem. The plugin stays unloaded until the pod restarts, and the restart repeats it.

The rehearsal on 2026-12-03 rendered both dashboards against a stub and recorded "both dashboards render".
It checked that a PNG came back, not that any panel had a series in it, and `screenshot.sh` checked the
same thing: a 200 and PNG magic bytes.

## Decision

1. `grafana.ini` `[plugins]`: `preinstall_disabled = true` and `preinstall_auto_update = false`. Grafana
   uses the plugins bundled in the pinned image (Prometheus 13.1.7 in 13.2.1) and downloads nothing at
   runtime. That is also what Rule 4 asks for: the plugin version is now pinned by the image tag, not by
   whatever grafana.com serves on the day. Tried first and also working: `preinstall_auto_update = false`
   alone. It keeps Prometheus but still installs other preinstalled plugins from grafana.com, unpinned, so
   it was not taken.
2. Grafana memory: request 384Mi, limit 1Gi (was 192Mi and 384Mi). With the fix, all bundled backend plugins
   load. Measured in kind through the kubelet summary API: 307-317 MiB working set at idle, 566 MiB peak
   while rendering both project dashboards at scale 2. One render at the old 384Mi limit was OOMKilled.
   The window did not show this, because panels that fail at once move no data.
3. `screenshot.sh` runs every panel's queries through Grafana before rendering: the dashboard JSON from
   `/api/dashboards/uid`, then one `POST /api/ds/query` per panel with the same token and range. Variable
   matchers become `=~".+"` and `$__rate_interval` becomes `1m`. Any query error stops the render. No point
   in any panel stops the render. Some empty panels are a warning. `SHOT_SKIP_DATA_CHECK=1` skips the
   check for a deliberately empty shot.
4. `test/suite.sh` installs Grafana from the pinned chart with the project's values and dashboards, the
   rest of the stack switched off and no Prometheus behind the datasource. It checks that
   `/api/plugins/prometheus/settings` answers 200 after 90 s with no "Failed to install plugin" in the log,
   and that `screenshot.sh` exits non-zero without writing a PNG when every panel errors.

## Verification

In kind on 2026-12-09:

- Before the fix: datasource health `plugin.notRegistered`, as in the window.
- With the fix: health `OK` ("Successfully queried the Prometheus API"); `/api/ds/query` for `up`
  returned 16 frames; the plugin list shows `prometheus@13.1.7` and no background installer activity.
- `screenshot.sh` against a provisioned test dashboard with one `up{job=~"$job"}` panel and one panel on a
  metric that does not exist: 907 points and a warning, rendered. Against `llm-eks-inference` with no
  vLLM metrics: refused, "none of the 9 panel(s) has a single point".
- The suite with the fix: 13 checks, 0 failed. The same suite with the old values file: "grafana:
  prometheus plugin registered" FAIL, settings answered 404. So the case catches the regression.

## What it does not do

The positive path of the data check, a dashboard with real vLLM and DCGM series, is not in the suite: that
needs a GPU. It was exercised by hand against Prometheus's own `up` series. The renders w2-01 and w2-02
still need a short window with the workload running.

## Sources

- Grafana configuration, `[plugins]` `preinstall`, `preinstall_disabled`, `preinstall_auto_update`.
  https://grafana.com/docs/grafana/latest/setup-grafana/configure-grafana/
- Grafana HTTP API, query a data source (`POST /api/ds/query`) and get dashboard by uid.
  https://grafana.com/docs/grafana/latest/developers/http_api/data_source/
  https://grafana.com/docs/grafana/latest/developers/http_api/dashboard/
- Grafana chart 13.2.x values, `shadowBundledPlugins` comment on plugins moved out of core in Grafana 13
  (in the chart pulled as part of kube-prometheus-stack 90.0.0).
- Evidence in the working notes: `materials/costs/windows.md` (window 2, attempt 4),
  `materials/measurements/w2-prom-*.json`.
