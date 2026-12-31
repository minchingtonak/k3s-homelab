#!/usr/bin/env python3
"""Collect the facts for the daily Hermes cluster brief.

Runs as the pre-run script of the Hermes `cluster-brief` cron job; its stdout is
injected into the agent prompt. It is read-only: it talks to the Kubernetes API
and to the Prometheus/Loki HTTP APIs through the apiserver service proxy, using
the agent's read-only ServiceAccount.

Output is a single JSON document. Each section is fail-soft: a broken query is
recorded under `data_gaps` instead of aborting the run. The script exits
non-zero only when every data source failed, so Hermes' failure notice fires
instead of posting an empty brief.
"""

from __future__ import annotations

import json
import math
import re
import subprocess
import sys
import urllib.parse
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

WINDOW_HOURS = 24
PROM_PROXY = (
    "/api/v1/namespaces/monitoring/services/"
    "http:kube-prometheus-stack-prometheus:9090/proxy"
)
LOKI_PROXY = "/api/v1/namespaces/monitoring/services/http:loki:3100/proxy"

# Backup CronJobs whose absence of a recent success is worth flagging.
# Thresholds mirror the Longhorn backup alert rules, slightly generous so a
# normal daily/weekly run never trips them.
BACKUP_CRONJOBS = [
    ("longhorn-system", "backup-daily", 30.0),
    ("longhorn-system", "backup-weekly", 8 * 24.0),
    ("longhorn-system", "backup-monthly", 32 * 24.0),
    ("dagu", "backup-verify", 8 * 24.0),
]

# Volumes deliberately excluded from recurring backups (reconstructible caches,
# Prometheus TSDB) — same exclusions as the LonghornDailyBackupGap rule.
BACKUP_EXCLUDED_PVC = re.compile(
    r"^(windmill-sync-cache|immich-ml-cache|prometheus-.*)$"
)
CERT_WARN_DAYS = 14.0
BACKUP_GAP_HOURS = 30.0

try:
    LOCAL_TZ = ZoneInfo("America/New_York")
except Exception:  # pragma: no cover - fall back to UTC if zoneinfo is absent
    LOCAL_TZ = timezone.utc

SEVERITY_ORDER = {"critical": 0, "warning": 1, "info": 2}


def run(cmd: list[str], timeout: int = 45) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip().splitlines()
        detail = err[-1] if err else f"exit {proc.returncode}"
        raise RuntimeError(f"{' '.join(cmd[:4])}: {detail[:300]}")
    return proc.stdout


def parse_json(text: str, source: str) -> dict:
    try:
        payload = json.loads(text)
    except (TypeError, ValueError) as exc:
        raise RuntimeError(f"{source}: invalid JSON output ({exc})") from exc
    if not isinstance(payload, dict):
        raise RuntimeError(f"{source}: expected a JSON object")
    return payload


def kubectl_json(*args: str) -> dict:
    return parse_json(run(["kubectl", *args, "-o", "json"]), " ".join(args[:3]))


def kube_raw(path: str) -> dict:
    return parse_json(run(["kubectl", "get", "--raw", path]), path.split("?", 1)[0])


def prom_get(api_path: str, params: dict | None = None) -> dict:
    query = f"?{urllib.parse.urlencode(params)}" if params else ""
    return kube_raw(f"{PROM_PROXY}{api_path}{query}")


def prom_query(expr: str, at: datetime) -> list[tuple[dict, float]]:
    resp = prom_get("/api/v1/query", {"query": expr, "time": str(int(at.timestamp()))})
    out = []
    for item in resp.get("data", {}).get("result", []):
        try:
            value = float(item["value"][1])
        except (KeyError, TypeError, ValueError, IndexError):
            continue
        if math.isfinite(value):
            out.append((item.get("metric", {}), value))
    return out


def prom_query_range(
    expr: str, start: datetime, end: datetime, step: int
) -> list[tuple[dict, list[tuple[float, float]]]]:
    resp = prom_get(
        "/api/v1/query_range",
        {
            "query": expr,
            "start": str(int(start.timestamp())),
            "end": str(int(end.timestamp())),
            "step": str(step),
        },
    )
    out = []
    for item in resp.get("data", {}).get("result", []):
        values = []
        for ts, raw in item.get("values", []):
            try:
                value = float(raw)
                timestamp = float(ts)
            except (TypeError, ValueError):
                continue
            if math.isfinite(value):
                values.append((timestamp, value))
        values.sort()
        out.append((item.get("metric", {}), values))
    return out


def prom_scalar(expr: str, at: datetime) -> float | None:
    rows = prom_query(expr, at)
    return rows[0][1] if rows else None


def parse_time(raw: str | None) -> datetime | None:
    if not raw:
        return None
    try:
        parsed = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def iso(dt: datetime | None) -> str | None:
    if dt is None:
        return None
    return dt.astimezone(LOCAL_TZ).isoformat(timespec="seconds")


def days_since(now: datetime, started: datetime | None) -> int | None:
    if started is None:
        return None
    return max(0, int((now - started).total_seconds() // 86400))


def safe(
    gaps: list[str],
    ok: list[str],
    label: str,
    fn,
    default,
):
    try:
        value = fn()
    except Exception as exc:  # noqa: BLE001 - each source degrades independently
        gaps.append(f"{label}: {exc}")
        return default
    ok.append(label)
    return value


def issue(
    issue_id: str,
    category: str,
    severity: str,
    title: str,
    *,
    namespace: str = "",
    summary: str = "",
    details: str = "",
    active_since: datetime | None = None,
    now: datetime,
    extra: dict | None = None,
) -> dict:
    payload = {
        "id": issue_id,
        "category": category,
        "severity": severity,
        "title": title,
        "namespace": namespace,
        "summary": summary,
        "details": details,
        "active_since": iso(active_since),
        "active_since_epoch": int(active_since.timestamp()) if active_since else None,
        "days_open": days_since(now, active_since),
    }
    if extra:
        payload.update(extra)
    return payload


def condition(item: dict, cond_type: str) -> dict | None:
    for cond in item.get("status", {}).get("conditions") or []:
        if cond.get("type") == cond_type:
            return cond
    return None


def collect_alerts(now: datetime, gaps: list[str], ok: list[str]) -> tuple[list[dict], list[dict], dict]:
    start = now - timedelta(hours=WINDOW_HOURS)
    issues: list[dict] = []

    def fetch_firing() -> list[dict]:
        resp = prom_get("/api/v1/alerts")
        firing: list[dict] = []
        for alert in resp.get("data", {}).get("alerts", []):
            if alert.get("state") != "firing":
                continue
            labels = alert.get("labels") or {}
            alertname = labels.get("alertname", "")
            if alertname in {"Watchdog", "InfoInhibitor"}:
                continue
            annotations = alert.get("annotations") or {}
            namespace = labels.get("namespace", "")
            stable_keys = [
                "namespace",
                "volume",
                "node",
                "persistentvolumeclaim",
                "pod",
                "instance",
                "job",
                "service",
                "container",
            ]
            suffix = "|".join(f"{key}={labels[key]}" for key in stable_keys if labels.get(key))
            active_at = parse_time(alert.get("activeAt"))
            firing.append(
                {
                    "id": f"alert:{alertname}:{suffix}" if suffix else f"alert:{alertname}",
                    "kind": "alert",
                    "alertname": alertname,
                    "severity": labels.get("severity", "warning"),
                    "namespace": namespace,
                    "title": annotations.get("summary") or alertname,
                    "summary": annotations.get("summary") or alertname,
                    "details": (annotations.get("description") or "")[:500],
                    "active_since": iso(active_at),
                    "active_since_epoch": int(active_at.timestamp()) if active_at else None,
                    "days_open": days_since(now, active_at),
                    "labels": labels,
                    "annotations": {
                        key: value
                        for key, value in annotations.items()
                        if key in {"summary", "description", "runbook_url"}
                    },
                }
            )
        return firing

    firing_alerts = safe(gaps, ok, "alerts.firing", fetch_firing, [])
    for alert in firing_alerts:
        issues.append(
            issue(
                alert["id"],
                "alert",
                alert["severity"],
                alert["title"],
                namespace=alert["namespace"],
                summary=alert["summary"],
                details=alert["details"],
                active_since=parse_time(alert["active_since"]),
                now=now,
                extra={
                    "alertname": alert["alertname"],
                    "labels": alert["labels"],
                    "annotations": alert["annotations"],
                },
            )
        )

    firing_keys = {
        (alert["alertname"], alert["namespace"]) for alert in firing_alerts
    }

    def fetch_history() -> list[dict]:
        step = 120
        expr = (
            'count by (alertname, namespace, severity) '
            '(ALERTS{alertstate="firing",alertname!~"Watchdog|InfoInhibitor"})'
        )
        series = prom_query_range(expr, start, now, step)
        now_epoch = now.timestamp()
        resolved: list[dict] = []
        for metric, values in series:
            if not values:
                continue
            alertname = metric.get("alertname", "?")
            namespace = metric.get("namespace", "")
            severity = metric.get("severity", "warning")
            spans: list[dict] = []
            current: dict | None = None
            for timestamp, value in values:
                if value <= 0:
                    continue
                if current and timestamp - current["last"] <= step * 2.5:
                    current["last"] = timestamp
                    current["peak"] = max(current["peak"], value)
                else:
                    if current:
                        spans.append(current)
                    current = {
                        "start": timestamp,
                        "last": timestamp,
                        "peak": value,
                    }
            if current:
                spans.append(current)
            for span in spans:
                still_firing = (
                    (alertname, namespace) in firing_keys
                    and span["last"] >= now_epoch - step * 3
                )
                if still_firing:
                    continue
                started = datetime.fromtimestamp(span["start"], tz=timezone.utc)
                ended = datetime.fromtimestamp(span["last"], tz=timezone.utc)
                duration = max(
                    1, int(round((span["last"] - span["start"] + step) / 60))
                )
                resolved.append(
                    {
                        "alertname": alertname,
                        "namespace": namespace,
                        "severity": severity,
                        "started_at": iso(started),
                        "started_at_epoch": int(started.timestamp()),
                        "ended_at": iso(ended),
                        "ended_at_epoch": int(ended.timestamp()),
                        "duration_minutes": duration,
                        "peak_instances": int(span["peak"]),
                    }
                )
        resolved.sort(key=lambda item: item["ended_at"] or "", reverse=True)
        return resolved

    overnight = safe(gaps, ok, "alerts.history", fetch_history, [])
    if len(overnight) > 30:
        overnight = overnight[:30]

    def fetch_pushover() -> dict:
        sent = prom_scalar(
            'sum(increase(alertmanager_notifications_total{integration="pushover"}[24h]))',
            now,
        )
        failed = prom_scalar(
            'sum(increase(alertmanager_notifications_failed_total{integration="pushover"}[24h]))',
            now,
        )
        return {"sent": sent, "failed": failed}

    notifications = safe(gaps, ok, "alerts.pushover", fetch_pushover, {})
    return issues, overnight, notifications


def collect_flux(now: datetime, gaps: list[str], ok: list[str]) -> tuple[list[dict], dict]:
    start = now - timedelta(hours=WINDOW_HOURS)
    issues: list[dict] = []

    def fetch_kustomizations() -> list[dict]:
        payload = kubectl_json("get", "kustomizations.kustomize.toolkit.fluxcd.io", "-A")
        found = []
        for item in payload.get("items", []):
            meta = item.get("metadata", {})
            ready = condition(item, "Ready")
            stalled = condition(item, "Stalled")
            problems = []
            transition = None
            if ready and ready.get("status") != "True":
                problems.append(
                    ready.get("message") or ready.get("reason") or "Ready condition is not True"
                )
                transition = parse_time(ready.get("lastTransitionTime")) or transition
            if stalled and stalled.get("status") == "True":
                problems.append(
                    stalled.get("message") or stalled.get("reason") or "Stalled condition is True"
                )
                transition = transition or parse_time(stalled.get("lastTransitionTime"))
            if not problems:
                continue
            ns = meta.get("namespace", "")
            name = meta.get("name", "")
            found.append(
                issue(
                    f"flux:kustomization:{ns}/{name}",
                    "flux",
                    "warning",
                    f"Flux Kustomization {name} not ready",
                    namespace=ns,
                    summary="; ".join(problems)[:400],
                    details=f"Kustomization {ns}/{name}: " + "; ".join(problems)[:500],
                    active_since=transition,
                    now=now,
                    extra={"evidence_time": iso(transition)},
                )
            )
        return found

    def fetch_helmreleases() -> tuple[list[dict], list[dict]]:
        payload = kubectl_json("get", "helmreleases.helm.toolkit.fluxcd.io", "-A")
        failing: list[dict] = []
        deploys: list[dict] = []
        for item in payload.get("items", []):
            meta = item.get("metadata", {})
            status = item.get("status", {})
            ns = meta.get("namespace", "")
            name = meta.get("name", "")
            ready = condition(item, "Ready")
            if ready and ready.get("status") != "True":
                transition = parse_time(ready.get("lastTransitionTime"))
                message = (
                    ready.get("message") or ready.get("reason") or "Ready condition is not True"
                )
                failing.append(
                    issue(
                        f"flux:helmrelease:{ns}/{name}",
                        "flux",
                        "warning",
                        f"Flux HelmRelease {name} not ready",
                        namespace=ns,
                        summary=message[:400],
                        details=f"HelmRelease {ns}/{name}: {message}"[:500],
                        active_since=transition,
                        now=now,
                    )
                )
            for entry in status.get("history") or []:
                deployed = parse_time(entry.get("lastDeployed"))
                if not deployed or entry.get("status") != "deployed":
                    continue
                if not (start <= deployed <= now + timedelta(minutes=5)):
                    continue
                deploys.append(
                    {
                        "namespace": ns,
                        "name": name,
                        "chart": entry.get("chartName"),
                        "chart_version": entry.get("chartVersion"),
                        "app_version": entry.get("appVersion"),
                        "revision": entry.get("version"),
                        "deployed_at": iso(deployed),
                        "deployed_at_epoch": int(deployed.timestamp()),
                    }
                )
        deploys.sort(key=lambda item: item["deployed_at"] or "", reverse=True)
        return failing, deploys

    kust_issues = safe(gaps, ok, "flux.kustomizations", fetch_kustomizations, [])
    issues.extend(kust_issues)

    hr_issues, deploys = safe(
        gaps, ok, "flux.helmreleases", fetch_helmreleases, ([], [])
    )
    issues.extend(hr_issues)
    return issues, {"deploys_24h": deploys[:20], "deploys_24h_total": len(deploys)}


def collect_certificates(now: datetime, gaps: list[str], ok: list[str]) -> list[dict]:
    def fetch() -> list[dict]:
        payload = kubectl_json("get", "certificates.cert-manager.io", "-A")
        issues: list[dict] = []
        for item in payload.get("items", []):
            meta = item.get("metadata", {})
            status = item.get("status", {})
            ns = meta.get("namespace", "")
            name = meta.get("name", "")
            ready = condition(item, "Ready")
            not_after = parse_time(status.get("notAfter"))
            days_left = (
                (not_after - now).total_seconds() / 86400.0 if not_after else None
            )
            problems = []
            transition = None
            if ready and ready.get("status") != "True":
                message = (
                    ready.get("message") or ready.get("reason") or "Ready condition is not True"
                )
                problems.append(f"not ready: {message}")
                transition = parse_time(ready.get("lastTransitionTime"))
            if days_left is not None and days_left < CERT_WARN_DAYS:
                problems.append(
                    f"expires {iso(not_after)} ({days_left:.1f}d left, notAfter {status.get('notAfter')})"
                )
            if not problems:
                continue
            severity = "critical" if days_left is not None and days_left <= 3 else "warning"
            issues.append(
                issue(
                    f"cert:{ns}/{name}",
                    "cert",
                    severity,
                    f"Certificate {name} needs attention",
                    namespace=ns,
                    summary="; ".join(problems)[:400],
                    details=f"Certificate {ns}/{name}: " + "; ".join(problems)[:500],
                    active_since=transition,
                    now=now,
                    extra={
                        "days_left": round(days_left, 1) if days_left is not None else None,
                        "not_after_epoch": int(not_after.timestamp()) if not_after else None,
                    },
                )
            )
        return issues

    return safe(gaps, ok, "certificates", fetch, [])


def collect_backups(now: datetime, gaps: list[str], ok: list[str]) -> tuple[list[dict], dict]:
    issues: list[dict] = []

    def fetch_volumes() -> dict:
        expr = (
            "time() - max by (volume, pvc, pvc_namespace) "
            "(longhorn_volume_last_backup_at)"
        )
        rows = prom_query(expr, now)
        checked = 0
        fresh = 0
        stale: list[dict] = []
        for metric, age_seconds in rows:
            pvc = metric.get("pvc", "")
            if pvc and BACKUP_EXCLUDED_PVC.match(pvc):
                continue
            checked += 1
            age_hours = age_seconds / 3600.0
            never = age_seconds > 365 * 86400
            if age_hours <= BACKUP_GAP_HOURS:
                fresh += 1
                continue
            stale.append(
                {
                    "volume": metric.get("volume", ""),
                    "pvc": pvc,
                    "namespace": metric.get("pvc_namespace", ""),
                    "age_hours": round(age_hours, 1) if not never else None,
                    "never_backed_up": never,
                }
            )
        stale.sort(key=lambda item: item["age_hours"] or 1e9, reverse=True)
        return {"volumes_checked": checked, "backed_up_within_30h": fresh, "stale_volumes": stale}

    volumes = safe(
        gaps,
        ok,
        "backups.longhorn_volumes",
        fetch_volumes,
        {"volumes_checked": 0, "backed_up_within_30h": 0, "stale_volumes": []},
    )
    for stale in volumes["stale_volumes"][:15]:
        pvc = stale["pvc"] or stale["volume"]
        ns = stale["namespace"]
        if stale["never_backed_up"]:
            age_text = "never backed up"
            active_since = None
        else:
            age_hours = stale["age_hours"] or 0
            age_text = f"last backup {age_hours:.1f}h ago"
            active_since = now - timedelta(hours=age_hours)
        issues.append(
            issue(
                f"backup:longhorn:{stale['volume']}",
                "backup",
                "warning",
                f"Longhorn volume {pvc} has no recent backup",
                namespace=ns,
                summary=f"{ns}/{pvc}: {age_text}",
                details=(
                    f"Volume {stale['volume']} for PVC {ns}/{pvc} (age {age_text}); "
                    "verify the Longhorn recurring backup jobs and backup target."
                ),
                active_since=active_since,
                now=now,
                extra={"volume": stale["volume"], "pvc": pvc, "age_hours": stale["age_hours"]},
            )
        )

    def fetch_cronjobs() -> tuple[list[dict], list[dict]]:
        payload = kubectl_json("get", "cronjobs", "-A")
        by_key = {}
        for item in payload.get("items", []):
            meta = item.get("metadata", {})
            by_key[(meta.get("namespace", ""), meta.get("name", ""))] = item
        summary: list[dict] = []
        found_issues: list[dict] = []
        for ns, name, threshold_hours in BACKUP_CRONJOBS:
            item = by_key.get((ns, name))
            if not item:
                continue
            status = item.get("status", {})
            last_success = parse_time(status.get("lastSuccessfulTime"))
            age_hours = (
                (now - last_success).total_seconds() / 3600.0 if last_success else None
            )
            stale = age_hours is None or age_hours > threshold_hours
            summary.append(
                {
                    "namespace": ns,
                    "name": name,
                    "schedule": item.get("spec", {}).get("schedule"),
                    "last_successful_time": iso(last_success),
                    "last_successful_epoch": (
                        int(last_success.timestamp()) if last_success else None
                    ),
                    "age_hours": round(age_hours, 1) if age_hours is not None else None,
                    "threshold_hours": threshold_hours,
                    "stale": stale,
                }
            )
            if not stale:
                continue
            if last_success:
                age_text = f"last success {age_hours:.1f}h ago"
            else:
                age_text = "no successful run recorded"
            found_issues.append(
                issue(
                    f"backup:cronjob:{ns}/{name}",
                    "backup",
                    "warning",
                    f"Backup CronJob {name} is stale",
                    namespace=ns,
                    summary=f"{ns}/{name}: {age_text} (threshold {threshold_hours:.0f}h)",
                    details=(
                        f"CronJob {ns}/{name} schedule {item.get('spec', {}).get('schedule')}: "
                        f"{age_text}; check its recent Job/Pod logs."
                    ),
                    active_since=now - timedelta(hours=threshold_hours) if last_success else None,
                    now=now,
                    extra={"age_hours": round(age_hours, 1) if age_hours is not None else None},
                )
            )
        return found_issues, summary

    cron_issues, cron_summary = safe(
        gaps, ok, "backups.cronjobs", fetch_cronjobs, ([], [])
    )
    issues.extend(cron_issues)
    return issues, {
        "longhorn": volumes,
        "cronjobs": cron_summary,
    }


def collect_capacity(now: datetime, gaps: list[str], ok: list[str]) -> dict:
    def node_disk() -> list[dict]:
        expr = (
            'max by (nodename) '
            '(((node_filesystem_size_bytes{mountpoint="/"} '
            '- node_filesystem_avail_bytes{mountpoint="/"}) '
            '/ node_filesystem_size_bytes{mountpoint="/"}) '
            '* on(instance) group_left(nodename) '
            'node_uname_info{nodename=~"minicluster-.*"})'
        )
        rows = prom_query(expr, now)
        return sorted(
            (
                {"node": metric.get("nodename", "?"), "used_percent": round(value * 100, 1)}
                for metric, value in rows
            ),
            key=lambda item: item["used_percent"],
            reverse=True,
        )[:5]

    def longhorn_nodes() -> list[dict]:
        expr = (
            "topk(5, longhorn_node_storage_usage_bytes "
            "/ longhorn_node_storage_capacity_bytes)"
        )
        return sorted(
            (
                {"node": metric.get("node", "?"), "used_percent": round(value * 100, 1)}
                for metric, value in prom_query(expr, now)
            ),
            key=lambda item: item["used_percent"],
            reverse=True,
        )

    def top_pvcs() -> list[dict]:
        expr = (
            "topk(5, kubelet_volume_stats_used_bytes "
            "/ kubelet_volume_stats_capacity_bytes)"
        )
        return sorted(
            (
                {
                    "namespace": metric.get("namespace", ""),
                    "pvc": metric.get("persistentvolumeclaim", "?"),
                    "used_percent": round(value * 100, 1),
                }
                for metric, value in prom_query(expr, now)
            ),
            key=lambda item: item["used_percent"],
            reverse=True,
        )

    def restarts() -> list[dict]:
        expr = (
            "topk(5, increase(kube_pod_container_status_restarts_total[24h])) > 0"
        )
        return sorted(
            (
                {
                    "namespace": metric.get("namespace", ""),
                    "pod": metric.get("pod", "?"),
                    "container": metric.get("container", "?"),
                    "restarts_24h": round(value, 1),
                }
                for metric, value in prom_query(expr, now)
            ),
            key=lambda item: item["restarts_24h"],
            reverse=True,
        )

    return {
        "node_disk_root": safe(gaps, ok, "capacity.node_disk", node_disk, []),
        "longhorn_node_usage": safe(
            gaps, ok, "capacity.longhorn_nodes", longhorn_nodes, []
        ),
        "top_pvc_usage": safe(gaps, ok, "capacity.pvc", top_pvcs, []),
        "container_restarts_24h": safe(
            gaps, ok, "capacity.restarts", restarts, []
        ),
    }


def collect_warning_events(now: datetime, gaps: list[str], ok: list[str]) -> dict:
    empty = {"groups": [], "total_entries": 0, "truncated": False, "total_groups": 0}

    def fetch() -> dict:
        start = now - timedelta(hours=WINDOW_HOURS)
        limit = 5000
        params = {
            "query": '{cluster="minicluster", job="kubernetes-events"}',
            "start": str(int(start.timestamp() * 1_000_000_000)),
            "end": str(int(now.timestamp() * 1_000_000_000)),
            "limit": str(limit),
            "direction": "backward",
        }
        resp = kube_raw(f"{LOKI_PROXY}/loki/api/v1/query_range?{urllib.parse.urlencode(params)}")
        streams = resp.get("data", {}).get("result", [])
        if resp.get("status") != "success":
            raise RuntimeError(f"unexpected Loki response: {resp.get('status')}")
        groups: dict[tuple, dict] = {}
        entries = 0
        for stream in streams:
            labels = stream.get("stream") or {}
            for raw_ts, line in stream.get("values") or []:
                entries += 1
                try:
                    event = json.loads(line)
                except (TypeError, ValueError):
                    continue
                if not isinstance(event, dict):
                    continue
                event_type = event.get("type")
                if event_type and event_type != "Warning":
                    continue
                try:
                    ts = datetime.fromtimestamp(int(raw_ts) / 1_000_000_000, tz=timezone.utc)
                except (TypeError, ValueError):
                    continue
                namespace = labels.get("namespace") or event.get("namespace") or ""
                kind = event.get("kind") or ""
                name = event.get("name") or ""
                reason = event.get("reason") or "Unknown"
                key = (namespace, kind, name, reason)
                try:
                    count = int(event.get("count") or 1)
                except (TypeError, ValueError):
                    count = 1
                message = str(event.get("msg") or "")[:240]
                group = groups.get(key)
                if group is None:
                    groups[key] = {
                        "namespace": namespace,
                        "kind": kind,
                        "name": name,
                        "reason": reason,
                        "occurrences": count,
                        "entries": 1,
                        "first_seen": ts,
                        "last_seen": ts,
                        "message": message,
                        "id": f"event:{namespace}:{kind}/{name}:{reason}",
                    }
                else:
                    group["entries"] += 1
                    group["occurrences"] = max(group["occurrences"], count)
                    if ts < group["first_seen"]:
                        group["first_seen"] = ts
                    if ts >= group["last_seen"]:
                        group["last_seen"] = ts
                        if message:
                            group["message"] = message
        ordered = sorted(groups.values(), key=lambda item: item["last_seen"], reverse=True)
        result = []
        for group in ordered[:12]:
            result.append(
                {
                    "id": group["id"],
                    "namespace": group["namespace"],
                    "kind": group["kind"],
                    "name": group["name"],
                    "reason": group["reason"],
                    "occurrences": group["occurrences"],
                    "entries": group["entries"],
                    "first_seen": iso(group["first_seen"]),
                    "first_seen_epoch": int(group["first_seen"].timestamp()),
                    "last_seen": iso(group["last_seen"]),
                    "last_seen_epoch": int(group["last_seen"].timestamp()),
                    "message": group["message"],
                }
            )
        truncated = entries >= limit
        return {
            "groups": result,
            "total_groups": len(groups),
            "total_entries": entries,
            "truncated": truncated,
        }

    return safe(gaps, ok, "warning_events", fetch, empty)


def main() -> int:
    now = datetime.now(timezone.utc)
    gaps: list[str] = []
    ok: list[str] = []

    alert_issues, overnight, notifications = collect_alerts(now, gaps, ok)
    flux_issues, flux = collect_flux(now, gaps, ok)
    cert_issues = collect_certificates(now, gaps, ok)
    backup_issues, backups = collect_backups(now, gaps, ok)
    capacity = collect_capacity(now, gaps, ok)
    events = collect_warning_events(now, gaps, ok)

    if not ok:
        print(
            "cluster-brief-collect: every data source failed:\n  "
            + "\n  ".join(gaps),
            file=sys.stderr,
        )
        return 1

    attention = alert_issues + flux_issues + cert_issues + backup_issues
    attention.sort(
        key=lambda item: (
            SEVERITY_ORDER.get(str(item.get("severity") or ""), 3),
            -(item.get("days_open") or 0),
            item.get("title") or "",
        )
    )

    snapshot = {
        "generated_at": iso(now),
        "generated_at_epoch": int(now.timestamp()),
        "window_hours": WINDOW_HOURS,
        "data_gaps": gaps,
        "attention": attention,
        "overnight_alerts": overnight,
        "alertmanager_pushover_24h": notifications,
        "warning_events": events,
        "changes_24h": flux.get("deploys_24h", []),
        "changes_24h_total": flux.get("deploys_24h_total", 0),
        "backups": backups,
        "capacity": capacity,
    }
    print(json.dumps(snapshot, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
