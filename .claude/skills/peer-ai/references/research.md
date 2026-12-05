# Claude Code에서 Codex·Gemini를 함께 쓰는 사례 조사 (2026-12 기준)

`peer-ai` 스킬의 설계 근거를 정리한 문서입니다.

## 1. 실제로 쓰이고 있는가? → 네, 꽤 일반적인 패턴입니다

| 사례 | 하는 일 | 특징 |
|---|---|---|
| Trail of Bits `second-opinion` 플러그인 | 미커밋 변경·브랜치 diff·커밋을 Codex/Gemini에 리뷰 요청 | 두 모델을 **병렬** 실행 후 결과 비교 |
| `claude-code-review-council` | Codex + Gemini + Claude 서브에이전트 다수로 리뷰 | 모든 `file:line` 재확인 후 버림, 발견자 태그, 이견 명시, 재반박(resume) |
| spellbook `codex-agent` 스킬 | `codex exec -s read-only -o 파일`로 리뷰 | mktemp 경로, 읽기 전용 기본, 제안 맹신 금지 |
| steipete `gemini.md` gist 등 | `gemini -p "@src/ ..."`로 대형 코드베이스 분석 | Claude 컨텍스트를 넘는 질문을 Gemini의 큰 컨텍스트에 위임 |
| oh-my-claudecode `/ccg`, multiagents, maestro 등 | 3개 CLI 오케스트레이션 | MCP·app-server 기반의 무거운 구성 |

공통적으로 **"한 모델이 쓰고, 다른 계열 모델이 리뷰한다"** 는 교차 리뷰가 가장 효과적인 패턴으로 꼽힙니다.
같은 모델의 자기 리뷰보다 다른 학습 계열이 다른 종류의 버그를 잡기 때문입니다.

## 2. 잘 쓰기 위한 핵심 교훈

1. **호출 방식은 CLI headless가 정석.** Codex는 `codex exec`(예전 Codex MCP 서버 안내는 낡은 정보라는 지적이 있음),
   Gemini는 `gemini -p`. 스킬 하나로 충분하고 MCP 서버를 따로 띄울 필요가 없습니다.
2. **읽기 전용이 기본.** Codex `-s read-only`, Gemini `--approval-mode plan`. 쓰기/샌드박스 해제 플래그는 사용자 동의 후에만.
3. **최종 답변만 받아오기.** Codex `-o 파일`(마지막 메시지만), Gemini `-o json`의 `.response`. 로그는 따로 보관.
4. **프롬프트는 자기완결적으로.** 피어는 대화 맥락이 전혀 없음. 목표·맥락·파일 경로·배제한 가설·출력 형식을 명시.
5. **결론을 주지 말고 코드를 줄 것.** 내 가설을 주면 피어가 그대로 확인해 줌(앵커링). 의도(intent)를 뺀 리뷰 한 번이 하드닝 누락을 더 잘 찾는다는 보고도 있음.
6. **출력 계약 고정.** `file:line`, 심각도, 근거, 확신도, "없으면 NO ISSUES". 모델 간 비교와 검증이 쉬워짐.
7. **반드시 검증.** 인용된 `file:line`을 직접 열어 확인, 없는 코드면 버림. 심각도는 직접 재평가. 패치는 그대로 적용하지 않음.
8. **병합 시 출처 태그와 이견 표시.** `[codex]`, `[gemini]`, `[claude]`. 평균 내지 말고 갈린 지점을 드러냄.
9. **재반박은 같은 세션으로.** `codex exec resume <id>`, `gemini --resume`. 전체 맥락을 다시 보내지 않아도 됨.
10. **타임아웃과 우아한 실패.** 할당량·인증·네트워크 실패 시 그 사실을 보고하고 나머지 결과로 종합.
11. **강점별 분담.** Gemini: 큰 컨텍스트 탐색·전체 저장소 질의. Codex: 정밀 리뷰·디버깅 가설·샌드박스 실행. Claude: 설계·다파일 리팩터링·최종 판단.
12. **설정 파일 차이.** Codex는 `AGENTS.md`, Gemini는 `GEMINI.md`, Claude는 `CLAUDE.md`를 읽음. 공통 규칙은 한 곳에 두고 연결 권장.
13. **외부 전송 = 공개.** 코드가 OpenAI/Google로 나감. 비밀 파일 전송 금지, 처음 호출 전 사용자 고지.

## 3. 이 세션에서 직접 확인한 사실 (codex-cli 0.174.0, gemini-cli 0.72.0)

- `codex exec`는 프롬프트 인자를 줘도 **stdin을 추가로 읽습니다**("Reading additional input from stdin..."). 열린 파이프면 대기하므로 stdin을 반드시 파일이나 `/dev/null`로 연결해야 합니다.
- `codex exec`는 인증이 없거나 API에 접속할 수 없으면 **오류로 끝나지 않고 재시도하며 멈춥니다**. 사전 `codex login status` 확인과 `timeout`이 필수입니다.
- `codex exec`는 비대화식이라 승인 요청을 즉시 거절합니다. 읽기 전용 리뷰에선 `-c approval_policy="never"`가 깔끔합니다.
- Codex 세션 ID는 stderr 헤더의 `session id: <uuid>` 줄에 나옵니다 → `codex exec resume <id>`.
- `gemini -p`는 **신뢰되지 않은 폴더에서 headless 실행을 거부**(exit 55)하고, plan 모드도 default로 강등됩니다. `--skip-trust`(또는 `GEMINI_CLI_TRUST_WORKSPACE=true`)가 필요합니다.
- `gemini -o json` 오류는 stderr에 JSON으로 나옵니다(`error.message`, `error.code`).
- `gemini -p`의 프롬프트는 stdin 뒤에 덧붙습니다 → 긴 diff는 stdin, 지시는 `-p`.

## 4. Gemini CLI 중요 변경 (2026-06-18)

Google 공지(gemini-cli Discussion #28017): Gemini CLI가 **무료·Google AI Pro·AI Ultra 개인 계정** 요청 처리를 중단했습니다.
오류는 `IneligibleTierError: This client is no longer supported for Gemini Code Assist for individuals`.
**API 키 인증과 Gemini Code Assist 기업 라이선스는 영향 없음.** 개인 계정은 후속 제품인 Antigravity CLI(`agy`)로 이전하라고 안내합니다.

- 개인 Google 계정만 있다면: `agy`를 쓰거나, Google AI Studio에서 API 키를 받아 `GEMINI_API_KEY`로 `gemini`를 계속 사용.
- `agy`의 headless 플래그는 이 세션에서 공식 문서에 접근할 수 없어 검증하지 못했습니다. 제3자 사례는 `agy --print "..."`를 사용합니다.
  스킬의 `ask.sh agy`는 `agy --help`에 `--print`가 있는지 먼저 확인하고, 다르면 `AGY_ARGS`로 덮어쓸 수 있게 했습니다.

## 5. 출처

- Trail of Bits second-opinion: https://trailofbits.com/skills/second-opinion/
- codex exec vs MCP 정리: https://www.vincentschmalbach.com/how-to-call-codex-cli-from-claude-code-for-a-second-opinion-codex-exec-vs-codex-mcp-server/
- spellbook codex-agent 스킬: https://raw.githubusercontent.com/majiayu000/spellbook/main/skills/codex-agent/SKILL.md
- claude-code-review-council: https://github.com/yeameen/claude-code-review-council
- Gemini 대형 컨텍스트 활용 gist: https://gist.github.com/steipete/20ed650822f1ac835144bfd328c872b7
- 교차 리뷰 사례: https://sflow.be/insights/posts/multi-model-cross-review
- 3개 CLI 오케스트레이션: https://getbeam.dev/blog/orchestrate-claude-codex-gemini-together.html , https://nimbalyst.com/blog/orchestrating-claude-code-and-codex-together/
- multiagents (MCP 오케스트레이션): https://github.com/zetbrush/multiagents
- Gemini CLI 개인 계정 중단 공지: https://github.com/google-gemini/gemini-cli/discussions/28017
- IneligibleTierError 이슈: https://github.com/google-gemini/gemini-cli/issues/20425
- Antigravity CLI: https://github.com/google-antigravity/antigravity-cli

(1~2, 6~7번 일부 페이지는 이 세션의 네트워크 정책으로 본문을 직접 열지 못해 검색 요약에 근거했습니다.)
