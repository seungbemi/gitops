#!/usr/bin/env bash
set -euo pipefail
chart_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
rendered="$(mktemp)"
trap 'rm -f "$rendered"' EXIT
helm lint "$chart_dir" --strict
app_version=$(helm show chart "$chart_dir" | awk '/^appVersion:/ {print $2}')
for release in frigate frigate-test; do
  helm template "$release" "$chart_dir" --namespace services > "$rendered"
  python3 - "$rendered" "$release" "$app_version" <<'PY'
from pathlib import Path
import re
import sys
text = Path(sys.argv[1]).read_text()
release = sys.argv[2]
docs = re.split(r"^---\s*$", text, flags=re.M)
def resource(kind):
    return next(doc for doc in docs if re.search(r"^kind: " + kind + r"$", doc, re.M))
cron = resource("CronJob")
deploy = resource("Deployment")
pvc = resource("PersistentVolumeClaim")
claim = re.search(r"^  name: (.+)$", pvc, re.M)[1]
assert 'storageClassName: "ceph-block"' in pvc and 'ReadWriteOnce' in pvc
assert f"claimName: {claim}" in cron and f"claimName: {claim}" in deploy
assert re.search(r"mountPath: /config\n\s+name: config-folder\n\s+readOnly: true", cron)
assert '/volume1/LTS/backups/frigate' in cron and 'server: diskstation.local' in cron
assert '/media/frigate' not in cron and '/volume1/LTS/frigate' not in cron
assert '/volume1/LTS/frigate' in deploy
assert 'topologyKey: kubernetes.io/hostname' in cron
assert 'app.kubernetes.io/controller: main' in cron
for label in ('instance', 'name'):
    assert re.search(
        rf"^\s+app\.kubernetes\.io/{label}:\s+['\"]?{re.escape(release)}['\"]?\s*$",
        cron,
        re.M,
    )
assert 'concurrencyPolicy: Forbid' in cron
assert 'image: alpine:latest' in cron and 'python' not in cron
version = sys.argv[3]
assert version and re.search(rf"^\s+image: ghcr\.io/blakeblackshear/frigate:{re.escape(version)}$", deploy, re.M)
# Isolate the main container: the helper has independent HTTPS probes.
main = deploy.split('        - env:')[-1]
for probe in ('livenessProbe', 'readinessProbe', 'startupProbe'):
    block = re.search(r"^          " + probe + r":\n((?:^            .*\n)+)", main, re.M)[1]
    assert 'httpGet:' in block and 'path: /api/' in block
    assert 'port: 5000' in block and 'tcpSocket:' not in block
    assert 'timeoutSeconds: 5' in block and 'periodSeconds: 10' in block
    assert f"failureThreshold: {30 if probe == 'startupProbe' else 3}" in block
assert 'maxSurge: 0' in deploy and 'maxUnavailable: 1' in deploy
print(f"Verified {release}: shared PVC, read-only source, NFS scope, affinity, {version} API probes and migration startup budget")
PY
done
