#!/usr/bin/env bash
set -euo pipefail

# ===== تنظیمات =====
DASH_IMAGE="wazuh/wazuh-dashboard:4.12.0"
STACK_NAME="wazuh-dashboard-standalone"
CTR_NAME="wazuh_dashboard"
NETWORK_NAME="wazuh-net"                    # اگر از قبل شبکه‌ای داری که ایندکسر روی آن است، همان را بگذار
INDEXER_URL="${INDEXER_URL:-https://wazuh.indexer:9200}"  # آدرس ایندکسر (OpenSearch). اگر متفاوته، قبل اجرا export کن.

# نام ولوم‌ها
VOL_CERTS="wzdh_certs"
VOL_ETC="wzdh_etc"
VOL_CFG="wzdh_cfg"

# ===== کمک‌تابع‌ها =====
exists_volume () { docker volume inspect "$1" >/dev/null 2>&1; }
ensure_volume () { exists_volume "$1" || docker volume create "$1" >/dev/null; }
ensure_network () { docker network inspect "$1" >/dev/null 2>&1 || docker network create "$1" >/dev/null; }
rm_container_if_exists () { docker rm -f "$1" >/dev/null 2>&1 || true; }

run_in_helper () {
  # اجرای یک کانتینر کمکی Alpine با ولوم‌های لازم
  # $1 = نام موقت
  shift
  docker run --rm -i \
    -v "${VOL_CERTS}:/certs" \
    -v "${VOL_ETC}:/etc-wzdh" \
    -v "${VOL_CFG}:/cfg" \
    alpine:3.20 sh -lc "$*"
}

# ===== شروع کار =====
echo ">>> Pull image: ${DASH_IMAGE}"
docker pull "${DASH_IMAGE}" >/dev/null

echo ">>> Create volumes (if missing)"
ensure_volume "${VOL_CERTS}"
ensure_volume "${VOL_ETC}"
ensure_volume "${VOL_CFG}"

echo ">>> Ensure docker network: ${NETWORK_NAME}"
ensure_network "${NETWORK_NAME}"

# ===== تولید/تضمین گواهی‌ها در ریشه مسیر /etc/wazuh-dashboard/certs =====
echo ">>> Prepare TLS certs in ${VOL_CERTS}"
run_in_helper prep-certs '
  set -eux
  apk add --no-cache openssl >/dev/null

  mkdir -p /certs
  cd /certs

  # اگر CA نداریم، بساز
  if [ ! -s root-ca.pem ]; then
    openssl genrsa -out root-ca.key 4096
    openssl req -x509 -new -nodes -key root-ca.key -sha256 -days 3650 -subj "/CN=Wazuh-Root-CA" -out root-ca.pem
  fi

  # کلید/گواهی داشبورد
  if [ ! -s dashboard-key.pem ] || [ ! -s dashboard.pem ]; then
    openssl genrsa -out dashboard-key.pem 2048
    openssl req -new -key dashboard-key.pem -subj "/CN=wazuh.dashboard" -out dash.csr

    # SAN برای لوکال و نام سرویس
    printf "[v3]\nsubjectAltName=DNS:wazuh.dashboard,DNS:localhost,IP:127.0.0.1\n" > dash.cnf
    openssl x509 -req -in dash.csr -CA root-ca.pem -CAkey root-ca.key -CAcreateserial \
      -out dashboard.pem -days 825 -sha256 -extfile dash.cnf -extensions v3
    rm -f dash.csr dash.cnf
  fi

  # دسترسی‌ها: uid=1000 مالکش باشد
  chown -R 1000:1000 /certs || true
  chmod 600 /certs/dashboard-key.pem || true
  chmod 644 /certs/dashboard.pem /certs/root-ca.pem || true

  echo "== CERTS =="
  ls -l /certs
'

# ===== ساخت etc و keystore با مالک 1000 =====
echo ">>> Prepare /etc/wazuh-dashboard volume and keystore"
run_in_helper prep-etc '
  set -eux
  mkdir -p /etc-wzdh/certs
  # keystore خالی اما قابل‌نوشتن توسط uid=1000
  touch /etc-wzdh/opensearch_dashboards.keystore
  chown -R 1000:1000 /etc-wzdh
  chmod 775 /etc-wzdh
  chmod 660 /etc-wzdh/opensearch_dashboards.keystore

  # لینک یا کپی certها به مسیر استاندارد داخل کانتینر
  # ما ولوم CERTS را جداگانه به /etc/wazuh-dashboard/certs ماونت می‌کنیم، پس اینجا لازم نیست چیزی کپی کنیم.
  echo "== ETC =="
  ls -l /etc-wzdh
'

# ===== نوشتن فایل کانفیگ opensearch_dashboards.yml =====
echo ">>> Render opensearch_dashboards.yml with ${INDEXER_URL}"
run_in_helper seed-cfg "
  set -eux
  cat > /cfg/opensearch_dashboards.yml << 'YAML'
server.host: 0.0.0.0
server.ssl.enabled: true
server.ssl.certificate: /etc/wazuh-dashboard/certs/dashboard.pem
server.ssl.key: /etc/wazuh-dashboard/certs/dashboard-key.pem

opensearch.hosts: [\"${INDEXER_URL}\"]

# CA برای TLS به ایندکسر
opensearch.ssl.certificateAuthorities: [\"/etc/wazuh-dashboard/certs/root-ca.pem\"]
opensearch.ssl.verificationMode: full

# (اختیاری) لاگ کمتر
logging.verbose: false
YAML

  chown -R 1000:1000 /cfg
  chmod 644 /cfg/opensearch_dashboards.yml
  echo '== CFG =='
  ls -l /cfg
"

# ===== اگر کانتینر قبلی هست، حذف =====
echo ">>> Remove old container if exists"
rm_container_if_exists "${CTR_NAME}"

# ===== اجرای کانتینر داشبورد =====
echo ">>> Run ${CTR_NAME}"
docker run -d \
  --name "${CTR_NAME}" \
  --restart unless-stopped \
  --network "${NETWORK_NAME}" \
  -p 5601:5601 \
  -v "${VOL_ETC}:/etc/wazuh-dashboard" \
  -v "${VOL_CERTS}:/etc/wazuh-dashboard/certs:ro" \
  -v "${VOL_CFG}:/usr/share/wazuh-dashboard/config:ro" \
  "${DASH_IMAGE}" >/dev/null

# ===== چک سریع =====
echo ">>> Health check (files & perms inside container)"
docker exec -i "${CTR_NAME}" sh -lc '
  id
  echo "--- /etc/wazuh-dashboard perms ---"
  ls -ld /etc/wazuh-dashboard
  ls -l  /etc/wazuh-dashboard | sed -n "1,50p"
  echo "--- certs ---"
  ls -l /etc/wazuh-dashboard/certs
  echo "--- config ---"
  ls -l /usr/share/wazuh-dashboard/config
'

echo ""
echo "✅ Done. اگر ایندکسر شما دسترس‌پذیر باشد، الان باید داشبورد روی https://<host>:5601 بالا باشد."
echo "   اگر آدرس ایندکسر فرق دارد:  export INDEXER_URL=\"https://YOUR-INDEXER:9200\"  و اسکریپت را دوباره اجرا کن."
echo "   اگر هنوز خطای keystore دیدی: docker exec -it ${CTR_NAME} sh -lc \"chown -R 1000:1000 /etc/wazuh-dashboard && /usr/share/wazuh-dashboard/bin/opensearch-dashboards-keystore create --allow-root || true\" و سپس کانتینر را ریستارت کن."
