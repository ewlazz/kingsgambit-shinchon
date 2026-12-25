# 킹즈갬빗 신촌지부

멤버 명단 관리, 2차 투표 비교, 카카오톡 정기 투표 설정.

## 구성

| 위치 | 내용 |
|---|---|
| `index.html` | 관리 사이트 (서버 없음) |
| `windows/` | PC 카카오톡 투표 등록 도구 |
| `azure/` | VM 자동 켜기·최대 절전 템플릿 |
| `docs/STATUS.md` | 완료·미검증·남은 일 |
| `tests/test_site.py` | 사이트 테스트 |

## 사이트

- 명단은 쓰는 브라우저에만 저장된다. GitHub에는 올라가지 않는다.
- 다른 주소나 PC로 옮길 때는 `JSON 백업` 후 `백업 가져오기`.
- `명단 링크 복사`로 만든 주소를 열면 같은 명단이 등록된다. 이름이 들어 있으니 운영진에게만 보낸다.
- 백업·CSV 파일은 이름이 들어 있으므로 커밋하지 않는다.

https://ewlazz.github.io/kingsgambit-shinchon/#compare

## 투표 도구

Windows, PC 카카오톡 26.11.0.5380, 선택지 3개 기준.

1. 사이트에서 `예약 설정 내보내기`로 받은 `poll-config.json`을 `windows/`에 넣는다.
2. PC 카카오톡에 로그인하고 자동 로그인을 켜 둔다. 카카오톡이 꺼져 있으면 실행한다. 단톡방 창이 없으면 이름으로 검색해 연다.
3. `02-calibrate.cmd` 실행
4. `03-dry-run.cmd` 실행. 등록 버튼 직전에 멈춘다.
5. `03b-test-submit.cmd`로 테스트방에 한 번 등록하고, `03c-wake-test.cmd`로 절전 해제를 시험한다.
6. 운영방 설정으로 바꾸고 2~4를 다시 한 뒤 `04-schedule.cmd` 실행

자세한 순서는 `windows/사용법.txt`. 해제는 `05-unschedule.cmd`, 상태는 `06-status.cmd`.

PC가 꺼져 있거나 화면이 잠겨 있으면 등록되지 않는다.
카카오톡 버전이나 창 크기가 다르거나, 열린 방 이름이 설정과 다르면 누르지 않고 멈춘다.
마감은 등록 이틀 뒤이며 1~10시, 5분 단위(00~45분)를 지원한다.

## 테스트

```
pip install playwright
python tests/test_site.py
```

Chrome이 필요하다.
