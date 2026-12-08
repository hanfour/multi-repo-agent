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
`MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS`（預設 120）秒內仍有輸出，視為
時間不足，不重試，錯誤訊息會列出預算、變更行數與可調整的兩個設定。如果
沒有輸出，視為卡住，重試一次。這個時間窗最長是該次預算的四分之一，所以
預算很短時，provider 啟動時印出的內容不會被當成結束前的輸出。

用「最近有沒有輸出」判斷是否仍在工作，有兩種已知的誤判。provider 印出
內容後在時間窗內卡住，會被當成時間不足而不重試，但重試可能會成功。
provider 連續工作超過時間窗卻沒有輸出（例如一次很久的工具執行），會被
當成卡住而重試一次，但重試可能一樣久。

一次 review 的每個 Codex 呼叫各自使用這個預算，包括主要審查、針對
findings 的反駁檢查（`MRA_REVIEW_REFUTE`）、exec-verify、debate 的每一輪與
每個 persona。`mra review`、`mra dev`、`mra sync` 不限制這些呼叫的總時間，
只要每個呼叫都在自己的預算內完成，review 就會完成。

`mra integration review` 會告訴呼叫端一次執行最多需要多久，所以只有這條
路徑另外有整次執行的期限。期限在算出 diff 大小後起算，長度是該次 review
的單次預算乘以模型呼叫次數，再加 300 秒。呼叫次數是 2（主要審查與反駁
檢查），設定 `MRA_REVIEW_EXEC_VERIFY=1` 時是 3。一般 review 是
2 x 900 + 300 = 2100 秒。因此每個呼叫都在預算內完成的 review 一定在期限
內完成，卡住後的那一次重試也使用同一段時間。每次呼叫能用的時間是單次
預算與期限剩餘時間中較短的一個，卡住後的重試也一樣。剩餘時間少於
`MRA_REVIEW_RUN_MIN_CALL_SECONDS`（預設 30）秒時不再啟動新的呼叫。重試前
的等待如果會讓剩餘時間低於這個秒數，就不等待也不重試，並照原本的失敗
回報（卡住仍回報為卡住）。主要審查被期限終止或無法啟動時，結果是時間
不足，錯誤訊息會列出期限、變更行數與可調整的設定。反駁檢查被期限終止時，
review 保留原本的結論與全部 findings（未經反駁），log 與結果的 `warnings`
都會註明，這與反駁檢查失敗時一貫的處理相同。

300 秒是準備 snapshot、diff 與 context 的額度，包含在期限內，沒有另外強制：
準備花得更久，Codex 呼叫能用的時間就變少。算出 diff 大小之前與最後一次
呼叫結束之後的本機工作不在期限內。停用 watchdog 時沒有期限。

`mra integration describe --json` 提供
`"limits": {"reviewMaxRunSeconds": N}`，是以最大單次預算計算的期限（預設
2 x 2700 + 300 = 5700；回答的 mra 設定了 `MRA_REVIEW_EXEC_VERIFY=1` 時是
3 x 2700 + 300 = 8400；停用 watchdog 時為 `null`）。呼叫端請在這個數字之上
保留一點時間給期限以外的本機工作。時間不足的 review 回報
`errors[0].code` 為 `"out_of_time"`、`retryable: false`。這個判斷與訊息都
來自 mra 自己對這次執行的紀錄，不讀 provider 的輸出，因為輸出裡有 diff 的
內容。

結果可能帶有 `warnings` 陣列，沒有內容時不會出現這個欄位。
`code` 為 `"refutation_incomplete"` 表示 review 已有結論，但反駁檢查沒有
完成，findings 維持主要審查寫出的樣子。`reason` 是 `"out_of_time"`（期限
先到）或 `"no_usable_reply"`，`findings` 是未經反駁的數量。warning 不會
改變 `analysis.status` 與 `analysis.verdict`。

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
