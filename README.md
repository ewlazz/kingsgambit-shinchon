# 동아리 관리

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
- 백업·CSV 파일은 이름이 들어 있으므로 커밋하지 않는다.

## 투표 도구

Windows, PC 카카오톡 26.11.0.5380, 선택지 3개 기준.

1. 사이트에서 `예약 설정 내보내기`로 받은 `poll-config.json`을 `windows/`에 넣는다.
2. 채팅방을 별도 창으로 연다.
3. `02-calibrate.cmd` 실행
4. `03-dry-run.cmd` 실행. 등록 버튼 직전에 멈춘다.
5. `03b-test-submit.cmd`로 테스트방에 한 번 등록한다.
6. 운영방 설정으로 바꾸고 2~4를 다시 한 뒤 `04-schedule.cmd` 실행

해제는 `05-unschedule.cmd`, 상태는 `06-status.cmd`.

PC가 꺼져 있거나 화면이 잠겨 있으면 등록되지 않는다.
카카오톡 버전이나 창 크기가 다르면 누르지 않고 멈춘다.

## 테스트

```
pip install playwright
python tests/test_site.py
```

Chrome이 필요하다.
