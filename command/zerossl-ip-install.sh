#!/usr/bin/env bash
# ZeroSSL REST API IP HTTPS 一键部署（Debian 12+ / 宝塔 Nginx）
# 变量可在此修改；留空时启动后会交互询问。
DEFAULT_IP=""                         # 公网 IPv4；留空自动检测并让用户确认
WEBROOT="/www/wwwroot/ssl.com"        # 默认固定宝塔站点根目录；仅存放 HTTP 验证文件
CERT_BASE="/etc/zerossl/ip"           # 私钥与证书存储目录（网站根目录之外）
VALIDITY_DAYS="90"                    # ZeroSSL 证书有效期
POLL_ATTEMPTS=18                      # 验证状态查询次数
POLL_SECONDS=10                       # 每次查询间隔（秒）
NGINX_BIN="/www/server/nginx/sbin/nginx"
VHOST_DIR="/www/server/panel/vhost/nginx"
# 安全原则：复用已有 ssl.com 站点；独立 HTTPS 配置，不覆盖其他网站和证书

set -Eeuo pipefail
umask 077
die(){ echo "[错误] $*" >&2; exit 1; }
warn(){ echo "[注意] $*" >&2; }
show_instructions(){
  echo
  echo "===== 部署须知 ====="
  echo "1) 建议先在宝塔 → 网站中建立 ssl.com 纯静态站点，绑定目标公网 IP。"
  echo "2) 请确认网站根目录为 $WEBROOT，公网 TCP 80/443 已放行。"
  echo "3) 保留宝塔的 ssl.com.conf；程序优先复用其 80 端口，不会创建重复 80 配置。"
  echo "4) 申请使用 ZeroSSL API Key（运行时隐藏输入），仅签发 IP 证书。"
  echo "5) 若公网 IP 经 NAT 转发，不需要在网卡绑定公网 IP。"
  echo "6) 如果现有网站占用 443 默认站点，程序会停止，不会修改其他业务。"
  echo "==================="
  echo
}
info(){ echo "[信息] $*"; }
trap 'echo "[失败] 第 $LINENO 行。证书订单/文件保留，可检查日志后处理；不会自动重复下单。" >&2' ERR

[[ ${EUID} -eq 0 ]] || die "请使用 root 执行"
[[ -r /etc/os-release ]] || die "无法识别系统"
. /etc/os-release
[[ "${ID:-}" == "debian" && "${VERSION_ID%%.*}" =~ ^[0-9]+$ && "${VERSION_ID%%.*}" -ge 12 ]] || die "仅支持 Debian 12 或更高版本"
[[ -x "$NGINX_BIN" && -d "$VHOST_DIR" ]] || die "没有检测到宝塔 Nginx，请先安装宝塔及 Nginx"
command -v apt-get >/dev/null || die "缺少 apt-get"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl jq openssl ca-certificates >/dev/null

IP="$DEFAULT_IP"
if [[ -z "$IP" ]]; then
  DETECTED_IP="$(curl --noproxy '*' -4fsS --connect-timeout 5 --max-time 12 https://api.ipify.org || true)"
  read -r -p "公网 IPv4 [${DETECTED_IP:-手动输入}]: " IP </dev/tty
  IP="${IP:-$DETECTED_IP}"
fi
[[ "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "IP 格式错误"
IFS=. read -r a b c d <<<"$IP"
for n in "$a" "$b" "$c" "$d"; do ((10#$n <= 255)) || die "IP 格式错误"; done
[[ "$IP" != 0.* && "$IP" != 127.* && "$IP" != 255.* ]] || die "请使用公网 IPv4"

CERT_DIR="$CERT_BASE/$IP"
CONF="$VHOST_DIR/zz-zerossl-ip-${IP//./-}.conf"
EXISTING_SITE="$VHOST_DIR/ssl.com.conf"
SITE_MODE="standalone"
if [[ -f "$EXISTING_SITE" ]] && grep -Eq "server_name[[:space:]][^;]*$IP([[:space:];]|$)" "$EXISTING_SITE"; then
  [[ "$WEBROOT" == "/www/wwwroot/ssl.com" ]] || die "现有站点必须使用默认 WEBROOT"
  grep -Eq '^[[:space:]]*root[[:space:]]+/www/wwwroot/ssl[.]com[[:space:]]*;' "$EXISTING_SITE" ||
    die "宝塔 ssl.com 配置的 root 与预期不一致"
  SITE_MODE="existing"
  info "复用已有宝塔站点 $EXISTING_SITE；不创建重复的 80 端口"
fi
REUSE_CONF=0
if [[ -e "$CONF" ]]; then
  grep -Fq '# Managed by zerossl-ip-install.sh.' "$CONF" || die "配置不属于本脚本：$CONF"
  if grep -Eq '^[[:space:]]*listen[[:space:]]+443' "$CONF"; then
    # 已签发证书，允许重新执行 HTTPS 部署；只允许证书目录匹配本次 IP。
    grep -Fq "ssl_certificate $CERT_DIR/fullchain.pem;" "$CONF" ||
      die "现有 HTTPS 站点证书路径不同：$CONF"
    REUSE_CONF=2
    info "检测到此前部署过的 HTTPS 配置，将保留订单并重新检查 HTTPS"
  else
    [[ "$SITE_MODE" != "existing" ]] ||
      die "存在旧版重复 80 配置：$CONF；先移走旧文件并重载 nginx"
    REUSE_CONF=1
  fi
fi
# 仅允许当前脚本配置和选定的宝塔 ssl.com 配置声明此 IP。
CONFLICTS="$(grep -El "server_name[[:space:]][^;]*$IP([[:space:];]|$)" "$VHOST_DIR"/*.conf 2>/dev/null | grep -vFx "$CONF" || true)"
if [[ "$SITE_MODE" == "existing" ]]; then
  CONFLICTS="$(printf '%s\n' "$CONFLICTS" | grep -vFx "$EXISTING_SITE" || true)"
fi
[[ -z "$CONFLICTS" ]] || die "检测到其他重复绑定 IP 的站点：$CONFLICTS"
if [[ -f "$CERT_DIR/order.json" ]]; then
  info "发现已有订单，将继续原订单而不是再次创建"
fi
[[ "$WEBROOT" == /* && "$WEBROOT" != "/" && "$WEBROOT" != *$'\n'* ]] || die "WEBROOT 无效"
[[ "$CERT_BASE" != "$WEBROOT"* ]] || die "证书私钥不得位于网站根目录"
mkdir -p "$CERT_DIR" "$WEBROOT/.well-known/pki-validation"
chmod 700 "$CERT_DIR"
chmod 755 "$WEBROOT/.well-known" "$WEBROOT/.well-known/pki-validation"

show_instructions
echo
info "目标 IP：$IP"
info "验证目录：$WEBROOT/.well-known/pki-validation"
info "证书目录：$CERT_DIR"
info "部署模式：$SITE_MODE；目标 HTTPS 配置：$CONF"
read -r -p "确认 IP 已绑定宝塔站点（或允许脚本建立独立站点），并已放行 80/443？输入 YES: " CONFIRM </dev/tty
[[ "$CONFIRM" == "YES" ]] || die "用户取消"
read -r -s -p "输入 ZeroSSL API Key（输入不显示）: " API_KEY </dev/tty
echo
[[ "$API_KEY" =~ ^[a-zA-Z0-9]{16,128}$ ]] || die "API Key 格式不正确"
# 避免在命令行参数中直接带出 API Key；curl 从临时 fd 读取 URL。
api_url(){ printf 'url = "https://api.zerossl.com%s?access_key=%s"\n' "$1" "$API_KEY"; }

if [[ "$SITE_MODE" == "existing" ]]; then
  info "使用已绑定 IP 的宝塔 ssl.com 站点进行 HTTP 80 验证"
else
  warn "未检测到绑定该 IP 的 ssl.com.conf，将创建脚本独立 HTTP 验证站点"
fi
if [[ "$SITE_MODE" == "standalone" && "$REUSE_CONF" -eq 0 ]]; then
cat > "$CONF" <<EOF
# Managed by zerossl-ip-install.sh. Do not combine with another IP virtual host.
server {
    listen 80;
    server_name $IP;
    root $WEBROOT;
    location ~ ^/\\.well-known/pki-validation/[A-Za-z0-9_-]+\\.txt$ {
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
EOF
fi
if ! "$NGINX_BIN" -t; then
  if [[ "$SITE_MODE" == "standalone" && "$REUSE_CONF" -eq 0 ]]; then rm -f "$CONF"; fi
  die "Nginx 配置检查失败"
fi
"$NGINX_BIN" -s reload
printf 'READY\n' > "$WEBROOT/.well-known/pki-validation/test.txt"
chmod 644 "$WEBROOT/.well-known/pki-validation/test.txt"
HTTP_TEST="$(curl --noproxy '*' -fsS --max-time 15 "http://$IP/.well-known/pki-validation/test.txt" || true)"
if [[ "$HTTP_TEST" != "READY" ]]; then
  echo "===== HTTP 80 验证诊断 =====" >&2
  curl -sS -o /dev/null -w '公网 HTTP 状态码: %{http_code}\n' --noproxy '*' --max-time 10 "http://$IP/.well-known/pki-validation/test.txt" >&2 || true
  curl -sS -o /dev/null -w '本地 IP Host 状态码: %{http_code}\n' --noproxy '*' -H "Host: $IP" --max-time 10 "http://127.0.0.1/.well-known/pki-validation/test.txt" >&2 || true
  ls -l "$WEBROOT/.well-known/pki-validation/test.txt" >&2 || true
  die "HTTP 80 未返回 READY：请检查宝塔站点绑定 IP、80 端口、root 与文件权限；未创建 ZeroSSL 订单"
fi
rm -f "$WEBROOT/.well-known/pki-validation/test.txt"

info "生成 IP SAN 私钥与 CSR..."
if [[ ! -s "$CERT_DIR/private.key" || ! -s "$CERT_DIR/request.csr" ]]; then
  [[ ! -e "$CERT_DIR/order.json" ]] || die "已有订单但私钥或 CSR 缺失，停止以避免密钥失配"
  openssl req -new -newkey rsa:2048 -nodes -keyout "$CERT_DIR/private.key" \
    -out "$CERT_DIR/request.csr" -subj "/CN=$IP" -addext "subjectAltName=IP:$IP" >/dev/null 2>&1
fi
chmod 600 "$CERT_DIR/private.key"
info "向 ZeroSSL 创建 ${VALIDITY_DAYS} 天证书订单（已有订单会跳过）..."
if [[ ! -f "$CERT_DIR/order.json" ]]; then
  curl -fsS --config <(api_url "/certificates") -X POST \
    --data-urlencode "certificate_domains=$IP" \
    --data-urlencode "certificate_validity_days=$VALIDITY_DAYS" \
    --data-urlencode "certificate_csr@$CERT_DIR/request.csr" \
    --data-urlencode "strict_domains=1" -o "$CERT_DIR/order.json" || die "创建订单 HTTP 请求失败"
fi
CERT_ID="$(jq -r '.id // empty' "$CERT_DIR/order.json")"
[[ -n "$CERT_ID" ]] || { jq '{success,error}' "$CERT_DIR/order.json"; die "证书订单创建失败"; }
info "订单 ID：$CERT_ID"

VALIDATION_URL="$(jq -r --arg ip "$IP" '.validation.other_methods[$ip].file_validation_url_http // empty' "$CERT_DIR/order.json")"
case "$VALIDATION_URL" in
  "http://$IP/.well-known/pki-validation/"*.txt) ;;
  *) die "ZeroSSL 返回的验证 URL 异常：$VALIDATION_URL" ;;
esac
FILE="$WEBROOT/.well-known/pki-validation/${VALIDATION_URL##*/}"
jq -er --arg ip "$IP" '.validation.other_methods[$ip].file_validation_content | join("\n")' "$CERT_DIR/order.json" > "$FILE"
chmod 644 "$FILE"
curl --noproxy '*' -fsS --max-time 15 "$VALIDATION_URL" -o "$CERT_DIR/public-validation.txt" || die "公网验证文件无法访问"
cmp -s "$FILE" "$CERT_DIR/public-validation.txt" || die "公网验证内容与 ZeroSSL 不一致"

info "HTTP TXT 文件公网验证成功，准备通知 ZeroSSL 进行 HTTP 80 验证..."
curl -fsS --config <(api_url "/certificates/$CERT_ID") -o "$CERT_DIR/status.json" || die "查询订单状态失败"
CURRENT_STATUS="$(jq -r '.status // empty' "$CERT_DIR/status.json")"
if [[ "$CURRENT_STATUS" == "draft" ]]; then
  curl -fsS --config <(api_url "/certificates/$CERT_ID/challenges") -X POST \
    --data-urlencode "validation_method=HTTP_CSR_HASH" \
    -o "$CERT_DIR/verify.json" || die "提交验证请求失败"
  if [[ "$(jq -r '.success == false' "$CERT_DIR/verify.json")" == "true" ]]; then
    jq '.error' "$CERT_DIR/verify.json"; die "ZeroSSL 拒绝验证"
  fi
fi

STATUS=""
for ((i=1; i<=POLL_ATTEMPTS; i++)); do
  curl -fsS --config <(api_url "/certificates/$CERT_ID") \
    -o "$CERT_DIR/status.json" || die "查询签发状态失败"
  STATUS="$(jq -r '.status // empty' "$CERT_DIR/status.json")"
  info "签发状态（$i/$POLL_ATTEMPTS）：$STATUS"
  [[ "$STATUS" == "issued" ]] && break
  [[ "$STATUS" == "cancelled" || "$STATUS" == "expired" || "$STATUS" == "revoked" ]] && die "订单状态异常：$STATUS"
  sleep "$POLL_SECONDS"
done
[[ "$STATUS" == "issued" ]] || die "尚未签发。订单已保留在 $CERT_DIR，请稍后检查 ZeroSSL 状态"

info "ZeroSSL 状态 issued：下载 certificate.crt 和 ca_bundle.crt，合并 fullchain.pem..."
curl -fsS --config <(api_url "/certificates/$CERT_ID/download/json") \
  -o "$CERT_DIR/download.json" || die "下载证书失败"
jq -e '."certificate.crt" and ."ca_bundle.crt"' "$CERT_DIR/download.json" >/dev/null || die "证书下载内容错误"
jq -r '."certificate.crt"' "$CERT_DIR/download.json" > "$CERT_DIR/certificate.crt"
jq -r '."ca_bundle.crt"' "$CERT_DIR/download.json" > "$CERT_DIR/ca_bundle.crt"
cat "$CERT_DIR/certificate.crt" "$CERT_DIR/ca_bundle.crt" > "$CERT_DIR/fullchain.pem"
chmod 600 "$CERT_DIR/private.key"
chmod 644 "$CERT_DIR/fullchain.pem" "$CERT_DIR/certificate.crt" "$CERT_DIR/ca_bundle.crt"
openssl x509 -in "$CERT_DIR/certificate.crt" -noout -checkip "$IP" | grep -q 'does match certificate' || die "证书 SAN 未包含目标 IP"
CERT_PUB="$(openssl x509 -in "$CERT_DIR/certificate.crt" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)"
KEY_PUB="$(openssl pkey -in "$CERT_DIR/private.key" -pubout -outform DER | openssl dgst -sha256)"
[[ "$CERT_PUB" == "$KEY_PUB" ]] || die "私钥不匹配"

# 裸 IP HTTPS 通常不发送域名 SNI；使用 443 默认站点提供 IP 证书。
# NAT 服务器上公网 IP 不在网卡上，因此不能 listen 公网IP:443。
# 若其他站点已有默认 HTTPS 监听，停止并由管理员决定是否替换，以免影响其他服务。
# 检查默认 HTTPS 站点。允许本脚本自己的 default_server；其他站点不能抢占。
DEFAULT_CONFLICTS="$(grep -lE '^[[:space:]]*listen[[:space:]]+[^;]*443[^;]*default_server[^;]*;' "$VHOST_DIR"/*.conf 2>/dev/null | grep -vFx "$CONF" || true)"
[[ -z "$DEFAULT_CONFLICTS" ]] ||
  die "其他站点已经指定 443 default_server：$DEFAULT_CONFLICTS；停止，避免影响原网站"
# 若 nginx.conf 或其他 include 目录声明 default_server，nginx -t 仍会拦截重复默认站点。
info "启用 443 HTTPS，并将 IP 证书设置为默认 TLS 站点..."
if [[ -f "$CONF" ]]; then
  cp -p "$CONF" "$CERT_DIR/vhost-before-https-$(date +%Y%m%d%H%M%S).conf.bak"
  cp -p "$CONF" "$CERT_DIR/http-vhost.conf"
fi
if [[ "$SITE_MODE" == "existing" ]]; then
cat > "$CONF" <<EOF
# Managed by zerossl-ip-install.sh. HTTPS-only; HTTP handled by ssl.com.conf.
server {
    listen 443 ssl default_server;
    server_name $IP;
    root $WEBROOT;
    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/private.key;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
else
cat > "$CONF" <<EOF
# Managed by zerossl-ip-install.sh. HTTP challenge and HTTPS IP site.
server {
    listen 80;
    server_name $IP;
    root $WEBROOT;
    location ~ ^/\\.well-known/pki-validation/[A-Za-z0-9_-]+\\.txt$ {
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
server {
    listen 443 ssl default_server;
    server_name $IP;
    root $WEBROOT;
    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/private.key;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
fi
if ! "$NGINX_BIN" -t; then
  if [[ -f "$CERT_DIR/http-vhost.conf" ]]; then cp -p "$CERT_DIR/http-vhost.conf" "$CONF"; else rm -f "$CONF"; fi
  die "HTTPS 配置检查失败，已恢复原配置"
fi
"$NGINX_BIN" -s reload
# curl 默认验证 CA 链和 IP SAN。HTTP 主页即使是 404，也不能判作证书故障。
if ! curl --noproxy '*' -sS -o /dev/null --max-time 15 "https://$IP/"; then
  die "HTTPS TLS 验证失败。检查 443 默认虚拟主机，原证书文件仍保留"
fi
REMOTE_CERT="$(echo | openssl s_client -connect "$IP:443" 2>/dev/null | openssl x509 -noout -fingerprint -sha256)" ||
  die "无法获取公网实际证书"
LOCAL_CERT="$(openssl x509 -in "$CERT_DIR/certificate.crt" -noout -fingerprint -sha256)"
[[ "$REMOTE_CERT" == "$LOCAL_CERT" ]] || die "公网 443 返回的证书不是刚签发的 IP 证书"

echo
echo "========== ZeroSSL IP HTTPS 部署成功 =========="
echo "IP 访问地址：https://$IP/"
echo "证书：$CERT_DIR/fullchain.pem"
echo "私钥：$CERT_DIR/private.key"
echo "证书详情："
openssl x509 -in "$CERT_DIR/certificate.crt" -noout -dates -ext subjectAltName
echo
echo "宝塔提示：网站 → ssl.com → SSL → 其他证书。"
echo "  如需在宝塔中更新证书：粘贴 fullchain.pem 与 private.key 的内容（不是路径）。"
echo "  如直接编辑 Nginx 配置，使用以下两行："
echo "  ssl_certificate $CERT_DIR/fullchain.pem;"
echo "  ssl_certificate_key $CERT_DIR/private.key;"
echo "  当前脚本已建立 $CONF 并配置 HTTPS，无需在 ssl.com.conf 再添加 listen 443。"
echo "  禁止同时创建多个 443 default_server，以免返回其他域名的证书。"
echo "  如原有域名网站（例如其他站点）共用 443，请检查其 SNI 证书是否仍正常。"
echo "  可验证：curl -Iv --noproxy '*' https://$IP/"
echo "  本脚本只完成首次签发；不包含自动续期，请在到期前重新签发。"
echo "============================================="

# 附：首次部署前应在宝塔建立 ssl.com 静态站点并绑定公网 IP。
# 若脚本发现已有 ssl.com.conf，将直接使用其 HTTP 80 验证路径，不覆盖它。
# 验证文件只需 HTTP 80 公开可读；证书私钥保存在 /etc/zerossl/ip/IP/，不放在 Web 根目录。
# 签发路径：生成 CSR -> API 订单 -> TXT 文件 -> 80 验证 -> issued -> 下载 -> 合并 -> 配置 443。
# 裸 IP HTTPS 必须由正确的 443 默认 TLS 站点返回 IP SAN 证书；NAT 环境不监听公网 IP:443。
# 成功后，如宝塔的 SSL 面板要填证书和密钥，请用文件内容；不要重复创建 HTTPS 监听。
# SSH 中断重试时保留 order.json/private.key；不要手工删除已有证书订单。
