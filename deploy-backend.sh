#!/bin/sh
# 백엔드 무중단 배포
#   1. 기존 컨테이너를 둔 채 새 컨테이너를 띄우고, 실제 API가 응답할 때까지 기다린다
#   2. nginx가 새 컨테이너로만 요청을 보내게 바꾼다
#   3. 기존 컨테이너는 처리 중인 요청을 끝낸 뒤 내린다
# 2번 없이 바로 내리면, 내리는 순간 기존 컨테이너로 간 요청이 응답을 못 받고 60초까지 멈춘다.
# 새 컨테이너가 준비되지 않으면 그것만 지우고 실패로 끝난다 (기존 컨테이너가 계속 서비스).
# 사용: sudo sh deploy-backend.sh   (이미지는 미리 docker compose pull backend로 받아 둔다)
set -eu
cd "$(dirname "$0")"

READY_TIMEOUT=${READY_TIMEOUT:-180}   # 새 컨테이너를 기다리는 최대 시간(초)
STOP_TIMEOUT=${STOP_TIMEOUT:-40}      # 처리 중인 요청(결제 등)이 끝나기를 기다리는 최대 시간(초)
MIN_FREE_MB=${MIN_FREE_MB:-500}       # 백엔드를 하나 더 띄우는 데 필요한 여유(남은 메모리 + 남은 스왑, MB)

ids() { docker compose ps -q backend | sort; }

# 실제 API로 확인한다 (DB 조회까지 되는지)
ready() {
    docker exec "$1" wget -q -T 5 -O /dev/null http://127.0.0.1:8080/api/v1/performances
}

# nginx가 요청을 보낼 컨테이너를 하나로 고정 / 해제(원래대로 backend 이름으로 찾음)
pin() {
    name=$(docker inspect -f '{{.Name}}' "$1" | tr -d /)
    docker compose exec -T frontend sh -c "mkdir -p /etc/nginx/backend-pin && echo 'set \$backend_upstream http://$name:8080;' > /etc/nginx/backend-pin/pin.conf && nginx -s reload"
}
unpin() {
    docker compose exec -T frontend sh -c 'rm -f /etc/nginx/backend-pin/pin.conf && nginx -s reload'
}

# 실행 중인 nginx에 backend-pin 설정이 없으면 한 번만 재시작해 읽게 한다 (파일 마운트라 reload로는 새 파일이 안 보임)
docker compose exec -T frontend grep -q backend-pin /etc/nginx/conf.d/default.conf || docker compose restart frontend

# 백엔드 2개가 잠시 같이 떠야 한다. 여유가 없으면 OOM으로 DB까지 죽을 수 있어, 잠깐 502가 나더라도 교체 방식으로 배포한다
FREE_MB=$(awk '/^(MemAvailable|SwapFree):/ {sum += $2} END {print int(sum / 1024)}' /proc/meminfo)
if [ "$FREE_MB" -lt "$MIN_FREE_MB" ]; then
    echo "여유 메모리 ${FREE_MB}MB < ${MIN_FREE_MB}MB: 기존 컨테이너를 바로 교체합니다 (기동하는 동안 502 발생)"
    docker compose up -d --no-deps backend
    docker compose exec -T frontend nginx -s reload
    exit 0
fi

OLD=$(ids)
COUNT=$(echo "$OLD" | grep -c . || true)

# 새 컨테이너가 준비될 때까지 요청은 기존 컨테이너로만 보낸다
trap unpin EXIT
if [ "$COUNT" -gt 0 ]; then pin "$(echo "$OLD" | head -n 1)"; fi

# 기존 컨테이너는 두고(--no-recreate) 새 이미지로 하나만 더 띄운다
docker compose up -d --no-deps --no-recreate --scale backend=$((COUNT + 1)) backend

NEW=""
for id in $(ids); do
    case "$OLD" in *"$id"*) ;; *) NEW=$id ;; esac
done
[ -n "$NEW" ] || { echo "새 컨테이너를 찾지 못했습니다"; exit 1; }

echo "새 컨테이너 준비 대기: $NEW"
START=$(date +%s)
OK=0
while [ "$OK" -lt 3 ]; do
    if ready "$NEW" 2>/dev/null; then OK=$((OK + 1)); else OK=0; fi
    # 시간이 지났거나, 기동에 계속 실패해 3번 넘게 재시작했으면 포기한다
    if [ $(($(date +%s) - START)) -ge "$READY_TIMEOUT" ] || [ "$(docker inspect -f '{{.RestartCount}}' "$NEW")" -ge 3 ]; then
        echo "새 컨테이너가 준비되지 않아 지웁니다. 기존 컨테이너는 그대로입니다."
        docker logs --tail 50 "$NEW" || true
        docker rm -f "$NEW"
        exit 1
    fi
    sleep 1
done
echo "준비 완료: $(($(date +%s) - START))초"

pin "$NEW"
sleep 2
for id in $OLD; do
    docker stop -t "$STOP_TIMEOUT" "$id" >/dev/null
    docker rm "$id" >/dev/null
done
echo "배포 완료"
