#!/bin/bash
# hooks/_selftest.sh — 훅 발동 회귀 시험 (v1.19.0 신설)
#
# 목적: "배선돼 있으나 영구 무발동" 사고(5회 반복 — v1.9.1 CoWork 미발동 · v1.11.2 stdin 무발동 ·
#       고아 훅 6종 · v1.13.0 환기훅 소실 · v1.19.0 link-integrity/하네스 3종 죽은 env)의 재발 방지.
#       실제 Claude Code 훅 프로토콜(stdin JSON)을 그대로 파이프해 "발동하는가"를 단언한다.
# 사용: bash hooks/_selftest.sh   → 전건 PASS 시 exit 0, 실패 있으면 exit 1
# 위치: 플러그인 개발원본 hooks/. 배포 전(build.sh --deploy) 수동 실행 권장.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/dz-hook-selftest.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

# ⛔ 실 발신 격리 (v1.28.0) — 시험은 어떤 경우에도 바깥으로 나가지 않는다.
#    dz-gitlab-sync 의 연속 실패 환기는 DZ_SYNC_ALERT_CMD 가 없으면 ~/.claude/dz-sync-alert.sh
#    를 자동으로 찾는다. 그 파일이 있는 기기에서 시험을 돌리면 **실제 Slack 으로 나간다.**
#    (같은 유형의 실사고: 모니터링 훅 검증에서 스텁을 두지 않아 509건이 실 서버로 갔다)
#    그래서 시험 전체를 무해한 스텁으로 고정한다. 개별 시험이 덮어써도 실 경로로는 못 간다.
#    격리가 실제로 듣는지 눈으로 보려면 로그를 TMP 밖으로 빼서 돌린다 (trap 이 TMP 를 지운다):
#      DZ_SELFTEST_ALERT_LOG=/tmp/stub.log bash hooks/_selftest.sh && cat /tmp/stub.log
ALERT_STUB="$TMP/alert-stub.sh"
ALERT_STUB_LOG="${DZ_SELFTEST_ALERT_LOG:-$TMP/alert-stub.log}"
export ALERT_STUB_LOG
{
  printf '#!/usr/bin/env bash\n'
  printf 'printf "%%s\\n" "$1" >> "${ALERT_STUB_LOG:-/dev/null}"\n'
} > "$ALERT_STUB"
chmod +x "$ALERT_STUB"
export DZ_SYNC_ALERT_CMD="$ALERT_STUB"

# ⛔ git 설정 격리 (v1.29.2) — 시험 저장소는 이 PC 의 시스템·전역 git 설정을 읽지 않는다.
#    ① 계측 누수: 전역 core.hooksPath 가 Litmus(사내 AI 계측) 훅이면 시험 저장소마다 훅이 붙어
#       **시험 커밋이 중앙 KPI 로 전송된다**(2026-09-11 실측: 맥미니B 70건 · A2 22건).
#    ② 기기 간 결과 차이: Apple Git 은 시스템 설정에 init.defaultBranch=main 이 있고 Homebrew git 은
#       없다(→ master). 빈 원격을 main 으로 가정하는 시험 4건이 Homebrew git 기기에서만 실패했다.
#    그래서 시스템 설정은 끄고, 전역은 기본 분기 한 줄만 둔 임시 파일로 고정한다.
#    진단: 워크스페이스 참고자료/리포트/2026-09-11-맥미니B-rebase중단-미푸시0오표시-진단.md §8
GIT_ISO_CFG="$TMP/isolated.gitconfig"
printf '[init]\n\tdefaultBranch = main\n' > "$GIT_ISO_CFG"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$GIT_ISO_CFG"

json() { printf '{"tool_name":"%s","tool_input":{"file_path":"%s"}}' "$1" "$2"; }

check() { # $1=이름 $2=기대 문자열 $3=실제 출력
  if printf '%s' "$3" | grep -q "$2"; then
    echo "  PASS  $1"; PASS=$((PASS+1))
  else
    echo "  FAIL  $1 — 기대 「$2」 미검출"; FAIL=$((FAIL+1))
  fi
}

# 격리 전제 검증 — 격리가 안 먹으면(GIT_CONFIG_GLOBAL 은 git 2.32+) 아래 시험이 계측으로 새거나
# 기기마다 갈린다. 조용히 통과시키지 않고 여기서 드러낸다.
echo "[0/19] git 설정 격리 — 시험 저장소가 PC 의 git 설정을 읽지 않는가 (v1.29.2)"
ISO_PROBE="$TMP/iso-probe.git"
git init -q --bare "$ISO_PROBE" >/dev/null 2>&1
if [ -z "$(git -C "$ISO_PROBE" config --get core.hooksPath 2>/dev/null)" ]; then
  echo "  PASS  격리(전역 훅 경로 없음 — Litmus 등 전역 훅이 시험 저장소에 붙지 않음)"; PASS=$((PASS+1))
else
  echo "  FAIL  격리(전역 훅 경로가 보임: $(git -C "$ISO_PROBE" config --get core.hooksPath) — 시험 커밋이 계측으로 샐 수 있음)"; FAIL=$((FAIL+1))
fi
if [ "$(cat "$ISO_PROBE/HEAD" 2>/dev/null)" = "ref: refs/heads/main" ]; then
  echo "  PASS  격리(새 저장소 기본 분기 main)"; PASS=$((PASS+1))
else
  echo "  FAIL  격리(새 저장소 기본 분기: $(cat "$ISO_PROBE/HEAD" 2>/dev/null) — 기기마다 결과가 갈릴 수 있음)"; FAIL=$((FAIL+1))
fi

echo "[1/19] link-integrity-check — 깨진 링크 md 에서 경고가 나오는가"
BROKEN_MD="$TMP/broken.md"
printf '[존재하지 않는 파일](./no-such-file-xyz.md)\n' > "$BROKEN_MD"
OUT="$(json Write "$BROKEN_MD" | bash "$HERE/link-integrity-check.sh" 2>&1 || true)"
check "link-integrity-check(발동)" "깨진 링크" "$OUT"
OUT2="$(json Write "$TMP/ok.txt" | bash "$HERE/link-integrity-check.sh" 2>&1 || true)"
[ -z "$OUT2" ] && { echo "  PASS  link-integrity-check(비대상 무음)"; PASS=$((PASS+1)); } || { echo "  FAIL  link-integrity-check(비대상인데 출력)"; FAIL=$((FAIL+1)); }

echo "[2/19] code-quality-reminder — 게이트 켜짐 + 확장자별 체크리스트가 나오는가"
OUT="$(json Edit "$TMP/Sample.java" | FORGE_DEV_HOOKS=1 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
check "code-quality-reminder(.java 발동)" "코드 품질" "$OUT"
# v1.20.0 퍼블리싱 계열 확대 — 코드 계열(.js)과 마크업·스타일 계열(.scss)이 각각 맞는 체크리스트를 내는가
OUT="$(json Edit "$TMP/app.js" | FORGE_DEV_HOOKS=1 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
check "code-quality-reminder(.js 발동)" "코드 품질" "$OUT"
OUT="$(json Edit "$TMP/style.scss" | FORGE_DEV_HOOKS=1 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
check "code-quality-reminder(.scss 퍼블리싱 체크리스트)" "퍼블리싱 품질" "$OUT"
OUT="$(json Edit "$TMP/page.html" | FORGE_DEV_HOOKS=1 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
check "code-quality-reminder(.html 퍼블리싱 체크리스트)" "퍼블리싱 품질" "$OUT"
# 비대상 확장자는 조용해야 한다(소음 방지)
OUT2="$(json Edit "$TMP/note.md" | FORGE_DEV_HOOKS=1 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
[ -z "$OUT2" ] && { echo "  PASS  code-quality-reminder(비대상 .md 무음)"; PASS=$((PASS+1)); } || { echo "  FAIL  code-quality-reminder(비대상인데 출력)"; FAIL=$((FAIL+1)); }
OUT2="$(json Edit "$TMP/Sample.java" | FORGE_DEV_HOOKS=0 bash "$HERE/code-quality-reminder.sh" 2>&1 || true)"
[ -z "$OUT2" ] && { echo "  PASS  code-quality-reminder(게이트 꺼짐 무음)"; PASS=$((PASS+1)); } || { echo "  FAIL  code-quality-reminder(게이트 꺼짐인데 출력)"; FAIL=$((FAIL+1)); }

echo "[3/19] security-auto-trigger — 보안 파일명에서 경고가 나오는가"
OUT="$(json Edit "$TMP/AuthService.java" | FORGE_DEV_HOOKS=1 bash "$HERE/security-auto-trigger.sh" 2>&1 || true)"
check "security-auto-trigger(발동)" "보안 민감" "$OUT"

echo "[4/19] build-verify-reminder — 5회째 편집에서 리마인더가 나오는가"
COUNTER="/tmp/.forge-edit-counter"
SAVED=""; [ -f "$COUNTER" ] && SAVED="$(cat "$COUNTER")"
echo 4 > "$COUNTER"
OUT="$(json Edit "$TMP/app.ts" | FORGE_DEV_HOOKS=1 bash "$HERE/build-verify-reminder.sh" 2>&1 || true)"
check "build-verify-reminder(.ts 5회째 발동)" "빌드 검증" "$OUT"
# v1.20.0 퍼블리싱 계열 확대 — .js/.scss 도 카운트 대상인가
echo 4 > "$COUNTER"
OUT="$(json Edit "$TMP/app.js" | FORGE_DEV_HOOKS=1 bash "$HERE/build-verify-reminder.sh" 2>&1 || true)"
check "build-verify-reminder(.js 5회째 발동)" "빌드 검증" "$OUT"
echo 4 > "$COUNTER"
OUT="$(json Edit "$TMP/style.scss" | FORGE_DEV_HOOKS=1 bash "$HERE/build-verify-reminder.sh" 2>&1 || true)"
check "build-verify-reminder(.scss 5회째 발동)" "빌드 검증" "$OUT"
# 비대상 확장자는 카운트도 출력도 없어야 한다
echo 4 > "$COUNTER"
OUT2="$(json Edit "$TMP/note.md" | FORGE_DEV_HOOKS=1 bash "$HERE/build-verify-reminder.sh" 2>&1 || true)"
[ -z "$OUT2" ] && { echo "  PASS  build-verify-reminder(비대상 .md 무음)"; PASS=$((PASS+1)); } || { echo "  FAIL  build-verify-reminder(비대상인데 출력)"; FAIL=$((FAIL+1)); }
if [ -n "$SAVED" ]; then echo "$SAVED" > "$COUNTER"; else rm -f "$COUNTER"; fi

echo ""
echo "[5/19] link-integrity-scan — 전수 스캔이 기준선·증가를 잡는가 (2026-08-13 신설)"
# 시험 대상은 「발동하는가」가 아니라 **「거짓 통과하지 않는가」**다.
# 임시 저장소는 반드시 워크스페이스 밖에 만든다 — dz-sync 가 푸시해 버린다.
SCANWS="$TMP/scanws"
mkdir -p "$SCANWS/규칙/프로세스/scripts" "$SCANWS/문서"
cp "$HERE/../../../douzone-forge/규칙/프로세스/scripts/linkcheck.py" \
   "$SCANWS/규칙/프로세스/scripts/linkcheck.py" 2>/dev/null \
  || cp "${DZ_FORGE_DIR:-$HOME/Workspace/douzone-forge}/규칙/프로세스/scripts/linkcheck.py" \
        "$SCANWS/규칙/프로세스/scripts/linkcheck.py" 2>/dev/null
if [ -f "$SCANWS/규칙/프로세스/scripts/linkcheck.py" ]; then
  printf '[깨진 링크](없는파일.md)\n' > "$SCANWS/문서/a.md"
  ( cd "$SCANWS" && git init -q . && git add -A && \
    git -c user.email=t@t -c user.name=t commit -qm init ) >/dev/null 2>&1

  OUT="$(CLAUDE_PROJECT_DIR="$SCANWS" bash "$HERE/link-integrity-scan.sh" 2>&1 || true)"
  check "link-integrity-scan(최초 기준선 보고)" "기준선" "$OUT"

  OUT2="$(CLAUDE_PROJECT_DIR="$SCANWS" bash "$HERE/link-integrity-scan.sh" 2>&1 || true)"
  [ -z "$OUT2" ] && { echo "  PASS  link-integrity-scan(변화 없음 무음)"; PASS=$((PASS+1)); } \
                 || { echo "  FAIL  link-integrity-scan(변화 없는데 출력)"; FAIL=$((FAIL+1)); }

  printf '[또 깨짐](역시없음.md)\n' > "$SCANWS/문서/b.md"
  ( cd "$SCANWS" && git add -A && git -c user.email=t@t -c user.name=t commit -qm more ) >/dev/null 2>&1
  OUT="$(CLAUDE_PROJECT_DIR="$SCANWS" bash "$HERE/link-integrity-scan.sh" 2>&1 || true)"
  check "link-integrity-scan(증가 감지)" "증가" "$OUT"

  # ⚠️ cwd 회귀 — 검사기가 git ls-files 기준이라 cd 를 빠뜨리면 조용히 「0건」이 된다.
  #    훅을 저장소 밖에서 실행해도 CLAUDE_PROJECT_DIR 만으로 정상 검출돼야 PASS.
  rm -f "$SCANWS/.git/dz-linkcheck-baseline"
  OUT="$(cd /tmp && CLAUDE_PROJECT_DIR="$SCANWS" bash "$HERE/link-integrity-scan.sh" 2>&1 || true)"
  check "link-integrity-scan(cwd 함정 회귀)" "기준선" "$OUT"

  # 비-forge 프로젝트(검사기 없음) → 무음
  OUT2="$(CLAUDE_PROJECT_DIR="$TMP" bash "$HERE/link-integrity-scan.sh" 2>&1 || true)"
  [ -z "$OUT2" ] && { echo "  PASS  link-integrity-scan(비-forge 무음)"; PASS=$((PASS+1)); } \
                 || { echo "  FAIL  link-integrity-scan(비-forge인데 출력)"; FAIL=$((FAIL+1)); }
else
  echo "  SKIP  link-integrity-scan — 공식 검사기(규칙/프로세스/scripts/linkcheck.py)를 찾지 못함"
  echo "        워크스페이스 위치를 DZ_FORGE_DIR 로 지정하고 다시 실행하세요."
fi

echo ""
echo "[6/19] dz-gitlab-sync 대량 되돌림 가드 — 자산화를 지우는 커밋을 막는가 (v1.27.0)"
# 배경(실사고 2026-08-27): 중간에 죽은 `git pull` 이 작업트리만 원격판으로 덮어, 내 자산화를
#   지우는 커밋이 대기 상태로 놓였다. 20시간 동안 어느 화면에도 뜨지 않았다.
GT="$TMP/guard"; mkdir -p "$GT"
(
  set -e
  export GIT_AUTHOR_NAME='[UC]시험' GIT_AUTHOR_EMAIL=t@t
  export GIT_COMMITTER_NAME='[UC]시험' GIT_COMMITTER_EMAIL=t@t
  cd "$GT"
  git init -q --bare douzone-forge.git
  git clone -q douzone-forge.git work 2>/dev/null
  cd work
  git config user.name '[UC]시험'; git config user.email t@t
  awk 'BEGIN{for(i=0;i<400;i++) print "line " i}' > timeline.md
  awk 'BEGIN{for(i=0;i<62;i++) print "report"}' > report.md
  git add -A; git commit -qm base; git branch -M main; git push -q origin main
  git branch --set-upstream-to=origin/main main -q 2>/dev/null || true
) >/dev/null 2>&1

# ⓐ 정상 누적(추가만) — 가드가 막으면 안 된다
awk 'BEGIN{for(i=0;i<40;i++) print "새 자산화"}' >> "$GT/work/timeline.md"
OUT="$(CLAUDE_PROJECT_DIR="$GT/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
if printf '%s' "$OUT" | grep -q "대량 되돌림"; then
  echo "  FAIL  대량되돌림가드(정상 작업 오차단)"; FAIL=$((FAIL+1))
else
  echo "  PASS  대량되돌림가드(정상 작업 통과)"; PASS=$((PASS+1))
fi

# ⓑ 되돌림 + 파일 삭제 — 반드시 막아야 한다
#    ⚠️ 이 값(되돌림 30줄 + 62줄 리포트 삭제 = 삭제 92줄)은 v1.27.0 이 문턱 100 에 8줄 모자라
#       그냥 통과시킨 실측 사례다(2026-08-28). 문턱을 다시 올리면 여기서 FAIL 로 잡힌다.
awk 'BEGIN{for(i=0;i<400;i++) print "line " i}' > "$GT/work/timeline.md"
rm -f "$GT/work/report.md"
OUT="$(CLAUDE_PROJECT_DIR="$GT/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
check "대량되돌림가드(발동·92줄 경계)" "대량 되돌림 감지" "$OUT"
# 변경이 로컬에 보존됐는가(커밋되지 않았는가)
if [ -n "$(cd "$GT/work" && git status --porcelain)" ]; then
  echo "  PASS  대량되돌림가드(변경 로컬 보존)"; PASS=$((PASS+1))
else
  echo "  FAIL  대량되돌림가드(커밋돼 버림)"; FAIL=$((FAIL+1))
fi

# ⓒ 죽은 pull 지문 — 줄 수와 무관하게 「HEAD 앞섬 + 작업트리가 원격판 복사」를 잡는가
#    ⚠️ 재현 요령: 원격에도 있는 파일을 로컬에서만 키운 뒤, 작업트리만 원격판으로 되돌린다.
#       (checkout-index 는 원격에 없는 파일을 지우지 않으므로 「신규 파일」로는 재현되지 않는다)
(
  set -e
  export GIT_AUTHOR_NAME='[UC]시험' GIT_AUTHOR_EMAIL=t@t
  export GIT_COMMITTER_NAME='[UC]시험' GIT_COMMITTER_EMAIL=t@t
  cd "$GT/work"
  git reset -q --hard origin/main
  for i in 1 2 3; do echo "base $i" > "shared$i.md"; done
  git add -A && git commit -qm "shared base" && git push -q origin main
  for i in 1 2 3; do
    echo "내 자산화 $i" >> "shared$i.md"
    git add -A && git commit -qm "local $i"
  done
  git read-tree origin/main && git checkout-index -a -f && git read-tree HEAD
) >/dev/null 2>&1
OUT="$(CLAUDE_PROJECT_DIR="$GT/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
check "대량되돌림가드(죽은 pull 지문)" "죽은 git pull" "$OUT"
(cd "$GT/work" && git reset -q --hard HEAD) >/dev/null 2>&1

# ⓓ 우회 스위치가 실제로 통과시키는가
awk 'BEGIN{for(i=0;i<400;i++) print "line " i}' > "$GT/work/timeline.md"
rm -f "$GT/work/report.md" 2>/dev/null || true
OUT="$(CLAUDE_PROJECT_DIR="$GT/work" DZ_SYNC_ALLOW_MASS_REVERT=1 bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
if [ -z "$(cd "$GT/work" && git status --porcelain)" ]; then
  echo "  PASS  대량되돌림가드(우회 스위치 동작)"; PASS=$((PASS+1))
else
  echo "  FAIL  대량되돌림가드(우회해도 안 됨)"; FAIL=$((FAIL+1))
fi

echo "[7/19] dz-gitlab-sync 연속 실패 환기 — 3회째에 방치를 알리는가 (v1.28.0)"
# 배경(실사고 2026-09-07): 같은 파일 끝을 무인 모니터 루틴과 대화형 세션이 각각 이어 붙여
#   10:24~16:22 약 6시간, 18회 연속 같은 지점에서 멈췄다. 충돌 자체보다 「아무도 몰랐다」가 피해였다.
ST="$TMP/streak"; mkdir -p "$ST"
(
  set -e
  export GIT_AUTHOR_NAME='[UC]시험' GIT_AUTHOR_EMAIL=t@t
  export GIT_COMMITTER_NAME='[UC]시험' GIT_COMMITTER_EMAIL=t@t
  cd "$ST"
  git init -q --bare douzone-forge.git
  git clone -q douzone-forge.git work 2>/dev/null
  cd work
  git config user.name '[UC]시험'; git config user.email t@t
  echo "base" > journal.md
  git add -A; git commit -qm base; git branch -M main; git push -q origin main
  git branch --set-upstream-to=origin/main main -q 2>/dev/null || true
  # 다른 기기(무인 루틴 역할)가 같은 파일 끝을 고쳐 먼저 올린 상황
  cd "$ST"; git clone -q douzone-forge.git other 2>/dev/null
  cd other; git config user.name '[UC]타인'; git config user.email o@o
  echo "원격이 붙인 줄" >> journal.md
  git add -A; git commit -qm remote; git push -q origin HEAD:main
) >/dev/null 2>&1
SF="$ST/work/.git/dz-sync-fail-streak"

# 로컬도 같은 자리를 고친다 → 이후 매 실행이 같은 지점에서 충돌한다 (오늘 사고의 모양)
echo "내가 붙인 줄" >> "$ST/work/journal.md"
O1="$(CLAUDE_PROJECT_DIR="$ST/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
O2="$(CLAUDE_PROJECT_DIR="$ST/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
O3="$(CLAUDE_PROJECT_DIR="$ST/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"

# ⓐ 전제 — 충돌이 실제로 났는가 (안 났으면 이 시험 전체가 무의미하다)
check "연속실패환기(전제: 충돌 발생)" "충돌 감지" "$O1"
# ⓑ 문턱 전에는 조용해야 한다 — 매번 알리면 아무도 안 본다
if printf '%s' "$O1$O2" | grep -q "회 연속 실패"; then
  echo "  FAIL  연속실패환기(문턱 전에 발동)"; FAIL=$((FAIL+1))
else
  echo "  PASS  연속실패환기(1·2회째 조용)"; PASS=$((PASS+1))
fi
# ⓒ 3회째에 발동 (기본 문턱이 3인지까지 단언 — 지시받은 값이다)
check "연속실패환기(3회째 발동)" "3회 연속 실패" "$O3"

# ⓓ 발신 수단이 있으면 실제로 부르는가 — 플러그인에 웹훅을 담지 않는 설계의 핵심
cat > "$ST/alert.sh" <<'EOS'
#!/usr/bin/env bash
printf '%s' "$1" > "$(dirname "$0")/alert-received.txt"
EOS
chmod +x "$ST/alert.sh"
rm -f "$SF" "$ST/alert-received.txt"
CLAUDE_PROJECT_DIR="$ST/work" DZ_SYNC_FAIL_STREAK_N=1 DZ_SYNC_ALERT_CMD="$ST/alert.sh"   bash "$HERE/dz-gitlab-sync.sh" sync >/dev/null 2>&1 || true
if [ -s "$ST/alert-received.txt" ] && grep -q "forge 동기화" "$ST/alert-received.txt"; then
  echo "  PASS  연속실패환기(발신 명령 호출)"; PASS=$((PASS+1))
else
  echo "  FAIL  연속실패환기(발신 명령 미호출)"; FAIL=$((FAIL+1))
fi

# ⓔ 끄기 스위치 — 화면 고지도 발신도 없어야 한다
rm -f "$SF" "$ST/alert-received.txt"
O5="$(CLAUDE_PROJECT_DIR="$ST/work" DZ_SYNC_ALERT=0 DZ_SYNC_FAIL_STREAK_N=1       DZ_SYNC_ALERT_CMD="$ST/alert.sh" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
if printf '%s' "$O5" | grep -q "회 연속 실패" || [ -s "$ST/alert-received.txt" ]; then
  echo "  FAIL  연속실패환기(끄기 스위치 무효)"; FAIL=$((FAIL+1))
else
  echo "  PASS  연속실패환기(끄기 스위치 동작)"; PASS=$((PASS+1))
fi

# ⓕ 동기화가 끝까지 성공하면 카운트가 지워지는가 — 다음 사고를 1회부터 세야 한다
(
  set -e
  export GIT_AUTHOR_NAME='[UC]시험' GIT_AUTHOR_EMAIL=t@t
  export GIT_COMMITTER_NAME='[UC]시험' GIT_COMMITTER_EMAIL=t@t
  cd "$ST/work"
  git rebase --abort >/dev/null 2>&1 || true
  git fetch -q origin main && git reset -q --hard origin/main
) >/dev/null 2>&1
printf '5|0|시험\n' > "$SF"
echo "이어 붙이는 줄" >> "$ST/work/journal.md"
CLAUDE_PROJECT_DIR="$ST/work" bash "$HERE/dz-gitlab-sync.sh" sync >/dev/null 2>&1 || true
if [ -f "$SF" ]; then
  echo "  FAIL  연속실패환기(성공했는데 카운트 잔존)"; FAIL=$((FAIL+1))
else
  echo "  PASS  연속실패환기(성공 시 카운트 초기화)"; PASS=$((PASS+1))
fi

echo ""
echo "[8/19] dz-gitlab-sync 계측 누수 자가 감지 — 훅 대행·놓친 커밋·고착 안내 (v1.28.1)"
# 배경(2026-09-08): forge 는 core.hooksPath 로 훅 경로를 독점하므로 Litmus(사내 AI 계측) 전역 훅이
#   통째로 무시되고, forge 가 대신 불러 준다. 그 대행이 4종 중 3종뿐이었고(post-merge 누락)
#   **대조하는 장치가 없어 3개월 넘게 조용히 새어 나갔다.** 이 절이 그 대조를 회귀로 고정한다.
#   진단: 참고자료/리포트/2026-09-08-리트머스-산도미집계-훅대행-부분이식-원인진단.md
LK="$TMP/litmus"; mkdir -p "$LK/hooks"
for h in pre-commit post-commit post-merge post-rewrite; do
  printf '#!/bin/sh\n# Auto-generated by Litmus\n' > "$LK/hooks/$h"; chmod +x "$LK/hooks/$h"
done
# 시험용 forge 사본 만들기 ($1=이름, 대행 4종 완비 상태로)
mk_lrepo() {
  local d="$LK/$1"; rm -rf "$d"; mkdir -p "$d/.githooks"
  ( set -e; cd "$d"
    git init -q; git config user.name '[UC]시험'; git config user.email t@t
    git remote add origin "http://x/AI-Tools/douzone-forge.git"
    for h in pre-commit post-commit post-merge post-rewrite; do
      printf '#!/bin/sh\n# litmus-hook 대행\nexit 0\n' > ".githooks/$h"; chmod +x ".githooks/$h"
    done
    echo x > f.txt; git add -A; git commit -qm base
    git config core.hooksPath .githooks ) >/dev/null 2>&1
}
lrun() { local d="$1"; shift; env CLAUDE_PROJECT_DIR="$LK/$d" DZ_SYNC_LITMUS_HOOKS="$LK/hooks" \
         DZ_SYNC_LITMUS_STATE="${LSTATE:-/nonexistent}" "$@" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true; }

# ⓐ 대행 4종이 완비면 조용해야 한다 (오탐 방지 — 이게 깨지면 매 턴 헛경고가 쏟아진다)
mk_lrepo full; O="$(lrun full)"
if printf '%s' "$O" | grep -q "계측 훅 대행이 빠졌습니다"; then
  echo "  FAIL  계측대행(완비인데 헛경고)"; FAIL=$((FAIL+1))
else echo "  PASS  계측대행(완비 시 무음)"; PASS=$((PASS+1)); fi

# ⓑ post-merge 를 치우면 그 훅을 지목해 경고해야 한다 (실제로 3개월 빠져 있던 그 훅)
mk_lrepo gone; rm -f "$LK/gone/.githooks/post-merge"; O="$(lrun gone)"
check "계측대행(누락 감지)" "계측 훅 대행이 빠졌습니다" "$O"
check "계측대행(누락 훅 지목)" "post-merge(없음)" "$O"

# ⓒ 파일은 있는데 Litmus 를 부르지 않는 껍데기도 잡아야 한다
mk_lrepo shell; printf '#!/bin/sh\nexit 0\n' > "$LK/shell/.githooks/post-merge"; O="$(lrun shell)"
check "계측대행(껍데기 감지)" "post-merge(대행안함)" "$O"

# ⓓ Litmus 미설치 PC 에서는 조용해야 한다
mk_lrepo nolit
O="$(env CLAUDE_PROJECT_DIR="$LK/nolit" DZ_SYNC_LITMUS_HOOKS="$LK/absent" DZ_SYNC_LITMUS_STATE=/nonexistent \
      bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true)"
if printf '%s' "$O" | grep -q "계측 훅 대행"; then
  echo "  FAIL  계측대행(미설치인데 경고)"; FAIL=$((FAIL+1))
else echo "  PASS  계측대행(Litmus 미설치 무음)"; PASS=$((PASS+1)); fi

# ⓔ 훅 경로를 독점하지 않으면 대행 의무가 없다 → 조용
mk_lrepo nopath; rm -f "$LK/nopath/.githooks/post-merge"
( cd "$LK/nopath" && git config --unset core.hooksPath ) 2>/dev/null
O="$(lrun nopath)"
if printf '%s' "$O" | grep -q "계측 훅 대행"; then
  echo "  FAIL  계측대행(미독점인데 경고)"; FAIL=$((FAIL+1))
else echo "  PASS  계측대행(훅 경로 미독점 무음)"; PASS=$((PASS+1)); fi

# ⓕ 같은 경고를 매 턴 쏟지 않는다 (하루 한 번)
mk_lrepo thr; rm -f "$LK/thr/.githooks/post-merge"
O1="$(lrun thr)"; O2="$(lrun thr)"
check "계측대행(1회째 경고)" "계측 훅 대행이 빠졌습니다" "$O1"
if printf '%s' "$O2" | grep -q "계측 훅 대행이 빠졌습니다"; then
  echo "  FAIL  계측대행(스로틀 무효 — 매 턴 반복)"; FAIL=$((FAIL+1))
else echo "  PASS  계측대행(2회째 스로틀)"; PASS=$((PASS+1)); fi

# ⓖ 놓친 커밋 감시 — 임계 초과 시 알리고, 임계 미만/형식 파손은 조용·무해해야 한다
mk_lrepo gap
python3 - "$LK/gap" "$LK/state-hi.json" <<'PY' 2>/dev/null
import json,sys
json.dump({"commitGapPending":[{"repoPath":sys.argv[1],"sha":"x"} for _ in range(25)]
           +[{"repoPath":"/다른곳","sha":"y"}]}, open(sys.argv[2],"w"))
PY
O="$(LSTATE="$LK/state-hi.json" lrun gap)"
check "놓친커밋(임계 초과 경고)" "못 받은 커밋이 25건" "$O"
python3 - "$LK/gap2" "$LK/state-lo.json" <<'PY' 2>/dev/null
import json,sys
json.dump({"commitGapPending":[{"repoPath":sys.argv[1],"sha":"x"} for _ in range(3)]}, open(sys.argv[2],"w"))
PY
mk_lrepo gap2; O="$(LSTATE="$LK/state-lo.json" lrun gap2)"
if printf '%s' "$O" | grep -q "못 받은 커밋"; then
  echo "  FAIL  놓친커밋(임계 미만인데 경고)"; FAIL=$((FAIL+1))
else echo "  PASS  놓친커밋(임계 미만 무음)"; PASS=$((PASS+1)); fi
# ⛔ 타사 도구의 내부 파일에 기대는 점검이다 — 형식이 바뀌어도 동기화를 깨면 안 된다
mk_lrepo gap3; printf 'not json {{{\n' > "$LK/state-bad.json"
O="$(LSTATE="$LK/state-bad.json" lrun gap3)"
if printf '%s' "$O" | grep -qE "못 받은 커밋|Traceback|SyntaxError"; then
  echo "  FAIL  놓친커밋(형식 파손이 새어 나옴)"; FAIL=$((FAIL+1))
else echo "  PASS  놓친커밋(형식 파손도 무음·무해)"; PASS=$((PASS+1)); fi

# ⓗ 고착 안내에 「매달린 것」 숫자가 들어가는가
#    (문구가 경고로 안 읽혀 17시간 30분·22일·15시간 30분 방치된 사례 셋의 직접 원인)
mk_lrepo stall
echo dirty1 > "$LK/stall/n1.md"; echo dirty2 > "$LK/stall/n2.md"
( cd "$LK/stall" && git checkout -q --detach HEAD ) 2>/dev/null
O="$(lrun stall)"
check "고착안내(분리HEAD 감지)" "분리된 HEAD" "$O"
check "고착안내(매달린 건수 표기)" "매달린 것: 미커밋 2건" "$O"

# ⓘ 고착 상태에서도 죽은 잠금은 치운다 (게이트가 먼저 exit 해 청소에 도달 못 하던 구조)
#    실측 근거: 유지수 대리 PC 의 packed-refs.lock 이 8일간 남아 매 git 작업에 오류를 뿜었다.
mk_lrepo lock; ( cd "$LK/lock" && git checkout -q --detach HEAD ) 2>/dev/null
: > "$LK/lock/.git/packed-refs.lock"
touch -t "$(date -v-1H +%Y%m%d%H%M 2>/dev/null || date -d '1 hour ago' +%Y%m%d%H%M)" "$LK/lock/.git/packed-refs.lock"
lrun lock >/dev/null
if [ "$(find "$LK/lock/.git" -name '*.lock' | wc -l | tr -d ' ')" = "0" ]; then
  echo "  PASS  고착중잠금청소(묵은 잠금 제거)"; PASS=$((PASS+1))
else echo "  FAIL  고착중잠금청소(잠금이 남음 — 게이트가 청소보다 먼저 종료)"; FAIL=$((FAIL+1)); fi
# 막 생긴 잠금은 보호해야 한다 (돌고 있는 작업의 잠금을 뺏으면 안 된다)
mk_lrepo lock2; ( cd "$LK/lock2" && git checkout -q --detach HEAD ) 2>/dev/null
: > "$LK/lock2/.git/packed-refs.lock"; lrun lock2 >/dev/null
if [ "$(find "$LK/lock2/.git" -name '*.lock' | wc -l | tr -d ' ')" = "1" ]; then
  echo "  PASS  고착중잠금청소(막 생긴 잠금 보호)"; PASS=$((PASS+1))
else echo "  FAIL  고착중잠금청소(신선한 잠금을 지움)"; FAIL=$((FAIL+1)); fi

echo ""
echo "[9/19] dz-gitlab-sync A등급 고착 자동 복구 — 껍데기만 치우고 위험한 것은 손대지 않는가 (v1.29.0)"
# 배경(2026-09-08 차민수 수석 지적): 「알리기만」이 실패했다 — 22일·17시간 30분·15시간 30분 방치.
#   증상 인원이 기획·설계 직군이라 복구 절차(--quit → switch)를 밟기 어렵다.
# ⛔ 그러나 2026-08-27 사고에서 잔해는 **고장이면서 동시에 안전장치**였다. 그래서 껍데기만 치운다.
#   이 절의 합격선은 ⓕ — 08-28 사고를 재현했을 때 자산화를 지우는 커밋이 만들어지지 않아야 한다.
AH="$TMP/autoheal"; mkdir -p "$AH"
# ⛔ 원격 이름이 반드시 douzone-forge 여야 한다 — 훅의 origin 가드가 그 이름만 통과시킨다.
#    시험 임시 폴더 경로에는 그 문자열이 없으므로 **저장소 이름**으로 맞춘다.
#    (이걸 놓치면 훅이 첫 줄에서 빠져나가 모든 단언이 「공허하게 통과」한다 — 2026-09-08 실측)
ah_mk() {   # $1=시나리오 이름 → $AH/$1/{douzone-forge.git, work}
  ( set -e; rm -rf "$AH/$1"; mkdir -p "$AH/$1"; cd "$AH/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$AH/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    echo a > f.txt; git add -A; git commit -qm base; git branch -M main; git push -q -u origin main
  ) >/dev/null 2>&1
}
ah_shell() { # $1=시나리오 — 껍데기 잔해(명령 목록 없음 · 진행분 0 · 깨끗)를 만든다
  ( set -e; cd "$AH/$1/work"; echo b >> f.txt; git commit -qam local
    GIT_SEQUENCE_EDITOR="sed -i '' 's/^pick/edit/'" git rebase -i HEAD~1
    rm -f .git/rebase-merge/git-rebase-todo ) >/dev/null 2>&1
}
ah_run() { local d="$1"; shift; env CLAUDE_PROJECT_DIR="$AH/$d/work" "$@" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true; }

# ⓐ 껍데기는 자동으로 치우고, 커밋 위치는 그대로여야 한다
ah_mk a1; ah_shell a1; AH_H="$(git -C "$AH/a1/work" rev-parse HEAD)"
O="$(ah_run a1)"
check "자동복구(껍데기 감지)" "껍데기 잔해" "$O"
check "자동복구(되돌리기 안내)" "되돌리려면" "$O"
if [ "$(git -C "$AH/a1/work" rev-parse HEAD)" = "$AH_H" ] && [ "$(git -C "$AH/a1/work" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] && [ ! -d "$AH/a1/work/.git/rebase-merge" ]; then
  echo "  PASS  자동복구(HEAD 불변·브랜치 복귀·잔해 제거)"; PASS=$((PASS+1))
else echo "  FAIL  자동복구(복구 후 상태가 다름)"; FAIL=$((FAIL+1)); fi
if [ -n "$(git -C "$AH/a1/work" branch --list 'backup/autoheal-*')" ]; then
  echo "  PASS  자동복구(안전망 갈래 생성)"; PASS=$((PASS+1))
else echo "  FAIL  자동복구(안전망 갈래 없음)"; FAIL=$((FAIL+1)); fi

# ⓑ 명령 목록이 남아 있으면 껍데기가 아니다 — 2026-08-28 위험 사례의 모양
ah_mk a2
( cd "$AH/a2/work"; echo b >> f.txt; git commit -qam local
  GIT_SEQUENCE_EDITOR="sed -i '' 's/^pick/edit/'" git rebase -i HEAD~1 ) >/dev/null 2>&1
O="$(ah_run a2)"
if printf '%s' "$O" | grep -q "껍데기 잔해"; then
  echo "  FAIL  자동복구(todo 남았는데 건드림 — 위험)"; FAIL=$((FAIL+1))
else echo "  PASS  자동복구(todo 남으면 손대지 않음)"; PASS=$((PASS+1)); fi

# ⓒ 작업트리가 더러우면 손대지 않는다 (죽은 pull 모양 이중 배제)
ah_mk a3; ah_shell a3; echo dirty > "$AH/a3/work/새파일.md"
O="$(ah_run a3)"
if printf '%s' "$O" | grep -q "껍데기 잔해"; then
  echo "  FAIL  자동복구(작업트리 더러운데 건드림)"; FAIL=$((FAIL+1))
else echo "  PASS  자동복구(작업트리 더러우면 손대지 않음)"; PASS=$((PASS+1)); fi

# ⓓ 브랜치 끝이 HEAD 와 다르면 손대지 않는다 (switch 가 커밋을 옮기게 되는 상황)
ah_mk a4; ah_shell a4
( cd "$AH/a4/work" && git update-ref refs/heads/main "$(git rev-parse HEAD~1)" ) >/dev/null 2>&1
O="$(ah_run a4)"
if printf '%s' "$O" | grep -q "껍데기 잔해"; then
  echo "  FAIL  자동복구(브랜치 끝이 다른데 건드림)"; FAIL=$((FAIL+1))
else echo "  PASS  자동복구(브랜치 끝 다르면 손대지 않음)"; PASS=$((PASS+1)); fi

# ⓔ 끄기 스위치
ah_mk a5; ah_shell a5
O="$(ah_run a5 DZ_SYNC_AUTOHEAL=0)"
if printf '%s' "$O" | grep -q "껍데기 잔해"; then
  echo "  FAIL  자동복구(끄기 스위치 무효)"; FAIL=$((FAIL+1))
else echo "  PASS  자동복구(끄기 스위치 동작)"; PASS=$((PASS+1)); fi

# ⓕ ⛔ 합격선 — 2026-08-27 죽은 pull 재현: 자산화를 지우는 커밋이 만들어지면 안 된다
ah_mk a6
( set -e; cd "$AH/a6"; rm -rf t6; git clone -q "$AH/a6/douzone-forge.git" t6; cd t6
  git config user.name o; git config user.email o@o
  for i in 1 2 3 4; do echo "원격판$i" > "원격$i.md"; done
  git add -A; git commit -qm remote; git push -q origin main ) >/dev/null 2>&1
( set -e; cd "$AH/a6/work"; echo "내 자산화" > 자산화.md; git add -A; git commit -qm "내 자산화"
  git fetch -q origin; git archive origin/main | tar -x; rm -f 자산화.md
  mkdir -p .git/rebase-merge; echo "refs/heads/main" > .git/rebase-merge/head-name
  git rev-parse HEAD > .git/rebase-merge/orig-head
  echo "pick abc1234" > .git/rebase-merge/git-rebase-todo ) >/dev/null 2>&1
# ⛔ 전제 검증 — 죽은 pull 모양이 실제로 조성됐는가. 안 됐으면 아래 단언이 전부 무의미하다.
#    (2026-09-08: 이 전제가 없어 「준비 실패」가 「안전장치 사라짐」으로 잘못 보고됐다)
if [ -d "$AH/a6/work/.git/rebase-merge" ] && [ -f "$AH/a6/work/.git/rebase-merge/git-rebase-todo" ]; then
  echo "  PASS  자동복구(합격선 전제: 죽은 pull 모양 조성)"; PASS=$((PASS+1))
else
  echo "  FAIL  자동복구(합격선 전제 조성 실패 — 시험이 무의미하므로 아래를 믿지 말 것)"; FAIL=$((FAIL+1))
fi
AH_TOP="$(git -C "$AH/a6/work" log --oneline | head -1)"
O="$(ah_run a6)"
if printf '%s' "$O" | grep -q "껍데기 잔해"; then
  echo "  FAIL  자동복구(합격선: 죽은 pull 을 건드림)"; FAIL=$((FAIL+1))
elif [ "$(git -C "$AH/a6/work" log --oneline | head -1)" != "$AH_TOP" ]; then
  echo "  FAIL  자동복구(합격선: 자산화를 지우는 커밋이 생김)"; FAIL=$((FAIL+1))
elif [ ! -d "$AH/a6/work/.git/rebase-merge" ]; then
  echo "  FAIL  자동복구(합격선: 안전장치인 잔해가 사라짐)"; FAIL=$((FAIL+1))
else
  echo "  PASS  자동복구(합격선: 죽은 pull 재현에서 아무것도 건드리지 않음)"; PASS=$((PASS+1))
fi

echo ""
echo "[10/19] dz-gitlab-sync 고착 안내 — 「원격에 아직 없는 내 커밋」을 제대로 세는가 (v1.29.1)"
# 배경(실사고 2026-09-11 맥미니B): 리베이스가 멈추면 HEAD 는 원격 커밋(onto) 위에 앉고 내 커밋은
#   orig-head 쪽에만 있다. 종전에는 origin..HEAD 로 세서 **늘 0** 이 나왔다 — 원격에 없는 97줄이
#   43시간 매달려 있는데 훅은 「미푸시 0건」이라 알렸다. 이 절이 그 사각을 회귀로 막는다.
SD="$TMP/stalldetail"; mkdir -p "$SD"
sd_mk() {   # $1=시나리오 → 원격이 한 칸 앞선 클론
  ( set -e; rm -rf "$SD/$1"; mkdir -p "$SD/$1"; cd "$SD/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$SD/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    echo a > f.txt; git add -A; git commit -qm base; git branch -M main; git push -q -u origin main
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    echo r > r.txt; git add -A; git commit -qm remote; git push -q origin main ) >/dev/null 2>&1
}
sd_run() { env CLAUDE_PROJECT_DIR="$SD/$1/work" DZ_SYNC_AUTOHEAL=0 bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 | grep '매달린 것' || true; }

# ⓐ 현장 모양 — 리베이스가 첫 명령 앞에서 멈춤: HEAD == onto, 내 커밋 2건은 orig-head 에만
sd_mk a
( cd "$SD/a/work"; echo 1 >> f.txt; git commit -qam l1; echo 2 >> f.txt; git commit -qam l2; git fetch -q
  GIT_SEQUENCE_EDITOR="sed -i '' '1i\\
break
'" git rebase -i origin/main ) >/dev/null 2>&1
if [ "$(git -C "$SD/a/work" rev-parse HEAD 2>/dev/null)" = "$(cat "$SD/a/work/.git/rebase-merge/onto" 2>/dev/null)" ]; then
  echo "  PASS  원격미반영(전제: HEAD==onto 로 멈춤)"; PASS=$((PASS+1))
else echo "  FAIL  원격미반영(전제 조성 실패 — 아래를 믿지 말 것)"; FAIL=$((FAIL+1)); fi
O="$(sd_run a)"
check "원격미반영(현장 모양 2건)" "원격에 아직 없는 내 커밋 2건" "$O"

# ⓑ 대조군 — 리베이스 없는 분리된 HEAD, 내 커밋이 HEAD 에만 1건 (종전에도 맞던 경우 · 무회귀)
sd_mk b
( cd "$SD/b/work"; git fetch -q; git checkout -q --detach origin/main; echo x > x.txt; git add -A; git commit -qm dh1 ) >/dev/null 2>&1
O="$(sd_run b)"
check "원격미반영(분리HEAD·HEAD 쪽 1건)" "원격에 아직 없는 내 커밋 1건" "$O"

# ⓒ 리베이스 없는 분리된 HEAD, 내 커밋 2건은 브랜치 끝에만 (HEAD 는 원격 위) — 같은 계열 사각
sd_mk c
( cd "$SD/c/work"; echo 1 >> f.txt; git commit -qam m1; echo 2 >> f.txt; git commit -qam m2; git fetch -q; git checkout -q --detach origin/main ) >/dev/null 2>&1
O="$(sd_run c)"
check "원격미반영(분리HEAD·브랜치 쪽 2건)" "원격에 아직 없는 내 커밋 2건" "$O"

# ⓓ 충돌로 멈춘 리베이스 — 3건 중 1건은 이미 옮겨짐. 이중 계산하면 4 가 나온다
sd_mk d
( cd "$SD/d/work"; echo x > a.txt; git add -A; git commit -qm d1; echo 1 >> f.txt; git commit -qam d2; echo y > b.txt; git add -A; git commit -qm d3
  cd ../other; git pull -q; echo R >> f.txt; git commit -qam rf; git push -q origin main
  cd ../work; git fetch -q; git rebase origin/main ) >/dev/null 2>&1
O="$(sd_run d)"
check "원격미반영(충돌 정지 3건·이중계산 없음)" "원격에 아직 없는 내 커밋 3건" "$O"
if printf '%s' "$O" | grep -q "미푸시"; then
  echo "  FAIL  원격미반영(옛 문구 「미푸시」 잔존)"; FAIL=$((FAIL+1))
else echo "  PASS  원격미반영(옛 문구 「미푸시」 제거)"; PASS=$((PASS+1)); fi

echo ""
echo "[11/19] dz-gitlab-sync 잠금 재시도 충돌 — 첫 받기가 잠금으로 실패하고 재시도가 충돌로 멈추면 백업 처리로 가는가 (v1.33.5)"
# 배경(실사고 2026-11-06 맥북 251): 13:01:45 받기가 내용 충돌로 멈췄는데 로그에는 `pull FAIL [잠금(ref lock)]`
#   만 남고 `CONFLICT → backup` 이 없었다 → rebase --abort 가 불리지 않아 5일간 분리된 HEAD 로 동기화가 멈췄다.
#   종전 코드는 「잠금 청소 후 1회 재시도」가 충돌로 멈춰도 rebase 잔해를 보지 않고 「기타 실패(3)」로 빠졌다.
#   (첫 stderr 원문이 남지 않아 이 경로는 가장 유력한 추정이다 — 그래서 이번 판부터 원문을 로그에 남긴다)
#   경위: 워크스페이스 참고자료/리포트/2026-11-11-forge-잠금재시도-충돌rebase-방치-5일-동기화중단-복구.md
# 재현: PATH 맨 앞의 git 대리 실행기가 **첫 pull 직전에만** 오래된 ref 잠금을 심고 나머지는 진짜 git 에 넘긴다.
#   → 진짜 git 이 진짜 「cannot lock ref」로 실패 → 훅이 잠금을 청소하고 재시도 → 재시도는 진짜 내용 충돌로 멈춘다.
# ⚠️ 이 기기에서 다른 git pull·fetch 가 도는 순간에 돌리면 훅이 잠금 청소를 건너뛰어(정상 동작 보호) ⓐ 가 FAIL 한다.
LR="$TMP/lockretry"; mkdir -p "$LR/shim"
LR_REAL_GIT="$(command -v git)"
cat > "$LR/shim/git" <<EOS
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = pull ] && [ -n "\${LR_PLANT:-}" ] && [ ! -e "\$LR_PLANT" ]; then
    : > "\$LR_PLANT"
    gd="\$("$LR_REAL_GIT" rev-parse --git-dir)"
    mkdir -p "\$gd/refs/remotes/origin"
    : > "\$gd/refs/remotes/origin/main.lock"
    touch -t 202001010000 "\$gd/refs/remotes/origin/main.lock"
    break
  fi
done
exec "$LR_REAL_GIT" "\$@"
EOS
chmod +x "$LR/shim/git"
lr_mk() {   # $1=시나리오 $2=same(같은 줄 충돌)|other(다른 파일 — 충돌 없음)
  ( set -e; rm -rf "$LR/$1"; mkdir -p "$LR/$1"; cd "$LR/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$LR/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    printf '_개인/\n' > .gitignore; echo base > timeline.md
    git add -A; git commit -qm base; git branch -M main; git push -q -u origin main
    mkdir -p _개인
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    if [ "$2" = same ]; then echo "원격 줄" >> timeline.md; else echo r > r.txt; fi
    git add -A; git commit -qm remote; git push -q origin main
    cd ../work; echo "내 줄" >> timeline.md; git commit -qam local ) >/dev/null 2>&1
}
lr_run() { env PATH="$LR/shim:$PATH" LR_PLANT="$LR/$1/planted" CLAUDE_PROJECT_DIR="$LR/$1/work" \
           bash "$HERE/dz-gitlab-sync.sh" pull 2>&1 || true; }

# ⓐ 현장 모양 — 첫 받기 잠금 실패 → 청소 후 재시도가 충돌로 멈춤
lr_mk a same
O="$(lr_run a)"
LRLOG="$(cat "$LR/a/work/_개인/sync-log.md" 2>/dev/null || true)"
check "잠금재시도충돌(전제: 첫 받기 잠금 실패 → 재시도 갈래 진입)" "잠금으로 보입니다" "$O"
check "잠금재시도충돌(충돌 처리로 감)" "충돌 감지" "$O"
if [ -d "$LR/a/work/.git/rebase-merge" ] || [ -d "$LR/a/work/.git/rebase-apply" ]; then
  echo "  FAIL  잠금재시도충돌(rebase 잔해 방치 — 분리된 HEAD 고착)"; FAIL=$((FAIL+1))
else echo "  PASS  잠금재시도충돌(rebase 잔해 정리)"; PASS=$((PASS+1)); fi
if [ "$(git -C "$LR/a/work" symbolic-ref --short HEAD 2>/dev/null)" = main ] \
   && [ "$(git -C "$LR/a/work" log -1 --format=%s 2>/dev/null)" = local ]; then
  echo "  PASS  잠금재시도충돌(main 복귀·내 커밋 보존)"; PASS=$((PASS+1))
else echo "  FAIL  잠금재시도충돌(main 복귀 안 됨 또는 내 커밋 유실)"; FAIL=$((FAIL+1)); fi
if [ -n "$(git -C "$LR/a/work" branch --list 'backup/sync-*' 2>/dev/null)" ]; then
  echo "  PASS  잠금재시도충돌(백업 브랜치 생성)"; PASS=$((PASS+1))
else echo "  FAIL  잠금재시도충돌(백업 브랜치 없음)"; FAIL=$((FAIL+1)); fi
check "잠금재시도충돌(로그 CONFLICT → backup)" "CONFLICT → backup" "$LRLOG"
check "잠금재시도충돌(로그에 첫 받기 stderr 원문)" "cannot lock ref" "$LRLOG"
check "잠금재시도충돌(로그에 재시도 stderr 원문)" "could not apply" "$LRLOG"
if printf '%s' "$LRLOG" | grep -q "pull FAIL \[잠금"; then
  echo "  FAIL  잠금재시도충돌(옛 기록 「pull FAIL [잠금]」 잔존 — 충돌을 잠금 실패로 기록)"; FAIL=$((FAIL+1))
else echo "  PASS  잠금재시도충돌(충돌을 잠금 실패로 기록하지 않음)"; PASS=$((PASS+1)); fi

# ⓑ 대조군 — 첫 받기 잠금 실패 → 청소 후 재시도 성공(충돌 없음). 종전 동작이 그대로여야 한다
lr_mk b other
O="$(lr_run b)"
check "잠금재시도충돌(대조군: 재시도 성공 유지)" "잠금 청소 후 재시도 성공" "$O"
if printf '%s' "$O" | grep -q "충돌 감지" || [ -n "$(git -C "$LR/b/work" branch --list 'backup/sync-*' 2>/dev/null)" ]; then
  echo "  FAIL  잠금재시도충돌(대조군: 충돌이 아닌데 백업 처리)"; FAIL=$((FAIL+1))
else echo "  PASS  잠금재시도충돌(대조군: 백업 처리 없음)"; PASS=$((PASS+1)); fi
if [ "$(git -C "$LR/b/work" symbolic-ref --short HEAD 2>/dev/null)" = main ] \
   && git -C "$LR/b/work" merge-base --is-ancestor origin/main HEAD 2>/dev/null; then
  echo "  PASS  잠금재시도충돌(대조군: 원격 위로 받기 완료)"; PASS=$((PASS+1))
else echo "  FAIL  잠금재시도충돌(대조군: 받기 결과가 원격을 포함하지 않음)"; FAIL=$((FAIL+1)); fi

echo ""
echo "[12/19] feedback-review-moment — 채팅으로 여러 선택을 물을 때만 되돌려 보내고, 그 밖에는 조용히 통과하는가 (2026-10-01 신설)"
# 배경: 질문 페이지 4회차 결정(R4-1 ③ 「그 순간에만 알림」) — 매 입력 안내 대신 응답 종료(Stop) 시점에
#   답변 글을 보고 「고르라는 질문」이 채팅에 늘어놓였을 때만 {"decision":"block"} 로 되돌려 보낸다.
#   글 모양 판정이라 놓침·오탐이 함께 위험하다 — 걸려야 할 것·걸리면 안 될 것·항상 통과해야 할 것을 함께 단언한다.
FRM="$TMP/frm"; mkdir -p "$FRM/ws/규칙/프로세스"
# forge 워크스페이스 흉내 — 안내 파일이 있어야 동작한다(v1.32.0 부터 없는 폴더는 조용히 통과)
printf '[질문 페이지 환기] 시험용 동기화 문구 FRM-7f3a\n' > "$FRM/ws/규칙/프로세스/질문페이지-환기.md"
frm_tr() {  # $1 = 답변 글 → 기록 파일 경로 출력(사용자 입력 → 중간 도구 호출 → 마지막 답변)
  python3 -B - "$FRM/t$RANDOM.jsonl" "$1" <<'PY'
import json, sys
p, reply = sys.argv[1], sys.argv[2]
rows = [
  {"type": "user", "message": {"role": "user", "content": "질문"}},
  {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "확인합니다"}, {"type": "tool_use", "id": "x", "name": "Bash", "input": {}}]}},
  {"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "x", "content": "ok"}]}},
  {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": reply}]}},
]
with open(p, "w", encoding="utf-8") as f:
    for r in rows: f.write(json.dumps(r, ensure_ascii=False) + "\n")
print(p)
PY
}
frm_run() {  # $1 = 기록 경로, $2 = stop_hook_active(true/false), $3 = CLAUDE_PROJECT_DIR
  printf '{"transcript_path":"%s","stop_hook_active":%s}' "$1" "$2" | CLAUDE_PROJECT_DIR="$3" bash "$HERE/feedback-review-moment.sh" 2>&1; echo "exit=$?"
}
frm_expect() {  # $1 이름 · $2 block|pass · $3 답변 글 · [$4 active]
  local tr out; tr="$(frm_tr "$3")"; out="$(frm_run "$tr" "${4:-false}" "$FRM/ws")"
  if [ "$2" = block ]; then
    if printf '%s' "$out" | grep -q '"decision": "block"' && printf '%s' "$out" | grep -q "exit=0"; then echo "  PASS  질문페이지순간($1 → 되돌려 보냄)"; PASS=$((PASS+1))
    else echo "  FAIL  질문페이지순간($1 — 되돌려 보내야 하는데 통과)"; FAIL=$((FAIL+1)); fi
  else
    if [ "$out" = "exit=0" ]; then echo "  PASS  질문페이지순간($1 → 조용히 통과)"; PASS=$((PASS+1))
    else echo "  FAIL  질문페이지순간($1 — 통과해야 하는데 출력: $(printf '%s' "$out" | head -c 80))"; FAIL=$((FAIL+1)); fi
  fi
}
# ⓐ 걸려야 할 것 — 물음표 없는 선택 요청(한국어 요청은 물음표 없이 끝나는 경우가 많다), 표로 된 선택지, 질문 2개
frm_expect "번호 목록 + 고르시면" block $'방안이 셋입니다.\n1. A안 — 빠름\n2. B안 — 안전\n3. C안 — 저렴\n1번을 고르시면 바로 진행합니다.'
frm_expect "표 선택지 + 어느 쪽" block $'| 방식 | 결과 |\n|---|---|\n| ① 빠르게 | 위험 |\n| ② 천천히 | 안전 |\n어느 쪽으로 할지 정해 주세요.'
frm_expect "질문 2개 + 요청어 2번" block '두 가지를 정해 주세요. 배포를 오늘 할까요? 범위도 결정해 주시겠어요?'
# ⓑ 걸리면 안 될 것 — 예·아니오 하나, 요청 없는 보고 목록, 질문 페이지 안내, 코드 블록 안 번호
frm_expect "예·아니오 하나" pass '이대로 배포할까요?'
frm_expect "요청 없는 보고 목록" pass $'완료했습니다.\n1. 틀 제작\n2. 도구 제작\n3. 시험 통과'
frm_expect "질문 페이지 안내" pass $'질문 페이지를 띄웠습니다.\n① A\n② B\n고르신 뒤 「답변 완료」를 눌러 주세요. 어느 쪽이든 괜찮습니다.'
frm_expect "코드 블록 안 선택지" pass $'예시입니다.\n```\n1. 고르시면\n2. 어느 쪽\n```\n끝났습니다.'
# ⓒ 항상 통과 — 같은 응답의 두 번째 검사(무한 되돌림 방지) · 잘못된 입력 · 없는 기록 경로
frm_expect "같은 응답 두 번째(stop_hook_active)" pass $'방안이 둘입니다.\n1. A\n2. B\n1번을 고르시면 됩니다.' true
OUT="$(printf '이건 JSON 아님' | CLAUDE_PROJECT_DIR="$FRM/ws" bash "$HERE/feedback-review-moment.sh" 2>&1; echo "exit=$?")"
[ "$OUT" = "exit=0" ] && { echo "  PASS  질문페이지순간(잘못된 입력 → 통과)"; PASS=$((PASS+1)); } || { echo "  FAIL  질문페이지순간(잘못된 입력에 출력)"; FAIL=$((FAIL+1)); }
OUT="$(printf '{"transcript_path":"/없는/경로.jsonl"}' | CLAUDE_PROJECT_DIR="$FRM/ws" bash "$HERE/feedback-review-moment.sh" 2>&1; echo "exit=$?")"
[ "$OUT" = "exit=0" ] && { echo "  PASS  질문페이지순간(없는 기록 경로 → 통과)"; PASS=$((PASS+1)); } || { echo "  FAIL  질문페이지순간(없는 기록 경로에 출력)"; FAIL=$((FAIL+1)); }
# ⓓ 동기화 문구 — 워크스페이스 규칙/프로세스/질문페이지-환기.md 내용을 이유 끝에 붙인다
OUT="$(frm_run "$(frm_tr $'방안이 둘입니다.\n1. A\n2. B\n1번을 고르시면 됩니다.')" false "$FRM/ws")"
check "질문페이지순간(동기화 문구를 이유에 붙임)" "FRM-7f3a" "$OUT"
# ⓕ forge 밖 폴더 — 안내 파일이 없으면 선택 질문이어도 조용히 통과(다른 프로젝트를 막지 않는다, v1.32.0)
OUT="$(frm_run "$(frm_tr $'방안이 둘입니다.\n1. A\n2. B\n1번을 고르시면 됩니다.')" false "$TMP/frm-없음")"
[ "$OUT" = "exit=0" ] && { echo "  PASS  질문페이지순간(forge 밖 폴더 → 통과)"; PASS=$((PASS+1)); } || { echo "  FAIL  질문페이지순간(forge 밖 폴더에서 되돌려 보냄: $(printf '%s' "$OUT" | head -c 80))"; FAIL=$((FAIL+1)); }
# ⓔ 배선 — hooks.json 의 Stop 에 걸려 있고, 옛 매 입력 배선(feedback-review-remind)은 없어야 한다
if python3 -B - "$HERE/hooks.json" <<'PY' 2>/dev/null
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
stop = [h.get("command", "") for g in d["hooks"].get("Stop", []) for h in g.get("hooks", [])]
ups = [h.get("command", "") for g in d["hooks"].get("UserPromptSubmit", []) for h in g.get("hooks", [])]
ok = any(c.replace('"', "").endswith("/hooks/feedback-review-moment.sh") for c in stop) and not any("feedback-review-remind" in c for c in ups)
sys.exit(0 if ok else 1)
PY
then echo "  PASS  질문페이지순간(Stop 배선 · 옛 매 입력 배선 없음)"; PASS=$((PASS+1))
else echo "  FAIL  질문페이지순간(hooks.json Stop 배선 없음 또는 옛 매 입력 배선 남음)"; FAIL=$((FAIL+1)); fi

# ⛔ 공백 든 플러그인 루트 — 훅 명령은 따옴표로 감싸져 있어야 한다 (2026-10-07 신설)
#    배경(실사고): 데스크톱 앱은 ${CLAUDE_PLUGIN_ROOT} 를 경로 그대로 문장에 끼워 넣는다. 그 경로에 공백이 있으면
#    (예: ~/Library/Application Support/Claude/…) 따옴표 없는 명령은 공백에서 쪼개져 `command not found`(exit 127)가 된다.
#    이정미 책임 PC 에서 07-07 부터 훅 전부가 이렇게 죽어 있었다(09-15 제보). 이 시험이 없어서 두 번 수정 뒤에도 새 훅이 따옴표 없이 추가됐다.
#    진단: 워크스페이스 참고자료/리포트/2026-09-15-플러그인-훅-공백경로-미발화-데스크톱앱-진단.md
#    방법: 훅 파일을 가짜(성공하면 ok 출력)로 바꿔 공백 든 경로에 두고, hooks.json 의 명령 문자열을 실제 훅 실행처럼 쉘에 넣는다.
#    ⛔ 진짜 훅(동기화·차단형)은 실행하지 않는다 — 가짜 스크립트만 돈다.

echo ""
echo "[13/19] dz-gitlab-sync 병합 받기 — 원격에 없는 병합 커밋이 있으면 rebase 대신 병합으로 받는가 (v1.34.0)"
# 배경(실사고 2026-11-27 A1): 손으로 충돌을 풀어 만든 병합 커밋을 못 올린 채 두자, rebase 받기가 병합을 버리고
#   원래 충돌 커밋을 재적용해 매 회차 같은 자리에서 충돌 → 영원히 못 올라감(7시간 정지).
#   `--rebase=merges` 도 같은 충돌이 난다(실험 확인) — 그래서 그 회차만 병합 받기로 바꾼다.
#   경위: 워크스페이스 참고자료/리포트/2026-11-27-A1-forge-로컬병합커밋-rebase받기-영구충돌-분리HEAD-진단.md
MG="$TMP/mergepull"; mkdir -p "$MG"
mg_mk() {   # $1=시나리오 $2=merge(손으로 푼 병합 커밋을 못 올린 상태)|plain(병합 커밋 없음 · 내 변경은 다른 파일 — 충돌 없음)
  ( set -e; rm -rf "$MG/$1"; mkdir -p "$MG/$1"; cd "$MG/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$MG/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    printf '_개인/\n' > .gitignore; echo base > tl.md
    git add -A; git commit -qm base; git branch -M main; git push -q -u origin main
    mkdir -p _개인
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    echo "원격1" >> tl.md; git commit -qam r1; git push -q origin main
    cd ../work
    if [ "$2" = plain ]; then echo "내1" > mine.txt; git add -A; git commit -qm l1
    else echo "내1" >> tl.md; git commit -qam l1; fi
    if [ "$2" = merge ]; then
      git fetch -q; git merge -q origin/main >/dev/null 2>&1 || true
      printf 'base\n내1\n원격1\n' > tl.md; git add tl.md; git commit -qm "merge: 손으로 푼 충돌"
    fi
    cd ../other; echo x > other.txt; git add -A; git commit -qm r2; git push -q origin main ) >/dev/null 2>&1
}
mg_run() { env CLAUDE_PROJECT_DIR="$MG/$1/work" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true; }

# ⓐ 현장 모양 — 병합 커밋이 원격에 없음 + 원격 전진 → 충돌 없이 받고 올린다
mg_mk a merge
O="$(mg_run a)"; MGLOG="$(cat "$MG/a/work/_개인/sync-log.md" 2>/dev/null || true)"
check "병합받기(병합 방식 선택 고지)" "병합으로 받습니다" "$O"
check "병합받기(로그 pull mode=merge)" "pull mode=merge" "$MGLOG"
check "병합받기(올리기 완료)" "GitLab 반영 완료" "$O"
if [ "$(git -C "$MG/a/douzone-forge.git" show main:tl.md 2>/dev/null | tr '\n' '|')" = "base|내1|원격1|" ] \
   && git -C "$MG/a/douzone-forge.git" cat-file -e main:other.txt 2>/dev/null; then
  echo "  PASS  병합받기(손으로 푼 해결 보존 + 원격 변경 포함)"; PASS=$((PASS+1))
else echo "  FAIL  병합받기(원격 결과가 해결본·원격 변경을 모두 담지 않음)"; FAIL=$((FAIL+1)); fi
if [ -z "$(git -C "$MG/a/work" branch --list 'backup/sync-*')" ] && ! printf '%s' "$O" | grep -q "충돌 감지"; then
  echo "  PASS  병합받기(충돌·백업 브랜치 없음 — 종전엔 매 회차 충돌)"; PASS=$((PASS+1))
else echo "  FAIL  병합받기(여전히 충돌 처리로 감)"; FAIL=$((FAIL+1)); fi

# ⓑ 대조군 — 병합 커밋이 없으면 종전대로 rebase (전 임직원 이력에 병합 커밋이 늘지 않는다)
mg_mk b plain
O="$(mg_run b)"
if printf '%s' "$O" | grep -q "병합으로 받습니다"; then
  echo "  FAIL  병합받기(대조군: 병합 커밋 없는데 병합 방식)"; FAIL=$((FAIL+1))
else echo "  PASS  병합받기(대조군: rebase 유지)"; PASS=$((PASS+1)); fi
if [ "$(git -C "$MG/b/douzone-forge.git" rev-list --merges --count main 2>/dev/null)" = 0 ] \
   && [ "$(git -C "$MG/b/douzone-forge.git" log -1 --format=%s main 2>/dev/null)" = l1 ]; then
  echo "  PASS  병합받기(대조군: 원격 이력 일직선 · 내 커밋 맨 위)"; PASS=$((PASS+1))
else echo "  FAIL  병합받기(대조군: 원격 이력이 일직선이 아님)"; FAIL=$((FAIL+1)); fi

# ⓒ 병합 받기가 진짜 충돌로 멈추면 — 병합 잔해를 걷고 백업 처리(종전 충돌 처리와 같은 결과)
mg_mk c merge
( cd "$MG/c/other"; git pull -q; echo "원격 충돌 줄" >> tl.md; git commit -qam r3; git push -q origin main
  cd ../work; echo "내 충돌 줄" >> tl.md; git commit -qam l2 ) >/dev/null 2>&1
O="$(mg_run c)"
check "병합받기충돌(충돌 처리로 감)" "충돌 감지" "$O"
if [ ! -e "$MG/c/work/.git/MERGE_HEAD" ] && [ -z "$(git -C "$MG/c/work" ls-files -u)" ] \
   && [ "$(git -C "$MG/c/work" log -1 --format=%s 2>/dev/null)" = l2 ] \
   && [ -n "$(git -C "$MG/c/work" branch --list 'backup/sync-*')" ]; then
  echo "  PASS  병합받기충돌(병합 잔해 정리 · 내 커밋 보존 · 백업 브랜치)"; PASS=$((PASS+1))
else echo "  FAIL  병합받기충돌(잔해 남음 또는 내 커밋 유실 또는 백업 없음)"; FAIL=$((FAIL+1)); fi

# ⓓ 중단된 병합 잔해(MERGE_HEAD)는 자동 복구(로컬 판 채택)로 닫지 않고 멈춘다
mg_mk d plain
( cd "$MG/d/work"; echo "내 충돌 줄" >> tl.md; git commit -qam l2
  git fetch -q; git merge origin/main ) >/dev/null 2>&1
if [ -e "$MG/d/work/.git/MERGE_HEAD" ]; then echo "  PASS  병합잔해(전제: MERGE_HEAD·미해결 조성)"; PASS=$((PASS+1))
else echo "  FAIL  병합잔해(전제 조성 실패 — 아래를 믿지 말 것)"; FAIL=$((FAIL+1)); fi
O="$(mg_run d)"
check "병합잔해(멈추고 알림)" "중단된 병합 잔해" "$O"
if [ -e "$MG/d/work/.git/MERGE_HEAD" ] && [ -n "$(git -C "$MG/d/work" ls-files -u)" ]; then
  echo "  PASS  병합잔해(자동 복구가 로컬 판으로 닫지 않음)"; PASS=$((PASS+1))
else echo "  FAIL  병합잔해(잔해가 자동으로 닫힘 — 원격 쪽 변경 유실 위험)"; FAIL=$((FAIL+1)); fi

echo ""
echo "[14/19] dz-gitlab-sync 동시 실행 잠금 — 같은 저장소에서 두 실행이 겹치지 않는가 (v1.34.0)"
# 배경(실측 2026-11-27 A1): 대화 세션·매시 예약 루틴의 훅이 같은 저장소에서 동시에 돌아
#   `fatal: Cannot rebase onto multiple branches` 가 났고, 같은 날 받기 두 건이 중간에 죽어
#   작업트리 덮기·분리된 HEAD 를 남겼다. 잠금이 없었다.
RL="$TMP/runlock"; mkdir -p "$RL"
rl_mk() { MG="$RL" mg_mk "$1" plain; }   # 제자리에 만든다(옮기면 원격 경로가 끊긴다)
rl_run() { local d="$1"; shift; env CLAUDE_PROJECT_DIR="$RL/$d/work" "$@" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true; }

# ⓐ 살아 있는 실행이 잡고 있으면 건너뛰고, 실패로 세지 않는다
rl_mk a; sleep 30 & RL_LIVE=$!
mkdir "$RL/a/work/.git/dz-sync.run"; echo "$RL_LIVE" > "$RL/a/work/.git/dz-sync.run/pid"; date +%s > "$RL/a/work/.git/dz-sync.run/since"
O="$(rl_run a)"; RLLOG="$(cat "$RL/a/work/_개인/sync-log.md" 2>/dev/null || true)"
check "동시실행잠금(살아 있는 실행 → 건너뜀)" "다른 동기화가 이 저장소에서 실행 중" "$O"
check "동시실행잠금(로그 SKIP busy)" "SKIP busy" "$RLLOG"
if [ ! -f "$RL/a/work/.git/dz-sync-fail-streak" ] && [ -d "$RL/a/work/.git/dz-sync.run" ] \
   && [ "$(git -C "$RL/a/work" log -1 --format=%s)" = l1 ] && [ "$(git -C "$RL/a/douzone-forge.git" log -1 --format=%s main)" = r2 ]; then
  echo "  PASS  동시실행잠금(실패로 안 셈 · 남의 잠금 보존 · 아무 git 작업 안 함)"; PASS=$((PASS+1))
else echo "  FAIL  동시실행잠금(건너뛰었어야 할 회차가 무언가를 했거나 실패로 셈)"; FAIL=$((FAIL+1)); fi
kill "$RL_LIVE" 2>/dev/null; wait "$RL_LIVE" 2>/dev/null

# ⓑ 주인이 죽은 잠금(SIGKILL 로 정리 못 함)은 회수하고 정상 진행
rl_mk b; sh -c 'exit 0' & RL_DEAD=$!; wait "$RL_DEAD" 2>/dev/null
mkdir "$RL/b/work/.git/dz-sync.run"; echo "$RL_DEAD" > "$RL/b/work/.git/dz-sync.run/pid"; date +%s > "$RL/b/work/.git/dz-sync.run/since"
O="$(rl_run b)"; RLLOG="$(cat "$RL/b/work/_개인/sync-log.md" 2>/dev/null || true)"
check "동시실행잠금(죽은 잠금 회수 기록)" "죽은 잠금 회수" "$RLLOG"
check "동시실행잠금(회수 뒤 정상 동기화)" "GitLab 반영 완료" "$O"
if [ ! -e "$RL/b/work/.git/dz-sync.run" ]; then echo "  PASS  동시실행잠금(끝나면 잠금 해제)"; PASS=$((PASS+1))
else echo "  FAIL  동시실행잠금(끝났는데 잠금이 남음 — 다음 회차가 막힘)"; FAIL=$((FAIL+1)); fi

# ⓒ 살아 있어도 너무 오래된 잠금(멈춘 실행)은 회수
rl_mk c; sleep 30 & RL_HUNG=$!
mkdir "$RL/c/work/.git/dz-sync.run"; echo "$RL_HUNG" > "$RL/c/work/.git/dz-sync.run/pid"; echo $(( $(date +%s) - 1000 )) > "$RL/c/work/.git/dz-sync.run/since"
O="$(rl_run c)"
check "동시실행잠금(오래 멈춘 잠금 회수 후 진행)" "GitLab 반영 완료" "$O"
kill "$RL_HUNG" 2>/dev/null; wait "$RL_HUNG" 2>/dev/null

# ⓓ 실제로 두 실행을 겹친다 — 첫 실행의 받기를 git 대리 실행기로 3초 붙잡아 두는 사이 두 번째가 돈다
rl_mk d; mkdir -p "$RL/shim"
RL_REAL_GIT="$(command -v git)"
cat > "$RL/shim/git" <<EOS
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" = pull ] && [ -n "\${RL_SLOW:-}" ] && { sleep 3; break; }; done
exec "$RL_REAL_GIT" "\$@"
EOS
chmod +x "$RL/shim/git"
( env PATH="$RL/shim:$PATH" RL_SLOW=1 CLAUDE_PROJECT_DIR="$RL/d/work" bash "$HERE/dz-gitlab-sync.sh" sync > "$RL/d/first.out" 2>&1 ) &
RL_FIRST=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [ -d "$RL/d/work/.git/dz-sync.run" ] && break; sleep 0.2; done
O2="$(rl_run d)"
wait "$RL_FIRST" 2>/dev/null; O1="$(cat "$RL/d/first.out")"
check "동시실행잠금(겹친 두 번째 실행은 건너뜀)" "다른 동기화가 이 저장소에서 실행 중" "$O2"
check "동시실행잠금(첫 실행은 끝까지 성공)" "GitLab 반영 완료" "$O1"
if [ ! -e "$RL/d/work/.git/dz-sync.run" ] && [ -z "$(git -C "$RL/d/work" ls-files -u)" ] && ! [ -d "$RL/d/work/.git/rebase-merge" ]; then
  echo "  PASS  동시실행잠금(겹친 뒤 잔해·잠금 없음)"; PASS=$((PASS+1))
else echo "  FAIL  동시실행잠금(겹친 뒤 잔해 또는 잠금이 남음)"; FAIL=$((FAIL+1)); fi

# ⓔ 끄기 스위치 — DZ_SYNC_RUNLOCK=0 이면 잠금을 보지 않는다(종전 동작)
rl_mk e; sleep 30 & RL_LIVE2=$!
mkdir "$RL/e/work/.git/dz-sync.run"; echo "$RL_LIVE2" > "$RL/e/work/.git/dz-sync.run/pid"; date +%s > "$RL/e/work/.git/dz-sync.run/since"
O="$(rl_run e DZ_SYNC_RUNLOCK=0)"
check "동시실행잠금(끄기 스위치 존중)" "GitLab 반영 완료" "$O"
kill "$RL_LIVE2" 2>/dev/null; wait "$RL_LIVE2" 2>/dev/null

echo ""
echo "[15/19] dz-gitlab-sync 내 작업 되돌림 가드 · 착수 직후 죽은 받기 자동 복구 (v1.35.0)"
# 배경(실사고 2026-11-27 A1): 죽은 받기가 작업트리를 원격 옛 판으로 덮은 사이 루틴이 정상 산출을 써 넣자
#   11:09 자동 커밋이 원격 미반영 작업 20개 파일을 지웠다 — 비율 가드 ⓐ~ⓒ 는 정상 추가에 가려 빠져나갔다.
#   같은 날 11:24:57 받기가 onto 로 옮겨 간 직후 죽어 분리된 HEAD 로 4시간 40분 멈췄다(명령 목록이 있어 껍데기 판별에 안 걸림).
CG="$TMP/mineguard"; mkdir -p "$CG"
cg_mk() {   # $1=시나리오 → 원격엔 big.txt 추가, 로컬엔 미반영 커밋 2건(a.md·b.md)
  ( set -e; rm -rf "$CG/$1"; mkdir -p "$CG/$1"; cd "$CG/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$CG/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    printf '_개인/\n' > .gitignore; for p in p1 p2 p3 p4; do echo "$p 기준" > "$p.md"; done
    git add -A; git commit -qm base; git branch -M main; git push -q -u origin main; mkdir -p _개인
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    seq 1 600 > big.txt; git add -A; git commit -qm "원격 대량 추가"; git push -q origin main
    cd ../work; seq 1 20 | sed 's/^/회의록 /' > a.md; git add -A; git commit -qm "내 회의록"
    seq 1 20 | sed 's/^/보고서 /' > b.md; git add -A; git commit -qm "내 보고서"; git fetch -q ) >/dev/null 2>&1
}
cg_run() { local d="$1"; shift; env CLAUDE_PROJECT_DIR="$CG/$d/work" "$@" bash "$HERE/dz-gitlab-sync.sh" sync 2>&1 || true; }

# ⓐ 현장 모양 — 작업트리=원격 판(내 파일 2개 사라짐) + 같은 시간 루틴의 정상 산출(새 파일 300줄 · 기존 4개 수정)
cg_mk a
( cd "$CG/a/work"; git checkout -q origin/main -- .; rm -f a.md b.md; seq 1 300 > routine.md
  for p in p1 p2 p3 p4; do echo "루틴 갱신" >> "$p.md"; done ) >/dev/null 2>&1
# 전제(엔진 실행 전에 잰다) — 종전 가드 셋(비율)만으로는 이 모양을 못 잡는다는 것을 숫자로 확인
CG_NUM="$(cd "$CG/a/work"; git add -A >/dev/null 2>&1; git diff --cached --numstat | awk '$1~/^[0-9]+$/{a+=$1} $2~/^[0-9]+$/{d+=$2} END{print a+0, d+0}'; git reset -q)"
if [ "${CG_NUM% *}" -gt $(( ${CG_NUM#* } * 2 )) ]; then echo "  PASS  내작업가드(전제: 추가 줄이 삭제 줄을 가림 — ${CG_NUM% *} vs ${CG_NUM#* })"; PASS=$((PASS+1))
else echo "  FAIL  내작업가드(전제 조성 실패 — 비율 가드에도 걸리는 모양)"; FAIL=$((FAIL+1)); fi

CG_HEAD="$(git -C "$CG/a/work" rev-parse HEAD)"
O="$(cg_run a)"
check "내작업가드(현장 모양 — 2개 파일 되돌림 감지)" "원격에 아직 없는 내 작업 2개 파일" "$O"
if [ "$(git -C "$CG/a/work" rev-parse HEAD)" = "$CG_HEAD" ] && [ -f "$CG/a/work/.git/dz-sync-fail-streak" ] \
   && [ "$(git -C "$CG/a/douzone-forge.git" log -1 --format=%s main)" = "원격 대량 추가" ]; then
  echo "  PASS  내작업가드(커밋·올리기 없음 · 연속 실패로 셈)"; PASS=$((PASS+1))
else echo "  FAIL  내작업가드(자동 커밋이 내 작업을 지운 채 진행했거나 실패로 안 셈)"; FAIL=$((FAIL+1)); fi
# ⓑ 대조군 — 내가 만든 새 파일 1개를 지우는 정상 정리는 통과
cg_mk b; rm -f "$CG/b/work/a.md"
O="$(cg_run b)"
check "내작업가드(대조군: 1개 정리는 통과)" "GitLab 반영 완료" "$O"
# ⓒ 대조군 — 내 파일을 더 고치는 정상 편집은 통과
cg_mk c; echo "추가 메모" >> "$CG/c/work/a.md"; echo "추가 메모" >> "$CG/c/work/b.md"
O="$(cg_run c)"
check "내작업가드(대조군: 정상 편집 통과)" "GitLab 반영 완료" "$O"

# ⓓ 착수 직후 죽은 받기 — onto 로 옮겨 간 뒤 첫 커밋 전 멈춤(명령 목록 남음) → 자동 복구 후 동기화 완료
cg_mk d
( cd "$CG/d/work"; GIT_SEQUENCE_EDITOR="sed -i '' '1i\\
break
'" git rebase -i origin/main ) >/dev/null 2>&1
if [ "$(git -C "$CG/d/work" rev-parse HEAD)" = "$(cat "$CG/d/work/.git/rebase-merge/onto" 2>/dev/null)" ] \
   && [ -s "$CG/d/work/.git/rebase-merge/git-rebase-todo" ]; then echo "  PASS  죽은받기복구(전제: HEAD==onto · 명령 목록 남음)"; PASS=$((PASS+1))
else echo "  FAIL  죽은받기복구(전제 조성 실패 — 아래를 믿지 말 것)"; FAIL=$((FAIL+1)); fi
O="$(cg_run d)"
check "죽은받기복구(감지)" "착수 직후 죽은 받기" "$O"
check "죽은받기복구(이어서 동기화 완료)" "GitLab 반영 완료" "$O"
if [ "$(git -C "$CG/d/douzone-forge.git" log --format=%s -3 main | tr '\n' '|')" = "내 보고서|내 회의록|원격 대량 추가|" ] \
   && [ -n "$(git -C "$CG/d/work" branch --list 'backup/autoheal-*')" ]; then
  echo "  PASS  죽은받기복구(내 커밋 2건 원격 반영 · 안전망 갈래)"; PASS=$((PASS+1))
else echo "  FAIL  죽은받기복구(원격 결과 또는 안전망 갈래 이상)"; FAIL=$((FAIL+1)); fi
# ⓔ 대조군 — 같은 모양이라도 작업트리가 더러우면 손대지 않는다(죽은 pull 의 「작업트리만 덮기」 배제)
cg_mk e
( cd "$CG/e/work"; GIT_SEQUENCE_EDITOR="sed -i '' '1i\\
break
'" git rebase -i origin/main; echo "손댄 줄" >> p1.md ) >/dev/null 2>&1
O="$(cg_run e)"
if printf '%s' "$O" | grep -q "착수 직후 죽은 받기" || ! [ -d "$CG/e/work/.git/rebase-merge" ]; then
  echo "  FAIL  죽은받기복구(대조군: 더러운 작업트리를 자동 복구함)"; FAIL=$((FAIL+1))
else echo "  PASS  죽은받기복구(대조군: 더러운 작업트리는 그대로 — 사람 판단)"; PASS=$((PASS+1)); fi
# ⓕ 대조군 — 충돌로 멈춘 리베이스는 손대지 않는다
cg_mk f
( cd "$CG/f/other"; git pull -q; echo "원격 줄" >> p1.md; git commit -qam rp; git push -q origin main
  cd ../work; echo "내 줄" >> p1.md; git commit -qam lp; git fetch -q; git rebase origin/main ) >/dev/null 2>&1
O="$(cg_run f)"
if printf '%s' "$O" | grep -q "착수 직후 죽은 받기"; then
  echo "  FAIL  죽은받기복구(대조군: 충돌 정지를 자동 복구함)"; FAIL=$((FAIL+1))
else echo "  PASS  죽은받기복구(대조군: 충돌 정지는 그대로)"; PASS=$((PASS+1)); fi

echo ""
echo "[16/19] dz-gitlab-sync 실행 주체 기록 · 경보 문구와 방치 승격 (v1.35.0)"
# 배경(2026-11-27): 받기를 끝낸 주체를 끝내 가리지 못했고, 경보는 「N회 연속 실패 — 분리된 HEAD · 사용자 ?」뿐이라
#   무엇이 걸렸는지 안 보였으며 같은 문구가 매시 나가는 동안 7시간 아무도 움직이지 않았다.
EF="$TMP/whoalert"; mkdir -p "$EF"
ef_mk() {   # $1=시나리오 → 매 실행이 같은 자리에서 충돌하는 클론(미반영 커밋 1건)
  ( set -e; rm -rf "$EF/$1"; mkdir -p "$EF/$1"; cd "$EF/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$EF/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    printf '_개인/\n' > .gitignore; echo base > tl.md
    git add -A; git commit -qm base; git branch -M main; git push -q -u origin main; mkdir -p _개인
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    echo "원격" >> tl.md; git commit -qam r; git push -q origin main
    cd ../work; echo "내" >> tl.md; git commit -qam l ) >/dev/null 2>&1
}
EF_JSON='{"session_id":"abcd1234-5678-90ef","hook_event_name":"Stop","cwd":"/x"}'
cat > "$EF/cap.sh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$(dirname "$0")/cap.txt"
EOS
chmod +x "$EF/cap.sh"

# ⓐ 죽은 실행 회수 때 그 실행이 누구였는지 남기고, 이번 실행은 시작·끝 일지를 남긴다
ef_mk a; sh -c 'exit 0' & EF_DEAD=$!; wait "$EF_DEAD" 2>/dev/null
mkdir "$EF/a/work/.git/dz-sync.run"; echo "$EF_DEAD" > "$EF/a/work/.git/dz-sync.run/pid"; date +%s > "$EF/a/work/.git/dz-sync.run/since"
echo "모드 sync · 이벤트 SessionEnd · 세션 deadbeef · 시작 11-27 11:24:57" > "$EF/a/work/.git/dz-sync.run/info"
printf '%s' "$EF_JSON" | env CLAUDE_PROJECT_DIR="$EF/a/work" bash "$HERE/dz-gitlab-sync.sh" pull >/dev/null 2>&1 || true
EFLOG="$(cat "$EF/a/work/_개인/sync-log.md" 2>/dev/null || true)"; EFJ="$(cat "$EF/a/work/.git/dz-sync-runs.log" 2>/dev/null || true)"
check "실행주체(죽은 실행의 주체 기록)" "죽은 실행: 모드 sync · 이벤트 SessionEnd · 세션 deadbeef" "$EFLOG"
check "실행주체(일지 start — 이벤트·세션)" "start pid=.* 이벤트 Stop · 세션 abcd1234" "$EFJ"
check "실행주체(일지 end)" " end pid=" "$EFJ"
# ⓑ 건너뜀 기록에 잡고 있는 실행이 누구인지 남긴다
ef_mk b; sleep 30 & EF_LIVE=$!
mkdir "$EF/b/work/.git/dz-sync.run"; echo "$EF_LIVE" > "$EF/b/work/.git/dz-sync.run/pid"; date +%s > "$EF/b/work/.git/dz-sync.run/since"
echo "모드 pull · 이벤트 UserPromptSubmit · 세션 livesess" > "$EF/b/work/.git/dz-sync.run/info"
printf '%s' "$EF_JSON" | env CLAUDE_PROJECT_DIR="$EF/b/work" bash "$HERE/dz-gitlab-sync.sh" sync >/dev/null 2>&1 || true
check "실행주체(건너뜀에 잡은 실행·이번 실행 기록)" "세션 livesess.*이번: 모드 sync · 이벤트 Stop · 세션 abcd1234" "$(cat "$EF/b/work/_개인/sync-log.md" 2>/dev/null)"
kill "$EF_LIVE" 2>/dev/null; wait "$EF_LIVE" 2>/dev/null

# ⓒ 경보 문구 — 무엇이 걸렸는지 · 얼마나 멈췄는지 · 누가 보냈는지
ef_mk c; rm -f "$EF/cap.txt"
printf '%s' "$EF_JSON" | env CLAUDE_PROJECT_DIR="$EF/c/work" DZ_SYNC_FAIL_STREAK_N=1 DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" sync >/dev/null 2>&1 || true
EFC="$(cat "$EF/cap.txt" 2>/dev/null || true)"
check "경보문구(원격 미반영 건수·가장 오래된 커밋)" "원격 미반영 1건(가장 오래된 커밋" "$EFC"
check "경보문구(멈춘 시간)" "멈춘 지 " "$EFC"
check "경보문구(발신 주체)" "발신 모드 sync · 이벤트 Stop · 세션 abcd1234" "$EFC"
# ⓓ 분리된 HEAD 게이트에서도 사용자 이름이 나온다(종전 「사용자 ?」)
ef_mk d; git -C "$EF/d/work" checkout -q --detach HEAD; rm -f "$EF/cap.txt"
env CLAUDE_PROJECT_DIR="$EF/d/work" DZ_SYNC_FAIL_STREAK_N=1 DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" pull </dev/null >/dev/null 2>&1 || true
check "경보문구(분리 HEAD 에서도 사용자 이름)" "사용자 \[UC\]시험" "$(cat "$EF/cap.txt" 2>/dev/null)"
# ⓔ 방치 승격 — 첫 실패로부터 3시간이 넘으면 재발신 간격 안이어도 한 번 「관리자 조치 필요」
ef_mk e; EF_NOW=$(date +%s); rm -f "$EF/cap.txt"
printf '5|%s|충돌|%s|0\n' "$EF_NOW" "$((EF_NOW - 20000))" > "$EF/e/work/.git/dz-sync-fail-streak"
env CLAUDE_PROJECT_DIR="$EF/e/work" DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" sync </dev/null >/dev/null 2>&1 || true
check "방치승격(3시간 넘으면 승격 발신)" "관리자 조치 필요" "$(cat "$EF/cap.txt" 2>/dev/null)"
rm -f "$EF/cap.txt"
env CLAUDE_PROJECT_DIR="$EF/e/work" DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" sync </dev/null >/dev/null 2>&1 || true
if [ -s "$EF/cap.txt" ]; then echo "  FAIL  방치승격(승격이 반복됨 — 한 번이어야 함)"; FAIL=$((FAIL+1))
else echo "  PASS  방치승격(한 번만)"; PASS=$((PASS+1)); fi
# ⓕ 대조군 — 3시간 전이고 재발신 간격 안이면 보내지 않는다(종전 동작)
ef_mk f; rm -f "$EF/cap.txt"
printf '5|%s|충돌|%s|0\n' "$EF_NOW" "$((EF_NOW - 100))" > "$EF/f/work/.git/dz-sync-fail-streak"
env CLAUDE_PROJECT_DIR="$EF/f/work" DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" sync </dev/null >/dev/null 2>&1 || true
if [ -s "$EF/cap.txt" ]; then echo "  FAIL  방치승격(대조군: 간격 안인데 발신)"; FAIL=$((FAIL+1))
else echo "  PASS  방치승격(대조군: 간격 안이면 조용)"; PASS=$((PASS+1)); fi
# ⓖ 옛 세 칸 형식 카운터 파일도 읽는다(배포 직후 각 PC 에 남아 있는 파일)
ef_mk g; printf '4|0|분리된 HEAD\n' > "$EF/g/work/.git/dz-sync-fail-streak"; rm -f "$EF/cap.txt"
env CLAUDE_PROJECT_DIR="$EF/g/work" DZ_SYNC_ALERT_CMD="$EF/cap.sh" bash "$HERE/dz-gitlab-sync.sh" sync </dev/null >/dev/null 2>&1 || true
check "방치승격(옛 형식 카운터 호환 — 5회째 발신)" "5회 연속 실패" "$(cat "$EF/cap.txt" 2>/dev/null)"

echo "[17/19] dz-gitlab-sync 세션 종료(SessionEnd)는 로컬 커밋까지만 — 받기·올리기·fetch 를 부르지 않는가 (v1.36.0)"
# 배경(실측 2026-12-14 A1 11:30:54): Claude Code 는 SessionEnd 훅을 기본 1.5초에 끊는다. 그 안에 `pull --rebase` 가
#   원격판을 작업트리에 쓰다 끊겨 rebase 잔해 + 「작업트리만 원격판」 + 2MB 파일 0바이트가 남았고 동기화가 2시간 넘게 멈췄다.
#   그래서 SessionEnd 에서는 원격과 주고받는 git 명령이 아예 불리지 않아야 한다 — git 대리 실행기로 실제 호출을 센다.
#   경위: 워크스페이스 참고자료/리포트/2026-12-14-A1-SessionEnd-받기중단-rebase잔해-진단.md
SE="$TMP/sessionend"; mkdir -p "$SE/shim"
SE_REAL_GIT="$(command -v git)"
cat > "$SE/shim/git" <<EOS
#!/usr/bin/env bash
[ -n "\${SE_CALLS:-}" ] && printf '%s\n' "\$*" >> "\$SE_CALLS"
exec "$SE_REAL_GIT" "\$@"
EOS
chmod +x "$SE/shim/git"
se_mk() {   # $1=시나리오 → 원격이 한 커밋 앞서 있고(다른 파일) 내 작업트리에 미커밋 변경 1건
  ( set -e; rm -rf "$SE/$1"; mkdir -p "$SE/$1"; cd "$SE/$1"
    git init -q --bare douzone-forge.git
    git clone -q "$SE/$1/douzone-forge.git" work 2>/dev/null; cd work
    git config user.name '[UC]시험'; git config user.email t@t
    printf '_개인/\n' > .gitignore; echo base > tl.md
    git add -A; git commit -qm base; git branch -M main; git push -q -u origin main; mkdir -p _개인
    cd ..; git clone -q douzone-forge.git other 2>/dev/null; cd other
    git config user.name o; git config user.email o@o
    echo "원격 작업" > remote.md; git add -A; git commit -qm remote; git push -q origin main
    cd ../work; echo "내 작업" >> tl.md ) >/dev/null 2>&1
}
se_run() {   # $1=시나리오 $2=이벤트(없으면 stdin 없음 = 수동) $3=모드 · 나머지는 env 로 넘김
  local sc="$1" ev="$2" md="$3"; shift 3
  rm -f "$SE/$sc/calls.txt"
  if [ -n "$ev" ]; then
    printf '{"session_id":"se000000-1111","hook_event_name":"%s","cwd":"/x"}' "$ev" \
      | env PATH="$SE/shim:$PATH" SE_CALLS="$SE/$sc/calls.txt" CLAUDE_PROJECT_DIR="$SE/$sc/work" "$@" bash "$HERE/dz-gitlab-sync.sh" "$md" 2>&1
  else
    env PATH="$SE/shim:$PATH" SE_CALLS="$SE/$sc/calls.txt" CLAUDE_PROJECT_DIR="$SE/$sc/work" "$@" bash "$HERE/dz-gitlab-sync.sh" "$md" </dev/null 2>&1
  fi
}
se_net() { grep -cE '(^| )(pull|fetch|push|rebase|merge)( |$)' "$SE/$1/calls.txt" 2>/dev/null || true; }   # 원격과 주고받거나 작업트리를 원격판으로 덮는 호출 수
se_remote_has_mine() { git -C "$SE/$1/douzone-forge.git" log --format=%s main 2>/dev/null | grep -q "세션 동기화"; }

# ⓐ 현장 모양 — SessionEnd sync: 내 변경은 커밋하되 원격과는 아무것도 주고받지 않는다
se_mk a; OA="$(se_run a SessionEnd sync)"
check "세션종료(로컬 커밋까지만 안내)" "로컬 커밋까지만" "$OA"
if git -C "$SE/a/work" log -1 --format=%s | grep -q "세션 동기화" && [ -z "$(git -C "$SE/a/work" status --porcelain)" ]; then
  echo "  PASS  세션종료(내 변경은 커밋됨 · 작업트리 깨끗)"; PASS=$((PASS+1))
else echo "  FAIL  세션종료(내 변경이 커밋되지 않음)"; FAIL=$((FAIL+1)); fi
SEN="$(se_net a)"
if [ "${SEN:-0}" = "0" ]; then echo "  PASS  세션종료(받기·올리기·fetch·rebase 호출 0건)"; PASS=$((PASS+1))
else echo "  FAIL  세션종료(원격 git 호출 ${SEN}건: $(grep -E '(^| )(pull|fetch|push|rebase|merge)( |$)' "$SE/a/calls.txt" | head -2 | tr '\n' ' '))"; FAIL=$((FAIL+1)); fi
if ! se_remote_has_mine a && [ ! -d "$SE/a/work/.git/rebase-merge" ] && [ ! -e "$SE/a/work/remote.md" ]; then
  echo "  PASS  세션종료(원격 미반영 · rebase 잔해 없음 · 원격판이 작업트리에 안 들어옴)"; PASS=$((PASS+1))
else echo "  FAIL  세션종료(원격과 주고받은 흔적이 있음)"; FAIL=$((FAIL+1)); fi
SEJ="$(cat "$SE/a/work/.git/dz-sync-runs.log" 2>/dev/null || true)"
check "세션종료(실행 일지에 이벤트 SessionEnd)" "end pid=.* 이벤트 SessionEnd · 세션 se000000" "$SEJ"
# ⓑ 이어받기 — 다음 Stop 이 남은 받기·올리기를 끝낸다(SessionEnd 커밋이 원격에 올라가고 원격 작업도 들어온다)
OB="$(se_run a Stop sync)"
check "세션종료→다음 Stop(올리기 완료)" "GitLab 반영 완료" "$OB"
if se_remote_has_mine a && [ -f "$SE/a/work/remote.md" ]; then echo "  PASS  세션종료→다음 Stop(내 커밋 원격 반영 · 원격 작업 수신)"; PASS=$((PASS+1))
else echo "  FAIL  세션종료→다음 Stop(이어받기 실패)"; FAIL=$((FAIL+1)); fi
# ⓒ 변경이 없어도 SessionEnd 는 원격 호출 0
se_mk c; git -C "$SE/c/work" checkout -q -- tl.md
OC="$(se_run c SessionEnd sync)"
check "세션종료(변경 없음 — 커밋 생략)" "로컬 변경 없음" "$OC"
SEN="$(se_net c)"; [ "${SEN:-0}" = "0" ] && { echo "  PASS  세션종료(변경 없음 — 원격 호출 0건)"; PASS=$((PASS+1)); } || { echo "  FAIL  세션종료(변경 없음인데 원격 호출 ${SEN}건)"; FAIL=$((FAIL+1)); }
# ⓓ SessionEnd 에 pull 모드가 배선돼도 받지 않는다
se_mk d; OD="$(se_run d SessionEnd pull)"
check "세션종료(pull 모드도 받기 생략)" "받기는 다음 세션 시작으로" "$OD"
SEN="$(se_net d)"; [ "${SEN:-0}" = "0" ] && { echo "  PASS  세션종료(pull 모드 — 원격 호출 0건)"; PASS=$((PASS+1)); } || { echo "  FAIL  세션종료(pull 모드인데 원격 호출 ${SEN}건)"; FAIL=$((FAIL+1)); }
# ⓔ 대조군 — Stop 과 수동 실행(/dz-end-session · stdin 없음)은 종전대로 받기·올리기
se_mk e; OE="$(se_run e Stop sync)"
check "대조군(Stop 은 받기·올리기)" "GitLab 반영 완료" "$OE"
SEN="$(se_net e)"; [ "${SEN:-0}" -gt 0 ] && { echo "  PASS  대조군(Stop — 원격 호출 ${SEN}건 감지: 판정식이 실제 받기를 잡는다)"; PASS=$((PASS+1)); } || { echo "  FAIL  대조군(Stop 인데 원격 호출 0건 — 판정식이 받기를 못 잡음)"; FAIL=$((FAIL+1)); }
se_mk f; OF="$(se_run f "" sync)"
check "대조군(수동 실행은 받기·올리기)" "GitLab 반영 완료" "$OF"
se_remote_has_mine f && { echo "  PASS  대조군(수동 실행 — 내 커밋 원격 반영)"; PASS=$((PASS+1)); } || { echo "  FAIL  대조군(수동 실행인데 원격 미반영)"; FAIL=$((FAIL+1)); }
# ⓕ 되돌리기 스위치 — DZ_SYNC_SESSIONEND_PULL=1 이면 SessionEnd 도 종전처럼
se_mk g; OG="$(se_run g SessionEnd sync DZ_SYNC_SESSIONEND_PULL=1)"
check "되돌리기(DZ_SYNC_SESSIONEND_PULL=1 → 받기·올리기)" "GitLab 반영 완료" "$OG"

echo ""
echo "[공백 루트] hooks.json 의 모든 명령이 공백·한글 든 플러그인 경로에서 실행되는가"
SPROOT="$TMP/공백 루트/Application Support/plugin"
SPCMDS="$TMP/space-cmds.txt"
mkdir -p "$SPROOT/hooks"
SPN="$(python3 -B - "$HERE/hooks.json" "$SPROOT" "$SPCMDS" <<'PY'
import json, os, re, sys
src, root, out = sys.argv[1:4]
d = json.load(open(src, encoding="utf-8"))
cmds = []
def walk(o):
    if isinstance(o, dict):
        if isinstance(o.get("command"), str):
            cmds.append(o["command"])
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(d)
for n in sorted({re.search(r"/hooks/([^ \"]+)", c).group(1) for c in cmds}):
    p = os.path.join(root, "hooks", n)
    with open(p, "w") as f:
        f.write("#!/bin/bash\nprintf ok\n")
    os.chmod(p, 0o755)
with open(out, "w", encoding="utf-8") as f:
    for c in cmds:
        f.write(c.replace("${CLAUDE_PLUGIN_ROOT}", root) + "\n")
print(len(cmds))
PY
)"
SPBAD=0
while IFS= read -r spcmd; do
  [ -n "$spcmd" ] || continue
  spout="$(bash -c "$spcmd" </dev/null 2>&1)"
  [ "$spout" = "ok" ] || { echo "  FAIL  공백 루트 — 실행 안 됨: ${spcmd#"$SPROOT"/} → ${spout:0:60}"; SPBAD=$((SPBAD+1)); }
done < "$SPCMDS"
if [ "${SPN:-0}" -gt 0 ] && [ "$SPBAD" -eq 0 ]; then echo "  PASS  공백 루트(명령 ${SPN}개 모두 실행)"; PASS=$((PASS+1))
else echo "  FAIL  공백 루트(명령 ${SPN:-0}개 중 ${SPBAD}개 실패 — hooks.json 의 command 는 \"\${CLAUDE_PLUGIN_ROOT}/hooks/….sh\" 처럼 따옴표로 감싼다)"; FAIL=$((FAIL+1)); fi
# 음성 대조군 — 따옴표를 벗기면 이 시험이 실제로 실패를 잡아내는가(잡지 못하면 위 PASS 는 의미가 없다)
SPFIRST="$(head -1 "$SPCMDS")"
SPNEG="$(bash -c "${SPFIRST//\"/}" </dev/null 2>&1; echo "rc=$?")"
check "공백 루트(음성 대조군 — 따옴표 없는 명령은 127)" "rc=127" "$SPNEG"

echo ""
echo "[18/19] 누적 기록 자동 병합 — 타임라인에 양쪽이 추가만 했을 때 합치고, 그 밖에는 멈추는가 (v1.37.0)"
AM="$TMP/automerge"; mkdir -p "$AM/shim"
AM_TL="Amaranth10/법무관리(LTE)/history/_timeline.md"
AM_REAL_GIT="$(command -v git)"
# 병합 결과에서 마지막 줄을 빼는 git 대리 실행기 — 검산이 실제로 멈추게 하는지 본다
cat > "$AM/shim/git" <<EOS
#!/usr/bin/env bash
case " \$* " in *" --union "*) "$AM_REAL_GIT" "\$@" | sed '\$d'; exit 0 ;; esac
exec "$AM_REAL_GIT" "\$@"
EOS
chmod +x "$AM/shim/git"
am_mk() {   # $1=이름 → 원격 + 상대(a) + 나(b), 같은 출발점
  ( set -e; mkdir -p "$AM/$1"; cd "$AM/$1"; git init -q --bare douzone-forge.git
    git clone -q "$AM/$1/douzone-forge.git" a; cd a; git config user.name '[UC]상대'; git config user.email a@t
    mkdir -p "$(dirname "$AM_TL")" 프로젝트; printf '# T\n\n> 최종 업데이트: 1\n\n- base1\n- base2\n' > "$AM_TL"
    printf '{\n"at":"1"\n}\n' > 프로젝트/r.json; printf '_개인/\n' > .gitignore
    git add -A; git commit -qm base; git push -q origin main
    cd ..; git clone -q "$AM/$1/douzone-forge.git" b; cd b; git config user.name '[UC]나'; git config user.email b@t; mkdir -p _개인 ) >/dev/null 2>&1
}
am_push() { ( cd "$AM/$1/a" && git add -A && git commit -qm 상대 && git push -q origin main ) >/dev/null 2>&1; }
am_run() { CLAUDE_PROJECT_DIR="$AM/$1/b" bash "$HERE/dz-gitlab-sync.sh" "${2:-sync}" </dev/null 2>&1 || true; }
am_is() { if eval "$2"; then echo "  PASS  자동병합($1)"; PASS=$((PASS+1)); else echo "  FAIL  자동병합($1)"; FAIL=$((FAIL+1)); fi; }
am_same() { [ "$(git -C "$AM/$1/b" rev-parse HEAD)" = "$(git -C "$AM/$1/douzone-forge.git" rev-parse main)" ]; }
am_has() { grep -qx -- "$2" "$AM/$1/b/$AM_TL"; }

am_mk add; echo "- 상대줄" >> "$AM/add/a/$AM_TL"; am_push add; echo "- 내줄" >> "$AM/add/b/$AM_TL"; O="$(am_run add)"
am_is "양쪽 추가 → 두 줄 모두 보존" 'am_has add "- 상대줄" && am_has add "- 내줄" && ! grep -q "<<<<<<<" "$AM/add/b/$AM_TL"'
am_is "합친 결과가 원격에 올라감" 'am_same add'
am_is "되돌림용 백업 브랜치 있음" '[ -n "$(git -C "$AM/add/b" branch --list "backup/sync-*")" ]'
am_is "연속 실패로 세지 않음" '[ ! -e "$AM/add/b/.git/dz-sync-fail-streak" ]'

am_mk many; for i in 1 2 3; do echo "- 상대$i" >> "$AM/many/a/$AM_TL"; am_push many; done
( cd "$AM/many/b"; for i in 1 2 3 4 5 6; do echo "- 내$i" >> "$AM_TL"; git commit -qam "c$i"; done ) >/dev/null 2>&1; O="$(am_run many)"
am_is "밀린 커밋 여러 건도 한 번에" 'am_same many && [ "$(grep -cE "^- (상대|내)[0-9]" "$AM/many/b/$AM_TL")" = 9 ]'

am_mk eol; printf -- '- 상대끝' >> "$AM/eol/a/$AM_TL"; am_push eol; printf -- '- 내끝' >> "$AM/eol/b/$AM_TL"; O="$(am_run eol)"
am_is "끝 줄바꿈이 없어도 두 줄이 붙지 않음" 'am_has eol "- 상대끝" && am_has eol "- 내끝"'

am_stop() {   # $1=이름 $2=기대 사유 — 멈추고, 내 커밋·작업트리가 그대로인가
  check "자동병합($1 → 멈춤 사유)" "$2" "$O"
  am_is "$1 → 내 커밋 그대로·잔해 없음" '[ "$(git -C "$AM/'"$1"'/b" log -1 --format=%an)" = "[UC]나" ] && [ -z "$(git -C "$AM/'"$1"'/b" status --porcelain)" ] && [ ! -d "$AM/'"$1"'/b/.git/rebase-merge" ] && ! am_same '"$1"
}
am_edit() { sed "$2" "$1" > "$1.t" && mv "$1.t" "$1"; }
am_mk edit; am_edit "$AM/edit/a/$AM_TL" 's/업데이트: 1/업데이트: 상대/'; am_push edit; am_edit "$AM/edit/b/$AM_TL" 's/업데이트: 1/업데이트: 나/'; O="$(am_run edit)"; am_stop edit "같은 줄을 양쪽이 고침"
am_mk json; echo "- 상대" >> "$AM/json/a/$AM_TL"; am_edit "$AM/json/a/프로젝트/r.json" 's/"1"/"상대"/'; am_push json
echo "- 나" >> "$AM/json/b/$AM_TL"; am_edit "$AM/json/b/프로젝트/r.json" 's/"1"/"나"/'; O="$(am_run json)"; am_stop json "자동 대상 아님: 프로젝트/r.json"
am_mk del; ( cd "$AM/del/a"; git rm -q "$AM_TL" ); am_push del; echo "- 나" >> "$AM/del/b/$AM_TL"; O="$(am_run del)"; am_stop del "한쪽에서 삭제"
am_mk mark; printf '<<<<<<< HEAD\n' >> "$AM/mark/a/$AM_TL"; am_push mark; echo "- 나" >> "$AM/mark/b/$AM_TL"; O="$(am_run mark)"; am_stop mark "본문에 충돌 표식"
am_mk lost; echo "- 상대" >> "$AM/lost/a/$AM_TL"; am_push lost; echo "- 나" >> "$AM/lost/b/$AM_TL"
O="$(PATH="$AM/shim:$PATH" am_run lost)"; am_stop lost "검산 실패(추가 줄 누락)"
am_mk off; echo "- 상대" >> "$AM/off/a/$AM_TL"; am_push off; echo "- 나" >> "$AM/off/b/$AM_TL"
O="$(DZ_SYNC_AUTOMERGE=0 am_run off)"; am_stop off "꺼짐"

# 임시보관 복원 충돌 — 종전에는 원격 줄을 버렸다(2026-12-24 실사고)
am_mk stash; echo "- 상대줄" >> "$AM/stash/a/$AM_TL"; am_push stash; echo "- 내줄" >> "$AM/stash/b/$AM_TL"; O="$(am_run stash pull)"
am_is "임시보관 복원 충돌도 두 줄 모두 보존" 'am_has stash "- 상대줄" && am_has stash "- 내줄" && [ -z "$(git -C "$AM/stash/b" ls-files -u)" ]'
O="$(am_run stash)"; am_is "이어진 회차에서 원격 반영" 'am_same stash && am_has stash "- 상대줄"'

echo ""
echo "[19/19] 타임라인 줄 삭제 — 한쪽이 지운 줄을 되살려 합치고, 버리지 않고, 지운 채 올리지 않는가 (v1.38.0)"
# 배경(실사고 2026-12-24): A1 이 기존 줄을 지운 채 올려 맥미니B 가 6일간 멈췄다. 진단: 워크스페이스
#   참고자료/리포트/2026-12-30-forge-동기화충돌-점검-자동병합-방안.md
am_drop() { grep -vxF -- "$2" "$1" > "$1.t"; mv "$1.t" "$1"; }
am_cnt() { grep -cxF -- "$2" "$AM/$1/b/$AM_TL"; }
A_ROUT="- 2026-12-22~12-23: amaranth10-lte devqa+1 sqa+3 (개발자: 김)"

# ⓐ 현장 모양 — 상대가 끝줄을 지우고 다른 줄을 붙임, 나는 그 뒤에 추가
am_mk rva; am_drop "$AM/rva/a/$AM_TL" "- base2"; echo "$A_ROUT" >> "$AM/rva/a/$AM_TL"; am_push rva; echo "- 내줄" >> "$AM/rva/b/$AM_TL"; O="$(am_run rva)"
am_is "상대가 지운 줄 되살림 · 양쪽 추가 보존 · 중복 없음" '[ "$(am_cnt rva "- base2")" = 1 ] && [ "$(am_cnt rva "- 내줄")" = 1 ] && [ "$(am_cnt rva "$A_ROUT")" = 1 ] && [ "$(am_cnt rva "- base1")" = 1 ]'
am_is "되살린 결과가 원격에 올라감" 'am_same rva'
check "되살림(화면 고지)" "기존 줄 1개를 되살렸습니다" "$O"
check "되살림(로그에 원문)" "♻️ - base2" "$(cat "$AM/rva/b/_개인/sync-log.md")"

# ⓑ 반대 방향 — 내가 지우고 상대가 추가
am_mk rvb; echo "- 상대줄" >> "$AM/rvb/a/$AM_TL"; am_push rvb; am_drop "$AM/rvb/b/$AM_TL" "- base2"; echo "$A_ROUT" >> "$AM/rvb/b/$AM_TL"; O="$(am_run rvb)"
am_is "내가 지운 줄도 되살림" 'am_same rvb && [ "$(am_cnt rvb "- base2")" = 1 ] && [ "$(am_cnt rvb "- 상대줄")" = 1 ] && [ "$(am_cnt rvb "$A_ROUT")" = 1 ]'

# ⓒ 고쳐 쓴 줄은 옛 줄·새 줄이 함께 남으면 안 된다 → 멈춤
am_mk rvc; am_edit "$AM/rvc/a/$AM_TL" 's/^- base2$/- base2 고침/'; am_push rvc; echo "- 내줄" >> "$AM/rvc/b/$AM_TL"; O="$(am_run rvc)"; am_stop rvc "한쪽이 기존 줄을 고쳐 씀"
# ⓒ-2 긴 한국어 줄의 가운데만 바꿔도 고쳐 쓴 줄로 본다
am_mk rvk; for w in a b; do echo "- 2026-12-24 09:40 계약서 작성 메뉴 설계 검수 완료 전체 292건 중 PASS 209건" >> "$AM/rvk/$w/$AM_TL"; done; am_push rvk
( cd "$AM/rvk/b" && git checkout -q . && git pull -q ) >/dev/null 2>&1
am_edit "$AM/rvk/a/$AM_TL" 's/292건 중 PASS 209건/300건 중 PASS 250건(정정)/'; am_push rvk; echo "- 내줄" >> "$AM/rvk/b/$AM_TL"; O="$(am_run rvk)"; am_stop rvk "한쪽이 기존 줄을 고쳐 씀"
# ⓓ 자리를 옮긴 줄 → 되살리면 두 번 남으므로 멈춤
am_mk rvd; am_drop "$AM/rvd/a/$AM_TL" "- base2"; am_edit "$AM/rvd/a/$AM_TL" 's/^# T$/# T~- base2/'; tr '~' '\n' < "$AM/rvd/a/$AM_TL" > "$AM/rvd/t"; cp "$AM/rvd/t" "$AM/rvd/a/$AM_TL"
am_push rvd; echo "- 내줄" >> "$AM/rvd/b/$AM_TL"; O="$(am_run rvd)"; am_stop rvd "다른 자리로 옮김"

# ⓔ 임시보관 복원 — 삭제는 되살리고, 합칠 수 없으면 버리지 않고 멈춘다
am_mk rve; am_drop "$AM/rve/a/$AM_TL" "- base2"; echo "$A_ROUT" >> "$AM/rve/a/$AM_TL"; am_push rve; echo "- 내줄" >> "$AM/rve/b/$AM_TL"; O="$(am_run rve pull)"
am_is "임시보관 복원에서도 지워진 줄 되살림" '[ "$(am_cnt rve "- base2")" = 1 ] && [ "$(am_cnt rve "- 내줄")" = 1 ] && [ "$(am_cnt rve "$A_ROUT")" = 1 ] && [ -z "$(git -C "$AM/rve/b" ls-files -u)" ]'
am_mk rvf; am_edit "$AM/rvf/a/$AM_TL" 's/업데이트: 1/업데이트: 상대/'; am_push rvf; am_edit "$AM/rvf/b/$AM_TL" 's/업데이트: 1/업데이트: 나/'; O="$(am_run rvf pull)"
am_is "합칠 수 없으면 두 판 모두 파일에 남김" 'grep -q "업데이트: 상대" "$AM/rvf/b/$AM_TL" && grep -q "업데이트: 나" "$AM/rvf/b/$AM_TL"'
H0="$(git -C "$AM/rvf/b" rev-parse HEAD)"; O="$(am_run rvf)"
check "충돌 남음(다음 회차 멈춤 고지)" "커밋·받기·올리기를 모두 멈춥니다" "$O"
am_is "충돌 표식이 커밋·원격에 올라가지 않음" '[ "$(git -C "$AM/rvf/b" rev-parse HEAD)" = "$H0" ] && ! git -C "$AM/rvf/douzone-forge.git" show "main:$AM_TL" | grep -q "<<<<<<<"'
( cd "$AM/rvf/b"; printf '# T\n\n> 최종 업데이트: 나\n\n- base1\n- base2\n- 상대·나\n' > "$AM_TL"; git add -A ) ; O="$(am_run rvf)"
am_is "사람이 풀면 다음 회차에 올라감" 'am_same rvf'

# ⓕ 올리기 전 검사 — 충돌 없이 지운 줄
am_mk gd; am_drop "$AM/gd/b/$AM_TL" "- base1"; O="$(am_run gd)"
check "올리기전검사(멈춤 고지)" "기존 줄 1개가 지워진 채" "$O"
am_is "지운 커밋이 원격에 안 올라감 · 로컬 커밋 보존" '! am_same gd && git -C "$AM/gd/douzone-forge.git" show "main:$AM_TL" | grep -qx -- "- base1" && [ -z "$(git -C "$AM/gd/b" status --porcelain)" ]'
O="$(am_run gd pull)"; O="$(am_run gd pull)"
am_is "받기 성공이 멈춤 횟수를 지우지 않음(3회째 경보)" 'cut -d"|" -f1 "$AM/gd/b/.git/dz-sync-fail-streak" | grep -qx 3'
echo "- base1" >> "$AM/gd/b/$AM_TL"; O="$(am_run gd)"
am_is "줄을 다시 넣으면 올라가고 횟수도 초기화" 'am_same gd && [ ! -e "$AM/gd/b/.git/dz-sync-fail-streak" ]'
am_mk ga; am_drop "$AM/ga/b/$AM_TL" "- base1"; O="$(DZ_SYNC_ALLOW_TIMELINE_DELETE=1 am_run ga)"; am_is "의도한 삭제는 스위치로 올라감" 'am_same ga'
# 대조군 — 정상 변경은 막지 않는다
am_mk ge; am_edit "$AM/ge/b/$AM_TL" 's/업데이트: 1/업데이트: 2/'; am_edit "$AM/ge/b/$AM_TL" 's/^- base2$/- base2 보완/'; echo "- 새줄" >> "$AM/ge/b/$AM_TL"; O="$(am_run ge)"; am_is "대조군: 고쳐 쓰기·추가는 통과" 'am_same ge'
am_mk gm; am_drop "$AM/gm/b/$AM_TL" "- base1"; printf -- '- base1\n' > "$AM/gm/b/$(dirname "$AM_TL")/_timeline-2026.md"; O="$(am_run gm)"; am_is "대조군: 보관 파일로 옮긴 줄은 통과" 'am_same gm'

echo ""
echo "결과: PASS $PASS · FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
