# mra review

具情境感知的 code review，依 diff 大小自動選擇策略。

## 策略

| 策略 | 時機 | 方式 |
|------|------|------|
| **Light** | < 50 行、≤ 3 個檔案 | 單回合、2 turns（約 15 秒） |
| **Standard** | < 300 行 | 單回合、3 turns（約 30 秒） |
| **Debate** | 大型 diff 或 API 變更 | 2 位分析員 + mailbox 投票（約 3 分鐘） |

```bash
mra review my-api                     # 預設使用 Codex
mra review my-api --pr 123            # post inline comments
mra review my-api --provider claude --strategy debate   # 強制使用 Claude debate mode
mra review my-api --base development  # compare against a specific branch
```

## Provider

Review 預設使用 Codex。Admin 可以切換預設：

```bash
mra config review.providerMode codex
mra config review.providerMode claude
mra config review.providerMode fallback
mra config review.providerMode dual
```

CLI 的 `--provider` override 預設會被阻擋，除非開啟 `review.allowUserOverride` 或設定 `MRA_REVIEW_ADMIN_OVERRIDE=1`。`fallback` 會先跑 primary 再 fallback 到 secondary；`dual` 會跑兩個 provider 並合併 standard single-pass findings。目前 Codex 先走 single-pass review；debate 與 personas 仍維持 Claude-only，等後續 providerized debate phase。

新安裝預設使用 Codex + standard；未版本化的舊設定會保留 Claude 行為，
直到管理者明確遷移。Codex 會從 MRA 控制的 trusted cwd 執行，並只讀取
移除原生 instruction surface 的 sanitized snapshot；repository 內的 AGENTS、
Claude rules 與 skills 只會作為 untrusted review context。

機器整合請使用 `mra integration describe|doctor|review`。Protocol v1 僅分析、
輸出綁定 SHA 的 JSON artifact，且不接收 GitHub credential 或 approval intent。
Protocol v1 只宣告 Codex，因為目前只有 Codex 具備強制 sanitized execution。
Claude、fallback 與 dual 仍可用於一般 review，但不能作為 approve 授權證據。

### 時間預算

每次 Codex 呼叫都有時間預算，時間到就終止該次呼叫與它啟動的所有行程。
設定 `MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS` 時使用該固定秒數（`0` 停用）。
未設定時，預算隨 diff 大小調整：900 秒，超過 500 行後每多一行變更（新增加
刪除）加 0.6 秒，上限為 `MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS`（預設
2700）。2000 行的 diff 得到 1800 秒。這組數字是暫定值，依據一次大型 review
的校正結果與 509 筆 review 的耗時分布。

時間到時，如果 provider 在最近
`MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS`（預設 60）秒內仍有輸出，視為
時間不足，不重試，錯誤訊息會列出預算、變更行數與可調整的兩個設定。如果
沒有輸出，視為卡住，重試一次。

`mra integration describe --json` 提供
`"limits": {"reviewMaxRunSeconds": N}`，是呼叫端應允許單次 review 執行的
最長時間（預設 5709，停用 watchdog 時為 `null`）。時間不足的 review 回報
`errors[0].code` 為 `"out_of_time"`、`retryable: false`。

## --personas（選擇性啟用）

把兩位通用 debate agent 換成 5 位具名領域專家：

```bash
mra review my-api --personas
```

| Persona | 關注 |
|---------|------|
| `security-auditor` | 密鑰、注入、認證（Troy Hunt） |
| `api-contract-guardian` | 跨 repo 簽章漂移 |
| `performance-hawk` | N+1、hot-path I/O、bundle 肥大 |
| `refactoring-sage` | Code smell、命名、內聚（Fowler） |
| `test-architect` | Kent Beck 11 條原則 |

完整設計見 [Personas](/zh-TW/features/personas)。

## 唯讀保證

所有 review agent 都以 `--disallowedTools "Write,Edit,NotebookEdit"` 執行。它們無法修改檔案 — 只能讀取與回報。
