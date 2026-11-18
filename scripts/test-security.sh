#!/usr/bin/env bash
# [담당자: 5번 검증 및 발표]
# [용도: 보안 기능 자동 검증 스크립트]
#
# 사용법 (프로젝트 루트에서):
#   docker compose up -d --build
#   bash scripts/test-security.sh
#
# 테스트용 클라이언트 컨테이너:
#   KEEP=1 bash scripts/test-security.sh
#
# 주의: compose.role4-test.yml 로 띄운 admin-client(10.0.0.10)가 켜져 있으면
#       IP가 겹치므로 먼저 내려주세요.

set -u

# ── 설정값 (docker-compose.yml / setup-rules.sh 기준) ─────────────────
FW=secure-firewall
WEB=secure-web
FW_PUBLIC_IP=172.20.0.2     # 방화벽의 외부망 IP
FW_ADMIN_IP=10.0.0.2        # 방화벽의 관리자망 IP
WEB_IP=172.30.0.10          # DMZ 웹서버 IP
ADMIN_IP=10.0.0.10          # 허용된 관리자 IP (setup-rules.sh 기본값)
OTHER_IP=10.0.0.11          # 허용되지 않은 IP
ADMIN_CLIENT=verify-admin
OTHER_CLIENT=verify-other
NMAP_IMAGE=instrumentisto/nmap

PASS=0
FAIL=0
pass() { echo "  ✅ PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  ❌ FAIL: $1"; FAIL=$((FAIL + 1)); }
info() { echo "  ·  $1"; }
step() { echo; echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; echo "▶ $1"; echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }

cleanup() {
    docker exec "$FW" fail2ban-client set sshd unbanip "$ADMIN_IP" >/dev/null 2>&1
    if [ "${KEEP:-0}" != "1" ]; then
        docker rm -f "$ADMIN_CLIENT" "$OTHER_CLIENT" >/dev/null 2>&1
    fi
}
trap cleanup EXIT

# SSH 포트에 연결해서 배너(SSH-2.0-...)를 읽어 옴. 로그인 시도는 하지 않음
ssh_banner() {
    docker exec "$1" timeout 5 bash -c \
        "exec 3<>/dev/tcp/$FW_ADMIN_IP/22 && head -c 20 <&3" 2>/dev/null | tr -d '\r\n'
}

# ── 0. 사전 점검 ─────────────────────────────────────────────────────
step "0. 사전 점검"

for c in "$FW" "$WEB"; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != "true" ]; then
        echo "  $c 컨테이너가 실행 중이 아닙니다. 먼저 docker compose up -d --build 를 실행하세요."
        exit 1
    fi
done
info "컨테이너 실행 확인: $FW, $WEB"

net_of() {
    docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$FW" \
        | grep -E "(^|_)$1\$" | head -n 1
}
PUBLIC_NET=$(net_of public-net)
ADMIN_NET=$(net_of admin-net)
FW_IMAGE=$(docker inspect -f '{{.Config.Image}}' "$FW")
info "외부망: $PUBLIC_NET / 관리자망: $ADMIN_NET"

if [ "$(docker exec "$FW" cat /proc/sys/net/ipv4/ip_forward)" = "1" ]; then
    info "방화벽 IP 포워딩 켜짐 (ip_forward=1)"
else
    info "⚠️ 방화벽 ip_forward=0 → 웹 포워딩이 안 될 수 있음"
    info "   docker-compose.yml 의 firewall 에 sysctls: - net.ipv4.ip_forward=1 추가 필요"
fi

if docker exec "$FW" fail2ban-client ping >/dev/null 2>&1; then
    info "fail2ban 동작 중"
else
    info "⚠️ fail2ban 응답 없음"
fi

# 이전 테스트/시연에서 관리자 IP가 차단된 상태면 SSH 테스트가 실패하므로 먼저 해제
docker exec "$FW" fail2ban-client set sshd unbanip "$ADMIN_IP" >/dev/null 2>&1
info "관리자 IP($ADMIN_IP) fail2ban 차단 상태 초기화"

# 테스트용 클라이언트 생성 (관리자 IP / 비허용 IP)
docker rm -f "$ADMIN_CLIENT" "$OTHER_CLIENT" >/dev/null 2>&1
if ! docker run -d --name "$ADMIN_CLIENT" --network "$ADMIN_NET" --ip "$ADMIN_IP" "$FW_IMAGE" sleep infinity >/dev/null \
 || ! docker run -d --name "$OTHER_CLIENT" --network "$ADMIN_NET" --ip "$OTHER_IP" "$FW_IMAGE" sleep infinity >/dev/null; then
    echo "  테스트 클라이언트 생성 실패 (IP 충돌이면 role4 테스트 컨테이너를 먼저 내려주세요)"
    exit 1
fi
info "테스트 클라이언트: $ADMIN_CLIENT($ADMIN_IP), $OTHER_CLIENT($OTHER_IP)"

# ── 1. 웹 접속 (TCP 80 통과) ─────────────────────────────────────────
step "1. 웹 접속 확인 (TCP 80 통과)"

code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://localhost/ 2>/dev/null)
if [ "$code" = "200" ]; then
    pass "호스트 → localhost:80 응답 200"
else
    fail "호스트 → localhost:80 응답 '$code' (200 기대)"
fi

code=$(docker run --rm --network "$PUBLIC_NET" "$FW_IMAGE" \
    curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$FW_PUBLIC_IP/" 2>/dev/null)
if [ "$code" = "200" ]; then
    pass "외부망 사용자 → 방화벽($FW_PUBLIC_IP):80 → DMZ 웹서버 응답 200"
else
    fail "외부망 사용자 → 방화벽:80 응답 '$code' (200 기대)"
fi

if docker run --rm --network "$PUBLIC_NET" "$FW_IMAGE" \
    curl -s -m 3 -o /dev/null "http://$WEB_IP/" 2>/dev/null; then
    fail "외부망에서 DMZ 웹서버($WEB_IP)로 직접 접속됨 (차단돼야 함)"
else
    pass "외부망에서 DMZ 웹서버($WEB_IP) 직접 접속 차단 (방화벽 경유만 가능)"
fi

# ── 2. nmap 포트 스캔 (Default Deny) ─────────────────────────────────
step "2. nmap 포트 스캔 (80 외 전체 차단)"
info "외부망에서 방화벽($FW_PUBLIC_IP) 스캔 중... (첫 실행 시 nmap 이미지 다운로드)"

scan=$(docker run --rm --network "$PUBLIC_NET" "$NMAP_IMAGE" \
    -Pn -T4 -p 1-1024,2222,3306,8080,9000 "$FW_PUBLIC_IP" 2>&1)
echo "$scan" | grep -E '^([0-9]+/tcp|Not shown)' | sed 's/^/     /'
open_ports=$(echo "$scan" | grep -E '^[0-9]+/tcp +open ' | cut -d/ -f1 | tr '\n' ' ' | sed 's/ $//')
if [ "$open_ports" = "80" ]; then
    pass "열린 포트는 80 하나뿐 (22, 9000 포함 나머지 전부 filtered)"
elif [ -z "$open_ports" ] && ! echo "$scan" | grep -q 'Nmap done'; then
    fail "nmap 실행 실패 (이미지 다운로드/네트워크 확인)"
else
    fail "열린 포트: '${open_ports:-없음}' (80 하나만 기대)"
fi

# ── 3. 관리자 IP 외 SSH 차단 ────────────────────────────────────────
step "3. SSH 접근 제어 (관리자 IP만 허용)"

banner=$(ssh_banner "$ADMIN_CLIENT")
if echo "$banner" | grep -q '^SSH-'; then
    pass "관리자 IP($ADMIN_IP) → SSH 연결됨 ($banner)"
else
    fail "관리자 IP($ADMIN_IP) → SSH 연결 안 됨"
fi

banner=$(ssh_banner "$OTHER_CLIENT")
if [ -z "$banner" ]; then
    pass "비허용 IP($OTHER_IP) → SSH 차단 (응답 없음)"
else
    fail "비허용 IP($OTHER_IP) → SSH 연결됨 (차단돼야 함)"
fi

# ── 4. 자동 복구 (Auto-Healing) ─────────────────────────────────────
step "4. 웹서버 장애 시 자동 복구"
info "docker kill 은 '수동 중지'로 처리돼 재시작되지 않으므로, nginx 프로세스를 종료해 장애를 만듭니다"

before=$(docker inspect -f '{{.RestartCount}}' "$WEB")
t0=$(date +%s)
docker exec "$WEB" nginx -s stop >/dev/null 2>&1
info "nginx 프로세스 종료 (장애 발생)"

restarted=""
for _ in $(seq 1 30); do
    sleep 1
    rc=$(docker inspect -f '{{.RestartCount}}' "$WEB")
    run=$(docker inspect -f '{{.State.Running}}' "$WEB")
    if [ "$rc" -gt "$before" ] && [ "$run" = "true" ]; then
        restarted=$(( $(date +%s) - t0 ))
        break
    fi
done

if [ -n "$restarted" ]; then
    pass "컨테이너 자동 재시작: 약 ${restarted}초 (재시작 횟수 $before → $rc)"
    healthy=""
    for _ in $(seq 1 30); do
        if [ "$(docker inspect -f '{{.State.Health.Status}}' "$WEB")" = "healthy" ]; then
            healthy=$(( $(date +%s) - t0 ))
            break
        fi
        sleep 1
    done
    if [ -n "$healthy" ]; then
        pass "헬스체크 healthy 복귀: 장애 후 약 ${healthy}초"
    else
        fail "30초 안에 healthy 상태로 돌아오지 않음"
    fi
else
    fail "30초 안에 자동 재시작되지 않음"
fi

# ── 5. fail2ban 자동 차단 ───────────────────────────────────────────
step "5. SSH 비밀번호 3회 실패 → fail2ban 자동 차단"
info "관리자 IP 대역 내부가 감염된 상황 가정: $ADMIN_CLIENT 에서 틀린 비밀번호 3회 입력"

docker exec "$FW" fail2ban-client set sshd unbanip "$ADMIN_IP" >/dev/null 2>&1
docker exec "$ADMIN_CLIENT" sh -c \
    'printf "#!/bin/sh\necho wrong-password\n" > /tmp/askpass && chmod +x /tmp/askpass'
docker exec -e DISPLAY=:0 -e SSH_ASKPASS=/tmp/askpass -e SSH_ASKPASS_REQUIRE=force "$ADMIN_CLIENT" \
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
        -o PubkeyAuthentication=no -o PreferredAuthentications=password \
        -o NumberOfPasswordPrompts=3 "admin@$FW_ADMIN_IP" true >/dev/null 2>&1

banned=""
for _ in $(seq 1 15); do
    sleep 1
    if docker exec "$FW" fail2ban-client status sshd 2>/dev/null | grep -q "$ADMIN_IP"; then
        banned=1
        break
    fi
done

docker exec "$FW" fail2ban-client status sshd 2>/dev/null | sed 's/^/     /'
if [ -n "$banned" ]; then
    pass "fail2ban 이 $ADMIN_IP 를 차단 목록에 등록"
    info "방화벽에 자동 추가된 규칙:"
    docker exec "$FW" iptables -S f2b-sshd 2>/dev/null | sed 's/^/     /'
    if [ -z "$(ssh_banner "$ADMIN_CLIENT")" ]; then
        pass "차단 후 $ADMIN_IP → SSH 연결 불가"
    else
        fail "차단 후에도 $ADMIN_IP → SSH 연결됨"
    fi
else
    fail "15초 안에 차단되지 않음 (/var/log/auth.log, fail2ban 설정 확인)"
fi

# ── 결과 ─────────────────────────────────────────────────────────────
step "결과: PASS $PASS / FAIL $FAIL"
[ "$FAIL" -eq 0 ]